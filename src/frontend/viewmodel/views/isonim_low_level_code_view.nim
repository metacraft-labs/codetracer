## views/isonim_low_level_code_view.nim
##
## The Low Level Code panel: the assembly / IR listing of the function the
## debugger is in, grouped under the source lines it was generated from
## (Shared-DOM-Front-Ends D7.2).
##
## ONE generic view (`renderLowLevelCodePanel[R, N]`): the headless tests
## render it under `MockRenderer`, the desktop and the web page under
## `WebRenderer`, mounted by the panel host (`ui/panel_host`) into the
## container GoldenLayout creates. The data is `LowLevelCodeVM`'s, loaded per
## stop by the session's stop loader while the pane is shown.
##
## Structure::
##
##   div.component-container.low-level-code
##     div.low-level-code-header
##       div.low-level-code-error-slot > div.low-level-code-error     (only when errorMessage != "")
##       div.low-level-code-address-slot > div.low-level-code-address (only when address > 0)
##       div.low-level-code-stepping                                  text "steps by line" / "steps by instruction"
##       div.low-level-code-notice[.notice-…|.hidden]
##       button.low-level-code-sync.sync-{on|off}                     click = toggle sync (right end)
##     div.low-level-code-empty-slot > div.low-level-code-empty       (only when nothing is listed)
##     div.low-level-code-instructions                                one keyed row per item:
##       div.low-level-code-source-line[.active-source-line][.cross-referenced]
##         span.low-level-code-source-line-number   text "<line>"
##         span.low-level-code-source-line-text     text "<source line>"   (TEXT, never markup)
##       div.low-level-code-instruction[.active-instruction][.execution-pointer][.cross-referenced][.selected-instruction]
##                                                  click = go to its source line; right-click = its menu
##         span.low-level-code-instruction-offset   text "<offset>" / "StepId(<offset>)"
##         span.low-level-code-instruction-name     text "<name>" / "<no instructions>"
##         span.low-level-code-instruction-args     text "<args>"
##         span.low-level-code-instruction-other    text "<other>"
##         span.low-level-code-instruction-fidelity.fidelity-<rung>
##         span.low-level-code-instruction-source   text "<path>:<line>"   (when known)
##         span.low-level-code-instruction-count    text "<count>"         (when measured)
##
## THE ROWS ARE A `forEachKeyed` LIST, keyed by offset. The engine gives every
## instruction of one step that step's id as its `offset`, so an offset alone
## repeats: a row's key is its offset and its ordinal among the rows that
## share it, and a source line's key is its path, line and ordinal. Each item
## carries everything its row shows, so a row whose item is unchanged keeps
## its node and a changed one is rebuilt.
##
## EVERY WORD AND EVERY MARK IS THE VIEWMODEL'S (PLAT-60): the rows, the
## execution pointer, the cross-reference to the source line the editor's
## cursor is on, the header's statements and the row menu are
## `low_level_code_vm`'s, which the terminal's and the GPUI window's panes
## draw too. This view only gives them classes.
##
## A SOURCE LINE IS TEXT. It is a line of the recorded program's own source —
## markup by construction for HTML, JSX, Vue, PHP or template files — and the
## DSL's `text` makes it a text node. The desktop's earlier Monaco view zone
## for the same line set `textContent` for the same reason.

import std/[strutils, tables]
when defined(ctWasmCore):
  # The command-frame renderer the WebAssembly core draws through
  # (`src/frontend/web_core`), imported before the generic procs below.
  import isonim/web/frame_renderer
  import ./frame_mock_events
when defined(js):
  # Enter and Space on a `role="button"` row are its click.
  import ./isonim_activation

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]
import isonim/testing/mock_dom

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom
  import kdom
  from ./context_menu_bridge import showContextMenu
  from ../../context_menu_item import ContextMenuItem

import ../store/types
import ../viewmodels/low_level_code_vm

# PLAT-60: the rows and the words moved into the ViewModel; re-exported so
# every reader of this view keeps finding them here.
export low_level_code_vm.LowLevelRowKind, low_level_code_vm.LowLevelRowView,
  low_level_code_vm.addressText, low_level_code_vm.sourceCrossRef,
  low_level_code_vm.crossRefLabel,
  low_level_code_vm.syncToggleLabel, low_level_code_vm.mappingNotice

# A generic view is instantiated where it is called, and the `ui` macro's
# expansion names `val=`, `createRenderEffect` and the control-flow components
# there.
export signals, computation, components

const LowLevelCodeContainerClass* = "component-container low-level-code"

# ---------------------------------------------------------------------------
# Labels and classes
# ---------------------------------------------------------------------------

proc rowClass*(active: bool): string =
  if active:
    "low-level-code-instruction active-instruction"
  else:
    "low-level-code-instruction"

proc rowClass*(row: LowLevelRowView): string =
  ## An instruction row's classes: the debugger's line, the execution
  ## pointer, the cross-reference, the listing's cursor, and generated-source
  ## layout mode.
  result = rowClass(row.active)
  if row.executing: result.add " execution-pointer"
  if row.linked: result.add " cross-referenced"
  if row.selected: result.add " selected-instruction"
  if row.listingKind == llkGeneratedC: result.add " generated-source-row"

proc containerClass*(vm: LowLevelCodeVM): string =
  if vm.listingKind.val == llkGeneratedC:
    LowLevelCodeContainerClass & " low-level-code--generated-source"
  else:
    LowLevelCodeContainerClass

proc sourceRowClass*(active: bool): string =
  if active:
    "low-level-code-source-line active-source-line"
  else:
    "low-level-code-source-line"

proc sourceRowClass*(row: LowLevelRowView): string =
  result = sourceRowClass(row.active)
  if row.linked: result.add " cross-referenced"

# ---------------------------------------------------------------------------
# Anchoring, rendered (Generated-Code-Listing.md): the per-row fidelity, the
# sync toggle and the notice that says why a listing is not kept in step.
# ---------------------------------------------------------------------------

proc fidelityClass*(f: MappingFidelity): string =
  "low-level-code-instruction-fidelity fidelity-" & label(f).replace(" ", "-")

proc syncToggleClass*(enabled: bool): string =
  ## D-137: the shared checkbox with its words, box first
  ## (`.ct-check-button`, checkmark.styl; a switch under D-127);
  ## `sync-on` / `sync-off` stay as the state hooks.
  "low-level-code-sync ct-check-button " & (if enabled: "sync-on" else: "sync-off")

const SyncSwitchWords* = "Sync"
  ## D-127/D-137: the words after the checkbox. They name the setting and
  ## never change; the box shows whether it is on. (The terminal and native
  ## renderers still say `sync on` / `sync off`: `syncToggleLabel`.)

proc noticeClass*(vm: LowLevelCodeVM): string =
  case vm.noticeKind
  of lnkDisabled: "low-level-code-notice notice-disabled"
  of lnkRefused: "low-level-code-notice notice-refused"
  of lnkSuspended: "low-level-code-notice notice-suspended"
  of lnkNone: "low-level-code-notice hidden"

# ---------------------------------------------------------------------------
# The rows
# ---------------------------------------------------------------------------

proc lowLevelRows*(vm: LowLevelCodeVM): seq[LowLevelRowView] =
  ## The listing as rows — the ViewModel's (`displayRows`).
  vm.displayRows()

# An instruction's press and the sync toggle's are the pointer rows
# `low-level.go-to-source-line` and `low-level.toggle-sync`, performed by the
# front-end on the row's `data-low-level-row` and the toggle's
# `data-ct-low-level-sync` (on the desktop by the procedures in
# `input/pane_presses`).

when defined(js):
  proc preventMenuDefault(ev: isonim_dom.Event) {.importjs: "#.preventDefault()".}
  proc stopMenuPropagation(ev: isonim_dom.Event) {.importjs: "#.stopPropagation()".}
  proc eventClientX(ev: isonim_dom.Event): int {.importjs: "(#.clientX || 0)".}
  proc eventClientY(ev: isonim_dom.Event): int {.importjs: "(#.clientY || 0)".}
  proc writeClipboard(text: cstring) {.importjs: """
    (function(t){ try { navigator.clipboard.writeText(t); } catch (e) {} })(#)""".}

  proc rowMenuHandler(vm: LowLevelCodeVM; index: int;
                      action: LowLevelMenuAction): proc(ev: kdom.Event) =
    ## A row menu's entry, done by the ViewModel (`runRowMenu`); copied text
    ## goes to the clipboard.
    result = proc(ev: kdom.Event) =
      let outcome = vm.runRowMenu(index, action)
      if outcome.copied.len > 0:
        writeClipboard(cstring(outcome.copied))

  proc rowMenuItems*(vm: LowLevelCodeVM; index: int): seq[ContextMenuItem] =
    ## PLAT-60: an instruction's context menu, the ViewModel's entries
    ## (`LowLevelCodeVM.rowMenu`) — the same the terminal's and GPUI's panes
    ## open.
    for e in vm.rowMenu(index):
      result.add ContextMenuItem(name: cstring(e.label), hint: cstring"",
        disabled: not e.enabled, disabledReason: cstring(e.reason),
        handler: rowMenuHandler(vm, index, e.action))

  # A right press is the pointer row `context-menu.open`, performed by the
  # front-end (`input/dom_pane_presses`) with the items below.

proc renderTokenSpans[R, N](r: R; host: N;
                            spans: openArray[LowLevelTokenSpan];
                            fallback: string) =
  mixin createElement, createTextNode, setAttribute, appendChild
  if spans.len == 0:
    if fallback.len > 0:
      r.appendChild(host, r.createTextNode(fallback))
    return
  for sp in spans:
    if sp.text.len == 0:
      continue
    if sp.cls == tcPlain and not sp.muted:
      r.appendChild(host, r.createTextNode(sp.text))
    else:
      let tok = r.createElement("span")
      r.setAttribute(tok, "class", tokenCssClass(sp))
      r.appendChild(tok, r.createTextNode(sp.text))
      r.appendChild(host, tok)

proc displayAddressText*(row: LowLevelRowView; nativeAddress: int64): string =
  ## Format native runtime addresses in hex (`0x...`) to match the
  ## `Originating address: 0x...` header and hex jump targets, while leaving
  ## step-id (`StepId(n)`), line-number, and `<no step id>` offsets untouched.
  if nativeAddress > 0 and row.listingKind == llkDisassembly and
     row.offsetText.len > 0 and row.offsetText[0] in {'0'..'9'}:
    try:
      let val = parseBiggestInt(row.offsetText)
      if val > 0:
        var hex = toHex(val).strip(leading = true, trailing = false, chars = {'0'}).toLowerAscii
        if hex.len == 0:
          hex = "0"
        return "0x" & hex
    except ValueError:
      discard
  row.offsetText

proc renderLowLevelRow*[R, N](r: R; vm: LowLevelCodeVM;
                              row: LowLevelRowView): N =
  ## One row of the listing (see the structure above).
  mixin createElement, createTextNode, setAttribute, appendChild
  case row.kind
  of lrkSource:
    result = ui(r):
      tdiv(class = sourceRowClass(row)):
        span(class = "low-level-code-source-line-number"):
          text $row.line
        span(class = "low-level-code-source-line-text"):
          text row.text
  of lrkInstruction:
    var item, nameEl, argsEl, otherEl: N
    result = ui(r):
      tdiv(role = "button", tabindex = "0", ref = item, class = rowClass(row),
           `data-low-level-row` = $row.index):
        span(class = "low-level-code-instruction-offset"):
          text displayAddressText(row, if vm.isNil: 0'i64 else: vm.address.val)
        span(ref = nameEl, class = "low-level-code-instruction-name"):
          discard
        span(ref = argsEl, class = "low-level-code-instruction-args",
             title = row.args):
          discard
        span(ref = otherEl, class = "low-level-code-instruction-other",
             title = row.other):
          discard
        span(class = fidelityClass(row.fidelity)):
          text row.fidelityText
    renderTokenSpans[R, N](r, nameEl, row.nameTokens, row.name)
    renderTokenSpans[R, N](r, argsEl, row.argsTokens, row.args)
    renderTokenSpans[R, N](r, otherEl, row.otherTokens, row.other)
    if row.crossRef.len > 0:
      let crossSpan = ui(r):
        span(class = "low-level-code-instruction-source",
             title = row.crossRef):
          text crossRefLabel(row.crossRef)
      r.appendChild(item, crossSpan)
    if row.countText.len > 0:
      let countSpan = ui(r):
        span(class = "low-level-code-instruction-count"):
          text row.countText
      r.appendChild(item, countSpan)

# ---------------------------------------------------------------------------
# The panel
# ---------------------------------------------------------------------------

proc renderLowLevelCodePanel*[R, N](r: R; vm: LowLevelCodeVM): N =
  ## The Low Level Code panel (see the structure above).
  var errorSlot, addressSlot, emptySlot, listContainer: N
  let panel = ui(r):
    tdiv(class = containerClass(vm)):
      tdiv(class = "low-level-code-header"):
        tdiv(ref = errorSlot, class = "low-level-code-error-slot"):
          discard
        tdiv(ref = addressSlot, class = "low-level-code-address-slot"):
          discard
        tdiv(class = "low-level-code-stepping"):
          text steppingText(vm)
        tdiv(class = noticeClass(vm)):
          text mappingNotice(vm)
        # The Sync switch: the header row's last item, at its right end. It
        # used to be added to the GoldenLayout tab beside the pin; Nikolay
        # moved it here (part 59, D-101). D-137: a checkbox with its words (D-127: a switch), not
        # a button whose words say "sync on" / "sync off" (Nikolay,
        # 2026-12-27). Still a <button>, so the pointer router's
        # `data-ct-low-level-sync` and the keyboard reach it as before.
        button(class = syncToggleClass(vm.syncSettings.val.enabled),
               `type` = "button", role = "checkbox",
               `data-ct-low-level-sync` = "true",
               `aria-checked` = (if vm.syncSettings.val.enabled: "true" else: "false"),
               title = "Keep this listing in step with the editor"):
          span(class = "ct-checkmark", `aria-hidden` = "true",
               `data-state` = (if vm.syncSettings.val.enabled: "checked" else: "unchecked")):
            discard
          span(class = "ct-check-button-label"):
            text SyncSwitchWords
      tdiv(ref = emptySlot, class = "low-level-code-empty-slot"):
        discard
      tdiv(ref = listContainer, class = "low-level-code-instructions"):
        discard

  # The error and the address are lists of zero or one item, keyed by their
  # text: a new message is a new node, so a shown overlay never keeps a stale
  # text, and none is in the DOM while there is nothing to say.
  forEachKeyed[string, R, N](r, errorSlot,
    proc(): seq[string] =
      let err = vm.errorMessage.val
      if err.len > 0: @[err] else: @[],
    proc(err: proc(): string; index: proc(): int): N =
      ui(r):
        tdiv(class = "low-level-code-error"):
          text err())
  forEachKeyed[string, R, N](r, addressSlot,
    proc(): seq[string] =
      let a = vm.address.val
      if a > 0: @[addressText(a)] else: @[],
    proc(label: proc(): string; index: proc(): int): N =
      ui(r):
        tdiv(class = "low-level-code-address"):
          text label())

  forEachKeyed[string, R, N](r, emptySlot,
    proc(): seq[string] =
      let t = emptyText(vm)
      if t.len > 0: @[t] else: @[],
    proc(t: proc(): string; index: proc(): int): N =
      ui(r):
        tdiv(class = "low-level-code-empty"):
          text t())

  forEachKeyed[LowLevelRowView, R, N](r, listContainer,
    proc(): seq[LowLevelRowView] = lowLevelRows(vm),
    proc(row: proc(): LowLevelRowView; index: proc(): int): N =
      renderLowLevelRow[R, N](r, vm, row()))

  panel

when defined(js):
  proc mountIsoNimLowLevelCode*(container: isonim_dom.Element;
                                vm: LowLevelCodeVM) =
    ## Append the panel to `container` — for a host that is not the panel
    ## host (the storybook).
    let panel = renderLowLevelCodePanel[WebRenderer, isonim_dom.Element](
      WebRenderer(), vm)
    isonim_dom.appendChild(isonim_dom.Node(container),
                           isonim_dom.Node(panel))
