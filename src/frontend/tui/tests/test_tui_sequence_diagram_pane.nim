## The terminal's Sequence Diagram pane (`paneSequenceDiagram`), driven
## through the REAL runtime: the layout binding, the router, the operation
## tables and the shell's painter, with keys and an SGR press fed to
## `handleToken` as a terminal would send them.
##
## What it pins:
##
##   * the shell adopting a ready session asks for its processes
##     (`ct/listProcesses`, `headless_app.bindProcessRouting`) and fills the
##     process list from the answer, as production does;
##   * opening the pane (adding it to the arrangement) binds the active
##     session the first time the pane is on screen
##     (`mountSequenceDiagramPane`), and the frame paints the diagram
##     `renderTuiSequenceDiagram` drew from the session's `SequenceDiagramVM`;
##   * with the pane focused, Down, Up, Home and End move the selection by
##     the desktop component's rule (`moveSequenceSelection`), and a key the
##     pane does not take (PageDown) leaves it;
##   * Enter on a message jumps to its sender (the desktop's `onEnter`): on a
##     message Prysm sent, the session's active recording becomes Prysm's and
##     the jump's `ct/goto-ticks` carries the send's tick and Prysm's routing
##     thread id, read off the mock (which stamps routing as the stdio
##     transport does).
##
## The backend is the SDK's `MockBackendService`, with the diagram's load
## answered from a canned body and the process list from an expectation; the
## session, the shell, the ViewModel and the runtime are the shipped ones.

import std/[json, options, strutils, unittest]

import isonim/core/[async_compat, signals]

import codetracer_embed
import headless_app/codetracer_panes
import headless_app/headless_app
import headless_app/sequence_diagram_binding
import ../app/runtime
import ../app/tui_app
import ../app/layout/[binding, cells]
import ../app/theme/capabilities
import ../app/views/shell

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

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"), initCapabilityFlags())

proc sgr(code, row, col: int; release = false): string =
  "\e[<" & $code & ";" & $(col + 1) & ";" & $(row + 1) &
    (if release: "m" else: "M")

proc screenText(rt: TuiRuntime): string =
  rt.shellScreenOf().rows.join("\n")

suite "TUI Sequence Diagram pane over the active session":
  test "opens bound to the session, the list keys move the selection, Enter on a Prysm message moves the replay to Prysm":
    let rt = newTuiRuntime(newTuiApp(), caps(), 200, 50)
    discard rt.enableLayoutBinding()
    let mock = newMockBackendService(autoRespond = true)
    mock.expect("ct/listProcesses", listProcessesResponse())
    let svc = twoProcessBackend(mock)
    # The terminal's order (`tui/main.nim`): the host launches the session,
    # then the shell adopts it, which asks for its processes.
    let sdk = newDebuggerSession(svc)
    sdk.launch(localFolderTrace("/tmp/seq-two-process"))
    drain()
    let slot = rt.app.shell.openSession(svc, title = "two-process",
                                        adopt = sdk)
    drain()
    check slot.sequenceDiagramIsLive()
    let session = slot.session.session
    # THE PROCESS LIST, as production fills it.
    check mock.sent("ct/listProcesses").len == 1
    check session.processTree.entries.val.len == 2
    check session.activeProcessRecordingId.val == "nimbus-id"

    # Not on screen: nothing is bound.
    discard rt.screenText()
    check rt.sequenceDiagram.isNil

    # OPENING THE PANE where the terminal opens a pane its arrangement does
    # not place (`runtime.showPane`): a tab beside the event log. Added at the
    # root instead, it is given one column (PLAT-63), which the width check
    # below refuses. Then on the next frame.
    discard rt.app.layoutBinding.dispatch(
      cmdAddPane(paneSequenceDiagram, after = some(paneEventLog)))
    rt.resize(200, 50)
    let area = rt.paneAreaOf(paneSequenceDiagram)
    check area.width > 2 and area.height > 2
    discard rt.screenText()
    check not rt.sequenceDiagram.isNil
    check rt.sequenceDiagram.vm == session.sequenceDiagramVM
    drain()
    let vm = rt.sequenceDiagram.vm
    check vm.totalCount.val == 3

    # VACUITY: the frame paints the pane — its strip title and the diagram's
    # lifeline headers and messages.
    let screen = rt.screenText()
    checkpoint(screen)
    check screen.contains("Sequence Diagram")
    check screen.contains("Nimbus")
    check screen.contains("Prysm")
    check screen.contains("msg#1")

    # FOCUS: a press on the pane's body.
    discard rt.handleToken(sgr(0, area.row + 4, area.col + 4), 0)
    discard rt.handleToken(sgr(0, area.row + 4, area.col + 4, release = true), 0)
    check rt.focus.focusedPane() == (true, paneSequenceDiagram)
    check vm.selectedEdgeIndex.val.isNone

    # NEGATIVE CONTROL: PageDown reaches a list pane (`list.focus-page-down`)
    # but is not one of the desktop component's keys, and the selection
    # stays where it was.
    discard rt.handleToken("\e[6~", 0)
    check vm.selectedEdgeIndex.val.isNone

    # THE KEYS, by the desktop's rule: Down with nothing selected is the
    # window's first message plus one; Home and End are its ends.
    discard rt.handleToken("\e[B", 0)
    check vm.selectedEdgeIndex.val == some(1)
    discard rt.handleToken("\e[B", 0)
    check vm.selectedEdgeIndex.val == some(2)
    discard rt.handleToken("\e[H", 0)
    check vm.selectedEdgeIndex.val == some(0)
    discard rt.handleToken("\e[F", 0)
    check vm.selectedEdgeIndex.val == some(2)
    discard rt.handleToken("\e[A", 0)
    check vm.selectedEdgeIndex.val == some(1)
    check mock.sent("ct/goto-ticks").len == 0

    # ENTER jumps to the selected message's sender — message 1, Prysm's: the
    # session switches to Prysm and the replay is moved there, the jump's
    # `ct/goto-ticks` carrying the send's tick and Prysm's routing thread.
    discard rt.handleToken("\r", 0)
    drain()
    check session.activeProcessRecordingId.val == "prysm-id"
    check mock.routingThreadId == PrysmThread
    let gotos = mock.sent("ct/goto-ticks")
    check gotos.len == 1
    if gotos.len == 1:
      check gotos[0]{"ticks"}.getInt(-1) == 200
      check gotos[0]{"threadId"}.getInt(-1) == PrysmThread
    check mock.sent("ct/run-to-entry").len == 0

    rt.app.dispose()
