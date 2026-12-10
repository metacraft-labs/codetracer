## ui/word_wrap.nim — the desktop's and the browser build's soft word wrap
## (codetracer-pm GUI/Editor-Word-Wrap.md), over the one shared value
## `viewmodels/word_wrap_setting`.
##
## * The DEFAULT is the loaded configuration's `editor:` block, read through
##   the shared `applyEntry`, so the desktop accepts and refuses exactly the
##   words the terminal and GPUI do.
## * The TOGGLE (`editor.toggle-word-wrap`: View > Word Wrap, the palette's
##   View: Toggle Word Wrap, `Alt+Z`) flips the ACTIVE editor's file; every
##   open editor showing that file follows. Both editors the pane can draw —
##   Monaco and the shared editor (`ui/shared_editor`, whose facade answers
##   Monaco's `updateOptions`) — take the same two options, `wordWrap` and
##   `wordWrapColumn`, Monaco's own names for these modes.
## * PERSISTENT sessions remember the toggles: in Electron through the main
##   process (`index/word_wrap_state`, the native state root's `word-wrap`
##   the terminal, GPUI and zgui read); in the browser build, which has no
##   state root, in the page's `localStorage` under `ct-word-wrap`, in the same
##   text. An ephemeral session reads and writes neither.

import std/[jsffi, tables]

import ../types
import ../lib/[jslib, electron_presence, logging]
import ../viewmodel/viewmodels/word_wrap_setting
import ../viewmodel/viewmodels/editor_settings
import ./layout_preference

export word_wrap_setting

const
  WordWrapLocalStorageKey* = "ct-word-wrap"

var desktopWordWrap* = initWordWrapState()
  ## This window's word wrap.
var wordWrapConfigured = false
var wordWrapListening = false
var onWordWrapChanged*: proc(path: string) = nil
  ## Set by `ui_js`: the menu and the status line re-read the state.

proc configureWordWrap*(data: Data)

proc monacoWordWrapOf*(mode: WordWrapMode): cstring =
  ## Monaco's `wordWrap` option for `mode`: the same four words.
  cstring($mode)

proc setWrapOptions(editor: JsObject; mode, column: cstring)
  {.importjs: "#.updateOptions({ wordWrap: #, wordWrapColumn: # })".}
  ## A JavaScript object literal, not a Nim `MonacoEditorOptions`: a Nim
  ## object sends every other field as `null`, which Monaco reads
  ## (`editor.monacoEditorSetReadOnly` records the measurement).

proc localStorageText(): cstring {.importjs: """(function(){
  try { return (typeof localStorage === 'undefined' || localStorage === null)
          ? '' : (localStorage.getItem('ct-word-wrap') || ''); }
  catch (_) { return ''; } })()""".}

proc setLocalStorageText(text: cstring) {.importjs: """(function(t){
  try { if (typeof localStorage !== 'undefined' && localStorage !== null)
          localStorage.setItem('ct-word-wrap', t); } catch (_) {} })(#)""".}

proc pathOf(editor: EditorViewComponent): string =
  if editor.isNil or editor.path.isNil: "" else: $editor.path

proc activeEditor*(data: Data): EditorViewComponent =
  if data.isNil or data.services.isNil or data.services.editor.isNil or
     data.ui.isNil or data.ui.editors.isNil:
    return nil
  let active = data.services.editor.active
  if active.isNil or not data.ui.editors.hasKey(active): nil
  else: data.ui.editors[active]

proc markWordWrapChecked*(node: MenuNode; on: bool) =
  ## Tick View > Word Wrap in the desktop's menu tree (the native macOS menu
  ## is built from it, and the in-page menu reads `activeWraps` itself).
  if node.isNil: return
  if node.checkable and node.action == aToggleWordWrap:
    node.checked = on
  for child in node.elements:
    markWordWrapChecked(child, on)

proc activeWordWrapPath*(data: Data): string =
  pathOf(activeEditor(data))

proc activeWraps*(data: Data): bool =
  ## Whether the active editor's file wraps: View > Word Wrap's checkmark.
  let path = activeWordWrapPath(data)
  path.len > 0 and desktopWordWrap.wrapsFor(path)

proc wrapOptionsFor*(path: string): tuple[wordWrap: cstring; column: int] =
  ## The two options an editor for `path` is created with.
  (monacoWordWrapOf(desktopWordWrap.modeFor(path)),
   desktopWordWrap.setting.column)

proc applyWordWrapToEditor*(data: Data; editor: JsObject; path: string) =
  ## A source editor just created for `path` (Monaco or the shared editor's
  ## facade): the configured mode, or the file's toggle.
  configureWordWrap(data)
  if editor.isNil or path.len == 0: return
  let (mode, column) = wrapOptionsFor(path)
  setWrapOptions(editor, mode, cstring($column))

proc applyWordWrapTo*(editor: EditorViewComponent) =
  ## Put the state's mode for the editor's file on the editor.
  if editor.isNil or editor.monacoEditor.isNil: return
  let (mode, column) = wrapOptionsFor(pathOf(editor))
  setWrapOptions(editor.monacoEditor.toJs, mode, cstring($column))

proc applyWordWrapToPath(data: Data; path: string) =
  if data.isNil or data.ui.isNil or data.ui.editors.isNil: return
  for _, editor in data.ui.editors:
    if pathOf(editor) == path:
      applyWordWrapTo(editor)

proc applyWordWrapToAll(data: Data) =
  if data.isNil or data.ui.isNil or data.ui.editors.isNil: return
  for _, editor in data.ui.editors:
    applyWordWrapTo(editor)

proc settingOfConfig*(config: Config): tuple[setting: WordWrapSetting;
                                             problems: seq[string]] =
  ## The `editor:` block of the loaded configuration (js-yaml's object).
  result.setting = DefaultWordWrapSetting
  if config.isNil: return
  let editorBlock = config.toJs[cstring(EditorConfigBlock)]
  if editorBlock.isNil or editorBlock.isUndefined: return
  for key in [WordWrapKey, WordWrapColumnKey, WordWrapPersistenceKey]:
    let v = editorBlock[cstring(key)]
    if v.isNil or v.isUndefined: continue
    var wordJs: cstring
    {.emit: [wordJs, " = String(", v, ");"].}
    applyEntry(result.setting, key, $wordJs, result.problems)

proc desktopEditorSettings*(data: Data): EditorSettings =
  ## The desktop's editor settings (`viewmodels/editor_settings`): the
  ## defaults with the loaded configuration's `editor:` block over them, and
  ## the layout settings the desktop remembers (`ui/layout_preference`:
  ## `word-separators`, which its command palette sets) over that, through
  ## the same resolution the terminal and GPUI use.
  result = defaultEditorSettings()
  result.wordWrap = settingOfConfig(if data.isNil: nil else: data.config).setting
  result = result.withLayoutSettings(desktopLayoutSettings())

proc setWordSeparatorsOption(editor: JsObject; separators: cstring)
  {.importjs: "#.updateOptions({ wordSeparators: # })".}
  ## Monaco's `editor.wordSeparators`, which the shared editor's facade
  ## answers too. An object literal for the reason `setWrapOptions` gives.

proc applyEditorSettingsToAll*(data: Data) =
  ## Put the desktop's editor settings on every open editor, Monaco or the
  ## shared editor: called when a setting changes (the command palette's
  ## `Word separators: …`), as an editor reads them only when it is made.
  if data.isNil or data.ui.isNil or data.ui.editors.isNil: return
  let separators = cstring(desktopEditorSettings(data).wordSeparators)
  for _, editor in data.ui.editors:
    if not editor.isNil and not editor.monacoEditor.isNil:
      setWordSeparatorsOption(editor.monacoEditor.toJs, separators)

proc restoreText(data: Data; text: string; source: string) =
  let decoded = decodeWordWrapState(text)
  if decoded.ok:
    desktopWordWrap.restore(decoded.toggled)
    applyWordWrapToAll(data)
    if not onWordWrapChanged.isNil: onWordWrapChanged("")
  else:
    cwarn "word wrap: " & decoded.message & " (in " & source & ")"

proc configureWordWrap*(data: Data) =
  ## Read the configuration once (the first editor asks), and in a
  ## persistent session the remembered toggles.
  if wordWrapConfigured: return
  wordWrapConfigured = true
  let (setting, problems) = settingOfConfig(if data.isNil: nil else: data.config)
  for p in problems: cwarn "configuration: " & p
  desktopWordWrap = initWordWrapState(setting)
  if not desktopWordWrap.remembers: return
  if inElectron and not data.isNil and not data.ipc.isNil:
    if not wordWrapListening:
      wordWrapListening = true
      data.ipc.on(cstring"CODETRACER::word-wrap", proc(event, payload: JsObject) =
        restoreText(data, $payload.text.to(cstring), $payload.path.to(cstring)))
    data.ipc.send(cstring"CODETRACER::word-wrap-request", js{})
  else:
    let text = $localStorageText()
    if text.len > 0: restoreText(data, text, "localStorage")

proc rememberWordWrap(data: Data) =
  if not desktopWordWrap.remembers: return
  let text = encodeWordWrapState(desktopWordWrap)
  if inElectron and not data.isNil and not data.ipc.isNil:
    data.ipc.send(cstring"CODETRACER::word-wrap-save", js{text: cstring(text)})
  else:
    setLocalStorageText(cstring(text))

proc toggleActiveWordWrap*(data: Data): bool =
  ## `editor.toggle-word-wrap`: the active editor's file. False when no
  ## editor is active (the router says so).
  configureWordWrap(data)
  let path = activeWordWrapPath(data)
  if path.len == 0: return false
  discard desktopWordWrap.toggle(path)
  applyWordWrapToPath(data, path)
  rememberWordWrap(data)
  if not onWordWrapChanged.isNil: onWordWrapChanged(path)
  true
