## shared_editor_open_perf_chromium_test.nim — the desktop's 1 s open
## budget, timed, in a real page in headless Chromium.
##
## Opening a file gets 1 s, from the request to open it until it is shown
## and takes a key. A page has no CPU clock, so this check is wall-clock,
## and a loaded host inflates wall-clock time. It therefore lives apart from
## the gating suite (`shared_editor_chromium_test.nim`, which counts the
## open's work instead) and runs in the perf lane
## `ci/test/shared-editor-open-perf.sh`, which waits for a quiet CPU.
##
## The page measures only while the host's 1-minute load average is at or
## below its core count (`ctHostLoad`, from `chromium-run.mjs`), read before
## and after each open. When the load is above that, the page measures
## nothing and finishes with exit code 3 (NOT MEASURED). The lane then waits
## and runs it again, up to its deadline.
##
## Exit: 0 every open within 1 s, 1 an open over 1 s, 3 NOT MEASURED.

import std/[asyncjs, jsffi, strutils]

import ../ui/[shared_editor, shared_editor_facade]
from ../viewmodel/keymap/editing_keymap import bkCua

proc ctFinish(code: int) {.importjs: "window.ctFinish(#)".}
proc ctHostLoad(): Future[float] {.importjs: "window.ctHostLoad()".}
  ## The host's 1-minute load average per core (the runner's `os.loadavg`).
proc perfNow(): float {.importjs: "performance.now()@".}
proc setHtml(html: cstring) {.importjs: "document.body.innerHTML = #".}
proc qs(sel: cstring): JsObject {.importjs: "document.querySelector(#)".}
proc jsNew(): JsObject {.importjs: "({})@".}
proc settle(): Future[void] {.importjs:
  "new Promise((r) => requestAnimationFrame(() => setTimeout(r, 0)))".}

const
  Opens = 3
  OpenBudgetMs = 1000.0
  QuietLoad = 1.0
    ## Runnable tasks per core at or below which a wall-clock reading is
    ## taken.

proc openOnce(text: string): float =
  setHtml("""<div id="host" style="width: 800px; height: 400px; position: relative"></div>""")
  let live = sharedEditors
  for ed in live: ed.dispose()
  installMonacoGlobals()
  let t0 = perfNow()
  let ed = newSharedEditor(qs("#host"), text, "/src/main.py", "python",
                           false, 14, "monospace", true, jsNew(), bkCua)
  ed.render()
  perfNow() - t0

proc main() {.async.} =
  echo ""
  echo "[Suite] the shared editor opens 100,000 lines within 1 s"
  var src: seq[string]
  for i in 0 ..< 100_000: src.add "  let total" & $i & " = compute(x, " & $(i mod 97) & ") # sum"
  let text = src.join("\n") & "\n"
  var checks = 0
  var failed = false
  for i in 0 ..< Opens:
    let before = await ctHostLoad()
    if before > QuietLoad:
      echo "  NOT MEASURED: load " & $before & " per core before open " & $(i + 1)
      ctFinish(3)
      return
    let ms = openOnce(text)
    let after = await ctHostLoad()
    if after > QuietLoad:
      echo "  NOT MEASURED: load " & $after & " per core after open " & $(i + 1) &
        " (" & $ms & " ms, discarded)"
      ctFinish(3)
      return
    inc checks
    echo "    open " & $(i + 1) & ": " & $ms & " ms at load " & $before & " -> " &
      $after & " per core"
    if ms > OpenBudgetMs:
      failed = true
      echo "    Check failed: open " & $(i + 1) & " took " & $ms & " ms (budget 1 s)"
    await settle()
  echo "CHECKS: " & $checks
  if failed or checks != Opens:
    echo "  [FAILED] 100,000 lines open within 1 s"
    ctFinish(1)
  else:
    echo "  [OK] 100,000 lines open within 1 s"
    ctFinish(0)

discard main()
