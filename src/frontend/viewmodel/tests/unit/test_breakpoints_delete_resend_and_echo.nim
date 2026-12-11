## Breakpoint requests that must not change more than they were asked to
## (`sdk/breakpoints`).
##
## Three promises of the breakpoint producer that the existing suite never
## reached:
##
##   * `deleteBreakpoint` is never a toggle. Deleting on a line that holds no
##     breakpoint returns false and sends nothing. It must not add a
##     breakpoint there, which is what a toggle on an empty line would do.
##   * A file is one file however many breakpoints it holds. DAP's
##     `setBreakpoints` replaces a source's whole set
##     (https://microsoft.github.io/debug-adapter-protocol/specification#Requests_SetBreakpoints),
##     so `breakpointFiles` lists each file once, and resending or clearing
##     sends one request per file, not one per breakpoint.
##   * An engine answer can echo a `column` for every breakpoint it binds. A
##     whole-line breakpoint must stay a whole-line one. Only an anchored
##     (column) breakpoint takes the column the engine echoes.
##
## Each case guards a behaviour that a mutation of the module once got past.
## The backend is a `MockBackendService` standing in for the DAP transport. The
## assertions are on the requests the engine would receive and on the rows the
## store holds.

import std/[json, options, unittest]

import isonim/core/[signals, async_compat]

import backend/[backend_service, mock_backend]
import store/[replay_data_store, types]
import sdk/breakpoints

proc rowsOf(store: ReplayDataStore; path: string): seq[PointListEntry] =
  ## `path`'s breakpoint rows, as the point list holds them.
  for r in store.pointList.rows.val:
    if r.kind == PointKindBreakpoint and r.path == path:
      result.add r

proc sentPaths(mock: MockBackendService): seq[string] =
  ## The source path of every `setBreakpoints` the mock received, in order.
  for c in mock.receivedCommands:
    if c.command == "setBreakpoints":
      result.add c.args["source"]["path"].getStr

suite "deleting a breakpoint is never a toggle":
  test "deleting on a line with no breakpoint sends nothing and adds nothing":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    store.applyVerifiedBreakpoints("/src/h.nim", @[2])
    mock.clearReceivedCommands()
    check not store.deleteBreakpoint("/src/h.nim", 5)
    check mock.findCommand("setBreakpoints").isNone
    let rows = store.rowsOf("/src/h.nim")
    check rows.len == 1
    check rows.len == 1 and rows[0].line == 2
    check store.breakpointAt("/src/h.nim", 5).isNone

  test "deleting in a file with no breakpoints at all sends nothing":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    check not store.deleteBreakpoint("/src/empty.nim", 3)
    check mock.receivedCommands.len == 0
    check store.rowsOf("/src/empty.nim").len == 0

suite "a file is one file, however many breakpoints it holds":
  test "a file with several breakpoints is listed once":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    store.applyVerifiedBreakpoints("/src/e.nim", @[1, 4, 9])
    store.applyVerifiedBreakpoints("/src/f.nim", @[2])
    check store.breakpointFiles() == @["/src/e.nim", "/src/f.nim"]
    check store.breakpointFiles("/src/e.nim") == @["/src/e.nim"]

  test "resending and clearing send one request per file":
    # The answers are held back, so every request in this case is made from
    # the set the store held before it, on both backends alike.
    let mock = newMockBackendService()
    mock.deferResponses = true
    let store = createReplayDataStore(mock.toBackendService())
    store.applyVerifiedBreakpoints("/src/e.nim", @[1, 4, 9])
    store.applyVerifiedBreakpoints("/src/f.nim", @[2])
    store.resendBreakpoints()
    check mock.sentPaths == @["/src/e.nim", "/src/f.nim"]
    mock.clearReceivedCommands()
    store.clearBreakpoints()
    check mock.sentPaths == @["/src/e.nim", "/src/f.nim"]
    check store.rowsOf("/src/e.nim").len == 0

suite "an echoed column anchors only an anchored breakpoint":
  test "the answer keeps a line breakpoint whole-line and moves a column one":
    let plan = @[BreakpointSpec(line: 5, enabled: true),
                 BreakpointSpec(line: 8, column: 4, enabled: true)]
    let body = %*{"breakpoints": [
      {"verified": true, "line": 5, "column": 3},
      {"verified": true, "line": 8, "column": 6}]}
    let held = answeredBreakpoints(plan, body)
    check held.len == 2
    check breakpointAt(held, 5).isSome
    check breakpointAt(held, 5).isSome and breakpointAt(held, 5).get.column == 0
    check breakpointAt(held, 8).isSome and breakpointAt(held, 8).get.column == 6

  test "a gutter click stays a whole-line breakpoint when the engine echoes a column":
    let mock = newMockBackendService()
    mock.expect("setBreakpoints", %*{"type": "response",
      "command": "setBreakpoints", "success": true,
      "body": {"breakpoints": [{"verified": true, "line": 7, "column": 5}]}})
    let store = createReplayDataStore(mock.toBackendService())
    store.toggleBreakpoint("/src/k.nim", 7)
    drainPlatformCallbacks()
    let rows = store.rowsOf("/src/k.nim")
    check rows.len == 1
    check rows.len == 1 and rows[0].resolution == "verified"
    check rows.len == 1 and rows[0].column == 0
    check rows.len == 1 and rows[0].label == "k.nim:7"
