## m2_async_calltrace_chromium_test.nim — the M2 async Call Trace in the
## DESKTOP/WEB front-end's own view, in a real page in headless Chromium,
## against the REAL `replay-server`:
##
## * the session is the desktop's (`createSessionVM` +
##   `initializePanelViewModels`), the pane is the desktop's view
##   (`isonim_calltrace_view.renderCalltracePanel`, mounted by `WebRenderer`
##   into the page), and presses go through the desktop's own DOM routing
##   (`dom_pane_presses.installPanePointerRouting`: a real pointer event, the
##   base keymap's pointer rows, `pane_presses`) — `ctClick` is Chromium's own
##   input pipeline;
## * the engine is a spawned `replay-server dap-server --stdio`
##   (`chromium-run.mjs`'s `ctDapStart` / `ctDapSend`) over the committed GDScript
##   coroutine recording (copied to a scratch folder by the lane: the engine
##   writes its link cache beside the trace, `CT_M2_TRACE`).
##
## What it proves: the links load by themselves (nothing here asks); the
## connector jumps; the Physical / Logical toggle switches the pane to the
## stitched rows and a Logical row's press goes to that row's call; Step Into
## Async through the transport ViewModel; one that cannot move shows its
## reason in the pane header and leaves the controls usable.
##
## The one stand-in: a move's `ct/complete-move` is applied with
## `ReplayDataStore.applyCompleteMove` (the decoder every host shares) rather
## than through Electron's IPC, which a page has no part of.

import std/[asyncjs, json, jsffi, strutils]

import isonim/core/[owner, signals, computation, async_compat]
import isonim/web/dom_api
import isonim/web/web_renderer

import ../viewmodel/backend/backend_service
import ../viewmodel/store/types
import ../viewmodel/store/replay_data_store
import ../viewmodel/session_vm
import ../viewmodel/viewmodels/[calltrace_vm, debug_controls_vm]
import ../viewmodel/views/isonim_calltrace_view
import ../viewmodel/input/dom_pane_presses

proc ctFinish(code: int) {.importjs: "window.ctFinish(#)".}
proc ctClick(selector: cstring; button: cstring = "left"): Future[void] {.importjs:
  "window.ctClick(#, #)".}
proc ctDapStart(bin, envJson: cstring): Future[bool] {.importjs: "window.ctDapStart(#, #)".}
proc ctDapSend(command, argsJson: cstring): Future[cstring] {.importjs:
  "window.ctDapSend(#, #)".}
proc ctEnv(name: cstring): cstring {.importjs: "((window.ctEnv || {})[#] || '')".}
proc body(): Element {.importjs: "(document.body)".}
proc newDiv(): Element {.importjs: "(document.createElement('div'))".}
proc setAttr(e: Element; n, v: cstring) {.importjs: "#.setAttribute(#, #)".}
proc qs(sel: cstring): Element {.importjs: "(document.querySelector(#) || null)".}
proc isNullEl(e: Element): bool {.importjs: "(# == null)".}
proc textOf(e: Element): cstring {.importjs: "(#.textContent || '')".}
proc displayOf(e: Element): cstring {.importjs: "getComputedStyle(#).display".}
proc sleepMs(ms: int): Future[void] {.importjs:
  "(new Promise((res) => setTimeout(res, #)))".}

var checks = 0
var caseFailed = false
var failedCases = 0

template ck(cond: untyped; detail: string = "") =
  inc checks
  if not (cond):
    caseFailed = true
    echo "    Check failed: " & astToStr(cond) &
      (if detail.len > 0: "  -- " & detail else: "")

proc beginCase() = caseFailed = false
proc endCase(name: string) =
  if caseFailed:
    inc failedCases
    echo "  [FAILED] " & name
  else:
    echo "  [OK] " & name

proc deliver(events: JsonNode)
proc ctDapEvents(): Future[cstring] {.importjs: "window.ctDapEvents()".}

proc waitFor(cond: proc(): bool; ms = 20000): Future[bool] {.async.} =
  ## Until `cond` holds, taking the engine's events as they come (a move's
  ## events can trail the response that started it).
  var waited = 0
  while waited < ms:
    deliver(parseJson($(await ctDapEvents())))
    drainPlatformCallbacks()
    if cond(): return true
    await sleepMs(50)
    waited += 50
  drainPlatformCallbacks()
  return cond()

# ---------------------------------------------------------------------------
# A BackendService over the real engine (`ctDapSend`)
# ---------------------------------------------------------------------------

var session: SessionViewModel
var handlers: seq[backend_service.EventHandler]

proc deliver(events: JsonNode) =
  ## The engine's events, in order: a move's `ct/complete-move` into the
  ## store (the shared decoder), every event to the subscribers.
  if events.isNil or events.kind != JArray: return
  for ev in events:
    if ev{"event"}.getStr("") == "ct/complete-move" and not session.isNil:
      session.store.applyCompleteMove(ev{"body"})
    for h in handlers:
      h(%*{"kind": ev{"event"}.getStr(""), "data": ev{"body"}})

proc engineBackend(): BackendService =
  let sendProc = proc(command: string; args: JsonNode): BackendFuture[JsonNode] =
    newPromise proc(resolve: proc(resp: JsonNode)) =
      discard ctDapSend(cstring(command), cstring($args)).then(
        proc(raw: cstring) =
          let answer = parseJson($raw)
          deliver(answer{"events"})
          resolve(answer{"response"}))
  let onEventProc = proc(h: backend_service.EventHandler) = handlers.add h
  BackendService(sendProc: sendProc, onEventProc: onEventProc,
                 disconnectProc: proc() = discard)

proc ticks(): uint64 = session.store.debugger.val.rrTicks

proc send(command: string; args: JsonNode): Future[JsonNode] {.async.} =
  let raw = await ctDapSend(cstring(command), cstring($args))
  let answer = parseJson($raw)
  deliver(answer{"events"})
  return answer{"response"}

proc openSession(): Future[bool] {.async.} =
  let bin = $ctEnv("REPLAY_SERVER_BIN")
  let trace = $ctEnv("CT_M2_TRACE")
  let home = $ctEnv("CT_M2_HOME")
  if bin.len == 0 or trace.len == 0:
    echo "  [FAILED] the lane did not name REPLAY_SERVER_BIN / CT_M2_TRACE"
    return false
  discard await ctDapStart(cstring(bin), cstring($(%*{"CODETRACER_HOME": home})))
  session = createSessionVM(engineBackend())
  session.initializePanelViewModels()
  # The desktop's handshake order (`DapApi`): initialize, configurationDone,
  # launch; the first stop arrives as events.
  discard await send("initialize", %*{"clientID": "chromium", "adapterID": "codetracer"})
  discard await send("configurationDone", newJObject())
  discard await send("launch", %*{"traceFolder": trace})
  return await waitFor(proc(): bool = session.store.positionReported.val)

proc main() {.async.} =
  echo "[Suite] M2 async Call Trace in the desktop view, real engine"
  if not await openSession():
    echo "  [FAILED] the engine never reported a first stop"
    ctFinish(1)
    return
  let vm = session.calltraceVM
  # The desktop's pane mount: a pane root the pointer routing scopes by.
  let host = newDiv()
  setAttr(host, "data-scope-kind", "pane")
  setAttr(host, "data-scope-id", "calltrace")
  setAttr(host, "style", "width: 900px; height: 700px; position: relative")
  discard appendChild(Node(body()), Node(host))
  createRoot proc(dispose: proc()) =
    discard appendChild(Node(host), Node(
      renderCalltracePanel[WebRenderer, Element](WebRenderer(), vm)))
  installPanePointerRouting(proc(): SessionViewModel = session)
  vm.setViewport(Viewport(rows: 30, firstRow: 0, cols: 20))

  beginCase()
  # Nothing in this suite asks for the links: the session's CalltraceVM did.
  ck await waitFor(proc(): bool = vm.hasAsyncLinks.val)
  ck session.store.calltrace.asyncLinks.val.len == 2
  ck await waitFor(proc(): bool =
    not isNullEl(qs("[data-link-id=\"0\"][data-link-direction=\"forward\"]")))
  ck $displayOf(qs(".calltrace-mode-toggle")) != "none"
  endCase("the links load by themselves; connectors and the toggle are drawn")

  beginCase()
  await ctClick("[data-link-id=\"0\"][data-link-direction=\"forward\"]")
  ck await waitFor(proc(): bool = ticks() == 13'u64), "tick " & $ticks()
  ck await waitFor(proc(): bool =
    not isNullEl(qs("[data-link-id=\"0\"][data-link-direction=\"backward\"]")))
  await ctClick("[data-link-id=\"0\"][data-link-direction=\"backward\"]")
  ck await waitFor(proc(): bool = ticks() == 5'u64), "tick " & $ticks()
  endCase("a connector press follows its link, and back")

  beginCase()
  let controls = session.debugControlsVM
  ck await waitFor(proc(): bool = controls.canStepForward.val)
  controls.stepIntoAsync()
  ck await waitFor(proc(): bool = ticks() != 5'u64), "tick " & $ticks()
  ck await waitFor(proc(): bool = session.store.debugger.val.status == dsIdle)
  # From the first stop nothing was registered before it: no move, a reason.
  discard await send("ct/goto-ticks", %*{"ticks": 0})
  ck await waitFor(proc(): bool = ticks() == 0'u64)
  controls.reverseStepIntoAsync()
  ck await waitFor(proc(): bool =
    controls.asyncStepNotice.val.kind != asnNone)
  ck session.store.debugger.val.status == dsIdle
  ck controls.canStepForward.val
  ck await waitFor(proc(): bool =
    "Step Into Async:" in $textOf(qs(".calltrace-async-notice")))
  ck ticks() == 0'u64
  endCase("Step Into Async moves; one that cannot says why in the pane")

  beginCase()
  await ctClick(".calltrace-mode-btn[data-mode=\"logical\"]")
  ck await waitFor(proc(): bool = vm.showsLogical.val)
  ck await waitFor(proc(): bool =
    $displayOf(qs(".logical-calltrace-lines")) == "flex")
  ck await waitFor(proc(): bool =
    "await → work" in $textOf(qs(".logical-async-stitch")))
  # The row under the stitch is the resumed `work`: press it.
  let rows = vm.logicalRows.val
  var resumedAt = -1
  for i, r in rows:
    if r.kind == lcrAsyncStitch and i + 1 < rows.len:
      resumedAt = i + 1
      break
  ck resumedAt >= 0
  if resumedAt >= 0:
    let want = rows[resumedAt].line.rrTicks
    await ctClick(cstring(".logical-call-row[data-logical-row=\"" & $resumedAt & "\"]"))
    ck await waitFor(proc(): bool = ticks() == want), "tick " & $ticks() &
      " want " & $want
  endCase("Logical mode: stitched rows, a row's press goes to its call")

  echo "  checks: " & $checks
  ctFinish(if failedCases == 0: 0 else: 1)

discard main()
