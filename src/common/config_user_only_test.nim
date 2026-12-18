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
##      leaves the parent's file as it was (bytes and modification time), with
##      nothing added beside it. (A loader that found that file would fail to
##      parse it and REPLACE it with the shipped default.)
##   2b. First run: with no user file and a `.config.yaml` in a parent of the
##      working folder, `loadConfig` creates the user's `config.toml` from the
##      shipped default and leaves the parent's file untouched. Run in a child
##      process of this binary, because the shipped default's location
##      (`CODETRACER_PREFIX`) is fixed when the process starts.
##   3. `window_policy.findUserConfigFile` names only the user's file.
##   4. `[extensions]` (`loadExtensionsConfig`) is read from the user's
##      `config.toml`, never from one in a parent of the working folder or of
##      the `startDir` it is given.
##   5. Controls: the user's own files ARE read (claims 1 and 4 see their
##      values), so the refusals above are not vacuous.
##   6. Settings files are private: `config_file_write` creates them 0600,
##      and an existing one other users can read is made 0600 when it is
##      read or written through it, when `loadConfig` reads the user's
##      `.config.yaml`, and when `[extensions]` is read from the user's
##      `config.toml` (an explicitly named file is left alone).
##   7. A RELATIVE `CODETRACER_HOME` or `XDG_CONFIG_HOME` is ignored, as the
##      XDG Base Directory specification requires: it would otherwise be
##      resolved against the working folder.
##
## No mocks: real files under a scratch `CODETRACER_HOME`. Lane: common-units.

import std / [os, osproc, posix, streams, strtabs, strutils, times, unittest]

import config, config_file_write, ct_home, extensions_config, window_policy

const
  userHarborUrl = "http://harbor.user-config.test:8080"
  folderHarborUrl = "http://harbor.folder-config.invalid"
  userMarketplace = "https://mirror.user-config.test"
  folderMarketplace = "https://marketplace.folder-config.invalid"

const FirstRunChild = "--sec895-first-run-child"

if paramCount() >= 1 and paramStr(1) == FirstRunChild:
  # Claim 2b's child: one first-run `loadConfig` from the working folder,
  # printing the Agent Harbor server it was given.
  let c = loadConfig(folder = getCurrentDir(), inTest = false)
  echo "baseUrl=", (if c.isNil: "<nil>" else: c.agentHarbor.baseUrl)
  quit(0)

# This suite writes `<config dir>/.config.yaml` and `config.toml`. They must
# never be the developer's own: refuse to run unless the config dir lies in a
# scratch `CODETRACER_HOME` (the lane gives every file one).
let scratchHome = getEnv("CODETRACER_HOME")
doAssert scratchHome.len > 0 and userConfigDir.startsWith(scratchHome),
  "config_user_only_test writes a user configuration; it runs only with a " &
  "scratch CODETRACER_HOME, but the config dir is " & userConfigDir

const shippedDefault = staticRead("../config/default_config.yaml")
const shippedDefaultToml = staticRead("../config/default_config.toml")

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

proc snapshot(dir: string): seq[(string, string, times.Time)] =
  ## Every file under `dir` with its bytes and modification time.
  for path in walkDirRec(dir, relative = true):
    result.add((path, readFile(dir / path), getLastModificationTime(dir / path)))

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

proc modeOf(path: string): int =
  var st: Stat
  doAssert stat(path.cstring, st) == 0, path
  int(st.st_mode) and 0o777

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

  test "first run: the user's file is created; a .config.yaml in a parent of the working folder is untouched":
    let prefix = root / "prefix"
    createDir(prefix / "config")
    const shippedUrl = "http://harbor.shipped-default.test"
    writeFile(prefix / "config" / defaultConfigPath, withHarborUrl(shippedUrl))
    const tomlMarker = "[agentHarbor]\nbaseUrl = \"\""
    doAssert tomlMarker in shippedDefaultToml, "the shipped TOML default changed shape"
    let shippedToml = shippedDefaultToml.replace(tomlMarker,
      "[agentHarbor]\nbaseUrl = \"" & shippedUrl & "\"")
    writeFile(prefix / "config" / defaultTomlConfigPath, shippedToml)
    writeFile(parent / configPath, withHarborUrl(folderHarborUrl))
    check not fileExists(userYaml)
    check not fileExists(userToml)
    let before = snapshot(parent)
    var env = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): env[k] = v
    env["CODETRACER_PREFIX"] = prefix
    let p = startProcess(getAppFilename(), workingDir = cwd,
                         args = [FirstRunChild], env = env,
                         options = {poStdErrToStdOut})
    let output = p.outputStream.readAll()
    let rc = p.waitForExit()
    p.close()
    checkpoint output
    check rc == 0
    check ("baseUrl=" & shippedUrl) in output          # the shipped default, not the folder's
    check fileExists(userToml)                         # created in the user's directory
    check readFile(userToml) == shippedToml
    check modeOf(userToml) == 0o600                    # private from the start
    check not fileExists(userYaml)
    check snapshot(parent) == before                   # the parent's file untouched

  test "window_policy reads only the user's .config.yaml":
    writeFile(parent / configPath, "window:\n  initial: maximized\n")
    check findUserConfigFile() == ""
    writeFile(userYaml, "window:\n  initial: windowed\n")
    check findUserConfigFile() == userYaml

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

suite "SEC-895: settings files are private (0600)":
  setup:
    fresh()
    delEnv(ConfigTomlEnvVar)
    discard umask(Mode(0o022))

  teardown:
    setCurrentDir(originalDir)
    removeDir(root)

  test "a new settings file is created 0600":
    let f = userConfigDir / "sec895-new.json"
    defer: removeFile(f)
    check writeConfigFile(f, "{}").ok
    check modeOf(f) == 0o600

  test "an existing world-readable file is made 0600 when read or written":
    let f = userConfigDir / "sec895-wide.json"
    defer: removeFile(f)
    writeFile(f, "{}")
    setFilePermissions(f, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    check modeOf(f) == 0o644
    check readConfigFile(f).ok
    check modeOf(f) == 0o600
    setFilePermissions(f, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    check writeConfigFile(f, "{\"a\": 1}").ok
    check modeOf(f) == 0o600
    check readFile(f) == "{\"a\": 1}"
    # Already private: nothing to change.
    check not tightenConfigFileMode(f)

  test "loadConfig makes the user's .config.yaml 0600":
    writeFile(userYaml, withHarborUrl(userHarborUrl))
    setFilePermissions(userYaml, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    discard loadConfig(folder = cwd, inTest = false)
    check modeOf(userYaml) == 0o600

  test "the user's config.toml is made 0600; an explicitly named one is left alone":
    writeFile(userToml, "[extensions]\noffline_mode = true\n")
    setFilePermissions(userToml, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    discard loadExtensionsConfig()
    check modeOf(userToml) == 0o600
    let explicit = root / "explicit.toml"
    writeFile(explicit, "[extensions]\noffline_mode = true\n")
    setFilePermissions(explicit, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    discard loadExtensionsConfig(explicitPath = explicit)
    check modeOf(explicit) == 0o644                    # control

suite "SEC-895: a relative CODETRACER_HOME or XDG_CONFIG_HOME is ignored":
  test "relative values fall back to the default user locations":
    let saved = [("CODETRACER_HOME", getEnv("CODETRACER_HOME")),
                 ("XDG_CONFIG_HOME", getEnv("XDG_CONFIG_HOME")),
                 ("XDG_STATE_HOME", getEnv("XDG_STATE_HOME"))]
    let homeDefault = userHomeDir() / ".config" / "codetracer"
    try:
      for rel in ["ct-home", "./ct-home", "../x"]:
        checkpoint rel
        putEnv("CODETRACER_HOME", rel)
        check codetracerHome() == ""
        check ctHomeArea(chaConfig) == ""
        delEnv("CODETRACER_HOME")
        putEnv("XDG_CONFIG_HOME", rel)
        check ctConfigDir() == homeDefault
        putEnv("XDG_STATE_HOME", rel)
        check ctStateDir() == userHomeDir() / ".local" / "state" / "codetracer"
        delEnv("XDG_CONFIG_HOME")
        delEnv("XDG_STATE_HOME")
      # Controls: absolute values are honoured.
      putEnv("XDG_CONFIG_HOME", "/abs/xdg")
      check ctConfigDir() == "/abs/xdg" / "codetracer"
      delEnv("XDG_CONFIG_HOME")
      putEnv("CODETRACER_HOME", "/abs/ct-home")
      check codetracerHome() == "/abs/ct-home"
      check ctConfigDir() == "/abs/ct-home" / "config"
    finally:
      for (k, v) in saved:
        if v.len > 0: putEnv(k, v) else: delEnv(k)
