## test_editor_surface_contracts.nim — the promises `view_vocabulary/
## editor_surface` makes in its doc comments, each driven through the module's
## public procs and read back off the value they return.
##
## The cases hold:
##
##   * the EDIT-mode surface (`editorSurfaceForProject`, over
##     `editorSurfaceForDocument`): the per-line status is reported as degraded
##     while there is no point to draw and rendered once there is one; the
##     working tree is never certified (`epUnverified` on every medium); and
##     `mutable` is the contract AND the medium, so a medium with no text
##     buffer is read-only and says so in `notice`;
##   * `flowValuesByLine` answers the flow's values only while the overlay is
##     shown, and nothing while it is hidden;
##   * `followAndRequest` scrolls FIRST and asks for what the NEW window lacks;
##   * `editorSurfaceFor` with no session reports `NoSessionReport`, draws no
##     row and degrades all four concerns;
##   * `revisionLabelOf` labels a revision that has a generation OR a digest,
##     and only the bare generation-0 revision gets no label;
##   * `editorPointsOf` keeps every row from line 1 and skips a row with no
##     line.
##
## The store, ViewModels and surface builders are the shipped ones. The only
## stand-in is `MockBackendService` for the DAP transport, as in
## `test_editor_surface_web_terminal.nim`. The file runs on the C and the JS
## backends, so it uses no file IO and no C-only stdlib.

import std/[strutils, tables, unittest]
import ../../../../common/assertion_tally

import isonim/core/[signals, computation, async_compat]

import backend/[backend_service, mock_backend]
import store/[replay_data_store, types]
import store/degraded_state
import viewmodels/[editor_vm, source_vm, flow_vm]
import ../../../view_vocabulary/editor_surface
import ../../../../common/value_presentation

var countedAssertions = 0
const ExpectedAssertions = 32

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Path = "/src/main.py"
  Text = "def main():\n    x = 1\n    y = x + 1\n    print(y)\n"
  LongPath = "/src/long.py"
  LongFileLines = 200

proc buildStore(): ReplayDataStore =
  let mock = newMockBackendService(autoRespond = true)
  createReplayDataStore(mock.toBackendService())

proc renderedAt(values: Table[int, seq[EditorValue]]; line: int): string =
  ## One line's flow values as `name=value;` pairs, so a case compares one
  ## string rather than indexing a seq that may be empty.
  for v in values.getOrDefault(line):
    result.add v.name & "=" & v.value & ";"

proc onlyRequest(requests: seq[SourceLineRequest]): SourceLineRequest =
  ## The single request, or an empty one (line 0) when there is not exactly
  ## one, so a wrong answer fails the checks below instead of an index.
  if requests.len == 1: requests[0] else: SourceLineRequest()

suite "the edit-mode surface says what it drew and what the medium allows":

  test "with no point to draw, the per-line status is reported, not claimed":
    let bare = editorSurfaceForProject(Path, Text, "gpui", mutableHere = false)
    ck bare.support[ecLineStatus] == esDegraded
    ck ecLineStatus in reportedConcerns(bare)
    let marked = editorSurfaceForProject(Path, Text, "gpui",
      mutableHere = false,
      points = [EditorPoint(path: Path, line: 2, kind: epkBreakpoint,
                            enabled: true)])
    ck marked.support[ecLineStatus] == esRendered
    ck ecLineStatus notin reportedConcerns(marked)
    ck marked.rowAt(2).mark == emBreakpoint

  test "the working tree is never certified as the recording's copy":
    # Unverified on a medium that can write and on one that cannot: the
    # provenance is about which copy this is, not about the medium.
    ck editorSurfaceForProject(Path, Text, "gpui",
                               mutableHere = false).provenance == epUnverified
    ck editorSurfaceForProject(Path, Text, "terminal",
                               mutableHere = true).provenance == epUnverified

  test "a medium with no text buffer is read-only and says so; one with a buffer is writable":
    let readOnly = editorSurfaceForProject(Path, Text, "gpui",
                                           mutableHere = false)
    ck not readOnly.mutable
    ck readOnly.notice.len > 0 and "gpui" in readOnly.notice
    let writable = editorSurfaceForProject(Path, Text, "terminal",
                                           mutableHere = true)
    ck writable.mutable
    ck writable.notice.len == 0

suite "the debug-mode surface and the helpers it is built from":

  test "the flow's values are answered per line only while the overlay is shown":
    let store = buildStore()
    let flow = createFlowVM(store)
    flow.setSteps([
      FlowStepEntry(step: 1, location: "main.py:2", line: 2, expression: "x",
                    afterValue: "1"),
      FlowStepEntry(step: 2, location: "main.py:3", line: 3, expression: "y",
                    beforeValue: "1", afterValue: "2")])
    let shown = flowValuesByLine(flow, Path, 0, visible = true)
    # The value before the step where there is one, else the value after it.
    ck renderedAt(shown, 2) == "x=1;"
    ck renderedAt(shown, 3) == "y=1;"
    let hidden = flowValuesByLine(flow, Path, 0, visible = false)
    ck hidden.len == 0

  test "following the execution pointer requests the window it scrolled to":
    let store = buildStore()
    let editor = createEditorVM(store)
    let source = createSourceVM(store, editor)
    store.updateDebuggerPosition(1'u64, LongPath, 5)
    drainPlatformCallbacks()
    source.setOverscan(0)
    source.setViewport(Viewport(rows: 10, cols: 80, firstRow: 0))
    var firstPage: seq[string] = @[]
    for i in 1 .. 10:
      firstPage.add "line " & $i
    ck source.fulfill(source.revision.val, 1, firstPage, LongFileLines)
    # The window at the old stop is fully held, so it asks for nothing.
    ck source.requestMissing().len == 0
    # A stop far below the viewport: the editor scrolls to it, and what it
    # asks for is the window around the new stop.
    store.updateDebuggerPosition(2'u64, LongPath, 150)
    drainPlatformCallbacks()
    let requests = source.followAndRequest()
    let request = onlyRequest(requests)
    ck requests.len == 1
    ck request.path == LongPath
    ck request.firstLine == source.windowFirstLine.val
    ck request.lastLine == source.windowLastLine.val
    ck request.firstLine <= 150 and 150 <= request.lastLine

  test "with no session the surface reports it, draws no row and degrades every concern":
    let s = editorSurfaceFor(nil, nil, nil, nil, savVerified, tuiValueBudget(),
                             "terminal")
    ck s.report == NoSessionReport
    ck s.rows.len == 0
    ck s.medium == "terminal"
    ck reportedConcerns(s) == EditorConcerns

  test "a revision is labelled whenever it carries a generation or a digest":
    ck revisionLabelOf(SourceRevision(path: Path, sourceGeneration: 3)) == "@3"
    ck revisionLabelOf(SourceRevision(path: Path, sourceDigest: "ab12")) ==
      "@0#ab12"
    ck revisionLabelOf(SourceRevision(path: Path, sourceGeneration: 2,
                                      sourceDigest: "ff")) == "@2#ff"
    ck revisionLabelOf(SourceRevision(path: Path)) == ""

  test "point rows become editor points from line 1 on; a row with no line is skipped":
    let points = editorPointsOf([
      PointListEntry(kind: PointKindBreakpoint, path: Path, line: 1,
                     enabled: true),
      PointListEntry(kind: PointKindTracepoint, path: Path, line: 0,
                     enabled: true),
      PointListEntry(kind: PointKindTracepoint, path: Path, line: 4,
                     enabled: false)])
    ck points.len == 2
    let first = if points.len > 0: points[0] else: EditorPoint()
    ck first.line == 1 and first.kind == epkBreakpoint and first.enabled
    let second = if points.len > 1: points[1] else: EditorPoint()
    ck second.line == 4 and second.kind == epkTracepoint and
       not second.enabled

whenEveryTestRan "the suite ran every assertion":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
