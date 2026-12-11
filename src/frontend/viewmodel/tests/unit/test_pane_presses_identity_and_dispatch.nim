## test_pane_presses_identity_and_dispatch.nim -- what a press on an element
## of one of the session's panes does in a DOM front-end
## (`viewmodel/input/pane_presses`), read off the element's own identity.
##
## A pane's view draws each pressable element's identity as `data-*`
## attributes (a point's index, an event's position in the log, a terminal
## write, an instruction's row); the procedure for the press reads them
## through an `AttributeReader` and acts on the pane's ViewModel. What is
## pinned, each a behaviour that a mutation of the module once got past:
##
##   * an element that does not name what it is pressed on is declined: the
##     press acts on no row at all (not on the first one);
##   * a terminal line pressed past its text names only the write that
##     completed it, and the press goes to that write;
##   * the event log holds a window of the log that need not start at its
##     first event: a press on a row selects that row and moves the debugger
##     to THAT row's event, whatever the window's start;
##   * the Low-Level Code pane's presses (go to an instruction's source line,
##     the sync toggle) reach the pane through the one dispatch a DOM
##     front-end calls (`performPanePress`).
##
## The one stand-in: `MockBackendService` answers the store's requests, so
## what is asserted is the ViewModels' state and the requests a press sends.
## The store, the ViewModels and the procedures are the product's.

import std/[json, options, strutils, tables, unittest]

import ../../backend/[backend_service, mock_backend]
import ../../store/[replay_data_store, types]
import ../../viewmodels/[event_log_vm, low_level_code_vm, point_list_vm,
                         terminal_output_vm]
import ../../views/isonim_event_log_view
import ../../input/pane_presses

proc reader(attributes: openArray[(string, string)]): AttributeReader =
  ## The reader a DOM front-end hands the procedure for an element carrying
  ## exactly `attributes`: "" for any attribute it does not carry.
  let held = attributes.toTable
  result = proc(name: string): string = held.getOrDefault(name, "")

proc noAttributes(): AttributeReader =
  ## An element that carries none of the attributes a press reads.
  result = proc(name: string): string = ""

proc storeOver(mock: MockBackendService): ReplayDataStore =
  createReplayDataStore(mock.toBackendService())

proc sentArgs(mock: MockBackendService; command: string): JsonNode =
  ## The arguments of the first `command` the press sent; an empty object
  ## when it sent none (so a missing request fails the case's own checks
  ## instead of stopping the run).
  let sent = mock.findCommand(command)
  if sent.isSome: sent.get.args else: newJObject()

proc lowLevel(): (LowLevelCodeVM, MockBackendService) =
  ## The Low-Level Code pane holding two instructions of `src/main.nr`.
  let mock = newMockBackendService(autoRespond = true)
  let vm = createLowLevelCodeVM(storeOver(mock))
  vm.setInstructions(@[
    LowLevelInstruction(name: "push", offset: 1, highLevelPath: "src/main.nr",
                        highLevelLine: 12),
    LowLevelInstruction(name: "add", offset: 6, highLevelPath: "src/main.nr",
                        highLevelLine: 13)])
  (vm, mock)

proc write(content: string; ticks: uint64; index: int): TerminalOutputEvent =
  ## Terminal write `index`, at `ticks`, which is the event log's event
  ## `100 + index`.
  TerminalOutputEvent(content: content, rrTicks: ticks, eventIndex: index,
                      logIndex: 100 + index)

proc event(id: uint64; index: int): EventLogRow =
  EventLogRow(eventId: id, eventIndex: index, kind: "storageWrite",
              file: "/src/vault.sol", line: 12, rrTicks: id * 10)

suite "an element that does not name what it is pressed on is declined":
  test "a press on a point-list element with no point index selects no point":
    let mock = newMockBackendService(autoRespond = true)
    let vm = createPointListVM(storeOver(mock))
    vm.points.val = @[
      PointListEntry(kind: "breakpoint", label: "a", enabled: true),
      PointListEntry(kind: "breakpoint", label: "b", enabled: true)]
    check not pressPointList(vm, "point-list.select", noAttributes())
    check vm.selectedPoint.val.isNone
    # CONTROL: the second point's own element selects the second point.
    check pressPointList(vm, "point-list.select",
                         reader({"data-point-index": "1"}))
    check vm.selectedPoint.val == some(1)

  test "a press on an instruction element with no row index goes nowhere":
    let (vm, mock) = lowLevel()
    mock.clearReceivedCommands()
    check not performPanePress(PaneVMs(lowLevelCode: vm),
                               "low-level.go-to-source-line", noAttributes())
    check mock.findCommand("ct/source-line-jump").isNone

suite "a terminal line pressed past its text":
  test "goes to the write that completed the line":
    let mock = newMockBackendService(autoRespond = true)
    let vm = createTerminalOutputVM(storeOver(mock))
    vm.setEvents(@[write("one\n", 10, 0), write("two\n", 20, 1),
                   write("three\n", 30, 2)])
    mock.clearReceivedCommands()
    # Past its text the line names no write of its own, only its last one.
    check pressTerminalOutput(vm, "terminal-output.jump-to-write",
                              reader({"data-last-event-index": "1"}))
    check mock.findCommand("ct/event-jump").isSome
    let jump = mock.sentArgs("ct/event-jump")
    check jump{"directLocationRRTicks"}.getInt(-1) == 20
    check jump{"eventIndex"}.getInt(-1) == 101

  test "CONTROL: a fragment's own write wins over the line's last one":
    let mock = newMockBackendService(autoRespond = true)
    let vm = createTerminalOutputVM(storeOver(mock))
    vm.setEvents(@[write("one\n", 10, 0), write("two\n", 20, 1),
                   write("three\n", 30, 2)])
    mock.clearReceivedCommands()
    check pressTerminalOutput(vm, "terminal-output.jump-to-write",
                              reader({"data-event-index": "2",
                                      "data-last-event-index": "1"}))
    check mock.findCommand("ct/event-jump").isSome
    check mock.sentArgs("ct/event-jump"){"directLocationRRTicks"}.getInt(-1) == 30

suite "a press on the event log's loaded window":
  test "a row of a window that starts past the first event is the row pressed":
    let mock = newMockBackendService(autoRespond = true)
    let store = storeOver(mock)
    let vm = createEventLogVM(store)
    store.applyEventLogRows(@[event(7, 40), event(8, 41), event(9, 42)], 20,
                            recordsTotal = 60)
    mock.clearReceivedCommands()
    # The row the view draws at position 21 is the window's second: event 41.
    check pressEventLog(vm, "event-log.jump", reader({"data-position": "21"}))
    check "selected" in vm.rowClass(21).split(' ')
    check "selected" notin vm.rowClass(20).split(' ')
    check mock.findCommand("ct/event-jump").isSome
    let jump = mock.sentArgs("ct/event-jump")
    check jump{"eventIndex"}.getInt(-1) == 41
    check jump{"eventId"}.getInt(-1) == 8

suite "the Low-Level Code pane's presses reach it through the pane dispatch":
  test "a press on the sync toggle turns the sync off, and again on":
    let (vm, _) = lowLevel()
    let vms = PaneVMs(lowLevelCode: vm)
    check vm.syncSettings.val.enabled       # on by default
    check performPanePress(vms, "low-level.toggle-sync", noAttributes())
    check not vm.syncSettings.val.enabled
    check performPanePress(vms, "low-level.toggle-sync", noAttributes())
    check vm.syncSettings.val.enabled

  test "a press on an instruction goes to the source line it was generated from":
    let (vm, mock) = lowLevel()
    mock.clearReceivedCommands()
    check performPanePress(PaneVMs(lowLevelCode: vm),
                           "low-level.go-to-source-line",
                           reader({"data-low-level-row": "1"}))
    check mock.findCommand("ct/source-line-jump").isSome
    let jump = mock.sentArgs("ct/source-line-jump")
    check jump{"path"}.getStr == "src/main.nr"
    check jump{"line"}.getInt(-1) == 13

  test "CONTROL: with the pane not mounted, its press is declined":
    check not performPanePress(PaneVMs(), "low-level.toggle-sync",
                               noAttributes())
