## common/user_config_location.nim — THE one place CodeTracer's settings are
## read from and written to (SEC-895).
##
## The rule: CodeTracer's settings come ONLY from the user's own
## configuration — `$CODETRACER_CONFIG_TOML` when the user names a file
## explicitly, else `<config dir>/config.toml` (`ct_home.ctConfigDir`:
## `$CODETRACER_HOME/config`, `$XDG_CONFIG_HOME/codetracer` or
## `~/.config/codetracer`), with the legacy `<config dir>/.config.yaml` read
## only while no `config.toml` exists. Nothing is ever discovered by walking
## up from the working directory or from an opened folder: `config.toml` is a
## very common file name (static-site generators, build tools and this very
## repository carry one), and a file found that way would be read as the
## user's settings, and rewritten by the loaders' repair path.
##
## Every loader goes through this module: `ct` (`common/config`), the
## desktop's main process (`index/config`, `index/config_sync`), GPUI, the
## terminal, zgui (`window_policy.findUserConfigFile`), `ct`'s UI selection
## (`ct/launch/ui_dispatch`) and the extensions configuration
## (`common/extensions_config`). `user_config_location_test.nim` holds them to
## it with a foreign `config.toml` placed in the working directory and its
## parents.
##
## Compiles for the C backend and for Node (the desktop's main process).

import std/[os, strutils]
import ./ct_home
import ./env as ct_env

const
  ConfigTomlEnvVar* = "CODETRACER_CONFIG_TOML"
    ## An explicit path to the user's `config.toml`, for a configuration
    ## kept somewhere other than the config dir. Set by the user, never
    ## derived from a folder.
  UserConfigFileMode* = 0o600
    ## The mode a NEW user configuration file is created with: it can hold
    ## the Agent Harbor API key, so it is the user's alone. (An existing
    ## file keeps its own mode: `config_file_write`.)
  UserConfigTomlName* = "config.toml"
  LegacyUserConfigYamlName* = ".config.yaml"

proc userConfigTomlFile*(): string =
  ## The user's `config.toml`: `$CODETRACER_CONFIG_TOML`, else
  ## `<config dir>/config.toml`. Whether or not it exists yet — this is also
  ## where the Settings page and the first-run install write.
  ## A RELATIVE `$CODETRACER_CONFIG_TOML` is ignored: it would name a file
  ## relative to whatever folder CodeTracer was started in.
  let explicit = ct_env.get(ConfigTomlEnvVar)
  if explicit.len > 0 and isAbsolute(explicit): explicit
  else: ctConfigDir() / UserConfigTomlName

proc userLegacyConfigYamlFile*(): string =
  ## The user's legacy `<config dir>/.config.yaml`. Read (and imported into
  ## `config.toml` once) only while `config.toml` is absent; never written.
  ctConfigDir() / LegacyUserConfigYamlName

when not defined(js):
  # Filesystem probes: the C backend only (the desktop main process uses
  # `fs.existsSync` over the two paths above).
  proc existingUserConfigFile*(): string =
    ## The user's configuration file that exists: `config.toml`, else the
    ## legacy `.config.yaml`, else "" (a fresh install: the shipped defaults).
    let toml = userConfigTomlFile()
    if fileExists(toml): return toml
    let yaml = userLegacyConfigYamlFile()
    if fileExists(yaml): return yaml
    ""

  proc isUserConfigFile*(path: string): bool =
    ## Whether `path` is one of the user's own configuration files — the only
    ## files any loader may ever write. A path that cannot be resolved counts
    ## as foreign.
    if path.len == 0:
      return false
    try:
      let p = normalizedPath(absolutePath(path))
      p == normalizedPath(absolutePath(userConfigTomlFile())) or
        p == normalizedPath(absolutePath(userLegacyConfigYamlFile()))
    except CatchableError:
      false

  proc holdsSecret(text: string): bool =
    ## Whether the configuration text gives a secret a value (today: the
    ## Agent Harbor API key, `apiKey = "..."` in TOML or `apiKey: ...` in
    ## the legacy YAML).
    for raw in text.splitLines():
      let line = raw.strip()
      if line.startsWith("#"): continue
      for sep in ["=", ":"]:
        let i = line.find(sep)
        if i > 0 and line[0 ..< i].strip() in ["apiKey", "agentHarbor.apiKey"]:
          let v = line[i + 1 .. ^1].strip().strip(chars = {'"', '\''})
          if v.len > 0: return true
    false

  proc tightenUserConfigMode*(path, text: string): string =
    ## SEC-895: a user configuration file that holds a secret must be the
    ## user's alone. When `path` (whose content is `text`) is readable by
    ## group or others AND holds one, its group/other bits are removed; the
    ## returned note says so (or why it could not be done). "" when nothing
    ## was needed. A file without a secret keeps the mode the user chose.
    when defined(posix):
      if path.len == 0 or not fileExists(path) or not holdsSecret(text):
        return ""
      try:
        let perms = getFilePermissions(path)
        let wide = perms * {fpGroupRead, fpGroupWrite, fpGroupExec,
                            fpOthersRead, fpOthersWrite, fpOthersExec}
        if wide.len == 0:
          return ""
        setFilePermissions(path, perms - wide)
        return path & " holds the Agent Harbor API key and was readable by " &
          "other users; its mode is now user-only"
      except CatchableError as e:
        return path & " holds the Agent Harbor API key and is readable by " &
          "other users; could not restrict it: " & e.msg
    else:
      ""
