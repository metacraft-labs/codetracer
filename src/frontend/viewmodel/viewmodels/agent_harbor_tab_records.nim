## viewmodels/agent_harbor_tab_records.nim — the desktop app's caption bar
## as one strip: the recordings' tabs and the opened Agent Harbor sessions'
## tabs (manager decision D88), from the Electron renderer's replay sessions
## and the session strip its main process feeds (D92).
##
## The renderer (`ui/agent_harbor_sessions.nim`) owns the DOM, the IPC and
## when to redraw; what the bar holds, which tab a press names, which tab is
## active and what the item says are here, pure, so they are tested without
## a window (`viewmodel/tests/unit/test_ctf_m3_agent_harbor_tab_records.nim`).
## The records are `session_tab_records`', drawn by
## `viewmodel/views/isonim_session_tabs_view`; the words are
## `agent_harbor_strip_views`'. The inbox group after the item (CTF-M7 4b)
## is built here from the window's `InboxVM`, with every front-end's state
## and words (`agent_harbor_sessions_bar_words`). Native and JavaScript.

# The three leaf modules it reads, not the umbrella `nim_agents_isonim_viewmodels`:
# that one brings `activity_vm`, whose `nim_agents` links `std/osproc`, and
# this module starts no process (ci/test/hostfree-build.sh).
import nim_agents_isonim_viewmodels/agent_harbor/[session_tabs_vm, session_items, inbox_vm]
import ./[session_tab_records, agent_harbor_sessions_bar_words]
import ../../headless_app/agent_harbor_strip_views

type
  StripTargetKind* = enum
    stNone          ## no tab at that place
    stReplay        ## a recording's tab
    stAgentSession  ## an opened Agent Harbor session's tab

  StripTarget* = object
    case kind*: StripTargetKind
    of stNone: discard
    of stReplay: replay*: int        ## its index among the recordings' tabs
    of stAgentSession: sessionId*: string

proc `==`*(a, b: StripTarget): bool =
  if a.kind != b.kind: return false
  case a.kind
  of stNone: true
  of stReplay: a.replay == b.replay
  of stAgentSession: a.sessionId == b.sessionId

proc agentTabs(strip: SessionTabStripVM): seq[SessionItem] =
  if not strip.isNil: strip.tabs else: @[]

proc stripRecords*(replays: seq[SessionTabRecord];
                   strip: SessionTabStripVM): seq[SessionTabRecord] =
  ## The bar's tabs: the recordings' (`replays`, as the renderer derives
  ## them), then each opened Agent Harbor session's, in the order opened,
  ## marked as a session's tab with its state as the tooltip.
  result = replays
  for tab in strip.agentTabs:
    result.add SessionTabRecord(label: tab.title, agentSession: true,
                                tooltip: tab.statusLabel)

proc targetOf*(index, replayCount: int; strip: SessionTabStripVM): StripTarget =
  ## What the bar's tab at `index` is.
  if index < 0: return StripTarget(kind: stNone)
  if index < replayCount: return StripTarget(kind: stReplay, replay: index)
  let tabs = strip.agentTabs
  let k = index - replayCount
  if k < tabs.len: StripTarget(kind: stAgentSession, sessionId: tabs[k].id)
  else: StripTarget(kind: stNone)

proc activeStripIndex*(activeReplay, replayCount: int; strip: SessionTabStripVM;
                       shownSession: string): int =
  ## The active tab's place in the bar: the shown session's tab while one
  ## is shown, else the active recording's.
  if shownSession.len > 0:
    for k, tab in strip.agentTabs:
      if tab.id == shownSession: return replayCount + k
  activeReplay

proc itemRecord*(strip: SessionTabStripVM; roomy: bool): AgentHarborItemRecord =
  ## The bar's Agent Harbor item: the full words when the bar has room
  ## (`roomy`), else the short ones; none without a strip or with no session
  ## waiting.
  let words = itemWordsOf(strip)
  if words.full.len == 0: return
  AgentHarborItemRecord(text: (if roomy: words.full else: words.short),
    tooltip: (if strip.unavailable: agentHarborErrorWords(strip.error.val)
              else: "Agent Harbor sessions without a tab: open one"))

proc inboxGroupRecord*(inbox: InboxVM): InboxGroupRecord =
  ## The bar's inbox group (CTF-P1d step 8, D32), tracked: not shown without
  ## an inbox or while it is not read yet, as in the GPUI window. A window
  ## receives keys, so the chords are always named.
  if inbox.isNil or inbox.state.val != asReady: return
  let s = inboxGroupStateOf(inbox)
  InboxGroupRecord(shown: s.bellShown, muted: s.muted, badge: s.badge,
    badgeRole: s.badgeRole, prevEnabled: s.prevEnabled,
    nextEnabled: s.nextEnabled, autoOn: s.autoSwitchOn,
    bellTitle: bellTitle(inbox, chordsAvailable = true),
    prevTitle: prevTitle(InboxPreviousChord, available = true),
    nextTitle: nextTitle(InboxNextChord, available = true))
