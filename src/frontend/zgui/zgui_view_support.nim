## zgui_view_support.nim — what the production IsoNim views ask of a renderer
## by an open symbol (`mixin`), answered for `ZguiRenderer`.
##
## A view that a host instantiates for its renderer resolves these where the
## host instantiates it, so a zgui host imports this module beside the views:
##
##   * `BadgeEvent` (`views/isonim_state_view`): the event type the State
##     pane's origin badge handler takes — `ZguiDomEvent`, isonim-zgui's
##     DOM-shaped event (`preventDefault`, `stopPropagation`);
##   * `fieldValueOf` / `setFieldValue` (`views/isonim_repl_view`): an
##     input's value, read and cleared on submit;
##   * `attachNativeListScrubber` (`views/list_scrubber_native`): the list
##     panes' scrubbers, placed by `refreshScrubbers` once laid out;
##   * `attachNativeLayoutPass`, `layoutBoxOf`, `contentBoxOf`, `charPxOf`
##     and `textOfNode` (`views/table_fit_native`,
##     `views/table_overflow_native`): the table panes' fit and their cut
##     cells, run by `runLayoutPasses` once laid out, from zgui's layout;
##   * `onNativePointer`, `afterMs` and `tooltipLayerOf`
##     (`views/table_overflow_native`): a table cell's hover tooltip, its
##     row's detail and the press on its `…`;
##   * `bindNativePressMenu` (`input/press_menu`): an element's own right-press
##     menu (the toolbar's history buttons), opened from zgui's `contextmenu`.
##
## The host runs both post-layout hooks after a frame is laid out:
## `runLayoutPasses` first (it changes the layout, so settle again), then
## `refreshScrubbers`.

from std/unicode import runeLen

import isonim_zgui/renderer

import ../viewmodel/views/list_scrubber_native

template BadgeEvent*(r: ZguiRenderer): typedesc = ZguiDomEvent

proc drawsInlineSvg*(r: ZguiRenderer): bool =
  ## zgui draws an inline `<svg>` built element by element (isonim-zgui records
  ## the attributes of `svg`, `line`, `path`, … and rewrites the vector's
  ## document), so views draw their SVG layers here as the browser does: the
  ## Call Trace's guide lines (`isonim_calltrace_view.attachNativeCallGuides`).
  true

template KeyEvent*(r: ZguiRenderer): typedesc = ZguiDomEvent
  ## The event a key listener takes (`views/isonim_terminal_output_view`).

proc eventKey*(ev: ZguiDomEvent): string = ev.event.key

proc fieldValueOf*(r: ZguiRenderer; n: ZguiNode): string =
  ## What an `input` holds (`views/isonim_repl_view` reads it on submit).
  n.fieldValue

proc setFieldValue*(r: ZguiRenderer; n: ZguiNode; value: string) =
  r.setAttribute(n, "value", value)

proc isNil*(ev: ZguiDomEvent): bool {.inline.} = system.isNil(ev)

const
  ModShift = 1'u32
  ModCtrl = 2'u32
    ## zgui's modifier bits (`ZguiEvent.modifiers`).

proc bindNativePressMenu*(r: ZguiRenderer; node: ZguiNode;
                          open: proc(x, y: int; ctrl, shift: bool): bool {.closure.}) =
  ## `node` opens `open`'s menu on a right press, as the browser's pointer
  ## listener opens the menu an element carries; a menu that opened takes the
  ## press (`preventDefault` and `stopPropagation`).
  discard addListener(node, "contextmenu", proc(ev: ZguiEvent): uint32 =
    if open(int(ev.x), int(ev.y), (ev.modifiers and ModCtrl) != 0,
            (ev.modifiers and ModShift) != 0): 3'u32
    else: 0'u32)

# ---------------------------------------------------------------------------
# The list scrubber (`views/list_scrubber_native`)
# ---------------------------------------------------------------------------

var scrubbers: seq[NativeScrubber[ZguiNode]]
  ## Every scrubber a view attached, placed by `refreshScrubbers` once laid out.

proc attachNativeListScrubber*(r: ZguiRenderer; container, host: ZguiNode;
                               total, current: proc(): int;
                               rowHeight: proc(): float; paneId: string) =
  ## The Event Log's and the Call Trace's scrubber, as the browser draws it.
  scrubbers.add attachScrubber(r, container, host, total, current, rowHeight, paneId)

proc refreshScrubbers*(scale: float) =
  ## Places every attached scrubber from the laid-out boxes (border boxes are
  ## device pixels; the scrubber works in CSS pixels).
  let r = ZguiRenderer()
  proc measure(n: ZguiNode): Box =
    let b = borderBox(n)
    (float(b.x) / scale, float(b.y) / scale, float(b.w) / scale, float(b.h) / scale)
  # A scrubber whose elements are gone (its pane was closed, its window
  # shut) is forgotten.
  var live: seq[NativeScrubber[ZguiNode]]
  for s in scrubbers:
    if s.container.isLive and s.track.isLive: live.add s
  scrubbers = live
  for s in scrubbers:
    var content = 0.0
    for i in 0 ..< s.container.childCount:
      content += measure(s.container.nthChild(i)).h
    refresh(r, s, measure, content)

# ---------------------------------------------------------------------------
# Post-layout passes (`views/table_fit_native`)
# ---------------------------------------------------------------------------

var
  layoutPasses: seq[tuple[owner: ZguiNode, pass: proc()]]
    ## Every pass a view attached, run by `runLayoutPasses` once laid out.
  layoutScale = 1.0
    ## Device pixels per CSS pixel of the layout the passes read.

proc attachNativeLayoutPass*(r: ZguiRenderer; owner: ZguiNode; pass: proc()) =
  ## A pass that reads the laid-out boxes and writes styles from them (the
  ## Call Trace's fit), run after every layout while `owner` lives.
  layoutPasses.add (owner, pass)

proc layoutBoxOf*(r: ZguiRenderer; n: ZguiNode): Box =
  ## The node's border box in CSS pixels as of the last completed frame
  ## (zgui's boxes are device pixels); all zero before it has one.
  let b = borderBox(n)
  if not b.ok: return (0.0, 0.0, 0.0, 0.0)
  (float(b.x) / layoutScale, float(b.y) / layoutScale,
   float(b.w) / layoutScale, float(b.h) / layoutScale)

var advanceOfClass: seq[tuple[class: string, px: float]]
  ## This pass's character advance per text block class (`charPxOf`).

proc textBlockOf(n: ZguiNode): (bool, int) =
  ## Whether `n` is an element holding exactly one text node, and that
  ## node's characters.
  if n.childCount != 1: return (false, 0)
  let child = n.nthChild(0)
  if child.childCount != 0: return (false, 0)
  let runes = child.textContent.runeLen
  (runes > 0 and n.getAttribute("class").len > 0, runes)

proc firstTextBlock(n: ZguiNode): ZguiNode =
  ## The first element at or under `n` (document order) holding exactly one
  ## text node and laid out with a width.
  let (isBlock, _) = textBlockOf(n)
  if isBlock and borderBox(n).ok and borderBox(n).w > 0: return n
  for i in 0 ..< n.childCount:
    let found = firstTextBlock(n.nthChild(i))
    if not found.isNil: return found

proc collectTextBlocks(n: ZguiNode; class: string;
                       found: var seq[tuple[runes: int, w: float]]) =
  if n.getAttribute("class") == class:
    let (isBlock, runes) = textBlockOf(n)
    let b = borderBox(n)
    if isBlock and b.ok and b.w > 0:
      found.add (runes, float(b.w) / layoutScale)
  for i in 0 ..< n.childCount:
    collectTextBlocks(n.nthChild(i), class, found)

proc charPxOf*(r: ZguiRenderer; n: ZguiNode): float =
  ## One character of `n`'s font in CSS pixels, as the browser measures ten
  ## `0`s in it. zgui lays out no box for a text node, and has no text
  ## metrics to ask, so it is read off the text BLOCKS of the pane: the
  ## first element under `n` that holds only text, and the others of its
  ## class around it. Two of them with different lengths give the advance
  ## exactly for the panes' monospace code font, whatever padding the class
  ## adds: `(w₂ − w₁) / (n₂ − n₁)`. The two shortest are taken (the least
  ## likely to be cut). With no second length, the block's width over its
  ## characters; with no block, the browser's 8 px fallback.
  let blk = firstTextBlock(n)
  if blk.isNil: return 8.0
  let class = blk.getAttribute("class")
  for (c, px) in advanceOfClass:
    if c == class: return px
  # The pane: the nearest ancestor holding another block of the class.
  var scope = blk
  var found: seq[tuple[runes: int, w: float]]
  while true:
    let up = r.parentNode(scope)
    if up.isNil: break
    scope = up
    found.setLen(0)
    collectTextBlocks(scope, class, found)
    var varied = false
    for f in found:
      if f.runes != found[0].runes: varied = true
    if varied: break
  var a, b = -1
  for i, f in found:
    if a < 0 or f.runes < found[a].runes: a = i
  for i, f in found:
    if f.runes != found[a].runes and (b < 0 or f.runes < found[b].runes): b = i
  result =
    if a >= 0 and b >= 0:
      (found[b].w - found[a].w) / float(found[b].runes - found[a].runes)
    else:
      let (_, runes) = textBlockOf(blk)
      float(borderBox(blk).w) / layoutScale / float(max(1, runes))
  if result <= 0.0: result = 8.0
  advanceOfClass.add (class, result)

proc contentBoxOf*(r: ZguiRenderer; n: ZguiNode): Box =
  ## The box a cell's text is laid out (and cut) in, in CSS pixels: the border
  ## box less its border and padding, as the browser's `innerWidthOf` reads it.
  ## An isonim-zgui without `contentBox` (before 2026-11-29) answers the border
  ## box, which counts a padded cell (the Event Log's) about one character
  ## wider than the browser does.
  when compiles(contentBox(n)):
    let b = contentBox(n)
    if b.ok:
      return (float(b.x) / layoutScale, float(b.y) / layoutScale,
              float(b.w) / layoutScale, float(b.h) / layoutScale)
  layoutBoxOf(r, n)

proc onNativePointer*(r: ZguiRenderer; node: ZguiNode; event: string;
                      handler: proc(x, y: float; target: ZguiNode): bool) =
  ## A capturing pointer listener (`views/table_overflow_native`): the
  ## position in CSS pixels, the target, and whether the handler consumed
  ## the event (then it goes no further and its default is prevented).
  discard addListener(node, event, proc(ev: ZguiEvent): uint32 =
    if handler(ev.x / layoutScale, ev.y / layoutScale, ev.target): 3'u32
    else: 0'u32, capture = true)

proc afterMs*(r: ZguiRenderer; ms: int; f: proc()) =
  ## `f` once after `ms` milliseconds on the window's clock.
  discard setTimer(ms, f)

proc tooltipLayerOf*(r: ZguiRenderer; n: ZguiNode): ZguiNode =
  ## Where a table cell's tooltip is drawn: the window's popover layer, over
  ## the panes, as the browser draws it on `body`.
  overlayRoot(n, olPopover)

proc textOfNode*(r: ZguiRenderer; n: ZguiNode): string =
  ## The node's text content, as the DOM's `textContent`.
  n.textContent

proc runLayoutPasses*(scale: float) =
  ## Runs every attached pass over the laid-out boxes (`scale` device pixels
  ## per CSS pixel). A pass changes the layout, so the host settles after
  ## it, and runs the passes again until they write what they read.
  layoutScale = scale
  advanceOfClass.setLen(0)
  var live: seq[tuple[owner: ZguiNode, pass: proc()]]
  for p in layoutPasses:
    if p.owner.isLive: live.add p
  layoutPasses = live
  for p in layoutPasses:
    p.pass()
