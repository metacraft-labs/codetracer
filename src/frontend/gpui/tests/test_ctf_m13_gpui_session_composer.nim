## CTF-M13 (b) in the GPUI window: the composer at the foot of an opened
## Agent Harbor session's tab, and the card it holds above it
## (`gpui/agent_harbor/ah_session_composer.nim`), drawn into a real
## isonim-gpui shadow tree (the shim loaded in process; no window) and read
## back through its `data-ah-*` facts.
##
## * **Send and Stop are routed presses** that hand the session its
##   instruction or ask the server to stop its turn, through the viewmodel.
## * **Disabled states**: Send while nothing is typed, Stop while a stop is
##   out.
## * **What became of each** is drawn in its role: a refusal in the error
##   role with the server's reason.
## * **The tab draws the composer at its foot**, after the activity, and the
##   held card over it, from the Inbox's own page of the item.
##
## Mocks: the viewmodels run over `ScriptedActionSource`, the prototypes'
## source for writes, whose record is what reached it; the same actions'
## dispatch to a real server is tested in nim-agents-isonim-viewmodels
## (`test_live_actions`). The held card's item is the fixture source's
## permission gate (`itemFixture`). The renderer is isonim-gpui's own.

import std/[sequtils, strutils, unittest]

import isonim/core/owner
import isonim_gpui/renderer
import nim_agents_isonim_viewmodels
from isonim_gpui/bindings import gpui_reset_tree

import ../../headless_app/agent_session_model
import ../agent_harbor/[ah_agent_session_tab, ah_session_composer]
import ../host/agent_harbor_session_composers
import ../../viewmodel/input/element_press

const Session = "5ca1ab1e-0b09-4b00-8000-00000000b009"

let r = GpuiRenderer()

proc collect(node: GpuiElement; name: string; into: var seq[GpuiElement]) =
  if node.isNil: return
  if getAttribute(node, name).len > 0: into.add node
  for i in 0 ..< childCount(node): collect(nthChild(node, i), name, into)

proc all(root: GpuiElement; fact: string): seq[GpuiElement] =
  collect(root, "data-ah-" & fact, result)

proc attr(e: GpuiElement; name: string): string = getAttribute(e, "data-ah-" & name)

proc button(root: GpuiElement; label: string): GpuiElement =
  for b in root.all("button"):
    if b.attr("button") == label: return b

proc drawn(vm: SessionComposerVM): GpuiElement =
  gpui_reset_tree()
  result = r.createElement("div")
  r.drawSessionComposer(result, vm, ahPalette(dmDark), 900)

proc lines(root: GpuiElement): seq[(string, string, string)] =
  for l in root.all("composer-line"):
    result.add (l.attr("composer-line"), l.attr("composer-line-text"), l.attr("role"))

proc session(): AgentSessionView =
  AgentSessionView(shown: true, title: "Add jitter to the upload client",
    facts: @[AgentSessionFact(label: "Session", value: Session)])

suite "CTF-M13: the composer in the GPUI session tab":
  test "Send hands the session its instruction; Send is disabled while nothing is typed":
    var before, after: string
    var record: seq[string]
    var operation: string
    var drawnLines: seq[(string, string, string)]
    var typedAfter = "?"
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let vm = newSessionComposerVM(source, Session)
      before = vm.drawn.button(SessionSendLabel).attr("disabled")
      vm.setText("Now add a test for the logger.")
      let root = vm.drawn
      let send = root.button(SessionSendLabel)
      after = send.attr("disabled")
      operation = getAttribute(send, OperationAttribute)
      fireEvent(send, "mousedown")
      record = source.record
      typedAfter = vm.text.val
      drawnLines = vm.drawn.lines
      disposeRoot()
    check before == "true"
    check after == "false"
    check operation == SessionComposerSendOperation
    check record == @["send-instruction session=" & Session &
      " text=\"Now add a test for the logger.\""]
    check typedAfter == ""
    check drawnLines == @[("send", InstructionSentText, "success")]

  test "a refused instruction is drawn in the error role with the reason":
    var drawnLines: seq[(string, string, string)]
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      source.script.setRule(oaSendInstruction, failedWith("delivery_uncertain"))
      let vm = newSessionComposerVM(source, Session)
      vm.setText("go on")
      fireEvent(vm.drawn.button(SessionSendLabel), "mousedown")
      drawnLines = vm.drawn.lines
      disposeRoot()
    check drawnLines == @[("send", InstructionNotSentPrefix & "delivery_uncertain", "error")]

  test "Stop asks the server to stop the turn, and is disabled while out":
    var record: seq[string]
    var stopDisabled, stopOperation: string
    var drawnLines: seq[(string, string, string)]
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      source.script.setRule(oaStopSession, neverAnswered())
      let vm = newSessionComposerVM(source, Session)
      let stop = vm.drawn.button(SessionStopLabel)
      stopOperation = getAttribute(stop, OperationAttribute)
      fireEvent(stop, "mousedown")
      record = source.record
      let again = vm.drawn
      stopDisabled = again.button(SessionStopLabel).attr("disabled")
      drawnLines = again.lines
      disposeRoot()
    check stopOperation == SessionComposerStopOperation
    check record == @["stop-session session=" & Session]
    check stopDisabled == "true"
    check drawnLines == @[("stop", StoppingText, "quiet")]

  test "the composer is the sessionComposer scope and shows the placeholder":
    var pane, input: string
    createRoot proc(disposeRoot: proc()) =
      let root = newSessionComposerVM(newScriptedActionSource(), Session).drawn
      pane = root.all("pane").mapIt(it.attr("pane")).join(",")
      input = root.all("input-role")[0].attr("input")
      disposeRoot()
    check pane == "sessionComposer"
    check input == SessionComposerPlaceholder

suite "CTF-M13: the tab's foot":
  test "the held card over the composer, after the activity's place":
    var feet, held, composers: int
    var heldKind, heldHead, pageText: string
    var footLast = false
    createRoot proc(disposeRoot: proc()) =
      let f = itemFixture("permission")
      let page = newInboxItemVM(f.source, f.item, f.sessionId)
      page.load()
      let vm = newSessionComposerVM(newScriptedActionSource(), Session)
      gpui_reset_tree()
      let host = r.createElement("div")
      r.drawAgentSessionTab(host, session(), ahPalette(dmDark),
                            bodyWidthPx = 1200, bodyHeightPx = 900,
                            composer = vm, held = page)
      let foot = host.all("session-foot")
      feet = foot.len
      if foot.len > 0:
        held = foot[0].all("held").len
        composers = foot[0].all("pane").len
        if held > 0:
          heldKind = foot[0].all("held")[0].attr("held")
          heldHead = foot[0].all("held-head")[0].attr("held-head")
        for e in foot[0].all("button"): pageText.add e.attr("button") & ";"
      let root = host.all("surface")[0]
      footLast = nthChild(root, childCount(root) - 1).attr("session-foot") == "true"
      page.dispose()
      disposeRoot()
    check feet == 1
    check held == 1
    check heldKind == $ikPermissionGate
    check heldHead == HeldCardHead
    check composers == 1
    check "Allow once" in pageText
    check SessionSendLabel in pageText
    check footLast

  test "no composer and no held item, no foot":
    var feet = -1
    createRoot proc(disposeRoot: proc()) =
      gpui_reset_tree()
      let host = r.createElement("div")
      r.drawAgentSessionTab(host, session(), ahPalette(dmDark),
                            bodyWidthPx = 1200, bodyHeightPx = 900)
      feet = host.all("session-foot").len
      disposeRoot()
    check feet == 0

suite "CTF-M13: the window's held item, from the inbox":
  test "the item holding the session, found through the inbox, kept while it holds":
    var none, same = false
    var kind = ""
    var sessionOf = ""
    var composerTracked = false
    createRoot proc(disposeRoot: proc()) =
      let f = itemFixture("permission")
      let set = newSessionComposers()
      none = set.heldPageOf(f.source, "no-such-session").isNil
      let page = set.heldPageOf(f.source, f.sessionId)
      if not page.isNil:
        kind = $page.kind
        sessionOf = page.sessionId
        same = set.heldPageOf(f.source, f.sessionId) == page
      composerTracked = set.composerOf(f.source, f.sessionId).tracker ==
                        set.composerOf(f.source, "another-session").tracker
      disposeRoot()
    check none
    check kind == $ikPermissionGate
    check sessionOf == itemFixture("permission").sessionId
    check same
    check composerTracked
