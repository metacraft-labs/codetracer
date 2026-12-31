## test_ctf_m13_tui_session_tab_presses.nim -- the terminal: presses on an
## opened Agent Harbor session's tab (Agent-Harbor-Front-End.md "Driving a
## session from its tab").
##
## Through the product's own entry point, `TuiRuntime.handleToken`, with the
## bytes a terminal sends for a left press and release (SGR mouse
## reporting), at the screen cell where the tab's body drew each control.
## What is pinned:
##
##   * a press reaches the control drawn under it in the tab's body (the
##     held card's and the composer's buttons and fields), and nothing else;
##   * keyboard parity: a press on `Submit` submits the held question's
##     answer exactly as Enter in its field does, a press on `Send` sends
##     the instruction exactly as Enter in the composer does, and a press on
##     a field gives it the focus as the keys do (`a` for the composer);
##   * the held card of an agent's approval request decided in Agent Harbor
##     offers `Open in Agent Harbor` when the terminal can open it, and a
##     press opens that session; when it cannot, the card shows the link
##     alone;
##   * a press on the tab where no control is drawn sends nothing.
##
## Mocks: the Agent Harbor side is the viewmodels' scripted source (its
## record is what reached it) behind the terminal host's own composer module
## (`host/agent_harbor_session_composers`), installed on the app as the host
## installs its hooks (`wireAgentHarbor`); the runtime, its router, its
## keymaps and its mouse routing are the real ones. `Open in Agent Harbor`'s
## action records the session it was given: which terminals can open Agent
## Harbor is `test_ctf_m13_tui_open_in_agent_harbor`.
##
## Falsifying mutation: drop the runtime's routing of presses on the tab
## (`routeAgentTabMouse`); every press case fails (nothing is sent, nothing
## opened, no field focused).

import std/[strutils, unittest]
import isonim/core/owner
import nim_agents_isonim_viewmodels

import ../app/[runtime, tui_app, agent_harbor_hooks]
import ../app/views/[agent_session_view, shell]
import ../app/theme/capabilities
import ../agent_harbor/ah_tui_canvas
import ../../viewmodel/keymap/[editing_keymap, keymap_router]
import ../../viewmodel/views/[agent_harbor_changes_inbox_words, agent_harbor_session_composer_words]
import ../../styles/agent_harbor_palette
import ../host/agent_harbor_session_composers
import headless_app/pane_clicks
import ../../test_support/session_composers_hooks

const
  Enter = "\r"
  Cols = 100
  Rows = 40

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc install(rt: TuiRuntime; composers: TuiSessionComposers) =
  ## The hooks the terminal's host installs (`wireAgentHarbor`), for the
  ## parts these presses and keys reach.
  rt.app.agentHarbor = AgentHarborHooks(
    menu: proc(): ContextMenuModel = ContextMenuModel(kind: cmkAgentHarborSessions),
    view: proc(id: string): AgentSessionView =
      AgentSessionView(shown: true, title: "a session"),
    activity: proc(id: string; width, height: int): StyledGrid =
      composers.drawTabBody(id, nil, width, height, ahPalette(dmDark)).grid,
    tabPress: proc(id: string; row, col: int): bool =
      composers.pressTabBody(id, row, col),
    fieldPath: proc(id: string): tuple[scope, input: string] =
      composers.focusedPath(id),
    fieldText: proc(id, text: string): bool = composers.typeInto(id, text),
    fieldOperation: proc(id, operation: string): bool =
      composers.runFieldOperation(id, operation))

proc newRuntime(source: AgentHarborDataSource; session: string;
                open: proc(sessionId: string) = nil):
    (TuiRuntime, TuiSessionComposers) =
  let rt = newTuiRuntime(newTuiApp(), caps(), Cols, Rows)
  discard rt.enableLayoutBinding()
  rt.selectBase(bkVim, ksFlag)
  rt.refreshMenuForKeymap()
  let composers = newTuiSessionComposers(source, openInAgentHarbor = open)
  rt.install(composers)
  var outcome = RuntimeOutcome()
  rt.openAgentSessionTab(session, "a session", "", outcome)
  (rt, composers)

proc keys(rt: TuiRuntime; tokens: varargs[string]) =
  for t in tokens: discard rt.handleToken(t, 0)

proc typed(rt: TuiRuntime; text: string) =
  for ch in text: discard rt.handleToken($ch, 0)

proc click(rt: TuiRuntime; row, col: int) =
  ## A left press and its release at screen cell (`row`, `col`), 0-based.
  discard rt.handleToken("\e[<0;" & $(col + 1) & ";" & $(row + 1) & "M", 0)
  discard rt.handleToken("\e[<0;" & $(col + 1) & ";" & $(row + 1) & "m", 0)

proc drawnAt(rt: TuiRuntime; composers: TuiSessionComposers; session, fact,
             value: string): tuple[found: bool, row, col: int] =
  ## Where on the screen the tab's body drew the element carrying `fact`
  ## (`value` when given): the body's area on the screen plus the element's
  ## place in the body, as the terminal last painted it.
  let area = rt.shellScreenOf().agentActivityArea
  let body = composers.drawnBodyOf(session)
  if area.width <= 0 or body.root.isNil: return
  for n in body.root.all(fact):
    if value.len == 0 or n.attr(fact) == value:
      return (true, area.row + n.row, area.col + n.col)

proc clickOn(rt: TuiRuntime; composers: TuiSessionComposers; session, fact: string;
             value = ""): bool =
  let at = rt.drawnAt(composers, session, fact, value)
  if at.found: rt.click(at.row, at.col)
  at.found

proc questionSession(f: tuple[source: ScriptedActionSource, item: InboxItemRef,
                              sessionId: string]): string =
  ## The session of the invented inbox's question: the held card's page has
  ## an answer field and `Submit`.
  let probe = newTuiSessionComposers(f.source)
  for item in probe.inbox.items:
    if item.kind == ikBlockedQuestion and item.server == "":
      return item.session.id

const Instruction = "run the tests"

suite "presses on a session's tab: keyboard parity":
  test "the held question: a press on its field, typing, and Submit, as Enter":
    var byKeys, byPress: string
    createRoot proc(disposeRoot: proc()) =
      let f = itemFixture("permission")
      let session = f.questionSession
      check session.len > 0
      let (rt, composers) = newRuntime(f.source, session)
      check composers.focusField(session, ffAnswer)
      rt.typed("yes")
      let before = f.source.record.len
      rt.keys(Enter)
      check f.source.record.len == before + 1
      if f.source.record.len > before: byKeys = f.source.record[^1]
      disposeRoot()
    createRoot proc(disposeRoot: proc()) =
      let f = itemFixture("permission")
      let session = f.questionSession
      let (rt, composers) = newRuntime(f.source, session)
      check composers.focusOf(session) == ffNone
      check rt.clickOn(composers, session, "answer-field")
      check composers.focusOf(session) == ffAnswer
      rt.typed("yes")
      check composers.heldPageOf(session).text.val == "yes"
      let before = f.source.record.len
      check rt.clickOn(composers, session, "button", SubmitLabel)
      check f.source.record.len == before + 1
      if f.source.record.len > before: byPress = f.source.record[^1]
      disposeRoot()
    check "yes" in byKeys
    check byPress == byKeys

  test "the composer: a press on its field, typing, and Send, as Enter":
    var byKeys, byPress: string
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      const Session = "5ca1ab1e-0b09-4b00-8000-00000000b009"
      let (rt, composers) = newRuntime(source, Session)
      rt.keys("a")
      check composers.focusOf(Session) == ffComposer
      rt.typed(Instruction)
      rt.keys(Enter)
      check source.record.len == 1
      if source.record.len > 0: byKeys = source.record[^1]
      disposeRoot()
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      const Session = "5ca1ab1e-0b09-4b00-8000-00000000b009"
      let (rt, composers) = newRuntime(source, Session)
      check rt.clickOn(composers, Session, "session-composer")   # its field, on its first row
      check composers.focusOf(Session) == ffComposer
      rt.typed(Instruction)
      check rt.clickOn(composers, Session, "button", SessionSendLabel)
      check source.record.len == 1
      if source.record.len > 0: byPress = source.record[^1]
      disposeRoot()
    check Instruction in byKeys
    check byPress == byKeys

  test "Stop, pressed, asks the server to stop the turn":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      const Session = "5ca1ab1e-0b09-4b00-8000-00000000b009"
      let (rt, composers) = newRuntime(source, Session)
      check rt.clickOn(composers, Session, "button", SessionStopLabel)
      check source.record == @["stop-session session=" & Session]
      disposeRoot()

  test "a press where no control is drawn sends nothing and focuses nothing":
    createRoot proc(disposeRoot: proc()) =
      let f = itemFixture("permission")
      let session = f.questionSession
      let (rt, composers) = newRuntime(f.source, session)
      let area = rt.shellScreenOf().agentActivityArea
      check area.width > 0
      let before = f.source.record.len
      rt.click(area.row, area.col + area.width - 1)   # the activity's top right
      check f.source.record.len == before
      check composers.focusOf(session) == ffNone
      disposeRoot()

proc approvalFixture(): tuple[source: ScriptedActionSource, session: string] =
  ## The invented inbox's permission gate, carrying an agent's approval
  ## request (decided only in Agent Harbor) in place of its own approvals.
  let f = itemFixture("permission")
  for d in f.source.details.mitems:
    if d.itemId == f.item.id:
      d.approvals = @[ApprovalRequest(requestId: "12", scope: asRequest,
        category: "publication.approve", summary: "Send the release note",
        status: "pending")]
  (f.source, f.sessionId)

suite "presses on a session's tab: an approval request's held card":
  test "Open in Agent Harbor, pressed, opens the session":
    var opened: seq[string]
    var session = ""
    createRoot proc(disposeRoot: proc()) =
      let f = approvalFixture()
      session = f.session
      let (rt, composers) = newRuntime(f.source, f.session,
        open = proc(sessionId: string) = opened.add sessionId)
      check not composers.heldPageOf(f.session).isNil
      check rt.clickOn(composers, f.session, "button", OpenInAgentHarborLabel)
      disposeRoot()
    check session.len > 0
    check opened == @[session]

  test "where the terminal cannot open it: the link alone":
    createRoot proc(disposeRoot: proc()) =
      let f = approvalFixture()
      let (rt, composers) = newRuntime(f.source, f.session)
      check not rt.drawnAt(composers, f.session, "button", OpenInAgentHarborLabel).found
      check rt.drawnAt(composers, f.session, "approval-handoff", "").found
      disposeRoot()
