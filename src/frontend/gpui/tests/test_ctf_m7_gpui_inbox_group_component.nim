## CTF-M7 4b, GPUI: the inbox group as a component a story frame can place,
## not only the caption bar (Note 657, for CTF-P1d step 8's sessions-bar
## frames). The pieces:
##   * `inboxGroupWidthPx`: the pixels the group takes, which a frame's fit
##     reserves before any tab (`sessions_bar_fit`'s `groupWidth`); 0 when the
##     group is not shown;
##   * `inboxGroupSegs`: where each part goes, from a frame's own x and row;
##   * `drawInboxGroup` (`ah_inbox_group`): the parts' elements, drawn at
##     those places.
## The caption bar lays its group out and draws it with the same pieces, so
## this file holds the component to the bar.
##
## The layout cases are pure. The drawing case builds real elements through
## the isonim-gpui renderer, as the inbox popover's test does (the shim-backed
## lane). The icon path is a stub: the window's content cache is not under
## test, and the stub records which icon was asked for.

import std/[strutils, unittest]
import codetracer_embed
import headless_app/session_tabs
import isonim_gpui/renderer
import ../window_geometry
import ../window_top_bar
import ../agent_harbor/ah_inbox_group

proc menu(): MenuVM = newMenuVM(nativeFrontEndMenu("calc"))

proc group(badge = "3"; auto = false; next = true): GInboxGroup =
  GInboxGroup(shown: true, badge: badge, prevEnabled: true, nextEnabled: next,
              autoOn: auto)

proc layout(width: int; g: GInboxGroup): GTopLayout =
  gpuiTopBarLayout(menu(), newOmnibarVM(), @[], width, canAddTab = true,
                   inboxGroup = g)

proc groupSegs(lay: GTopLayout): seq[GTopSeg] =
  for s in lay.segs:
    if s.part in {gtInboxBell, gtInboxPrev, gtInboxNext, gtInboxAuto}: result.add s

suite "CTF-M7 4b GPUI: the inbox group as a component":
  test "the group's width is what the caption bar gives it":
    for g in [group(), group(auto = true), group(badge = "")]:
      let segs = layout(1920, g).groupSegs
      check segs.len > 0
      let width = segs[^1].rect.x + segs[^1].rect.w - segs[0].rect.x
      check inboxGroupWidthPx(g) == width
    check inboxGroupWidthPx(GInboxGroup()) == 0

  test "laid out from a frame's x and row, the parts are the bar's, moved there":
    let g = group(auto = true)
    let bar = layout(1920, g).groupSegs
    let dx = 40 - bar[0].rect.x
    let barRow = bar[1].rect.y + 1          # the controls sit one pixel above the row
    let dy = 100 - barRow
    let own = inboxGroupSegs(g, 40, 100)
    check own.len == bar.len
    for i in 0 ..< own.len:
      check own[i].part == bar[i].part
      check own[i].rect == PxRect(x: bar[i].rect.x + dx, y: bar[i].rect.y + dy,
                                  w: bar[i].rect.w, h: bar[i].rect.h)
    check inboxGroupSegs(GInboxGroup(), 0, 0).len == 0

  test "drawn at a frame's place: the bell with its badge, the steps, the mark":
    let r = GpuiRenderer()
    var asked: seq[string]
    var svgs: seq[string]
    proc icon(name, svg: string): string =
      asked.add name
      svgs.add svg
      "/icons/" & name & ".svg"
    let inks = InboxGroupInks(control: "#c0c0c0", muted: "#606060",
                              badgeGround: "#303030")
    let els = drawInboxGroup(r, inboxGroupSegs(group(auto = true, next = false), 40, 100),
                             group(auto = true, next = false), inks, icon)
    # The bell, its badge, Previous, Next and the mark.
    check els.len == 5
    check getAttribute(els[0], "data-ct-inbox-bell") == "3"
    check getAttribute(els[1], "data-ct-inbox-badge") == "3"
    check getAttribute(els[2], "data-ct-inbox-step") == $gtInboxPrev
    check getAttribute(els[2], "data-ct-enabled") == "true"
    check getAttribute(els[3], "data-ct-inbox-step") == $gtInboxNext
    check getAttribute(els[3], "data-ct-enabled") == "false"
    check getAttribute(els[4], "data-ct-inbox-auto") == "on"
    check asked == @["inbox-bell-on"]
    check svgs.len == 1 and "<svg" in svgs[0] and "#c0c0c0" in svgs[0]   # recoloured to the ink

  test "with nothing waiting the bell is muted and has no badge":
    let r = GpuiRenderer()
    var asked: seq[string]
    proc icon(name, svg: string): string =
      asked.add name
      ""
    let els = drawInboxGroup(r, inboxGroupSegs(group(badge = ""), 0, 0),
                             group(badge = ""), InboxGroupInks(), icon)
    check els.len == 3
    check getAttribute(els[0], "data-ct-inbox-bell") == ""
    check asked == @["inbox-bell-off"]
