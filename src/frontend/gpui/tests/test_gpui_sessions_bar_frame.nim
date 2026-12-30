## The Agent Harbor sessions bar's GPUI frame (`gpui/agent_harbor/ah_sessions_bar_frame.nim`):
## each frame story at a laptop's (1440×900) and a wide window's
## (1920×1080) size, in both themes, read off isonim-gpui's element tree.
##
## The frame places every band, row, tab and the `+N` chip at a pixel
## position (`position: absolute`, `left`, `top`), so where each one is
## drawn is read off the render plan: a box is its parent's position plus
## its own offset, and its width and height. The checks:
##
## * **The bands**: the top bar is 34px and the status line 32px; the top
##   rows lie above the top bar's controls, from the window's top, and the
##   bottom rows below the status line, to the window's bottom; the empty
##   body is what is between the two bars.
## * **The rows**: at most three, each inside its band, each tab whole
##   inside its row.
## * **The fit is what is drawn**: the tabs on the bar's line and on each
##   row, in order, are the shared fit's (`frameFitOf`) for the room the
##   frame gives the line and a row; no tab is
##   drawn twice, and none is both on the line and on a row (the bar never
##   splits); the tabs not drawn are the ones the chip holds.
## * **The active tab is always drawn**, a late one among forty included.
## * **The chip** ends the tabs it follows, inside its strip, on the line
##   or on the last row, and says how many tabs it holds; pressed, its menu
##   opens upward at the bottom (into the window) and downward at the top.
## * **The line** is where its setting puts it: in the top bar between the
##   omnibox and the window buttons, or in the status line after its own
##   words. Under `panel` neither bar draws a tab and the docked list is on
##   the body's left.
## * **The status line's words are the web's**, read off what is drawn: the
##   language, the separator, the encoding, the (empty) cursor position and
##   the operation status's 200px box (12.5rem), in that order, each a gap
##   after the one before; and at the bottom the bar's line starts exactly
##   where the drawn words end, as the web's line does, not after a fixed
##   box of its own.
## * **The active tab gives way to a line too narrow for it**, swept over
##   the window's width from 1000 to 2400 px for the top line of
##   `top-popup`: at every width it is drawn at the width the fit counted,
##   no tab and no chip ends past the line, the chip is drawn exactly when
##   the fit keeps it, and when the chip gave way the active tab opens the
##   `+N` menu, which hangs from it; all three regimes (whole, shrunk with
##   the chip, alone) are drawn somewhere in the sweep.
## * **The stories show what they are named for**: a few sessions fit the
##   line; forty reach the cap of three rows (the chip on the last), or
##   keep one line with the chip.
## * **The inbox group** (the caption bar's own component, placed by the
##   frame): exactly one, last on the bar's line and right-aligned to its
##   end, never on a row, even when the tabs wrap; under `panel` in the
##   docked list's head. Its width is the component's (`inboxGroupWidthPx`)
##   for the story's inbox, and the fit is given the line's room less that
##   width and the gap before it, so every tab and the chip end before the
##   group. It draws the story's inbox: the bell always (muted, with no
##   count, when nothing waits), the count, Previous and Next enabled as the
##   inbox says, the auto mark while auto-switch is on. The window has one
##   Next press target, the group's.
##
## No mocks: the frame stories' own viewmodels (the synthetic fixture set)
## drawn by the real views into isonim-gpui's element tree.

import std/[json, sets, strutils, unittest]

import isonim/core/owner
import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree

import ../agent_harbor/ah_sessions_bar_frame
import ../agent_harbor/ah_theme
from ../window_top_bar import GInboxGroup, inboxGroupWidthPx
import ../../viewmodel/viewmodels/agent_harbor_sessions_bar_words

let r = GpuiRenderer()

const
  Sizes = [("laptop", 1440, 900), ("wide", 1920, 1080)]
  Modes = [dmDark, dmLight]

type
  Box = object
    ## One element of the plan: where it is in the window, and its facts.
    x, y, w, h: int
    parent: int
      ## The index of its parent among the boxes; -1 for the root.
    attrs: JsonNode

  Mounted = object
    frame: SessionsBarFrame
    disposeRoot: proc()

proc pxOf(n: JsonNode): int =
  ## "160px" -> 160; anything else (absent, a percentage) -> 0.
  let s = n.getStr
  if not s.endsWith("px"): return 0
  int(parseFloat(s[0 ..< ^2]) + 0.5)

proc collect(n: JsonNode; ox, oy, parent: int; into: var seq[Box]) =
  ## Every element under `n` with its window position: an absolutely placed
  ## element is its parent's position plus its `left` / `top`. (Only placed
  ## elements are asked for where they are.)
  let st = n{"styles"}
  var x = ox
  var y = oy
  if st{"position"}.getStr == "absolute":
    x += pxOf(st{"left"})
    y += pxOf(st{"top"})
  let me = into.len
  into.add Box(x: x, y: y, w: pxOf(st{"w"}), h: pxOf(st{"h"}), parent: parent,
               attrs: n{"attributes"})
  for c in n{"children"}.getElems: collect(c, x, y, me, into)

proc fact(b: Box; name: string): string =
  if b.attrs.kind != JObject: "" else: b.attrs{"data-ah-" & name}.getStr

proc withFact(boxes: seq[Box]; name: string; value = ""): seq[int] =
  for i, b in boxes:
    let v = b.fact(name)
    if v.len > 0 and (value.len == 0 or v == value): result.add i

proc rect(b: Box): PxRect = PxRect(x: b.x, y: b.y, w: b.w, h: b.h)

proc inside(a, b: Box): bool =
  a.x >= b.x and a.y >= b.y and a.x + a.w <= b.x + b.w and a.y + a.h <= b.y + b.h

proc mountFrame(fixture: string; w, h: int; mode = dmDark): Mounted =
  gpui_reset_tree()
  let host = r.createElement("div")
  var f: SessionsBarFrame
  var dr: proc()
  createRoot proc(dispose: proc()) =
    dr = dispose
    f = r.mountSessionsBarFrame(host, fixture, ahPalette(mode), w, h)
  Mounted(frame: f, disposeRoot: dr)

proc close(m: Mounted) =
  m.frame.dispose()
  m.disposeRoot()

proc boxesOf(m: Mounted): seq[Box] =
  collect(parseJson(renderPlanJson(r, m.frame.root)), 0, 0, -1, result)

proc band(boxes: seq[Box]; name: string): Box =
  let found = boxes.withFact("sb-band", name)
  doAssert found.len == 1, "the frame has " & $found.len & " " & name & " bands"
  boxes[found[0]]

proc stripTabs(boxes: seq[Box]; strip: int): seq[int] =
  ## The tab indexes `strip` draws, left to right.
  var placed: seq[(int, int)]
  for i in boxes.withFact("sb-index"):
    if boxes[i].parent == strip:
      placed.add (boxes[i].x, parseInt(boxes[i].fact("sb-index")))
  for a in 0 ..< placed.len:
    for b in a + 1 ..< placed.len:
      if placed[b][0] < placed[a][0]: swap(placed[a], placed[b])
  for (_, i) in placed: result.add i

proc rawAttr(b: Box; name: string): string =
  ## An attribute that is not one of the frame's `data-ah-*` facts (the
  ## inbox group component's own `data-ct-*`).
  if b.attrs.kind != JObject: "" else: b.attrs{name}.getStr

proc expectedGroupOf(story: SessionsBarStory): GInboxGroup =
  ## The group the frame must draw for `story`: its inbox (the story's
  ## fixture, Nexts and auto-switch), read as every front-end reads it.
  var group: GInboxGroup
  createRoot proc(dispose: proc()) =
    let inbox = sessionsBarInboxOf(story.inbox, story.nexts, story.autoSwitch)
    let s = inboxGroupStateOf(inbox)
    group = GInboxGroup(shown: s.bellShown, badge: s.badge, prevEnabled: s.prevEnabled,
                        nextEnabled: s.nextEnabled, autoOn: s.autoSwitchOn)
    dispose()
  group

proc lineGroupWidth(group: GInboxGroup; lineW, gap, tabFloor: int): int =
  ## The group's width on a line `lineW` wide: whole when the line holds it,
  ## the gap before it and `tabFloor` (a tab at its narrowest where the tabs
  ## cannot wrap, else nothing), else none (the group gives way; it is never
  ## cut).
  let full = inboxGroupWidthPx(group)
  if full > 0 and lineW >= full + gap + tabFloor: full else: 0

proc descendsFrom(boxes: seq[Box]; i, ancestor: int): bool =
  var at = boxes[i].parent
  while at >= 0:
    if at == ancestor: return true
    at = boxes[at].parent

proc frameFixtures(): seq[string] =
  for f in sessionsBarStoryFixtures:
    if not sessionsBarStoryOf(f).terminalOnly: result.add f

var frameFailures = 0
  ## The frame checks that failed (`ck`): `check` in a proc outside a
  ## test's body does not fail the test.

template ck(cond: untyped) =
  if not (cond):
    inc frameFailures
    checkpoint "FAILED: " & astToStr(cond) & " (line " & $instantiationInfo().line & ")"

proc checkFrame(fixture, size: string; w, h: int; mode: DesignMode) =
  checkpoint fixture & " @ " & size & "/" & $mode
  let m = mountFrame(fixture, w, h, mode)
  defer: m.close()
  let story = m.frame.story
  let setting = story.setting
  let boxes = m.boxesOf
  let root = boxes[0]
  ck root.fact("surface") == SessionsBarFrameSurface
  ck root.fact("sb-fixture") == fixture
  ck root.fact("sb-placement") == $setting.placement
  ck root.fact("sb-overflow") == $setting.overflow
  ck root.w == w and root.h == h
  let nRows = parseInt(root.fact("sb-rows"))
  let g = sessionsBarFrameGeometry(setting, nRows, w, h)
  # The bands, from the element tree.
  let top = boxes.band("top-bar")
  let status = boxes.band("status-line")
  let body = boxes.band("body")
  ck top.rect == g.topBar
  ck status.rect == g.statusLine
  ck top.h == TopBarPx
  ck status.h == StatusBarPx
  ck top.x == 0 and top.w == w and status.x == 0 and status.w == w
  ck body.y == top.y + top.h
  ck body.y + body.h == status.y
  ck nRows <= SessionsBarRowCap
  let rowEls = boxes.withFact("sb-row")
  ck rowEls.len == nRows
  let topRows = boxes.withFact("sb-band", "top-rows")
  let bottomRows = boxes.withFact("sb-band", "bottom-rows")
  if setting.placement == sbpTop and nRows > 0:
    ck topRows.len == 1 and bottomRows.len == 0
    let band = boxes[topRows[0]]
    ck band.y == 0
    ck band.y + band.h == top.y
    ck status.y + status.h == h
    for i in rowEls:
      # Every top row lies above the top bar's controls.
      ck boxes[i].y + boxes[i].h <= top.y
      ck boxes[i].inside(band)
  elif setting.placement == sbpBottom and nRows > 0:
    ck bottomRows.len == 1 and topRows.len == 0
    let band = boxes[bottomRows[0]]
    ck band.y == status.y + status.h
    ck band.y + band.h == h
    ck top.y == 0
    for i in rowEls:
      # Every bottom row lies below the status line.
      ck boxes[i].y >= status.y + status.h
      ck boxes[i].inside(band)
  else:
    ck topRows.len == 0 and bottomRows.len == 0
    ck top.y == 0
    ck status.y + status.h == h
  # Every part of the top bar is inside it.
  for i in boxes.withFact("sb-top"):
    ck boxes[i].inside(top)
  # The status line's words, as the web's status line lays them out: the
  # readouts with the separator between them, the cursor position (empty,
  # no room) and the operation status's box, each a gap (0.55em, 8.8px,
  # placed at whole pixels) after the one before.
  let words = boxes.withFact("sb-word")
  var kinds: seq[string]
  for i in words: kinds.add boxes[i].fact("sb-word")
  ck kinds == @["item", "separator", "item", "cursor-position", "operation-status"]
  var wordsEnd = 0
  for k, i in words:
    let b = boxes[i]
    ck b.parent == boxes.withFact("sb-band", "status-line")[0]
    ck b.y == status.y and b.h == status.h
    if k > 0:
      let gap = b.x - wordsEnd
      ck gap >= 8 and gap <= 9
    wordsEnd = b.x + b.w
  if words.len == 5:
    ck boxes[words[0]].x >= 9 and boxes[words[0]].x <= 10
    ck boxes[words[1]].w == 1
    ck boxes[words[3]].w == 0
    ck boxes[words[4]].w == 200
  ck wordsEnd == statusWordsEnd()
  let lines = boxes.withFact("sb-line")
  let tabs = boxes.withFact("sb-index")
  let chips = boxes.withFact("sb-chip")
  # The inbox group: one, drawing the story's inbox, with the window's one
  # Next press target.
  let want = expectedGroupOf(story)
  let gw = if setting.placement == sbpPanel: inboxGroupWidthPx(want)
           else: lineGroupWidth(want, g.line.w, m.frame.sessions.tabGap,
                                if setting.overflow == sboPopup: m.frame.sessions.tabMinWidth
                                else: 0)
  let groups = boxes.withFact("sb-group")
  ck groups.len == (if gw > 0 or setting.placement == sbpPanel: 1 else: 0)
  var nexts, prevs, bells, autos, badges: seq[int]
  for i, b in boxes:
    case b.rawAttr("data-ct-inbox-step")
    of "inbox-next": nexts.add i
    of "inbox-prev": prevs.add i
    else: discard
    if b.attrs.kind == JObject and b.attrs.hasKey("data-ct-inbox-bell"): bells.add i
    if b.rawAttr("data-ct-inbox-auto").len > 0: autos.add i
    if b.rawAttr("data-ct-inbox-badge").len > 0: badges.add i
  ck nexts.len == 1
  ck prevs.len == 1
  ck bells.len == 1
  ck autos.len == (if want.autoOn: 1 else: 0)
  ck badges.len == (if want.badge.len > 0: 1 else: 0)
  if groups.len == 1:
    let gb = boxes[groups[0]]
    ck gb.fact("sb-group-width") == $gw
    for i in nexts & prevs & bells & autos & badges:
      ck boxes.descendsFrom(i, groups[0])
    if nexts.len == 1: ck boxes[nexts[0]].rawAttr("data-ct-enabled") == $want.nextEnabled
    if prevs.len == 1: ck boxes[prevs[0]].rawAttr("data-ct-enabled") == $want.prevEnabled
    if bells.len == 1: ck boxes[bells[0]].rawAttr("data-ct-inbox-bell") == want.badge
    # Never on a row, whatever the tabs do.
    for i in rowEls: ck not boxes.descendsFrom(groups[0], i)
  if setting.placement == sbpPanel:
    # In the docked list's head.
    ck groups.len == 1 and boxes[groups[0]].fact("sb-group") == "head"
    let heads = boxes.withFact("head", "sessions")
    ck heads.len == 1
    if groups.len == 1 and heads.len == 1: ck boxes.descendsFrom(groups[0], heads[0])
    ck root.fact("sb-group-room") == "0"
  else:
    ck groups.len == 1 and boxes[groups[0]].fact("sb-group") == "line"
    ck root.fact("sb-group-width") == $gw
    ck root.fact("sb-group-room") == $(if gw > 0: gw + m.frame.sessions.tabGap else: 0)
  if setting.placement == sbpPanel:
    # No tabs in either bar; the sessions are the docked list on the
    # body's left.
    ck lines.len == 0 and tabs.len == 0 and chips.len == 0 and nRows == 0
    let dock = boxes.withFact("sb-dock")
    ck dock.len == 1
    if dock.len == 1:
      let d = boxes[dock[0]]
      ck d.x == 0 and d.y == body.y and d.h == body.h and d.w == SessionsBarDockPx
      var list = false
      for i in boxes.withFact("surface", "agent-harbor-session-list"):
        if boxes[i].parent == dock[0] and boxes[i].fact("mode") == "docked": list = true
      ck list
    return
  ck lines.len == 1
  if lines.len != 1: return
  let line = boxes[lines[0]]
  ck line.rect == g.line
  if setting.placement == sbpTop:
    # In the top bar, between the omnibox and the window buttons.
    ck line.inside(top)
    let omni = boxes.withFact("sb-top", "omnibox")
    ck omni.len == 1
    ck line.x >= boxes[omni[0]].x + boxes[omni[0]].w
    for i in boxes.withFact("sb-top", "window-button"):
      ck line.x + line.w <= boxes[i].x
  else:
    # In the status line, after its own words: where the words drawn end.
    ck line.inside(status)
    ck line.x >= statusWordsEnd()
    ck line.x == wordsEnd
  # The group last on the line, right-aligned to its end, its controls'
  # height, inside the line.
  let room = if gw > 0: gw + m.frame.sessions.tabGap else: 0
  if groups.len == 1:
    let gb = boxes[groups[0]]
    ck gb.parent == lines[0]
    ck gb.x + gb.w == line.x + line.w
    ck gb.w == gw and gb.h == window_top_bar.InboxControlHPx
    ck gb.inside(line)
    # Every tab on the line, and the chip, end before the group and its gap.
    for i in tabs & chips:
      if boxes[i].parent == lines[0]: ck boxes[i].x + boxes[i].w <= gb.x - m.frame.sessions.tabGap
  # The fit is what is drawn: the line's room less the group's.
  let fit = frameFitOf(m.frame.sessions, setting.overflow, g.line.w - room, g.rowWidth)
  ck root.fact("sb-mode") == $fit.mode
  ck nRows == fit.rows.len
  ck parseInt(root.fact("sb-popup")) == fit.popup.len
  ck boxes.stripTabs(lines[0]) == fit.inline
  for k, i in rowEls:
    ck boxes[i].fact("sb-row") == $k
    ck boxes.stripTabs(i) == fit.rows[k]
  # No tab twice, none both on the line and on a row, the rest behind the
  # chip.
  var drawn: HashSet[int]
  for i in tabs:
    let idx = parseInt(boxes[i].fact("sb-index"))
    ck idx notin drawn
    drawn.incl idx
  if fit.mode == sfRows: ck boxes.stripTabs(lines[0]).len == 0
  else: ck nRows == 0
  let n = parseInt(root.fact("sb-tabs"))
  ck n == m.frame.sessions.tabs.len
  for i in fit.popup: ck i notin drawn
  ck drawn.len + fit.popup.len == n
  # Every tab whole inside its strip.
  for i in tabs:
    ck boxes[i].inside(boxes[boxes[i].parent])
  # The active tab is drawn.
  let active = parseInt(root.fact("sb-active"))
  ck active >= 0 and active in drawn
  var activeDrawn = 0
  for i in tabs:
    if boxes[i].fact("active") == "true":
      inc activeDrawn
      ck parseInt(boxes[i].fact("sb-index")) == active
      # At the width the fit drew it at.
      ck boxes[i].w == fit.activeWidth
  ck activeDrawn == 1
  ck root.fact("sb-active-width") == $fit.activeWidth
  ck root.fact("sb-active-regime") == $fit.activeRegime
  # The chip: after the tabs it follows, inside its strip, holding the rest.
  ck chips.len == (if fit.chip: 1 else: 0)
  if chips.len == 1:
    let c = boxes[chips[0]]
    ck c.fact("sb-chip") == $fit.popup.len
    ck c.inside(boxes[c.parent])
    if fit.chipRow < 0: ck c.parent == lines[0]
    else: ck c.parent == rowEls[^1] and fit.chipRow == nRows - 1
    for i in tabs:
      if boxes[i].parent == c.parent: ck boxes[i].x + boxes[i].w <= c.x
  # What each story is named for.
  if story.many:
    if setting.overflow == sboRows:
      ck fit.mode == sfRows
      ck nRows == SessionsBarRowCap
      ck fit.chip and fit.chipRow == nRows - 1
    else:
      ck fit.mode == sfInline and fit.chip and fit.chipRow < 0
    ck active == n - 2
  else:
    # A few sessions, every one drawn and none behind a chip: on the line
    # when they fit what the inbox group leaves it (the active tab at its
    # drawn width, the others at their narrowest); otherwise, under `rows`,
    # on one row, the line keeping the group.
    let vm = m.frame.sessions
    let need = vm.tabMinWidth + vm.activeTabExtra + (n - 1) * (vm.tabMinWidth + vm.tabGap)
    if need <= g.line.w - room:
      ck fit.mode == sfInline and not fit.chip and nRows == 0
    else:
      ck setting.overflow == sboRows
      ck fit.mode == sfRows and not fit.chip and nRows == 1
    ck drawn.len == n

suite "the sessions bar's GPUI frame":
  test "every frame story at a laptop's and a wide window's size":
    let fixtures = frameFixtures()
    check fixtures.len == 11
    for fixture in fixtures:
      for (size, w, h) in Sizes:
        for mode in Modes:
          checkFrame(fixture, size, w, h, mode)
    check frameFailures == 0

  test "the +N menu opens into the window: upward at the bottom, downward at the top":
    for (fixture, up) in [("bottom-popup", true), ("top-popup", false),
                          ("bottom-rows", true), ("top-rows", false)]:
      for (size, w, h) in Sizes:
        checkpoint fixture & " @ " & size
        let m = mountFrame(fixture, w, h)
        check m.boxesOf.withFact("sb-menu").len == 0
        m.frame.sessions.toggleOverflow()
        let boxes = m.boxesOf
        let menus = boxes.withFact("sb-menu")
        check menus.len == 1
        if menus.len == 1:
          let menu = boxes[menus[0]]
          let c = boxes[boxes.withFact("sb-chip")[0]]
          let strip = boxes[c.parent]
          check menu.fact("sb-menu") == (if up: "up" else: "down")
          if up: check menu.y + menu.h <= strip.y
          else: check menu.y >= strip.y + strip.h
          check menu.y >= 0 and menu.y + menu.h <= h
          check menu.x >= 0 and menu.x + menu.w <= w
        m.close()

  test "a tab activated is drawn, and the frame is laid out again":
    let m = mountFrame("bottom-popup", 1440, 900)
    let first = m.frame.sessions.tabs[0].id
    discard m.frame.sessions.activate(first)
    let boxes = m.boxesOf
    check boxes[0].fact("sb-active") == "0"
    var found = false
    for i in boxes.withFact("sb-index", "0"):
      found = found or boxes[i].fact("active") == "true"
    check found
    m.close()

  test "a fixture only a terminal draws, or none, is refused":
    for fixture in ["inbox-keys-unavailable", "no-such-frame"]:
      expect ValueError:
        discard mountFrame(fixture, 1440, 900)

  test "the active tab gives way to a line too narrow for it and the chip":
    var seen: set[SessionsBarActiveRegime]
    for w in countup(1000, 2400, 10):
      checkpoint "top-popup @ " & $w & "x900"
      let m = mountFrame("top-popup", w, 900)
      let boxes = m.boxesOf
      let root = boxes[0]
      let g = sessionsBarFrameGeometry(m.frame.story.setting, 0, w, 900)
      # The line's room less the inbox group's, which the frame takes first.
      let gw = lineGroupWidth(expectedGroupOf(m.frame.story), g.line.w, m.frame.sessions.tabGap,
                              m.frame.sessions.tabMinWidth)  # `top-popup`: the tabs stay on the line
      let room = if gw > 0: gw + m.frame.sessions.tabGap else: 0
      let fit = frameFitOf(m.frame.sessions, m.frame.story.setting.overflow,
                           g.line.w - room, g.rowWidth)
      seen.incl fit.activeRegime
      check root.fact("sb-active-regime") == $fit.activeRegime
      let lines = boxes.withFact("sb-line")
      check lines.len == 1
      let line = boxes[lines[0]]
      # Where a tab on a row ends at the latest: its row's right edge.
      let rowRight = SessionsBarRowInsetPx + g.rowWidth
      proc onLine(b: auto): bool = b.y >= line.y and b.y < line.y + line.h
      var activeBox = -1
      for i in boxes.withFact("sb-index"):
        let b = boxes[i]
        # Nothing ends past its line: the bar's, short of the group at its
        # end, or, where the line is too narrow even for a cut tab (rule 7),
        # the row the tabs went to.
        if b.onLine: check b.x + b.w <= line.x + line.w - room
        else: check b.x + b.w <= rowRight
        if b.fact("active") == "true": activeBox = i
      check activeBox >= 0
      if activeBox >= 0:
        check boxes[activeBox].w == fit.activeWidth
        check (boxes[activeBox].fact("sb-opens-menu") == "true") == fit.popupFromActive
      let chips = boxes.withFact("sb-chip")
      check chips.len == (if fit.chip: 1 else: 0)
      for i in chips:
        if boxes[i].onLine: check boxes[i].x + boxes[i].w <= line.x + line.w - room
        else: check boxes[i].x + boxes[i].w <= rowRight
      if fit.popupFromActive:
        # The tab opens the menu, and it hangs from the tab.
        m.frame.sessions.toggleOverflow()
        let opened = m.boxesOf
        let menus = opened.withFact("sb-menu")
        check menus.len == 1
        if menus.len == 1:
          check opened[menus[0]].y >= line.y + line.h
          check opened[menus[0]].x >= 0 and opened[menus[0]].x + opened[menus[0]].w <= w
      m.close()
    checkpoint "regimes drawn: " & $seen
    check seen == {sarDrawn, sarShrunk, sarAlone}
