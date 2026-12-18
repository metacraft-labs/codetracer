## SEC-895: settings come ONLY from the user's own configuration.
##
## CodeTracer's settings files are the user's: `<config dir>/.config.yaml` and
## `<config dir>/config.toml` (`$CODETRACER_HOME/config`, else
## `$XDG_CONFIG_HOME/codetracer`, else `~/.config/codetracer`). A file with
## the same name in the working folder or any folder above it — which can
## arrive with a checkout the user only cloned — is never read, and nothing
## is ever written to it.
##
## The claims, each against real files:
##
##   1. `loadConfig` (`ct`) reads the user's `.config.yaml`, not one in a
##      parent of the working folder; `findUserConfig` names only the user's.
##   2. A malformed `.config.yaml` in a parent of the working folder is
##      neither read nor written: `loadConfig` reads the user's file and
##      leaves the parent's file byte for byte as it was, with nothing added
##      beside it. (A loader that found that file would fail to parse it and
##      REPLACE it with the shipped default.)
##   3. `window_policy.findUserConfigFile` names only the user's file.
##   4. `[extensions]` (`loadExtensionsConfig`) is read from the user's
##      `config.toml`, never from one in a parent of the working folder or of
##      the `startDir` it is given.
##   5. Controls: the user's own files ARE read (claims 1 and 4 see their
##      values), so the refusals above are not vacuous.
##
## No mocks: real files under a scratch `CODETRACER_HOME`. Lane: common-units.

import std / [os, strutils, unittest]

import config, extensions_config, window_policy

const
  userHarborUrl = "http://harbor.user-config.test:8080"
  folderHarborUrl = "http://harbor.folder-config.invalid"
  userMarketplace = "https://mirror.user-config.test"
  folderMarketplace = "https://marketplace.folder-config.invalid"

# This suite writes `<config dir>/.config.yaml` and `config.toml`. They must
# never be the developer's own: refuse to run unless the config dir lies in a
# scratch `CODETRACER_HOME` (the lane gives every file one).
let scratchHome = getEnv("CODETRACER_HOME")
doAssert scratchHome.len > 0 and userConfigDir.startsWith(scratchHome),
  "config_user_only_test writes a user configuration; it runs only with a " &
  "scratch CODETRACER_HOME, but the config dir is " & userConfigDir

const shippedDefault = staticRead("../config/default_config.yaml")

proc withHarborUrl(url: string): string =
  ## The shipped default with `agentHarbor.baseUrl` set to `url`.
  ##
  ## The `style: "rail"` and `showDiagnostics: true` lines are dropped:
  ## the shipped file has `editor.gutter.style` but the native schema
  ## (`EditorGutterConfigObj`) does not, and this suite is about WHICH file is
  ## read, not about that drift.
  const marker = "agentHarbor:\n  baseUrl: \"\""
  doAssert marker in shippedDefault, "the shipped default changed shape"
  var lines: seq[string]
  for line in shippedDefault.replace(marker,
      "agentHarbor:\n  baseUrl: \"" & url & "\"").splitLines():
    if line.strip() in ["style: \"rail\"", "showDiagnostics: true"]:
      continue
    lines.add line
  lines.join("\n")

proc snapshot(dir: string): seq[(string, string)] =
  ## Every file under `dir` with its bytes.
  for path in walkDirRec(dir, relative = true):
    result.add((path, readFile(dir / path)))

let
  root = getTempDir() / ("ct-sec895-" & $getCurrentProcessId())
  parent = root / "checkout"
  cwd = parent / "src" / "deep"
  userYaml = userConfigDir / configPath
  userToml = userConfigTomlPath()
  originalDir = getCurrentDir()

proc fresh() =
  removeDir(root)
  createDir(cwd)
  removeFile(userYaml)
  removeFile(userToml)
  createDir(userConfigDir)
  setCurrentDir(cwd)

suite "SEC-895: settings come only from the user's configuration":
  setup:
    fresh()
    delEnv(ConfigTomlEnvVar)
    delEnv(MarketplaceUrlEnvVar)

  teardown:
    setCurrentDir(originalDir)
    removeDir(root)

  test "a .config.yaml in a parent of the working folder is not read; the user's is":
    writeFile(parent / configPath, withHarborUrl(folderHarborUrl))
    check findUserConfig() == ""
    writeFile(userYaml, withHarborUrl(userHarborUrl))
    check findUserConfig() == userYaml
    for folder in [cwd, parent, getCurrentDir()]:
      checkpoint folder
      let c = loadConfig(folder = folder, inTest = false)
      check c.agentHarbor.baseUrl == userHarborUrl     # control: the user's
      check c.agentHarbor.baseUrl != folderHarborUrl

  test "a malformed .config.yaml in a parent of the working folder is neither read nor written":
    let body = "this: is: not: yaml:\n\t- [\n"
    writeFile(parent / configPath, body)
    writeFile(cwd / configPath, body)
    writeFile(userYaml, withHarborUrl(userHarborUrl))
    let before = snapshot(root)
    let c = loadConfig(folder = cwd, inTest = false)
    check not c.isNil
    if not c.isNil:
      check c.agentHarbor.baseUrl == userHarborUrl     # control: the user's
    check snapshot(root) == before                     # nothing written, nothing added
    check readFile(parent / configPath) == body
    check readFile(cwd / configPath) == body

  test "window_policy reads only the user's .config.yaml":
    writeFile(parent / configPath, "window:\n  initial: maximized\n")
    check findUserConfigFile(userConfigDir) == ""
    writeFile(userYaml, "window:\n  initial: windowed\n")
    check findUserConfigFile(userConfigDir) == userYaml

  test "[extensions] is never read from a config.toml in a parent of the working folder":
    let folderToml = "[extensions]\nmarketplace_url = \"" & folderMarketplace & "\"\n"
    writeFile(parent / "config.toml", folderToml)
    writeFile(cwd / "config.toml", folderToml)
    let before = snapshot(root)
    check findConfigToml() == ""
    for start in ["", cwd, parent]:
      checkpoint start
      let cfg = loadExtensionsConfig(startDir = start)
      check cfg.marketplaceUrl == DefaultMarketplaceUrl
      check cfg.sourcePath == ""
    # Control: the user's own config.toml is honoured.
    writeFile(userToml, "[extensions]\nmarketplace_url = \"" & userMarketplace & "\"\n")
    check findConfigToml() == userToml
    let cfg = loadExtensionsConfig(startDir = cwd)
    check cfg.marketplaceUrl == userMarketplace
    check cfg.sourcePath == userToml
    check snapshot(root) == before
