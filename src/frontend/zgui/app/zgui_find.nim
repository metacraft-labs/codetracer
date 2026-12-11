## zgui/app/zgui_find.nim — the in-document find on the zgui app's editor
## (Find-And-Incremental-Search.md §3, §4), as GPUI's window has it.
##
## The session is the shared `find_vm.FindVM`, and every rule of it — which
## seed a base opens with, the walk, cancel and accept, browsing after a
## committed search, the field's keys — is the shared dispatch's
## (`find_dispatch`), the one GPUI runs. This module only connects it to the
## window, through the editor's key hooks (`zgui_editor_keys`):
##
##   * `beforeRoute`: the find layer on the router's stack exactly while the
##     session is open (`syncFindLayer`), the widget's field at the end of the
##     editor's scope path, and the search mode while a committed search is
##     being browsed;
##   * `onResolved`: `find.*`, and while the session is open the field's
##     `input.*` and typed characters, go to the dispatch; its outcome moves
##     the editor's view (the reveal, or the origin back on a cancel);
##   * `onFrame`: one step of the bounded scan per tick while it has work;
##   * `beforeDraw`: the marks for the lines about to be drawn.
##
## What it draws, it draws as GPUI does: the matches as the desktop's
## `findMatch` / `currentFindMatch` decorations on the editor's frame
## (`editor_find_classes`, through `setDecorationLayer`), and the widget over
## the editor's top right (`find_widget_view`), its replace row (Ctrl+H)
## with VS Code's Preserve Case toggle included.

import std/[json, os, strutils]

import isonim_zgui/renderer

import ../../viewmodel/editing_core
import ../../viewmodel/viewmodels/find_dispatch
import ../../viewmodel/keymap/layer_stack
import ../../view_vocabulary/[editor_dom_frame, editor_find_classes,
                              editor_frame_model, find_widget_view]
import ./zgui_editor_keys

type
  ZguiFind* = object
    vm*: FindVM
      ## The session over the editor's document.
    browsing*: bool
      ## A committed search is being browsed (Vim's and Kakoune's `n`).
    message*: string
      ## The last message an operation answered ("" for none).
    widget: ZguiNode
    clipboard*: proc(): string
      ## What the clipboard holds, for the field's paste; nil reads "".
    base: BaseKeymap
      ## The router's base, as the last key was routed under.
    owner: string
      ## The editor element's id on the window's scope path, which owns the
      ## find layer (Base-Keymaps §5.3), as the last key was routed.
    originPx: tuple[top, left: int]
      ## The editor's scroll offsets when the session opened, put back exactly
      ## by a cancel (the session's origin is in lines and columns).

var gZguiFind*: ZguiFind

proc ownerOf(f: ZguiEditorFrame): string =
  if gZguiFind.owner.len > 0: gZguiFind.owner else: "editor:" & f.path

proc cellPx(f: ZguiEditorFrame): float =
  if f.model.charWidth > 0: f.model.charWidth else: 1.0

proc topLineOf(f: ZguiEditorFrame): int =
  max(1, f.model.layout.lineAtY(f.model.scrollTop))

proc leftColOf(f: ZguiEditorFrame): int =
  int(float(f.model.scrollLeft) / f.cellPx)

proc setFindMarks*(f: ZguiEditorFrame) =
  ## The session's marks on the lines the frame is about to draw (the
  ## window's `beforeDraw`, so a scroll that is not find's own still draws
  ## its lines' marks), with `HighlightMarginLines` either side.
  if f.isNil or f.model.isNil: return
  let lay = f.model.layout
  let first = lay.lineAtY(f.model.scrollTop)
  let last = lay.lineAtY(f.model.scrollTop + max(0, f.model.height))
  var reqs: seq[DecoRequest] = @[]
  if first > 0:
    f.model.ensureIndex()
    reqs = findMatchRequests(gZguiFind.vm, f.model.doc, f.model.index,
                             first - 1 - HighlightMarginLines,
                             max(first, last) - 1 + HighlightMarginLines)
  f.setDecorationLayer(FindDecorationLayer, reqs)

proc redrawFind*(f: ZguiEditorFrame) =
  ## The widget as the session is now, and the frame drawn again (its marks
  ## are set as it draws, by `setFindMarks`).
  if f.isNil or f.model.isNil: return
  let r = f.renderer
  let host = r.parentNode(f.layers.root)
  if not gZguiFind.widget.isNil:
    r.removeChild(r.parentNode(gZguiFind.widget), gZguiFind.widget)
    gZguiFind.widget = ZguiNode(0)
  if gZguiFind.vm.open and not host.isNil:
    gZguiFind.widget = renderFindWidget(r, host, gZguiFind.vm, f.model.doc,
                                        f.model.width)
  requestEditorRedraw()

proc applyOutcome(f: ZguiEditorFrame; o: FindOutcome;
                  before: tuple[top, left: int]) =
  applyBrowsing(gZguiFind.browsing, o.browsing)
  gZguiFind.message = o.message
  if o.message.len > 0 and existsEnv("CODETRACER_ZGUI_TRACE_KEYS"):
    stderr.writeLine("codetracer-zgui: find: " & o.message)
  if o.layer == flcPush: gZguiFind.originPx = before
  if o.restoreOrigin:
    f.model.scrollTop = gZguiFind.originPx.top
    f.model.scrollLeft = gZguiFind.originPx.left
  elif o.reveal.line > 0:
    f.revealLine(o.reveal.line, f.model.height)
  if o.open: requestEditorTick()
  f.redrawFind()

proc findBeforeRoute(router: var KeymapRouter; path: var ScopePath;
                     navMode: var NavigationMode; facts: var SessionFacts) =
  gZguiFind.base = router.base
  for e in path:
    if e.kind == ekEditor: gZguiFind.owner = e.id
  facts.findWidgetVisible = gZguiFind.vm.open
  discard router.syncFindLayer(gZguiFind.vm)
  if gZguiFind.vm.open and path.len > 0 and path[^1].kind == ekEditor:
    path.add element(ekOverlay, "find")
    path.add element(ekInput, gZguiFind.vm.focusedInputId)
  if gZguiFind.browsing and not gZguiFind.vm.open:
    navMode = nmSearch

proc findResolved(res: EditingResolution; nowMs: int64): bool =
  let base = gZguiFind.base
  let f = editorFrame()
  if f.isNil or f.model.isNil: return false
  template doc: untyped = f.model.doc
  let before = (f.model.scrollTop, f.model.scrollLeft)
  case res.kind
  of erOperation:
    if res.operation.startsWith("find."):
      let o = gZguiFind.vm.runFind(doc, res.operation,
        FindCall(base: base, owner: f.ownerOf, top: f.topLineOf,
                 leftCol: f.leftColOf, nowMs: nowMs))
      if not o.handled: return false
      f.applyOutcome(o, before)
      return true
    if res.operation.startsWith("input.") and gZguiFind.vm.open:
      let pasted = if res.operation == "input.paste" and
                      not gZguiFind.clipboard.isNil: gZguiFind.clipboard()
                   else: ""
      # The key's time too: the replace field's `Enter` edits the document.
      let o = gZguiFind.vm.runFindField(doc, res.operation, base, pasted,
                                        nowMs)
      if not o.handled: return false
      f.applyOutcome(o, before)
      return true
    if gZguiFind.browsing and res.operation == "modal.return-to-normal":
      gZguiFind.browsing = false
      return true
    # A committed search's browsing ends at the first key that is not one
    # of its own, as in GPUI's window.
    gZguiFind.browsing = false
    false
  of erCharacter:
    if not gZguiFind.vm.open:
      gZguiFind.browsing = false
      return false
    f.applyOutcome(gZguiFind.vm.typeFind(doc, res.character), before)
    true
  else:
    gZguiFind.browsing = false
    false

proc findFrame(nowMs: int64) =
  let f = editorFrame()
  if f.isNil or f.model.isNil or not gZguiFind.vm.open: return
  let step = gZguiFind.vm.findScanFrame(f.model.doc)
  if step.reveal.line > 0: f.revealLine(step.reveal.line, f.model.height)
  if step.changed: f.redrawFind()
  if step.more: requestEditorTick()

proc installZguiFind*() =
  ## The find's hooks on the window's key path.
  gEditorKeyHooks.beforeRoute = findBeforeRoute
  gEditorKeyHooks.onResolved = findResolved
  gEditorKeyHooks.onFrame = findFrame
  gEditorKeyHooks.beforeDraw = setFindMarks

proc collectMarks(node: ZguiNode; found: var seq[(ZguiNode, bool)]) =
  let cls = " " & node.getAttribute("class") & " "
  if (" " & CurrentFindMatchClass & " ") in cls: found.add (node, true)
  elif (" " & FindMatchClass & " ") in cls: found.add (node, false)
  for i in 0 ..< node.childCount: collectMarks(node.nthChild(i), found)

proc findFacts*(): JsonNode =
  ## What the find shows in the window, read back out of zgui's document:
  ## the session's state, the widget's field and count as drawn, and each
  ## drawn mark with the line whose row it sits on (`--facts-out`).
  result = %*{"open": gZguiFind.vm.open, "browsing": gZguiFind.browsing,
              "widget": newJNull(), "marks": newJArray()}
  let f = editorFrame()
  if f.isNil or f.model.isNil: return
  let host = f.renderer.parentNode(f.layers.root)
  if not gZguiFind.widget.isNil:
    result["widget"] = %*{
      "field": gZguiFind.widget.getAttribute("data-ct-find-field"),
      "count": gZguiFind.widget.getAttribute("data-ct-find-count"),
      "focus": gZguiFind.widget.getAttribute("data-ct-find-focus"),
      "replace": gZguiFind.widget.getAttribute("data-ct-replace-field"),
      "preserveCase": gZguiFind.widget.getAttribute("data-ct-preserve-case")}
  if host.isNil: return
  var found: seq[(ZguiNode, bool)] = @[]
  collectMarks(host, found)
  for (node, current) in found:
    let m = borderBox(node)
    var line = 0
    for line1 in f.drawnLines:
      let rows = f.lineElementsOf(line1)
      if rows.len == 0 or not m.ok: continue
      let b = borderBox(rows[0])
      if b.ok and m.y >= b.y and m.y < b.y + b.h: line = line1
    result["marks"].add %*{"line": line, "current": current}
