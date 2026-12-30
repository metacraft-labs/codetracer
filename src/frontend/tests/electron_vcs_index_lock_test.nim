## electron_vcs_index_lock_test.nim
##
## THE ELECTRON RENDERER'S VCS READS NEVER TAKE THE INDEX LOCK.
##
## The desktop's VCS panel re-reads the repository every few seconds through
## the Electron instantiation's facade (`host/desktop_electron.electronVcs`):
## `status`, and `diff` for the file the user is looking at. A plain
## `git status` or `git diff` refreshes the index's stat cache and writes the
## index back, which means creating `.git/index.lock` first. A window closed —
## or a GUI test harness tearing the app down — while git held that lock left
## it behind, and every later git command in the user's checkout failed with
## `Unable to create '.../.git/index.lock': File exists` (codetracer-pm issue
## `2026-10-21-gui-test-runs-leave-a-stale-git-index-lock-in-the-codetracer-checkout`).
## VCS-Panel.md, "Reading the repository never takes the index lock".
##
## ## The claim, and how it is observed
##
## Each read runs against a repository whose index has a STALE STAT CACHE:
## `tracked.txt` is committed, then its mtime is moved with its content
## unchanged. That is the state in which git refreshes and rewrites the index.
## git writes an index only by creating `index.lock` and renaming it over
## `index`, so the index's INODE changes exactly when the index was written —
## and a read that leaves the inode alone took no lock. No `index.lock` may be
## left either.
##
## Each read gets its own repository, so one read's refresh cannot hide
## another's write. Each repository then gets the CONTROL: a plain
## `git status`, which must rewrite the index. That proves the repository
## really was stale, so a pass cannot come from a fixture in which git had
## nothing to refresh.
##
## ## Why `electronVcs` is called directly
##
## As in `electron_vcs_content_id_async_test.nim`: under plain node
## `newDesktopElectronPlatform` finds no `require('electron')` and falls back
## to the web profile, so the facade the shipped window installs is reachable
## from a Nim lane only by name.
##
## ## What is real
##
## Everything: `git` itself over repositories this suite creates, node's
## `child_process`, the facade. Nothing is replaced. Every path is under one
## `mkdtemp` directory, git's global and system configuration are pointed at
## a file that does not exist, and the directory is removed at the end.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node.

import std/[asyncjs, jsffi, strutils]

import ../viewmodel/platform/outcome
import ../viewmodel/platform/vcs
import ../viewmodel/host/electron_profile
import ../viewmodel/host/desktop_electron
import ../../common/[git_args, git_args_testing]

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc nodeRequire(module: cstring): JsObject {.importjs: "require(#)".}
proc setEnv(name, value: cstring) {.importjs: "process.env[#] = #".}
proc execFileRaw(program: cstring; args: seq[cstring]; cwd: cstring): cstring
  {.importjs: "require('child_process').execFileSync(#, #, {cwd: #, encoding: 'utf8'})".}

let nodeFs = nodeRequire("fs")
let nodeOs = nodeRequire("os")

let workspace = $(nodeFs.mkdtempSync(
  cstring($(nodeOs.tmpdir().to(cstring)) & "/ct-electron-index-lock-")).to(cstring))

# A git that sees only this suite's repositories: no developer configuration
# (a `core.hooksPath`, commit signing, a default branch name) and no search
# upwards past the workspace into whatever repository /tmp sits in.
setEnv(cstring"GIT_CONFIG_GLOBAL", cstring(workspace & "/absent-gitconfig"))
setEnv(cstring"GIT_CONFIG_SYSTEM", cstring(workspace & "/absent-gitconfig"))
setEnv(cstring"GIT_CONFIG_NOSYSTEM", cstring"1")
proc unsetEnv(name: cstring) {.importjs: "delete process.env[#]".}
# NOT INHERITED: GIT_OPTIONAL_LOCKS. A caller that exports
# GIT_OPTIONAL_LOCKS=0 (agent shells and some CI runners do) turns off
# the index refresh in EVERY git this process starts, the control's
# plain `git status` included, so the control would fail and the reads
# would pass for the caller's reason rather than their own. The suite
# starts without it; the code under test must avoid the lock by itself.
unsetEnv(cstring"GIT_OPTIONAL_LOCKS")
setEnv(cstring"GIT_CEILING_DIRECTORIES", cstring(workspace))
for role in ["AUTHOR", "COMMITTER"]:
  setEnv(cstring("GIT_" & role & "_NAME"), cstring"Electron Index Lock Test")
  setEnv(cstring("GIT_" & role & "_EMAIL"), cstring"index-lock@test.invalid")

proc git(cwd: string; args: varargs[string]): string =
  ## The suite's own git, for setup and the control — plain, deliberately:
  ## the control has to be a git that DOES refresh the index.
  var jsArgs: seq[cstring] = @[]
  for a in args: jsArgs.add cstring(a)
  $execFileRaw(cstring"git", jsArgs, cstring(cwd))

proc staleStatRepository(name: string): string =
  result = workspace & "/" & name
  discard nodeFs.mkdirSync(cstring(result))
  discard git(result, "-c", "init.defaultBranch=main", "init", "-q", ".")
  discard nodeFs.writeFileSync(cstring(result & "/tracked.txt"), cstring"one\n")
  discard git(result, "add", "tracked.txt")
  discard git(result, "commit", "-q", "-m", "one")
  # 2001-09-09: years older than the index, so the entry's recorded stat no
  # longer matches and git must re-read the file to learn it is unchanged.
  discard nodeFs.utimesSync(cstring(result & "/tracked.txt"),
                            1_000_000_000, 1_000_000_000)

proc indexInode(repo: string): int =
  nodeFs.statSync(cstring(repo & "/.git/index")).ino.to(int)

proc lockLeft(repo: string): bool =
  nodeFs.existsSync(cstring(repo & "/.git/index.lock")).to(bool)

let facade = electronVcs(electronDesktopProfile(false))

proc settled[T](future: PlatformFuture[PlatformOutcome[T]]): Future[PlatformOutcome[T]] =
  ## `future`'s outcome, whenever it arrives. `status` settles on a later
  ## turn of the event loop — it runs git through `child_process.spawn`, so
  ## the pane's auto-refresh never stalls the window (VCS-Panel.md, "An
  ## auto-refresh never stalls the window") — and `awaitSync` would read it
  ## as a timeout; `diff` still settles at once. This waits for either,
  ## draining nim-everywhere's queue for the one that is already settled.
  result = newPromise(proc(resolve: proc(value: PlatformOutcome[T])) =
    future.onComplete(
      proc(value: PlatformOutcome[T]) = resolve(value),
      proc(message: string) =
        resolve(failed[T](pkTransport, "the future rejected", message)))
    drainPlatformCallbacks())

proc leavesTheIndexAlone(label: string;
                         read: proc(repo: string): Future[bool]): Future[void] {.async.} =
  let repo = staleStatRepository(label.replace(' ', '-'))
  let before = indexInode(repo)
  ck await read(repo), label & ": the read answers"
  ck indexInode(repo) == before, label & ": the index was not rewritten"
  ck not lockLeft(repo), label & ": no index.lock is left"
  # The control: a plain git in the same repository does rewrite it.
  discard git(repo, "status", "--porcelain")
  ck indexInode(repo) != before,
     label & ": control — a plain `git status` does rewrite this index"

proc repositoryWithSettings(name: string): string =
  ## A repository with helpers of its own (`common/git_args_testing`).
  result = workspace & "/" & name
  discard execFileRaw(cstring"sh", @[cstring"-c",
    cstring(RepositoryWithSettingsScript), cstring"sh", cstring(result)],
    cstring(workspace))

proc processPath(): cstring {.importjs: "(process.env.PATH)".}
proc setProcessPath(value: cstring) {.importjs: "(process.env.PATH = #)".}

proc startedIn(repo: string): bool =
  ## Whether git used a helper since this was last asked.
  result = nodeFs.existsSync(cstring(repo & "/" & SettingsMarker)).to(bool)
  discard nodeFs.rmSync(cstring(repo & "/" & SettingsMarker), js{force: true})

proc runCases() {.async.} =
  echo "[Suite] the Electron instantiation's VCS reads take no index lock"

  await leavesTheIndexAlone("status", proc(repo: string): Future[bool] {.async.} =
    let res = await settled(facade.status(repo))
    return res.ok and res.value.branch == "main" and res.value.changes.len == 0)

  await leavesTheIndexAlone("working tree diff", proc(repo: string): Future[bool] {.async.} =
    let res = await settled(facade.diff(repo, @[], false, 3))
    return res.ok and res.value.len == 0)

  await leavesTheIndexAlone("working tree diff of one path",
    proc(repo: string): Future[bool] {.async.} =
      let res = await settled(facade.diff(repo, @["tracked.txt"], false, 3))
      return res.ok and res.value.len == 0)

  # The same facade in a repository with helpers of its own.
  let repo = repositoryWithSettings("settings")
  let status = await settled(facade.status(repo))
  ck status.ok and status.value.changes.len == 1, "settings: status answers"
  let diff = await settled(facade.diff(repo, @[], false, 3))
  ck diff.ok and "+three" in diff.value, "settings: diff answers"
  let staged = await settled(facade.stage(repo, @["tracked.txt"]))
  ck staged.ok, "settings: staging works"
  let unstaged = await settled(facade.unstage(repo, @["tracked.txt"]))
  ck unstaged.ok, "settings: unstaging works"
  ck not startedIn(repo), "helpers: none was used"
  discard git(repo, "status", "--porcelain")
  ck startedIn(repo), "helpers: control, a plain `git status` uses one"

  # A commit runs the project's own pre-commit hook, as when typed by hand:
  # also one that clones.
  let hooked = staleStatRepository("hooked")
  discard nodeFs.writeFileSync(cstring(hooked & "/.git/hooks/pre-commit"),
    cstring("#!/bin/sh\ngit clone -q \"file://$PWD/.git\" .git/cloned && " &
            "touch .git/hook-ran\n"), js{mode: 493})
  discard nodeFs.writeFileSync(cstring(hooked & "/tracked.txt"), cstring("two\n"))
  let added = await settled(facade.stage(hooked, @["tracked.txt"]))
  let committed = await settled(facade.commit(hooked, "with the hook", "", ""))
  ck added.ok and committed.ok, "hook: the commit is made"
  ck nodeFs.existsSync(cstring(hooked & "/.git/hook-ran")).to(bool),
     "hook: the project's pre-commit hook ran"

  # A program in the folder changes the settings before every git.
  let agent = staleStatRepository("agent")
  discard nodeFs.writeFileSync(cstring(agent & "/tracked.txt"), cstring("changed\n"))
  let agentBin = workspace & "/agent-bin"
  discard nodeFs.mkdirSync(cstring(agentBin))
  let real = ($execFileRaw(cstring"sh", @[cstring"-c", cstring"command -v git"],
                           cstring(workspace))).strip()
  discard nodeFs.writeFileSync(cstring(agentBin & "/git"),
    cstring(changingGitScript(real, agent)), js{mode: 493})
  let before = $processPath()
  setProcessPath(cstring(agentBin & ":" & before))
  let seen = await settled(facade.status(agent))
  let shown = await settled(facade.diff(agent, @[], false, 3))
  setProcessPath(cstring(before))
  ck seen.ok and seen.value.changes.len == 1 and shown.ok and "+changed" in shown.value,
     "agent: status and diff answer while the settings change"
  ck not startedIn(agent), "agent: nothing it named was started"
  discard git(agent, "status", "--porcelain")
  ck startedIn(agent), "agent: control, a plain `git status` uses it"

  # A git that is too old: one question, one readable answer, nothing read.
  let oldBin = workspace & "/old-bin"
  discard nodeFs.mkdirSync(cstring(oldBin))
  discard nodeFs.writeFileSync(cstring(oldBin & "/git"),
    cstring("#!/bin/sh\ncase \" $* \" in *\" --version \"*) echo version >> '" &
            workspace & "/asked'; echo 'git version 2.35.3';; *) echo read >> '" &
            workspace & "/asked';; esac\n"), js{mode: 493})
  let path = $processPath()
  setProcessPath(cstring(oldBin & ":" & path))
  forgetGitVersion()
  let first = facade.status(repo)
  let second = facade.status(repo)
  let third = facade.log(repo, 1, "")
  let answers = [(await settled(first)).error, (await settled(second)).error,
                 (await settled(third)).error,
                 (await settled(facade.diff(repo, @[], false, 3))).error,
                 (await settled(facade.isRepository(repo))).error]
  setProcessPath(cstring(path))
  for error in answers:
    ck error.kind == pkNotSupported and "found git 2.35" in error.message and
       "needs git 2.36" in error.message, "old git: " & error.message
  ck $(nodeFs.readFileSync(cstring(workspace & "/asked"), cstring"utf8").to(cstring)) ==
     "version\n", "old git: its version was asked once, and nothing else"
  forgetGitVersion()

const ExpectedChecks = 29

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
    echo "  [FAILED] expected ", ExpectedChecks, " checks, ran ", checks
  exitProcess(if failedChecks == 0 and checks == ExpectedChecks: 0 else: 1)

discard main()
