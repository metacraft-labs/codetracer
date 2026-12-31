## A user's configuration that does not load is never moved, overwritten or
## replaced.
##
## `loadConfig` reads `<config dir>/.config.yaml` strictly against
## `ConfigObject`. A file it cannot load -- broken YAML, or a key this build
## does not know (one a newer build wrote, or a typo) -- is the user's: it may
## be a read-only link to a managed copy (home-manager, a dotfiles stow), and
## replacing it destroys their settings. So `loadConfig` leaves it exactly as
## it is, reports the file, the line and the reason on stderr, and runs with
## the shipped default in memory.
##
## The claims, each against real files under a scratch `CODETRACER_HOME`:
##
##   1. An unknown key: the file is byte-identical afterwards, nothing is
##      written beside it (no backup, no default), and the run gets the
##      shipped default (the file's own `agentHarbor.baseUrl` is not used).
##   2. Broken YAML: the same.
##   3. A read-only symlink to a managed file holding an unknown key: the link
##      and its target's bytes are unchanged; its mode only loses the group
##      and other bits, as `tightenConfigFileMode` makes every settings file
##      private.
##   4. The report names the file, the line and the unknown key (run in a
##      child process of this binary, to read its stderr).
##   5. Control: a file that loads IS read (its `agentHarbor.baseUrl` is the
##      run's), so claims 1 to 3 are not vacuous.
##
## The first run (no file yet: the shipped default is written) is unchanged and
## is covered by `config_user_only_test.nim` claim 2b.
##
## No mocks: real files and the real `loadConfig`. Lane: common-units.

import std / [os, osproc, posix, streams, strtabs, strutils, times, unittest]

import config

const
  userHarborUrl = "http://harbor.user-config.test:8080"
  ReportChild = "--no-replace-report-child"

# `loadConfig` falls back to the shipped default at `config.configDir`, which
# is `<CODETRACER_PREFIX>/config` and fixed when the process starts. Outside a
# `ct` entrypoint nothing sets CODETRACER_PREFIX (the dev environment leaves
# it out on purpose, and neither this suite's recipe nor its lane sets it), so
# the default would be `/<unknown>/config/default_config.yaml`. The suite then
# runs itself once more with the prefix set to this tree's own `src`, which
# holds `config/default_config.yaml`, as `config_user_only_test.nim` does for
# the child it starts; a prefix that already holds a default is kept.
const TreeSrc = currentSourcePath().parentDir().parentDir()
if not fileExists(configDir / defaultConfigPath):
  doAssert getEnv("CODETRACER_PREFIX") != TreeSrc,
    "config_no_replace_test: " & TreeSrc & "/config holds no " & defaultConfigPath
  var env = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): env[k] = v
  env["CODETRACER_PREFIX"] = TreeSrc
  let again = startProcess(getAppFilename(), args = commandLineParams(), env = env,
                           options = {poParentStreams})
  quit(again.waitForExit())

if paramCount() >= 1 and paramStr(1) == ReportChild:
  # Claim 4's child: one `loadConfig`, printing the server the run was given.
  let c = loadConfig(folder = getCurrentDir(), inTest = false)
  echo "baseUrl=", (if c.isNil: "<nil>" else: c.agentHarbor.baseUrl)
  quit(0)

# This suite writes `<config dir>/.config.yaml`. It must never be the
# developer's own: refuse to run unless the config dir lies in a scratch
# `CODETRACER_HOME` (the lane gives every file one).
let scratchHome = getEnv("CODETRACER_HOME")
doAssert scratchHome.len > 0 and userConfigDir.startsWith(scratchHome),
  "config_no_replace_test writes a user configuration; it runs only with a " &
  "scratch CODETRACER_HOME, but the config dir is " & userConfigDir

const shippedDefault = staticRead("../config/default_config.yaml")

proc withHarborUrl(url: string): string =
  ## The shipped default with `agentHarbor.baseUrl` set to `url`: a file that
  ## loads, and whose value shows whether it was the one read.
  const marker = "agentHarbor:\n  baseUrl: \"\""
  doAssert marker in shippedDefault, "the shipped default changed shape"
  shippedDefault.replace(marker, "agentHarbor:\n  baseUrl: \"" & url & "\"")

let
  unknownKeyBody = withHarborUrl(userHarborUrl) & "\nnotARealKey: 1\n"
  unknownKeyLine = unknownKeyBody.splitLines().find("notARealKey: 1") + 1
  brokenBody = "theme: [unclosed\nagentHarbor:\n  baseUrl: \"" & userHarborUrl & "\"\n"
  userYaml = userConfigDir / configPath
  managedDir = scratchHome / "managed"

proc snapshot(dir: string): seq[(string, string, times.Time)] =
  ## Every entry under `dir` (links not followed) with its bytes, or its link
  ## target, and its modification time.
  for path in walkDirRec(dir, yieldFilter = {pcFile, pcLinkToFile, pcLinkToDir},
                         relative = true):
    let full = dir / path
    if symlinkExists(full):
      result.add((path, "-> " & expandSymlink(full), getLastModificationTime(full)))
    else:
      result.add((path, readFile(full), getLastModificationTime(full)))

proc modeOf(path: string): int =
  var st: Stat
  doAssert stat(path.cstring, st) == 0
  int(st.st_mode) and 0o7777

proc fresh() =
  removeFile(userYaml)
  removeDir(managedDir)
  for kind, path in walkDir(userConfigDir):
    if kind in {pcFile, pcLinkToFile}: removeFile(path)
  createDir(userConfigDir)

suite "a configuration that does not load is never replaced":
  setup:
    fresh()

  teardown:
    fresh()

  test "control: a file that loads is the one read":
    writeFile(userYaml, withHarborUrl(userHarborUrl))
    let c = loadConfig(folder = getCurrentDir(), inTest = false)
    check not c.isNil
    if not c.isNil:
      check c.agentHarbor.baseUrl == userHarborUrl

  test "an unknown key leaves the file byte-identical, with nothing written beside it":
    writeFile(userYaml, unknownKeyBody)
    setFilePermissions(userYaml, {fpUserRead, fpUserWrite})
    let before = snapshot(userConfigDir)
    let c = loadConfig(folder = getCurrentDir(), inTest = false)
    check not c.isNil
    if not c.isNil:
      check c.agentHarbor.baseUrl == ""                # the shipped default
    check readFile(userYaml) == unknownKeyBody
    check snapshot(userConfigDir) == before            # no backup, no default
    check not fileExists(userConfigDir / "backup_config.yaml")

  test "broken YAML leaves the file byte-identical, with nothing written beside it":
    writeFile(userYaml, brokenBody)
    setFilePermissions(userYaml, {fpUserRead, fpUserWrite})
    let before = snapshot(userConfigDir)
    let c = loadConfig(folder = getCurrentDir(), inTest = false)
    check not c.isNil
    if not c.isNil:
      check c.agentHarbor.baseUrl == ""
    check readFile(userYaml) == brokenBody
    check snapshot(userConfigDir) == before
    check not fileExists(userConfigDir / "backup_config.yaml")

  test "a read-only link to a managed file is never replaced":
    createDir(managedDir)
    let managed = managedDir / "codetracer.yaml"
    writeFile(managed, unknownKeyBody)
    setFilePermissions(managed, {fpUserRead, fpGroupRead, fpOthersRead})
    createSymlink(managed, userYaml)
    let before = snapshot(userConfigDir)
    let modeBefore = modeOf(managed)
    let c = loadConfig(folder = getCurrentDir(), inTest = false)
    check not c.isNil
    check symlinkExists(userYaml)
    check expandSymlink(userYaml) == managed
    check readFile(managed) == unknownKeyBody
    # `tightenConfigFileMode` still makes a settings file private (0444 ->
    # 0400, through the link): its group and other bits go, nothing else.
    check modeOf(managed) == (modeBefore and 0o700)
    check snapshot(userConfigDir) == before
    setFilePermissions(managed, {fpUserRead, fpUserWrite})

  test "the report names the file, the line and the unknown key":
    writeFile(userYaml, unknownKeyBody)
    setFilePermissions(userYaml, {fpUserRead, fpUserWrite})
    let p = startProcess(getAppFilename(), args = [ReportChild],
                         options = {poStdErrToStdOut})
    let output = p.outputStream.readAll()
    let rc = p.waitForExit()
    p.close()
    checkpoint output
    check rc == 0
    check "baseUrl=\n" in output or output.endsWith("baseUrl=") or
          "baseUrl=\r\n" in output                     # the default's empty url
    check (userYaml & ":" & $unknownKeyLine & ":") in output
    check "notARealKey" in output
    check "was not changed" in output
    check readFile(userYaml) == unknownKeyBody
