## stories/agent_harbor_sessions_bar_stories.nim — the data of the sessions
## bar's frame stories, shared by the hosts that draw them (the web,
## `storybook_components.mountAgentHarborSessionsBar`; GPUI and the terminal
## draw the same frames).
##
## A frame story is a whole window with nothing in its body: the top bar
## (the debugger's controls, the omnibox and the window buttons) and the
## status line, with the Agent Harbor sessions bar where the story's
## setting (`SessionsBarSetting`) puts it:
##
## - `bottom`, the default: the bar's tabs in the status line, after the
##   status line's own words; extra rows, when the tabs wrap, below it;
## - `top`: the tabs in the top bar, between the omnibox and the window
##   buttons; extra rows above the controls;
## - `panel`: no tabs in either bar; the sessions are a docked list on the
##   window's left.
##
## Each fixture names one setting, one set of sessions and the inbox state
## the bar's inbox group shows. Plain data and the viewmodels' constructor:
## no renderer.
##
## The inbox group (the bell with the inbox's count, Previous, Next and the
## auto-switch mark) is drawn on the bar's line, after the tabs and the `+N`
## chip, right-aligned; when the tabs wrap it stays on the line and the rows
## hold only tabs; under `panel` it is in the docked list's head. Its width
## is taken off the line's room before any tab is fitted.

import nim_agents_isonim_viewmodels/agent_harbor/[data_source, fixture_source,
                                                   synthetic_fleet, session_tabs_vm,
                                                   inbox_vm, synthetic_inbox]
import ../../common/view_vocabulary/sessions_bar_setting
import ../../common/key_names
import ./agent_harbor_stories

export session_tabs_vm, inbox_vm, sessions_bar_setting, key_names

const
  SessionsBarSurface* = "agent-harbor-sessions-bar"
  sessionsBarStoryFixtures* = ["bottom", "top", "panel",
    "bottom-rows", "top-rows", "bottom-popup", "top-popup",
    "empty-inbox", "inbox-after-next", "inbox-popover-bottom",
    "inbox-popover-top", "inbox-keys-unavailable"]
    ## Every fixture an `agent-harbor-sessions-bar` story may name. The
    ## empty inbox's is `empty-inbox`, not `inbox-empty`: a fixture whose
    ## name ends in `-empty` is a story of the empty state
    ## (`codetracer_stories.validateStorySections`), and this frame shows
    ## its sessions; only its inbox is empty.
  SessionsBarFewSessions* = 2
    ## The sessions of a frame at the bottom whose tabs all fit on the
    ## bar's line.
  SessionsBarFewSessionsTop* = 1
    ## The same at the top: beside the omnibox of a laptop's window
    ## (1440px) the bar has about 300px, room for one tab at its narrowest
    ## (160px) and not two.
  SessionsBarFewInitiatives* = 2
  SessionsBarManyFixture* = "multi-line-40"
    ## The sessions story whose invented set (forty sessions over five
    ## initiatives) is more than the bar's rows hold at a laptop's and a
    ## wide window's sizes, so the rows reach their cap and the rest go
    ## behind the `+N` chip.

type
  SessionsBarStory* = object
    ## What one frame story shows.
    fixture*: string
    setting*: SessionsBarSetting
      ## Where the bar is, and what it does when its tabs do not fit.
    many*: bool
      ## Over the forty invented sessions (`SessionsBarManyFixture`), with a
      ## late tab active, so the active tab is one the bar must keep drawn;
      ## otherwise over `SessionsBarFewSessions` (`SessionsBarFewSessionsTop`
      ## at the top), the first active.
    inbox*: string
      ## The inbox the bar's group reads: `populated` or `empty`
      ## (nim-agents-isonim-viewmodels `synthetic_inbox.inboxFixture`).
    nexts*: int
      ## How many times Next is pressed before the story is shown.
    popoverOpen*: bool
      ## The bell's popover is open.
    autoSwitch*: bool
      ## The inbox's auto-switch is on.
    keyProtocol*: KeyProtocol
      ## How keys reach a terminal drawing the frame: whether the inbox's
      ## window-wide keys can be typed there. The web and GPUI always get
      ## them.
    terminalOnly*: bool
      ## Only a terminal draws this story: what it shows (keys that cannot
      ## be typed) does not happen in a window.

  SessionsBarStoryVMs* = object
    ## The viewmodels a frame story draws. The caller disposes them.
    sessions*: SessionTabStripVM
      ## The bar's tabs (single line or rows, by the fit), or the docked
      ## list under `panel`.
    inbox*: InboxVM
      ## The inbox the bar's group reads (`story.inbox`), with Next pressed
      ## `story.nexts` times and auto-switch as the story has it. One per
      ## frame, as one per window.

proc sessionsBarStoryOf*(fixture: string): SessionsBarStory =
  ## The story `fixture` names. An unknown fixture raises rather than
  ## showing some other frame under the story's name.
  if fixture notin sessionsBarStoryFixtures:
    raise newException(ValueError, "no sessions bar story fixture named " & fixture)
  result = SessionsBarStory(fixture: fixture, setting: DefaultSessionsBarSetting,
                            inbox: "populated", keyProtocol: kpKitty)
  case fixture
  of "top": result.setting.placement = sbpTop
  of "panel": result.setting.placement = sbpPanel
  of "bottom-rows": result.many = true
  of "top-rows":
    result.setting.placement = sbpTop
    result.many = true
  of "bottom-popup":
    result.setting.overflow = sboPopup
    result.many = true
  of "top-popup":
    result.setting = SessionsBarSetting(placement: sbpTop, overflow: sboPopup)
    result.many = true
  of "empty-inbox": result.inbox = "empty"
  of "inbox-after-next":
    # Two Nexts: the reader is on the second item (`2 of N`), one visited
    # item behind it. Previous is enabled whenever items wait (with nothing
    # visited it wraps to the last), so what this story shows is where the
    # reader is in the walk, in the bell's tooltip.
    result.nexts = 2
  of "inbox-popover-bottom": result.popoverOpen = true
  of "inbox-popover-top":
    result.setting.placement = sbpTop
    result.popoverOpen = true
    result.autoSwitch = true
  of "inbox-keys-unavailable":
    result.keyProtocol = kpLegacy
    result.terminalOnly = true
  else: discard

proc sessionsBarStorySource*(story: SessionsBarStory): AgentHarborDataSource =
  ## The sessions the story's bar shows: the forty invented sessions of
  ## `SessionsBarManyFixture`, or a few invented ones. A docked list shows
  ## the default invented working set, so it has initiatives to group by.
  if story.many: return sessionsStorySource(SessionsBarManyFixture)
  if story.setting.placement == sbpPanel: return sessionsStorySource("docked")
  let few = if story.setting.placement == sbpTop: SessionsBarFewSessionsTop
            else: SessionsBarFewSessions
  let fixtures = newFixtureDataSource()
  let (snapshot, plans) = syntheticWorkingSet(few, SessionsBarFewInitiatives,
                                              fixtures.capturedAtMs)
  newSnapshotDataSource(snapshot, "invented working set: " & $few &
                          " sessions over " & $SessionsBarFewInitiatives & " initiatives",
                        plans)

proc sessionsBarInboxOf*(inbox = "populated"; nexts = 0;
                         autoSwitch = false): InboxVM =
  ## A window's inbox, for its sessions bar's group: the synthetic inbox
  ## `inbox` (`populated` or `empty`, `synthetic_inbox.inboxFixture`), read,
  ## with Next pressed `nexts` times and auto-switch on when `autoSwitch`.
  ## Call inside a reactive root.
  result = newInboxVM(inboxFixture(inbox), cursorName = "default",
                      showPages = false)
  result.load()
  for _ in 0 ..< nexts: discard result.next()
  if autoSwitch: result.setAutoSwitch(true)

proc createSessionsBarStoryVMs*(fixture: string): SessionsBarStoryVMs =
  ## The viewmodels of the frame `fixture` names. Call inside a reactive
  ## root.
  let story = sessionsBarStoryOf(fixture)
  let docked = story.setting.placement == sbpPanel
  var policy = tabStripSessionPolicy()
  # A list is read top to bottom: within each initiative the sessions that
  # need a person come first, as the docked list's own stories order them.
  if docked: policy.order = soAttention
  let vm = newSessionTabStripVM(sessionsBarStorySource(story),
                                if docked: tsmDocked else: tsmSingleLine, policy)
  vm.load()
  if docked:
    let groups = vm.groups
    if groups.len > 0 and groups[0].tabs.len > 0: discard vm.activate(groups[0].tabs[0].id)
  else:
    let tabs = vm.tabs
    # Over many sessions the active tab is a late one, which falls past
    # what fits: the bar must still draw it.
    if tabs.len > 0:
      discard vm.activate(if story.many: tabs[^2].id else: tabs[0].id)
  SessionsBarStoryVMs(sessions: vm,
                      inbox: sessionsBarInboxOf(story.inbox, story.nexts, story.autoSwitch))
