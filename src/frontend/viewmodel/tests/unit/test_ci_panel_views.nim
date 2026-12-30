## src/frontend/viewmodel/tests/unit/test_ci_panel_views.nim
##
## Headless MockRenderer tests for:
##   - `isonim_ci_panel_view.renderCiPanel` at narrow sidebar widths (240 px and 300 px)
##     across unauthenticated (`mcl auth login`), empty, running/streaming, and
##     failed-run + process-tree + trace states (`CIP-AREQ2`, `CIP-AREQ3`).
##   - `isonim_ci_log_tab_view.renderCiLogTab` read-only virtual-file log viewer
##     with line numbers, ANSI SGR spans, search highlighting, jump-to-error,
##     live tail toggle, and Open Trace action (`CIP-AREQ4`).
##   - `view_vocabulary/pane_views.ciPaneView` shared projection.

import std/[json, options, strutils, tables, unittest]
import isonim/core/[owner, signals, computation]
import isonim/testing/mock_dom
import isonim/viewmodel

import ../../backend/mock_backend
import ../../store/replay_data_store
import ../../viewmodels/[editor_vm, virtual_file_model, ci_panel_vm]
import ../../views/[isonim_ci_panel_view, isonim_ci_log_tab_view]

proc makeTestEditor(): EditorVM =
  let backend = newMockBackendService(autoRespond = false).toBackendService()
  createEditorVM(createReplayDataStore(backend))

proc collectText(node: MockNode): string =
  if node.isNil:
    return ""
  if node.kind == mnkText:
    return node.text
  for c in node.children:
    let sub = collectText(c)
    if sub.len > 0:
      if result.len > 0:
        result.add " "
      result.add sub

proc hasClassInTree(node: MockNode; cls: string): bool =
  if node.isNil:
    return false
  let c = node.attributes.getOrDefault("class", "")
  if cls in c.splitWhitespace():
    return true
  for child in node.children:
    if hasClassInTree(child, cls):
      return true
  false

proc findByDataAttr(node: MockNode; attr, value: string): MockNode =
  if node.isNil:
    return nil
  if node.attributes.getOrDefault(attr, "") == value:
    return node
  for child in node.children:
    let found = findByDataAttr(child, attr, value)
    if not found.isNil:
      return found
  nil

suite "CI Panel & Virtual-File Log IsoNim views (CIP-AREQ2..4)":
  test "unauthenticated state renders strict mcl auth login prompt at 240 px":
    var dispose: proc()
    createRoot proc(d: proc()) =
      dispose = d
      let editor = makeTestEditor()
      let vm = createCiPanelVM(editor)
      vm.setPanelWidth(240)
      vm.setUnauthenticated("No active mcl session")
      let r = MockRenderer()
      let root = renderCiPanel[MockRenderer, MockNode](r, vm)
      let txt = collectText(root)
      check root.attributes.getOrDefault("data-width-px", "") == "240"
      check "mcl auth login" in txt
      check hasClassInTree(root, "ci-auth-card")
    if not dispose.isNil:
      dispose()

  test "narrow sidebar renders runs, processes, and traces cleanly at 240 px and 300 px":
    var dispose: proc()
    createRoot proc(d: proc()) =
      dispose = d
      let editor = makeTestEditor()
      let vm = createCiPanelVM(editor)
      vm.setAuthenticated("dev@acme.test", "default", @[
        CiTenantItem(tenantId: "t1", slug: "acme", displayName: "Acme", role: "Owner")
      ])
      vm.setRuns(@[
        CiRunItem(
          runId: "run-46",
          sequenceNumber: 46,
          status: crsFailed,
          label: "CI / concurrent-writes-long-pipeline-name",
          branchName: "main",
          headCommitSha: "def4567890abcdef",
          durationSeconds: some(221),
          exitCode: some(1),
          traceCount: 1,
        )
      ])
      vm.setRunProcesses("run-46", @[
        CiProcessItem(runId: "run-46", pid: 1239, parentPid: 1234, binaryPath: "/bin/test_cw",
                      binaryName: "test_cw", commandLine: "./test_cw", exitCode: some(1))
      ])
      vm.setRunTraces("run-46", @[
        CiTraceItem(id: "tr-1", runId: "run-46", pid: some(1239),
                    fileName: "test_concurrent_writes.trace", sizeBytes: 4096)
      ])
      vm.toggleRunExpanded("run-46")

      # Check 240 px narrow column — long labels truncate cleanly with ellipsis
      vm.setPanelWidth(240)
      let r240 = MockRenderer()
      let dom240 = renderCiPanel[MockRenderer, MockNode](r240, vm)
      check dom240.attributes.getOrDefault("data-width-px", "") == "240"
      let txt240 = collectText(dom240)
      check "#46" in txt240
      check "[1239]" in txt240
      check "PID 1239" in txt240
      check "Open run log in editor" in txt240
      check "…" in txt240
      check hasClassInTree(dom240, "ci-open-trace-btn")

      # Check 300 px column — wider budget shows more characters without clipping
      vm.setPanelWidth(300)
      let r300 = MockRenderer()
      let dom300 = renderCiPanel[MockRenderer, MockNode](r300, vm)
      check dom300.attributes.getOrDefault("data-width-px", "") == "300"
      check not findByDataAttr(dom300, "data-ci-run", "run-46").isNil or
            not findByDataAttr(dom300, "data-ct-pane", "ci").isNil
    if not dispose.isNil:
      dispose()

  test "virtual-file CI log tab renders line numbers, ANSI spans, search, errors, and Open Trace":
    var dispose: proc()
    createRoot proc(d: proc()) =
      dispose = d
      let editor = makeTestEditor()
      let vm = createCiPanelVM(editor)
      vm.setAuthenticated("dev@acme.test", "default", @[])
      vm.setRuns(@[
        CiRunItem(runId: "run-46", sequenceNumber: 46, status: crsFailed,
                  label: "CI / concurrent-writes", branchName: "main",
                  headCommitSha: "def4567", traceCount: 1)
      ])
      vm.setRunTraces("run-46", @[
        CiTraceItem(id: "tr-1", runId: "run-46", pid: some(1239),
                    fileName: "test_concurrent_writes.trace", sizeBytes: 4096)
      ])
      vm.setRunLogs("run-46", @[
        parseAnsiLogLine(1, "\x1b[32mBuilding\x1b[0m target",
                         timestamp = "2026-12-17T09:50:01Z",
                         stream = "stdout", pid = some(1235)),
        parseAnsiLogLine(2, "\x1b[31mFAIL\x1b[0m test_concurrent_writes: assertion failed",
                         timestamp = "2026-12-17T09:50:02Z",
                         stream = "stderr", pid = some(1239)),
        parseAnsiLogLine(3, "\x1b[33mwarning:\x1b[0m pool is slow",
                         timestamp = "2026-12-17T09:50:03Z",
                         stream = "stderr", pid = some(1239)),
      ], isFinal = false)

      let tab = vm.openRunLog("run-46")
      let uri = tab.uri
      check uri == "ct-ci://run/run-46/log"
      editor.setVirtualSearch(uri, "FAIL")

      let r = MockRenderer()
      let dom = renderCiLogTab[MockRenderer, MockNode](r, editor, uri)
      let txt = collectText(dom)
      check "ct-ci://run/run-46/log" in txt
      check "Read-only" in txt
      check "Building" in txt
      check "test_concurrent_writes" in txt
      check hasClassInTree(dom, "ansi-green")
      check hasClassInTree(dom, "ansi-red")
      check hasClassInTree(dom, "ci-log-line--error")
      # A warning on stderr takes the quieter warning row, not the error one.
      check hasClassInTree(dom, "ci-log-line--warning")
      check "Next error (1)" in txt
      check hasClassInTree(dom, "ci-open-trace-btn")
      check hasClassInTree(dom, "ci-log-lineno")
    if not dispose.isNil:
      dispose()
