## replay_server_path.nim — THE ONE answer to "which `replay-server` runs".
##
## ## Why this module exists
##
## Every front-end and every headless suite in this repository spawns a
## `replay-server`, and until this module each of them carried its own private
## candidate list. Thirty copies of one list is thirty chances to disagree, and
## they did: the copies were consistent with each other and consistently wrong,
## because none of them named the Repro build's output root
## (`src/build-<buildType>-repro/bin`, `repro.nim`'s `buildDebugRoot`). On a
## checkout built through `repro`, the first candidate that existed was a
## leftover cargo build, so the front-end ran a STALE backend — observed as a
## GPUI window that blocked forever in `read(2)` on the DAP pipe, waiting for a
## `stopped` event the old engine never sent (codetracer-pm
## `issues/2026-09-29-replay-server-discovery-misses-the-repro-build-output-root.md`).
## The one copy that had been repaired then had a different order from the
## product's, which is worse: a suite and the front-end it tests found
## different binaries.
##
## So the order lives here, once. `src/common/` is importable from the
## front-ends and from every test tree, and a caller that wants a different
## failure mode (an `IOError`, a `TuiHostError`, a "" for "not built") wraps
## `findReplayServerIn` rather than restating the list. The two places that
## cannot import Nim — the `justfile`'s "is replay-server built?" guard and
## `src/frontend/gpui/tests/run-plat22-mutations.py` — spell the same order
## and say that this module is the authority.
##
## ## The order, and why it is this order
##
## 1. `$REPLAY_SERVER_BIN` — an explicit choice always wins.
## 2. `$CT_BUILD_OUT_ROOT/bin` — the output tree `scripts/build-once.sh`
##    resolved and published. That script owns the config -> variant -> output
##    root derivation precisely so callers stop re-deriving it; when the answer
##    is in hand, using it beats guessing. Relative to the checkout root (the
##    script's contract), absolute accepted.
## 3. `$CODETRACER_BUILD_DIR/bin` — the variable `ci/lib/build-freshness.sh`
##    and the `ci/test` shell lanes use for the same tree (the dev shell
##    exports it as an absolute path). Relative paths are taken against the
##    checkout root, which is where those lanes run.
## 4. `src/build-<buildType>-repro/bin` — the Repro output root.
##    `<buildType>` is `$CODETRACER_CONFIG`, default `debug`, derived exactly
##    as `scripts/build-once.sh` derives it. (tup's `src/build-<buildType>/bin`
##    was searched here until the tup build was retired: a stale tree of that
##    name would outrank nothing a current build produced, and name a backend
##    nobody had built for months.)
## 5. `src/db-backend/target/debug`, then `target/release` — cargo's own
##    output, LAST: it is what a developer's ad-hoc `cargo build` leaves
##    behind, and it is the tree most likely to be days older than the build
##    the rest of the checkout came from.
##
## Every candidate is tested for the BINARY, never for its directory: an output
## directory can exist, empty, on a checkout that was never built, so "the
## directory exists" answers the wrong question.
##
## ## An installed binary: the install directory, never the working folder
##
## The order above is a CHECKOUT's. An installed `ct` and the desktop find
## their engines with `findInstalledExe`: `replay-server`, which ships with
## CodeTracer in the install's `bin`, and `ct-native-replay`, which is
## installed on its own and usually reached through `PATH`.
##
## `std/os.findExe` is not used for them. On Windows it probes the working
## folder before any `PATH` entry, and accepts `.cmd` and `.bat` there, so
## `ct` started inside a checkout holding a `replay-server.exe` or a
## `ct-native-replay.cmd` ran that file; a relative `PATH` entry names the
## working folder too. Repository contents never choose code, so:
##
## 1. The install directories come first, by absolute path only.
## 2. On Windows, `replay-server` is taken from the install directory only.
##    `ct-native-replay` then searches the `PATH` entries that are absolute
##    (quotes removed, as `findExe` does); an empty, `.`, relative,
##    drive-relative (`C:dir`) or root-relative (`\dir`) entry is skipped, as
##    each names a folder relative to the working one. Only `.exe` is taken.
## 3. On POSIX, `PATH` follows the install directory for both, with
##    `findExe`'s rules: a bare name is never looked up in the working folder,
##    a `~` entry is the home directory, and a hit's symlinks are followed to
##    the file they end at.
##
## `installedExeCandidates` is pure: the platform's rules and its `PATH` come
## in an `ExeSearchHost`, so a test on Linux can state the Windows order
## (`replay_server_path_test.nim`).

import std/[monotimes, os, osproc, streams, strutils, times]
when defined(windows):
  import std/winlean
else:
  import std/posix

const
  ReplayServerBinEnv* = "REPLAY_SERVER_BIN"
    ## Explicit override: the path of the `replay-server` to run.
  BuildOutRootEnv* = "CT_BUILD_OUT_ROOT"
    ## `scripts/build-once.sh`'s published output tree (holds `bin/`).
  BuildDirEnv* = "CODETRACER_BUILD_DIR"
    ## The CI/dev-shell name for the same output tree (holds `bin/`).
  BuildConfigEnv* = "CODETRACER_CONFIG"
    ## `debug` | `release`; selects `src/build-<config>[-repro]`.
  ReplayServerExe* = "replay-server".addFileExt(ExeExt)
    ## The file name, with `.exe` on Windows — cargo and the Repro build both
    ## emit it with the platform suffix, so a bare name never matches there.

proc replayServerBuildType*(): string =
  ## The build configuration whose output trees are searched:
  ## `$CODETRACER_CONFIG`, or `debug` when it is unset or empty — the same
  ## `${CODETRACER_CONFIG:-debug}` both branches of `scripts/build-once.sh`
  ## use, so the tree searched here is the tree that script wrote.
  result = getEnv(BuildConfigEnv, "")
  if result.len == 0:
    result = "debug"

proc anchored(root, path: string): string =
  ## `path` as an absolute candidate: itself when absolute, joined to `root`
  ## when relative, and "" when relative with no checkout to anchor it — a
  ## relative output root resolved against the process's cwd would name a
  ## tree nobody built.
  if path.isAbsolute:
    path
  elif root.len > 0:
    root / path
  else:
    ""

proc replayServerCandidates*(root: string): seq[string] =
  ## Every place `replay-server` may be, in the order it is preferred, for the
  ## checkout at `root` and the current process environment. Pure apart from
  ## the environment reads: nothing here touches the filesystem, so a test can
  ## assert the ORDER without building anything, and a diagnostic can list
  ## exactly what was searched.
  ##
  ## `root` may be "" (a binary running away from the checkout it was built
  ## in); then only the absolute environment-supplied candidates remain.
  ## Duplicates are dropped, keeping the earlier position — e.g.
  ## `CT_BUILD_OUT_ROOT=src/build-debug-repro` names the tree step 4 would
  ## search anyway.
  proc addOnce(acc: var seq[string]; path: string) =
    if path.len > 0 and path notin acc:
      acc.add(path)

  # Taken as given, not anchored: an override is a path the user typed, and
  # it has always been resolved against the cwd it was typed in.
  result.addOnce(getEnv(ReplayServerBinEnv, ""))
  for envName in [BuildOutRootEnv, BuildDirEnv]:
    let tree = getEnv(envName, "")
    if tree.len > 0:
      let anchoredTree = anchored(root, tree)
      if anchoredTree.len > 0:
        result.addOnce(anchoredTree / "bin" / ReplayServerExe)
  if root.len > 0:
    let buildType = replayServerBuildType()
    result.addOnce(root / "src" / ("build-" & buildType & "-repro") / "bin" /
               ReplayServerExe)
    for profile in ["debug", "release"]:
      result.addOnce(root / "src" / "db-backend" / "target" / profile /
                 ReplayServerExe)

proc findReplayServerIn*(root: string): string =
  ## The first of `replayServerCandidates(root)` that exists as a file, or ""
  ## when none does. "" rather than an exception so each caller keeps its own
  ## failure contract: the TUI host reports a remedy, a fixture provider
  ## counts a prerequisite, a headless suite raises with
  ## `missingReplayServerMessage`.
  for candidate in replayServerCandidates(root):
    if fileExists(candidate):
      return candidate
  ""

proc replayServerBeside*(exe: string): string =
  ## The `replay-server` installed beside `exe` (a `ct` from the same build:
  ## the build that produced one produced the other), or "" when there is
  ## none. For a caller that already holds a binary from the build whose engine
  ## it wants; it is not a step of the checkout search above.
  if exe.len == 0:
    return ""
  let beside = exe.parentDir / ReplayServerExe
  if fileExists(beside): beside else: ""

proc codetracerCheckoutRoot*(): string =
  ## The checkout this module was compiled from, found by walking up from its
  ## source file to the first directory holding both `src/db-backend` and a
  ## `justfile` (the markers every `repoRoot` in the test trees uses), or ""
  ## when there is none — a binary copied away from its checkout.
  ##
  ## `currentSourcePath` rather than `getAppDir`: test binaries live in a
  ## nimcache directory nowhere near the checkout, so resolving relative to
  ## the executable would find nothing.
  var dir = currentSourcePath().parentDir
  while true:
    if dirExists(dir / "src" / "db-backend") and fileExists(dir / "justfile"):
      return dir
    let parent = dir.parentDir
    if parent == dir or parent.len == 0:
      return ""
    dir = parent

proc gitOutput(root: string; args: seq[string]): tuple[output: string, code: int] =
  let p = startProcess("git", workingDir = root, args = args,
    options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()

proc isGitHash(value: string): bool =
  if value.len notin [40, 64]: return false
  for ch in value:
    if ch notin {'0'..'9', 'a'..'f'}: return false
  true

proc replaySourceFingerprint*(root: string): string =
  ## Match build.rs's ordered hashes of actual backend/library input bytes.
  ## Hashing contents rather than HEAD accepts a commit with unchanged inputs,
  ## and rejects a stale binary even when both builds name the same dirty HEAD.
  try:
    let listing = gitOutput(root,
      @["ls-files", "-z", "--", "src/db-backend", "src/libs", "libs"])
    if listing.code != 0: return ""
    let files = listing.output.split('\0')
    var args = @["hash-object", "--"]
    for file in files:
      if file.len > 0 and fileExists(root / file): args.add(file)
    if args.len == 2: return ""
    var hashes: seq[string]
    var first = 2
    while first < args.len:
      let last = min(first + 63, args.high)
      let hashed = gitOutput(root, @["hash-object", "--"] & args[first .. last])
      if hashed.code != 0: return ""
      hashes.add(hashed.output.strip().splitLines())
      first = last + 1
    if hashes.len != args.len - 2: return ""
    for hash in hashes:
      if not isGitHash(hash): return ""
    var input = ""
    for i in 2 ..< args.len:
      input.add(args[i] & '\0' & hashes[i - 2] & '\n')
    let p = startProcess("git", workingDir = root,
      args = ["hash-object", "--stdin"], options = {poUsePath})
    defer: p.close()
    p.inputStream.write(input)
    p.inputStream.close()
    result = p.outputStream.readAll().strip()
    if p.waitForExit() != 0 or not isGitHash(result): result = ""
  except OSError, IOError:
    result = ""

proc replayServerRevisionProblem*(bin, root: string; timeoutMs = 3000): string =
  ## Bounded, side-effect-free handshake before a real-stack test starts DAP.
  ## Never fall through to another engine after rejecting an explicit choice.
  try:
    let p = startProcess(bin, args = ["--build-revision"], options = {poStdErrToStdOut})
    defer: p.close()
    # Read the raw pipe without a userspace buffer, with a deadline and size
    # limit. readAll after waitForExit is not bounded: a descendant may still
    # hold stdout open after its parent exited successfully.
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    var answer = ""
    var timedOut = false
    when not defined(windows):
      let fd = cint(p.outputHandle)
      let flags = fcntl(fd, F_GETFL)
      if flags < 0 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) < 0:
        p.kill()
        discard p.waitForExit()
        return "cannot configure revision handshake pipe: " & bin
    while true:
      var buffer: array[512, char]
      var count = 0
      when defined(windows):
        var available, received: int32
        if peekNamedPipe(Handle(p.outputHandle), nil, 0, nil, addr available, nil) and available > 0:
          discard winlean.readFile(Handle(p.outputHandle), addr buffer[0],
            min(available, 512'i32), addr received, nil)
          count = int(received)
      else:
        count = int(posix.read(fd, addr buffer[0], buffer.len))
      if count > 0:
        for i in 0 ..< count: answer.add(buffer[i])
        if answer.len > 512: break
      elif not p.running:
        break
      if getMonoTime() >= deadline:
        timedOut = true
        break
      sleep(5)
    if p.running:
      p.kill()
    let code = p.waitForExit()
    if timedOut:
      return "revision handshake timed out: " & bin
    if answer.len > 512:
      return "revision handshake response too large: " & bin
    answer = answer.strip()
    let fields = answer.splitWhitespace()
    if code != 0 or fields.len != 3 or fields[0] != "codetracer-replay-build-v1" or
        not isGitHash(fields[1]):
      return "revision handshake unsupported: " & bin & " (" & answer & ")"
    let expected = replaySourceFingerprint(root)
    if expected.len == 0 or fields[1] == "unknown" or fields[2] != expected:
      return "stale replay-server: " & bin & " built at " & fields[1] &
        " (source " & fields[2] & "; checkout source " & expected & ")"
  except OSError, IOError:
    return "cannot probe replay-server " & bin & ": " & getCurrentExceptionMsg()

proc locateReplayServer*(): string =
  ## `findReplayServerIn` for this checkout: the call every front-end and
  ## suite makes. "" when `replay-server` has not been built.
  result = findReplayServerIn(codetracerCheckoutRoot())
  if result.len > 0 and getEnv("CODETRACER_REQUIRE_REPLAY_REVISION") == "1":
    let problem = replayServerRevisionProblem(result, codetracerCheckoutRoot())
    if problem.len > 0:
      stderr.writeLine("prerequisite missing: " & problem &
        "; rebuild with `just build-once` or `cd src/db-backend && cargo build`")
      result = ""

proc missingReplayServerMessage*(root = codetracerCheckoutRoot()): string =
  ## The standard diagnostic for a `replay-server` that could not be found,
  ## naming every path searched so the reader can see which tree is missing
  ## rather than guess from a remedy.
  let searched = replayServerCandidates(root)
  "missing replay-server; set " & ReplayServerBinEnv & ", or build it " &
    "(`just build-once`, or `cd src/db-backend && cargo build`). Searched: " &
    (if searched.len == 0: "(nothing: no checkout and no override)"
     else: searched.join(", "))

# ---------------------------------------------------------------------------
# An installed binary (see "An installed binary" in the module header).
# ---------------------------------------------------------------------------

type
  InstalledExe* = enum
    ## The engines an installed CodeTracer looks up by name.
    ieReplayServer = "replay-server"
      ## Ships with CodeTracer, in the install's `bin`.
    ieNativeReplay = "ct-native-replay"
      ## Installed on its own; reached through `PATH` unless it is beside
      ## CodeTracer's own binaries.

  ExeSearchHost* = object
    ## What a lookup depends on apart from the filesystem: the platform's
    ## rules and the `PATH` they apply to. `currentExeSearchHost` gives the
    ## running process's; a test writes one to state another platform's
    ## order.
    windows*: bool
      ## Windows rules: `.exe` file names, `\`-joined paths, drive-letter and
      ## UNC absolute paths, quoted `PATH` entries.
    pathEntries*: seq[string]
      ## `PATH`, split at the platform's separator, in order.
    homeDir*: string
      ## The home directory a POSIX `PATH` entry starting with `~` names.

  ExeCandidate* = object
    path*: string
    fromPath*: bool
      ## Reached through a `PATH` entry rather than an install directory.

func exeFileName*(exe: InstalledExe; host: ExeSearchHost): string =
  ## The file name `exe` has on `host`: `replay-server.exe` on Windows, where
  ## only an `.exe` is taken, and the bare name elsewhere.
  if host.windows: $exe & ".exe" else: $exe

func searchesPath*(exe: InstalledExe; host: ExeSearchHost): bool =
  ## Whether `PATH` is searched after the install directories. On Windows
  ## `replay-server`, which ships in the install directory, is taken from
  ## there only; on POSIX `PATH` is a development tree's fallback for it.
  ## `ct-native-replay`, installed on its own, is searched for on `PATH` on
  ## both.
  case exe
  of ieReplayServer: not host.windows
  of ieNativeReplay: true

func isAbsoluteOn*(host: ExeSearchHost; path: string): bool =
  ## Whether `path` names the same folder whatever the working folder is.
  ## On Windows: `C:\dir`, `C:/dir` or a UNC `\\server\share`; NOT `C:dir`
  ## (relative to drive C's current folder) or `\dir` (relative to the
  ## current drive). On POSIX: a leading `/`.
  if host.windows:
    (path.len >= 3 and path[0] in {'A'..'Z', 'a'..'z'} and path[1] == ':' and
       path[2] in {'\\', '/'}) or
      (path.len >= 2 and path[0] in {'\\', '/'} and path[1] in {'\\', '/'})
  else:
    path.len > 0 and path[0] == '/'

func joinOn(host: ExeSearchHost; dir, file: string): string =
  ## `file` inside `dir`, with `host`'s separator.
  let separators = if host.windows: {'\\', '/'} else: {'/'}
  if dir.len > 0 and dir[^1] in separators:
    dir & file
  else:
    dir & (if host.windows: '\\' else: '/') & file

func installedExeCandidates*(exe: InstalledExe; installDirs: openArray[string];
                             host: ExeSearchHost): seq[ExeCandidate] =
  ## Every place `exe` may be on `host`, in the order it is preferred: each
  ## absolute install directory, then the `PATH` entries `host`'s rules
  ## allow (`searchesPath`). The working folder is never a candidate: an
  ## install directory or a Windows `PATH` entry that is not absolute is
  ## skipped. Duplicates keep their first position. Pure: nothing here
  ## touches the filesystem or the environment.
  let file = exeFileName(exe, host)
  var seen: seq[string]
  for dir in installDirs:
    if host.isAbsoluteOn(dir):
      let path = host.joinOn(dir, file)
      if path notin seen:
        seen.add path
        result.add ExeCandidate(path: path, fromPath: false)
  if not exe.searchesPath(host):
    return
  for raw in host.pathEntries:
    var entry = raw
    if host.windows:
      if entry.len >= 2 and entry[0] == '"' and entry[^1] == '"':
        entry = entry[1 .. ^2]
      if not host.isAbsoluteOn(entry):
        continue
    else:
      # `findExe`'s POSIX rules, kept: an empty entry is skipped, `~` is the
      # home directory, and any other entry is used as written.
      if entry.len == 0:
        continue
      if entry[0] == '~' and (entry.len == 1 or entry[1] == '/'):
        entry =
          if entry.len <= 2: host.homeDir
          else: host.joinOn(host.homeDir, entry[2 .. ^1])
    let path = host.joinOn(entry, file)
    if path notin seen:
      seen.add path
      result.add ExeCandidate(path: path, fromPath: true)

proc currentExeSearchHost*(): ExeSearchHost =
  ## The running process's rules and `PATH`.
  ExeSearchHost(windows: defined(windows),
                pathEntries: getEnv("PATH").split(PathSep),
                homeDir: getHomeDir())

proc followSymlinkChain(path: string): string =
  ## What `findExe` returns for a POSIX `PATH` hit: the file a chain of
  ## symlinks ends at, each relative target read against the link's own
  ## folder. Bounded, so a loop that `fileExists` let through cannot spin.
  result = path
  when defined(posix):
    var hops = 0
    while hops < 40 and symlinkExists(result):
      let target = expandSymlink(result)
      result = if target.isAbsolute: target else: result.parentDir / target
      inc hops

proc firstInstalledExe*(exe: InstalledExe; installDirs: openArray[string];
                        host: ExeSearchHost;
                        exists: proc(path: string): bool): ExeCandidate =
  ## The first of `installedExeCandidates` that `exists` accepts, or a
  ## candidate with an empty `path` when none is. `exists` is the
  ## filesystem: `fileExists` for a real lookup, a simulated one in a test
  ## (which resolves a relative path against a simulated working folder, so
  ## a candidate that named the working folder would be seen to win).
  for candidate in installedExeCandidates(exe, installDirs, host):
    if exists(candidate.path):
      return candidate

proc findInstalledExe*(exe: InstalledExe; installDirs: openArray[string];
                       host = currentExeSearchHost()): string =
  ## The first of `installedExeCandidates` that exists as a file, or "" when
  ## none does; callers diagnose "" rather than spawning an empty path. A
  ## POSIX `PATH` hit is returned with its symlinks followed, as `findExe`
  ## returned it.
  let hit = firstInstalledExe(exe, installDirs, host,
    proc(path: string): bool = fileExists(path))
  if hit.path.len == 0:
    ""
  elif hit.fromPath and not host.windows:
    followSymlinkChain(hit.path)
  else:
    hit.path
