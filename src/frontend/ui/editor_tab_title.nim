## The text of an editor tab's title, and the one way it is written.
##
## A tab's label is a native absolute path, and its title is written as TEXT
## (`textContent`): a path is not markup, and `<`, `>`, `"` and `'` are legal
## characters in POSIX file and folder names. Every place that sets the title of
## an editor tab's GoldenLayout element goes through `setEditorTabTitle`; the
## native tab renderer in `ui/layout` writes its own tab's text with
## `editorTabText`, as text too. This module is a leaf (it imports
## nothing of the front end) so that `ui/layout`, `ui/editor` and `ui_js` can all
## use it: `ui/layout` imports `ui/editor`, so the helper cannot live in
## `ui/layout`. `src/frontend/tests/htmlSinks.test.mjs` exercises it over a real
## DOM and pins its callers.

import std/[jsffi, strutils]

proc editorTabText*(label: cstring): cstring =
  ## An editor tab's text: the last two parts of its path (`src/main.nr`), or
  ## the event name of an `event:` tab. Shared by both layout renderers and by
  ## the editor's own title updates.
  ##
  ## Editor tab labels carry native absolute paths. Split on both `/` and `\`
  ## so a Windows path (`D:\repo\src\main.nr`) renders as the `src/main.nr`
  ## tail instead of the whole path. The split is done with a literal JS regex
  ## in an `{.emit.}` block: a Nim `cstring` backslash literal round-trips as a
  ## two-character JS string, so `split("\\")` would never match a single
  ## separator (see the matching note in `types.baseName`).
  var labelTokens: seq[cstring]
  {.emit: """
  `labelTokens` = (`label` || "").split(/[\\/]/);
  """.}
  if not ($label).startsWith("event:"):
    if labelTokens.len > 1: labelTokens[^2] & cstring"/" & labelTokens[^1]
    else: labelTokens[^1]
  else:
    if labelTokens.len > 1: labelTokens[0] & labelTokens[^1]
    else: label

proc setEditorTabTitle*(titleElement: JsObject; label: cstring; dirty = false) =
  ## Writes an editor tab's title: `editorTabText(label)`, followed by ` *` when
  ## the file has unsaved changes. As text, never as markup (see the module
  ## comment). A nil element is left alone.
  if titleElement.isNil:
    return
  let text = if dirty: editorTabText(label) & cstring" *" else: editorTabText(label)
  titleElement.textContent = text
