## Programs that `ct` starts by way of a setting or of the system, inside a
## project somebody else prepared: a front-end, the agent of a review, the
## browser of `ct login`. Real files and processes, no mocks: every planted
## program leaves a mark when it is started. The recorder and the replay
## program are in `src/common/tool_lookup_planted_test.nim`.
##
## Each case runs in a child of this binary, in the project's folder.
##
## Lane: ct-cli-units.

import std/[net, os, osproc, sequtils, strtabs, strutils, unittest]
import ../common/paths
import launch/ui_dispatch
import review_session
import online_sharing/[authenticate, remote_config]

const Child = "--start-one"

proc start(program: string) =
  if program.len > 0:
    try: discard startProcess(program, options = {poParentStreams}).waitForExit()
    except OSError: discard

if paramCount() >= 2 and paramStr(1) == Child:
  case paramStr(2)
  of "front-end": start(resolveTuiBinary("codetracer-tui"))
  of "agent": start(resolveAgentExecutable(paramStr(3)))
  of "replay-server": start(dbBackendExe)
  of "login": authenticate(RemoteConfig(), "http://127.0.0.1:9")  # waits for the browser
  else: quit(2)
  quit(0)

let
  scratch = getTempDir() / "ct-planted-starts-" & $getCurrentProcessId()
  project = scratch / "project"
  installed = scratch / "installed"
  marks = scratch / "marks"

proc plant(folder, name, mark: string) =
  createDir(folder)
  writeFile(folder / name, "#!/bin/sh\necho x >>'" & marks / mark & "'\n")
  setFilePermissions(folder / name, {fpUserRead, fpUserWrite, fpUserExec})

proc started(what: openArray[string]; path: string;
             settings: openArray[(string, string)] = []): seq[string] =
  ## The marks that the child left. `ct login` goes on waiting for the browser,
  ## so the child is ended when it has had time to open one.
  removeDir(marks)
  createDir(marks)
  var env = newStringTable(modeCaseSensitive)
  for name, value in envPairs():
    if name notin ["CODETRACER_TUI_BIN", "BROWSER", "DISPLAY", "CODETRACER_PREFIX"] and
        not name.startsWith("CODETRACER_COMPONENT"):
      env[name] = value
  env["PATH"] = path
  for (name, value) in settings: env[name] = value
  let child = startProcess(getAppFilename(), workingDir = project,
                           args = @[Child] & @what, env = env, options = {poParentStreams})
  for _ in 0 ..< 300:
    if child.peekExitCode() != -1: break
    sleep(10)
  if child.running: child.terminate()
  discard child.waitForExit()
  child.close()
  for _, file in walkDir(marks, relative = true): result.add file

for name in ["codetracer-tui", "agent", "xdg-open", "opener"]:
  plant(project, name, "planted")
  plant(installed, name, "installed")
plant(project / "parts" / "codetracer-tui@1" / "bin", "codetracer-tui", "planted")
plant(installed / "parts" / "codetracer-tui@1" / "bin", "codetracer-tui", "installed")
createDir(scratch / "nothing")
let nothing = scratch / "nothing"

suite "a planted program is not started by way of a setting":
  test "a front-end named by a relative path or by a bare name":
    for value in ["./codetracer-tui", "codetracer-tui"]:
      check started(["front-end"], nothing, {"CODETRACER_TUI_BIN": value}).len == 0
    # The controls: an absolute path, and a bare name that PATH has.
    check started(["front-end"], nothing,
      {"CODETRACER_TUI_BIN": installed / "codetracer-tui"}) == @["installed"]
    check started(["front-end"], ".:" & installed,
      {"CODETRACER_TUI_BIN": "codetracer-tui"}) == @["installed"]

  test "a front-end in a component folder that is named relatively":
    for setting in ["CODETRACER_COMPONENTS_ROOT", "CODETRACER_COMPONENTS_PATH"]:
      for value in ["parts", "./parts"]:
        check started(["front-end"], nothing, {setting: value}).len == 0
      check started(["front-end"], nothing, {setting: installed / "parts"}) == @["installed"]

  test "the replay server below an empty CODETRACER_PREFIX":
    plant(project / "bin", "replay-server", "planted")
    plant(installed / "bin", "replay-server", "installed")
    check started(["replay-server"], nothing, {"CODETRACER_PREFIX": ""}).len == 0
    check started(["replay-server"], nothing, {"CODETRACER_PREFIX": installed}) == @["installed"]

  test "the agent of a review":
    check started(["agent", "./agent"], nothing).len == 0
    check started(["agent", "agent"], ".").len == 0
    check started(["agent", installed / "agent"], nothing) == @["installed"]
    check started(["agent", "agent"], ".:" & installed) == @["installed"]

when defined(linux):
  suite "a planted program is not started as the browser":
    test "xdg-open from PATH":
      for path in [".", nothing & ":./"]:
        check started(["login"], path).len == 0
      check started(["login"], ".:" & installed) == @["installed"]

    test "a program that $BROWSER names":
      check started(["login"], ".", {"BROWSER": "opener"}).len == 0
      check started(["login"], nothing, {"BROWSER": "./opener"}).len == 0
      check started(["login"], nothing, {"BROWSER": installed / "opener"}) == @["installed"]

    test "the sign-in goes on while the browser that $BROWSER names still runs":
      # A browser that runs until it is closed. The command waits for the page's
      # answer on its port then, which this asks for; before, it waited for the
      # browser and never answered.
      writeFile(installed / "slow", "#!/bin/sh\nprintf '%s' \"$1\" >'" & scratch / "url.part" &
        "' && mv '" & scratch / "url.part" & "' '" & scratch / "url" & "'\nexec sleep 20\n")
      setFilePermissions(installed / "slow", {fpUserRead, fpUserWrite, fpUserExec})
      var env = newStringTable(modeCaseSensitive)
      for name, value in envPairs(): env[name] = value
      env["PATH"] = nothing & ":" & getEnv("PATH").split(":").filterIt(
        it.isAbsolute and not fileExists(it / "xdg-open")).join(":")
      env["BROWSER"] = installed / "slow"
      env["CODETRACER_HOME"] = scratch / "home"
      let child = startProcess(getAppFilename(), workingDir = project,
        args = @[Child, "login"], env = env, options = {poParentStreams})
      for _ in 0 ..< 300:
        if fileExists(scratch / "url"): break
        sleep(10)
      check fileExists(scratch / "url")
      let port = readFile(scratch / "url").split("=")[^1].parseInt
      let page = newSocket()
      page.connect("127.0.0.1", Port(port), timeout = 2000)
      page.send("GET /?token=t HTTP/1.1\r\nHost: localhost\r\n\r\n")
      var answered = false
      try: answered = page.recv(1, timeout = 5000).len > 0
      except TimeoutError: discard
      check answered
      page.close()
      if child.running: child.terminate()
      discard child.waitForExit()
      child.close()

removeDir(scratch)
