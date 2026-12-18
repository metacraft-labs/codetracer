## ui/settings_page.nim — Desktop & Web host bridge for CodeTracer's Settings
## virtual file tab (`Content.Settings`, `CFG-AREQ1`..`CFG-AREQ4`).
##
## Settings are the application's, not a replay's: the window holds ONE
## `SettingsPageVM` (`settings_page_vm.sharedSettingsPageVM`), and every
## session's `settingsVM` is that one. So every replay tab shows the user's
## values, and no tab can save a copy of the defaults over them.
##
## Connects that VM to:
## - The main editor area's virtual file tab (`openLayoutTab(Content.Settings,
##   isEditor = true, path = "ct://settings")`).
## - Main-process live TOML config sync (`CODETRACER::config-toml`,
##   `CODETRACER::config-toml-request`, `CODETRACER::config-toml-update` and
##   its answer `CODETRACER::config-toml-update-result`), with
##   `localStorage` persistence in hostless static web builds (never of a
##   `secret` setting).
## - The user's `keybindings.json` as the key router loaded it
##   (`key_router.onKeybindingsLoaded`): the page edits THAT text, and the
##   main process writes an edit only if the file still holds it
##   (`CODETRACER::keybindings-save`, answered by
##   `CODETRACER::keybindings-save-result`).
## - Live runtime propagation (`DesktopLiveKeys`): theme, word wrap, tab
##   size / indentation / caret margin, scrollbar, gutter and status bar
##   chrome, the flow overlay, and the base keymap. Every other setting is
##   saved and shown as taking effect on restart (`samRestart`), or as not
##   implemented here (`DesktopUnsupportedKeys`).
## - Interactive Keyboard Shortcuts (`key_router.chordRecorderHook`,
##   `selectDesktopKeymap`, `applyKeybindingsText`).

import std/[jsffi, strutils, tables]

import isonim/core/signals

import ../types
import ../utils
import ../renderer
import ../viewmodel/session_vm
import ../viewmodel/viewmodels/[editor_vm, settings_page_vm, editor_settings,
                                editor_chrome_settings]
import ./key_router
import ./panel_host
import ./shared_editor
import ./word_wrap

const
  ConfigTomlChannel = cstring"CODETRACER::config-toml"
  ConfigTomlRequestChannel = cstring"CODETRACER::config-toml-request"
  ConfigTomlUpdateChannel = cstring"CODETRACER::config-toml-update"
  ConfigTomlUpdateResultChannel = cstring"CODETRACER::config-toml-update-result"
  KeybindingsSaveChannel = cstring"CODETRACER::keybindings-save"
  KeybindingsSaveResultChannel = cstring"CODETRACER::keybindings-save-result"
  WebConfigStorageKey = cstring"codetracer.config.toml"

  DesktopLiveKeys* = [
    "theme", "keymap", "flow.enabled",
    "editor.wordWrap", "editor.wordWrapColumn",
    "editor.tabSize", "editor.insertSpaces", "editor.detectIndentation",
    "editor.cursorSurroundingLines",
    "editor.scrollbar.visibility",
    "editor.scrollbar.overviewRuler.enabled",
    "editor.scrollbar.overviewRuler.lanes",
    "editor.scrollbar.overviewRuler.showDiagnostics",
    "editor.scrollbar.overviewRuler.showGitChanges",
    "editor.scrollbar.overviewRuler.showExecutionLine",
    "editor.scrollbar.overviewRuler.showBreakpoints",
    "editor.scrollbar.overviewRuler.showSearchMatches",
    "editor.scrollbar.overviewRuler.showCursor",
    "editor.gutter.style", "editor.gutter.showGitChanges",
    "editor.gutter.showDiagnostics", "editor.gutter.showFoldControls",
    "editor.gutter.highlightActiveLineNumber",
    "editor.statusBar.visible", "editor.statusBar.compact",
    "editor.statusBar.showDiagnostics", "editor.statusBar.showCursorPosition",
    "editor.statusBar.showDebugPosition", "editor.statusBar.showGitBranch",
    "editor.statusBar.showLanguage", "editor.statusBar.showEncoding",
    "editor.statusBar.showIndentation", "editor.statusBar.showLineEndings",
    "editor.statusBar.showWordWrap", "editor.statusBar.showKeymapMode",
    "editor.lowLevel.demangleNimIdentifiers",
  ]
    ## What the desktop applies to the running window at once.
  DesktopUnsupportedKeys* = [
    "editor.lineNumbers", "editor.renderWhitespace", "editor.matchBrackets",
    "editor.occurrencesHighlight", "sessionsBar", "sessionsBarOverflow",
  ]
    ## Saved, but the desktop's editor does not implement them (yet); the
    ## sessions bar is the native front ends'.

var
  hostBound = false
  boundData: Data = nil

proc storageGet(k: cstring): cstring {.importjs:
  "(function(k){ try { return window.localStorage ? (window.localStorage.getItem(k) || '') : ''; } catch(e){ return ''; } })(#)".}

proc storageSet(k, v: cstring) {.importjs:
  "(function(k, v){ try { if (window.localStorage) window.localStorage.setItem(k, v); } catch(e){} })(#, #)".}

proc isNilOrUndefined(v: JsObject): bool {.importjs: "(# == null)".}

proc withoutSecrets(tomlText: string): string =
  ## `tomlText` with every `secret` setting removed: what the hostless web
  ## build may keep in `localStorage` (readable by any script of the origin).
  result = tomlText
  for d in AllSettingDescriptors:
    if d.secret:
      result = removeTomlKey(result, d.key)

proc setConfigValue(data: Data; dottedKey: string; val: TomlValue) =
  ## Keep the window's loaded configuration (`data.config`) equal to the
  ## page, so everything that reads it at render time (status bar, flow
  ## overlay, generated-code demangling, new editors) sees the change.
  if data.isNil or data.config.isNil: return
  var cur = cast[JsObject](data.config)
  let parts = dottedKey.split('.')
  for i in 0 ..< parts.len - 1:
    let seg = cstring(parts[i])
    if isNilOrUndefined(cur[seg]):
      cur[seg] = newJsObject()
    cur = cur[seg]
  let leaf = cstring(parts[^1])
  case val.kind
  of tvString: cur[leaf] = toJs(cstring(val.strVal))
  of tvInt: cur[leaf] = toJs(int(val.intVal))
  of tvFloat: cur[leaf] = toJs(val.floatVal)
  of tvBool: cur[leaf] = toJs(val.boolVal)
  of tvArray:
    var arr: seq[cstring] = @[]
    for item in val.arrayVal: arr.add cstring(item.asString())
    cur[leaf] = toJs(arr)

proc applyTheme(data: Data; themeVal: string) =
  let normalized = themeVal.strip()
  if normalized.len == 0:
    return
  if not data.isNil and not data.config.isNil:
    data.config.theme = cstring(normalized)
  loadTheme(cstring(normalized))

proc applyEditorRuntime(data: Data; vm: SettingsPageVM) =
  ## The `editor` block of the page's TOML onto every open editor: word wrap,
  ## tab size / indentation / caret margin, and the chrome.
  let es = editorSettingsOfConfigText(vm.tomlText.val).settings
  applyEditorSettingsToAll(es)
  setConfiguredWordWrap(data, es.wordWrap)
  applyChromeSettingsToAll(editorChromeSettingsOfConfigText(vm.tomlText.val).settings)

proc applyRuntimeSetting(data: Data; vm: SettingsPageVM; key: string;
                         val: TomlValue) =
  setConfigValue(data, key, val)
  if key == "theme":
    applyTheme(data, val.asString())
  elif key.startsWith("editor."):
    applyEditorRuntime(data, vm)
  if key in DesktopLiveKeys:
    redrawAll()

proc hydrateKeybindings(vm: SettingsPageVM) =
  ## The page starts from the user's `keybindings.json` exactly as the router
  ## loaded it — never from an empty file.
  if not keybindingsLoaded:
    return
  if vm.keybindingsJsonText.val != lastKeybindingsText or
     vm.keybindingsFileExists.val != lastKeybindingsExists:
    vm.reloadKeybindingsJson(lastKeybindingsText, lastKeybindingsExists)

proc bindSettingsPageHost*(data: Data; session: SessionViewModel) =
  ## Wire the window's Settings VM to Desktop IPC / Web storage, live runtime
  ## signals, the loaded `keybindings.json` and `key_router.chordRecorderHook`.
  ## Every call asks the main process for the current TOML again, so a
  ## session bound later is shown the file's values too.
  let vm = sharedSettingsPageVM()
  if not session.isNil and session.settingsVM.isNil:
    session.settingsVM = vm
  boundData = data

  if not hostBound:
    hostBound = true
    vm.setApplyModes(DesktopLiveKeys, DesktopUnsupportedKeys)
    # The base keymap the router runs is THE mode the page shows.
    if vm.baseKeymap.val != deskRouterBase():
      vm.router.switchBase(deskRouterBase(), ksStored)
      vm.baseKeymap.val = deskRouterBase()

    # Hostless static web build: the page's TOML lives in localStorage.
    if data.isNil or data.ipc.isNil:
      let saved = $storageGet(WebConfigStorageKey)
      if saved.len > 0:
        discard vm.reloadFromExternalToml(saved)

    vm.onConfigWrite = proc(dottedKey: string; val: TomlValue;
                            fullToml: string): string =
      let d = boundData
      if not d.isNil and not d.ipc.isNil:
        # The main process merges the key into the file's current text and
        # answers on `config-toml-update-result`.
        d.ipc.send(ConfigTomlUpdateChannel, js{
          key: cstring(dottedKey),
          tomlValue: cstring(formatTomlValue(val))
        })
      else:
        storageSet(WebConfigStorageKey, cstring(withoutSecrets(fullToml)))
      ""

    vm.onRuntimeSettingChanged = proc(dottedKey: string; val: TomlValue) =
      applyRuntimeSetting(boundData, vm, dottedKey, val)

    vm.onRuntimeReload = proc(vals: Table[string, TomlValue]) =
      for k, v in vals:
        if k != "bindings":
          setConfigValue(boundData, k, v)
      if vals.hasKey("theme"):
        applyTheme(boundData, vals["theme"].asString())
      applyEditorRuntime(boundData, vm)
      redrawAll()

    vm.onKeymapModeChanged = proc(mode: BaseKeymap) =
      selectDesktopKeymap(mode)

    vm.onKeybindingsChanged = proc(jsonText, presetId, baseText: string;
                                   baseExists: bool): string =
      let d = boundData
      if d.isNil or d.ipc.isNil:
        return "keybindings.json cannot be saved without the desktop app"
      # Applied when the main process has written it and sent it back
      # (`CODETRACER::keybindings`); a refused write is answered on
      # `keybindings-save-result`.
      d.ipc.send(KeybindingsSaveChannel, js{
        text: cstring(jsonText), base: cstring(baseText),
        baseExists: baseExists})
      ""

    key_router.chordRecorderHook = proc(canonicalKey: string): bool =
      let v = sharedSettingsPageVM()
      if v.recordingOperation.val.len == 0:
        return false
      v.feedRecordedKey(canonicalKey)

    key_router.onKeybindingsLoaded = proc(text: string; exists: bool) =
      sharedSettingsPageVM().hydrateKeybindings()

    if not data.isNil and not data.ipc.isNil:
      data.ipc.on(ConfigTomlChannel, proc(sender: js; payload: js) =
        if payload.isNil or payload.isUndefined:
          return
        let v = sharedSettingsPageVM()
        if not payload[cstring"path"].isUndefined and not payload[cstring"path"].isNil:
          v.configFilePath.val = $payload[cstring"path"].to(cstring)
        if not payload[cstring"text"].isUndefined and not payload[cstring"text"].isNil:
          discard v.reloadFromExternalToml($payload[cstring"text"].to(cstring)))
      data.ipc.on(ConfigTomlUpdateResultChannel, proc(sender: js; payload: js) =
        if payload.isNil or payload.isUndefined:
          return
        sharedSettingsPageVM().reportConfigWriteResult(
          $payload[cstring"key"].to(cstring), payload[cstring"ok"].to(bool),
          $payload[cstring"error"].to(cstring)))
      data.ipc.on(KeybindingsSaveResultChannel, proc(sender: js; payload: js) =
        if payload.isNil or payload.isUndefined:
          return
        let v = sharedSettingsPageVM()
        if payload[cstring"ok"].to(bool):
          if "keybindings.json" in v.writeError.val:
            v.clearWriteError()
        else:
          v.writeError.val = "Not saved: keybindings.json — " &
            $payload[cstring"error"].to(cstring))

  vm.hydrateKeybindings()
  if not data.isNil and not data.ipc.isNil:
    data.ipc.send(ConfigTomlRequestChannel, js{})

proc openSettingsVirtualTab*(data: Data;
                             category: SettingsCategoryId = scAppearance) =
  ## Open or focus the singleton Settings virtual file tab in the main editor
  ## area (`CFG-AREQ1`), optionally jumping directly to `category` (e.g.
  ## `scKeyboardShortcuts` when invoked from Keyboard Shortcuts).
  let session = panelSession()
  bindSettingsPageHost(data, session)
  sharedSettingsPageVM().selectCategory(category)
  if not session.isNil and not session.editorVM.isNil:
    session.editorVM.openSettingsTab()
  if not data.isNil:
    data.openLayoutTab(Content.Settings, isEditor = true,
                       path = cstring(SettingsTabUri))
