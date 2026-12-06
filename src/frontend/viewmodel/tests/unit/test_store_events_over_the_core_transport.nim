## test_store_events_over_the_core_transport.nim
##
## Every backend event the store handles reaches its branch through the
## WebAssembly core's transport.
##
## The store's event branches were written against the desktop's transport,
## which stamps the ``CtEventKind`` spelling (``CtUpdatedHttpRequests``) into an
## event's ``kind``. ``WorkerBackend``, the core's transport, stamps the DAP
## event name (``ct/updated-http-requests``) there instead, so on the core those
## branches never ran: the recording head, the Request panel's live tail and the
## response to its poll were dropped without a word.
##
## Each case below delivers a DAP event, exactly as the worker posts it, through
## ``WorkerBackend.deliver`` into a store built on that transport, and checks the
## state its branch writes. The control delivers a kind no branch handles and
## checks that it changes nothing, so the cases cannot pass by moving that state
## some other way. The table that maps the names is checked against the branch
## it feeds, so a DAP name added to it without a branch fails here.

import std/[json, unittest]

import isonim/core/[signals, computation, async_compat]

import backend/[backend_service, worker_backend]
import store/[replay_data_store, types]

proc drain() = drainPlatformCallbacks()

proc storeOverTheCoreTransport(): (WorkerBackend, ReplayDataStore) =
  ## A store whose backend is the core's transport. Nothing is sent in these
  ## cases, so the worker's post procedure only has to exist.
  let worker = newWorkerBackend(proc(messageJson: string) = discard)
  (worker, createReplayDataStore(worker.toBackendService()))

proc dapEvent(name: string; body: JsonNode): string =
  ## A DAP event as the worker posts it.
  $(%*{"type": "event", "event": name, "body": body})

suite "the store's event branches over the core's transport":

  test "the recording head":
    let (worker, store) = storeOverTheCoreTransport()
    check store.session.val.recordingHeadRRTicks == 0'u64
    worker.deliver(dapEvent("ct/mcr-get-recording-head", %*{"rrTicks": 123456}))
    drain()
    check store.session.val.recordingHeadRRTicks == 123456'u64

  test "the Request panel's live tail":
    let (worker, store) = storeOverTheCoreTransport()
    check store.requestSpans.cursor.val == 0'i64
    worker.deliver(dapEvent("ct/updated-http-requests",
                            %*{"spans": [], "cursor": 7}))
    drain()
    check store.requestSpans.cursor.val == 7'i64

  test "the response to the Request panel's poll":
    let (worker, store) = storeOverTheCoreTransport()
    worker.deliver(dapEvent("ct/load-request-spans-since",
                            %*{"spans": [], "cursor": 9}))
    drain()
    check store.requestSpans.cursor.val == 9'i64

  test "control: a kind no branch handles changes nothing":
    let (worker, store) = storeOverTheCoreTransport()
    worker.deliver(dapEvent("ct/not-a-store-event",
                            %*{"rrTicks": 99, "spans": [], "cursor": 5}))
    drain()
    check store.session.val.recordingHeadRRTicks == 0'u64
    check store.requestSpans.cursor.val == 0'i64

  test "every DAP name in the table maps to a kind the store handles":
    # One case per table row above. A row added without a case here, or a row
    # whose kind no branch matches, is a DAP event the core still drops.
    check StoreEventKindOfDapName.len == 3
    for (dap, ct) in StoreEventKindOfDapName:
      check storeEventKind(dap) == ct
      check ct in [RecordingHeadEventKind, UpdatedHttpRequestsEventKind,
                   LoadRequestSpansSinceEventKind]
    check storeEventKind("CtUpdatedHttpRequests") == "CtUpdatedHttpRequests"
    check storeEventKind("ct/not-a-store-event") == "ct/not-a-store-event"
