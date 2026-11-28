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
##   * `attachNativeLayoutPass`, `layoutBoxOf` and `charPxOf`
##     (`views/table_fit_native`): the table panes' fit, run by
##     `runLayoutPasses` once laid out, from zgui's layout.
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

proc charPxOf*(r: ZguiRenderer; n: ZguiNode): float =
  ## One character of `n`'s font in CSS pixels: the width of the first laid
  ## out text run in `n` over its characters (the browser measures ten `0`s;
  ## the panes' fonts are monospace, so any run gives the advance).
  var stack = @[n]
  while stack.len > 0:
    let node = stack.pop()
    var child = r.firstChild(node)
    var children: seq[ZguiNode]
    while not child.isNil:
      children.add child
      child = r.nextSibling(child)
    for i in countdown(children.high, 0):
      stack.add children[i]
    if node != n and node.childCount == 0:
      let text = node.textContent
      let runes = text.runeLen
      let b = borderBox(node)
      if runes > 0 and b.ok and b.w > 0:
        return float(b.w) / layoutScale / float(runes)
  8.0

proc runLayoutPasses*(scale: float) =
  ## Runs every attached pass over the laid-out boxes (`scale` device pixels
  ## per CSS pixel). A pass changes the layout, so the host settles after
  ## it, and runs the passes again until they write what they read.
  layoutScale = scale
  var live: seq[tuple[owner: ZguiNode, pass: proc()]]
  for p in layoutPasses:
    if p.owner.isLive: live.add p
  layoutPasses = live
  for p in layoutPasses:
    p.pass()
