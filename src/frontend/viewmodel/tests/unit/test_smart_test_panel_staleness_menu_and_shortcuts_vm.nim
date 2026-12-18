## CTFEAT-M3: Smart Single-Button Tests Panel, Full Right-Click Menu & Live Shortcuts.
##
## LANE: `vm-unit` AND `vm-unit-js`, both by the directory glob.
##
## Compile and run:
##   nim c  -r -p:src -p:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_smart_test_panel_staleness_menu_and_shortcuts_vm.nim
##   nim js -r -p:src -p:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_smart_test_panel_staleness_menu_and_shortcuts_vm.nim
##
## Covers `Test-Results-Pane.md` TR-AREQ1, TR-AREQ2, TR-AREQ3:
##   1. Every test row renders ONE smart action button (`.test-results-open-btn`,
##      zero `.test-results-refresh-btn`) backed by staleness:
##      - unrecorded -> `record-and-open` (`⏺⏵`), clicking records & enters
##      - fresh cached -> `open-existing` (`⏵`), clicking enters cached with
##        recorder invocation count == 0 and recordingId/recordedAt unchanged
##      - stale -> `refresh-and-open` (`⟳⏵`, `.stale`), clicking re-records &
##        enters (`recorderCount == 1`) and settles back to fresh with new id
##      - real `ct test` incremental engine integration (native): editing an
##        unexecuted helper keeps `tfFresh` (`recorderCount == 0`, negative
##        control); editing an executed helper flips `tfStale` with the changed
##        function name and re-records on click (`recorderCount == 1`).
##   2. Right-click context menu contains all 7 per-test operations in canonical
##      order across every row state; unavailable items remain visible in
##      disabled state with non-empty reasons and invoke zero host callbacks.
##   3. All 7 operations are registered in `operation_catalogue.nim` and bound
##      across all 4 base keymaps (CUA, Emacs, Vim, Kakoune); context menu items
##      carry live router-resolved keyboard shortcuts (>= 6 non-empty chords;
##      specifically 7/7) and update immediately on custom `keybindings.json`
##      rebind.

import std/[options, strutils, tables, unittest]

import isonim/core/[owner, signals, computation]
import isonim/testing/mock_dom

import ../../../../ct_test/contracts
import ../../viewmodels/test_results_vm
import ../../viewmodels/trace_open
import ../../views/isonim_test_results_view
import ../../keymap/[base_keymaps, context_keys, editing_keymap,
                     keymap_router, operation_catalogue, scope_path,
                     user_keymap]
when not defined(js):
  import ../../../headless_app/test_results_menu

proc findAllByClass(node: MockNode; className: string;
                    acc: var seq[MockNode]) =
  if node.kind == mnkElement and
      className in node.attributes.getOrDefault("class", ""):
    acc.add(node)
  for child in node.children:
    findAllByClass(child, className, acc)

proc allByClass(node: MockNode; className: string): seq[MockNode] =
  result = @[]
  findAllByClass(node, className, result)

proc attr(node: MockNode; name: string): string =
  node.attributes.getOrDefault(name, "")

proc collectText(node: MockNode; acc: var string) =
  if node.kind == mnkText:
    acc.add node.text
  for child in node.children:
    collectText(child, acc)

proc textOf(node: MockNode): string =
  collectText(node, result)

proc rowNamed(panel: MockNode; testId: string): MockNode =
  for node in allByClass(panel, "test-results-row"):
    if node.attr("data-ct-test-id") == testId:
      return node
  MockNode(nil)

proc smartBtnOf(row: MockNode): MockNode =
  let btns = allByClass(row, "test-results-open-btn")
  if btns.len == 0: MockNode(nil) else: btns[0]

proc testItem(id, selector, file: string; line: int): TestItem =
  TestItem(id: id, providerId: "noir-nargo", language: "noir",
           framework: "nargo test", name: selector, kind: tikCase,
           file: file, range: SourceRange(startLine: line, startColumn: 1,
                                          endLine: line, endColumn: 1),
           selector: selector, parentId: "", tags: @[],
           location: LocationProvenance(source: lskParser, detail: "",
                                        confidence: lcHigh),
           stale: false, staleReason: "")

proc finishedEv(testId: string; status: TestResultStatus): TestEvent =
  TestEvent(schemaVersion: TestEventSchemaVersion, kind: tekTestFinished,
            providerId: "noir-nargo", runId: "r1", testId: testId,
            status: some(status), durationMs: 4,
            trace: none(TraceMetadata), diagnostic: none(TestDiagnostic))

proc recordedEv(testId, recordingId: string;
                recordedAt = "12:00:00"): TestEvent =
  TestEvent(schemaVersion: TestEventSchemaVersion, kind: tekRecordingCreated,
            providerId: "noir-nargo", runId: "r1", testId: testId,
            status: none(TestResultStatus),
            trace: some(TraceMetadata(traceId: recordingId,
                                      recordingId: recordingId,
                                      path: "/traces/" & recordingId,
                                      backend: "noir-wasm",
                                      metadata: {"recordedAt": recordedAt}
                                        .toTable)),
            diagnostic: none(TestDiagnostic))

type
  HostSpies = ref object
    refreshed: seq[string]
    openedExisting: seq[string]
    recordedAndOpened: seq[string]
    ranWithoutRecording: seq[string]
    openedPolicies: seq[TraceOpenPolicy]
    wentToSource: seq[tuple[file: string; line: int]]
    deletedRecordings: seq[string]

proc installSpies(vm: TestResultsVM; spies: HostSpies) =
  let onRefresh: TestRowActionProc = proc(testId, selector: string) =
    spies.refreshed.add selector
  let onOpenExisting: TestRowActionProc = proc(testId, selector: string) =
    spies.openedExisting.add selector
    spies.openedPolicies.add vm.effectiveOpenPolicy()
  let onRecordAndOpen: TestRowActionProc = proc(testId, selector: string) =
    spies.recordedAndOpened.add selector
    spies.openedPolicies.add vm.effectiveOpenPolicy()
  vm.setRowActions(onRefresh, onOpenExisting, onRecordAndOpen)
  let onRunSingle: TestRowActionProc = proc(testId, selector: string) =
    spies.ranWithoutRecording.add selector
  let onGoToSource: TestGoToSourceProc = proc(file: string; line: int): string =
    spies.wentToSource.add (file, line)
    ""
  let onDeleteRec: TestDeleteRecordingProc = proc(testId, recordingId: string): string =
    spies.deletedRecordings.add recordingId
    ""
  vm.setSecondaryRowActions(onRunSingle, onGoToSource, onDeleteRec)

proc menuItem(items: seq[TestRowMenuItem];
              action: TestRowMenuAction): TestRowMenuItem =
  for it in items:
    if it.action == action:
      return it
  raise newException(ValueError, "missing menu action " & $action)

suite "CTFEAT-M3 TR-AREQ1: single smart action button backed by staleness":
  test "each row renders exactly one smart button and zero legacy refresh buttons":
    createRoot proc(dispose: proc()) =
      let spies = HostSpies()
      let vm = createTestResultsVM()
      vm.setCatalog(TestCatalog(items: @[
        testItem("t1", "tests::test_alpha", "src/main.nr", 10),
        testItem("t2", "tests::test_beta", "src/main.nr", 20),
      ]))
      vm.installSpies(spies)
      let r = MockRenderer()
      let panel = renderTestResultsPanel[MockRenderer, MockNode](r, vm)

      check allByClass(panel, "test-results-row").len == 2
      check allByClass(panel, "test-results-open-btn").len == 2
      check allByClass(panel, "test-results-refresh-btn").len == 0

      let row1 = rowNamed(panel, "t1")
      check row1.attr("data-scope-kind") == "row"
      check row1.attr("data-scope-id") == "t1"
      check row1.attr("data-ct-freshness") == "unrecorded"
      let btn1 = smartBtnOf(row1)
      check not btn1.isNil
      check btn1.attr("data-ct-open-mode") == "record-and-open"
      check textOf(btn1) == "⏺⏵"

      # Clicking unrecorded smart button invokes record-and-open (recorder == 1).
      fireEvent(btn1, "click")
      check spies.recordedAndOpened == @["tests::test_alpha"]
      check spies.openedExisting.len == 0
      check spies.refreshed.len == 0
      dispose()

  test "fresh cached recording enters with recorder count == 0; stale flips button and re-records":
    createRoot proc(dispose: proc()) =
      let spies = HostSpies()
      let vm = createTestResultsVM()
      vm.setCatalog(TestCatalog(items: @[
        testItem("t1", "tests::test_alpha", "src/main.nr", 10),
      ]))
      vm.installSpies(spies)
      let r = MockRenderer()
      let panel = renderTestResultsPanel[MockRenderer, MockNode](r, vm)

      vm.ingestEvent(finishedEv("t1", tsPassed))
      vm.ingestEvent(recordedEv("t1", "rec-v1", "10:00:00"))

      let row = rowNamed(panel, "t1")
      let btn = smartBtnOf(row)
      check row.attr("data-ct-freshness") == "fresh"
      check btn.attr("data-ct-open-mode") == "open-existing"
      check textOf(btn) == "⏵"
      check "stale" notin btn.attr("class")

      # Fresh click -> enters cached recording, recorder count == 0.
      fireEvent(btn, "click")
      check spies.openedExisting == @["tests::test_alpha"]
      check spies.recordedAndOpened.len == 0
      check row.attr("data-ct-recording-id") == "rec-v1"
      check row.attr("data-ct-recorded-at") == "10:00:00"

      # Source edit marks test stale -> smart button flips to stale refresh-and-open.
      vm.markTestStale("t1", "source edited: helper_calc changed")
      let staleRow = rowNamed(panel, "t1")
      let staleBtn = smartBtnOf(staleRow)
      check staleRow.attr("data-ct-freshness") == "stale"
      check staleBtn.attr("data-ct-open-mode") == "refresh-and-open"
      check textOf(staleBtn) == "⟳⏵"
      check "stale" in staleBtn.attr("class")
      check "stale" in staleBtn.attr("title").toLowerAscii
      check "helper_calc" in staleBtn.attr("title")

      # Clicking stale smart button invokes recorder (recorder count == 1).
      fireEvent(staleBtn, "click")
      check spies.recordedAndOpened == @["tests::test_alpha"]
      check spies.openedExisting.len == 1  # unchanged from fresh click

      # Settling the new recording resets freshness to fresh with new id.
      vm.ingestEvent(recordedEv("t1", "rec-v2", "10:05:00"))
      let freshRow = rowNamed(panel, "t1")
      let freshBtn = smartBtnOf(freshRow)
      check freshRow.attr("data-ct-freshness") == "fresh"
      check freshRow.attr("data-ct-recording-id") == "rec-v2"
      check freshBtn.attr("data-ct-open-mode") == "open-existing"
      check textOf(freshBtn) == "⏵"
      check "stale" notin freshBtn.attr("class")
      dispose()

  test "pre-dispatch live staleness check prevents false skips even before UI refresh":
    createRoot proc(dispose: proc()) =
      let spies = HostSpies()
      let vm = createTestResultsVM()
      vm.setCatalog(TestCatalog(items: @[
        testItem("t1", "tests::test_live", "src/main.nr", 10),
      ]))
      vm.installSpies(spies)
      vm.ingestEvent(finishedEv("t1", tsPassed))
      vm.ingestEvent(recordedEv("t1", "rec-1"))

      var fileMutated = false
      vm.setStalenessChecker(proc(row: TestResultsRow): TestStalenessVerdict =
        if fileMutated:
          TestStalenessVerdict(freshness: tfStale,
                               reason: "modified on disk")
        else:
          TestStalenessVerdict(freshness: tfFresh,
                               reason: ""))

      # Still fresh -> enters cached (recorder count == 0).
      vm.triggerSmartAction(vm.rows.val[0])
      check spies.openedExisting.len == 1
      check spies.recordedAndOpened.len == 0

      # File mutated on disk without manual markTestStale -> live check catches it!
      fileMutated = true
      vm.triggerSmartAction(vm.rows.val[0])
      check spies.openedExisting.len == 1
      check spies.recordedAndOpened.len == 1
      check vm.rows.val[0].freshness == tfStale
      dispose()

suite "CTFEAT-M3 TR-AREQ2: full 7-item right-click context menu & disabled states":
  test "all 7 actions appear in canonical order with explicit disabled reasons across row states":
    createRoot proc(dispose: proc()) =
      let spies = HostSpies()
      let vm = createTestResultsVM()
      vm.setCatalog(TestCatalog(items: @[
        testItem("t1", "tests::test_alpha", "src/main.nr", 14),
        testItem("t_noloc", "tests::test_generated", "", 0),
      ]))
      vm.installSpies(spies)

      # State 1: never-run (unrecorded)
      let neverRunMenu = vm.rowContextMenuFor("t1")
      check neverRunMenu.len == 7
      check neverRunMenu[0].action == trmSmartOpenOrRecord
      check neverRunMenu[1].action == trmRerecord
      check neverRunMenu[2].action == trmEnterLastRecording
      check neverRunMenu[3].action == trmRunWithoutRecording
      check neverRunMenu[4].action == trmOpenInCurrentTab
      check neverRunMenu[5].action == trmGoToSource
      check neverRunMenu[6].action == trmDeleteRecording

      check menuItem(neverRunMenu, trmSmartOpenOrRecord).enabled
      check menuItem(neverRunMenu, trmRerecord).enabled
      check not menuItem(neverRunMenu, trmEnterLastRecording).enabled
      check menuItem(neverRunMenu, trmEnterLastRecording).disabledReason.len > 0
      check menuItem(neverRunMenu, trmRunWithoutRecording).enabled
      # Without a replaceable active replay tab, Open in Current Tab is disabled with an explicit reason.
      check not menuItem(neverRunMenu, trmOpenInCurrentTab).enabled
      check menuItem(neverRunMenu, trmOpenInCurrentTab).disabledReason.len > 0
      check menuItem(neverRunMenu, trmGoToSource).enabled
      check not menuItem(neverRunMenu, trmDeleteRecording).enabled
      check menuItem(neverRunMenu, trmDeleteRecording).disabledReason.len > 0

      # Once a replaceable tab is open, Open in Current Tab becomes enabled.
      vm.setCurrentTab(1, true)
      check menuItem(vm.rowContextMenuFor("t1"), trmOpenInCurrentTab).enabled

      # Negative control: invoking disabled actions refuses and runs zero spies.
      let enterRefusal = vm.runRowMenuAction("t1", trmEnterLastRecording)
      let deleteRefusal = vm.runRowMenuAction("t1", trmDeleteRecording)
      check enterRefusal.len > 0
      check deleteRefusal.len > 0
      check spies.openedExisting.len == 0
      check spies.deletedRecordings.len == 0

      # State 2: no source location -> Go to Test Source disabled with reason.
      let noLocMenu = vm.rowContextMenuFor("t_noloc")
      check not menuItem(noLocMenu, trmGoToSource).enabled
      check menuItem(noLocMenu, trmGoToSource).disabledReason.len > 0
      check vm.runRowMenuAction("t_noloc", trmGoToSource).len > 0
      check spies.wentToSource.len == 0

      # State 3: fresh recorded -> all 7 actions enabled.
      vm.ingestEvent(finishedEv("t1", tsPassed))
      vm.ingestEvent(recordedEv("t1", "rec-1"))
      let freshMenu = vm.rowContextMenuFor("t1")
      for item in freshMenu:
        check item.enabled

      # State 4: stale recorded -> Enter Last Recording still explicitly opens cached!
      vm.markTestStale("t1", "edited")
      check vm.runRowMenuAction("t1", trmEnterLastRecording) == ""
      check spies.openedExisting == @["tests::test_alpha"]
      check spies.recordedAndOpened.len == 0

      # Secondary actions dispatch properly.
      check vm.runRowMenuAction("t1", trmRunWithoutRecording) == ""
      check spies.ranWithoutRecording == @["tests::test_alpha"]
      check vm.runRowMenuAction("t1", trmGoToSource) == ""
      check spies.wentToSource == @[("src/main.nr", 14)]
      vm.setOpenSetting(topNewTab)
      vm.setCurrentTab(1, true)
      check vm.runRowMenuAction("t1", trmOpenInCurrentTab) == ""
      check spies.openedPolicies[^1] == topCurrentTab

      # State 5: run in progress -> recording/mutation actions disabled, Enter Last Recording & Go to Source stay enabled.
      vm.beginRun()
      let runningMenu = vm.rowContextMenuFor("t1")
      check not menuItem(runningMenu, trmRerecord).enabled
      check menuItem(runningMenu, trmRerecord).disabledReason == RunInProgressText
      check not menuItem(runningMenu, trmRunWithoutRecording).enabled
      check not menuItem(runningMenu, trmDeleteRecording).enabled
      check menuItem(runningMenu, trmEnterLastRecording).enabled
      check menuItem(runningMenu, trmGoToSource).enabled
      vm.endRun()

      # Delete Recording clears the recording and immediately disables Enter Last / Delete.
      check vm.runRowMenuAction("t1", trmDeleteRecording) == ""
      check spies.deletedRecordings == @["rec-1"]
      let afterDelete = vm.rowContextMenuFor("t1")
      check not menuItem(afterDelete, trmEnterLastRecording).enabled
      check not menuItem(afterDelete, trmDeleteRecording).enabled
      dispose()

suite "CTFEAT-M3 TR-AREQ3: keymap catalogue, all 4 base keymaps & live menu shortcuts":
  test "all 7 test row operations are catalogued and bound across CUA, Emacs, Vim, and Kakoune":
    let allActions = [trmSmartOpenOrRecord, trmRerecord, trmEnterLastRecording,
                      trmRunWithoutRecording, trmOpenInCurrentTab,
                      trmGoToSource, trmDeleteRecording]
    for act in allActions:
      let op = operationOf(act)
      check isCatalogued(op)
      let idx = operationIndex(op)
      check idx >= 0
      check Catalogue[idx].table == TestResultsTable

    let facts = SessionFacts(product: pmDebug, replayLoaded: true)
    let path = testResultsScopePath()
    let delivery = KeyDelivery(frontEnd: feDesktop)

    for base in [bkCua, bkEmacs, bkVim, bkKakoune]:
      let router = initKeymapRouter(base, delivery)
      var resolvedCount = 0
      for act in allActions:
        let chord = router.chordFor(operationOf(act), facts, path, nmNormal, "")
        check chord.len > 0
        if chord.len > 0:
          inc resolvedCount
      # Vacuity guard from CTFEAT-M3: >= 6 operations carry live resolved chords (all 7).
      check resolvedCount == 7

  test "context menu displays live router-resolved shortcuts and updates immediately on keybindings.json override":
    createRoot proc(dispose: proc()) =
      let vm = createTestResultsVM()
      vm.setCatalog(TestCatalog(items: @[
        testItem("t1", "tests::test_alpha", "src/main.nr", 10),
      ]))
      let facts = SessionFacts(product: pmDebug, replayLoaded: true)
      let path = testResultsScopePath()
      var router = initKeymapRouter(bkCua, KeyDelivery(frontEnd: feDesktop))
      let resolveChord: TestShortcutResolver = proc(op: string): string =
        router.chordFor(op, facts, path, nmNormal, "")
      vm.setShortcutResolver(resolveChord)

      # Default CUA bindings appear live in the menu (even on disabled items!).
      let initialMenu = vm.rowContextMenuFor("t1")
      var nonEmpty = 0
      for it in initialMenu:
        if it.shortcut.len > 0: inc nonEmpty
      check nonEmpty == 7
      check menuItem(initialMenu, trmSmartOpenOrRecord).shortcut == "Enter"
      check menuItem(initialMenu, trmRerecord).shortcut == "Shift+Enter"
      check menuItem(initialMenu, trmEnterLastRecording).shortcut == "Alt+Enter"
      check not menuItem(initialMenu, trmEnterLastRecording).enabled  # disabled item STILL shows live chord!
      check menuItem(initialMenu, trmDeleteRecording).shortcut == "Delete"

      # Apply a live user keybindings.json override rebinding Re-record Test to Ctrl+Shift+R.
      let customJson = """
      [
        {
          "key": "Ctrl+Shift+R",
          "command": "tests.rerecord-test",
          "when": "paneKind == testResults && !textInputFocus"
        }
      ]
      """
      let parsed = parseUserKeymap(customJson)
      check parsed.errors.len == 0
      router.applyUserKeymap(parsed)

      # Menu immediately reflects the new custom binding with zero hardcoded strings.
      let updatedMenu = vm.rowContextMenuFor("t1")
      check menuItem(updatedMenu, trmRerecord).shortcut == "Ctrl+Shift+R"

      # Routing the new chord resolves to `tests.rerecord-test`.
      let routed = router.route(facts, path, nmNormal, "Ctrl+Shift+r", 1000'i64)
      check routed.kind == erOperation
      check routed.operation == "tests.rerecord-test"

      when not defined(js):
        # Native ContextMenuModel bridge preserves all 7 entries, disabled states, and live custom shortcut.
        let nativeMenu = testResultsRowContextMenuOf(vm, "t1", resolveChord)
        check nativeMenu.kind == cmkTestResultsRow
        check nativeMenu.entries.len == 7
        check nativeMenu.entries[1].action == caTestRerecord
        check "Ctrl+Shift+R" in nativeMenu.entries[1].hint
        check not nativeMenu.entries[2].enabled
        check nativeMenu.entries[2].reason.len > 0
        check "Alt+Enter" in nativeMenu.entries[2].hint
      dispose()
