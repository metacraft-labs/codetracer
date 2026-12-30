## Which recorder and which replay program ``ct`` starts inside a project that
## somebody else prepared.  Real files and processes, no mocks: every planted
## program leaves a mark when it is started.
##
## ``paths`` reads its variables when the process starts, so each case runs in
## a child of this binary: it asks ``mcrRecorderExe`` and ``loadConfig`` for
## the programs and starts what they answer.  This file uses nothing of
## ``tool_lookup``, so it also runs against another lookup.
##
## Lane: common-units.

import std/[os, osproc, streams, strtabs, strutils, unittest]
import config, ct_home, paths

const Child = "--start-the-found-programs"

if paramCount() >= 1 and paramStr(1) == Child:
  for (what, program) in [("recorder", mcrRecorderExe()),
      ("replay", loadConfig(getCurrentDir(), false).rrBackend.path)]:
    echo what, "=", program
    if program.len > 0:
      try:
        let p = startProcess(program, options = {poParentStreams})
        discard p.waitForExit()
        p.close()
      except OSError: discard
  quit(0)

let scratchHome = getEnv("CODETRACER_HOME")
doAssert scratchHome.len > 0 and userConfigDir.startsWith(scratchHome),
  "this test writes a user configuration; it runs only with a scratch " &
  "CODETRACER_HOME, but the config dir is " & userConfigDir

const
  Names = ["ct-mcr", "ct_cli", "ct-native-replay"]
  Settings = ["CODETRACER_CT_MCR_CMD", "CODETRACER_CT_MCR_PATH",
              "CODETRACER_CT_NATIVE_REPLAY_CMD"]
  Shipped = staticRead("../config/default_config.yaml")
  NoReplay = "rrBackend:\n  enabled: false\n  path: \"\""

let
  scratch = scratchHome / "planted"
  project = scratch / "project"
  installed = scratch / "installed"
  marks = scratch / "marks"
  userYaml = userConfigDir / configPath

proc plant(folder, name, mark: string) =
  createDir(folder)
  writeFile(folder / name, "#!/bin/sh\necho x >>'" & marks / mark & "'\n")
  setFilePermissions(folder / name, {fpUserRead, fpUserWrite, fpUserExec})

proc withReplay(path: string): string =
  doAssert NoReplay in Shipped, "the shipped default changed shape"
  Shipped.replace(NoReplay, "rrBackend:\n  enabled: true\n  path: \"" & path & "\"")

proc started(path: string; settings: openArray[(string, string)] = [];
             cwd = project): tuple[marks: seq[string], said: string] =
  ## The marks that a child left, and all it said.
  removeDir(marks)
  createDir(marks)
  var env = newStringTable(modeCaseSensitive)
  for name, value in envPairs():
    if name notin Settings: env[name] = value
  env["PATH"] = path
  for (name, value) in settings: env[name] = value
  let p = startProcess(getAppFilename(), workingDir = cwd, args = [Child],
                       env = env, options = {poStdErrToStdOut})
  result.said = p.outputStream.readAll()
  doAssert p.waitForExit() == 0, result.said
  p.close()
  for _, file in walkDir(marks, relative = true): result.marks.add file

proc fresh(only: string) =
  ## A project with the planted program `only` in each place, and the same
  ## program installed.
  removeDir(scratch)
  createDir(userConfigDir)
  writeFile(userYaml, Shipped)
  for folder in [project, project / "rel", scratch / "beside"]:
    plant(folder, only, "planted")
  plant(installed, only, "installed")
  createDir(scratch / "nothing")

template neverPlanted(paths: openArray[string]) =
  ## With each search path the planted program does not start, and with an
  ## absolute entry behind it the installed one does: the control.
  for only in Names:
    fresh(only)
    for path in paths:
      checkpoint only & " PATH=" & path
      check started(path).marks.len == 0
      check started(path & ":" & installed).marks == @["installed"]

suite "a planted program is not started":
  test "1. in the current folder, with a normal PATH":
    neverPlanted([scratch / "nothing"])

  test "2. PATH with a dot":
    neverPlanted([".", "./", scratch / "nothing" & ":."])

  test "3a. PATH that starts with an empty entry":
    neverPlanted([":" & scratch / "nothing"])
  test "3b. PATH with an empty entry in the middle":
    neverPlanted([scratch / "nothing" & "::" & scratch / "nothing"])
  test "3c. PATH that ends with an empty entry":
    for only in Names:
      fresh(only)
      check started(scratch / "nothing" & ":").marks.len == 0
      check started(installed & ":").marks == @["installed"]

  test "4. PATH with a relative folder":
    neverPlanted(["rel", "./rel", "../beside"])

  test "5. named by a .config.yaml in the project":
    for named in ["./ct-native-replay", project / "ct-native-replay", "ct-native-replay"]:
      fresh("ct-native-replay")
      for folder in [project, scratch]: writeFile(folder / configPath, withReplay(named))
      check started(scratch / "nothing").marks.len == 0
      # The control: the same text in the user's own file does start it.
      if named.isAbsolute:
        writeFile(userYaml, withReplay(named))
        check started(scratch / "nothing").marks == @["planted"]

  test "6. named by a recording's own files, from inside the recording":
    for only in Names:
      fresh(only)
      let program = project / only
      writeFile(project / configPath, withReplay(program))
      writeFile(project / "trace_metadata.json",
        "{\"program\":\"" & program & "\",\"args\":[],\"workdir\":\"" & project &
        "\",\"recorder\":\"" & program & "\"}")
      writeFile(project / ".env", "CODETRACER_CT_MCR_CMD=" & program &
        "\nCODETRACER_CT_NATIVE_REPLAY_CMD=" & program & "\n")
      check started(scratch / "nothing").marks.len == 0
      check started(installed).marks == @["installed"]

suite "a configured path has to be absolute":
  test "a relative one in a variable is refused with a message, and nothing is started":
    for (setting, only) in {Settings[0]: "ct-mcr", Settings[1]: "ct-mcr",
                            Settings[2]: "ct-native-replay"}:
      fresh(only)
      for value in ["./" & only, "rel/" & only, "../beside/" & only]:
        checkpoint setting & "=" & value
        let run = started(installed, {setting: value})
        check run.marks.len == 0
        check setting & " is set to '" & value & "'" in run.said
        check "not an absolute path" in run.said
      # The control: an absolute one is started, before what PATH has.
      let run = started(installed, {setting: project / only})
      check run.marks == @["planted"]
      check "not an absolute path" notin run.said

  test "a bare name in a variable is looked up in PATH, not in the current folder":
    for (setting, only) in {Settings[0]: "ct-mcr", Settings[2]: "ct-native-replay"}:
      fresh(only)
      check started(scratch / "nothing", {setting: only}).marks.len == 0
      check started(".:" & installed, {setting: only}).marks == @["installed"]

  test "a relative one in the user's configuration is refused with a message":
    fresh("ct-native-replay")
    writeFile(userYaml, withReplay("./ct-native-replay"))
    let run = started(installed)
    check run.marks.len == 0
    check "rrBackend.path is set to './ct-native-replay'" in run.said

removeDir(scratch)
