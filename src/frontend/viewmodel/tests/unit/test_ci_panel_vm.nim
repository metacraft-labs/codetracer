## tests/unit/test_ci_panel_vm.nim
##
## Headless ViewModel unit and integration tests for `CiPanelVM`,
## `virtual_file_model`, and `EditorVM` virtual-file log tabs (`CIP-AREQ2`,
## `CIP-AREQ3`, `CIP-AREQ4`).
##
## Runs identically under Native C (`just test-vm-unit`) and JS (`just test-vm-unit-js`)
## with zero DOM, browser, or network dependencies.

import std/[json, options, strutils, unittest]

import isonim/core/[signals, computation]
import isonim/viewmodel
import ../../backend/mock_backend
import ../../store/replay_data_store
import ../../viewmodels/[editor_vm, ci_panel_vm, virtual_file_model]

proc newTestStore(): ReplayDataStore =
  createReplayDataStore(newMockBackendService().toBackendService())

const
  SampleProjectsJson = """
{
  "items": [
    {
      "id": "11111111-1111-1111-1111-111111111111",
      "slug": "acme-codetracer",
      "displayName": "acme/codetracer",
      "repositoryUrl": "https://github.com/acme/codetracer",
      "defaultBranch": "agents",
      "isRegistered": true,
      "runCount": 47
    },
    {
      "id": "22222222-2222-2222-2222-222222222222",
      "slug": "acme-payments-engine",
      "displayName": "acme/payments-engine",
      "repositoryUrl": "https://github.com/acme/payments-engine",
      "defaultBranch": "main",
      "isRegistered": true,
      "runCount": 12
    }
  ]
}
"""

  SampleRunsJson = """
{
  "items": [
    {
      "runId": "aaaa0001-0000-0000-0000-000000000047",
      "tenantId": "99999999-0000-0000-0000-000000000001",
      "projectId": "11111111-1111-1111-1111-111111111111",
      "sequenceNumber": 47,
      "status": "Running",
      "repositoryUrl": "https://github.com/acme/codetracer",
      "headCommitSha": "abc1234567890abcdef",
      "branchName": "feat/very-long-narrow-sidebar-branch-name",
      "label": "CI / integration-test-suite (ubuntu-latest-x86_64)",
      "processMonitoring": true,
      "queuedAt": "2026-12-17T10:15:00Z",
      "startedAt": "2026-12-17T10:15:02Z",
      "durationSeconds": 135
    },
    {
      "runId": "aaaa0002-0000-0000-0000-000000000046",
      "tenantId": "99999999-0000-0000-0000-000000000001",
      "projectId": "11111111-1111-1111-1111-111111111111",
      "sequenceNumber": 46,
      "status": "Failed",
      "repositoryUrl": "https://github.com/acme/codetracer",
      "headCommitSha": "def4567890123456789",
      "branchName": "main",
      "label": "CI / concurrent-writes",
      "processMonitoring": true,
      "queuedAt": "2026-12-17T09:50:00Z",
      "startedAt": "2026-12-17T09:50:01Z",
      "finishedAt": "2026-12-17T09:53:42Z",
      "durationSeconds": 221,
      "exitCode": 1
    },
    {
      "runId": "aaaa0003-0000-0000-0000-000000000045",
      "tenantId": "99999999-0000-0000-0000-000000000001",
      "projectId": "22222222-2222-2222-2222-222222222222",
      "sequenceNumber": 45,
      "status": "Succeeded",
      "repositoryUrl": "https://github.com/acme/payments-engine",
      "headCommitSha": "789abcdef0123456789",
      "branchName": "release/v2",
      "label": "CI / unit-tests",
      "processMonitoring": false,
      "queuedAt": "2026-12-17T09:00:00Z",
      "durationSeconds": 94,
      "exitCode": 0
    }
  ],
  "totalCount": 3,
  "page": 1,
  "pageSize": 50
}
"""

  SampleProcessTreeJson = """
{
  "roots": [
    {
      "process": {
        "pid": 1234,
        "parentPid": 1000,
        "binaryPath": "/usr/bin/make",
        "commandLine": "make test",
        "exitCode": 1
      },
      "children": [
        {
          "process": {
            "pid": 1235,
            "parentPid": 1234,
            "binaryPath": "/usr/bin/cc",
            "commandLine": "cc -O2 -o bin/app src/main.c",
            "exitCode": 0
          },
          "children": []
        },
        {
          "process": {
            "pid": 1239,
            "parentPid": 1234,
            "binaryPath": "/workspace/bin/test_concurrent_writes",
            "commandLine": "./bin/test_concurrent_writes --seed=42",
            "exitCode": 1,
            "traceId": "tr-0000-0046-1239"
          },
          "children": []
        }
      ]
    }
  ],
  "totalProcesses": 3
}
"""

  SampleTracesJson = """
[
  {
    "id": "tr-0000-0046-1239",
    "runId": "aaaa0002-0000-0000-0000-000000000046",
    "tenantId": "99999999-0000-0000-0000-000000000001",
    "pid": 1239,
    "fileName": "test_concurrent_writes.trace",
    "sizeBytes": 13002342,
    "contentHash": "sha256:abcdef",
    "uploadedAt": "2026-12-17T09:53:40Z"
  }
]
"""

suite "CiPanelVM & Virtual-File Logs (CTFEAT-M4)":
  test "unauthenticated state surfaces structured mcl auth login prompt without crashing":
    let store = newTestStore()
    let editor = createEditorVM(store)
    let vm = createCiPanelVM(editor)
    defer:
      vm.dispose()
      editor.dispose()

    vm.setUnauthenticated()
    check vm.authState.val == casUnauthenticated
    check "mcl auth login" in vm.authRemedy.val
    check "Sign in required" in vm.headline.val
    check vm.displayRows.val.len == 0
    # Actions remain safe no-ops when host hooks are nil.
    vm.triggerRefresh()
    vm.triggerCancelRun("missing")
    vm.triggerRetryRun("missing")

  test "empty authenticated state reports clean empty flag and headline":
    let store = newTestStore()
    let editor = createEditorVM(store)
    let vm = createCiPanelVM(editor)
    defer:
      vm.dispose()
      editor.dispose()

    vm.setAuthenticated("dev@acme.test", "default", @[
      CiTenantItem(tenantId: "99999999-0000-0000-0000-000000000001",
                   slug: "acme", displayName: "Acme", role: "Owner")
    ])
    vm.setRuns(@[])
    check vm.authState.val == casAuthenticated
    check vm.isEmpty.val == true
    check vm.headline.val == "No CI runs"

  test "parses real codetracer-ci API payloads and supports project/branch/status/search filters":
    let store = newTestStore()
    let editor = createEditorVM(store)
    let vm = createCiPanelVM(editor)
    defer:
      vm.dispose()
      editor.dispose()

    vm.setAuthenticated("dev@acme.test", "default", @[
      CiTenantItem(tenantId: "99999999-0000-0000-0000-000000000001",
                   slug: "acme", displayName: "Acme", role: "Owner")
    ])
    vm.setProjects(parseProjectsJson(parseJson(SampleProjectsJson)))
    vm.setRuns(parseRunsJson(parseJson(SampleRunsJson)))

    check vm.projects.val.len == 2
    check vm.runs.val.len == 3
    check vm.isStreaming.val == true
    check vm.availableBranches.val.len == 3

    vm.setProjectFilter("acme-payments-engine")
    check vm.filteredRuns.val.len == 1
    check vm.filteredRuns.val[0].sequenceNumber == 45

    vm.clearFilters()
    vm.setStatusFilter("Failed")
    check vm.filteredRuns.val.len == 1
    check vm.filteredRuns.val[0].sequenceNumber == 46

    vm.clearFilters()
    vm.setBranchFilter("main")
    check vm.filteredRuns.val.len == 1
    check vm.filteredRuns.val[0].sequenceNumber == 46

    vm.clearFilters()
    vm.setSearchQuery("#47")
    check vm.filteredRuns.val.len == 1
    check vm.filteredRuns.val[0].sequenceNumber == 47

  test "narrow sidebar layout fits strictly within 240px and 300px budgets with zero clipping":
    let store = newTestStore()
    let editor = createEditorVM(store)
    let vm = createCiPanelVM(editor, initialWidthPx = 240)
    defer:
      vm.dispose()
      editor.dispose()

    vm.setAuthenticated("dev@acme.test", "default", @[])
    vm.setRuns(parseRunsJson(parseJson(SampleRunsJson)))
    let run46 = "aaaa0002-0000-0000-0000-000000000046"
    vm.setRunProcesses(run46, parseProcessTreeJson(run46, parseJson(SampleProcessTreeJson)))
    vm.setRunTraces(run46, parseTracesJson(run46, parseJson(SampleTracesJson)))
    vm.toggleRunExpanded(run46)

    for widthPx in [240, 300]:
      vm.setPanelWidth(widthPx)
      let budget = vm.narrowBudget.val
      check budget.widthPx == widthPx
      let rows = vm.displayRows.val
      check rows.len >= 7 # 3 runs + open log + 3 processes + 1 trace
      for row in rows:
        check row.estimatedWidthPx <= budget.innerWidthPx
        check row.primaryLabel.len > 0
        check row.fullTooltip.len > 0
      # Long run label & branch on #47 must be truncated cleanly with ellipsis at 240px.
      if widthPx == 240:
        check rows[0].primaryLabel.endsWith("…")
        check "…" in rows[0].secondaryMeta

  test "activating run and process logs opens read-only ct-ci:// virtual files in EditorVM with search, ANSI, errors, tailing, and trace open":
    let store = newTestStore()
    let editor = createEditorVM(store)
    let vm = createCiPanelVM(editor)
    defer:
      vm.dispose()
      editor.dispose()

    var openedUris: seq[string] = @[]
    var openedTraceIds: seq[string] = @[]
    editor.onOpenVirtualFile.val = proc(tab: VirtualFileTab) =
      openedUris.add(tab.uri)
    editor.onOpenTraceFromVirtualFile.val = proc(runId, traceId: string) =
      openedTraceIds.add(runId & ":" & traceId)

    vm.setAuthenticated("dev@acme.test", "default", @[])
    vm.setRuns(parseRunsJson(parseJson(SampleRunsJson)))

    let run46 = "aaaa0002-0000-0000-0000-000000000046"
    vm.setRunProcesses(run46, parseProcessTreeJson(run46, parseJson(SampleProcessTreeJson)))
    vm.setRunTraces(run46, parseTracesJson(run46, parseJson(SampleTracesJson)))
    vm.setRunLogs(run46, @[
      parseAnsiLogLine(1, "\x1b[32mPASS\x1b[0m test_parse_input", "10:15:01", "stdout", some(1235)),
      parseAnsiLogLine(2, "\x1b[31mFAIL\x1b[0m test_concurrent_writes: Expected 42, got 41", "10:15:02", "stderr", some(1239)),
      parseAnsiLogLine(3, "ERROR: assertion failed in worker pool", "10:15:03", "stderr", some(1239)),
    ], lastSequence = 1, isFinal = true)

    # 1. Open full run log in EditorVM.
    let tab = vm.openRunLog(run46)
    check tab.uri == "ct-ci://run/" & run46 & "/log"
    check tab.readOnly == true
    check editor.hasOpenVirtualFile.val == true
    check editor.activeFileName.val == tab.uri
    check openedUris.len == 1
    check tab.lines[0].plainText == "PASS test_parse_input"
    check tab.lines[0].spans[0].fgToken == "ansi-green"
    check tab.lines[1].spans[0].fgToken == "ansi-red"
    check tab.errorLineIndices == @[1, 2]

    # 2. Search across virtual file lines.
    editor.setVirtualSearch(tab.uri, "concurrent_writes")
    check editor.activeVirtualFile.val.get().searchMatches == @[1]
    check editor.cursorLine.val == 2

    # 3. Jump to errors disables auto-tail and cycles through error lines.
    check editor.jumpToNextVirtualError(tab.uri) == 2
    check editor.jumpToNextVirtualError(tab.uri) == 3
    check editor.activeVirtualFile.val.get().autoTail == false

    # 4. Open trace directly from the virtual log tab.
    check editor.openTraceFromVirtualFile(tab.uri) == true
    check openedTraceIds == @[run46 & ":tr-0000-0046-1239"]

    # 5. Open per-process log (PID 1239) — filters lines strictly to PID 1239.
    let procTab = vm.openProcessLog(run46, 1239)
    check procTab.uri == "ct-ci://run/" & run46 & "/process/1239/log"
    check procTab.lines.len == 2
    check procTab.lines[0].pid == some(1239)

    # 6. Live streaming append on an in-progress run (#47) auto-tails EditorVM!
    let run47 = "aaaa0001-0000-0000-0000-000000000047"
    vm.setRunLogs(run47, @[
      parseAnsiLogLine(1, "$ make integration-tests", "10:15:02", "stdout", some(2001)),
    ], lastSequence = 1, isFinal = false)
    let liveTab = vm.openRunLog(run47)
    check liveTab.isLiveStreaming == true
    check liveTab.autoTail == true
    check editor.cursorLine.val == 1

    vm.applyLiveLogChunk(run47, @[
      parseAnsiLogLine(2, "Running suite 1/2...", "10:15:05", "stdout", some(2001)),
      parseAnsiLogLine(3, "\x1b[32mAll integration tests passed!\x1b[0m", "10:15:09", "stdout", some(2001)),
    ], sequence = 2, isFinal = true)

    let updatedLive = editor.activeVirtualFile.val.get()
    check updatedLive.lines.len == 3
    check updatedLive.isLiveStreaming == false
    check editor.cursorLine.val == 3

  test "a warning is not an error, on stderr or not; an error word still wins":
    # Nikolay, 2026-12-21: warnings get their own quieter look, not the
    # error row, and "Next error" does not stop on them.
    let onStderr = parseAnsiLogLine(1, "\x1b[33mwarning:\x1b[0m VASE-03: wanted 3, only 2 left",
                                    stream = "stderr", pid = some(4133))
    check onStderr.isWarning
    check not onStderr.isError

    for text in ["main.c:4:2: warning: unused variable 'x'", "[WARN] cache is cold",
                 "  Warning - slow test", "DEPRECATION: --foo is going away",
                 "warn: retrying in 2s"]:
      let line = parseAnsiLogLine(1, text, stream = "stdout")
      check line.isWarning
      check not line.isError

    # Error words win over "warning", and stderr without either is an error.
    let both = parseAnsiLogLine(1, "warning: treated as error: unused import", stream = "stderr")
    check both.isError
    check not both.isWarning
    let plainStderr = parseAnsiLogLine(1, "Expected: 160.98", stream = "stderr")
    check plainStderr.isError
    check not plainStderr.isWarning
    let plainStdout = parseAnsiLogLine(1, "orders 5 parcels 9", stream = "stdout")
    check not plainStdout.isError
    check not plainStdout.isWarning

    # Only error lines are "Next error" stops.
    var tab = VirtualFileTab(lines: @[plainStdout, onStderr, plainStderr])
    tab.recomputeErrorIndices()
    check tab.errorLineIndices == @[2]

  test "a source tab becoming active leaves the CI log open but no longer active, and the log stops moving the cursor":
    # The desktop's editor stack calls `deactivateVirtualFile` when a source
    # tab becomes the shown tab, and `activateVirtualFile` when a CI log tab
    # does. While no log is active, `activeFileName` (which `SourceVM` reads
    # as the source's identity) names the debugger's file, and neither a live
    # chunk nor a refill of the log moves the editor's cursor.
    let store = newTestStore()
    let editor = createEditorVM(store)
    let vm = createCiPanelVM(editor)
    defer:
      vm.dispose()
      editor.dispose()

    vm.setAuthenticated("dev@acme.test", "default", @[])
    vm.setRuns(parseRunsJson(parseJson(SampleRunsJson)))
    let run47 = "aaaa0001-0000-0000-0000-000000000047"
    vm.setRunLogs(run47, @[
      parseAnsiLogLine(1, "$ make integration-tests", "10:15:02", "stdout", some(2001)),
    ], lastSequence = 1, isFinal = false)
    let tab = vm.openRunLog(run47)
    check tab.autoTail == true
    check editor.activeFileName.val == tab.uri

    editor.deactivateVirtualFile()
    check editor.activeVirtualUri.val == ""
    check editor.activeVirtualFile.val.isNone
    check editor.hasOpenVirtualFile.val == false
    check editor.activeFileName.val == store.debugger.val.location.file
    check editor.activeFileName.val != tab.uri
    check editor.virtualFiles.val.len == 1

    # Follow output while the log is not shown: the lines land in the log,
    # the cursor stays where the source editor left it.
    editor.cursorLine.val = 7
    editor.scrollTop.val = 0
    vm.applyLiveLogChunk(run47, @[
      parseAnsiLogLine(2, "Running suite 1/2...", "10:15:05", "stdout", some(2001)),
      parseAnsiLogLine(3, "Running suite 2/2...", "10:15:07", "stdout", some(2001)),
    ], sequence = 2, isFinal = false)
    check editor.virtualFiles.val[0].lines.len == 3
    check editor.cursorLine.val == 7
    check editor.scrollTop.val == 0

    # A refill (`ct ci logs` answering late) does not move it either.
    vm.refreshOpenLogTabs(run47)
    check editor.virtualFiles.val[0].lines.len == 3
    check editor.cursorLine.val == 7

    # The log tab is shown again: it is the active file and follows output.
    editor.activateVirtualFile(tab.uri)
    check editor.activeFileName.val == tab.uri
    vm.applyLiveLogChunk(run47, @[
      parseAnsiLogLine(4, "All integration tests passed!", "10:15:09", "stdout", some(2001)),
    ], sequence = 3, isFinal = false)
    check editor.cursorLine.val == 4

    # Closing it forgets it, and `activeFileName` is the debugger's file again.
    editor.closeVirtualFile(tab.uri)
    check editor.virtualFiles.val.len == 0
    check editor.activeVirtualUri.val == ""
    check editor.activeFileName.val == store.debugger.val.location.file
