#!/usr/bin/env python3
"""The mutation harness for the desktop's shared editor (codetracer-pm
Editor-ViewModel.md §3.2a; the parity table is docs/shared-editor-parity.md).

Each arm plants ONE defect in the shared editor — the frame
(`view_vocabulary/editor_dom_frame.nim`), the DOM renderer
(`ui/shared_editor.nim`), Monaco's API over it (`ui/shared_editor_facade.nim`),
its language features (`ui/shared_editor_lsp.nim`) or the unified diff
(`ui/shared_diff_editor.nim`, `view_vocabulary/diff_regions.nim`) — and must be killed by
the check the parity table names for that row (the arm's description cites
the row). The discipline is the PLAT-71 engine's (`plat71_mutation_engine.py`,
which this harness reuses): committed control digests over subjects AND
suites, a needle scan that gates re-recording, `because` derived from a run
and then required, per-arm restore verification.

Two kinds of suite grade the arms: the ViewModel unit suite (`nim c -r`,
`vm-unit`'s flags) and the renderer's browser suites (`nim js` and headless
Chromium, the `renderer-chromium` lane's runner), where the filter names the
cases to run (`CT_CHROMIUM_ONLY`).

Usage:
    run-plat67-shared-editor-mutations.py [--only ID,ID] [--derive]
    run-plat67-shared-editor-mutations.py --needle-scan
    run-plat67-shared-editor-mutations.py --record-control-hashes
"""
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "tui" / "tests"))
import plat71_mutation_engine as engine  # noqa: E402

FRAME = "src/frontend/view_vocabulary/editor_dom_frame.nim"
# The frame's folds are the editing core's since the core took one rule for
# them (`editor/folding`); their arm mutates the core, and the frame's unit
# tests still have to catch it. Bracket matching is the core's too
# (`editor/brackets`), and the desktop asks it through
# `editor_display.bracketHighlight`; its arm is caught by the core's own
# bracket suite.
FOLDING = "src/frontend/viewmodel/editor/folding.nim"
BRACKETS = "src/frontend/viewmodel/editor/brackets.nim"
EDITOR = "src/frontend/ui/shared_editor.nim"
FACADE = "src/frontend/ui/shared_editor_facade.nim"
LSP = "src/frontend/ui/shared_editor_lsp.nim"
DIFF = "src/frontend/ui/shared_diff_editor.nim"
REGIONS = "src/frontend/view_vocabulary/diff_regions.nim"
SURFACE = "src/frontend/ui/editor_surface.nim"

UNIT = "src/frontend/viewmodel/tests/unit/test_editor_dom_frame.nim"
REGIONS_UNIT = "src/frontend/viewmodel/tests/unit/test_diff_regions.nim"
BRACKETS_UNIT = "src/frontend/viewmodel/tests/unit/test_editor_brackets.nim"
BROWSER = "src/frontend/tests/shared_editor_chromium_test.nim"
LSP_SUITE = "src/frontend/tests/shared_editor_lsp_chromium_test.nim"

SUBJECTS = [FRAME, FOLDING, BRACKETS, EDITOR, FACADE, LSP, DIFF, REGIONS, SURFACE]
SUITES = [UNIT, REGIONS_UNIT, BRACKETS_UNIT, BROWSER, LSP_SUITE]
IN_BINARY = set()

U_FOLLOW = "the moved index equals a rebuilt one, for edits anywhere"
U_COLUMNS = "two-byte and four-byte characters convert both ways"
U_DECO_FOLLOW = "a decoration follows its line through a keystroke"
U_MARGIN = "margin classes go on the range's first line only"
U_INJECT = "injected content goes at the range's end"
U_FOLD = "a fold hides the deeper lines and keeps the trailing blank one"
U_LAYOUT = "zones push lines down and folds take them out"
U_SPANS = "tokens cut at decoration edges, the text concatenates back"
U_BRACKETS = "the bracket at the caret, else the one just before it"
U_DIFF = "removed, added and changed runs, and nothing for equal text"


def unit(test):
    return (UNIT, "*::" + test)


def regions(test):
    return (REGIONS_UNIT, "*::" + test)


def brackets(test):
    return (BRACKETS_UNIT, "*::" + test)


def browser(case):
    return (BROWSER, case)


def lsp(case):
    return (LSP_SUITE, case)


# (id, [(subject, find, replace), ...], [(suite, filter), ...], the row)
ARMS = [
    # --- the frame -------------------------------------------------------------
    ("F1", [(FRAME, "    if ix.startAt(mid) <= off: lo = mid",
             "    if ix.startAt(mid) < off: lo = mid")],
     [unit("line starts, ends and the line of an offset")],
     "huge files: the line of an offset is off by one at a line start"),
    ("F2", [(FRAME, "    result += (if n == 4: 2 else: 1)",
             "    result += 1")],
     [unit(U_COLUMNS)],
     "IME / text entry: a four-byte character counts as one UTF-16 unit"),
    ("F3", [(FRAME, "  ix.shiftBy = by0",
             "  ix.shiftBy = ix.shiftBy")],
     [unit(U_FOLLOW)],
     "huge files: the moved line index forgets the length change"),
    ("F4", [(FRAME, "      if line0 == la:",
             "      if true:")],
     [unit(U_MARGIN)],
     "breakpoints: a glyph is drawn on every line of its range"),
    ("F5", [(FRAME, "    t.mapThrough(d.timeline.delta(t.version), now)",
             "    t.version = now")],
     [unit(U_DECO_FOLLOW)],
     "decorations: a line's decoration stays put when a line is typed above"),
    ("F6", [(FOLDING, "      if w <= own: break",
             "      if w <= own + 4: break")],
     [unit(U_FOLD)],
     "folding: a fold hides less than its block"),
    ("F7", [(FRAME, "    if z.afterLine >= line1: break",
             "    if z.afterLine >= line1 or true: break")],
     [unit(U_LAYOUT)],
     "view zones: the lines below a zone are not pushed down"),
    ("F8", [(FRAME, "    injectAfter(a, result)",
             "    discard a")],
     [unit(U_SPANS)],
     "inline values: the injected value chip is dropped"),
    ("F9", [(BRACKETS, "    elif doc[i] == close:\n      dec depth\n      if depth == 0: return i",
             "    elif doc[i] == close:\n      dec depth\n      if depth == 0: return -1")],
     [brackets(U_BRACKETS)],
     "editing: bracket matching from an opening bracket finds nothing"),
    ("F10", [(FRAME, "      dp[i][j] = if a[i] == b[j]: dp[i + 1][j + 1] + 1",
              "      dp[i][j] = if a[i] == b[j]: dp[i + 1][j + 1]")],
     [unit(U_DIFF)],
     "the unified diff: equal lines are not matched, every line reads changed"),
    ("F19", [(FRAME, "      if ranges and o.className.len > 0 and not o.isWholeLine and a != b:",
              "      if false:")],
     [unit("a range's class covers the range, not the line, when asked (Monaco's word marks)")],
     "the unified diff: a word mark is drawn across the whole line"),
    ("F18", [(FRAME, "  hidden.isHidden(min(afterLine, max(1, lineCount) - 1))",
              "  hidden.isHidden(afterLine - 1)")],
     [unit("a zone after the last hidden line stays, above the next visible one")],
     "view zones: a zone after a hidden line goes although the next line shows (Monaco keeps it)"),
    ("R39", [(FRAME, "    if not z.showInHidden and zoneHidden(hidden, lineCount, z.afterLine):",
              "    if zoneHidden(hidden, lineCount, z.afterLine):")],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: `showInHiddenAreas` is ignored, the bands above hidden lines vanish"),
    # --- the unified diff's model ----------------------------------------------
    ("F11", [(REGIONS, "      if atStart and not atEnd: n -= c",
              "      if atStart and not atEnd: n -= 0")],
     [regions("a run between changes keeps context at both ends")],
     "the unified diff: a collapsed region at the file's start hides its context too"),
    ("F12", [(REGIONS, "  r.visibleBottom = min(r.visibleBottom + max(0, count), r.maxVisibleBottom)",
              "  r.visibleBottom = r.visibleBottom + max(0, count)")],
     [regions("a press, Shift+Enter, the menu and showAll")],
     "the unified diff: revealing below takes lines the top already shows"),
    ("F13", [(REGIONS, "  clamp(start + lines, 0, r.maxVisibleTop)",
              "  clamp(start - lines, 0, r.maxVisibleTop)")],
     [regions("a drag reveals one line per line height, and a small move is a press")],
     "the unified diff: dragging the upper boundary down reveals nothing"),
    ("F14", [(REGIONS, "        dp[i][j] = if tok(a, ta[i]) == tok(b, tb[j]): dp[i + 1][j + 1] + 1",
              "        dp[i][j] = if tok(a, ta[i]) == tok(b, tb[j]): dp[i + 1][j + 1]")],
     [regions("only the words that changed are marked")],
     "the unified diff: equal words are not matched, every word reads changed"),
    ("F15", [(REGIONS, "        items.add (h.oldTo, 1, L - h.newFrom, 1, items.len, z.heightPx, false, z.showInHidden)",
              "        items.add (h.oldTo, 1, 0, 1, items.len, z.heightPx, false, z.showInHidden)")],
     [regions("an overlay block after an added line splits the spacer")],
     "the unified diff: a block under an added line is aligned above the added run"),
    ("F16", [(REGIONS, "    if nextH >= 0 and z.order > deletedOrder:",
              "    if false:")],
     [regions("a block right above a change goes below the removed lines")],
     "the unified diff: a block above a change is aligned above the removed lines"),
    ("F17", [(REGIONS, "  if fromTop < fromBottom: r.visibleTop = max(r.visibleTop, fromTop + 1)",
              "  if true: r.visibleTop = max(r.visibleTop, fromTop + 1)")],
     [regions("a caret on a hidden line shows it from the nearer end")],
     "the unified diff: a caret near a region's end reveals it from the top"),
    # --- the renderer ----------------------------------------------------------
    ("R1", [(EDITOR, '        discard ed.insertText($ev.data.to(cstring), "keyboard")',
             '        discard ev')],
     [browser("caseTypingReachesTheCore")],
     "text entry: the text area's input never reaches the core"),
    ("R2", [(EDITOR, '      discard ed.insertText(committed, "ime")',
             '      discard committed')],
     [browser("caseImeComposition")],
     "IME: a composition's commit is dropped"),
    ("R3", [(EDITOR, "  ed.textarea.value = cstring(lt)",
             "  ed.textarea.value = cstring\"\"")],
     [browser("caseScreenReader")],
     "accessibility: the screen reader reads no line"),
    ("R4", [(EDITOR, '  ta.setAttr("tabindex", "0")',
             '  ta.setAttr("tabindex", "-1")')],
     [browser("caseFocusOrder")],
     "accessibility: the editor is out of the focus order"),
    ("R5", [(EDITOR, "  .ct-shared-editor .selected-text, .ct-shared-editor.focused .selected-text { background: Highlight !important; }",
             "  .ct-shared-editor .unused { background: Highlight !important; }")],
     [browser("caseHighContrast")],
     "accessibility: a forced-colours theme keeps the theme's selection"),
    ("R6", [(EDITOR, "    action = ed.pointer.pressEditor(d, press)",
             "    discard press")],
     [browser("caseClicksAndDrags")],
     "editing: a press does not place the caret or select"),
    ("R7", [(EDITOR, "    for c in deco.lineClasses:",
             "    for c in newSeq[string]():")],
     [browser("caseDecorationsAndZones")],
     "decorations: a whole-line class (the execution line) is not drawn"),
    ("R8", [(EDITOR, "    let zt = lay.zoneTop(ZoneSpec(id: z.id, afterLine: z.afterLine,",
             "    let zt = 0 + 0 * lay.zoneTop(ZoneSpec(id: z.id, afterLine: z.afterLine,")],
     [browser("caseDecorationsAndZones")],
     "view zones: a zone is drawn at the top, not under its line"),
    ("R9", [(EDITOR, "          result.pe = peFoldToggle",
             "          result.pe = peGutterLineNumber")],
     [browser("caseFolding")],
     "folding: the chevron does not fold"),
    ("R10", [(EDITOR, "    ed.doc.offerClipboard(t)",
              "    discard t")],
     [browser("caseMultipleCursorsAndClipboard")],
     "clipboard: a paste inserts the core's register, not the clipboard"),
    ("R11", [(EDITOR, "      r = ed.find.setQuery(d, value)",
              "      discard value")],
     [browser("caseFindAndReplace")],
     "find: typing into the field does not search"),
    # Re-aimed 2026-12-01: Replace All moved into the shared session
    # (`find_vm.replaceAll`, codetracer ceb66876e); the desktop's arm now drops
    # the session's answer, so nothing is replaced, as the arm did before.
    ("R12", [(EDITOR, "    n = ed.find.replaceAll(d, int64(nowMs()))",
              "    n = 0")],
     [browser("caseFindAndReplace")],
     "replace: Replace All replaces nothing"),
    ("R13", [(EDITOR, "  ed.setScroll(ed.scrollTop + int(dy), ed.scrollLeft + int(dx))",
              "  discard dy")],
     [browser("caseBracketsAndWheel")],
     "huge files: the wheel does not scroll"),
    ("R14", [(EDITOR, "  ed.reconfigureIndentation()\n  ed.doc.setReadOnly(readOnly)",
              "  ed.reconfigureIndentation()")],
     [browser("caseReadOnlyRefusesText")],
     "read-only mode: a read-only editor takes text"),
    ("R15", [(EDITOR, "  DesignTokenHex[t][if ed.darkTheme: dmDark else: dmLight]",
              "  DesignTokenHex[t][if ed.darkTheme: dmLight else: dmDark]")],
     [browser("caseRendersTheDocument")],
     "highlighting / theming: the tokens are painted in the other mode's colours"),
    ("R16", [(EDITOR, "  let newLast0 = oldLast0 + lineDelta",
              "  let newLast0 = oldLast0")],
     [browser("caseRendersTheDocument"), browser("caseDecorationsAndZones")],
     "highlighting: a line-splitting edit keeps the stale tokens below it"),
    ("R19", [(EDITOR, "    ed.glyphLayer.appendChild(ed.glyphCell(line1, top, deco))",
              "    discard ed.glyphCell(line1, top, deco)")],
     [browser("caseDecorationsAndZones")],
     "decorations: the glyph decorations are not in Monaco's glyph layer"),
    ("R20", [(EDITOR, '  discard ed.findWidget.classList.add(cstring"visible")',
              '  discard ed.findWidget')],
     [browser("caseFindAndReplace")],
     "find: the open widget lacks Monaco's `visible` class"),
    ("R21", [(EDITOR, "  if ed.scrollBeyondLastLine:\n    result += max(0, ed.textViewportHeight - ed.lineHeight - ed.paddingBottomPx)",
              "  if false:\n    result += max(0, ed.textViewportHeight - ed.lineHeight - ed.paddingBottomPx)")],
     [browser("caseScrollRangeAndViewState")],
     "scrolling: `scrollBeyondLastLine` is ignored"),
    ("A2", [(FACADE, "        ranges.add spanRange(clamp(int(jsNum(pair[0])), 0, size),\n                             clamp(int(jsNum(pair[1])), 0, size))",
             "        discard pair")],
     [browser("caseScrollRangeAndViewState")],
     "view state: a restored view state drops the selections"),
    ("R22", [(EDITOR, "            if b > a and xr >= (a + b) / 2 - 1.0: byteCol = nextCol",
              "            if b > a and xr >= b: byteCol = nextCol")],
     [browser("caseClicksAndDrags")],
     "pointer: a press on a character's middle leaves the caret before it"),
    ("R23", [(EDITOR, "    else:\n      w.node.setStyle(\"top\", cstring($w.top & \"px\"))\n      w.node.setStyle(\"transform\", \"none\")",
              "    else:\n      w.node.setStyle(\"top\", cstring($(w.top + ed.lineHeight) & \"px\"))\n      w.node.setStyle(\"transform\", \"none\")")],
     [browser("caseDecorationsAndZones")],
     "content widgets: an EXACT widget is drawn under its line"),
    ("R24", [(EDITOR, '      w.node.setStyle("visibility", "hidden")',
              '      discard 0')],
     [browser("caseDecorationsAndZones")],
     "content widgets: a widget off the view stays shown"),
    ("R17", [(DIFF, "      d.deletedZoneIds.add d.modified.addZone(spec)",
              "      discard spec")],
     [browser("caseUnifiedDiff")],
     "the unified diff: the removed lines are not drawn"),
    ("R18", [(DIFF, '      modReqs.add wholeLine(d.modified, k, "line-insert", "gutter-insert")',
              '      discard k')],
     [browser("caseUnifiedDiff")],
     "the unified diff: the added lines are not marked"),
    ("R25", [(DIFF, "  d.modified.hiddenAreas = mergeSpans(modHidden, [])",
              "  d.modified.hiddenAreas = @[]")],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: a collapsed region's lines are still drawn"),
    ("R26", [(DIFF, "  else: d.keepBoundaryAt(index, proc(rr: var UnchangedRegion) = rr.showMoreBelow(n))",
              "  else: discard n")],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: a press on the lower boundary reveals nothing"),
    ("R41", [(DIFF, '                       gesture = "DoubleClick")',
              '                       gesture = "Click")')],
     [browser("caseUnifiedDiffBandPresses")],
     "the unified diff: a single press on the band's label unfolds it (Monaco's unfolds on a double click)"),
    ("R42", [(DIFF, "    if d.handleDragged:",
              "    if false:")],
     [browser("caseUnifiedDiffBandPresses")],
     "the unified diff: the click that ends a boundary drag reveals more lines"),
    ("R43", [(DIFF, '  bindElementOperation(unfold, "diff.show-unchanged-region", unfoldRegion)',
              '  discard unfold')],
     [browser("caseUnifiedDiffBandPresses")],
     "the unified diff: the band's unfold control carries no operation, a press on it does nothing"),
    ("R27", [(DIFF, "      d.regionAction(index, proc(rr: var UnchangedRegion) = rr.visibleTop = v)",
              "      discard v")],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: dragging the upper boundary reveals nothing"),
    ("R28", [(DIFF, '    for s in inner.inserted: modReqs.add inline(d.modified, s, "char-insert")',
              '    discard inner.inserted')],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: the inserted words are not marked"),
    ("R29", [(DIFF, "        discard row.appendChild(d.original.lineContentElement(k + 1, marks))",
              "        row.textContent = cstring(d.oldLines[k])")],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: the removed lines are drawn without colours or word marks"),
    ("R30", [(DIFF, "    d.spacerIds.add d.original.addZone(spec)",
              "    discard spec")],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: the old revision's numbers drift from their lines"),
    ("R31", [(DIFF, "      d.original.setScroll(d.modified.scrollTop, 0)",
              "      discard 0")],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: the old revision does not scroll with the new one"),
    ("R32", [(DIFF, '  b.label.textContent = cstring($r.hiddenCount & " hidden lines")',
              '  b.label.textContent = cstring($r.lineCount & " hidden lines")')],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: the band counts the region, not what it still hides"),
    ("R33", [(EDITOR, "  verticalLayout(ed.index.lineCount, ed.lineHeight, ed.allHidden, zs,",
              "  verticalLayout(ed.index.lineCount, ed.lineHeight, hiddenRanges(ed.index, ed.doc.state.doc, ed.doc.state.folded), zs,")],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: the editor's layout ignores its hidden areas"),
    ("R34", [(EDITOR, '  zl.styleBox([("position", "absolute"), ("width", "100%"), ("z-index", "1")])',
              '  zl.styleBox([("position", "absolute"), ("width", "100%")])')],
     [browser("caseUnifiedDiffRegions")],
     "view zones: a zone's controls lie under the text layer and take no press"),
    ("R35", [(EDITOR, '    cls = "mtk" & $(ord(s.tokenClass) - ord(tcPlain) + 1) & " mtk-" & $s.tokenClass',
              '    cls = "mtk-" & $s.tokenClass')],
     [browser("caseUnifiedDiffRegions")],
     "highlighting: the tokens lack Monaco's numbered classes the review counts"),
    ("R36", [(EDITOR, '  if ed.monacoGutter or ed.embeddedField: ed.optInt("glyphMargin", GlyphMarginPx)\n  else: GlyphMarginPx',
              '  GlyphMarginPx')],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: `glyphMargin: false` still draws the glyph lane"),
    ("R37", [(EDITOR, '      discard callFn(z.spec["onDomNodeTop"], toJs(top))',
              '      discard top')],
     [browser("caseUnifiedDiffRegions")],
     "view zones: a zone's `onDomNodeTop` is never told, its overlay stays put"),
    ("R38", [(EDITOR, "  discard guard.insertBefore(ta, guard.firstChild)",
              "  guard.appendChild(ta)")],
     [browser("caseUnifiedDiffRegions")],
     "focus order: Tab from the text leaves the editor before a zone's controls and the bands"),
    ("A4", [(FACADE, "    ed.flushRender()\n    let t = ed.lineText(line)",
             "    let t = ed.lineText(line)")],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: a column measured before the next frame reads the empty editor"),
    ("R40", [(EDITOR, '  if language == "nim" or lowerExtension(path) in [".nim", ".nims", ".nimble"]:',
              '  if false:')],
     [browser("caseNimColours")],
     "highlighting: a Nim file (a Nim commit's diff) is drawn plain"),
    ("R41", [(EDITOR, "                       toJs(false)).to(bool):\n    result += ed.horizontalScrollbarPx",
              "                       toJs(false)).to(bool):\n    discard")],
     [browser("caseContentHeightAsMonaco")],
     "scrolling: the horizontal scrollbar is not in the content height, so the last line rests under it"),
    ("R42", [(EDITOR, "    ed.maxLineWidthPx = max(ed.maxLineWidthPx, drawnWidth)",
              "    ed.maxLineWidthPx = drawnWidth")],
     [browser("caseContentHeightAsMonaco")],
     "scrolling: a wide line scrolled out of the view stops counting, as Monaco's widest drawn line does not"),
    ("R43", [(EDITOR, "  let failed = tryCall(f, ev)\n  if not isNilOrUndef(failed): unexpectedErrorHandler(failed[\"error\"])",
              "  discard callFn(f, ev)")],
     [browser("caseContentHeightAsMonaco")],
     "events: a listener that throws stops the code that fired the event"),
    ("R44", [(EDITOR, "  ed.scheduleTextarea()\n  ed.root.setAttr(\"data-ct-scrollbar-visibility\", cstring($sbVis))",
              "  ed.updateTextarea()\n  ed.root.setAttr(\"data-ct-scrollbar-visibility\", cstring($sbVis))")],
     [browser("caseJumpLaysOutOnce")],
     "performance: the text area is synced inside the frame, its x read after the frame's last write, laying the view out twice"),
    ("R45", [(EDITOR, "  let lexer = lexerForLanguage(\"\", language)\n  if lexer == lxNone: return nil\n  result = jsArray()",
              "  let lexer = lexerForLanguage(\"\", language)\n  if true: return nil\n  result = jsArray()")],
     [browser("caseTokenizeAndLanguageAsMonaco")],
     "Monaco's tokenizer: the page's monaco.editor.tokenize leaves a shared editor's language to a Monaco that never loaded it"),
    ("A5", [(FACADE, "  if id.len == 0 or not monacoRegistersLanguage(cstring(id)): cstring\"plaintext\"",
             "  if id.len == 0: cstring\"plaintext\"")],
     [browser("caseTokenizeAndLanguageAsMonaco")],
     "Monaco's language id: a model in a language no language registered reports it, not plaintext"),
    ("R46", [(EDITOR, "  ed.findWidget.setStyle(\"max-width\",", "  ed.findWidget.setStyle(\"x-max-width\",")],
     [browser("caseFindWidgetAsMonaco")],
     "find widget: a narrow editor's find widget reaches past its left edge"),
    ("R47", [(EDITOR, "  ed.findWidget.setStyle(\"width\", cstring($FindWidgetInitialWidthPx & \"px\"))", "  discard 0"),
             (EDITOR, "  w.setStyle(\"width\", cstring($FindWidgetInitialWidthPx & \"px\"))", "  discard 0")],
     [browser("caseFindWidgetAsMonaco")],
     "find widget: the widget is as wide as its contents, not Monaco's 419 px"),
    ("S1", [(SURFACE, "  if sharedEditorEnabled(config):",
             "  if false:")],
     [browser("caseEditorSurfaces")],
     "editor surfaces: a tracepoint / expansion / low-level / workspace editor is Monaco's under the setting"),
    ("S2", [(SURFACE, "  let readOnly = not isNilOrUndef(options[\"readOnly\"]) and options[\"readOnly\"].to(bool)",
             "  let readOnly = true")],
     [browser("caseEditorSurfaces")],
     "editor surfaces: a writable surface (the tracepoint editor) is made read-only"),
    ("S3", [(EDITOR, '  if kind != cstring"fn": return cstring($line1)',
             '  discard kind')],
     [browser("caseEditorSurfaces")],
     "editor surfaces: Monaco's string `lineNumbers` (\"on\") is called as a function"),
    ("A3", [(FACADE, '  f["onDidContentSizeChange"] = proc(h: JsObject): JsObject = ed.on("contentSize", h)',
             '  f["onDidContentSizeChange"] = proc(h: JsObject): JsObject = ed.on("layout", h)')],
     [browser("caseUnifiedDiffRegions")],
     "the unified diff: a region opened does not tell the document section to grow"),
    # --- Monaco's API over the core ---------------------------------------------
    ("A1", [(FACADE, '        """, markers, """(model, owner, all); return; }',
             '        return; }')],
     [lsp("caseDiagnostics")],
     "LSP diagnostics: the router's markers never reach the shared editor"),
    # --- the language features --------------------------------------------------
    ("L1", [(LSP, "        if t.len > 0: parts.add t",
             "        discard t")],
     [lsp("caseHover")],
     "LSP hover: the server's hover is not shown"),
    ("L2", [(LSP, "  if targetUri == uri:\n    let off = st.ed.offsetOfLsp(rng[\"start\"])",
             "  if targetUri == uri:\n    let off = st.ed.doc.state.primaryHead")],
     [lsp("caseDefinition")],
     "LSP go to definition: the caret does not move"),
    ("L3", [(LSP, "    if prefix.len > 0 and not label.toLowerAscii.startsWith(prefix.toLowerAscii):",
             "    if prefix.len > 0 and label.toLowerAscii.startsWith(prefix.toLowerAscii):")],
     [lsp("caseCompletion")],
     "LSP completion: the items matching the typed prefix are dropped"),
    ("L5", [(LSP, "    discard st.goToDefinition(at)))",
             "    discard at))")],
     [lsp("caseCtrlClickDefinition")],
     "LSP go to definition: Ctrl+click on a symbol does nothing"),
    ("L4", [(LSP, "      start += ds",
             "      start = ds")],
     [lsp("caseSemanticTokens")],
     "Nim semantic tokens: a token's start is decoded absolute, not relative"),
    ("L6", [(LSP, "  if not semanticEnabled(ed): return",
             "  discard semanticEnabled(ed)")],
     [lsp("caseSemanticTokens")],
     "semantic tokens are asked for although Monaco's option is off"),
]


def chromium_run(self, suite, test_filter):
    """A browser suite: compiled with `nim js` and the renderer-chromium
    lane's flags, run in headless Chromium, `test_filter` naming its cases."""
    self.nimcache.mkdir(parents=True, exist_ok=True)
    stem = Path(suite).stem
    js = self.nimcache / f"{stem}.js"
    flags = engine.lane_flags("renderer-chromium")
    p = subprocess.run(
        ["nim", "js", "--hints:off", "--warnings:off",
         f"--nimcache:{self.nimcache}/{stem}", f"-o:{js}"] + flags + [suite],
        cwd=engine.REPO, capture_output=True, text=True, timeout=engine.TIMEOUT)
    if p.returncode != 0:
        return "DID-NOT-COMPILE", []
    env = dict(os.environ, CT_CHROMIUM_ONLY=test_filter or "",
               CT_CHROMIUM_SUITE_TIMEOUT_MS="900000")
    try:
        p = subprocess.run(["node", "src/frontend/tests/chromium-run.mjs", str(js)],
                           cwd=engine.REPO, capture_output=True, text=True,
                           timeout=engine.TIMEOUT, env=env)
    except subprocess.TimeoutExpired:
        return "HUNG", []
    out = (p.stdout or "") + (p.stderr or "")
    failures = [engine.portable_cause(ln.strip().split("Check failed: ", 1)[1])
                for ln in out.splitlines() if "Check failed: " in ln]
    if p.returncode == 0:
        return ("GREEN", failures) if out.count("[OK]") > 0 else ("RAN-NOTHING", [])
    if not failures:
        failures = [ln.strip() for ln in out.splitlines() if "[FAILED]" in ln][:1]
    return "RED", failures


class Harness(engine.Harness):
    def run_suite(self, suite, test_filter):
        if suite.endswith("_chromium_test.nim"):
            return chromium_run(self, suite, test_filter)
        return super().run_suite(suite, test_filter)


HARNESS = Harness("plat67-shared-editor", HERE, SUBJECTS, SUITES, ARMS,
                  IN_BINARY)

if __name__ == "__main__":
    sys.exit(HARNESS.main(sys.argv[1:], globals()))
