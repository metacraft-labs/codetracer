## IsoNim view for the global multi-session tab bar.
##
## The tab bar lives outside GoldenLayout and outside ``#ROOT`` so session
## switches cannot destroy it.  This view owns the tab DOM structure; callers
## provide plain records derived from ``Data.sessions`` and trigger a refresh
## when that session list, active index, or visible trace label changes.

import std/strutils
import isonim/dsl/ui
import isonim/core/[signals, computation]
import isonim/dsl/components
import isonim/testing/mock_dom
import ../viewmodels/session_tab_records
export session_tab_records
from ./agent_harbor_changes_inbox_words import InboxNextOperation,
  InboxPreviousOperation
from ../input/element_press import OperationAttribute
from ../viewmodels/agent_harbor_sessions_bar_words import AutoSwitchIndicatorText,
  AutoSwitchIndicatorTitle
import ../../../common/view_vocabulary/sessions_bar_fit

# The generic procs expand the DSL at their caller.
export signals, computation, components

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

type
  SessionSubTabDisplayMode* = enum
    ## Adaptive presentation of same-workspace sub-tab pills
    ## (Multi-Window-Tab-Management.md §"Same-workspace trace sub-tabs"):
    ## - `sstdExpanded`: horizontal room allows descriptive labels
    ##   (`static@19`, `defOpcodes`, test name) cleanly truncated if long.
    ## - `sstdCompact`: narrow strip collapses sub-tabs to compact 1-based
    ##   numeric pills (`1`, `2`, `3`, …) while preserving full tooltips.
    sstdExpanded = "expanded"
    sstdCompact = "compact"

  SessionTabsCallbacks* = object
    onSelect*: proc(index: int)
    onClose*: proc(index: int)
    onAdd*: proc()
    onToggleOverflow*: proc()
    onAgentHarbor*: proc()
      ## A press on the Agent Harbor item: open the session list.
    onInboxBell*: proc()
      ## A press on the inbox group's bell: open the inbox's popover.
    onInboxPrevious*: proc()
      ## Previous (`inbox.previous`, the window's `Alt+[`).
    onInboxNext*: proc()
      ## Next (`inbox.next`, the window's `Alt+]`).
    onSelectSubTab*: proc(tabIndex: int; subTab: SessionSubTabRecord)
    onDismissSubTab*: proc(tabIndex: int; subTab: SessionSubTabRecord)

const
  # A press on the bar is routed (Input-Routing-And-Keymaps.md section 5.1):
  # each element carries the operation it performs (`data-ct-operation`) and
  # the tab it is about (`data-ct-session-tab`), and holds no handler. The
  # front-end's one pointer listener resolves the press through the pointer
  # keymap, so a user's row can take it, and performs the operation with
  # `runSessionTabOperation`.
  SessionTabIndexAttribute* = "data-ct-session-tab"
    ## The index of the tab an element is about, among the bar's tabs.
  SessionSubTabIdAttribute* = "data-subtab-id"
    ## The id of the trace sub-tab a pill is (`SessionSubTabRecord.id`).
  SessionTabActivateOperation* = "session-tabs.activate"
  SessionTabCloseOperation* = "session-tabs.close-tab"
  SessionTabNewOperation* = "session-tabs.new"
  SessionSubTabActivateOperation* = "session-tabs.activate-sub-tab"
  AgentHarborSessionsOperation* = "agent-harbor.sessions"
  AgentHarborInboxOperation* = "agent-harbor.inbox"
  SessionTabBarOperations* = [SessionTabActivateOperation,
    SessionTabCloseOperation, SessionTabNewOperation,
    SessionSubTabActivateOperation, AgentHarborSessionsOperation,
    AgentHarborInboxOperation, InboxPreviousOperation, InboxNextOperation]
    ## Every operation an element of the bar carries.

static:
  doAssert OperationAttribute == "data-ct-operation"

const
  SessionTabBarId* = "session-tab-bar"
  SessionTabBarClass* = "session-tab-bar"
  SessionTabBarSingleClass* = "session-tab-bar single-session"
  SessionTabBarOverflowClass* = "session-tab-bar has-overflow"
  SessionTabBarSubTabsClass* = "session-tab-bar has-subtabs"
  SessionTabBarSubTabsExpandedClass* = "subtabs-expanded"
  SessionTabBarSubTabsCompactClass* = "subtabs-compact"
  SessionTabMinWidthPx* = CaptionStripPx.tabMin
    ## `.session-tab` `min-width 6em`: below it the strip overflows.
  SessionTabLabelMinWidthPx* = 72
  SessionSubTabMinWidthPx* = 28
  SessionSubTabExpandedMaxWidthPx* = 148
  SessionSubTabGapPx* = 4
  SessionTabButtonWidthPx* = 28
  SessionTabHorizontalPaddingPx* = 8
  SessionTabGapPx* = CaptionStripPx.gap
    ## `.session-tab` `margin-right CONTROL_GAP` (6px), the caption strip's
    ## gap in every host. It was counted as 2px here while the stylesheet
    ## drew 6px, so the strip thought it held tabs it had no room for.
  SessionTabRowsHostId* = "session-tab-rows"
    ## CTF-M3 4e: the rows band above the caption bar's line (ACI-AREQ6,
    ## ACI-AREQ9), at the top of `#menu`; empty while every tab is on the
    ## line.
  SessionTabRowsClass* = "session-tab-rows"
  SessionTabRowClass* = "session-tab-row"
  NativeWindowControlsInsetPx* = 78
    ## The room the caption bar keeps at its left for macOS's traffic-light
    ## buttons (`menu_bar.styl` `NATIVE_WINDOW_CONTROLS_INSET`: 3.875rem and
    ## 1rem at the 16px root), which the rows above the bar keep too.
  SessionTabRowsHeightVar* = "--session-tab-rows-height"
    ## The rows band's height, which the caption bar's height takes in
    ## (`shared_widgets.styl`), so everything under the bar moves down by it.
  SessionTabClass* = "session-tab"
  SessionTabActiveClass* = "session-tab active"
  SessionTabLabelClass* = "session-tab-label"
  SessionTabCloseClass* = "session-tab-close"
  SessionSubTabsClass* = "session-subtabs ah-rec-switch"
  SessionSubTabClass* = "session-subtab ah-rec-button"
  SessionSubTabLabelClass* = "session-subtab-label"
  SessionSubTabSpinnerClass* = "session-subtab-spinner"
  SessionSubTabMarkClass* = "session-subtab-mark"
  SessionTabAddClass* = "session-tab-add"
  SessionTabAddTitle* = "New tab"
    ## Accessible name / tooltip of the add-session control.
    ##
    ## `codetracer-specs/GUI/Multi-Window-Tab-Management.md` § Tab Behavior
    ## calls it 'The "+" button' that "opens a new empty tab (for loading a
    ## new trace)".  The plus glyph itself is drawn by
    ## `styles/components/session_tabs.styl` as a background image
    ## (`session_tab_add.svg`), so the button carries no text node; without
    ## this title the control has no name at all for a user hovering it, for
    ## a screen reader, or for a test.
  SessionTabOverflowClass* = "session-tab-overflow"
  SessionTabOverflowMenuClass* = "session-tab-overflow-menu"
  SessionTabOverflowItemClass* = "session-tab-overflow-item"
  SessionTabIdPrefix* = "session-tab-"
  SessionTabAgentSessionClass* = "agent-harbor-session"
    ## Added to an Agent Harbor session's tab (`session_tabs.styl` bounds its
    ## width at 16rem, its title elided, as in the GPUI window).
  SessionTabAgentHarborClass* = "session-tab-agent-harbor"
    ## The bar's Agent Harbor item, after the "+".
  SessionTabInboxGroupClass* = "session-tab-inbox-group"
    ## The bar's inbox group, right-aligned in the tab strip's slot.
  SessionTabInboxBellClass* = "session-tab-inbox-bell"
    ## The bell: the interim `alert_alarm_bell1.svg` as its background
    ## (`session_tabs.styl`), so the button carries no glyph.
  SessionTabInboxBadgeClass* = "session-tab-inbox-badge"
  SessionTabInboxPrevClass* = "session-tab-inbox-prev"
  SessionTabInboxNextClass* = "session-tab-inbox-next"
  SessionTabInboxAutoClass* = "session-tab-inbox-auto"
  InboxPreviousGlyph* = "\u2039"   ## ‹
  InboxNextGlyph* = "\u203A"       ## ›

proc normalizedVisibleTabCount*(tabCount, visibleTabCount: int): int =
  if tabCount <= 0:
    0
  elif visibleTabCount < 0:
    tabCount
  else:
    max(0, min(tabCount, visibleTabCount))

proc hasTabOverflow*(tabCount, visibleTabCount: int): bool =
  normalizedVisibleTabCount(tabCount, visibleTabCount) < tabCount

proc visibleTabIndexes*(tabCount, activeIndex, visibleTabCount: int): seq[int] =
  ## Keep a selected tab visible without shrinking tabs below their minimum
  ## width. When an overflowed tab becomes active, it replaces the last visible
  ## tab and pushes that previous tab into the overflow menu.
  let visibleCount = normalizedVisibleTabCount(tabCount, visibleTabCount)
  if visibleCount <= 0:
    return @[]

  let active =
    if activeIndex >= 0 and activeIndex < tabCount: activeIndex
    else: 0
  if active < visibleCount:
    for i in 0 ..< visibleCount:
      result.add(i)
  elif visibleCount == 1:
    result.add(active)
  else:
    for i in 0 ..< visibleCount - 1:
      result.add(i)
    result.add(active)

proc tabShowsSubTabs*(tab: SessionTabRecord): bool =
  ## Show sub-tab pills when a workspace tab holds >= 2 traces or has a
  ## child trace currently loading.
  if tab.subTabs.len >= 2:
    return true
  for sub in tab.subTabs:
    if sub.state == sstLoading:
      return true
  false

proc hasVisibleSubTabs*(tabs: openArray[SessionTabRecord]): bool =
  for tab in tabs:
    if tabShowsSubTabs(tab):
      return true
  false

proc cleanPathBaseName*(rawPath: string): string =
  ## Pure basename helper that strips trailing slashes and ignores empty or
  ## non-descriptive path placeholders (`.`, `/`, `trace`).
  var p = rawPath.strip()
  while p.len > 1 and (p[^1] == '/' or p[^1] == '\\'):
    p.setLen(p.len - 1)
  if p.len == 0 or p == "." or p == "/" or p == "\\":
    return ""
  var cut = max(p.rfind('/'), p.rfind('\\'))
  let tail = if cut >= 0: p[cut + 1 .. ^1] else: p
  if tail.len == 0 or tail == "." or tail == "..":
    ""
  else:
    tail

proc workspaceTabTitle*(folder, workspaceFolder, workdir, program: string;
                        hasSubTabs: bool; fallbackIndex: int): string =
  ## Derive the top-level `.session-tab-label` for a session tab:
  ## - Whenever a session belongs to a workspace folder (`folder` is set) or
  ##   holds same-workspace trace sub-tabs (`hasSubTabs`), the tab is named
  ##   after the **workspace folder** (`failing-test`), never the first
  ##   recording (`static@19`).
  ## - Standalone single-trace tabs with no workspace folder keep their
  ##   recorded program basename (`main.py`, `basics.py`, `main.c`).
  let folderName = cleanPathBaseName(folder)
  if folderName.len > 0:
    return folderName
  if hasSubTabs:
    let wsName = cleanPathBaseName(workspaceFolder)
    if wsName.len > 0:
      return wsName
    let wdName = cleanPathBaseName(workdir)
    if wdName.len > 0 and wdName != "trace":
      return wdName
  let progName = cleanPathBaseName(program)
  if progName.len > 0:
    return progName
  "Trace " & $(fallbackIndex + 1)

proc shortSubTabLabel*(sub: SessionSubTabRecord): string =
  ## Concise display text for an expanded sub-tab pill while the full
  ## descriptive name + state stays in `title` / `aria-label`.
  var raw = sub.label.strip()
  if raw.len == 0:
    return $sub.number
  if raw.startsWith("Macro: "):
    let tail = raw["Macro: ".len .. ^1].strip()
    if tail.len > 0: return tail
  elif raw.startsWith("Test: "):
    let tail = raw["Test: ".len .. ^1].strip()
    if tail.len > 0: return tail
  elif raw.startsWith("Const: "):
    let tail = raw["Const: ".len .. ^1].strip()
    if tail.len > 0: return tail
  elif raw.startsWith("Eval: "):
    let tail = raw["Eval: ".len .. ^1].strip()
    if tail.len > 0: return tail
  elif raw.startsWith("Static block (line ") and raw.endsWith(")"):
    let numPart = raw["Static block (line ".len ..< raw.len - 1].strip()
    if numPart.len > 0: return "static@" & numPart
  raw

proc estimateExpandedSubTabWidthPx*(sub: SessionSubTabRecord): int =
  ## Deterministic width estimate (CSS px) for one sub-tab pill in expanded
  ## label mode, clamped to `SessionSubTabExpandedMaxWidthPx`.
  let shown = min(shortSubTabLabel(sub).len, 22)
  let textPx = shown * 7
  let stateChromePx =
    case sub.state
    of sstLoading: 16
    of sstFailed: 14
    of sstReady: 0
  let chromePx = 16 + stateChromePx
  min(SessionSubTabExpandedMaxWidthPx, max(SessionSubTabMinWidthPx, textPx + chromePx))

proc resolveSubTabDisplayMode*(tabs: openArray[SessionTabRecord];
                               stripWidthPx: int): SessionSubTabDisplayMode =
  ## Decide whether workspace sub-tabs fit with descriptive labels
  ## (`sstdExpanded`) or must collapse to compact numeric pills (`sstdCompact`)
  ## with full tooltips.
  if not hasVisibleSubTabs(tabs):
    return sstdCompact
  if stripWidthPx <= 0:
    return sstdExpanded
  let multiSession = tabs.len > 1
  let chromeBudget = SessionTabButtonWidthPx + SessionTabHorizontalPaddingPx +
    (if multiSession: SessionTabButtonWidthPx else: 0)
  let available = max(0, stripWidthPx - chromeBudget)
  var required = 0
  for tab in tabs:
    if tabShowsSubTabs(tab):
      let labelPx = max(SessionTabLabelMinWidthPx, min(140, tab.label.len * 8 + 16))
      var pillsPx = 0
      for idx, sub in tab.subTabs:
        pillsPx += estimateExpandedSubTabWidthPx(sub)
        if idx > 0:
          pillsPx += SessionSubTabGapPx
      let closePx = if multiSession: 16 else: 0
      required += labelPx + 12 + pillsPx + closePx + 14 + SessionTabGapPx
    else:
      required += SessionTabMinWidthPx + SessionTabGapPx
  if required <= available:
    sstdExpanded
  else:
    sstdCompact

proc tabBarClass*(tabCount: int; visibleTabCount: int = -1;
                  hasSubTabs: bool = false;
                  subTabMode: SessionSubTabDisplayMode = sstdExpanded): string =
  if tabCount <= 1 and not hasSubTabs:
    return SessionTabBarSingleClass
  if hasTabOverflow(tabCount, visibleTabCount):
    if hasSubTabs: SessionTabBarOverflowClass & " has-subtabs"
    else: SessionTabBarOverflowClass
  elif hasSubTabs:
    SessionTabBarSubTabsClass
  else:
    SessionTabBarClass

proc anyAgentSession(tabs: seq[SessionTabRecord]): bool =
  for tab in tabs:
    if tab.agentSession: return true

proc tabBarClass*(tabs: seq[SessionTabRecord]; visibleTabCount: int = -1;
                  subTabMode: SessionSubTabDisplayMode = sstdExpanded): string =
  ## As above, counting the strip's visible sub-tabs, except that a strip
  ## holding an Agent Harbor session's tab is drawn even when that tab is its
  ## only one (D88).
  let hasSubTabs = hasVisibleSubTabs(tabs)
  if tabs.len == 1 and tabs.anyAgentSession and not hasSubTabs:
    SessionTabBarClass
  else:
    tabBarClass(tabs.len, visibleTabCount, hasSubTabs, subTabMode)


proc tabClass*(active: bool; hasSubTabs: bool = false): string =
  result = if active: SessionTabActiveClass else: SessionTabClass
  if hasSubTabs:
    result.add " has-subtabs"

proc subTabClass*(sub: SessionSubTabRecord;
                  subTabMode: SessionSubTabDisplayMode = sstdExpanded): string =
  result = SessionSubTabClass & " ah-rec-" & $sub.state
  result.add(if subTabMode == sstdCompact: " is-compact" else: " is-expanded")
  if sub.active:
    result.add " ah-rec-active is-active"
  case sub.state
  of sstLoading:
    result.add " is-loading"
  of sstFailed:
    result.add " is-failed"
  of sstReady:
    discard

proc tabClass*(tab: SessionTabRecord; active: bool): string =
  ## `tabClass(active, …)` for this tab: its sub-tabs, and an Agent Harbor
  ## session's tab's own class.
  tabClass(active, tabShowsSubTabs(tab)) &
    (if tab.agentSession: " " & SessionTabAgentSessionClass else: "")

proc invokeSelect(callbacks: SessionTabsCallbacks; index: int) =
  if not callbacks.onSelect.isNil:
    callbacks.onSelect(index)

proc invokeClose(callbacks: SessionTabsCallbacks; index: int) =
  if not callbacks.onClose.isNil:
    callbacks.onClose(index)

proc invokeAdd(callbacks: SessionTabsCallbacks) =
  if not callbacks.onAdd.isNil:
    callbacks.onAdd()

proc invokeToggleOverflow(callbacks: SessionTabsCallbacks) =
  if not callbacks.onToggleOverflow.isNil:
    callbacks.onToggleOverflow()

proc invokeAgentHarbor(callbacks: SessionTabsCallbacks) =
  if not callbacks.onAgentHarbor.isNil:
    callbacks.onAgentHarbor()

proc invokeSelectSubTab(callbacks: SessionTabsCallbacks; tabIndex: int;
                        sub: SessionSubTabRecord) =
  if sub.state == sstFailed and not callbacks.onDismissSubTab.isNil:
    callbacks.onDismissSubTab(tabIndex, sub)
  elif not callbacks.onSelectSubTab.isNil:
    callbacks.onSelectSubTab(tabIndex, sub)

proc invoke(callback: proc()) =
  if not callback.isNil:
    callback()

proc subTabAt*(tabs: seq[SessionTabRecord]; tabIndex: int;
               id: string): SessionSubTabRecord =
  ## The sub-tab `id` of the tab at `tabIndex`; an empty record (no `id`)
  ## when there is none.
  if tabIndex >= 0 and tabIndex < tabs.len and id.len > 0:
    for sub in tabs[tabIndex].subTabs:
      if sub.id == id:
        return sub

proc runSessionTabOperation*(callbacks: SessionTabsCallbacks; operation: string;
                             tabIndex = -1;
                             subTab = SessionSubTabRecord()): bool =
  ## Performs `operation`, which an element of the bar carries, through
  ## `callbacks`: on the tab at `tabIndex` (the element's
  ## `SessionTabIndexAttribute`), or on its trace sub-tab `subTab`. This is
  ## the front-end's procedure for a press the pointer keymap resolved. False
  ## for an operation the bar does not carry, or one that names no tab.
  case operation
  of SessionTabActivateOperation:
    if tabIndex < 0: return false
    callbacks.invokeSelect(tabIndex)
  of SessionTabCloseOperation:
    if tabIndex < 0: return false
    callbacks.invokeClose(tabIndex)
  of SessionSubTabActivateOperation:
    if tabIndex < 0 or subTab.id.len == 0: return false
    callbacks.invokeSelectSubTab(tabIndex, subTab)
  of SessionTabNewOperation: callbacks.invokeAdd()
  of AgentHarborSessionsOperation: callbacks.invokeAgentHarbor()
  of AgentHarborInboxOperation: invoke(callbacks.onInboxBell)
  of InboxPreviousOperation: invoke(callbacks.onInboxPrevious)
  of InboxNextOperation: invoke(callbacks.onInboxNext)
  else: return false
  true

proc runCarriedOperation*(callbacks: SessionTabsCallbacks;
                          tabs: seq[SessionTabRecord];
                          attribute: proc(name: string): string): bool =
  ## Performs the operation a pressed element of the bar carries, reading the
  ## element through `attribute` (its value, "" when it has none): the
  ## operation (`data-ct-operation`), the tab (`SessionTabIndexAttribute`)
  ## and the sub-tab (`SessionSubTabIdAttribute`) among `tabs`, the bar as
  ## drawn. A disabled element's press does nothing, and is still taken.
  ## Every renderer's press runs here, so they cannot differ.
  if attribute("disabled").len > 0:
    return true
  let operation = attribute(OperationAttribute)
  var tabIndex = -1
  try:
    tabIndex = parseInt(attribute(SessionTabIndexAttribute))
  except ValueError:
    discard
  runSessionTabOperation(callbacks, operation, tabIndex,
    subTabAt(tabs, tabIndex, attribute(SessionSubTabIdAttribute)))

proc renderSubTabButton[R, N](
    r: R;
    tabIndex: int;
    sub: SessionSubTabRecord;
    subTabMode: SessionSubTabDisplayMode;
    callbacks: SessionTabsCallbacks): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  let tip = if sub.tooltip.len > 0: sub.tooltip
            elif sub.label.len > 0: sub.label
            else: "Trace " & $sub.number
  let kindAttr = if sub.kind.len > 0: sub.kind else: "trace"
  let activeAttr = if sub.active: "true" else: "false"
  let expandedLabel = shortSubTabLabel(sub)
  var pill: N
  result = ui(r):
    button(ref = pill,
           `type` = "button",
           class = subTabClass(sub, subTabMode),
           title = tip,
           `aria-label` = tip,
           `data-ct-subtab` = $sub.number,
           `data-subtab-id` = sub.id,
           `data-subtab-kind` = kindAttr,
           `data-subtab-mode` = $subTabMode,
           `data-state` = $sub.state,
           `data-active` = activeAttr,
           `data-ct-operation` = SessionSubTabActivateOperation,
           `data-ct-session-tab` = $tabIndex):
      if subTabMode == sstdExpanded and expandedLabel.len > 0:
        span(class = SessionSubTabLabelClass):
          text expandedLabel
      else:
        span(class = "session-subtab-num"):
          text $sub.number
      if sub.state == sstLoading:
        span(class = SessionSubTabSpinnerClass, `aria-hidden` = "true"):
          discard
      elif sub.state == sstFailed:
        span(class = SessionSubTabMarkClass, `aria-hidden` = "true"):
          text "\xC3\x97"

proc captionStripWebFitOf*(tabCount, activeIndex, stripWidth, rowWidth: int;
                           addWidth = SessionTabButtonWidthPx +
                                      SessionTabHorizontalPaddingPx;
                           groupWidth = 0;
                           overflow = DefaultSessionsBarSetting.overflow): SessionsBarFit =
  ## CTF-M3 4e: where the web's caption strip puts its tabs, the shared fit
  ## over the caption strip's inputs (`captionStripFitInput`), as GPUI's
  ## caption bar and the terminal's top bar do: `stripWidth` is the strip's
  ## measured width, the "+" and the group in it; `rowWidth` an extra row's.
  ## The chip is counted at the sessions bar's width and margin, as GPUI
  ## counts it, so the same room gives the same answer in both.
  captionStripFitOf(CaptionStripPx, tabCount, activeIndex,
    area = max(0, stripWidth), rowWidth = max(0, rowWidth),
    addWidth = addWidth, groupWidth = groupWidth,
    chipWidth = SessionsBarChipPx + SessionsBarChipGapPx,
    overflow = overflow, rowCap = rowCapOf(terminal = false),
    rowsAllowed = rowsAllowedOf(terminal = false, 0))

proc renderSessionTab[R, N](
    r: R;
    tab: SessionTabRecord;
    index: int;
    active: bool;
    multiSession: bool;
    subTabMode: SessionSubTabDisplayMode;
    callbacks: SessionTabsCallbacks): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  var closeBtn: N
  var subTabsHost: N
  let showSubTabs = tabShowsSubTabs(tab)
  result = ui(r):
    tdiv(class = tabClass(tab, active),
         id = SessionTabIdPrefix & $index,
         title = tab.tooltip,
         `data-ct-operation` = SessionTabActivateOperation,
         `data-ct-session-tab` = $index):
      span(class = SessionTabLabelClass):
        text tab.label
      if showSubTabs:
        tdiv(ref = subTabsHost,
             class = SessionSubTabsClass,
             role = "group",
             `aria-label` = "Workspace traces"):
          discard
      if multiSession:
        span(ref = closeBtn, class = SessionTabCloseClass, title = "Close tab",
             role = "button", `data-ct-operation` = SessionTabCloseOperation,
             `data-ct-session-tab` = $index):
          discard
  if showSubTabs:
    for sub in tab.subTabs:
      r.appendChild(subTabsHost,
        renderSubTabButton[R, N](r, index, sub, subTabMode, callbacks))

proc renderAddButton[R, N](
    r: R;
    callbacks: SessionTabsCallbacks): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  ui(r):
    button(class = "ct-button-image-sm-secondary ct-button-no-border session-tab-add",
           title = SessionTabAddTitle,
           `data-ct-operation` = SessionTabNewOperation):
      discard

proc renderAgentHarborItem[R, N](
    r: R;
    item: AgentHarborItemRecord;
    callbacks: SessionTabsCallbacks): N =
  ui(r):
    tdiv(class = SessionTabAgentHarborClass, title = item.tooltip,
         role = "button", `data-ct-operation` = AgentHarborSessionsOperation):
      text item.text

proc renderInboxGroup*[R, N](
    r: R;
    group: InboxGroupRecord;
    callbacks: SessionTabsCallbacks): N =
  ## The bell (with the count while something waits), Previous, Next, and
  ## the auto-switch mark while it is on. A disabled step is drawn disabled
  ## and its press does nothing. A component: the caption bar appends it
  ## after the Agent Harbor item, and a story frame (CTF-P1d step 8's
  ## sessions-bar frames) places it on its own. Its width is the stylesheet's
  ## (`session_tabs.styl`); a frame reads it with `inboxGroupWidthPx` once it
  ## is drawn.
  mixin setAttribute, appendChild
  var bell, prev, next: N
  result = ui(r):
    tdiv(class = SessionTabInboxGroupClass, role = "group"):
      button(ref = bell,
             class = SessionTabInboxBellClass & (if group.muted: " muted" else: ""),
             title = group.bellTitle, `aria-label` = group.bellTitle,
             `data-ct-operation` = AgentHarborInboxOperation):
        discard
      button(ref = prev, class = SessionTabInboxPrevClass, title = group.prevTitle,
             `aria-label` = group.prevTitle,
             `data-ct-operation` = InboxPreviousOperation):
        text InboxPreviousGlyph
      button(ref = next, class = SessionTabInboxNextClass, title = group.nextTitle,
             `aria-label` = group.nextTitle,
             `data-ct-operation` = InboxNextOperation):
        text InboxNextGlyph
  if group.badge.len > 0:
    let badge = ui(r):
      span(class = SessionTabInboxBadgeClass & " " & group.badgeRole):
        text group.badge
    r.appendChild(bell, badge)
  if not group.prevEnabled: r.setAttribute(prev, "disabled", "disabled")
  if not group.nextEnabled: r.setAttribute(next, "disabled", "disabled")
  if group.autoOn:
    let mark = ui(r):
      span(class = SessionTabInboxAutoClass, title = AutoSwitchIndicatorTitle):
        text AutoSwitchIndicatorText
    r.appendChild(result, mark)

proc renderOverflowMenu[R, N](
    r: R;
    tabs: seq[SessionTabRecord];
    activeIndex: int;
    callbacks: SessionTabsCallbacks): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  result = ui(r):
    tdiv(class = SessionTabOverflowMenuClass):
      discard
  for i, tab in tabs:
    let itemClass = SessionTabOverflowItemClass &
      (if i == activeIndex: " active" else: "")
    let item = ui(r):
      tdiv(class = itemClass,
           `data-ct-operation` = SessionTabActivateOperation,
           `data-ct-session-tab` = $i):
        text tab.label
    r.appendChild(result, item)

proc renderOverflowButton[R, N](
    r: R;
    callbacks: SessionTabsCallbacks): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  ui(r):
    tdiv(class = SessionTabOverflowClass, title = "Show all tabs",
         onclick = proc() = callbacks.invokeToggleOverflow()):
      # Empty: the Design System's chevron-down is painted by the stylesheet
      # (`.session-tab-overflow::before`), not typed as a character.
      discard

proc renderSessionTabRows*[R, N](
    r: R;
    tabs: seq[SessionTabRecord];
    activeIndex: int;
    rows: seq[seq[int]];
    chipRow: int;
    callbacks: SessionTabsCallbacks = SessionTabsCallbacks();
    subTabMode: SessionSubTabDisplayMode = sstdExpanded;
    rowStarts: seq[int] = @[]): N =
  ## CTF-M3 4e: the rows band above the caption bar's line (ACI-AREQ6,
  ## ACI-AREQ9), for every renderer: one `.session-tab-row` per row of the
  ## fit (`captionStripWebFitOf`), each right-aligned by the stylesheet, and
  ## on `chipRow` the overflow button after its tabs, which opens the bar's
  ## overflow menu. Empty with no rows. Each row carries where the fit starts
  ## it (`rowStarts`, px from the row's left edge) as `data-row-start`, so a
  ## check can hold the stylesheet's placement to the fit's, which GPUI
  ## draws.
  mixin createElement, createTextNode, setAttribute, appendChild
  let multiSession = tabs.len > 1
  result = ui(r):
    tdiv(class = SessionTabRowsClass, `data-rows` = $rows.len):
      discard
  for k, row in rows:
    let line = ui(r):
      tdiv(class = SessionTabRowClass, `data-row` = $k):
        discard
    if k < rowStarts.len:
      r.setAttribute(line, "data-row-start", $rowStarts[k])
    for i in row:
      if i notin 0 ..< tabs.len: continue
      r.appendChild(line,
        renderSessionTab[R, N](r, tabs[i], i, i == activeIndex,
                               multiSession or tabs[i].agentSession,
                               subTabMode, callbacks))
    if k == chipRow:
      r.appendChild(line, renderOverflowButton[R, N](r, callbacks))
    r.appendChild(result, line)

proc renderSessionTabsPanel*[R, N](
    r: R;
    tabs: seq[SessionTabRecord];
    activeIndex: int;
    visibleTabCount: int = -1;
    callbacks: SessionTabsCallbacks = SessionTabsCallbacks();
    subTabMode: SessionSubTabDisplayMode = sstdExpanded;
    agentHarbor: AgentHarborItemRecord = AgentHarborItemRecord();
    inboxGroup: InboxGroupRecord = InboxGroupRecord();
    rowsHoldTabs = false): N =
  ## The session tab bar, for every renderer. `tabs` is a value the caller
  ## re-derives and redraws (`renderSessionTabsInto`). Each element carries
  ## its operation and its tab's index (`SessionTabIndexAttribute`), and a
  ## press on it is routed (`runSessionTabOperation`).
  ## `agentHarbor` is the Agent Harbor item after the "+" (none when its
  ## text is empty); `inboxGroup` the inbox group after it (none unless
  ## shown). With `rowsHoldTabs` the tabs are on the rows above the bar
  ## (`renderSessionTabRows`), and the line draws none of them.
  mixin createElement, createTextNode, setAttribute, appendChild
  let multiSession = tabs.len > 1
  let visibleCount = if rowsHoldTabs: tabs.len
                     else: normalizedVisibleTabCount(tabs.len, visibleTabCount)
  let visibleIndexes = if rowsHoldTabs: @[]
                       else: visibleTabIndexes(tabs.len, activeIndex, visibleCount)
  result = ui(r):
    tdiv(id = SessionTabBarId,
         class = tabBarClass(tabs, visibleCount, subTabMode),
         `data-subtab-mode` = $subTabMode)
  for i in visibleIndexes:
    r.appendChild(result,
      renderSessionTab[R, N](r, tabs[i], i, i == activeIndex,
                             multiSession or tabs[i].agentSession, subTabMode,
                             callbacks))
  r.appendChild(result, renderOverflowButton[R, N](r, callbacks))
  r.appendChild(result, renderAddButton[R, N](r, callbacks))
  if agentHarbor.text.len > 0:
    r.appendChild(result, renderAgentHarborItem[R, N](r, agentHarbor, callbacks))
  if inboxGroup.shown:
    r.appendChild(result, renderInboxGroup[R, N](r, inboxGroup, callbacks))
  r.appendChild(result, renderOverflowMenu[R, N](r, tabs, activeIndex, callbacks))

proc renderSessionTabsInto*[R, N](
    r: R;
    container: N;
    tabs: seq[SessionTabRecord];
    activeIndex: int;
    visibleTabCount: int = -1;
    callbacks: SessionTabsCallbacks = SessionTabsCallbacks();
    subTabMode: SessionSubTabDisplayMode = sstdExpanded;
    agentHarbor: AgentHarborItemRecord = AgentHarborItemRecord();
    inboxGroup: InboxGroupRecord = InboxGroupRecord();
    rowsHoldTabs = false) =
  ## Redraw the tab bar into the menu shell's `#session-tab-bar` host, for a
  ## renderer other than the browser's: the host is emptied and given the
  ## bar's class, and the bar's children are moved into it, as the browser's
  ## overload below does with the DOM's own calls. Like it, the class counts
  ## an Agent Harbor tab (`tabBarClass(tabs, …)`) and the bar carries the
  ## Agent Harbor item and the inbox group.
  mixin clearChildren, setAttribute, firstChild, nextSibling, isNilNode,
    appendChild
  r.clearChildren(container)
  let visibleCount = if rowsHoldTabs: tabs.len
                     else: normalizedVisibleTabCount(tabs.len, visibleTabCount)
  r.setAttribute(container, "class",
                 tabBarClass(tabs, visibleCount, subTabMode))
  r.setAttribute(container, "data-subtab-mode", $subTabMode)
  let panel = renderSessionTabsPanel[R, N](
    r, tabs, activeIndex, visibleCount, callbacks, subTabMode, agentHarbor,
    inboxGroup, rowsHoldTabs)
  var child = r.firstChild(panel)
  while not r.isNilNode(child):
    # Read before the move: `appendChild` detaches `child` from the panel.
    let next = r.nextSibling(child)
    r.appendChild(container, child)
    child = next

when defined(js):
  proc inboxGroupWidthPx*(group: isonim_dom.Element): int {.importjs:
    "((e) => e ? Math.ceil(e.getBoundingClientRect().width) : 0)(#)".}
    ## The drawn group's width in CSS pixels, which a web frame's fit
    ## reserves before any tab (`sessions_bar_fit`'s `groupWidth`); 0 for
    ## nil. The group is laid out by the stylesheet, so its width is read
    ## from the page rather than worked out.

  proc renderSessionTabsInto*(
      r: WebRenderer;
      container: isonim_dom.Element;
      tabs: seq[SessionTabRecord];
      activeIndex: int;
      visibleTabCount: int = -1;
      callbacks: SessionTabsCallbacks = SessionTabsCallbacks();
      subTabMode: SessionSubTabDisplayMode = sstdExpanded;
      agentHarbor: AgentHarborItemRecord = AgentHarborItemRecord();
      inboxGroup: InboxGroupRecord = InboxGroupRecord();
      rowsHoldTabs = false) =
    let containerNode = isonim_dom.Node(container)
    while not isonim_dom.isNodeNil(containerNode.firstChild):
      discard isonim_dom.removeChild(containerNode, containerNode.firstChild)

    let visibleCount = if rowsHoldTabs: tabs.len
                       else: normalizedVisibleTabCount(tabs.len, visibleTabCount)
    r.setAttribute(container, "class",
                   tabBarClass(tabs, visibleCount, subTabMode))
    r.setAttribute(container, "data-subtab-mode", $subTabMode)
    let panel = renderSessionTabsPanel[WebRenderer, isonim_dom.Element](
      r, tabs, activeIndex, visibleCount, callbacks, subTabMode, agentHarbor,
      inboxGroup, rowsHoldTabs)
    let panelNode = isonim_dom.Node(panel)
    while not isonim_dom.isNodeNil(panelNode.firstChild):
      discard isonim_dom.appendChild(containerNode, panelNode.firstChild)
