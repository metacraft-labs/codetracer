## editor_gutter_bridge_chromium_test.nim — the Desktop/Web live gutter
## (`ui/editor_gutter_bridge`, CTFEAT-M5) in a real page in headless
## Chromium, on the shared editor (`ui/shared_editor`), with keys from the
## browser's own input pipeline (`chromium-run.mjs`'s `ctPress`).
##
## WHY A BROWSER. The claims are about what only a browser has: the diff runs
## in a real Web Worker made from a Blob URL (node has no `Worker`, so the
## node suites see the in-thread fallback); the gutter's one timer is the
## page's `setTimeout`, fed by the editor's real content and cursor events in
## the order a keystroke produces them; the marks are read back from the
## editor's DOM.
##
## WHAT STANDS IN. A browser page has no git: the HEAD text is handed over by
## a baseline reader (`gutterBaselineReader`, the bridge's one seam — the Web
## build sets its own), answering asynchronously as `git show` does.
## Everything else is the shipped code.
##
## THE CASE. Open a file whose HEAD differs from the buffer on lines 1 and
## 2; the first HEAD read and the worker's diff mark both. Type `y=3` at the
## start of line 1 through Chromium's keyboard, which makes line 1 HEAD's
## again. While typing, the live edit marks line 1 "modified" (the optimistic
## mark); only a real re-diff after typing stops can clear it — which the
## first bridge never ran (the review's finding 1: the cursor event after each
## key cancelled it). The worker answers, and the DOM shows line 1 clean and
## line 2 still modified. (Only printable keys reach the editor here: with no
## key router installed, navigation keys are the router's, as in
## `shared_editor_chromium_test.nim`.)
##
## COUNTED ASSERTIONS (Verification-Harness-Traps §4c).

import std/[asyncjs, jsffi, strutils]

import ../ui/[shared_editor, shared_editor_facade, editor_surface]
import ../ui/editor_gutter_bridge
from ../types import Config

proc ctPress(selector, key: cstring): Future[void] {.importjs:
  "window.ctPress(#, #)".}
proc ctFinish(code: int) {.importjs: "window.ctFinish(#)".}
proc sleepMs(ms: int): Future[void] {.importjs:
  "new Promise((r) => setTimeout(r, #))".}
proc setHtml(html: cstring) {.importjs: "document.body.innerHTML = #".}
proc qs(sel: cstring): JsObject {.importjs: "document.querySelector(#)".}
proc jsNew(): JsObject {.importjs: "({})@".}
proc jsSetTimeout(cb: proc() {.closure.}; ms: int): int {.importjs: "setTimeout(#, #)".}
proc hasWorker(): bool {.importjs: "(typeof Worker !== 'undefined')@".}
proc vcsClassOfLine(n: int): cstring {.importjs: """
  ((n) => {
    const bars = document.querySelectorAll('.ct-gutter-vcs-bar');
    for (const b of bars) {
      const row = b.closest('[data-line]');
      if (row && Number(row.getAttribute('data-line')) === n) return b.className;
    }
    return '';
  })(#)""".}
proc markedLines(): cstring {.importjs: """
  (() => {
    const out = [];
    for (const b of document.querySelectorAll('.ct-gutter-vcs-bar')) {
      const row = b.closest('[data-line]');
      const kind = (b.className.match(/ct-gutter-vcs-(added|modified|deleted)/) || [])[1];
      if (row && kind) out.push(row.getAttribute('data-line') + ':' + kind);
    }
    return out.join(' ');
  })()""".}

var checks = 0
var failed = false

template ck(cond: untyped; detail: string = "") =
  inc checks
  if not (cond):
    failed = true
    echo "    Check failed: " & astToStr(cond) &
      (if detail.len > 0: "  -- " & detail else: "")

const
  Head = "y=3def main():\n    x = 1\n    return x\n\nprint(main())\n"
  Buffer = "def main():\n    x = 2\n    return x\n\nprint(main())\n"
    ## Lines 1 and 2 modified against HEAD; typing `y=3` at the start of
    ## line 1 makes it HEAD's again.
  ExpectedChecks = 13
    ## Written from a run.

proc waitFor(cond: proc(): bool; ms: int): Future[bool] {.async.} =
  var waited = 0
  while waited < ms:
    if cond(): return true
    await sleepMs(25)
    waited += 25
  return cond()

proc main() {.async.} =
  setHtml("""<div id="host" style="width: 800px; height: 400px; position: relative"></div>""")
  installMonacoGlobals()
  var headReads = 0
  gutterBaselineReader = proc(filePath: string; onDone: GutterBaselineDone) =
    inc headReads
    discard jsSetTimeout(proc() = onDone(true, true, cstring(Head), cstring""), 40)
  let ed = newSharedEditor(qs("#host"), Buffer, "/src/main.py", "python",
                           false, 14, "monospace", true, jsNew())
  ed.render()
  let facade = facadeOf(ed)
  let bridge = attachEditorGutterBridge(7, "/src/main.py",
                                        proc(): Config = nil, facade)
  ck not bridge.isNil
  ck hasWorker()

  # The first HEAD read, the worker's diff, the DOM.
  let first = await waitFor(proc(): bool =
    vcsClassOfLine(1).len > 0 and vcsClassOfLine(2).len > 0, 3000)
  ck first, "marks after open: " & $markedLines()
  ck "ct-gutter-vcs-modified" in $vcsClassOfLine(1)
  ck "ct-gutter-vcs-modified" in $vcsClassOfLine(2)
  ck diffRunsOffThread(), "the diff ran in a Web Worker"
  ck headReads == 1

  # Type `y=3` at the start of line 1 — a content change and a cursor event
  # per key, as a keystroke produces them.
  for key in ["y", "=", "3"]:
    await ctPress(cstring"#host textarea", cstring(key))
  ck ed.text.startsWith("y=3def main():"), "text: " & ed.text.escape
  let versionAfterTyping = bridge.vm.vcs.documentVersion
  ck versionAfterTyping >= 4
  # Typing has stopped: the debounce must fall due and the re-diff land.
  let converged = await waitFor(proc(): bool =
    bridge.vm.vcs.syncedVersion == bridge.vm.vcs.documentVersion and
    $vcsClassOfLine(1) == "", 4000)
  ck converged, "synced " & $bridge.vm.vcs.syncedVersion & "/" &
                $bridge.vm.vcs.documentVersion & " marks: " & $markedLines()
  ck "ct-gutter-vcs-modified" in $vcsClassOfLine(2)
  # The cached HEAD served the re-diff: no second read within its max age.
  ck headReads == 1
  ck bridge.scheduler.ticks >= 2

  echo (if failed: "  [FAILED] " else: "  [OK] "),
       "live gutter in Chromium: worker diff, typing re-diff, DOM marks (",
       $markedLines(), ")"
  detachEditorGutterBridge(7)
  ed.dispose()
  echo "CHECKS: " & $checks
  if checks != ExpectedChecks:
    echo "  [FAILED] ran " & $checks & " checks, expected " & $ExpectedChecks
    failed = true
  ctFinish(if failed: 1 else: 0)

discard main()
