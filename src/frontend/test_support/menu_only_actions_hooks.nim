## Test support for `viewmodel/keymap/client_actions`.

const
  MenuOnlyClientActions* = [
    "aLineNumbersOn", "aLineNumbersRelative", "aLineNumbersOff",
    "aToggleInsertSpaces", "aToggleDetectIndentation",
    "aTabWidth2", "aTabWidth4", "aTabWidth8",
    "aCursorSurroundingLines0", "aCursorSurroundingLines3",
    "aCursorSurroundingLines5", "aCursorSurroundingLines10",
    "aToggleMatchBrackets", "aToggleOccurrencesHighlight"]
    ## The editor settings' menu items (`viewmodels/editor_menu`) that are
    ## menu items ONLY: View › Line Numbers, View › Indentation and File ›
    ## Preferences › Editor (Editor-Configuration-Options.md §8.2). They are
    ## deliberately no operation, so they get no palette command, chord or
    ## Keyboard Shortcuts row; every front end performs them by name
    ## (`editor_menu.isEditorMenuAction`). The one with an operation is
    ## `aToggleRenderWhitespace`, the palette's View: Toggle Render Whitespace.
