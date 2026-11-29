## views/isonim_agent_harbor_sessions_bar_view.nim
##
## The Agent Harbor sessions bar on the web, over `SessionTabStripVM`: the
## session tabs where the `sessionsBar:` setting puts them, laid out by the
## one fit every front-end draws (`sessions_bar_fit.fitSessionsBar`).
##
## The view answers two nodes, and the host places each:
##
## - the bar's **line**, which goes where the bar is: in the top bar between
##   the omnibox and the window buttons, or in the status line after its own
##   words. It holds the tabs that fit there, then the `+N` chip when some
##   tabs are behind it.
## - the **rows** band, which goes above the top bar's controls or below
##   the status line. When the tabs do not fit the line and the setting
##   wraps them, they all leave the line together and fill at most three
##   rows; the last row ends in the `+N` chip when more remain.
##
## A tab is the strip's own (`renderAgentHarborTab`), so the bar and the
## caption strip draw the same tab; only where the tabs go is decided here,
## and that is the fit's, not the view's.
##
## The widths the fit is given are the stylesheet's (`agent_harbor.styl`,
## `.ah-tab-strip .session-tab.ah-tab`): a tab on the line may shrink to its
## narrowest (`SessionTabStripVM.tabMinWidth`), and a tab on a row is given
## its widest (`SessionsBarTabWrapPx`), so a row the fit packs is never
## wrapped again by the browser. The active tab is counted at the width it is
## drawn, on the line and on a row alike: the stylesheet draws it at exactly
## 14rem at every window width (`.session-tab.ah-tab.active`, the strip's
## narrowest and the viewmodel's `activeTabExtra`), wider than any other tab
## may shrink to. A fit that counted it as any other tab would leave too
## little room for the `+N` chip, which cannot shrink, and push the chip, or
## the active tab itself, past the line's end at some window widths.
## Where even the active tab and the chip do not fit, the fit has the active
## tab give way (`SessionsBarFit.activeWidth`: shrunk with the chip, or
## alone without it, the `+N` menu then opening from the tab), and the view
## draws the tab at exactly that width; its title is cut in code to it, as
## every one-line text of the strip is (`data-ah-cut`).

import isonim/core/[signals, computation]
import isonim/dsl/ui

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import nim_agents_isonim_viewmodels/agent_harbor/session_tabs_vm
import ../viewmodels/sessions_bar_fit
import ./isonim_session_tabs_view
import ./isonim_agent_harbor_session_tabs_view

export sessions_bar_fit

const
  SessionsBarLineClass* = "session-tab-bar ah-tab-strip ah-sb-line"
    ## The bar's line: a tab strip, so its tabs, chip and menu are styled as
    ## the caption strip's.
  SessionsBarRowsClass* = "ah-sb-rows"
  SessionsBarRowClass* = "session-tab-bar ah-tab-strip ah-sb-row"
  SessionsBarTabWrapPx* = 192
    ## A tab's width on an extra row: its widest (12rem).
  SessionsBarChipPx* = 48
    ## The `+N` chip's width in the bar (3rem, `.ah-sb-chip`).
  SessionsBarRowInsetPx* = 4
    ## Each extra row's inset at either end (0.25rem, `.ah-sb-row`).

type
  SessionsBarActiveWidths* = tuple[line, row: int]
    ## The widths the fit counts the active tab at, in CSS pixels.

  SessionsBarNodes*[N] = object
    line*: N
      ## The bar's line, for the top bar or the status line.
    rows*: N
      ## The extra rows' band, for above the top bar's controls or below the
      ## status line.

proc sessionsBarActiveWidthsOf*(vm: SessionTabStripVM): SessionsBarActiveWidths =
  ## The active tab's width as it is drawn: another tab's narrowest and the
  ## extra the active tab is drawn wider by (14rem), on the line and on a
  ## row; on a row never less than another tab is given there.
  let drawn = vm.tabMinWidth + vm.activeTabExtra
  (line: drawn, row: max(drawn, SessionsBarTabWrapPx))

proc sessionsBarFitOf*(vm: SessionTabStripVM; overflow: SessionsBarOverflow;
                       area, rowWidth: int; groupWidth = 0): SessionsBarFit =
  ## Tracked: where the bar's tabs go in a window, in CSS pixels. `area` is
  ## the line's room, `rowWidth` an extra row's, `groupWidth` the inbox
  ## group's (0: none on the line). Each tab is given the width it is drawn
  ## at: the active one its own (`sessionsBarActiveWidthsOf`).
  let tabs = vm.tabs
  let active = vm.activeIndex
  let activeWidths = sessionsBarActiveWidthsOf(vm)
  var mins, wraps: seq[int]
  for i in 0 ..< tabs.len:
    if i == active:
      mins.add activeWidths.line
      wraps.add activeWidths.row
    else:
      mins.add vm.tabMinWidth
      wraps.add SessionsBarTabWrapPx
  fitSessionsBar(SessionsBarFitInput(
    area: area, rowWidth: rowWidth, groupWidth: groupWidth,
    chipWidth: SessionsBarChipPx, gap: vm.tabGap, tabMins: mins, tabWraps: wraps,
    activeIndex: vm.activeIndex, overflow: overflow,
    rowCap: rowCapOf(terminal = false),
    rowsAllowed: rowsAllowedOf(terminal = false, screenRows = 0),
    activeFloor: vm.tabMinWidth))

proc sessionsBarFitText*(fit: SessionsBarFit): string =
  ## The fit's decision as one line of text, the form the web's line and
  ## rows band carry it in (`data-ah-sb-fit`) and the web's layout record
  ## keeps it in, so a check outside the browser can compare it with another
  ## host's: `<mode> inline=<i>,<i>... rows=<i>,<i>...|<i>... popup=<n>
  ## chip=<line|row|tab|none> active=<width>`, each tab by its index among
  ## the bar's tabs, in the order drawn; `chip` says where the `+N` menu
  ## opens from (`tab`: the active tab, the chip having given way to it) and
  ## `active` the width the active tab is drawn at.
  proc joined(tabs: seq[int]): string =
    for k, i in tabs:
      if k > 0: result.add ","
      result.add $i
  var rows: seq[string]
  for row in fit.rows: rows.add joined(row)
  var rowsText = ""
  for k, row in rows:
    if k > 0: rowsText.add "|"
    rowsText.add row
  let chip = if fit.chip: (if fit.chipRow < 0: "line" else: "row")
             elif fit.popupFromActive: "tab"
             else: "none"
  $fit.mode & " inline=" & joined(fit.inline) & " rows=" & rowsText &
    " popup=" & $fit.popup.len & " chip=" & chip & " active=" & $fit.activeWidth

proc appendRendered[R, N](r: R; host, child: N) =
  mixin appendChild
  r.appendChild(host, child)

proc renderChip[R](r: R; vm: SessionTabStripVM; tabs: seq[SessionItem];
                   popup: seq[int]): auto =
  ## `+N`: the caption strip's own chip (`renderAgentHarborOverflowChip`,
  ## which handles its press), marked as the bar's: a button in the tab
  ## order, carrying how many tabs it holds for a check to read.
  mixin setAttribute
  let chip = renderAgentHarborOverflowChip(r, vm, tabs, popup, " ah-sb-chip")
  r.setAttribute(chip, "role", "button")
  r.setAttribute(chip, "tabindex", "0")
  r.setAttribute(chip, "data-ah-sb-chip", $popup.len)
  chip

proc renderAgentHarborSessionsBar*[R, N](r: R; vm: SessionTabStripVM;
    setting: SessionsBarSetting; area, rowWidth: Signal[int];
    cb: AgentHarborTabCallbacks = AgentHarborTabCallbacks()): SessionsBarNodes[N] =
  ## The bar's line and its rows band over `vm`, laid out for the room the
  ## host measured (`area`, the line's; `rowWidth`, an extra row's). Rebuilt
  ## when the viewmodel or the room moves. Until the host has measured the
  ## line (`area` is 0), nothing is drawn: a fit for no room would put every
  ## tab behind the chip for one frame.
  ##
  ## The line and the band carry what the fit decided (`data-ah-sb-*`, the
  ## whole decision as `sessionsBarFitText` in `data-ah-sb-fit`), so a check
  ## reads the decision beside what was drawn.
  mixin clearChildren, setAttribute
  var line, rows: N
  discard ui(r):
    tdiv(ref = line, class = SessionsBarLineClass)
  discard ui(r):
    tdiv(ref = rows, class = SessionsBarRowsClass)
  # At the bottom the `+N` menu opens upward, into the window, and at the
  # top downward.
  let up = setting.placement == sbpBottom
  createRenderEffect proc() =
    r.clearChildren(line)
    r.clearChildren(rows)
    let tabs = vm.tabs
    let room = area.val
    let ready = vm.state.val == asReady and room > 0
    let fit = if ready: sessionsBarFitOf(vm, setting.overflow, room, rowWidth.val)
              else: SessionsBarFit(chipRow: -1)
    let open = vm.overflowOpen.val
    let closable = tabs.len > 1
    proc addTab(host: N; i: int) =
      let opens = fit.popupFromActive and i == vm.activeIndex
      let node = renderAgentHarborTab(r, vm, cb, tabs[i], closable, opensMenu = opens)
      r.setAttribute(node, "data-ah-sb-index", $i)
      if i == vm.activeIndex and fit.activeRegime != sarDrawn:
        # Given way to its line: exactly the width the fit counted, which
        # the stylesheet's fixed 14rem would not let it shrink to.
        let w = $fit.activeWidth & "px"
        r.setAttribute(node, "style", "flex: 0 0 " & w & "; min-width: " & w &
                                      "; max-width: " & w & ";")
      if opens:
        r.setAttribute(node, "data-ah-sb-opens-menu", "true")
        r.setAttribute(node, "aria-haspopup", "menu")
      r.appendRendered(host, node)
    proc addMenu(host: N) =
      var menu: N
      let menuNode = ui(r):
        tdiv(ref = menu, class = SessionTabOverflowMenuClass)
      for i in fit.popup:
        r.appendRendered(menu, renderAgentHarborOverflowItem(r, vm, cb, tabs[i]))
      r.appendRendered(host, menuNode)
    proc addChip(host: N) =
      r.appendRendered(host, renderChip(r, vm, tabs, fit.popup))
      addMenu(host)
    proc stripClass(base: string; chipHere: bool): string =
      result = base
      if chipHere:
        result.add " has-overflow"
        if open: result.add " overflow-open"
        if up: result.add " ah-sb-menu-up"
    # Where the `+N` menu hangs: from the chip's strip, or, when the chip
    # gave way, from the strip that holds the active tab.
    let menuFromActive = fit.popupFromActive and fit.popup.len > 0
    for i in fit.inline: addTab(line, i)
    let chipOnLine = fit.chip and fit.chipRow < 0
    let menuOnLine = chipOnLine or (menuFromActive and fit.mode == sfInline)
    if chipOnLine: addChip(line)
    elif menuOnLine: addMenu(line)
    for k, row in fit.rows:
      var rowNode: N
      discard ui(r):
        tdiv(ref = rowNode)
      let chipHere = fit.chip and fit.chipRow == k
      let menuHere = chipHere or (menuFromActive and vm.activeIndex in row)
      r.setAttribute(rowNode, "class", stripClass(SessionsBarRowClass, menuHere))
      r.setAttribute(rowNode, "data-ah-sb-row", $k)
      for i in row: addTab(rowNode, i)
      if chipHere: addChip(rowNode)
      elif menuHere: addMenu(rowNode)
      r.appendRendered(rows, rowNode)
    r.setAttribute(line, "class", stripClass(SessionsBarLineClass, menuOnLine))
    for node in [line, rows]:
      r.setAttribute(node, "data-ah-sb-mode", if ready: $fit.mode else: "pending")
      r.setAttribute(node, "data-ah-sb-tabs", $tabs.len)
      r.setAttribute(node, "data-ah-sb-rows", $fit.rows.len)
      r.setAttribute(node, "data-ah-sb-popup", $fit.popup.len)
      r.setAttribute(node, "data-ah-sb-active", $vm.activeIndex)
      r.setAttribute(node, "data-ah-sb-fit", if ready: sessionsBarFitText(fit) else: "")
      # The widths the fit counted the active tab at, for a check to hold
      # them to the width the tab is drawn.
      let activeWidths = sessionsBarActiveWidthsOf(vm)
      r.setAttribute(node, "data-ah-sb-active-min", $activeWidths.line)
      r.setAttribute(node, "data-ah-sb-active-wrap", $activeWidths.row)
      # And the width the fit drew it at, and why (it gives way to a line
      # too narrow for it and the chip).
      r.setAttribute(node, "data-ah-sb-active-width", $fit.activeWidth)
      r.setAttribute(node, "data-ah-sb-active-regime", $fit.activeRegime)
      r.setAttribute(node, "data-ah-sb-active-floor", $vm.tabMinWidth)
      r.setAttribute(node, "data-ah-sb-chip-room", $(SessionsBarChipPx + vm.tabGap))
    # Open, the menu is drawn, so it is hung from its chip (or the active
    # tab the chip gave way to) now.
    when defined(js):
      when N is isonim_dom.Element:
        if open and (fit.chip or menuFromActive):
          hangOverflowMenu(if menuOnLine: line else: rows)
  SessionsBarNodes[N](line: line, rows: rows)
