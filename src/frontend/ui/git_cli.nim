## Git command-line access and unified-diff parsing, shared by the VCS panel
## and the unified-diff editor tabs it opens.
##
## Git data is fetched with structured `git` argv calls via Node.js
## `child_process` (available in Electron's renderer process with
## nodeIntegration enabled).
##
## The module exists because DR-R4 split the diff *tab* out of the VCS panel:
## both need to shell out to git, and the tab must not import the panel (the
## panel imports the tab, to open it).  Nothing here knows about either
## surface.

import ui_imports

# NS1 (Noir-Studio.milestones.org, the platform facade). Every host call this
# module used to make inline — `require('child_process')`, `require('fs')`,
# `require('os')`, `require('path')` — now goes through the facade, which is
# what makes `ui/vcs.nim` and `ui/unified_diff.nim` host-free too: they reach
# the host only through this file.
from ../platform_host import
  ctPlatform, ctAwaitSync, can, canAll, capFilesystemRead, capProcessSpawn,
  capProcessArbitraryPrograms, capVcsRead, capVcsWrite, ProcessSpec, Platform,
  PlatformOutcome, PlatformFutureT, ProcessRunResult, Nothing, process, fs, vcs,
  succeededExit, onComplete, pkTimeout, pkFailed, noIndexLockGitArgs, `$`,
  GitCallKind, gitCallEnv, GitAnswer, GitCommandLine, gitCommandLineFor,
  GitFilterNamesArgs, readsFilters, ok, needsGitVersion, rememberGitVersion,
  gitRefusal, comparesFiles, pkContainer,
  VcsStatus, resolvedErr, drainPlatformCallbacks

import std/tables
from ../../common/git_args import args, env
import ../../common/[git_own_settings, git_version_queue]
# The directory of `git_own_settings` is made with node, on the machine git
# runs on, and a tab has neither: `capProcessArbitraryPrograms` is absent on
# the web, so no git runs there to read it. So the module stays out of the web
# bundle (its own {.error.} says why), and the web arm answers as a directory
# that could not be made does on the desktop: no directory, so `ownSpec` is
# not ok and the read answers "".
when defined(ctWeb):
  proc makeOwnDirectory(own: var OwnSettings): tuple[directory, problem: string] =
    (directory: "", problem: "a web build has no folder of its own to compare in")
  proc removeOwnDirectory(directory: string) = discard
else:
  import ../../common/git_own_directory_node

import ../viewmodel/viewmodels/no_project_folder
export no_project_folder.NoProjectFolderText

const gitTimeoutMs = 5000

# ---------------------------------------------------------------------------
# THE ONE-TICK-LATE CACHE, and why a renderer needs one at all.
#
# Every proc in this file is synchronous: `gitExec` returns a `cstring` into a
# render path, and `ui/vcs.nim` alone calls it from about twenty places. That
# was fine while the only instantiation that could run git was Electron's,
# whose process facade is synchronous underneath — `ctAwaitSync` drains once
# and the answer is there.
#
# The container instantiation's answer arrives on a socket. `ctAwaitSync`
# therefore returns `pkTimeout` naming itself, which is exactly what it is for
# (`platform/outcome.nim`: "the day one of these call sites runs against the
# container instantiation, it reports 'this call site still needs
# converting'"). Left at that, WD1b would deliver an honest capability profile
# and a VCS panel that is still blank — the capability would be advertised and
# the panel would show nothing, which is the same user-visible outcome as
# before with a better excuse.
#
# So the bridge is here, ONCE, instead of at twenty call sites: a call that
# cannot be answered synchronously answers with what was learned last time and
# re-asks. When the reply arrives the memo is updated and the redraw hook
# fires, so the panel that rendered empty renders again with the answer.
#
# Three properties this shape has to have, and each is a defect if missing:
#
#   * **The desktop is untouched.** `ctAwaitSync` settles there, the memo is
#     never read and never written, and the path is the one it was before.
#     This is not an optimisation: a memo in front of a synchronous git would
#     make the panel show stale data after a commit.
#   * **Re-render must not re-ask.** A redraw calls `gitExec` again, so an
#     in-flight key is recorded and a second call for it issues nothing. A
#     renderer that spawned one process per frame would never converge, and
#     the hook makes the redraw happen, so this is a live loop rather than a
#     theoretical one.
#   * **The hook fires only on CHANGE.** Re-asking after the answer is in the
#     memo would produce the same bytes, redraw, re-ask, redraw for ever. The
#     redraw happens when the value is new.
# ---------------------------------------------------------------------------

var gitMemo: Table[string, tuple[output: string, ok: bool]]
var gitInFlight: Table[string, bool]
var gitRedraw: proc() = nil

proc setGitRefreshHook*(hook: proc()) =
  ## What to call when a git answer arrives after the render that asked for it.
  ##
  ## Registered by the renderer entry point. Nil is a valid state and is the
  ## one every headless suite is in: the memo still fills, nothing redraws, and
  ## the next call reads the answer.
  gitRedraw = hook

proc memoKey(verb: string; args: seq[cstring]; cwd: cstring): string =
  # `\x1f` because it cannot occur in a path or a git argument, so two
  # different calls cannot collide by concatenation — the mistake a space or a
  # comma would make the moment a branch name contains one.
  result = verb & "\x1f" & (if cwd.isNil: "" else: $cwd)
  for a in args:
    result.add "\x1f"
    result.add $a

proc remember(key: string; value: tuple[output: string, ok: bool]) =
  let changed = not gitMemo.hasKey(key) or gitMemo[key] != value
  gitMemo[key] = value
  gitInFlight.del(key)
  if changed and gitRedraw != nil:
    gitRedraw()


proc ownSpec(own: var OwnSettings; cwd: cstring):
    tuple[ok: bool; spec: ProcessSpec; directory: string] =
  ## The read of `own`, its questions answered. On this machine with the
  ## directory made here, for the caller to remove; in a container with one made
  ## there by the process itself.
  if own.problem.len > 0: return
  result.spec = ProcessSpec(command: "git",
                            workingDir: (if cwd.isNil: "" else: $cwd),
                            timeoutMs: gitTimeoutMs)
  var line: GitCommandLine
  if ctPlatform().profile.kind == pkContainer:
    result.spec.command = "sh"
    (result.spec.args, line) = ownScriptArguments(own)
  else:
    result.directory = makeOwnDirectory(own).directory
    if result.directory.len == 0: return
    line = ownCommandLine(own, result.directory)
    result.spec.args = noIndexLockGitArgs(line)
  result.spec.env = gitCallEnv(gckRead, ["status"]) & line.env
  result.ok = line.ok

proc runGit(args: seq[cstring]; cwd: cstring;
            kind: GitCallKind): tuple[output: string, ok: bool] =
  ## One git invocation, through the platform facade.
  ##
  ## NS1: this used to be `require('child_process').execFileSync` inline, which
  ## works on exactly one of the three platforms the facade serves. It is now a
  ## `ProcessSpec` — argv, never a shell string, so no caller needs `quoteShell`
  ## and no platform needs a shell.
  ##
  ## ## What is still to do here, stated rather than hidden
  ##
  ## This routes git through the PROCESS facade, not the VCS facade. That
  ## removes the direct host call and is what makes `ui/vcs.nim` and
  ## `ui/unified_diff.nim` host-free for free — they only ever reached the host
  ## through this function. It does not yet make the web instantiation work:
  ## a tab has no git binary, so every call below degrades to "". The
  ## remaining work is mapping `ui/vcs.nim`'s fifteen git invocations onto
  ## `VcsFacade`'s operations, which is what lets the browser serve them from a
  ## real object store (Noir-Studio.md §6.2a). `viewmodel/platform/vcs.nim`
  ## already defines every operation that mapping needs.
  ##
  ## ## Why the guard names TWO capabilities
  ##
  ## It used to be `capProcessSpawn` alone, with "a tab has no git binary" as
  ## its stated meaning. NS3 made that stop being true without changing a type:
  ## §3.1's web column is "wasm modules in the tab", so a web platform with a
  ## populated module registry genuinely HAS `capProcessSpawn` — and this guard
  ## would have opened, sent `git` to a registry that has no such module, and
  ## turned a capability check into a per-call refusal. The sentence in the
  ## comment would have been false while every signature still lined up.
  ##
  ## `capProcessArbitraryPrograms` is the one that carries the old meaning:
  ## can this platform run a program it was not built knowing about? Both are
  ## named rather than only the second, because "spawn at all" and "spawn
  ## anything" are the two separate questions this call needs answered yes.
  if not ctPlatform().canAll({capProcessSpawn, capProcessArbitraryPrograms}):
    return ("", false)
  # Every call starts with the shared `NoIndexLockGitOptions`: the VCS
  # panel re-reads the repository through here every few seconds, and a
  # refresh must never write the user's index nor take its lock
  # (`platform/vcs`, VCS-Panel.md "Reading the repository never takes the
  # index lock").
  var plain: seq[string] = @[]
  for arg in args:
    plain.add $arg
  var answers: seq[GitAnswer]
  if needsGitVersion(kind, plain):
    let asked = runGit(@[cstring"--version"], cwd, gckRead)
    if not asked.ok:
      return ("", false)
    rememberGitVersion((code: 0, output: asked.output))
  if kind == gckRead and gitRefusal().len > 0:
    return ("", false)
  if readsFilters(kind, plain):
    # The names of the repository's filters first, by the same way: not there
    # yet, or not to be had, is the answer of this call too.
    var question: seq[cstring] = @[]
    for a in GitFilterNamesArgs: question.add cstring(a)
    let asked = runGit(question, cwd, gckRead)
    if not asked.ok:
      return ("", false)
    answers.add (code: 0, output: asked.output)
  var directory = ""
  defer: removeOwnDirectory(directory)
  var spec: ProcessSpec
  if comparesFiles(kind, plain):
    var own = ownSettings(plain)
    while own.next.more:
      var question: seq[cstring] = @[]
      for a in own.next.args: question.add cstring(a)
      let asked = runGit(question, cwd, gckRead)
      if gitInFlight.hasKey(memoKey("run", question, cwd)):
        return ("", false)   # not there yet: the redraw asks again
      own.told((code: (if asked.ok: 0 else: 1), output: asked.output))
    let made = ownSpec(own, cwd)
    if not made.ok:
      return ("", false)
    directory = made.directory
    spec = made.spec
  else:
    let line = gitCommandLineFor(kind, plain, answers)
    if not line.ok:
      return ("", false)
    spec = ProcessSpec(command: "git", args: noIndexLockGitArgs(line),
                       env: gitCallEnv(kind, plain),
                       workingDir: (if cwd.isNil: "" else: $cwd),
                       timeoutMs: gitTimeoutMs)
  let key = memoKey("run", args, cwd)
  if gitInFlight.hasKey(key):
    # A call for this exact question is already out. Issuing a second one here
    # is the live loop the header names: the redraw hook brings every caller
    # back, and a render that spawned a git process per frame would never
    # settle. On the desktop this map is never populated, so this branch is
    # unreachable there.
    return (if gitMemo.hasKey(key): gitMemo[key] else: ("", false))
  let future = ctPlatform().process.run(spec)
  let outcome = ctAwaitSync(future)
  if outcome.ok:
    return (outcome.value.stdout, outcome.value.exit.succeededExit)
  if outcome.error.kind != pkTimeout:
    # A real failure — no git, a bad revision, a non-repository. Answering ""
    # is this module's contract and always has been; caching it would pin the
    # failure past the condition that caused it.
    return ("", false)

  # The instantiation is remote. Subscribe, answer from the memo, and let the
  # redraw hook bring the caller back.
  gitInFlight[key] = true
  future.onComplete(
    proc(settled: PlatformOutcome[ProcessRunResult]) =
      if settled.ok:
        remember(key, (settled.value.stdout, settled.value.exit.succeededExit))
      else:
        remember(key, ("", false)),
    proc(message: string) = remember(key, ("", false)))
  if gitMemo.hasKey(key): gitMemo[key] else: ("", false)

proc gitExec*(args: seq[cstring], cwd: cstring): cstring =
  ## Run a git command that only reads in the given working directory.
  ## Returns the trimmed stdout output, or an empty string on error.
  let (output, ok) = runGit(args, cwd, gckRead)
  if not ok:
    return cstring""
  output.strip().cstring

proc gitUserExec*(args: seq[cstring], cwd: cstring): cstring =
  ## `gitExec` for a command the user started that changes something.
  let (output, ok) = runGit(args, cwd, gckUser)
  if not ok:
    return cstring""
  output.strip().cstring

# ---------------------------------------------------------------------------
# GIT WITHOUT THE WAIT: `gitExec`'s answer, delivered later.
#
# `gitExec` stays synchronous for the callers that read the repository
# straight after a user acted on it. The VCS panel's reload does not need its
# answers inline, and on the desktop waiting for them froze the window once
# for every git process (codetracer-pm issue
# `2026-10-23-vcs-reload-after-a-detected-change-runs-git-synchronously`), so
# it reads through these two instead. The same argv, the same
# `noIndexLockGitArgs`, the same capability guard and the same answer —
# trimmed stdout, or "" for any failure — as `gitExec`; only the delivery
# differs. They go through `ProcessFacade.runLater`, which on the desktop
# launches git with `child_process.spawn`, rather than `run`, which there is
# `execFileSync`.
# ---------------------------------------------------------------------------

proc launchGitLater(spec: ProcessSpec;
                    done: proc(ran: bool; code: int; output: string)) =
  ## `spec`, not waited for. `ran` is false when it could not be started or did
  ## not end.
  let future =
    try:
      ctPlatform().process.runLater(spec)
    except:
      resolvedErr[ProcessRunResult](pkFailed, "process.runLater raised",
                                    getCurrentExceptionMsg())
  future.onComplete(
    proc(settled: PlatformOutcome[ProcessRunResult]) =
      if settled.ok:
        done(true, settled.value.exit.exitCode, settled.value.stdout)
      else:
        done(false, -1, ""),
    proc(message: string) = done(false, -1, ""))
  # An answer the platform already had is delivered through nim-everywhere's
  # queue; see the same call in `readRefreshSnapshot`.
  drainPlatformCallbacks()

proc gitReadLater*(args: seq[cstring]; cwd: cstring; done: proc(output: cstring);
                   answers: seq[GitAnswer] = @[]) =
  ## Run one git command in `cwd` and call `done` exactly once with what
  ## `gitExec` would have returned for it.
  ##
  ## `done` runs on a later turn of the event loop, and the caller's thread is
  ## not held meanwhile. It runs before this returns only when the platform
  ## answered at once — it cannot run programs, or refused — so a caller must
  ## not depend on either order.
  var answered = false
  proc answer(output: cstring) =
    if not answered:
      answered = true
      done(output)
  # `runGit`'s guard, for `runGit`'s reasons.
  if not ctPlatform().canAll({capProcessSpawn, capProcessArbitraryPrograms}):
    answer(cstring"")
    return
  var plain: seq[string] = @[]
  for arg in args:
    plain.add $arg
  if needsGitVersion(gckRead, plain):
    afterGitVersion(
      proc(told: proc(answer: GitAnswer; problem: string)) =
        gitReadLater(@[cstring"--version"], cwd, proc(output: cstring) =
          told((code: (if output.len > 0: 0 else: 1), output: $output), "")),
      proc(problem: string) =
        if problem.len > 0: answer(cstring"")
        else: gitReadLater(args, cwd, answer, answers))
    return
  if comparesFiles(gckRead, plain) and gitRefusal().len == 0:
    var own = ownSettings(plain)
    proc step() =
      ## The questions of `git_own_settings`, one after the other, and the read.
      let question = own.next
      if question.more:
        launchGitLater(ProcessSpec(command: "git",
            args: noIndexLockGitArgs(question.line),
            env: gitCallEnv(gckRead, question.args),
            workingDir: (if cwd.isNil: "" else: $cwd), timeoutMs: gitTimeoutMs),
          proc(ran: bool; code: int; output: string) =
            if not ran:
              answer(cstring"")
            else:
              own.told((code: code, output: output))
              step())
        return
      let made = ownSpec(own, cwd)
      if not made.ok:
        answer(cstring"")
        return
      launchGitLater(made.spec, proc(ran: bool; code: int; output: string) =
        removeOwnDirectory(made.directory)
        answer(if ran and code == 0: output.strip().cstring else: cstring""))
    step()
    return
  let line = gitCommandLineFor(gckRead, plain, answers)
  if not line.ok:
    answer(cstring"")
    return
  launchGitLater(ProcessSpec(
      command: "git",
      args: noIndexLockGitArgs(line),
      env: gitCallEnv(gckRead, plain),
      workingDir: (if cwd.isNil: "" else: $cwd),
      timeoutMs: gitTimeoutMs),
    proc(ran: bool; code: int; output: string) =
      answer(if ran and code == 0: output.strip().cstring else: cstring""))

proc gitReadAllLater*(calls: seq[seq[cstring]]; cwd: cstring;
                      done: proc(outputs: seq[cstring])) =
  ## Run every command of `calls` in `cwd` through `gitReadLater`, all of
  ## them issued before any is waited on, and call `done` once — when the
  ## LAST has answered — with their outputs in the order of `calls`. Never
  ## with some of them: a caller that applies the answers together cannot
  ## see half of them. No calls answers `@[]` at once.
  if calls.len == 0:
    done(@[])
    return
  var outputs = newSeq[cstring](calls.len)
  # Counted down from the full number BEFORE the first is issued, so an
  # answer delivered while the rest are still being issued cannot finish the
  # join early.
  var waiting = calls.len
  # One proc per call, not a closure built in the loop body: Nim makes one
  # closure environment per routine, not per iteration, so every answer
  # would land in the LAST slot (.agents/codebase-insights.txt, "Every
  # closure built in a `for` body shares ONE binding").
  proc issue(slot: int) =
    gitReadLater(calls[slot], cwd, proc(output: cstring) =
      outputs[slot] = output
      dec waiting
      if waiting == 0:
        done(outputs))
  for slot in 0 ..< calls.len:
    issue(slot)

# ---------------------------------------------------------------------------
# THE PANEL'S CHANGE CHECK, which never waits for git.
#
# The VCS panel decides whether anything changed — every 5 s and on window
# focus — by comparing a snapshot of the working tree's status and the last
# 30 commit ids with the previous one. Read through `gitExec`, both reads
# waited for git on the renderer's main thread (`execFileSync`), 150-185 ms
# per tick, during which input, hover styles and redraw stopped (codetracer-pm
# issue
# `2026-10-21-vcs-auto-refresh-runs-git-synchronously-on-the-renderer-main-thread`).
# VCS-Panel.md, "An auto-refresh never stalls the window", is what the two
# procs below implement:
#
#   * `readRefreshSnapshot` issues the two reads through the VCS facade's
#     `status` and `log` together and answers once, when BOTH have — on the
#     desktop the facade launches git asynchronously, on the container the
#     answers come over the socket. A failed read is an empty part, as it was
#     when `gitExec` answered "" for one. This is also the first of the
#     panel's git calls mapped onto `VcsFacade` operations, the work
#     `runGit`'s comment names.
#   * `requestRefreshCheck` holds the panel to one check at a time, turns any
#     number of triggers during it into exactly one more, and discards an
#     answer read for a working directory the panel no longer shows.
# ---------------------------------------------------------------------------

type
  FacadeCommit = platform_host.VcsCommit
    ## The VCS facade's commit, by a name of its own: Nim identifiers are
    ## style-insensitive, so `VcsCommit` and the panel's `types.VCSCommit`
    ## are the same name, and every unqualified use is ambiguous here.

const
  RefreshSnapshotCommits* = 30
    ## How many of the newest commit ids a change check compares: a commit,
    ## an amend, a reset or a checkout changes at least the first.
  RefreshSnapshotSeparator = "---\n"
  EmptyRefreshSnapshot* = RefreshSnapshotSeparator
    ## The snapshot of a check whose two reads both failed — or that could
    ## not read at all — the same string every time, so a panel that cannot
    ## read the repository does not reload on every tick.

proc refreshSnapshotOf*(status: PlatformOutcome[VcsStatus];
                        log: PlatformOutcome[seq[FacadeCommit]]): string =
  ## The one string a change check compares: the status part (branch,
  ## upstream, detached, then one line per changed path with its index and
  ## working-tree state and, for a rename or copy, its previous path), the
  ## separator, then the commit ids newest first.
  ##
  ## Deterministic for equal answers — fields in a fixed order, the changes
  ## in git's own order — so "unchanged" compares equal. A failed read
  ## contributes an empty part. Ahead/behind counts are left out on purpose:
  ## the panel shows neither, so a fetch alone must not reload it.
  if status.ok:
    let s = status.value
    result.add "branch " & s.branch & "\n"
    result.add "upstream " & s.upstream & "\n"
    result.add "detached " & $s.detached & "\n"
    for change in s.changes:
      result.add $change.indexStatus & " " & $change.workingTreeStatus & " " &
                 change.path
      if change.previousPath.len > 0:
        result.add "\t" & change.previousPath
      result.add "\n"
  result.add RefreshSnapshotSeparator
  if log.ok:
    for commit in log.value:
      result.add commit.id & "\n"

proc readRefreshSnapshot*(cwd: cstring; done: proc(snapshot: string)) =
  ## Read the working tree's status and the last `RefreshSnapshotCommits`
  ## commit ids of the repository at `cwd` — empty meaning the platform's
  ## default, as everywhere in this module — and call `done` once with
  ## `refreshSnapshotOf` of the two answers.
  ##
  ## The two reads are issued together and joined: `done` runs when the
  ## second has answered, never with half a snapshot. On the desktop and the
  ## container that is on a later turn of the event loop, and the caller's
  ## thread is never held meanwhile. `done` runs BEFORE this returns only
  ## when the platform answered at once — it cannot read a repository at all
  ## (`EmptyRefreshSnapshot`), or refused both reads — so a caller must not
  ## depend on either order.
  ##
  ## FAILURES ARE VALUES: a read that fails, a future that rejects and a
  ## facade that raises all make an empty part, never an exception here.
  if not ctPlatform().can(capVcsRead):
    # The capability, not the facade's per-call refusal, for the reason
    # `runGit` names its two: a platform that cannot read a repository says
    # so once, in its profile.
    done(EmptyRefreshSnapshot)
    return
  let repository = if cwd.isNil: "" else: $cwd
  let platform = ctPlatform()
  var status = PlatformOutcome[VcsStatus](ok: false)
  var log = PlatformOutcome[seq[FacadeCommit]](ok: false)
  var waiting = 2
  proc arrived() =
    dec waiting
    if waiting == 0:
      done(refreshSnapshotOf(status, log))
  # Both issued before either is waited on: on the desktop the two git
  # processes run side by side.
  let statusFuture =
    try: platform.vcs.status(repository)
    except: resolvedErr[VcsStatus](pkFailed, "vcs.status raised",
                                   getCurrentExceptionMsg())
  let logFuture =
    try: platform.vcs.log(repository, RefreshSnapshotCommits, "")
    except: resolvedErr[seq[FacadeCommit]](pkFailed, "vcs.log raised",
                                        getCurrentExceptionMsg())
  statusFuture.onComplete(
    proc(outcome: PlatformOutcome[VcsStatus]) =
      status = outcome
      arrived(),
    proc(message: string) = arrived())
  logFuture.onComplete(
    proc(outcome: PlatformOutcome[seq[FacadeCommit]]) =
      log = outcome
      arrived(),
    proc(message: string) = arrived())
  # An answer the platform already had (a refusal, an already-settled
  # future) is delivered through nim-everywhere's queue, not V8's; draining
  # it here is what keeps such an answer from waiting for some unrelated
  # drain. A real asynchronous answer is untouched by it.
  drainPlatformCallbacks()

proc requestRefreshCheck*(check: VcsRefreshCheck;
                          workingDirectory: proc(): cstring;
                          folderless: proc(): bool;
                          done: proc(snapshot: string; current: bool)) =
  ## Start a change check through `readRefreshSnapshot`, or — when one is in
  ## flight — make sure exactly one more follows it.
  ##
  ## `workingDirectory` is read when the check is issued and again when it
  ## answers; `done` gets `current = false` when the two differ or when
  ## `folderless()` has become true meanwhile, and the caller then discards
  ## the snapshot: it describes a repository the panel no longer shows. Both
  ## are procs rather than values for that reason.
  ##
  ## A trigger during a check is not dropped, because the repository may
  ## have moved after the check started; it is not repeated either, because
  ## one check that starts after the trigger answers for all of them
  ## (VCS-Panel.md, "An auto-refresh never stalls the window").
  ##
  ## A check that would start while `folderless()` is true runs no git at
  ## all and answers `EmptyRefreshSnapshot` with `current = false` before
  ## this returns: such a session has no repository, and an empty working
  ## directory would read the launch directory's (VCS-Panel.md, "A session
  ## with no project folder"). The caller's own guard covers the triggers it
  ## sees; this one covers the follow-up queued while a check was in flight,
  ## which starts from here and not from the caller.
  if check.inFlight:
    check.followUp = true
    return
  if folderless():
    done(EmptyRefreshSnapshot, false)
    return
  check.inFlight = true
  let issuedIn = workingDirectory()
  let issuedFor = if issuedIn.isNil: "" else: $issuedIn
  readRefreshSnapshot(issuedIn, proc(snapshot: string) =
    check.inFlight = false
    try:
      let nowIn = workingDirectory()
      let now = if nowIn.isNil: "" else: $nowIn
      done(snapshot, now == issuedFor and not folderless())
    finally:
      # Even when `done` raised: the queued trigger still gets its check.
      if check.followUp:
        check.followUp = false
        requestRefreshCheck(check, workingDirectory, folderless, done))

proc fsReadTextFile*(path: cstring): cstring =
  ## A file's text, or "" when it cannot be read.
  ##
  ## The empty-on-missing behaviour is deliberate and predates NS1: the working
  ## tree of a diff can legitimately no longer contain the path, so a missing
  ## file is an ordinary outcome here and must not surface as an exception in
  ## the middle of a render. What changed is where the guard lives — it was an
  ## inline `try/catch` in the JS binding, and it is now the facade's outcome,
  ## which distinguishes `pkNotFound` from `pkAccessDenied` for any caller that
  ## later wants to.
  if not ctPlatform().can(capFilesystemRead):
    return cstring""
  let key = memoKey("readText", @[path], nil)
  if gitInFlight.hasKey(key):
    return (if gitMemo.hasKey(key): gitMemo[key].output.cstring else: cstring"")
  let future = ctPlatform().fs.readText($path)
  let outcome = ctAwaitSync(future)
  if outcome.ok:
    return outcome.value.cstring
  if outcome.error.kind != pkTimeout:
    return cstring""
  # Remote, exactly as `runGit` above: see the note beside `gitMemo`.
  gitInFlight[key] = true
  future.onComplete(
    proc(settled: PlatformOutcome[string]) =
      let text = if settled.ok: settled.value else: ""
      remember(key, (text, settled.ok)),
    proc(message: string) = remember(key, ("", false)))
  if gitMemo.hasKey(key): gitMemo[key].output.cstring else: cstring""

proc stripTrailingNewline(text: string): string =
  ## Drop the one line terminator a file ends with.
  ##
  ## Without this, splitting the text into lines yields a phantom final empty
  ## line, and context expansion would offer to reveal it as if it were content
  ## of the file.
  result = text
  if result.len > 0 and result[^1] == '\n':
    result.setLen(result.len - 1)
  if result.len > 0 and result[^1] == '\r':
    result.setLen(result.len - 1)

proc gitFileText*(revision, path, cwd: cstring): cstring =
  ## The full text of ``path`` on the *new* side of a diff.
  ##
  ## DeepReview-GUI.md §4.2: "In normal version-control mode the surrounding
  ## lines are not part of the diff and must be fetched from the repository
  ## (e.g. `git show <rev>:<path>`) before they can be revealed."
  ##
  ## An empty ``revision`` means the working tree — the new side of `git diff
  ## HEAD` is the tree on disk, and no revision of the repository holds it — so
  ## that case reads the file rather than asking git for a blob.
  ##
  ## Deliberately NOT routed through ``gitExec``: that one strips the output at
  ## both ends, which would eat the indentation of the file's first line and
  ## silently shift the revealed text left.  Only the trailing terminator is
  ## removed here.
  ##
  ## Returns "" on any failure, which callers read as "nothing can be
  ## revealed" rather than as an empty file — the two are indistinguishable and
  ## both mean the same thing for an expand control.
  if revision.isNil or ($revision).len == 0:
    let full = if cwd.isNil or ($cwd).len == 0: $path
               else: ($cwd) / ($path)
    return cstring(stripTrailingNewline($fsReadTextFile(cstring(full))))
  # Deliberately not `gitExec`: that one strips ALL trailing whitespace, and a
  # file's content is not a command's output — a blob whose last line is blank
  # must come back with it.
  let (output, ok) = runGit(
    @[cstring"show", cstring($revision & ":" & $path)], cwd, gckRead)
  if not ok:
    return cstring""
  cstring(stripTrailingNewline(output))

proc applyPatchToIndex*(patch, cwd: cstring) =
  ## Stage a patch with ``git apply --cached``, through a temporary file
  ## because git reads the patch from a path rather than from argv.
  # NS1: `applyPatch` is a first-class VCS-facade operation precisely because
  # "write a temp file and shell out" is the desktop's implementation detail
  # rather than the intent — a browser has no temp directory to write to and no
  # git to point at it. The facade takes the patch text and lets each
  # instantiation decide how to feed it to git.
  if not ctPlatform().can(capVcsWrite):
    cerror "Failed to stage hunks: version control is not available here"
    return
  let future = ctPlatform().vcs.applyPatch(
    (if cwd.isNil: "" else: $cwd), $patch, reverse = false)
  let outcome = ctAwaitSync(future)
  if outcome.ok:
    return
  if outcome.error.kind != pkTimeout:
    cerror "Failed to stage hunks: " & $outcome.error
    return
  # NOT memoised, and the difference from the two readers above is the point:
  # this is a user's ACTION rather than a value a render wants. There is
  # nothing to answer with now and nothing to cache — what the user needs is to
  # be told if it failed, whenever that is known. So the subscription reports
  # and nothing else happens here.
  future.onComplete(
    proc(settled: PlatformOutcome[Nothing]) =
      if not settled.ok:
        cerror "Failed to stage hunks: " & $settled.error
      elif gitRedraw != nil:
        # The index changed under the panel, and nothing else will notice.
        gitMemo.clear()
        gitRedraw(),
    proc(message: string) =
      cerror "Failed to stage hunks: " & message)

proc discardChangesInWorkingTree*(paths: seq[string]; cwd: cstring;
                                  onDone: proc() = nil) =
  ## Revert working-tree modifications for `paths` via the VCS facade
  ## (`vcs.discardChanges`, i.e. `git restore -- <paths>` in Desktop/Electron
  ## and the facade endpoint in web/server mode).
  if paths.len == 0:
    return
  if not ctPlatform().can(capVcsWrite):
    cerror "Failed to discard changes: version control is not available here"
    return
  let future = ctPlatform().vcs.discardChanges(
    (if cwd.isNil: "" else: $cwd), paths)
  let outcome = ctAwaitSync(future)
  if outcome.ok:
    gitMemo.clear()
    if onDone != nil:
      onDone()
    return
  if outcome.error.kind != pkTimeout:
    cerror "Failed to discard changes: " & $outcome.error
    return
  future.onComplete(
    proc(settled: PlatformOutcome[Nothing]) =
      if not settled.ok:
        cerror "Failed to discard changes: " & $settled.error
      else:
        gitMemo.clear()
        if onDone != nil:
          onDone()
        if gitRedraw != nil:
          gitRedraw(),
    proc(message: string) =
      cerror "Failed to discard changes: " & message)

proc discardPatchFromWorkingTree*(patch, cwd: cstring; onDone: proc() = nil) =
  ## Revert selected hunks from the working tree via `vcs.applyPatch(..., reverse = true)`.
  if patch.isNil or ($patch).len == 0:
    return
  if not ctPlatform().can(capVcsWrite):
    cerror "Failed to discard hunks: version control is not available here"
    return
  let future = ctPlatform().vcs.applyPatch(
    (if cwd.isNil: "" else: $cwd), $patch, reverse = true)
  let outcome = ctAwaitSync(future)
  if outcome.ok:
    gitMemo.clear()
    if onDone != nil:
      onDone()
    return
  if outcome.error.kind != pkTimeout:
    cerror "Failed to discard hunks: " & $outcome.error
    return
  future.onComplete(
    proc(settled: PlatformOutcome[Nothing]) =
      if not settled.ok:
        cerror "Failed to discard hunks: " & $settled.error
      else:
        gitMemo.clear()
        if onDone != nil:
          onDone()
        if gitRedraw != nil:
          gitRedraw(),
    proc(message: string) =
      cerror "Failed to discard hunks: " & message)

proc isGitRepository*(cwd: cstring): bool =
  ## Check whether `cwd` is inside a git working tree.
  let result_str = gitExec(@[cstring"rev-parse", cstring"--is-inside-work-tree"], cwd)
  return result_str == cstring"true"

proc gitWorkingDirectory*(data: Data): cstring =
  ## Working directory for git commands: the opened project folder, or empty to
  ## mean **the platform's default**.
  ##
  ## ## This is a behaviour fix, not only a migration
  ##
  ## The fallback used to be `electronProcess.cwd()`, and `ProcessSpec.workingDir`
  ## says that is wrong on every platform rather than merely unavailable on the
  ## web: "Empty means the platform's default, which on the web is the project
  ## store root and in a container is the workspace root. **Never the front
  ## end's own cwd — a front end has no business having one.**" A renderer
  ## reading `process.cwd()` is asserting that the process's directory is the
  ## right place to run a user's git command, which is a fact about how the app
  ## was launched, not about the project.
  ##
  ## **A session with NO project folder never reaches git through this.** For
  ## the New File session the folder is empty for a different reason — there
  ## is no project, not "use the default" — and running git in the default
  ## directory drew the launch directory's repository in the VCS panel. Every
  ## consumer that shows a repository's content therefore asks
  ## `sessionHasNoProjectFolder` first and shows the absence instead
  ## (`ui/vcs.refreshVCSData`, `ui/agent_activity`'s branch sync);
  ## `certificate_indicator` already reads "" as "no workspace".
  ##
  ## **For every other session the desktop behaviour is unchanged**, and that
  ## is checked rather than assumed: those consumers pass this value into a
  ## git command's `cwd` without displaying it,
  ## `runGit` turns it into `ProcessSpec.workingDir`, and both desktop
  ## instantiations resolve an empty one to the process's own directory —
  ## `osproc.startProcess` by definition, and node's `execFileSync` through
  ## `cwd: (# || undefined)`. So the deleted line was computing by hand exactly
  ## what the platform already does. `test_empty_working_dir_is_the_platforms_default_not_the_callers_cwd`
  ## in `test_platform_desktop_native.nim` pins that, in both directions.
  ##
  ## What changes is the web, where there is no process directory to read and
  ## the store root is the right answer — and which platform decides.
  let folder = data.startOptions.folder
  if not folder.isNil and folder.len > 0:
    return folder
  cstring""

proc startOptionsHaveNoProjectFolder*(options: StartOptions): bool =
  ## Do these start options describe a session with NO project folder
  ## (Welcome screen → New File)? `no_project_folder.isFolderlessEditSession`
  ## is the rule.
  let folder = options.folder
  isFolderlessEditSession(options.edit, if folder.isNil: "" else: $folder)

proc sessionHasNoProjectFolder*(data: Data): bool =
  ## Does the ACTIVE session have no project folder? A pane that belongs to
  ## one particular tab should ask about its own session's start options
  ## (`startOptionsHaveNoProjectFolder`) instead: `data.startOptions` is the
  ## active tab's, and a background tab's timer runs while another is shown.
  ##
  ## Ask it BEFORE `gitWorkingDirectory` wherever the answer is shown to the
  ## user: an empty working directory means "the platform's default" to git,
  ## which for such a session is a repository the session does not have.
  if data.isNil:
    return false
  startOptionsHaveNoProjectFolder(data.startOptions)

proc gitRepositoryRoot*(data: Data): cstring =
  ## Absolute path of the git work tree root.
  ##
  ## Use this, NOT `gitWorkingDirectory`, for any command carrying a `--`
  ## pathspec.  Git resolves a pathspec against the CURRENT DIRECTORY, while
  ## every path the VCS panel holds comes from `git diff-tree --numstat`, which
  ## reports relative to the repository ROOT.  When the opened project folder is
  ## a subdirectory the two disagree and git silently matches nothing — no
  ## error, just an empty diff, because an empty diff is a legitimate answer.
  ##
  ## `rev-parse --show-toplevel` returns empty outside a work tree, so the
  ## working directory stays the fallback.
  let cwd = gitWorkingDirectory(data)
  let top = gitExec(@[cstring"rev-parse", cstring"--show-toplevel"], cwd)
  if top.isNil or top.len == 0: cwd else: top

proc parseGitDiffHunks*(diffOutput: string): seq[DeepReviewFileData] =
  ## Parse the output of ``git diff`` into ``DeepReviewFileData`` values.
  ##
  ## The same shape a DeepReview export carries, so one renderer serves both
  ## data sources — VCS-Panel.md, "Unified Diff View (Shared)": "The diff
  ## rendering code does NOT check which mode is active — it simply renders
  ## whatever data is provided."
  ##
  ## The parser handles the standard unified diff format:
  ##   diff --git a/<path> b/<path>
  ##   --- a/<path>
  ##   +++ b/<path>
  ##   @@ -oldStart,oldCount +newStart,newCount @@ optional header
  ##    context line
  ##   -removed line
  ##   +added line
  result = @[]
  if diffOutput.len == 0:
    return

  var currentFile: DeepReviewFileData = nil
  var currentHunk: DeepReviewHunk = nil
  var oldLineNum = 0
  var newLineNum = 0

  for rawLine in diffOutput.splitLines():
    # New file header.
    if rawLine.startsWith("diff --git "):
      # Flush previous file.
      if not currentHunk.isNil and not currentFile.isNil:
        currentFile.diff.hunks.add(currentHunk)
        currentHunk = nil
      if not currentFile.isNil:
        result.add(currentFile)

      # Extract path from "diff --git a/<path> b/<path>".
      let bIdx = rawLine.find(" b/")
      let filePath = if bIdx >= 0: rawLine[bIdx + 3 .. ^1] else: ""

      currentFile = DeepReviewFileData(
        path: cstring(filePath),
        diff: DeepReviewFileDiff(
          status: cstring"M",
          linesAdded: 0,
          linesRemoved: 0,
          hunks: @[]),
        symbols: @[],
        coverage: @[],
        functions: @[],
        loops: @[],
        flow: @[])
      continue

    if currentFile.isNil:
      continue

    # Detect new / deleted file markers.
    if rawLine.startsWith("new file mode"):
      currentFile.diff.status = cstring"A"
      continue
    if rawLine.startsWith("deleted file mode"):
      currentFile.diff.status = cstring"D"
      continue

    # Skip index, --- and +++ lines.
    if rawLine.startsWith("index ") or rawLine.startsWith("--- ") or
       rawLine.startsWith("+++ "):
      continue

    # Hunk header: @@ -oldStart,oldCount +newStart,newCount @@
    if rawLine.startsWith("@@ "):
      if not currentHunk.isNil:
        currentFile.diff.hunks.add(currentHunk)

      var hunkOldStart = 0
      var hunkOldCount = 0
      var hunkNewStart = 0
      var hunkNewCount = 0

      # Parse the @@ line. Format: @@ -A,B +C,D @@
      let atEnd = rawLine.find(" @@", 3)
      if atEnd > 0:
        let hunkRange = rawLine[3 ..< atEnd]  # e.g. "-10,5 +10,8"
        let parts = hunkRange.split(" ")
        if parts.len >= 2:
          # Parse old range (-A,B or -A).
          var oldPart = parts[0]
          if oldPart.startsWith("-"):
            oldPart = oldPart[1 .. ^1]
          let oldParts = oldPart.split(",")
          try: hunkOldStart = parseInt(oldParts[0])
          except ValueError: discard
          if oldParts.len > 1:
            try: hunkOldCount = parseInt(oldParts[1])
            except ValueError: discard
          else:
            hunkOldCount = 1

          # Parse new range (+C,D or +C).
          var newPart = parts[1]
          if newPart.startsWith("+"):
            newPart = newPart[1 .. ^1]
          let newParts = newPart.split(",")
          try: hunkNewStart = parseInt(newParts[0])
          except ValueError: discard
          if newParts.len > 1:
            try: hunkNewCount = parseInt(newParts[1])
            except ValueError: discard
          else:
            hunkNewCount = 1

      currentHunk = DeepReviewHunk(
        oldStart: hunkOldStart,
        oldCount: hunkOldCount,
        newStart: hunkNewStart,
        newCount: hunkNewCount,
        lines: @[])
      oldLineNum = hunkOldStart
      newLineNum = hunkNewStart
      continue

    # Diff content lines (within a hunk).
    if currentHunk.isNil:
      continue

    if rawLine.startsWith("+"):
      let content = rawLine[1 .. ^1]
      currentHunk.lines.add(DeepReviewHunkLine(
        `type`: cstring"added",
        content: cstring(content),
        oldLine: 0,
        newLine: newLineNum))
      currentFile.diff.linesAdded += 1
      newLineNum += 1
    elif rawLine.startsWith("-"):
      let content = rawLine[1 .. ^1]
      currentHunk.lines.add(DeepReviewHunkLine(
        `type`: cstring"removed",
        content: cstring(content),
        oldLine: oldLineNum,
        newLine: 0))
      currentFile.diff.linesRemoved += 1
      oldLineNum += 1
    elif rawLine.startsWith(" ") or rawLine.len == 0:
      # Context line (starts with space) or empty line within a hunk.
      let content = if rawLine.len > 0: rawLine[1 .. ^1] else: ""
      currentHunk.lines.add(DeepReviewHunkLine(
        `type`: cstring"context",
        content: cstring(content),
        oldLine: oldLineNum,
        newLine: newLineNum))
      oldLineNum += 1
      newLineNum += 1

  # Flush the last hunk and file.
  if not currentHunk.isNil and not currentFile.isNil:
    currentFile.diff.hunks.add(currentHunk)
  if not currentFile.isNil:
    result.add(currentFile)
