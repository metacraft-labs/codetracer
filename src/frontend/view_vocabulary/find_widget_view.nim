## view_vocabulary/find_widget_view.nim — the in-document find widget, drawn
## by any IsoNim renderer from the shared find session.
##
## GPUI's window drew it first (Find-And-Incremental-Search.md §3.3 step 5),
## over the editor's top right as VS Code's: the field with its caret, the
## count (`3 of 17`, `no matches`) and VS Code's four toggles in its order —
## Match Case, Match Whole Word, Use Regular Expression, Find in Selection —
## each carrying its state. This is that drawing, generic over the renderer,
## so the zgui app draws the same widget from the same `FindVM`.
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

func onOff(b: bool): string = (if b: "on" else: "off")

proc renderFindWidget*[R, N](r: R; pane: N; f: FindVM; d: EditingDocument;
                             viewportPx: int): N =
  ## The widget, appended to `pane` (made `position: relative`), its right
  ## edge at `viewportPx`. Answers the widget's element.
  let opts = d.state.search.options
  r.setStyle(pane, "position", "relative")
  let w = r.createElement("div")
  r.setAttribute(w, FindWidgetAttr, "open")
  r.setAttribute(w, "data-ct-find-field", f.field)
  r.setAttribute(w, "data-ct-find-count", f.countText(d))
  r.setAttribute(w, "data-ct-find-case", onOff(opts.caseSensitive))
  r.setAttribute(w, "data-ct-find-word", onOff(opts.wholeWord))
  r.setAttribute(w, "data-ct-find-regex", onOff(opts.regex))
  r.setAttribute(w, "data-ct-find-in-selection", onOff(f.hasScope))
  r.setStyle(w, "position", "absolute")
  r.setStyle(w, "left", $max(0, viewportPx - FindWidgetPx) & "px")
  r.setStyle(w, "top", $FindWidgetTopPx & "px")
  r.setStyle(w, "width", $FindWidgetPx & "px")
  r.setStyle(w, "height", "28px")
  r.setStyle(w, "display", "flex")
  r.setStyle(w, "align-items", "center")
  r.setStyle(w, "padding-left", "8px")
  r.setStyle(w, "background-color",
             DesignTokenHex[dtColorsUiSurfaceInputDefault][dmDark])
  r.setStyle(w, "border-color", DesignTokenHex[dtColorsUiBorderSecondary][dmDark])
  r.setStyle(w, "border-width", "1px")
  let text = DesignTokenHex[dtEditorThemeRuleDefault][dmDark]
  let field = r.createElement("div")
  r.setStyle(field, "flex-grow", "1")
  r.setStyle(field, "white-space", "nowrap")
  r.setStyle(field, "overflow", "hidden")
  r.setStyle(field, "color", text)
  let shown = f.field[0 ..< f.cursor] & "│" & f.field[f.cursor .. ^1]
  r.appendChild(field, r.createTextNode(shown))
  r.appendChild(w, field)
  let count = r.createElement("div")
  r.setStyle(count, "padding-left", "8px")
  r.setStyle(count, "padding-right", "8px")
  r.setStyle(count, "color",
             DesignTokenHex[dtColorsUiTextPrimaryCaptionSubtle][dmDark])
  let counted = f.countText(d)
  r.appendChild(count, r.createTextNode(if counted.len > 0: counted
                                        else: NoMatchesText))
  r.appendChild(w, count)
  for (label, on) in [("Aa", opts.caseSensitive), ("ab", opts.wholeWord),
                      (".*", opts.regex), ("≡", f.hasScope)]:
    let t = r.createElement("div")
    r.setAttribute(t, "data-ct-find-toggle", label)
    r.setStyle(t, "padding-left", "4px")
    r.setStyle(t, "padding-right", "4px")
    r.setStyle(t, "color", text)
    if on:
      r.setStyle(t, "background-color",
                 DesignTokenHex[dtColorsUiSurfaceActionPrimary][dmDark])
    r.appendChild(t, r.createTextNode(label))
    r.appendChild(w, t)
  r.appendChild(pane, w)
  w
