## host/config_file.nim — Native host persistence & live-watch for CodeTracer's
## backing `config.toml` configuration file (`CFG-AREQ2`).
##
## Owns:
## - Locating the user's `config.toml` (`ctConfigDir() / "config.toml"`), with
##   clean read/import fallback from legacy `.config.yaml` when `config.toml`
##   does not exist yet.
## - Reading and writing `config.toml` exclusively through
##   `common/config_file_write` so user symlinks, hardlinks, Stow dotfiles,
##   and file permissions survive every edit.
## - Stamp-based change detection (`hasExternalChange`) so native front-ends
##   (GPUI, TUI) live-reload external edits cleanly between frames and retry
##   once on concurrent-edit conflict when persisting a single-key change.

import std/[os, times]

import ../../../common/[config_file_write, config_toml, user_config_location]

export config_toml, config_file_write

const
  ShippedDefaultConfigToml* = staticRead("../../../config/default_config.toml")
    ## Shipped `default_config.toml` embedded at compile time so native
    ## front-ends always have an authoritative starting document.

type
  ConfigFileWatch* = object
    path*: string
    exists*: bool
    stamp*: ConfigStamp
    mtime*: Time
    migratedFromYaml*: bool
    lastText*: string
    readError*: string

proc defaultTomlConfigPath*(): string =
  ## The user's `config.toml` (SEC-895: `common/user_config_location`).
  userConfigTomlFile()

proc legacyYamlConfigPath*(): string =
  userLegacyConfigYamlFile()

proc mtimeOf(path: string): Time =
  try: getLastModificationTime(path)
  except CatchableError: Time()

proc loadOrInitConfigFile*(path = defaultTomlConfigPath();
                           legacyYamlPath = ""): ConfigFileWatch =
  ## Load `config.toml` at `path`. If `path` does not exist yet:
  ## 1. If a legacy `.config.yaml` exists (either `legacyYamlPath` or
  ##    `<parentDir(path)>/.config.yaml`), cleanly import it into TOML text
  ##    and write `path` via `config_file_write` (leaving the legacy YAML file
  ##    untouched).
  ## 2. Otherwise initialize from `ShippedDefaultConfigToml`.
  result = ConfigFileWatch(path: path)
  let r = readConfigFile(path)
  if not r.ok:
    result.readError = r.message
    result.lastText = ShippedDefaultConfigToml
    return
  if r.exists:
    let tightened = tightenUserConfigMode(path, r.text)
    if tightened.len > 0:
      result.readError = tightened
    result.exists = true
    result.stamp = r.stamp
    result.mtime = mtimeOf(path)
    result.lastText = r.text
    return

  # `config.toml` does not exist yet: check legacy `.config.yaml` beside it.
  let yamlCandidate =
    if legacyYamlPath.len > 0: legacyYamlPath
    elif path == defaultTomlConfigPath(): legacyYamlConfigPath()
    else: path.parentDir / ".config.yaml"
  let legacyRead = readConfigFile(yamlCandidate)
  if legacyRead.ok and legacyRead.exists and legacyRead.text.len > 0:
    let migrated = yamlConfigToToml(legacyRead.text)
    let wr = writeConfigFile(path, migrated, newFileMode = UserConfigFileMode)
    if wr.ok:
      let after = readConfigFile(path)
      result.exists = after.exists
      result.stamp = after.stamp
      result.mtime = mtimeOf(path)
      result.lastText = migrated
      result.migratedFromYaml = true
      return
    else:
      # Fallback to in-memory migrated text even if path is read-only.
      result.lastText = migrated
      result.migratedFromYaml = true
      result.readError = wr.failureText
      return

  # Neither exists: start from shipped defaults (do not overwrite until first
  # write, or create on demand).
  result.exists = false
  result.stamp = r.stamp
  result.lastText = ShippedDefaultConfigToml

proc hasExternalChange*(w: ConfigFileWatch): bool =
  ## Check whether the file on disk was created, deleted, or modified compared
  ## to `w.stamp` (content-sensitive via `readConfigFile`).
  let nowExists = fileExists(w.path)
  if nowExists != w.exists:
    return true
  if not nowExists:
    return false
  let curMtime = mtimeOf(w.path)
  if curMtime != w.mtime:
    return true
  let r = readConfigFile(w.path)
  r.ok and r.stamp != w.stamp

proc reloadConfigFile*(w: var ConfigFileWatch): tuple[changed: bool; text, error: string] =
  ## Re-read `w.path` from disk if changed.
  let r = readConfigFile(w.path)
  if not r.ok:
    w.readError = r.message
    return (false, w.lastText, r.message)
  if r.exists == w.exists and r.stamp == w.stamp:
    return (false, w.lastText, "")
  w.exists = r.exists
  w.stamp = r.stamp
  w.mtime = if r.exists: mtimeOf(w.path) else: Time()
  w.readError = ""
  w.lastText = if r.exists: r.text else: ShippedDefaultConfigToml
  (true, w.lastText, "")

proc writeTomlConfigKey*(w: var ConfigFileWatch; dottedKey: string;
                         val: TomlValue): tuple[ok: bool; text, error: string] =
  ## Comment-preserving single-key update written through `config_file_write`.
  ## Retries once over a fresh read if `cwoConflict` signals a concurrent edit.
  for attempt in 0 .. 1:
    let cur = readConfigFile(w.path)
    if not cur.ok:
      return (false, w.lastText, cur.message)
    let baseText = if cur.exists and cur.text.len > 0: cur.text
                   else: ShippedDefaultConfigToml
    let updated = updateTomlKey(baseText, dottedKey, val)
    let wr = writeConfigFile(w.path, updated, cur.stamp, newFileMode = UserConfigFileMode)
    if wr.ok:
      let fresh = readConfigFile(w.path)
      w.exists = fresh.exists
      w.stamp = fresh.stamp
      w.mtime = mtimeOf(w.path)
      w.lastText = updated
      w.readError = ""
      return (true, updated, "")
    if wr.outcome != cwoConflict or attempt == 1:
      return (false, w.lastText, wr.failureText)
  (false, w.lastText, "concurrent edit conflict")

proc writeTomlConfigText*(w: var ConfigFileWatch;
                          newText: string): tuple[ok: bool; error: string] =
  ## Persist full TOML text through `config_file_write` and refresh watch stamp.
  let wr = writeConfigFile(w.path, newText, w.stamp, newFileMode = UserConfigFileMode)
  if not wr.ok:
    return (false, wr.failureText)
  let fresh = readConfigFile(w.path)
  w.exists = fresh.exists
  w.stamp = fresh.stamp
  w.mtime = mtimeOf(w.path)
  w.lastText = newText
  w.readError = ""
  (true, "")

# ---------------------------------------------------------------------------
# keybindings.json, as the Settings page edits it (`CFG-AREQ3`)
# ---------------------------------------------------------------------------

proc readKeybindingsForEdit*(path: string): tuple[ok, exists: bool; text: string] =
  ## The file's current text, read before a shortcut edit
  ## (`SettingsPageVM.onKeybindingsRefresh`): an edit starts from the disk.
  let r = readConfigFile(path)
  if not r.ok:
    return (false, false, "")
  (true, r.exists, if r.exists: r.text else: "")

proc writeKeybindingsEdit*(path, text, baseText: string;
                           baseExists: bool): string =
  ## Write the Settings page's edit of `keybindings.json` through
  ## `config_file_write`, ONLY if the file still holds `baseText` (or is still
  ## absent, when `not baseExists`): an edit made outside CodeTracer since
  ## the page read the file is never overwritten. "" or why it was not
  ## written.
  let expected = if baseExists: stampOf(baseText) else: absentStamp()
  let wr = writeConfigFile(path, text, expected)
  if wr.ok: ""
  elif wr.outcome == cwoConflict:
    "keybindings.json changed on disk since it was loaded; the page now " &
      "shows the file's current bindings, try again"
  else: wr.failureText
