## test_session_mirroring.nim
##
## A primary session and its mirrors, end to end over the in-memory
## transport: the registry of mirrored signals, the publisher's revisioned
## batches, the subscriber's refusals, the action relay, the viewport, and a
## mirror switching between two primaries.
##
## WHAT IS REAL: `session_vm.createSessionVM` and `initializePanelViewModels`
## on both sides (so the primary's and the mirror's panel ViewModels are the
## shipped ones), `sync_host`, `mirror_session`, `sync_publisher`,
## `sync_subscriber`, `action_relay` and `transport`'s `SyncChannel`.
##
## THE STAND-INS, and why each is needed:
## - `MockBackendService` behind each PRIMARY: these suites are about what
##   crosses between a primary and a mirror, and a move is scripted by writing
##   the store the way the backend's answers write it. Where an action must
##   reach the backend (a step), the mock's recorded commands are the
##   evidence that it ran on the primary.
## - `InMemoryLink` as the transport: it queues and copies every message as a
##   real transport serialises it, so nothing here passes because a reply was
##   delivered inside its sender's call.
## - A manual `Scheduler`: when a batch is cut is what these suites assert on;
##   the production scheduler is a microtask, which a synchronous test cannot
##   interleave with.
##
## Runs on the C and JS backends (`vm-unit`, `vm-unit-js`).

import std/[json, jsonutils, monotimes, options, sequtils, sets, strutils,
            tables, unittest]
from std/times import inNanoseconds

import isonim/core/[async_compat, computation, owner, signals]

import ../../backend/mock_backend
import ../../sdk/[breakpoints, debugger_session, trace_source]
import ../../session_vm
import ../../store/replay_data_store
import ../../store/types
import ../../sync/[action_relay, mirror_session, plugin_follow, sync_host,
                   sync_publisher, sync_subscriber, synced_signals, transport]
import ../../viewmodels/[calltrace_vm, debug_controls_vm, event_log_vm,
                         flow_layout, flow_vm,
                         filesystem_vm, pixel_history_vm, request_panel_vm,
                         terminal_output_model,
                         terminal_output_vm, visual_replay_client,
                         state_vm, step_list_vm, origin_chain_vm,
                         origin_chain_types, low_level_code_vm,
                         generated_code_anchors]
import ../../viewport
import ./in_memory_transport

var checks = 0
template ck(cond: untyped) =
  inc checks
  check cond

# ---------------------------------------------------------------------------
# Harness
# ---------------------------------------------------------------------------

proc actionArg[T](value: T): JsonNode =
  ## Encode one typed action argument the way `action_relay`'s primary side
  ## decodes it (enums by name). Product relays build their arguments as JSON
  ## directly; the suites below encode typed values with this and check that
  ## the primary decodes them, so a drift between the two fails here.
  toJson(value, ToJsonOptions(enumMode: joptEnumString))

var queued: seq[proc()]
let manual: Scheduler = proc(callback: proc()) = queued.add callback

proc settle(link: InMemoryLink) =
  ## Run the event loop until it is quiet: cut every scheduled batch, let the
  ## platform settle, deliver everything in flight — repeatedly, because a
  ## delivery (an action) causes the next batch.
  for _ in 0 ..< 100:
    if queued.len == 0 and link.pending == 0:
      return
    let run = queued
    queued = @[]
    for callback in run:
      callback()
    drainPlatformCallbacks()
    link.flush()
  doAssert false, "the mirror and its host did not settle"

proc newPrimary(): tuple[session: SessionViewModel; mock: MockBackendService] =
  let mock = newMockBackendService(autoRespond = true)
  let session = createSessionVM(mock.toBackendService())
  session.initializePanelViewModels()
  (session, mock)

proc moveTo(session: SessionViewModel; ticks: uint64; file: string;
            line: int) =
  ## A stop, written to the store as the backend's `ct/complete-move` writes
  ## it.
  var dbg = session.store.debugger.val
  dbg.rrTicks = ticks
  dbg.location = Location(file: file, line: line)
  dbg.status = dsIdle
  session.store.debugger.val = dbg

proc callLine(i: int; name: string): CallLine =
  CallLine(index: i.int64, name: name, depth: i mod 3,
           rrTicks: uint64(i * 10))

proc requestSpansAnswer(total: int; open = false; rows = 0): JsonNode =
  ## The engine's answer to `ct/load-request-spans` for a completed
  ## recording, as a DAP response: the first `rows` of the `total` requests
  ## that match, and whether the recorder still writes the container
  ## (`open`, which makes the panel keep polling the count).
  var requests = newJArray()
  for i in 1 .. rows:
    requests.add %*{"id": i, "httpMethod": "GET", "url": "/api/" & $i,
                    "statusCode": 200, "durationMs": 2,
                    "startGeid": i * 10, "status": "ok"}
  %*{"type": "response", "command": "ct/load-request-spans",
     "success": true,
     "body": {"requests": requests, "total": total,
              "source": "span-stream", "open": open}}

proc agree(primary, mirror: SessionViewModel): seq[string] =
  ## The keys whose values differ between the two sessions; empty when they
  ## agree on every mirrored signal.
  let p = syncedSignalsOf(primary)
  let m = syncedSignalsOf(mirror)
  for s in p.signals:
    let other = m.find(s.key)
    if other.isNone or other.get.read() != s.read():
      result.add s.key

# ---------------------------------------------------------------------------

suite "the mirrored signals":

  test "every panel ViewModel's signals are mirrored, and only a closure is not":
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      let reg = syncedSignalsOf(session)
      for owner in ["store.", "state.", "calltrace.", "eventLog.", "flow.",
                    "editor.", "timeline.", "debugControls.", "searchResults.",
                    "pointList.", "scratchpad.", "fileTree.",
                    "terminalOutput.", "requestPanel.", "lowLevelCode."]:
        var n = 0
        for k in reg.keys:
          if k.len > owner.len and k[0 ..< owner.len] == owner:
            inc n
        checkpoint owner
        ck n > 0
      # A new signal that cannot be mirrored must be noticed here, not
      # discovered as a webview that disagrees with its primary.
      ck reg.skippedKeys == @["state.lastContextMenu"]
      done()

suite "the publisher":

  test "one reactive change is one batch, at the next revision":
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      var sent: seq[JsonNode]
      let pub = createSyncPublisher(session, "s1",
        proc(msg: JsonNode) = sent.add(msg), manual)
      ck queued.len == 0           # construction publishes nothing
      session.moveTo(10, "main.nim", 3)
      session.stateVM.selectPath("g")
      for callback in queued: callback()
      queued = @[]
      ck sent.len == 1
      ck sent[0]["type"].getStr == "signal-batch"
      ck sent[0]["session"].getStr == "s1"
      ck sent[0]["revision"].getInt == 1
      var keys: seq[string]
      for e in sent[0]["batch"]: keys.add e["key"].getStr
      ck "store.debugger" in keys
      ck "state.selectedPath" in keys
      # Nothing changed: nothing sent.
      pub.flush()
      ck sent.len == 1
      session.moveTo(20, "main.nim", 4)
      pub.flush()
      ck sent.len == 2 and sent[1]["revision"].getInt == 2
      queued = @[]
      pub.dispose()
      done()

  test "a snapshot publishes what is pending first and carries its revision":
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      var sent: seq[JsonNode]
      let pub = createSyncPublisher(session, "s1",
        proc(msg: JsonNode) = sent.add(msg), manual)
      session.moveTo(10, "main.nim", 3)
      let snap = pub.snapshot()
      ck sent.len == 1 and sent[0]["revision"].getInt == 1
      ck snap["type"].getStr == "signal-snapshot"
      ck snap["revision"].getInt == 1
      ck snap["batch"].len == syncedSignalsOf(session).signals.len
      queued = @[]
      pub.dispose()
      done()

suite "the subscriber":

  test "it refuses another session, a stale batch and a lost revision":
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let (mirrorSession, _) = newPrimary()
      var sent: seq[JsonNode]
      let pub = createSyncPublisher(primary, "s1",
        proc(msg: JsonNode) = sent.add(msg), manual)
      let sub = createSyncSubscriber(mirrorSession)
      sub.follow("s1")
      # Before the snapshot, a batch is refused.
      primary.moveTo(10, "a.nim", 1)
      pub.flush()
      ck not sub.onMessage(sent[^1])
      ck sub.onMessage(pub.snapshot())
      ck sub.inStep and sub.revision == 1
      ck mirrorSession.store.debugger.val.rrTicks == 10
      # The next revision applies; the same one again is refused.
      primary.moveTo(20, "a.nim", 2)
      pub.flush()
      let r2 = sent[^1]
      ck sub.onMessage(r2)
      ck not sub.onMessage(r2)
      # Another session's batch is refused even at the right revision.
      var foreign = r2.copy
      foreign["session"] = %"s2"
      foreign["revision"] = %3
      ck not sub.onMessage(foreign)
      # A lost revision puts the subscriber out of step.
      primary.moveTo(30, "a.nim", 3)
      pub.flush()
      primary.moveTo(40, "a.nim", 4)
      pub.flush()
      ck not sub.onMessage(sent[^1])   # revision 4 after 2
      ck not sub.inStep
      ck mirrorSession.store.debugger.val.rrTicks == 20
      queued = @[]
      pub.dispose()
      done()

suite "a primary and its mirror":

  test "they agree after a scripted sequence of moves":
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      link.settle()
      ck mirror.following == "s1"
      ck mirror.subscriber.inStep
      ck agree(primary, mirror.session).len == 0

      primary.moveTo(100, "src/main.nim", 12)
      primary.store.calltrace.lines.val = @[callLine(0, "main"),
                                             callLine(1, "helper")]
      primary.store.calltrace.totalCallsCount.val = 2
      link.settle()
      primary.store.locals.locals.val = @[Variable(name: "x", value: "1",
                                                   typeName: "int")]
      primary.calltraceVM.selectEntry(some(1'i64))
      link.settle()
      primary.moveTo(200, "src/helper.nim", 4)
      primary.store.locals.locals.val = @[Variable(name: "y", value: "2",
                                                   typeName: "int")]
      primary.stateVM.selectPath("w")
      link.settle()

      let differing = agree(primary, mirror.session)
      checkpoint $differing
      ck differing.len == 0
      ck mirror.session.store.debugger.val.rrTicks == 200
      ck mirror.session.store.locals.locals.val[0].name == "y"
      ck mirror.session.calltraceVM.selectedEntry.val == some(1'i64)
      ck mirror.session.stateVM.selectedPath.val == "w"
      mirror.dispose()
      host.dispose()
      done()

  test "an action taken on the mirror runs on the primary":
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      link.settle()

      mirror.relay("state", "addWatch", %*{"expression": actionArg("a + b")})
      link.settle()
      ck primary.stateVM.watchExpressions.val == @["a + b"]
      ck mirror.session.stateVM.watchExpressions.val == @["a + b"]

      mirror.relay("state", "selectPath", %*{"path": actionArg("g")})
      mirror.relay("calltrace", "selectEntry",
                   %*{"lineIndex": actionArg(some(3'i64))})
      link.settle()
      ck primary.stateVM.selectedPath.val == "g"
      ck primary.calltraceVM.selectedEntry.val == some(3'i64)

      # A step reaches the PRIMARY's backend; the mirror's sends nothing
      # anyone answers.
      mock.clearReceivedCommands()
      mirror.relay("debugControls", "stepForward")
      link.settle()
      ck mock.findCommand("next").isSome
      ck host.actionsApplied == 4

      # An action the primary does not know is ignored.
      mirror.relay("nonexistent", "doSomething")
      link.settle()
      ck host.actionsApplied == 4
      ck agree(primary, mirror.session).len == 0
      mirror.dispose()
      host.dispose()
      done()

  test "a mirror's toolbar runs the commands of the host that drives the replay":
    # The page under `ct host`: the server owns the session, the page steps
    # the replay itself. Its toolbar must step through the page's own route,
    # not the defaults over the mirror's inert backend.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a)
      var hostSteps: seq[string]
      let mirror = createMirrorSession(link.b,
        debugCommandsFor = proc(session: SessionViewModel): DebugCommands =
          result = defaultDebugCommands(session.store)
          result.step = proc(actionId: string) = hostSteps.add actionId)
      link.settle()

      mock.clearReceivedCommands()
      mirror.session.debugControlsVM.invokeToolbarStep("next")
      link.settle()
      ck hostSteps == @["next"]
      # It was the page's step, not one relayed to the session's owner.
      ck mock.findCommand("next").isNone
      ck host.actionsApplied == 0
      mirror.dispose()
      host.dispose()
      done()

  test "a watch typed on the mirror reaches the primary's watch list":
    # The page's watch input calls `StateVM.addWatch`, which goes through the
    # collaboration core as a view operation, not through `relay`: this is
    # the route a real page takes, and the one the action relay above does
    # not exercise.
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      link.settle()
      mirror.session.stateVM.addWatch("initial_shield")
      link.settle()
      ck primary.stateVM.watchExpressions.val == @["initial_shield"]
      mirror.dispose()
      host.dispose()
      done()

  test "a selection and a watch made before the mirror's snapshot survive its next view operation":
    # codetracer-pm issues/2026-10-22-a-watch-typed-in-the-browser-never-
    # produces-a-row.md, measured under `ct host`: the page chose the Watches
    # tab and typed a watch while its first snapshot was on the wire. The
    # snapshot carried the primary's view document from BEFORE those
    # operations, and replaced the page's; the batches after it carried the
    # primary's answer as signals, so the pane looked right — but the page's
    # document stayed the old one, and the next view operation on the page
    # projected it: the pane went back to Locals with no watches, and the
    # primary, whose own tab never changed, never sent it again. The second
    # watch then landed in a tab nobody was looking at.
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      # The host's messages to the mirror are HELD, so the test decides
      # when each arrives; the mirror's reach the host at once.
      var held: seq[JsonNode]
      var mirrorEnd: SyncChannel
      let toMirror = newSyncChannel(proc(msg: JsonNode) = held.add msg.copy)
      mirrorEnd = newSyncChannel(proc(msg: JsonNode) =
        toMirror.deliver(msg.copy))
      proc deliverHeld() =
        while held.len > 0 or queued.len > 0:
          let run = queued
          queued = @[]
          for callback in run: callback()
          let msgs = held
          held = @[]
          for msg in msgs: mirrorEnd.deliver(msg)
      let mirror = createMirrorSession(mirrorEnd)
      host.attach(toMirror)
      # `activate` reaches the mirror, which subscribes; its snapshot is
      # held, as it was on the wire.
      while held.len > 0 and held[0]{"type"}.getStr != "signal-snapshot":
        mirrorEnd.deliver(held[0])
        held.delete(0)
      check held.len == 1   # the snapshot, not yet delivered
      let svm = mirror.session.stateVM
      svm.selectPath("w")
      svm.addWatch("initial_shield")
      deliverHeld()
      ck primary.stateVM.selectedPath.val == "w"
      ck primary.stateVM.watchExpressions.val == @["initial_shield"]
      ck svm.selectedPath.val == "w"
      ck svm.watchExpressions.val == @["initial_shield"]
      # Any later view operation on the mirror — here a row expanded.
      svm.toggleExpand("asteroid_masses_positive")
      deliverHeld()
      ck primary.stateVM.expandedPaths.val.contains("asteroid_masses_positive")
      ck svm.selectedPath.val == "w"
      ck svm.watchExpressions.val == @["initial_shield"]
      # And the next watch joins the first, in the tab being looked at.
      svm.addWatch("asteroid_masses_positive[1]")
      deliverHeld()
      ck primary.stateVM.watchExpressions.val ==
         @["initial_shield", "asteroid_masses_positive[1]"]
      ck svm.watchExpressions.val ==
         @["initial_shield", "asteroid_masses_positive[1]"]
      ck svm.selectedPath.val == "w"
      mirror.dispose()
      host.dispose()
      done()

  test "a selection and a watch made before the mirror follows a session reach it":
    # The same report, the other order measured under `ct host`: the page
    # is on screen, and its tab strip and watch input usable, BEFORE the
    # server's session exists (it is made at the replay's first stop) and so
    # before the page follows it. The operations were applied to the page's
    # own document and sent nowhere (`publishLocalViewOp` had no session to
    # name); the snapshot that followed replaced that document, and the
    # Watches tab and the watch were gone — from the page AND from the
    # session, which had never heard of them.
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      link.settle()
      check mirror.following.len == 0   # no session is hosted yet
      let svm = mirror.session.stateVM
      svm.selectPath("w")
      svm.addWatch("initial_shield")
      ck svm.selectedPath.val == "w"   # shown at once, as typed
      host.addPrimary("s1", primary)
      link.settle()
      ck mirror.following == "s1"
      ck primary.stateVM.selectedPath.val == "w"
      ck primary.stateVM.watchExpressions.val == @["initial_shield"]
      ck svm.selectedPath.val == "w"
      ck svm.watchExpressions.val == @["initial_shield"]
      mirror.dispose()
      host.dispose()
      done()

  test "a mirror's view operation is not taken for one the primary already applied":
    # The same report, a third time under `ct host`: the page's click on the
    # Watches tab reached the server's session and was DROPPED as a
    # duplicate. A collaboration core names its operations
    # `<actor>:<sequence>`, and the actor is `local-actor-<storeId>` — a
    # counter of the PROCESS, so the page's first session and the server's
    # first session are both `local-actor-1`, and both number their
    # operations from 1. The server had made a view operation of its own
    # first (the call trace following the stop), and the page's tab, the
    # same `local-actor-1:1`, was refused as already applied. The two cores
    # are given that same actor here, as two processes give it to them.
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      mirror.session.collabCore.localActorId =
        primary.collabCore.localActorId
      link.settle()
      # The primary's own view operation, first.
      primary.stateVM.toggleExpand("asteroid_masses_positive")
      link.settle()
      mirror.session.stateVM.selectPath("w")
      mirror.session.stateVM.addWatch("initial_shield")
      link.settle()
      ck primary.stateVM.selectedPath.val == "w"
      ck primary.stateVM.watchExpressions.val == @["initial_shield"]
      ck mirror.session.stateVM.selectedPath.val == "w"
      ck mirror.session.stateVM.watchExpressions.val == @["initial_shield"]
      mirror.dispose()
      host.dispose()
      done()

  test "a reloaded page's view operations reach the session it left":
    # `hosted_primary`: THE SESSION OUTLIVES CONNECTIONS, and a reloaded page
    # is a new mirror whose collaboration core starts its sequence again —
    # in a new page, with the same `local-actor-1` as the page before it.
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let first = newInMemoryLink()
      host.attach(first.a)
      let before = createMirrorSession(first.b)
      first.settle()
      before.session.stateVM.addWatch("initial_shield")
      first.settle()
      let actor = before.session.collabCore.localActorId
      host.detach(first.a)
      before.dispose()
      let second = newInMemoryLink()
      host.attach(second.a)
      let after = createMirrorSession(second.b)
      after.session.collabCore.localActorId = actor
      second.settle()
      ck after.session.stateVM.watchExpressions.val == @["initial_shield"]
      after.session.stateVM.addWatch("asteroid_masses_positive[1]")
      second.settle()
      ck primary.stateVM.watchExpressions.val ==
         @["initial_shield", "asteroid_masses_positive[1]"]
      ck after.session.stateVM.watchExpressions.val ==
         @["initial_shield", "asteroid_masses_positive[1]"]
      after.dispose()
      host.dispose()
      done()

  test "a watch another mirror added can be removed on this one":
    # Variable-State-Pane.md: watch expressions "add, edit, remove", in every
    # front-end. A removal names the watch's live add tags, which the mirror
    # reads from ITS view document (`liveWatchForExpression`); a document that
    # only a snapshot ever updated had no such watch, and the removal was a
    # silent no-op.
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let linkA = newInMemoryLink()
      host.attach(linkA.a)
      let mirrorA = createMirrorSession(linkA.b)
      linkA.settle()
      let linkB = newInMemoryLink()
      host.attach(linkB.a)
      let mirrorB = createMirrorSession(linkB.b)
      linkB.settle()
      mirrorB.session.stateVM.addWatch("initial_shield")
      linkB.settle()
      linkA.settle()
      ck primary.stateVM.watchExpressions.val == @["initial_shield"]
      ck mirrorA.session.stateVM.watchExpressions.val == @["initial_shield"]
      mirrorA.session.stateVM.removeWatch("initial_shield")
      linkA.settle()
      linkB.settle()
      ck primary.stateVM.watchExpressions.val.len == 0
      ck mirrorA.session.stateVM.watchExpressions.val.len == 0
      ck mirrorB.session.stateVM.watchExpressions.val.len == 0
      mirrorA.dispose()
      mirrorB.dispose()
      host.dispose()
      done()

  test "a viewport set on the mirror reaches the primary":
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      link.settle()

      mirror.setViewport("calltrace", rows = 37, depth = 5, firstRow = 10)
      mirror.setViewport("eventLog", rows = 24)
      link.settle()
      ck primary.calltraceVM.viewportHeight.val == 37
      ck primary.calltraceVM.viewportDepth.val == 5
      ck primary.calltraceVM.scrollPosition.val == 10
      ck primary.eventLogVM.pageSize.val == 24
      # And the primary's answer — its viewport state — is what the mirror
      # then shows.
      ck mirror.session.calltraceVM.viewportHeight.val == 37
      ck mirror.session.eventLogVM.pageSize.val == 24
      mirror.dispose()
      host.dispose()
      done()

  test "a value holding a nil JSON node is mirrored, in the snapshot and in a batch":
    # The flow window's recorded values are `JsonNode`s, nil for a step that
    # recorded none (`FlowValueText.value`). Encoded as the same reference,
    # the nil reached `std/json`'s `$` / `copy` / `==`, which dereference it:
    # the snapshot and every later batch raised, and the mirror kept the last
    # message it had received (under `ct host`, a page with no stop and no
    # watches). The link copies each message as a real transport does, so it
    # meets the nil as the socket did.
    proc windowWith(text: string): FlowLayoutWindow =
      FlowLayoutWindow(tabSize: 4, steps: @[FlowLayoutStep(
        stepCount: 0, line: 3,
        beforeValues: @[FlowValueText(expression: "x", text: text)])])
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      primary.flowVM.layoutWindows.val = @[windowWith("1")]
      check primary.flowVM.layoutWindows.val[0].steps[0].beforeValues[0].value.isNil
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      link.settle()
      # The snapshot.
      let windows = mirror.session.flowVM.layoutWindows.val
      ck windows.len == 1
      if windows.len == 1:
        ck textOf(windows[0].steps[0].beforeValues[0]) == "1"
        let v = windows[0].steps[0].beforeValues[0].value
        ck v.isNil or v.kind == JNull
      # A batch carrying the nil, and a move after it: the session keeps
      # being mirrored.
      primary.flowVM.layoutWindows.val = @[windowWith("2")]
      primary.moveTo(7, "/src/main.nr", 12)
      link.settle()
      ck mirror.session.flowVM.layoutWindows.val.len == 1
      if mirror.session.flowVM.layoutWindows.val.len == 1:
        ck textOf(mirror.session.flowVM.layoutWindows.val[0].steps[0].beforeValues[0]) == "2"
      ck mirror.session.store.debugger.val.location.line == 12
      # Encoding did not write `null` into the primary's own value.
      ck primary.flowVM.layoutWindows.val[0].steps[0].beforeValues[0].value.isNil
      mirror.dispose()
      host.dispose()
      done()

  test "a lost batch is recovered with a new snapshot":
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      # A transport that drops the next batch it carries to the mirror.
      var dropNext = false
      var mirrorEnd: SyncChannel
      let toMirror = newSyncChannel(proc(msg: JsonNode) =
        if dropNext and msg{"type"}.getStr == "signal-batch":
          dropNext = false
          return
        mirrorEnd.deliver(msg.copy))
      var hostEnd = toMirror
      mirrorEnd = newSyncChannel(proc(msg: JsonNode) =
        hostEnd.deliver(msg.copy))
      let mirror = createMirrorSession(mirrorEnd)
      host.attach(toMirror)
      ck mirror.subscriber.inStep
      dropNext = true
      primary.moveTo(10, "a.nim", 1)
      for callback in queued: callback()
      queued = @[]
      primary.moveTo(20, "a.nim", 2)
      for callback in queued: callback()
      queued = @[]
      # Revision 2 arrived after a lost revision 1: refused, a snapshot
      # asked for and applied.
      ck mirror.subscriber.inStep
      ck mirror.session.store.debugger.val.rrTicks == 20
      ck agree(primary, mirror.session).len == 0
      mirror.dispose()
      host.dispose()
      done()

suite "several primaries, one set of mirrors":

  test "switching mirrors the second; the first keeps its position":
    createRoot proc(done: proc()) =
      let (first, _) = newPrimary()
      let (second, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("first", first)
      host.addPrimary("second", second)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      link.settle()
      ck mirror.following == "first"

      first.moveTo(111, "first.nim", 11)
      first.stateVM.selectPath("g")
      second.moveTo(222, "second.nim", 22)
      link.settle()
      ck mirror.session.store.debugger.val.rrTicks == 111

      host.activate("second")
      link.settle()
      ck mirror.following == "second"
      ck mirror.session.store.debugger.val.rrTicks == 222
      ck mirror.session.stateVM.selectedPath.val == ""
      checkpoint $agree(second, mirror.session)
      ck agree(second, mirror.session).len == 0
      # The first session, unwatched, kept its position and its pane state.
      ck first.store.debugger.val.rrTicks == 111
      ck first.stateVM.selectedPath.val == "g"

      # It moves while hidden; the mirror does not show it.
      first.moveTo(333, "first.nim", 33)
      link.settle()
      ck mirror.session.store.debugger.val.rrTicks == 222

      # An action now runs on the session the mirror follows.
      mirror.relay("state", "addWatch", %*{"expression": actionArg("w")})
      link.settle()
      ck second.stateVM.watchExpressions.val == @["w"]
      ck first.stateVM.watchExpressions.val.len == 0

      host.activate("first")
      link.settle()
      ck mirror.session.store.debugger.val.rrTicks == 333
      ck mirror.session.stateVM.selectedPath.val == "g"
      checkpoint $agree(first, mirror.session)
      ck agree(first, mirror.session).len == 0
      mirror.dispose()
      host.dispose()
      done()

  test "a mirror asking for a session the host lacks is told so":
    createRoot proc(done: proc()) =
      let (first, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("first", first)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      link.settle()
      mirror.switchTo("gone")
      link.settle()
      ck mirror.unknownSession == "gone"
      ck not mirror.subscriber.inStep
      mirror.dispose()
      host.dispose()
      done()

suite "mirrors pinned each to its own primary (a ct host client each)":
  # `CLI/ct/host.md`, "Sessions are isolated": every `ct host` client has a
  # session of its own on the server's one host, and its page follows that
  # session only (`sync_host.attach(…, follow)`, `hosted_primary`).

  proc settleBoth(a, b: InMemoryLink) =
    for _ in 0 ..< 10:
      a.settle()
      b.settle()

  test "each follows its own; a move of one is not shown to the other":
    createRoot proc(done: proc()) =
      let (first, _) = newPrimary()
      let (second, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("first", first)
      host.addPrimary("second", second)
      let linkA = newInMemoryLink()
      let linkB = newInMemoryLink()
      host.attach(linkA.a, follow = "first")
      host.attach(linkB.a, follow = "second")
      let a = createMirrorSession(linkA.b)
      let b = createMirrorSession(linkB.b)
      settleBoth(linkA, linkB)
      ck a.following == "first"
      ck b.following == "second"

      first.moveTo(111, "first.nim", 11)
      second.moveTo(222, "second.nim", 22)
      settleBoth(linkA, linkB)
      ck a.session.store.debugger.val.rrTicks == 111
      ck b.session.store.debugger.val.rrTicks == 222

      first.moveTo(333, "first.nim", 33)
      settleBoth(linkA, linkB)
      ck a.session.store.debugger.val.rrTicks == 333
      ck b.session.store.debugger.val.rrTicks == 222

      # The host's active session is not theirs to follow.
      host.activate("second")
      settleBoth(linkA, linkB)
      ck a.following == "first"
      ck a.session.store.debugger.val.rrTicks == 333
      a.dispose()
      b.dispose()
      host.dispose()
      done()

  test "a pinned mirror can neither subscribe to nor act on another's session":
    createRoot proc(done: proc()) =
      let (first, _) = newPrimary()
      let (second, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("first", first)
      host.addPrimary("second", second)
      let linkB = newInMemoryLink()
      host.attach(linkB.a, follow = "second")
      let b = createMirrorSession(linkB.b)
      linkB.settle()
      first.moveTo(111, "first.nim", 11)
      linkB.settle()

      b.switchTo("first")
      linkB.settle()
      ck b.unknownSession == "first"
      ck b.session.store.debugger.val.rrTicks != 111

      linkB.b.send(serializeAction("state", "addWatch",
        %*{"expression": actionArg("w")}, "first"))
      linkB.settle()
      ck first.stateVM.watchExpressions.val.len == 0
      b.dispose()
      host.dispose()
      done()

  test "a mirror pinned before its session is hosted follows it once it is":
    createRoot proc(done: proc()) =
      let (first, _) = newPrimary()
      let (second, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("first", first)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "second")
      let mirror = createMirrorSession(link.b)
      link.settle()
      # Not the active session in its place: nothing until its own exists.
      ck mirror.following == ""
      second.moveTo(222, "second.nim", 22)
      host.addPrimary("second", second)
      link.settle()
      ck mirror.following == "second"
      ck mirror.session.store.debugger.val.rrTicks == 222
      mirror.dispose()
      host.dispose()
      done()

suite "a mirror whose panels act on the primary (a VS Code webview)":

  test "a view's call on the mirror's ViewModel runs on the primary":
    # The views call the ViewModels as anywhere; with `relayActions` the
    # mirror's ViewModels hand those calls to the primary
    # (Shared-DOM-Front-Ends D6), which runs them on its own backend.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b, relayActions = true)
      link.settle()
      primary.store.calltrace.lines.val = @[callLine(0, "main"),
                                             callLine(1, "helper")]
      primary.store.calltrace.totalCallsCount.val = 2
      link.settle()

      # An `Option` argument.
      mirror.session.calltraceVM.selectEntry(some(1'i64))
      # An enum argument.
      mirror.session.stateVM.selectPath("g")
      link.settle()
      ck primary.calltraceVM.selectedEntry.val == some(1'i64)
      ck mirror.session.calltraceVM.selectedEntry.val == some(1'i64)
      ck primary.stateVM.selectedPath.val == "g"
      ck mirror.session.stateVM.selectedPath.val == "g"

      # An action that asks the backend: the PRIMARY's backend is asked.
      mock.clearReceivedCommands()
      mirror.session.calltraceVM.doubleClickEntry(1)
      link.settle()
      ck mock.findCommand("ct/calltrace-jump").isSome

      # A clearing `Option`.
      mirror.session.calltraceVM.selectEntry(none(int64))
      link.settle()
      ck primary.calltraceVM.selectedEntry.val.isNone

      # The size the mirror's view measured reaches the primary's ViewModel,
      # and the mirror keeps it too.
      mirror.session.eventLogVM.setViewport(Viewport(rows: 17))
      link.settle()
      ck primary.eventLogVM.viewport.val.rows == 17
      ck mirror.session.eventLogVM.viewport.val.rows == 17
      mirror.dispose()
      host.dispose()
      done()

  test "without relayActions a mirror's ViewModel acts on its own":
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      link.settle()
      ck mirror.session.calltraceVM.actionSink.isNil
      ck mirror.session.stateVM.actionSink.isNil
      mirror.dispose()
      host.dispose()
      done()

  test "the State panel shows the host's Origin Chain, and its hops are sought there":
    # VS Code's host asks for the chain (`vscode_host.showValueOrigin`) on its
    # own session's OriginChainVM; the State webview draws the side panel from
    # its mirror. Without `originChain` the mirror had no OriginChainVM, the
    # registry did not carry it, and the panel never showed a chain. A hop
    # clicked in the mirror's panel is sought on the host's connection: the
    # mirror's own backend is inert.
    proc hop(line: int; ticks: uint64; step: int64): OriginHop =
      OriginHop(kind: okTrivialCopy, targetExpr: "c", sourceExpr: "b",
                location: OriginLocation(path: "main.py", line: line,
                                         rrTicks: ticks),
                stepId: step, confidence: 1.0)
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      primary.attachOriginChainVM(createOriginChainVM(primary.store))
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a)
      # CONTROL: a mirror that is not asked to show the chain has none.
      let plainLink = newInMemoryLink()
      host.attach(plainLink.a)
      let plain = createMirrorSession(plainLink.b, relayActions = true)
      ck plain.session.originChainVM.isNil
      let mirror = createMirrorSession(link.b, relayActions = true,
                                       originChain = true)
      link.settle()
      plainLink.settle()
      let origin = mirror.session.originChainVM
      ck not origin.isNil

      primary.originChainVM.activeChain.val = some(OriginChain(
        queryVariable: "c",
        hops: @[hop(11, 110, 7), hop(10, 100, 5), hop(9, 90, 3)],
        terminator: Terminator(expression: "10")))
      primary.originChainVM.sidePanelOpen.val = true
      link.settle()
      ck origin.sidePanelOpen.val
      ck origin.activeChain.val.isSome
      if origin.activeChain.val.isSome:
        let chain = origin.activeChain.val.get
        ck chain.hops.len == 3
        ck chain.terminator.expression == "10"
        mock.clearReceivedCommands()
        origin.onSeekToHop(chain.hops[1])
        link.settle()
        let jump = mock.findCommand("ct/history-jump")
        ck jump.isSome
        if jump.isSome:
          ck jump.get.args["rrTicks"].getInt == 100
          ck jump.get.args["line"].getInt == 10

      # A hop the primary's chain does not hold is not sought.
      mock.clearReceivedCommands()
      origin.onSeekToHop(hop(4, 40, 99))
      link.settle()
      ck mock.findCommand("ct/history-jump").isNone

      # "Continue tracing" in the mirror's side panel and under a mirrored
      # State row: the primary goes on with the chain, over its connection.
      var primaryContinued: seq[string] = @[]
      primary.stateVM.onContinueOriginChainProc = proc(expression: string) =
        primaryContinued.add expression
      mirror.session.stateVM.continueOriginChain("c")
      link.settle()
      ck primaryContinued == @["c"]
      var cut = primary.originChainVM.activeChain.val.get
      cut.truncated = true
      cut.continuationToken = some("next")
      primary.originChainVM.activeChain.val = some(cut)
      link.settle()
      mock.clearReceivedCommands()
      origin.continueActiveChain()
      link.settle()
      ck mock.findCommand("ct/originChain").isSome

      # An Event Log boundary chip clicked in the mirror: its counterpart is
      # looked up on the primary's connection (the mirror's is inert).
      let marker = MarkerEventRow(eventIndex: 3, markerId: 1,
                                  boundaryId: "account-balance",
                                  keyValue: "req-0001", stepId: 17)
      primary.eventLogVM.markerRows.val = @[marker]
      link.settle()
      mock.clearReceivedCommands()
      mirror.session.eventLogVM.jumpToCounterpartOf(marker)
      link.settle()
      drainPlatformCallbacks()
      ck mock.findCommand("ct/pairIndexLookup").isSome
      plain.dispose()
      mirror.dispose()
      host.dispose()
      done()

suite "a ct host page's mirror (Shared-DOM-Front-Ends D2)":
  # `ct host`: the server owns the client's session and the page mirrors it,
  # relaying its panels' actions with `action_relay` exactly as a VS Code
  # webview does — while its toolbar still steps the replay the page drives.
  # The page measures its panes; the server's session has no screen, so
  # nothing loads for a pane until the page's measurement reaches it
  # (Viewport-Driven-Loading V3). That never happened: the page's mirror
  # relayed nothing, the call trace stayed empty in the browser, and a click
  # on a call went to the mirror's inert backend.

  test "the call trace the page measured loads on the server's session":
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      var hostSteps: seq[string]
      let mirror = createHostedPageMirror(link.b,
        debugCommandsFor = proc(session: SessionViewModel): DebugCommands =
          result = defaultDebugCommands(session.store)
          result.step = proc(actionId: string) = hostSteps.add actionId)
      link.settle()
      primary.moveTo(100, "main.c", 69)
      link.settle()

      mock.clearReceivedCommands()
      mirror.session.calltraceVM.setViewport(
        Viewport(rows: 17, cols: 87, firstRow: 0))
      link.settle()
      drainPlatformCallbacks()
      ck primary.calltraceVM.viewport.val.rows == 17
      ck mock.findCommand("ct/load-calltrace-section").isSome

      # A click on a call jumps on the server's session, over its backend.
      primary.store.calltrace.lines.val = @[callLine(0, "main"),
                                             callLine(1, "helper")]
      primary.store.calltrace.totalCallsCount.val = 2
      link.settle()
      mock.clearReceivedCommands()
      mirror.session.calltraceVM.doubleClickEntry(0)
      link.settle()
      ck mock.findCommand("ct/calltrace-jump").isSome

      # The toolbar is still the page's: a step is not relayed.
      mock.clearReceivedCommands()
      mirror.session.debugControlsVM.invokeToolbarStep("next")
      link.settle()
      ck hostSteps == @["next"]
      ck mock.findCommand("next").isNone
      mirror.dispose()
      host.dispose()
      done()

  test "the actions that reach the page's own callbacks stay on the page":
    # The file tree opens a file in the PAGE's editor and loads a folder
    # through the page (`onOpenFile`, `onFolderExpanded`, installed by
    # `ui/filesystem`); the terminal output saves the page's view choice
    # (`onViewChosen`). The server's session has none of these callbacks, so
    # relayed there they would do nothing: the Files pane stayed on
    # "Loading..." in the browser when every panel action was relayed.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      var opened, expanded: seq[string]
      var chosen = 0
      mirror.session.fileTreeVM.onOpenFile = proc(path: string) =
        opened.add path
      mirror.session.fileTreeVM.onFolderExpanded = proc(path: string) =
        expanded.add path
      mirror.session.terminalOutputVM.onViewChosen =
        proc(memory: Table[string, TerminalView]) = inc chosen
      mirror.session.terminalOutputVM.setRecordingKey("rec",
        initTable[string, TerminalView]())

      let before = host.actionsApplied
      mock.clearReceivedCommands()
      mirror.session.fileTreeVM.openFile("/src/main.c")
      mirror.session.fileTreeVM.expandPath("/src")
      mirror.session.terminalOutputVM.setView(tvLines)
      link.settle()
      ck opened == @["/src/main.c"]
      ck expanded == @["/src"]
      ck chosen == 1
      ck host.actionsApplied == before
      ck "/src" notin primary.fileTreeVM.expandedPaths.val
      mirror.dispose()
      host.dispose()
      done()

  test "the request panel's filters and selection are the server's; its row activation is the page's":
    # The request panel's window is loaded by the server's session from the
    # viewport the page relays (Shared-DOM-Front-Ends Q8), so a filter set on
    # the page alone would filter rows the page does not load: the filters
    # and the selection are relayed. Activating a row stays on the page,
    # which installs `openExternalTrace` for a request recorded elsewhere.
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      # A live session's tail, so the rows are the store's and not a window
      # the mock would answer empty; they reach the page as the server's.
      var live = primary.store.session.val
      live.debugSessionMode = liveMcr
      primary.store.session.val = live
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      mirror.session.requestPanelVM.setViewport(Viewport(rows: 9))
      mirror.session.requestPanelVM.setFilterMethod("POST")
      mirror.session.requestPanelVM.setSearchText("api")
      link.settle()
      ck primary.requestPanelVM.viewport.val.rows == 9
      ck primary.requestPanelVM.filterMethod.val == "POST"
      ck primary.requestPanelVM.searchText.val == "api"
      ck mirror.session.requestPanelVM.filterMethod.val == "POST"
      let before = host.actionsApplied
      var opened: seq[string]
      mirror.session.requestPanelVM.openExternalTrace =
        proc(path: string; startGeid: int64) = opened.add path
      primary.store.requestSpans.requests.val = @[RequestRecord(
        id: 1, httpMethod: "POST", url: "/api", startGeid: 10,
        externalTracePath: "/other/trace")]
      link.settle()
      ck mirror.session.requestPanelVM.filteredRequests.val.len == 1
      mirror.session.requestPanelVM.jumpToHandler(0)
      link.settle()
      ck host.actionsApplied == before
      ck opened == @["/other/trace"]
      mirror.dispose()
      host.dispose()
      done()

  test "a completed recording's request count reaches the page from the server's session":
    # The request panel's count (`recordedCount`) and its auto-reveal read
    # `recordedTotal`, which the first poll of a completed recording fills
    # (`ReplayDataStore.requestRequestSpansSince`: one `limit: 1` page). A
    # `ct host` page polled (`ui/request_panel.pollRequestSpans`) on its
    # mirror's store, whose backend is inert, so the poll never settled, and
    # the server's session never polled at all: the count stayed unknown.
    # The poll is relayed: the server's session asks over its own
    # connection, and the count reaches the page with its next batch.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      let page = mirror.session.store
      # The page measures its list, and the server's session loads the
      # window of matching rows; the recording's count is not known yet.
      mock.expect("ct/load-request-spans",
                  requestSpansAnswer(total = 3, rows = 3))
      mirror.session.requestPanelVM.setViewport(Viewport(rows: 9))
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      ck mirror.session.requestPanelVM.matchingCount == 3
      ck page.requestSpans.recordedTotal.val == -1

      # THE PAGE'S POLL, as its timer makes it.
      mock.expect("ct/load-request-spans",
                  requestSpansAnswer(total = 3, rows = 1))
      mock.clearReceivedCommands()
      page.requestRequestSpansSince()
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      let asked = mock.findCommand("ct/load-request-spans")
      ck asked.isSome
      if asked.isSome:
        ck asked.get.args{"limit"}.getInt(0) == 1
      ck primary.store.requestSpans.recordedTotal.val == 3
      ck page.requestSpans.recordedTotal.val == 3
      ck page.requestSpans.recordedTotal.val ==
        primary.store.requestSpans.recordedTotal.val
      ck mirror.session.requestPanelVM.recordedCount == 3

      # A completed recording is asked once: the page's next poll asks the
      # replay nothing more, and the count stays.
      mock.clearReceivedCommands()
      page.requestRequestSpansSince()
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      ck mock.findCommand("ct/load-request-spans").isNone
      ck page.requestSpans.recordedTotal.val == 3
      mirror.dispose()
      host.dispose()
      done()

  test "a followed container's request count keeps reaching the page":
    # A container the recorder still writes answers `open: true`, and the
    # panel polls its count at the poll interval until an answer is closed.
    # Each of the page's polls is asked by the server's session.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      let page = mirror.session.store
      mock.expect("ct/load-request-spans",
                  requestSpansAnswer(total = 3, open = true))
      page.requestRequestSpansSince()
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      ck primary.store.requestSpans.recordedTotal.val == 3
      ck page.requestSpans.recordedTotal.val == 3

      # Still open: the next poll asks again, and the new count shows.
      mock.expect("ct/load-request-spans",
                  requestSpansAnswer(total = 5, open = false))
      mock.clearReceivedCommands()
      page.requestRequestSpansSince()
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      ck mock.findCommand("ct/load-request-spans").isSome
      ck primary.store.requestSpans.recordedTotal.val == 5
      ck page.requestSpans.recordedTotal.val == 5

      # Closed: the polls stop asking.
      mock.clearReceivedCommands()
      page.requestRequestSpansSince()
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      ck mock.findCommand("ct/load-request-spans").isNone
      ck page.requestSpans.recordedTotal.val == 5
      mirror.dispose()
      host.dispose()
      done()

  test "a live session's request tail is not polled for the page":
    # What is relayed is a completed recording's count. A live session's
    # tail (`ct/load-request-spans-since`) is not polled by the server's
    # session on a page's behalf: the page does not hand its poll on, and a
    # poll it sent before it knew the session was live is refused.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      var live = primary.store.session.val
      live.debugSessionMode = liveMcr
      primary.store.session.val = live
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      let page = mirror.session.store
      ck page.session.val.debugSessionMode == liveMcr
      mock.clearReceivedCommands()
      let queued = link.pending
      page.requestRequestSpansSince()
      ck link.pending == queued
      let applied = host.actionsApplied
      mirror.relay("requestSpans", "poll")
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      ck host.actionsApplied == applied
      ck mock.findCommand("ct/load-request-spans-since").isNone
      ck mock.findCommand("ct/load-request-spans").isNone
      mirror.dispose()
      host.dispose()
      done()

  test "a jump from a pane on the page goes through the page's connection":
    # A `ct host` page drives the replay it launched: its toolbar steps over
    # the page's own connection and the server's session follows. A pane
    # whose actions stay on the page (Pixel History, the frame strip, the
    # event log) jumps through its store, and the mirror's store is over an
    # inert backend — so the jump has to take the page's connection
    # (`navigationBackend`, set by `ui_js`), or it is never sent: a Pixel
    # History entry click sent no `ct/seek-to-geid` (codetracer-pm
    # issues/2026-10-22-pixel-history-entry-click-sends-no-seek-to-geid.md).
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      let page = newMockBackendService(autoRespond = true)
      let history = createPixelHistoryVM(nil, mirror.session.store)
      history.entries.val = @[VisualReplayPixelHistoryEntry(geid: 210),
                              VisualReplayPixelHistoryEntry(geid: 220)]

      # CONTROL: without the page's connection the jump goes nowhere — what
      # the page did before, and what makes the check below about the field.
      mock.clearReceivedCommands()
      history.selectEntry(1)
      link.settle()
      ck page.findCommand("ct/seek-to-geid").isNone
      ck mock.findCommand("ct/seek-to-geid").isNone

      mirror.session.store.navigationBackend = page.toBackendService()
      history.selectEntry(1)
      link.settle()
      let sent = page.findCommand("ct/seek-to-geid")
      ck sent.isSome
      if sent.isSome:
        ck sent.get.args["geid"].getInt == 220
      ck mock.findCommand("ct/seek-to-geid").isNone
      mirror.dispose()
      host.dispose()
      done()

  test "a value history opened on the page is loaded by the server's session":
    # The state pane's "Toggle history value" opens a variable's history,
    # the answer to `ct/load-history` at the current stop. A `ct host` page's
    # ViewModel sent that request through its mirror's inert backend, where
    # it waited forever: the row opened empty and no request reached the
    # replay (codetracer-pm
    # issues/2026-11-12-a-ct-host-page-never-shows-a-variables-value-history.md).
    # The toggle is relayed, and the server's session — a `DebuggerSession`,
    # as `hosted_primary` makes it — loads the history over its own backend.
    # The primary is the SDK's session (not `newPrimary`'s bare one) because
    # its loader is the SDK's (`debugger_session.markReady`).
    createRoot proc(done: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let debugger = newDebuggerSession(mock.toBackendService())
      debugger.attach(localFolderTrace("/trace"))
      let primary = debugger.session
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      primary.moveTo(120, "shield.nr", 9)
      link.settle()
      drainPlatformCallbacks()
      link.settle()

      mock.expect("ct/load-history", %*{
        "type": "response", "command": "ct/load-history", "success": true,
        "body": {"expression": "damage", "total": 2, "start": 0, "results": [
          {"location": {"path": "shield.nr", "line": 9, "rrTicks": 100},
           "value": {"kind": 7, "i": "0", "typ": {"kind": 7,
                                                   "langType": "u32"}}},
          {"location": {"path": "shield.nr", "line": 9, "rrTicks": 110},
           "value": {"kind": 7, "i": "4026", "typ": {"kind": 7,
                                                      "langType": "u32"}}}]}})
      mock.clearReceivedCommands()
      mirror.session.stateVM.toggleHistory("damage")
      link.settle()
      drainPlatformCallbacks()
      link.settle()

      let sent = mock.findCommand("ct/load-history")
      ck sent.isSome
      if sent.isSome:
        ck sent.get.args["expression"].getStr == "damage"
        ck sent.get.args["location"]["rrTicks"].getInt == 120
      # The page shows the row open, with the server's history in it.
      ck "damage" in mirror.session.stateVM.expandedHistories.val
      let histories = mirror.session.stateVM.valueHistory.val
      ck histories.hasKey("damage")
      if histories.hasKey("damage"):
        ck histories["damage"].len == 2
        ck histories["damage"].len == 2 and
          histories["damage"][1].locationTicks == 110
      ck primary.stateVM.valueHistory.val.hasKey("damage")
      mirror.dispose()
      host.dispose()
      debugger.dispose()
      done()

  test "a breakpoint set on the page is sent to the replay by the server's session":
    # A press on a line's glyph cell holds the breakpoint on the page at once
    # (`sdk/breakpoints.requestBreakpoints`), and the replay must receive it,
    # or Continue runs past it. A `ct host` page sent `setBreakpoints` through
    # its mirror's inert backend, where it waited forever: the gutter showed
    # the breakpoint and the replay never had it.
    # The change is relayed, and the server's session sends the file's set
    # over its own connection and holds the rows the engine verified.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      primary.moveTo(100, "src/main.nr", 38)
      link.settle()
      let page = mirror.session.store
      # The page's own connection, as `ui_js` sets it: a breakpoint must not
      # take it, because the rows are the server's session's.
      let pageConnection = newMockBackendService(autoRespond = true)
      page.navigationBackend = pageConnection.toBackendService()

      # SET: shown on the page at once, then sent by the server's session.
      mock.expect("setBreakpoints", %*{
        "type": "response", "command": "setBreakpoints", "success": true,
        "body": {"breakpoints": [{"verified": true, "line": 18}]}})
      mock.clearReceivedCommands()
      page.toggleBreakpoint("src/shield.nr", 18)
      ck page.breakpointAt("src/shield.nr", 18).isSome
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      let sent = mock.findCommand("setBreakpoints")
      ck sent.isSome
      if sent.isSome:
        ck sent.get.args["source"]["path"].getStr == "src/shield.nr"
        ck sent.get.args["lines"] == %*[18]
      ck pageConnection.findCommand("setBreakpoints").isNone
      ck primary.store.breakpointAt("src/shield.nr", 18).isSome
      ck page.breakpointAt("src/shield.nr", 18).isSome
      var resolutions: seq[string]
      for r in page.pointList.rows.val:
        if r.kind == PointKindBreakpoint: resolutions.add r.resolution
      ck resolutions == @["verified"]

      # DISABLE: the row stays, dimmed; the replay is sent the set without it.
      mock.expect("setBreakpoints", %*{
        "type": "response", "command": "setBreakpoints", "success": true,
        "body": {"breakpoints": []}})
      mock.clearReceivedCommands()
      ck page.setBreakpointEnabled("src/shield.nr", 18, false)
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      let disarmed = mock.findCommand("setBreakpoints")
      ck disarmed.isSome
      if disarmed.isSome:
        ck disarmed.get.args["lines"] == newJArray()
      ck page.breakpointAt("src/shield.nr", 18).isSome and
        not page.breakpointAt("src/shield.nr", 18).get.enabled
      ck primary.store.breakpointAt("src/shield.nr", 18).isSome and
        not primary.store.breakpointAt("src/shield.nr", 18).get.enabled

      # CLEAR: gone from the replay, the server's rows and the page's.
      mock.expect("setBreakpoints", %*{
        "type": "response", "command": "setBreakpoints", "success": true,
        "body": {"breakpoints": []}})
      mock.clearReceivedCommands()
      page.clearBreakpoints("src/shield.nr")
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      ck mock.findCommand("setBreakpoints").isSome
      ck primary.store.breakpointAt("src/shield.nr", 18).isNone
      ck page.breakpointAt("src/shield.nr", 18).isNone
      ck pageConnection.findCommand("setBreakpoints").isNone
      mirror.dispose()
      host.dispose()
      done()

  test "a breakpoint set on the page before the server's session exists reaches it":
    # The page shows the trace, and its gutter takes a click, before the
    # replay's first stop makes the server's session. The change is held and
    # sent once the page follows that session; sent before, no session would
    # have run it, and the snapshot answering the page's subscription would
    # have replaced the row the page held.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      ck mirror.following == ""
      mirror.session.store.toggleBreakpoint("src/shield.nr", 6)
      link.settle()

      mock.expect("setBreakpoints", %*{
        "type": "response", "command": "setBreakpoints", "success": true,
        "body": {"breakpoints": [{"verified": true, "line": 6}]}})
      mock.clearReceivedCommands()
      primary.moveTo(100, "src/main.nr", 38)
      host.addPrimary("ct-host/replay-0", primary)
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      ck mirror.following == "ct-host/replay-0"
      ck mock.findCommand("setBreakpoints").isSome
      ck primary.store.breakpointAt("src/shield.nr", 6).isSome
      ck mirror.session.store.breakpointAt("src/shield.nr", 6).isSome
      mirror.dispose()
      host.dispose()
      done()

  test "a collection's next elements asked on the page are loaded by the server's session":
    # "Load More" under a collection the locals budget cut short asks for its
    # next elements (`ct/load-value-elements`) and appends them to the row.
    # The locals are the server's session's, and a `ct host` page asked
    # through its mirror's inert backend: nothing was loaded. Relayed, the
    # server's session asks its replay and the longer row reaches the page.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      primary.moveTo(100, "src/main.nr", 38)
      primary.store.locals.locals.val = @[Variable(
        name: "ships", value: "[..]", typeName: "[u32; 4]", hasChildren: true,
        children: @[Variable(name: "[0]", value: "1"),
                    Variable(name: "[1]", value: "2")],
        moreElements: true, elementsTotal: 4)]
      link.settle()
      ck mirror.session.store.locals.locals.val.len == 1

      mock.expect("ct/load-value-elements", %*{
        "type": "response", "command": "ct/load-value-elements",
        "success": true,
        "body": {"startIndex": 2, "more": false, "elements": [
          {"kind": 7, "i": "3", "typ": {"kind": 7, "langType": "u32"}},
          {"kind": 7, "i": "4", "typ": {"kind": 7, "langType": "u32"}}]}})
      mock.clearReceivedCommands()
      mirror.session.stateVM.loadMore("ships")
      link.settle()
      drainPlatformCallbacks()
      link.settle()
      let sent = mock.findCommand("ct/load-value-elements")
      ck sent.isSome
      if sent.isSome:
        ck sent.get.args["expression"].getStr == "ships"
        ck sent.get.args["startIndex"].getInt == 2
      let rows = mirror.session.store.locals.locals.val
      ck rows.len == 1 and rows[0].children.len == 4
      ck rows.len == 1 and not rows[0].moreElements
      mirror.dispose()
      host.dispose()
      done()

  test "the page's own panes ask over the page's connection":
    # The step list, the origin chain and the event log's counterpart chip
    # run on the page, with state the server's session does not have (the
    # step list's rows come over the page's IPC; the origin chain and the
    # counterparts are kept where they were asked). Their requests went
    # through the mirror's inert backend and were never sent. They take the
    # page's connection (`ReplayDataStore.directBackend`).
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      primary.moveTo(100, "src/main.nr", 38)
      link.settle()
      let page = newMockBackendService(autoRespond = true)
      let origin = createOriginChainVM(mirror.session.store)
      let marker = MarkerEventRow(boundaryId: "http", keyValue: "req-7",
                                  stepId: 40)
      let row = StepLine(kind: slkLine, delta: 2, location: StepLineLocation(
        path: "src/shield.nr", line: 6, rrTicks: 140))

      proc act() =
        mirror.session.stepListVM.jumpToStepLine(row)
        origin.onShowOrigin("damage", Location(file: "src/shield.nr", line: 9))
        mirror.session.eventLogVM.jumpToCounterpartOf(marker)
        link.settle()
        drainPlatformCallbacks()
        link.settle()

      # CONTROL: without the page's connection none of them is sent anywhere.
      mock.clearReceivedCommands()
      act()
      for command in ["ct/goto-ticks", "ct/originChain", "ct/pairIndexLookup"]:
        ck page.findCommand(command).isNone
        ck mock.findCommand(command).isNone

      mirror.session.store.navigationBackend = page.toBackendService()
      page.expect("ct/pairIndexLookup", %*{"counterparts": [
        {"boundaryId": "http", "keyValue": "req-7", "stepId": 90,
         "recordingId": "be"}]})
      act()
      let jumps = page.receivedCommands.filterIt(it.command == "ct/goto-ticks")
      ck jumps.len == 2
      if jumps.len == 2:
        ck jumps[0].args["ticks"].getInt == 140
        ck jumps[1].args["ticks"].getInt == 90
      ck page.findCommand("ct/originChain").isSome
      ck page.findCommand("ct/pairIndexLookup").isSome
      for command in ["ct/goto-ticks", "ct/originChain", "ct/pairIndexLookup"]:
        ck mock.findCommand(command).isNone
      mirror.dispose()
      host.dispose()
      done()

  test "the low-level code the page shows is loaded over the page's connection":
    # View Disassembly in the browser read "No low-level code at this
    # position." while the desktop showed the stop's machine code. The Low
    # Level Code pane is the page's (`HostedPageOwnedSignals`): the page
    # shows it and paints a generated C listing into it. The stop
    # loader that asks for its listing is the server's session's, which
    # never sees the pane shown, and the page's mirror asked nothing. A
    # loader of the page's own (`MirrorSession.useDirectBackend`) asks at
    # each stop the server's batches bring, over the page's connection.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("ct-host/replay-0", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      let page = newMockBackendService(autoRespond = true)
      let vm = mirror.session.lowLevelCodeVM
      vm.setShown(true)
      proc listing(name: string): JsonNode =
        %*{"type": "response", "command": "ct/load-asm-function",
           "success": true,
           "body": {"address": 4096, "error": "", "instructions": [
             {"name": name, "args": "rax, rbx", "other": "",
              "offset": 4096, "highLevelPath": "/src/main.nim",
              "highLevelLine": 7}]}}
      # A Nim stop: its machine code is the generated C function's.
      primary.store.stop.val = StopLocation(path: "/src/main.nim", line: 7,
        functionName: "main", key: "main-0",
        cPath: "/cache/@mmain.nim.c", cLine: 243,
        cFunctionName: "NimMainModule", cKey: "c-0")
      primary.moveTo(100, "/src/main.nim", 7)
      link.settle()
      drainPlatformCallbacks()
      ck mirror.session.store.stop.val.cPath == "/cache/@mmain.nim.c"

      # CONTROL: without the page's connection nothing asks — what the page
      # did before, on either side.
      ck page.findCommand("ct/load-asm-function").isNone
      ck mock.findCommand("ct/load-asm-function").isNone
      ck vm.instructions.val.len == 0

      page.expect("ct/load-asm-function", listing("mov"))
      mirror.useDirectBackend(page.toBackendService())
      drainPlatformCallbacks()
      let sent = page.findCommand("ct/load-asm-function")
      ck sent.isSome
      if sent.isSome:
        ck sent.get.args["path"].getStr == "/cache/@mmain.nim.c"
        ck sent.get.args["name"].getStr == "NimMainModule"
      ck mock.findCommand("ct/load-asm-function").isNone
      ck vm.instructions.val.len == 1 and vm.instructions.val[0].name == "mov"
      ck vm.address.val == 4096

      # View Generated C Source paints a listing at the stop, and the loader
      # leaves it alone; View Disassembly clears it (`showDisassembly`), and
      # the machine code is asked for again at the same stop.
      page.clearReceivedCommands()
      discard vm.showGeneratedListing(@[LowLevelInstruction(name: "int x;")],
        @[], ArtefactSupport(), "/src/main.nim", 7, "")
      drainPlatformCallbacks()
      ck vm.generatedAtStop.val.len > 0
      ck page.findCommand("ct/load-asm-function").isNone
      page.expect("ct/load-asm-function", listing("lea"))
      vm.clearInstructions()
      drainPlatformCallbacks()
      ck page.findCommand("ct/load-asm-function").isSome
      ck vm.instructions.val.len == 1 and vm.instructions.val[0].name == "lea"

      # The next stop is loaded over the page's connection too.
      page.clearReceivedCommands()
      page.expect("ct/load-asm-function", listing("ret"))
      primary.moveTo(200, "/src/main.nim", 9)
      link.settle()
      drainPlatformCallbacks()
      ck page.findCommand("ct/load-asm-function").isSome
      ck vm.instructions.val.len == 1 and vm.instructions.val[0].name == "ret"
      ck mock.findCommand("ct/load-asm-function").isNone

      # The server's session holds an empty listing for a pane nobody shows
      # there; neither its batches nor a fresh snapshot replace the page's.
      primary.lowLevelCodeVM.errorMessage.val = "the server's"
      link.settle()
      mirror.switchTo("ct-host/replay-0")
      link.settle()
      ck mirror.subscriber.inStep
      ck vm.errorMessage.val == ""
      ck vm.instructions.val.len == 1 and vm.instructions.val[0].name == "ret"
      ck vm.shown.val
      mirror.dispose()
      host.dispose()
      done()

  test "a pane measured before the server's session exists loads once it does":
    # The page mounts and measures its panes as soon as the trace is shown;
    # the server hosts the client's session only on the replay's first stop
    # (`hosted_primary`). A report sent before then names no hosted session
    # and is dropped, and a pane that is not resized never reports again.
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      link.settle()
      ck mirror.following == ""
      mirror.session.calltraceVM.setViewport(
        Viewport(rows: 17, cols: 87, firstRow: 0))
      mirror.session.eventLogVM.setViewport(Viewport(rows: 12))
      link.settle()
      drainPlatformCallbacks()

      mock.clearReceivedCommands()
      primary.moveTo(100, "main.c", 69)
      host.addPrimary("ct-host/replay-0", primary)
      link.settle()
      drainPlatformCallbacks()
      ck mirror.following == "ct-host/replay-0"
      ck primary.calltraceVM.viewport.val.rows == 17
      ck primary.calltraceVM.viewport.val.cols == 87
      ck primary.eventLogVM.viewport.val.rows == 12
      ck mock.findCommand("ct/load-calltrace-section").isSome
      mirror.dispose()
      host.dispose()
      done()

  test "the page's file tree is the page's: the server's session does not replace it":
    # A `ct host` page loads its Files pane itself, over its own IPC to the
    # index (`ui/filesystem.syncLegacyFilesystemIntoVM`); the server's
    # session never loads a tree and keeps its initial "Loading..." state.
    # Applying the server's file-tree signals put the page's pane back on
    # "Loading..." for good at the first snapshot (`HostedPageOwnedSignals`).
    # The plain mirror beside it (a VS Code webview, whose host DOES load the
    # tree into the primary) still takes the primary's.
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      let link = newInMemoryLink()
      let webviewLink = newInMemoryLink()
      host.attach(link.a, follow = "ct-host/replay-0")
      host.attach(webviewLink.a, follow = "ct-host/replay-0")
      let mirror = createHostedPageMirror(link.b)
      let webview = createMirrorSession(webviewLink.b)
      let tree = FilesystemEntryNode(text: "source folders", isFolder: true,
        children: @[FilesystemEntryNode(text: "main.nr",
                                        path: "/src/main.nr")])
      # The page's tree arrives before the server's session exists: the
      # index answers `filesystem-loaded` before the replay's first stop.
      mirror.session.fileTreeVM.setRoot(tree)
      mirror.session.fileTreeVM.expandPath("/src")
      link.settle()
      ck primary.fileTreeVM.loadingState.val == lsLoading

      primary.moveTo(100, "/src/main.nr", 13)
      host.addPrimary("ct-host/replay-0", primary)
      link.settle()
      webviewLink.settle()
      ck mirror.following == "ct-host/replay-0"
      ck mirror.subscriber.inStep
      # The snapshot brought the session's position ...
      ck mirror.session.store.debugger.val.rrTicks == 100
      # ... and left the page's tree, its state and its expansion alone.
      ck mirror.session.fileTreeVM.loadingState.val == lsIdle
      ck mirror.session.fileTreeVM.rootEntry.val == tree
      ck "/src" in mirror.session.fileTreeVM.expandedPaths.val
      ck webview.session.fileTreeVM.loadingState.val == lsLoading

      # A batch that carries a file tree of the server's does not replace
      # the page's either, while the rest of that batch is applied. The
      # webview takes it: its host is the one that loads the tree.
      let serverTree = FilesystemEntryNode(text: "server folders",
                                           isFolder: true)
      primary.fileTreeVM.setRoot(serverTree)
      primary.fileTreeVM.expandPath("/server")
      primary.moveTo(200, "/src/main.nr", 15)
      link.settle()
      webviewLink.settle()
      ck mirror.subscriber.inStep
      ck mirror.session.store.debugger.val.rrTicks == 200
      ck mirror.session.fileTreeVM.rootEntry.val == tree
      ck mirror.session.fileTreeVM.loadingState.val == lsIdle
      ck "/src" in mirror.session.fileTreeVM.expandedPaths.val
      ck "/server" notin mirror.session.fileTreeVM.expandedPaths.val
      ck webview.subscriber.inStep
      ck webview.session.store.debugger.val.rrTicks == 200
      ck webview.session.fileTreeVM.rootEntry.val == serverTree
      ck webview.session.fileTreeVM.loadingState.val == lsIdle
      ck "/server" in webview.session.fileTreeVM.expandedPaths.val
      webview.dispose()
      mirror.dispose()
      host.dispose()
      done()

suite "the publisher encodes only what a receiver will get":
  # A signal's value is encoded whole, and main's flow window in the Pascal
  # sudoku solver is about 9 MB: encoded on every write it held the
  # renderer's main thread for tens of seconds while nobody was listening
  # (codetracer-pm issue 2026-11-26-pascal-sudoku-flow-of-main-makes-the-
  # renderer-unresponsive). The publisher tracks a write and encodes at the
  # flush, once per changed signal, and not at all without a receiver.

  proc countingRead(counts: ref Table[string, int]; key: string;
                    inner: proc(): JsonNode): proc(): JsonNode =
    ## A proc of its own, not a closure built in a loop: Nim closures made
    ## in a loop share its variables, and every wrapper would count (and
    ## read) the last signal.
    result = proc(): JsonNode =
      counts[key] = counts.getOrDefault(key) + 1
      inner()

  proc countReads(pub: SyncPublisher): ref Table[string, int] =
    ## Wrap every registered signal's `read` (the encoder) to count it.
    let counts = new Table[string, int]
    for i in 0 ..< pub.registry.signals.len:
      pub.registry.signals[i].read = countingRead(counts,
        pub.registry.signals[i].key, pub.registry.signals[i].read)
    counts

  proc total(counts: ref Table[string, int]): int =
    for _, n in counts: result += n

  test "with no receiver, a write encodes nothing and sends nothing":
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      var sent: seq[JsonNode]
      let pub = createSyncPublisher(session, "s1",
        proc(msg: JsonNode) = sent.add(msg), manual,
        proc(): bool = false)
      let counts = pub.countReads()
      session.moveTo(10, "main.nim", 3)
      session.stateVM.selectPath("g")
      for callback in queued: callback()
      queued = @[]
      ck counts.total == 0
      ck sent.len == 0
      ck pub.revision == 0
      pub.dispose()
      done()

  test "with a receiver, a signal written three times is encoded once":
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      var sent: seq[JsonNode]
      let pub = createSyncPublisher(session, "s1",
        proc(msg: JsonNode) = sent.add(msg), manual,
        proc(): bool = true)
      let counts = pub.countReads()
      session.moveTo(10, "main.nim", 3)
      session.moveTo(20, "main.nim", 4)
      session.moveTo(30, "main.nim", 5)
      ck counts.total == 0              # nothing is encoded when written
      for callback in queued: callback()
      queued = @[]
      ck sent.len == 1
      ck counts.getOrDefault("store.debugger") == 1
      var line = -1
      for e in sent[0]["batch"]:
        if e["key"].getStr == "store.debugger":
          line = e["value"]{"location"}{"line"}.getInt(-1)
      ck line == 5                      # the last write is the one sent
      pub.dispose()
      done()

  test "a mirror attaching after unsent changes gets them in its snapshot":
    # Changes made while nobody follows the session are dropped, not held:
    # the snapshot the mirror attaches with reads every signal as it is.
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      primary.moveTo(10, "/src/main.nr", 3)
      primary.stateVM.selectPath("x")
      for callback in queued: callback()
      queued = @[]
      let link = newInMemoryLink()
      host.attach(link.a)
      let mirror = createMirrorSession(link.b)
      link.settle()
      ck mirror.subscriber.inStep
      ck mirror.session.store.debugger.val.location.line == 3
      ck mirror.session.stateVM.selectedPath.val == "x"
      # And the batches after the snapshot follow from it.
      primary.moveTo(20, "/src/main.nr", 5)
      link.settle()
      ck mirror.subscriber.inStep
      ck mirror.session.store.debugger.val.location.line == 5
      mirror.dispose()
      host.dispose()
      done()

  test "a snapshot clears what was pending":
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      var sent: seq[JsonNode]
      var listening = false
      let pub = createSyncPublisher(session, "s1",
        proc(msg: JsonNode) = sent.add(msg), manual,
        proc(): bool = listening)
      session.moveTo(10, "main.nim", 3)
      let snap = pub.snapshot()           # nobody was listening: no batch
      ck sent.len == 0
      ck snap["revision"].getInt == 0
      listening = true
      queued = @[]
      pub.flush()                         # the change is in the snapshot
      ck sent.len == 0
      pub.dispose()
      done()

suite "the encoding of a recorded value that is nil":

  const FlowGolden =
    # What the copying encoder wrote for `windowWithValues()`, taken from a
    # run of this window against it at codetracer bb796d0094 (the base this
    # change was made on), on both the C and JS backends: the wire format is
    # unchanged byte for byte.
    """[{"steps":[{"stepCount":0,"line":3,"loopIndex":0,"iteration":0,"rrTicks":0,"exprOrder":[],"beforeValues":[{"expression":"x","text":"1","tooltip":"","value":null,"truncated":false},{"expression":"y","text":"2","tooltip":"","value":{"a":1},"truncated":false}],"afterValues":[],"beforeReturn":{"expression":"","text":"","tooltip":"","value":null,"truncated":false},"afterReturn":{"expression":"","text":"","tooltip":"","value":null,"truncated":false},"events":[],"originSummaries":null}],"loops":[],"sourceLines":[],"tabSize":4,"key":"","path":"","highLevelPath":"","functionName":"","rrTicks":0,"location":{"functionFirst":0,"functionLast":0},"branchesTaken":[],"commentLines":[],"relevantStepCount":[],"positionStepCounts":{"data":[],"counter":0},"finished":false}]"""

  proc windowWithValues(): FlowLayoutWindow =
    FlowLayoutWindow(tabSize: 4, steps: @[FlowLayoutStep(
      stepCount: 0, line: 3,
      beforeValues: @[
        FlowValueText(expression: "x", text: "1"),
        FlowValueText(expression: "y", text: "2", value: %*{"a": 1})])])

  test "a nil value is written as null without copying the rest of the value":
    # The nil used to make `encode` deep-copy the whole encoded tree to
    # replace it. The tree's other JSON nodes are now the value's own.
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      session.flowVM.layoutWindows.val = @[windowWithValues()]
      let reg = syncedSignalsOf(session)
      let s = reg.find("flow.layoutWindows")
      ck s.isSome
      if s.isSome:
        let enc = s.get.read()
        let values = enc[0]["steps"][0]["beforeValues"]
        ck values[0]["value"].kind == JNull
        ck values[1]["value"] == %*{"a": 1}
        # The same node, not a copy of it: `system.==` on two refs is
        # identity on both backends (`json.==` would compare contents).
        let encodedNode = values[1]["value"]
        let ownNode = session.flowVM.layoutWindows.val[0].steps[0].beforeValues[1].value
        ck system.`==`(encodedNode, ownNode)
      done()

  test "the bytes are those the copying encoder wrote (golden)":
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      session.flowVM.layoutWindows.val = @[windowWithValues()]
      let s = syncedSignalsOf(session).find("flow.layoutWindows")
      ck s.isSome
      if s.isSome:
        let bytes = $s.get.read()
        checkpoint "encoded: " & bytes
        ck bytes == FlowGolden
      done()

  test "a value's presentation is not on the wire, and a mirror presents its own":
    # `FlowValueText.presented` is the cache a value's text is presented into
    # when it is drawn, shared by the copies of the value in one process. It
    # is not a fact about the value: drawing a value must not change what is
    # encoded, and a mirror's decoded value presents for itself.
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      var w = windowWithValues()
      # A decoded, not yet presented value (as `FlowVM` decodes it): a tree,
      # no text, and an empty cache.
      w.steps[0].afterValues = @[FlowValueText(expression: "z",
        value: %*{"kind": 9, "text": "7", "typ": {"kind": 9}},
        presented: FlowPresented())]
      session.flowVM.layoutWindows.val = @[w]
      let s = syncedSignalsOf(session).find("flow.layoutWindows")
      ck s.isSome
      if s.isSome:
        let before = $s.get.read()
        ck not before.contains("presented")
        # Drawn: the shared cache now holds its text.
        let drawn = session.flowVM.layoutWindows.val[0].steps[0].afterValues[0]
        discard textOf(drawn)
        ck isPresented(drawn)
        ck $s.get.read() == before
        # Decoded on a mirror: the recorded fields, and a cache of its own,
        # empty until the mirror draws it.
        var decoded: FlowValueText
        fromJson(decoded, s.get.read()[0]["steps"][0]["afterValues"][0])
        ck decoded.expression == "z"
        ck not decoded.presented.isNil
        ck not isPresented(decoded)
        ck textOf(decoded) == textOf(drawn)
      done()

suite "the cost of looking for a nil in an encoded value":
  # `encode` walks the encoded tree for a nil node. The walk read an
  # object's children through `json.pairs`, which takes the table by value:
  # the WHOLE table, every key included, was copied for each object visited
  # (a `nimCopy` on the JS backend; `tables.values` does the same). For
  # main's flow window that was every recorded value's keys on every encode.
  # The walk now reads the children in place (`mvalues`), so its cost does
  # not grow with the length of the keys. Decisive on the JS backend (the
  # renderer's); on C the copy is cheaper and the margin smaller.

  proc windowWithKeys(keyLen: int): FlowLayoutWindow =
    ## A window whose one value is an object of 1000 members, each named by
    ## a key `keyLen` bytes long.
    let obj = newJObject()
    for i in 0 ..< 1000:
      obj[$i & repeat('k', keyLen)] = newJInt(i)
    FlowLayoutWindow(tabSize: 4, steps: @[FlowLayoutStep(
      stepCount: 0, line: 3, beforeValues: @[
        FlowValueText(expression: "x", text: "{...}", value: obj)])])

  proc encodeNanos(keyLen: int): int64 =
    ## The least time, over five rounds, to encode the window 20 times.
    var best = int64.high
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      session.flowVM.layoutWindows.val = @[windowWithKeys(keyLen)]
      let s = syncedSignalsOf(session).find("flow.layoutWindows").get
      for _ in 0 ..< 5:
        let start = getMonoTime()
        for _ in 0 ..< 20:
          discard s.read()
        best = min(best, (getMonoTime() - start).inNanoseconds)
      done()
    best

  test "the walk does not copy the keys of the objects it visits":
    # 4000-byte keys against 1-byte ones: a walk that copies the keys moves
    # 4 MB per encode for the long ones and takes many times longer; one
    # that reads them in place takes about as long for both.
    let short = encodeNanos(1)
    let long = encodeNanos(4000)
    checkpoint "short keys: " & $short & " ns, long keys: " & $long & " ns"
    ck long <= 4 * short + 2_000_000

suite "a value whose type carries no JsonNode is not walked":
  # Only a `JsonNode` a value carries can put a nil inside its encoded tree,
  # so `encode` walks for one only when the value's type can carry a
  # `JsonNode`, decided at compile time (`carriesJsonNode`).

  type
    SelfHolding = object
      ## A type that holds itself: the descent ends at the repeat.
      name: string
      children: seq[SelfHolding]
    WithValue = object
      label: string
      value: Option[JsonNode]
    Variant = object
      case isText: bool
      of true: text: string
      of false: number: int

  test "the types are told apart when the program is compiled":
    static:
      doAssert not carriesJsonNode(seq[CallLine])
      doAssert not carriesJsonNode(SelfHolding)
      doAssert not carriesJsonNode(Table[string, seq[int]])
      doAssert carriesJsonNode(seq[FlowLayoutWindow])
      doAssert carriesJsonNode(WithValue)
      doAssert carriesJsonNode(Table[string, WithValue])
      # A case object is walked: `fields` cannot read its branches.
      doAssert carriesJsonNode(Variant)
    ck true

  test "the calltrace is encoded without a walk, the flow window with one":
    createRoot proc(done: proc()) =
      let (session, _) = newPrimary()
      var lines: seq[CallLine]
      for i in 0 ..< 1000:
        lines.add callLine(i, "f" & $i)
      session.store.calltrace.lines.val = lines
      session.flowVM.layoutWindows.val = @[FlowLayoutWindow(tabSize: 4)]
      let reg = syncedSignalsOf(session)
      let before = encodesWalkedForNil
      discard reg.find("store.calltrace.lines").get.read()
      ck encodesWalkedForNil == before
      discard reg.find("flow.layoutWindows").get.read()
      ck encodesWalkedForNil == before + 1
      done()

suite "a desktop tab's session is served to its plugins only while one can run":
  # The desktop serves each tab to its plugins' process (`plugin_panes`). It
  # followed that channel from the tab's opening, so every write was encoded
  # for a process with no plugin to read it: 11.9 s of one flow load's
  # 21.6 s main-thread task in the Pascal sudoku scenario. The channel is now
  # followed only while the tab's plugins state names a plugin that runs or
  # may still run (`plugin_follow`); the mirror is brought up to date by the
  # attachment's snapshot when one can run again.

  proc stateWith(states: seq[string]; extensions = true): JsonNode =
    result = %*{"extensionsEnabled": extensions, "plugins": []}
    for i, st in states:
      result["plugins"].add %*{"id": "acme.p" & $i, "state": st}

  proc countingFlowRead(counter: ref int; inner: proc(): JsonNode): proc(): JsonNode =
    result = proc(): JsonNode =
      inc counter[]
      inner()

  proc countEncodes(pub: SyncPublisher): ref int =
    ## Every signal's encoder, counted.
    let n = new int
    for i in 0 ..< pub.registry.signals.len:
      pub.registry.signals[i].read = countingFlowRead(n, pub.registry.signals[i].read)
    n

  proc flowWindow(line: int): FlowLayoutWindow =
    FlowLayoutWindow(tabSize: 4, steps: @[FlowLayoutStep(
      stepCount: line, line: line,
      beforeValues: @[FlowValueText(expression: "x", text: $line,
                                    value: %*{"v": line})])])

  type Desk = object
    primary: SessionViewModel
    host: SyncHost
    link: InMemoryLink
    mirror: MirrorSession
    follow: PluginFollow
    encodes: ref int

  proc newDesk(): Desk =
    let (primary, _) = newPrimary()
    let host = newSyncHost(manual)
    host.addPrimary("desktop-1", primary)
    let link = newInMemoryLink()
    let mirror = createMirrorSession(link.b)
    let follow = newPluginFollow(
      proc() = host.attach(link.a, follow = "desktop-1"),
      proc() = host.detach(link.a))
    Desk(primary: primary, host: host, link: link, mirror: mirror,
         follow: follow, encodes: countEncodes(host.publisher("desktop-1")))

  test "which plugin states want the session":
    ck pluginsWantSession(stateWith(@["running"]))
    ck pluginsWantSession(stateWith(@["running (on probation)"]))
    ck pluginsWantSession(stateWith(@["starting"]))
    # Waiting for its activation event, which comes from this session.
    ck pluginsWantSession(stateWith(@["not started"]))
    ck pluginsWantSession(stateWith(@["stopped (restarts in 3 s)"]))
    ck pluginsWantSession(stateWith(@["disabled", "not responding"]))
    ck not pluginsWantSession(nil)
    ck not pluginsWantSession(newJObject())
    ck not pluginsWantSession(stateWith(@[]))
    ck not pluginsWantSession(stateWith(@["disabled", "disabled for this session",
                                          "failed to load", "stopped until re-enabled"]))
    ck not pluginsWantSession(stateWith(@["running"], extensions = false))

  test "with no plugin that can run, a flow write encodes nothing":
    createRoot proc(done: proc()) =
      var d = newDesk()
      d.follow.update(stateWith(@[]))
      d.link.settle()
      ck not d.follow.following
      for i in 1 .. 5:
        d.primary.flowVM.layoutWindows.val = @[flowWindow(i)]
        d.link.settle()
      ck d.encodes[] == 0
      done()

  test "a plugin that can run later gets the whole session":
    createRoot proc(done: proc()) =
      var d = newDesk()
      d.follow.update(stateWith(@[]))
      d.primary.moveTo(100, "src/main.nim", 12)
      d.primary.flowVM.layoutWindows.val = @[flowWindow(12)]
      d.link.settle()
      ck d.encodes[] == 0
      d.follow.update(stateWith(@["not started"]))
      d.link.settle()
      ck d.follow.following
      ck d.mirror.subscriber.inStep
      let differing = agree(d.primary, d.mirror.session)
      checkpoint $differing
      ck differing.len == 0
      ck d.mirror.session.flowVM.layoutWindows.val.len == 1
      done()

  test "a plugin starting during a burst of flow writes ends in step with the primary":
    createRoot proc(done: proc()) =
      var d = newDesk()
      d.follow.update(stateWith(@[]))
      for i in 1 .. 30:
        d.primary.flowVM.layoutWindows.val = @[flowWindow(i)]
        if i == 11:
          # The plugins' state arrives between two writes of the same turn.
          d.follow.update(stateWith(@["starting"]))
        if i mod 4 == 0:
          d.link.settle()
      d.link.settle()
      ck d.mirror.subscriber.inStep
      let differing = agree(d.primary, d.mirror.session)
      checkpoint $differing
      ck differing.len == 0
      ck d.mirror.session.flowVM.layoutWindows.val[0].steps[0].line == 30
      done()

  test "stopping the last plugin stops the encodes":
    createRoot proc(done: proc()) =
      var d = newDesk()
      d.follow.update(stateWith(@["running"]))
      d.link.settle()
      d.primary.flowVM.layoutWindows.val = @[flowWindow(1)]
      d.link.settle()
      ck d.encodes[] > 0
      d.follow.update(stateWith(@["stopped until re-enabled"]))
      d.link.settle()
      ck not d.follow.following
      let before = d.encodes[]
      for i in 2 .. 6:
        d.primary.flowVM.layoutWindows.val = @[flowWindow(i)]
        d.link.settle()
      ck d.encodes[] == before
      done()

echo "CHECKS: ", checks
