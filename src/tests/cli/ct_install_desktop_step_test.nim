## ct_install_desktop_step_test.nim
##
## `ct install`'s start menu step on accounts where something is missing or in the
## way: it reports its own failure with the reason, and the next step runs.
##
## The real `ct`, with `--json`, in home folders made for the case. PATH holds
## `git` alone, so there is no `ah`, and with `--json` nothing is downloaded.
##
## Compile and run:
##   nim c -r src/tests/cli/ct_install_desktop_step_test.nim

import std/[json, os, osproc, strtabs, strutils, unittest]
when defined(linux):
  from std/posix import geteuid

const Root = currentSourcePath().parentDir.parentDir.parentDir.parentDir

proc ctBinary(): string =
  ## The binary the other suites of this lane use.
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len == 0:
    result = getEnv("CODETRACER_BUILD_DIR", Root / "src" / "build-debug-repro") /
      "bin" / "ct"

when defined(linux):
  let scratch = getTempDir() / ("ct-install-desktop-" & $getCurrentProcessId())
  const OnlyHim = {fpUserRead, fpUserWrite, fpUserExec}

  type Ran = object
    output: string
    exitCode: int
    events: seq[JsonNode]

  proc install(home: string; path = false): Ran =
    let tools = scratch / "tools"
    if not dirExists(tools):
      createDir(tools)
      createSymlink(findExe("git"), tools / "git")  # allowed: the test's own tool
    var env = newStringTable(modeCaseSensitive)
    for key, value in envPairs(): env[key] = value
    for name in ["APPIMAGE", "XDG_DATA_HOME", "XDG_CONFIG_HOME"]: env.del name
    env["HOME"] = home
    env["CODETRACER_HOME"] = scratch / "ct-home"
    env["PATH"] = tools
    let (output, exitCode) = execCmdEx(
      quoteShellCommand([ctBinary(), "install", "--path=" & $path, "--desktop=true",
                         "--bpf=false", "--agent-harbor=true", "--json"]),
      env = env, workingDir = Root)
    checkpoint(output)
    result = Ran(output: output, exitCode: exitCode)
    for line in output.splitLines:
      if line.startsWith("{"): result.events.add parseJson(line)

  proc last(ran: Ran; step: string): JsonNode =
    ## The step's last event, or an empty one.
    result = %*{"status": "", "message": "", "fatal": false}
    for event in ran.events:
      if event["step"].getStr == step: result = event

  proc newHome(name: string): string =
    result = scratch / name
    createDir(result)

  suite "ct install, the start menu step":
    test "the ct binary under test exists":
      check fileExists(ctBinary())

    test "an account without the applications folder gets the entry":
      let home = newHome("fresh")
      let ran = install(home)
      check ran.exitCode == 0
      check ran.last("desktop")["status"].getStr == "completed"
      let entry = home / ".local" / "share" / "applications" / "codetracer.desktop"
      check fileExists(entry)
      if fileExists(entry):
        check "Exec=/" in readFile(entry)
      check ran.last("agent-harbor")["status"].getStr == "skipped"

    test "a folder that can't be written: the step fails with the reason, the next one runs":
      if geteuid() == 0:
        skip()
      else:
        let home = newHome("read-only")
        let folder = home / ".local" / "share" / "applications"
        createDir(folder)
        setFilePermissions(folder, {fpUserRead, fpUserExec})
        let ran = install(home)
        setFilePermissions(folder, OnlyHim)
        check ran.exitCode == 1
        check ran.last("desktop")["status"].getStr == "failed"
        check folder in ran.last("desktop")["message"].getStr
        check "denied" in ran.last("desktop")["message"].getStr
        check not ran.last("desktop")["fatal"].getBool
        check ran.last("agent-harbor")["status"].getStr == "skipped"

    test "the same when the icons can't be copied":
      let home = newHome("icons")
      createDir(home / ".local" / "share")
      writeFile(home / ".local" / "share" / "icons", "a file where a folder belongs")
      let ran = install(home)
      check ran.exitCode == 1
      check ran.last("desktop")["status"].getStr == "failed"
      check "icon" in ran.last("desktop")["message"].getStr
      check ran.last("agent-harbor")["status"].getStr == "skipped"
      # No entry without its icon, so the desktop offers the installation again.
      check not fileExists(home / ".local" / "share" / "applications" / "codetracer.desktop")

    test "a failed PATH step reports the reason and ends the command":
      let home = newHome("path")
      createDir(home / ".local")
      writeFile(home / ".local" / "bin", "a file where a folder belongs")
      let ran = install(home, path = true)
      check ran.exitCode == 1
      check ran.last("path")["status"].getStr == "failed"
      check ran.last("path")["message"].getStr.len > 0
      check ran.last("path")["fatal"].getBool

  removeDir(scratch)
else:
  suite "ct install, the start menu step":
    test "there is one on Linux only":
      skip()
