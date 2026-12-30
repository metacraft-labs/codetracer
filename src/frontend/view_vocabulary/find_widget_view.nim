## view_vocabulary/find_widget_view.nim — the in-document find widget, drawn
## by any IsoNim renderer from the shared find session.
##
## GPUI's window drew it first (Find-And-Incremental-Search.md §3.3 step 5),
## over the editor's top right as VS Code's: the field with its caret, the
## count (`3 of 17`, `no matches`) and VS Code's four toggles in its order —
## Match Case, Match Whole Word, Use Regular Expression, Find in Selection —
## each carrying its state; with the replace row shown, the replace field,
## VS Code's Preserve Case toggle (`AB`), Replace and All. This is that
## drawing, generic over the renderer, so GPUI and the zgui app draw the same
## widget from the same `FindVM`.
##
## Only drawing: the session, its text and its count are `find_vm`'s; where
## the editor's right edge is, the front end's.

import ../viewmodel/editing_core
import ../viewmodel/viewmodels/find_vm
import ../styles/generated/design_tokens

const
  FindWidgetAttr* = "data-ct-find-widget"
    ## The widget's marker (GPUI's `leaves.FindWidgetAttribute`).
  FindWidgetPx* = 380
  FindWidgetTopPx* = 4
    ## The editor's top padding (GPUI's `EditorTopPadPx`).
  FindWidgetRowPx* = 28
    ## One row of the widget: the find row, and the replace row under it.
  PreserveCaseLabel* = "AB"
    ## VS Code's Preserve Case toggle (`Codicon.preserveCase`), drawn in the
    ## replace row (OQ-F9).

func onOff(b: bool): string = (if b: "on" else: "off")

proc renderFindWidget*[R, N](r: R; pane: N; f: FindVM; d: EditingDocument;
                             viewportPx: int): N =
  ## The widget, appended to `pane` (made `position: relative`), its right
  ## edge at `viewportPx`. Its find row: the field (the caret drawn while it
  ## has the keyboard), the count and the four toggles; with the replace row
  ## shown (`find.open-replace`), the desktop widget's second row under it
  ## (§3.8): the replace field, VS Code's Preserve Case toggle (`AB`, which
  ## VS Code draws at the replace field's right end, OQ-F9), Replace and
  ## All. Answers the widget's element.
  let opts = d.state.search.options
  let rows = if f.replaceShown: 2 else: 1
  r.setStyle(pane, "position", "relative")
  let w = r.createElement("div")
  r.setAttribute(w, FindWidgetAttr, "open")
  r.setAttribute(w, "data-ct-find-field", f.field)
  r.setAttribute(w, "data-ct-find-count", f.countText(d))
  r.setAttribute(w, "data-ct-find-case", onOff(opts.caseSensitive))
  r.setAttribute(w, "data-ct-find-word", onOff(opts.wholeWord))
  r.setAttribute(w, "data-ct-find-regex", onOff(opts.regex))
  r.setAttribute(w, "data-ct-find-in-selection", onOff(f.hasScope))
  r.setAttribute(w, "data-ct-find-focus", $f.focus)
  if f.replaceShown:
    r.setAttribute(w, "data-ct-replace-field", f.memory.replaceText)
    r.setAttribute(w, "data-ct-preserve-case", onOff(f.memory.preserveCase))
  r.setStyle(w, "position", "absolute")
  r.setStyle(w, "left", $max(0, viewportPx - FindWidgetPx) & "px")
  r.setStyle(w, "top", $FindWidgetTopPx & "px")
  r.setStyle(w, "width", $FindWidgetPx & "px")
  r.setStyle(w, "height", $(FindWidgetRowPx * rows) & "px")
  r.setStyle(w, "display", "flex")
  r.setStyle(w, "flex-direction", "column")
  r.setStyle(w, "background-color",
             DesignTokenHex[dtColorsUiSurfaceInputDefault][dmDark])
  r.setStyle(w, "border-color", DesignTokenHex[dtColorsUiBorderSecondary][dmDark])
  r.setStyle(w, "border-width", "1px")
  let text = DesignTokenHex[dtEditorThemeRuleDefault][dmDark]
  proc rowOf(): N =
    result = r.createElement("div")
    r.setStyle(result, "height", $FindWidgetRowPx & "px")
    r.setStyle(result, "display", "flex")
    r.setStyle(result, "align-items", "center")
    r.setStyle(result, "padding-left", "8px")
    r.appendChild(w, result)
  proc fieldOf(row: N; value: string; cursor: int; focused: bool) =
    let field = r.createElement("div")
    r.setStyle(field, "flex-grow", "1")
    r.setStyle(field, "white-space", "nowrap")
    r.setStyle(field, "overflow", "hidden")
    r.setStyle(field, "color", text)
    let c = clamp(cursor, 0, value.len)
    let shown = if focused: value[0 ..< c] & "\u2502" & value[c .. ^1]
                else: value
    r.appendChild(field, r.createTextNode(shown))
    r.appendChild(row, field)
  proc toggleOf(row: N; label: string; on: bool) =
    let t = r.createElement("div")
    r.setAttribute(t, "data-ct-find-toggle", label)
    r.setStyle(t, "padding-left", "4px")
    r.setStyle(t, "padding-right", "4px")
    r.setStyle(t, "color", text)
    if on:
      r.setStyle(t, "background-color",
                 DesignTokenHex[dtColorsUiSurfaceActionPrimary][dmDark])
    r.appendChild(t, r.createTextNode(label))
    r.appendChild(row, t)
  let first = rowOf()
  r.setAttribute(first, "data-ct-find-row", "find")
  fieldOf(first, f.field, f.cursor, f.focus == ffFind)
  let count = r.createElement("div")
  r.setStyle(count, "padding-left", "8px")
  r.setStyle(count, "padding-right", "8px")
  r.setStyle(count, "color",
             DesignTokenHex[dtColorsUiTextPrimaryCaptionSubtle][dmDark])
  let counted = f.countText(d)
  r.appendChild(count, r.createTextNode(if counted.len > 0: counted
                                        else: NoMatchesText))
  r.appendChild(first, count)
  # VS Code's four toggles, in its order: Match Case, Match Whole Word, Use
  # Regular Expression, Find in Selection.
  for (label, on) in [("Aa", opts.caseSensitive), ("ab", opts.wholeWord),
                      (".*", opts.regex), ("\u2261", f.hasScope)]:
    toggleOf(first, label, on)
  if f.replaceShown:
    let second = rowOf()
    r.setAttribute(second, "data-ct-find-row", "replace")
    fieldOf(second, f.memory.replaceText, f.replaceCursor, f.focus == ffReplace)
    toggleOf(second, PreserveCaseLabel, f.memory.preserveCase)
    toggleOf(second, "Replace", false)
    toggleOf(second, "All", false)
  r.appendChild(pane, w)
  w
