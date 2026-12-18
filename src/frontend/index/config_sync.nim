## config_sync.nim — Desktop main-process half of CodeTracer's live TOML
## configuration sync (`CFG-AREQ2`).
##
## Mirrors `index/keybindings.nim`:
## - Locates the user's `config.toml` (`ctConfigDir() / "config.toml"`),
##   cleanly importing from legacy `.config.yaml` on first run if `config.toml`
##   does not exist yet (leaving `.config.yaml` untouched).
## - Watches `config.toml` with `fs.watchFile` (with a self-write suppression
##   window) and broadcasts `CODETRACER::config-toml` whenever an external
##   editor modifies the file.
## - Handles `CODETRACER::config-toml-request` (renderer asks for current TOML)
##   and `CODETRACER::config-toml-update` (SettingsPageVM persists a comment-
##   preserving edit strictly through `common/config_file_write`).

import
  std/[async, jsffi, os, strutils, tables],
  electron_vars, served_client,
  ../lib/[jslib, electron_lib],
  ../config as frontend_config,
  ../../common/[config_file_write, config_toml, ct_logging]

const
  ConfigTomlMessage* = "CODETRACER::config-toml"
  WatchIntervalMs = 500
  SelfWriteSuppressionMs = 750.0

var
  watchingPath = ""
  selfWriteUntilMs = 0.0
  onBaseKeymapChanged*: proc(base: string) = nil

proc notifyBaseKeymapFromToml(text: string) =
  if onBaseKeymapChanged.isNil:
    return
  let parsed = parseTomlConfig(text)
  if parsed.ok and parsed.values.hasKey("keymap"):
    let k = parsed.values["keymap"].asString().strip().toLowerAscii()
    if k.len > 0:
      onBaseKeymapChanged(k)

proc nowMs(): float {.importjs: "Date.now()".}

proc userTomlPath*(): string =
  $frontend_config.userConfigDir / "config.toml"

proc userLegacyYamlPath*(): string =
  $frontend_config.userConfigDir / ".config.yaml"

proc readOrInitTomlText*(path = userTomlPath()): tuple[
    ok: bool; text: string; migrated: bool; err: string] =
  let cur = readConfigFile(path)
  if cur.ok and cur.exists:
    return (true, cur.text, false, "")
  let legacy = readConfigFile(userLegacyYamlPath())
  if legacy.ok and legacy.exists and legacy.text.len > 0:
    let migratedText = yamlConfigToToml(legacy.text)
    let wr = writeConfigFile(path, migratedText)
    if wr.ok:
      return (true, migratedText, true, "")
    return (true, migratedText, true, wr.failureText)
  (true, frontend_config.defaultConfigToml, false, "")

proc sendConfigToml*() =
  let path = userTomlPath()
  let r = readOrInitTomlText(path)
  notifyBaseKeymapFromToml(r.text)
  if mainWindow.isNil:
    return
  mainWindow.webContents.send(cstring(ConfigTomlMessage), js{
    path: cstring(path),
    text: cstring(r.text),
    migrated: r.migrated,
    error: cstring(r.err)
  })

proc startConfigSync*() =
  ## At window startup: ensure/send `config.toml` and watch it for external edits.
  let path = userTomlPath()
  sendConfigToml()
  if watchingPath != path:
    watchingPath = path
    try:
      fs.watchFile(cstring(path), js{interval: WatchIntervalMs,
                                     persistent: false}) do (curr: js, prev: js):
        if nowMs() < selfWriteUntilMs:
          return
        forEveryClient(proc() = sendConfigToml())
    except CatchableError:
      warnPrint "config_sync: cannot watch ", path, ": ", getCurrentExceptionMsg()

proc onConfigTomlRequest*(sender: js, response: js) {.async.} =
  sendConfigToml()

proc onConfigTomlUpdate*(sender: js, response: js) {.async.} =
  ## Persist either a single-key comment-preserving update (`key` + `tomlValue`)
  ## or full TOML text (`text`) through `common/config_file_write`.
  let path = userTomlPath()
  let hasKey = not response[cstring"key"].isUndefined and
               not response[cstring"key"].isNil and
               ($cast[cstring](response[cstring"key"])).len > 0
  let hasText = not response[cstring"text"].isUndefined and
                not response[cstring"text"].isNil

  selfWriteUntilMs = nowMs() + SelfWriteSuppressionMs
  if hasKey:
    let dottedKey = $cast[cstring](response[cstring"key"])
    let rawValStr = $cast[cstring](response[cstring"tomlValue"])
    # Parse the formatted TOML value using our shared parser.
    let probe = parseTomlConfig("v = " & rawValStr & "\n")
    if not probe.ok or not probe.values.hasKey("v"):
      warnPrint "config_sync: invalid TOML value for ", dottedKey, ": ", rawValStr
      return
    let val = probe.values["v"]
    for attempt in 0 .. 1:
      let cur = readConfigFile(path)
      if not cur.ok:
        warnPrint "config_sync: cannot read ", path, ": ", cur.message
        return
      let baseText = if cur.exists and cur.text.len > 0: cur.text
                     else: readOrInitTomlText(path).text
      let next = updateTomlKey(baseText, dottedKey, val)
      let wr = writeConfigFile(path, next, cur.stamp)
      if wr.ok:
        selfWriteUntilMs = nowMs() + SelfWriteSuppressionMs
        forEveryClient(proc() = sendConfigToml())
        return
      if wr.outcome != cwoConflict or attempt == 1:
        warnPrint "config_sync: cannot write ", path, ": ", wr.failureText
        return
  elif hasText:
    let next = $cast[cstring](response[cstring"text"])
    let cur = readConfigFile(path)
    let wr =
      if cur.ok: writeConfigFile(path, next, cur.stamp)
      else: writeConfigFile(path, next)
    if not wr.ok:
      warnPrint "config_sync: cannot write ", path, ": ", wr.failureText
      return
    selfWriteUntilMs = nowMs() + SelfWriteSuppressionMs
    forEveryClient(proc() = sendConfigToml())
