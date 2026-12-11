## The tracepoint rows of the Breakpoints & Tracepoints pane
## (`sdk/tracepoints.nim`): a breakpoint and a tracepoint on the same line are
## two different points the user set, and each keeps its own row.
##
## The guarded behaviour, which a mutation of the module once got past without
## any suite here noticing: the lookups that find "the tracepoint at
## `path:line`" (`tracepointRowAt`, `heldTracepointLocation`, and through them
## `declareTracepoint`) look at tracepoint rows only. Taking the breakpoint's
## row for the tracepoint's would make declaring a tracepoint on a breakpoint's
## line relabel the breakpoint with the tracepoint's expression instead of
## adding a tracepoint row, and the pane would lose a point the user set.
##
## Driven over a real `ReplayDataStore`. The breakpoint row is written the way
## every front-end writes one, by the store's one decoder of the engine's
## answer (`applyVerifiedBreakpoints`). `MockBackendService` is only the
## transport the store's constructor requires: nothing here sends a request.
##
## Compile and run, on BOTH backends:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_tracepoints_on_a_breakpoint_line.nim
##   nim js -d:nodejs -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_tracepoints_on_a_breakpoint_line.nim

import std/[options, unittest]

import isonim/core/signals

import backend/[backend_service, mock_backend]
import store/[replay_data_store, types]
import sdk/tracepoints

const
  MainRb = "/src/main.rb"
  SharedLine = 19
    ## The line that carries both points.

proc storeWithBreakpointAt(line: int): ReplayDataStore =
  ## A store holding one engine-verified breakpoint at `MainRb:line`.
  result = createReplayDataStore(
    newMockBackendService(autoRespond = true).toBackendService())
  result.applyVerifiedBreakpoints(MainRb, [line])

proc kindsAt(store: ReplayDataStore; line: int): seq[string] =
  ## The kinds of the pane's rows at `MainRb:line`, in order.
  for r in store.pointList.rows.val:
    if r.path == MainRb and r.line == line:
      result.add r.kind

proc breakpointRowAt(store: ReplayDataStore; line: int): PointListEntry =
  ## The breakpoint row at `MainRb:line`; a default entry when there is none.
  for r in store.pointList.rows.val:
    if r.kind == PointKindBreakpoint and r.path == MainRb and r.line == line:
      return r

suite "a breakpoint's row is never taken for a tracepoint's":

  test "a line holding only a breakpoint holds no tracepoint":
    let store = storeWithBreakpointAt(SharedLine)
    check store.kindsAt(SharedLine) == @[PointKindBreakpoint]
    check store.tracepointRowAt(MainRb, SharedLine).isNone
    check store.heldTracepointLocation(MainRb, SharedLine, []).isNone

  test "declaring a tracepoint on a breakpoint's line adds a row of its own":
    let store = storeWithBreakpointAt(SharedLine)
    let before = store.breakpointRowAt(SharedLine)
    store.declareTracepoint(MainRb, SharedLine, "log(s1)")
    check store.pointList.rows.val.len == 2
    check store.kindsAt(SharedLine) ==
      @[PointKindBreakpoint, PointKindTracepoint]
    # The breakpoint's row is as the engine's answer left it.
    let after = store.breakpointRowAt(SharedLine)
    check after.kind == PointKindBreakpoint
    check after.label == before.label
    check after.expression == ""
    check after.resolution == before.resolution
    # The tracepoint's row is the one found at the line.
    let row = store.tracepointRowAt(MainRb, SharedLine)
    check row.isSome
    check row.isSome and row.get.kind == PointKindTracepoint
    check row.isSome and row.get.expression == "log(s1)"
    check row.isSome and row.get.resolution == DeclaredTracepointResolution

  test "closing that tracepoint removes its row and keeps the breakpoint's":
    let store = storeWithBreakpointAt(SharedLine)
    store.declareTracepoint(MainRb, SharedLine, "log(s1)")
    check store.removeDeclaredTracepoint(MainRb, SharedLine)
    check store.kindsAt(SharedLine) == @[PointKindBreakpoint]
    check store.tracepointRowAt(MainRb, SharedLine).isNone
