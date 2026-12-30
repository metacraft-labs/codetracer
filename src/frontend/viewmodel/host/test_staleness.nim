## NOT-A-TEST-LANE-FILE: this is the native `codetracer test` incremental
## staleness adapter for `TestResultsVM` (`Test-Results-Pane.md` TR-AREQ1),
## named after test staleness rather than a unittest suite.
##
## Bridges `src/ct_test/incremental/engine.nim` (`IncrementalCache`, `decide`,
## `record`) into `TestResultsVM.TestStalenessCheckProc` so the Tests panel
## delegates staleness/freshness decisions to `codetracer test`'s real
## function-level incremental engine instead of duplicating ad-hoc mtime logic.

import std/[os, strutils, tables]
import results

import ../../../ct_test/incremental/engine
import ../viewmodels/test_results_vm

export engine, test_results_vm

proc verdictFromDecision*(decision: IncrementalDecision;
                          hasRecording: bool): TestStalenessVerdict =
  ## Map an `engine.IncrementalDecision` to `TestResultsVM`'s staleness model.
  ## Preserves the incremental engine's fail-safe guarantee: only
  ## `idSkipUnchanged` (with an existing recording) yields `tfFresh`; every
  ## other decision yields `tfStale` (or `tfUnrecorded` when unrecorded).
  if not hasRecording:
    return TestStalenessVerdict(freshness: tfUnrecorded, reason: "")
  case decision.kind
  of idSkipUnchanged:
    TestStalenessVerdict(freshness: tfFresh, reason: "")
  of idRunFresh:
    TestStalenessVerdict(freshness: tfStale,
                         reason: "no incremental cache baseline")
  of idRerunChanged:
    let detail =
      if decision.changedFuncs.len > 0:
        "changed: " & decision.changedFuncs.join(", ")
      else:
        "source changed"
    TestStalenessVerdict(freshness: tfStale, reason: detail)
  of idRerunNonDeterministic:
    TestStalenessVerdict(freshness: tfStale,
                         reason: "non-deterministic test")
  of idRerunFailSafe:
    let detail =
      if decision.reason.len > 0: decision.reason
      else: "incremental verification required"
    TestStalenessVerdict(freshness: tfStale, reason: detail)

proc ctTestStalenessVerdict*(workspaceRoot, testId, traceDir: string;
                             hasRecording: bool;
                             cachePath = ""): TestStalenessVerdict =
  ## Query `codetracer test`'s incremental engine directly for `testId`
  ## against `workspaceRoot` and `traceDir`.
  if not hasRecording:
    return TestStalenessVerdict(freshness: tfUnrecorded, reason: "")
  let effectiveCachePath =
    if cachePath.len > 0: cachePath
    else: defaultCachePath(workspaceRoot)
  let loaded = loadCache(effectiveCachePath)
  if loaded.isErr:
    return TestStalenessVerdict(freshness: tfStale,
                                reason: "incremental cache unreadable: " & loaded.error)
  let decision = decide(testId, traceDir, workspaceRoot, loaded.value)
  verdictFromDecision(decision, hasRecording = true)

proc recordCtTestBaseline*(workspaceRoot, testId, traceDir: string;
                           cachePath = ""): bool =
  ## Record a newly-produced trace into `codetracer test`'s incremental cache
  ## so subsequent staleness checks compare current source against the executed
  ## functions of this trace. Returns true if a baseline entry was persisted.
  if workspaceRoot.len == 0 or testId.len == 0 or traceDir.len == 0:
    return false
  let effectiveCachePath =
    if cachePath.len > 0: cachePath
    else: defaultCachePath(workspaceRoot)
  let loaded = loadCache(effectiveCachePath)
  var cache =
    if loaded.isOk: loaded.value
    else: initCache(effectiveCachePath)
  let recRes = record(cache, testId, traceDir, workspaceRoot)
  if recRes.isErr:
    return false
  saveCache(cache).isOk

proc removeCtTestBaseline*(workspaceRoot, testId: string;
                           cachePath = "") =
  ## Drop `testId` from `codetracer test`'s incremental cache when the user
  ## deletes its recording (`TR-AREQ2`).
  if workspaceRoot.len == 0 or testId.len == 0:
    return
  let effectiveCachePath =
    if cachePath.len > 0: cachePath
    else: defaultCachePath(workspaceRoot)
  if not fileExists(effectiveCachePath):
    return
  let loaded = loadCache(effectiveCachePath)
  if loaded.isErr:
    return
  var cache = loaded.value
  if cache.entries.hasKey(testId):
    cache.entries.del(testId)
    discard saveCache(cache)

proc makeCtTestStalenessChecker*(
    workspaceRoot: proc(): string;
    resolveFolder: proc(recordingId: string): string;
    cachePath = "";
    requireCache = false): TestStalenessCheckProc =
  ## Build a `TestStalenessCheckProc` for `TestResultsVM.setStalenessChecker`
  ## backed by `ct_test/incremental/engine.decide`.
  ##
  ## When `requireCache` is true (or when `<workspace>/.ct-incremental/cache.json`
  ## holds a baseline entry for `row.testId`), `engine.decide` is authoritative.
  ## When `requireCache` is false and a test language has not yet persisted an
  ## incremental cache entry (e.g., an uncached Noir recording), the row keeps
  ## its existing freshness verdict instead of falsely invalidating a freshly
  ## recorded trace.
  proc(row: TestResultsRow): TestStalenessVerdict =
    if not row.hasRecording():
      return TestStalenessVerdict(freshness: tfUnrecorded, reason: "")
    let root = if workspaceRoot.isNil: "" else: workspaceRoot()
    if root.len == 0:
      return TestStalenessVerdict(freshness: row.freshness,
                                  reason: row.staleReason)
    let effectiveCachePath =
      if cachePath.len > 0: cachePath
      else: defaultCachePath(root)
    if not requireCache and not fileExists(effectiveCachePath):
      return TestStalenessVerdict(freshness: row.freshness,
                                  reason: row.staleReason)
    let loaded = loadCache(effectiveCachePath)
    if loaded.isErr:
      return TestStalenessVerdict(freshness: tfStale,
                                  reason: "incremental cache unreadable: " & loaded.error)
    let cache = loaded.value
    if not requireCache and not cache.entries.hasKey(row.testId):
      return TestStalenessVerdict(freshness: row.freshness,
                                  reason: row.staleReason)
    let traceDir =
      if not resolveFolder.isNil and row.recordingId.len > 0:
        resolveFolder(row.recordingId)
      else:
        ""
    let decision = decide(row.testId, traceDir, root, cache)
    verdictFromDecision(decision, hasRecording = true)
