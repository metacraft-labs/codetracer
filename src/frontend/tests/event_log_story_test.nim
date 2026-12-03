## event_log_story_test.nim -- the event log story loads its rows the way the
## app does: asked of the backend, decoded by the store.
##
## LANE: `frontend-native-units` (discovered). Compile and run:
##   nim c -r src/frontend/tests/event_log_story_test.nim
##
## Every story stands on the store `makeStore` builds over the stand-in
## backend (`MockBackendService`, auto-responding), the one StoryBook, the
## IsoNim Editor and the native story hosts mount. The event log story is
## right when it asks that backend for the log (`ct/event-load`), holds what
## the store's own decoder makes of the canned answer (`storyEventLoad`), and
## the pane draws those rows. The cases do not drain after `applyEventLog`:
## the story paints as soon as it returns.
##
## No mocks beyond the stand-in backend, which is the subject: the test reads
## the commands it recorded and never answers anything itself.

import std/[json, options, strutils, tables, unittest]

import isonim/core/[owner, signals]
import isonim/testing/mock_dom
import isonim/viewmodel

import ../stories/story_fixtures
import ../viewmodel/backend/mock_backend
import ../viewmodel/store/[replay_data_store, types]
import ../viewmodel/viewmodels/event_log_vm
import ../viewmodel/views/isonim_event_log_view

proc eventLoads(mock: MockBackendService): seq[ReceivedCommand] =
  for c in mock.receivedCommands:
    if c.command == "ct/event-load":
      result.add c

proc findAll(node: MockNode; pred: proc(n: MockNode): bool;
             found: var seq[MockNode]) =
  if node.isNil: return
  if pred(node): found.add node
  for child in node.children:
    findAll(child, pred, found)

proc allByClass(node: MockNode; cls: string): seq[MockNode] =
  findAll(node, proc(n: MockNode): bool =
    cls in n.attributes.getOrDefault("class", "").split(' '), result)

suite "the event log story":

  test "the story asks the backend for the whole log, once":
    createRoot proc(disposeRoot: proc()) =
      let store = makeStore()
      let mock = lastStoryMock
      # The store alone asks nothing of the event log.
      check mock.eventLoads.len == 0
      let vm = createEventLogVM(store)
      vm.applyEventLog()
      let asked = mock.eventLoads
      check asked.len == 1
      if asked.len == 1:
        let args = asked[0].args
        check args["start"].getInt == 0
        check args["count"].getInt == storyEventRows().len
        check args["sortAscending"].getBool
        check args["sortKey"].getStr == $vm.order.column
        check not args.hasKey("search")
        check not args.hasKey("selectedKinds")
      vm.dispose()
      store.dispose()
      disposeRoot()

  test "the store and the pane hold the decoded answer, loaded":
    createRoot proc(disposeRoot: proc()) =
      let store = makeStore()
      let vm = createEventLogVM(store)
      vm.applyEventLog()
      # What the store's decoder makes of the canned answer, on a store of
      # its own: the rows the story store must hold.
      let decoded = createReplayDataStore(
        newMockBackendService().toBackendService)
      decoded.applyEventLogResponse(storyEventLoad(), 0)
      check vm.eventRows.val == decoded.eventLog.rows.val
      check vm.eventRows.val == storyEventRows()
      check vm.totalEventCount.val == storyEventRows().len
      check vm.listTotal == storyEventRows().len
      # Held as an answer that reported the log's size, not written in from
      # outside.
      check store.eventLog.totalReported.val
      check store.eventLog.windowSource.val == elwsEventLoad
      check store.eventLog.loadedStart.val == 0
      check store.eventLog.loadingState.val == lsIdle
      check not vm.isLoading.val
      check vm.selectedRow.val == some(0)
      decoded.dispose()
      vm.dispose()
      store.dispose()
      disposeRoot()

  test "the pane draws every row and no loading mark":
    createRoot proc(disposeRoot: proc()) =
      let store = makeStore()
      let vm = createEventLogVM(store)
      vm.applyEventLog()
      let panel = renderEventLogPanel[MockRenderer, MockNode](
        MockRenderer(), vm)
      let rows = panel.allByClass("eventLog-row")
      check rows.len == storyEventRows().len
      if rows.len > 0:
        check "selected" in rows[0].attributes.getOrDefault("class", "")
        check rows[0].attributes.getOrDefault("data-event-kind", "") ==
          "Write"
        let text = rows[0].allByClass("eventLog-text")
        check text.len == 1
        if text.len == 1:
          check text[0].textContent == "stdout: Positive Test Case"
        let index = rows[^1].allByClass("eventLog-index")
        check index.len == 1
        if index.len == 1:
          check index[0].textContent == $storyEventRows()[^1].eventId
      for mark in panel.allByClass("event-log-loading"):
        check mark.styles.getOrDefault("display", "") == "none"
      for empty in panel.allByClass("dt-empty"):
        check empty.styles.getOrDefault("display", "") == "none"
      vm.dispose()
      store.dispose()
      disposeRoot()
