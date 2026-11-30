## test_ctf_m3_agent_harbor_isolation.nim — CTF-M3: a test program never
## finds the developer's own Agent Harbor daemon.
##
## ## The gap this pins
##
## The terminal and the window follow the local Agent Harbor daemon when
## nothing else names a server: they read the PID file the daemon publishes
## (`nim_agent_harbor/discovery`), `$AH_HOME/server.pid` when `AH_HOME` is
## set, else the per-user state directory. On Linux that directory is under
## `XDG_STATE_HOME`, which `test_support/state_isolation` already moves, so
## no test found the developer's daemon there. On macOS it is
## `~/Library/Application Support/agent-harbor/`, and on Windows
## `%LOCALAPPDATA%\agent-harbor\`, which nothing moved: a suite run on a
## developer's Mac connected to the developer's real daemon and listed, or
## acted on, their real sessions. Found 2026-11-27 while driving the window.
##
## `state_isolation` now gives every test program a private, empty `AH_HOME`
## unless it already names a test scratch directory. `AH_HOME` outranks every
## OS's per-user directory, so one variable closes the gap on all three.
##
## ## How the rule itself is observed
##
## The rule runs before any suite code, so its two branches are observed in
## a child: this program started again with `--print-ah-home` and a chosen
## `AH_HOME`, printing the value it ended up with. The non-scratch value is
## only a path string under the user's home; nothing is created or read
## there.
##
## ## No mocks
##
## The real discovery module over the real process environment and files.

import std/[os, osproc, streams, strtabs, strutils, tempfiles, unittest]

import nim_agent_harbor/discovery
import ../../test_support/state_isolation

if paramCount() == 1 and paramStr(1) == "--print-ah-home":
  # The child's half of the rule's cases: `state_isolation` has already run.
  stdout.write getEnv("AH_HOME")
  quit 0

proc inside(path, root: string): bool =
  let p = normalizedPath(absolutePath(path))
  let r = normalizedPath(absolutePath(root))
  p == r or p.startsWith(r & DirSep)

proc ahHomeOfChild(ahHome: string): string =
  ## The `AH_HOME` this program ends up with when started with `ahHome`.
  let env = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): env[k] = v
  env["AH_HOME"] = ahHome
  let p = startProcess(getAppFilename(), args = ["--print-ah-home"], env = env,
                       options = {poStdErrToStdOut})
  defer: p.close()
  let output = p.outputStream.readAll()
  check p.waitForExit() == 0
  output

suite "CTF-M3: a test program never finds the developer's Agent Harbor daemon":

  test "AH_HOME is a private scratch directory, and discovery reads only there":
    let ahHome = getEnv("AH_HOME")
    checkpoint("AH_HOME=" & ahHome)
    check agentHarborHomeIsTestScratch(ahHome)
    check dirExists(ahHome)
    # Wherever this OS keeps the daemon's file by default (`~/Library/
    # Application Support` on macOS), the file read is the private one.
    let pidFile = daemonPidFilePath(processEnv())
    check pidFile == ahHome / "server.pid"
    check not pidFile.inside(getHomeDir()) or ahHome.inside(getTempDir())
    let found = findLocalServer(processEnv())
    check not found.found

  test "an AH_HOME that is not a test scratch directory is replaced":
    # Only a path: the developer's macOS Agent Harbor home, never created or
    # read here.
    let users = getHomeDir() / "Library" / "Application Support" / "agent-harbor"
    let got = ahHomeOfChild(users)
    checkpoint("child AH_HOME=" & got)
    check got.len > 0
    check got != users
    check agentHarborHomeIsTestScratch(got)

  test "an AH_HOME a harness chose in the temp directory is kept":
    # As `scripts/test-agentic-worktree-gui.sh` does (`mktemp -d`) for the
    # server it starts: the test must reach that server.
    let chosen = createTempDir("ct-ah-home-", "")
    defer: removeDir(chosen)
    check ahHomeOfChild(chosen) == chosen
