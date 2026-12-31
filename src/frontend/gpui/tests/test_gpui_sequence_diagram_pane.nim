## The GPUI window's Sequence Diagram pane (`paneSequenceDiagram`), driven
## through `gpui/sequence_diagram_pane` — the module `gpui/main.nim` calls to
## bind, draw, press and key the pane — over a real `HeadlessApp` session.
##
## What it pins:
##
##   * the shell adopting a ready session asks for its processes
##     (`ct/listProcesses`, `headless_app.bindProcessRouting`) and fills the
##     process list from the answer, as production does;
##   * opening the pane binds the shown session (`mountSequenceDiagramPane`):
##     the binding's ViewModel is the session's own `SequenceDiagramVM`, the
##     first window is fetched, and the pane draws its rows from it;
##   * the list operations move the selection by the desktop component's
##     rule (`moveSequenceSelection`), and list operations it does not take
##     (the page moves) leave it;
##   * a press on a message's receiver end moves the replay to THAT process:
##     the session's active recording becomes the receiver's, and the jump's
##     `ct/goto-ticks` carries the receiver's tick and that recording's
##     routing thread id — the request as the transport sends it, read off
##     the mock (`MockBackendService` stamps routing as the stdio transport
##     does).
##
## The backend is the SDK's `MockBackendService`, with the diagram's load
## answered from a canned body (as `test_sequence_diagram_leaf` does) and the
## process list from an expectation; the pane's ViewModel, session and
## headless shell are the shipped ones. No window: `gpui/main.nim` itself is
## not linked, so the window's routing of a press and a key to these procs is
## not covered here.

import std/[json, options, unittest]

import isonim/core/[async_compat, signals]
import isonim_gpui/renderer

import codetracer_embed
import headless_app/headless_app
import headless_app/sequence_diagram_binding
import ../[sequence_diagram_leaf, sequence_diagram_pane, window_geometry]

proc drain() =
  drainPlatformCallbacks()

proc twoProcessBody(): JsonNode =
  ## Two processes and three messages between them: Nimbus → Prysm,
  ## Prysm → Nimbus, Nimbus → Prysm.
  proc message(index: int; fromId, toId: string; fromIdx, toIdx: int;
               tick: int): JsonNode =
    %*{
      "index": index, "kind": "matched", "deliveryState": "delivered",
      "topic": "block-gossip", "label": "msg#" & $index, "key": $index,
      "fromParticipant": fromIdx, "toParticipants": [toIdx],
      "sourceJump": {"processId": fromId, "tick": tick, "stepId": tick},
      "targetJumps": [{"processId": toId, "tick": tick + 10,
                       "stepId": tick + 10}],
      "latencyUs": 1000, "isFuture": false,
    }
  %*{
    "participants": [
      {"index": 0, "processId": "nimbus-id", "label": "Nimbus",
       "language": "Nim", "role": "nimbus-cl", "edgeCount": 3},
      {"index": 1, "processId": "prysm-id", "label": "Prysm",
       "language": "Go", "role": "prysm-cl", "edgeCount": 3},
    ],
    "topics": [{"topic": "block-gossip", "count": 3}],
    "totalCount": 3,
    "startIndex": 0,
    "hasMoreBefore": false,
    "hasMoreAfter": false,
    "currentPlayheadIndex": 0,
    "isLive": false,
    "edges": [
      message(0, "nimbus-id", "prysm-id", 0, 1, 100),
      message(1, "prysm-id", "nimbus-id", 1, 0, 200),
      message(2, "nimbus-id", "prysm-id", 0, 1, 300),
    ],
  }

const
  NimbusThread = 1001
  PrysmThread = 2001
    ## Each recording's composed thread id, as `ct/listProcesses` reports it:
    ## a request carrying it is served by that recording.

proc listProcessesResponse(): JsonNode =
  %*{"success": true, "body": {"processes": [
    {"recordingId": "nimbus-id", "role": "nimbus-cl", "displayName": "Nimbus",
     "threadCount": 1, "threadIds": [NimbusThread]},
    {"recordingId": "prysm-id", "role": "prysm-cl", "displayName": "Prysm",
     "threadCount": 1, "threadIds": [PrysmThread]}]}}

proc twoProcessBackend(mock: MockBackendService): BackendService =
  ## The mock, with the diagram's load answered from the canned body. Every
  ## other command is the mock's: recorded (with the routing it went out
  ## with, `routedArgs`) and answered by an expectation or `{}`.
  let svc = mock.toBackendService()
  let baseSend = svc.sendProc
  svc.sendProc = proc(command: string; args: JsonNode): BackendFuture[JsonNode] =
    if command == "ct/sequence-diagram-load":
      return newCompletedFuture(%*{"success": true, "body": twoProcessBody()})
    baseSend(command, args)
  svc

proc sent(mock: MockBackendService; command: string): seq[JsonNode] =
  for c in mock.receivedCommands:
    if c.command == command:
      result.add c.args

proc elementsWith(el: GpuiElement; attr: string): seq[GpuiElement] =
  if el.isNil:
    return @[]
  if getAttribute(el, attr).len > 0:
    result.add(el)
  for i in 0 ..< childCount(el):
    result.add(elementsWith(nthChild(el, i), attr))

suite "GPUI Sequence Diagram pane over the shown session":
  test "opens bound to the session, keys move the selection, a receiver press moves the replay to that process":
    let mock = newMockBackendService(autoRespond = true)
    mock.expect("ct/listProcesses", listProcessesResponse())
    let svc = twoProcessBackend(mock)
    # The front-ends' order: the host launches the session, then the shell
    # adopts it (`openSession(adopt = …)`), which asks for its processes.
    let sdk = newDebuggerSession(svc)
    sdk.launch(localFolderTrace("/tmp/seq-two-process"))
    drain()
    let app = newHeadlessApp()
    var pane = initGpuiSequenceDiagram()
    # Before the shell has the session there is nothing to bind.
    check not pane.bindSequenceDiagram(nil)
    check pane.diagramVM.isNil
    let slot = app.openSession(svc, title = "two-process", adopt = sdk)
    drain()
    check slot.sequenceDiagramIsLive()
    # THE PROCESS LIST, as production fills it: asked for once, applied.
    check mock.sent("ct/listProcesses").len == 1
    let session = slot.session.session
    check session.processTree.entries.val.len == 2
    check session.activeProcessRecordingId.val == "nimbus-id"
    check not session.onSwitchProcessProc.isNil

    # OPENING THE PANE: what `drawSequenceDiagramWindowPane` does the first
    # time the pane is on screen.
    check pane.bindSequenceDiagram(slot)
    drain()
    let vm = pane.diagramVM
    check not vm.isNil
    check vm == session.sequenceDiagramVM
    check not vm.onSwitchProcessProc.isNil
    # A second frame over the same session does not bind again.
    check not pane.bindSequenceDiagram(slot)
    check vm.totalCount.val == 3

    # VACUITY: the pane drew the session's diagram — both participants and
    # all three messages.
    let renderer = GpuiRenderer()
    let el = renderer.createElement("div")
    let body = PxRect(x: 0, y: 0, w: 900, h: 420)
    check drawSequenceDiagramPane(renderer, el, pane, body)
    check childCount(el) > 0
    check getAttribute(el, SeqPaneAttribute) == "3"
    check elementsWith(el, SeqParticipantAttribute).len == 2
    check elementsWith(el, SeqRowAttribute).len == 3

    # NEGATIVE CONTROL: list operations the router does deliver to a list
    # pane (`ListMoveOperations`) but the desktop's component does not take
    # (it has no page moves) are not the pane's, and leave the selection.
    check "list.focus-page-down" in ListMoveOperations
    check "list.focus-page-up" in ListMoveOperations
    check vm.selectedEdgeIndex.val.isNone
    check not pane.sequenceDiagramOperation(body, "list.focus-page-down")
    check not pane.sequenceDiagramOperation(body, "list.focus-page-up")
    check vm.selectedEdgeIndex.val.isNone

    # THE KEYS, by the desktop's rule: Down with nothing selected is the
    # window's first message plus one; the ends clamp to the loaded window.
    check pane.sequenceDiagramOperation(body, "list.focus-next")
    check vm.selectedEdgeIndex.val == some(1)
    check pane.sequenceDiagramOperation(body, "list.focus-next")
    check vm.selectedEdgeIndex.val == some(2)
    check pane.sequenceDiagramOperation(body, "list.focus-next")
    check vm.selectedEdgeIndex.val == some(2)
    check pane.sequenceDiagramOperation(body, "list.focus-previous")
    check vm.selectedEdgeIndex.val == some(1)
    check pane.sequenceDiagramOperation(body, "list.focus-first")
    check vm.selectedEdgeIndex.val == some(0)
    check pane.sequenceDiagramOperation(body, "list.focus-last")
    check vm.selectedEdgeIndex.val == some(2)
    check mock.sent("ct/goto-ticks").len == 0

    # A PRESS on the receiver end of the first message (Nimbus → Prysm): the
    # session switches to Prysm, and the replay is moved there — the jump's
    # `ct/goto-ticks` carries the receiver's tick and Prysm's routing thread.
    let lay = sequenceDiagramLayout(vm, body)
    let x = lay.list.x + (lay.list.w * 3) div 4
    let y = lay.list.y + SeqRowPx div 2
    let hit = sequenceDiagramHitAt(vm, pane.pane, body, x, y)
    check hit.kind == gsdReceiver
    check hit.edgeIndex == 0
    check pane.pressSequenceDiagram(body, x, y)
    check vm.selectedEdgeIndex.val == some(0)
    drain()
    check session.activeProcessRecordingId.val == "prysm-id"
    check mock.routingThreadId == PrysmThread
    let gotos = mock.sent("ct/goto-ticks")
    check gotos.len == 1
    if gotos.len == 1:
      check gotos[0]{"ticks"}.getInt(-1) == 110
      check gotos[0]{"threadId"}.getInt(-1) == PrysmThread
    # A jump does not also run the recording to its entry (the desktop's
    # `skipRunToEntryOnSwitch`).
    check mock.sent("ct/run-to-entry").len == 0

    # A press outside the pane is not the pane's.
    check not pane.pressSequenceDiagram(body, body.w + 10, body.h + 10)
    check mock.sent("ct/goto-ticks").len == 1

    app.dispose()
