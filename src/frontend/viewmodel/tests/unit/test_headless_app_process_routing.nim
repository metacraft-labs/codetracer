## M42 §14.8 for the native front-ends: `headless_app.bindProcessRouting`.
##
## A session of several recordings reaches a recording by the thread id each
## request carries. The desktop's page learns the recordings from the
## `ct/listProcesses` event and re-points that id when the user switches
## process (`ui_js.wireSessionViewModelHooks`, `dap.nim`'s single send path).
## This suite pins the same for a session a native front-end adopts, with no
## pane involved:
##
##   * adopting a ready session asks for its processes once and fills the
##     process list from the answer;
##   * a later `ct/listProcesses` EVENT (a reloaded session) replaces it;
##   * a switch re-points the routing at the chosen recording's thread, clears
##     the stale locals, watches and call trace, runs the recording to its
##     entry when asked to, and every later request carries the new thread;
##   * a switch from a jump (`runToEntry = false`) does not run to the entry;
##   * a switch to a recording the list does not name leaves the routing;
##   * a host that installed its own switch keeps it.
##
## The backend is the SDK's `MockBackendService`, which records each request
## with the routing it went out with (`routedArgs`, as the stdio transport
## stamps it). No mock of anything else: the session, the store and the shell
## are the shipped ones.

import std/[json, options, unittest]

import isonim/core/async_compat

import codetracer_embed
import headless_app/headless_app

const
  NimbusThread = 1001
  PrysmThread = 2001
    ## Each recording's composed thread id, as `ct/listProcesses` reports it.

proc drain() =
  drainPlatformCallbacks()

proc processes(entries: openArray[(string, string, int)]): JsonNode =
  result = %*{"processes": []}
  for (id, name, thread) in entries:
    result["processes"].add %*{
      "recordingId": id, "role": name & "-cl", "displayName": name,
      "threadCount": 1, "threadIds": [thread]}

proc twoProcesses(): JsonNode =
  processes([("nimbus-id", "Nimbus", NimbusThread),
             ("prysm-id", "Prysm", PrysmThread)])

proc sent(mock: MockBackendService; command: string): seq[JsonNode] =
  for c in mock.receivedCommands:
    if c.command == command:
      result.add c.args

proc adopted(mock: MockBackendService;
             before: proc(sdk: DebuggerSession) = nil):
    (HeadlessApp, HeadlessSessionSlot) =
  ## The front-ends' order: the host launches the session, then the shell
  ## adopts it (`openSession(adopt = …)`). `before` runs between the two, as
  ## a host's own wiring would.
  let svc = mock.toBackendService()
  let sdk = newDebuggerSession(svc)
  sdk.launch(localFolderTrace("/tmp/two-process-session"))
  drain()
  doAssert sdk.isReady, "the mock launch did not reach dspReady"
  if not before.isNil:
    before(sdk)
  let app = newHeadlessApp()
  let slot = app.openSession(svc, title = "two-process", adopt = sdk)
  drain()
  (app, slot)

suite "a native session of several recordings routes to the one chosen":

  test "the process list, its event, and a switch that re-routes":
    let mock = newMockBackendService(autoRespond = true)
    mock.expect("ct/listProcesses", %*{"success": true, "body": twoProcesses()})
    let (app, slot) = adopted(mock)
    let session = slot.session.session

    # THE LIST, asked for once by the shell and applied.
    check mock.sent("ct/listProcesses").len == 1
    check session.processTree.entries.val.len == 2
    check session.activeProcessRecordingId.val == "nimbus-id"
    check mock.routingThreadId == 0
    check not session.onSwitchProcessProc.isNil
    # Binding again does nothing (it ran when the slot opened).
    check not slot.bindProcessRouting()
    check mock.sent("ct/listProcesses").len == 1

    # THE EVENT the engine sends on a session (re)load replaces the list.
    mock.emitEvent(%*{"kind": "ct/listProcesses", "data": processes([
      ("nimbus-id", "Nimbus", NimbusThread),
      ("prysm-id", "Prysm", PrysmThread),
      ("geth-id", "Geth", 3001)])})
    drain()
    check session.processTree.entries.val.len == 3
    check session.entryForRecording("geth-id").isSome

    # A SWITCH that runs the new recording to its entry.
    let store = session.store
    store.locals.locals.val = @[Variable(name: "x", value: "1", typeName: "int")]
    store.locals.watches.val = @[Variable(name: "y", value: "2", typeName: "int")]
    store.calltrace.lines.val = @[CallLine(index: 0, name: "main", depth: 0)]
    mock.clearReceivedCommands()
    session.onSwitchProcess("prysm-id", runToEntry = true)
    drain()
    check session.activeProcessRecordingId.val == "prysm-id"
    check mock.routingThreadId == PrysmThread
    check store.locals.locals.val.len == 0
    check store.locals.watches.val.len == 0
    check store.calltrace.lines.val.len == 0
    let entries = mock.sent("ct/run-to-entry")
    check entries.len == 1
    if entries.len == 1:
      check entries[0]{"threadId"}.getInt(-1) == PrysmThread
    # An ordinary request after it goes to Prysm, whatever thread it named.
    store.requestHistoricalNavigation("ct/goto-ticks",
                                      %*{"threadId": 1, "ticks": 500})
    let gotos = mock.sent("ct/goto-ticks")
    check gotos.len == 1
    if gotos.len == 1:
      check gotos[0]{"threadId"}.getInt(-1) == PrysmThread
      check gotos[0]{"ticks"}.getInt(-1) == 500

    # A SWITCH FROM A JUMP re-routes and does not run to the entry.
    mock.clearReceivedCommands()
    session.onSwitchProcess("nimbus-id", runToEntry = false)
    drain()
    check session.activeProcessRecordingId.val == "nimbus-id"
    check mock.routingThreadId == NimbusThread
    check mock.sent("ct/run-to-entry").len == 0

    # NEGATIVE CONTROL: a recording the list does not name. The routing stays
    # where it was and nothing is sent. The ACTIVE RECORDING does move:
    # `SessionViewModel.onSwitchProcess` flips it before calling the bridge,
    # on the desktop as here, and the bridge has no say in that.
    mock.clearReceivedCommands()
    session.onSwitchProcess("no-such-id", runToEntry = true)
    drain()
    check mock.routingThreadId == NimbusThread
    check mock.sent("ct/run-to-entry").len == 0
    check session.activeProcessRecordingId.val == "no-such-id"

    app.dispose()

  test "a host's own switch is kept":
    let mock = newMockBackendService(autoRespond = true)
    mock.expect("ct/listProcesses", %*{"success": true, "body": twoProcesses()})
    var hostSwitched: seq[string] = @[]
    let (app, slot) = adopted(mock, proc(sdk: DebuggerSession) =
      sdk.session.onSwitchProcessProc = proc(recordingId: string) =
        hostSwitched.add recordingId)
    let session = slot.session.session
    # The list is still asked for and applied…
    check mock.sent("ct/listProcesses").len == 1
    check session.processTree.entries.val.len == 2
    # …but a switch is the host's: its proc runs, and the shell's routing
    # (which would have re-pointed the thread and run to the entry) does not.
    mock.clearReceivedCommands()
    session.onSwitchProcess("prysm-id", runToEntry = true)
    drain()
    check hostSwitched == @["prysm-id"]
    check mock.routingThreadId == 0
    check mock.sent("ct/run-to-entry").len == 0
    app.dispose()

  test "a session that is not ready is not bound":
    let mock = newMockBackendService(autoRespond = true)
    let app = newHeadlessApp()
    let slot = app.openSession(mock.toBackendService(), title = "not launched")
    check mock.sent("ct/listProcesses").len == 0
    check slot.session.session.onSwitchProcessProc.isNil
    check not slot.bindProcessRouting()
    app.dispose()
