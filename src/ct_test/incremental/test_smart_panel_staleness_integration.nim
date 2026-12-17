## CTFEAT-M3: Native integration test verifying `TestResultsVM` delegates smart
## action staleness/freshness directly to `src/ct_test/incremental/engine.nim`
## via `src/frontend/viewmodel/host/test_staleness.nim`.

import std/[options, os, strutils, tables, times, unittest]
import results

import isonim/core/[owner, signals, computation]

import ../contracts
import ./engine
import ../../frontend/viewmodel/viewmodels/test_results_vm
import ../../frontend/viewmodel/host/test_staleness

proc testItem(id, selector, file: string; line: int): TestItem =
  TestItem(id: id, providerId: "python-pytest", language: "python",
           framework: "pytest", name: selector, kind: tikCase,
           file: file, range: SourceRange(startLine: line, startColumn: 1,
                                          endLine: line, endColumn: 1),
           selector: selector, parentId: "", tags: @[],
           location: LocationProvenance(source: lskParser, detail: "",
                                        confidence: lcHigh),
           stale: false, staleReason: "")

proc finishedEv(testId: string; status: TestResultStatus): TestEvent =
  TestEvent(schemaVersion: TestEventSchemaVersion, kind: tekTestFinished,
            providerId: "python-pytest", runId: "r1", testId: testId,
            status: some(status), durationMs: 4,
            trace: none(TraceMetadata), diagnostic: none(TestDiagnostic))

proc recordedEv(testId, recordingId: string): TestEvent =
  TestEvent(schemaVersion: TestEventSchemaVersion, kind: tekRecordingCreated,
            providerId: "python-pytest", runId: "r1", testId: testId,
            status: none(TestResultStatus),
            trace: some(TraceMetadata(traceId: recordingId,
                                      recordingId: recordingId,
                                      path: "/traces/" & recordingId,
                                      backend: "python",
                                      metadata: {"recordedAt": "12:00:00"}
                                        .toTable)),
            diagnostic: none(TestDiagnostic))

suite "CTFEAT-M3 TR-AREQ1: real ct test incremental staleness integration":
  test "unchanged / unexecuted helper stays fresh (recorder == 0); executed helper flips stale (recorder == 1)":
    let tmpRoot = getTempDir() / ("ctfeat_m3_staleness_" & $int64(epochTime() * 1000))
    createDir(tmpRoot / "src")
    createDir(tmpRoot / "traces" / "rec-base")
    writeFile(tmpRoot / "traces" / "rec-base" / "trace_db_metadata.json",
              """{"recorder_backend": "interpreter"}""")
    writeFile(tmpRoot / "traces" / "rec-base" / "trace.ct", "CTFS")
    defer:
      try: removeDir(tmpRoot)
      except CatchableError: discard

    let srcFile = tmpRoot / "src" / "math_test.py"
    let initialSrc =
      "def helper_used(x):\n" &
      "    return x + 1\n" &
      "\n" &
      "def helper_unused(x):\n" &
      "    return x + 100\n" &
      "\n" &
      "def test_math():\n" &
      "    assert helper_used(2) == 3\n"
    writeFile(srcFile, initialSrc)

    let srcLines = initialSrc.split('\n')
    let usedBody = extractFunctionBody("src/math_test.py", srcLines, 1)
    let testBody = extractFunctionBody("src/math_test.py", srcLines, 7)
    check usedBody.isOk and testBody.isOk
    let depUsed = CachedDep(
      fn: ExecutedFunction(name: "helper_used", file: "src/math_test.py", defLine: 1),
      shallow: shallowHash(usedBody.value))
    let depTest = CachedDep(
      fn: ExecutedFunction(name: "test_math", file: "src/math_test.py", defLine: 7),
      shallow: shallowHash(testBody.value))
    var cache = initCache(defaultCachePath(tmpRoot))
    cache.entries["py/test_math"] = CachedTest(
      deepHash: deepHash(@[("helper_used", depUsed.shallow),
                           ("test_math", depTest.shallow)]),
      deps: @[depUsed, depTest],
      deterministic: true,
      bodyHash: "")
    check saveCache(cache).isOk

    createRoot proc(dispose: proc()) =
      var openedExisting: seq[string] = @[]
      var recordedAndOpened: seq[string] = @[]
      let vm = createTestResultsVM()
      vm.setCatalog(TestCatalog(items: @[
        testItem("py/test_math", "test_math", "src/math_test.py", 7),
      ]))
      let onRefresh: TestRowActionProc = proc(testId, selector: string) = discard
      let onOpenExisting: TestRowActionProc = proc(testId, selector: string) =
        openedExisting.add selector
      let onRecordAndOpen: TestRowActionProc = proc(testId, selector: string) =
        recordedAndOpened.add selector
      vm.setRowActions(onRefresh, onOpenExisting, onRecordAndOpen)
      vm.setStalenessChecker(makeCtTestStalenessChecker(
        workspaceRoot = proc(): string = tmpRoot,
        resolveFolder = proc(id: string): string = tmpRoot / "traces" / id,
        requireCache = true))
      vm.ingestEvent(finishedEv("py/test_math", tsPassed))
      vm.ingestEvent(recordedEv("py/test_math", "rec-base"))

      # 1. Fresh baseline -> enters cached recording, recorder == 0.
      vm.refreshStaleness()
      check vm.rows.val[0].freshness == tfFresh
      vm.triggerSmartAction(vm.rows.val[0])
      check openedExisting == @["test_math"]
      check recordedAndOpened.len == 0

      # 2. Negative control: edit `helper_unused` (NOT executed by `test_math`).
      let editedUnused = initialSrc.replace("return x + 100", "return x + 200")
      writeFile(srcFile, editedUnused)
      vm.refreshStaleness()
      check vm.rows.val[0].freshness == tfFresh
      vm.triggerSmartAction(vm.rows.val[0])
      check openedExisting.len == 2
      check recordedAndOpened.len == 0

      # 3. Positive case: edit `helper_used` (executed by `test_math`).
      let editedUsed = editedUnused.replace("return x + 1\n", "return x + 2\n")
      writeFile(srcFile, editedUsed)
      vm.refreshStaleness()
      check vm.rows.val[0].freshness == tfStale
      check "helper_used" in vm.rows.val[0].staleReason
      check vm.openButtonMode(vm.rows.val[0]) == obmRefreshAndOpen
      vm.triggerSmartAction(vm.rows.val[0])
      check recordedAndOpened == @["test_math"]
      check openedExisting.len == 2
      dispose()

  test "Noir (.nr) brace-extracted functions stay fresh until an executed function changes":
    let tmpRoot = getTempDir() / ("ctfeat_m3_noir_staleness_" & $int64(epochTime() * 1000))
    createDir(tmpRoot / "src")
    createDir(tmpRoot / "traces" / "rec-nr")
    writeFile(tmpRoot / "traces" / "rec-nr" / "trace_db_metadata.json",
              """{"recorder_backend": "interpreter"}""")
    writeFile(tmpRoot / "traces" / "rec-nr" / "trace.ct", "CTFS")
    defer:
      try: removeDir(tmpRoot)
      except CatchableError: discard

    let srcFile = tmpRoot / "src" / "main.nr"
    let initialNr =
      "fn calc_tax(x: Field) -> Field {\n" &
      "    x + 1\n" &
      "}\n" &
      "\n" &
      "fn unused_helper(x: Field) -> Field {\n" &
      "    x + 99\n" &
      "}\n" &
      "\n" &
      "#[test]\n" &
      "fn test_checkout() {\n" &
      "    assert(calc_tax(2) == 3);\n" &
      "}\n"
    writeFile(srcFile, initialNr)

    let lines = initialNr.split('\n')
    let taxBody = extractFunctionBody("src/main.nr", lines, 1)
    let testBody = extractFunctionBody("src/main.nr", lines, 10)
    check taxBody.isOk and testBody.isOk
    let depTax = CachedDep(
      fn: ExecutedFunction(name: "calc_tax", file: "src/main.nr", defLine: 1),
      shallow: shallowHash(taxBody.value))
    let depTest = CachedDep(
      fn: ExecutedFunction(name: "test_checkout", file: "src/main.nr", defLine: 10),
      shallow: shallowHash(testBody.value))
    var cache = initCache(defaultCachePath(tmpRoot))
    cache.entries["noir/test_checkout"] = CachedTest(
      deepHash: deepHash(@[("calc_tax", depTax.shallow),
                           ("test_checkout", depTest.shallow)]),
      deps: @[depTax, depTest],
      deterministic: true,
      bodyHash: "")
    check saveCache(cache).isOk

    createRoot proc(dispose: proc()) =
      var openedExisting: seq[string] = @[]
      var recordedAndOpened: seq[string] = @[]
      let vm = createTestResultsVM()
      vm.setCatalog(TestCatalog(items: @[
        testItem("noir/test_checkout", "test_checkout", "src/main.nr", 10),
      ]))
      let onRefresh: TestRowActionProc = proc(testId, selector: string) = discard
      let onOpenExisting: TestRowActionProc = proc(testId, selector: string) =
        openedExisting.add selector
      let onRecordAndOpen: TestRowActionProc = proc(testId, selector: string) =
        recordedAndOpened.add selector
      vm.setRowActions(onRefresh, onOpenExisting, onRecordAndOpen)
      vm.setStalenessChecker(makeCtTestStalenessChecker(
        workspaceRoot = proc(): string = tmpRoot,
        resolveFolder = proc(id: string): string = tmpRoot / "traces" / id,
        requireCache = true))
      vm.ingestEvent(finishedEv("noir/test_checkout", tsPassed))
      vm.ingestEvent(recordedEv("noir/test_checkout", "rec-nr"))

      # Unchanged Noir -> fresh cached entry (recorder count == 0).
      vm.refreshStaleness()
      check vm.rows.val[0].freshness == tfFresh
      vm.triggerSmartAction(vm.rows.val[0])
      check openedExisting == @["test_checkout"]
      check recordedAndOpened.len == 0

      # Negative control: edit unused Noir function -> stays fresh (recorder == 0).
      let editedUnused = initialNr.replace("x + 99", "x + 42")
      writeFile(srcFile, editedUnused)
      vm.refreshStaleness()
      check vm.rows.val[0].freshness == tfFresh

      # Positive case: edit `calc_tax` -> flips stale with function name -> re-records (recorder == 1).
      let editedTax = editedUnused.replace("x + 1", "x + 2")
      writeFile(srcFile, editedTax)
      vm.refreshStaleness()
      check vm.rows.val[0].freshness == tfStale
      check "calc_tax" in vm.rows.val[0].staleReason
      vm.triggerSmartAction(vm.rows.val[0])
      check recordedAndOpened == @["test_checkout"]
      dispose()
