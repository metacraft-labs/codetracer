## test_gutter_services_vm.nim — Pure headless ViewModel unit, latency-budget,
## and negative-control tests for `VcsGutterService`, `LspGutterService`,
## `FoldingGutterService`, and unified `GutterServicesVM` across all four
## configurable gutter styles (`rail`, `nested`, `ide-full`, `compact`) from
## `c1dbc86012` (CTFEAT-M5 / GS-AREQ1, GS-AREQ2, GS-AREQ3).
##
## Justification of deterministic delayed providers (no external I/O):
## - The latency-budget & stale-version-drop suites deliberately inject
##   artificially slow (2000 ms) callback providers and out-of-order response
##   queues so generation-stamped cancellation, < 2 ms p99 editor input
##   responsiveness, and the synchronous-provider negative control are
##   100% deterministic across both C and JavaScript backends.
## - Real `git` repository and real stdio LSP JSON-RPC server tests live in
##   `tests/integration/test_gutter_services_vm_nonblocking_and_real_git_lsp.nim`.
##
## Compile & run on BOTH backends:
##   nim c -r src/frontend/viewmodel/tests/unit/test_gutter_services_vm.nim
##   nim js -r src/frontend/viewmodel/tests/unit/test_gutter_services_vm.nim

import std/[algorithm, strutils, unittest]
when not defined(js):
  import std/[monotimes, os, times]

import ../../store/types
import ../../viewmodels/editor_diagnostics
import ../../viewmodels/gutter_services_vm

const
  HeadSource = """// Settlement verifier
pub struct Vault {
    pub balance: u64,
}

pub fn verify(v: &mut Vault, amt: u64) -> bool {
    if amt == 0 {
        return false;
        // legacy audit hook
    }
    let total = amt;
    assert(v.balance >= total);
    true
}
"""

  EditedSource = """// Settlement verifier
pub struct Vault {
    pub balance: u64,
    pub nonce: u64,
}

pub fn verify(v: &mut Vault, amt: Field) -> bool {
    if amt == 0 {
        return false;
    }
    let total = amt + fee;
    assert(v.balance >= total);
    v.balance -= total;
    v.nonce += 1;
    true
}
"""

# WALL-CLOCK time, not CPU time: a provider that blocks the UI thread on a
# subprocess (`waitForExit`, `execFileSync`) burns almost no CPU, so a CPU-time
# gate would stay green while the editor froze. The negative control below
# blocks in a SLEEP for exactly that reason.
when defined(js):
  proc nowMsHighRes(): float {.importjs: "performance.now(@)".}
  proc blockingSleepMs(ms: int) {.importjs: """((ms) => {
    // A real blocking wait of the thread (no CPU spent): what a synchronous
    // subprocess call does to the renderer.
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
  })(#)""".}
else:
  proc nowMsHighRes(): float =
    float(getMonoTime().ticks) / 1_000_000.0
  proc blockingSleepMs(ms: int) = sleep(ms)

func p99Ms(samples: seq[float]): float =
  if samples.len == 0: return 0.0
  var s = samples
  s.sort()
  let idx = min(s.len - 1, int(float(s.len - 1) * 0.99))
  s[idx]

func maxMs(samples: seq[float]): float =
  for v in samples:
    if v > result: result = v

suite "VcsGutterService: Myers line diff, unified-diff parity, live shift & stale drop":
  test "computeLineDiffHunks classifies added, modified, and deleted hunks accurately":
    let baseLines = splitDocumentLines(HeadSource)
    let curLines = splitDocumentLines(EditedSource)
    let hunks = computeLineDiffHunks(baseLines, curLines)

    check hunks.len == 5
    # Line 4 added: `pub nonce: u64,`
    check hunks[0].kind == vlcAdded and hunks[0].startLine == 4 and hunks[0].endLine == 4
    # Line 7 modified: `amt: u64` -> `amt: Field`
    check hunks[1].kind == vlcModified and hunks[1].startLine == 7 and hunks[1].endLine == 7
    # Line 9 deleted-below: `// legacy audit hook` removed after `return false;`
    check hunks[2].kind == vlcDeletedBelow and hunks[2].startLine == 9
    # Line 11 modified: `let total = amt;` -> `let total = amt + fee;`
    check hunks[3].kind == vlcModified and hunks[3].startLine == 11 and hunks[3].endLine == 11
    # Lines 13..14 added: `v.balance -= total;`, `v.nonce += 1;`
    check hunks[4].kind == vlcAdded and hunks[4].startLine == 13 and hunks[4].endLine == 14

  test "parseUnifiedDiffHunks agrees 1:1 with computeLineDiffHunks":
    let unified = """diff --git a/vault.nr b/vault.nr
--- a/vault.nr
+++ b/vault.nr
@@ -3,0 +4 @@ pub struct Vault {
+    pub nonce: u64,
@@ -6 +7 @@
-pub fn verify(v: &mut Vault, amt: u64) -> bool {
+pub fn verify(v: &mut Vault, amt: Field) -> bool {
@@ -9 +9,0 @@ pub fn verify(v: &mut Vault, amt: Field) -> bool {
-        // legacy audit hook
@@ -11 +11 @@ pub fn verify(v: &mut Vault, amt: Field) -> bool {
-    let total = amt;
+    let total = amt + fee;
@@ -12,0 +13,2 @@ pub fn verify(v: &mut Vault, amt: Field) -> bool {
+    v.balance -= total;
+    v.nonce += 1;
"""
    let parsed = parseUnifiedDiffHunks(unified)
    let computed = computeLineDiffHunks(splitDocumentLines(HeadSource),
                                        splitDocumentLines(EditedSource))
    check parsed.len == computed.len
    for i in 0 ..< parsed.len:
      check parsed[i].kind == computed[i].kind
      check parsed[i].startLine == computed[i].startLine
      check parsed[i].endLine == computed[i].endLine

  test "top-of-file deletion emits vlcDeletedAbove anchored at line 1":
    let hunks = computeLineDiffHunks(@["removed1", "removed2", "keep1", "keep2"],
                                     @["keep1", "keep2"])
    check hunks.len == 1
    check hunks[0].kind == vlcDeletedAbove
    check hunks[0].startLine == 1

  test "live edit line-shift immediately shifts downstream hunks and drops stale async replies":
    var pendingCallbacks: seq[tuple[req: VcsDiffRequest; cb: VcsDiffCallback]] = @[]
    let provider: VcsDiffProvider = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      pendingCallbacks.add (req, onDone)

    let svc = newVcsGutterService(provider = provider, debounceMs = 100)
    svc.openDocument("src/vault.nr", HeadSource, nowMs = 0)
    svc.poll(nowMs = 0)
    check pendingCallbacks.len == 1
    let v1Req = pendingCallbacks[0].req
    let v1Cb = pendingCallbacks[0].cb

    # Seed baseline & hunks at v1 via a live edit on line 11.
    svc.setBaselineText(HeadSource)
    svc.applyLiveEdit(EditedSource, editStartLine = 7, oldEndLine = 7, newEndLine = 7, nowMs = 10)
    # Insert 3 new lines at line 2 -> hunk at line 7 shifts down by +3 to line 10!
    svc.applyLiveEdit(EditedSource, editStartLine = 2, oldEndLine = 2, newEndLine = 5, nowMs = 20)
    check svc.changeKindAt(10) == vlcModified
    check svc.liveShiftEdits == 2

    # Late out-of-order response from v1 arrives now: MUST be dropped cleanly.
    v1Cb(VcsDiffResponse(
      filePath: v1Req.filePath,
      documentVersion: v1Req.documentVersion,
      kind: vdrHunks,
      hunks: @[]
    ))
    check svc.staleResponsesDropped == 1
    # Shifted live mark at line 10 is preserved (not clobbered by stale v1 reply!).
    check svc.changeKindAt(10) == vlcModified

suite "LspGutterService: diagnostics, quick-fix projection, cancellation & crash resilience":
  test "projects error/warning/info/hint/quick-fix priorities and unifies build diagnostics":
    let svc = newLspGutterService(debounceMs = 100)
    svc.openDocument("file:///src/vault.nr", EditedSource, nowMs = 0)

    let ok = svc.applyPublishedDiagnostics("file:///src/vault.nr", svc.documentVersion, [
      LspDiagnosticItem(line1: 8, col1: 5, endLine1: 8, endCol1: 20,
                        severity: ldsInformation, source: "lsp", message: "inlined"),
      LspDiagnosticItem(line1: 9, col1: 5, endLine1: 9, endCol1: 15,
                        severity: ldsWarning, source: "lsp", message: "unused"),
      LspDiagnosticItem(line1: 11, col1: 5, endLine1: 11, endCol1: 22,
                        severity: ldsError, source: "lsp", message: "type mismatch")
    ])
    check ok
    discard svc.applyCodeActions("file:///src/vault.nr", svc.documentVersion, 12, [
      LspCodeActionItem(title: "Wrap in checked_add", kind: "quickfix",
                        line1: 12, isPreferred: true)
    ])
    svc.applyBuildDiagnostics([
      EditorDiagnostic(line: 14, fromColumn: 0, toColumn: 5,
                       severity: blsWarning, message: "warning: implicit cast")
    ])

    check svc.diagnosticKindAt(8) == gdkInfo
    check svc.diagnosticKindAt(9) == gdkWarning
    check svc.diagnosticKindAt(11) == gdkError
    check svc.diagnosticKindAt(12) == gdkQuickFix
    check svc.hasQuickFixAt(12)
    check svc.diagnosticKindAt(14) == gdkWarning
    check svc.errorCount == 1
    check svc.warningCount == 2
    check "Wrap in checked_add" in svc.tooltipAt(12)
    check "type mismatch" in svc.tooltipAt(11)

  test "cancels superseded requests, drops stale versions, and recovers from server crash":
    var cancelledIds: seq[uint64] = @[]
    var pendingActionCbs: seq[tuple[req: LspCodeActionRequest; cb: LspCodeActionCallback]] = @[]
    let reqActionsCb = proc(req: LspCodeActionRequest; onDone: LspCodeActionCallback) =
      pendingActionCbs.add (req, onDone)
    let cancelCb = proc(reqId: uint64) =
      cancelledIds.add reqId
    let prov = LspGutterProvider(
      requestCodeActions: reqActionsCb,
      cancelRequest: cancelCb
    )
    let svc = newLspGutterService(provider = prov, debounceMs = 50)
    svc.openDocument("file:///src/vault.nr", EditedSource, nowMs = 0)
    svc.poll(nowMs = 0)
    check pendingActionCbs.len == 1
    let firstReq = pendingActionCbs[0].req
    let firstCb = pendingActionCbs[0].cb

    # Edit supersedes first request -> cancellation token fired!
    svc.applyLiveEdit(EditedSource & "\n", 15, 15, 16, nowMs = 10)
    check cancelledIds == @[firstReq.requestId]

    # Stale reply for firstReq arrives late -> dropped cleanly.
    firstCb(LspCodeActionReply(
      requestId: firstReq.requestId,
      uri: firstReq.uri,
      documentVersion: firstReq.documentVersion,
      line1: firstReq.line1,
      ok: true,
      actions: @[LspCodeActionItem(title: "stale fix", kind: "quickfix", line1: 1)]
    ))
    check svc.staleResponsesDropped == 1
    check not svc.hasQuickFixAt(1)

    # Server crash transitions cleanly without blocking, and restart resumes sync.
    svc.onServerCrashed("SIGSEGV in language server", clearStaleDiagnostics = true)
    check svc.serverStatus == lssCrashed
    check "SIGSEGV" in svc.degradedReason
    svc.onServerRestarted(nowMs = 200)
    check svc.serverStatus == lssReady
    check svc.restartCount == 1
    svc.poll(nowMs = 200)
    check pendingActionCbs.len == 2

suite "FoldingGutterService: indentation scopes, collapse/shift & LSP merge":
  test "computes indentation fold ranges, toggles collapse, and shifts on edits":
    let svc = newFoldingGutterService()
    svc.openDocument("file:///src/vault.nr", EditedSource, nowMs = 0)
    # Line 2 (`pub struct Vault {`) and line 7 (`pub fn verify(...)`) open scopes.
    check svc.isFoldable(2)
    check svc.foldStateAt(2) == gfsExpanded
    check svc.isFoldable(7)

    check svc.foldLine(7)
    check svc.foldStateAt(7) == gfsCollapsed
    check svc.isLineHidden(8)
    check not svc.isLineHidden(7)

    # Insert 2 lines at line 1 -> collapsed fold at line 7 shifts to line 9!
    let shiftedSrc = "// header1\n// header2\n" & EditedSource
    svc.applyLiveEdit(shiftedSrc, editStartLine = 1, oldEndLine = 1, newEndLine = 3, nowMs = 10)
    check svc.foldStateAt(9) == gfsCollapsed
    check svc.isLineHidden(10)

    check svc.toggleFold(9)
    check svc.foldStateAt(9) == gfsExpanded
    check not svc.isLineHidden(10)

suite "Unified GutterServicesVM: 4 gutter styles, debug marks, overview ruler & < 2ms latency gate":
  test "combines VCS, LSP, folding, debug marks, and overview ruler across all 4 styles":
    let vm = createGutterServicesVM()
    vm.openDocument("src/vault.nr", "file:///src/vault.nr", EditedSource,
                    nowMs = 0, baselineText = HeadSource, hasBaseline = true)
    vm.setTracepoint(7)
    vm.setBreakpoint(9, enabled = true, conditional = true, condition = "amt > 0")
    vm.setBreakpoint(11, enabled = true)
    vm.setBreakpoint(13, enabled = true)
    vm.setTracepoint(13)
    vm.setBreakpoint(14, enabled = false)
    vm.setExecutionLine(11)
    discard vm.lsp.applyPublishedDiagnostics(vm.uri, vm.documentVersion, [
      LspDiagnosticItem(line1: 11, col1: 1, endLine1: 11, endCol1: 10,
                        severity: ldsError, source: "lsp", message: "boom"),
      LspDiagnosticItem(line1: 9, col1: 1, endLine1: 9, endCol1: 10,
                        severity: ldsWarning, source: "lsp", message: "warn")
    ])
    discard vm.lsp.applyCodeActions(vm.uri, vm.documentVersion, 12, [
      LspCodeActionItem(title: "Fix cast", kind: "quickfix", line1: 12)
    ])

    for style in [gsRail, gsNested, gsIdeFull, gsCompact]:
      vm.setGutterStyle(style)
      let snap = vm.viewportSnapshot(1, vm.lineCount)
      check snap.style == style
      check snap.lines.len == vm.lineCount
      # Verify every debug glyph state from c1dbc86012 is projected accurately.
      check snap.lines[6].debugGlyph == dgkTracepoint
      check snap.lines[8].debugGlyph == dgkBreakpointConditional
      check snap.lines[10].debugGlyph == dgkBreakpoint
      check snap.lines[10].isExecutionLine
      check snap.lines[12].debugGlyph == dgkBreakpointTracepoint
      check snap.lines[13].debugGlyph == dgkBreakpointDisabled
      # Verify live VCS & LSP & folding on the same snapshot.
      check snap.lines[3].vcsChange == vlcAdded
      check snap.lines[6].vcsChange == vlcModified
      check snap.lines[8].vcsChange == vlcDeletedBelow
      check snap.lines[10].diagnostic == gdkError
      check snap.lines[11].diagnostic == gdkQuickFix
      check snap.lines[11].hasQuickFix
      check snap.lines[1].foldState == gfsExpanded

    let ticks = vm.overviewTicks(viewportHeightPx = 400)
    check ticks.len > 0

  test "GS-AREQ2 latency stress: >= 50 keystrokes + snapshots stay < 2ms p99 under 2000ms delayed git/LSP":
    # Delayed async providers queue responses for 2000 ms later (never blocking caller).
    var delayedVcs: seq[tuple[readyAtMs: int64; req: VcsDiffRequest; cb: VcsDiffCallback]] = @[]
    var delayedLsp: seq[tuple[readyAtMs: int64; req: LspCodeActionRequest; cb: LspCodeActionCallback]] = @[]

    let slowVcsProvider: VcsDiffProvider = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      delayedVcs.add (readyAtMs: 2000'i64 + int64(req.documentVersion), req: req, cb: onDone)

    let slowLspActionsCb = proc(req: LspCodeActionRequest; onDone: LspCodeActionCallback) =
      delayedLsp.add (readyAtMs: 2000'i64 + int64(req.documentVersion), req: req, cb: onDone)
    let slowLspProvider = LspGutterProvider(
      requestCodeActions: slowLspActionsCb
    )

    let vm = createGutterServicesVM(
      vcsProvider = slowVcsProvider,
      lspProvider = slowLspProvider,
      vcsDebounceMs = 50,
      lspDebounceMs = 50
    )
    vm.openDocument("src/vault.nr", "file:///src/vault.nr", HeadSource, nowMs = 0)
    vm.tick(nowMs = 0)
    check delayedVcs.len == 1

    # Warm up JS V8 Ignition/TurboFan JIT & allocators before measuring steady-state p99.
    var buf = HeadSource
    var simNow = 10'i64
    for w in 1 .. 50:
      buf.add "// warmup " & $w & "\n"
      vm.applyEdit(buf, editStartLine = 13 + w, oldEndLine = 13 + w,
                   newEndLine = 14 + w, nowMs = simNow)
      vm.setCursorLine(min(vm.lineCount, 1 + (w mod 14)), nowMs = simNow)
      vm.tick(nowMs = simNow)
      discard vm.viewportSnapshot(1, min(40, vm.lineCount))
      simNow += 15

    # Simulate 200 rapid keystrokes, cursor moves, and snapshot reads while the
    # 2000ms git & LSP providers are in flight (200 samples gives a statistically
    # stable p99 even on heavily loaded shared CI runners).
    # Each front-end's own edit path: the native ones hand the VM their
    # (native) text per edit; the Desktop hands it the change's line range
    # only and the text is read at the debounce (`textSource`), which this
    # loop's 15 ms keystrokes never reach.
    vm.textSource = proc(): string = buf
    var latenciesMs: seq[float] = @[]
    for i in 1 .. 200:
      buf.add "// live keystroke " & $i & "\n"
      let t0 = nowMsHighRes()
      when defined(js):
        vm.applyEditRange(editStartLine = 63 + i, oldEndLine = 63 + i,
                          newEndLine = 64 + i, nowMs = simNow)
      else:
        vm.applyEdit(buf, editStartLine = 63 + i, oldEndLine = 63 + i,
                     newEndLine = 64 + i, nowMs = simNow)
      vm.setCursorLine(min(vm.lineCount, 1 + (i mod 14)), nowMs = simNow)
      vm.tick(nowMs = simNow)
      let snap = vm.viewportSnapshot(1, min(40, vm.lineCount))
      let elapsedMs = nowMsHighRes() - t0
      latenciesMs.add elapsedMs
      check snap.lines.len > 0
      simNow += 15

    # Vacuity guard: >= 50 keystrokes measured (200), p99 strictly < 2.0 ms.
    check latenciesMs.len == 200
    let p99 = p99Ms(latenciesMs)
    let mx = maxMs(latenciesMs)
    checkpoint "GS-AREQ2 latency (200 keystrokes under 2000ms slow providers): p99=" &
               formatFloat(p99, ffDecimal, 4) & "ms, max=" &
               formatFloat(mx, ffDecimal, 4) & "ms"
    check p99 < 2.0

    # ONE REQUEST IN FLIGHT: 250 edits while the first 2000 ms request is
    # out queued the newest version behind it instead of piling up requests.
    vm.tick(nowMs = simNow + 200)
    check delayedVcs.len == 1
    check vm.vcs.queuedAfterInFlight
    let expectedFinal = computeLineDiffHunks(splitDocumentLines(HeadSource),
                                             splitDocumentLines(buf))
    # Its (stale) answer is dropped, and the newest version goes out at once.
    let first = delayedVcs[0]
    first.cb(VcsDiffResponse(
      filePath: first.req.filePath,
      documentVersion: first.req.documentVersion,
      kind: vdrHunks,
      hunks: @[]
    ))
    check vm.vcs.staleResponsesDropped == 1
    check vm.nextDeadlineMs() == 0
    vm.tick(nowMs = simNow + 210)
    check delayedVcs.len == 2
    check delayedVcs[^1].req.documentVersion == vm.vcs.documentVersion
    check delayedVcs[^1].req.currentText == buf
    let lastItem = delayedVcs[^1]
    lastItem.cb(VcsDiffResponse(
      filePath: lastItem.req.filePath,
      documentVersion: lastItem.req.documentVersion,
      kind: vdrHunks,
      hunks: expectedFinal
    ))
    check vm.vcs.hunks == expectedFinal
    check vm.vcs.syncedVersion == vm.vcs.documentVersion

  test "NEGATIVE CONTROL: a synchronous blocking provider breaches the 2ms latency gate":
    ## Proves the < 2ms latency assertion is falsifiable: a provider that blocks
    ## synchronously on the UI thread immediately fails the 2ms gate. It
    ## BLOCKS (sleeps, as a synchronous subprocess wait does) rather than
    ## spinning, so the gate is shown to see waits that burn no CPU.
    let blockingVcsProvider: VcsDiffProvider = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      blockingSleepMs(6)
      onDone(VcsDiffResponse(
        filePath: req.filePath,
        documentVersion: req.documentVersion,
        kind: vdrHunks,
        hunks: @[]
      ))

    let vm = createGutterServicesVM(vcsProvider = blockingVcsProvider, vcsDebounceMs = 0)
    vm.openDocument("src/vault.nr", "file:///src/vault.nr", HeadSource, nowMs = 0)
    let t0 = nowMsHighRes()
    vm.tick(nowMs = 0)
    let elapsedMs = nowMsHighRes() - t0
    checkpoint "Negative control synchronous provider latency: " &
               formatFloat(elapsedMs, ffDecimal, 3) & "ms"
    check elapsedMs >= 2.0
