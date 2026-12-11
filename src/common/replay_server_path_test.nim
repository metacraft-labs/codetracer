## replay_server_path_test.nim — the `replay-server` search order, and the
## guard that keeps it in one place.
##
## Each case builds a FAKE checkout in a scratch directory — the two marker
## entries plus stub `replay-server` files in exactly the trees the case is
## about — and asks `findReplayServerIn` which one wins. No mocks: the module
## under test reads the real process environment and the real filesystem, and
## the fixtures are real files on it. The environment variables the order
## depends on are saved before every case and restored after it, so a
## developer's dev shell (which exports `CODETRACER_BUILD_DIR`) cannot decide a
## case, and no case leaks into the next.
##
## The first case is the issue's scenario verbatim (codetracer-pm
## `issues/2026-09-29-replay-server-discovery-misses-the-repro-build-output-root.md`):
## a Repro-built engine and a stale cargo one side by side.
##
## "an installed binary" states the order an INSTALLED `ct` follows
## (`findInstalledExe`): the install directory first, and never the working
## folder. Its Windows cases simulate a Windows host on any host: the rules
## come in an `ExeSearchHost` and the filesystem in a predicate that resolves
## a relative path against a simulated working folder, as Windows does. The
## real Windows run of the lookup is not part of this suite.
##
## The last suite is the regression guard: no Nim source under `src/` other
## than this module may build a `replay-server` candidate path of its own,
## because thirty private copies of the list are how the order diverged.

import std/[os, strutils, unittest]
import assertion_tally

import replay_server_path
from paths import dbBackendExe

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 42

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const OrderEnv = [ReplayServerBinEnv, BuildOutRootEnv, BuildDirEnv,
                  BuildConfigEnv]

type SavedEnv = seq[(string, bool, string)]

proc saveAndClearEnv(): SavedEnv =
  for name in OrderEnv:
    result.add((name, existsEnv(name), getEnv(name)))
    delEnv(name)

proc restoreEnv(saved: SavedEnv) =
  for (name, present, value) in saved:
    if present: putEnv(name, value) else: delEnv(name)

proc stub(path: string) =
  ## A file where a `replay-server` would be. Its contents are irrelevant —
  ## discovery tests for the file, it never runs it.
  createDir(path.parentDir)
  writeFile(path, "#!/bin/sh\nexit 0\n")

proc fakeCheckout(name: string): string =
  ## A directory the module would accept as a checkout root.
  result = getTempDir() / ("ct_replay_server_path_" & name & "_" &
                           $getCurrentProcessId())
  removeDir(result)
  createDir(result / "src" / "db-backend")
  writeFile(result / "justfile", "")

proc server(root: varargs[string]): string =
  ## `<root>/<parts...>/replay-server[.exe]`.
  result = root[0]
  for i in 1 ..< root.len:
    result = result / root[i]
  result = result / ReplayServerExe

suite "replay-server discovery order":
  var saved: SavedEnv
  var root: string

  setup:
    saved = saveAndClearEnv()
    root = ""
  teardown:
    restoreEnv(saved)
    if root.len > 0:
      removeDir(root)

  test "the Repro output root beats a stale cargo build (the issue's case)":
    root = fakeCheckout("repro_vs_cargo")
    # An output directory that exists with no bin/ in it. Testing for the
    # directory would select a path that is not there.
    createDir(root / "src" / "build-debug-repro")
    let repro = server(root, "src", "build-debug-repro", "bin")
    let cargo = server(root, "src", "db-backend", "target", "debug")
    stub(repro)
    stub(cargo)
    ck findReplayServerIn(root) == repro

  test "cargo debug before cargo release":
    root = fakeCheckout("cargo_profiles")
    let release = server(root, "src", "db-backend", "target", "release")
    stub(release)
    ck findReplayServerIn(root) == release
    let debug = server(root, "src", "db-backend", "target", "debug")
    stub(debug)
    ck findReplayServerIn(root) == debug

  test "CT_BUILD_OUT_ROOT, relative to the checkout, beats the derived trees":
    root = fakeCheckout("out_root_relative")
    stub(server(root, "src", "build-debug-repro", "bin"))
    let published = server(root, "elsewhere", "out", "bin")
    stub(published)
    putEnv(BuildOutRootEnv, "elsewhere" / "out")
    ck findReplayServerIn(root) == published

  test "CT_BUILD_OUT_ROOT may be absolute":
    root = fakeCheckout("out_root_absolute")
    let outside = getTempDir() / ("ct_replay_server_out_" &
                                  $getCurrentProcessId())
    defer: removeDir(outside)
    let published = server(outside, "bin")
    stub(published)
    stub(server(root, "src", "build-debug-repro", "bin"))
    putEnv(BuildOutRootEnv, outside)
    ck findReplayServerIn(root) == published

  test "CODETRACER_BUILD_DIR comes after CT_BUILD_OUT_ROOT and before the trees":
    root = fakeCheckout("build_dir")
    stub(server(root, "src", "build-debug-repro", "bin"))
    let ciTree = server(root, "ci-tree", "bin")
    stub(ciTree)
    putEnv(BuildDirEnv, root / "ci-tree")
    ck findReplayServerIn(root) == ciTree
    let published = server(root, "published", "bin")
    stub(published)
    putEnv(BuildOutRootEnv, "published")
    ck findReplayServerIn(root) == published

  test "an output root with no binary in it falls through":
    root = fakeCheckout("empty_out_root")
    createDir(root / "empty" / "bin")
    putEnv(BuildOutRootEnv, "empty")
    putEnv(BuildDirEnv, root / "empty")
    let repro = server(root, "src", "build-debug-repro", "bin")
    stub(repro)
    ck findReplayServerIn(root) == repro

  test "REPLAY_SERVER_BIN wins when it names a file, and is ignored when not":
    root = fakeCheckout("override")
    let repro = server(root, "src", "build-debug-repro", "bin")
    stub(repro)
    putEnv(ReplayServerBinEnv, root / "no-such-replay-server")
    ck findReplayServerIn(root) == repro
    let chosen = root / "chosen" / ReplayServerExe
    stub(chosen)
    putEnv(ReplayServerBinEnv, chosen)
    putEnv(BuildOutRootEnv, "src" / "build-debug-repro")
    ck findReplayServerIn(root) == chosen

  test "CODETRACER_CONFIG=release selects the release trees":
    root = fakeCheckout("release")
    stub(server(root, "src", "build-debug-repro", "bin"))
    let release = server(root, "src", "build-release-repro", "bin")
    stub(release)
    putEnv(BuildConfigEnv, "release")
    ck findReplayServerIn(root) == release
    ck replayServerCandidates(root).find(
      server(root, "src", "build-debug-repro", "bin")) < 0

  test "nothing built: \"\", and the diagnostic names what was searched":
    root = fakeCheckout("nothing")
    createDir(root / "src" / "build-debug-repro")
    ck findReplayServerIn(root) == ""
    let message = missingReplayServerMessage(root)
    ck message.contains(server(root, "src", "build-debug-repro", "bin"))
    ck message.contains(server(root, "src", "db-backend", "target", "release"))
    ck message.contains(ReplayServerBinEnv)

  test "no checkout: only absolute overrides remain":
    root = ""
    putEnv(BuildOutRootEnv, "relative-out")
    ck replayServerCandidates("").len == 0
    let outside = getTempDir() / "ct_replay_server_abs_only"
    putEnv(BuildDirEnv, outside)
    ck replayServerCandidates("") == @[outside / "bin" / ReplayServerExe]

suite "an installed binary: the install directory, never the working folder":
  # A Windows host, simulated. `\` paths throughout, as a Windows `ct` sees
  # them; the file names are built from the module's own spelling.
  const
    install = r"C:\Program Files\CodeTracer\bin"
    workingFolder = r"C:\work\checkout"
    tools = r"C:\Tools"
    quotedTools = r"C:\Quoted Tools"
  let windowsHost = ExeSearchHost(windows: true,
    # Every PATH spelling that names the working folder or depends on it
    # (empty, `.`, relative, drive-relative, root-relative), a quoted entry,
    # an absolute one and a UNC one.
    pathEntries: @["", ".", "bin", r"C:relative", r"\rooted",
                   "\"" & quotedTools & "\"", tools, r"\\server\share\bin"],
    homeDir: r"C:\Users\someone")
  let server = exeFileName(ieReplayServer, windowsHost)
  let native = exeFileName(ieNativeReplay, windowsHost)

  proc windowsFs(files: openArray[string]): proc(path: string): bool =
    ## A simulated Windows filesystem holding `files`. A relative path is
    ## resolved against `workingFolder`, as Windows resolves it, so a
    ## candidate that names the working folder (a bare file name, `.\x`,
    ## `bin\x`) finds what was planted there.
    let held = @files
    result = proc(path: string): bool =
      if windowsHost.isAbsoluteOn(path):
        return path in held
      var resolved = workingFolder
      for part in path.split({'\\', '/'}):
        if part.len > 0 and part != ".":
          resolved.add '\\'
          resolved.add part
      resolved in held

  proc pathsOf(candidates: seq[ExeCandidate]): seq[string] =
    for candidate in candidates:
      result.add candidate.path

  test "Windows: replay-server's install copy wins over the working folder's and PATH's":
    let fs = windowsFs([workingFolder & "\\" & server, tools & "\\" & server,
                        install & "\\" & server])
    ck firstInstalledExe(ieReplayServer, [install], windowsHost, fs).path ==
      install & "\\" & server

  test "Windows: replay-server comes from the install directory only":
    # Neither the working folder's copy nor one on PATH is run instead.
    let fs = windowsFs([workingFolder & "\\" & server, tools & "\\" & server])
    ck firstInstalledExe(ieReplayServer, [install], windowsHost, fs).path == ""
    ck installedExeCandidates(ieReplayServer, [install], windowsHost) ==
      @[ExeCandidate(path: install & "\\" & server, fromPath: false)]

  test "Windows: ct-native-replay searches the install directory, then absolute PATH entries":
    ck pathsOf(installedExeCandidates(ieNativeReplay, [install], windowsHost)) ==
      @[install & "\\" & native, quotedTools & "\\" & native,
        tools & "\\" & native, r"\\server\share\bin" & "\\" & native]

  test "Windows: ct-native-replay never comes from the working folder, and only as an .exe":
    # The working folder holds both spellings `findExe` ran first, and `.`
    # and `bin` on PATH name it too; an absolute PATH directory earlier than
    # the hit holds only a `.cmd`.
    let fs = windowsFs([workingFolder & "\\" & native,
                        workingFolder & "\\" & $ieNativeReplay & ".cmd",
                        workingFolder & "\\bin\\" & native,
                        quotedTools & "\\" & $ieNativeReplay & ".cmd",
                        tools & "\\" & native])
    ck firstInstalledExe(ieNativeReplay, [install], windowsHost, fs).path ==
      tools & "\\" & native

  test "Windows: no PATH entry comes before the install directory":
    let fs = windowsFs([tools & "\\" & native, install & "\\" & native])
    ck firstInstalledExe(ieNativeReplay, [install], windowsHost, fs).path ==
      install & "\\" & native

  test "Windows: an install directory that is not absolute is not searched":
    let fs = windowsFs([workingFolder & "\\bin\\" & server])
    ck firstInstalledExe(ieReplayServer, ["bin", r"C:bin", r"\bin"],
                         windowsHost, fs).path == ""

  test "POSIX keeps findExe's PATH rules, after the install directory":
    # Control: the Windows rules above are Windows's. On POSIX an empty
    # entry is skipped, `~` is the home directory and any other entry is
    # used as written, as `std/os.findExe` does; a relative install
    # directory is still not searched.
    let posixHost = ExeSearchHost(windows: false,
      pathEntries: @["", "/usr/local/bin", "~/bin", "~", "relative/bin"],
      homeDir: "/home/someone")
    let name = exeFileName(ieReplayServer, posixHost)
    ck pathsOf(installedExeCandidates(ieReplayServer,
                                    ["/opt/codetracer/bin", "relative-install"],
                                    posixHost)) ==
      @["/opt/codetracer/bin/" & name, "/usr/local/bin/" & name,
        "/home/someone/bin/" & name, "/home/someone/" & name,
        "relative/bin/" & name]

  test "on this host: never the working folder, the install directory first, PATH after":
    # The real composition: this process's rules and PATH, the real
    # filesystem, the real working folder.
    let file = exeFileName(ieNativeReplay, currentExeSearchHost())
    let scratch = getTempDir() / ("ct_installed_exe_" & $getCurrentProcessId())
    removeDir(scratch)
    let installDir = scratch / "install" / "bin"
    let pathDir = scratch / "on-path"
    let working = scratch / "working"
    createDir(installDir)
    createDir(pathDir)
    createDir(working)
    let savedPath = getEnv("PATH")
    let savedDir = getCurrentDir()
    try:
      writeFile(working / file, "")
      setCurrentDir(working)
      putEnv("PATH", pathDir)
      ck findInstalledExe(ieNativeReplay, [installDir]) == ""
      writeFile(pathDir / file, "")
      ck findInstalledExe(ieNativeReplay, [installDir]) == pathDir / file
      writeFile(installDir / file, "")
      ck findInstalledExe(ieNativeReplay, [installDir]) == installDir / file
      removeFile(installDir / file)
      removeFile(pathDir / file)
      when defined(windows):
        # Only an `.exe` is taken: a `.cmd` on PATH is not run.
        writeFile(pathDir / ($ieNativeReplay & ".cmd"), "")
        ck findInstalledExe(ieNativeReplay, [installDir]) == ""
      else:
        # A PATH hit is returned with its symlinks followed, as `findExe`
        # returned it.
        let target = scratch / "real" / file
        createDir(target.parentDir)
        writeFile(target, "")
        createSymlink(target, pathDir / file)
        ck findInstalledExe(ieNativeReplay, [installDir]) == target
    finally:
      setCurrentDir(savedDir)
      putEnv("PATH", savedPath)
      removeDir(scratch)

  test "the installed replay-server path carries the platform's file name":
    # `.exe` on Windows; without it the install check never held there.
    ck dbBackendExe.extractFilename == ReplayServerExe

proc buildsReplayServerCandidate(text: string,
                                  fixtureJoinExempt = false): bool =
  ## Whether the Nim source `text` spells a `replay-server` candidate path.
  ## Every way a private copy of the list could spell one: a path joined onto
  ## the quoted file name (`dir /` the name, also with `.exe` or `.addFileExt`,
  ## which is how every one of the thirty copies ended), a string literal that
  ## ends in the file name after a slash, and a join onto the module's own
  ## `ReplayServerExe`.
  ##
  ## Each quoted tail ends at the closing quote, which `.addFileExt` follows,
  ## because a longer name that merely starts with `replay-server`, such as the
  ## engine's stderr log, is not a candidate. Built by concatenation so this
  ## file does not match itself.
  ##
  ## `fixtureJoinExempt` waives the `ReplayServerExe` join alone, for a suite
  ## that builds stub engines at the paths the order names.
  let q = "\""
  let tails = ["/ " & q & "replay-" & "server" & q,
               "/ " & q & "replay-" & "server.exe" & q,
               "/replay-" & "server" & q,
               "/replay-" & "server.exe" & q,
               "/ " & "ReplayServerExe"]
  for i, tail in tails:
    if i == tails.high and fixtureJoinExempt:
      continue
    if tail in text:
      return true

suite "the search order is spelled once":
  test "the sweep flags every candidate spelling and nothing else":
    let q = "\""
    # The engine's stderr log in a scratch directory names a log file, not an
    # engine to run, so the sweep must leave it alone.
    ck not buildsReplayServerCandidate(
      "let engineLog = scratch / " & q & "replay-" & "server.stderr.log" & q)
    # One positive control per form, so that tightening a tail cannot silently
    # stop catching the spelling it was written for.
    ck buildsReplayServerCandidate("dir / " & q & "replay-" & "server" & q)
    ck buildsReplayServerCandidate("dir / " & q & "replay-" & "server.exe" & q)
    ck buildsReplayServerCandidate(
      "dir / " & q & "replay-" & "server" & q & ".addFileExt(ExeExt)")
    ck buildsReplayServerCandidate(
      q & "src/build-debug/bin/replay-" & "server" & q)
    ck buildsReplayServerCandidate(
      q & "src/build-debug/bin/replay-" & "server.exe" & q)
    ck buildsReplayServerCandidate("dir / " & "ReplayServerExe")
    # The fixture exemption covers the `ReplayServerExe` join and no other form.
    ck not buildsReplayServerCandidate("dir / " & "ReplayServerExe",
                                       fixtureJoinExempt = true)
    ck buildsReplayServerCandidate("dir / " & q & "replay-" & "server" & q,
                                   fixtureJoinExempt = true)

  test "no Nim source outside this module builds a replay-server candidate":
    # `paths.nim`'s `dbBackendExe` is the INSTALLED layout under the product
    # prefix, not a checkout candidate, so it is the one other legitimate
    # spelling.
    let exempt = ["src" / "common" / "replay_server_path.nim",
                  "src" / "common" / "paths.nim"]
    # The suites that pin the order build stub engines at the paths the
    # order names, by joining onto `ReplayServerExe`; that is a fixture, not a
    # search, so they are exempt from that one tail only.
    let fixtureJoinExempt = [
      "src" / "common" / "replay_server_path_test.nim",
      "src" / "frontend" / "tui" / "tests" /
        "test_native_host_replay_server.nim",
      "src" / "frontend" / "tui" / "tests" /
        "test_plat65_prereq_finds_built_replay_server.nim"]
    let checkout = codetracerCheckoutRoot()
    var offenders: seq[string]
    var scanned = 0
    var stack = @[checkout / "src"]
    while stack.len > 0:
      let dir = stack.pop()
      for kind, path in walkDir(dir):
        let name = path.extractFilename
        case kind
        of pcDir:
          # Build outputs and vendored trees: large, and not our sources.
          if name in ["target", "node_modules", "nimcache", ".git"] or
              name.startsWith("build-"):
            continue
          stack.add(path)
        of pcFile:
          if not name.endsWith(".nim"):
            continue
          let rel = path.relativePath(checkout)
          if rel in exempt:
            continue
          inc scanned
          if buildsReplayServerCandidate(readFile(path),
                                         rel in fixtureJoinExempt):
            offenders.add(rel)
        else:
          discard
    checkpoint("re-spelled replay-server search: " & offenders.join(", "))
    ck scanned > 100
    ck offenders.len == 0

whenEveryTestRan "every assertion ran":
  check countedAssertions == ExpectedAssertions
