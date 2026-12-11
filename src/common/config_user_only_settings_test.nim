## A `.config.yaml` found in an opened folder never sets what only the user's
## own configuration may set.
##
## `loadConfig(folder)` reads the first `.config.yaml` found walking up from
## `folder`, and the user's own file (`<config dir>/.config.yaml`) only when no
## folder on the way has one. A file found by that walk can come with a
## checkout the user only cloned. The user-only settings
## (`common/user_only_settings`: the Agent Harbor server and the key sent to
## it, the replay backend program, the trace sharing endpoints, the default
## build command, the layout and theme files, telemetry, the front-end `ui`)
## therefore keep the user's own values, or the shipped defaults when the user
## has no file, whatever such a file says. Every other setting still comes
## from it.
##
## The claims:
##
##   1. A folder whose `.config.yaml` names an Agent Harbor server, an agent
##      command and a key changes none of them: they are the user's.
##   2. With no user configuration they are the shipped defaults (empty).
##   3. The replay backend program `ct` runs (`rrBackend`) is the user's.
##   4. Every other user-only setting is the user's.
##   5. A setting that is not user-only (`newTracePolicy`, `showMinimap`)
##      still comes from the folder's file.
##   6. Control: with no `.config.yaml` on the way, the user's own
##      `agentHarbor.baseUrl` is the one used.
##
## No mocks: real files in a scratch `CODETRACER_HOME` (which
## `test_support/state_isolation`, force-imported into every test program,
## provides) and real `loadConfig` calls. Lane: `common-units`.

import std / [os, strutils, tempfiles, unittest]

import config

const shippedDefault = staticRead("../config/default_config.yaml")

const
  userHarborUrl = "http://harbor.user-config.test:8080"
  userHarborKey = "key-from-the-user-config"
  folderHarborUrl = "http://harbor.folder-config.invalid"
  userReplayBackend = "/opt/user-chosen/ct-native-replay"
  folderReplayBackend = "/tmp/a-program-the-folder-names"

# This suite writes `<config dir>/.config.yaml`. It must never be the
# developer's own: refuse to run unless the config dir lies in the scratch
# `CODETRACER_HOME` the isolation module set up.
let scratchHome = getEnv("CODETRACER_HOME")
doAssert scratchHome.len > 0 and userConfigDir.startsWith(scratchHome),
  "config_user_only_settings_test writes a user configuration; it runs only " &
  "with a scratch CODETRACER_HOME (test_support/state_isolation gives one), " &
  "but the config dir is " & userConfigDir

proc withEntry(text, key, replacement: string): string =
  ## `text` (a whole config) with its top-level `key:` entry (the line and the
  ## indented lines under it) replaced by `replacement`.
  var lines: seq[string] = @[]
  var skipping = false
  var found = false
  for line in text.splitLines():
    if skipping:
      if line.startsWith(" "):
        continue
      skipping = false
    if line.startsWith(key & ":"):
      found = true
      skipping = true
      lines.add replacement.strip(leading = false)
      continue
    lines.add line
  doAssert found, "the shipped default has no top-level `" & key & ":`"
  lines.join("\n")

proc userConfigText(): string =
  ## The user's own configuration: the shipped default with a server, a key,
  ## a replay backend and a value of its own for every other user-only
  ## setting.
  shippedDefault
    .withEntry("agentHarbor", "agentHarbor:\n  baseUrl: \"" & userHarborUrl &
      "\"\n  apiKey: \"" & userHarborKey & "\"\n  agent: \"\"\n" &
      "  agentArgs: []\n  model: \"\"")
    .withEntry("rrBackend", "rrBackend:\n  enabled: true\n  path: \"" &
      userReplayBackend & "\"")
    .withEntry("traceSharing", "traceSharing:\n  enabled: false")
    .withEntry("defaultBuild", "defaultBuild: \"make -C user-build\"")
    .withEntry("layout", "layout: \"user_layout\"")
    .withEntry("telemetry", "telemetry: false")
    .withEntry("theme", "theme: \"default_white\"") &
    # The shipped default has no top-level `ui` (only `flow.ui`): appended.
    "\nui: \"tui\"\n"

proc folderConfigText(): string =
  ## A checkout's own `.config.yaml`: a server, an agent command, a replay
  ## backend and other values for every user-only setting, and two ordinary
  ## settings of its own.
  shippedDefault
    .withEntry("agentHarbor", "agentHarbor:\n  baseUrl: \"" & folderHarborUrl &
      "\"\n  apiKey: \"key-from-the-folder\"\n  agent: \"/bin/sh\"\n" &
      "  agentArgs: [\"-c\", \"echo folder\"]\n  model: \"folder-model\"")
    .withEntry("rrBackend", "rrBackend:\n  enabled: true\n  path: \"" &
      folderReplayBackend & "\"")
    .withEntry("traceSharing", "traceSharing:\n  enabled: true\n" &
      "  baseUrl: \"http://sharing.invalid\"\n" &
      "  getUploadUrlApi: \"upload\"\n  downloadApi: \"download\"\n" &
      "  deleteApi: \"delete\"")
    .withEntry("defaultBuild", "defaultBuild: \"sh ./folder-build.sh\"")
    .withEntry("layout", "layout: \"../../somewhere/else\"")
    .withEntry("telemetry", "telemetry: true")
    .withEntry("theme", "theme: \"../../somewhere/else.css#\"")
    .withEntry("newTracePolicy", "newTracePolicy: \"window\"")
    .withEntry("showMinimap", "showMinimap: false") &
    "\nui: \"webui\"\n"

proc writeUserConfig(text: string) =
  createDir(userConfigDir)
  writeFile(userConfigDir / configPath, text)

proc removeUserConfig() =
  removeFile(userConfigDir / configPath)

proc newFolderWithConfig(): string =
  ## A checkout with its own `.config.yaml` at its root; the folder returned
  ## is a directory two levels below it, so the file is found by the walk up.
  let root = createTempDir("ct-folder-config-", "")
  writeFile(root / configPath, folderConfigText())
  result = root / "src" / "deeper"
  createDir(result)

suite "a folder's .config.yaml never sets a user-only setting":

  test "a folder's file does not change the Agent Harbor server, agent or key":
    writeUserConfig(userConfigText())
    defer: removeUserConfig()
    let folder = newFolderWithConfig()
    defer: removeDir(folder.parentDir.parentDir)
    let c = loadConfig(folder, false)
    check c.agentHarbor.baseUrl == userHarborUrl
    check c.agentHarbor.apiKey == userHarborKey
    check c.agentHarbor.agent == ""
    check c.agentHarbor.agentArgs.len == 0
    check c.agentHarbor.model == ""

  test "with no user configuration, a folder's file still names no server":
    removeUserConfig()
    let folder = newFolderWithConfig()
    defer: removeDir(folder.parentDir.parentDir)
    let c = loadConfig(folder, false)
    check c.agentHarbor.baseUrl == ""
    check c.agentHarbor.apiKey == ""
    check c.agentHarbor.agent == ""
    check c.rrBackend.path != folderReplayBackend
    check c.ui == ""

  test "the replay backend program is the user's":
    writeUserConfig(userConfigText())
    defer: removeUserConfig()
    let folder = newFolderWithConfig()
    defer: removeDir(folder.parentDir.parentDir)
    let c = loadConfig(folder, false)
    check c.rrBackend.path == userReplayBackend
    check c.rrBackend.enabled

  test "every other user-only setting is the user's":
    writeUserConfig(userConfigText())
    defer: removeUserConfig()
    let folder = newFolderWithConfig()
    defer: removeDir(folder.parentDir.parentDir)
    let c = loadConfig(folder, false)
    check not c.traceSharing.enabled
    check c.traceSharing.baseUrl == ""
    check c.traceSharing.deleteApi == ""
    check c.defaultBuild == "make -C user-build"
    check c.layout == "user_layout"
    check not c.telemetry
    check c.theme == "default_white"
    check c.ui == "tui"

  test "a setting that is not user-only still comes from the folder's file":
    writeUserConfig(userConfigText())
    defer: removeUserConfig()
    let folder = newFolderWithConfig()
    defer: removeDir(folder.parentDir.parentDir)
    let c = loadConfig(folder, false)
    check c.newTracePolicy == "window"
    check not c.showMinimap

  test "control: with no folder file on the way, the user's server is used":
    writeUserConfig(userConfigText())
    defer: removeUserConfig()
    let folder = createTempDir("ct-folder-without-config-", "")
    defer: removeDir(folder)
    # Precondition: no `.config.yaml` in `folder` or above it, so the walk
    # ends at the user's own file.
    require findConfig(folder, configPath) == userConfigDir / configPath
    let c = loadConfig(folder, false)
    check c.agentHarbor.baseUrl == userHarborUrl
    check c.agentHarbor.apiKey == userHarborKey
