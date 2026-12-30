## viewmodels/editor_menu.nim — the editor settings' menu items, their
## actions and their checkmarks, once for every front end.
##
## codetracer-pm `GUI/Editor-Configuration-Options.md` §8.2: every editor
## setting is reachable from the menus, in the same place on the desktop,
## the terminal, GPUI and zgui. `product_menu` places the items this module
## defines; each front end routes an action it does not know to
## `applyEditorMenuAction`, re-draws, persists the outcome's key through the
## configuration writer, and ticks the items `editorMenuChecks` says are on.
## No front end decides what an item does or when it is ticked.
##
## Pure. C and JavaScript backends.

import ./editor_settings
import ./menu_vm

type
  EditorMenuAction* = enum
    ## One per menu item. The string is the `ClientAction` the desktop's
    ## menu tree carries (`common_types` `ClientAction`), and the action
    ## string the native menus dispatch.
    emaToggleRenderWhitespace = "aToggleRenderWhitespace"
    emaLineNumbersOn = "aLineNumbersOn"
    emaLineNumbersRelative = "aLineNumbersRelative"
    emaLineNumbersOff = "aLineNumbersOff"
    emaToggleInsertSpaces = "aToggleInsertSpaces"
    emaToggleDetectIndentation = "aToggleDetectIndentation"
    emaTabWidth2 = "aTabWidth2"
    emaTabWidth4 = "aTabWidth4"
    emaTabWidth8 = "aTabWidth8"
    emaCursorSurroundingLines0 = "aCursorSurroundingLines0"
    emaCursorSurroundingLines3 = "aCursorSurroundingLines3"
    emaCursorSurroundingLines5 = "aCursorSurroundingLines5"
    emaCursorSurroundingLines10 = "aCursorSurroundingLines10"
    emaToggleMatchBrackets = "aToggleMatchBrackets"
    emaToggleOccurrencesHighlight = "aToggleOccurrencesHighlight"

const
  ToggleRenderWhitespaceOperation* = "editor.toggle-render-whitespace"
    ## The operation the palette's View: Toggle Render Whitespace runs.
  ToggleRenderWhitespaceLabel* = "View: Toggle Render Whitespace"
    ## VS Code's palette title.

func parseEditorMenuAction*(action: string): tuple[ok: bool;
                                                   which: EditorMenuAction] =
  for a in EditorMenuAction:
    if $a == action: return (true, a)
  (false, emaToggleRenderWhitespace)

func isEditorMenuAction*(action: string): bool =
  parseEditorMenuAction(action).ok

# ---------------------------------------------------------------------------
# The items, as `product_menu` places them
# ---------------------------------------------------------------------------

func toggle(label: string; a: EditorMenuAction): MenuItem =
  toggleItem(label, $a)

func renderWhitespaceItem*(): MenuItem =
  ## View › Render Whitespace.
  toggle("Render Whitespace", emaToggleRenderWhitespace)

func lineNumbersFolder*(): MenuItem =
  ## View › Line Numbers › On / Relative / Off.
  folder("Line Numbers", @[
    toggle("On", emaLineNumbersOn),
    toggle("Relative", emaLineNumbersRelative),
    toggle("Off", emaLineNumbersOff)])

func indentationFolder*(): MenuItem =
  ## View › Indentation (Sublime Text's place for it).
  folder("Indentation", @[
    toggle("Indent Using Spaces", emaToggleInsertSpaces),
    sep(toggle("Detect Indentation", emaToggleDetectIndentation)),
    folder("Tab Width", @[
      toggle("2", emaTabWidth2),
      toggle("4", emaTabWidth4),
      toggle("8", emaTabWidth8)])])

func editorPreferencesFolder*(): MenuItem =
  ## File › Preferences › Editor.
  folder("Editor", @[
    folder("Cursor Surrounding Lines", @[
      toggle("0", emaCursorSurroundingLines0),
      toggle("3", emaCursorSurroundingLines3),
      toggle("5", emaCursorSurroundingLines5),
      toggle("10", emaCursorSurroundingLines10)]),
    toggle("Highlight Matching Brackets", emaToggleMatchBrackets),
    toggle("Highlight Occurrences", emaToggleOccurrencesHighlight)])

# ---------------------------------------------------------------------------
# What an item does
# ---------------------------------------------------------------------------

proc applyEditorMenuAction*(s: var EditorSettings;
                            action: EditorMenuAction): EditorSetOutcome =
  ## Run one item on `s`. The outcome names the `editor:` key and value the
  ## front end persists. The toggles follow VS Code: Render Whitespace turns
  ## `none` into `all` and anything else into `none`; Highlight Matching
  ## Brackets turns `never` into `always` and anything else into `never`.
  var problems: seq[string]
  template set(k, v: string) =
    # `v` once: it reads `s`, which the entry is about to change.
    let value = v
    applyEditorEntry(s, k, value, problems)
    result = EditorSetOutcome(handled: true, ok: problems.len == 0, key: k,
                              value: value,
                              message: "editor." & k & " = " & value)
  case action
  of emaToggleRenderWhitespace:
    set(RenderWhitespaceKey,
        (if s.renderWhitespace == rwNone: $rwAll else: $rwNone))
  of emaLineNumbersOn: set(LineNumbersKey, $lnOn)
  of emaLineNumbersRelative: set(LineNumbersKey, $lnRelative)
  of emaLineNumbersOff: set(LineNumbersKey, $lnOff)
  of emaToggleInsertSpaces:
    set(InsertSpacesKey, (if s.insertSpaces: "false" else: "true"))
  of emaToggleDetectIndentation:
    set(DetectIndentationKey, (if s.detectIndentation: "false" else: "true"))
  of emaTabWidth2: set(TabSizeKey, "2")
  of emaTabWidth4: set(TabSizeKey, "4")
  of emaTabWidth8: set(TabSizeKey, "8")
  of emaCursorSurroundingLines0: set(CursorSurroundingLinesKey, "0")
  of emaCursorSurroundingLines3: set(CursorSurroundingLinesKey, "3")
  of emaCursorSurroundingLines5: set(CursorSurroundingLinesKey, "5")
  of emaCursorSurroundingLines10: set(CursorSurroundingLinesKey, "10")
  of emaToggleMatchBrackets:
    set(MatchBracketsKey,
        (if s.matchBrackets == mbNever: $mbAlways else: $mbNever))
  of emaToggleOccurrencesHighlight:
    set(OccurrencesHighlightKey,
        (if s.occurrencesHighlight == ohOff: $ohSingleFile else: $ohOff))

func isChecked*(s: EditorSettings; action: EditorMenuAction): bool =
  ## Whether the item is ticked under `s`.
  case action
  of emaToggleRenderWhitespace: s.renderWhitespace != rwNone
  of emaLineNumbersOn: s.lineNumbers == lnOn
  of emaLineNumbersRelative: s.lineNumbers == lnRelative
  of emaLineNumbersOff: s.lineNumbers == lnOff
  of emaToggleInsertSpaces: s.insertSpaces
  of emaToggleDetectIndentation: s.detectIndentation
  of emaTabWidth2: s.tabSize == 2
  of emaTabWidth4: s.tabSize == 4
  of emaTabWidth8: s.tabSize == 8
  of emaCursorSurroundingLines0: s.scrollMargin == 0
  of emaCursorSurroundingLines3: s.scrollMargin == 3
  of emaCursorSurroundingLines5: s.scrollMargin == 5
  of emaCursorSurroundingLines10: s.scrollMargin == 10
  of emaToggleMatchBrackets: s.matchBrackets != mbNever
  of emaToggleOccurrencesHighlight: s.occurrencesHighlight != ohOff

proc syncEditorMenuChecks*(root: var MenuItem; s: EditorSettings) =
  ## Tick every editor item `s` turns on, untick the rest.
  for a in EditorMenuAction:
    root.setChecked($a, s.isChecked(a))
