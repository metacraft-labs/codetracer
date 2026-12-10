## The terminal and the GPUI window follow only an Agent Harbor server the
## user chose, never one a folder's `.config.yaml` names.
##
## Both front-ends choose their server with
## `headless_app/agent_harbor_host.chooseConfiguredServer`, whatever folder
## they run in, and pair the environment's key
## (`CODETRACER_AGENT_HARBOR_API_KEY`) with the configuration's server.
## `agentHarbor` is a user-only setting (`common/user_only_settings`): it
## comes from the user's own configuration (`<config dir>/.config.yaml`), or
## the shipped default, never from a `.config.yaml` in or above that folder.
##
## The claims:
##
##   1. Run in a folder whose `.config.yaml` names a server and a key, with
##      the environment's key set: the server chosen is the user's, and the
##      environment's key goes to it.
##   2. With no server in the user's configuration and no local daemon, no
##      server is chosen, so the environment's key goes nowhere.
##   3. Control: run in a folder without one, the user's server and the
##      user's key are chosen.
##
## No mocks: real files in the scratch `CODETRACER_HOME` (which
## `test_support/state_isolation` gives every test program), the process's
## working directory set to the folder, as a front-end runs in it, and an
## injected environment for the key and the local daemon's lookup.

import std/[os, strutils, tables, tempfiles, unittest]
import nim_agent_harbor
import ../../headless_app/agent_harbor_host
import ../../../common/config

const shippedDefault = staticRead("../../../config/default_config.yaml")

const
  userHarborUrl = "http://harbor.user-config.test:8080"
  userHarborKey = "key-from-the-user-config"
  folderHarborUrl = "http://harbor.folder-config.invalid"
  environmentKey = "key-from-the-environment"

# This suite writes `<config dir>/.config.yaml`; it must never be the
# developer's own.
let scratchHome = getEnv("CODETRACER_HOME")
doAssert scratchHome.len > 0 and userConfigDir.startsWith(scratchHome),
  "test_agent_harbor_server_user_only writes a user configuration; it runs " &
  "only with a scratch CODETRACER_HOME (test_support/state_isolation gives " &
  "one), but the config dir is " & userConfigDir

proc withHarbor(baseUrl, apiKey: string): string =
  ## The shipped default with its `agentHarbor:` block naming `baseUrl` and
  ## `apiKey`.
  var lines: seq[string] = @[]
  var skipping = false
  for line in shippedDefault.splitLines():
    if skipping:
      if line.startsWith(" "):
        continue
      skipping = false
    if line.startsWith("agentHarbor:"):
      skipping = true
      lines.add "agentHarbor:\n  baseUrl: \"" & baseUrl & "\"\n  apiKey: \"" &
        apiKey & "\"\n  agent: \"\"\n  agentArgs: []\n  model: \"\""
      continue
    lines.add line
  lines.join("\n")

proc writeUserConfig(text: string) =
  createDir(userConfigDir)
  writeFile(userConfigDir / configPath, text)

proc lookup(vars: openArray[(string, string)]): EnvLookup =
  let table = vars.toTable
  result = proc(name: string): string = table.getOrDefault(name, "")

template inFolder(folder: string; body: untyped) =
  ## Runs `body` with `folder` as the working directory, as a front-end
  ## started there.
  let previous = getCurrentDir()
  setCurrentDir(folder)
  try:
    body
  finally:
    setCurrentDir(previous)

suite "the terminal and the GPUI window follow only the user's Agent Harbor server":
  let daemonHome = createTempDir("ct-ah-home-", "")
    # Empty: no local Agent Harbor daemon is found.
  let checkout = createTempDir("ct-folder-config-", "")
  writeFile(checkout / configPath, withHarbor(folderHarborUrl, "key-from-the-folder"))
  let folder = checkout / "src"
  createDir(folder)

  test "a folder's .config.yaml does not choose the server or receive the key":
    writeUserConfig(withHarbor(userHarborUrl, ""))
    var choice: AgentHarborServerChoice
    inFolder(folder):
      choice = chooseConfiguredServer(lookup({
        "CODETRACER_AGENT_HARBOR_API_KEY": environmentKey,
        "AH_HOME": daemonHome}))
    check choice.found
    check choice.baseUrl == userHarborUrl
    check choice.apiKey == environmentKey
    check choice.origin == soConfiguration

  test "with no server of the user's, none is chosen and the key goes nowhere":
    writeUserConfig(withHarbor("", ""))
    var choice: AgentHarborServerChoice
    inFolder(folder):
      choice = chooseConfiguredServer(lookup({
        "CODETRACER_AGENT_HARBOR_API_KEY": environmentKey,
        "AH_HOME": daemonHome}))
    check not choice.found
    check choice.baseUrl == ""
    check choice.apiKey == ""

  test "control: without a folder file, the user's server and key are chosen":
    writeUserConfig(withHarbor(userHarborUrl, userHarborKey))
    let plain = createTempDir("ct-folder-without-config-", "")
    var choice: AgentHarborServerChoice
    inFolder(plain):
      choice = chooseConfiguredServer(lookup({"AH_HOME": daemonHome}))
    removeDir(plain)
    check choice.found
    check choice.baseUrl == userHarborUrl
    check choice.apiKey == userHarborKey

  removeFile(userConfigDir / configPath)
  removeDir(checkout)
  removeDir(daemonHome)
