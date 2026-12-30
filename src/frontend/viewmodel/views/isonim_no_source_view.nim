## views/isonim_no_source_view.nim
##
## IsoNim DOM-rendering view for the "no source" placeholder panel.
##
## Renders a live, reactive DOM tree driven by ``NoSourceVM`` signals.
## Replaces the legacy Karax ``method render`` in
## ``frontend/ui/no_source.nim`` (the IsoNim view is the single source
## of truth for the panel's DOM).
##
## One generic proc renders, under every renderer, the outer
## structure, mirroring the legacy view's class hooks so any CSS
## styling and DOM-based tests keep working::
##
##   div.unknown-location
##     div.unknown-location-header           text "Whoops!"
##     div.unknown-location-content
##       div.unknown-border                  shown when message != ""
##         p.unknown-location-message        text vm.message
##       div.unknown-border
##         p   text "- Function: '<name>'"
##         p   text "- Path: '<path>'"       shown when path.len > 0
##         p   text "- Line: '<n>'"          shown when line >= 0
##       div.unknown-border                  shown when hasHistory and action != ""
##         p   text "We were in '<prev>' and ended up here ..."
##       div.unknown-border                  same gating as above
##         div.unknown-location-buttons
##           p   text "You can still use all of the actions ..."
##           button.jump-back-button         click → vm.jumpBack
##             text "Jump back"
##     p   text "Originating address: <hex>" shown when address.len > 0
##     p   text "Signal received: <signal>"  shown when stopSignalText != ""
##
## The panel deliberately omits the legacy assembly-instructions list
## (the ``unknown-location-asm`` block).  That sub-tree depends on a
## Karax-driven lifecycle (``getAsmCode`` async load + per-row
## highlight wired to the live debugger frame info) and is reachable
## today only via the same Karax fallback as ``method render``;
## migrating it is tracked separately in the handoff doc.
##
## Reactive surface:
## - ``message`` flips the existence of the first ``unknown-border``
##   block via a render-effect that adds/removes the message node.
## - ``location`` recomputes the function / path / line text inside
##   the second ``unknown-border``.
## - ``history`` toggles the optional history-context blocks (and
##   the Jump-back button) entirely.
## - ``originatingAddress`` and ``stopSignalText`` toggle their own
##   trailing ``<p>`` rows.

import isonim/core/[signals, computation]
import isonim/dsl/ui
import isonim/dsl/components
import isonim/testing/mock_dom

# The generic proc expands the DSL at its caller.
export signals, computation, components

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../store/types
import ../viewmodels/no_source_vm

# ---------------------------------------------------------------------------
# Reactive helpers used inside DSL expressions
# ---------------------------------------------------------------------------

const NoSourceTitleText* = "No source code for this frame"

proc fileName(path: string): string =
  var i = path.len - 1
  while i >= 0 and path[i] notin {'/', '\\'}:
    dec i
  path[i + 1 .. ^1]

proc historyContextText(history: NoSourceHistoryInfo): string =
  ## One sentence: how the debugger got here, and from where.
  var place = fileName(history.previousPath)
  if history.previousLine > 0:
    place.add(":" & $history.previousLine)
  "You came here with \"" & history.action & "\" from " & place &
    ". Every action still works here, or you can go back."

# ---------------------------------------------------------------------------
# The panel, for every renderer
# ---------------------------------------------------------------------------

proc detailRow[R, N](r: R; label, value: string; code = true): N =
  ## One label / value pair: the label in the caption colour, the value in
  ## the code font when it is program data.
  ui(r):
    tdiv(class = "unknown-location-row"):
      span(class = "unknown-location-label"):
        text label
      span(class = (if code: "unknown-location-value unknown-location-code"
                    else: "unknown-location-value")):
        text value

proc renderNoSourcePanel*[R, N](r: R; vm: NoSourceVM): N =
  mixin clearChildren, appendChild, setAttribute
  var contentNode: N
  var trailingNode: N
  var historyNode: N

  let panel = ui(r):
    tdiv(class = "unknown-location"):
      tdiv(class = "unknown-location-header"):
        text NoSourceTitleText
      tdiv(ref = contentNode,
           class = "unknown-location-content"):
        discard
      tdiv(ref = trailingNode, class = "unknown-location-details unknown-location-trailing"):
        discard
      tdiv(ref = historyNode, class = "unknown-location-history-host"):
        discard

  # The message, where the program stopped, and how it got here.
  createRenderEffect proc() =
    let message = vm.message.val
    let location = vm.location.val
    let history = vm.history.val
    r.clearChildren(contentNode)
    r.clearChildren(historyNode)

    if message.len > 0:
      let msg = ui(r):
        p(class = "unknown-location-message"):
          text message
      r.appendChild(contentNode, msg)

    let details = ui(r):
      tdiv(class = "unknown-location-details"):
        discard
    if location.functionName.len > 0:
      r.appendChild(details, detailRow[R, N](r, "Function", location.functionName))
    if location.path.len > 0:
      let fileRow = detailRow[R, N](r, "File", location.path)
      r.setAttribute(fileRow, "title", location.path)
      r.appendChild(details, fileRow)
    if location.line >= 0:
      r.appendChild(details, detailRow[R, N](r, "Line", $location.line))
    r.appendChild(contentNode, details)

    if history.hasHistory and history.action.len > 0:
      let row = ui(r):
        tdiv(class = "unknown-location-history"):
          p(class = "unknown-location-history-text"):
            text historyContextText(history)
          button(class = "ct-button-md-secondary jump-back-button",
                 onclick = proc() = vm.jumpBack()):
            text "Jump back"
      r.setAttribute(row, "title", history.previousPath &
        (if history.previousLine > 0: ":" & $history.previousLine else: ""))
      r.appendChild(historyNode, row)

  # The machine address and the signal, as two more rows of the list.
  createRenderEffect proc() =
    let address = vm.originatingAddress.val
    let signalText = vm.stopSignalText.val
    r.clearChildren(trailingNode)

    if address.len > 0:
      let addrRow = detailRow[R, N](r, "Address", address)
      r.setAttribute(addrRow, "class", "unknown-location-row unknown-location-address")
      r.appendChild(trailingNode, addrRow)
    if signalText.len > 0:
      let signalRow = detailRow[R, N](r, "Signal", signalText)
      r.setAttribute(signalRow, "class", "unknown-location-row unknown-location-signal")
      r.appendChild(trailingNode, signalRow)

  panel

when defined(js):
  proc mountIsoNimNoSource*(container: isonim_dom.Element;
                            vm: NoSourceVM) =
    ## Mount the IsoNim no-source panel as a child of ``container``.
    ## Reactive effects handle every subsequent update — no manual
    ## redraw is needed.
    let r = WebRenderer()
    let panel = renderNoSourcePanel[WebRenderer, isonim_dom.Element](r, vm)
    isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(panel))
