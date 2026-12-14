## test_ctf_m13_session_composer_view.nim -- CTF-M13 (b): the composer at the
## foot of an opened Agent Harbor session's tab, and the card it holds, as
## the desktop window draws them (`isonim_agent_harbor_session_composer_view`).
##
## What is pinned: the composer is the `sessionComposer` scope; `Send` and
## `Stop` carry their operations and, pressed as the page's pointer listener
## routes a press, hand the session its instruction or ask the server to
## stop its turn, through the viewmodel; `Send` is disabled while nothing is
## typed; what became of each is drawn in its role (a refusal in the error
## role, with the server's reason); the field is emptied once an
## instruction was sent. The held card draws the inbox's own page of the
## item that holds the session.
##
## No mocks beyond IsoNim's mock renderer (the view's DOM): the viewmodels
## run over `ScriptedActionSource`, the prototypes' source for writes, whose
## record is what reached it. The same actions' dispatch to a real server
## is tested in nim-agents-isonim-viewmodels (`test_live_actions`) and the
## desktop's IPC in `agent_harbor_window_feed_test`.

import std/[sequtils, strutils, tables, unittest]
import isonim/core/[owner, signals]
import isonim/testing/mock_dom
import nim_agents_isonim_viewmodels
import ../../views/isonim_agent_harbor_session_composer_view
import ../../keymap/[base_keymaps, context_keys, keymap_router, scope_path, editing_keymap]
import ../../../../common/key_names
import ../../input/[element_press, element_operations]

const Session = "5ca1ab1e-0b09-4b00-8000-00000000b009"

let router = initKeymapRouter(bkCua, KeyDelivery(frontEnd: feDesktop,
  platform: pkLinux, keyProtocol: kpNative))
let r = MockRenderer()

proc collect(n: MockNode; name: string; into: var seq[MockNode]) =
  if n.attributes.hasKey(name): into.add n
  for ch in n.children: collect(ch, name, into)

proc all(n: MockNode; name: string): seq[MockNode] = collect(n, name, result)

proc attr(n: MockNode; name: string): string = n.attributes.getOrDefault(name, "")

proc textOf(n: MockNode): string =
  result = n.text
  for ch in n.children: result.add textOf(ch)

proc button(root: MockNode; label: string): MockNode =
  root.all("data-ah-action").filterIt(it.attr("data-ah-action") == label)[0]

proc press(node: MockNode): string =
  ## A primary press on `node`, routed as the page's pointer listener routes
  ## it; the operation it ran ("" for none).
  let outcome = resolveElementPress(routerResolver(router, SessionFacts()),
    @[element(ekWindow, "window"), pane(SessionComposerScope)], ButtonElementKind,
    node.attr(OperationAttribute), {}, "Click")
  if outcome.operation.len > 0 and
      runBoundOperation(node, outcome.operation, PressInfo()):
    outcome.operation
  else: ""

proc lines(root: MockNode): seq[(string, string)] =
  for l in root.all("data-ah-composer-line"):
    result.add (l.attr("class"), l.textOf)

suite "the composer":
  test "Send hands the session its instruction; the field starts afresh":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let vm = newSessionComposerVM(source, Session)
      let root = renderSessionComposer[MockRenderer, MockNode](r, vm)
      check root.attr("data-ct-pane") == SessionComposerScope
      check root.button(SessionSendLabel).attr(OperationAttribute) == SessionComposerSendOperation
      check root.button(SessionStopLabel).attr(OperationAttribute) == SessionComposerStopOperation
      check root.button(SessionSendLabel).attr("disabled") == "disabled"
      let field = root.all("data-ah-input")[0]
      check field.attr("placeholder") == SessionComposerPlaceholder
      r.setInputValue(field, "Now add a test for the logger.")
      vm.setText("Now add a test for the logger.")
      check root.button(SessionSendLabel).attr("disabled") == ""
      check root.button(SessionSendLabel).press == SessionComposerSendOperation
      check source.record == @["send-instruction session=" & Session &
        " text=\"Now add a test for the logger.\""]
      check r.inputValue(field) == ""
      check root.lines.mapIt(it[1]) == @[InstructionSentText]
      disposeRoot()

  test "a refused instruction is drawn in the error role with the reason":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      source.script.setRule(oaSendInstruction, failedWith("delivery_uncertain"))
      let vm = newSessionComposerVM(source, Session)
      let root = renderSessionComposer[MockRenderer, MockNode](r, vm)
      vm.setText("go on")
      check root.button(SessionSendLabel).press == SessionComposerSendOperation
      let drawn = root.lines
      check drawn.len == 1
      check drawn[0][1] == InstructionNotSentPrefix & "delivery_uncertain"
      check "error" in drawn[0][0]
      disposeRoot()

  test "Stop asks the server to stop the turn, and is disabled while out":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      source.script.setRule(oaStopSession, neverAnswered())
      let vm = newSessionComposerVM(source, Session)
      let root = renderSessionComposer[MockRenderer, MockNode](r, vm)
      check root.button(SessionStopLabel).press == SessionComposerStopOperation
      check source.record == @["stop-session session=" & Session]
      check root.button(SessionStopLabel).attr("disabled") == "disabled"
      check root.lines.mapIt(it[1]) == @[StoppingText]
      disposeRoot()

  test "an empty Send says why and sends nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let vm = newSessionComposerVM(source, Session)
      let root = renderSessionComposer[MockRenderer, MockNode](r, vm)
      check not vm.runSessionComposerOperation(SessionComposerSendOperation)
      check root.lines.mapIt(it[1]) == @[EmptyInstructionText]
      check source.record.len == 0
      check not vm.runSessionComposerOperation("session-activity.open")
      disposeRoot()

suite "the held card":
  test "the inbox's page of the item that holds the session":
    createRoot proc(disposeRoot: proc()) =
      let f = itemFixture("permission")
      let page = newInboxItemVM(f.source, f.item, f.sessionId)
      page.load()
      let root = renderHeldCard[MockRenderer, MockNode](r, page)
      check root.attr("data-ah-held") == $ikPermissionGate
      check HeldCardHead in root.textOf
      check root.all("data-ct-pane").mapIt(it.attr("data-ct-pane")) == @[InboxPanelScope]
      check "Allow once" in root.textOf
      disposeRoot()
