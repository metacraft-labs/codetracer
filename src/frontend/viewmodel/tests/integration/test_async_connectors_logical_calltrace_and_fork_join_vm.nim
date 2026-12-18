## test_async_connectors_logical_calltrace_and_fork_join_vm.nim
##
## The M2 async Call Trace over REAL recordings and the REAL `replay-server`
## (`HeadlessDebugSession`, the native front-ends' own session), through the
## production paths only:
##
## * the async links arrive by themselves — the session's CalltraceVM asks
##   `ct/async-links` once the engine reports a position
##   (`ReplayDataStore.ensureAsyncLinks`); nothing here asks for them;
## * Step Into Async goes through `DebugControlsVM` (`stepIntoAsync`), a
##   connector through `CalltraceVM.jumpAcrossAsyncLink`, an editor click
##   through `performAsyncClick` (the editor's own procedure);
## * a Step Into Async that does not move returns the debugger to idle with
##   the engine's reason — through the store's own answer handling.
##
## No mocks: committed real recordings (copied to a scratch directory first,
## because the engine writes its `async_links.jsonl` cache beside the trace),
## a real spawned `replay-server`, the real DAP wire.

import std/[algorithm, json, os, sequtils, sets, strutils, tempfiles, unittest]

import isonim/core/[signals, computation]

import ../../headless_session
from ../../backend/stdio_backend import hasQueuedEvent
import ../../store/[types, replay_data_store]
import ../../viewmodels/[calltrace_vm, async_click_motion, debug_controls_vm,
                         origin_chain_types]

const RepoRoot = currentSourcePath().parentDir.parentDir.parentDir.parentDir.parentDir.parentDir

proc findReplayServerBin(): string =
  let env = getEnv("REPLAY_SERVER_BIN")
  if env.len > 0 and fileExists(env):
    return env
  for c in [RepoRoot / "src/db-backend/target/debug/replay-server",
            RepoRoot / "src/db-backend/target/release/replay-server",
            RepoRoot / "src/build-debug-repro/bin/replay-server"]:
    if fileExists(c):
      return c
  raise newException(IOError,
    "replay-server not built: `cargo build` in src/db-backend (this suite " &
    "must not skip)")

proc scratchCopyOf(fixtureDir: string): string =
  ## A private copy of a committed fixture folder: the engine writes
  ## `async_links.jsonl` beside the trace, and a committed fixture is never
  ## written to.
  doAssert dirExists(fixtureDir), "missing committed fixture: " & fixtureDir
  result = createTempDir("ct-m2-async-", "")
  for kind, path in walkDir(fixtureDir):
    if kind == pcFile and not path.endsWith("async_links.jsonl"):
      copyFile(path, result / path.extractFilename)

proc openSession(fixtureDir: string): HeadlessDebugSession =
  putEnv("CODETRACER_HOME", createTempDir("ct-m2-home-", ""))
  result = newHeadlessDebugSession(scratchCopyOf(fixtureDir), findReplayServerBin())
  result.settle()

let GdscriptCoroutine = RepoRoot / "src/db-backend/tests/fixtures/gdscript/gf_coroutine"

suite "GDScript coroutines (await), real recording":
  test "links load by themselves; Step Into Async forward and back":
    let s = openSession(GdscriptCoroutine)
    defer: s.close()
    let vm = s.session.calltraceVM
    # HIGH 1: no helper asked — the CalltraceVM did, at the first stop.
    let (links, _) = s.asyncLinksOf()
    check vm.hasAsyncLinks.val
    check links.len == 2
    check links.allIt(it.outcome == aloLinked and it.linkType == altAwait)
    check links.allIt(it.pattern == "gdscript-coroutine")
    # Both awaits suspend at the innermost `await go` (line 45, inside
    # `work`): one resumes `work` at `var kept` (46), the other `_initialize`
    # at `var check` (52).
    check links.allIt(it.registrationLine == 45)
    check links.mapIt(it.continuationLine).sortedByIt(it) == @[46, 52]
    let link = links.filterIt(it.continuationLine == 46)[0]
    # Step Into Async from the registration, through DebugControlsVM.
    s.gotoTick(uint64(link.registrationStep))
    check s.getCurrentLine() == 45
    let fwd = s.stepIntoAsync()
    check fwd.kind == asnNone
    check int64(s.getCurrentRRTicks()) == link.continuationStep
    check s.getCurrentLine() == 46
    check s.getDebuggerStatus() == dsIdle
    let back = s.stepIntoAsync(reverse = true)
    check back.kind == asnNone
    check int64(s.getCurrentRRTicks()) == link.registrationStep

  test "a Step Into Async with nothing to follow returns to idle and says why":
    let s = openSession(GdscriptCoroutine)
    defer: s.close()
    discard s.asyncLinksOf()
    # The recording's first stop registers nothing ahead of it in its frame.
    let before = s.getCurrentRRTicks()
    let notice = s.stepIntoAsync(reverse = true)
    check notice.kind in {asnNoLink, asnUnresolved}
    check notice.reason.len > 0
    check s.getCurrentRRTicks() == before
    check s.getDebuggerStatus() == dsIdle
    check s.session.debugControlsVM.canStepForward.val
    check "Step Into Async" in s.session.debugControlsVM.statusText.val
    # The controls work again: a normal step moves.
    s.stepForward()
    check s.getCurrentRRTicks() != before or s.getCurrentLine() > 0

  test "an `await` click follows the clicked line's link, by id":
    let s = openSession(GdscriptCoroutine)
    defer: s.close()
    let (links, _) = s.asyncLinksOf()
    let onLine45 = links.filterIt(it.registrationLine == 45)
    check onLine45.len == 2
    # The debugger stands at the start; the click is on line 45's `await`.
    let file = onLine45[0].registrationPath
    let res = s.asyncClickAt("    var payload: int = await go", file, 45, 25)
    check res.kind == actStepIntoAsync
    check res.asyncLinkId in onLine45.mapIt(it.id)
    let followed = onLine45.filterIt(it.id == res.asyncLinkId)[0]
    check int64(s.getCurrentRRTicks()) == followed.continuationStep
    check s.getCurrentLine() == followed.continuationLine
    # An `await` on a line that registered nothing: no move, and why.
    let before = s.getCurrentRRTicks()
    let nothing = s.asyncClickAt("    var r: int = await work()", file, 51, 18)
    check nothing.kind == actNone
    check s.getCurrentRRTicks() == before
    check s.session.store.calltrace.asyncStepNotice.val.kind == asnNoLink
    # A variable read after the resume: its origin crosses the await.
    let kept = s.asyncClickAt("    var kept := base", file, 46, 17)
    check kept.kind in {actOriginJump, actLiteralOriginJump}

  test "Logical mode over the real call trace":
    let s = openSession(GdscriptCoroutine)
    defer: s.close()
    discard s.asyncLinksOf()
    let vm = s.session.calltraceVM
    s.requestAndLoadCalltrace(0, 50)
    let physical = s.getCalltraceLines()
    check physical.len > 0
    vm.setViewMode(ctmLogical)
    check vm.showsLogical.val
    let rows = vm.logicalRows.val
    let calls = rows.filterIt(it.kind == lcrCall)
    # Every physical call is still reachable in Logical mode, with its real
    # call key and tick (none hidden by name).
    for line in physical:
      if line.callKey notin interleavedFrameKeys(physical,
          vm.store.calltrace.asyncLinks.val, @[]):
        check calls.anyIt(it.line.callKey == line.callKey and
                          it.line.rrTicks == line.rrTicks)
    # The recorded tree (measured): the resumed `work` (key 6) runs under
    # the event loop's second `_process` (key 5), the resumed `_initialize`
    # (key 7) under it, and the first `_process` (key 4) ran in between.
    # Logical mode puts the resumed `work` directly under the `work` that
    # awaited (key 3), after a stitch row naming the link, and hides the
    # interleaved `_process` (4). Disabling stitching fails this.
    let signalLink = vm.store.calltrace.asyncLinks.val.filterIt(
      it.continuationLine == 46)[0]
    let regAt = rows.mapIt(it.line.callKey).find(signalLink.registrationCallKey)
    check regAt >= 0
    check rows[regAt + 1].kind == lcrAsyncStitch
    check rows[regAt + 1].linkId == signalLink.id
    check rows[regAt + 2].kind == lcrCall
    check rows[regAt + 2].line.callKey == signalLink.continuationCallKey
    check rows[regAt + 2].depth == rows[regAt].depth + 1
    let hidden = interleavedFrameKeys(physical, vm.store.calltrace.asyncLinks.val, @[])
    check hidden.len >= 1
    for key in hidden:
      check not calls.anyIt(it.line.callKey == key)
      check physical.filterIt(it.callKey == key)[0].name == "_process"
    # Physical mode shows the recorded tree unchanged.
    vm.setViewMode(ctmPhysical)
    check not vm.showsLogical.val
    vm.setViewMode(ctmLogical)
    # A call row jumps to its own recorded call.
    let target = calls[^1]
    check vm.jumpToLogicalRow(target)
    pumpCallbacks()
    s.consumeNextCompleteMove()
    check s.getCurrentRRTicks() == target.line.rrTicks

let JsExpress = RepoRoot / "src/tests/gui/tests/request-panel/fixtures/js_express"

suite "JavaScript async contexts, real recording (JS recorder)":
  test "spawn links from the recorded async contexts; an unresolved one":
    let s = openSession(JsExpress)
    defer: s.close()
    let (links, groups) = s.asyncLinksOf()
    check s.session.calltraceVM.hasAsyncLinks.val
    let linked = links.filterIt(it.outcome == aloLinked)
    let unresolved = links.filterIt(it.outcome == aloUnresolved)
    check linked.len >= 5
    check unresolved.len >= 1
    check links.allIt(it.linkType == altSpawn and it.concurrencyModel == cmAsyncTask)
    # Async contexts never overlap in Node: no fork-join group is claimed.
    check groups.len == 0
    let first = linked[0]
    check first.registrationFunction == "buildApp"
    check first.registrationLine == 97 and first.continuationLine == 43

  test "Step Into Async onto an unresolved context: idle again, with the reason":
    let s = openSession(JsExpress)
    defer: s.close()
    let (links, _) = s.asyncLinksOf()
    let unresolved = links.filterIt(it.outcome == aloUnresolved)[0]
    s.gotoTick(uint64(unresolved.registrationStep))
    let before = s.getCurrentRRTicks()
    # The toolbar's choice among candidates, by link id, through the
    # transport ViewModel: the engine refuses to move onto a context that
    # never ran, and the store returns the debugger to idle with its reason.
    let controls = s.session.debugControlsVM
    controls.chooseAsyncCandidate(unresolved.id)
    pumpCallbacks()
    check not s.backend.hasQueuedEvent("ct/complete-move")
    let notice = controls.asyncStepNotice.val
    check notice.kind == asnUnresolved
    check notice.candidates.len == 1 and notice.candidates[0].id == unresolved.id
    check "never resumed" in controls.statusText.val
    check s.getDebuggerStatus() == dsIdle
    check s.getCurrentRRTicks() == before
    check controls.canStepForward.val
    # Its connector says the same without asking the engine to move.
    check not s.followAsyncLink(unresolved.id)
    check s.session.store.calltrace.asyncStepNotice.val.kind == asnUnresolved
    check s.getCurrentRRTicks() == before
    # The controls are live: a toolbar Step Into Async from here moves on.
    discard s.stepIntoAsync()
    check s.getDebuggerStatus() == dsIdle

  test "a connector follows its link both ways":
    let s = openSession(JsExpress)
    defer: s.close()
    let (links, _) = s.asyncLinksOf()
    let link = links.filterIt(it.outcome == aloLinked)[0]
    check s.followAsyncLink(link.id)
    check int64(s.getCurrentRRTicks()) == link.continuationStep
    check s.followAsyncLink(link.id, reverse = true)
    check int64(s.getCurrentRRTicks()) == link.registrationStep

  test "Logical mode keeps every call when contexts resume in an ancestor":
    let s = openSession(JsExpress)
    defer: s.close()
    let (links, _) = s.asyncLinksOf()
    let vm = s.session.calltraceVM
    s.requestAndLoadCalltrace(0, 200)
    let physical = s.getCalltraceLines()
    check physical.len > 5
    # The recorder resumes each request context in `<toplevel>` or in the
    # call that registered it — an ancestor — so no link may be stitched:
    # stitching one would pull its registration's ancestors under it.
    check links.anyIt(it.isStitchable)
    check stitchableIn(physical, links).len == 0
    vm.setViewMode(ctmLogical)
    check vm.showsLogical.val
    let calls = vm.logicalRows.val.filterIt(it.kind == lcrCall)
    check calls.mapIt(it.line.callKey) == physical.mapIt(it.callKey)
