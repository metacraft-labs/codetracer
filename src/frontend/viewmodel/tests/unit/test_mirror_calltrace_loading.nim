## test_mirror_calltrace_loading.nim
##
## A mirror's call trace shows the PRIMARY's loading state: loading while the
## primary's section is on its way, idle once it is answered, failed once it
## is refused or could not be sent, whether the mirror attached before or
## after. A mirror sends nothing itself, so it can only be told: the store
## holds how the asked section ended as state (`CalltraceStore.settled`), and
## the loading state is derived from state the mirror has.
##
## And a mirror's per-session work (`ReplayDataStore.perSession`) starts again
## with each debugger session of the primary, once, and not when the same
## session's snapshot is sent again.
##
## WHY A MOCK BACKEND behind the primary: the property is the order of the
## answer and the mirror's messages, which a real engine cannot hold.

import std/[json, unittest]

import isonim/core/[owner, signals, computation, async_compat]

import ../../backend/[backend_service, mock_backend]
import ../../session_vm
import ../../store/replay_data_store
import ../../store/types
import ../../sync/[mirror_session, sync_host, sync_publisher, sync_subscriber,
                   synced_signals, transport]
import ../../viewmodels/calltrace_vm
import ../../viewport
import ./in_memory_transport

var queued: seq[proc()]
let manual: Scheduler = proc(callback: proc()) = queued.add callback
let atOnce: Scheduler = proc(callback: proc()) = callback()
  ## A batch for every signal written, as a host without an event loop cuts
  ## them: the mirror sees the primary's writes one at a time.

proc settle(link: InMemoryLink) =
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

proc section(count: int; start = 0): JsonNode =
  var lines = newJArray()
  for i in 0 ..< count:
    lines.add %*{"depth": 0, "content": {"kind": 0, "count": 0,
      "call": {"rawName": "f" & $i, "key": $i,
               "location": {"path": "/src/main.py", "line": i + 1,
                            "rrTicks": i + 1}}}}
  %*{"success": true, "body": {"callLines": lines,
     "startCallLineIndex": start, "totalCallsCount": start + count}}

let refusal = %*{"success": false, "message": "refused"}

type TransportGone = object of CatchableError
  ## A transport's own failure, raised while the request is sent.

var sendRaises = false

proc newPrimary(): tuple[session: SessionViewModel; mock: MockBackendService] =
  ## A session over the mock's transport, which raises on a section request
  ## while `sendRaises` (as the terminal hosts' stdio backend does on a stall).
  let mock = newMockBackendService(autoRespond = true)
  let backend = mock.toBackendService()
  let inner = backend.sendProc
  backend.sendProc = proc(c: string; args: JsonNode): BackendFuture[JsonNode] =
    if sendRaises and c == "ct/load-calltrace-section":
      raise newException(TransportGone, "the transport is gone")
    inner(c, args)
  let session = createSessionVM(backend)
  session.initializePanelViewModels()
  drainPlatformCallbacks()
  mock.deferResponses = true
  (session, mock)

proc ask(s: SessionViewModel; startIndex = 0'i64) =
  s.store.requestCalltraceSection(startIndex = startIndex, height = 40,
                                  depth = 5)

proc loading(s: SessionViewModel): LoadingState =
  s.store.calltrace.loadingState.val

suite "a mirror's call trace shows the primary's loading state":

  for hosted in [false, true]:
    let kind = if hosted: "ct host page" else: "mirror"

    for refused in [false, true]:
      let outcome = if refused: "refused" else: "answered"
      let want = if refused: lsError else: lsIdle

      test kind & ", attached before: loading, then " & outcome:
        createRoot proc(done: proc()) =
          let (primary, mock) = newPrimary()
          let host = newSyncHost(manual)
          host.addPrimary("s1", primary)
          let link = newInMemoryLink()
          host.attach(link.a, follow = "s1")
          let mirror = if hosted: createHostedPageMirror(link.b)
                       else: createMirrorSession(link.b)
          link.settle()
          check mirror.following == "s1"
          check mirror.session.loading == lsIdle
          primary.ask()
          link.settle()
          check primary.loading == lsLoading
          check mirror.session.loading == lsLoading
          mock.settleAllDeferred(if refused: refusal else: section(40))
          link.settle()
          check primary.loading == want
          check mirror.session.loading == want
          if not refused:
            check mirror.session.store.calltrace.lines.val.len == 40
          mirror.dispose()
          host.dispose()
          done()

      test kind & ", attached after it was " & outcome:
        createRoot proc(done: proc()) =
          let (primary, mock) = newPrimary()
          primary.ask()
          mock.settleAllDeferred(if refused: refusal else: section(40))
          drainPlatformCallbacks()
          check primary.loading == want
          let host = newSyncHost(manual)
          host.addPrimary("s1", primary)
          let link = newInMemoryLink()
          host.attach(link.a, follow = "s1")
          let mirror = if hosted: createHostedPageMirror(link.b)
                       else: createMirrorSession(link.b)
          link.settle()
          check mirror.session.loading == want
          mirror.dispose()
          host.dispose()
          done()

    # An outcome belongs to the request it ended, not to the next one: of
    # another section, or of the same section asked again.
    test kind & ": another section asked after an answer shows as loading":
      createRoot proc(done: proc()) =
        let (primary, mock) = newPrimary()
        let host = newSyncHost(manual)
        host.addPrimary("s1", primary)
        let link = newInMemoryLink()
        host.attach(link.a, follow = "s1")
        let mirror = if hosted: createHostedPageMirror(link.b)
                     else: createMirrorSession(link.b)
        primary.ask()
        mock.settleAllDeferred(section(40))
        link.settle()
        check mirror.session.loading == lsIdle
        primary.ask(startIndex = 500)
        link.settle()
        check primary.loading == lsLoading
        check mirror.session.loading == lsLoading
        mock.settleAllDeferred(section(40, start = 500))
        link.settle()
        check primary.loading == lsIdle
        check mirror.session.loading == lsIdle
        mirror.dispose()
        host.dispose()
        done()

    test kind & ": another section answered after a refusal shows as idle":
      createRoot proc(done: proc()) =
        let (primary, mock) = newPrimary()
        let host = newSyncHost(manual)
        host.addPrimary("s1", primary)
        let link = newInMemoryLink()
        host.attach(link.a, follow = "s1")
        let mirror = if hosted: createHostedPageMirror(link.b)
                     else: createMirrorSession(link.b)
        primary.ask()
        mock.settleAllDeferred(refusal)
        link.settle()
        check mirror.session.loading == lsError
        primary.ask(startIndex = 500)
        link.settle()
        check mirror.session.loading == lsLoading
        mock.settleAllDeferred(section(40, start = 500))
        link.settle()
        check primary.loading == lsIdle
        check mirror.session.loading == lsIdle
        mirror.dispose()
        host.dispose()
        done()

    test kind & ": the same section asked again after its answer shows as loading, then idle":
      createRoot proc(done: proc()) =
        let (primary, mock) = newPrimary()
        let host = newSyncHost(manual)
        host.addPrimary("s1", primary)
        let link = newInMemoryLink()
        host.attach(link.a, follow = "s1")
        let mirror = if hosted: createHostedPageMirror(link.b)
                     else: createMirrorSession(link.b)
        primary.ask()
        mock.settleAllDeferred(section(40))
        link.settle()
        check mirror.session.loading == lsIdle
        primary.ask()
        link.settle()
        check primary.loading == lsLoading
        check mirror.session.loading == lsLoading
        mock.settleAllDeferred(section(40))
        link.settle()
        check primary.loading == lsIdle
        check mirror.session.loading == lsIdle
        mirror.dispose()
        host.dispose()
        done()

  test "a refused section asked again loads again in the mirror, then shows its answer":
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "s1")
      let mirror = createMirrorSession(link.b)
      primary.ask()
      mock.settleAllDeferred(refusal)
      link.settle()
      check mirror.session.loading == lsError
      primary.ask()   # the same section: only its outcome is taken back
      link.settle()
      check primary.loading == lsLoading
      check mirror.session.loading == lsLoading
      mock.settleAllDeferred(section(40))
      link.settle()
      check mirror.session.loading == lsIdle
      mirror.dispose()
      host.dispose()
      done()

  test "a section that could not be sent shows as failed in the mirror":
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "s1")
      let mirror = createMirrorSession(link.b)
      link.settle()
      sendRaises = true
      expect TransportGone:
        primary.ask()
      sendRaises = false
      link.settle()
      check primary.loading == lsError
      check mirror.session.loading == lsError
      mirror.dispose()
      host.dispose()
      done()

  test "a section withdrawn while it loads leaves the mirror idle":
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "s1")
      let mirror = createMirrorSession(link.b)
      primary.ask()
      link.settle()
      check mirror.session.loading == lsLoading
      primary.store.supersedeCalltraceRequests()
      link.settle()
      check mirror.session.loading == lsIdle
      mock.settleAllDeferred(section(40))   # late: its question is gone
      link.settle()
      check mirror.session.loading == lsIdle
      check mirror.session.store.calltrace.lines.val.len == 0
      mirror.dispose()
      host.dispose()
      done()

  test "a new session of the primary leaves no failure in the mirror":
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "s1")
      let mirror = createMirrorSession(link.b)
      primary.ask()
      mock.settleAllDeferred(refusal)
      link.settle()
      check mirror.session.loading == lsError
      primary.store.resetForNewSession()
      link.settle()
      check primary.loading == lsIdle
      check mirror.session.loading == lsIdle
      mirror.dispose()
      host.dispose()
      done()

  test "told one write at a time, the mirror shows no state the primary did not":
    createRoot proc(done: proc()) =
      let (primary, mock) = newPrimary()
      let host = newSyncHost(atOnce)
      host.addPrimary("s1", primary)
      let link = newInMemoryLink()
      host.attach(link.a, follow = "s1")
      let mirror = createMirrorSession(link.b)
      link.settle()
      var shown: seq[LoadingState]
      createEffect proc() =
        shown.add mirror.session.loading
      primary.ask()
      link.settle()
      mock.settleAllDeferred(section(40))
      link.settle()
      primary.ask(startIndex = 500)
      link.settle()
      mock.settleAllDeferred(refusal)
      link.settle()
      primary.store.supersedeCalltraceRequests()
      link.settle()
      check shown == @[lsIdle, lsLoading, lsIdle, lsLoading, lsError, lsIdle]
      mirror.dispose()
      host.dispose()
      done()

suite "a mirror's per-session work follows the primary's debugger sessions":

  test "the session is mirrored":
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      check "store.debugSession" in syncedSignalsOf(primary).keys
      check "store.calltrace.settled" in syncedSignalsOf(primary).keys
      done()

  test "once per session, and not when its snapshot is sent again":
    createRoot proc(done: proc()) =
      let (primary, _) = newPrimary()
      let (other, _) = newPrimary()
      let host = newSyncHost(manual)
      host.addPrimary("s1", primary)
      host.addPrimary("s2", other)
      let link = newInMemoryLink()
      host.attach(link.a)   # not pinned: it follows another one below
      let mirror = createMirrorSession(link.b)
      link.settle()
      check mirror.following == "s1"
      var runs, ended = 0
      mirror.session.store.perSession proc() =
        inc runs
        onCleanup(proc() = inc ended)
      check runs == 1
      # The snapshot again, as after a lost message.
      let applied = mirror.subscriber.applied
      mirror.switchTo("s1")
      link.settle()
      check mirror.subscriber.applied > applied
      check mirror.subscriber.inStep
      check runs == 1
      check ended == 0
      # A new trace behind the primary.
      primary.store.resetForNewSession()
      link.settle()
      check runs == 2
      check ended == 1
      # What the primary does within that session starts nothing.
      primary.ask()
      link.settle()
      check runs == 2
      # Another primary holds another session.
      mirror.switchTo("s2")
      link.settle()
      check mirror.subscriber.inStep
      check runs == 3
      check ended == 2
      mirror.dispose()
      host.dispose()
      done()
