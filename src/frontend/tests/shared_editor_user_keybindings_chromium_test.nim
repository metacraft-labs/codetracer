## shared_editor_user_keybindings_chromium_test.nim — the user's
## `keybindings.json` rows for EDITING operations reach the desktop's
## WRITABLE shared editor (`ui/shared_editor`), through the desktop's one key
## listener (`ui/key_router`) and real, trusted key presses in headless
## Chromium.
##
## THE CLAIM. The router (`keymap_router.route`) is the only place the user's
## rows are layered over the base keymap, so a writable editor's keys must be
## resolved by it — not by the document's own copy of the base keymap
## (`EditingDocument.applyKey`), which knows nothing of the user's file. A
## user row binding `Ctrl+Alt+J` to `join-lines` joins the caret's line with
## the next one; a user row binding a chord the base already gives an editing
## operation (`Ctrl+Shift+K`, delete line) runs the user's operation instead;
## a user row removing the base's binding (`-editor.delete-line`) leaves the
## chord with nothing to do. The terminal's edit view has always resolved its
## keys this way; this suite holds the desktop to the same answer.
##
## THE PAGE is what the desktop builds around a writable editor: the editor
## pane (`ui/layout.markPaneScope`), the editor view stamped as the scope
## path's editor element (`ui/editor.markEditorScope`), the shared editor
## inside it, registered as the window's editor through its Monaco-shaped
## facade (`facadeOf`, which is what `data.ui.editors` holds when the shared
## editor is on), in Edit mode. The router is the shipped one
## (`installKeyRouter`), and the rows arrive the way the main process hands
## them over (`applyKeybindingsText`). Nothing is mocked.
##
## Run in the `renderer-chromium` lane (`src/frontend/tests/chromium-run.mjs`,
## which supplies `ctPress`). Counted assertions, as the other browser
## suites (Verification-Harness-Traps §4c).

import std/[asyncjs, jsffi]

import ../ui/[shared_editor, shared_editor_facade, key_router]
import ../types
import ../lib/monaco_lib
from ../viewmodel/keymap/editing_keymap import bkCua

proc ctPress(selector, key: cstring): Future[void] {.importjs:
  "window.ctPress(#, #)".}
proc ctFinish(code: int) {.importjs: "window.ctFinish(#)".}
proc setHtml(html: cstring) {.importjs: "document.body.innerHTML = #".}
proc qs(sel: cstring): JsObject {.importjs: "document.querySelector(#)".}
proc jsNew(): JsObject {.importjs: "({})@".}
proc keyTrace(): cstring {.importjs:
  "((window.__ctKeyTrace || []).join(' | '))@".}
  ## The operations the router ran, in order (`key_router.traceOperation`).
proc clearKeyTrace() {.importjs: "(window.__ctKeyTrace = [])@".}

const
  Path = "/src/main.py"
  Source = "def main():\n    x = 1\n    return x\n"
  Joined = "def main(): x = 1\n    return x\n"
    ## `join-lines` on line 1: its newline and the next line's indent become
    ## one space (`editor/operations.cJoinLines`).
  LineDeleted = "    x = 1\n    return x\n"
    ## The base's `Ctrl+Shift+K` (delete line) on line 1.
  ExpectedChecks = 13
    ## Written from a run. See the end of `main`.

var checks = 0
var caseFailed = false
var failedCases = 0

template ck(cond: untyped; detail: string = "") =
  inc checks
  if not (cond):
    caseFailed = true
    echo "    Check failed: " & astToStr(cond) &
      (if detail.len > 0: "  -- " & detail else: "")

proc beginCase() =
  caseFailed = false
  clearKeyTrace()

proc endCase(name: string) =
  if caseFailed:
    inc failedCases
    echo "  [FAILED] " & name
  else:
    echo "  [OK] " & name

proc fresh(): SharedEditor =
  ## A writable editor over `Source`, caret at the start of line 1, holding
  ## the focus — inside the editor pane and the editor view element, as the
  ## desktop lays it out, and registered as the window's editor.
  setHtml("""<div data-scope-kind="pane" data-scope-id="editor" tabindex="-1">
    <div class="code-editor" data-scope-kind="editor"
         data-scope-id="editor:/src/main.py">
      <div id="host" style="width: 800px; height: 400px; position: relative"></div>
    </div></div>""")
  let live = sharedEditors
  for ed in live: ed.dispose()
  installMonacoGlobals()
  result = newSharedEditor(qs("#host"), Source, Path, "python",
                           readOnly = false, 14, "monospace", true, jsNew(),
                           bkCua)
  result.render()
  data.ui.editors = JsAssoc[cstring, EditorViewComponent]{}
  data.ui.editors[cstring Path] = EditorViewComponent(path: cstring Path,
    monacoEditor: cast[MonacoEditor](facadeOf(result)))
  result.focusEditor()

proc caseNoUserRowControl() {.async.} =
  ## The control: with no user rows, `Ctrl+Alt+J` is bound by nothing (CUA
  ## binds Join Lines only on macOS, as VS Code does), and `Ctrl+Shift+K` is
  ## the base's delete line.
  beginCase()
  applyKeybindingsText("[]")
  let ed = fresh()
  ck ed.hasTextFocus, "the editor's text area holds the focus"
  await ctPress("", "Control+Alt+j")
  ck ed.text == Source, "an unbound chord changed the text to `" & ed.text & "`"
  await ctPress("", "Control+Shift+K")
  ck ed.text == LineDeleted, "the base's Ctrl+Shift+K left `" & ed.text & "`"
  endCase("with no user rows, Ctrl+Alt+J does nothing and Ctrl+Shift+K deletes the line")

proc caseUserRowOnAnUnboundChord() {.async.} =
  ## The reproducer: `{"key":"ctrl+alt+j","command":"join-lines"}`.
  beginCase()
  applyKeybindingsText("""[{"key": "ctrl+alt+j", "command": "join-lines"}]""")
  let ed = fresh()
  await ctPress("", "Control+Alt+j")
  ck ed.text == Joined, "Ctrl+Alt+J left `" & ed.text & "`"
  ck $keyTrace() == "join-lines",
    "the router ran `" & $keyTrace() & "`, not join-lines once"
  ck ed.hasTextFocus, "the editor keeps the focus"
  endCase("a user row binding Ctrl+Alt+J to join-lines joins the lines")

proc caseUserRowOverABaseEditingChord() {.async.} =
  ## A user row beats every base row (KL-11), the editor table's included:
  ## `Ctrl+Shift+K` rebound to `join-lines` joins and deletes nothing.
  beginCase()
  applyKeybindingsText("""[{"key": "ctrl+shift+k", "command": "join-lines"}]""")
  let ed = fresh()
  await ctPress("", "Control+Shift+K")
  ck ed.text == Joined, "Ctrl+Shift+K left `" & ed.text & "`"
  ck $keyTrace() == "join-lines",
    "the router ran `" & $keyTrace() & "`, not join-lines once"
  endCase("a user row rebinding the base's Ctrl+Shift+K runs the user's operation")

proc caseUserRowRemovingABaseEditingChord() {.async.} =
  ## A removal row (`"command": "-editor.delete-line"`, VS Code's form) takes
  ## the base's binding away: the chord no longer deletes the line.
  beginCase()
  applyKeybindingsText(
    """[{"key": "ctrl+shift+k", "command": "-editor.delete-line"}]""")
  let ed = fresh()
  await ctPress("", "Control+Shift+K")
  ck ed.text == Source, "Ctrl+Shift+K left `" & ed.text & "`"
  ck $keyTrace() == "", "the router ran `" & $keyTrace() & "`"
  endCase("a user row removing the base's Ctrl+Shift+K leaves the line alone")

proc caseTypingStillReachesTheDocument() {.async.} =
  ## Characters and the base's editing keys still reach the document once
  ## the user's rows are loaded: the rows add to the base, they do not
  ## replace it.
  beginCase()
  applyKeybindingsText("""[{"key": "ctrl+alt+j", "command": "join-lines"}]""")
  let ed = fresh()
  await ctPress("", "x")
  ck ed.text == "x" & Source, "typing `x` left `" & ed.text & "`"
  await ctPress("", "Backspace")
  ck ed.text == Source, "Backspace left `" & ed.text & "`"
  endCase("typing and the base's editing keys still reach the document")

proc guarded(body: proc(): Future[void]; name: string) {.async.} =
  ## A case that throws is a failed case, not the end of the suite.
  try:
    await body()
  except CatchableError as e:
    inc failedCases
    echo "  [FAILED] " & name & ": " & e.msg

proc main() {.async.} =
  data.ui = Components(editors: JsAssoc[cstring, EditorViewComponent]{},
                       mode: EditMode)
  installKeyRouter()
  await guarded(caseNoUserRowControl, "caseNoUserRowControl")
  await guarded(caseUserRowOnAnUnboundChord, "caseUserRowOnAnUnboundChord")
  await guarded(caseUserRowOverABaseEditingChord,
                "caseUserRowOverABaseEditingChord")
  await guarded(caseUserRowRemovingABaseEditingChord,
                "caseUserRowRemovingABaseEditingChord")
  await guarded(caseTypingStillReachesTheDocument,
                "caseTypingStillReachesTheDocument")
  beginCase()
  inc checks
  echo "CHECKS: " & $checks
  if checks != ExpectedChecks:
    caseFailed = true
    echo "    assertion count is " & $checks & ", expected " & $ExpectedChecks
  endCase("every assertion above ran")
  ctFinish(if failedCases > 0: 1 else: 0)

discard main()
