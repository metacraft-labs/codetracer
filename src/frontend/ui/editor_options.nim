## ui/editor_options.nim — the desktop's editor settings: the loaded
## configuration's `editor:` block (`viewmodels/editor_settings`), the
## options every source editor is created with, and the menu items that
## change them (`viewmodels/editor_menu`).
##
## The desktop's Monaco editor is the reference the other front ends match,
## so the settings go to Monaco as Monaco's own options (`tabSize`,
## `insertSpaces`, `detectIndentation`, `cursorSurroundingLines`,
## `renderWhitespace`, `matchBrackets`, `occurrencesHighlight`; the line
## numbers through the desktop's own `lineNumbers` function, which asks
## `lineNumberLabel`). The shared editor reads the same Monaco-shaped options.
##
## A change from the menu updates every open editor at once and is persisted
## as one `editor:` key by the main process (`CODETRACER::editor-setting`,
## which writes through the configuration writer, `common/config_file_write`).

import std/jsffi

import ../types
import ../lib/[jslib, electron_presence]
import ../viewmodel/viewmodels/[editor_settings, editor_menu, editor_display,
                                word_wrap_setting]

export editor_settings, editor_menu

var windowEditorSettings* = defaultEditorSettings()
  ## This window's editor settings.
var editorOptionsConfigured = false
var onEditorSettingsChanged*: proc() = nil
  ## Set by `ui_js`: the menu re-ticks, the editors redraw.

proc configureEditorOptions*(data: Data) =
  ## Read the configuration's `editor:` block once (the first editor asks).
  if editorOptionsConfigured: return
  editorOptionsConfigured = true
  if data.isNil or data.config.isNil: return
  let editorBlock = data.config.toJs[cstring(EditorConfigBlock)]
  if editorBlock.isNil or editorBlock.isUndefined: return
  var problems: seq[string]
  for key in [TabSizeKey, InsertSpacesKey, DetectIndentationKey,
              CursorSurroundingLinesKey, LineNumbersKey, RenderWhitespaceKey,
              MatchBracketsKey, OccurrencesHighlightKey]:
    let v = editorBlock[cstring(key)]
    if v.isNil or v.isUndefined: continue
    var word: cstring
    {.emit: [word, " = String(", v, ");"].}
    applyEditorEntry(windowEditorSettings, key, $word, problems)

proc setMonacoEditorOptions(editor: JsObject; tabSize: int; insertSpaces,
                            detectIndentation: bool; surrounding: int;
                            whitespace, brackets, occurrences: cstring)
  {.importjs: """#.updateOptions({ tabSize: #, insertSpaces: #,
      detectIndentation: #, cursorSurroundingLines: #, renderWhitespace: #,
      matchBrackets: #, occurrencesHighlight: # })""".}
  ## A JavaScript object literal, not a Nim `MonacoEditorOptions` (see
  ## `ui/word_wrap.setWrapOptions`).

proc sendEditorSetting(ipc: JsObject; key, value: cstring)
  {.importjs: "#.send('CODETRACER::editor-setting', {key: #, value: #})".}

proc applyEditorOptionsTo*(data: Data; editor: JsObject) =
  ## A source editor (Monaco, or the shared editor's facade) takes the
  ## settings: at creation, and after every change.
  configureEditorOptions(data)
  if editor.isNil: return
  let s = windowEditorSettings
  setMonacoEditorOptions(editor, s.tabSize, s.insertSpaces,
                         s.detectIndentation, s.scrollMarginOf,
                         cstring($s.renderWhitespace),
                         cstring($s.matchBrackets),
                         cstring($s.occurrencesHighlight))

proc lineNumberText*(line, caretLine: int): cstring =
  ## The gutter's number for `line` under `editor.lineNumbers`
  ## (`editor_display.lineNumberLabel`): "" while off.
  cstring(lineNumberLabel(windowEditorSettings.lineNumbers, line, caretLine))

proc isEditorItemChecked*(action: ClientAction): bool =
  ## A menu item of `editor_menu`'s ticked state now.
  let (ok, which) = parseEditorMenuAction($action)
  ok and windowEditorSettings.isChecked(which)

proc runEditorMenuAction*(data: Data; action: ClientAction) =
  ## A menu item of `editor_menu`: the setting changed, every editor told,
  ## the key persisted by the main process, the menu re-ticked.
  configureEditorOptions(data)
  let (ok, which) = parseEditorMenuAction($action)
  if not ok: return
  let o = windowEditorSettings.applyEditorMenuAction(which)
  if inElectron and not data.isNil and not data.ipc.isNil and o.ok:
    sendEditorSetting(data.ipc, cstring(o.key), cstring(o.value))
  if not onEditorSettingsChanged.isNil: onEditorSettingsChanged()

proc markEditorItemsChecked*(node: MenuNode) =
  ## Tick the editor settings' items in the desktop's menu tree (the native
  ## macOS menu is built from it, and the in-page menu asks
  ## `isEditorItemChecked` itself).
  if node.isNil: return
  if node.checkable:
    let (ok, which) = parseEditorMenuAction($node.action)
    if ok: node.checked = windowEditorSettings.isChecked(which)
  for child in node.elements:
    markEditorItemsChecked(child)
