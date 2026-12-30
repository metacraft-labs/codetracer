## state_story_test.nim -- the State pane story is loaded the way the app
## loads it: the pane asks the backend for the locals, and the answer is what
## marks them loaded.
##
## LANE: `frontend-native-units` (discovered). Compile and run:
##   nim c -r src/frontend/tests/state_story_test.nim
##
## Every story stands on the store `makeStore` builds over the stand-in
## backend (`MockBackendService`, auto-responding), the one StoryBook, the
## IsoNim Editor and the native story hosts mount. The State pane's ViewModel
## asks that backend for the locals at the stop (`ct/load-locals`) as soon as
## it exists, and the store marks the locals loaded when the answer arrives
## (`ReplayDataStore.requestLocals`). The story is right when it sends that
## request, the store is loaded BECAUSE the answer arrived (the store records
## the tick an answer was for, which nothing else writes), and the pane draws
## the story's variables with no loading mark. The cases do not drain after
## the fixture: the story paints as soon as it returns.
##
## No mocks beyond the stand-in backend, which is the subject: the test reads
## the commands it recorded and never answers anything itself.

import std/[json, strutils, tables, unittest]

import isonim/core/[owner, signals]
import isonim/testing/mock_dom
import isonim/viewmodel

import ../stories/[story_fixtures, story_mount]
import ../viewmodel/backend/mock_backend
import ../viewmodel/store/[replay_data_store, types]
import ../viewmodel/viewmodels/state_vm
import ../viewmodel/views/isonim_state_view

const StoryStopTicks = 180'u64
  ## The tick of the stop `makeStore` puts the story at.

proc localsLoads(mock: MockBackendService): seq[ReceivedCommand] =
  for c in mock.receivedCommands:
    if c.command == "ct/load-locals":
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

proc rowsNamed(node: MockNode; name: string): seq[MockNode] =
  findAll(node, proc(n: MockNode): bool =
    n.attributes.getOrDefault("data-variable-name", "") == name, result)

proc checkLoadedByAnswer(store: ReplayDataStore; vm: StateVM) =
  ## The locals are loaded, and loaded by an answer: only an answer to
  ## `ct/load-locals` records the tick it was for.
  check store.locals.loadingState.val == lsIdle
  check store.locals.loadedForRRTicks.val == StoryStopTicks
  check not vm.isLoading.val

suite "the State pane story":

  test "the pane asks the backend for the locals at the stop, once":
    createRoot proc(disposeRoot: proc()) =
      let store = makeStore()
      let mock = lastStoryMock
      # The store alone asks nothing about the locals.
      check mock.localsLoads.len == 0
      let vm = createStateVM(store)
      vm.applyState()
      let asked = mock.localsLoads
      check asked.len == 1
      if asked.len == 1:
        check asked[0].args["rrTicks"].getBiggestInt == StoryStopTicks.int64
      vm.dispose()
      store.dispose()
      disposeRoot()

  test "the populated story is loaded by the answer":
    createRoot proc(disposeRoot: proc()) =
      let store = makeStore()
      let story = store.locals.locals.val
      let vm = createStateVM(store)
      vm.applyState()
      checkLoadedByAnswer(store, vm)
      # The answer leaves the story's variables as `makeStore` wrote them.
      check store.locals.locals.val == story
      check story.len > 0
      check vm.selectedPath.val == "remaining_shield"
      vm.dispose()
      store.dispose()
      disposeRoot()

  test "the empty story is loaded by the answer":
    createRoot proc(disposeRoot: proc()) =
      let store = makeStore()
      let vm = createStateVM(store)
      store.applyEmptyState()
      checkLoadedByAnswer(store, vm)
      check store.locals.locals.val.len == 0
      check store.locals.globals.val.len == 0
      vm.dispose()
      store.dispose()
      disposeRoot()

  test "the mounted pane draws the variables and no loading mark":
    for fixture in ["populated", "empty"]:
      let r = MockRenderer()
      let container = r.createElement("div")
      let dispose = mountPanelStory(r, container, "state", fixture)
      # The mount asked once, as the app asks once per stop.
      check lastStoryMock.localsLoads.len == 1
      let marks = container.allByClass("loading-indicator")
      check marks.len == 1
      for mark in marks:
        check mark.styles.getOrDefault("display", "") == "none"
      if fixture == "populated":
        for name in ["i", "mass", "damage", "remaining_shield",
                     "initial_shield", "shield_regen_percentage", "masses"]:
          check container.rowsNamed(name).len > 0
      else:
        check container.rowsNamed("remaining_shield").len == 0
      dispose()
