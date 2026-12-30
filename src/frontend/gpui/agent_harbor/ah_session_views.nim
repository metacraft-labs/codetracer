## gpui/agent_harbor/ah_session_views.nim — CTF-P1b. The GPUI views of the
## Agent Harbor sessions as CodeTracer's session tabs, over
## `SessionTabStripVM` (nim-agents-isonim-viewmodels): the strip in the
## caption bar, on one line or several, and the same tabs as a list, in the
## sidebar (collapsible to a rail of progress pies) or docked as a panel.
##
## The web prototype is `viewmodel/views/isonim_agent_harbor_session_tabs_view.nim`
## (styled by `agent_harbor.styl` and `session_tabs.styl`); this module draws
## the same parts in the same order with the same words, which both take from
## `viewmodel/views/agent_harbor_words.nim` (`tabLabelOf`, `countsText`, `metaOf`,
## the notices) so the two cannot say different things. What a tab says, and which
## tabs one line shows, is the viewmodel's (`tabs`, `groups`, `singleLine`):
## the width the view reports (`stripWidthPx`) is in pixels on both.
##
## The one thing this module decides that the web leaves to CSS is the
## several-line strip's line breaks: there is no `flex-wrap` in GPUI, so the
## tabs are packed with the viewmodel's own rule (`packTabRows`) over their
## measured widths.


import std/[math, options]

import ../../../common/pointer_shape
import isonim/core/[signals, computation]
import nim_agents_isonim_viewmodels/agent_harbor/session_tabs_vm
from ../../viewmodel/views/agent_harbor_words import
  tabLabelOf, countsText, metaOf, groupTooltip, AgentHarborTabsLoadingText,
  AgentHarborTabsErrorText, AgentHarborTabsEmptyText, HiddenSummary, HiddenSeverity,
  hiddenSessions, chipTitle, chipPie, countsFloor

from ../../../common/view_vocabulary/sessions_bar_fit import SessionsBarChipGapPx
import ./ah_theme
import ./ah_pie

export session_tabs_vm, ah_theme

const
  TabPadPx = 10            ## a tab's side padding (0.625em)
  TabInnerGapPx = 6        ## between a tab's mark, title, origin and close
  TabTitlePx = BodyLargePx ## the strip's 1rem (`.session-tab`; the title inherits it)
  TabOriginPx = CaptionPx  ## `.ah-tab-origin`: the caption size (measured 12px)
  TabClosePx = 10
  TabMaxPx* = 192          ## 12rem
  ActiveTabPx* = TabMinWidthPx + ActiveTabExtraPx
    ## 14rem: the session strip's active tab is exactly the width the
    ## viewmodel counts for it (`agent_harbor.styl`, `flex: 0 0 14rem`).
  WrapTabPx = 176          ## several lines: `flex: 0 1 11rem; max-width: 11rem`
  StripGapPx = session_tabs_vm.TabGapPx
  StripTopPx* = 4
    ## The caption bar's top padding above a strip line (`#menu`'s 6px, less
    ## the line's own 2px above its 26px tab), so a tab sits 6px down as on
    ## the web.
  AddButtonPx = 26
  ChipGapPx* = SessionsBarChipGapPx
    ## `.ah-tab-overflow-count` margin-right: 0.75rem
  MenuGapPx* = 6           ## DROPDOWN_TRIGGER_GAP: a menu hangs 6px below its bar
  MenuMinPx* = 220         ## `.session-tab-overflow-menu` min-width: 13.75em
  MenuItemPx* = 28         ## `.session-tab-overflow-item` min-height: 1.75rem
  MenuItemPadPx* = 10
  MenuItemTextPx* = BodyPx ## 0.875rem
  SidebarMaxPx* = 448      ## `.ah-session-list-sidebar` max-width: 28rem
  RailPx* = 40             ## collapsed: 2.5rem
  DockedColumnsFromPx = 768  ## `@container ah-session-list (min-width: 48rem)`
  DockedAgePx = 64           ## the docked grid's age column: 4rem
  GpuiStripPieGround* = pgWindow
    ## The ground GPUI draws its tab strips on (the session strip's and the
    ## initiative bar's host, `drawSessionTabStrip`, `drawInitiativeTabBar`):
    ## the window's surface. A `+N` chip at rest draws no fill over it, so
    ## its pie takes this ground's inks (`chipPieGround`). The web's caption
    ## bar is the canvas in Light (`pgStrip`, #e4e2df), not this surface
    ## (#f7f6f4); in Dark the two are one colour.

# ---------------------------------------------------------------------------
# The strip
# ---------------------------------------------------------------------------

proc tabContentWidth*(tab: SessionItem; closable: bool): int =
  ## A single-line tab's content width (its max-content: padding, pie,
  ## title, origin and, active, the close control), unclamped: the FLEX
  ## BASE SIZE of a `flex: 0 1 auto` tab (CSS Flexbox §9.2 step 3,
  ## https://www.w3.org/TR/css-flexbox-1/#algo-main-item), which the shrink
  ## starts from, not the width its min/max clamp it to.
  result = 2 * TabPadPx + PieTabPx + TabInnerGapPx + textPx(tabLabelOf(tab), TabTitlePx)
  if tab.originShort.len > 0: result += TabInnerGapPx + textPx(tab.originShort, TabOriginPx)
  if closable and tab.active: result += TabInnerGapPx + TabClosePx

proc tabWidth*(tab: SessionItem; closable: bool; wrapped = false): int =
  ## A tab's width as the web strip sizes it when nothing shrinks: the
  ## active tab exactly 14rem (it holds the close control); on several
  ## lines every other tab 11rem; on one line every other tab its content,
  ## between 10rem and 12rem (its hypothetical main size).
  if tab.active: return ActiveTabPx
  if wrapped: return WrapTabPx
  clamp(tabContentWidth(tab, closable), TabMinWidthPx, TabMaxPx)

proc fitExactWidths*(bases, lo, hi: seq[float]; budget, gap: float;
                     fixed: seq[bool] = @[]): seq[float] =
  ## The widths, in fractions of a pixel as a browser keeps them, that a row
  ## of `flex: 0 1 auto` items takes in `budget` pixels, as CSS Flexbox §9.7
  ## resolves them ("Resolving Flexible Lengths",
  ## https://www.w3.org/TR/css-flexbox-1/#resolve-flexible-lengths).
  ## `bases` are the FLEX BASE SIZES (each item's content width, unclamped);
  ## each item is held between `lo[i]` and `hi[i]` (`Inf`: no maximum). A
  ## `fixed` item never flexes (the session strip's active tab, `flex: 0 0
  ## 14rem`); it keeps its base.
  ##
  ## 1. Each item's hypothetical size is its base clamped to its min / max;
  ##    a row whose hypothetical sizes fit is laid out at them.
  ## 2. Otherwise it shrinks. A fixed item, and one whose base is below its
  ##    hypothetical size (raised to its minimum), is frozen at its
  ##    hypothetical size. The rest share the deficit IN PROPORTION TO
  ##    THEIR BASE SIZES (the scaled flex shrink factor, shrink 1 × base),
  ##    measured from the bases, not from the clamped sizes: so a long
  ##    title (base above the maximum) still gives up the most.
  ## 3. Each round, an item whose share takes it past its minimum or maximum
  ##    is clamped; when the clamps add up to a net growth the items clamped
  ##    to their minimum are frozen, a net shrink freezes those clamped to
  ##    their maximum, none freezes all; the rest share what is left
  ##    again.
  ##
  ## Nothing is rounded here: a row placed from these widths is snapped to
  ## whole pixels by its running total (`snapRow`), so its rounding does not
  ## add up along the row.
  let n = bases.len
  var hyp = newSeq[float](n)
  var frozen = newSeq[bool](n)
  for i in 0 ..< n:
    hyp[i] = if i < fixed.len and fixed[i]: bases[i]
             else: clamp(bases[i], lo[i], max(lo[i], hi[i]))
  let gaps = gap * float(max(0, n - 1))
  var total = gaps
  for v in hyp: total += v
  result = hyp
  if total > budget:
    for i in 0 ..< n:
      frozen[i] = (i < fixed.len and fixed[i]) or bases[i] < hyp[i]
    while true:
      var anyOpen = false
      var used = gaps
      var basis = 0.0
      for i in 0 ..< n:
        if frozen[i]: used += result[i]
        else:
          anyOpen = true
          used += bases[i]
          basis += bases[i]
      if not anyOpen or basis <= 0: break
      let free = budget - used
      var violation = 0.0
      var clampedTo = newSeq[float](n)   # >0 grew to a min, <0 cut to a max
      for i in 0 ..< n:
        if frozen[i]: continue
        let t = if free < 0: bases[i] + free * bases[i] / basis
                else: bases[i]
        let c = clamp(t, lo[i], max(lo[i], hi[i]))
        result[i] = c
        clampedTo[i] = c - t
        violation += c - t
      for i in 0 ..< n:
        if frozen[i]: continue
        if violation > 1e-9:
          if clampedTo[i] > 1e-9: frozen[i] = true
        elif violation < -1e-9:
          if clampedTo[i] < -1e-9: frozen[i] = true
        else: frozen[i] = true

proc snapRow*(widths: openArray[float]; gap: int; start = 0): seq[tuple[x, w: int]] =
  ## Where each item of a row laid out at fractional `widths`, `gap` whole
  ## pixels apart from `start`, is drawn in whole pixels: both of its edges
  ## rounded from the EXACT running total (`x0 = round(sum before)`, `x1 =
  ## round(sum after)`), its width the difference.
  ##
  ## A browser lays a flex row out in fractions of a pixel (CSS Flexbox §9.7
  ## resolves lengths as real numbers; Blink keeps them in 1/64 px
  ## `LayoutUnit`s and snaps to whole pixels only when it paints,
  ## https://chromium.googlesource.com/chromium/src/+/main/third_party/blink/renderer/platform/geometry/layout_unit.h,
  ## which is why the web layout record holds edges such as 957.421875).
  ## GPUI cannot be given those fractions: gpui rounds every authored
  ## length to a device pixel before its layout runs (`gpui-pre` 0.3.5
  ## `src/taffy.rs`, "pre-layout metric snapping"), so a row of fractional
  ## widths drawn as given loses up to a pixel per item, and the losses add
  ## up along the row (the initiative bar's `+N` chip ended 2.4px left of
  ## the web's after the bar's tabs). Snapping both edges
  ## from the running total keeps every edge within half a pixel of the
  ## browser's however many items precede it; the widths still sum to the
  ## rounded total, so the row ends where the browser's does.
  ##
  ## `gap` is whole pixels, so an item's left edge is the one before's right
  ## edge plus `gap` exactly: GPUI, placing the items from these widths and
  ## that gap, puts each at `x`.
  var edge = float(start)
  for w in widths:
    let x0 = int(round(edge))
    let x1 = int(round(edge + w))
    result.add (x: x0, w: x1 - x0)
    edge += w + float(gap)

proc fitWidths*(widths: seq[int]; budget, minPx, gap: int;
                fixed: seq[bool] = @[]; mins: seq[int] = @[];
                maxes: seq[int] = @[]): seq[int] =
  ## The whole-pixel widths a row of `flex: 0 1 auto` tabs takes in `budget`
  ## pixels: `fitExactWidths` over integer flex base sizes `widths`, each tab
  ## held between its minimum (`mins[i]` when given, its min-content, never
  ## above its base; else `minPx`) and its maximum (`maxes[i]`; none when not
  ## given).
  ##
  ## The widths are whole pixels and a browser's are not, so the result is
  ## rounded so the row keeps the browser's total: each tab the floor of
  ## its exact width, and the pixels that leaves go one each to the tabs
  ## with the largest remainders (on a tie, the first), never past a tab's
  ## maximum.
  let n = widths.len
  var bases, lo, hi = newSeq[float](n)
  for i in 0 ..< n:
    bases[i] = float(widths[i])
    lo[i] = float(if i < mins.len: min(mins[i], widths[i]) else: minPx)
    hi[i] = if i < maxes.len: float(maxes[i]) else: Inf
  let target = fitExactWidths(bases, lo, hi, float(budget), float(gap), fixed)
  # Whole pixels, keeping the exact total.
  result = newSeq[int](n)
  var exactSum = 0.0
  var given = 0
  for i in 0 ..< n:
    result[i] = int(floor(target[i] + 1e-9))
    exactSum += target[i]
    given += result[i]
  var left = int(round(exactSum)) - given
  while left > 0:
    var best = -1
    var bestRem = -1.0
    for i in 0 ..< n:
      let rem = target[i] - float(result[i])
      if float(result[i] + 1) > max(lo[i], hi[i]) + 1e-9: continue
      if rem > bestRem + 1e-9:
        best = i
        bestRem = rem
    if best < 0 or bestRem <= 1e-9: break
    inc result[best]
    dec left

proc drawTab*(r: GpuiRenderer; p: AhPalette; vm: SessionTabStripVM;
              tab: SessionItem; closable: bool; widthPx = -1;
              opensMenu = false): GpuiElement =
  ## One session tab, `widthPx` wide (its own width, `tabWidth`, when not
  ## given; 0 is a width, the sessions bar's active tab on a line with no
  ## room): the strip's, and the sessions bar's (`ah_sessions_bar_frame`).
  ## `opensMenu`: a press opens and closes the `+N` menu instead (the
  ## sessions bar's active tab when its chip gave way to it).
  let id = tab.id
  let w = if widthPx >= 0: widthPx else: tabWidth(tab, closable)
  result = r.box(pairs = [("width", $w & "px"), ("height", $StripTabPx & "px"),
                          ("items", "center"), ("gap", $TabInnerGapPx & "px"),
                          ("padding-left", $TabPadPx & "px"),
                          ("padding-right", $TabPadPx & "px"),
                          ("rounded", $ControlRadiusPx & "px"),
                          ("flex-shrink", "0"), ("cursor", cursorOf(hkControl))])
  if tab.active: r.setStyle(result, "background", p.activeTab)
  r.tag(result, "tab", id)
  r.tag(result, "session-tab", id)
  r.tag(result, "attention", $tab.attention)
  r.tag(result, "active", $tab.active)
  r.tag(result, "tooltip", tab.tooltip)
  # The tab's progress pie, read from the viewmodel (`SessionItem.pie`), on
  # the tab's own ground: the active tab's fill, else the window.
  r.appendChild(result, r.drawPie(p, tab.pie, p.pieGroundColour(tabPieGround(tab.active)), PieTabPx))
  let title = r.text(tabLabelOf(tab), TabTitlePx,
                     if tab.active: p.activeTabText else: p.textCaption,
                     pairs = [("flex-grow", "1")])
  r.tag(title, "label", tabLabelOf(tab))
  r.appendChild(result, title)
  if tab.originShort.len > 0:
    let origin = r.text(tab.originShort, TabOriginPx,
                        if tab.active: p.activeTabOrigin else: p.textCaption,
                        shrink = false)
    r.tag(origin, "origin", tab.originShort)
    r.appendChild(result, origin)
  if closable and tab.active:
    # The layout's close image (`.session-tab-close`), not a glyph.
    let close = r.tabCloseIcon(p)
    r.setStyle(close, "cursor", cursorOf(hkControl))
    r.tag(close, "close", id)
    r.addEventListener(close, "click", proc() = discard vm.close(id))
    r.appendChild(result, close)
  if vm.isInFocus(tab):
    # The focused initiative's tabs: a flat 2px underline in the action
    # role, inside the tab's corners (`.ah-tab-in-focus::after`), never a
    # fill -- a fill reads as the active tab.
    r.setStyle(result, "position", "relative")
    r.appendChild(result, r.underline(p.borderAction, 8, w))
    r.tag(result, "in-focus", "true")
  r.addEventListener(result, "click", proc() =
    if opensMenu: vm.toggleOverflow()
    else: discard vm.activate(id))

proc drawStatusTab(r: GpuiRenderer; p: AhPalette; vm: SessionTabStripVM;
                   message, kind: string; retry: bool; widthPx: int): GpuiElement =
  ## A tab-shaped notice in place of the tabs: loading, empty, or an error
  ## with its Retry. At most what the line leaves beside "+" INSIDE the
  ## strip's 8px right inset (the tabs' budget, `widthPx - 8`), so "+"
  ## keeps the inset as it does beside tabs.
  result = r.stripNotice(p, message, kind, TabTitlePx)
  r.setStyle(result, "max-width", $max(0, widthPx - 8 - AddButtonPx - StripGapPx) & "px")
  if retry:
    let target = vm
    r.appendChild(result, r.stripRetry(p, proc() = target.load()))

proc drawAddButton(r: GpuiRenderer; p: AhPalette): GpuiElement =
  ## "+", a round ghost control (`session-tab-add`).
  result = r.box(pairs = [("width", $AddButtonPx & "px"), ("height", $AddButtonPx & "px"),
                          ("rounded", $(AddButtonPx div 2) & "px"), ("items", "center"),
                          ("justify", "center"), ("background", p.tertiary),
                          ("flex-shrink", "0")])
  r.tag(result, "add", "+")
  r.appendChild(result, r.plusIcon(p))

const
  ChipChevronPx* = 18
    ## The `+N` chip's chevron-down before its count when it hides nothing
    ## that asks for the reader (`.session-tab-overflow::before`, 1.125rem,
    ## at 0.7 of the chip's ink), with no gap to the count.
  ChipChevronOpacity = 0.7

proc overflowChipSpan(words: float; marked: bool): float =
  ## The chip around `+N` words `words` wide: 8px in on either side, and
  ## before the words the chip's `::before`, the 18px chevron, when nothing
  ## it hides waits or failed; when something does, the pie in its place and
  ## its 4px; at least 28px.
  max(28.0, 16.0 + words + (if marked: float(PieTabPx + 4) else: float(ChipChevronPx)))

proc overflowChipWidth*(hidden: int; marked: bool): int =
  ## How wide `drawOverflowChip` draws, in whole pixels.
  int(overflowChipSpan(float(textPx("+" & $hidden, CaptionPx)), marked))

proc overflowChipWidth*(h: HiddenSummary): int =
  overflowChipWidth(h.hidden, h.severity != hsNone)

proc overflowChipExactWidth*(h: HiddenSummary): float =
  ## How wide the browser sizes the same chip: its `+N` at the words' exact,
  ## kerned width (`textWidth`), unrounded (the web's 28.4375px for `+3`).
  overflowChipSpan(textWidth("+" & $h.hidden, CaptionPx), h.severity != hsNone)

proc drawOverflowChip*(r: GpuiRenderer; p: AhPalette; h: HiddenSummary;
                       onClick: proc(); open = false): GpuiElement =
  ## `+N`: the tabs one line has no room for. It takes the most severe
  ## status of what it hides: a failed tab gives it the error role's pie and
  ## its words the error colour, a waiting one the warning role's pie
  ## (`chipPie`: the unknown shape, since a chip has no progress; none when
  ## nothing hidden waits or failed); its tooltip (`chipTitle`) and the
  ## pie's accessible name say so in words.
  let hidden = h.hidden
  # A chip the shape of "+" beside it (`.ah-tab-overflow-count`): 24px
  # high on the secondary-hover surface, 12px clear of "+".
  let marked = h.severity != hsNone
  result = r.box(pairs = [("height", "24px"), ("min-width", "28px"),
                          ("items", "center"), ("justify", "center"),
                          ("gap", (if marked: "4px" else: "0px")),
                          ("padding-left", "8px"), ("padding-right", "8px"),
                          ("rounded", $ControlRadiusPx & "px"), ("flex-shrink", "0"),
                          ("cursor", cursorOf(hkControl))])
  # At rest no fill and no outline, its words in the label role -- a hidden
  # tab that waits is told by the warning pie, one that failed by the
  # error pie and the error colour; while its menu is open the tertiary
  # surface and the body colour (`.ah-tab-strip .ah-tab-overflow-count`,
  # `.overflow-open`, `.ah-att-failed`).
  if open: r.setStyle(result, "background", p.tertiary)
  r.tag(result, "overflow", $hidden)
  r.tag(result, "overflow-waits", $h.waiting)
  r.tag(result, "overflow-failed", $h.failed)
  r.tag(result, "overflow-severity", $h.severity)
  r.tag(result, "tooltip", chipTitle(h, "tab", "tabs"))
  let ink = if h.severity == hsFailed: p.textError
            elif open: p.textBody else: p.textLabel
  # Before the count: when nothing it hides waits or failed, the chip's
  # `::before` (`.session-tab-overflow`), the chevron-down in the chip's ink
  # at 0.7; when something does, the most severe one's pie in its place
  # (`chipPie`, on the fill drawn under the chip, `chipPieGround`).
  let pie = chipPie(h, "tab", "tabs")
  if pie.isSome:
    r.appendChild(result, r.drawPie(p, pie.get,
                                    p.pieGroundColour(p.chipPieGround(open, GpuiStripPieGround)),
                                    PieTabPx))
  else:
    let glyph = r.chevronIcon(ink, float(ChipChevronPx), ChipChevronOpacity)
    r.tag(glyph, "chevron", "chevron")
    r.appendChild(result, glyph)
  let words = r.text("+" & $hidden, CaptionPx, ink, shrink = false)
  r.tag(words, "ink", ink)
  r.appendChild(result, words)
  if onClick != nil: r.addEventListener(result, "click", onClick)

proc menuItemWidth*(title: string; trailing: seq[string]): int =
  ## The width a dropdown takes for one item set on one line: the menu's own
  ## padding and border, the item's padding, its pie, title and quieter
  ## words, 8px apart.
  result = 2 * 4 + 2 + 2 * MenuItemPadPx + PieTabPx + 8 + textPx(title, MenuItemTextPx)
  for word in trailing: result += 8 + textPx(word, CaptionPx)

func hangMenuLeft*(chipRight, menuW, widthPx: int): int =
  ## Where a `+N` menu `menuW` wide starts when it hangs from the chip
  ## ending at `chipRight`, as the web's (`hangOverflowMenu`): its right
  ## edge on the chip's, shifted only as far as it must be to stay inside
  ## the `widthPx` window on either side.
  max(0, min(chipRight - menuW, widthPx - menuW))

proc drawMenu*(r: GpuiRenderer; p: AhPalette; top, left, width: int;
               kind: string): GpuiElement =
  ## A dropdown under the strip (`session-tab-overflow-menu`).
  ## The dropdown surface is the window's own (`dropdown-surface()`:
  ## surface-primary-default), outlined.
  result = r.box(column = true, pairs = [
    ("position", "absolute"), ("top", $top & "px"), ("left", $left & "px"),
    ("width", $width & "px"), ("background", p.ground), ("padding", "4px"),
    ("border-width", "1px"), ("border-color", p.borderPrimary),
    ("rounded", $ControlRadiusPx & "px")])
  r.tag(result, "menu", kind)

proc drawMenuItem*(r: GpuiRenderer; p: AhPalette; pie: ProgressPie;
                   title, key: string; active: bool;
                   trailing: openArray[(string, string)] = [];
                   onClick: proc() = nil; twoLines = false): GpuiElement =
  ## One item of a dropdown: its progress pie (the tab size, in the inks of
  ## the fill under the item, `menuItemPieGround`: the menu's, the window's
  ## surface, or the active item's), a title, then quieter facts -- on the
  ## title's line, or `twoLines`, under it (a stacked bar's full-width
  ## menu, 4px by 10px in).
  result = r.box(pairs = [("height", (if twoLines: "49" else: $MenuItemPx) & "px"),
                          ("items", "center"),
                          ("gap", "8px"), ("padding-left", $MenuItemPadPx & "px"),
                          ("padding-right", $MenuItemPadPx & "px"),
                          ("flex-shrink", "0"), ("cursor", cursorOf(hkControl))])
  if active: r.setStyle(result, "background", p.activeTab)
  r.tag(result, "menu-item", key)
  r.appendChild(result, r.drawPie(p, pie, p.pieGroundColour(menuItemPieGround(active)),
                                  PieTabPx))
  let titleEl = r.text(title, MenuItemTextPx,
                       if active: p.activeTabText else: p.textBody,
                       pairs = [("flex-grow", "1")])
  if twoLines:
    let column = r.box(column = true, pairs = [("flex-grow", "1"), ("min-width", "0px"),
                                               ("gap", "2px")])
    r.appendChild(column, titleEl)
    let facts = r.box(pairs = [("gap", "8px"), ("items", "center")])
    for (word, colour) in trailing:
      r.appendChild(facts, r.text(word, CaptionPx, colour, shrink = false))
    r.appendChild(column, facts)
    r.appendChild(result, column)
  else:
    r.appendChild(result, titleEl)
    for (word, colour) in trailing:
      r.appendChild(result, r.text(word, CaptionPx, colour, shrink = false))
  if onClick != nil: r.addEventListener(result, "click", onClick)

proc drawSessionTabStrip*(r: GpuiRenderer; host: GpuiElement;
                          vm: SessionTabStripVM; p: AhPalette; widthPx: int) =
  ## The strip into `host` (its children replaced), `widthPx` wide: one line
  ## or several by `vm.mode`.
  r.clearChildren(host)
  r.styles(host, [("position", "relative"),
                  ("background", p.pieGroundColour(GpuiStripPieGround)),
                  ("width", $widthPx & "px"), ("display", "flex"),
                  ("flex-direction", "column"), ("padding-top", $StripTopPx & "px")])
  r.tag(host, "surface", "agent-harbor-session-tabs")
  # The caption bar the strip stands for (the web's `.ah-tab-caption`): its
  # height is a layout region checked in pixels.
  r.tag(host, "caption", "session-tabs")
  r.tag(host, "mode", $vm.mode.val)
  r.tag(host, "state", stateName(vm.state.val))
  let tabs = vm.tabs
  var lines: seq[GpuiElement]
  proc newLine(): GpuiElement =
    # The tabs start at the bar's left edge, as `.session-tab-bar` does.
    result = r.box(pairs = [("height", $StripLinePx & "px"), ("items", "center"),
                            ("gap", $StripGapPx & "px")])
    lines.add result
  var line = newLine()
  var overflow: seq[int]
  # Where the `+N` chip starts (one line: the overflow menu hangs from it).
  var chipLeft = 0
  case vm.state.val
  of asIdle, asLoading:
    r.appendChild(line, r.drawStatusTab(p, vm, AgentHarborTabsLoadingText, "loading", false,
                                        widthPx))
  of asError:
    r.appendChild(line, r.drawStatusTab(p, vm, AgentHarborTabsErrorText & ": " &
                                        vm.error.val, "error", true, widthPx))
  of asReady:
    if tabs.len == 0:
      r.appendChild(line, r.drawStatusTab(p, vm, AgentHarborTabsEmptyText, "empty", false,
                                          widthPx))
    else:
      let closable = tabs.len > 1
      if vm.mode.val == tsmMultiLine:
        var widths: seq[int]
        for tab in tabs: widths.add tabWidth(tab, closable, wrapped = true)
        # The last line also holds "+".
        let budget = max(TabMinWidthPx, widthPx - 8 - AddButtonPx - StripGapPx)
        let rows = packTabRows(widths, budget, StripGapPx)
        for ri, row in rows:
          if ri > 0: line = newLine()
          for i in row: r.appendChild(line, r.drawTab(p, vm, tabs[i], closable, widths[i]))
      else:
        let layout = vm.singleLine
        overflow = layout.overflow
        # Each tab's flex base size is its content width, unclamped, and
        # its maximum 12rem (`fitWidths`, §9.7): a long title shrinks from
        # its whole width, so short titles are not narrowed to make room.
        var widths, maxes: seq[int]
        var fixed: seq[bool]
        for i in layout.visible:
          widths.add(if tabs[i].active: ActiveTabPx else: tabContentWidth(tabs[i], closable))
          maxes.add(if tabs[i].active: ActiveTabPx else: TabMaxPx)
          fixed.add tabs[i].active
        # "+" and, when tabs overflow, the `+N` chip as `drawOverflowChip`
        # draws it, 12px clear of "+".
        var attentions: seq[SessionAttention]
        for i in overflow: attentions.add tabs[i].attention
        let controls = AddButtonPx + StripGapPx +
                       (if overflow.len > 0: overflowChipWidth(hiddenSessions(attentions)) + ChipGapPx
                        else: 0)
        let fitted = fitWidths(widths, widthPx - 8 - controls, TabMinWidthPx, StripGapPx,
                               fixed, maxes = maxes)
        for k, i in layout.visible:
          r.appendChild(line, r.drawTab(p, vm, tabs[i], closable, fitted[k]))
          chipLeft += fitted[k] + StripGapPx
  var chipRight = -1
  if overflow.len > 0:
    var attentions: seq[SessionAttention]
    for i in overflow: attentions.add tabs[i].attention
    let hidden = hiddenSessions(attentions)
    let target = vm
    let chip = r.drawOverflowChip(p, hidden, proc() = target.toggleOverflow(),
                                  open = vm.overflowOpen.val)
    # 12px clear of "+" (the strip's 4px gap plus the chip's 8px margin).
    r.setStyle(chip, "margin-right", $(ChipGapPx - StripGapPx) & "px")
    r.tag(chip, "strip-overflow", $overflow.len)
    r.appendChild(line, chip)
    chipRight = chipLeft + overflowChipWidth(hidden)
  r.appendChild(line, r.drawAddButton(p))
  for l in lines: r.appendChild(host, l)
  r.tag(host, "lines", $lines.len)
  if vm.mode.val == tsmMultiLine:
    # Wrapped, the caption grows with its lines and keeps 6px under the last
    # tab (`#menu.ah-tab-caption-multiline`, `padding-bottom: 0.375rem`):
    # the last line's 30px hold the tab 2px down, so 4px more.
    r.setStyle(host, "padding-bottom", $(6 - (StripLinePx - StripTabPx) div 2) & "px")
  if overflow.len > 0 and vm.overflowOpen.val:
    # As wide as its widest item, from 13.75em to the window less 0.75rem,
    # 6px below the bar, hung from the `+N` chip as the web's
    # (`hangOverflowMenu`).
    var widest = 0
    for i in overflow:
      widest = max(widest, menuItemWidth(tabs[i].title,
                                         if tabs[i].originShort.len > 0: @[tabs[i].originShort]
                                         else: @[]))
    let menuW = clamp(widest, MenuMinPx, max(MenuMinPx, widthPx - 12))
    let menu = r.drawMenu(p, StripTopPx + lines.len * StripLinePx + MenuGapPx,
                          hangMenuLeft(chipRight, menuW, widthPx), menuW, "overflow")
    r.tag(menu, "strip-menu", "overflow")
    for i in overflow:
      let id = tabs[i].id
      var trailing: seq[(string, string)]
      if tabs[i].originShort.len > 0: trailing.add (tabs[i].originShort, p.textCaption)
      let target = vm
      r.appendChild(menu, r.drawMenuItem(p, tabs[i].pie, tabs[i].title,
                                         id, tabs[i].active, trailing,
                                         proc() = discard target.activate(id)))
    r.appendChild(host, menu)

proc mountSessionTabStrip*(r: GpuiRenderer; host: GpuiElement;
                           vm: SessionTabStripVM; p: AhPalette; widthPx: int) =
  ## Tells the viewmodel how wide the strip is (as the web mount measures
  ## its container) and redraws whenever the viewmodel moves.
  if widthPx > 0 and vm.stripWidthPx.val != widthPx: vm.stripWidthPx.val = widthPx
  createRenderEffect proc() =
    drawSessionTabStrip(r, host, vm, p, widthPx)

# ---------------------------------------------------------------------------
# The list: sidebar and docked
# ---------------------------------------------------------------------------

proc drawListRow(r: GpuiRenderer; p: AhPalette; vm: SessionTabStripVM;
                 tab: SessionItem; collapsed, columns: bool; widthPx = 0): GpuiElement =
  ## One session of the list: its progress pie (`SessionItem.pie`,
  ## `PieLinePx` across, in the inks of the fill drawn under the row:
  ## `sessionRowPieGround`), then its title, status word, meta, detail and
  ## age; on the collapsed rail, the pie alone.
  let id = tab.id
  let ground = p.pieGroundColour(sessionRowPieGround(tab.active))
  result = r.box(pairs = [("gap", "8px"), ("padding-top", "5px"),
                          ("padding-bottom", "5px"), ("padding-left", $InsetPx & "px"),
                          ("padding-right", $InsetPx & "px"), ("items", "start"),
                          ("cursor", cursorOf(hkControl)), ("flex-shrink", "0")])
  # The active session: the strip's active tab, as a row
  # (`.ah-session-row-active`). The focused initiative's rows: a 2px bar in
  # the action role down the left edge (`.ah-session-row.ah-tab-in-focus`),
  # never a fill.
  if tab.active: r.setStyle(result, "background", ground)
  r.setStyle(result, "position", "relative")
  if vm.isInFocus(tab) and not collapsed:
    r.appendChild(result, r.insetBar(p.borderAction, 2))
    r.tag(result, "in-focus", "true")
  r.tag(result, "row", id)
  r.tag(result, "attention", $tab.attention)
  r.tag(result, "active", $tab.active)
  r.tag(result, "tooltip", tab.tooltip)
  r.addEventListener(result, "click", proc() = discard vm.activate(id))
  if collapsed:
    # A rail row (`.ah-session-row-rail`): the pie alone, 8px above and
    # below it -- 28px.
    r.styles(result, [("justify", "center"), ("padding-top", "8px"),
                      ("padding-bottom", "8px")])
    r.appendChild(result, r.drawPie(p, tab.pie, ground, PieLinePx))
    return
  # The pie centred on the title's first line (20px), as the web's
  # `margin-top: 0.25rem`.
  let pieHolder = r.box(pairs = [("height", "20px"), ("items", "center")])
  r.appendChild(pieHolder, r.drawPie(p, tab.pie, ground, PieLinePx))
  r.appendChild(result, pieHolder)
  let detail = if tab.failureText.len > 0: tab.failureText
               elif tab.activity.len > 0: tab.activity[0].lineText
               else: ""
  let quiet = if tab.active: p.activeRowQuiet else: p.textCaption
  # 16px lines throughout (`type-ui-lineheight-body-sm` and `-caption-md`),
  # so a row is as tall as the web's: 5px, three 16px lines 1px apart, 5px.
  let lh = ("line-height", "16px")
  let title = r.text(tab.title, BodyPx, if tab.active: p.activeTabText else: p.textBody,
                     pairs = [lh])
  r.tag(title, "title", tab.title)
  # The status word keeps its status colour on the active row too
  # (`.ah-att-* .ah-session-row-status`): "needs input" stays the warning
  # colour there; only the meta and the detail turn quiet.
  let status = r.text(tab.statusLabel, CaptionPx, p.statusWordColour(tab.attention),
                      shrink = false, pairs = [lh])
  r.tag(status, "status", tab.statusLabel)
  let metaText = r.text(metaOf(tab), CaptionPx, quiet, pairs = [lh])
  r.tag(metaText, "meta", metaOf(tab))
  let meta = r.box(pairs = [("gap", "6px"), ("items", "center"), ("height", "16px")])
  r.appendChild(meta, status)
  r.appendChild(meta, metaText)
  var detailEl: GpuiElement
  if detail.len > 0:
    # A failure keeps the error role, on the active row too
    # (`.ah-session-row-detail.ah-session-row-failure`); any other detail is
    # `by-mode(caption, label)`, active or not.
    detailEl = r.text(detail, CaptionPx,
                      if tab.failureText.len > 0: p.textError else: p.rowDetail,
                      pairs = [lh])
    r.tag(detailEl, "detail", detail)
  # The age is the row's last grid column, sized to its text (`auto`), in
  # tabular figures (`.ah-session-row-age`).
  let age = r.text(tab.ageLabel, CaptionPx, p.textBodySubtle, shrink = false,
                   tabular = true, pairs = [("text-align", "right"), lh])
  r.tag(age, "age", tab.ageLabel)
  if columns:
    # Docked along the bottom of a wide window, a grid (`.ah-session-list-
    # docked .ah-session-row`): the pie, the title, the status and its meta,
    # then the age at the end of a 4rem column, 8px apart -- title and meta
    # columns sharing what is left equally -- and the activity under the
    # title, with no gap: 5px, two 16px lines, 5px.
    let column = max(0, (widthPx - 2 * InsetPx - PieLinePx - DockedAgePx - 3 * 8) div 2)
    let main = r.box(column = true, pairs = [("width", $column & "px"),
                                             ("flex-shrink", "0"), ("min-width", "0px")])
    r.appendChild(main, title)
    if detailEl != nil: r.appendChild(main, detailEl)
    r.appendChild(result, main)
    r.styles(meta, [("width", $column & "px"), ("flex-shrink", "0"), ("min-width", "0px")])
    r.appendChild(result, meta)
    let ageCell = r.box(pairs = [("width", $DockedAgePx & "px"), ("justify", "end"),
                                 ("flex-shrink", "0")])
    r.appendChild(ageCell, age)
    r.appendChild(result, ageCell)
    return
  else:
    let main = r.box(column = true, pairs = [("flex-grow", "1"), ("gap", "1px"),
                                             ("overflow", "hidden")])
    r.appendChild(main, title)
    r.appendChild(main, meta)
    if detailEl != nil: r.appendChild(main, detailEl)
    r.appendChild(result, main)
  r.appendChild(result, age)

type
  GroupHeaderWidths* = object
    ## A tree node's flex limits, in px: the title's least, and the
    ## counts' least and most.
    titleMin*, countsMin*, countsMax*: int

proc groupHeaderWidths*(widthPx: int; counts: string;
                        pied: bool): GroupHeaderWidths =
  ## The limits `drawGroupHeader` gives a node `widthPx` wide. The counts
  ## take at most half the line. Their least is their floor (CTF-P1c D7):
  ## the first count's number and its "…" (`countsFloor`, `1…`), its box a
  ## pixel wider than its words, since GPUI keeps a glyph only while the
  ## glyphs and the "…" sum to less than the box
  ## (`LineWrapper::should_truncate_line`). The title's least is half the
  ## line or what the line leaves it beside the fold, the pie (`pied`), the
  ## counts' floor and the 8px gaps, whichever is less: the title gives way
  ## before the counts go below their floor.
  let lineW = widthPx - 2 * InsetPx
  let floorPx = min(int(ceil(textWidth(countsFloor(counts), CaptionPx))),
                    textPx(counts, CaptionPx)) + 1
  var others = 12 + floorPx       # the fold's 12px and the counts' floor
  var parts = 3                   # fold, title, counts
  if pied:
    others += PieLinePx
    inc parts
  others += 8 * (parts - 1)
  GroupHeaderWidths(titleMin: max(0, min(lineW div 2, lineW - others)),
                    countsMin: floorPx, countsMax: lineW div 2)

proc drawGroupHeader(r: GpuiRenderer; p: AhPalette; vm: SessionTabStripVM;
                     group: SessionTabGroup; widthPx: int): GpuiElement =
  ## An initiative's node of the tree: fold control, the initiative's
  ## progress pie (`SessionTabGroup.pie`, in the inks of the fill drawn
  ## under the node: `sessionGroupPieGround`), name and its sessions'
  ## counts. Its milestones are the pie's words, in its accessible name and
  ## the node's tooltip (`groupTooltip`), not on the line. The node of the
  ## sessions launched for no initiative has no pie.
  let planId = group.planId
  let focused = planId.len > 0 and planId == vm.focusedPlan.val
  let ground = p.pieGroundColour(p.sessionGroupPieGround(focused))
  # `.ah-session-group-header`: 6px above, 4px below a 24px line, over a
  # hairline.
  result = r.box(pairs = [("gap", "8px"), ("items", "center"), ("height", "35px"),
                          ("padding-top", "6px"), ("padding-bottom", "4px"),
                          ("padding-left", $InsetPx & "px"),
                          ("padding-right", $InsetPx & "px"),
                          ("cursor", cursorOf(hkControl)), ("flex-shrink", "0")])
  r.rule(result, p.borderSecondary)
  # The focused initiative's node on the tertiary surface; its pie takes
  # that fill's inks.
  if focused: r.setStyle(result, "background", ground)
  r.tag(result, "group", planId)
  r.tag(result, "tooltip", groupTooltip(group))
  r.tag(result, "folded", $group.collapsed)
  r.tag(result, "state", $group.state)
  # `.ah-session-group-fold` (12px) and `.ah-session-group-title` in the
  # label role.
  r.appendChild(result, r.text(if group.collapsed: "\xE2\x96\xB8" else: "\xE2\x96\xBE",
                               CaptionPx, p.textLabel, shrink = false,
                               pairs = [("width", "12px")]))
  if planId.len > 0:
    let pie = r.drawPie(p, group.pie, ground, PieLinePx)
    r.tag(pie, "group-pie", "true")
    r.appendChild(result, pie)
  let countWords = countsText(group.counts)
  # The title and the counts share the line as the stylesheet has them
  # share it, and GPUI's flex layout (Taffy, CSS Flexbox §9.7,
  # https://www.w3.org/TR/css-flexbox-1/#resolve-flexible-lengths) resolves
  # it from the faces' real widths: the title `flex: 1 1 auto`, the counts
  # `flex: 0 100 auto` (`.ah-session-group-title`, `.ah-session-group-counts`).
  # An overfull line shrinks each in proportion to factor times content, so
  # the counts give way a hundred times faster, down to their floor; the
  # title gives way after them (`groupHeaderWidths` has the limits).
  let widths = groupHeaderWidths(widthPx, countWords, pied = planId.len > 0)
  let title = r.text(group.title, CaptionPx, p.textLabel, bold = true,
                     pairs = [("flex-grow", "1"), ("flex-shrink", "1"),
                              ("min-width", $widths.titleMin & "px")])
  r.tag(title, "title", group.title)
  r.appendChild(result, title)
  let counts = r.text(countWords, CaptionPx, p.textCaption,
                      pairs = [("flex-shrink", "100"),
                               ("min-width", $widths.countsMin & "px"),
                               ("max-width", $widths.countsMax & "px")])
  r.tag(counts, "counts", countsText(group.counts))
  r.appendChild(result, counts)
  let target = vm
  r.addEventListener(result, "click", proc() = target.toggleGroup(planId))

type
  SessionListSlot* = proc(): GpuiElement
    ## Draws a node the host puts in the session list's head (a window whose
    ## sessions are this list draws its inbox group there); called on each
    ## redraw of the list.

proc drawSessionList*(r: GpuiRenderer; host: GpuiElement; vm: SessionTabStripVM;
                      p: AhPalette; widthPx: int; headerSlot: SessionListSlot = nil) =
  ## The sidebar (`tsmSidebar`) or docked (`tsmDocked`) layout into `host`.
  ## `headerSlot`, when given, draws what goes on the head's title line,
  ## right-aligned (before the sidebar's collapse control); not while the
  ## list is collapsed to marks.
  r.clearChildren(host)
  let sidebar = vm.mode.val == tsmSidebar
  let collapsed = sidebar and vm.collapsed.val
  let w = if collapsed: RailPx elif sidebar: min(widthPx, SidebarMaxPx) else: widthPx
  let columns = not sidebar and w >= DockedColumnsFromPx
  r.styles(host, [("display", "flex"), ("flex-direction", "column"),
                  ("width", $w & "px"), ("height", "100%"), ("background", p.panel),
                  ("overflow", "hidden")])
  if sidebar:
    r.styles(host, [("border-right-width", "1px"), ("border-color", p.borderSecondary)])
  r.tag(host, "surface", "agent-harbor-session-list")
  r.tag(host, "mode", $vm.mode.val)
  r.tag(host, "collapsed", $collapsed)
  r.tag(host, "state", stateName(vm.state.val))
  # The head: SESSIONS, the summary, and the sidebar's collapse control.
  let head = r.box(column = true, pairs = [("padding-top", "4px"), ("padding-bottom", "4px"),
                                           ("padding-left", (if collapsed: "0" else: $InsetPx) & "px"),
                                           ("padding-right", (if collapsed: "0" else: $InsetPx) & "px"),
                                           ("gap", "8px"), ("flex-shrink", "0")])
  r.tag(head, "head", "sessions")
  r.rule(head, p.borderSecondary)
  let titleLine = r.box(pairs = [("items", "center"), ("height", $ControlPx & "px"),
                                 ("justify", if collapsed: "center" else: "space-between")])
  if not collapsed:
    r.appendChild(titleLine, r.tracked(r.text("SESSIONS", CaptionPx, p.textBody,
                                              bold = true, shrink = false)))
  if not collapsed and headerSlot != nil:
    # After the title, at the line's end: the line spreads its parts
    # (`space-between`), so on a docked head it is right-aligned.
    let slot = headerSlot()
    r.tag(slot, "head-slot", "true")
    r.appendChild(titleLine, slot)
  if sidebar:
    let target = vm
    let toggle = r.box(pairs = [("width", $ControlPx & "px"), ("height", $ControlPx & "px"),
                                ("items", "center"), ("justify", "center"),
                                ("rounded", $ControlRadiusPx & "px"), ("cursor", cursorOf(hkControl))])
    r.tag(toggle, "collapse", if collapsed: "expand" else: "collapse")
    r.appendChild(toggle, r.text(if collapsed: "\xC2\xBB" else: "\xC2\xAB", BodyPx,
                                 p.textLabel, shrink = false))
    r.addEventListener(toggle, "click",
                       proc() = target.collapsed.val = not target.collapsed.val)
    r.appendChild(titleLine, toggle)
  r.appendChild(head, titleLine)
  if not collapsed and vm.state.val == asReady:
    let ownLine = sidebar or not columns
    # On its own line under the title the summary wraps, as the web's does
    # (`.ah-session-list-summary`, `flex: 1 1 100%`, normal white space):
    # it names every state that has sessions, and a narrow list needs two
    # lines for them. Beside the title on a wide docked head it is one line.
    let summary = if ownLine:
                    r.text(vm.summaryText, CaptionPx, p.textCaption, shrink = false,
                           pairs = [("line-height", "24px"), ("white-space", "normal"),
                                    ("flex-shrink", "1"), ("min-width", "0px")])
                  else:
                    r.text(vm.summaryText, CaptionPx, p.textCaption,
                           pairs = [("line-height", "24px")])
    r.tag(summary, "summary", vm.summaryText)
    r.tag(summary, "list-summary", "true")
    if ownLine:
      r.appendChild(head, summary)
    else:
      # Docked across a wide window, the head is one line: the label, then
      # the summary beside it, 16px off (the head's 8px gap and the
      # summary's own `margin-left: 0.5rem`).
      r.styles(titleLine, [("justify", "start"), ("gap", "8px")])
      r.setStyle(summary, "margin-left", "8px")
      r.appendChild(titleLine, summary)
  elif not collapsed and (sidebar or not columns):
    # Loading or failed: the web still lays out the (empty) summary on its
    # own line under the title (`.ah-session-list-summary`, `flex: 1 1
    # 100%`), so the head keeps its 8px row gap and is as tall as when
    # ready, minus the words. An empty line of no height keeps that gap.
    let summary = r.box(pairs = [("height", "0px")])
    r.tag(summary, "summary-empty", "true")
    r.appendChild(head, summary)
  r.appendChild(host, head)
  if not collapsed and vm.sourceLabel.len > 0:
    let source = r.box(pairs = [("padding-top", "4px"), ("padding-bottom", "4px"),
                                ("height", "33px"), ("items", "center"),
                                ("padding-left", $InsetPx & "px"),
                                ("padding-right", $InsetPx & "px"),
                                ("flex-shrink", "0")])
    r.rule(source, p.borderSecondary)
    let s = r.text(vm.sourceLabel, CaptionPx, p.textCaption)
    r.tag(s, "source", vm.sourceLabel)
    r.appendChild(source, s)
    r.appendChild(host, source)
  case vm.state.val
  of asIdle, asLoading:
    r.appendChild(host, r.notice(p, if collapsed: Ellipsis else: AgentHarborTabsLoadingText,
                                 "loading"))
  of asError:
    let target = vm
    r.appendChild(host, r.errorBlock(p, "Could not load the sessions", vm.error.val,
                                     proc() = target.load()))
  of asReady:
    if vm.tabs.len == 0:
      r.appendChild(host, r.notice(p, AgentHarborTabsEmptyText, "empty"))
    else:
      let list = r.box(column = true, pairs = [("flex-grow", "1"), ("overflow", "hidden")])
      r.tag(list, "rows", "list")
      for group in vm.groups:
        let showHeader = vm.grouped.val and not collapsed
        if showHeader: r.appendChild(list, r.drawGroupHeader(p, vm, group, w))
        if not (group.collapsed and showHeader):
          for tab in group.tabs:
            r.appendChild(list, r.drawListRow(p, vm, tab, collapsed, columns, w))
      r.appendChild(host, list)

proc mountSessionList*(r: GpuiRenderer; host: GpuiElement; vm: SessionTabStripVM;
                       p: AhPalette; widthPx: int; headerSlot: SessionListSlot = nil) =
  createRenderEffect proc() =
    drawSessionList(r, host, vm, p, widthPx, headerSlot)
