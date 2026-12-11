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
## The router chooses among the base's rows by the editor's facts, so those
## facts are the document's (`editorFactsOf`): `Tab` over a selection that
## spans lines indents it, and `Escape` with several cursors keeps the
## primary one. An EMBEDDED FIELD (the tracepoint editor in a zone of the
## source editor) is the text area holding the focus: an editing operation
## typed into it is the field's, and so is a key no row binds there — the
## field performs it with its own keymap, as Monaco's tracepoint editor does.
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

import std/[asyncjs, jsffi, strutils]

import ../ui/[shared_editor, shared_editor_facade, key_router, editor_surface]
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
proc settle(): Future[void] {.importjs:
  "new Promise((r) => requestAnimationFrame(() => setTimeout(r, 0)))".}
proc newDivEl(): JsObject {.importjs: "document.createElement('div')@".}
proc num(v: JsObject): float {.importjs: "Number(#)".}

const
  Path = "/src/main.py"
  Source = "def main():\n    x = 1\n    return x\n"
  Joined = "def main(): x = 1\n    return x\n"
    ## `join-lines` on line 1: its newline and the next line's indent become
    ## one space (`editor/operations.cJoinLines`).
  LineDeleted = "    x = 1\n    return x\n"
    ## The base's `Ctrl+Shift+K` (delete line) on line 1.
  Indented = "def main():\n        x = 1\n        return x\n"
    ## The base's `Tab` over a selection from line 2 into line 3: both lines
    ## one indentation unit deeper (`indent-selection`), none of it replaced.
  ExpectedChecks = 32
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

proc inMode(edit: bool) =
  ## Edit mode with a writable editor, or Debug mode with the read-only
  ## source view (where the tracepoint editor lives).
  data.ui.mode = if edit: EditMode else: DebugMode
  data.ui.readOnly = not edit

proc fresh(readOnly = false): SharedEditor =
  ## An editor over `Source`, caret at the start of line 1, holding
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
                           readOnly, 14, "monospace", true, jsNew(),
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

proc caseTabIndentsAMultiLineSelection() {.async.} =
  ## The base's two `Tab` rows choose by `editorHasMultiLineSelection`:
  ## inserting a tab over a selection that spans lines replaced the lines
  ## with it, because the desktop told the router only whether SOMETHING was
  ## selected.
  beginCase()
  inMode(edit = true)
  applyKeybindingsText("[]")
  let ed = fresh()
  discard facadeOf(ed).setSelection(js{startLineNumber: 2, startColumn: 1,
                                       endLineNumber: 3, endColumn: 13})
  await ctPress("", "Tab")
  ck ed.text == Indented, "Tab over two lines left `" & ed.text & "`"
  endCase("Tab over a selection spanning lines indents the lines")

proc caseEscapeKeepsThePrimaryCursor() {.async.} =
  ## The base's `Escape` rows choose by `editorHasMultipleSelections`: with
  ## two carets (and nothing selected) `Escape` keeps the primary one.
  beginCase()
  inMode(edit = true)
  applyKeybindingsText("[]")
  let ed = fresh()
  let f = facadeOf(ed)
  discard f.setSelections(toJs(@[
    js{startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 1},
    js{startLineNumber: 2, startColumn: 5, endLineNumber: 2, endColumn: 5}]))
  ck num(f.getSelections().length) == 2.0, "two carets to start with"
  await ctPress("", "Escape")
  ck num(f.getSelections().length) == 1.0,
     "Escape left " & $num(f.getSelections().length) & " carets"
  ck ed.text == Source, "Escape changed the text to `" & ed.text & "`"
  endCase("Escape with two carets keeps one")

proc caseEscapeKeepsThePrimaryCursorReadOnly() {.async.} =
  ## The same in the read-only source view (Debug mode): the selection facts
  ## are the document's whether or not it is writable.
  beginCase()
  inMode(edit = false)
  applyKeybindingsText("[]")
  let ed = fresh(readOnly = true)
  let f = facadeOf(ed)
  discard f.setSelections(toJs(@[
    js{startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 1},
    js{startLineNumber: 2, startColumn: 5, endLineNumber: 2, endColumn: 5}]))
  ck num(f.getSelections().length) == 2.0, "two carets to start with"
  await ctPress("", "Escape")
  ck num(f.getSelections().length) == 1.0,
     "Escape left " & $num(f.getSelections().length) & " carets"
  endCase("Escape with two carets keeps one in the read-only source view")

proc fieldIn(outer: SharedEditor; text: string): Future[SharedEditor] {.async.} =
  ## A tracepoint editor's field: a writable shared editor marked as an
  ## EMBEDDED FIELD (`editor_surface.createEditorSurface`, as `ui/trace`
  ## makes it), in a view zone under line 2 of `outer`, holding the focus
  ## with its caret at the start of its line 1.
  let zone = newDivEl()
  zone.style.height = cstring"60px"
  let host = newDivEl()
  host.style.width = cstring"300px"
  host.style.height = cstring"40px"
  host.style.position = cstring"relative"
  discard zone.appendChild(host)
  discard facadeOf(outer).changeViewZones(proc(acc: JsObject) =
    discard acc.addZone(js{afterLineNumber: 2, heightInPx: 60, domNode: zone}))
  await settle()
  let config = cast[Config](js{sharedEditor: true})
  discard createEditorSurface(host, js{value: cstring(text),
    language: cstring"python", readOnly: false, theme: cstring"codetracerDark",
    lineNumbers: cstring"on"}, config, "", 14, "monospace", true,
    embeddedField = true)
  await settle()
  let field = sharedEditors[^1]
  field.focusEditor()
  discard facadeOf(field).setPosition(js{lineNumber: 1, column: 1})
  return field

proc caseFieldKeepsCtrlD() {.async.} =
  ## `Ctrl+D` (add the next match of the selection) typed into a tracepoint
  ## editor runs in the field, and the focus stays there. Run in the source
  ## editor instead, it took the focus out of the field.
  beginCase()
  inMode(edit = false)
  applyKeybindingsText("[]")
  let outer = fresh(readOnly = true)
  let field = await fieldIn(outer, "log(x)\nlog(x)")
  ck field.embeddedField and field.hasTextFocus, "the field holds the focus"
  discard facadeOf(field).setSelection(js{startLineNumber: 1, startColumn: 1,
                                          endLineNumber: 1, endColumn: 4})
  await ctPress("", "Control+d")
  ck field.hasTextFocus and not outer.hasTextFocus,
     "Ctrl+D took the focus out of the field"
  ck num(facadeOf(field).getSelections().length) == 2.0,
     "Ctrl+D over `log` left the field " &
     $num(facadeOf(field).getSelections().length) & " selections"
  ck field.text == "log(x)\nlog(x)", "Ctrl+D changed the field's text"
  ck outer.text == Source, "Ctrl+D changed the source editor's text"
  endCase("Ctrl+D in a tracepoint editor runs in the field and keeps the focus")

proc caseFieldEnterAddsALine() {.async.} =
  ## `Enter` in a tracepoint editor adds a line to the field (the input
  ## table's `input.commit`, which the field performs as its own key).
  beginCase()
  inMode(edit = false)
  applyKeybindingsText("[]")
  let outer = fresh(readOnly = true)
  let field = await fieldIn(outer, "log(x)")
  discard facadeOf(field).setPosition(js{lineNumber: 1, column: 7})
  await ctPress("", "Enter")
  ck field.text.count('\n') == 1 and field.text.startsWith("log(x)\n"),
     "Enter left the field `" & field.text & "`"
  ck field.hasTextFocus, "Enter took the focus out of the field"
  endCase("Enter in a tracepoint editor adds a line")

proc caseFieldPerformsItsOwnUnboundKeys() {.async.} =
  ## A key no row binds where the field has the focus — the editor table's
  ## writable rows never match there, the field's facts being the source
  ## view's around it — is performed by the field with its own keymap, as
  ## Monaco's tracepoint editor performs it: `Ctrl+Shift+K` deletes the
  ## field's line.
  beginCase()
  inMode(edit = false)
  applyKeybindingsText("[]")
  let outer = fresh(readOnly = true)
  let field = await fieldIn(outer, "log(x)\nlog(y)")
  await ctPress("", "Control+Shift+K")
  ck field.text == "log(y)", "Ctrl+Shift+K left the field `" & field.text & "`"
  ck field.hasTextFocus, "Ctrl+Shift+K took the focus out of the field"
  ck outer.text == Source, "Ctrl+Shift+K changed the source editor's text"
  endCase("a key no row binds in a tracepoint editor is the field's own")

proc caseUserRowReachesTheField() {.async.} =
  ## The user's row reaches the field too: `Ctrl+Alt+J` bound to
  ## `join-lines` joins the field's lines.
  beginCase()
  inMode(edit = false)
  applyKeybindingsText("""[{"key": "ctrl+alt+j", "command": "join-lines"}]""")
  let outer = fresh(readOnly = true)
  let field = await fieldIn(outer, "log(x)\nlog(y)")
  await ctPress("", "Control+Alt+j")
  ck field.text == "log(x) log(y)", "Ctrl+Alt+J left the field `" & field.text & "`"
  ck field.hasTextFocus, "Ctrl+Alt+J took the focus out of the field"
  ck outer.text == Source, "Ctrl+Alt+J changed the source editor's text"
  endCase("a user row reaches a tracepoint editor's field")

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
  await guarded(caseTabIndentsAMultiLineSelection,
                "caseTabIndentsAMultiLineSelection")
  await guarded(caseEscapeKeepsThePrimaryCursor,
                "caseEscapeKeepsThePrimaryCursor")
  await guarded(caseEscapeKeepsThePrimaryCursorReadOnly,
                "caseEscapeKeepsThePrimaryCursorReadOnly")
  await guarded(caseFieldKeepsCtrlD, "caseFieldKeepsCtrlD")
  await guarded(caseFieldEnterAddsALine, "caseFieldEnterAddsALine")
  await guarded(caseFieldPerformsItsOwnUnboundKeys,
                "caseFieldPerformsItsOwnUnboundKeys")
  await guarded(caseUserRowReachesTheField, "caseUserRowReachesTheField")
  beginCase()
  inc checks
  echo "CHECKS: " & $checks
  if checks != ExpectedChecks:
    caseFailed = true
    echo "    assertion count is " & $checks & ", expected " & $ExpectedChecks
  endCase("every assertion above ran")
  ctFinish(if failedCases > 0: 1 else: 0)

discard main()
