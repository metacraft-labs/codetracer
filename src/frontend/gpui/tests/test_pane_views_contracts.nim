## test_pane_views_contracts.nim — the promises `view_vocabulary/pane_views`
## makes in its doc comments about five panes, each driven through the pane's
## public view proc over a real ViewModel and read back off the `ViewNode`
## tree it returns.
##
## The cases hold:
##
##   * event log: an output cell shows the event's text WITHOUT its line
##     terminator (`\n` or `\r\n`), so no medium draws a blank line under
##     every event;
##   * tracepoint list: a point with no line is listed but `disabled`, so
##     every medium's motion skips it as a jump target;
##   * debug controls: each transport button is enabled exactly when the
##     ViewModel says its action is legal (`transportAvailable`), and
##     run-to-entry is always enabled;
##   * state: a variable row reads `name` + `VariableLabelSeparator` +
##     value, and the tree offers at most `MaxTreeRows` variables, the first
##     ones in order;
##   * flow: with no steps, the pane says whether the flow is still loading
##     or has loaded with nothing.
##
## The store and the ViewModels are the shipped ones. The only stand-in is
## `MockBackendService` for the DAP transport.

import std/[json, unittest]
import ../../../common/assertion_tally

import isonim/core/async_compat
import isonim/core/[signals, computation]
import codetracer_embed
import viewmodels/point_list_vm
import view_vocabulary/pane_views
import ../../../common/view_vocabulary
import ../../../common/value_presentation

var countedAssertions = 0
const ExpectedAssertions = 26

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const SourcePath = "/src/main.py"

proc buildStore(): ReplayDataStore =
  let mock = newMockBackendService(autoRespond = true)
  createReplayDataStore(mock.toBackendService())

# Readers that answer an empty value instead of indexing past the end, so a
# wrong tree fails a check rather than stopping the test binary.

proc cellAt(table: ViewNode; row, column: int): string =
  if row >= 0 and row < table.rows.len and column >= 0 and
     column < table.rows[row].len:
    table.rows[row][column]
  else: ""

proc optionAt(list: ViewNode; i: int): ViewOption =
  if i >= 0 and i < list.options.len: list.options[i] else: ViewOption()

proc buttonState(root: ViewNode; id: string): string =
  ## "enabled", "disabled" or "missing" for the button child named `id`.
  for c in root.children:
    if c.id == id and c.kind == pkButton:
      return (if c.disabled: "disabled" else: "enabled")
  "missing"

proc treeOf(view: PaneView): ViewNode =
  ## The state pane's variables tree: the one child of its collapsible.
  if view.root.children.len > 0: view.root.children[0]
  else: viewTreeNode("missing", "")

proc labelAt(tree: ViewNode; i: int): string =
  if i >= 0 and i < tree.children.len: tree.children[i].label else: ""

suite "the event log pane":

  test "an output cell shows the event's text without its line terminator":
    let store = buildStore()
    let vm = createEventLogVM(store)
    var events = newJArray()
    events.add %*{"eventIndex": 0, "kind": 0, "stdout": true,
                  "content": "2 + 3 = 5\n", "directLocationRRTicks": 10}
    events.add %*{"eventIndex": 1, "kind": 0, "stdout": true,
                  "content": "done\r\n", "directLocationRRTicks": 20}
    store.applyEventLogResponse(%*{"total": 2, "events": events}, 0)
    drainPlatformCallbacks()
    let view = eventLogPaneView(vm)
    let output = vm.columns.val.visibleColumns.find(elcOutput)
    ck view.root.kind == pkTable
    ck output >= 0
    ck view.root.rows.len == 2
    ck cellAt(view.root, 0, output) == "2 + 3 = 5"
    ck cellAt(view.root, 1, output) == "done"

suite "the tracepoint list pane":

  test "a point with no line is listed but cannot be chosen":
    let store = buildStore()
    let vm = createPointListVM(store)
    vm.setPoints([
      PointListEntry(kind: PointKindTracepoint, label: "log x",
                     path: SourcePath, line: 3, enabled: true),
      PointListEntry(kind: PointKindTracepoint, label: "log y",
                     path: SourcePath, line: 0, enabled: true)])
    drainPlatformCallbacks()
    let view = tracepointsPaneView(vm)
    ck view.root.kind == pkList
    ck view.root.options.len == 2
    ck not optionAt(view.root, 0).disabled
    ck optionAt(view.root, 1).disabled

suite "the debug controls pane":

  test "a transport button is enabled exactly when its action is legal at this stop":
    let store = buildStore()
    let vm = createDebugControlsVM(store)
    drainPlatformCallbacks()
    let idle = debugControlsPaneView(vm)
    var buttons = 0
    var agreeing = 0
    for c in idle.root.children:
      if c.kind == pkButton:
        inc buttons
        let action = c.id["debugControls.".len .. ^1]
        if c.disabled == not vm.transportAvailable(action):
          inc agreeing
    ck buttons == TransportActions.len
    ck agreeing == buttons
    # An idle debugger can step forward and continue; run-to-entry is legal
    # at every stop.
    ck buttonState(idle.root, "debugControls.next") == "enabled"
    ck buttonState(idle.root, "debugControls.continue") == "enabled"
    ck buttonState(idle.root, "debugControls.run-to-entry") == "enabled"
    # While the debugger runs, neither a step nor a continue is legal.
    store.debugger.val = DebuggerState(status: dsRunning)
    drainPlatformCallbacks()
    let running = debugControlsPaneView(vm)
    ck buttonState(running.root, "debugControls.next") == "disabled"
    ck buttonState(running.root, "debugControls.continue") == "disabled"
    ck buttonState(running.root, "debugControls.run-to-entry") == "enabled"

suite "the state pane":

  test "a variable row reads its name, the separator, then its value":
    ck variableLabel("total", "7") == "total: 7"
    let store = buildStore()
    let vm = createStateVM(store)
    store.updateDebuggerPosition(1'u64, SourcePath, 1)
    store.locals.locals.val = @[Variable(name: "x", value: "42",
                                         typeName: "int")]
    drainPlatformCallbacks()
    let tree = treeOf(statePaneView(vm, GpuiPanelBudget))
    ck tree.children.len == 1
    ck labelAt(tree, 0) == "x: 42"

  test "the tree offers at most MaxTreeRows variables, the first ones in order":
    let store = buildStore()
    let vm = createStateVM(store)
    store.updateDebuggerPosition(1'u64, SourcePath, 1)
    var vars: seq[Variable] = @[]
    for i in 0 ..< MaxTreeRows + 5:
      vars.add Variable(name: "v" & $i, value: $i, typeName: "int")
    store.locals.locals.val = vars
    drainPlatformCallbacks()
    ck vm.currentVariables.val.len == MaxTreeRows + 5
    let tree = treeOf(statePaneView(vm, GpuiPanelBudget))
    ck tree.children.len == MaxTreeRows
    ck labelAt(tree, MaxTreeRows - 1) ==
      variableLabel("v" & $(MaxTreeRows - 1), $(MaxTreeRows - 1))

suite "the flow pane":

  test "an empty flow says whether it is still loading or has loaded nothing":
    let store = buildStore()
    let vm = createFlowVM(store)
    vm.loadingState.val = lsLoading
    let loading = flowPaneView(vm)
    ck loading.report == "flow is still loading"
    ck loading.root.kind == pkText and loading.root.text == loading.report
    vm.loadingState.val = lsIdle
    let settled = flowPaneView(vm)
    ck settled.report == "no flow steps have been loaded"

whenEveryTestRan "the suite ran every assertion":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
