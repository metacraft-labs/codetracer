## index_startup_handshake_test.nim
##
## THE STARTUP'S HANDSHAKE, ANSWERED BEFORE THE STARTUP ASKED.
##
## `startup.init` starts the replay first and only then waits for its window's
## renderer to answer `CODETRACER::started` (`startup.started`). A page that
## reloads in between has a handshake of its own (`window.watchForReload`),
## whose pings it can answer before the startup has sent any — and a renderer
## answers once per page (`renderer.onStarted`). That early answer is the
## startup's (`window_routing.answerStarted`), so `started()` must resolve on
## it at once, and must not ping a page that will never answer again: without
## that the startup waited forever and the window stayed empty (codetracer-pm
## `issues/2026-12-30-a-window-reloaded-while-its-session-starts-stays-empty.md`).
##
## Real: `startup.onStarted`, `startup.started` and the routing decision under
## them. The one stand-in is the window the index process sends to: it records
## what it is sent and never answers, as a page that has already answered does
## not.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node.

import std/[asyncjs, jsffi]

import lib/src_relative_require
import ../index/electron_vars
import ../index/startup

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}

proc resolvesWithin(f: Future[void]; ms: int): Future[bool] {.importjs: """
  Promise.race([#.then(function () { return true; }),
                new Promise(function (r) { setTimeout(function () { r(false); }, #); })])""".}

type Sent = ref object
  channels: seq[string]

proc silentWindow(sent: Sent): JsObject =
  ## A window whose page has already answered: it records every message and
  ## answers none.
  let webContents = newJsObject()
  webContents["send"] = proc(channel: cstring; payload: JsObject) =
    sent.channels.add $channel
  result = newJsObject()
  result["webContents"] = webContents

const ExpectedChecks = 2

proc main() {.async.} =
  let sent = Sent()
  mainWindow = silentWindow(sent)
  try:
    # The reloaded page answers its own handshake's ping ...
    await onStarted(nil, nil)
    # ... and only then does the startup, done starting the replay, ask.
    let resolved = await resolvesWithin(started(), 2_000)
    ck resolved, "started() resolves on the answer the page gave before it was asked"
    ck "CODETRACER::started" notin sent.channels,
      "no CODETRACER::started is sent for an answer already given (sent " &
        $sent.channels & ")"
  except:
    inc failedChecks
    echo "  [FAILED] the suite raised: ", getCurrentExceptionMsg()
  echo "CHECKS: ", checks
  if checks != ExpectedChecks:
    inc failedChecks
    echo "  [FAILED] the suite ran ", checks, " of ", ExpectedChecks, " cases"
  echo checks, " check(s): ", checks - failedChecks, " OK, ", failedChecks, " FAILED"
  exitProcess(if failedChecks == 0: 0 else: 1)

discard main()
