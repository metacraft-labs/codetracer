## IsoNim view for the global multi-session tab bar.
##
## The tab bar lives outside GoldenLayout and outside ``#ROOT`` so session
## switches cannot destroy it.  This view owns the tab DOM structure; callers
## provide plain records derived from ``Data.sessions`` and trigger a refresh
## when that session list, active index, or visible trace label changes.

import isonim/dsl/ui
import isonim/core/[signals, computation]
import isonim/dsl/components
import isonim/testing/mock_dom
from ./agent_harbor_sessions_bar_words import AutoSwitchIndicatorText,
  AutoSwitchIndicatorTitle

# The generic procs expand the DSL at their caller.
export signals, computation, components

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

type
  SessionTabRecord* = object
    label*: string
    agentSession*: bool
      ## An opened Agent Harbor session's tab (CTF-M3, manager decision D88):
      ## a tab of the one strip with no recording behind it. It is drawn even
      ## when it is the strip's only tab, and is always closable (closing it
      ## sends the session back to the session list).
    tooltip*: string
      ## The tab's tooltip ("" for none): an Agent Harbor tab's is the
      ## session's state.

  AgentHarborItemRecord* = object
    ## The bar's Agent Harbor item: how many sessions wait in the session
    ## list, which it opens. "" draws no item. The caller picks the full or
    ## short words for the room the bar has ("2 Agent Harbor sessions",
    ## "2 AH"; `spec/GUI/Agent-Harbor-Front-End.md`, "The item's words").
    text*: string
    tooltip*: string

  InboxGroupRecord* = object
    ## The bar's inbox group (CTF-M7 4b; CTF-P1d step 8, D32): the bell with
    ## the inbox's count, Previous and Next, and the auto-switch mark,
    ## right-aligned after the Agent Harbor item. Not drawn unless `shown`.
    ## Every front-end reads the same state and words
    ## (`agent_harbor_sessions_bar_words`); `headless_app/agent_harbor_tab_records`
    ## builds this from the window's `InboxVM`.
    shown*: bool
    muted*: bool          ## nothing waits: the bell in the quiet ink, no count
    badge*: string        ## the count beside the bell; "" for none
    badgeRole*: string    ## the count's ink: `warning`, `info` or `quiet`
    prevEnabled*, nextEnabled*: bool
    autoOn*: bool         ## auto-switch is on: the mark beside the bell
    bellTitle*, prevTitle*, nextTitle*: string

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

const
  SessionTabBarId* = "session-tab-bar"
  SessionTabBarClass* = "session-tab-bar"
  SessionTabBarSingleClass* = "session-tab-bar single-session"
  SessionTabBarOverflowClass* = "session-tab-bar has-overflow"
  SessionTabMinWidthPx* = 96
  SessionTabButtonWidthPx* = 28
  SessionTabHorizontalPaddingPx* = 8
  SessionTabGapPx* = 2
  SessionTabClass* = "session-tab"
  SessionTabActiveClass* = "session-tab active"
  SessionTabLabelClass* = "session-tab-label"
  SessionTabCloseClass* = "session-tab-close"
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

proc tabBarClass*(tabCount: int; visibleTabCount: int = -1): string =
  if tabCount <= 1:
    SessionTabBarSingleClass
  elif hasTabOverflow(tabCount, visibleTabCount):
    SessionTabBarOverflowClass
  else:
    SessionTabBarClass

proc anyAgentSession(tabs: seq[SessionTabRecord]): bool =
  for tab in tabs:
    if tab.agentSession: return true

proc tabBarClass*(tabs: seq[SessionTabRecord]; visibleTabCount: int = -1): string =
  ## As above, except that a strip holding an Agent Harbor session's tab is
  ## drawn even when that tab is its only one (D88).
  if tabs.len == 1 and tabs.anyAgentSession: SessionTabBarClass
  else: tabBarClass(tabs.len, visibleTabCount)

proc tabClass*(active: bool): string =
  if active: SessionTabActiveClass else: SessionTabClass

proc tabClass*(tab: SessionTabRecord; active: bool): string =
  tabClass(active) & (if tab.agentSession: " " & SessionTabAgentSessionClass
                      else: "")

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

proc tabSelectHandler(
    callbacks: SessionTabsCallbacks;
    index: int): proc() =
  let capturedIndex = index
  result = proc() = callbacks.invokeSelect(capturedIndex)

proc tabCloseHandler(
    callbacks: SessionTabsCallbacks;
    index: int): proc() =
  let capturedIndex = index
  result = proc() = callbacks.invokeClose(capturedIndex)

when defined(js):
  proc stopPropagation(ev: isonim_dom.Event) {.importcpp: "#.stopPropagation()".}

proc renderSessionTab[R, N](
    r: R;
    tab: SessionTabRecord;
    index: int;
    active: bool;
    multiSession: bool;
    callbacks: SessionTabsCallbacks): N =
  var closeBtn: N
  result = ui(r):
    tdiv(class = tabClass(tab, active),
         id = SessionTabIdPrefix & $index,
         title = tab.tooltip,
         onclick = tabSelectHandler(callbacks, index)):
      span(class = SessionTabLabelClass):
        text tab.label
      if multiSession:
        span(ref = closeBtn, class = SessionTabCloseClass, title = "Close tab",
             onclick = tabCloseHandler(callbacks, index)):
          discard
  when defined(js):
    when N is isonim_dom.Element:
      if multiSession:
        # Stopped here: the tab's own click would select the tab being closed.
        isonim_dom.addEventListener(isonim_dom.Node(closeBtn), cstring"click",
          proc(ev: isonim_dom.Event) = ev.stopPropagation())

proc renderAddButton[R, N](
    r: R;
    callbacks: SessionTabsCallbacks): N =
  ui(r):
    button(class = "ct-button-image-sm-secondary ct-button-no-border session-tab-add",
           title = SessionTabAddTitle,
           onclick = proc() = callbacks.invokeAdd()):
      discard

proc renderAgentHarborItem[R, N](
    r: R;
    item: AgentHarborItemRecord;
    callbacks: SessionTabsCallbacks): N =
  ui(r):
    tdiv(class = SessionTabAgentHarborClass, title = item.tooltip,
         onclick = proc() = callbacks.invokeAgentHarbor()):
      text item.text

proc pressHandler(enabled: bool; callback: proc()): proc() =
  ## A press that runs `callback` when `enabled` (and it is set).
  result = proc() =
    if enabled and not callback.isNil: callback()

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
  mixin setAttribute
  var bell, prev, next: N
  result = ui(r):
    tdiv(class = SessionTabInboxGroupClass, role = "group"):
      button(ref = bell,
             class = SessionTabInboxBellClass & (if group.muted: " muted" else: ""),
             title = group.bellTitle, `aria-label` = group.bellTitle,
             onclick = pressHandler(true, callbacks.onInboxBell)):
        discard
      button(ref = prev, class = SessionTabInboxPrevClass, title = group.prevTitle,
             `aria-label` = group.prevTitle,
             onclick = pressHandler(group.prevEnabled, callbacks.onInboxPrevious)):
        text InboxPreviousGlyph
      button(ref = next, class = SessionTabInboxNextClass, title = group.nextTitle,
             `aria-label` = group.nextTitle,
             onclick = pressHandler(group.nextEnabled, callbacks.onInboxNext)):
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
  result = ui(r):
    tdiv(class = SessionTabOverflowMenuClass):
      discard
  for i, tab in tabs:
    let itemClass = SessionTabOverflowItemClass &
      (if i == activeIndex: " active" else: "")
    let item = ui(r):
      tdiv(class = itemClass,
           onclick = tabSelectHandler(callbacks, i)):
        text tab.label
    r.appendChild(result, item)

proc renderOverflowButton[R, N](
    r: R;
    callbacks: SessionTabsCallbacks): N =
  ui(r):
    tdiv(class = SessionTabOverflowClass, title = "Show all tabs",
         onclick = proc() = callbacks.invokeToggleOverflow()):
      text "⌄"

proc renderSessionTabsPanel*[R, N](
    r: R;
    tabs: seq[SessionTabRecord];
    activeIndex: int;
    visibleTabCount: int = -1;
    callbacks: SessionTabsCallbacks = SessionTabsCallbacks();
    agentHarbor: AgentHarborItemRecord = AgentHarborItemRecord();
    inboxGroup: InboxGroupRecord = InboxGroupRecord()): N =
  ## The session tab bar, for every renderer. `tabs` is a value the caller
  ## re-derives and redraws (`renderSessionTabsInto`). Each handler is built
  ## by a factory (`tabSelectHandler`), so every row's closure owns its index.
  ## `agentHarbor` is the Agent Harbor item after the "+" (none when its
  ## text is empty); `inboxGroup` the inbox group after it (none unless
  ## shown).
  let multiSession = tabs.len > 1
  let visibleCount = normalizedVisibleTabCount(tabs.len, visibleTabCount)
  let visibleIndexes = visibleTabIndexes(tabs.len, activeIndex, visibleCount)
  result = ui(r):
    tdiv(id = SessionTabBarId, class = tabBarClass(tabs, visibleCount))
  for i in visibleIndexes:
    r.appendChild(result,
      renderSessionTab[R, N](r, tabs[i], i, i == activeIndex,
                             multiSession or tabs[i].agentSession, callbacks))
  r.appendChild(result, renderOverflowButton[R, N](r, callbacks))
  r.appendChild(result, renderAddButton[R, N](r, callbacks))
  if agentHarbor.text.len > 0:
    r.appendChild(result, renderAgentHarborItem[R, N](r, agentHarbor, callbacks))
  if inboxGroup.shown:
    r.appendChild(result, renderInboxGroup[R, N](r, inboxGroup, callbacks))
  r.appendChild(result, renderOverflowMenu[R, N](r, tabs, activeIndex, callbacks))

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
      agentHarbor: AgentHarborItemRecord = AgentHarborItemRecord();
      inboxGroup: InboxGroupRecord = InboxGroupRecord()) =
    let containerNode = isonim_dom.Node(container)
    while not isonim_dom.isNodeNil(containerNode.firstChild):
      discard isonim_dom.removeChild(containerNode, containerNode.firstChild)

    let visibleCount = normalizedVisibleTabCount(tabs.len, visibleTabCount)
    r.setAttribute(container, "class", tabBarClass(tabs, visibleCount))
    let panel = renderSessionTabsPanel[WebRenderer, isonim_dom.Element](
      r, tabs, activeIndex, visibleCount, callbacks, agentHarbor, inboxGroup)
    let panelNode = isonim_dom.Node(panel)
    while not isonim_dom.isNodeNil(panelNode.firstChild):
      discard isonim_dom.appendChild(containerNode, panelNode.firstChild)
