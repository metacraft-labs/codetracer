## gpui/agent_harbor/ah_hover_label.nim — THE AGENT HARBOR VIEWS' TOOLTIPS,
## SHOWN: the window's hover label (`gpui/hover_label.nim`) over the element
## the pointer rests on, saying what the element's `data-ah-tooltip` says —
## the words the web draws as the element's `title`.
##
## How it works:
##
##   * **Who is hovered.** Every element a view tags with a tooltip listens
##     for the pointer moving over it (`ah_theme.tag`, `tooltipPointer`).
##     GPUI reports a move to every element under the pointer whose move
##     listener is armed, innermost first (its bubble phase; isonim-gpui
##     arms `on_mouse_move`, which fires only while the element is hovered),
##     and the window's root last. The first tooltip to hear a position takes
##     it, so the INNERMOST tooltip wins, as a browser's `title` does
##     (https://html.spec.whatwg.org/multipage/dom.html#the-title-attribute).
##     The root's own listener then sees whether any tooltip took the
##     position; none did means the pointer is on no tooltip, and a shown
##     label goes.
##   * **When.** The label shows once the pointer has rested on the element
##     `HoverDelayMs` (500 ms): the same rest, and the same clock, the debugger
##     window's truncated-cell tooltip uses (`table_overflow.HoverClock` over
##     the wall clock in milliseconds). The clock is the label's `nowMs`, so
##     a test sets it and moves it; the host calls `tick` from its window
##     tick.
##   * **Where.** Below the element's laid-out box (`hoverLabelUnder`, the
##     rule for a pane control's title), above it where the window has no
##     room below, kept inside the window. The box is read off GPUI's layout
##     (`layoutBounds`): the element opts into it when the pointer first
##     reaches it (`LayoutProbeAttribute`), so only hovered elements carry a
##     probe. Before a frame has laid it out (and in a test, where nothing is
##     laid out), the label is placed below the pointer instead.
##   * **What.** The tooltip's own lines, each wrapped at a desktop
##     tooltip's width (`hoverLabelLinesKeepingBreaks`), in the Agent Harbor
##     palette of the story's colour mode: a dropdown's ground, the body text,
##     the secondary border (`ahPalette`), so the words read at 4.5:1 or more
##     in Dark and in Light (WCAG 2.2 SC 1.4.3,
##     https://www.w3.org/TR/WCAG22/#contrast-minimum).
##
## The content is an `AhTooltipContent` (lines and an optional leading icon,
## the label's icon slot), read from the element by `tooltipContentOf`; a
## richer tooltip (an icon and several lines of its own) is a second reader
## producing the same object, and needs no change to the placing, the clock
## or the drawing.

import std/times

import isonim_gpui/renderer

import ./ah_theme
import ../hover_label
import ../window_geometry
import ../../viewmodel/viewmodels/table_overflow

const
  HoverPane = "agent-harbor"
    ## The `HoverClock`'s pane for every Agent Harbor tooltip; the element's
    ## node id is its key.
  HoverColumn = "tooltip"
  LabelGapPx* = 2
    ## Between the element (or the pointer) and the label, as for a pane
    ## control's title.
  PointerAnchorPx* = 16
    ## The pointer's height, when the label is placed below the pointer: so
    ## the label does not sit under the pointer's own arrow.
  TooltipLabelAttribute* = "data-ah-tooltip-label"
    ## On the label: the hovered element's node id.

type
  AhTooltipContent* = object
    ## What a label shows: its whole text (`HoverLabelAttribute`), the lines
    ## it is drawn in, and an optional leading icon.
    text*: string
    lines*: seq[string]
    icon*: HoverLabelIcon

  AhHoverLabel* = ref object
    ## One window's hover label over the Agent Harbor views.
    r: GpuiRenderer
    window: GpuiElement
      ## The window's root: the label is placed on it, in window pixels.
    viewW, viewH: int
    look: HoverLabelLook
    nowMs*: proc(): int64
      ## The clock, in milliseconds. The wall clock by default; a test sets
      ## its own and moves it.
    clock: HoverClock
    hovered: GpuiElement
      ## The element whose tooltip the clock is for (nil: none).
    pointer: tuple[x, y: int]
      ## Where the pointer last was over it.
    takenAt: tuple[x, y: int]
    taken: bool
      ## A tooltip took the position being delivered (`tooltipPointer`);
      ## cleared by the root's listener, which hears it last.
    label: GpuiElement
      ## The label drawn now (nil: none).

proc tooltipContentOf*(el: GpuiElement): AhTooltipContent =
  ## The plain tooltip a view tagged on `el`: its words, with the view's
  ## line breaks kept, no icon.
  let text = getAttribute(el, "data-ah-" & TooltipFact)
  AhTooltipContent(text: text,
                   lines: hoverLabelLinesKeepingBreaks(text, HoverLabelWrapChars))

proc wallClockMs(): int64 =
  ## The debugger window's hover clock in a live window
  ## (`main.hoverNowMs`): the wall clock, in milliseconds.
  int64(epochTime() * 1000.0)

proc lookOf*(mode: DesignMode): HoverLabelLook =
  ## The label's colours in the story's mode: a dropdown's ground, the body
  ## text, the secondary border.
  let p = ahPalette(mode)
  HoverLabelLook(ground: p.menu, ink: p.textBody, outline: p.borderSecondary)

proc hideLabel(h: AhHoverLabel) =
  if not h.label.isNil:
    h.r.removeChild(h.window, h.label)
    h.label = nil

proc anchorOf(h: AhHoverLabel): PxRect =
  ## The hovered element's laid-out box, or a pointer-sized box at the
  ## pointer when no frame has laid the element out.
  var x, y, w, hh: float
  if layoutBounds(h.hovered, x, y, w, hh) and w > 0 and hh > 0:
    PxRect(x: int(x), y: int(y), w: int(w), h: int(hh))
  else:
    PxRect(x: h.pointer.x, y: h.pointer.y, w: 1, h: PointerAnchorPx)

proc showLabel(h: AhHoverLabel) =
  ## Draws the label for the hovered element.
  h.hideLabel()
  if h.hovered.isNil: return
  let content = tooltipContentOf(h.hovered)
  if content.lines.len == 0: return
  let at = hoverLabelUnder(h.anchorOf, content.lines, LabelGapPx,
                           h.viewW, h.viewH, content.icon)
  h.label = drawHoverLabel(h.r, at, content.text, content.lines, content.icon,
                           h.look)
  h.r.setAttribute(h.label, TooltipLabelAttribute, $nodeId(h.hovered))
  h.r.appendChild(h.window, h.label)

proc pointerOn(h: AhHoverLabel; el: GpuiElement; x, y: int) =
  ## The pointer is at (`x`, `y`) on `el`, whose tooltip is the innermost
  ## under it: a new element restarts the clock (and hides a shown label).
  h.pointer = (x, y)
  let text = getAttribute(el, "data-ah-" & TooltipFact)
  if h.clock.pointerOver(HoverPane, $nodeId(el), HoverColumn, text, true,
                         h.nowMs()):
    h.hideLabel()
  if not h.hovered.isNil and h.hovered.sameNode(el): return
  h.hideLabel()
  h.hovered = el
  # Opt the element into GPUI's layout read-back, so that by the time the
  # label shows its box is known (a probe the window already put there, for
  # a region, is kept).
  if getAttribute(el, LayoutProbeAttribute).len == 0:
    h.r.setAttribute(el, LayoutProbeAttribute, "tooltip")

proc pointerOff(h: AhHoverLabel) =
  ## The pointer is on no tooltip.
  discard h.clock.pointerOver("", "", "", "", false, h.nowMs())
  h.hovered = nil
  h.hideLabel()

proc tick*(h: AhHoverLabel): bool =
  ## The clock: shows the label once the pointer has rested `HoverDelayMs`.
  ## True when it was drawn now. The host calls it from its window tick.
  if h.clock.tick(h.nowMs()):
    h.showLabel()
    return true
  false

proc dueMs*(h: AhHoverLabel): int64 =
  ## When `tick` next has something to do, -1 for never.
  h.clock.dueMs

proc shownText*(h: AhHoverLabel): string =
  ## The words the label shows now ("" for none).
  if h.label.isNil: "" else: getAttribute(h.label, HoverLabelAttribute)

proc wireAgentHarborHover*(r: GpuiRenderer; window: GpuiElement;
                           widthPx, heightPx: int; mode: DesignMode;
                           nowMs: proc(): int64 = nil): AhHoverLabel =
  ## The hover label of the window whose root is `window` (`widthPx` ×
  ## `heightPx`), over the Agent Harbor views mounted in it, in `mode`'s
  ## palette, on `nowMs` (the wall clock when nil). Arms the window root's
  ## move listener and points the views' tooltips at it (`tooltipPointer`).
  ## The story host (`ah_story_window.buildStory`) and the tests call it the
  ## same way.
  let h = AhHoverLabel(r: r, window: window, viewW: widthPx, viewH: heightPx,
                       look: lookOf(mode),
                       nowMs: if nowMs.isNil: wallClockMs else: nowMs)
  tooltipPointer = proc(el: GpuiElement; ev: GpuiEvent) =
    let p = pointerOf(ev)
    if not p.valid: return
    let at = (x: int(p.x), y: int(p.y))
    # An outer tooltip hears the same move after the innermost: it is not
    # the one under the pointer.
    if h.taken and h.takenAt == at: return
    h.taken = true
    h.takenAt = at
    h.pointerOn(el, at.x, at.y)
  # The root hears every move last (it is under every pointer position).
  r.addEventListener(window, "mousemove", proc(ev: GpuiEvent) =
    let p = pointerOf(ev)
    if not p.valid: return
    let at = (x: int(p.x), y: int(p.y))
    if not (h.taken and h.takenAt == at):
      h.pointerOff()
    # The next move, even one the window re-reports at the same position
    # after a redraw, is taken afresh.
    h.taken = false)
  h
