## test_ctf_m13_tui_composer_keys.nim -- CTF-M13 (b), the terminal: typing in
## an opened Agent Harbor session's tab (Agent-Harbor-Front-End.md "Driving a
## session from its tab").
##
## Through the product's own entry point, `TuiRuntime.handleToken`, with the
## bytes a terminal sends, so every key goes through the window's one key
## pipeline (the router, the focus path, the input table), as the command
## line's do. What is pinned:
##
##   * `a` in the session's activity gives the composer's field the focus;
##   * typed characters go into the field, Backspace and the word delete edit
##     it, a paste asks the terminal for its clipboard (OSC 52) and takes
##     the first line of its answer, or of the internal clipboard when the
##     terminal does not answer;
##   * Enter sends the instruction (the source's record) and the field starts
##     afresh; the cancel key gives the focus back to the activity, sends
##     nothing and keeps the text;
##   * the held card's answer field: typing and Enter submit the answer.
##
## Mocks: the Agent Harbor side is the viewmodels' scripted source (its
## record is what reached it) behind the terminal host's own composer module
## (`host/agent_harbor_session_composers`), installed on the app as the host
## installs its hooks; the runtime, its router and its keymaps are the real
## ones. A live server's session tab is `test_ctf_m3_agent_harbor_activity_tui`.

import std/[base64, strutils, unittest]
import isonim/core/owner
import nim_agents_isonim_viewmodels

import ../app/[runtime, tui_app, agent_harbor_hooks, clipboard_read]
import ../app/views/agent_session_view
import ../app/theme/capabilities
import ../../viewmodel/keymap/[editing_keymap, keymap_router]
import ../host/agent_harbor_session_composers
import headless_app/pane_clicks

const
  Enter = "\r"
  Esc = "\x1b"
  Backspace = "\x7f"
  CtrlW = "\x17"   # input.delete-word-backward under the navigation bases
  CtrlV = "\x16"   # input.paste under CUA

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc install(rt: TuiRuntime; composers: TuiSessionComposers) =
  ## The hooks the terminal's host installs (`wireAgentHarbor`), for the
  ## parts these keys reach.
  rt.app.agentHarbor = AgentHarborHooks(
    menu: proc(): ContextMenuModel = ContextMenuModel(kind: cmkAgentHarborSessions),
    view: proc(id: string): AgentSessionView =
      AgentSessionView(shown: true, title: "a session"),
    fieldPath: proc(id: string): tuple[scope, input: string] =
      composers.focusedPath(id),
    fieldText: proc(id, text: string): bool = composers.typeInto(id, text),
    fieldOperation: proc(id, operation: string): bool =
      composers.runFieldOperation(id, operation))

proc newRuntime(base: BaseKeymap; source: AgentHarborDataSource; session: string):
    (TuiRuntime, TuiSessionComposers) =
  let rt = newTuiRuntime(newTuiApp(), caps(), 100, 30)
  discard rt.enableLayoutBinding()
  rt.selectBase(base, ksFlag)
  rt.refreshMenuForKeymap()
  let composers = newTuiSessionComposers(source)
  rt.install(composers)
  var outcome = RuntimeOutcome()
  rt.openAgentSessionTab(session, "a session", "", outcome)
  (rt, composers)

proc keys(rt: TuiRuntime; tokens: varargs[string]) =
  for t in tokens: discard rt.handleToken(t, 0)

proc typed(rt: TuiRuntime; text: string) =
  for ch in text: discard rt.handleToken($ch, 0)

const Session = "5ca1ab1e-0b09-4b00-8000-00000000b009"

suite "the composer's field, through the terminal's keys":
  test "a focuses it, typed text goes in, Enter sends and the field starts afresh":
    createRoot proc(disposeRoot: proc()) =
      for base in [bkVim, bkCua]:
        checkpoint $base
        let source = newScriptedActionSource()
        let (rt, composers) = newRuntime(base, source, Session)
        check composers.focusOf(Session) == ffNone
        rt.keys("a")
        check composers.focusOf(Session) == ffComposer
        rt.typed("hi")
        let vm = composers.composerOf(Session)
        check vm.text.val == "hi"
        rt.keys(Enter)
        check source.record == @["send-instruction session=" & Session & " text=\"hi\""]
        check vm.text.val == ""
        check composers.focusOf(Session) == ffComposer   # stays to type the next
      disposeRoot()

  test "the cancel key leaves without sending and keeps the text":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let (rt, composers) = newRuntime(bkVim, source, Session)
      rt.keys("a")
      rt.typed("draft")
      rt.keys(Esc)
      check composers.focusOf(Session) == ffNone
      check source.record.len == 0
      check composers.composerOf(Session).text.val == "draft"
      # Back in the activity, `a` focuses the field again: not typed.
      rt.keys("a")
      check composers.composerOf(Session).text.val == "draft"
      disposeRoot()

  test "Backspace and the word delete edit the field":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let (rt, composers) = newRuntime(bkVim, source, Session)
      rt.keys("a")
      rt.typed("add a test")
      rt.keys(Backspace)
      check composers.composerOf(Session).text.val == "add a tes"
      rt.keys(CtrlW)
      check composers.composerOf(Session).text.val == "add a "
      disposeRoot()

  test "a paste asks the terminal, and takes its answer's first line":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let (rt, composers) = newRuntime(bkCua, source, Session)
      rt.app.pasteBuffer = "the internal clipboard"
      rt.keys("a")
      rt.keys(CtrlV)
      # Held while the terminal is asked for its clipboard (OSC 52).
      check rt.clipboardRead.pending.active
      check composers.composerOf(Session).text.val == ""
      # The terminal's answer, as the main loop takes it (`takeClipboardReply`).
      let reply = decodeClipboardReply(ClipboardReplyPrefix & "c;" &
                                       encode("run the tests\nthen stop") & "\a")
      check reply.ok
      check rt.completePaste(reply.ok, reply.text, 0)
      check composers.composerOf(Session).text.val == "run the tests"
      check source.record.len == 0
      disposeRoot()

  test "a terminal that does not answer: the internal clipboard's first line":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let (rt, composers) = newRuntime(bkCua, source, Session)
      rt.app.pasteBuffer = "run the tests\nthen stop"
      rt.keys("a")
      rt.keys(CtrlV)
      check rt.clipboardRead.pending.active
      # The wait ran out (`clipboardReadDue`).
      check rt.completePaste(false, "", 0)
      check composers.composerOf(Session).text.val == "run the tests"
      # Not asked again: the next paste is taken at once.
      rt.keys(CtrlV)
      check not rt.clipboardRead.pending.active
      check composers.composerOf(Session).text.val == "run the testsrun the tests"
      check source.record.len == 0
      disposeRoot()

suite "the held card's answer field":
  test "typed into and submitted with Enter":
    createRoot proc(disposeRoot: proc()) =
      # The invented inbox's question: the held card's page has an answer
      # field. Its session's tab is opened.
      let f = itemFixture("permission")
      let probe = newTuiSessionComposers(f.source)
      var session = ""
      for item in probe.inbox.items:
        if item.kind == ikBlockedQuestion and item.server == "":
          session = item.session.id
          break
      check session.len > 0
      let (rt, composers) = newRuntime(bkVim, f.source, session)
      let page = composers.heldPageOf(session)
      check not page.isNil
      check composers.focusField(session, ffAnswer)     # as a press on it would
      rt.typed("yes")
      check page.text.val == "yes"
      let before = f.source.record.len
      rt.keys(Enter)
      check f.source.record.len == before + 1
      check "yes" in f.source.record[^1]
      disposeRoot()
