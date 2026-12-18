## SEC-895: CodeTracer's settings come ONLY from the user's own configuration
## (`common/user_config_location`). A `config.toml` or `.config.yaml` in the
## working directory or in any of its parents is NEITHER read NOR written —
## not by `ct`'s loader (`config.loadConfig`, whose repair path replaces a
## file it cannot parse), not by the front ends' finder
## (`window_policy.findUserConfigFile`), not by the extensions configuration
## (`extensions_config.findConfigToml`), and not by the native Settings page
## host (`host/config_file.loadOrInitConfigFile`).
##
## Real files on a real filesystem: a scratch CodeTracer home holds the
## user's configuration, and a scratch tree around the working directory
## holds foreign files whose bytes and modification times are compared
## before and after. Each foreign file is one `loadConfig` would previously
## have REPLACED (an unknown key, a parse error), so a regression that reads
## it also shows as a rewrite.
##
## Negative control: the "user configuration answers" assertions are each
## paired with the same call before the user file exists (it answers ""),
## so the test cannot pass on a finder that returns a fixed path.

import std/[os, strutils, times, unittest]

import ./config
import ./user_config_location
import ./window_policy
import ./extensions_config
import ../frontend/viewmodel/host/config_file

let
  scratch = getTempDir() / ("sec895-user-config-" & $getCurrentProcessId())
  home = scratch / "home"
  userDir = home / "config"
  tree = scratch / "project"
  inner = tree / "a" / "b"
  previousHome = getEnv("CODETRACER_HOME")
  previousToml = getEnv(ConfigTomlEnvVar)
  previousDir = getCurrentDir()

removeDir(scratch)
createDir(inner)
createDir(userDir)

const
  ForeignToml = "# a project's own config.toml\nconcurrent = 8\ntheme = \"foreign_theme\"\n" &
                "[agentHarbor]\nbaseUrl = \"https://foreign.invalid\"\n"
  ForeignBrokenToml = "theme = \"broken\nnot toml at all [[[\n"
  ForeignYaml = "theme: foreign_yaml_theme\nui: webui\nwindow:\n  initial: windowed\n"

type Snapshot = tuple[path, text: string; mtime: Time]

proc snap(path: string): Snapshot =
  (path, readFile(path), getLastModificationTime(path))

proc unchanged(s: Snapshot): bool =
  fileExists(s.path) and readFile(s.path) == s.text and
    getLastModificationTime(s.path) == s.mtime

# The foreign files: one in the working directory, one in each parent
# between it and the tree's root.
writeFile(inner / "config.toml", ForeignToml)
writeFile(tree / "a" / "config.toml", ForeignBrokenToml)
writeFile(tree / "config.toml", ForeignToml)
writeFile(tree / ".config.yaml", ForeignYaml)
writeFile(inner / ".config.yaml", ForeignYaml)
let foreign = @[snap(inner / "config.toml"), snap(tree / "a" / "config.toml"),
                snap(tree / "config.toml"), snap(tree / ".config.yaml"),
                snap(inner / ".config.yaml")]

putEnv("CODETRACER_HOME", home)
delEnv(ConfigTomlEnvVar)
setCurrentDir(inner)

suite "SEC-895: settings come only from the user's own configuration":

  test "with no user configuration, nothing in or above the cwd is found":
    check existingUserConfigFile() == ""
    check findUserConfigFile() == ""
    check findConfigToml(inner) == ""
    check findConfigAny() == ""
    for s in foreign: check unchanged(s)

  test "the native Settings host starts from the shipped defaults, not a foreign file":
    let w = loadOrInitConfigFile()
    check w.path == userDir / "config.toml"
    check "foreign_theme" notin w.lastText
    check not fileExists(userDir / "config.toml")
    for s in foreign: check unchanged(s)

  test "the user's config.toml is THE configuration, wherever ct runs":
    writeFile(userDir / "config.toml",
              "theme = \"user_theme\"\n[agentHarbor]\nbaseUrl = \"https://user.invalid\"\n")
    check existingUserConfigFile() == userDir / "config.toml"
    check findUserConfigFile() == userDir / "config.toml"
    check findConfigToml(inner) == userDir / "config.toml"
    let cfg = loadConfig(folder = inner, inTest = false)
    check cfg.theme == "user_theme"
    check cfg.agentHarbor.baseUrl == "https://user.invalid"
    for s in foreign: check unchanged(s)

  test "an unknown key in the user's file is ignored, not a reason to replace it":
    let text = "theme = \"user_theme\"\nconcurrent = 8\n[extensions]\nmarketplace_url = \"https://m.invalid\"\n"
    writeFile(userDir / "config.toml", text)
    let cfg = loadConfig(folder = getCurrentDir(), inTest = false)
    check cfg.theme == "user_theme"
    check readFile(userDir / "config.toml") == text
    check configLoadWarnings.len == 2
    for s in foreign: check unchanged(s)

  test "CODETRACER_CONFIG_TOML names the user's file explicitly":
    let explicit = scratch / "elsewhere" / "my.toml"
    createDir(explicit.parentDir)
    writeFile(explicit, "theme = \"explicit_theme\"\n")
    putEnv(ConfigTomlEnvVar, explicit)
    defer: delEnv(ConfigTomlEnvVar)
    check userConfigTomlFile() == explicit
    check findUserConfigFile() == explicit
    check loadConfig(folder = inner, inTest = false).theme == "explicit_theme"
    for s in foreign: check unchanged(s)

  test "isUserConfigFile accepts only the user's files":
    check isUserConfigFile(userDir / "config.toml")
    check isUserConfigFile(userDir / ".config.yaml")
    for s in foreign: check not isUserConfigFile(s.path)

  test "a NEW user config file is created 0600 (it can hold the API key)":
    let fresh = userDir / "config.toml"
    removeFile(fresh)
    var w = loadOrInitConfigFile()
    check w.writeTomlConfigKey("theme", tomlStr("default_white")).ok
    check fileExists(fresh)
    check getFilePermissions(fresh) == {fpUserRead, fpUserWrite}
    # An existing file another user can read is made private by the next
    # write (0640 -> 0600), whatever it holds.
    setFilePermissions(fresh, {fpUserRead, fpUserWrite, fpGroupRead})
    check w.writeTomlConfigKey("theme", tomlStr("default_dark")).ok
    check getFilePermissions(fresh) == {fpUserRead, fpUserWrite}
    for s in foreign: check unchanged(s)

  test "relative CODETRACER_CONFIG_TOML and XDG_CONFIG_HOME are ignored":
    putEnv(ConfigTomlEnvVar, "config.toml")   # would be the cwd's file
    check userConfigTomlFile() == userDir / "config.toml"
    delEnv(ConfigTomlEnvVar)
    let previousXdg = getEnv("XDG_CONFIG_HOME")
    delEnv("CODETRACER_HOME")
    putEnv("XDG_CONFIG_HOME", ".")            # relative: invalid per the spec
    check not userConfigTomlFile().startsWith(inner)
    check userConfigTomlFile().isAbsolute
    putEnv("XDG_CONFIG_HOME", tree)           # absolute: honoured
    check userConfigTomlFile() == tree / "codetracer" / "config.toml"
    putEnv("CODETRACER_HOME", home)
    if previousXdg.len > 0: putEnv("XDG_CONFIG_HOME", previousXdg)
    else: delEnv("XDG_CONFIG_HOME")

  test "a relative CODETRACER_HOME is ignored":
    putEnv("CODETRACER_HOME", "relative-home")
    check not userConfigTomlFile().startsWith(inner)
    check userConfigTomlFile().isAbsolute
    putEnv("CODETRACER_HOME", home)
    check userConfigTomlFile() == userDir / "config.toml"

  test "loading the user's config makes a group-readable one private":
    # `loadConfig` calls `tightenConfigFileMode` on the file it reads
    # (dropping that call turns this red): 0644 -> 0600, whatever it holds.
    let f = userDir / "config.toml"
    writeFile(f, "theme = \"default_dark\"\n")
    setFilePermissions(f, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    discard loadConfig(folder = inner, inTest = false)
    check getFilePermissions(f) == {fpUserRead, fpUserWrite}
    # The native Settings host does the same when it loads the file.
    setFilePermissions(f, {fpUserRead, fpUserWrite, fpGroupRead})
    discard loadOrInitConfigFile()
    check getFilePermissions(f) == {fpUserRead, fpUserWrite}
    for s in foreign: check unchanged(s)

  test "nothing reads <cwd>/.codetracer/ as settings":
    createDir(inner / ".codetracer")
    writeFile(inner / ".codetracer" / "config.toml", ForeignToml)
    writeFile(inner / ".codetracer" / ".config.yaml", ForeignYaml)
    writeFile(userDir / "config.toml", "theme = \"user_theme\"\n")
    check findUserConfigFile() == userDir / "config.toml"
    check loadConfig(folder = inner, inTest = false).theme == "user_theme"
    check readFile(inner / ".codetracer" / "config.toml") == ForeignToml

  test "empty CODETRACER_HOME / XDG_CONFIG_HOME / HOME never give a cwd-relative path":
    let prevXdg = getEnv("XDG_CONFIG_HOME")
    let prevHomeVar = getEnv("HOME")
    putEnv("CODETRACER_HOME", "")
    putEnv("XDG_CONFIG_HOME", "")
    check userConfigTomlFile().isAbsolute
    putEnv("HOME", "")
    check userConfigTomlFile().isAbsolute
    putEnv("HOME", "rel-home")
    check userConfigTomlFile().isAbsolute
    putEnv("HOME", prevHomeVar)
    if prevXdg.len > 0: putEnv("XDG_CONFIG_HOME", prevXdg) else: delEnv("XDG_CONFIG_HOME")
    putEnv("CODETRACER_HOME", home)

setCurrentDir(previousDir)
putEnv("CODETRACER_HOME", previousHome)
if previousToml.len > 0: putEnv(ConfigTomlEnvVar, previousToml)
removeDir(scratch)
