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
from std/strutils import split

import isonim_zgui/renderer

import ../viewmodel/views/list_scrubber_native
from ../viewmodel/input/element_press import NativeElementHit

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
  ## This pass's character advance per table and class (`charPxOf`).

const
  CharProbeAttribute* = "data-ct-char-probe"
    ## Marks the hidden reference run `charPxOf` measures; its value is the
    ## table and the classes it measures for.
  CharProbeRun = "0000000000"
    ## What the browser measures (`table_overflow_dom.jsCharPx`).
  CharProbeReset = "display: inline-block; white-space: nowrap; " &
    "width: auto; min-width: 0; max-width: none; height: auto; " &
    "padding: 0; margin: 0; border: 0; flex: none; text-align: left"
    ## The probe keeps its classes' font and drops their box: its width is
    ## the run's. Not their alignment either: zgui lays a centred
    ## shrink-to-fit box out as wide as its centring offset and its text
    ## together, and the Event Log centres its `#` cells, so their probe read
    ## 844 px for ten `0`s.
  CharProbeStyle = "position: absolute; left: 0; top: 0; " &
    "visibility: hidden; pointer-events: none; " & CharProbeReset
    ## Out of the flow, undrawn and never hit.

var charProbes: seq[tuple[key: string, probe, run: ZguiNode]]
  ## One probe per table and class: `probe` is the element beside the cell,
  ## `run` the one holding the text.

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

proc tableOf(r: ZguiRenderer; n: ZguiNode): string =
  ## The table `n` is a cell of: the pane its `data-ct-cell` names.
  var at = n
  while not at.isNil:
    let cell = at.getAttribute("data-ct-cell")
    if cell.len > 0: return cell.split('|')[0]
    at = r.parentNode(at)

proc charProbeRun(r: ZguiRenderer; cell, blk: ZguiNode; key: string): ZguiNode =
  ## The table's probe for `key`, made beside `cell` when there is none: an
  ## element with the cell's classes (and, when the text sits deeper, one
  ## with the text block's inside it) holding `CharProbeRun`. Beside the
  ## cell rather than in it, so the cell's text and its rewrites never meet
  ## it; removed with its row, and made again beside the next cell asked.
  var live: seq[tuple[key: string, probe, run: ZguiNode]]
  for p in charProbes:
    if p.probe.isLive: live.add p
  charProbes = live
  for p in charProbes:
    if p.key == key: return p.run
  let parent = r.parentNode(cell)
  if parent.isNil: return ZguiNode(0)
  let probe = r.createElement("span")
  r.setAttribute(probe, "class", cell.getAttribute("class"))
  r.setAttribute(probe, "style", CharProbeStyle)
  r.setAttribute(probe, "aria-hidden", "true")
  r.setAttribute(probe, CharProbeAttribute, key)
  var run = probe
  if blk != cell:
    run = r.createElement("span")
    r.setAttribute(run, "class", blk.getAttribute("class"))
    r.setAttribute(run, "style", CharProbeReset)
    r.appendChild(probe, run)
  r.appendChild(run, r.createTextNode(CharProbeRun))
  r.appendChild(parent, probe)
  charProbes.add (key, probe, run)
  run

proc charPxOf*(r: ZguiRenderer; n: ZguiNode): float =
  ## One character of `n`'s font in CSS pixels, as the browser measures it:
  ## ten `0`s in the cell's font, over ten (`table_overflow_dom.jsCharPx`).
  ## zgui has no text metrics to ask, so the run is laid out: a hidden probe
  ## beside the cell, with its classes, one per table and class
  ## (`charProbeRun`). It is read on the pass after it is made, and on every
  ## pass after that, so a new scale or font is read too. Until it has a box,
  ## the browser's 8 px fallback; the pass that reads it fits the cells
  ## again, from their whole text.
  ##
  ## The advance was once inferred from the widths of the pane's text-sized
  ## cells, `(w₂ − w₁) / (n₂ − n₁)` over the two shortest. Those widths
  ## follow the font's hinting, and some were already cut, so the same pane
  ## read 3 px on one host and 9.45 px on another.
  let blk = firstTextBlock(n)
  let src = if blk.isNil: n else: blk
  let key = tableOf(r, n) & "|" & n.getAttribute("class") & "|" &
    src.getAttribute("class")
  for (c, px) in advanceOfClass:
    if c == key: return px
  result = 8.0
  let run = charProbeRun(r, n, src, key)
  if not run.isNil:
    let b = borderBox(run)
    if b.ok and b.w > 0:
      result = float(b.w) / layoutScale / float(CharProbeRun.len)
  advanceOfClass.add (key, result)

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

var nativePressRoute*: proc(pane, kind, carried: string;
                            modifiers: uint32): string
  ## The window's press routing (`zgui/main` installs it): the operation a
  ## primary press on an element of `kind` in `pane`, carrying `carried`,
  ## runs under the window's pointer keymap and the user's rows ("" for
  ## none). Unset, a press a view reports runs nothing.
var nativePressFallback*: proc(operation: string)
  ## Runs an operation a press resolved to that is not the one the pressed
  ## element carries (a user's row naming another operation).

proc onNativePress*(r: ZguiRenderer; node: ZguiNode;
                    hitTest: proc(x, y: float; target: ZguiNode): NativeElementHit) =
  ## A view's press, routed (§5.3; `views/table_overflow_native`): the view's
  ## hit test names the element and its procedure; the press is resolved
  ## through `nativePressRoute`, the procedure runs when it resolves to the
  ## element's operation, and then neither the press nor the click it ends
  ## goes further (as the browser's router does for `table_overflow_dom`).
  var swallowClick = false
  discard addListener(node, "pointerdown", proc(ev: ZguiEvent): uint32 =
    let hit = hitTest(ev.x / layoutScale, ev.y / layoutScale, ev.target)
    if hit.kind.len == 0 or nativePressRoute.isNil: return 0'u32
    let operation = nativePressRoute(hit.pane, hit.kind, hit.operation,
                                     ev.modifiers)
    if operation.len == 0: return 0'u32
    var ran = false
    if operation == hit.operation:
      ran = not hit.run.isNil and hit.run()
    elif not nativePressFallback.isNil:
      nativePressFallback(operation)
      ran = true
    if ran:
      swallowClick = true
      return 3'u32
    0'u32, capture = true)
  discard addListener(node, "click", proc(ev: ZguiEvent): uint32 =
    if swallowClick:
      swallowClick = false
      return 3'u32
    0'u32, capture = true)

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
