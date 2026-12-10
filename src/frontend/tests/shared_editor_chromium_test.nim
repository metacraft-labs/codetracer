## shared_editor_chromium_test.nim — the desktop's shared editor
## (`ui/shared_editor`, `ui/shared_editor_facade`) in a real page in headless
## Chromium: what a user of the editor pane sees and does, through the
## browser's own input pipeline.
##
## WHY A BROWSER: every claim here is about what a BROWSER does with the
## editor's DOM — where a trusted click lands, which text an input method
## commits, what the accessibility tree hands a screen reader, how a
## forced-colours theme paints — which only a browser decides. This runs in
## the `renderer-chromium` lane (`src/frontend/tests/chromium-run.mjs`, which
## supplies `ctPress`, `ctMouse`, `ctIme`, `ctAxTree`, `ctForcedColors`).
##
## NO MOCKS. The editor is the shipped module over the shipped editing core,
## in a real document; Monaco is not loaded and nothing stands in for it (the
## facade installs the minimal `monaco.editor` the desktop's callers read).
## The keys reach the editor the way they reach it with no router installed:
## a printable key's default action is the text area's `input`, which the
## editor hands to the core. The router's half — chords, modes, the
## desktop's operations — is graded through the desktop
## (`src/tests/gui/tests/shared-editor/`), except for the last cases, which
## install the desktop's key router (`ui/key_router`) and press the chords
## of the editor operations its dispatch performs (Ctrl+M, Insert, Emacs's
## Ctrl+L and the Debug letter `.`) through it.
##
## THE PRESSES ON A UNIFIED DIFF'S BAND are routed (Input-Routing-And-Keymaps
## §5.1): the unfold control, the label and the handles carry their
## operations, and the window's one pointer listener (`dom_pointer`) runs
## them. The diff cases install that listener over the shipped CUA base
## keymap, as the desktop's `key_router` does, so every band press below
## goes through the router; a user's row taking the press over is the
## control that it does.
##
## COUNTED ASSERTIONS (Verification-Harness-Traps §4c): `ck` tallies, each
## case prints `[OK]` / `[FAILED]`, and the tally is compared with a number
## written from a run.

import std/[asyncjs, jsffi, strutils, json, math]

import ../ui/[shared_editor, shared_editor_facade, shared_diff_editor, editor_surface]
from ../ui/key_router import installKeyRouter, selectDesktopKeymap
from ../types import Config, data, ui, Components, EditorViewComponent, LayoutMode
from ../lib/monaco_lib import MonacoEditor
import ../viewmodel/editing_core
import ../viewmodel/viewmodels/find_vm
import ../viewmodel/keymap/[base_keymaps, context_keys, keymap_router, user_keymap]
import ../viewmodel/input/[dom_pointer, element_press]
import ../viewmodel/viewmodels/product_mode
from ../../common/key_names import kpNative
import ../tui/app/syntax/token_class
import ../tui/app/theme/editor_theme
import ../styles/generated/design_tokens
from ../viewmodel/editor/wrap import linesRewrapped
from ../viewmodel/editor/operations import derivationSpanBytes

proc ctPress(selector, key: cstring): Future[void] {.importjs:
  "window.ctPress(#, #)".}
proc ctMouse(kind: cstring; x, y: float; button: cstring;
             clickCount: int): Future[void] {.importjs:
  "window.ctMouse(#, #, #, #, #)".}
proc ctIme(composing, commit: cstring): Future[void] {.importjs:
  "window.ctIme(#, #)".}
proc ctAxTree(): Future[cstring] {.importjs: "window.ctAxTree()".}
proc ctForcedColors(on: bool): Future[void] {.importjs:
  "window.ctForcedColors(#)".}
proc ctFinish(code: int) {.importjs: "window.ctFinish(#)".}
proc ctOnly(): cstring {.importjs: "(window.ctOnly || '')@".}
  ## The cases a harness asked for (`CT_CHROMIUM_ONLY`), or "" for all.

proc selected(name: string): bool =
  let only = $ctOnly()
  only.len == 0 or name in only.split(',')
proc settle(): Future[void] {.importjs:
  "new Promise((r) => requestAnimationFrame(() => setTimeout(r, 0)))".}

proc setHtml(html: cstring) {.importjs: "document.body.innerHTML = #".}
proc qs(sel: cstring): JsObject {.importjs: "document.querySelector(#)".}
proc qsa(root: JsObject; sel: cstring): JsObject {.importjs: "#.querySelectorAll(#)".}
proc isNull(o: JsObject): bool {.importjs: "(# == null)".}
proc activeEl(): JsObject {.importjs: "(document.activeElement)@".}
proc textOf(e: JsObject): cstring {.importjs: "(#.textContent)".}
proc styleOf(e: JsObject; prop: cstring): cstring {.importjs:
  "getComputedStyle(#).getPropertyValue(#)".}
proc rectOf(e: JsObject): JsObject {.importjs: "#.getBoundingClientRect()".}
proc newDivEl(): JsObject {.importjs: "document.createElement('div')@".}
proc getComputed(e: JsObject; prop: cstring): JsObject {.importjs: "getComputedStyle(#).getPropertyValue(#)".}
proc num(v: JsObject): float {.importjs: "Number(#)".}
proc jsNew(): JsObject {.importjs: "({})@".}
proc newJsArray(): JsObject {.importjs: "([])@".}
proc newInputEvent(): JsObject {.importjs: "(new Event('input', {bubbles: true}))@".}
type js = JsObject
proc str(v: JsObject): string =
  ## A JavaScript value as text; "" for null and undefined.
  if v.isNil or isNull(v): "" else: $v.to(cstring)
proc jsParse(s: cstring): JsObject {.importjs: "JSON.parse(#)".}
proc perfNow(): float {.importjs: "performance.now()@".}
proc dispatchClipboard(target: JsObject; kind, text: cstring) {.importjs: """
  ((t, kind, text) => {
    const dt = new DataTransfer();
    dt.setData('text/plain', text);
    t.dispatchEvent(new ClipboardEvent(kind, {clipboardData: dt, bubbles: true, cancelable: true}));
  })(#, #, #)""".}
proc clipboardEventText(target: JsObject; kind: cstring): cstring {.importjs: """
  ((t, kind) => {
    const dt = new DataTransfer();
    t.dispatchEvent(new ClipboardEvent(kind, {clipboardData: dt, bubbles: true, cancelable: true}));
    return dt.getData('text/plain');
  })(#, #)""".}
proc systemColour(name: cstring): cstring {.importjs: """
  ((name) => {
    const p = document.createElement('div');
    p.style.background = name;
    p.style.forcedColorAdjust = 'none';
    document.body.appendChild(p);
    const c = getComputedStyle(p).backgroundColor;
    p.remove();
    return c;
  })(#)""".}
proc pxOf(e: JsObject): float =
  ## An element's inline `top`, in pixels.
  parseFloat(($e.style.top.to(cstring)).replace("px", ""))

proc hexToRgb(hex: string): string =
  let h = hex.strip(chars = {'#'})
  "rgb(" & $parseHexInt(h[0..1]) & ", " & $parseHexInt(h[2..3]) & ", " &
    $parseHexInt(h[4..5]) & ")"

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

const
  Source = "def main():\n    x = 1\n    if x:\n        y = 2\n\n    return x\nprint(main())\n"
  ExpectedChecks = 347
    ## Written from a run. See the end of `main`.
  HugeKeyRatio = 25.0
    ## `caseHugeFile`'s bound: a keystroke at 200,000 lines against one at
    ## 1,000. Measured 2-6 at host load ~140 (see the case); a bound with
    ## room for the noise of a loaded host, which slows both sides.

const
  HostStyle = "width: 800px; height: 400px; position: relative"
  PlainHost = "<div id=\"host\" style=\"" & HostStyle & "\"></div>"
  PaneHost = "<div data-scope-kind=\"pane\" data-scope-id=\"editor\">" &
    "<div id=\"host\" class=\"code-editor\" data-scope-kind=\"editor\" " &
    "data-scope-id=\"editor:/src/main.py\" style=\"" & HostStyle & "\"></div></div>"
    ## The host inside the desktop's editor pane, both stamped as the desktop
    ## stamps them — the pane by the layout (`layout.nim`), the editor view's
    ## `.code-editor` container by `EditorViewComponent.markEditorScope` —
    ## because the key router reads its scope path off those attributes on
    ## the focus chain (`key_router.desktopScopePath`): without them the
    ## editor's rows (Ctrl+M, Insert, `.`) are not live.

proc fresh(text = Source; readOnly = false; model = bkCua;
           dark = true; inPane = false): SharedEditor =
  setHtml(cstring("<button id=\"before\">before</button>" &
                  (if inPane: PaneHost else: PlainHost) &
                  "<button id=\"after\">after</button>"))
  let live = sharedEditors
  for ed in live: ed.dispose()
  installMonacoGlobals()
  result = newSharedEditor(qs("#host"), text, "/src/main.py", "python",
                           readOnly, 14, "monospace", dark, jsNew(), model)
  result.render()

proc viewLine(n: int): JsObject = qs(cstring(".view-line[data-line=\"" & $n & "\"]"))

proc pointOf(ed: SharedEditor; line1, byteCol: int): tuple[x, y: float] =
  ## The page point over byte column `byteCol` of a drawn line (its middle,
  ## a quarter of a cell past the column's left edge).
  let base = rectOf(ed.root.querySelector(cstring".lines-content"))
  let vl = viewLine(line1)
  let r = rectOf(vl)
  (num(base.left) + ed.xOfByteCol(line1, byteCol) + ed.charWidth / 4,
   num(r.top) + num(r.height) / 2)

proc caseRendersTheDocument() {.async.} =
  beginCase()
  let ed = fresh()
  await settle()
  ck not isNull(viewLine(1)), "line 1 is drawn"
  ck $textOf(viewLine(1)) == "def main():", "line 1 reads `" & $textOf(viewLine(1)) & "`"
  ck $textOf(viewLine(4)) == "        y = 2"
  # The Monarch runner's classes, painted the editor theme's colours.
  let kw = ed.root.querySelector(cstring(".view-line[data-line=\"1\"] span.mtk-tcKeyword"))
  ck not isNull(kw), "`def` is a keyword span"
  if not isNull(kw):
    ck $textOf(kw) == "def"
    # The design system's dark keyword colour, named here rather than read
    # back from the editor, so a theme the editor got wrong cannot agree
    # with itself.
    ck $styleOf(kw, "color") == hexToRgb(DesignTokenHex[tokenClassToken(tcKeyword)][dmDark]),
      "keyword colour " & $styleOf(kw, "color")
  # The gutter: the numbers, the current line's marked active.
  let n1 = ed.root.querySelector(cstring(".margin-view-overlays div[data-line=\"1\"] .line-numbers"))
  ck not isNull(n1) and $textOf(n1) == "1"
  ck not isNull(ed.root.querySelector(cstring".line-numbers.active-line-number"))
  # The editor theme's ground.
  ck $styleOf(ed.root, "background-color") == hexToRgb("#282828"),
    "ground " & $styleOf(ed.root, "background-color")
  # The light theme's ground and keyword colour, from the same tokens.
  let light = fresh(dark = false)
  await settle()
  ck $styleOf(light.root, "background-color") == hexToRgb("#efeeec"),
    "light ground " & $styleOf(light.root, "background-color")
  let lkw = light.root.querySelector(cstring(".view-line[data-line=\"1\"] span.mtk-tcKeyword"))
  ck not isNull(lkw) and $styleOf(lkw, "color") == hexToRgb(light.tokenColour(tcKeyword))
  # A theme switch (`monaco.editor.setTheme`) repaints an open editor.
  {.emit: ["monaco.editor.setTheme('codetracerDark');"].}
  await settle()
  ck $styleOf(light.root, "background-color") == hexToRgb("#282828"),
    "switched ground " & $styleOf(light.root, "background-color")
  endCase("the document's lines, coloured by the Monarch runner, with the gutter")

proc caseTypingReachesTheCore() {.async.} =
  beginCase()
  let ed = fresh()
  ed.focusEditor()
  await ctPress("", "x")
  await ctPress("", "y")
  await settle()
  ck ed.text.startsWith("xydef main"), "the document starts `" & ed.text[0 ..< 10] & "`"
  ck $textOf(viewLine(1)) == "xydef main():"
  # Undo is the core's (PLAT-32): one group for the two keys, or two when
  # they reached the core more than `NewGroupDelayMs` apart (a loaded host;
  # the grouping rule itself is graded on a virtual clock in the core's
  # own suite).
  discard ed.applyKeyName("Ctrl+z")
  await settle()
  var undos = 1
  if ed.text == "x" & Source:
    discard ed.applyKeyName("Ctrl+z")
    await settle()
    undos = 2
  ck ed.text == Source, "undo restored the text"
  for _ in 1 .. undos:
    discard ed.applyKeyName("Ctrl+y")
  ck ed.text.startsWith("xydef")
  endCase("printable keys are the core's text, and undo / redo are the core's")

proc caseReadOnlyRefusesText() {.async.} =
  beginCase()
  let ed = fresh(readOnly = true)
  ed.focusEditor()
  await ctPress("", "x")
  await settle()
  ck ed.text == Source, "a read-only document refused the key"
  # And the core refuses it too, on the path the desktop's router sends a
  # writable editor's keys down (`applyKey`).
  discard ed.applyKeyName("x")
  ck ed.text == Source, "the read-only core refused the key"
  # Moving and selecting still work (Monaco's read-only allows them).
  discard ed.applyKeyName("Shift+Down")
  ck not ed.doc.state.selection.mainRange.isEmpty
  endCase("a read-only editor takes no text but moves and selects")

proc caseImeComposition() {.async.} =
  beginCase()
  let ed = fresh()
  ed.focusEditor()
  await ctIme("にほ", "")
  await settle()
  ck str(ed.root.getAttribute(cstring"data-ct-composing")) == "true",
    "the editor shows a composition in progress"
  ck ed.text == Source, "nothing is committed while composing"
  await ctIme("", "日本")
  await settle()
  ck ed.text.startsWith("日本def"), "the commit went into the document: `" &
    ed.text[0 ..< 12] & "`"
  ck isNull(ed.root.getAttribute(cstring"data-ct-composing"))
  # A dead key arrives in Chromium as a composition of the accent and a
  # commit of the composed character.
  await ctIme("´", "")
  await ctIme("", "é")
  await settle()
  ck ed.text.startsWith("日本édef"), "the dead key's character: `" & ed.text[0 ..< 14] & "`"
  # One undo takes the commit back as a unit.
  discard ed.applyKeyName("Ctrl+z")
  ck not ed.text.contains("é")
  endCase("an input method's composition is shown and its commit is the core's text")

proc axNodes(): Future[JsObject] {.async.} =
  let s = await ctAxTree()
  return jsParse(s)

proc focusedTextbox(nodes: JsObject): JsObject =
  for i in 0 ..< num(nodes.length).int:
    let n = nodes[i]
    if str(n.role) == "textbox" and n.focused.to(bool):
      return n
  nil

proc caseScreenReader() {.async.} =
  beginCase()
  let ed = fresh()
  ed.focusEditor()
  await settle()
  var nodes = await axNodes()
  var tb = focusedTextbox(nodes)
  ck not tb.isNil, "a focused textbox in the accessibility tree"
  if not tb.isNil:
    ck str(tb.value) == "def main():", "it reads the caret's line: `" &
      str(tb.value) & "`"
    ck tb.multiline.to(bool)
    ck str(tb.name).contains("line 1"), "name `" & str(tb.name) & "`"
  discard facadeOf(ed).setPosition(js{lineNumber: 4, column: 9})
  await settle()
  nodes = await axNodes()
  tb = focusedTextbox(nodes)
  ck not tb.isNil and str(tb.value) == "        y = 2",
    "the caret's new line is read"
  ck not tb.isNil and str(tb.name).contains("line 4") and
     str(tb.name).contains("column 9")
  let ro = fresh(readOnly = true)
  ro.focusEditor()
  await settle()
  nodes = await axNodes()
  tb = focusedTextbox(nodes)
  ck not tb.isNil and tb.readonly.to(bool), "a read-only editor says so"
  endCase("a screen reader reads the caret's line and position")

proc caseFocusOrder() {.async.} =
  beginCase()
  let ed = fresh()
  await ctPress("#before", "Tab")
  ck activeEl() == ed.textarea, "Tab from the button before reaches the editor"
  await ctPress("", "Shift+Tab")
  ck activeEl() == qs("#before"), "Shift+Tab goes back"
  endCase("the editor is in the page's focus order")

proc caseHighContrast() {.async.} =
  beginCase()
  let ed = fresh()
  ed.focusEditor()
  discard facadeOf(ed).setSelection(js{startLineNumber: 1, startColumn: 1,
                               endLineNumber: 1, endColumn: 4})
  await ctForcedColors(true)
  await settle()
  let sel = ed.root.querySelector(cstring".selected-text")
  ck not isNull(sel), "the selection is drawn"
  if not isNull(sel):
    ck $styleOf(sel, "background-color") == $systemColour("Highlight"),
      "the selection is the system Highlight: " & $styleOf(sel, "background-color")
  ck $styleOf(ed.root, "background-color") == $systemColour("Canvas")
  await ctForcedColors(false)
  endCase("a forced-colours theme paints the editor in system colours")

proc caseClicksAndDrags() {.async.} =
  beginCase()
  let ed = fresh()
  await settle()
  # A click on line 2 at `x` (byte 4).
  var p = ed.pointOf(2, 4)
  await ctMouse("click", p.x, p.y, "left", 1)
  await settle()
  ck ed.doc.state.primaryHead == ed.offsetAt(2, 5),
    "the caret is at line 2 column 5 (" & $ed.positionAt(ed.doc.state.primaryHead) & ")"
  ck ed.hasTextFocus, "a click focuses the editor"
  # A click on the middle of a character puts the caret after it, as
  # Monaco does (the scenario pack aims its text anchors there).
  # (Line 3, so the browser does not count it as the first click's second.)
  let base = rectOf(ed.root.querySelector(cstring".lines-content"))
  let mx = num(base.left) + (ed.xOfByteCol(3, 4) + ed.xOfByteCol(3, 5)) / 2
  await ctMouse("click", mx, ed.pointOf(3, 4).y, "left", 1)
  await settle()
  ck ed.doc.state.primaryHead == ed.offsetAt(3, 6),
    "a press on the middle of `i` puts the caret after it (" &
    $ed.positionAt(ed.doc.state.primaryHead) & ")"
  # A double click selects the word (`return` on line 6).
  p = ed.pointOf(6, 6)
  await ctMouse("click", p.x, p.y, "left", 1)
  await ctMouse("click", p.x, p.y, "left", 2)
  await settle()
  ck ed.selectedText == "return", "double click selected `" & ed.selectedText & "`"
  # A drag from line 1 to line 3 selects across.
  let a = ed.pointOf(1, 0)
  let b = ed.pointOf(3, 6)
  await ctMouse("down", a.x, a.y, "left", 1)
  await ctMouse("move", b.x, b.y, "left", 1)
  await ctMouse("up", b.x, b.y, "left", 1)
  await settle()
  ck ed.selectedText == "def main():\n    x = 1\n    if", "drag selected `" &
    ed.selectedText & "`"
  ck not isNull(ed.root.querySelector(cstring(".view-overlays div[data-line=\"2\"] .selected-text")))
  endCase("a click places the caret, a double click selects a word, a drag selects across lines")

proc caseDecorationsAndZones() {.async.} =
  beginCase()
  let ed = fresh()
  let f = facadeOf(ed)
  let ids = f.deltaDecorations(newJsArray(), toJs([js{
    range: js{startLineNumber: 2, startColumn: 1, endLineNumber: 2, endColumn: 10},
    options: js{isWholeLine: true, className: cstring"on",
                glyphMarginClassName: cstring"gutter-glyph-breakpoint",
                inlineClassName: cstring"line-flow-hit"}}]))
  await settle()
  ck num(ids.length) == 1
  ck not isNull(ed.root.querySelector(cstring(".view-overlays div[data-line=\"2\"] .cdr.on")))
  ck not isNull(ed.root.querySelector(cstring(".glyph-margin-widgets .cgmr[data-line=\"2\"].gutter-glyph-breakpoint")))
  ck not isNull(ed.root.querySelector(cstring(".view-line[data-line=\"2\"] .line-flow-hit")))
  # The decoration follows its line when a line is typed above it.
  ed.focusEditor()
  discard ed.applyKeyName("Enter")
  await settle()
  ck not isNull(ed.root.querySelector(cstring(".view-overlays div[data-line=\"3\"] .cdr.on"))),
    "the line class moved to line 3"
  ck isNull(ed.root.querySelector(cstring(".view-overlays div[data-line=\"2\"] .cdr.on")))
  let r = f.getModel().getDecorationRange(ids[0])
  ck num(r.startLineNumber) == 3
  # A view zone after line 1 pushes line 2 down by its height.
  let zone = qs("#before").cloneNode(false)
  discard f.changeViewZones(proc(acc: JsObject) =
    discard acc.addZone(js{afterLineNumber: 1, heightInPx: 40, domNode: zone}))
  await settle()
  ck pxOf(viewLine(2)) == float(ed.lineHeight + 40),
    "line 2 top " & $pxOf(viewLine(2))
  ck pxOf(zone) == float(ed.lineHeight), "the zone's top " & $pxOf(zone)
  # Monaco makes a zone's node 100% wide when it is ADDED, and never again:
  # a width its owner gives it afterwards (the tracepoint editor sizes its
  # zone to the text area) survives every later frame.
  zone.style.width = cstring"120px"
  ed.render()
  await settle()
  ck $zone.style.width.to(cstring) == "120px", "a zone keeps the width its owner gave it"
  # Injected text (a value chip) sits at the end of its line.
  discard f.deltaDecorations(newJsArray(), toJs([js{
    range: js{startLineNumber: 4, startColumn: 10, endLineNumber: 4, endColumn: 10},
    options: js{showIfCollapsed: true,
                after: js{content: cstring"x = 1", inlineClassName: cstring"flow-chip"}}}]))
  await settle()
  let chip = ed.root.querySelector(cstring(".view-line[data-line=\"4\"] .flow-chip"))
  ck not isNull(chip) and $textOf(chip) == "x = 1"
  # A content widget at EXACT sits on its line (Monaco's
  # `ContentWidgetPositionPreference.EXACT`, the flow's value chips); one
  # whose line is not drawn is hidden, whatever `display` the page gives it.
  proc widgetAt(line: int; id: cstring): JsObject =
    let node = newDivEl()
    node.textContent = id
    node.style.display = cstring"flex"
    result = js{getId: proc(): cstring = id, getDomNode: proc(): JsObject = node,
                getPosition: proc(): JsObject =
                  js{position: js{lineNumber: line, column: 1}, preference: toJs(@[0])}}
  let near = widgetAt(3, cstring"near")
  let far = widgetAt(5000, cstring"far")
  discard facadeOf(ed).addContentWidget(near)
  discard facadeOf(ed).addContentWidget(far)
  await settle()
  let nearNode = near.getDomNode()
  ck num(rectOf(nearNode).top) == num(rectOf(viewLine(3)).top),
    "an EXACT widget is on its line, not under it"
  ck str(getComputed(far.getDomNode(), cstring"visibility")) == "hidden",
    "a widget whose line is not drawn is hidden"
  endCase("decorations and view zones through Monaco's API, following the text")

proc caseWidgetIds() {.async.} =
  ## Each widget's node carries its id as Monaco's `widgetid` (Monaco's
  ## `ContentWidget` and overlay widget set it from `getId()`), which is how
  ## the page finds a widget: the scenario binding reads the flow's value
  ## chips as `.contentWidgets [widgetid^='ct-flow-']`, line numbered.
  beginCase()
  let ed = fresh()
  await settle()
  let f = facadeOf(ed)
  proc widget(id: cstring; line: int; withId = true): JsObject =
    let node = newDivEl()
    node.textContent = cstring"0x64"
    result = js{getDomNode: proc(): JsObject = node,
                getPosition: proc(): JsObject =
                  js{position: js{lineNumber: line, column: 1}, preference: toJs(@[0])}}
    if withId:
      result.getId = proc(): cstring = id
  let chip = widget(cstring"ct-flow-7-1-2", 2)
  let overlay = widget(cstring"ct-overlay-probe", 1)
  let bare = widget(cstring"", 3, withId = false)
  discard f.addContentWidget(chip)
  discard f.addOverlayWidget(overlay)
  var raised = false
  try:
    discard f.addContentWidget(bare)
  except CatchableError:
    raised = true
  await settle()
  let found = ed.root.querySelector(cstring".contentWidgets [widgetid^='ct-flow-']")
  ck not isNull(found) and found == chip.getDomNode(),
    "the flow chip is found the way the scenario binding finds it"
  ck str(chip.getDomNode().getAttribute(cstring"widgetid")) == "ct-flow-7-1-2"
  ck str(overlay.getDomNode().getAttribute(cstring"widgetid")) == "ct-overlay-probe",
    "an overlay widget carries its id too"
  ck not raised, "a widget without getId is added"
  ck isNull(bare.getDomNode().getAttribute(cstring"widgetid")),
    "a widget without getId has no widgetid"
  endCase("a widget's node carries its id as Monaco's widgetid")

proc caseFolding() {.async.} =
  beginCase()
  let ed = fresh()
  await settle()
  let chevron = ed.root.querySelector(cstring(".margin-view-overlays div[data-line=\"3\"] .ct-fold-toggle"))
  ck not isNull(chevron), "`if x:` has a fold chevron"
  if not isNull(chevron):
    let r = rectOf(chevron)
    await ctMouse("click", num(r.left) + num(r.width) / 2, num(r.top) + num(r.height) / 2,
                  "left", 1)
    await settle()
    ck isNull(viewLine(4)), "line 4 is folded away"
    ck not isNull(viewLine(5))
    ck ed.doc.state.folded == @[2]
    let again = ed.root.querySelector(cstring(".margin-view-overlays div[data-line=\"3\"] .ct-fold-toggle"))
    ck not isNull(again) and str(again.getAttribute(cstring"data-folded")) == "true"
  # Folding through the core's operation (Ctrl+Shift+[ under CUA).
  discard ed.applyNamedOp("unfold-all")
  await settle()
  ck not isNull(viewLine(4)), "unfold-all shows line 4 again"
  endCase("a fold chevron hides the block, the core's unfold shows it")

proc caseMultipleCursorsAndClipboard() {.async.} =
  beginCase()
  let ed = fresh()
  ed.focusEditor()
  discard facadeOf(ed).setPosition(js{lineNumber: 2, column: 5})
  discard ed.applyNamedOp("add-cursor-below")
  await settle()
  ck ed.doc.state.selection.rangeCount == 2
  ck num(qsa(ed.root, ".cursors-layer .cursor").length) == 2, "two carets drawn"
  # Typing goes in at both carets.
  await ctPress("", "z")
  await settle()
  ck ed.lineText(2) == "    zx = 1" and ed.lineText(3) == "    zif x:",
    "lines 2-3: `" & ed.lineText(2) & "` / `" & ed.lineText(3) & "`"
  discard ed.applyKeyName("Esc")
  # Copy puts the selection on the clipboard event and in the core's register.
  discard facadeOf(ed).setSelection(js{startLineNumber: 1, startColumn: 5,
                               endLineNumber: 1, endColumn: 9})
  let copied = clipboardEventText(ed.textarea, "copy")
  ck $copied == "main", "copied `" & $copied & "`"
  ck ed.doc.clipboardText == "main"
  # Paste inserts the clipboard's text through the core.
  discard facadeOf(ed).setPosition(js{lineNumber: 7, column: 1})
  dispatchClipboard(ed.textarea, "paste", "# ")
  await settle()
  ck ed.lineText(7) == "# print(main())", "line 7 `" & ed.lineText(7) & "`"
  endCase("several carets type at once, and copy and paste carry the clipboard")

proc caseFindAndReplace() {.async.} =
  beginCase()
  let ed = fresh()
  ed.focusEditor()
  # The caret on `x` in line 2: Ctrl+F seeds the field with the word.
  discard facadeOf(ed).setPosition(js{lineNumber: 2, column: 5})
  discard ed.findCommand("find.open")
  await settle()
  ck str(ed.root.getAttribute(cstring"data-ct-find")) == "open"
  ck not isNull(ed.root.querySelector(cstring".find-widget.visible")), "Monaco's open-widget class"
  ck activeEl() == ed.findInput, "the field takes the keyboard"
  ck str(ed.findInput.value) == "x", "seeded with `" & str(ed.findInput.value) & "`"
  ck $textOf(ed.root.querySelector(cstring".ct-find-count")) == "1 of 3",
    "count `" & $textOf(ed.root.querySelector(cstring".ct-find-count")) & "`"
  ck num(qsa(ed.root, ".view-overlays .findMatch").length) == 2, "the other matches highlighted"
  ck num(qsa(ed.root, ".view-overlays .currentFindMatch").length) == 1
  # Typing into the field searches incrementally (trusted keys into the field).
  await ctPress("", "Control+a")
  for ch in "return": await ctPress("", cstring($ch))
  await settle()
  ck str(ed.findInput.value) == "return"
  ck ed.selectedText == "return", "the match is selected: `" & ed.selectedText & "`"
  # Enter walks (wrapping) and Escape closes keeping the match selected.
  await ctPress("", "Enter")
  await settle()
  ck ed.selectedText == "return"
  await ctPress("", "Escape")
  await settle()
  ck str(ed.root.getAttribute(cstring"data-ct-find")) == "closed"
  ck isNull(ed.root.querySelector(cstring".find-widget.visible"))
  ck ed.selectedText == "return" and ed.hasTextFocus
  # Replace all, as one undoable change.
  discard ed.findCommand("find.open-replace")
  ed.findInput.value = cstring"x"
  discard ed.findInput.dispatchEvent(newInputEvent())
  ed.replaceInput.value = cstring"value"
  discard ed.findCommand("find.replace-all")
  await settle()
  ck not ed.text.contains(" x"), "every `x` replaced"
  ck ed.lineText(2) == "    value = 1"
  ck $textOf(ed.root.querySelector(cstring".ct-find-count")) == "no matches"
  ed.closeFindWidget(restore = false)
  discard ed.applyKeyName("Ctrl+z")
  ck ed.text == Source, "one undo restores every replacement"
  endCase("find highlights incrementally and walks; replace all is one undoable change")

proc caseFindWidgetButtons() {.async.} =
  ## Each of the find widget's buttons runs its own operation, and each of
  ## its fields takes the keyboard for itself. Their listeners are made in a
  ## loop, and a Nim closure made in a loop captured the loop's variables:
  ## every button ran the last operation (Replace All), and focusing the
  ## find field gave the session's keyboard to the replace field.
  beginCase()
  let ed = fresh()
  ed.focusEditor()
  discard facadeOf(ed).setPosition(js{lineNumber: 2, column: 5})
  discard ed.findCommand("find.open-replace")
  await settle()
  ed.replaceInput.value = cstring"value"
  discard ed.replaceInput.dispatchEvent(newInputEvent())
  let caseBefore = ed.doc.state.search.options.caseSensitive
  discard ed.findWidget.querySelector(cstring".ct-find-case").click()
  await settle()
  ck ed.doc.state.search.options.caseSensitive != caseBefore,
    "the Aa button toggles Match Case"
  ck ed.text == Source, "and replaces nothing"
  discard ed.findWidget.querySelector(cstring".ct-find-word").click()
  await settle()
  ck ed.doc.state.search.options.wholeWord, "the ab button toggles Match Whole Word"
  ck ed.text == Source
  discard ed.replaceInput.focus()
  ck ed.find.focus == ffReplace
  discard ed.findInput.focus()
  ck ed.find.focus == ffFind, "the find field has the keyboard"
  ed.closeFindWidget(restore = false)
  endCase("each find widget button runs its own operation")

proc caseFindFollowsVsCode() {.async.} =
  ## CUA's find as VS Code's (OQ-F8, read off microsoft/vscode 856141378e):
  ## a query with no match leaves the selection on the last match
  ## (`_moveToNextMatch` moves nothing), and `Escape` only closes the widget
  ## (`closeFindWidget`), on an empty field too. And the replace row carries
  ## VS Code's Preserve Case toggle, `AB` (OQ-F9).
  beginCase()
  let ed = fresh()
  ed.focusEditor()
  discard facadeOf(ed).setPosition(js{lineNumber: 2, column: 5})
  discard ed.findCommand("find.open")
  await settle()
  await ctPress("", "Control+a")
  for ch in "return": await ctPress("", cstring($ch))
  await settle()
  ck ed.selectedText == "return", "the match is selected: `" & ed.selectedText & "`"
  for ch in "zz": await ctPress("", cstring($ch))
  await settle()
  ck $textOf(ed.root.querySelector(cstring".ct-find-count")) == "no matches"
  ck ed.selectedText == "return", "no match keeps the last one: `" & ed.selectedText & "`"
  await ctPress("", "Backspace")
  await ctPress("", "Backspace")
  await ctPress("", "Escape")
  await settle()
  ck str(ed.root.getAttribute(cstring"data-ct-find")) == "closed"
  ck ed.selectedText == "return"
  # Reopened and emptied, Escape only closes: `return` stays selected (the
  # last pattern is not walked to).
  let line = ed.doc.caretLine
  discard ed.findCommand("find.open")
  await settle()
  await ctPress("", "Control+a")
  await ctPress("", "Backspace")
  await ctPress("", "Escape")
  await settle()
  ck str(ed.root.getAttribute(cstring"data-ct-find")) == "closed"
  ck ed.selectedText == "return" and ed.doc.caretLine == line,
    "Escape on an empty field moved to line " & $ed.doc.caretLine
  # The Preserve Case toggle: in the replace row, VS Code's tooltip, pressed
  # by a click and by Alt+P alike.
  discard ed.findCommand("find.open-replace")
  await settle()
  let pc = ed.root.querySelector(cstring".ct-replace-part .ct-replace-preserve-case")
  ck not isNull(pc), "the replace row has the Preserve Case toggle"
  if not isNull(pc):
    ck str(pc.getAttribute(cstring"title")) == "Preserve Case (Alt+P)"
    ck $textOf(pc) == "AB"
    ck str(pc.getAttribute(cstring"aria-pressed")) == "false"
    discard pc.click()
    await settle()
    ck ed.find.memory.preserveCase
    ck str(pc.getAttribute(cstring"aria-pressed")) == "true"
    discard ed.findCommand("find.toggle-preserve-case")
    await settle()
    ck str(pc.getAttribute(cstring"aria-pressed")) == "false"
  ed.closeFindWidget(restore = false)
  endCase("CUA's find follows VS Code; the replace row has Preserve Case")

proc caseFindSessionOperations() {.async.} =
  ## The widget's operations all run the shared `FindVM`: backward open,
  ## Ctrl+F3, Replace as one undo step each, Preserve Case, the remembered
  ## queries on Up / Down, and the scope ids the router reads.
  beginCase()
  let ed = fresh()
  ed.focusEditor()
  # `find.open-backward` opens a BACKWARD search: the current match is the
  # one before the caret (it opened forward before).
  discard facadeOf(ed).setPosition(js{lineNumber: 6, column: 5})
  discard ed.findCommand("find.open-backward")
  await settle()
  ck ed.find.direction == sdBackward
  ed.findInput.value = cstring"x"
  discard ed.findInput.dispatchEvent(newInputEvent())
  await settle()
  ck ed.find.countText(ed.doc) == "2 of 3", "count `" & ed.find.countText(ed.doc) & "`"
  ck str(ed.findInput.getAttribute(cstring"data-scope-id")) == "find-query"
  ck str(ed.replaceInput.getAttribute(cstring"data-scope-id")) == "replace-query"
  # Enter remembers the query; Escape closes.
  await ctPress("", "Enter")
  await ctPress("", "Escape")
  await settle()
  ck ed.find.memory.history.entries == @["x"]
  # Up in the reopened field gives the remembered query back.
  discard facadeOf(ed).setPosition(js{lineNumber: 1, column: 1})
  discard ed.findCommand("find.open")
  await settle()
  ed.findInput.value = cstring""
  discard ed.findInput.dispatchEvent(newInputEvent())
  ck ed.findCommand("input.history-previous")
  await settle()
  ck str(ed.findInput.value) == "x", "history gave `" & str(ed.findInput.value) & "`"
  ed.closeFindWidget(restore = false)
  # Ctrl+F3: the word at the caret's next occurrence, the widget closed.
  discard facadeOf(ed).setPosition(js{lineNumber: 2, column: 5})
  ck ed.findCommand("find.next-selection-match")
  await settle()
  ck ed.selectedText == "x" and ed.doc.caretLine == 3,
    "Ctrl+F3 selected `" & ed.selectedText & "` on line " & $ed.doc.caretLine
  ck str(ed.root.getAttribute(cstring"data-ct-find")) == "closed"
  # Replace: each one its own undo step; Preserve Case shapes the text.
  discard facadeOf(ed).setPosition(js{lineNumber: 1, column: 1})
  discard ed.findCommand("find.open-replace")
  ed.findInput.value = cstring"MAIN"
  discard ed.findInput.dispatchEvent(newInputEvent())
  ed.replaceInput.value = cstring"entry"
  discard ed.replaceInput.dispatchEvent(newInputEvent())
  ck ed.findCommand("find.toggle-preserve-case")
  ck ed.find.memory.preserveCase
  ck ed.replaceCurrent()
  ck ed.replaceCurrent()
  await settle()
  ck ed.lineText(1) == "def entry():" and ed.lineText(7) == "print(entry())",
    "lines 1, 7: `" & ed.lineText(1) & "` / `" & ed.lineText(7) & "`"
  ed.closeFindWidget(restore = false)
  discard ed.applyKeyName("Ctrl+z")
  ck ed.lineText(1) == "def entry():" and ed.lineText(7) == "print(main())",
    "one undo takes back one replacement"
  discard ed.findCommand("find.toggle-preserve-case")
  endCase("the find widget runs the shared session: backward, Ctrl+F3, replace, history")

proc textModel(text: cstring): JsObject {.importjs: """
  ((t) => ({ getValue: () => t, onDidChangeContent: () => ({ dispose() {} }) }))(#)""".}
  ## THE STAND-IN, AND WHY IT IS NOT A MOCK: Monaco is not loaded in this page,
  ## and the unified diff hands its diff editor two Monaco models it built with
  ## `monaco.editor.createModel`. The shared diff editor reads exactly two
  ## members of a model — `getValue` and `onDidChangeContent` — and this
  ## object has those two, answering the model's own text.

proc caseUnifiedDiff() {.async.} =
  beginCase()
  setHtml("""<div id="host" style="width: 800px; height: 400px; position: relative"></div>""")
  let all = sharedEditors
  for e in all: e.dispose()
  let diff = newSharedDiffEditor(qs("#host"), jsNew(), 14, "monospace", true, "python")
  let before = "a = 1\nb = 2\nc = 3\nd = 4\n"
  let after = "a = 1\nc = 3\nd = 40\nd2 = 5\n"
  let models = jsNew()
  models["original"] = textModel(cstring(before))
  models["modified"] = textModel(cstring(after))
  discard diff.setModel(models)
  await settle()
  ck not isNull(qs(".monaco-diff-editor .monaco-editor.modified-in-monaco-diff-editor"))
  ck not isNull(qs(".monaco-diff-editor .monaco-editor.original-in-monaco-diff-editor"))
  # The removed lines are drawn as zones in the new revision.
  let deleted = qsa(qs(".modified-in-monaco-diff-editor"), ".view-zones .line-delete .view-line")
  var removed: seq[string] = @[]
  for i in 0 ..< num(deleted.length).int: removed.add $textOf(deleted[i])
  ck removed == @["b = 2", "d = 4"], "removed lines " & $removed
  # The added lines carry the insert class.
  ck num(qsa(qs(".modified-in-monaco-diff-editor"), ".view-overlays .cdr.line-insert").length) == 2
  let changes = diff.getLineChanges()
  ck num(changes.length) == 2
  # The view's own decorations go on each side (`createDecorationsCollection`).
  let modified = diff.getModifiedEditor()
  discard modified.createDecorationsCollection(toJs([js{
    range: js{startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 1},
    options: js{isWholeLine: true, className: cstring"ct-diff-line-context"}}]))
  await settle()
  ck not isNull(qs(".modified-in-monaco-diff-editor .view-overlays .ct-diff-line-context"))
  endCase("the unified diff: removed lines as zones, added lines marked, decorations per side")

const DesktopDelivery = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                                    keyProtocol: kpNative)

proc routePresses(user = "") =
  ## The window's pointer listener over the shipped CUA base keymap and, when
  ## given, a user's `keybindings.json` rows: the route a press on a band's
  ## control takes on the desktop (`key_router.installKeyRouter`).
  let router = if user.len == 0: initKeymapRouter(bkCua, DesktopDelivery)
               else: initKeymapRouter(bkCua, DesktopDelivery,
                                      user = parseUserKeymap(user))
  installDomPointerRouting(routerResolver(router,
    SessionFacts(product: pmDebug, replayLoaded: true)))

proc gutterRow(side: cstring; n: int): JsObject =
  qs(cstring("." & $side & "-in-monaco-diff-editor .margin-view-overlays > div[data-line=\"" &
             $n & "\"]"))

proc topOf(e: JsObject): float = num(rectOf(e).top)

proc caseUnifiedDiffRegions() {.async.} =
  ## What the review's and the VCS panel's diff use of Monaco's diff editor
  ## beyond the line diff: collapsed unchanged regions and their boundaries,
  ## word-level marks, coloured removed lines and the old revision aligned
  ## beside the new one.
  beginCase()
  routePresses()
  setHtml("""<div id="host" style="width: 800px; height: 600px; position: relative"></div>""")
  let all = sharedEditors
  for e in all: e.dispose()
  var before, after: seq[string] = @[]
  for i in 1 .. 40:
    before.add "v" & $i & " = " & $i
  after = before
  before[19] = "value = compute(a, b)"
  after[19] = "value = compute(a, c)"
  after.insert("added = 1", 30)
  let opts = js{hideUnchangedRegions: js{enabled: true, contextLineCount: 3,
                                         minimumLineCount: 3, revealLineCount: 10},
                glyphMargin: false, folding: false, lineDecorationsWidth: 0}
  let diff = newSharedDiffEditor(qs("#host"), opts, 14, "monospace", true, "python")
  let models = jsNew()
  models["original"] = textModel(cstring(before.join("\n")))
  models["modified"] = textModel(cstring(after.join("\n")))
  discard diff.setModel(models)
  # Measured at once, as Monaco answers it (the review sizes its value
  # columns from these before any frame is drawn).
  let x5 = num(diff.getModifiedEditor().getOffsetForColumn(1, 11))
  ck x5 > 10.0, "a column is measured before the next frame (" & $x5 & ")"
  await settle()
  await settle()
  let modRoot = qs(".modified-in-monaco-diff-editor")
  # Three runs collapse: lines 1-16 (context below only), 24-27 (between
  # the changes) and new 35-41 (context above only).
  let bands = qsa(modRoot, ".diff-hidden-lines-widget > .diff-hidden-lines")
  ck num(bands.length) == 3, "three collapsed regions (" & $num(bands.length) & ")"
  let regions = diff["_diffModel"].get()["unchangedRegions"].get()
  ck num(regions.length) == 3
  ck num(regions[0]["lineCount"]) == 16 and num(regions[0]["modifiedLineNumber"]) == 1
  ck $textOf(bands[0].querySelector(cstring".center")) == "16 hidden lines",
     "the band says what it hides: " & $textOf(bands[0].querySelector(cstring".center"))
  # The band spans the editor, gutter included (Monaco draws it as an
  # overlay at its zone's place), level with the room its zone holds.
  let band1 = bands[1]
  ck abs(num(rectOf(band1.querySelector(cstring".center")).left) - num(rectOf(modRoot).left)) < 1.0,
     "the band starts at the editor's left edge"
  let holder1 = qsa(modRoot, ".view-zones .ct-diff-band-zone")[1]
  ck abs(num(rectOf(band1.parentNode).top) - num(rectOf(holder1).top)) < 1.0,
     "the band is drawn where its zone is"
  # The band's zone takes its room although the line after it is hidden
  # (`showInHiddenAreas`): the next shown line (28) starts below the band.
  ck abs(topOf(gutterRow("modified", 28)) - (num(rectOf(band1.parentNode).top) + 24.0)) < 1.0,
     "the line after a collapsed region starts below its band"
  ck not isNull(bands[0].querySelector(cstring":scope > .top")) and
     not isNull(bands[0].querySelector(cstring":scope > .bottom[role=button]"))
  ck isNull(qs(".modified-in-monaco-diff-editor .view-line[data-line=\"1\"]")),
     "a hidden line is not drawn"
  ck not isNull(qs(".modified-in-monaco-diff-editor .view-line[data-line=\"17\"]"))
  # Word-level marks: only the changed word, in each revision.
  # As Monaco draws them: rectangles in the overlay layer, one over the
  # changed word, one over the added-only line.
  let ins = qsa(modRoot, ".view-overlays .cdr.char-insert")
  var widths: seq[float] = @[]
  for i in 0 ..< num(ins.length).int: widths.add num(rectOf(ins[i]).width)
  ck widths.len == 2, "the inserted word and the added line are marked: " & $widths
  var narrow = 0
  for w in widths:
    if w > 0.0 and w < 20.0: inc narrow
  ck narrow == 1, "one mark is the width of the inserted word: " & $widths
  let dels = qsa(modRoot, ".view-zones .line-delete .char-delete")
  ck num(dels.length) == 1 and $textOf(dels[0]) == "b",
     "the removed word is marked in the removed line"
  # The removed line coloured by the old revision's tokens.
  let delSpans = qsa(modRoot, ".view-zones .line-delete .view-line span[class^='mtk']")
  var kinds: seq[string] = @[]
  for i in 0 ..< num(delSpans.length).int:
    for c in ($delSpans[i].className.to(cstring)).split(' '):
      # Monaco's numbered token classes (`mtk1`, `mtk5`, …), what the
      # review's checks count
      if c.len > 3 and c.startsWith("mtk") and c[3] in {'0'..'9'} and c notin kinds:
        kinds.add c
  ck kinds.len >= 2, "the removed line has token colours: " & $kinds
  # The old revision is a strip as wide as its numbers: the diff's options
  # turn the glyph, decoration and folding lanes off.
  let stripMargin = qs(".original-in-monaco-diff-editor .margin")
  ck num(rectOf(stripMargin).width) < 40.0,
     "the old revision's gutter is its numbers (" & $num(rectOf(stripMargin).width) & " px)"
  # The old revision beside the new one, row for row: old line 20 (removed)
  # beside its block, old line 21 beside new line 21.
  let delRow = qs(".modified-in-monaco-diff-editor .view-zones .line-delete .view-line")
  ck not isNull(gutterRow("original", 20)) and
     abs(topOf(gutterRow("original", 20)) - topOf(delRow)) < 1.0,
     "the removed line's old number is beside it"
  ck abs(topOf(gutterRow("original", 21)) - topOf(gutterRow("modified", 21))) < 1.0
  ck isNull(gutterRow("original", 1)), "the old revision hides the region too"
  # A control inside a view zone takes a trusted press (the zones lie above
  # the text layer), as a review's call and loop controls need.
  let btnZone = newDivEl()
  btnZone.innerHTML = cstring"<button id='zone-button' style='margin-left: 120px'>next</button>"
  var zonePresses = 0
  discard btnZone.addEventListener(cstring"mousedown", proc(e: JsObject) = inc zonePresses)
  let btnSpec = jsNew()
  btnSpec["afterLineNumber"] = 18
  btnSpec["heightInPx"] = 30
  btnSpec["domNode"] = btnZone
  discard diff.getModifiedEditor().changeViewZones(proc(acc: JsObject) = discard acc.addZone(btnSpec))
  await settle()
  let zb = rectOf(qs("#zone-button"))
  let zbx = num(zb.left) + num(zb.width) / 2
  let zby = num(zb.top) + num(zb.height) / 2
  await ctMouse("move", zbx, zby, "left", 1)
  await ctMouse("down", zbx, zby, "left", 1)
  await ctMouse("up", zbx, zby, "left", 1)
  await settle()
  ck zonePresses == 1, "a button in a view zone takes the press"
  # A block the view adds to the new revision is matched in the old one.
  let zone = jsNew()
  zone["afterLineNumber"] = 22
  zone["heightInPx"] = 50
  zone["domNode"] = newDivEl()
  let modFacade = diff.getModifiedEditor()
  discard modFacade.changeViewZones(proc(acc: JsObject) = discard acc.addZone(zone))
  await settle()
  ck abs(topOf(gutterRow("original", 23)) - topOf(gutterRow("modified", 23))) < 1.0,
     "a view zone has its spacer in the old revision"
  ck abs(topOf(gutterRow("original", 31)) - topOf(gutterRow("modified", 32))) < 1.0,
     "below an added line the rows still line up"
  # A press on the lower handle reveals ten lines; the band says six.
  let bottomHandle = bands[0].querySelector(cstring":scope > .bottom")
  let br = rectOf(bottomHandle)
  let bx = num(br.left) + num(br.width) / 2
  let by = num(br.top) + num(br.height) / 2
  await ctMouse("move", bx, by, "left", 1)
  await ctMouse("down", bx, by, "left", 1)
  await ctMouse("up", bx, by, "left", 1)
  await settle()
  let bands2 = qsa(modRoot, ".diff-hidden-lines")
  ck $textOf(bands2[0].querySelector(cstring".center")) == "6 hidden lines",
     "a press reveals ten lines: " & $textOf(bands2[0].querySelector(cstring".center"))
  let r0 = diff["_diffModel"].get()["unchangedRegions"].get()[0]
  ck num(r0["visibleLineCountBottom"].get()) == 10,
     "the lower end shows ten (" & $num(r0["visibleLineCountTop"].get()) & "/" &
     $num(r0["visibleLineCountBottom"].get()) & ")"
  # A view zone after the last hidden line (6) is shown — the line after it
  # (7) is — where the hidden lines are, above the region's band and line 7,
  # as Monaco shows it.
  let late = newDivEl()
  let lateZone = jsNew()
  lateZone["afterLineNumber"] = 6
  lateZone["heightInPx"] = 30
  lateZone["domNode"] = late
  discard modFacade.changeViewZones(proc(acc: JsObject) = discard acc.addZone(lateZone))
  await settle()
  var lateTop = 0.0
  {.emit: [lateTop, " = parseFloat(", late, ".style.top);"].}
  ck $late.style.display.to(cstring) != "none" and
     abs(lateTop + 30.0 + 24.0 - num(modFacade.getTopForLineNumber(7))) < 1.0,
     "a zone after a hidden line stays, above the band and line 7 (" & $lateTop & ", " &
     $num(modFacade.getTopForLineNumber(7)) & ")"
  # A drag on the upper handle of the middle region, three lines down.
  let topHandle = bands2[1].querySelector(cstring":scope > .top")
  let tr = rectOf(topHandle)
  let tx = num(tr.left) + num(tr.width) / 2
  let ty = num(tr.top) + num(tr.height) / 2
  let lh = float(sharedEditors[^1].lineHeight)   # the new revision's editor
  await ctMouse("move", tx, ty, "left", 1)
  await ctMouse("down", tx, ty, "left", 1)
  await ctMouse("move", tx, ty + lh * 1.5, "left", 1)
  await ctMouse("move", tx, ty + lh * 3.0, "left", 1)
  await ctMouse("up", tx, ty + lh * 3.0, "left", 1)
  await settle()
  let r1 = diff["_diffModel"].get()["unchangedRegions"].get()[1]
  ck num(r1["visibleLineCountTop"].get()) == 3,
     "a drag of three line heights reveals three lines (" &
     $num(r1["visibleLineCountTop"].get()) & ")"
  var sizeChanges = 0
  discard modFacade.onDidContentSizeChange(proc(e: JsObject) = inc sizeChanges)
  # The unfold control shows the whole region: its band goes.
  let unfold = qsa(modRoot, ".diff-hidden-lines")[0].querySelector(cstring".center a[role=button]")
  discard unfold.click()
  await settle()
  ck num(qsa(modRoot, ".diff-hidden-lines").length) == 2, "the unfolded region has no band"
  var stillHidden = false
  for span in sharedEditors[^1].allHidden:
    if span.first <= 15: stillHidden = true
  ck not stillHidden, "lines 1-16 are shown again: " & $sharedEditors[^1].allHidden
  await settle()
  ck sizeChanges > 0, "the content grew, and the editor said so (onDidContentSizeChange)"
  # Tab from the text reaches a zone's controls and then the bands, as from
  # Monaco's text area (first in its overflow guard).
  var tabOrder = false
  let ta = qs(".modified-in-monaco-diff-editor textarea.inputarea")
  let zoneEl = qs(".modified-in-monaco-diff-editor .view-zones")
  let bandEl = qs(".modified-in-monaco-diff-editor .diff-hidden-lines .top")
  {.emit: [tabOrder, " = !!(", ta, ".compareDocumentPosition(", zoneEl, ") & 4) && !!(", zoneEl, ".compareDocumentPosition(", bandEl, ") & 4);"].}
  ck tabOrder, "the text area, then the zones, then the bands, in document order"
  # One scroll position for both revisions.
  discard modFacade.setScrollTop(100)
  await settle()
  ck num(diff.getOriginalEditor().getScrollTop()) == num(modFacade.getScrollTop()),
     "the old revision scrolls with the new one"
  endCase("the unified diff: collapsed regions and their handles, word marks, coloured removed lines, the old revision aligned")

proc centre(e: JsObject): tuple[x, y: float] =
  let r = rectOf(e)
  (num(r.left) + num(r.width) / 2, num(r.top) + num(r.height) / 2)

proc bandsOf(root: JsObject): JsObject =
  qsa(root, ".diff-hidden-lines-widget > .diff-hidden-lines")

proc caseUnifiedDiffBandPresses() {.async.} =
  ## Every press on a collapsed region's band, as a user makes it with the
  ## mouse (trusted input, through the browser's own pipeline) and through
  ## the router (`routePresses`), inside the VCS pane that shows the diff:
  ## the label unfolds on a double click and not on a single one, the
  ## unfold control on its click, a handle's press reveals
  ## `revealLineCount` lines and its drag one line per line height, without
  ## the drag's own click revealing more. Then a user's rows for the label's
  ## double click and the control's click take both presses over, which is
  ## what tells a routed press from a handler the view holds itself.
  beginCase()
  routePresses()
  # The desktop loads the codicon font, which gives the unfold control's
  # icon its box; this page does not, so a rule gives the icon the size the
  # font would, or the control would have no area to press.
  setHtml("""<style>.codicon { display: inline-block; width: 16px; height: 16px; }</style>
    <div data-scope-kind="pane" data-scope-id="vcs">
    <div id="host" style="width: 800px; height: 600px; position: relative"></div></div>""")
  let all = sharedEditors
  for e in all: e.dispose()
  var before, after: seq[string] = @[]
  for i in 1 .. 60:
    before.add "v" & $i & " = " & $i
  after = before
  after[19] = "v20 = 2000"
  after[44] = "v45 = 4500"
  let opts = js{hideUnchangedRegions: js{enabled: true, contextLineCount: 3,
                                         minimumLineCount: 3, revealLineCount: 4},
                glyphMargin: false, folding: false, lineDecorationsWidth: 0}
  proc build(): JsObject =
    result = newSharedDiffEditor(qs("#host"), opts, 14, "monospace", true, "python")
    let models = jsNew()
    models["original"] = textModel(cstring(before.join("\n")))
    models["modified"] = textModel(cstring(after.join("\n")))
    discard result.setModel(models)
  var diff = build()
  await settle()
  await settle()
  let modRoot = qs(".modified-in-monaco-diff-editor")
  proc region(i: int): JsObject = diff["_diffModel"].get()["unchangedRegions"].get()[i]
  # Lines 1-16, 24-41 and 49-60 collapse.
  ck num(bandsOf(modRoot).length) == 3, "three collapsed regions (" &
    $num(bandsOf(modRoot).length) & ")"
  ck num(region(1)["lineCount"]) == 18
  # The last region's upper handle (pressed first, while the band is on
  # screen): its press reveals four lines…
  let lastTop = bandsOf(modRoot)[2].querySelector(cstring":scope > .top")
  var (hx, hy) = centre(lastTop)
  await ctMouse("move", hx, hy, "left", 1)
  await ctMouse("down", hx, hy, "left", 1)
  await ctMouse("up", hx, hy, "left", 1)
  await settle()
  ck num(region(2)["visibleLineCountTop"].get()) == 4,
     "a press on the upper handle reveals revealLineCount lines (" &
     $num(region(2)["visibleLineCountTop"].get()) & ")"
  # …and a drag of two line heights two more, its click nothing.
  (hx, hy) = centre(bandsOf(modRoot)[2].querySelector(cstring":scope > .top"))
  let lh = float(sharedEditors[^1].lineHeight)
  await ctMouse("move", hx, hy, "left", 1)
  await ctMouse("down", hx, hy, "left", 1)
  await ctMouse("move", hx, hy + lh, "left", 1)
  await ctMouse("move", hx, hy + lh * 2.0, "left", 1)
  await ctMouse("up", hx, hy + lh * 2.0, "left", 1)
  await settle()
  ck num(region(2)["visibleLineCountTop"].get()) == 6,
     "a drag of two line heights reveals two lines, and its click no more (" &
     $num(region(2)["visibleLineCountTop"].get()) & ")"
  # A single press on the label does nothing: its reference is its double
  # click's.
  let label1 = bandsOf(modRoot)[1].querySelector(cstring".center span[title]")
  let (lx, ly) = centre(label1)
  await ctMouse("click", lx, ly, "left", 1)
  await settle()
  ck num(bandsOf(modRoot).length) == 3, "a single press on the label unfolds nothing"
  # A double click on the label shows the whole region, as Monaco's does.
  await ctMouse("click", lx, ly, "left", 2)
  await settle()
  ck num(bandsOf(modRoot).length) == 2, "a double click on the label unfolds its region (" &
    $num(bandsOf(modRoot).length) & " bands)"
  ck not isNull(qs(".modified-in-monaco-diff-editor .view-line[data-line=\"30\"]")),
     "line 30, in the middle region, is drawn again"
  # The unfold control, pressed with the mouse, shows the first region.
  let unfold0 = bandsOf(modRoot)[0].querySelector(cstring".center a[role=button]")
  let (ux, uy) = centre(unfold0)
  await ctMouse("move", ux, uy, "left", 1)
  await ctMouse("down", ux, uy, "left", 1)
  await ctMouse("up", ux, uy, "left", 1)
  await settle()
  ck num(bandsOf(modRoot).length) == 1, "the unfold control unfolds its region"
  ck not isNull(qs(".modified-in-monaco-diff-editor .view-line[data-line=\"1\"]")),
     "line 1 is drawn again"
  # CONTROL: a user's rows for the presses take them over (`debugger.continue`
  # has no procedure on these elements, so nothing runs): the label and the
  # control are pressed through the router, not by handlers of their own.
  routePresses("""[
    { "key": "doubleclick", "command": "debugger.continue",
      "when": "paneKind == vcs && elementKind == button" },
    { "key": "click", "command": "debugger.continue",
      "when": "paneKind == vcs && elementKind == button" } ]""")
  diff.dispose()
  diff = build()
  await settle()
  await settle()
  let modRoot2 = qs(".modified-in-monaco-diff-editor")
  ck num(bandsOf(modRoot2).length) == 3
  let (mx, my) = centre(bandsOf(modRoot2)[1].querySelector(cstring".center span[title]"))
  await ctMouse("click", mx, my, "left", 2)
  let (vx, vy) = centre(bandsOf(modRoot2)[0].querySelector(cstring".center a[role=button]"))
  await ctMouse("click", vx, vy, "left", 1)
  await settle()
  ck num(bandsOf(modRoot2).length) == 3,
     "a user's rows take the label's double click and the control's click (" &
     $num(bandsOf(modRoot2).length) & " bands)"
  routePresses()
  endCase("the unified diff's band: its presses are routed, as Monaco's act")

proc caseNimColours() {.async.} =
  ## Nim, which Monaco colours with the desktop's own Monarch definition
  ## (`languages/nimLanguage.js`), is coloured with the same definition here:
  ## a Nim file — the unified diff of a Nim commit among them — is not plain.
  beginCase()
  setHtml("""<div id="host" style="width: 800px; height: 200px; position: relative"></div>""")
  let live = sharedEditors
  for ed in live: ed.dispose()
  let ed = newSharedEditor(qs("#host"),
    "proc main(x: int): string =\n  let y = \"hello\" # note\n  result = $x & y\n",
    "", "nim", true, 14, "monospace", true, jsNew())
  ed.render()
  await settle()
  var kinds: seq[string] = @[]
  let spans = qsa(ed.root, ".view-lines .view-line span span")
  for i in 0 ..< num(spans.length).int:
    for c in ($spans[i].className.to(cstring)).split(' '):
      if c.len > 3 and c.startsWith("mtk") and c[3] in {'0'..'9'} and c notin kinds:
        kinds.add c
  ck kinds.len >= 4, "a Nim file in several token colours: " & $kinds
  endCase("Nim is coloured by the desktop's own Monarch definition")

proc caseEditorSurfaces() {.async.} =
  ## Every editor surface of the desktop other than the source editor and the
  ## diff — a macro expansion, a low-level view and its inline editors, the
  ## tracepoint editor, the Agent Workspace's editor — is made by
  ## `editor_surface.createEditorSurface`: with the setting on, the shared
  ## editor behind Monaco's API, from Monaco's creation options.
  beginCase()
  setHtml("""<div id="host" style="width: 600px; height: 200px; position: relative"></div>""")
  let live = sharedEditors
  for ed in live: ed.dispose()
  let config = cast[Config](js{sharedEditor: true})
  let f = createEditorSurface(qs("#host"), js{value: cstring("log(x)\nlog(y)"),
    language: cstring"python", readOnly: false, theme: cstring"codetracerDark",
    lineNumbers: cstring"on"}, config, "", 14, "monospace", true)
  await settle()
  ck not isNull(qs("#host .monaco-editor[data-ct-shared-editor]")),
     "the surface is the shared editor"
  ck $f.getValue().to(cstring) == "log(x)\nlog(y)", "made with the options' value"
  ck not sharedEditors[^1].readOnly, "and their read-only flag"
  ck sharedEditors[^1].languageId == "python"
  # Monaco's `lineNumbers: "on"` (a string, not a function) numbers the lines.
  ck $textOf(qs("#host .margin-view-overlays .line-numbers")) == "1",
     "a string `lineNumbers` numbers the lines"
  endCase("every other editor surface is the shared editor under the setting")

proc caseNestedEditorKeepsItsPress() {.async.} =
  ## A shared editor placed in a zone of another (the tracepoint editor's
  ## expression field under its source line) takes a click on it, and keeps
  ## the focus: the press bubbles on to the outer editor, which used to
  ## hit-test it as its own text and take the focus back, so the field could
  ## not be clicked into and what was typed next went to the source editor.
  beginCase()
  let outer = fresh()
  let zone = newDivEl()
  zone.style.height = cstring"60px"
  let field = newDivEl()
  field.style.width = cstring"300px"
  field.style.height = cstring"40px"
  field.style.position = cstring"relative"
  discard zone.appendChild(field)
  discard facadeOf(outer).changeViewZones(proc(acc: JsObject) =
    discard acc.addZone(js{afterLineNumber: 2, heightInPx: 60, domNode: zone}))
  await settle()
  let config = cast[Config](js{sharedEditor: true})
  discard createEditorSurface(field, js{value: cstring"log(x)",
    language: cstring"python", readOnly: false, theme: cstring"codetracerDark",
    lineNumbers: cstring"on"}, config, "", 14, "monospace", true,
    embeddedField = true)
  await settle()
  let inner = sharedEditors[^1]
  ck inner != outer and field.contains(inner.root).to(bool),
    "the field is a second shared editor inside the zone"
  # The click a user makes into the field: on its text, then past it.
  let r = rectOf(inner.root.querySelector(cstring".lines-content"))
  let y = num(r.top) + float(inner.lineHeight) / 2
  await ctMouse("click", num(r.left) + inner.xOfByteCol(1, 2), y, "left", 1)
  await settle()
  ck inner.hasTextFocus, "a click on the field's text focuses the field"
  ck not outer.hasTextFocus, "and leaves the source editor unfocused"
  await ctMouse("click", num(r.left) + inner.xOfByteCol(1, 6) + 40.0, y, "left", 1)
  await settle()
  ck inner.hasTextFocus and not outer.hasTextFocus,
    "a click past the field's text keeps the focus in the field"
  # A click on the outer editor's own text still focuses it (line 4: the
  # field has a line 1 of its own, which `pointOf` would find first).
  let p = outer.pointOf(4, 2)
  await ctMouse("click", p.x, p.y, "left", 1)
  await settle()
  ck outer.hasTextFocus and not inner.hasTextFocus,
    "a click on the source editor's text focuses the source editor"
  endCase("a click into an editor nested in another's zone is the nested editor's")

proc caseBracketsAndWheel() {.async.} =
  beginCase()
  var lines: seq[string] = @[]
  for i in 1 .. 300: lines.add "value_" & $i & " = (" & $i & ")"
  let ed = fresh(lines.join("\n"))
  discard facadeOf(ed).setPosition(js{lineNumber: 1, column: 12})
  await settle()
  ck num(qsa(ed.root, ".bracket-match").length) == 2, "the bracket and its partner"
  let before = ed.scrollTop
  let r = rectOf(ed.root)
  await ctMouse("move", num(r.left) + 200, num(r.top) + 100, "left", 1)
  await ctMouse("wheel", 0, 300, "left", 1)
  await settle()
  ck ed.scrollTop > before, "the wheel scrolled (" & $ed.scrollTop & ")"
  ck isNull(viewLine(1)), "line 1 scrolled out of the drawn window"
  endCase("bracket matching at the caret, and the wheel scrolls")

proc caseScrollRangeAndViewState() {.async.} =
  beginCase()
  # Monaco's scroll range: with `scrollBeyondLastLine` (its default, the
  # desktop's source editors') a line near the end is centred, the last
  # line able to reach the top; without it the view stops at the last line.
  var lines: seq[string] = @[]
  for i in 1 .. 60: lines.add "row_" & $i
  let ed = fresh(lines.join("\n"))
  let f = facadeOf(ed)
  discard f.revealLineInCenter(55)
  await settle()
  let vh = ed.height
  let lh = ed.lineHeight
  # Monaco centres the box sticky scroll's five lines pad on either side
  # (see `caseRevealsAsMonaco`), so the line's TOP is at the view's middle.
  ck ed.scrollTop == int(float(ed.topForLine(55)) - float(vh) / 2.0),
    "line 55 centred past the last screenful (" & $ed.scrollTop & ")"
  ck num(f.getScrollHeight()) == float(60 * lh - lh + vh), "Monaco's scroll height"
  ed.options[cstring"scrollBeyondLastLine"] = false
  discard f.setScrollTop(100_000)
  await settle()
  ck ed.scrollTop == 60 * lh - vh, "without it, the last line stops at the bottom"
  # The view state Monaco gives back on a re-mount (a mode switch): every
  # cursor's selection, with its direction.
  discard f.setSelections(toJs(@[
    js{startLineNumber: 2, startColumn: 1, endLineNumber: 2, endColumn: 4},
    js{startLineNumber: 5, startColumn: 1, endLineNumber: 5, endColumn: 3}]))
  let state = f.saveViewState()
  discard f.setPosition(js{lineNumber: 9, column: 1})
  discard f.restoreViewState(state)
  let sels = f.getSelections()
  ck num(sels.length) == 2, "both selections back"
  ck str(f.getModel().getValueInRange(sels[0])) == "row" and
     str(f.getModel().getValueInRange(sels[1])) == "ro", "with their text"
  endCase("Monaco's scroll range, and the view state carries every selection")


proc throwingListener(): JsObject {.importjs:
  "(() => { throw new Error('a listener that throws'); })@".}
proc countingListener(box: JsObject): JsObject {.importjs:
  "((box) => () => { box.calls += 1; })(#)".}

proc caseContentHeightAsMonaco() {.async.} =
  beginCase()
  # The content height Monaco 0.54 reports and scrolls by
  # (`ViewLayout._getContentHeight`): the lines and zones, then — with
  # `scrollBeyondLastLine` — the view less a line below the last one, or —
  # without it — the horizontal scrollbar while it shows, which is while the
  # widest line DRAWN so far (`ViewLines._maxLineWidth`, which only grows),
  # `scrollBeyondLastColumn` characters (4) and the vertical scrollbar (14 px)
  # are wider than the text area. The scrollbar is 12 px
  # (`horizontalScrollbarSize`). The desktop's source editors turn
  # `scrollBeyondLastLine` off, so a jump to a stop near the end of a file
  # with a long line rests where Monaco's does only with this term.
  var lines: seq[string] = @[]
  for i in 1 .. 100: lines.add "row_" & $i
  lines[0] = "wide_" & repeat('x', 400)
  let ed = fresh(lines.join("\n"))
  let f = facadeOf(ed)
  let vh = ed.height
  let lh = ed.lineHeight
  ck num(f.getContentHeight()) == float(100 * lh + vh - lh),
    "scrollBeyondLastLine: the lines and the view less a line"
  ed.options[cstring"scrollBeyondLastLine"] = false
  ed.render()
  await settle()
  ck num(f.getContentHeight()) == float(100 * lh + 12),
    "a drawn line wider than the view: the horizontal scrollbar below the last line"
  discard f.setScrollTop(100_000)
  await settle()
  ck ed.scrollTop == 100 * lh + 12 - vh,
    "the last line stops above the scrollbar (" & $ed.scrollTop & ")"
  ck num(f.getContentHeight()) == float(100 * lh + 12),
    "the wide line scrolled away still counts: the widest drawn line only grows"
  ed.options[cstring"scrollbar"] = js{horizontal: cstring"hidden"}
  ed.render()
  ck num(f.getContentHeight()) == float(100 * lh), "a hidden horizontal scrollbar adds nothing"
  ed.options[cstring"scrollbar"] = js{ignoreHorizontalScrollbarInContentHeight: true}
  ed.render()
  ck num(f.getContentHeight()) == float(100 * lh),
    "ignoreHorizontalScrollbarInContentHeight adds nothing"
  var short: seq[string] = @[]
  for i in 1 .. 100: short.add "row_" & $i
  let narrow = fresh(short.join("\n"))
  narrow.options[cstring"scrollBeyondLastLine"] = false
  narrow.render()
  await settle()
  ck num(facadeOf(narrow).getContentHeight()) == float(100 * lh),
    "no line wider than the view: no scrollbar, the lines alone"
  # A listener that throws, as Monaco's `Emitter._deliver` handles it: the
  # code that fired the event goes on, so do the listeners after it, and the
  # error goes to the unexpected-error handler (`onUnexpectedError`).
  let box = js{calls: 0, errors: 0}
  setUnexpectedErrorHandler(proc(e: JsObject) =
    box["errors"] = num(box["errors"]) + 1.0)
  discard facadeOf(narrow).onDidScrollChange(throwingListener())
  discard facadeOf(narrow).onDidScrollChange(countingListener(box))
  var returned = false
  discard facadeOf(narrow).setScrollTop(5 * lh)
  returned = true
  ck returned and narrow.scrollTop == 5 * lh, "the scroll that fired the event completes"
  ck num(box.calls) >= 1.0, "the listener after the throwing one is called"
  ck num(box.errors) >= 1.0, "the listener's error goes to the unexpected-error handler"
  setUnexpectedErrorHandler(nil)
  endCase("the content height and listener errors are Monaco's")

proc watchWheel(root: JsObject): JsObject {.importjs: """
  ((root) => { const box = { wheelDeltaX: 0 };
    root.addEventListener('wheel', (e) => { box.wheelDeltaX = e.wheelDeltaX; }, true);
    return box; })(#)""".}
  ## The legacy `wheelDeltaX` of the last wheel event `root` received.

proc caseHorizontalRangeAsMonaco() {.async.} =
  beginCase()
  # Monaco's horizontal range (`ViewLayout._computeContentWidth`): the widest
  # line drawn, `scrollBeyondLastColumn` characters more (4 by default) and
  # the vertical scrollbar (14 px), less the text area. The flow raises
  # `scrollBeyondLastColumn` to the width of the values it draws past the
  # ends of the lines, and a value past a long line was out of reach while
  # the shared editor stopped two characters after the line
  # (scratchpad/flow-value-on-a-long-line-scrolled-into-view).
  var lines: seq[string] = @[]
  for i in 1 .. 20: lines.add "row_" & $i
  lines[11] = "fn_" & repeat('x', 157)
  let ed = fresh(lines.join("\n"))
  let f = facadeOf(ed)
  await settle()
  let lineW = ceil(160.0 * ed.charWidth)
  let view = ed.width - ed.contentLeftPx - ScrollbarPx
  discard f.setScrollLeft(100_000)
  await settle()
  ck ed.scrollLeft == int(lineW + 4.0 * ed.charWidth + float(ScrollbarPx)) - view,
    "the default: four columns past the widest line (" & $ed.scrollLeft & ")"
  ed.options[cstring"scrollBeyondLastColumn"] = 40
  ed.render()
  discard f.setScrollLeft(100_000)
  await settle()
  ck ed.scrollLeft == int(lineW + 40.0 * ed.charWidth + float(ScrollbarPx)) - view,
    "scrollBeyondLastColumn 40: forty columns past it (" & $ed.scrollLeft & ")"
  ck float(ed.scrollLeft + view) >= lineW + 30.0 * ed.charWidth,
    "a value drawn thirty columns past the line's end can be scrolled into view"
  # A wheel notch moves the view as far as Monaco moves it
  # (`StandardWheelEvent` over `ScrollableElement._onMouseWheel`): the
  # event's `wheelDeltaX` over 120, times 50 pixels. The editor once moved
  # by the raw pixel delta, twice Monaco's step, and a scenario's wheel
  # steps measured on Monaco overshot here (flow/eye-icon-dual).
  discard f.setScrollLeft(0)
  await settle()
  let seen = watchWheel(ed.root)
  let r = rectOf(ed.root)
  await ctMouse("move", num(r.left) + 200, num(r.top) + 100, "left", 1)
  await ctMouse("wheel", 100, 0, "left", 1)
  await settle()
  let wheelLines = num(seen["wheelDeltaX"]) / 120.0
  let monacoStep = -(if wheelLines * 50.0 < 0: int(floor(wheelLines * 50.0))
                     else: int(ceil(wheelLines * 50.0)))
  ck monacoStep > 0 and ed.scrollLeft == monacoStep,
    "a 100 px wheel notch moves Monaco's " & $monacoStep & " px (" & $ed.scrollLeft & ")"
  endCase("the horizontal range is Monaco's, scrollBeyondLastColumn included")


proc spyLayoutReads(log: JsObject; ed: JsObject) {.importjs: """((log, ed) => {
    log.restore = [];
    for (const [proto, name] of [[Element.prototype, 'getBoundingClientRect'],
                                 [Element.prototype, 'getClientRects'],
                                 [Range.prototype, 'getBoundingClientRect'],
                                 [Range.prototype, 'getClientRects']]) {
      const orig = proto[name];
      proto[name] = function(...a) { log.phases.push(String(ed.renderPhase)); return orig.apply(this, a); };
      log.restore.push(() => { proto[name] = orig; });
    }
  })(#, #)""".}
proc unspyLayoutReads(log: JsObject) {.importjs: "#.restore.forEach((f) => f())".}
proc phasesWith(log: JsObject; phase: cstring): int {.importjs:
  "#.phases.filter((p) => p === #).length".}

proc caseJumpLaysOutOnce() {.async.} =
  beginCase()
  # A jump's frame lays the view out once: `render` writes the lines, reads
  # every x it needs (the caret's, for the text area, among them) and then
  # writes what it measured. A layout read after that last write (the text
  # area's x, read in `updateTextarea`, did this) makes the browser lay the
  # whole new viewport out again inside the frame: ~200 ms of a jump's
  # mount on a loaded host. Counted, not timed: every layout read in the
  # frame is logged with the render phase it happened in. The lines start
  # with a tab, so their columns are measured (an ASCII line in a monospace
  # font is placed by cells, with no layout read to count).
  var lines: seq[string] = @[]
  for i in 1 .. 400: lines.add "\tvalue_" & $i & " = compute(" & $i & ")"
  let ed = fresh(lines.join("\n"))
  let f = facadeOf(ed)
  await settle()
  discard f.setPosition(js{lineNumber: 1, column: 1})
  await settle()
  let log = js{phases: newJsArray()}
  spyLayoutReads(log, toJs(ed))
  discard f.setPosition(js{lineNumber: 300, column: 9})
  discard f.revealLineInCenter(300)
  ed.render()
  unspyLayoutReads(log)
  echo "    jump: layout reads by phase: read " & $phasesWith(log, "read") &
    ", write-measured " & $phasesWith(log, "write-measured") &
    ", write " & $phasesWith(log, "write")
  ck phasesWith(log, "read") >= 1, "the read phase measured the caret's line"
  ck phasesWith(log, "write-measured") == 0,
    "no layout read after the frame's last write"
  ck phasesWith(log, "write") == 0, "no layout read while the lines are written"
  ck ed.textarea.style.top.to(cstring) != cstring"" and
     ed.textarea.style.left.to(cstring) != cstring"",
    "the text area still sits at the caret"
  endCase("a jump's frame reads the layout once, between its writes")


proc monacoTokenizeJs(text, language: cstring): JsObject {.importjs:
  "globalThis.monaco.editor.tokenize(#, #)".}
proc stubMonacoLanguages(ids: JsObject) {.importjs: """((ids) => {
    globalThis.monaco.languages = { getLanguages: () => ids.map((id) => ({ id })) };
  })(#)""".}
proc unstubMonacoLanguages() {.importjs: "(delete globalThis.monaco.languages)".}

proc caseTokenizeAndLanguageAsMonaco() {.async.} =
  beginCase()
  # The page's `monaco.editor.tokenize(text, languageId)` answers from the
  # tokenizer the shared editors colour with: per line `{offset, type,
  # language}`, Monaco's scope names, the state carried across lines, and no
  # token for an empty line. Monaco's own answers only once it has loaded the
  # language, which a page of shared editors never makes it do, so a capture
  # reading it would read nothing. A model made in a language no language
  # registered reports Monaco's `plaintext`.
  discard fresh("x = 1")
  let lines = monacoTokenizeJs(cstring("# note\n\nname = 'quoted'"), cstring"python")
  ck num(lines.length) == 3.0, "one entry per line"
  let first = lines[0]
  ck num(first.length) >= 1.0 and str(first[0]["type"]).startsWith("comment") and
     str(first[0]["type"]).endsWith(".python"), "a comment line is Monaco's comment.python"
  ck num(lines[1].length) == 0.0, "an empty line has no token"
  var strings = 0
  for i in 0 ..< int(num(lines[2].length)):
    if str(lines[2][i]["type"]).startsWith("string"): inc strings
  ck strings >= 1 and num(lines[2][0]["offset"]) == 0.0, "the string is a string token, offsets from 0"
  stubMonacoLanguages(toJs(@[cstring"python", cstring"plaintext"]))
  let plain = fresh("a = b")
  plain.languageId = "nosuchlanguage"
  ck str(facadeOf(plain).getModel().getLanguageId()) == "plaintext",
    "an unregistered language is plaintext"
  plain.languageId = "python"
  ck str(facadeOf(plain).getModel().getLanguageId()) == "python", "a registered one is kept"
  unstubMonacoLanguages()
  endCase("Monaco's tokenizer and language id answer from the shared editor")


proc pressAt(x, y: float; button: int): JsObject {.importjs: """((x, y, button) => {
    const e = document.elementFromPoint(x, y);
    if (e) e.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, cancelable: true,
      clientX: x, clientY: y, button }));
    return e;
  })(#, #, #)""".}
proc closestOf(e: JsObject; sel: cstring): JsObject {.importjs: "(#.closest(#))".}
proc pressRecorder(box: JsObject): JsObject {.importjs: """((box) => (e) => {
    box.presses.push({ type: e.target.type, hasPosition: e.target.position != null });
  })(#)""".}

proc caseFindWidgetAsMonaco() {.async.} =
  beginCase()
  # Monaco's find widget sits in the editor's top right corner, two vertical
  # scrollbars' width in from the right edge, 419 px wide, and never
  # closer than 15 px to the editor's left edge. A press anywhere on it,
  # its left edge included, is the widget's: the editor's mouse-down
  # listeners see an overlay widget (target type 12) with no position. A
  # widget as wide as its contents reached past a narrow editor's left edge,
  # and a press there landed on whatever lay beside the editor.
  let ed = fresh()
  ed.focusEditor()
  discard ed.findCommand("find.open")
  await settle()
  let w = rectOf(ed.findWidget)
  let root = rectOf(ed.root)
  ck abs(num(w.width) - 419.0) <= 1.0, "419 px wide (" & $num(w.width) & ")"
  ck abs((num(root.right) - num(w.right)) - float(2 * ScrollbarPx)) <= 1.0,
    "two scrollbars' width in from the right edge (" & $(num(root.right) - num(w.right)) & ")"
  ck num(w.left) >= num(root.left) + 15.0, "inside the editor"
  let box = js{presses: newJsArray()}
  discard facadeOf(ed).onMouseDown(pressRecorder(box))
  let hit = pressAt(num(w.left) + 4.0, num(w.top) + num(w.height) / 2.0, 2)
  ck not isNull(hit) and not isNull(closestOf(hit, cstring".find-widget")),
    "a press at its left edge lands on the widget"
  ck num(box.presses.length) >= 1.0 and num(box.presses[0]["type"]) == 12.0 and
     not box.presses[0]["hasPosition"].to(bool),
    "the editor's mouse-down listeners see an overlay widget with no position"
  discard facadeOf(ed).layout(js{width: 300, height: 400})
  await settle()
  ck num(rectOf(ed.findWidget).width) <= float(300 - 2 * ScrollbarPx - 15) + 1.0,
    "a narrow editor narrows it: never closer than 15 px to the left edge"
  discard ed.findCommand("find.close")
  endCase("the find widget is where and as wide as Monaco's")

proc caseRevealsAsMonaco() {.async.} =
  beginCase()
  # The editor API's reveals put the view where Monaco 0.54's
  # `ViewLines._computeScrollTopToRevealRange` puts it, for a reveal from the
  # API (source `api`): the revealed lines are a box padded by `context`
  # lines above and `context - 1` below (`Simple` one more below), where
  # `context = min(viewport lines / 2, max(cursorSurroundingLines,
  # stickyScroll.enabled ? stickyScroll.maxLineCount : 0))` — five, with
  # Monaco's defaults, which the desktop's editors keep. A centred reveal
  # puts the padded box's middle at the view's middle; an
  # `…IfOutsideViewport` one moves the view unless the whole padded box is in
  # it; the scroll top is truncated to whole pixels. The expectations below
  # are that rule, worked by hand for each reveal.
  var lines: seq[string] = @[]
  for i in 1 .. 100: lines.add "row_" & $i
  let ed = fresh(lines.join("\n"))
  let f = facadeOf(ed)
  let vh = ed.height
  let lh = ed.lineHeight
  echo "    reveals: view " & $vh & " px, line height " & $lh & " px"
  ck vh div lh >= 12, "the view holds more than the padded box"
  # The last fully drawn line: inside the view, but its padded box is not,
  # so Monaco centres it — the stop the differential's
  # `dimming-marks-only-untaken-branches` makes.
  let edge = vh div lh
  discard f.setScrollTop(0)
  discard f.revealLineInCenterIfOutsideViewport(edge)
  await settle()
  echo "    reveals: line " & $edge & " centred at scroll top " & $ed.scrollTop
  ck ed.scrollTop == int(float((edge - 1) * lh) - float(vh) / 2.0),
    "the last fully drawn line, inside the last five lines, is centred"
  # A line whose padded box is inside the view stays where it is.
  discard f.setScrollTop(0)
  discard f.revealLineInCenterIfOutsideViewport(7)
  await settle()
  ck ed.scrollTop == 0, "line 7 is far enough inside: no scroll"
  # Centred: the line's top at the middle of the view.
  discard f.revealLineInCenter(50)
  await settle()
  ck ed.scrollTop == int(float(49 * lh) - float(vh) / 2.0),
    "line 50's top at the view's middle"
  # Simple, from the top: the box's bottom (the line, four lines of padding
  # and one more) at the view's bottom.
  discard f.setScrollTop(0)
  discard f.revealLine(60)
  await settle()
  ck ed.scrollTop == 60 * lh + 5 * lh - vh,
    "line 60 revealed with five lines below it"
  # Near the top: a gap of max(5 lines, 20% of the view) above the box.
  discard f.setScrollTop(0)
  discard f.revealLineNearTop(70)
  await settle()
  let gap = max(5.0 * float(lh), float(vh) * 0.2)
  ck ed.scrollTop == int(float(69 * lh - 5 * lh) - gap),
    "line 70 near the top"
  # Without sticky scroll (and no surrounding lines) there is no padding:
  # the line's MIDDLE is centred.
  ed.options[cstring"stickyScroll"] = js{enabled: false}
  discard f.revealLineInCenter(50)
  await settle()
  ck ed.scrollTop == int(float(49 * lh) + float(lh) / 2.0 - float(vh) / 2.0),
    "without sticky scroll, line 50's middle at the view's middle"
  endCase("the API's reveals scroll as Monaco's do")

proc caseTextareaWritesOnlyChanges() {.async.} =
  beginCase()
  # The hidden text area (the caret's line, for screen readers and the IME)
  # is written only when what it shows changed: a frame that moves nothing
  # writes nothing, and a keystroke writes the new line.
  let ed = fresh("alpha\nbeta\ngamma")
  ed.focusEditor()
  discard facadeOf(ed).setPosition(js{lineNumber: 2, column: 3})
  ed.render()
  let before = ed.textareaWrites
  ed.render()
  ed.render()
  ck ed.textareaWrites == before, "two unchanged frames wrote the text area " &
    $(ed.textareaWrites - before) & " times"
  discard ed.applyKeyName("x")
  ed.render()
  ck ed.textareaWrites > before, "a keystroke wrote the text area"
  ck $ed.textarea.value.to(cstring) == "bexta", "the text area holds the typed line: " &
    $ed.textarea.value.to(cstring)
  endCase("the text area is written only when what it shows changed")

proc caseAsciiColumnsWithoutLayout() {.async.} =
  beginCase()
  # In a monospace font a printable-ASCII line's columns are cells, so a
  # keystroke's frame places the caret without measuring the line in the
  # browser; a line with a tab or a wide glyph is still measured.
  let ed = fresh("alpha beta\ngamma delta\n\tx = 1")
  ed.focusEditor()
  discard facadeOf(ed).setPosition(js{lineNumber: 1, column: 7})
  ed.render()
  ck ed.monospace, "the suite's editor font is monospace"
  let before = ed.domMeasures
  discard ed.applyKeyName("z")
  ed.render()
  ck ed.domMeasures == before, "a keystroke on an ASCII line measured " &
    $(ed.domMeasures - before) & " columns in the browser"
  let cells = ed.xOfByteCol(1, 7)
  ck abs(cells - 7.0 * ed.charWidth) < 0.01, "column 7 is 7 cells: " & $cells
  let measured = before + 0
  discard ed.xOfByteCol(3, 2)
  ck ed.domMeasures > measured, "a line with a tab is measured"
  endCase("an ASCII line's columns are placed without measuring it")

proc showHost() {.importjs: "(document.getElementById('host').style.display = 'block')@".}

proc caseHiddenPaneMeasuresWhenShown() {.async.} =
  beginCase()
  # An editor made in a hidden pane (the desktop opens a file's editor
  # before its pane is shown) reads no font: its cell is measured when it
  # is first drawn shown, so its columns are cells there too.
  setHtml("""<div id="host" style="display: none; width: 800px; height: 400px; position: relative"></div>""")
  let live = sharedEditors
  for ed in live: ed.dispose()
  installMonacoGlobals()
  let ed = newSharedEditor(qs("#host"), "alpha beta\ngamma", "/src/main.py", "python",
                           false, 14, "monospace", true, jsNew(), bkCua)
  ck not ed.monospace, "a hidden editor has not measured its font"
  showHost()
  ed.render()
  ck ed.monospace, "drawn shown, the editor measured a monospace font"
  ck ed.charWidth > 5.0, "and its cell (" & $ed.charWidth & " px)"
  endCase("an editor made hidden measures its font when first drawn shown")

proc caseKeystrokeKeepsOtherLines() {.async.} =
  beginCase()
  # A keystroke re-draws the line it changed and keeps every other line's
  # node and margin row (`render`'s `drawnLines` / `drawnGutter`), so the
  # browser lays out one line, not the viewport. Node IDENTITY is the
  # observable: a row rebuilt from the same inputs is a different element.
  var src: seq[string]
  for i in 1 .. 30: src.add "    value_" & $i & " = compute(" & $i & ")"
  let ed = fresh(src.join("\n"))
  ed.focusEditor()
  discard facadeOf(ed).setPosition(js{lineNumber: 5, column: 5})
  ed.render()
  proc gutterRow(n: int): JsObject =
    ed.root.querySelector(cstring(".margin-view-overlays > div[data-line=\"" & $n & "\"]"))
  var lineNodes, rowNodes: seq[JsObject]
  for n in 1 .. 20:
    lineNodes.add viewLine(n)
    rowNodes.add gutterRow(n)
  discard ed.applyKeyName("x")
  ed.render()
  var keptLines, keptRows = 0
  for n in 1 .. 20:
    if n == 5: continue
    if viewLine(n) == lineNodes[n - 1]: inc keptLines
    if gutterRow(n) == rowNodes[n - 1]: inc keptRows
  ck keptLines == 19, "lines kept: " & $keptLines & " of 19"
  ck keptRows == 19, "margin rows kept: " & $keptRows & " of 19"
  ck viewLine(5) != lineNodes[4], "the typed line was drawn again"
  ck ($textOf(viewLine(5))).contains("x"), "the typed line shows the key"
  endCase("a keystroke re-draws the line it changed and keeps the others")

proc caseFarLinesTokenizeOnce() {.async.} =
  beginCase()
  # Lines the background tokenizer has not reached are drawn from the
  # nearest state; their tokens are kept with the text and state they were
  # made from, so drawing the same view again tokenizes nothing.
  var src: seq[string]
  for i in 1 .. 20_000: src.add "    let value_" & $i & " = compute(" & $i & ", other) # sum"
  let ed = fresh(src.join("\n"))
  discard facadeOf(ed).revealLineInCenter(19_000)
  ed.render()
  let first = ed.farLinesTokenized
  # The state a far line starts from is the tokenizer's frontier; on a host
  # too loaded to tokenize a single line in a frame's budget it is still
  # the empty start state, and it becomes the lexer's root state once the
  # first line is done, which tokenizes the view once more. Draw until the
  # frontier has moved, then count.
  for _ in 1 .. 20:
    let was = ed.farLinesTokenized
    ed.render()
    if ed.farLinesTokenized == was: break
  let settled = ed.farLinesTokenized
  ed.render()
  ed.render()
  let again = ed.farLinesTokenized - settled
  ck first > 0, "the first frame tokenized the far lines it drew (" & $first & ")"
  ck again == 0, "drawing the same view twice more tokenized " & $again & " lines"
  endCase("lines past the tokenizer are tokenized once, not on every frame")

proc caseFarViewFrameDoesNotTokenizeAhead() {.async.} =
  beginCase()
  # A frame whose view is far past the tokenizer's cache does not tokenize
  # ahead in the frame (it cannot reach the view in one frame's budget);
  # the background tokenizer catches up between frames. The budget is set
  # long, so the case does not depend on how much of it the frame's other
  # work leaves on this host.
  var src: seq[string]
  for i in 1 .. 40_000: src.add "    let value_" & $i & " = compute(" & $i & ", other) # sum"
  let ed = fresh(src.join("\n"))
  discard facadeOf(ed).revealLineInCenter(39_000)
  ed.render()
  ed.tokenBudgetMs = 2_000.0
  let frontier = ed.tokenizerFrontier
  ed.render()
  ed.render()
  ck ed.tokenizerFrontier == frontier, "two frames of a far view moved the tokenizer from " &
    $frontier & " to " & $ed.tokenizerFrontier & " lines"
  # The background tokenizer still runs.
  for _ in 1 .. 50:
    if ed.tokenizerFrontier > frontier: break
    await settle()
  ck ed.tokenizerFrontier > frontier, "the background tokenizer moved on (" &
    $ed.tokenizerFrontier & " lines)"
  endCase("a frame of a far view leaves tokenizing ahead to the background")

proc caseHugeFile() {.async.} =
  beginCase()
  # 200,000 lines (PLAT-24's corpus size): the editor opens it, draws only
  # the viewport, and a keystroke costs what the edit touches, not what the
  # document holds.
  #
  # STRUCTURE FIRST. A keystroke re-tokenizes the lines it changed and keeps
  # the tokenizer's cache below them (`tokenizedLines` moves by the line it
  # added rather than back to the edit), re-wraps the lines it touched
  # (`wrap.linesRewrapped`) and re-derives the bytes of the edit, not the
  # document (`operations.derivationSpanBytes`). These are counts, so they
  # hold at any host load.
  #
  # THEN TIME, AS A RATIO. A keystroke at 200,000 lines is held to at most
  # `HugeKeyRatio` times one at 1,000 lines, both the best of several takes
  # in the same run, so a loaded host slows both: what remains of the
  # document's size in a keystroke is one copy of its bytes (the new
  # document, `ChangeSet.apply`) and a few passes over its LINE arrays,
  # measured on 2026-11-23 at host load ~140 as ~80-90 ms against ~13 ms
  # at 1,000 lines in the lane's debug build (ratio ~6), and ~90-200 ms
  # against ~45 ms in a release build. Before the change, a keystroke
  # re-derived the whole document and re-tokenized from the edit down, and
  # cost 8-16 s at 200,000 lines on the same host. Monaco
  # edits a piece tree and pays milliseconds; the shared editor's document
  # is one string, and the copy is the difference the parity table states.
  # Editor-ViewModel.md §4.1's gate (`Enter` at line 1 ÷ at the last line,
  # < 4) is kept.
  proc enterAt(ed: SharedEditor; line: int): float =
    # The line split is left in place: one more line changes nothing these
    # compare, and an undo would double the keystrokes this case costs on a
    # loaded lane.
    discard facadeOf(ed).setPosition(js{lineNumber: line, column: 5})
    let s = perfNow()
    discard ed.applyKeyName("Enter")
    ed.render()
    result = perfNow() - s
  proc best(xs: seq[float]): float = min(xs)
  proc corpus(n: int): string =
    var lines = newSeqOfCap[string](n)
    for i in 1 .. n: lines.add "    let value_" & $i & " = compute(" & $i & ", other)"
    lines.join("\n")
  # The small document first: its best keystroke is the unit.
  let small = fresh(corpus(1_000))
  small.focusEditor()
  discard enterAt(small, 500)
  var smallTakes: seq[float]
  for k in 0 ..< 5:
    smallTakes.add enterAt(small, 1)
    smallTakes.add enterAt(small, small.lineCount)
  echo "    huge file: 1,000 lines, best Enter " & $best(smallTakes) & " ms"
  let text = corpus(200_000)
  echo "    huge file: text built"
  let t0 = perfNow()
  let ed = fresh(text)
  let opened = perfNow() - t0
  echo "    huge file: opened in " & $opened & " ms"
  ck ed.lineCount == 200_000
  ck num(qsa(ed.root, ".view-line").length) < 60, "only the viewport is drawn"
  ed.focusEditor()
  # The first keystroke in a document derives it whole (the memo held the
  # previous document): not the keystroke being counted.
  discard enterAt(ed, 100_000)
  # The tokenizer's cache well past the view: line 3,000 shown, and the
  # background tokenizer waited for (on its state, not on time) until the
  # cache reaches it. Then back to the top.
  discard facadeOf(ed).revealLineInCenter(3_000)
  await settle()
  var waits = 0
  while ed.tokenizedLines < 3_000 and waits < 20_000:
    await settle()
    inc waits
  discard facadeOf(ed).revealLineInCenter(1)
  await settle()
  # The structure of one keystroke at the top of the document.
  let cached = ed.tokenizedLines
  discard enterAt(ed, 1)
  ck cached >= 3_000, "the tokenizer reached line 3,000"
  echo "    huge file: Enter re-tokenized " & $ed.linesRetokenized &
    " lines, re-wrapped " & $linesRewrapped & ", re-derived " &
    $derivationSpanBytes & " bytes"
  ck ed.linesRetokenized <= 2, "Enter re-tokenized only the lines it changed"
  echo "    huge file: the tokenizer's cache " & $cached & " -> " &
    $ed.tokenizedLines & " lines"
  ck ed.tokenizedLines > cached, "the tokenizer's cache kept the lines below the edit"
  ck linesRewrapped <= 2, "Enter re-wrapped only the lines it touched"
  ck derivationSpanBytes <= 64, "Enter re-derived only the bytes of the edit"
  # The first keystroke at the far end pays the engine's warm-up there; it
  # is not a take.
  discard enterAt(ed, ed.lineCount)
  var first, last: seq[float]
  for k in 0 ..< 3:
    first.add enterAt(ed, 1)
    last.add enterAt(ed, ed.lineCount)
    echo "    huge file: take " & $k & ": " & $first[^1] & " / " & $last[^1] & " ms"
  let gate = best(first) / max(0.001, best(last))
  let unit = max(1.0, best(smallTakes))
  let ratio = min(best(first), best(last)) / unit
  echo "    huge file: opened in " & $opened.int & " ms; Enter at line 1 " &
    $best(first) & " ms, at the last line " & $best(last) & " ms; at 1,000 lines " &
    $best(smallTakes) & " ms; ratio " & $ratio
  ck gate < 4.0, "Enter at line 1 / at the last line = " & $gate
  ck ratio <= HugeKeyRatio,
    "a keystroke at 200,000 lines is " & $ratio & " times one at 1,000 lines"
  discard facadeOf(ed).revealLineInCenter(150_000)
  await settle()
  ck not isNull(viewLine(150_000)), "line 150,000 is drawn after a reveal"
  endCase("a 200,000-line file opens, scrolls and edits at the cost of the edit")


proc updateOptions(facade, o: JsObject) {.importjs: "#.updateOptions(#)".}
proc rowEl(line1, row: int): JsObject =
  qs(cstring(".view-line[data-line=\"" & $line1 & "\"][data-row=\"" & $row & "\"]"))
proc countOf(sel: string): int =
  let all = qsa(qs("#host"), cstring(sel))
  int(num(all["length"]))

proc caseSoftWrap() {.async.} =
  ## Soft word wrap (`wordWrap` / `wordWrapColumn`, the options
  ## `ui/word_wrap` gives every source editor): a long line on several
  ## `.view-line` rows broken at word boundaries, its number on the first
  ## row only, the lines below pushed down, the caret and a selection on the
  ## rows they fall in, a click on a continuation row landing in it, and the
  ## option turned off again giving one row.
  beginCase()
  let text = "x = 1\ns = \"alpha bravo charlie delta echo foxtrot golf\"\ny = 2\n"
  let ed = fresh(text)
  await settle()
  ck countOf(".view-line[data-line=\"2\"]") == 1, "unwrapped: one row"
  let o = jsNew()
  o["wordWrap"] = cstring"wordWrapColumn"
  o["wordWrapColumn"] = 20
  updateOptions(facadeOf(ed), o)
  await settle()
  ck ed.wrapCols == 20, "wrap columns " & $ed.wrapCols
  # `s = "alpha bravo ` | `charlie delta echo ` | `foxtrot golf"`.
  ck countOf(".view-line[data-line=\"2\"]") == 3,
    "three rows, not " & $countOf(".view-line[data-line=\"2\"]")
  ck not isNull(rowEl(2, 1)) and $textOf(rowEl(2, 1)) == "charlie delta echo ",
    "row 2 reads `" & (if isNull(rowEl(2, 1)): "" else: $textOf(rowEl(2, 1))) & "`"
  ck not isNull(rowEl(2, 2)) and $textOf(rowEl(2, 2)) == "foxtrot golf\"",
    "row 3 reads `" & (if isNull(rowEl(2, 2)): "" else: $textOf(rowEl(2, 2))) & "`"
  ck countOf(".margin-view-overlays div[data-line=\"2\"] .line-numbers") == 1,
    "one number for the wrapped line"
  let lh = float(ed.lineHeight)
  if not isNull(rowEl(2, 0)) and not isNull(rowEl(2, 1)) and not isNull(rowEl(3, 0)):
    ck abs(num(rectOf(rowEl(2, 1)).top) - num(rectOf(rowEl(2, 0)).top) - lh) < 0.5
    ck abs(num(rectOf(rowEl(3, 0)).top) - num(rectOf(rowEl(2, 0)).top) - 3 * lh) < 0.5,
      "line 3 is three rows below line 2"
  # A click on the second row, on `delta`'s `d` (byte 25 of the line).
  let base = rectOf(ed.root.querySelector(cstring".lines-content"))
  let dx = num(base.left) + ed.xOfByteCol(2, 25) + ed.charWidth / 4
  let dy = num(rectOf(rowEl(2, 1)).top) + lh / 2
  await ctMouse("click", dx, dy, "left", 1)
  await settle()
  ck ed.doc.state.primaryHead == ed.offsetAt(2, 26),
    "the click on the continuation row put the caret at " &
    $ed.positionAt(ed.doc.state.primaryHead)
  let cursor = ed.root.querySelector(cstring".cursor.ct-primary-cursor")
  ck not isNull(cursor) and
     abs(num(rectOf(cursor).top) - num(rectOf(rowEl(2, 1)).top)) < 0.5,
    "the caret is drawn on the second row"
  # A drag from `bravo` (row 1) to `delta` (row 2): a rectangle on each.
  let a = (x: num(base.left) + ed.xOfByteCol(2, 11) + ed.charWidth / 4,
           y: num(rectOf(rowEl(2, 0)).top) + lh / 2)
  let b = (x: num(base.left) + ed.xOfByteCol(2, 30) + ed.charWidth / 4,
           y: dy)
  await ctMouse("down", a.x, a.y, "left", 1)
  await ctMouse("move", b.x, b.y, "left", 1)
  await ctMouse("up", b.x, b.y, "left", 1)
  await settle()
  ck ed.selectedText == "bravo charlie delta", "selected `" & ed.selectedText & "`"
  ck not isNull(ed.root.querySelector(cstring(".view-overlays div[data-line=\"2\"][data-row=\"0\"] .selected-text"))),
    "the selection is drawn on the first row"
  ck not isNull(ed.root.querySelector(cstring(".view-overlays div[data-line=\"2\"][data-row=\"1\"] .selected-text"))),
    "and on the second"
  ck isNull(ed.root.querySelector(cstring(".view-overlays div[data-line=\"2\"][data-row=\"2\"] .selected-text"))),
    "but not on the third"
  # Off again: one row, nothing below moved.
  let off = jsNew()
  off["wordWrap"] = cstring"off"
  updateOptions(facadeOf(ed), off)
  await settle()
  ck ed.wrapCols == 0
  ck countOf(".view-line[data-line=\"2\"]") == 1, "unwrapped again: one row"
  endCase("soft wrap: rows at word boundaries, one number, caret, selection and clicks on the rows")

proc elementAt(x, y: float): JsObject {.importjs: "document.elementFromPoint(#, #)".}

proc caseFlowWidgetsClipBeforeScrollbar() {.async.} =
  ## Inline Omniscience / Flow widgets (`.flow-content-widget` at `z-index: 5`
  ## holding `.flow-parallel` with `position: fixed` inside `.lines-content`
  ## whose `overflow` and `contain` are unset by `text_editor.styl`) clip at
  ## the text viewport boundary before `.scrollbar.vertical` and never paint or
  ## hit-test over the scrollbar.
  beginCase()
  var longLines: seq[string] = @[]
  for i in 1 .. 60:
    longLines.add "    shield_remaining_" & $i & " = compute_damage(" & $i & ")"
  let ed = fresh(longLines.join("\n"))
  await settle()
  let linesContent = ed.root.querySelector(cstring".lines-content")
  # Reproduce `text_editor.styl`'s `.monaco-editor-background` rules.
  linesContent.style.overflow = cstring"visible"
  linesContent.style.contain = cstring"unset"
  let chipNode = newDivEl()
  chipNode.className = cstring"flow-content-widget"
  chipNode.style.cssText =
    cstring"position:relative;z-index:5;display:flex;align-items:center;"
  let parallelNode = newDivEl()
  parallelNode.className = cstring"flow-parallel"
  parallelNode.style.cssText =
    cstring"position:fixed;overflow:visible;width:2000px;height:18px;background:rgb(30,90,60);"
  parallelNode.textContent = cstring"shield_remaining = 7650"
  discard chipNode.appendChild(parallelNode)
  let f = facadeOf(ed)
  let widget = js{
    getId: proc(): cstring = cstring"ct-flow-scrollbar-probe",
    getDomNode: proc(): JsObject = chipNode,
    getPosition: proc(): JsObject =
      js{position: js{lineNumber: 2, column: 8}, preference: toJs(@[0])}
  }
  discard f.addContentWidget(widget)
  await settle()
  let scrollable = ed.root.querySelector(cstring".monaco-scrollable-element")
  let vbar = ed.root.querySelector(cstring".scrollbar.vertical")
  let vslider = ed.root.querySelector(cstring".scrollbar.vertical .slider")
  ck not isNull(vbar) and $styleOf(vbar, "display") == "block",
    "vertical scrollbar is visible on overflowing content"
  ck parseInt($styleOf(vbar, "z-index")) > parseInt($styleOf(scrollable, "z-index")),
    "scrollbar stacks above scrollable (" & $styleOf(vbar, "z-index") & " vs " &
    $styleOf(scrollable, "z-index") & ")"
  let scRect = rectOf(scrollable)
  let vbRect = rectOf(vbar)
  ck num(scRect.right) <= num(vbRect.left) + 0.5,
    "scrollable right (" & $num(scRect.right) & ") stops at vbar left (" &
    $num(vbRect.left) & ")"
  let pRect = rectOf(parallelNode)
  let probeY = num(pRect.top) + num(pRect.height) / 2.0
  let hitInside = elementAt(num(vbRect.left) - 6.0, probeY)
  ck hitInside == parallelNode,
    "positive control: Flow widget reaches right up to the viewport edge"
  let hitOnBar = elementAt(num(vbRect.left) + num(vbRect.width) / 2.0, probeY)
  ck hitOnBar == vbar or hitOnBar == vslider,
    "hit-test over scrollbar lands on scrollbar, never on the Flow widget"
  # Shrinking the document without `scrollBeyondLastLine` hides `vbar` and
  # restores full width to `scrollable`.
  updateOptions(f, js{scrollBeyondLastLine: false})
  discard f.setValue(cstring(Source))
  await settle()
  ck $styleOf(vbar, "display") == "none", "scrollbar hides when content fits"
  ck abs(num(rectOf(scrollable).width) - float(800 - ed.contentLeftPx)) < 0.5,
    "scrollable reclaims full width when scrollbar is hidden"
  endCase("inline Flow widgets clip before the vertical scrollbar and never paint over it")

proc caseRefinedGutterAndDiscreetScrollbar() {.async.} =
  beginCase()
  var lines: seq[string] = @["def outer():", "    if True:", "        val = " & repeat('a', 140)]
  for i in 4 .. 80: lines.add "    line_" & $i & " = " & $i
  let ed = fresh(lines.join("\n"))
  let f = facadeOf(ed)
  let noTrans = newDivEl()
  {.emit: ["{ const st = document.createElement('style'); st.id = 'ct-test-no-trans'; st.textContent = '.ct-shared-editor *, .ct-shared-editor *::before { transition: none !important; }'; document.head.appendChild(st); }"].}
  discard noTrans
  # Move pointer outside the editor so resting state is measured cleanly.
  let beforeBtn = rectOf(qs("#before"))
  await ctMouse("move", num(beforeBtn.left) + 2.0, num(beforeBtn.top) + 2.0, "left", 1)
  await settle()
  let margin = ed.root.querySelector(cstring".margin")
  let scrollable = ed.root.querySelector(cstring".monaco-scrollable-element")
  let vbar = ed.root.querySelector(cstring".scrollbar.vertical")
  let vslider = ed.root.querySelector(cstring".scrollbar.vertical .slider")
  ck ScrollbarPx == 10 and GutterTextGapPx == 10, "compact 10px lane and 10px gutter-to-code gap"
  ck abs(num(rectOf(vbar).width) - 10.0) < 0.5, "vertical scrollbar hit lane is 10px"
  ck $styleOf(vbar, "background-color") in ["rgba(0, 0, 0, 0)", "transparent"],
    "discreet scrollbar track is transparent (" & $styleOf(vbar, "background-color") & ")"
  ck abs(num(rectOf(vslider).width) - 4.0) < 0.5,
    "resting pill slider is 4px wide (" & $num(rectOf(vslider).width) & ")"
  ck abs(parseFloat($styleOf(vslider, "opacity")) - 0.10) < 0.05,
    "resting pill slider opacity is ~0.10 (" & $styleOf(vslider, "opacity") & ")"
  ck $styleOf(vslider, "border-radius") == "999px", "pill border-radius"
  # Hovering the editor widens the discreet thumb to 6px at ~0.22 opacity.
  let scRect = rectOf(scrollable)
  await ctMouse("move", num(scRect.left) + 60.0, num(scRect.top) + 60.0, "left", 1)
  await settle()
  ck abs(num(rectOf(vslider).width) - 6.0) < 0.5,
    "hover widens pill slider to 6px (" & $num(rectOf(vslider).width) & ")"
  ck abs(parseFloat($styleOf(vslider, "opacity")) - 0.22) < 0.05,
    "hover raises pill slider opacity to ~0.22 (" & $styleOf(vslider, "opacity") & ")"
  # Dragging the vertical scrollbar thumb scrolls the document smoothly.
  let slRect = rectOf(vslider)
  let dragX = num(slRect.left) + num(slRect.width) / 2.0
  let dragY0 = num(slRect.top) + num(slRect.height) / 2.0
  await ctMouse("move", dragX, dragY0, "left", 1)
  await ctMouse("down", dragX, dragY0, "left", 1)
  await ctMouse("move", dragX, dragY0 + 120.0, "left", 1)
  await ctMouse("up", dragX, dragY0 + 120.0, "left", 1)
  await settle()
  ck ed.scrollTop > 100, "dragging the vertical scrollbar thumb scrolled to " & $ed.scrollTop
  discard f.setScrollTop(0)
  await ctMouse("move", num(beforeBtn.left) + 2.0, num(beforeBtn.top) + 2.0, "left", 1)
  await settle()
  # Refined gutter: 10px breathing room, tabular-nums, crisp inline SVG fold chevron.
  ck abs(num(rectOf(scrollable).left) - num(rectOf(margin).right) - 10.0) < 0.5,
    "10px horizontal gap between gutter and code column"
  let numCell = ed.root.querySelector(cstring".margin-view-overlays .line-numbers")
  ck "tabular-nums" in $styleOf(numCell, "font-variant-numeric"),
    "line numbers use tabular-nums (" & $styleOf(numCell, "font-variant-numeric") & ")"
  let foldToggle = ed.root.querySelector(cstring(".margin-view-overlays div[data-line=\"2\"] .ct-fold-toggle"))
  let svgEl = foldToggle.querySelector(cstring"svg.ct-fold-chevron")
  ck not isNull(svgEl) and $textOf(foldToggle) == "",
    "fallback fold control is an inline SVG chevron, never a text character"
  ck abs(parseFloat($styleOf(foldToggle, "opacity"))) < 0.05,
    "expanded fold chevron auto-hides at rest (" & $styleOf(foldToggle, "opacity") & ")"
  # Hovering `.margin` reveals expanded fold chevrons; collapsed chevrons stay visible at rest.
  let mRect = rectOf(margin)
  await ctMouse("move", num(mRect.left) + 12.0, num(mRect.top) + 30.0, "left", 1)
  await settle()
  ck parseFloat($styleOf(foldToggle, "opacity")) > 0.7,
    "hovering the gutter reveals expanded fold chevrons (" & $styleOf(foldToggle, "opacity") & ")"
  let fRect = rectOf(foldToggle)
  await ctMouse("click", num(fRect.left) + num(fRect.width) / 2.0,
                num(fRect.top) + num(fRect.height) / 2.0, "left", 1)
  await ctMouse("move", num(beforeBtn.left) + 2.0, num(beforeBtn.top) + 2.0, "left", 1)
  await settle()
  let foldedToggle = ed.root.querySelector(cstring(".margin-view-overlays div[data-line=\"2\"] .ct-fold-toggle[data-folded=\"true\"]"))
  ck not isNull(foldedToggle) and parseFloat($styleOf(foldedToggle, "opacity")) > 0.8,
    "collapsed fold chevron remains discoverable at rest"
  discard ed.applyNamedOp("unfold-all")
  discard f.setScrollLeft(24)
  await settle()
  let sepEl = margin.querySelector(cstring".ct-gutter-separator")
  let foldAfter = ed.root.querySelector(cstring(".margin-view-overlays div[data-line=\"2\"] .ct-fold-toggle"))
  ck "margin-scrolled" in str(margin.className) and not isNull(sepEl) and
     abs(num(rectOf(sepEl).width) - 1.0) < 0.5,
    "horizontal scroll keeps 1px vertical separator (.ct-gutter-separator) inside .margin"
  ck num(rectOf(sepEl).right) <= num(rectOf(foldAfter).left) + 1.0,
    "gutter vertical separator sits to the LEFT of the fold chevron lane"
  # Full-width view zones (`data-ct-full-width="1"`, e.g. tracepoint results)
  # span the full editor area including the gutter starting at the editor left edge.
  let fwNode = newDivEl()
  fwNode.setAttribute(cstring"data-ct-full-width", cstring"1")
  let fwSpec = jsNew()
  fwSpec["afterLineNumber"] = 3
  fwSpec["heightInPx"] = 60
  fwSpec["domNode"] = fwNode
  var fwZoneId = 0
  discard f.changeViewZones(proc(acc: JsObject) = fwZoneId = int(num(acc.addZone(fwSpec))))
  await settle()
  ck abs(num(rectOf(fwNode).left) - num(rectOf(ed.root).left)) < 1.0 and
     num(rectOf(fwNode).width) > num(rectOf(scrollable).width) + 20.0,
    "full-width view zone spans the full editor width including the gutter area"
  discard f.changeViewZones(proc(acc: JsObject) = discard acc.removeZone(fwZoneId))
  await settle()
  # Assembly SharedEditor (`ViewInstructions`) highlights mnemonics, jumps, registers, and hex immediates.
  let asmEd = newSharedEditor(qs("#host"),
    "main:\n  push %rbp\n  je .L2\n  mov $0x2a, %eax ; answer\n",
    "/tmp/disasm.s", "assembly", true, 14, "monospace", true, jsNew(), bkCua)
  asmEd.render()
  await settle()
  ck num(qsa(asmEd.root, ".mtk-tcKeyword").length) >= 1 and
     num(qsa(asmEd.root, ".mtk-tcVariable").length) >= 1 and
     num(qsa(asmEd.root, ".mtk-tcNumber").length) >= 1,
    "assembly SharedEditor highlights control-flow mnemonics, registers, and hex immediates"
  {.emit: ["{ const st = document.getElementById('ct-test-no-trans'); if (st) st.remove(); }"].}
  endCase("discreet pill scrollbar, refined SVG gutter chevrons, and assembly highlighting")

proc caseOverviewRulerAndChromeOptions() {.async.} =
  beginCase()
  var lines: seq[string] = @[]
  for i in 1 .. 120:
    if i mod 10 == 1:
      lines.add "def fn_" & $i & "():"
    else:
      lines.add "    val_" & $i & " = " & $i
  let ed = fresh(lines.join("\n") & "\n")
  let f = facadeOf(ed)
  await settle()
  # Populate diagnostics, git diff lines, breakpoint, and execution line.
  var decoArr = newJsArray()
  {.emit: [decoArr, """.push(
    { range: { startLineNumber: 5, startColumn: 1, endLineNumber: 5, endColumn: 1 },
      options: { isWholeLine: true, className: 'line-diff-added' } },
    { range: { startLineNumber: 8, startColumn: 1, endLineNumber: 8, endColumn: 1 },
      options: { isWholeLine: true, className: 'line-diff-modified' } },
    { range: { startLineNumber: 20, startColumn: 1, endLineNumber: 20, endColumn: 1 },
      options: { glyphMarginClassName: 'gutter-glyph-breakpoint' } },
    { range: { startLineNumber: 90, startColumn: 1, endLineNumber: 90, endColumn: 1 },
      options: { isWholeLine: true, className: 'on on-1' } }
  );"""].}
  discard f.deltaDecorations(newJsArray(), decoArr)
  var markers = newJsArray()
  {.emit: [markers, """.push(
    { severity: 8, startLineNumber: 95, startColumn: 1, endLineNumber: 95, endColumn: 8, message: 'undefined name' },
    { severity: 4, startLineNumber: 40, startColumn: 1, endLineNumber: 40, endColumn: 6, message: 'unused var' }
  );"""].}
  ed.setMarkers(markers)
  ed.render()
  await settle()
  let ruler = ed.root.querySelector(cstring".ct-overview-ruler")
  ck not isNull(ruler), "overview ruler container exists inside vertical scrollbar"
  let gitTick = ruler.querySelector(cstring(".ct-overview-tick-git-added[data-line=\"5\"]"))
  let bpTick = ruler.querySelector(cstring(".ct-overview-tick-breakpoint[data-line=\"20\"]"))
  let execTick = ruler.querySelector(cstring(".ct-overview-tick-execution-line[data-line=\"90\"]"))
  let errTick = ruler.querySelector(cstring(".ct-overview-tick-error[data-line=\"95\"]"))
  let warnTick = ruler.querySelector(cstring(".ct-overview-tick-warning[data-line=\"40\"]"))
  ck not isNull(gitTick) and str(gitTick.getAttribute(cstring"data-lane")) == "0",
    "git added tick renders in lane 0"
  ck not isNull(bpTick) and str(bpTick.getAttribute(cstring"data-lane")) == "1",
    "breakpoint tick renders in lane 1"
  ck not isNull(execTick) and str(execTick.getAttribute(cstring"data-lane")) == "1",
    "execution line tick renders in lane 1"
  ck not isNull(errTick) and str(errTick.getAttribute(cstring"data-lane")) == "2",
    "error diagnostic tick renders in lane 2"
  ck not isNull(warnTick) and str(warnTick.getAttribute(cstring"data-lane")) == "2",
    "warning diagnostic tick renders in lane 2"
  # Gutter VCS bars render on lines 5 (added) and 8 (modified).
  let vcsAdded = ed.root.querySelector(cstring(".margin-view-overlays div[data-line=\"5\"] .ct-gutter-vcs-added"))
  let vcsMod = ed.root.querySelector(cstring(".margin-view-overlays div[data-line=\"8\"] .ct-gutter-vcs-modified"))
  ck not isNull(vcsAdded) and not isNull(vcsMod),
    "gutter VCS stripes render for added and modified lines"
  # Clicking the line 95 error tick jumps the viewport down to reveal line 95.
  let errRect = rectOf(errTick)
  await ctMouse("click", num(errRect.left) + num(errRect.width) / 2.0,
                num(errRect.top) + num(errRect.height) / 2.0, "left", 1)
  await settle()
  ck ed.scrollTop > 400, "clicking overview ruler error tick jumped viewport (scrollTop=" & $ed.scrollTop & ")"
  # Toggling diagnostics off removes error/warning ticks while keeping git & breakpoints.
  let optsOff = jsNew()
  {.emit: [optsOff, """ = {
    ctScrollbar: { visibility: 'auto', overviewRuler: { enabled: true, lanes: 1, showDiagnostics: false } },
    ctGutter: { showFoldControls: 'always', showGitChanges: false, highlightActiveLineNumber: false }
  };"""].}
  f.updateOptions(optsOff)
  ed.render()
  await settle()
  ck isNull(ruler.querySelector(cstring".ct-overview-tick-error")),
    "showDiagnostics: false hides error overview ticks"
  let unifiedBp = ruler.querySelector(cstring(".ct-overview-tick-breakpoint[data-line=\"20\"]"))
  ck not isNull(unifiedBp) and str(unifiedBp.getAttribute(cstring"data-lane")) == "0",
    "lanes: 1 places breakpoint tick in unified lane 0"
  ck str(ed.root.getAttribute(cstring"data-ct-fold-controls")) == "always",
    "fold controls attribute reflects always mode"
  ck str(ed.root.getAttribute(cstring"data-ct-gutter-git-changes")) == "false",
    "gutter git changes attribute reflects false"
  ck str(ed.root.getAttribute(cstring"data-ct-gutter-active-line-number")) == "false",
    "active line number highlight attribute reflects false"
  # Disabling overview ruler clears ticks completely.
  let rulerOff = jsNew()
  {.emit: [rulerOff, " = { ctScrollbar: { visibility: 'never', overviewRuler: { enabled: false } } };"].}
  f.updateOptions(rulerOff)
  ed.render()
  await settle()
  ck num(qsa(ruler, ".ct-overview-tick").length) == 0,
    "overviewRuler.enabled: false renders zero ticks"
  ck str(ed.root.getAttribute(cstring"data-ct-scrollbar-visibility")) == "never",
    "scrollbar visibility attribute reflects never"
  ck $styleOf(ed.root.querySelector(cstring".scrollbar.vertical"), "display") == "none",
    "visibility: never hides vertical scrollbar"
  endCase("overview ruler ticks, click-to-jump, gutter VCS stripes, and chrome config options")

# ---------------------------------------------------------------------------
# Chords through the desktop's key router
# ---------------------------------------------------------------------------
#
# The cases above reach the editor with no router installed. The ones below
# install the desktop's own (`key_router.installKeyRouter`, the call the
# renderer makes at start-up) and press real chords through it, so a chord
# takes the path it takes in the app: the router resolves it in the shipped
# base keymap and the desktop's dispatch performs it. A resolved operation
# the dispatch has no procedure for is warned about on the console ("… is
# not available on the desktop") and the key does nothing, which is what
# each case below would see without its operation's procedure; each case
# reads the console for that warning.
#
# The router's listener is the window's and stays for the rest of the page,
# so these cases run LAST in `main`, and each leaves the router as it found
# it (the CUA base, Tab indenting).

proc watchConsoleWarnings() {.importjs: """
  (() => {
    if (window.__ctWarned) return;
    window.__ctWarned = [];
    const warn = console.warn.bind(console);
    console.warn = (...args) => {
      window.__ctWarned.push(args.map(String).join(' '));
      warn(...args);
    };
  })()""".}
  ## Keep what the page warns on its console, for `takeConsoleWarnings`.
proc takeConsoleWarnings(): cstring {.importjs:
  """(window.__ctWarned || []).splice(0).join('\n')""".}
  ## The console warnings since the last call, one per line.
proc takeInertNotes(): cstring {.importjs:
  """(window.__ctInertNotes || []).splice(0).join('\n')""".}
  ## The notes the desktop put on its status bar since the last call
  ## (`key_router.showInertNote` keeps them on `window.__ctInertNotes`).

proc routedCase() =
  ## A routed case's start: the desktop's router listening, and the console
  ## and the status bar's notes read from here on.
  installKeyRouter()
  watchConsoleWarnings()
  discard takeConsoleWarnings()
  discard takeInertNotes()

proc routedEditor(text = Source; readOnly = false; model = bkCua): SharedEditor =
  ## A fresh editor as the desktop holds an open one: in the editor pane
  ## (`PaneHost`), with the desktop's bookkeeping of it as `ui/editor` keeps
  ## it — its editor view in `data.ui.editors`, the editor's facade as the
  ## view's Monaco instance (`createSourceEditorIn`) — and the window in the
  ## layout mode an editor like it is open in (a writable one in Edit mode, a
  ## read-only one in Debug mode). The key router reads the view to know the
  ## focus is in an editor's own text (`key_router.focusedEditorView`), and
  ## the mode for which product's keys are live (`desktopFacts`); without
  ## them the editor's text area is a form's text field to it.
  result = fresh(text, readOnly, model, inPane = true)
  data.ui = Components(editors: JsAssoc[cstring, EditorViewComponent]{},
                       mode: (if readOnly: LayoutMode.DebugMode
                              else: LayoutMode.EditMode),
                       readOnly: readOnly)
  data.ui.editors[cstring"/src/main.py"] = EditorViewComponent(
    path: cstring"/src/main.py", monacoEditor: cast[MonacoEditor](facadeOf(result)))

template noChordFellThrough() =
  ## No chord of the case resolved to an operation the desktop left undone.
  let warned = $takeConsoleWarnings()
  ck "not available" notin warned, "the console warned: " & warned

proc caseTabMovesFocusThroughTheRouter() {.async.} =
  ## Ctrl+M (`editor.toggle-tab-moves-focus`, VS Code's
  ## `editor.action.toggleTabFocusMode`): while it is on, Tab and Shift+Tab
  ## move the focus to the next and the previous control instead of
  ## indenting, and type nothing; Ctrl+M again gives Tab back to the editor.
  beginCase()
  routedCase()
  var ed = routedEditor()
  ed.focusEditor()
  await ctPress("", "Tab")
  await settle()
  ck ed.text != Source and activeEl() == ed.textarea,
    "before Ctrl+M, Tab indents in the editor"
  ed = routedEditor()
  ed.focusEditor()
  await ctPress("", "Control+m")
  await settle()
  let on = $takeInertNotes()
  ck on.startsWith("Tab moves the focus"), "Ctrl+M said `" & on & "`"
  await ctPress("", "Tab")
  await settle()
  ck activeEl() == qs("#after"), "Tab moved the focus to the next control"
  ck ed.text == Source, "and typed nothing"
  ed.focusEditor()
  await ctPress("", "Shift+Tab")
  await settle()
  ck activeEl() == qs("#before"), "Shift+Tab moved the focus to the previous control"
  ck ed.text == Source, "and dedented nothing"
  ed.focusEditor()
  await ctPress("", "Control+m")
  await settle()
  let off = $takeInertNotes()
  ck off == "Tab indents", "Ctrl+M again said `" & off & "`"
  await ctPress("", "Tab")
  await settle()
  ck ed.text != Source and activeEl() == ed.textarea,
    "after Ctrl+M again, Tab indents in the editor again"
  noChordFellThrough()
  endCase("Ctrl+M through the desktop's router: Tab moves the focus until Ctrl+M again")

proc caseInsertOverwritesThroughTheRouter() {.async.} =
  ## Insert (`input.toggle-overwrite`, VS Code's
  ## `editor.action.toggleOvertypeInsertMode`): the editor enters the
  ## document's replace mode, and a typed character takes the place of the
  ## one under the caret — one edit, so one undo step — except at a line's
  ## end, where it is added: overtyping never joins lines. Insert again goes
  ## back to inserting.
  beginCase()
  routedCase()
  let ed = routedEditor()
  ed.focusEditor()
  discard facadeOf(ed).setPosition(js{lineNumber: 1, column: 1})
  await ctPress("", "Insert")
  await settle()
  ck $ed.doc.state.mode == "replace", "Insert left the mode `" & $ed.doc.state.mode & "`"
  ck str(ed.root.getAttribute(cstring"data-ct-mode")) == "replace",
    "the editor's root says the mode"
  let on = $takeInertNotes()
  ck on.startsWith("overwrite"), "Insert said `" & on & "`"
  await ctPress("", "x")
  await settle()
  ck ed.lineText(1) == "xef main():", "x over `d`: line 1 is `" & ed.lineText(1) & "`"
  await ctPress("", "y")
  await settle()
  ck ed.lineText(1) == "xyf main():", "y over `e`: line 1 is `" & ed.lineText(1) & "`"
  await ctPress("", "Control+z")
  await settle()
  ck ed.lineText(1) == "xef main():" or ed.lineText(1) == "def main():",
    "undo takes back whole replacements: line 1 is `" & ed.lineText(1) & "`"
  if ed.lineText(1) == "xef main():":
    # The two keys reached the core apart: two undo groups (see
    # `caseTypingReachesTheCore` on the grouping rule).
    await ctPress("", "Control+z")
    await settle()
  ck ed.lineText(1) == "def main():", "line 1 is back: `" & ed.lineText(1) & "`"
  # At the line's end the character is added; the next line stays.
  discard facadeOf(ed).setPosition(js{lineNumber: 1, column: 12})
  await ctPress("", "z")
  await settle()
  ck ed.lineText(1) == "def main():z" and ed.lineText(2) == "    x = 1",
    "at the end of line 1: `" & ed.lineText(1) & "` / `" & ed.lineText(2) & "`"
  # An input method's commit (the text area's path, not a key the router
  # names) takes the place of as many characters as it commits.
  discard facadeOf(ed).setPosition(js{lineNumber: 2, column: 5})
  await ctIme("にほ", "")
  await ctIme("", "日本")
  await settle()
  ck ed.lineText(2) == "    日本= 1", "the commit over `x `: line 2 is `" & ed.lineText(2) & "`"
  await ctPress("", "Insert")
  await settle()
  ck $ed.doc.state.mode == "insert", "Insert again left the mode `" & $ed.doc.state.mode & "`"
  let off = $takeInertNotes()
  ck off.startsWith("insert"), "Insert again said `" & off & "`"
  discard facadeOf(ed).setPosition(js{lineNumber: 2, column: 5})
  await ctPress("", "y")
  await settle()
  ck ed.lineText(2) == "    y日本= 1", "insert mode inserts: line 2 is `" & ed.lineText(2) & "`"
  noChordFellThrough()
  endCase("Insert through the desktop's router: typing overwrites until Insert again")

proc numberedLines(n: int): string =
  for i in 1 .. n: result.add "line " & $i & "\n"

proc pointerRowOf(ed: SharedEditor; line1: int): float =
  ## The view row (0-based, in line heights from the view's top) `line1` is
  ## drawn on.
  float(ed.topForLine(line1) - ed.scrollTop) / float(ed.lineHeight)

proc decorateExecutionLine(ed: SharedEditor; line1: int) =
  ## The desktop's mark of the line the replay is stopped on: a whole-line
  ## decoration with `editor_replay_classes.executionLineClass`'s class.
  discard facadeOf(ed).deltaDecorations(newJsArray(), toJs([js{
    range: js{startLineNumber: line1, startColumn: 1, endLineNumber: line1,
              endColumn: 1},
    options: js{isWholeLine: true, className: cstring("on on-" & $line1)}}]))

proc caseCentreOnPointerThroughTheRouter() {.async.} =
  ## `editor.center-on-pointer` — Emacs's Ctrl+L in the editor, and the
  ## Debug letter `.` in a read-only one: the execution line (the line the
  ## desktop marks with the `on` class) is scrolled to the middle of the
  ## view, visible or not. An editor with no execution line keeps its view,
  ## and the status bar says why.
  beginCase()
  routedCase()
  let text = numberedLines(300)
  selectDesktopKeymap(bkEmacs)
  var ed = routedEditor(text, model = bkEmacs)
  ed.decorateExecutionLine(150)
  ed.focusEditor()
  await settle()
  let middle = float((ed.height div ed.lineHeight - 1) div 2)
  ck ed.scrollTop == 0, "the view starts at the top"
  await ctPress("", "Control+l")
  await settle()
  ck abs(ed.pointerRowOf(150) - middle) <= 1.0,
    "Ctrl+L put line 150 on view row " & $ed.pointerRowOf(150) & ", the middle is " & $middle
  # A visible execution line is centred too.
  ed.setScroll(ed.topForLine(150), 0)
  await settle()
  ck ed.pointerRowOf(150) == 0.0, "line 150 scrolled to the top"
  await ctPress("", "Control+l")
  await settle()
  ck abs(ed.pointerRowOf(150) - middle) <= 1.0,
    "Ctrl+L again put line 150 on view row " & $ed.pointerRowOf(150)
  # No execution line in the editor: the view stays, and the bar says so.
  ed = routedEditor(text, model = bkEmacs)
  ed.focusEditor()
  await settle()
  discard takeInertNotes()
  ed.setScroll(ed.topForLine(40), 0)
  let before = ed.scrollTop
  await ctPress("", "Control+l")
  await settle()
  ck ed.scrollTop == before, "with no execution line the view stays"
  let none = $takeInertNotes()
  ck none.contains("execution"), "Ctrl+L with no execution line said `" & none & "`"
  selectDesktopKeymap(bkCua)
  # The Debug letter `.` in a read-only editor.
  ed = routedEditor(text, readOnly = true)
  ed.decorateExecutionLine(220)
  ed.focusEditor()
  await settle()
  await ctPress("", ".")
  await settle()
  ck abs(ed.pointerRowOf(220) - middle) <= 1.0,
    "`.` put line 220 on view row " & $ed.pointerRowOf(220)
  noChordFellThrough()
  endCase("Emacs's Ctrl+L and the Debug letter `.`: the execution line in the middle of the view")

proc guarded(c: proc(): Future[void]; name: string) {.async.} =
  ## A case that raises fails, by name, with the exception's message and the
  ## Nim stack, and the suite goes on to the next case. A case a harness did
  ## not ask for (`CT_CHROMIUM_ONLY`) is skipped.
  if not selected(name): return
  try:
    await c()
  except CatchableError, Defect:
    inc failedCases
    echo "  [FAILED] " & name & " raised " & getCurrentExceptionMsg()
    echo getStackTrace(getCurrentException())

proc main() {.async.} =
  echo ""
  echo "[Suite] the shared editor in a browser"
  await guarded(caseRendersTheDocument, "caseRendersTheDocument")
  await guarded(caseTypingReachesTheCore, "caseTypingReachesTheCore")
  await guarded(caseReadOnlyRefusesText, "caseReadOnlyRefusesText")
  await guarded(caseImeComposition, "caseImeComposition")
  await guarded(caseScreenReader, "caseScreenReader")
  await guarded(caseFocusOrder, "caseFocusOrder")
  await guarded(caseHighContrast, "caseHighContrast")
  await guarded(caseClicksAndDrags, "caseClicksAndDrags")
  await guarded(caseDecorationsAndZones, "caseDecorationsAndZones")
  await guarded(caseWidgetIds, "caseWidgetIds")
  await guarded(caseFolding, "caseFolding")
  await guarded(caseMultipleCursorsAndClipboard, "caseMultipleCursorsAndClipboard")
  await guarded(caseFindAndReplace, "caseFindAndReplace")
  await guarded(caseFindSessionOperations, "caseFindSessionOperations")
  await guarded(caseFindWidgetButtons, "caseFindWidgetButtons")
  await guarded(caseFindFollowsVsCode, "caseFindFollowsVsCode")
  await guarded(caseUnifiedDiff, "caseUnifiedDiff")
  await guarded(caseUnifiedDiffRegions, "caseUnifiedDiffRegions")
  await guarded(caseUnifiedDiffBandPresses, "caseUnifiedDiffBandPresses")
  await guarded(caseNimColours, "caseNimColours")
  await guarded(caseEditorSurfaces, "caseEditorSurfaces")
  await guarded(caseNestedEditorKeepsItsPress, "caseNestedEditorKeepsItsPress")
  await guarded(caseBracketsAndWheel, "caseBracketsAndWheel")
  await guarded(caseScrollRangeAndViewState, "caseScrollRangeAndViewState")
  await guarded(caseRevealsAsMonaco, "caseRevealsAsMonaco")
  await guarded(caseContentHeightAsMonaco, "caseContentHeightAsMonaco")
  await guarded(caseHorizontalRangeAsMonaco, "caseHorizontalRangeAsMonaco")
  await guarded(caseJumpLaysOutOnce, "caseJumpLaysOutOnce")
  await guarded(caseTokenizeAndLanguageAsMonaco, "caseTokenizeAndLanguageAsMonaco")
  await guarded(caseFindWidgetAsMonaco, "caseFindWidgetAsMonaco")
  await guarded(caseKeystrokeKeepsOtherLines, "caseKeystrokeKeepsOtherLines")
  await guarded(caseHiddenPaneMeasuresWhenShown, "caseHiddenPaneMeasuresWhenShown")
  await guarded(caseAsciiColumnsWithoutLayout, "caseAsciiColumnsWithoutLayout")
  await guarded(caseTextareaWritesOnlyChanges, "caseTextareaWritesOnlyChanges")
  await guarded(caseFarLinesTokenizeOnce, "caseFarLinesTokenizeOnce")
  await guarded(caseFarViewFrameDoesNotTokenizeAhead, "caseFarViewFrameDoesNotTokenizeAhead")
  await guarded(caseHugeFile, "caseHugeFile")
  await guarded(caseSoftWrap, "caseSoftWrap")
  await guarded(caseFlowWidgetsClipBeforeScrollbar, "caseFlowWidgetsClipBeforeScrollbar")
  await guarded(caseRefinedGutterAndDiscreetScrollbar, "caseRefinedGutterAndDiscreetScrollbar")
  await guarded(caseOverviewRulerAndChromeOptions, "caseOverviewRulerAndChromeOptions")
  # The desktop's router stays installed once a case installs it: these last.
  await guarded(caseTabMovesFocusThroughTheRouter, "caseTabMovesFocusThroughTheRouter")
  await guarded(caseInsertOverwritesThroughTheRouter, "caseInsertOverwritesThroughTheRouter")
  await guarded(caseCentreOnPointerThroughTheRouter, "caseCentreOnPointerThroughTheRouter")
  beginCase()
  inc checks
  echo "CHECKS: " & $checks
  if ($ctOnly()).len == 0 and checks != ExpectedChecks:
    caseFailed = true
    echo "    assertion count is " & $checks & ", expected " & $ExpectedChecks
  endCase("every assertion above ran")
  ctFinish(if failedCases > 0: 1 else: 0)

discard main()
