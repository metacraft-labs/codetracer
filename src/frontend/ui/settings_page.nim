## ui/settings_page.nim — Desktop & Web host bridge for CodeTracer's Settings
## virtual file tab (`Content.Settings`, `CFG-AREQ1`..`CFG-AREQ4`).
##
## Connects `SessionViewModel.settingsVM` (`SettingsPageVM`) to:
## - The main editor area's virtual file tab (`openLayoutTab(Content.Settings,
##   isEditor = true, path = "ct-settings://user")`)
## - Main-process live TOML config sync (`CODETRACER::config-toml`,
##   `CODETRACER::config-toml-request`, `CODETRACER::config-toml-update`), with
##   clean `localStorage` persistence in hostless static web builds
## - Live runtime signal propagation (theme, word wrap, chrome settings, shared
##   editor toggle)
## - Interactive Keyboard Shortcuts (`key_router.chordRecorderHook`,
##   `selectDesktopKeymap`, `applyKeybindingsText`, `CODETRACER::keybindings-save`)

import std/[jsffi, strutils, tables]

import isonim/core/signals

import ../types
import ../utils
import ../renderer
import ../viewmodel/session_vm
import ../viewmodel/viewmodels/[editor_vm, settings_page_vm]
import ./key_router
import ./panel_host

const
  ConfigTomlChannel = cstring"CODETRACER::config-toml"
  ConfigTomlRequestChannel = cstring"CODETRACER::config-toml-request"
  ConfigTomlUpdateChannel = cstring"CODETRACER::config-toml-update"
  KeybindingsSaveChannel = cstring"CODETRACER::keybindings-save"
  WebConfigStorageKey = cstring"codetracer.config.toml"

var
  configIpcInstalled = false
  boundSettingsVm: SettingsPageVM = nil

proc storageGet(k: cstring): cstring {.importjs:
  "(function(k){ try { return window.localStorage ? (window.localStorage.getItem(k) || '') : ''; } catch(e){ return ''; } })(#)".}

proc storageSet(k, v: cstring) {.importjs:
  "(function(k, v){ try { if (window.localStorage) window.localStorage.setItem(k, v); } catch(e){} })(#, #)".}

proc applyThemeFromSetting(data: Data; themeVal: string) =
  let normalized = themeVal.strip()
  if normalized.len == 0:
    return
  if not data.isNil and not data.config.isNil:
    data.config.theme = cstring(normalized)
  # Apply theme CSS live without restarting CodeTracer.
  loadTheme(cstring(normalized))

proc bindSettingsPageHost*(data: Data; session: SessionViewModel) =
  ## Wire `session.settingsVM` to Desktop IPC / Web storage, live runtime
  ## signals, and `key_router.chordRecorderHook`. Safe to call repeatedly.
  if session.isNil or session.settingsVM.isNil:
    return
  let vm = session.settingsVM
  boundSettingsVm = vm

  # Hydrate from browser localStorage when running without an Electron main process.
  if data.isNil or data.ipc.isNil:
    let saved = $storageGet(WebConfigStorageKey)
    if saved.len > 0:
      discard vm.reloadFromExternalToml(saved)

  vm.onConfigWrite = proc(dottedKey: string; val: TomlValue; fullToml: string) =
    if not data.isNil and not data.ipc.isNil:
      if dottedKey.len > 0:
        data.ipc.send(ConfigTomlUpdateChannel, js{
          key: cstring(dottedKey),
          tomlValue: cstring(formatTomlValue(val))
        })
      else:
        data.ipc.send(ConfigTomlUpdateChannel, js{
          text: cstring(fullToml)
        })
    else:
      storageSet(WebConfigStorageKey, cstring(fullToml))

  vm.onRuntimeSettingChanged = proc(dottedKey: string; val: TomlValue) =
    case dottedKey
    of "theme":
      applyThemeFromSetting(data, val.asString())
    of "sharedEditor":
      if not data.isNil and not data.config.isNil:
        data.config.sharedEditor = val.asBool(true)
    of "showMinimap":
      if not data.isNil and not data.config.isNil:
        data.config.showMinimap = val.asBool(true)
    of "flow.enabled":
      if not data.isNil and not data.config.isNil:
        data.config.flow.enabled = val.asBool(true)
    else:
      discard

  vm.onRuntimeReload = proc(vals: Table[string, TomlValue]) =
    if vals.hasKey("theme"):
      applyThemeFromSetting(data, vals["theme"].asString())

  vm.onKeymapModeChanged = proc(mode: BaseKeymap) =
    selectDesktopKeymap(mode)

  vm.onKeybindingsChanged = proc(jsonText, presetId: string) =
    applyKeybindingsText(jsonText)
    if not data.isNil and not data.ipc.isNil:
      data.ipc.send(KeybindingsSaveChannel, js{text: cstring(jsonText)})

  key_router.chordRecorderHook = proc(canonicalKey: string): bool =
    if boundSettingsVm.isNil or boundSettingsVm.recordingOperation.val.len == 0:
      return false
    boundSettingsVm.feedRecordedKey(canonicalKey)

  if not configIpcInstalled and not data.isNil and not data.ipc.isNil:
    configIpcInstalled = true
    data.ipc.on(ConfigTomlChannel, proc(sender: js; payload: js) =
      if boundSettingsVm.isNil or payload.isNil or payload.isUndefined:
        return
      if not payload[cstring"path"].isUndefined and not payload[cstring"path"].isNil:
        boundSettingsVm.configFilePath.val = $payload[cstring"path"].to(cstring)
      if not payload[cstring"text"].isUndefined and not payload[cstring"text"].isNil:
        discard boundSettingsVm.reloadFromExternalToml($payload[cstring"text"].to(cstring)))
    data.ipc.send(ConfigTomlRequestChannel, js{})

proc openSettingsVirtualTab*(data: Data;
                             category: SettingsCategoryId = scAppearance) =
  ## Open or focus the singleton Settings virtual file tab in the main editor
  ## area (`CFG-AREQ1`), optionally jumping directly to `category` (e.g.
  ## `scKeyboardShortcuts` when invoked from Keyboard Shortcuts).
  let session = panelSession()
  if not session.isNil:
    if not session.settingsVM.isNil:
      bindSettingsPageHost(data, session)
      session.settingsVM.selectCategory(category)
    if not session.editorVM.isNil:
      discard session.editorVM.openSettingsTab()
  if not data.isNil:
    data.openLayoutTab(Content.Settings, isEditor = true,
                       path = cstring(SettingsTabUri))
