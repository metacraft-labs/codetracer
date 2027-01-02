## vcs_panel_reload_test.nim
##
## THE VCS PANEL'S RELOAD NEVER WAITS FOR GIT.
##
## When the desktop VCS panel's change check (`git_cli.requestRefreshCheck`)
## finds that the repository moved, the panel reloads: the branch, the
## working tree, the branch list, the first page of commits and the files of
## every expanded commit. Each of those used to be a `gitExec` — node's
## `execFileSync` on the renderer's main thread — so the window froze once
## per git process on every tick on which the repository moved (codetracer-pm
## issue `2026-10-23-vcs-reload-after-a-detected-change-runs-git-synchronously`).
## The reload now goes through `ui/vcs_reload` (`readPanelReload`,
## `panelStateOf`, `applyPanelState`, `requestPanelReload`) over
## `git_cli.gitReadLater` and the process facade's `runLater`. VCS-Panel.md,
## "An auto-refresh never stalls the window", is what this suite holds them
## to.
##
## ## The claims
##
##   1. **The reads answer later, and the loop runs meanwhile.**
##      `readPanelReload`'s `done` has not run when the call returns, a
##      `setImmediate` scheduled right after it runs first, and with a git
##      that takes 0.2 s per call an interval timer keeps ticking until it
##      answers — for about one git call per ROUND (the reads of a round run
##      side by side), not one per read. The Electron process facade's
##      `runLater` and `git_cli.gitReadLater` are held to the same, and to
##      reporting what the child did.
##   2. **The gathered state is the synchronous load's.** For a clean,
##      modified, staged, untracked, conflicted and detached repository, one
##      with several branches and commits, one with an expanded commit, one
##      with no commits, a directory outside any repository and a git missing
##      from `PATH`, the reads equal what `gitExec` answers for the same
##      commands, the state built from them equals the state built from the
##      reads the synchronous reload made (the same commands, made only when
##      that reload made them), and both write the same values into a panel.
##      Literal expectations anchor the parsing to the repository.
##   3. **Apply is atomic; stale answers are discarded; nothing starves.** The
##      panel shows what it showed until every read has answered — also
##      between the two rounds — and then changes in one call. Requests during
##      a reload produce exactly one more reload, after the one in flight is
##      applied, so requests that keep arriving faster than a reload answers
##      still let the panel move; an answer read for a working directory or an
##      expanded set the panel no longer shows is discarded and read again; one that arrives after the session became
##      folderless is discarded and not read again; one the caller released
##      (`releaseInFlight`, because it wrote the panel's state itself) is
##      discarded with the follow-up queued before the release, while a
##      request made after it still runs.
##   4. **A folderless session runs no git**, including the follow-up queued
##      during a reload (VCS-Panel.md, "A session with no project folder"). A
##      `git` wrapper that logs each invocation counts what ran.
##   5. **The panel reloads through this path.** `ui/vcs.nim`'s
##      `refreshVCSData` calls `requestPanelReload` and runs no `gitExec`
##      itself — a source contract, because `ui/vcs.nim` needs a whole window
##      session to run (GoldenLayout, the isonim web renderer).
##   6. **A later page goes to the panel on screen.** The pane's ViewModel
##      outlives its component: a layout reset makes a new one under the same
##      id. A page asked for after that is read in the new panel's directory
##      and lands in its list, continuing the graph; the old panel is not
##      touched. A page in flight when the panel is replaced lands in neither,
##      and paging goes on.
##
## ## What is real, and the stand-ins
##
## REAL: `ui/vcs_reload` and `ui/git_cli` as the renderer runs them, the
## Electron renderer's process and VCS facades
## (`host/desktop_electron.electronProcess` / `electronVcs`: node's
## `child_process.spawn` for `runLater`, `execFileSync` for `run`, which the
## synchronous reference reads through), `git` itself over repositories this
## suite creates, and a real `VCSComponent` written by `applyPanelState`.
##
## THE WIRING: under node `newDesktopElectronPlatform` finds no
## `require('electron')` and installs the web profile, which cannot run
## programs, so every read would answer "" without running git. The suite
## installs a platform with the Electron desktop profile and the Electron
## process and VCS facades — what the shipped window installs for those
## fields — with every other facade refusing.
##
## THE STAND-INS are two `git` wrappers: a `/bin/sh` script that sleeps 0.2 s
## and then `exec`s the real git with the same arguments, so "the loop ran
## while git did" is a certainty rather than a race; and one that appends a
## line per invocation to a log before `exec`ing it, so "no git ran" is
## counted rather than inferred. Neither changes what git answers.
##
## Claim 3's and 4's target and folderless procs are the suite's own
## closures over variables: they are the inputs `requestPanelReload` reads,
## and the panel's (`VCSComponent.getWorkingDirectory`,
## `selectedCommitIndices`, `hasNoProjectFolder`) need a window session.
##
## Every path is under one `mkdtemp` directory, git's global and system
## configuration are pointed at a file that does not exist, and the directory
## is removed at the end.
##
## Lane: `renderer-dom` — the browser target (`nim js -d:ctRenderer`, no
## `-d:nodejs`), run by `jsdom-run.mjs`, which loads the suite with node's
## `require`, so `child_process` is reachable. Without `-d:nodejs`
## `std/unittest` cannot set the exit status, so this suite sets it.

import std/[asyncjs, jsffi, strutils]

import ../viewmodel/platform/platform
import ../viewmodel/host/electron_profile
import ../viewmodel/host/desktop_electron
from ../platform_host import ctPlatform
import ../lib/jslib
import ../types
import ../ui/git_cli
import ../ui/vcs_reload
import ../ui/vcs_commit_pages
import ../viewmodel/page_lifetime
import ../viewmodel/viewmodels/vcs_vm
from isonim/core/signals import val
from isonim/core/computation import val
import ../../common/git_args

const RunsPerReload = 9
  ## The reload's six reads, and the three questions that go before `status`
  ## (`common/git_own_settings`).

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc nodeRequire(module: cstring): JsObject {.importjs: "require(#)".}
proc setEnv(name, value: cstring) {.importjs: "process.env[#] = #".}
proc getEnv(name: cstring): cstring {.importjs: "(process.env[#] || '')".}
proc setImmediate(callback: proc()) {.importjs: "setImmediate(#)".}
proc setInterval(callback: proc(); ms: int): JsObject {.importjs: "setInterval(#, #)".}
proc clearInterval(handle: JsObject) {.importjs: "clearInterval(#)".}
proc execGitRaw(args: seq[cstring]; cwd: cstring): cstring
  {.importjs: "require('child_process').execFileSync('git', #, {cwd: #, encoding: 'utf8'})".}
proc spawnGitStatus(args: seq[cstring]; cwd: cstring): int
  {.importjs: "(require('child_process').spawnSync('git', #, {cwd: #}).status)".}

let nodeFs = nodeRequire("fs")
let nodeOs = nodeRequire("os")

let workspace = $(nodeFs.mkdtempSync(
  cstring($(nodeOs.tmpdir().to(cstring)) & "/ct-vcs-panel-reload-")).to(cstring))

setEnv(cstring"GIT_CONFIG_GLOBAL", cstring(workspace & "/absent-gitconfig"))
setEnv(cstring"GIT_CONFIG_SYSTEM", cstring(workspace & "/absent-gitconfig"))
setEnv(cstring"GIT_CONFIG_NOSYSTEM", cstring"1")
setEnv(cstring"GIT_CEILING_DIRECTORIES", cstring(workspace))
for role in ["AUTHOR", "COMMITTER"]:
  setEnv(cstring("GIT_" & role & "_NAME"), cstring"VCS Reload Test")
  setEnv(cstring("GIT_" & role & "_EMAIL"), cstring"reload@test.invalid")
  # Years in the past: the commit page carries a relative date (`%cr`), and
  # for commits made seconds ago two reads a second apart would differ
  # ("1 second ago" / "2 seconds ago") without anything having moved.
  setEnv(cstring("GIT_" & role & "_DATE"), cstring"2020-01-01T00:00:00Z")

let profile = electronDesktopProfile(false)

block:
  var desktop = newPlatform(profile)
  desktop.process = electronProcess(profile)
  desktop.vcs = electronVcs(profile)
  installPlatform(desktop)

proc git(cwd: string; args: varargs[string]): string =
  var jsArgs: seq[cstring] = @[]
  for a in args: jsArgs.add cstring(a)
  result = $execGitRaw(jsArgs, cstring(cwd))
  result.stripLineEnd()

proc gitMayFail(cwd: string; args: varargs[string]): int =
  var jsArgs: seq[cstring] = @[]
  for a in args: jsArgs.add cstring(a)
  spawnGitStatus(jsArgs, cstring(cwd))

proc writeText(path, text: string) =
  discard nodeFs.writeFileSync(cstring(path), cstring(text))

proc makeDir(path: string) =
  discard nodeFs.mkdirSync(cstring(path), js{recursive: true})

proc newRepository(name: string): string =
  result = workspace & "/" & name
  makeDir(result)
  discard git(result, "-c", "init.defaultBranch=main", "init", "-q", ".")

proc commitAll(repo, subject: string) =
  discard git(repo, "add", "-A")
  discard git(repo, "commit", "-q", "-m", subject)

proc pause(ms: int): Future[void] =
  newPromise(proc(resolve: proc()) =
    discard nodeRequire("timers").setTimeout(resolve, ms))

proc realGit(): string =
  let which = nodeRequire("child_process").execFileSync(
    cstring"/bin/sh", @[cstring"-c", cstring"command -v git"],
    js{encoding: cstring"utf8"}).to(cstring)
  ($which).strip()

proc wrapperBin(name, body: string): string =
  ## A directory holding one executable `git` with `body` as its script.
  result = workspace & "/" & name
  makeDir(result)
  writeText(result & "/git", "#!/bin/sh\n" & body)
  discard nodeFs.chmodSync(cstring(result & "/git"), 0o755)

# ---------------------------------------------------------------------------
# Observing one `readPanelReload`
# ---------------------------------------------------------------------------

type
  Gathered = ref object
    reads: VcsReloadReads
    answeredInline: bool
      ## `done` ran before `readPanelReload` returned.
    immediateFirst: bool
      ## A `setImmediate` scheduled right after the call ran before `done`.
    ticks: int
      ## 5 ms interval ticks before `done` ran.

proc gather(target: VcsReloadTarget): Future[Gathered] =
  let g = Gathered()
  var answered = false
  var immediateRan = false
  var timer: JsObject = nil
  var resolveIt: proc(value: Gathered) = nil
  readPanelReload(target, proc(reads: VcsReloadReads) =
    answered = true
    g.reads = reads
    g.immediateFirst = immediateRan
    if not timer.isNil: clearInterval(timer)
    if not resolveIt.isNil: resolveIt(g))
  g.answeredInline = answered
  if answered:
    return newPromise(proc(resolve: proc(value: Gathered)) = resolve(g))
  setImmediate(proc() = immediateRan = true)
  timer = setInterval(proc() = (inc g.ticks), 5)
  newPromise(proc(resolve: proc(value: Gathered)) = resolveIt = resolve)

proc targetFor(repo: string; expanded: seq[int] = @[]): VcsReloadTarget =
  VcsReloadTarget(workingDirectory: repo, expanded: expanded)

proc syncReloadReads(target: VcsReloadTarget): VcsReloadReads =
  ## The reads the synchronous reload made, through `gitExec`, in its order
  ## and only when it made them: nothing after a "not a work tree", HEAD's
  ## short id only on a detached HEAD, a commit's `--name-status` only when
  ## its `--numstat` named no file. The reference claim 2 compares with.
  let cwd = cstring(target.workingDirectory)
  result.target = target
  result.insideWorkTree = gitExec(insideWorkTreeArgs(), cwd)
  if result.insideWorkTree != cstring"true":
    return
  result.currentBranch = gitExec(currentBranchArgs(), cwd)
  if result.currentBranch.len == 0:
    result.shortHead = gitExec(shortHeadArgs(), cwd)
  result.workingTree = gitExec(workingTreeArgs(), cwd)
  result.branches = gitExec(branchListArgs(), cwd)
  result.commitPage = gitExec(commitPageArgs(0), cwd)
  let page = commitPageOf(result.commitPage)
  for index in target.expanded:
    if index < 0 or index >= page.len:
      continue
    var read = VcsCommitFilesRead(index: index)
    read.numstat = gitExec(commitNumstatArgs(page[index].hash), cwd)
    if numstatFilesOf(read.numstat).len == 0:
      read.nameStatus = gitExec(commitNameStatusArgs(page[index].hash), cwd)
    result.commitFiles.add read

proc everyReadNow(target: VcsReloadTarget): VcsReloadReads =
  ## Every command `readPanelReload` issues, through `gitExec`: what its
  ## answers must equal read by read.
  let cwd = cstring(target.workingDirectory)
  result.target = target
  result.insideWorkTree = gitExec(insideWorkTreeArgs(), cwd)
  result.currentBranch = gitExec(currentBranchArgs(), cwd)
  result.shortHead = gitExec(shortHeadArgs(), cwd)
  result.workingTree = gitExec(workingTreeArgs(), cwd)
  result.branches = gitExec(branchListArgs(), cwd)
  result.commitPage = gitExec(commitPageArgs(0), cwd)
  if result.insideWorkTree != cstring"true":
    return
  let page = commitPageOf(result.commitPage)
  for index in target.expanded:
    if index >= 0 and index < page.len:
      result.commitFiles.add VcsCommitFilesRead(index: index,
        numstat: gitExec(commitNumstatArgs(page[index].hash), cwd),
        nameStatus: gitExec(commitNameStatusArgs(page[index].hash), cwd))

proc panelOf(state: VcsPanelState): VCSComponent =
  result = VCSComponent()
  result.commitFilesCache = JsAssoc[int, seq[VCSChangedFile]]{}
  result.applyPanelState(state)

proc samePanel(a, b: VCSComponent): bool =
  ## Every field `applyPanelState` writes.
  if a.isGitRepo != b.isGitRepo or a.errorMessage != b.errorMessage or
     a.currentBranch != b.currentBranch or
     a.workingTreeChanges != b.workingTreeChanges or a.branches != b.branches or
     a.commits != b.commits or
     a.allCommitsLoaded != b.allCommitsLoaded or a.changedFiles != b.changedFiles:
    return false
  for index in 0 ..< 60:
    if a.commitFilesCache.hasKey(index) != b.commitFilesCache.hasKey(index):
      return false
    if a.commitFilesCache.hasKey(index) and
       a.commitFilesCache[index] != b.commitFilesCache[index]:
      return false
  true

proc equivalent(label: string; target: VcsReloadTarget): Future[VcsPanelState] {.async.} =
  ## Claim 2 for one repository state: three checks, and the state.
  let gathered = await gather(target)
  ck gathered.reads == everyReadNow(target),
     label & ": every read answers what gitExec answers for it"
  let state = panelStateOf(gathered.reads)
  let reference = panelStateOf(syncReloadReads(target))
  ck state == reference,
     label & ": the state is the synchronous reload's"
  ck samePanel(panelOf(state), panelOf(reference)),
     label & ": both write the same values into a panel"
  return state

proc fileNamed(files: seq[VCSChangedFile]; name: string): VCSChangedFile =
  for file in files:
    if file.filename == cstring(name): return file
  VCSChangedFile()

proc runCases() {.async.} =
  echo "[Suite] ui/vcs_reload's reload never waits for git"

  let repo = newRepository("repo")
  writeText(repo & "/a.txt", "alpha\n")
  commitAll(repo, "first")
  writeText(repo & "/b.txt", "beta\n")
  commitAll(repo, "second")
  writeText(repo & "/a.txt", "alpha\nmore\n")
  writeText(repo & "/c.txt", "gamma\n")
  commitAll(repo, "third")
  discard git(repo, "branch", "feature")
  discard git(repo, "branch", "zeta")
  let gitPath = realGit()

  # -- claim 1 ----------------------------------------------------------
  let clean = await gather(targetFor(repo))
  ck not clean.answeredInline, "done is not called before readPanelReload returns"
  ck clean.immediateFirst, "a setImmediate scheduled after the call runs first"

  block:
    var inline = true
    var output = cstring"unset"
    gitReadLater(currentBranchArgs(), cstring(repo), proc(o: cstring) =
      output = o)
    inline = output != cstring"unset"
    ck not inline, "gitReadLater: the answer is not delivered before it returns"
    for _ in 0 ..< 200:
      if output != cstring"unset": break
      await pause(10)
    ck output == gitExec(currentBranchArgs(), cstring(repo)) and output == cstring"main",
       "gitReadLater: it answers what gitExec answers (" & $output & ")"

  block:
    let process = ctPlatform().process
    var settled = false
    var outcome: PlatformOutcome[ProcessRunResult]
    let future = process.runLater(ProcessSpec(
      command: "git", args: @["rev-parse", "--verify", "--quiet", "no-such-ref"],
      workingDir: repo))
    future.onComplete(
      proc(o: PlatformOutcome[ProcessRunResult]) =
        settled = true
        outcome = o,
      proc(message: string) = settled = true)
    drainPlatformCallbacks()
    ck not settled, "process.runLater: not settled when it returns"
    for _ in 0 ..< 200:
      if settled: break
      await pause(10)
    ck settled and outcome.ok and outcome.value.exit.exitCode == 1 and
       not outcome.value.exit.succeededExit,
       "process.runLater: a command that exits 1 reports exit 1"
    var missing = false
    var missingKind = pkNone
    process.runLater(ProcessSpec(command: workspace & "/no-such-program")).onComplete(
      proc(o: PlatformOutcome[ProcessRunResult]) =
        missing = true
        if not o.ok: missingKind = o.error.kind,
      proc(message: string) = missing = true)
    for _ in 0 ..< 200:
      if missing: break
      await pause(10)
    ck missingKind == pkFailed, "process.runLater: a program that cannot be launched is pkFailed"
    var stdinKind = pkNone
    process.runLater(ProcessSpec(command: "git", stdinText: "x")).onComplete(
      proc(o: PlatformOutcome[ProcessRunResult]) =
        if not o.ok: stdinKind = o.error.kind,
      proc(message: string) = discard)
    drainPlatformCallbacks()
    ck stdinKind == pkNotSupported, "process.runLater: stdin text is refused, not dropped"

  block:
    # Whether the reads run side by side, observed in the order git started
    # and finished, not in timer ticks, which a busy host thins out. Each
    # wrapped git logs "s" when it starts, waits until every read of its
    # round has started (the round sizes are in `rounds`; at most 5 s),
    # then logs "e" and runs. Reads issued side by side therefore log all
    # of a round's starts before any of its ends, however slow the host;
    # reads made one after the other log "se" pairs, each after a 5 s wait.
    # The three short questions before `status` are not reads of a round:
    # they run straight through and log nothing.
    let gate = workspace & "/slow-gate"
    makeDir(gate)
    # Its own directory: the slow-bin a later block puts on PATH is the
    # plain 0.2 s wrapper, which this gate must not replace.
    discard wrapperBin("slow-bin",
      # The three short questions before `status` are not slowed down.
      "case \" $* \" in *\" --show-object-format \"*|*\" --get-regexp \"*|*\" for-each-ref \"*) ;; *) sleep 0.2 ;; esac\nexec '" & gitPath & "' \"$@\"\n")
    let orderBin = wrapperBin("order-bin",
      "case \" $* \" in *\" --show-object-format \"*|*\" --get-regexp \"*|*\" for-each-ref \"*) exec '" & gitPath & "' \"$@\" ;; esac\n" &
      "log='" & gate & "/log'\n" &
      "echo s >> \"$log\"\n" &
      "n=$(grep -c s \"$log\")\n" &
      "for b in $(cat '" & gate & "/rounds'); do [ \"$n\" -le \"$b\" ] && break; done\n" &
      "i=0\n" &
      "while [ \"$(grep -c s \"$log\")\" -lt \"$b\" ] && [ $i -lt 100 ]; do sleep 0.05; i=$((i+1)); done\n" &
      "echo e >> \"$log\"\n" &
      "exec '" & gitPath & "' \"$@\"\n")
    proc order(): string =
      for c in $nodeFs.readFileSync(cstring(gate & "/log"), cstring"utf8").to(cstring):
        if c in {'s', 'e'}: result.add c
    let savedPath = $getEnv(cstring"PATH")
    setEnv(cstring"PATH", cstring(orderBin & ":" & savedPath))
    writeText(gate & "/rounds", "6\n")
    writeText(gate & "/log", "")
    let slow = await gather(targetFor(repo))
    let slowOrder = order()
    writeText(gate & "/rounds", "6 8\n")
    writeText(gate & "/log", "")
    let slowExpanded = await gather(targetFor(repo, @[0]))
    let expandedOrder = order()
    setEnv(cstring"PATH", cstring(savedPath))
    ck not slow.answeredInline and slow.ticks >= 1,
       "a slow git: the event loop ran while the reload read (" & $slow.ticks & " ticks)"
    ck slowOrder == "ssssss" & "eeeeee",
       "a slow git: the six reads of the first round ran side by side (" &
       slowOrder & ")"
    # An expanded commit adds one round, issued once the first has answered.
    ck expandedOrder == "ssssss" & "eeeeee" & "ss" & "ee",
       "a slow git, one commit expanded: two rounds, not eight reads in turn (" &
       expandedOrder & ")"
    ck slow.reads == clean.reads, "a slow git: the same answers"

  # -- claim 2 ----------------------------------------------------------
  let cleanState = await equivalent("clean", targetFor(repo))
  ck cleanState.isGitRepo and cleanState.currentBranch == cstring"main" and
     cleanState.workingTreeChanges.len == 0,
     "clean: a repository on main with no changes"
  ck cleanState.branches == @[cstring"feature", cstring"main", cstring"zeta"],
     "several branches: all of them, in git's order"
  ck cleanState.commitPage.len == 3 and
     cleanState.commitPage[0].message == cstring"third" and
     cleanState.commitPage[2].message == cstring"first" and
     cleanState.commitPage[0].fullHash == cstring(git(repo, "rev-parse", "HEAD")) and
     cleanState.commitPage[0].parents == @[cstring(git(repo, "rev-parse", "HEAD~1"))] and
     cleanState.commitPage[2].parents.len == 0 and
     cleanState.commitPage[0].author == cstring"VCS Reload Test",
     "commits: newest first, with ids, parents and authors"

  block:
    let state = await equivalent("an expanded commit", targetFor(repo, @[0, 2, 7]))
    ck state.commitFiles.len == 2 and state.commitFiles[0].index == 0 and
       state.commitFiles[1].index == 2,
       "an expanded commit: the files of each index the page reaches, and no other"
    let third = if state.commitFiles.len > 0: state.commitFiles[0].files else: @[]
    ck fileNamed(third, "a.txt").additions == 1 and
       fileNamed(third, "a.txt").status == cstring"A" and
       fileNamed(third, "c.txt").status == cstring"A" and third.len == 2,
       "an expanded commit: its changed files with their line counts"
    ck third == commitFilesNow(cstring(repo), cleanState.commitPage[0].hash),
       "an expanded commit: the same files the user's expand reads (commitFilesNow)"

  writeText(repo & "/a.txt", "alpha, edited\n")
  let modified = await equivalent("modified", targetFor(repo))
  ck fileNamed(modified.workingTreeChanges, "a.txt").status == cstring"M",
     "modified: the file, as M"

  discard git(repo, "add", "a.txt")
  writeText(repo & "/new.txt", "new\n")
  discard git(repo, "add", "new.txt")
  let staged = await equivalent("staged", targetFor(repo))
  ck fileNamed(staged.workingTreeChanges, "new.txt").status == cstring"A" and
     fileNamed(staged.workingTreeChanges, "a.txt").status == cstring"M",
     "staged: an added file as A, a staged edit as M"

  writeText(repo & "/loose.txt", "loose\n")
  let untracked = await equivalent("untracked", targetFor(repo))
  ck fileNamed(untracked.workingTreeChanges, "loose.txt").status == cstring"?",
     "untracked: the file, as ?"
  discard git(repo, "reset", "-q", "--hard")
  discard git(repo, "clean", "-q", "-f")

  block:
    let conflict = newRepository("conflict")
    writeText(conflict & "/c.txt", "base\n")
    commitAll(conflict, "base")
    discard git(conflict, "checkout", "-q", "-b", "other")
    writeText(conflict & "/c.txt", "other side\n")
    commitAll(conflict, "other")
    discard git(conflict, "checkout", "-q", "main")
    writeText(conflict & "/c.txt", "main side\n")
    commitAll(conflict, "main")
    ck gitMayFail(conflict, "merge", "-q", "other") != 0,
       "control: the merge stops on a conflict"
    let state = await equivalent("conflicted", targetFor(conflict))
    ck fileNamed(state.workingTreeChanges, "c.txt").status == cstring"U",
       "conflicted: the unmerged path, as U"

  block:
    discard git(repo, "checkout", "-q", "--detach", "HEAD~1")
    let state = await equivalent("detached", targetFor(repo))
    ck state.currentBranch == cstring(git(repo, "rev-parse", "--short", "HEAD")),
       "detached: named by HEAD's short id"
    discard git(repo, "checkout", "-q", "main")

  block:
    let unborn = newRepository("unborn")
    writeText(unborn & "/u.txt", "u\n")
    let state = await equivalent("no commits yet", targetFor(unborn, @[0]))
    ck state.isGitRepo and state.currentBranch == cstring"main" and
       state.commitPage.len == 0 and state.commitFiles.len == 0 and
       fileNamed(state.workingTreeChanges, "u.txt").status == cstring"?",
       "no commits yet: a repository, its branch, its files, no commits"

  let outside = workspace & "/not-a-repository"
  makeDir(outside)
  block:
    let state = await equivalent("outside a repository", targetFor(outside))
    ck not state.isGitRepo and state.errorMessage == cstring(NotAGitRepositoryText),
       "outside a repository: not a git repository"

  block:
    let savedPath = $getEnv(cstring"PATH")
    let emptyBin = workspace & "/empty-bin"
    makeDir(emptyBin)
    setEnv(cstring"PATH", cstring(emptyBin))
    let gathered = await gather(targetFor(repo, @[0]))
    let reference = syncReloadReads(targetFor(repo, @[0]))
    setEnv(cstring"PATH", cstring(savedPath))
    let state = panelStateOf(gathered.reads)
    ck state == panelStateOf(reference) and not state.isGitRepo and
       state.errorMessage == cstring(NotAGitRepositoryText),
       "git missing from PATH: the synchronous reload's answer, not a git repository"

  # -- claim 3 ----------------------------------------------------------
  let other = newRepository("other")
  writeText(other & "/o.txt", "o\n")
  commitAll(other, "other's only commit")
  let countingBin = wrapperBin("counting-bin",
    "echo \"$1\" >> '" & workspace & "/git-invocations.log'\n" &
    "exec '" & gitPath & "' \"$@\"\n")
  let invocations = workspace & "/git-invocations.log"
  proc invoked(): int =
    if not nodeFs.existsSync(cstring(invocations)).to(bool): return 0
    let text = $(nodeFs.readFileSync(cstring(invocations), cstring"utf8").to(cstring))
    text.splitLines().len - 1
  proc resetInvocations() =
    if nodeFs.existsSync(cstring(invocations)).to(bool):
      discard nodeFs.rmSync(cstring(invocations))

  var cwd = repo
  var expanded: seq[int] = @[]
  var folderless = false
  var applied: seq[VcsReloadReads] = @[]
  let reload = VcsPanelReload()
  let tgt = proc(): VcsReloadTarget = targetFor(cwd, expanded)
  let fl = proc(): bool = folderless
  let panel = panelOf(cleanState)
  let apply = proc(reads: VcsReloadReads) =
    applied.add reads
    panel.applyPanelState(panelStateOf(reads))
  proc settle(): Future[void] {.async.} =
    for _ in 0 ..< 400:
      if not reload.inFlight and not reload.followUp: break
      await pause(10)
    await pause(50)

  let savedPath = $getEnv(cstring"PATH")
  block:
    # Atomic: with a slow git and one commit expanded, the panel is sampled
    # after the first round answered and before the second did.
    let slowBin = workspace & "/slow-bin"
    setEnv(cstring"PATH", cstring(slowBin & ":" & savedPath))
    discard git(repo, "checkout", "-q", "feature")
    writeText(repo & "/a.txt", "alpha, moved\n")
    expanded = @[0]
    requestPanelReload(reload, tgt, fl, apply)
    ck reload.inFlight and applied.len == 0 and
       panel.currentBranch == cstring"main" and panel.workingTreeChanges.len == 0,
       "a reload in flight: the panel shows what it showed"
    await pause(300)
    ck applied.len == 0 and panel.currentBranch == cstring"main" and
       panel.workingTreeChanges.len == 0 and not panel.commitFilesCache.hasKey(0),
       "between the two rounds: still nothing of the new state"
    await settle()
    setEnv(cstring"PATH", cstring(savedPath))
    ck applied.len == 1 and panel.currentBranch == cstring"feature" and
       fileNamed(panel.workingTreeChanges, "a.txt").status == cstring"M" and
       panel.commitFilesCache.hasKey(0),
       "when every read has answered: all of the new state, in one apply"
    discard git(repo, "checkout", "-q", "--", "a.txt")
    discard git(repo, "checkout", "-q", "main")
    expanded = @[]

  block:
    # NO STARVATION: requests that keep arriving faster than a reload
    # answers — a change check every 5 s against a repository that is
    # slower to reload than that — still let the panel move. With a 0.2 s git
    # a reload takes ~0.2 s, and a request arrives every 50 ms for 1.5 s, so
    # every reload has a newer request queued when it answers. Discarding a
    # superseded reload would apply nothing until the requests stopped.
    let slowBin = workspace & "/slow-bin"
    setEnv(cstring"PATH", cstring(slowBin & ":" & savedPath))
    applied = @[]
    # Counted by what the panel did, not by a wall clock: an apply made while a
    # newer request was already queued behind it (`followUp`) is exactly the
    # superseded reload that starvation would have discarded. The stream runs
    # until two such applies happened, or 60 s. A loaded host makes each reload
    # slower and the stream longer; it cannot make the property false. (It did
    # make the old fixed 1.5 s window false: under load one reload took longer
    # than the window and the case counted 0 or 1 applies, with nothing wrong.)
    var appliedWithNewerQueued = 0
    let streamApply = proc(reads: VcsReloadReads) =
      if reload.followUp: inc appliedWithNewerQueued
      apply(reads)
    requestPanelReload(reload, tgt, fl, streamApply)
    let stream = setInterval(proc() =
      requestPanelReload(reload, tgt, fl, streamApply), 50)
    for _ in 0 ..< 1200:
      if appliedWithNewerQueued >= 2: break
      await pause(50)
    clearInterval(stream)
    await settle()
    setEnv(cstring"PATH", cstring(savedPath))
    ck appliedWithNewerQueued >= 2,
       "requests arriving faster than a reload answers do not starve the panel (" &
       $appliedWithNewerQueued & " applies made with a newer request queued)"

  setEnv(cstring"PATH", cstring(countingBin & ":" & savedPath))
  block:
    resetInvocations()
    applied = @[]
    requestPanelReload(reload, tgt, fl, apply)
    requestPanelReload(reload, tgt, fl, apply)
    requestPanelReload(reload, tgt, fl, apply)
    requestPanelReload(reload, tgt, fl, apply)
    ck reload.inFlight and reload.followUp and applied.len == 0,
       "three requests during a reload are queued, not run"
    await settle()
    ck applied.len == 2 and invoked() == 2 * RunsPerReload and
       applied[0].target == applied[1].target,
       "they make exactly one more reload, and the superseded one is applied first (" &
       $applied.len & " applies, " & $invoked() & " git runs)"

  block:
    resetInvocations()
    applied = @[]
    requestPanelReload(reload, tgt, fl, apply)
    cwd = other
    await settle()
    ck applied.len == 1 and applied[0].target.workingDirectory == other and
       invoked() == 2 * RunsPerReload and panel.currentBranch == cstring"main" and
       panel.commits.len == 1,
       "an answer for a directory the panel left is discarded and read again"
    cwd = repo

  block:
    resetInvocations()
    applied = @[]
    requestPanelReload(reload, tgt, fl, apply)
    expanded = @[1]
    await settle()
    ck applied.len == 1 and applied[0].target.expanded == @[1] and
       panel.commitFilesCache.hasKey(1) and not panel.commitFilesCache.hasKey(0),
       "an answer for an expanded set the panel no longer shows is discarded and read again"
    expanded = @[]

  block:
    resetInvocations()
    applied = @[]
    requestPanelReload(reload, tgt, fl, apply)
    folderless = true
    await settle()
    ck applied.len == 0 and invoked() == RunsPerReload,
       "an answer after the session became folderless is discarded, not read again (" &
       $invoked() & " git runs)"
    folderless = false

  block:
    # RELEASED: the caller wrote the panel's state itself while a reload read
    # (`agentic_session_launcher.syncVcs`, through
    # `VCSComponent.adoptExternalState`). Neither that reload's answer nor a
    # follow-up queued before the release replaces it.
    resetInvocations()
    applied = @[]
    requestPanelReload(reload, tgt, fl, apply)
    requestPanelReload(reload, tgt, fl, apply)
    reload.releaseInFlight()
    await settle()
    ck applied.len == 0 and invoked() == RunsPerReload and not reload.inFlight and
       not reload.followUp and not reload.released,
       "a released reload is not applied and its queued follow-up does not run (" &
       $invoked() & " git runs)"

    # A request made after the release is a new one: it follows the released
    # reload and is applied.
    resetInvocations()
    applied = @[]
    requestPanelReload(reload, tgt, fl, apply)
    reload.releaseInFlight()
    requestPanelReload(reload, tgt, fl, apply)
    await settle()
    ck applied.len == 1 and invoked() == 2 * RunsPerReload,
       "a request after the release reads again and is applied (" &
       $applied.len & " applies, " & $invoked() & " git runs)"

    # With nothing in flight the release changes nothing, and the next
    # reload is applied as usual; a panel that never loaded has no reload.
    resetInvocations()
    applied = @[]
    reload.releaseInFlight()
    VcsPanelReload(nil).releaseInFlight()
    requestPanelReload(reload, tgt, fl, apply)
    await settle()
    ck applied.len == 1 and invoked() == RunsPerReload and not reload.released,
       "a release with nothing in flight is a no-op"

  # -- claim 4 ----------------------------------------------------------
  block:
    resetInvocations()
    applied = @[]
    folderless = true
    requestPanelReload(reload, tgt, fl, apply)
    ck not reload.inFlight and applied.len == 0,
       "folderless: the request starts nothing"
    await pause(100)
    ck invoked() == 0, "folderless: no git ran (" & $invoked() & " invocations)"

    resetInvocations()
    folderless = false
    requestPanelReload(reload, tgt, fl, apply)
    requestPanelReload(reload, tgt, fl, apply)
    folderless = true
    await settle()
    ck applied.len == 0 and invoked() == RunsPerReload and not reload.inFlight and
       not reload.followUp,
       "folderless before the follow-up: only the first reload's reads ran git (" &
       $invoked() & " invocations)"
    folderless = false
  setEnv(cstring"PATH", cstring(savedPath))

  # -- claim 6 ----------------------------------------------------------
  block:
    let history = newRepository("history")
    const Commits = 2 * CommitPageSize + 20
    for n in 1 .. Commits:
      discard git(history, "commit", "-q", "--allow-empty", "-m", "commit " & $n)
    let allHashes = git(history, "log", "--format=%H").splitLines
    let firstPage = panelStateOf(syncReloadReads(targetFor(history)))

    proc hashesOf(panel: VCSComponent): seq[string] =
      for commit in panel.commits: result.add $commit.fullHash

    const PanelId = 7
    let panels = JsAssoc[int, VCSComponent]{}
    let before = panelOf(firstPage)
    panels[PanelId] = before
    # Where the panel made first looks for its repository. After the reset it
    # is a directory outside any, so a page still read for that panel is empty.
    var beforeDirectory = cstring(history)
    let vm = createPageLived(proc(): VCSVM =
      createVCSVM(commitPagerOf(panels, PanelId, before,
        proc(panel: VCSComponent): cstring =
          if panel == before: beforeDirectory else: cstring(history))))

    proc show(panel: VCSComponent) =
      ## What `ui/vcs.syncLegacyVCSIntoVM` does with a panel's commits.
      panels[PanelId] = panel
      vm.setGitRepoState(panel.isGitRepo)
      vm.setCommits(commitRowsOf(panel.commits), newSeq[int](),
                    complete = panel.allCommitsLoaded)

    proc pageRead(): Future[void] {.async.} =
      for _ in 0 ..< 500:
        if not vm.loadingMore.val: break
        await pause(10)

    show(before)
    vm.loadMoreCommits()
    ck vm.loadingMore.val, "a later page: the read is in flight when the ask returns"
    await pageRead()
    ck allHashes.len == Commits and
       before.hashesOf == allHashes[0 ..< 2 * CommitPageSize] and
       vm.commits.val == commitRowsOf(before.commits),
       "a later page: the panel and its ViewModel hold two pages (" &
       $before.commits.len & ", " & $vm.commits.val.len & ")"

    # The layout is reset: a new component under the same id, the same VM.
    beforeDirectory = cstring(workspace)
    let after = panelOf(firstPage)
    show(after)
    vm.loadMoreCommits()
    await pageRead()
    ck after.hashesOf == allHashes[0 ..< 2 * CommitPageSize] and
       vm.commits.val == commitRowsOf(after.commits),
       "after a layout reset: the page lands in the new panel (" &
       $after.commits.len & ", " & $vm.commits.val.len & ")"
    ck before.hashesOf == allHashes[0 ..< 2 * CommitPageSize],
       "after a layout reset: the old panel is not touched"

    # Reset again while a page is read; the new panel has loaded nothing yet.
    vm.loadMoreCommits()
    let readingAtReset = vm.loadingMore.val
    let last = VCSComponent()
    show(last)
    await pageRead()
    ck readingAtReset and not vm.loadingMore.val and last.commits.len == 0 and
       after.commits.len == 2 * CommitPageSize and vm.commits.val.len == 0,
       "a reset while a page is read: the page lands in neither panel"
    last.applyPanelState(firstPage)
    show(last)
    for _ in 1 .. 2:
      vm.loadMoreCommits()
      await pageRead()
    ck last.hashesOf == allHashes and last.allCommitsLoaded and
       vm.historyComplete.val and vm.commits.val == commitRowsOf(last.commits),
       "a reset while a page is read: paging goes on to the end of the history (" &
       $last.commits.len & ")"

  block:
    # The window's wiring of claim 6: the registry the pager looks in is the
    # one a sync writes, before it asks for the ViewModel.
    let source = $(nodeFs.readFileSync(cstring"src/frontend/ui/vcs.nim",
                                       cstring"utf8").to(cstring))
    let start = source.find("proc syncLegacyVCSIntoVM*(self: VCSComponent) =")
    let rest = if start >= 0: source[start .. ^1] else: ""
    let registered = rest.find("vcsComponentRefs[data.tabScopedId(self)] = self")
    ck registered >= 0 and rest.find("ensureVCSVM(self)") > registered and
       "commitPagerOf(vcsComponentRefs, data.tabScopedId(self), self," in source,
       "ui/vcs registers the panel on screen where its pager looks"

  # -- claim 5 ----------------------------------------------------------
  block:
    let source = $(nodeFs.readFileSync(cstring"src/frontend/ui/vcs.nim",
                                       cstring"utf8").to(cstring))
    let start = source.find("proc refreshVCSData*")
    let rest = if start >= 0: source[start .. ^1] else: ""
    let stop = rest.find("\nproc ", 1)
    let body = if stop >= 0: rest[0 ..< stop] else: rest
    ck start >= 0 and "requestPanelReload(" in body and
       "gitExec(" notin body and "isGitRepository(" notin body and
       "loadCommits(" notin body,
       "ui/vcs.refreshVCSData reloads through requestPanelReload and runs no git itself"

  block:
    # The agentic launcher writes the panel's state itself; it gives up the
    # load in flight before it does, so no answer read from git replaces it.
    let source = $(nodeFs.readFileSync(
      cstring"src/frontend/ui/agentic_session_launcher.nim", cstring"utf8").to(cstring))
    let start = source.find("proc syncVcs(")
    let rest = if start >= 0: source[start .. ^1] else: ""
    let stop = rest.find("\nproc ", 1)
    let body = if stop >= 0: rest[0 ..< stop] else: rest
    let adopt = body.find("comp.adoptExternalState()")
    let firstWrite = body.find("comp.currentBranch =")
    ck start >= 0 and adopt >= 0 and firstWrite > adopt,
       "agentic_session_launcher.syncVcs releases the panel's load before writing it"

  block:
    # A git that is too old: the panel says so in the place of its content.
    forgetGitVersion()
    rememberGitVersion((code: 0, output: "git version 2.35.1\n"))
    let state = panelStateOf(VcsReloadReads())
    ck not state.isGitRepo and "needs git 2.36" in $state.errorMessage and
       "found git 2.35" in $state.errorMessage, "an old git is named in the panel"
    forgetGitVersion()
    ck $panelStateOf(VcsReloadReads()).errorMessage == NotAGitRepositoryText,
       "a folder without a repository is still named as before"

const ExpectedChecks = 80

proc main() {.async.} =
  try:
    await runCases()
  except:
    inc failedChecks
    echo "  [FAILED] the suite itself raised: ", getCurrentExceptionMsg()
  try:
    discard nodeFs.rmSync(cstring(workspace), js{recursive: true, force: true})
  except:
    discard
  echo "CHECKS: ", checks, " FAILED: ", failedChecks
  if checks != ExpectedChecks:
    inc failedChecks
    echo "  [FAILED] expected ", ExpectedChecks, " checks, ran ", checks
  if failedChecks > 0:
    {.emit: "process.exitCode = 1;".}

discard main()
