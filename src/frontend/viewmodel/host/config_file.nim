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

import ../../../common/[config_file_write, config_toml, ct_home]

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
  ctConfigDir() / "config.toml"

proc legacyYamlConfigPath*(): string =
  ctConfigDir() / ".config.yaml"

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
    result.exists = true
    result.stamp = r.stamp
    result.mtime = mtimeOf(path)
    result.lastText = r.text
    return

  # `config.toml` does not exist yet: check legacy `.config.yaml` beside it.
  let yamlCandidate =
    if legacyYamlPath.len > 0: legacyYamlPath
    else: path.parentDir / ".config.yaml"
  let legacyRead = readConfigFile(yamlCandidate)
  if legacyRead.ok and legacyRead.exists and legacyRead.text.len > 0:
    let migrated = yamlConfigToToml(legacyRead.text)
    let wr = writeConfigFile(path, migrated)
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
    let wr = writeConfigFile(w.path, updated, cur.stamp)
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
  let wr = writeConfigFile(w.path, newText, w.stamp)
  if not wr.ok:
    return (false, wr.failureText)
  let fresh = readConfigFile(w.path)
  w.exists = fresh.exists
  w.stamp = fresh.stamp
  w.mtime = mtimeOf(w.path)
  w.lastText = newText
  w.readError = ""
  (true, "")
