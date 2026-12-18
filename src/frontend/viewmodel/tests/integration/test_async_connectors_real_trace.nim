## test_async_connectors_real_trace.nim
##
## End-to-end headless integration test driving the REAL `replay-server` binary
## through `HeadlessDebugSession` over the committed real GDScript coroutine
## recording (`src/db-backend/tests/fixtures/gdscript/gf_coroutine/gdscript_trace.ct`).
##
## No mocks: real CTFS container, real `replay-server`, real DAP wire protocol
## (`ct/async-links`, `ct/step-into-async`, `ct/originChain`), real `CalltraceVM`.

import std/[json, os, sequtils, unittest]

import isonim/core/[signals, computation]

import ../../headless_session
import ../../store/types
import ../../viewmodels/[calltrace_vm, async_click_motion]

proc findReplayServerBin(): string =
  let root = currentSourcePath().parentDir().parentDir().parentDir().parentDir().parentDir().parentDir()
  let candidates = [
    root / "src/db-backend/target/debug/replay-server",
    root / "src/db-backend/target/release/replay-server",
  ]
  for c in candidates:
    if fileExists(c):
      return c
  raise newException(IOError, "replay-server binary not found in src/db-backend/target/{debug,release}")

proc gdscriptFixtureTracePath(): string =
  let root = currentSourcePath().parentDir().parentDir().parentDir().parentDir().parentDir().parentDir()
  let p = root / "src/db-backend/tests/fixtures/gdscript/gf_coroutine"
  doAssert fileExists(p / "gdscript_trace.ct"), "missing fixture: " & p / "gdscript_trace.ct"
  p

suite "Real-Trace Async Connectors, Step Into Async & Logical Call Trace":
  test "discovers real GDScript await links, steps forward/reverse into async, and switches to Logical mode":
    let replayBin = findReplayServerBin()
    let tracePath = gdscriptFixtureTracePath()
    let cacheFile = tracePath / "async_links.jsonl"
    let hadCache = fileExists(cacheFile)
    defer:
      if not hadCache and fileExists(cacheFile):
        removeFile(cacheFile)
    let session = newHeadlessDebugSession(tracePath, replayBin)
    defer: session.close()

    # 1. Query real `ct/async-links` from replay-server.
    let (links, groups) = session.loadAsyncLinks()
    check links.len >= 2
    check links.allIt(it.outcome == aloLinked)
    check links.allIt(it.pattern == "gdscript-coroutine")
    check groups.len == 0  # Negative control: sequential awaits form 0 fork-join groups.

    # CalltraceVM reacts to the real async links and enables Logical mode.
    let ctVM = session.session.calltraceVM
    check ctVM.hasAsyncLinks.val
    check ctVM.viewMode.val == ctmPhysical

    # Load calltrace section so Logical reconstruction has real CallLines.
    session.requestAndLoadCalltrace(0, 50)
    check session.getCalltraceLines().len > 0

    ctVM.setViewMode(ctmLogical)
    check ctVM.viewMode.val == ctmLogical
    let logicalRows = ctVM.logicalRows.val
    check logicalRows.len > 0

    # 2. Jump to the first real await registration step (`await go` inside `work()`).
    let awaitLink = links[0]
    check awaitLink.registrationStep >= 0
    check awaitLink.continuationStep > awaitLink.registrationStep

    let jumpResp = session.sendRawDapRequest("ct/timeline-seek",
      %*{"rrTicks": awaitLink.registrationStep})
    check jumpResp.getOrDefault("success").getBool(false)
    session.consumeNextCompleteMove()
    let atRegLine = session.getCurrentLine()
    let atRegTick = session.getCurrentRRTicks()
    check int64(atRegTick) == awaitLink.registrationStep

    # 3. Execute `Step Into Async` forward -> crosses directly to the resumed line!
    let fwdBody = session.stepIntoAsync(reverse = false)
    check fwdBody.getOrDefault("moved").getBool(false)
    check fwdBody.getOrDefault("outcome").getStr("") == "linked"
    let resumedTick = session.getCurrentRRTicks()
    let resumedLine = session.getCurrentLine()
    check int64(resumedTick) == awaitLink.continuationStep
    check resumedLine != atRegLine or resumedTick > atRegTick

    # 4. Execute `Reverse Step Into Async` -> crosses directly back to the registration line!
    let revBody = session.stepIntoAsync(reverse = true)
    check revBody.getOrDefault("moved").getBool(false)
    check int64(session.getCurrentRRTicks()) == awaitLink.registrationStep

    # 5. Async-aware click on `await` keyword at registration line steps into continuation!
    let clickAwait = session.asyncClickAt("    var payload: int = await go",
                                          session.getCurrentFile(),
                                          session.getCurrentLine(),
                                          25)
    check clickAwait.kind == actStepIntoAsync
    check clickAwait.crossedAsyncEdge
    check int64(session.getCurrentRRTicks()) == awaitLink.continuationStep
