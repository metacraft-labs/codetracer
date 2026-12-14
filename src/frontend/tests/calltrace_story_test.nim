## calltrace_story_test.nim -- the call trace story loads its rows the way the
## app does: asked of the backend, decoded by the store.
##
## LANE: `frontend-native-units` (discovered). Compile and run:
##   nim c -r src/frontend/tests/calltrace_story_test.nim
##
## Every story stands on the store `makeStore` builds over the stand-in
## backend (`MockBackendService`, auto-responding), the one StoryBook, the
## IsoNim Editor and the native story hosts mount. The call trace story is
## right when that store asks the backend for the section the story's pane
## shows, holds what the store's own section decoder makes of the canned
## answer (`storyCalltraceSection`), and the pane draws those rows without
## asking again. The cases do not drain after `applyCalltrace`: the story
## paints as soon as it returns.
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
import ../viewmodel/viewmodels/calltrace_vm
import ../viewmodel/views/isonim_calltrace_view

proc sectionRequests(mock: MockBackendService): seq[ReceivedCommand] =
  for c in mock.receivedCommands:
    if c.command == "ct/load-calltrace-section":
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

proc byId(node: MockNode; id: string): MockNode =
  var found: seq[MockNode]
  findAll(node, proc(n: MockNode): bool =
    n.attributes.getOrDefault("id", "") == id, found)
  doAssert found.len == 1, "expected one #" & id & ", found " & $found.len
  found[0]

suite "the call trace story":

  test "the story store asks the backend for the section the pane shows":
    createRoot proc(disposeRoot: proc()) =
      let store = makeStore()
      let mock = lastStoryMock
      let asked = mock.sectionRequests
      check asked.len == 1
      if asked.len == 1:
        let args = asked[0].args
        check args["startCallLineIndex"].getInt == 0
        check args["height"].getInt ==
          listWindow(Viewport(rows: StoryCalltraceRows)).count
        check args["depth"].getInt == DEFAULT_VIEWPORT_DEPTH
        check args["location"]["rrTicks"].getInt == 180
        check args["location"]["path"].getStr == StoryStopPath
        check args["location"]["line"].getInt == StoryStopLine
        check args["rawIgnorePatterns"].getStr == ""
      # The pane's own query is the one answered: it holds the rows it shows
      # and asks nothing more.
      let vm = createCalltraceVM(store)
      vm.applyCalltrace()
      check mock.sectionRequests.len == 1
      vm.dispose()
      store.dispose()
      disposeRoot()

  test "the store and the pane hold the decoded answer, loaded":
    createRoot proc(disposeRoot: proc()) =
      let store = makeStore()
      let vm = createCalltraceVM(store)
      vm.applyCalltrace()
      # What the store's decoder makes of the canned answer, on a store of
      # its own: the rows the story store must hold.
      let decoded = createReplayDataStore(
        newMockBackendService().toBackendService)
      check decoded.applyCalltraceResponse(
        storyCalltraceSection()["body"]) == storyCalltraceLines().len
      check store.calltrace.lines.val == decoded.calltrace.lines.val
      check store.calltrace.args.val == decoded.calltrace.args.val
      check store.calltrace.lines.val == storyCalltraceLines()
      check store.calltrace.args.val == storyCalltraceArgs()
      check store.calltrace.startLineIndex.val == 0
      check store.calltrace.totalCallsCount.val == StoryCalltraceTotal
      check store.calltrace.finished.val
      # Held as the answer to a query, not written in from outside.
      check store.calltrace.heldQuery.len > 0
      check store.calltrace.loadingState.val == lsIdle
      check not vm.isLoading.val
      check vm.selectedEntry.val == some(0'i64)
      decoded.dispose()
      vm.dispose()
      store.dispose()
      disposeRoot()

  test "the pane draws every row, its arguments and no loading mark":
    createRoot proc(disposeRoot: proc()) =
      let store = makeStore()
      let vm = createCalltraceVM(store)
      vm.applyCalltrace()
      let panel = renderCalltracePanel[MockRenderer, MockNode](
        MockRenderer(), vm)
      let rows = panel.allByClass("calltrace-call-line")
      check rows.len == storyCalltraceLines().len
      if rows.len > 0:
        check "main #0" in rows[0].textContent
        check "event-selected" in rows[0].attributes.getOrDefault("class", "")
        check rows[^1].attributes.getOrDefault("data-function", "") ==
          "calculate_remaining_shield_pct"
      check panel.byId("call-arg-text-0-initial_shield").textContent ==
        "10000"
      check panel.byId("calltrace-toggle-loading-0").styles.getOrDefault(
        "display", "") == "none"
      check panel.byId("calltrace-placeholder-0").styles.getOrDefault(
        "display", "") == "none"
      vm.dispose()
      store.dispose()
      disposeRoot()
