## test_gutter_services_rework.nim — CTFEAT-M5 review findings, pinned at the
## ViewModel level on BOTH backends (C and JavaScript). Each suite names the
## finding it holds; each was written to fail on the code the review read.
##
## - F1  a cursor move after a keystroke must not lose the debounce: the
##       scheduler drives the VM with Monaco's event order (content change,
##       then cursor) on a SIMULATED timer, and the VCS re-diff, the LSP
##       code-action query and the fold rescan all run after typing stops.
##       The negative control replays the first bridge's single fixed-delay
##       timer and shows it never dispatches.
## - F2  a HEAD baseline that arrives after edits is diffed against the
##       edited buffer, never the text as opened.
## - F4  a keystroke reads no text: the buffer is read once per due
##       debounce, and a snapshot is as long as the viewport, not the file.
## - F5  a large rewrite falls back within the Myers bound, quickly.
## - F7  a server's version is compared with the clock it was sent; a
##       version-less result is held until the buffer is quiet.
## - F8  one baseline read in flight; the baseline expires and is
##       invalidated on demand.
## - F11 every change of a multi-change edit moves the marks.
## - closing while an answer is in flight: nothing ticks afterwards.
##
## Real timers (`setTimeout`) are driven by the JavaScript-only
## `test_gutter_desktop_js.nim`; real git and real language servers by
## `tests/integration/test_gutter_services_vm_nonblocking_and_real_git_lsp.nim`.

import std/[algorithm, sequtils, strutils, tables, unittest]
when not defined(js):
  import std/monotimes

import ../../viewmodels/gutter_services_vm
import ../../viewmodels/gutter_tick_scheduler
import ../../viewmodels/editor_diagnostics
import ../../store/types

const
  Head = "fn a() {\n    one();\n    two();\n}\n\nfn b() {\n    three();\n}\n"

when defined(js):
  proc wallMs(): float {.importjs: "performance.now(@)".}
else:
  proc wallMs(): float = float(getMonoTime().ticks) / 1_000_000.0

# ---------------------------------------------------------------------------
# A simulated timer queue: `setTimeout` semantics on a clock the test moves.
# ---------------------------------------------------------------------------

type
  SimTimers = ref object
    now: int64
    nextId: int
    due: seq[tuple[id: int; at: int64; cb: proc() {.closure.}]]

proc start(t: SimTimers; cb: proc() {.closure.}; delayMs: int): int =
  inc t.nextId
  t.due.add (t.nextId, t.now + int64(max(0, delayMs)), cb)
  t.nextId

proc cancel(t: SimTimers; id: int) =
  for i in countdown(t.due.high, 0):
    if t.due[i].id == id: t.due.delete(i)

proc advanceTo(t: SimTimers; target: int64) =
  ## Fire every timer due up to `target`, in time order, the clock following.
  while true:
    var best = -1
    for i, d in t.due:
      if d.at <= target and (best < 0 or d.at < t.due[best].at):
        best = i
    if best < 0: break
    let d = t.due[best]
    t.due.delete(best)
    t.now = d.at
    d.cb()
  t.now = target

proc schedulerOn(t: SimTimers; vm: GutterServicesVM): GutterTickScheduler =
  let timers = t
  newGutterTickScheduler(vm,
    proc(cb: proc() {.closure.}; delayMs: int): int = timers.start(cb, delayMs),
    proc(handle: int) = timers.cancel(handle),
    proc(): int64 = timers.now)

proc linesOf(n: int; prefix = "line"): string =
  for i in 1 .. n:
    result.add prefix & " " & $i & "\n"

suite "F1: the debounce survives Monaco's content-then-cursor order":
  test "after typing stops, VCS re-diffs, LSP asks for code actions and folds rescan":
    let timers = SimTimers()
    var vcsRequests: seq[VcsDiffRequest] = @[]
    var actionRequests: seq[LspCodeActionRequest] = @[]
    var buffer = Head
    let vcsProviderFn1 = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      vcsRequests.add req
      # The provider answers asynchronously, 30 ms later.
      discard timers.start(proc() =
        onDone(VcsDiffResponse(filePath: req.filePath,
                               documentVersion: req.documentVersion,
                               kind: vdrBaselineText, baselineText: Head)), 30)
    let vm = createGutterServicesVM(
      vcsProvider = vcsProviderFn1,
      lspProvider = LspGutterProvider(
        requestCodeActions: proc(req: LspCodeActionRequest; onDone: LspCodeActionCallback) =
          actionRequests.add req))
    vm.textSource = proc(): string = buffer
    let sched = timers.schedulerOn(vm)
    # Each provider answer re-arms (the bridge does this in its callbacks).
    vm.onSnapshotChanged = proc(v: uint64) = sched.arm()
    vm.openDocument("a.rs", "file:///a.rs", Head, nowMs = 0)
    sched.arm()
    timers.advanceTo(100)
    check vcsRequests.len == 1
    let foldsBefore = vm.folding.ranges.len

    # Type 5 characters on line 2, 60 ms apart, each followed by the cursor
    # event Monaco fires right after it.
    for i in 1 .. 5:
      timers.advanceTo(timers.now + 60)
      buffer = Head.replace("one()", "one" & $i & "()")
      vm.applyEditRange(2, 2, 2, timers.now)
      sched.arm()
      vm.setCursorLine(2, timers.now)
      sched.arm()
    let typedAt = timers.now
    # Add a new function: the fold rescan must find it.
    buffer.add "fn c() {\n    four();\n}\n"
    vm.applyEditRange(9, 9, 12, timers.now)
    sched.arm()
    vm.setCursorLine(10, timers.now)
    sched.arm()

    timers.advanceTo(typedAt + 1000)
    # The re-diff ran for the newest version, with the edited text...
    check vcsRequests.len == 2
    check vcsRequests[^1].documentVersion == vm.vcs.documentVersion
    check "one5()" in vcsRequests[^1].currentText
    check vm.vcs.syncedVersion == vm.vcs.documentVersion
    # ...and the optimistic "modified" mark on line 2 became the real diff.
    check vm.vcs.changeKindAt(2) == vlcModified
    check vm.vcs.changeKindAt(9) == vlcAdded
    check vm.vcs.changeKindAt(10) == vlcAdded
    # The code-action query went out for the line the cursor rests on.
    check actionRequests.len >= 2
    check actionRequests[^1].line1 == 10
    # The folds were recomputed from the new text: `fn c` folds now.
    check vm.folding.isFoldable(9)
    check vm.folding.ranges.len > foldsBefore
    # Nothing is left pending, and no timer is armed for nothing.
    check vm.nextDeadlineMs() < 0
    check timers.due.len == 0

  test "NEGATIVE CONTROL: the first bridge's single fixed-delay timer never re-diffs":
    ## The review's reproduction: the edit asks for a tick at debounce + 5 ms,
    ## the cursor move right after it replaces that with an 85 ms tick, and at
    ## 85 ms nothing is due yet; nothing re-arms. Run here against the same VM,
    ## it dispatches nothing after typing — so the suite above can tell.
    let timers = SimTimers()
    var vcsRequests = 0
    let vcsProviderFn2 = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      inc vcsRequests
      onDone(VcsDiffResponse(filePath: req.filePath,
                             documentVersion: req.documentVersion,
                             kind: vdrBaselineText, baselineText: Head))
    let vm = createGutterServicesVM(
      vcsProvider = vcsProviderFn2)
    var legacyTimer = 0
    proc legacySchedule(delayMs: int) =
      if legacyTimer != 0: timers.cancel(legacyTimer)
      legacyTimer = timers.start(proc() =
        legacyTimer = 0
        vm.tick(timers.now), delayMs)
    vm.openDocument("a.rs", "file:///a.rs", Head, nowMs = 0)
    legacySchedule(1)
    timers.advanceTo(50)
    check vcsRequests == 1
    for i in 1 .. 3:
      timers.advanceTo(timers.now + 60)
      vm.applyEdit(Head.replace("one()", "one" & $i & "()"), 2, 2, 2, timers.now)
      legacySchedule(int(vm.vcs.debounceMs) + 5)
      vm.setCursorLine(2 + i mod 2, timers.now)
      legacySchedule(85)
    timers.advanceTo(timers.now + 5000)
    check vcsRequests == 1
    check vm.vcs.syncedVersion < vm.vcs.documentVersion

  test "arming never replaces an earlier-due timer with a later one":
    let timers = SimTimers()
    let vcsProviderFn3 = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      discard
    let vm = createGutterServicesVM(
      vcsProvider = vcsProviderFn3,
      vcsDebounceMs = 120, lspDebounceMs = 150)
    let sched = timers.schedulerOn(vm)
    vm.openDocument("a.rs", "file:///a.rs", Head, nowMs = 0)
    timers.advanceTo(10)
    vm.applyEdit(Head & "x\n", 9, 9, 10, nowMs = 10)
    sched.arm()
    check sched.timerDueMs == 130
    # A later deadline does not move the armed timer...
    vm.lsp.pendingDiagDebounce = true
    vm.lsp.diagDebounceDeadlineMs = 900
    sched.arm()
    check sched.timerDueMs == 130
    # ...an earlier one does.
    vm.vcs.debounceDeadlineMs = 40
    sched.arm()
    check sched.timerDueMs == 40
    check timers.due.len == 1

suite "F2: a late HEAD baseline is diffed against the LIVE buffer":
  test "open, edit, then the baseline answer for the current version":
    var pending: seq[tuple[req: VcsDiffRequest; cb: VcsDiffCallback]] = @[]
    let providerFn4 = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      pending.add (req, onDone)
    let svc = newVcsGutterService(
      provider = providerFn4,
      debounceMs = 50)
    svc.openDocument("a.rs", Head, nowMs = 0)
    let edited = Head.replace("two();", "two();\n    added();")
    svc.applyLiveEdit(edited, 3, 3, 4, nowMs = 5)
    svc.poll(nowMs = 100)
    check pending.len == 1
    check pending[0].req.needBaseline
    check pending[0].req.documentVersion == svc.documentVersion
    pending[0].cb(VcsDiffResponse(filePath: "a.rs",
                                  documentVersion: pending[0].req.documentVersion,
                                  kind: vdrBaselineText, baselineText: Head))
    # The edited buffer's diff: one added line, line 4.
    check svc.hunks == computeLineDiffHunks(splitDocumentLines(Head),
                                            splitDocumentLines(edited))
    check svc.hunks.len == 1
    check svc.hunks[0].kind == vlcAdded and svc.hunks[0].startLine == 4

  test "a STALE baseline answer is cached, and the re-diff does not read git again":
    var pending: seq[tuple[req: VcsDiffRequest; cb: VcsDiffCallback]] = @[]
    let providerFn5 = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      pending.add (req, onDone)
    let svc = newVcsGutterService(
      provider = providerFn5,
      debounceMs = 50)
    svc.openDocument("a.rs", Head, nowMs = 0)
    svc.poll(nowMs = 0)
    check pending.len == 1 and pending[0].req.needBaseline
    # The user types while `git show` runs.
    svc.applyLiveEdit(Head & "x\n", 9, 9, 10, nowMs = 10)
    svc.poll(nowMs = 100)
    check pending.len == 1          # one request out at a time
    pending[0].cb(VcsDiffResponse(filePath: "a.rs",
                                  documentVersion: pending[0].req.documentVersion,
                                  kind: vdrBaselineText, baselineText: Head))
    check svc.staleResponsesDropped == 1
    check svc.hasBaseline
    svc.poll(nowMs = 101)
    check pending.len == 2
    check not pending[1].req.needBaseline
    check pending[1].req.documentVersion == svc.documentVersion

  test "setBaselineText diffs the text handed over since, not the cached lines":
    let svc = newVcsGutterService(debounceMs = 50)
    svc.openDocument("a.rs", Head, nowMs = 0)
    svc.setCurrentText(Head & "tail\n")
    svc.setBaselineText(Head)
    check svc.hunks.len == 1 and svc.hunks[0].kind == vlcAdded and
          svc.hunks[0].startLine == 9

suite "F4: no whole-buffer work per keystroke":
  test "200 keystrokes read the buffer once per due debounce, not per key":
    var buffer = linesOf(20_000)
    var reads = 0
    let vcsProviderFn6 = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      discard
    let vm = createGutterServicesVM(
      vcsProvider = vcsProviderFn6,
      vcsDebounceMs = 120)
    vm.textSource = proc(): string =
      inc reads
      buffer
    vm.openDocument("big.txt", "file:///big.txt", buffer, nowMs = 0)
    vm.tick(0)
    var now = 1'i64
    for i in 1 .. 200:
      vm.applyEditRange(10_000, 10_000, 10_000, now)
      vm.tick(now)
      now += 10
    check reads == 0
    check vm.textReads == 0
    vm.tick(now + 200)
    check reads == 1
    check vm.textReads == 1

  test "a snapshot is as long as the viewport, not the file":
    let vm = createGutterServicesVM()
    let text = linesOf(200_000)
    vm.openDocument("big.txt", "file:///big.txt", text, nowMs = 0,
                    baselineText = linesOf(200_000, "old"), hasBaseline = true)
    let t0 = wallMs()
    let snap = vm.viewportSnapshot(100_000, 100_039)
    let ms = wallMs() - t0
    check snap.lines.len == 40
    check snap.lineCount == 200_000
    check snap.lineAt(100_020).line1 == 100_020
    check snap.lineAt(5).line1 == 0
    checkpoint "40-line snapshot of a 200,000-line file: " & formatFloat(ms, ffDecimal, 3) & " ms"
    check ms < 5.0

suite "F5: the diff stays bounded":
  test "a whole-file rewrite falls back to one hunk within the Myers bound":
    let base = splitDocumentLines(linesOf(6_000, "a"))
    let cur = splitDocumentLines(linesOf(6_000, "b"))
    let t0 = wallMs()
    let hunks = computeLineDiffHunks(base, cur)
    let ms = wallMs() - t0
    check hunks.len == 1
    check hunks[0].kind == vlcModified
    check hunks[0].startLine == 1 and hunks[0].endLine == 6_000
    checkpoint "6,000-line rewrite: " & formatFloat(ms, ffDecimal, 1) & " ms"
    check ms < 5_000.0

  test "a tighter bound falls back sooner (the in-thread cap)":
    let base = splitDocumentLines(linesOf(300, "a"))
    var curText = ""
    for i in 1 .. 300:
      curText.add (if i mod 2 == 0: "b " else: "a ") & $i & "\n"
    let cur = splitDocumentLines(curText)
    check computeLineDiffHunks(base, cur).len > 1
    check computeLineDiffHunks(base, cur, maxEditDistance = 10).len == 1

  test "the windowed Myers trace agrees with a reference LCS on random edits":
    ## The trace keeps only the 2d+1 live diagonals per step; a reference
    ## O(NM) LCS counts the lines that must be inserted/deleted, which the
    ## hunks must account for exactly.
    var seed = 12345'u32
    proc rnd(n: int): int =
      seed = seed * 1103515245'u32 + 12345'u32
      int((seed shr 8) mod uint32(n))
    for trial in 1 .. 200:
      var base: seq[string] = @[]
      for i in 0 ..< 1 + rnd(40): base.add "l" & $rnd(8)
      var cur = base
      for e in 0 ..< 1 + rnd(6):
        case rnd(3)
        of 0: cur.insert("n" & $rnd(8), rnd(cur.len + 1))
        of 1:
          if cur.len > 0: cur.delete(rnd(cur.len))
        else:
          if cur.len > 0: cur[rnd(cur.len)] = "m" & $rnd(8)
      var lcs = newSeq[seq[int]](base.len + 1)
      for i in 0 .. base.len: lcs[i] = newSeq[int](cur.len + 1)
      for i in countdown(base.len - 1, 0):
        for j in countdown(cur.len - 1, 0):
          lcs[i][j] = if base[i] == cur[j]: lcs[i + 1][j + 1] + 1
                      else: max(lcs[i + 1][j], lcs[i][j + 1])
      let common = lcs[0][0]
      var added = 0
      var removed = 0
      for h in computeLineDiffHunks(base, cur):
        added += h.newCount
        removed += h.oldCount
      check added == cur.len - common
      check removed == base.len - common

suite "F7: stale diagnostics are dropped by the clock the server was sent":
  test "external version ids (Monaco's model.getVersionId)":
    let svc = newLspGutterService(debounceMs = 100)
    svc.openDocument("file:///a.rs", Head, nowMs = 0)
    svc.useExternalVersions = true
    svc.externalVersion = 41
    # The service's own counter is 1: a version-41 answer must still apply,
    # and a version-40 one must not.
    check svc.applyPublishedDiagnostics("file:///a.rs", 41, [
      LspDiagnosticItem(line1: 2, severity: ldsError, message: "e")], nowMs = 500)
    check svc.diagnosticKindAt(2) == gdkError
    check not svc.applyPublishedDiagnostics("file:///a.rs", 40, [
      LspDiagnosticItem(line1: 3, severity: ldsError, message: "old")], nowMs = 600)
    check svc.diagnosticKindAt(3) == gdkNone
    check svc.staleResponsesDropped == 1

  test "a version-less result is held while the user types, then applied":
    let svc = newLspGutterService(debounceMs = 100)
    svc.openDocument("file:///a.rs", Head, nowMs = 0)
    svc.applyLiveEditRange(2, 2, 2, nowMs = 1000)
    check not svc.applyPublishedDiagnostics("file:///a.rs", 0, [
      LspDiagnosticItem(line1: 2, severity: ldsWarning, message: "w")], nowMs = 1030)
    check svc.diagnosticKindAt(2) == gdkNone
    check svc.nextDeadlineMs() == 1100
    svc.poll(1100)
    check svc.diagnosticKindAt(2) == gdkWarning

  test "a held version-less result is discarded by the next edit":
    let svc = newLspGutterService(debounceMs = 100)
    svc.openDocument("file:///a.rs", Head, nowMs = 0)
    svc.applyLiveEditRange(2, 2, 2, nowMs = 1000)
    discard svc.applyPublishedDiagnostics("file:///a.rs", 0, [
      LspDiagnosticItem(line1: 2, severity: ldsWarning, message: "w")], nowMs = 1030)
    svc.applyLiveEditRange(2, 2, 3, nowMs = 1050)
    svc.poll(1200)
    check svc.diagnosticKindAt(2) == gdkNone
    check svc.staleResponsesDropped == 1

suite "F8: the HEAD baseline is a cache with one read in flight":
  test "one baseline read out; a second debounce waits for it":
    var requests = 0
    let providerFn7 = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      inc requests
    let svc = newVcsGutterService(
      provider = providerFn7,
      debounceMs = 50)
    svc.openDocument("a.rs", Head, nowMs = 0)
    svc.poll(0)
    for i in 1 .. 10:
      svc.applyLiveEditRange(2, 2, 2, nowMs = int64(i * 100))
      svc.poll(int64(i * 100 + 60))
    check requests == 1
    check svc.queuedAfterInFlight

  test "a provider that never answers is given up on after the timeout":
    var requests = 0
    let providerFn8 = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      inc requests
    let svc = newVcsGutterService(
      provider = providerFn8,
      debounceMs = 50, inFlightTimeoutMs = 1000)
    svc.openDocument("a.rs", Head, nowMs = 0)
    svc.poll(0)
    svc.applyLiveEditRange(2, 2, 2, nowMs = 10)
    svc.poll(100)
    check requests == 1
    check svc.nextDeadlineMs() == 1000
    svc.poll(1000)
    check requests == 2

  test "the baseline expires, and invalidation re-reads it at once":
    var reqs: seq[VcsDiffRequest] = @[]
    var cbs: seq[VcsDiffCallback] = @[]
    let providerFn9 = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      reqs.add req
      cbs.add onDone
    let svc = newVcsGutterService(
      provider = providerFn9,
      debounceMs = 50, baselineMaxAgeMs = 5000)
    svc.openDocument("a.rs", Head, nowMs = 0)
    svc.poll(0)
    cbs[^1](VcsDiffResponse(filePath: "a.rs", documentVersion: reqs[^1].documentVersion,
                            kind: vdrBaselineText, baselineText: Head))
    svc.applyLiveEditRange(2, 2, 2, nowMs = 1000)
    svc.poll(1100)
    check not reqs[^1].needBaseline           # cache still fresh
    cbs[^1](VcsDiffResponse(filePath: "a.rs", documentVersion: reqs[^1].documentVersion,
                            kind: vdrHunks))
    svc.applyLiveEditRange(2, 2, 2, nowMs = 6000)
    svc.poll(6100)
    check reqs[^1].needBaseline               # older than 5 s: read again
    cbs[^1](VcsDiffResponse(filePath: "a.rs", documentVersion: reqs[^1].documentVersion,
                            kind: vdrBaselineText, baselineText: Head))
    svc.invalidateBaseline(nowMs = 6200)      # a commit, a checkout, focus
    check svc.nextDeadlineMs() == 6200
    svc.poll(6200)
    check reqs[^1].needBaseline
    check reqs.len == 4

  test "a provider-refreshed baseline (Desktop's worker) counts as fresh":
    var reqs: seq[VcsDiffRequest] = @[]
    var cbs: seq[VcsDiffCallback] = @[]
    let providerFn10 = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
      reqs.add req
      cbs.add onDone
    let svc = newVcsGutterService(
      provider = providerFn10,
      debounceMs = 50)
    svc.openDocument("a.rs", "", nowMs = 0)
    svc.poll(0)
    check reqs[^1].needBaseline
    cbs[^1](VcsDiffResponse(filePath: "a.rs", documentVersion: reqs[^1].documentVersion,
                            kind: vdrHunks, baselineRefreshed: true,
                            hunks: @[VcsDiffHunk(kind: vlcAdded, startLine: 3, endLine: 3,
                                                 newStart: 3, newCount: 1)]))
    check svc.hasBaseline
    check svc.changeKindAt(3) == vlcAdded
    svc.applyLiveEditRange(5, 5, 5, nowMs = 100)
    svc.poll(200)
    check not reqs[^1].needBaseline

suite "F11: multi-change edits":
  test "every change moves the marks, applied bottom-up":
    let vm = createGutterServicesVM()
    vm.openDocument("a.rs", "file:///a.rs", linesOf(30), nowMs = 0)
    vm.setBreakpoint(10)
    vm.setBreakpoint(20)
    vm.setBreakpoint(25)
    # One transaction, two changes in the ORIGINAL coordinates (Monaco): two
    # lines inserted after line 5, one line deleted at line 15.
    vm.applyEdits([GutterEditRange(startLine1: 5, oldEndLine1: 5, newEndLine1: 7),
                   GutterEditRange(startLine1: 15, oldEndLine1: 16, newEndLine1: 15)],
                  nowMs = 10)
    var lines = toSeq(vm.breakpoints.keys)
    lines.sort()
    check lines == @[12, 21, 26]
    check vm.lineCount == 31

  test "editRangeBetween finds the one changed range":
    let r = editRangeBetween("a\nb\nc\nd\n", "a\nb\nX\nY\nc\nd\n")
    check r.startLine1 == 3
    check r.oldEndLine1 == 3
    check r.newEndLine1 == 5
    let same = editRangeBetween("a\nb\n", "a\nb\n")
    check same.oldEndLine1 == same.newEndLine1

suite "closing while an answer is in flight":
  test "a disposed scheduler never ticks again, whatever answers later":
    let timers = SimTimers()
    var cb: VcsDiffCallback = nil
    let vm = createGutterServicesVM(
      vcsProvider = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) = cb = onDone)
    let sched = timers.schedulerOn(vm)
    vm.openDocument("a.rs", "file:///a.rs", Head, nowMs = 0)
    sched.arm()
    timers.advanceTo(10)
    check not cb.isNil
    vm.applyEdit(Head & "x\n", 9, 9, 10, nowMs = 10)
    sched.arm()
    check timers.due.len == 1
    sched.dispose()
    check timers.due.len == 0
    let ticksBefore = sched.ticks
    sched.arm()
    cb(VcsDiffResponse(filePath: "a.rs", documentVersion: 1, kind: vdrBaselineText,
                       baselineText: Head))
    timers.advanceTo(10_000)
    check sched.ticks == ticksBefore
    check timers.due.len == 0

suite "build diagnostics reach the gutter":
  test "setBuildDiagnostics merges with LSP diagnostics":
    let vm = createGutterServicesVM()
    vm.openDocument("a.rs", "file:///a.rs", Head, nowMs = 0)
    vm.setBuildDiagnostics([EditorDiagnostic(line: 3, fromColumn: 0, toColumn: 4,
                                             severity: blsError, message: "build")])
    discard vm.lsp.applyPublishedDiagnostics("file:///a.rs", 0, [
      LspDiagnosticItem(line1: 2, severity: ldsWarning, message: "lsp")])
    let snap = vm.viewportSnapshot(1, 9)
    check snap.lineAt(3).diagnostic == gdkError
    check snap.lineAt(2).diagnostic == gdkWarning
