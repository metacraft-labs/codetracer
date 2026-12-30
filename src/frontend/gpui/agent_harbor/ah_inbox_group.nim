## gpui/agent_harbor/ah_inbox_group.nim -- the inbox group as GPUI draws it
## (CTF-M7 4b; CTF-P1d step 8, D32): the bell with the inbox's count as a
## badge, Previous and Next, and the `auto` mark while auto-switch is on.
##
## A component: the caption bar draws its group with `drawInboxGroup`, and a
## story frame (CTF-P1d step 8's sessions-bar frames) places the same group
## at its own rectangle, laid out by `window_top_bar.inboxGroupSegs` and
## sized by `inboxGroupWidthPx`. Every part is an absolutely placed box
## (`abs_box`), carrying the facts a test reads (`data-ct-inbox-*`).
##
## The bell is the interim outlined `alert_alarm_bell1.svg` (no design-system
## export of the catalogue entry exists yet), recoloured to the ink it is
## drawn in. The window writes icons to its content cache, so the caller
## hands in how an SVG becomes an image path (`iconPath`).

import std/strutils

import isonim_gpui/renderer
import ../window_geometry
import ../window_top_bar
import ../abs_box

const
  InboxBellSvg* = staticRead("../../../public/resources/shared/alert_alarm_bell1.svg")
    ## The interim bell, drawn in #DDDDDD; `drawInboxGroup` recolours it.
  InboxPrevGlyph* = "‹"   ## ‹
  InboxNextGlyph* = "›"   ## ›

type
  InboxGroupInks* = object
    ## The colours the group is drawn in, the window's chrome tokens.
    control*: string      ## an enabled control's ink
    muted*: string        ## the disabled tier's ink (nothing waits, nowhere to step)
    badgeGround*: string  ## the count's badge

  IconPath* = proc(name, svg: string): string
    ## Where an icon of the bar lives, as an image path, for `name` and its SVG.

proc drawInboxGroup*(r: GpuiRenderer; segs: openArray[GTopSeg];
                     g: GInboxGroup; inks: InboxGroupInks;
                     iconPath: IconPath): seq[GpuiElement] =
  ## The group's elements, one or two per part in `segs` (the bell's badge is
  ## its own box), absolutely placed; the caller appends them where its bar
  ## or frame keeps its parts. Parts of `segs` that are not the group's are
  ## passed over.
  for sg in segs:
    case sg.part
    of gtInboxBell:
      # The bell has no ground of its own; the count is a badge on its top
      # right. With nothing waiting it stays, in the muted ink, with no badge.
      let waiting = g.badge.len > 0
      let ink = if waiting: inks.control else: inks.muted
      let b = absBox(r, sg.rect)
      r.setAttribute(b, "data-ct-inbox-bell", g.badge)
      r.setStyle(b, "justify", "center")
      let icon = r.createElement("img")
      r.setAttribute(icon, "src", iconPath(
        "inbox-bell-" & (if waiting: "on" else: "off"),
        InboxBellSvg.replace("#DDDDDD", ink)))
      r.setStyle(icon, "width", "14px")
      r.setStyle(icon, "height", "14px")
      r.appendChild(b, icon)
      result.add b
      if waiting:
        let badge = absBox(r, PxRect(x: sg.rect.x + sg.rect.w - 12, y: sg.rect.y,
                                     w: 12, h: 12), inks.badgeGround)
        r.setAttribute(badge, "data-ct-inbox-badge", g.badge)
        r.setStyle(badge, "justify", "center")
        r.setStyle(badge, "rounded", "6px")
        r.setStyle(badge, "font-size", "9px")
        r.setStyle(badge, "color", inks.control)
        r.appendChild(badge, r.createTextNode(g.badge))
        result.add badge
    of gtInboxPrev, gtInboxNext:
      # The controls' ink, the muted one where there is nowhere to step.
      let enabled = if sg.part == gtInboxPrev: g.prevEnabled else: g.nextEnabled
      let b = absBox(r, sg.rect)
      r.setAttribute(b, "data-ct-inbox-step", $sg.part)
      r.setAttribute(b, "data-ct-enabled", $enabled)
      r.setStyle(b, "justify", "center")
      r.setStyle(b, "color", if enabled: inks.control else: inks.muted)
      r.appendChild(b, r.createTextNode(
        if sg.part == gtInboxPrev: InboxPrevGlyph else: InboxNextGlyph))
      result.add b
    of gtInboxAuto:
      let b = absBox(r, sg.rect)
      r.setAttribute(b, "data-ct-inbox-auto", "on")
      r.setStyle(b, "justify", "center")
      r.setStyle(b, "color", inks.muted)
      r.appendChild(b, r.createTextNode(InboxAutoText))
      result.add b
    else: discard
