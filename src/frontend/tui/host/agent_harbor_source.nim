## tui/host/agent_harbor_source.nim -- the terminal's Agent Harbor fleet.
##
## The host half shared by every native front-end is
## `headless_app/agent_harbor_host` (the server, its live source, the session
## strip, the session list, what a session's tab shows). This module is the
## terminal's: how its top bar's item is worded (`itemLabel`,
## `itemShortLabel`), the hooks it installs on the app (`wireAgentHarbor`),
## among them how an opened session's activity is drawn (the session's
## timeline, `timelineOf`, through the terminal's activity renderer
## `ah_tui_session_activity`), and the turn of its loop (`tickAgentHarbor`).
##
## A session's tab shows its activity or its changes
## (`agent_harbor_session_parts`, the state in `agent_harbor_host`):
## while it shows the changes, the keys resolve in the `changes` scope and
## run on the Changes panel, and the page keys and the wheel scroll it.
##
## An agent's approval request decided only in Agent Harbor offers `Open in
## Agent Harbor` in the inbox popover where this terminal can open Agent
## Harbor's link: in a local graphical session, with a handler for the
## scheme registered (`terminalOpenInAgentHarbor`, the native platform for a
## terminal). Elsewhere, over ssh without a display say, its link is shown
## alone. The same action is the session tab's held card's, whose buttons
## and fields take presses (`tabPress`) as well as keys.

import std/tables

import ../../headless_app/[agent_harbor_host, pane_clicks, welcome_tabs]
import ../app/[agent_harbor_hooks, runtime, tui_app]
import std/times
import ../app/views/[agent_session_view, styled_row, top_bar]
import ../agent_harbor/[ah_tui_canvas, ah_tui_session_activity, ah_tui_changes_inbox_parts,
                        ah_tui_changes_panel, ah_tui_inbox_popover]
from ../../viewmodel/keymap/scope_path import ChangesPanelScope, SessionActivityScope
import ../../viewmodel/viewmodels/agent_harbor_activity_words
import ../../viewmodel/views/agent_harbor_changes_inbox_words
import ../../styles/agent_harbor_palette
import ../app/theme/capabilities
import ../../viewmodel/viewmodels/agent_harbor_sessions_bar_words
import ./agent_harbor_session_composers
import isonim/core/signals
import nim_agents_isonim_viewmodels
from ../../viewmodel/platform/platform import openAgentHarborAction
import ../../viewmodel/host/desktop_native

export agent_harbor_host, LinkEnv, processEnv

proc terminalOpenInAgentHarbor*(env = processEnv()): proc(sessionId: string) =
  ## The action of the terminal's `Open in Agent Harbor`: the native
  ## platform's for a terminal (`nsTerminal`), nil where this terminal cannot
  ## open Agent Harbor's link, so the cards draw the link alone. Asks the
  ## operating system for the scheme's handler once, here.
  newDesktopNativePlatform(nsTerminal, env).openAgentHarborAction

proc itemWords(source: AgentHarborSource): tuple[full, short: string] =
  if source.isClosed: return ("", "")
  terminalItemWords(source.listedCount, source.unavailable)

proc inboxGroup*(source: AgentHarborSource; tier: ChromeTier;
                 chordsAvailable = true): TopBarInboxGroup =
  ## CTF-M7 4b: the top bar's inbox group (CTF-P1d step 8, D32), from every
  ## front-end's state of it (`agent_harbor_sessions_bar_words`): the bell
  ## (`⍾`, `!` on the basic and ASCII tiers), the count, Previous and Next
  ## and the auto-switch mark. Not shown while the inbox is not read yet or
  ## the source is closed.
  if source.isClosed or source.inbox.state.val != asReady: return
  let s = inboxGroupStateOf(source.inbox)
  TopBarInboxGroup(shown: s.bellShown,
    bell: (if tier in {tierBasic, tierAscii}: BellGlyphBasic else: BellGlyph),
    badge: s.badge, prevEnabled: s.prevEnabled, nextEnabled: s.nextEnabled,
    autoOn: s.autoSwitchOn,
    bellTitle: bellTitle(source.inbox, chordsAvailable),
    prevTitle: prevTitle(InboxPreviousChord, chordsAvailable),
    nextTitle: nextTitle(InboxNextChord, chordsAvailable))

proc itemLabel*(source: AgentHarborSource): string =
  ## What the top bar's Agent Harbor item says: `[N Agent Harbor sessions]`
  ## while sessions wait in the list, `[Agent Harbor unavailable]` when the
  ## server refused or could not be read, "" otherwise (nothing is drawn).
  ## The words are every front-end's (`headless_app/agent_harbor_words`).
  source.itemWords.full

proc itemShortLabel*(source: AgentHarborSource): string =
  ## The item's short form, for a top bar with no room for `itemLabel`:
  ## `[N AH]`, `[AH off]` when the server refused, "" otherwise.
  source.itemWords.short

proc wireAgentHarbor*(rt: TuiRuntime; source: AgentHarborSource;
                      openInAgentHarbor: proc(sessionId: string) = nil) =
  ## Installs the source's hooks on the app (the session list menu, opening
  ## and closing a session's tab, what a tab shows). With no source the
  ## hooks stay nil and the terminal draws nothing of Agent Harbor.
  ## `openInAgentHarbor` is the inbox cards' `Open in Agent Harbor`
  ## (`terminalOpenInAgentHarbor`); nil, the cards show the link alone.
  if source.isNil: return
  let rtRef = rt
  var drawnSizes = newTable[string, tuple[width, height: int]]()
    ## The size each session's activity was last drawn at, for the wheel.
  var lastPanel = newAhCanvas(0, 0, ahPalette(rt.caps.mode))
    ## The popover's last drawing, whose targets a press reaches.
  var changesStates = newTable[string, tuple[vm: ChangesVM, state: AhP3State]]()
    ## What each session's Changes panel keeps between draws, with the panel
    ## it is of: a session opened again has a new panel, which starts afresh.
  let changesState = proc(id: string): AhP3State =
    let vm = source.changesOf(id)
    if changesStates.getOrDefault(id).state.isNil or changesStates[id].vm != vm:
      changesStates[id] = (vm, AhP3State())
    changesStates[id].state
  let switcherOf = proc(id: string): proc(part: SessionPart) =
    result = proc(part: SessionPart) = discard source.showPart(id, part)
  let panelState = AhP3State()
    ## What the panel keeps between draws (a dropped menu, its scroll).
  let openTab = proc(id: string): string =
    if source.isClosed: return "the Agent Harbor source is closed"
    discard source.strip.openSession(id)
    for tab in source.strip.tabs:
      if tab.id == id:
        var outcome = RuntimeOutcome()
        rtRef.openAgentSessionTab(id, tab.title, tab.tooltip, outcome)
        return ""
    "the Agent Harbor session " & id & " is not listed"
  # CTF-M13: each opened session's composer, at the foot of its tab.
  let composers = newTuiSessionComposers(source.live, openInAgentHarbor)
  rt.app.agentHarbor = AgentHarborHooks(
    menu: proc(): ContextMenuModel = source.sessionsMenu(),
    open: openTab,
    close: proc(id: string): bool =
      changesStates.del(id)
      not source.isClosed and source.strip.close(id),
    view: proc(id: string): AgentSessionView = source.viewOf(id),
    activity: proc(id: string; width, height: int): StyledGrid =
      # The session's timeline, drawn by the terminal's activity renderer in
      # the app's colour mode; an empty grid until its first tick made it.
      let timeline = source.timelineOf(id)
      if timeline.isNil or width <= 0 or height <= 0:
        return newStyledGrid(0, 0)
      let session = source.changesSession(id)
      # Kept as the drawing a press on the tab reaches (`tabPress`).
      let drawn = composers.drawTabBody(id, timeline, width, height,
                                        ahPalette(rtRef.caps.mode),
                                        TabParts(shown: source.partOf(id), show: switcherOf(id),
                                                 changes: source.changesOf(id),
                                                 context: AgentHarborChangesContext(
                                                   sessionLabel: session.title, ended: session.ended),
                                                 state: changesState(id)))
      # The wheel scrolls the activity in the rows it was given, above the
      # held card and the composer.
      drawnSizes[id] = (width, drawn.activityRows)
      drawn.grid,
    tabPress: proc(id: string; row, col: int): bool =
      result = not source.isClosed and composers.pressTabBody(id, row, col)
      let why = source.takeChangesRequest(id)
      if why.len > 0: rtRef.note(why),
    activityScope: proc(id: string): string =
      if source.partOf(id) == spChanges: ChangesPanelScope else: SessionActivityScope,
    fieldPath: proc(id: string): tuple[scope, input: string] =
      composers.focusedPath(id),
    fieldText: proc(id, text: string): bool = composers.typeInto(id, text),
    fieldOperation: proc(id, operation: string): bool =
      composers.runFieldOperation(id, operation),
    activityOperation: proc(id, operation: string): bool =
      if operation == ShowChangesOperation: return source.showPart(id, spChanges)
      if operation == ShowActivityOperation: return source.showPart(id, spActivity)
      if source.partOf(id) == spChanges:
        if operation notin ChangesOperations: return false
        let state = changesState(id)
        case operation
        of ChangesPageDownOperation:
          discard state.scrollBy(ChangesScrollKey, state.pageOf(ChangesScrollKey))
        of ChangesPageUpOperation:
          discard state.scrollBy(ChangesScrollKey, -state.pageOf(ChangesScrollKey))
        else: discard source.changesOf(id).runChangesOperation(operation)
        return true
      let timeline = source.timelineOf(id)
      not timeline.isNil and timeline.runActivityOperation(operation),
    activityScroll: proc(id: string; delta: int) =
      if source.partOf(id) == spChanges:
        discard changesState(id).scrollBy(ChangesScrollKey, delta)
        return
      # At the size the activity was last drawn, as the reader sees it.
      let timeline = source.timelineOf(id)
      let size = drawnSizes.getOrDefault(id)
      if timeline.isNil or size.width <= 0 or size.height <= 0: return
      timeline.scrollActivity(size.width, size.height, delta),
    step: proc(next: bool): string =
      # The press switches at once; the session it lands on opens now, not
      # when the server answers.
      let why = source.stepInbox(next)
      if why.len > 0: return why
      let id = source.takeInboxRequest()
      if id.len == 0: "" else: openTab(id),
    canStep: proc(next: bool): bool = source.canStepInbox(next),
    inboxPanel: proc(width, height: int): StyledGrid =
      # The popover (CTF-P1d step 8 D34): its header (the position and the
      # auto-switch toggle), then CTF-P3's Inbox panel with no band of its
      # own, since the bar's group is the one Previous / Next.
      var c = newAhCanvas(width, height, ahPalette(rtRef.caps.mode))
      if not source.isClosed:
        c.drawInboxPopover(source.inbox, 0, 0, width, height,
                           AgentHarborInboxContext(nowMs: int64(epochTime() * 1000),
                                                   onOpenInAgentHarbor: openInAgentHarbor),
                           panelState)
      lastPanel = c
      c.grid,
    inboxPress: proc(row, col: int): InboxPress =
      let at = lastPanel.targetAt(row, col)
      if source.isClosed or at < 0 or lastPanel.targets[at].click.isNil:
        return ipMissed
      lastPanel.targets[at].click()
      # A row asks for its item's session: it opens now, and the popover
      # closes; any other control (a toggle, a menu) leaves it open.
      let id = source.takeInboxRequest()
      if id.len == 0: return ipTaken
      discard openTab(id)
      ipOpened)

proc tickAgentHarbor*(rt: TuiRuntime; source: AgentHarborSource): bool =
  ## One turn of the terminal's loop: delivers what the live source read,
  ## publishes the top bar's item, and keeps the Agent Harbor tabs in step
  ## with the strip. True when the screen changed.
  if source.isNil: return false
  result = source.tick()
  let unread = source.takeChangesFailure()
  if unread.len > 0:
    rt.note(unread)
    result = true
  # A step another front-end took on the same cursor, followed here, opens
  # its session's tab as a step taken here does.
  let followed = source.takeInboxRequest()
  if followed.len > 0 and not rt.app.agentHarbor.open.isNil:
    discard rt.app.agentHarbor.open(followed)
    result = true
  let group = source.inboxGroup(rt.caps.tier,
    chordsAvailable = inboxChordsAvailable(rt.keyDelivery))
  if group != rt.app.agentHarborInbox:
    rt.app.agentHarborInbox = group
    result = true
  let item = source.itemLabel
  let short = source.itemShortLabel
  if item != rt.app.agentHarborItem or short != rt.app.agentHarborItemShort:
    rt.app.agentHarborItem = item
    rt.app.agentHarborItemShort = short
    result = true
  var outcome = RuntimeOutcome()
  rt.syncAgentSessionTabs(source.tabInfos, outcome)
  if outcome.repaint: result = true
