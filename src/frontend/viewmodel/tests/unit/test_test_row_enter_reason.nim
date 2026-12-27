## The Test Results row's smart refusal is ONE sentence.
##
## LANE: `vm-unit` AND `vm-unit-js`, both by the directory glob.
##
## Compile and run:
##   nim c  -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_test_row_enter_reason.nim
##   nim js -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_test_row_enter_reason.nim
##
## Enter on the selected row (`tests.smart-open-or-record`) is the row's
## smart button. The button title, the row menu's Smart Open / Run Test
## entry, Open in Current Tab (when that entry is refused for the same
## absence), and the sentence `runRowMenuAction` returns must therefore
## agree. A row with no recording joins the absence with the row's own
## ("… — and this test has no recording yet"); a row that already has a
## recording keeps the absence alone. Re-record and Enter Last Recording
## keep their own reasons.

import std/[strutils, unittest]

import isonim/core/[owner, computation]

import ../../../../ct_test/contracts
import ../../viewmodels/test_results_vm

proc testItem(id, selector, file: string; line: int): TestItem =
  TestItem(id: id, providerId: "noir-nargo", language: "noir",
           framework: "nargo test", name: selector, kind: tikCase,
           file: file, range: SourceRange(startLine: line, startColumn: 1,
                                          endLine: line, endColumn: 1),
           selector: selector, parentId: "", tags: @[],
           location: LocationProvenance(source: lskParser, detail: "",
                                        confidence: lcHigh),
           stale: false, staleReason: "")

proc rowFor(vm: TestResultsVM; testId: string): TestResultsRow =
  for row in vm.rows.val:
    if row.testId == testId:
      return row
  TestResultsRow()

proc menuItem(items: seq[TestRowMenuItem];
              action: TestRowMenuAction): TestRowMenuItem =
  for it in items:
    if it.action == action:
      return it
  raise newException(ValueError, "missing menu action " & $action)

proc installHosts(vm: TestResultsVM) =
  vm.setRowActions(proc(testId, selector: string) = discard,
                   proc(testId, selector: string) = discard,
                   proc(testId, selector: string) = discard)

proc readyVm(): TestResultsVM =
  result = createTestResultsVM()
  result.setCatalog(TestCatalog(items: @[
    testItem("t1", "tests::test_alpha", "src/main.nr", 10),
  ]))
  result.installHosts()
  # Open in Current Tab is comparable only when a replay may replace the
  # current tab; otherwise that entry is refused for a different reason.
  result.setCurrentTab(1, true)

proc assertSmartSurfacesAgree(vm: TestResultsVM; testId: string) =
  ## Title, Smart Open, Open in Current Tab, and both `runRowMenuAction`
  ## refusals name the same sentence when the smart action is refused, and
  ## the two menu entries stay enabled together when it is not.
  let row = vm.rowFor(testId)
  let title = vm.openButtonTitle(row)
  let menu = vm.rowContextMenuFor(testId)
  let smart = menuItem(menu, trmSmartOpenOrRecord)
  let current = menuItem(menu, trmOpenInCurrentTab)
  let smartRefusal = vm.runRowMenuAction(testId, trmSmartOpenOrRecord)
  let currentRefusal = vm.runRowMenuAction(testId, trmOpenInCurrentTab)
  check smart.disabledReason == current.disabledReason
  check smartRefusal == smart.disabledReason
  check currentRefusal == current.disabledReason
  check smart.enabled == (smart.disabledReason.len == 0)
  check current.enabled == (current.disabledReason.len == 0)
  if smart.disabledReason.len > 0:
    check title == smart.disabledReason
    check vm.openAbsence(row).len > 0
  else:
    check title.len > 0
    check vm.openAbsence(row).len == 0

suite "Test Results row: Enter, the smart menu entry and the button share one refusal":
  test "no recording during a run: joined title, menu entries and Enter refusal":
    createRoot proc(dispose: proc()) =
      let vm = readyVm()
      vm.beginRun()
      let row = vm.rowFor("t1")
      check not row.hasRecording()
      check vm.openButtonMode(row) == obmRecordAndOpen
      let joined = RunInProgressText & " — and " & NeverRecordedText
      check vm.openButtonTitle(row) == joined
      vm.assertSmartSurfacesAgree("t1")
      let menu = vm.rowContextMenuFor("t1")
      check menuItem(menu, trmSmartOpenOrRecord).disabledReason == joined
      check menuItem(menu, trmOpenInCurrentTab).disabledReason == joined
      check vm.runRowMenuAction("t1", trmSmartOpenOrRecord) == joined
      # Re-record and Enter Last Recording keep their own reasons.
      check menuItem(menu, trmRerecord).disabledReason == RunInProgressText
      check menuItem(menu, trmEnterLastRecording).disabledReason ==
        NeverRecordedText
      check not menuItem(menu, trmSmartOpenOrRecord).enabled
      check not menuItem(menu, trmOpenInCurrentTab).enabled
      dispose()

  test "no recording with a runAbsence reason: joined title, menu entries and Enter refusal":
    createRoot proc(dispose: proc()) =
      let vm = readyVm()
      let absence = "this deployment cannot run tests"
      vm.setRunAbsence(absence)
      let row = vm.rowFor("t1")
      check not row.hasRecording()
      check vm.openButtonMode(row) == obmRecordAndOpen
      let joined = absence & " — and " & NeverRecordedText
      check vm.openButtonTitle(row) == joined
      vm.assertSmartSurfacesAgree("t1")
      let menu = vm.rowContextMenuFor("t1")
      check menuItem(menu, trmSmartOpenOrRecord).disabledReason == joined
      check menuItem(menu, trmOpenInCurrentTab).disabledReason == joined
      check vm.runRowMenuAction("t1", trmSmartOpenOrRecord) == joined
      check menuItem(menu, trmRerecord).disabledReason == absence
      check menuItem(menu, trmEnterLastRecording).disabledReason ==
        NeverRecordedText
      check not menuItem(menu, trmSmartOpenOrRecord).enabled
      dispose()

  test "a fresh recording during a run: title, menu entries and Enter stay open":
    createRoot proc(dispose: proc()) =
      let vm = readyVm()
      vm.rememberRecording("t1", "rec-1", "12:00:00")
      vm.beginRun()
      let row = vm.rowFor("t1")
      check row.hasRecording()
      check row.freshness == tfFresh
      check vm.openButtonMode(row) == obmOpenExisting
      check vm.openAbsence(row).len == 0
      vm.assertSmartSurfacesAgree("t1")
      let menu = vm.rowContextMenuFor("t1")
      check menuItem(menu, trmSmartOpenOrRecord).enabled
      check menuItem(menu, trmOpenInCurrentTab).enabled
      check menuItem(menu, trmSmartOpenOrRecord).disabledReason == ""
      check menuItem(menu, trmOpenInCurrentTab).disabledReason == ""
      check vm.runRowMenuAction("t1", trmSmartOpenOrRecord) == ""
      # Entering a fresh recording executes nothing, so Re-record is the
      # entry a run in flight still blocks, with its own short reason.
      check menuItem(menu, trmRerecord).disabledReason == RunInProgressText
      check menuItem(menu, trmEnterLastRecording).enabled
      check "nothing is re-run" in vm.openButtonTitle(row)
      dispose()

  test "a stale recording during a run: today's short reason on every smart surface":
    createRoot proc(dispose: proc()) =
      let vm = readyVm()
      vm.rememberRecording("t1", "rec-1", "12:00:00")
      vm.markTestStale("t1", "edited")
      vm.beginRun()
      let row = vm.rowFor("t1")
      check row.hasRecording()
      check row.freshness == tfStale
      check vm.openButtonMode(row) == obmRefreshAndOpen
      check vm.openButtonTitle(row) == RunInProgressText
      vm.assertSmartSurfacesAgree("t1")
      let menu = vm.rowContextMenuFor("t1")
      check menuItem(menu, trmSmartOpenOrRecord).disabledReason ==
        RunInProgressText
      check menuItem(menu, trmOpenInCurrentTab).disabledReason ==
        RunInProgressText
      check vm.runRowMenuAction("t1", trmSmartOpenOrRecord) ==
        RunInProgressText
      check menuItem(menu, trmRerecord).disabledReason == RunInProgressText
      # A stale recording can still be entered; that entry stays live.
      check menuItem(menu, trmEnterLastRecording).enabled
      check not menuItem(menu, trmSmartOpenOrRecord).enabled
      dispose()
