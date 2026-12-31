## ui/shared_editor.nim — the shared editing core on the desktop, drawn as DOM.
##
## The desktop's editor pane has two editors behind the developer setting
## `sharedEditor` (`ui/shared_editor_flag`): Monaco, the default, and this
## one — the editing core the terminal draws as cells and GPUI as elements
## (`viewmodel/editing_core`, Editor-ViewModel.md §3.2), drawn here as the
## browser's own elements.
##
## ## THE CONTRACT IS MONACO'S API
##
## `ui/editor`, `ui/flow`, `ui/trace` and the LSP router drive the editor
## through the part of Monaco's `ICodeEditor` they use (`lib/monaco_lib
## .MonacoEditor`): decorations, view zones, content widgets, reveal, the
## mouse and content events. This module answers that API (`facadeOf`) over
## the shared core, so the pane chooses an editor at ONE call
## (`editor.initMonacoForEditor`) and everything else in the desktop — the
## flow panel, the tracepoint editors, the value chips, the gutter's
## breakpoints, the context menu — runs unchanged against either. That is
## also what makes "drop Monaco later" a deletion rather than a port.
##
## The DOM keeps Monaco's structure and class names (`monaco-editor`,
## `.margin-view-overlays`, `.view-lines > .view-line`, `.view-overlays`,
## `.view-zones`, `.cursors-layer`, `.inputarea`), so the desktop's
## stylesheets, its theme's CSS variables and the Playwright page objects
## read either editor alike.
##
## ## WHAT IS THE CORE'S
##
## The text, the selections, every editing operation, undo, folding state,
## the modal state (Vim / Kakoune) and the pointer's meaning are the core's:
## keys reach `EditingDocument.applyKey` / `applyResolved` (through
## `ui/key_router`, PLAT-64's router), presses reach `editor_pointer
## .pressEditor`, composition and clipboard text reach the `insert-text` and
## `clipboard-paste` operations. The decorations live in the core's
## `DecorationSet` (`view_vocabulary/editor_dom_frame.DecorationTable`) and
## move through edits by its mapping. The syntax colours are the Monarch
## runner's (`lexical.tokenRuns`, PLAT-47). Nothing here edits text itself.
##
## ## NO MOCKS
##
## The renderer suites (`tests/shared_editor_chromium_test.nim`) run this
## module in a real Chromium page against the real core.

import std/[jsffi, tables, strutils, math]

import ../viewmodel/editing_core
import ../viewmodel/editor/[selection, document_version, change_set]
from ../viewmodel/editor/operations import prepareStepBytes
import ../viewmodel/input/editor_pointer
import ../viewmodel/keymap/[editing_keymap, context_keys, base_keymaps]
import ../view_vocabulary/editor_dom_frame
from ../view_vocabulary/editor_replay_classes import BranchMarkClasses
from ../../common/flow_condition_types import isConditionMarkClass
from ../view_vocabulary/diff_regions import mergeSpans
import ../viewmodel/viewmodels/find_vm
import ../viewmodel/viewmodels/editor_chrome_settings
import ../viewmodel/viewmodels/[editor_settings, editor_display]
import ../viewmodel/editor/find_match
from ../viewmodel/viewmodels/word_wrap_setting import parseWordWrapMode,
  wrapColumnsFor, wrapRowsOf, rowOfByte, wrapSettingsFor, DefaultWordWrapColumn,
  DisplayRow
import ../viewmodel/syntax/[lexical, token_class]
from ../viewmodel/syntax/monarch import addMonarchDefinitions
import ../tui/app/theme/editor_theme
import ../styles/generated/design_tokens
import ../lib/gutter_icons

export editor_dom_frame.DecoOptions, editor_chrome_settings

# ---------------------------------------------------------------------------
# JavaScript helpers
# ---------------------------------------------------------------------------

proc jsNew(): JsObject {.importjs: "({})@".}
proc jsArray(): JsObject {.importjs: "([])@".}
proc jsPush(a, v: JsObject) {.importjs: "#.push(#)".}
proc jsLen(a: JsObject): int {.importjs: "(#.length|0)".}
proc createEl(tag: cstring): JsObject {.importjs: "document.createElement(#)".}
proc createSvgEl(tag: cstring): JsObject {.importjs: "document.createElementNS('http://www.w3.org/2000/svg', #)".}
proc createText(s: cstring): JsObject {.importjs: "document.createTextNode(#)".}
proc appendChild(p, c: JsObject) {.importjs: "#.appendChild(#)".}
proc removeEl(e: JsObject) {.importjs: "((e) => e && e.parentNode && e.parentNode.removeChild(e))(#)".}
proc clearChildren(e: JsObject) {.importjs: "(#.textContent = '')".}
proc syncChildren(parent: JsObject; want: JsObject) {.importjs: """
  (function(p, w){
    const keep = new Set(w);
    for (const c of Array.from(p.childNodes)) if (!keep.has(c)) p.removeChild(c);
    let cur = p.firstChild;
    for (const n of w) {
      if (n === cur) cur = cur.nextSibling;
      else p.insertBefore(n, cur);
    }
  })(#, #)""".}
  ## Make `parent`'s children exactly the nodes of the JS array `want`, in
  ## order, moving or removing only what differs: a node that stays in place
  ## is not re-attached, so the browser keeps its style and layout.
proc setAttr(e: JsObject; k, v: cstring) {.importjs: "#.setAttribute(#, #)".}
proc setStyle(e: JsObject; k, v: cstring) {.importjs: "#.style.setProperty(#, #)".}
proc setClass(e: JsObject; v: cstring) {.importjs: "(#.className = #)".}
proc setHtml(e: JsObject; v: cstring) {.importjs: "(#.innerHTML = #)".}
proc setText(e: JsObject; v: cstring) {.importjs: "(#.textContent = #)".}
proc addListener(e: JsObject; ev: cstring; f: proc(ev: JsObject);
                 capture = false) {.importjs: "#.addEventListener(#, #, #)".}
proc removeListener(e: JsObject; ev: cstring; f: proc(ev: JsObject);
                    capture = false) {.importjs: "#.removeEventListener(#, #, #)".}
proc rectOf(e: JsObject): JsObject {.importjs: "#.getBoundingClientRect()".}
proc nowMs(): float {.importjs: "Date.now()@".}
proc eventTimeMs(ev: JsObject): float {.importjs:
  "(Date.now() - Math.max(0, performance.now() - (#.timeStamp || performance.now())))".}
  ## When the event happened, on `Date.now()`'s clock: a loaded renderer
  ## runs the handler late, and a double press's halves are counted by when
  ## the user pressed, as the platform counts them.
proc jsNum(v: JsObject): float {.importjs: "Number(#)".}
proc isNilOrUndef(v: JsObject): bool {.importjs: "(# == null)".}
proc callFn(f: JsObject; a: JsObject): JsObject {.importjs: "#(#)".}
proc callFn0(f: JsObject): JsObject {.importjs: "#()".}
proc callMethod0(o: JsObject; name: cstring): JsObject {.importjs: "#[#]()".}
proc hasFn(o: JsObject; name: cstring): bool {.importjs:
  "((o, n) => o != null && typeof o[n] === 'function')(#, #)".}
proc docActive(): JsObject {.importjs: "(document.activeElement)@".}
proc contains(a, b: JsObject): bool {.importjs: "((a, b) => !!a && !!b && a.contains(b))(#, #)".}
proc queueRender(f: proc()) {.importjs: "queueMicrotask(#)".}
proc rafLater(f: proc()) {.importjs: "((f) => (typeof requestAnimationFrame === 'function') ? requestAnimationFrame(f) : setTimeout(f, 16))(#)".}
proc setTimeoutJs(f: proc(); ms: int): int {.importjs: "setTimeout(#, #)".}
proc idleSlice(f: proc(remainingMs: float)) {.importjs:
  "((f) => (typeof requestIdleCallback === 'function') ? requestIdleCallback((d) => f(d.timeRemaining())) : setTimeout(() => f(5), 0))(#)".}
proc perfNowMs(): float {.importjs: "performance.now()".}
proc caretRangeAt(x, y: float): JsObject {.importjs: """
  (function(x, y){
    if (document.caretRangeFromPoint) return document.caretRangeFromPoint(x, y);
    if (document.caretPositionFromPoint) {
      const p = document.caretPositionFromPoint(x, y);
      return p ? {startContainer: p.offsetNode, startOffset: p.offset} : null;
    }
    return null;
  })(#, #)""".}
proc textNodeX(node: JsObject; offset: int): float {.importjs: """
  (function(node, offset){
    const r = document.createRange();
    const len = node.length || 0;
    const o = Math.max(0, Math.min(offset, len));
    r.setStart(node, o); r.setEnd(node, o);
    const rects = r.getClientRects();
    if (rects.length > 0) return rects[0].left;
    if (len > 0) {
      const r2 = document.createRange();
      if (o >= len) { r2.setStart(node, len - 1); r2.setEnd(node, len); return r2.getBoundingClientRect().right; }
      r2.setStart(node, o); r2.setEnd(node, o + 1); return r2.getBoundingClientRect().left;
    }
    return node.parentNode ? node.parentNode.getBoundingClientRect().left : 0;
  })(#, #)""".}
proc utf16Len(s: cstring): int {.importjs: "(#.length)".}
proc jsStr(v: JsObject): cstring {.importjs: "String(#)".}
proc toCs(s: string): cstring = cstring(s)

const
  ## Monaco's `MouseTargetType`.
  mtUnknown = 0
  mtTextarea = 1
  mtGutterGlyphMargin = 2
  mtGutterLineNumbers = 3
  mtGutterLineDecorations = 4
  mtGutterViewZone = 5
  mtContentText = 6
  mtContentEmpty = 7
  mtContentViewZone = 8
  mtContentWidget = 9
  mtScrollbar = 11
  mtOverlayWidget = 12

  GlyphInsetPx = 4
    ## Clear space left of the breakpoint / tracepoint marks, so a mark (and a
    ## tracepoint's ring) never touches the editor's left edge (Nikolay,
    ## 2026-12-14). The lane grows by it; the marks keep their 12px slot.
  GlyphGapPx = 4
    ## Clear space right of the marks, before the current line's triangle: a
    ## tracepoint's ring overlapped it by about 1.4px; 4px leaves at least 2px
    ## between the ring and the triangle (3.5px from a plain dot) (Nikolay, 2026-12-14).
  GlyphMarginPx = GlyphInsetPx + 12 + GlyphGapPx
  LineDecorationsPx = 6
  FoldingPx = 19
  GutterPointerPadPx = 10
  GutterTextGapPx* = 10
  ScrollbarPx* = 12
    ## The vertical scrollbar's strip, right of the text (Nikolay, 2026-12-18;
    ## was 10). The handle inside stays PANEL_SCROLLBAR_SIZE (8px,
    ## text_editor.styl), flush with the edge.
  HScrollbarPx* = 14
    ## The horizontal scrollbar's strip, under the text (Nikolay, 2026-12-18;
    ## was 12, Monaco's `horizontalScrollbarSize` default). Handle as above.
  ScrollbarNearPx* = 32
    ## How close to the right or bottom edge the pointer comes before the
    ## scrollbar's handle on that edge doubles in thickness (Nikolay,
    ## 2026-12-18): a 16px handle and 16px more of approach.
  # Exact Microsoft VS Code Codicon `chevron-right` (U+EAB6) and `chevron-down`
  # (U+EAB4) filled vector outlines extracted from Monaco's embedded codicon.ttf
  # (`viewBox="0 0 16 16"`), so SharedEditor fold/unfold chevrons match Monaco
  # pixel-for-pixel even on pages that do not load Monaco's codicon font.
  FoldChevronCollapsedPath = "M10.08 8.0L5.707 3.68L6.347 3.04L10.987 7.733L10.987 8.32L6.347 13.013L5.707 12.373Z"
  FoldChevronExpandedPath = "M8.0 10.08L12.32 5.707L12.96 6.347L8.267 10.987L7.68 10.987L2.987 6.347L3.627 5.707Z"
  SharedEditorAttribute* = "data-ct-shared-editor"
    ## On the editor's root: present on the shared editor, never on Monaco's.
  DesktopDelivery* = KeyDelivery(frontEnd: feDesktop, platform: hostPlatform(),
                                 keyProtocol: kpNative)

# ---------------------------------------------------------------------------
# The editor
# ---------------------------------------------------------------------------

type
  ZoneRec = object
    id: int
    afterLine: int
    heightPx: int
    order: int
    showInHidden: bool
    domNode: JsObject
    marginNode: JsObject
    spec: JsObject

  WidgetRec = object
    widget: JsObject
    node: JsObject
    overlay: bool

  Listener = object
    id: int
    f: JsObject

  SharedEditor* = ref object
    id*: int
    doc*: EditingDocument
    index: LineIndex
    decos*: DecorationTable
    path*: string
    languageId*: string
    lexer: LexerId
    readOnly*: bool
    options*: JsObject
    settings*: EditorSettings
      ## The editor settings it was made with (`reconfigureIndentation`).
    lineNumbersFn: JsObject
    darkTheme*: bool
    # DOM
    host*, root*, guard, margin, marginOverlays, glyphMargin, glyphLayer, gutterSeparator,
      scrollable, linesContent, overlays, zonesLayer, fullWidthZonesLayer,
      linesLayer, widgetsLayer, cursorsLayer,
      textarea*, vbar, overviewRuler, vslider, hbar, hslider, overlayWidgetsLayer,
      measureSpan, vbarRows: JsObject
    drawnLines: Table[(int, int), tuple[sig: string, node: JsObject]]
    drawnLineInputs: Table[int, tuple[key: string, rows: int]]
      ## Per drawn line, everything its rows are drawn from (`render`): when
      ## it is unchanged the rows are kept without cutting the line into
      ## spans again.
    lineSpansBuilt*: int
      ## Lines `render` cut into spans, for a suite to count.
      ## The `.view-line` drawn for `(line1, row)` and everything it was drawn
      ## from (`render`): a row whose inputs did not change keeps its node.
    drawnGutter: Table[int, tuple[sig: string, node: JsObject]]
      ## The same for each line's margin row.
    chromeSettings*: EditorChromeSettings
    gitDiffLines*: Table[int, OverviewMarkerKind]
      ## Optional explicit 1-based line -> git diff marker kind map, feeding
      ## both the gutter VCS stripe and the scrollbar overview ruler.
    gutterDiagnostics*: Table[int, GutterDiagnosticKind]
      ## Optional explicit 1-based line -> diagnostic/quick-fix icon kind for
      ## the IDE-Full gutter lane (also auto-populated from `markers` when not
      ## explicitly overridden).
    lineHeight*: int
    charWidth*: float
    monospace*: bool
    fontMeasured: bool
      ## Whether `measureFont` has read the font in a laid-out editor: one
      ## made in a hidden pane measures nothing, and is measured again when
      ## it is first drawn.
      ## Whether the editor font gives every printable ASCII character the
      ## same advance (`measureFont`): then a column of an ASCII line is at
      ## column × `charWidth`, read without a layout (Monaco's fast
      ## rendered view line does the same).
    domMeasures*: int
      ## Columns `xOfByteCol` measured in the browser, for a suite to count.
    fontSize*: int
    gutterPx*: int
    numberChars: int
    scrollTop*, scrollLeft*: int
    width*, height*: int
    contentWidthPx: int
    maxLineWidthPx: int
      ## Monaco's `ViewLines._maxLineWidth`: the widest line drawn since the
      ## editor was laid out, which decides whether its horizontal scrollbar
      ## shows.
    vbarHiddenByOption: bool
      ## The scrollbar setting is `never` only because Monaco's
      ## `scrollbar.vertical: "hidden"` said so, which is about the VERTICAL
      ## bar: the horizontal one still shows while a line is longer than the
      ## view (a whole-commit Unified Diff's sections, which leave their
      ## up-and-down scroll to the document; Nikolay, 2026-12-21).
    zones: seq[ZoneRec]
    nextZoneId: int
    widgets: seq[WidgetRec]
    listeners: Table[string, seq[Listener]]
    nextListenerId: int
    # tokens
    contexts: seq[string]
    farRuns: Table[int, tuple[lexer: LexerId; text, ctx: string; runs: seq[TokenRun]]]
      ## The tokens of a drawn line the tokenizer has not reached yet, from
      ## the nearest state (`lineTokenRuns`), kept with the text and state
      ## they were made from: tokens depend on nothing else, so an unchanged
      ## line is not tokenized again on every frame while the background
      ## tokenizer catches up.
    lineRuns: seq[seq[TokenRun]]
      ## lineRuns[i]: line i's tokens, valid for i < contextsValid.
    contextsValid: int
      ## contexts[0 .. contextsValid] are the tokenizer states at the start of
      ## those lines.
    tokenDeadline: float
    tokenBudgetMs*: float
      ## How long a frame, or a background slice, tokenizes ahead
      ## (`TokenBudgetMs`; a suite sets it to make the budget independent of
      ## the host's speed).
      ## When the current frame stops tokenizing ahead (`contextAt`): one
      ## budget per frame, not per line.
    tokensBehind: bool
      ## A line of the frame was drawn from a state the tokenizer had not
      ## reached; `tokenizeInBackground` catches up and redraws.
    tokenTimerQueued: bool
    linesRetokenized*: int
    prepareQueued: bool
    preparedDerivations*: int
      ## Times the editing core finished deriving the document ahead of its
      ## first key (`schedulePrepare`), for a suite to count.
    prepareSlices*: int
      ## Idle slices that prepared the document, and the most core steps and
      ## the most bytes one step read: the work a slice holds the page for.
    prepareSliceMaxSteps*: int
    prepareStepMaxBytes*: int
    farLinesTokenized*: int
    taDrawn: tuple[value, label, top, left: string; selFrom, selTo, lineHeight: int;
                   readOnly: bool]
      ## What `updateTextarea` last wrote to the hidden text area, so a frame
      ## that changes none of it writes nothing (each write is work for the
      ## browser: a value or selection write re-lays the text area, an
      ## aria-label write updates the accessibility tree).
    textareaWrites*: int
    textareaQueued: bool
      ## A text-area sync is waiting for the next animation frame
      ## (`scheduleTextarea`).
    textareaSyncs*: int
      ## Deferred text-area syncs run, for a suite to count (several keys in
      ## one frame are one sync).
      ## The text area writes made, for a suite to count.
      ## Drawn lines tokenized from the nearest state (`lineTokenRuns`), for
      ## a suite to count.
      ## How many lines the last document change re-tokenized
      ## (`retokenizeChange`) — what the huge-file case holds a keystroke to.
    # input
    pointer*: EditorPointerState
    scrollbarDragging: bool
    hScrollbarDragging: bool
    nearVbar, nearHbar: bool
      ## The pointer is within `ScrollbarNearPx` of the right / bottom edge:
      ## the root carries `ct-near-vbar` / `ct-near-hbar`, and the handle on
      ## that edge is drawn twice as thick (text_editor.styl).
    focused*: bool
    composing*: bool
    renderQueued: bool
    disposed*: bool
    model*: JsObject
    facade*: JsObject
    visible*: seq[int]
      ## the 1-based lines drawn by the last render
    contextKeys: Table[string, JsObject]
    markers*: seq[tuple[severity: int; line, col, endLine, endCol: int;
                       message: string]]
    actions: Table[string, JsObject]
    lastVersionSeen: DocumentVersion
    revealOnRender: bool
    lastCaretLine: int
    hoverDeco: string
    renders*: int
    renderPhase*: cstring
      ## The phase of `render` running: "write", "read", "write-measured",
      ## or "" between frames (a JS string, so a page can read it). A layout read outside "read" is a forced
      ## layout; the browser suite counts them.
      ## How many frames were drawn (a suite reads it).
    find*: FindVM
      ## The editor's find session — the shared one the terminal and GPUI
      ## run (`viewmodels/find_vm`, Find-And-Incremental-Search.md).
    findScanQueued: bool
      ## A frame of the session's bounded scan is queued (`pumpFindScan`).
    findWidget*, findInput*, replaceInput*, findCount: JsObject
    keyInterceptor*: proc(name: string): bool
      ## A widget that owns some keys while it is open (the suggestion list):
      ## asked first, by the key router, for a key in the text area.
    wrapCols*: int
      ## Soft wrap: view columns per display row, 0 when the editor does not
      ## wrap — from the `wordWrap` / `wordWrapColumn` options
      ## (`ui/word_wrap`), at the text area's width (`updateWrapCols`).
    wrapRows: seq[int]
    wrapRowsVersion: DocumentVersion
    wrapRowsCols: int
    wrapRowsLen: int
      ## `wrapRows` (each line's row count) for the document version, the
      ## columns and the text length it was counted at.
    onZonesChanged*: proc()
      ## Told after a view zone is added, removed or laid out again (the
      ## unified diff aligns the old revision with the new one's zones).
    hiddenAreas*: seq[tuple[first, last: int]]
      ## Monaco's `setHiddenAreas`: 0-based lines drawn as if folded away,
      ## with no fold control (the unified diff's collapsed regions).
    hiddenRangesSeen: seq[tuple[first, last: int]]
      ## Last rendered hidden ranges (`allHidden`), used to emit `"hiddenAreas"`
      ## whenever folding or hidden areas change.
    onHiddenLine*: proc(line1: int): bool
      ## Asked when the caret is revealed on a hidden area's line: the owner
      ## of the areas shows it (Monaco's diff editor reveals the region).
    embeddedField*: bool
      ## A one-purpose field inside another view (the tracepoint editor): the
      ## desktop's key facts stay the view's around it, as they stay the
      ## source view's around Monaco's tracepoint editor, so its Ctrl+Enter
      ## runs the trace rather than opening a line.
    monacoGutter*: bool
      ## Size the gutter from Monaco's `glyphMargin`, `folding` and
      ## `lineDecorationsWidth` options (the unified diff's editors); the
      ## source editor keeps its fixed lanes.
    contentSizeSeen: tuple[h, w: int]
    semanticVersion*: DocumentVersion
    semanticSpans*: Table[int, seq[tuple[fromCol, toCol: int; cls: string]]]
      ## A language server's semantic tokens on the drawn lines, by 0-based
      ## line, as byte columns and the class that paints the token type —
      ## valid for `semanticVersion` only.

var
  sharedEditors*: seq[SharedEditor] = @[]
    ## Every live shared editor, newest last.
  nextEditorId = 1
  onSharedEditorFocus*: proc(ed: SharedEditor) = nil

proc sameString(s: string): string {.importjs: "#".}
proc installIndex(ed: SharedEditor; ix: LineIndex) {.importjs: "#.index = #".}
  ## `ed.index = ix` without the copy the JS backend makes of an assigned
  ## object (`ix` is a value built for this editor and held by nothing else).
  ## `s` itself, not a copy: on the JS backend a string is an array and
  ## binding it to a `let` copies it, which for a large document is the
  ## largest cost of a keystroke. The core never mutates a document string in
  ## place — every change builds a new one — so the reference stays the text
  ## of the version it was taken at.

proc text*(ed: SharedEditor): string = sameString(ed.doc.state.doc)

proc ensureIndex(ed: SharedEditor) =
  let v = ed.doc.timeline.version
  if not ed.index.built or ed.index.version != v or
     ed.index.textLen != ed.doc.state.doc.len:
    ed.index = buildLineIndex(ed.doc.state.doc, v)

proc lineCount*(ed: SharedEditor): int =
  ed.ensureIndex()
  ed.index.lineCount

proc lineText*(ed: SharedEditor; line1: int): string =
  ed.ensureIndex()
  ed.index.lineText(ed.doc.state.doc, line1 - 1)

proc offsetAt*(ed: SharedEditor; line1, column: int): int =
  ed.ensureIndex()
  ed.index.offsetOfPosition(ed.doc.state.doc, line1, column)

proc positionAt*(ed: SharedEditor; offset: int): tuple[lineNumber, column: int] =
  ed.ensureIndex()
  ed.index.positionOfOffset(ed.doc.state.doc, offset)

# ---------------------------------------------------------------------------
# Events
# ---------------------------------------------------------------------------

proc listen(ed: SharedEditor; name: string; f: JsObject): JsObject =
  inc ed.nextListenerId
  let id = ed.nextListenerId
  ed.listeners.mgetOrPut(name, @[]).add Listener(id: id, f: f)
  let disposable = jsNew()
  disposable["dispose"] = proc() =
    if ed.listeners.hasKey(name):
      var kept: seq[Listener] = @[]
      for l in ed.listeners[name]:
        if l.id != id: kept.add l
      ed.listeners[name] = kept
  disposable

proc monacoUnexpectedError(e: JsObject) {.importjs:
  "((e) => setTimeout(() => { throw e; }, 0))(#)".}
  ## Monaco's default `onUnexpectedError` (`ErrorHandler`): the error is
  ## rethrown on a later task, where it reaches the page as uncaught.

proc defaultUnexpectedError(e: JsObject) = monacoUnexpectedError(e)

var unexpectedErrorHandler: proc(e: JsObject) = defaultUnexpectedError

proc setUnexpectedErrorHandler*(handler: proc(e: JsObject)) =
  ## Monaco's `errors.setUnexpectedErrorHandler`: where a listener's error
  ## goes. `nil` restores the default.
  unexpectedErrorHandler = if handler.isNil: defaultUnexpectedError else: handler

proc tryCall(f, ev: JsObject): JsObject {.importjs:
  "((f, ev) => { try { f(ev); return null; } catch (e) { return {error: e}; } })(#, #)".}

proc deliverIsolated(f, ev: JsObject) =
  ## One listener's call as Monaco's `Emitter._deliver` makes it: an exception
  ## does not reach the code that fired the event, nor stop the listeners
  ## after it; it goes to the unexpected-error handler.
  let failed = tryCall(f, ev)
  if not isNilOrUndef(failed): unexpectedErrorHandler(failed["error"])

proc fire(ed: SharedEditor; name: string; ev: JsObject) =
  if not ed.listeners.hasKey(name): return
  let ls = ed.listeners[name]
  for l in ls:
    deliverIsolated(l.f, ev)

# ---------------------------------------------------------------------------
# Tokens
# ---------------------------------------------------------------------------

proc invalidateTokensFrom(ed: SharedEditor; line0: int) =
  ed.contextsValid = min(ed.contextsValid, max(0, line0))
  if ed.contexts.len > ed.contextsValid + 1:
    ed.contexts.setLen(ed.contextsValid + 1)
  if ed.lineRuns.len > ed.contextsValid:
    ed.lineRuns.setLen(ed.contextsValid)

const TokenBudgetMs = 10.0
const FarBehindLines = 2_000
  ## A frame whose view starts this far past the tokenizer's cache does not
  ## tokenize ahead: one frame's budget cannot reach the view, so the work
  ## would only delay the frame (a keystroke's, when the frame follows one).
  ## The background tokenizer (`tokenizeInBackground`) catches up between
  ## frames, as Monaco's does in idle time.
  ## How long one frame tokenizes ahead of the tokenizer's cache.

proc cachedTokenRuns(lexer: LexerId; lt: string; ctx: var string): seq[TokenRun] =
  ## Memoize pure line tokenization `(lexer, startCtx, lineText) -> (runs, endCtx)`
  ## across SharedEditor mounts in the same window (e.g. layout preview switches
  ## displaying the same hard-coded source files).
  let key = cstring($ord(lexer) & "\x01" & ctx & "\x01" & lt)
  var hit = false
  var cachedRuns: seq[TokenRun]
  var cachedCtx: string
  {.emit: ["""
    (function (k) {
      var m = window.__ctSharedTokenLineCache;
      var entry = m && m.get(k);
      if (entry !== undefined) {
        """, hit, """ = true;
        """, cachedRuns, """ = entry.runs;
        """, cachedCtx, """ = entry.ctx;
      }
    })(""", key, ");"].}
  if hit:
    ctx = cachedCtx
    return cachedRuns
  result = tokenRuns(lexer, lt, ctx)
  {.emit: ["""
    (function (k, runs, nextCtx) {
      var m = window.__ctSharedTokenLineCache;
      if (!m) m = window.__ctSharedTokenLineCache = new Map();
      if (m.size >= 4096) m.clear();
      m.set(k, {runs: runs, ctx: nextCtx});
    })(""", key, ", ", result, ", ", ctx, ");"].}

proc contextAt(ed: SharedEditor; line0: int): tuple[ctx: string; exact: bool] =
  ## The tokenizer state at the start of `line0`, tokenizing forward from the
  ## last known state until the frame's deadline (`tokenDeadline`; Monaco
  ## tokenizes in the background the same way): a line beyond it is drawn
  ## from the nearest state and redrawn when the tokenizer gets there
  ## (`tokenizeInBackground`).
  if ed.lexer == lxNone: return ("", true)
  if ed.contexts.len == 0:
    ed.contexts = @[""]
    ed.contextsValid = 0
  while ed.contextsValid < line0:
    if nowMs() > ed.tokenDeadline:
      return (ed.contexts[ed.contextsValid], false)
    var ctx = ed.contexts[ed.contextsValid]
    let runs = cachedTokenRuns(ed.lexer, ed.index.lineText(ed.doc.state.doc,
                                                           ed.contextsValid), ctx)
    if ed.lineRuns.len <= ed.contextsValid: ed.lineRuns.add runs
    else: ed.lineRuns[ed.contextsValid] = runs
    if ed.contexts.len <= ed.contextsValid + 1: ed.contexts.add ctx
    else: ed.contexts[ed.contextsValid + 1] = ctx
    inc ed.contextsValid
  (ed.contexts[line0], true)

proc spliceSeq[T](a: seq[T]; start, deleteCount: int; items: seq[T]) {.importjs: """
  ((a, st, dc, it) => {
    a.splice(st, dc);
    for (let i = 0; i < it.length; i += 8192) a.splice(st + i, 0, ...it.slice(i, i + 8192));
  })(#, #, #, #)""".}
  ## `a`'s elements `start ..< start + deleteCount` replaced by `items`, in
  ## place: the engine's `splice` moves the tail once, where a Nim `insert`
  ## or `delete` would shift it an element at a time. In chunks, because a
  ## spread argument list is bounded by the stack.

proc retokenizeChange(ed: SharedEditor; first0, oldLast0, lineDelta: int) =
  ## The tokenizer's cache moved by a change that replaced the old lines
  ## `first0 .. oldLast0` with the new lines `first0 .. oldLast0 + lineDelta`:
  ## the lines above are kept, the replaced ones re-tokenized, and the lines
  ## below kept — shifted by `lineDelta` — when the last new line ends in the
  ## state the old next line started in (Monaco's rule: a change that leaves
  ## the state it found re-tokenizes only its own lines). Otherwise the cache
  ## ends after the change and the tokenizer resumes from there. Costs the
  ## changed lines, not the document.
  ed.linesRetokenized = 0
  if ed.lexer == lxNone or first0 >= ed.contextsValid:
    ed.invalidateTokensFrom(first0)
    return
  let newLast0 = oldLast0 + lineDelta
  let deadline = nowMs() + TokenBudgetMs
  var ctx = ed.contexts[first0]
  var runs: seq[seq[TokenRun]] = @[]
  var states: seq[string] = @[]
  var l0 = first0
  while l0 <= newLast0:
    runs.add tokenRuns(ed.lexer, ed.index.lineText(ed.doc.state.doc, l0), ctx)
    states.add ctx
    inc l0
    if nowMs() > deadline and l0 <= newLast0: break
  ed.linesRetokenized = runs.len
  let done = l0 > newLast0
  let oldValid = ed.contextsValid
  if done and oldLast0 + 1 <= oldValid and ctx == ed.contexts[oldLast0 + 1]:
    # The lines below start where they started: kept, shifted.
    spliceSeq(ed.lineRuns, first0, oldLast0 - first0 + 1, runs)
    spliceSeq(ed.contexts, first0 + 1, oldLast0 - first0 + 1, states)
    ed.contextsValid = oldValid + lineDelta
  else:
    ed.contextsValid = first0
    ed.contexts.setLen(first0 + 1)
    ed.lineRuns.setLen(first0)
    for i in 0 ..< runs.len:
      ed.lineRuns.add runs[i]
      ed.contexts.add states[i]
    ed.contextsValid = first0 + runs.len

func tokenizedLines*(ed: SharedEditor): int =
  ## How many lines from the top the tokenizer's cache holds the state of:
  ## an edit keeps the cache below it (`retokenizeChange`), so this moves by
  ## the lines the edit added, not back to the edit.
  ed.contextsValid

proc requestRender*(ed: SharedEditor)

proc tokenBudget(ed: SharedEditor): float =
  if ed.tokenBudgetMs > 0: ed.tokenBudgetMs else: TokenBudgetMs

proc tokenizerFrontier*(ed: SharedEditor): int =
  ## The lines the tokenizer's cache holds, for a suite to read.
  ed.contextsValid

proc tokenizeInBackground(ed: SharedEditor) =
  ## A frame drew lines past the tokenizer's cache: tokenize on in slices of
  ## the frame budget between frames, and redraw once the drawn lines are
  ## exact.
  if ed.tokenTimerQueued or ed.disposed: return
  ed.tokenTimerQueued = true
  discard setTimeoutJs(proc() =
    ed.tokenTimerQueued = false
    if ed.disposed or ed.visible.len == 0: return
    ed.tokenDeadline = nowMs() + ed.tokenBudget
    let (_, exact) = ed.contextAt(ed.visible[^1])
    if exact: ed.requestRender()
    else: ed.tokenizeInBackground(), 0)

proc lineTokenRuns*(ed: SharedEditor; line0: int; lt: string): seq[TokenRun] =
  ## Line `line0`'s tokens (its text `lt`).
  if ed.lexer != lxNone and lt.len > 0:
    # The line's tokens from the tokenizer's cache (`contextAt` keeps the
    # runs of every line it has passed); a line past the background
    # budget is tokenized from the nearest state.
    let (ctx0, exact) = ed.contextAt(line0 + 1)
    if exact and line0 < ed.lineRuns.len:
      result = ed.lineRuns[line0]
    else:
      ed.tokensBehind = true
      var (ctx, _) = ed.contextAt(line0)
      discard ctx0
      let kept = ed.farRuns.getOrDefault(line0)
      if kept.lexer == ed.lexer and kept.text == lt and kept.ctx == ctx and
         kept.runs.len > 0:
        return kept.runs
      var ctxIn = newStringOfCap(ctx.len)
      ctxIn.add ctx  # a copy: `tokenRuns` updates `ctx` in place
      inc ed.farLinesTokenized
      result = cachedTokenRuns(ed.lexer, lt, ctx)
      if ed.farRuns.len > 4096: ed.farRuns.clear()
      ed.farRuns[line0] = (ed.lexer, lt, ctxIn, result)
  else:
    result = @[TokenRun(text: lt, class: tcPlain)]

var tokenColourLookups* = 0
  ## How many times a colour was looked up in the design tokens (a new
  ## string each time on the JavaScript backend). A frame reads its span
  ## colours from `tokenColourCs`'s cache instead, so a render adds none.

proc tokenColour*(ed: SharedEditor; cls: TokenClass): string =
  inc tokenColourLookups
  let t = tokenClassToken(cls)
  DesignTokenHex[t][if ed.darkTheme: dmDark else: dmLight]

var tokenColourCache: array[2, array[TokenClass, cstring]]
  ## Row 1 is the dark theme's, row 0 the light's (an int index: the
  ## JavaScript backend indexes an `array[bool, _]` by the boolean itself).
var tokenColourCacheBuilt: array[2, bool]

proc tokenColourCs*(ed: SharedEditor; cls: TokenClass): cstring =
  ## `tokenColour` as the page's string, from a cache of every class's
  ## colour per theme: the design tokens are a constant table, so the cache
  ## is keyed by the theme and a theme switch reads the other row. Render
  ## asks once per span per frame; looking each one up built a new string
  ## every time (~3 ms a key in the desktop's profile). The theme is the
  ## whole key because a class's colour is a constant of it: `TokenClassScope`,
  ## `EditorThemeRules` and `DesignTokenHex` are constants, and every theme
  ## name reaches the editor as `setDarkTheme`'s bool. A colour a user or a
  ## custom theme could set would have to be part of the key.
  let dark = ed.darkTheme
  let row = ord(dark)
  if not tokenColourCacheBuilt[row]:
    for c in TokenClass:
      tokenColourCache[row][c] = cstring(
        DesignTokenHex[tokenClassToken(c)][if dark: dmDark else: dmLight])
    tokenColourCacheBuilt[row] = true
  tokenColourCache[row][cls]

# ---------------------------------------------------------------------------
# Geometry
# ---------------------------------------------------------------------------

proc allHidden*(ed: SharedEditor): seq[tuple[first, last: int]] =
  ## The lines not drawn: the folds' and the hidden areas'.
  ed.ensureIndex()
  let folded = hiddenRanges(ed.index, ed.doc.state.doc, ed.doc.state.folded)
  if ed.hiddenAreas.len == 0: return folded
  var areas: seq[tuple[first, last: int]] = @[]
  for a in ed.hiddenAreas:
    let first = max(0, a.first)
    let last = min(ed.index.lineCount - 1, a.last)
    if last >= first: areas.add (first, last)
  mergeSpans(folded, areas)

proc lineRows*(ed: SharedEditor; line1: int): seq[DisplayRow] =
  ## Line `line1`'s display rows (one, unwrapped), where `editor/wrap`
  ## breaks them — the rows the editing core's display motions move over.
  ed.ensureIndex()
  let lt = ed.index.lineText(ed.doc.state.doc, clamp(line1 - 1, 0, ed.index.lineCount - 1))
  wrapRowsOf(lt, ed.wrapCols, ed.doc.settings.policy, line1 - 1)

proc rowOfByteCol*(ed: SharedEditor; line1, byteCol: int): int =
  ## Which display row of `line1` draws byte column `byteCol` (0 unwrapped).
  if ed.wrapCols <= 0: 0 else: rowOfByte(ed.lineRows(line1), byteCol)

proc wrapRowCounts(ed: SharedEditor): seq[int] =
  ## Every line's row count, counted once per document version and column
  ## count. A line with no tab and no more bytes than the row holds is one
  ## row without segmenting it, so a source file costs a length check per
  ## line.
  if ed.wrapCols <= 0: return @[]
  ed.ensureIndex()
  let text = sameString(ed.doc.state.doc)
  if ed.wrapRows.len == ed.index.lineCount and
     ed.wrapRowsVersion == ed.doc.timeline.version and
     ed.wrapRowsCols == ed.wrapCols and ed.wrapRowsLen == text.len:
    return ed.wrapRows
  var rows = newSeq[int](ed.index.lineCount)
  for l0 in 0 ..< ed.index.lineCount:
    let a = ed.index.lineStart(l0)
    let b = ed.index.lineEnd(l0)
    var simple = b - a <= ed.wrapCols
    if simple:
      for i in a ..< b:
        if text[i] == '\t' or ord(text[i]) >= 0x80:
          simple = false
          break
    rows[l0] = if simple: 1
               else: wrapRowsOf(text[a ..< b], ed.wrapCols,
                                ed.doc.settings.policy, l0).len
  ed.wrapRows = rows
  ed.wrapRowsVersion = ed.doc.timeline.version
  ed.wrapRowsCols = ed.wrapCols
  ed.wrapRowsLen = text.len
  rows

proc layoutNow(ed: SharedEditor): VerticalLayout =
  ed.ensureIndex()
  var zs: seq[ZoneSpec] = @[]
  for z in ed.zones:
    zs.add ZoneSpec(id: z.id, afterLine: z.afterLine, heightPx: z.heightPx,
                    order: z.order, showInHidden: z.showInHidden)
  # Monaco's `padding` (top and bottom of the content), for the editors that
  # take Monaco's layout options (the unified diff's): room above the first
  # line and below the last, before and after every zone there.
  if ed.monacoGutter and not ed.options.isNil and not isNilOrUndef(ed.options["padding"]):
    let pad = ed.options["padding"]
    if not isNilOrUndef(pad["top"]) and jsNum(pad["top"]) > 0:
      zs.add ZoneSpec(id: -1, afterLine: 0, heightPx: int(jsNum(pad["top"])),
                      order: -1_000_000, showInHidden: true)
    if not isNilOrUndef(pad["bottom"]) and jsNum(pad["bottom"]) > 0:
      zs.add ZoneSpec(id: -2, afterLine: ed.index.lineCount,
                      heightPx: int(jsNum(pad["bottom"])),
                      order: 1_000_000, showInHidden: true)
  verticalLayout(ed.index.lineCount, ed.lineHeight, ed.allHidden, zs,
                 ed.wrapRowCounts)

proc topForLine*(ed: SharedEditor; line1: int): int =
  ed.layoutNow.topOfLine(line1)

proc topForByteCol*(ed: SharedEditor; line1, byteCol: int): int =
  ## The top of the display row that draws `byteCol` of `line1`: the line's
  ## top unwrapped.
  ed.topForLine(line1) + ed.rowOfByteCol(line1, byteCol) * ed.lineHeight

proc optInt(ed: SharedEditor; name: string; dflt: int): int
proc glyphPx(ed: SharedEditor): int
proc decoPx(ed: SharedEditor): int
proc foldPx(ed: SharedEditor): int

proc fixedGutterPx(ed: SharedEditor): int =
  ed.optInt("ctFixedGutterPx", 0)

proc fixedSeparatorLeftPx(ed: SharedEditor): int =
  ed.optInt("ctFixedSeparatorLeftPx", 0)

proc fixedContentLeftPx(ed: SharedEditor): int =
  ed.optInt("ctFixedContentLeftPx", 0)

proc gutterStyle*(ed: SharedEditor): GutterStyle =
  ed.chromeSettings.gutter.style

proc isNestedGutter(ed: SharedEditor): bool =
  ed.gutterStyle in {gsNested, gsIdeFull, gsCompact}

proc rightLanePx(ed: SharedEditor): int =
  ## Width to the right of the vertical gutter separator, inside `.margin`:
  ## either the folding chevron lane or, when folding is off in a standard
  ## code editor, breathing gap so the active/execution line highlight
  ## spans seamlessly from `.margin` straight into the code column with zero gap.
  if ed.foldPx > 0: ed.foldPx
  elif ed.monacoGutter or ed.embeddedField: 0
  elif ed.gutterStyle == gsCompact: 6
  else: GutterTextGapPx
proc gutterSeparatorLeftPx*(ed: SharedEditor): int =
  let fixed = ed.fixedSeparatorLeftPx
  if fixed > 0: return fixed
  let rightLane = ed.rightLanePx
  if rightLane > 0: max(0, ed.gutterPx - rightLane)
  else: max(0, ed.gutterPx - 1)

proc gutterGapPx*(ed: SharedEditor): int =
  # Both the fold lane (`foldPx > 0`) and the non-folding breathing lane
  # (`GutterTextGapPx`) live inside `.margin` to the right of the vertical
  # separator so the active/execution line highlight runs uninterrupted
  # from x=0 straight into the code column with zero vertical gap.
  if ed.monacoGutter or ed.foldPx > 0 or not ed.embeddedField: 0
  else: GutterTextGapPx

proc contentLeftPx*(ed: SharedEditor): int =
  let fixed = ed.fixedContentLeftPx
  if fixed > 0: fixed
  else: ed.gutterPx + ed.gutterGapPx

proc textViewportHeight(ed: SharedEditor): int = max(0, ed.height)
proc textViewportWidth(ed: SharedEditor): int =
  max(0, ed.width - ed.contentLeftPx - ScrollbarPx)

proc optionOr(ed: SharedEditor; group, key: cstring; default: JsObject): JsObject =
  ## `options[group][key]` (or `options[key]` with an empty group), else
  ## `default`.
  if ed.options.isNil: return default
  var o = ed.options
  if group.len > 0:
    o = ed.options[group]
    if isNilOrUndef(o): return default
  if isNilOrUndef(o[key]): default else: o[key]

proc scrollBeyondLastLine(ed: SharedEditor): bool =
  ed.optionOr("", "scrollBeyondLastLine", toJs(true)).to(bool)

proc paddingBottomPx(ed: SharedEditor): int =
  ## Monaco's `padding.bottom`, which `layoutNow` lays out as a zone.
  if not ed.monacoGutter: return 0
  max(0, int(jsNum(ed.optionOr("padding", "bottom", toJs(0)))))

func visualColumns(s: string; tabSize = 4): int =
  ## The columns a line draws in: one per code point, a tab to its next stop.
  for c in s:
    if c == '\t': result += tabSize - (result mod tabSize)
    elif (ord(c) and 0xC0) != 0x80: inc result

proc scrollWidthPx(ed: SharedEditor): float =
  ## Monaco's `ViewLayout._computeContentWidth`: what scrolls sideways — the
  ## widest line drawn, `scrollBeyondLastColumn` characters more and the
  ## vertical scrollbar. The flow raises `scrollBeyondLastColumn` to the width
  ## of the values it draws past the ends of the lines
  ## (`flow.adjustEditorWidth`), so this is what brings a value drawn past a
  ## long line into reach.
  let beyondColumns = jsNum(ed.optionOr("", "scrollBeyondLastColumn", toJs(4)))
  let vertical = jsNum(ed.optionOr("scrollbar", "verticalScrollbarSize", toJs(ScrollbarPx)))
  float(ed.maxLineWidthPx) + beyondColumns * ed.charWidth + vertical

proc horizontalScrollbarPx(ed: SharedEditor): int =
  ## Monaco's `ViewLayout._getHorizontalScrollbarHeight`: the horizontal
  ## scrollbar's size while it shows, which is unless it is `hidden` and while
  ## what scrolls (`scrollWidthPx`) is wider than the text area.
  if $jsStr(ed.optionOr("scrollbar", "horizontal", toJs(cstring"auto"))) == "hidden":
    return 0
  if float(max(0, ed.width - ed.contentLeftPx)) >= ed.scrollWidthPx: return 0
  int(jsNum(ed.optionOr("scrollbar", "horizontalScrollbarSize", toJs(HScrollbarPx))))

proc contentHeight*(ed: SharedEditor): int =
  ## Monaco's `getContentHeight` (`ViewLayout._getContentHeight`): the lines
  ## and zones, and then either the room `scrollBeyondLastLine` adds below the
  ## last line or, without it, the horizontal scrollbar while it shows, so the
  ## last line is not drawn under it.
  result = ed.layoutNow.contentHeight
  if ed.scrollBeyondLastLine:
    result += max(0, ed.textViewportHeight - ed.lineHeight - ed.paddingBottomPx)
  elif not ed.optionOr("scrollbar", "ignoreHorizontalScrollbarInContentHeight",
                       toJs(false)).to(bool):
    result += ed.horizontalScrollbarPx

proc maxScrollTop(ed: SharedEditor): int =
  ## Monaco's: what scrolls (`max(view, content height)`) less the view.
  max(0, ed.contentHeight - ed.textViewportHeight)

proc scrollHeightPx*(ed: SharedEditor): int =
  ## Monaco's `getScrollHeight`: what the view can scroll through.
  ed.maxScrollTop + ed.textViewportHeight

proc maxScrollLeft(ed: SharedEditor): int =
  ## Monaco's horizontal range: what scrolls (`scrollWidthPx`) less the view.
  ## The drawn lines' own width stays a floor, as before.
  max(0, max(ed.contentWidthPx - ed.textViewportWidth + ed.charWidth.int * 2,
             int(ed.scrollWidthPx) - ed.textViewportWidth))

proc clampScroll(ed: SharedEditor) =
  ed.scrollTop = clamp(ed.scrollTop, 0, ed.maxScrollTop)
  ed.scrollLeft = clamp(ed.scrollLeft, 0, ed.maxScrollLeft)

# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------

proc render*(ed: SharedEditor)

proc requestRender*(ed: SharedEditor) =
  if ed.renderQueued or ed.disposed: return
  ed.renderQueued = true
  queueRender(proc() =
    ed.renderQueued = false
    if not ed.disposed: ed.render())

proc flushRender*(ed: SharedEditor) =
  ## Draw a frame that is waiting now: a caller about to MEASURE the drawn
  ## text (Monaco's `getOffsetForColumn`, its layout info) reads what Monaco,
  ## which lays out synchronously, would answer.
  if ed.renderQueued and not ed.disposed:
    ed.renderQueued = false
    ed.render()

proc measureFont(ed: SharedEditor) =
  ## The editor font's cell width, measured in the editor's own element.
  if ed.measureSpan.isNil: return
  ed.measureSpan.textContent = cstring(repeat('x', 100))
  let w = jsNum(rectOf(ed.measureSpan).width)
  ed.fontMeasured = w > 0
  if w > 0: ed.charWidth = w / 100.0
  # Monaco's isMonospace: the narrow, wide and blank glyphs advance alike.
  var same = w > 0
  for c in ['i', 'W', 'm', ' ', '@', '.']:
    if not same: break
    ed.measureSpan.textContent = cstring(repeat(c, 100))
    same = abs(jsNum(rectOf(ed.measureSpan).width) - w) < 0.5
  ed.monospace = same
  ed.measureSpan.textContent = cstring""

proc numberLabel(ed: SharedEditor; line1: int): cstring =
  ## Monaco's `lineNumbers`: a function of the line, or `"on"` (the line's
  ## number, also when absent) / `"off"` (none); `"relative"` and
  ## `"interval"` are drawn as `"on"`.
  if ed.lineNumbersFn.isNil or isNilOrUndef(ed.lineNumbersFn):
    return cstring($line1)
  var kind: cstring
  let f = ed.lineNumbersFn
  {.emit: [kind, " = (typeof ", f, " === 'function') ? 'fn' : String(", f, ");"].}
  if kind == cstring"off": return cstring""
  if kind != cstring"fn": return cstring($line1)
  let v = callFn(ed.lineNumbersFn, toJs(line1))
  if isNilOrUndef(v):
    return cstring($line1)
  var s = jsStr(v)
  {.emit: [s, " = String(", s, ").replace(/<[^>]*>/g, '').trim();"].}
  # Respect an explicit blank label (`""`) from a custom `lineNumbers` callback
  # (matching Monaco's `LineNumbersOverlay`), e.g. `@@ ... @@` hunk headers in
  # LiveDiff / UnifiedDiff that intentionally have no source line number.
  s

proc spanEl(ed: SharedEditor; s: FrameSpan): JsObject =
  let el = createEl("span")
  var cls = ""
  if s.kind == skText:
    # Monaco's numbered token class first (`mtk1` is its default colour),
    # then the token kind by name.
    cls = "mtk" & $(ord(s.tokenClass) - ord(tcPlain) + 1) & " mtk-" & $s.tokenClass
    if s.tokenClass != tcPlain:
      el.setStyle("color", ed.tokenColourCs(s.tokenClass))
  for c in s.classes:
    if c.len > 0: cls.add " " & c
  if cls.len > 0: el.setClass(cstring(cls.strip))
  el.setAttr("data-col", cstring($s.fromCol))
  el.setAttr("data-kind", cstring($s.kind))
  el.appendChild(createText(cstring(s.text)))
  el

proc lineContentElement*(ed: SharedEditor; line1: int;
                         inline: seq[tuple[fromCol, toCol: int; cls: string]] = @[]): JsObject =
  ## Line `line1` as the renderer draws it inside a `.view-line` — its
  ## tokens, coloured, with `inline` classes over byte columns — for a block
  ## that shows this editor's lines elsewhere (the unified diff's removed
  ## lines, drawn in the new revision).
  ed.ensureIndex()
  let line0 = clamp(line1 - 1, 0, ed.index.lineCount - 1)
  let lt = ed.index.lineText(ed.doc.state.doc, line0)
  var deco = LineDecorations()
  deco.inline = inline
  result = createEl("span")
  for sp in lineSpans(lt, ed.lineTokenRuns(line0, lt), deco):
    result.appendChild(ed.spanEl(sp))

proc caretOffsets(ed: SharedEditor): seq[int] =
  for r in ed.doc.state.selection.ranges: result.add r.head

proc primaryOffset(ed: SharedEditor): int = ed.doc.state.primaryHead

proc lineElement(ed: SharedEditor; line1: int; row = 0): JsObject =
  ## The `.view-line` drawing display row `row` of `line1` (a line that does
  ## not wrap is one row, 0).
  let q = ed.linesLayer.querySelector(cstring(".view-line[data-line=\"" & $line1 &
                                              "\"][data-row=\"" & $row & "\"]"))
  if isNilOrUndef(q): nil else: q

proc xOfByteCol*(ed: SharedEditor; line1, byteCol: int; row = -1): float =
  ## The x of byte column `byteCol` of a DRAWN line, relative to the text's
  ## left edge (`.lines-content`'s origin, scroll included), measured in the
  ## browser so tabs, wide glyphs and the font are the browser's own. Under
  ## soft wrap it is measured on the row that draws the column, or on `row`
  ## (a row's end is the next row's start: a selection ends on the row it
  ## covers).
  if ed.monospace and ed.wrapCols <= 0:
    # A printable-ASCII line in a monospace font without inline injected-text
    # inlays: its columns are uniform character cells.
    let fastEl = ed.lineElement(line1, if row >= 0: row else: 0)
    let hasInlay = not fastEl.isNil and
      not fastEl.querySelector(cstring("span[data-kind=\"skInjected\"]")).isNil
    if not hasInlay:
      let t = ed.lineText(line1)
      var ascii = true
      for ch in t:
        if ch < ' ' or ch > '~':
          ascii = false
          break
      if ascii:
        return float(clamp(byteCol, 0, t.len)) * ed.charWidth
  inc ed.domMeasures
  let el = ed.lineElement(line1,
                          if row >= 0: row else: ed.rowOfByteCol(line1, byteCol))
  let base = jsNum(rectOf(ed.linesContent).left)
  if el.isNil:
    return byteCol.float * ed.charWidth
  let spans = el.querySelectorAll(cstring("span[data-kind=\"skText\"]"))
  let n = jsLen(spans)
  let lineText = ed.lineText(line1)
  if n == 0:
    return 0.0
  for i in 0 ..< n:
    let sp = spans[i]
    let from0 = parseInt($jsStr(sp.getAttribute(cstring"data-col")))
    let tnode = sp.firstChild
    let len16 = utf16Len(jsStr(tnode.data))
    let spanBytes = len($jsStr(tnode.data))
    if byteCol <= from0 + spanBytes or i == n - 1:
      let within = clamp(byteCol - from0, 0, spanBytes)
      let sub = lineText[min(from0, lineText.len) ..< min(from0 + within, lineText.len)]
      let off16 = monacoColumnOf(sub, sub.len) - 1
      return textNodeX(tnode, min(off16, len16)) - base
  0.0

proc lineWidthPx(ed: SharedEditor; line1: int): float =
  let t = ed.lineText(line1)
  ed.xOfByteCol(line1, t.len)

var codiconProbe = -1

proc codiconFontPresent(): bool =
  ## Whether the page carries Monaco's codicon rules (the folding chevron's
  ## `::before` glyph), probed once.
  if codiconProbe < 0:
    var present = false
    {.emit: ["""(function(){ try { const e = document.createElement('div');
      e.className = 'codicon codicon-folding-expanded'; e.style.position = 'absolute';
      e.style.visibility = 'hidden'; document.body.appendChild(e);
      const c = getComputedStyle(e, '::before').content;
      """, present, """ = !!c && c !== 'none' && c !== 'normal' && c !== '""';
      e.remove(); } catch (_) {} })();"""].}
    codiconProbe = (if present: 1 else: 0)
  codiconProbe == 1

proc optInt(ed: SharedEditor; name: string; dflt: int): int =
  if ed.options.isNil or isNilOrUndef(ed.options[cstring(name)]): return dflt
  let v = ed.options[cstring(name)]
  var isBool = false
  {.emit: [isBool, " = (typeof ", v, " === 'boolean');"].}
  if isBool: (if v.to(bool): dflt else: 0)
  else: int(jsNum(v))

proc glyphPx(ed: SharedEditor): int =
  let base =
    case ed.gutterStyle
    of gsRail: GlyphMarginPx
    of gsNested: 22
    of gsIdeFull: 22
    of gsCompact: 16
  ed.optInt("glyphMargin", base)

proc diagLanePx(ed: SharedEditor): int =
  if ed.gutterStyle == gsIdeFull and ed.chromeSettings.gutter.showDiagnostics and ed.glyphPx > 0:
    18
  else:
    0
proc decoPx(ed: SharedEditor): int =
  if ed.monacoGutter: ed.optInt("lineDecorationsWidth", LineDecorationsPx)
  elif ed.embeddedField: ed.optInt("lineDecorationsWidth", 0)
  elif not ed.chromeSettings.gutter.showGitChanges:
    if ed.gutterStyle == gsCompact: 2 else: 4
  else:
    case ed.gutterStyle
    of gsIdeFull: 8
    of gsCompact: 6
    else: 7

proc foldPx(ed: SharedEditor): int =
  if ed.chromeSettings.gutter.showFoldControls == fcmNever:
    return 0
  let base = if ed.gutterStyle == gsCompact: 15 else: FoldingPx
  ed.optInt("folding", base)

proc appendFoldChevron(parent: JsObject; folded: bool) =
  let svg = createSvgEl("svg")
  svg.setAttr("class", "ct-fold-chevron")
  svg.setAttr("viewBox", "0 0 16 16")
  svg.setAttr("width", "13")
  svg.setAttr("height", "13")
  svg.setAttr("aria-hidden", "true")
  let path = createSvgEl("path")
  path.setAttr("d", cstring(if folded: FoldChevronCollapsedPath else: FoldChevronExpandedPath))
  path.setAttr("fill", "currentColor")
  svg.appendChild(path)
  parent.appendChild(svg)

func hasClassToken(classStr, token: string): bool =
  for t in classStr.splitWhitespace:
    if t == token:
      return true
  false

func gutterVcsClassFor(ed: SharedEditor; line1: int; deco: LineDecorations): string =
  if ed.gitDiffLines.hasKey(line1):
    case ed.gitDiffLines[line1]
    of omGitDeleted: return "ct-gutter-vcs-deleted"
    of omGitModified: return "ct-gutter-vcs-modified"
    of omGitAdded: return "ct-gutter-vcs-added"
    else: discard
  for classes in [deco.lineClasses, deco.lineDecoClasses, deco.marginClasses]:
    for c in classes:
      for tok in c.splitWhitespace:
        if tok in ["line-diff-removed", "diff-deleted", "diff-deleted-gutter"]:
          return "ct-gutter-vcs-deleted"
        if tok in ["line-diff-modified", "diff-modified", "diff-modified-gutter"]:
          return "ct-gutter-vcs-modified"
        if tok in ["line-diff-added", "diff-added", "diff-added-gutter"]:
          return "ct-gutter-vcs-added"
  ""

func gutterDiagKindFor(ed: SharedEditor; line1: int): GutterDiagnosticKind =
  if ed.gutterDiagnostics.hasKey(line1):
    return ed.gutterDiagnostics[line1]
  var best = gdkNone
  for m in ed.markers:
    if m.line == line1:
      let k =
        if m.severity >= 8: gdkError
        elif m.severity >= 4: gdkWarning
        else: gdkInfo
      if best == gdkNone or ord(k) < ord(best):
        best = k
  best

proc renderGutterLine(ed: SharedEditor; line1, top: int; deco: LineDecorations;
                      active, foldable, folded: bool;
                      highlighted = false): JsObject =
  let row = createEl("div")
  row.setStyle("position", "absolute")
  row.setStyle("top", cstring($top & "px"))
  row.setStyle("width", "100%")
  row.setStyle("height", cstring($ed.lineHeight & "px"))
  row.setAttr("data-line", cstring($line1))
  var mcls = ""
  for c in deco.marginClasses: mcls.add c & " "
  var isExecLine = false
  for c in deco.lineClasses:
    if hasClassToken(c, "on"):
      isExecLine = true
      break
  if isExecLine and not hasClassToken(mcls, "ct-gutter-exec-row"):
    mcls.add "ct-gutter-exec-row "
  if active or highlighted: mcls.add "current-line-margin"
  if mcls.len > 0: row.setClass(cstring(mcls.strip))
  let rightLane = ed.rightLanePx
  let sepW =
    if ed.fixedSeparatorLeftPx > 0: ed.fixedSeparatorLeftPx
    elif rightLane > 0: max(0, ed.gutterPx - rightLane)
    else: ed.gutterPx
  if active or highlighted:
    let hl = createEl("div")
    hl.setClass("current-line current-line-margin-both")
    hl.setStyle("position", "absolute")
    hl.setStyle("top", "0px")
    hl.setStyle("left", "0px")
    hl.setStyle("width", "100%")
    hl.setStyle("height", "100%")
    hl.setStyle("pointer-events", "none")
    row.appendChild(hl)
  let diagW = ed.diagLanePx
  if diagW > 0:
    let diagKind = ed.gutterDiagKindFor(line1)
    if diagKind != gdkNone:
      let diagEl = createEl("div")
      diagEl.setClass(cstring("ct-gutter-diag-cell ct-diag-" & $diagKind))
      diagEl.setStyle("position", "absolute")
      diagEl.setStyle("left", cstring($ed.glyphPx & "px"))
      diagEl.setStyle("top", "0px")
      diagEl.setStyle("width", cstring($diagW & "px"))
      diagEl.setStyle("height", cstring($ed.lineHeight & "px"))
      diagEl.setAttr("data-ct-target", "diagnostic")
      diagEl.setHtml(cstring(diagnosticIconSvg(diagKind, ed.darkTheme, 13)))
      row.appendChild(diagEl)
  if deco.lineDecoClasses.len > 0:
    let ldeco = createEl("div")
    var lcls = "cldr"
    for c in deco.lineDecoClasses: lcls.add " " & c
    ldeco.setClass(cstring(lcls))
    ldeco.setStyle("position", "absolute")
    ldeco.setStyle("left", cstring($(ed.gutterPx - ed.decoPx - rightLane) & "px"))
    ldeco.setStyle("width", cstring($ed.decoPx & "px"))
    ldeco.setStyle("height", cstring($ed.lineHeight & "px"))
    ldeco.setAttr("data-ct-target", "decorations")
    row.appendChild(ldeco)
  let vcsCls = ed.gutterVcsClassFor(line1, deco)
  if vcsCls.len > 0 and ed.decoPx > 0 and ed.chromeSettings.gutter.showGitChanges:
    let vcsBar = createEl("div")
    vcsBar.setAttr("data-ct-target", "decorations")
    let sepLeft = ed.gutterSeparatorLeftPx
    if vcsCls == "ct-gutter-vcs-deleted":
      # Place the 5x6 deleted triangle strictly INSIDE the VCS lane, to the
      # LEFT of the 1px vertical separator, centered on the bottom line seam.
      let triLeft = max(0, sepLeft - 6)
      vcsBar.setStyle("left", cstring($triLeft & "px"))
      vcsBar.setClass(cstring("ct-gutter-vcs-bar ct-gutter-vcs-deleted ct-gutter-vcs-deleted-tri"))
      vcsBar.setHtml(cstring(vcsDeletedTriangleSvg(ed.darkTheme)))
    else:
      let barW = if ed.gutterStyle == gsCompact: 2 else: 3
      let vcsLeft = max(0, sepLeft - barW - 2)
      vcsBar.setStyle("left", cstring($vcsLeft & "px"))
      var capCls = ""
      let samePrev = ed.gitDiffLines.getOrDefault(line1 - 1, omCursor) ==
                     ed.gitDiffLines.getOrDefault(line1, omSearchMatch)
      let sameNext = ed.gitDiffLines.getOrDefault(line1 + 1, omCursor) ==
                     ed.gitDiffLines.getOrDefault(line1, omSearchMatch)
      if not samePrev: capCls.add " ct-vcs-cap-top"
      if not sameNext: capCls.add " ct-vcs-cap-bot"
      vcsBar.setClass(cstring("ct-gutter-vcs-bar " & vcsCls & capCls))
    row.appendChild(vcsBar)
  let num = createEl("div")
  num.setClass(cstring(if active: "line-numbers active-line-number" else: "line-numbers"))
  num.setStyle("position", "absolute")
  let numLeft = ed.glyphPx + diagW
  num.setStyle("left", cstring($numLeft & "px"))
  let numW =
    if ed.fixedSeparatorLeftPx > 0: max(0, sepW - numLeft - LineDecorationsPx)
    else: max(0, ed.gutterPx - numLeft - ed.decoPx - rightLane)
  num.setStyle("width", cstring($numW & "px"))
  num.setStyle("height", cstring($ed.lineHeight & "px"))
  num.setStyle("line-height", cstring($ed.lineHeight & "px"))
  num.setAttr("data-ct-target", "number")
  num.setText(ed.numberLabel(line1))
  if isExecLine and not (ed.isNestedGutter and ed.glyphPx > 0):
    let arrow = createEl("div")
    arrow.setClass("gutter-highlight-active")
    arrow.setStyle("position", "absolute")
    arrow.setStyle("left", "0px")
    arrow.setStyle("top", "0px")
    arrow.setStyle("width", "100%")
    arrow.setStyle("height", "100%")
    arrow.setStyle("pointer-events", "none")
    arrow.setAttr("data-ct-target", "execution-pointer")
    num.appendChild(arrow)
  row.appendChild(num)
  if foldable and ed.foldPx > 0:
    let foldLeft = ed.gutterSeparatorLeftPx + 1
    let foldW = max(0, ed.gutterPx - foldLeft)
    let fold = createEl("div")
    fold.setStyle("position", "absolute")
    fold.setStyle("left", cstring($foldLeft & "px"))
    fold.setStyle("top", "0px")
    fold.setStyle("width", cstring($foldW & "px"))
    fold.setStyle("height", cstring($ed.lineHeight & "px"))
    fold.setStyle("box-sizing", "border-box")
    fold.setStyle("padding-right", "3px")
    fold.setAttr("data-ct-target", "fold")
    fold.setClass(cstring(if folded: "cldr codicon codicon-folding-collapsed ct-fold-toggle"
                          else: "cldr codicon codicon-folding-expanded ct-fold-toggle"))
    fold.setAttr("data-folded", cstring(if folded: "true" else: "false"))
    if not codiconFontPresent():
      appendFoldChevron(fold, folded)
    row.appendChild(fold)
  row

proc glyphCell(ed: SharedEditor; line1, top: int; deco: LineDecorations;
               isExecLine = false): JsObject =
  ## A line's glyph-margin cell, in the glyph layer (`.glyph-margin-widgets`)
  ## as Monaco draws its glyph decorations: a `.cgmr` per line at the line's
  ## top, carrying the decorations' `glyphMarginClassName`s.
  result = createEl("div")
  var gcls = "cgmr codicon"
  for c in deco.glyphClasses: gcls.add " " & c
  let nested = ed.isNestedGutter
  let gWidth = ed.glyphPx
  let kind = classifyDebugGlyph(deco.glyphClasses)
  if nested:
    let sz = if ed.gutterStyle == gsCompact: 13 else: 16
    let svg = debugGlyphSvg(kind, isExecLine, ed.darkTheme, nested = true, sizePx = sz)
    if isExecLine: gcls.add " ct-glyph-exec-active"
    if svg.len > 0:
      gcls.add " ct-svg-glyph"
      result.setHtml(cstring(svg))
    result.setStyle("padding-left", "0px")
    result.setStyle("padding-right", "0px")
  elif kind != dgkNone:
    # Unified crisp SVG debug glyphs in Option A (`rail`) too — eliminates
    # muddy legacy CSS dots while keeping execution arrow in its separate rail.
    let svg = debugGlyphSvg(kind, false, ed.darkTheme, nested = false, sizePx = 15)
    gcls.add " ct-svg-glyph"
    result.setHtml(cstring(svg))
    result.setStyle("padding-left", "2px")
    result.setStyle("padding-right", "2px")
  else:
    result.setStyle("padding-left", cstring($GlyphInsetPx & "px"))
    result.setStyle("padding-right", cstring($GlyphGapPx & "px"))
  result.setClass(cstring(gcls))
  result.setStyle("position", "absolute")
  result.setStyle("left", "0px")
  result.setStyle("top", cstring($top & "px"))
  result.setStyle("width", cstring($gWidth & "px"))
  result.setStyle("box-sizing", "border-box")
  result.setStyle("height", cstring($ed.lineHeight & "px"))
  result.setAttr("data-line", cstring($line1))
  result.setAttr("data-ct-target", "glyph")

proc overlayRect(parent: JsObject; cls: string; left, width: float) =
  let el = createEl("div")
  el.setClass(cstring(cls))
  el.setStyle("position", "absolute")
  el.setStyle("left", cstring($left & "px"))
  el.setStyle("width", cstring($max(1.0, width) & "px"))
  el.setStyle("height", "100%")
  parent.appendChild(el)

proc applyChromeFromOptions*(ed: SharedEditor; opts: JsObject) =
  ## Extract scrollbar, overview-ruler, and gutter chrome settings from `opts`
  ## (supporting both `ctScrollbar`/`ctGutter` and standard Monaco keys).
  if isNilOrUndef(opts): return
  var probs: seq[string] = @[]
  let ctSb = opts["ctScrollbar"]
  if not isNilOrUndef(ctSb):
    if not isNilOrUndef(ctSb["visibility"]):
      applyChromeEntry(ed.chromeSettings, "scrollbar.visibility",
                       $jsStr(ctSb["visibility"]), probs)
    let ruler = ctSb["overviewRuler"]
    if not isNilOrUndef(ruler):
      for key in ["enabled", "lanes", "showDiagnostics", "showGitChanges",
                  "showExecutionLine", "showBreakpoints", "showSearchMatches",
                  "showCursor"]:
        let v = ruler[cstring(key)]
        if not isNilOrUndef(v):
          applyChromeEntry(ed.chromeSettings, "scrollbar.overviewRuler." & key,
                           $jsStr(v), probs)
  else:
    if not isNilOrUndef(opts["overviewRulerLanes"]):
      let n = int(jsNum(opts["overviewRulerLanes"]))
      if n <= 0:
        ed.chromeSettings.scrollbar.overviewRuler.enabled = false
      else:
        ed.chromeSettings.scrollbar.overviewRuler.enabled = true
        ed.chromeSettings.scrollbar.overviewRuler.lanes =
          clamp(n, MinOverviewLanes, MaxOverviewLanes)
    if not isNilOrUndef(opts["hideCursorInOverviewRuler"]):
      ed.chromeSettings.scrollbar.overviewRuler.showCursor =
        not opts["hideCursorInOverviewRuler"].to(bool)
    let sb = opts["scrollbar"]
    if not isNilOrUndef(sb) and not isNilOrUndef(sb["vertical"]):
      applyChromeEntry(ed.chromeSettings, "scrollbar.visibility",
                       $jsStr(sb["vertical"]), probs)
      ed.vbarHiddenByOption = $jsStr(sb["vertical"]) == "hidden"
  let ctGut = opts["ctGutter"]
  if not isNilOrUndef(ctGut):
    for key in ["style", "showGitChanges", "showDiagnostics",
                "showFoldControls", "highlightActiveLineNumber"]:
      let v = ctGut[cstring(key)]
      if not isNilOrUndef(v):
        applyChromeEntry(ed.chromeSettings, "gutter." & key, $jsStr(v), probs)
  elif not isNilOrUndef(opts["showFoldingControls"]):
    applyChromeEntry(ed.chromeSettings, "gutter.showFoldControls",
                     $jsStr(opts["showFoldingControls"]), probs)
  ed.chromeSettings = ed.chromeSettings.normalized

proc setChromeSettings*(ed: SharedEditor; settings: EditorChromeSettings) =
  ed.chromeSettings = settings.normalized
  ed.vbarHiddenByOption = false
  ed.requestRender()

proc setGitDiffLines*(ed: SharedEditor; lines: Table[int, OverviewMarkerKind]) =
  ed.gitDiffLines = lines
  ed.requestRender()

proc setGutterDiagnostics*(ed: SharedEditor; diags: Table[int, GutterDiagnosticKind]) =
  ed.gutterDiagnostics = diags
  ed.requestRender()

proc collectOverviewMarkers*(ed: SharedEditor): seq[OverviewMarker] =
  ## Gather live diagnostic, git-diff, execution-line, breakpoint/tracepoint,
  ## search-match, and cursor markers for the scrollbar overview ruler.
  ed.ensureIndex()
  let nLines = max(1, ed.index.lineCount)
  for m in ed.markers:
    let kind = case m.severity
               of 8: omError
               of 4: omWarning
               else: omInfo
    let tip = if m.message.len > 0: "Line " & $m.line & ": " & m.message
              else: defaultTooltip(kind, m.line)
    result.add OverviewMarker(line1: clamp(m.line, 1, nLines), kind: kind, tooltip: tip)
  for line1, kind in ed.gitDiffLines:
    if kind in {omGitAdded, omGitModified, omGitDeleted}:
      result.add OverviewMarker(line1: clamp(line1, 1, nLines), kind: kind)
  for e in ed.decos.entries:
    let r = ed.decos.rangeOf(e.id)
    if not r.found: continue
    let line1 = clamp(ed.index.lineOfOffset(r.fromOffset) + 1, 1, nLines)
    let cls = e.options.className
    if cls.len > 0:
      if hasClassToken(cls, "on"):
        result.add OverviewMarker(line1: line1, kind: omExecutionLine)
      if hasClassToken(cls, "line-diff-removed") or hasClassToken(cls, "diff-deleted"):
        result.add OverviewMarker(line1: line1, kind: omGitDeleted)
      elif hasClassToken(cls, "line-diff-modified") or hasClassToken(cls, "diff-modified"):
        result.add OverviewMarker(line1: line1, kind: omGitModified)
      elif hasClassToken(cls, "line-diff-added") or hasClassToken(cls, "diff-added"):
        result.add OverviewMarker(line1: line1, kind: omGitAdded)
    let gcls = e.options.glyphMarginClassName
    if gcls.len > 0:
      if hasClassToken(gcls, "gutter-glyph-breakpoint") or
         hasClassToken(gcls, "gutter-glyph-breakpoint-tracepoint"):
        result.add OverviewMarker(line1: line1, kind: omBreakpoint,
                                  tooltip: e.options.hoverMessage)
      elif hasClassToken(gcls, "gutter-glyph-breakpoint-disabled"):
        result.add OverviewMarker(line1: line1, kind: omBreakpointDisabled,
                                  tooltip: e.options.hoverMessage)
      elif hasClassToken(gcls, "gutter-glyph-tracepoint"):
        result.add OverviewMarker(line1: line1, kind: omTracepoint,
                                  tooltip: e.options.hoverMessage)
  if ed.find.open and ed.doc.state.search.pattern.len > 0:
    for m in ed.find.matches:
      let line1 = clamp(ed.index.lineOfOffset(m.a) + 1, 1, nLines)
      let isCurr = m.a == ed.find.current.a and m.b == ed.find.current.b
      result.add OverviewMarker(line1: line1,
        kind: if isCurr: omCurrentSearchMatch else: omSearchMatch)
  for r in ed.doc.state.selection.ranges:
    let line1 = clamp(ed.index.lineOfOffset(r.head) + 1, 1, nLines)
    result.add OverviewMarker(line1: line1, kind: omCursor)

proc renderOverviewRulerDom(ed: SharedEditor; vh: int) =
  if ed.overviewRuler.isNil: return
  ed.overviewRuler.clearChildren()
  if vh <= 0 or not ed.chromeSettings.scrollbar.overviewRuler.enabled:
    return
  let markers = ed.collectOverviewMarkers()
  let ticks = projectOverviewRuler(markers, max(1, ed.index.lineCount), vh,
                                   ed.chromeSettings.scrollbar.overviewRuler,
                                   ScrollbarPx)
  for t in ticks:
    let el = createEl("div")
    el.setClass(cstring("ct-overview-tick ct-overview-tick-" & $t.kind))
    el.setAttr("data-line", cstring($t.line1))
    el.setAttr("data-kind", cstring($t.kind))
    el.setAttr("data-lane", cstring($t.lane))
    el.setAttr("data-ct-target", "overview-tick")
    el.setAttr("title", cstring(t.tooltip))
    el.setStyle("top", cstring($t.topPx & "px"))
    el.setStyle("height", cstring($t.heightPx & "px"))
    el.setStyle("left", cstring($t.leftPx & "px"))
    el.setStyle("width", cstring($t.widthPx & "px"))
    ed.overviewRuler.appendChild(el)

proc updateTextarea(ed: SharedEditor; measuredX = NaN)
proc scheduleTextarea(ed: SharedEditor)
proc updateWrapCols*(ed: SharedEditor): bool

proc render*(ed: SharedEditor) =
  ## Draw the viewport. Everything is rebuilt from the core's state; the
  ## viewport is a few dozen lines, so the rebuild is cheap and nothing on
  ## screen can disagree with the model. The DOM is WRITTEN in one phase
  ## (lines, gutter, overlay rows), READ in the next (every column's x, the
  ## browser's own measurement) and then the measured rectangles are
  ## written, so the browser lays out once per frame rather than once per
  ## measurement.
  if ed.disposed or ed.root.isNil: return
  if not ed.fontMeasured: ed.measureFont()
  inc ed.renders
  ed.renderPhase = cstring"write"
  ed.tokenDeadline =
    if ed.visible.len > 0 and ed.visible[0] - 1 - ed.contextsValid > FarBehindLines: 0.0  # already passed
    else: nowMs() + ed.tokenBudget
  ed.tokensBehind = false
  ed.ensureIndex()
  ed.decos.followDocument(ed.doc)
  var lay = ed.layoutNow
  ed.clampScroll()
  # The gutter is as wide as the largest line number needs, plus compact room
  # for the pointer lane and glyph/deco/folding lanes.
  let chars = max(2, len($ed.index.lineCount))
  ed.numberChars = chars
  let rightLane = ed.rightLanePx
  let diagLane = ed.diagLanePx
  let lanes = ed.glyphPx + diagLane + ed.decoPx + rightLane
  let fixedG = ed.fixedGutterPx
  if fixedG > 0:
    ed.gutterPx = fixedG
  elif ed.monacoGutter:
    var digits = chars
    if not ed.options.isNil and not isNilOrUndef(ed.options["lineNumbersMinChars"]):
      digits = max(int(jsNum(ed.options["lineNumbersMinChars"])), len($ed.index.lineCount))
    ed.gutterPx = int(round(ed.charWidth * float(digits))) + lanes
  else:
    let numCharW =
      if ed.gutterStyle == gsCompact: ed.charWidth * 0.84
      else: ed.charWidth
    let ptrPad =
      if ed.embeddedField and ed.glyphPx == 0 and ed.foldPx == 0: 6
      elif ed.gutterStyle == gsIdeFull and ed.glyphPx > 0: 8
      elif ed.isNestedGutter and ed.glyphPx > 0:
        if ed.gutterStyle == gsCompact: 4 else: 6
      elif ed.glyphPx == 0: 18
      else: 14
    ed.gutterPx = int(ceil(numCharW * float(chars))) + ptrPad + lanes
  # Soft wrap at the text area's width, now that the gutter's is known.
  if ed.updateWrapCols():
    lay = ed.layoutNow
    ed.clampScroll()
  ed.margin.setStyle("width", cstring($ed.gutterPx & "px"))
  ed.margin.setClass(cstring(if ed.scrollLeft > 0: "margin margin-scrolled" else: "margin"))
  if not ed.gutterSeparator.isNil:
    if ed.gutterPx > 0:
      let sepLeft = ed.gutterSeparatorLeftPx
      let hlWidth =
        if ed.fixedSeparatorLeftPx > 0: sepLeft
        elif rightLane > 0: max(0, ed.gutterPx - rightLane)
        else: ed.gutterPx
      {.emit: [ed.margin, ".style.setProperty('--ct-gutter-sep-left', ", cstring($hlWidth & "px"), ");"].}
      ed.gutterSeparator.setStyle("display", "block")
      ed.gutterSeparator.setStyle("left", cstring($sepLeft & "px"))
    else:
      ed.gutterSeparator.setStyle("display", "none")
  let glyphW = cstring($ed.glyphPx & "px")
  let glyphDisp = if ed.glyphPx == 0: cstring"none" else: cstring"block"
  if not ed.glyphMargin.isNil:
    ed.glyphMargin.setStyle("width", glyphW)
    ed.glyphMargin.setStyle("display", glyphDisp)
  ed.glyphLayer.setStyle("width", glyphW)
  ed.glyphLayer.setStyle("display", glyphDisp)
  ed.scrollable.setStyle("left", cstring($ed.contentLeftPx & "px"))
  ed.scrollable.setStyle("width", cstring($(max(0, ed.width - ed.contentLeftPx)) & "px"))
  ed.linesContent.setStyle("top", cstring($(-ed.scrollTop) & "px"))
  ed.linesContent.setStyle("left", cstring($(-ed.scrollLeft) & "px"))
  ed.marginOverlays.setStyle("top", cstring($(-ed.scrollTop) & "px"))
  ed.glyphLayer.setStyle("top", cstring($(-ed.scrollTop) & "px"))
  if not ed.fullWidthZonesLayer.isNil:
    ed.fullWidthZonesLayer.setStyle("top", cstring($(-ed.scrollTop) & "px"))
    ed.fullWidthZonesLayer.setStyle("width", cstring($(max(0, ed.width - ScrollbarPx)) & "px"))
  let lines = lay.visibleLines(ed.scrollTop, ed.textViewportHeight)
  ed.visible = lines
  let firstL0 = if lines.len > 0: lines[0] - 1 else: 0
  let lastL0 = if lines.len > 0: lines[^1] - 1 else: 0
  var decoByLine = ed.decos.decorationsByLine(ed.index, firstL0, lastL0,
                                               ranges = ed.monacoGutter,
                                               textWide = BranchMarkClasses)
  # The green / red behind an evaluated condition (`flow-cond-true` /
  # `flow-cond-false`) arrives as an INLINE class, and an inline class is put
  # on every syntax-coloured piece of the line it covers: `target`, ` !==`,
  # ` null` each got their own rounded corners and their own underline, so
  # the mark read as a row of boxes with seams between them (Nikolay,
  # 2026-12-14). Drawn here as ONE box per condition in the layer behind the
  # text instead, the way the branch marks are (D-56). `flow-cond-skipped`
  # stays inline: it fades the text itself.
  for line0, ld in decoByLine.mpairs:
    var kept: seq[tuple[fromCol, toCol: int; cls: string]] = @[]
    for s in ld.inline:
      if isConditionMarkClass(s.cls):
        ld.rangeClasses.add s
      else:
        kept.add s
    ld.inline = kept
  let caretLine0 = ed.index.lineOfOffset(ed.primaryOffset)
  var hasSelection = false
  # Monaco highlights the line of every cursor, not only the primary's.
  var caretLines0: seq[int] = @[caretLine0]
  for r in ed.doc.state.selection.ranges:
    if not r.isEmpty: hasSelection = true
    let hl0 = ed.index.lineOfOffset(r.head)
    if hl0 notin caretLines0: caretLines0.add hl0
  let highlightCurrent = ed.options.isNil or
    isNilOrUndef(ed.options["renderLineHighlight"]) or
    $jsStr(ed.options["renderLineHighlight"]) != "none"
  # ---- write: the lines, the gutter and the overlay rows ----------------
  # The text lines and the margin rows are KEPT where nothing they are drawn
  # from changed (`drawnLines`, `drawnGutter`), and rebuilt otherwise. A
  # keystroke changes one line's text, so it re-lays one line, not the
  # viewport: rebuilding every line made the browser lay the whole viewport
  # out again on every key (measured at 100,000 lines: the layout forced by
  # the read phase was the largest cost of a keystroke's frame).
  var wantLines = jsArray()
  var wantGutter = jsArray()
  var nextLines = initTable[(int, int), tuple[sig: string, node: JsObject]]()
  var nextInputs = initTable[int, tuple[key: string, rows: int]]()
  var nextGutter = initTable[int, tuple[sig: string, node: JsObject]]()
  # Monaco's text and overlay layers have a box: a page that asks whether
  # `.view-lines` is visible (a zero-height box is not), or presses its
  # middle, finds it over the drawn text: as wide as the view or the widest
  # line, and from the document's start to the end of the text or of the
  # view, whichever comes first.
  let layerH = cstring($max(1, min(lay.contentHeight, ed.scrollTop + ed.height)) & "px")
  let layerW = cstring($max(max(1, ed.width - ed.contentLeftPx), ed.contentWidthPx) & "px")
  for layer in [ed.linesLayer, ed.overlays]:
    layer.setStyle("height", layerH)
    layer.setStyle("width", layerW)
  # The row backgrounds (the current line, a whole-row mark such as the
  # stop's grey row) are `width: 100%` of this layer, which scrolls with the
  # text. As wide as the view, they slid left with a sideways scroll and
  # left the view's right end bare. As Monaco's (`max(scrollWidth,
  # contentWidth)`), the layer reaches as far as the view can scroll.
  ed.overlays.setStyle("width", cstring($max(max(1, ed.width - ed.contentLeftPx) +
    ed.maxScrollLeft, ed.contentWidthPx) & "px"))
  # Monaco's view zones are as wide as what scrolls (`ViewZones.render`:
  # `max(scrollWidth, contentWidth)`), so a zone's `width: 100%` content (a
  # tracepoint editor, its results table) fits the view, not the 1e6 px box.
  ed.zonesLayer.setStyle("width", layerW)
  ed.glyphLayer.clearChildren()
  ed.overlays.clearChildren()
  if not ed.vbarRows.isNil: ed.vbarRows.clearChildren()
  var overlayRows = initTable[(int, int), JsObject]()
    ## keyed `(line1, row)`
  var lineRowsOf = initTable[int, seq[DisplayRow]]()
  var widestChars = 0
  for line1 in lines:
    let line0 = line1 - 1
    let top = lay.topOfLine(line1)
    let lt = ed.index.lineText(ed.doc.state.doc, line0)
    widestChars = max(widestChars, visualColumns(lt, ed.doc.viewPolicy.tabSize))
    var deco = decoByLine.getOrDefault(line0)
    if ed.semanticVersion == ed.doc.timeline.version and
       ed.semanticSpans.hasKey(line0):
      for sp in ed.semanticSpans[line0]:
        deco.inline.add (sp.fromCol, sp.toCol, sp.cls)
    # Everything this line's rows are drawn from, without cutting it into
    # spans: its place, its text, its decorations, the tokenizer's state at
    # its start (the tokens are a function of the text and that state), the
    # fold and the theme. Unchanged since the last frame, its rows are kept
    # as they are; a keystroke cuts only the line it changed.
    let folded = line0 in ed.doc.state.folded
    var tokenKey = ""
    if ed.lexer != lxNone:
      if line0 < ed.contextsValid and line0 < ed.contexts.len:
        tokenKey = "x" & ed.contexts[line0]
      else:
        ed.tokensBehind = true
        tokenKey = "f" & (if ed.contextsValid < ed.contexts.len: ed.contexts[ed.contextsValid] else: "")
    let inputs = $top & "|" & $ed.lineHeight & "|" & $ed.wrapCols & "|" &
      $ed.darkTheme & "|" & $folded & "|" & $ord(ed.lexer) & "|" & tokenKey & "|" &
      $deco & "|" & lt
    let rows = if ed.wrapCols > 0: wrapRowsOf(lt, ed.wrapCols,
                                              ed.doc.settings.policy, line0)
               else: @[DisplayRow(line: line0, startByte: 0, endByte: lt.len)]
    let foldable = isFoldable(ed.index, ed.doc.state.doc, line0)
    var reused = false
    block reuse:
      let prev = ed.drawnLineInputs.getOrDefault(line1)
      if prev.rows == 0 or prev.key != inputs: break reuse
      var all = true
      for k in 0 ..< prev.rows:
        if ed.drawnLines.getOrDefault((line1, k)).node.isNil: all = false
      if not all: break reuse
      for k in 0 ..< prev.rows:
        let kept = ed.drawnLines.getOrDefault((line1, k))
        nextLines[(line1, k)] = kept
        wantLines.jsPush(kept.node)
      nextInputs[line1] = prev
      reused = true
    if not reused:
      # Soft wrap: one `.view-line` per display row (Monaco's structure), the
      # spans cut at the row starts so none crosses a row.
      var breaks: seq[int] = @[]
      for k in 1 ..< rows.len: breaks.add rows[k].startByte
      let spans = lineSpans(lt, ed.lineTokenRuns(line0, lt), deco, breaks)
      inc ed.lineSpansBuilt
      nextInputs[line1] = (inputs, rows.len)
      var nextSpan = 0
      for k in 0 ..< rows.len:
        let last = k == rows.len - 1
        let firstSpan = nextSpan
        while nextSpan < spans.len and
              (last or spans[nextSpan].fromCol < rows[k + 1].startByte):
          inc nextSpan
        # Everything the row is drawn from: a row with the same inputs is the
        # same node (`spanEl`'s colour comes from the theme, so it is in here).
        # The theme once per line: a span's colour is its class's in the
        # theme, so the class (below) and the theme decide it.
        var sig = $(top + k * ed.lineHeight) & "|" & $ed.lineHeight & "|" &
                  (if ed.darkTheme: "d" else: "l")
        for i in firstSpan ..< nextSpan:
          let sp = spans[i]
          sig.add "|" & $sp.fromCol & ":" & $sp.kind & ":" & $sp.tokenClass & ":" &
            sp.classes.join(",") & ":" &
            sp.text
        if last and folded and foldable: sig.add "|folded"
        let kept = ed.drawnLines.getOrDefault((line1, k))
        var vl: JsObject
        if not kept.node.isNil and kept.sig == sig:
          vl = kept.node
        else:
          vl = createEl("div")
          vl.setClass("view-line")
          vl.setAttr("data-line", cstring($line1))
          vl.setAttr("data-row", cstring($k))
          vl.setStyle("top", cstring($(top + k * ed.lineHeight) & "px"))
          vl.setStyle("height", cstring($ed.lineHeight & "px"))
          vl.setStyle("line-height", cstring($ed.lineHeight & "px"))
          let outer = createEl("span")
          for i in firstSpan ..< nextSpan:
            outer.appendChild(ed.spanEl(spans[i]))
          if last and folded and foldable:
            # Monaco's folded-line ellipsis.
            let ell = createEl("span")
            ell.setClass("inline-folded")
            ell.textContent = cstring(" \u22EF ")
            outer.appendChild(ell)
          vl.appendChild(outer)
        nextLines[(line1, k)] = (sig, vl)
        wantLines.jsPush(vl)
    var isExecLine = false
    for c in deco.lineClasses:
      if hasClassToken(c, "on"):
        isExecLine = true
        break
    block gutter:
      let active = line0 == caretLine0
      let highlighted = line0 in caretLines0
      # Everything `renderGutterLine` draws the row from.
      let gsig = $top & "|" & $ed.lineHeight & "|" & $active & $highlighted &
        $foldable & $folded & "|" & $deco.marginClasses & $deco.lineClasses &
        $deco.lineDecoClasses & "|" & ed.gutterVcsClassFor(line1, deco) & "|" &
        $ed.gutterDiagKindFor(line1) & "|" & $ed.gutterStyle & "|" &
        $ed.chromeSettings.gutter.showGitChanges & $ed.chromeSettings.gutter.showDiagnostics &
        $ed.darkTheme & "|" & $ed.numberLabel(line1) & "|" & $ed.gutterPx & "," &
        $ed.glyphPx & "," & $ed.diagLanePx & "," & $ed.decoPx & "," & $ed.foldPx & "," &
        $ed.fixedSeparatorLeftPx & "|" & $codiconFontPresent()
      let keptG = ed.drawnGutter.getOrDefault(line1)
      let g =
        if not keptG.node.isNil and keptG.sig == gsig: keptG.node
        else: ed.renderGutterLine(line1, top, deco, active, foldable, folded,
                                  highlighted)
      nextGutter[line1] = (gsig, g)
      wantGutter.jsPush(g)
    ed.glyphLayer.appendChild(ed.glyphCell(line1, top, deco, isExecLine))
    for k in 0 ..< rows.len:
      let ov = createEl("div")
      ov.setStyle("position", "absolute")
      ov.setStyle("top", cstring($(top + k * ed.lineHeight) & "px"))
      ov.setStyle("width", "100%")
      ov.setStyle("height", cstring($ed.lineHeight & "px"))
      ov.setAttr("data-line", cstring($line1))
      ov.setAttr("data-row", cstring($k))
      for c in deco.lineClasses:
        let cd = createEl("div")
        cd.setClass(cstring("cdr " & c))
        cd.setStyle("position", "absolute")
        cd.setStyle("left", "0px")
        cd.setStyle("width", "100%")
        cd.setStyle("height", "100%")
        ov.appendChild(cd)
      let currentRow = line0 in caretLines0 and not hasSelection and highlightCurrent
      if currentRow:
        let cl = createEl("div")
        cl.setClass("current-line")
        cl.setStyle("position", "absolute")
        cl.setStyle("left", "0px")
        cl.setStyle("width", "100%")
        cl.setStyle("height", "100%")
        ov.appendChild(cl)
      # The row's background on under the vertical bar, to the panel's edge
      # (Nikolay, 2026-12-18): the text and the Flow values stop at the bar,
      # but the current line, the stop's row and every whole-row mark go on
      # through its transparent strip (`ct-vbar-rows`).
      if not ed.vbarRows.isNil and (currentRow or deco.lineClasses.len > 0):
        let sr = createEl("div")
        sr.setStyle("position", "absolute")
        sr.setStyle("left", "0px")
        sr.setStyle("top", cstring($(top + k * ed.lineHeight - ed.scrollTop) & "px"))
        sr.setStyle("width", "100%")
        sr.setStyle("height", cstring($ed.lineHeight & "px"))
        for c in deco.lineClasses:
          let cd = createEl("div")
          cd.setClass(cstring("cdr " & c))
          cd.setStyle("position", "absolute")
          cd.setStyle("left", "0px")
          cd.setStyle("width", "100%")
          cd.setStyle("height", "100%")
          sr.appendChild(cd)
        if currentRow:
          let cl = createEl("div")
          cl.setClass("current-line")
          cl.setStyle("position", "absolute")
          cl.setStyle("left", "0px")
          cl.setStyle("width", "100%")
          cl.setStyle("height", "100%")
          sr.appendChild(cl)
        ed.vbarRows.appendChild(sr)
      # Vertical indentation guides (matching Monaco's `.core-guide.core-guide-indent.vertical`
      # in `text_editor.styl`) so code lines and inserted ViewZones draw one continuous guide grid.
      if k == 0:
        var indentTab = 4
        if not ed.options.isNil and not isNilOrUndef(ed.options["tabSize"]):
          let ts = int(jsNum(ed.options["tabSize"]))
          if ts > 0: indentTab = ts
        var showGuides = true
        if not ed.options.isNil and not isNilOrUndef(ed.options["guides"]) and
           not isNilOrUndef(ed.options["guides"]["indentation"]):
          showGuides = ed.options["guides"]["indentation"].to(bool)
        if showGuides and lt.len > 0:
          var leadCols = 0
          var hasNonWs = false
          for ch in lt:
            if ch == ' ': inc leadCols
            elif ch == '\t': leadCols += indentTab - (leadCols mod indentTab)
            else:
              hasNonWs = true
              break
          let levels = if hasNonWs: leadCols div indentTab else: 0
          for lvl in 1 .. levels:
            let gCol = (lvl - 1) * indentTab
            let gEl = createEl("div")
            gEl.setClass("core-guide core-guide-indent vertical")
            gEl.setStyle("position", "absolute")
            gEl.setStyle("top", "0px")
            gEl.setStyle("left", cstring($(float(gCol) * ed.charWidth) & "px"))
            gEl.setStyle("width", cstring($(float(indentTab) * ed.charWidth) & "px"))
            gEl.setStyle("height", "100%")
            gEl.setStyle("pointer-events", "none")
            ov.appendChild(gEl)
      ed.overlays.appendChild(ov)
      overlayRows[(line1, k)] = ov
    lineRowsOf[line1] = rows
  ed.linesLayer.syncChildren(wantLines)
  ed.marginOverlays.syncChildren(wantGutter)
  ed.drawnLines = nextLines
  ed.drawnLineInputs = nextInputs
  ed.drawnGutter = nextGutter
  # ---- read: every x this frame needs, measured after one layout --------
  ed.renderPhase = cstring"read"
  type Rect = tuple[line1, row: int; cls, title, marker: string; x0, x1: float]
  var rects: seq[Rect] = @[]
  proc addRects(line1, fc, tc: int; cls, title, marker: string;
                lineBreak = false) =
    ## `[fc, tc)` of `line1` as one rectangle per display row it covers.
    let rows = lineRowsOf.getOrDefault(line1, @[DisplayRow(endByte: high(int))])
    for k, r in rows:
      let last = k == rows.len - 1
      var a, b: int
      if fc == tc:
        if rowOfByte(rows, fc) != k: continue
        a = fc
        b = tc
      else:
        a = max(fc, r.startByte)
        b = if last: tc else: min(tc, r.endByte)
        if b < a or (b == a and not (last and lineBreak)): continue
      var x1 = ed.xOfByteCol(line1, b, k)
      if last and lineBreak: x1 += ed.charWidth   # the line break
      rects.add (line1, k, cls, title, marker, ed.xOfByteCol(line1, a, k), x1)
  for r in ed.doc.state.selection.ranges:
    if r.isEmpty: continue
    let a = r.rangeFrom
    let b = r.rangeTo
    let la = ed.index.lineOfOffset(a)
    let lb = ed.index.lineOfOffset(b)
    for line1 in lines:
      let line0 = line1 - 1
      if line0 < la or line0 > lb: continue
      let ls = ed.index.lineStart(line0)
      let le = ed.index.lineEnd(line0)
      let fc = (if line0 == la: a - ls else: 0)
      let tc = (if line0 == lb: b - ls else: le - ls)
      addRects(line1, fc, tc, "cslr selected-text", "", "", line0 < lb)
  # The editor's display options (`editor_display`), from the Monaco-shaped
  # options the desktop hands every source editor (`ui/editor_options`): the
  # matching brackets (`matchBrackets`; `always` also boxes the pair around
  # the caret), the occurrences of the word at it (`occurrencesHighlight`),
  # and the rendered whitespace (`renderWhitespace`).
  var display = defaultEditorSettings()
  var problems: seq[string]
  for key in [MatchBracketsKey, OccurrencesHighlightKey, RenderWhitespaceKey]:
    let v = ed.optionOr("", cstring(key), nil)
    if not isNilOrUndef(v):
      applyEditorEntry(display, key, $v.to(cstring), problems)
  let bm = bracketHighlight(ed.doc.state.doc, ed.primaryOffset,
                            display.matchBrackets)
  if bm.found:
    for off in [bm.a, bm.b]:
      let l0 = ed.index.lineOfOffset(off)
      if (l0 + 1) notin lines: continue
      let ls = ed.index.lineStart(l0)
      addRects(l0 + 1, off - ls, off - ls + 1, "bracket-match", "", "")
  if display.occurrencesHighlight != ohOff and lines.len > 0:
    let main = ed.doc.state.selection.mainRange
    let fromLine0 = max(0, min(lines) - 1)
    let toLine0 = min(ed.index.lineCount - 1, max(lines) - 1)
    for (a, b) in occurrenceRanges(ed.doc.state.doc, main.head, main.isEmpty,
                                   display.occurrencesHighlight,
                                   (if ed.doc.state.wordSeparators.len > 0:
                                      ed.doc.state.wordSeparators
                                    else: UsualWordSeparators),
                                   ed.index.lineStart(fromLine0),
                                   ed.index.lineEnd(toLine0)):
      let l0 = ed.index.lineOfOffset(a)
      if (l0 + 1) notin lines or ed.index.lineOfOffset(b) != l0: continue
      let ls = ed.index.lineStart(l0)
      addRects(l0 + 1, a - ls, b - ls, "ct-occurrence wordHighlight", "", "")
  if display.renderWhitespace != rwNone:
    let sel = ed.doc.selectionCells
    for line1 in lines:
      var cols: seq[tuple[a, b: int]] = @[]
      for c in sel:
        if c.line == line1: cols.add (c.fromColumn - 1, c.toColumn - 1)
      for m in whitespaceMarks(ed.lineText(line1), ed.doc.viewPolicy,
                               display.renderWhitespace, cols):
        addRects(line1, m.byteInLine, m.byteInLine + 1,
                 "ct-whitespace " & (if m.tab: "ct-whitespace-tab"
                                     else: "ct-whitespace-space"), "", "")
  # Range `className` decorations (Monaco's word-level diff marks): a
  # rectangle over the range's columns, in the overlay layer.
  for line1 in lines:
    let d = decoByLine.getOrDefault(line1 - 1)
    for rc in d.rangeClasses:
      addRects(line1, rc.fromCol, rc.toCol, "cdr " & rc.cls, "", "")
  for m in ed.markers:
    for line1 in lines:
      if line1 < m.line or line1 > m.endLine: continue
      let lt = ed.lineText(line1)
      let fc = if line1 == m.line: byteColumnOf(lt, m.col) else: 0
      var tc = if line1 == m.endLine: byteColumnOf(lt, m.endCol) else: lt.len
      if tc <= fc: tc = min(lt.len, fc + 1)
      let cls = case m.severity
                of 8: "squiggly-error"
                of 4: "squiggly-warning"
                of 2: "squiggly-info"
                else: "squiggly-hint"
      addRects(line1, fc, tc, "cdr " & cls & " ct-marker", m.message,
               $m.severity & "@" & $line1)
  type Caret = tuple[line1, top: int; x: float; primary: bool]
  var carets: seq[Caret] = @[]
  for r in ed.doc.state.selection.ranges:
    let head = r.head
    let hl0 = ed.index.lineOfOffset(head)
    if (hl0 + 1) in lines:
      let bc = head - ed.index.lineStart(hl0)
      carets.add (hl0 + 1, lay.topOfLine(hl0 + 1) +
                    rowOfByte(lineRowsOf.getOrDefault(hl0 + 1), bc) * ed.lineHeight,
                  ed.xOfByteCol(hl0 + 1, bc), head == ed.primaryOffset)
  # Monaco's `ContentWidgetPositionPreference`: EXACT (0) at the line,
  # ABOVE (1) over it, BELOW (2) under it; the first listed is used.
  type WidgetPlace = tuple[node: JsObject; show: bool; x: float; top: int; pref: int]
  var places: seq[WidgetPlace] = @[]
  for w in ed.widgets:
    if w.overlay or w.node.isNil or not hasFn(w.widget, "getPosition"):
      continue
    let p = callMethod0(w.widget, "getPosition")
    if isNilOrUndef(p) or isNilOrUndef(p["position"]):
      places.add (w.node, false, 0.0, 0, 0)
      continue
    let line1 = int(jsNum(p["position"]["lineNumber"]))
    let col = int(jsNum(p["position"]["column"]))
    if line1 notin lines:
      places.add (w.node, false, 0.0, 0, 0)
      continue
    let lt = ed.lineText(line1)
    var preference = 0
    let pref = p["preference"]
    if not isNilOrUndef(pref) and jsLen(pref) > 0:
      preference = int(jsNum(pref[0]))
    let wc = byteColumnOf(lt, col)
    places.add (w.node, true, ed.xOfByteCol(line1, wc),
                lay.topOfLine(line1) +
                  rowOfByte(lineRowsOf.getOrDefault(line1), wc) * ed.lineHeight,
                preference)
  # The find session's matches on the drawn lines (Monaco's `findMatch`
  # and `currentFindMatch`), the shared session's own spans.
  if ed.find.open and ed.doc.state.search.pattern.len > 0:
    # The drawn lines' matches (`spansIn`): the session's set once its
    # bounded scan has finished, the lines' own matches while it runs.
    let winB = if lastL0 + 1 < ed.index.lineCount: ed.index.lineStart(lastL0 + 1)
               else: ed.doc.state.doc.len
    for m in ed.find.spansIn(ed.doc, ed.index.lineStart(max(0, firstL0)), winB):
      let l0 = ed.index.lineOfOffset(m.a)
      if l0 < firstL0: continue
      if l0 > lastL0: break
      let ls = ed.index.lineStart(l0)
      let le = ed.index.lineEnd(l0)
      let cls = if m.a == ed.find.current.a and m.b == ed.find.current.b:
                  "cdr currentFindMatch"
                else: "cdr findMatch"
      addRects(l0 + 1, m.a - ls, min(m.b, le) - ls, cls, "", "")
  # ---- write: the measured rectangles -----------------------------------
  ed.renderPhase = cstring"write-measured"
  for r in rects:
    let key = (r.line1, r.row)
    if not overlayRows.hasKey(key): continue
    let ov = overlayRows[key]
    overlayRect(ov, r.cls, r.x0, r.x1 - r.x0)
    if r.title.len > 0 or r.marker.len > 0:
      let last = ov.lastChild
      last.setAttr("title", cstring(r.title))
      last.setAttr("data-ct-marker", cstring(r.marker))
  ed.cursorsLayer.clearChildren()
  for c in carets:
    let el = createEl("div")
    el.setClass(if c.primary: "cursor ct-primary-cursor" else: "cursor ct-secondary-cursor")
    el.setStyle("position", "absolute")
    el.setStyle("left", cstring($c.x & "px"))
    el.setStyle("top", cstring($c.top & "px"))
    el.setStyle("height", cstring($ed.lineHeight & "px"))
    el.setStyle("width", "2px")
    el.setAttr("data-line", cstring($c.line1))
    ed.cursorsLayer.appendChild(el)
  for w in places:
    if not w.show:
      # Monaco moves a widget off the view and hides it; `display` is left
      # alone (the page sets it, `!important`, on the flow's widgets).
      w.node.setStyle("visibility", "hidden")
      w.node.setStyle("top", "-1000px")
      continue
    w.node.setStyle("visibility", "inherit")
    w.node.setStyle("position", "absolute")
    w.node.setStyle("left", cstring($w.x & "px"))
    case w.pref
    of 1:
      w.node.setStyle("top", cstring($w.top & "px"))
      w.node.setStyle("transform", "translateY(-100%)")
    of 2:
      w.node.setStyle("top", cstring($(w.top + ed.lineHeight) & "px"))
      w.node.setStyle("transform", "none")
    else:
      w.node.setStyle("top", cstring($w.top & "px"))
      w.node.setStyle("transform", "none")
  # Zones: positioned under their anchor lines.
  for z in ed.zones:
    let hiddenZone = not z.showInHidden and
                     zoneHidden(lay.hidden, ed.index.lineCount, z.afterLine)
    # Monaco's `IViewZone.onDomNodeTop`: where the zone is in the view (an
    # overlay that follows it, such as the diff's collapsed-region band).
    if not z.spec.isNil and hasFn(z.spec, "onDomNodeTop"):
      let top = if hiddenZone: -1_000_000
                else: lay.zoneTop(ZoneSpec(id: z.id, afterLine: z.afterLine,
                                           heightPx: z.heightPx)) - ed.scrollTop
      discard callFn(z.spec["onDomNodeTop"], toJs(top))
    if z.domNode.isNil: continue
    if hiddenZone:
      z.domNode.setStyle("display", "none")
      if not z.marginNode.isNil:
        z.marginNode.setStyle("display", "none")
      continue
    let zt = lay.zoneTop(ZoneSpec(id: z.id, afterLine: z.afterLine,
                                  heightPx: z.heightPx))
    var wantsFullWidth = false
    {.emit: [wantsFullWidth, " = (typeof ", z.domNode, ".getAttribute === 'function' && ",
      z.domNode, ".getAttribute('data-ct-full-width') === '1');"].}
    if wantsFullWidth and not ed.fullWidthZonesLayer.isNil:
      if z.domNode.parentNode != ed.fullWidthZonesLayer:
        ed.fullWidthZonesLayer.appendChild(z.domNode)
      z.domNode.setStyle("pointer-events", "auto")
      z.domNode.setStyle("left", "0px")
      z.domNode.setStyle("width", "100%")
    elif not ed.zonesLayer.isNil and z.domNode.parentNode != ed.zonesLayer:
      ed.zonesLayer.appendChild(z.domNode)
    z.domNode.setStyle("display", "block")
    z.domNode.setStyle("position", "absolute")
    z.domNode.setStyle("top", cstring($zt & "px"))
    z.domNode.setStyle("height", cstring($z.heightPx & "px"))
    if not z.marginNode.isNil:
      z.marginNode.setStyle("display", "block")
      z.marginNode.setStyle("position", "absolute")
      z.marginNode.setStyle("top", cstring($(zt - ed.scrollTop) & "px"))
      z.marginNode.setStyle("height", cstring($z.heightPx & "px"))
  # Scrollbars.
  let vh = ed.textViewportHeight
  if ed.wrapCols > 0:
    # Wrapped lines do not overflow: nothing scrolls sideways.
    widestChars = min(widestChars, ed.wrapCols)
  ed.contentWidthPx = int(float(widestChars + 2) * ed.charWidth)
  # Monaco's `_updateLineWidths`: the widest drawn line only grows, unless
  # every line was drawn, when it is known exactly.
  let drawnWidth = max(1, int(ceil(float(widestChars) * ed.charWidth)))
  if lines.len > 0 and lines[0] == 1 and lines[^1] == ed.index.lineCount:
    ed.maxLineWidthPx = drawnWidth
  else:
    ed.maxLineWidthPx = max(ed.maxLineWidthPx, drawnWidth)
  let ch = max(1, ed.contentHeight)
  let sbVis = ed.chromeSettings.scrollbar.visibility
  let overflows = ch > vh and vh > 0
  let showVbar =
    case sbVis
    of svNever: false
    of svAlways: vh > 0
    of svAuto, svHover: overflows
  if showVbar:
    ed.vbar.setClass(cstring(if ed.scrollbarDragging: "visible scrollbar vertical dragging"
                             else: "visible scrollbar vertical"))
    ed.vbar.setStyle("display", "block")
    if overflows:
      let sliderH = max(20.0, float(vh) * float(vh) / float(ch))
      let sliderTop = (float(vh) - sliderH) * float(ed.scrollTop) / float(max(1, ch - vh))
      ed.vslider.setStyle("display", "block")
      ed.vslider.setStyle("height", cstring($sliderH & "px"))
      ed.vslider.setStyle("top", cstring($sliderTop & "px"))
    else:
      ed.vslider.setStyle("display", "none")
    ed.renderOverviewRulerDom(vh)
    ed.scrollable.setStyle("width",
      cstring($(max(0, ed.width - ed.contentLeftPx - ScrollbarPx)) & "px"))
    if not ed.fullWidthZonesLayer.isNil:
      ed.fullWidthZonesLayer.setStyle("width",
        cstring($(max(0, ed.width - ScrollbarPx)) & "px"))
  else:
    ed.vbar.setClass("invisible scrollbar vertical")
    ed.vbar.setStyle("display", "none")
    if not ed.overviewRuler.isNil: ed.overviewRuler.clearChildren()
    ed.scrollable.setStyle("width",
      cstring($(max(0, ed.width - ed.contentLeftPx)) & "px"))
    if not ed.fullWidthZonesLayer.isNil:
      ed.fullWidthZonesLayer.setStyle("width", cstring($max(0, ed.width) & "px"))
  # The horizontal scrollbar (D-59): under the text, in the room
  # `contentHeight` already keeps below the last line while a line, or the
  # values drawn after it, reach past the right edge (`horizontalScrollbarPx`,
  # Monaco's rule). It was never drawn, so a mouse without a sideways wheel
  # had nothing to drag and nothing showed that a line went on.
  let hbarPx = ed.horizontalScrollbarPx
  let maxLeft = ed.maxScrollLeft
  if not ed.hbar.isNil:
    # `never` from `scrollbar.vertical: "hidden"` hides only the vertical
    # bar, as in Monaco; `scrollbar.horizontal: "hidden"` is
    # `horizontalScrollbarPx`'s to answer.
    if hbarPx > 0 and maxLeft > 0 and (sbVis != svNever or ed.vbarHiddenByOption):
      let trackW = max(0, ed.width - ed.contentLeftPx -
                          (if showVbar: ScrollbarPx else: 0))
      let viewW = max(1, ed.textViewportWidth)
      let sliderW = min(float(trackW),
                        max(20.0, float(trackW) * float(viewW) / float(viewW + maxLeft)))
      let sliderLeft = (float(trackW) - sliderW) * float(ed.scrollLeft) / float(maxLeft)
      ed.hbar.setClass(cstring(if ed.hScrollbarDragging: "visible scrollbar horizontal dragging"
                               else: "visible scrollbar horizontal"))
      ed.hbar.setStyle("display", "block")
      ed.hbar.setStyle("left", cstring($ed.contentLeftPx & "px"))
      ed.hbar.setStyle("width", cstring($trackW & "px"))
      ed.hbar.setStyle("height", cstring($hbarPx & "px"))
      ed.hslider.setStyle("width", cstring($sliderW & "px"))
      ed.hslider.setStyle("left", cstring($sliderLeft & "px"))
    else:
      ed.hbar.setClass("invisible scrollbar horizontal")
      ed.hbar.setStyle("display", "none")
  ed.linesContent.setStyle("height", cstring($max(1, lay.contentHeight) & "px"))
  ed.scheduleTextarea()
  ed.root.setAttr("data-ct-scrollbar-visibility", cstring($sbVis))
  # The rule below that hides the horizontal bar under `never` lets it be
  # while only the vertical one was hidden (`vbarHiddenByOption`).
  if ed.vbarHiddenByOption: ed.root.setAttr("data-ct-vbar-only-hidden", "1")
  else: discard ed.root.removeAttribute(cstring"data-ct-vbar-only-hidden")
  ed.root.setAttr("data-ct-overview-ruler",
    cstring(if ed.chromeSettings.scrollbar.overviewRuler.enabled: "true" else: "false"))
  ed.root.setAttr("data-ct-overview-lanes",
    cstring($ed.chromeSettings.scrollbar.overviewRuler.lanes))
  ed.root.setAttr("data-ct-fold-controls",
    cstring($ed.chromeSettings.gutter.showFoldControls))
  ed.root.setAttr("data-ct-gutter-style",
    cstring($ed.chromeSettings.gutter.style))
  ed.root.setAttr("data-ct-gutter-git-changes",
    cstring(if ed.chromeSettings.gutter.showGitChanges: "true" else: "false"))
  ed.root.setAttr("data-ct-gutter-diagnostics",
    cstring(if ed.chromeSettings.gutter.showDiagnostics: "true" else: "false"))
  ed.root.setAttr("data-ct-gutter-active-line-number",
    cstring(if ed.chromeSettings.gutter.highlightActiveLineNumber: "true" else: "false"))
  ed.root.setAttr("data-ct-caret", cstring($(caretLine0 + 1)))
  ed.root.setAttr("data-ct-lines", cstring($ed.index.lineCount))
  ed.root.setAttr("data-ct-scroll-top", cstring($ed.scrollTop))
  ed.root.setAttr("data-ct-mode", cstring($ed.doc.state.mode))
  ed.root.setAttr("data-ct-keymap", cstring($ed.doc.model))
  ed.root.setAttr("data-ct-read-only", cstring(if ed.readOnly: "true" else: "false"))
  # Monaco's `onDidContentSizeChange`: a collapsed region opened, a zone
  # added — after this frame, so a listener that lays the editor out again
  # does not draw inside the frame that told it.
  let size = (ch, ed.contentWidthPx)
  if size != ed.contentSizeSeen:
    ed.contentSizeSeen = size
    let ev = jsNew()
    ev["contentHeight"] = ch
    ev["contentWidth"] = ed.contentWidthPx
    queueRender(proc() =
      if not ed.disposed: ed.fire("contentSize", ev))
  if lay.hidden != ed.hiddenRangesSeen:
    ed.hiddenRangesSeen = lay.hidden
    queueRender(proc() =
      if not ed.disposed: ed.fire("hiddenAreas", jsNew()))
  if ed.tokensBehind: ed.tokenizeInBackground()
  ed.renderPhase = cstring""
  ed.fire("render", jsNew())

# ---------------------------------------------------------------------------
# The text area: input, composition and the screen reader's view
# ---------------------------------------------------------------------------

proc updateTextarea(ed: SharedEditor; measuredX = NaN) =
  ## The hidden text area holds the caret's line — what a screen reader reads
  ## for the line and the caret, as Monaco's does — with its own caret at the
  ## caret's column, and sits at the caret so the IME's candidate window
  ## opens there. `render` passes the caret's x from its read phase; called
  ## between frames, it measures.
  if ed.textarea.isNil or ed.composing: return
  let head = ed.primaryOffset
  let l0 = ed.index.lineOfOffset(head)
  let lt = ed.index.lineText(ed.doc.state.doc, l0)
  let col16 = monacoColumnOf(lt, head - ed.index.lineStart(l0)) - 1
  var selFrom = col16
  var selTo = col16
  let main = ed.doc.state.selection.mainRange
  if not main.isEmpty:
    let la = ed.index.lineOfOffset(main.rangeFrom)
    let lb = ed.index.lineOfOffset(main.rangeTo)
    if la == l0 and lb == l0:
      selFrom = monacoColumnOf(lt, main.rangeFrom - ed.index.lineStart(l0)) - 1
      selTo = monacoColumnOf(lt, main.rangeTo - ed.index.lineStart(l0)) - 1
  # The value and selection are written when either changed, or when the
  # text area's own no longer match (typing into it changes them).
  if ed.taDrawn.value != lt or $ed.textarea.value.to(cstring) != lt or
     ed.taDrawn.selFrom != selFrom or ed.taDrawn.selTo != selTo or
     ed.textarea.selectionStart.to(int) != selFrom or
     ed.textarea.selectionEnd.to(int) != selTo:
    inc ed.textareaWrites
    ed.textarea.value = cstring(lt)
    try:
      discard ed.textarea.setSelectionRange(selFrom, selTo)
    except CatchableError:
      discard
    ed.taDrawn.value = lt
    ed.taDrawn.selFrom = selFrom
    ed.taDrawn.selTo = selTo
  let label = "Editor content, line " & $(l0 + 1) & " of " & $ed.index.lineCount &
    ", column " & $(col16 + 1)
  if ed.taDrawn.label != label:
    inc ed.textareaWrites
    ed.textarea.setAttr("aria-label", cstring(label))
    ed.taDrawn.label = label
  if ed.taDrawn.readOnly != ed.readOnly or ed.taDrawn.lineHeight == 0:
    ed.textarea.setAttr("aria-readonly", cstring(if ed.readOnly: "true" else: "false"))
    ed.taDrawn.readOnly = ed.readOnly
  if (l0 + 1) in ed.visible:
    let x = if measuredX.isNaN: ed.xOfByteCol(l0 + 1, head - ed.index.lineStart(l0))
            else: measuredX
    let top = $(ed.topForByteCol(l0 + 1, head - ed.index.lineStart(l0)) - ed.scrollTop) & "px"
    let left = $(ed.contentLeftPx.float + x - ed.scrollLeft.float) & "px"
    if ed.taDrawn.top != top or ed.taDrawn.left != left:
      inc ed.textareaWrites
      ed.textarea.setStyle("top", cstring(top))
      ed.textarea.setStyle("left", cstring(left))
      ed.taDrawn.top = top
      ed.taDrawn.left = left
  if ed.taDrawn.lineHeight != ed.lineHeight:
    ed.textarea.setStyle("height", cstring($ed.lineHeight & "px"))
    ed.taDrawn.lineHeight = ed.lineHeight

proc scheduleTextarea(ed: SharedEditor) =
  ## The hidden text area follows a frame on the next animation frame, not
  ## inside it: a frame drawn for a keystroke runs inside the key's handler,
  ## and writing a focused text area's value there makes the browser lay
  ## out the lines the frame just drew (Monaco writes its text area in its
  ## own render, on an animation frame). Several frames before the next one
  ## are one sync. During an input method's composition nothing is written:
  ## the composition is the text area's, and `compositionend` syncs it.
  if ed.textareaQueued or ed.disposed: return
  ed.textareaQueued = true
  rafLater(proc() =
    ed.textareaQueued = false
    if ed.disposed or ed.composing: return
    inc ed.textareaSyncs
    ed.updateTextarea())

proc flushTextarea*(ed: SharedEditor) =
  ## A pending text-area sync, now (for a caller that reads the text area
  ## in the same task).
  if ed.textareaQueued and not ed.composing and not ed.disposed:
    ed.textareaQueued = false
    inc ed.textareaSyncs
    ed.updateTextarea()

# ---------------------------------------------------------------------------
# Changes
# ---------------------------------------------------------------------------

proc revealOffset*(ed: SharedEditor; offset: int; center = false)

proc afterDocumentChange*(ed: SharedEditor; before: DocumentVersion;
                          beforeText: string) =
  ## The document moved: map the decorations, drop the tokenizer states from
  ## the first changed line on, tell the listeners, and draw.
  let now = ed.doc.timeline.version
  if now == before: return
  let known = ed.doc.timeline.knows(before)
  let cs = if known: ed.doc.timeline.delta(before)
           else: identityChangeSet(beforeText.len)
  # The editor's own index is the one before the change (or is made so); it
  # is read here and then moved in place, never bound to a second name: on
  # the JS backend that binding copies every line start.
  if not (ed.index.built and ed.index.version == before and
          ed.index.textLen == beforeText.len):
    installIndex(ed, buildLineIndex(beforeText, before))
  template oldIx: LineIndex = ed.index
  let oldLineCount = oldIx.lineCount
  var firstLine0 = high(int)
  var lastLine0 = 0
  var changes = jsArray()
  for r in cs.changedRangeSeq(individual = true):
    let l0 = oldIx.lineOfOffset(r.fromA)
    firstLine0 = min(firstLine0, l0)
    lastLine0 = max(lastLine0, oldIx.lineOfOffset(r.toA))
    let ch = jsNew()
    let p1 = oldIx.positionOfOffset(beforeText, r.fromA)
    let p2 = oldIx.positionOfOffset(beforeText, r.toA)
    let rng = jsNew()
    rng["startLineNumber"] = p1.lineNumber
    rng["startColumn"] = p1.column
    rng["endLineNumber"] = p2.lineNumber
    rng["endColumn"] = p2.column
    ch["range"] = rng
    ch["rangeOffset"] = r.fromA
    ch["rangeLength"] = r.toA - r.fromA
    let newText = ed.doc.state.doc[min(r.fromB, ed.doc.state.doc.len) ..<
                                   min(r.toB, ed.doc.state.doc.len)]
    ch["text"] = cstring(newText)
    changes.jsPush(ch)
  # The line index moves by the change in place (`updateLineIndex`: the
  # starts the edit touched, the later ones shifted lazily), rather than
  # being rebuilt or copied.
  if known: ed.index.updateLineIndex(cs, ed.doc.state.doc, now)
  else: installIndex(ed, buildLineIndex(ed.doc.state.doc, now))
  if firstLine0 != high(int):
    ed.retokenizeChange(firstLine0, max(firstLine0, lastLine0),
                        ed.index.lineCount - oldLineCount)
  ed.decos.followDocument(ed.doc)
  let ev = jsNew()
  ev["changes"] = changes
  ev["versionId"] = ordinal(now)
  ev["isFlush"] = false
  ed.fire("content", ev)
  if not ed.model.isNil:
    ed.fire("modelContent", ev)

proc fireCursor(ed: SharedEditor; source: string) =
  let p = ed.positionAt(ed.primaryOffset)
  let ev = jsNew()
  let pos = jsNew()
  pos["lineNumber"] = p.lineNumber
  pos["column"] = p.column
  ev["position"] = pos
  ev["source"] = cstring(source)
  ev["reason"] = 3
  ed.fire("cursorPosition", ev)
  ed.fire("cursorSelection", ev)

proc runCoreStep*(ed: SharedEditor; source: string;
                  step: proc(d: var EditingDocument): EditingOutcome): EditingOutcome =
  ## Every change to the document goes through here: the step runs against the
  ## core, then the editor follows what it did.
  let beforeV = ed.doc.timeline.version
  let beforeText = sameString(ed.doc.state.doc)
  let beforeHead = ed.primaryOffset
  let beforeSel = ed.doc.state.selection
  result = step(ed.doc)
  if ed.doc.timeline.version != beforeV:
    ed.afterDocumentChange(beforeV, beforeText)
  ed.ensureIndex()
  if ed.primaryOffset != beforeHead or ed.doc.state.selection != beforeSel or
     ed.doc.timeline.version != beforeV:
    # A find's move is revealed by the find itself, centred when the match
    # was off-screen (`afterFindMove`), as Monaco's find widget does.
    if source != "find": ed.revealOffset(ed.primaryOffset)
    ed.fireCursor(source)
  ed.requestRender()

proc syncModel*(ed: SharedEditor; base: BaseKeymap) =
  ## Follow the desktop's base keymap (the router's `base`).
  if ed.doc.model != base:
    ed.doc.switchModel(base)

proc applyKeyName*(ed: SharedEditor; name: string): KeyApplication =
  ## One canonical key through the document's own keymap — the call the
  ## terminal's and GPUI's edit arms make (`editScopeOf`).
  var app: KeyApplication
  discard ed.runCoreStep("keyboard", proc(d: var EditingDocument): EditingOutcome =
    app = d.applyKey(editScopeOf(d), name, int64(nowMs()))
    app.outcome)
  app

proc probeKey*(ed: SharedEditor; name: string): EditingResolution =
  ## What the document's keymap WOULD do with `name`, with no effect.
  let km = if ed.doc.imported.isNil: keymapOf(ed.doc.model).keymap
           else: ed.doc.imported.keymap
  resolveKey(ed.doc.state, km, editScopeOf(ed.doc), name, int64(nowMs()))

proc applyResolved*(ed: SharedEditor; res: EditingResolution): KeyApplication =
  ## An operation the router resolved, run by the core.
  var app: KeyApplication
  discard ed.runCoreStep("keyboard", proc(d: var EditingDocument): EditingOutcome =
    app = d.applyResolved(res, int64(nowMs()))
    app.outcome)
  app

proc applyNamedOp*(ed: SharedEditor; name: string; args = OpArgs();
                   source = "api"): EditingOutcome =
  ed.runCoreStep(source, proc(d: var EditingDocument): EditingOutcome =
    d.applyNamed(name, args, int64(nowMs())))

proc insertText*(ed: SharedEditor; s: string; source = "keyboard"): EditingOutcome =
  ## Text the operating system's input produced (an IME's commit, a dead
  ## key's character, a layout's letter the key name does not carry).
  if s.len == 0: return eoIgnored
  ed.applyNamedOp("insert-text", OpArgs(text: s), source)

proc selectedText*(ed: SharedEditor): string =
  var parts: seq[string] = @[]
  for r in ed.doc.state.selection.ranges:
    if not r.isEmpty:
      parts.add ed.doc.state.doc[r.rangeFrom ..< r.rangeTo]
  parts.join("\n")

# ---------------------------------------------------------------------------
# Scrolling
# ---------------------------------------------------------------------------

proc fireScroll(ed: SharedEditor; topChanged, leftChanged: bool) =
  let ev = jsNew()
  ev["scrollTop"] = ed.scrollTop
  ev["scrollLeft"] = ed.scrollLeft
  ev["scrollHeight"] = ed.scrollHeightPx
  ev["scrollTopChanged"] = topChanged
  ev["scrollLeftChanged"] = leftChanged
  ed.fire("scroll", ev)

proc setScroll*(ed: SharedEditor; top, left: int) =
  let t0 = ed.scrollTop
  let l0 = ed.scrollLeft
  ed.scrollTop = top
  ed.scrollLeft = left
  ed.clampScroll()
  if ed.scrollTop != t0 or ed.scrollLeft != l0:
    ed.render()
    ed.fireScroll(ed.scrollTop != t0, ed.scrollLeft != l0)

type
  RevealKind* = enum
    ## Monaco's `VerticalRevealType`s that the editor API reaches.
    rkSimple,                   ## `revealLine`, `revealPosition`, `revealRange`
    rkCenter,                   ## `…InCenter`
    rkCenterIfOutsideViewport,  ## `…InCenterIfOutsideViewport`
    rkNearTop                   ## `revealLineNearTop`

proc surroundingLines(ed: SharedEditor): int =
  ## How many lines an API reveal keeps around its box: Monaco's
  ## `max(cursorSurroundingLines, stickyScroll.enabled ? maxLineCount : 0)`.
  ## Sticky scroll is on by default (maxLineCount 5), and the desktop's
  ## editors do not turn it off, so a reveal from the API keeps five lines
  ## above the line it reveals.
  var around = 0
  var sticky = true
  var stickyLines = 5
  if not ed.options.isNil:
    let csl = ed.options["cursorSurroundingLines"]
    if not isNilOrUndef(csl): around = int(jsNum(csl))
    let ss = ed.options["stickyScroll"]
    if not isNilOrUndef(ss):
      if not isNilOrUndef(ss["enabled"]): sticky = ss["enabled"].to(bool)
      if not isNilOrUndef(ss["maxLineCount"]): stickyLines = int(jsNum(ss["maxLineCount"]))
  max(around, if sticky: stickyLines else: 0)

proc revealScrollTop*(ed: SharedEditor; firstLine1, lastLine1: int;
                      kind: RevealKind): int =
  ## The scroll top Monaco's `ViewLines._computeScrollTopToRevealRange` picks
  ## for a reveal from the API (source `api`, not a minimal reveal) of lines
  ## `firstLine1 .. lastLine1`: the box is the lines plus `context` lines of
  ## padding above and `context - 1` below, `context` being
  ## `min(viewport lines / 2, surroundingLines)`. A centred reveal puts the
  ## padded box's middle at the view's middle, so with any padding the
  ## revealed line's TOP sits at the middle (not the line's middle), and an
  ## `…IfOutsideViewport` reveal moves the view unless the whole padded box
  ## is inside it. The scroll position is truncated to whole pixels as
  ## Monaco's scroll state does (`| 0`).
  let lh = ed.lineHeight
  let vh = ed.textViewportHeight
  let viewStart = float(ed.scrollTop)
  let viewEnd = viewStart + float(vh)
  var boxStart = float(ed.topForLine(firstLine1))
  # A wrapped line's box is all its rows.
  var boxEnd = float(ed.topForLine(lastLine1) + lh * ed.layoutNow.rowsOfLine(lastLine1))
  let context = min(float(vh) / float(max(1, lh)) / 2.0, float(ed.surroundingLines))
  var padBottom = max(0.0, context - 1.0) * float(lh)
  if kind == rkSimple: padBottom += float(lh)
  boxStart -= context * float(lh)
  boxEnd += padBottom
  var st: float
  if boxEnd - boxStart > float(vh):
    st = boxStart
  else:
    case kind
    of rkNearTop:
      let gap = max(5.0 * float(lh), float(vh) * 0.2)
      st = max(boxEnd - float(vh), boxStart - gap)
    of rkCenter, rkCenterIfOutsideViewport:
      if kind == rkCenterIfOutsideViewport and viewStart <= boxStart and
         boxEnd <= viewEnd:
        st = viewStart
      else:
        st = max(0.0, (boxStart + boxEnd) / 2.0 - float(vh) / 2.0)
    of rkSimple:
      # `_computeMinimumScrolling`, on whole pixels.
      let vs = int(viewStart)
      let ve = int(viewEnd)
      let bs = int(boxStart)
      let be = int(boxEnd)
      if be - bs < ve - vs:
        if bs < vs: st = float(bs)
        elif be > ve: st = float(max(0, be - (ve - vs)))
        else: st = viewStart
      else:
        st = float(bs)
  int(st)

proc revealLines*(ed: SharedEditor; firstLine1, lastLine1: int; kind: RevealKind) =
  ## A reveal from the editor API, as Monaco makes it (`revealScrollTop`).
  ed.setScroll(ed.revealScrollTop(firstLine1, lastLine1, kind), ed.scrollLeft)

proc revealLine*(ed: SharedEditor; line1: int; center = false) =
  ed.revealLines(line1, line1, if center: rkCenter else: rkSimple)

proc revealOffset*(ed: SharedEditor; offset: int; center = false) =
  ed.ensureIndex()
  let l0 = ed.index.lineOfOffset(offset)
  # A caret on a hidden area's line: its owner shows it.
  if ed.hiddenAreas.len > 0 and not ed.onHiddenLine.isNil and
     ed.hiddenAreas.isHidden(l0):
    discard ed.onHiddenLine(l0 + 1)
  # A caret inside a fold opens it (Monaco reveals hidden lines).
  let hidden = hiddenRanges(ed.index, ed.doc.state.doc, ed.doc.state.folded)
  if hidden.isHidden(l0):
    var kept: seq[int] = @[]
    for h in ed.doc.state.folded:
      let e = foldEnd(ed.index, ed.doc.state.doc, h)
      if not (h < l0 and l0 <= e): kept.add h
    ed.doc.state.folded = kept
  if ed.height <= 0: return
  let top = ed.topForByteCol(l0 + 1, offset - ed.index.lineStart(l0))
  let vh = ed.textViewportHeight
  var st = ed.scrollTop
  if center: st = top - (vh - ed.lineHeight) div 2
  elif top < st: st = top
  elif top + ed.lineHeight > st + vh: st = top + ed.lineHeight - vh
  # Horizontal: keep the caret's column in view.
  var sl = ed.scrollLeft
  let lt = ed.index.lineText(ed.doc.state.doc, l0)
  let col = clamp(offset - ed.index.lineStart(l0), 0, lt.len)
  let approx = int(float(columnAt(lt, col)) * ed.charWidth)
  let vw = ed.textViewportWidth
  if ed.wrapCols > 0: sl = 0
  elif approx < sl: sl = max(0, approx - int(ed.charWidth * 4))
  elif approx > sl + vw - int(ed.charWidth * 2): sl = approx - vw + int(ed.charWidth * 4)
  ed.scrollTop = st
  ed.scrollLeft = sl
  ed.clampScroll()

# ---------------------------------------------------------------------------
# Pointer
# ---------------------------------------------------------------------------

type
  Hit = object
    targetType: int
    line1: int
    column: int        ## Monaco column
    offset: int
    element: JsObject
    pe: PointerElement
    zoneId: int

proc hitAt(ed: SharedEditor; clientX, clientY: float; target: JsObject;
           caretTie = true): Hit =
  ed.ensureIndex()
  let rootRect = rectOf(ed.root)
  let y = clientY - jsNum(rootRect.top) + float(ed.scrollTop)
  let lay = ed.layoutNow
  result.line1 = lay.lineAtY(int(y))
  # Soft wrap: the display row of the line under y.
  let hitRow = clamp((int(y) - lay.topOfLine(result.line1)) div max(1, ed.lineHeight),
                     0, lay.rowsOfLine(result.line1) - 1)
  result.element = target
  # Which layer was pressed: a widget, a zone, the gutter or the text.
  var node = target
  while not isNilOrUndef(node) and node != ed.root:
    if not isNilOrUndef(node.getAttribute) and hasFn(node, "getAttribute"):
      let t = node.getAttribute(cstring"data-ct-target")
      if not isNilOrUndef(t):
        case $jsStr(t)
        of "glyph": result.targetType = mtGutterGlyphMargin; result.pe = peGutterGlyph
        of "number": result.targetType = mtGutterLineNumbers; result.pe = peGutterLineNumber
        of "decorations": result.targetType = mtGutterLineDecorations; result.pe = peGutterLineNumber
        of "fold":
          # A line's fold chevron (Monaco's folding lane): the pointer
          # table's `peFoldToggle`. Prefer the row's exact `data-line`
          # attribute so clicking a fold chevron adjacent to a ViewZone
          # always targets that exact line.
          result.targetType = mtGutterLineDecorations
          result.pe = peFoldToggle
          if not isNilOrUndef(node.parentNode) and hasFn(node.parentNode, "getAttribute"):
            let dl = node.parentNode.getAttribute(cstring"data-line")
            if not isNilOrUndef(dl):
              let parsed = parseInt($jsStr(dl))
              if parsed >= 1 and parsed <= ed.index.lineCount:
                result.line1 = parsed
          if not isFoldable(ed.index, ed.doc.state.doc, result.line1 - 1):
            result.line1 = 0
        of "zone": result.targetType = mtContentViewZone
        of "widget": result.targetType = mtContentWidget
        of "overlay-widget": result.targetType = mtOverlayWidget
        of "scrollbar", "overview-ruler", "overview-tick":
          result.targetType = mtScrollbar
        else: discard
        if result.targetType != 0: break
    node = node.parentNode
  let lt = ed.index.lineText(ed.doc.state.doc, result.line1 - 1)
  var byteCol = lt.len
  if result.targetType == 0 or result.targetType == mtContentText:
    # The text: the browser's own caret position under the point.
    let r = caretRangeAt(clientX, clientY)
    var found = false
    if not isNilOrUndef(r):
      let n = r.startContainer
      let sp = n.parentNode
      if not isNilOrUndef(sp) and hasFn(sp, "getAttribute") and
         not isNilOrUndef(sp.getAttribute(cstring"data-col")) and
         $jsStr(sp.getAttribute(cstring"data-kind")) == "skText" and
         ed.linesLayer.contains(sp):
        let vl = sp.parentNode.parentNode
        let l1 = parseInt($jsStr(vl.getAttribute(cstring"data-line")))
        if l1 == result.line1:
          let from0 = parseInt($jsStr(sp.getAttribute(cstring"data-col")))
          let off16 = int(jsNum(r.startOffset))
          let spanText = $jsStr(n.data)
          byteCol = from0 + byteColumnOf(spanText, off16 + 1)
          found = true
          # A press on the middle of a character: Monaco places the caret
          # after it (the browser's caret position rounds the tie to the
          # left, and a mouse event's coordinates are whole pixels, so the
          # middle is taken to within one). Measured against the drawn
          # boundaries either side.
          let xr = clientX - jsNum(rectOf(ed.linesContent).left)
          if caretTie and byteCol < lt.len:
            var nextCol = byteCol + 1
            while nextCol < lt.len and (ord(lt[nextCol]) and 0xC0) == 0x80: inc nextCol
            let a = ed.xOfByteCol(result.line1, byteCol)
            let b = ed.xOfByteCol(result.line1, nextCol)
            if b > a and xr >= (a + b) / 2 - 1.0: byteCol = nextCol
    if not found:
      # Past the end of the line, or between spans: by x.
      let x = clientX - jsNum(rectOf(ed.linesContent).left)
      var first = 0
      var n = lt.len
      if ed.wrapCols > 0:
        let rows = ed.lineRows(result.line1)
        if hitRow < rows.len:
          first = rows[hitRow].startByte
          n = rows[hitRow].endByte
          # A row's end is the next row's start: a press past a
          # continued row's text lands before its last character's end.
          if hitRow < rows.len - 1 and n > first:
            dec n
            while n > first and (ord(lt[n]) and 0xC0) == 0x80: dec n
      byteCol = n
      for c in first .. n:
        if ed.xOfByteCol(result.line1, c, hitRow) + ed.charWidth / 2 > x:
          byteCol = c
          break
      result.targetType = if byteCol >= lt.len: mtContentEmpty else: mtContentText
    else:
      result.targetType = mtContentText
    result.pe = peText
  byteCol = clamp(byteCol, 0, lt.len)
  result.offset = ed.index.lineStart(result.line1 - 1) + byteCol
  result.column = monacoColumnOf(lt, byteCol)

proc mouseEventOf(ed: SharedEditor; ev: JsObject; h: Hit): JsObject =
  ## Monaco's `IEditorMouseEvent`.
  result = jsNew()
  let e = jsNew()
  e["browserEvent"] = ev
  e["ctrlKey"] = ev.ctrlKey
  e["altKey"] = ev.altKey
  e["shiftKey"] = ev.shiftKey
  e["metaKey"] = ev.metaKey
  let button = int(jsNum(ev.button))
  e["leftButton"] = button == 0
  e["middleButton"] = button == 1
  e["rightButton"] = button == 2
  e["buttons"] = ev.buttons
  e["detail"] = ev.detail
  e["posx"] = ev.pageX
  e["posy"] = ev.pageY
  e["target"] = ev.target
  e["timestamp"] = nowMs()
  e["preventDefault"] = proc() = discard ev.preventDefault()
  e["stopPropagation"] = proc() = discard ev.stopPropagation()
  result["event"] = e
  let t = jsNew()
  t["type"] = h.targetType
  t["element"] = h.element
  if h.line1 > 0 and h.targetType notin [mtOverlayWidget, mtContentWidget]:
    let p = jsNew()
    p["lineNumber"] = h.line1
    p["column"] = h.column
    t["position"] = p
    let rng = jsNew()
    rng["startLineNumber"] = h.line1
    rng["startColumn"] = h.column
    rng["endLineNumber"] = h.line1
    rng["endColumn"] = h.column
    t["range"] = rng
  else:
    t["position"] = jsNull
  t["mouseColumn"] = h.column
  let detail = jsNew()
  detail["isAfterLines"] = false
  t["detail"] = detail
  result["target"] = t

proc focusEditor*(ed: SharedEditor) =
  if ed.textarea.isNil: return
  discard ed.textarea.focus()

proc hasTextFocus*(ed: SharedEditor): bool =
  not ed.textarea.isNil and docActive() == ed.textarea

proc nearestSharedEditorRoot(ev: JsObject): JsObject {.importjs:
  "((e) => { const p = e.composedPath ? e.composedPath() : []; for (const n of p) { if (n && n.hasAttribute && n.hasAttribute('data-ct-shared-editor')) return n; } return null; })(#)".}
  ## The innermost shared editor the event passed through, read off the
  ## path the browser fixed when it dispatched it: a nested editor's own
  ## press handler redraws its lines, which detaches the pressed span, so the
  ## target's ancestors no longer lead to it by the time the event bubbles on.

proc hbarPinOf(bar: JsObject): JsObject {.importjs: "(#.__ctPinY || 0)".}

proc setScrollbarNear(ed: SharedEditor; nearV, nearH: bool) =
  ## Only a change touches the DOM: a class on the root, which the handles'
  ## transform follows (text_editor.styl).
  if nearV != ed.nearVbar:
    ed.nearVbar = nearV
    if nearV: discard ed.root.classList.add(cstring"ct-near-vbar")
    else: discard ed.root.classList.remove(cstring"ct-near-vbar")
  if nearH != ed.nearHbar:
    ed.nearHbar = nearH
    if nearH: discard ed.root.classList.add(cstring"ct-near-hbar")
    else: discard ed.root.classList.remove(cstring"ct-near-hbar")

proc trackScrollbarProximity(ed: SharedEditor; ev: JsObject) =
  ## The pointer's distance to the right and bottom edges, on every move over
  ## the editor. The root's box is read here as `hitAt` reads it for the same
  ## move, so it costs no layout of its own; it is read each time, not kept,
  ## because a unified diff's editors move under a still pointer as the
  ## document scrolls.
  let r = rectOf(ed.root)
  let toRight = jsNum(r.right) - jsNum(ev.clientX)
  # A whole-commit diff section's horizontal bar may be pinned up to the
  # pane's bottom edge (`__ctPinY`, isonim_unified_diff_view.pinSectionHBars):
  # the edge it is near is where the bar is drawn.
  let pinY = if ed.hbar.isNil: 0.0 else: jsNum(hbarPinOf(ed.hbar))
  let toBottom = jsNum(r.bottom) + pinY - jsNum(ev.clientY)
  ed.setScrollbarNear(toRight >= 0.0 and toRight <= float(ScrollbarNearPx),
                      toBottom >= 0.0 and toBottom <= float(ScrollbarNearPx))

proc ownsPointer(ed: SharedEditor; ev: JsObject): bool =
  ## Whether a pointer event on this editor's root is this editor's: not one
  ## from inside another shared editor nested in a zone or widget of it.
  let nearest = nearestSharedEditorRoot(ev)
  isNilOrUndef(nearest) or nearest == ed.root

proc onMouseDown(ed: SharedEditor; ev: JsObject) =
  # The press is counted, and a double or triple press selects the word or
  # line, at the character under the pointer; a single press that places
  # the caret places it as Monaco does, after a character pressed on its
  # middle (`tied`). Counting on the one keeps a double press's two halves
  # at the same place.
  let h = ed.hitAt(jsNum(ev.clientX), jsNum(ev.clientY), ev.target,
                   caretTie = false)
  let tied = ed.hitAt(jsNum(ev.clientX), jsNum(ev.clientY), ev.target)
  if h.targetType in [mtContentWidget, mtOverlayWidget, mtContentViewZone,
                      mtScrollbar]:
    ed.fire("mouseDown", ed.mouseEventOf(ev, h))
    return
  let button = int(jsNum(ev.button))
  let pb = case button
           of 1: pbMiddle
           of 2: pbRight
           else: pbLeft
  let mods = pointerModsOf(ev.ctrlKey.to(bool) or ev.metaKey.to(bool),
                           ev.altKey.to(bool), ev.shiftKey.to(bool))
  let press = PointerPress(timeMs: int64(eventTimeMs(ev)), button: pb, mods: mods,
    hit: PointerHit(element: h.pe, line: h.line1, offset: h.offset,
                    displayColumn: columnAt(ed.lineText(h.line1),
                                            h.offset - ed.offsetAt(h.line1, 1)) + 1,
                    cellHit: h.targetType == mtContentText),
    documentId: $ed.id, platformCount: max(1, int(jsNum(ev.detail))))
  var action: PointerAction
  discard ed.runCoreStep("mouse", proc(d: var EditingDocument): EditingOutcome =
    action = ed.pointer.pressEditor(d, press)
    if action.fresh and action.operation == poCaret and tied.offset != h.offset:
      d.state.selection = caretSelection(tied.offset)
      d.state.pointerAnchor = PointerAnchor(
        unit: puCharacter, first: tied.offset, last: tied.offset,
        selection: d.state.selection)
    eoMoved)
  if h.pe == peFoldToggle:
    # A fold chevron's press is the table's (`editor.toggle-fold`, done on
    # the document above, or no row for it): it is no press of the text or
    # of the debugger's, and it does not move the focus.
    ed.render()
    discard ev.preventDefault()
    return
  # The desktop's handlers decide the debugger's half (breakpoints, jumps,
  # the menu), as they do for Monaco.
  ed.fire("mouseDown", ed.mouseEventOf(ev, (if action.count <= 1: tied else: h)))
  if pb == pbLeft:
    ed.focusEditor()
    discard ev.preventDefault()
  ed.render()

proc onMouseMove(ed: SharedEditor; ev: JsObject) =
  let h = ed.hitAt(jsNum(ev.clientX), jsNum(ev.clientY), ev.target)
  if ed.pointer.held and (int(jsNum(ev.buttons)) and 1) == 1:
    var owned = false
    discard ed.runCoreStep("mouse", proc(d: var EditingDocument): EditingOutcome =
      owned = ed.pointer.dragEditor(d, PointerHit(element: h.pe, line: h.line1,
        offset: h.offset, displayColumn: columnAt(ed.lineText(h.line1),
          h.offset - ed.offsetAt(h.line1, 1)) + 1,
        cellHit: h.targetType == mtContentText), int64(nowMs()))
      eoMoved)
    if owned: ed.render()
  ed.fire("mouseMove", ed.mouseEventOf(ev, h))

proc onMouseUp(ed: SharedEditor; ev: JsObject) =
  # Always release the pointer & ClickCounter (not just when `held`), so
  # non-drag clicks such as fold-toggle chevrons and breakpoint glyphs clear
  # `counter.down` and can be clicked a second time in place to unfold/untoggle.
  ed.pointer.releaseEditor()
  let h = ed.hitAt(jsNum(ev.clientX), jsNum(ev.clientY), ev.target)
  ed.fire("mouseUp", ed.mouseEventOf(ev, h))

proc onContextMenu(ed: SharedEditor; ev: JsObject) =
  let h = ed.hitAt(jsNum(ev.clientX), jsNum(ev.clientY), ev.target)
  discard ev.preventDefault()
  ed.fire("contextMenu", ed.mouseEventOf(ev, h))

const WheelScrollSensitivity = 50.0
  ## Monaco's `SCROLL_WHEEL_SENSITIVITY` (`scrollableElement.ts`): the pixels
  ## one wheel "line" of a `StandardWheelEvent` scrolls.

proc monacoWheelLines(ev: JsObject; horizontal: bool): float =
  ## Monaco's `StandardWheelEvent` delta on one axis, in its wheel lines
  ## (positive scrolls up / left): the legacy `wheelDelta{X,Y}` over 120 where
  ## the browser gives one (Chromium does), else the modern delta, by lines or
  ## over 40 pixels.
  let legacy = if horizontal: ev[cstring"wheelDeltaX"] else: ev[cstring"wheelDeltaY"]
  if not isNilOrUndef(legacy):
    return jsNum(legacy) / 120.0
  let d = jsNum(if horizontal: ev.deltaX else: ev.deltaY)
  if int(jsNum(ev.deltaMode)) == 1: -d else: -d / 40.0

proc wheelPixels(lines: float): int =
  ## Monaco's step for a wheel delta: `SCROLL_WHEEL_SENSITIVITY` pixels a line,
  ## a fraction rounded away from zero so a slow wheel still moves.
  let px = WheelScrollSensitivity * lines
  -(if px < 0: int(floor(px)) else: int(ceil(px)))

proc handlesMouseWheel*(ed: SharedEditor): bool =
  ## Monaco's `scrollbar.handleMouseWheel` (default on).  Off, an up-and-down
  ## wheel is not the editor's: it passes through to the page around it, as a
  ## section of a whole-commit diff document asks
  ## (`ui/unified_diff.fitSectionEditor`), so the document scrolls with the
  ## pointer over code, not only over the gaps (Nikolay, 2026-12-15).  A
  ## sideways one still scrolls a long line, which the page cannot.
  ed.optionOr("scrollbar", "handleMouseWheel", toJs(true)).to(bool)

proc onWheel(ed: SharedEditor; ev: JsObject) =
  # As Monaco scrolls for a wheel (`ScrollableElement._onMouseWheel`): its
  # normalised delta, the predominant axis only, Shift turning a vertical
  # wheel sideways, `SCROLL_WHEEL_SENSITIVITY` pixels a line. The raw pixel
  # delta moved this editor twice as far as Monaco a notch, so a scenario's
  # wheel steps measured on one editor overshot on the other.
  #
  # Monaco's `scrollbar.handleMouseWheel: false` leaves the wheel to the page,
  # and `alwaysConsumeMouseWheel: false` lets it through whenever the editor
  # cannot move that way. A whole-commit diff document sets both on each
  # section's editor (unified_diff.fitSectionEditor), so the wheel scrolls the
  # document; swallowing it here froze the Unified Diff panel under the mouse.
  # Only the UP-AND-DOWN wheel goes to the page (`handlesMouseWheel`, below,
  # once the axis is known): the page cannot scroll a long line, so a
  # sideways wheel stays the editor's. An early return for every wheel used
  # to sit here as well, and it ran first, so a diff section's long lines
  # could not be scrolled sideways at all (2026-12-15).
  let alwaysConsume =
    ed.optionOr("scrollbar", "alwaysConsumeMouseWheel", toJs(true)).to(bool)
  let top0 = ed.scrollTop
  let left0 = ed.scrollLeft
  var ly = monacoWheelLines(ev, horizontal = false)
  var lx = monacoWheelLines(ev, horizontal = true)
  if abs(ly) >= abs(lx): lx = 0 else: ly = 0
  if ev.shiftKey.to(bool) and lx == 0:
    lx = ly
    ly = 0
  if lx == 0 and not ed.handlesMouseWheel:
    return
  let dy = float(wheelPixels(ly))
  let dx = float(wheelPixels(lx))
  ed.setScroll(ed.scrollTop + int(dy), ed.scrollLeft + int(dx))
  let e = jsNew()
  e["browserEvent"] = ev
  e["deltaY"] = dy
  e["deltaX"] = dx
  ed.fire("mouseWheel", e)
  if alwaysConsume or ed.scrollTop != top0 or ed.scrollLeft != left0:
    discard ev.preventDefault()

# ---------------------------------------------------------------------------
# Find and replace
# ---------------------------------------------------------------------------

proc findOwner(ed: SharedEditor): string = "shared-editor-" & $ed.id

const FindWidgetInitialWidthPx = 419
  ## Monaco's `FIND_WIDGET_INITIAL_WIDTH`.

proc layoutFindWidget(ed: SharedEditor) =
  ## Where Monaco puts its find widget: in the top right corner, two
  ## vertical scrollbars' width in from the edge (`OverlayWidgets`'
  ## TOP_RIGHT_CORNER), 419 px wide but never closer than 15 px to the
  ## editor's left edge (`FindWidget._layoutViewZone` / `layout`: max-width
  ## is the editor's width less two scrollbars, the minimap's width and 15 px).
  if ed.findWidget.isNil: return
  ed.findWidget.setStyle("right", cstring($(2 * ScrollbarPx) & "px"))
  ed.findWidget.setStyle("width", cstring($FindWidgetInitialWidthPx & "px"))
  ed.findWidget.setStyle("max-width",
    cstring($max(0, ed.width - 2 * ScrollbarPx - 15) & "px"))

proc refreshFindWidget(ed: SharedEditor) =
  if ed.findWidget.isNil: return
  if not ed.find.open:
    ed.findWidget.setStyle("display", "none")
    discard ed.findWidget.classList.remove(cstring"visible")
    ed.root.setAttr("data-ct-find", "closed")
    return
  ed.layoutFindWidget()
  ed.findWidget.setStyle("display", "flex")
  discard ed.findWidget.classList.add(cstring"visible")
  ed.root.setAttr("data-ct-find", "open")
  ed.findCount.textContent = cstring(ed.find.countText(ed.doc))
  let caseOn = ed.doc.state.search.options.caseSensitive
  let wordOn = ed.doc.state.search.options.wholeWord
  let cb = ed.findWidget.querySelector(cstring".ct-find-case")
  let wb = ed.findWidget.querySelector(cstring".ct-find-word")
  if not isNilOrUndef(cb): cb.setAttr("aria-pressed", cstring($caseOn))
  if not isNilOrUndef(wb): wb.setAttr("aria-pressed", cstring($wordOn))
  # Find-And-Incremental-Search OQ-F5: the regular-expression and Find in
  # Selection toggles of the shared session.
  let rb = ed.findWidget.querySelector(cstring".ct-find-regex")
  let sb = ed.findWidget.querySelector(cstring".ct-find-in-selection")
  if not isNilOrUndef(rb):
    rb.setAttr("aria-pressed", cstring($ed.doc.state.search.options.regex))
  if not isNilOrUndef(sb): sb.setAttr("aria-pressed", cstring($ed.find.hasScope))
  # OQ-F9: VS Code's Preserve Case toggle, at the replace field's end.
  let pb = ed.findWidget.querySelector(cstring".ct-replace-preserve-case")
  if not isNilOrUndef(pb):
    pb.setAttr("aria-pressed", cstring($ed.find.memory.preserveCase))
  let rp = ed.findWidget.querySelector(cstring".ct-replace-part")
  if not isNilOrUndef(rp):
    rp.setStyle("display", cstring(if ed.find.replaceShown: "flex" else: "none"))

proc pumpFindScan(ed: SharedEditor)

proc afterFindMove(ed: SharedEditor; r: FindReveal) =
  if r.line > 0:
    # Monaco's find widget: `revealRangeInCenterIfOutsideViewport`.
    ed.revealLines(r.line, r.line, rkCenterIfOutsideViewport)
  ed.refreshFindWidget()
  ed.fireCursor("find")
  ed.render()
  ed.pumpFindScan()

proc pumpFindScan(ed: SharedEditor) =
  ## The session's bounded scan of a large document, one frame at a time
  ## (`find_vm.continueScan`): the count and highlights follow it, and a
  ## current match it decides is revealed as a typed character's would be.
  if not ed.find.scanning or ed.findScanQueued: return
  ed.findScanQueued = true
  rafLater(proc() =
    ed.findScanQueued = false
    if not ed.find.scanning: return
    var step: FindScanStep
    discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
      step = ed.find.continueScan(d)
      eoMoved)
    if step.changed: ed.afterFindMove(step.reveal)
    elif step.more: ed.pumpFindScan())

proc openFindWidget*(ed: SharedEditor; replace: bool; backward = false) =
  ## `find.open` / `find.open-backward` / `find.open-replace`: the session
  ## opens seeded from the selection or the word at the caret (CUA's rule),
  ## searching forward or backward, the widget shows and its field takes the
  ## keyboard with the seed selected. `find.open-replace` on an open widget
  ## shows the replace row and gives its field the keyboard (VS Code's
  ## Ctrl+H).
  if ed.find.open and replace:
    ed.find.replaceShown = true
    ed.find.focusField(ffReplace)
    ed.refreshFindWidget()
    discard ed.replaceInput.focus()
    discard ed.replaceInput.select()
    return
  var r: FindReveal
  discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
    r = ed.find.openFind(d, d.model, ed.findOwner, backward = backward,
                         seed = fsSelectionOrWord, top = ed.scrollTop,
                         leftCol = ed.scrollLeft, replace = replace)
    eoMoved)
  ed.findInput.value = cstring(ed.find.field)
  ed.replaceInput.value = cstring(ed.find.memory.replaceText)
  ed.afterFindMove(r)
  discard ed.findInput.focus()
  discard ed.findInput.select()

proc closeFindWidget*(ed: SharedEditor; restore: bool) =
  ## `find.accept` / `find.close` keep the current match selected;
  ## `find.cancel` restores the origin's selection and scroll.
  if not ed.find.open: return
  var back: tuple[top, leftCol: int]
  discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
    if restore: back = ed.find.cancel(d)
    else: discard ed.find.accept(d)
    eoMoved)
  if restore: ed.setScroll(back.top, back.leftCol)
  ed.refreshFindWidget()
  ed.render()
  ed.focusEditor()

proc syncReplaceField(ed: SharedEditor) =
  ## The replace field's DOM text into the session (an `input` event can be
  ## missed by a programmatic value change).
  if not isNilOrUndef(ed.replaceInput):
    ed.find.setReplace($ed.replaceInput.value.to(cstring))

proc replaceCurrent*(ed: SharedEditor): bool =
  ## Replace the current match with the replace field's text and move on
  ## (`find_vm.replaceOne`, one undo step).
  if not ed.find.open or ed.readOnly: return false
  ed.syncReplaceField()
  var r: FindReveal
  discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
    let before = sameString(d.state.doc)
    r = ed.find.replaceOne(d, int64(nowMs()))
    if d.state.doc != before: eoChanged else: eoMoved)
  ed.afterFindMove(r)
  true

proc replaceAllMatches*(ed: SharedEditor): int =
  ## Every match replaced, as ONE change (one undo), as Monaco's Replace All
  ## (`find_vm.replaceAll`).
  if not ed.find.open or ed.readOnly: return 0
  ed.syncReplaceField()
  var n = 0
  discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
    n = ed.find.replaceAll(d, int64(nowMs()))
    if n > 0: eoChanged else: eoIgnored)
  ed.afterFindMove(FindReveal())
  n

proc findCommand*(ed: SharedEditor; op: string): bool =
  ## The `find.*` operations on this editor (the router's resolution, or a
  ## Monaco find command id read backwards by the facade).
  var r: FindReveal
  case op
  of "find.open": ed.openFindWidget(replace = false)
  of "find.open-backward": ed.openFindWidget(replace = false, backward = true)
  of "find.open-replace": ed.openFindWidget(replace = true)
  of "find.next-selection-match", "find.previous-selection-match":
    # VS Code's Ctrl+F3 / Ctrl+Shift+F3 (§4.2): the widget stays closed.
    var ran: tuple[reveal: FindReveal; message: string]
    discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
      ran = nextSelectionMatch(d, op == "find.previous-selection-match",
                               int64(nowMs()))
      eoMoved)
    ed.afterFindMove(ran.reveal)
  of "find.toggle-preserve-case":
    if not ed.find.open: return false
    ed.find.togglePreserveCase()
    ed.refreshFindWidget()
  of "input.history-previous", "input.history-next":
    # Up / Down in the find field: the remembered queries.
    if not ed.find.open or docActive() != ed.findInput: return false
    discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
      r = if op == "input.history-previous": ed.find.historyPrevious(d)
          else: ed.find.historyNext(d)
      eoMoved)
    ed.findInput.value = cstring(ed.find.field)
    ed.afterFindMove(r)
  of "find.next", "find.previous":
    let next = op == "find.next"
    if ed.find.open:
      discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
        r = ed.find.step(d, next)
        eoMoved)
      ed.afterFindMove(r)
    else:
      var walked: tuple[reveal: FindReveal; wrapped: bool; message: string]
      discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
        walked = walkClosed(d, d.model, next)
        eoMoved)
      ed.afterFindMove(walked.reveal)
  of "find.close", "find.accept": ed.closeFindWidget(restore = false)
  of "find.cancel": ed.closeFindWidget(restore = true)
  of "find.toggle-case", "find.toggle-whole-word", "find.toggle-regex",
     "find.toggle-in-selection":
    if not ed.find.open: return false
    discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
      r = (case op
           of "find.toggle-case": ed.find.toggleCase(d)
           of "find.toggle-regex": ed.find.toggleRegex(d)
           of "find.toggle-in-selection": ed.find.toggleInSelection(d)
           else: ed.find.toggleWholeWord(d))
      eoMoved)
    ed.afterFindMove(r)
  of "find.replace-one": discard ed.replaceCurrent()
  of "find.replace-all": discard ed.replaceAllMatches()
  of "find.select-all-matches":
    if not ed.find.open or ed.find.matches.len == 0: return false
    discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
      discard ed.find.selectAllMatches(d)
      eoMoved)
    ed.refreshFindWidget()
    ed.render()
    ed.focusEditor()
  else: return false
  true

proc buildFindWidget(ed: SharedEditor) =
  ## Monaco's find widget's place and parts (top right, the field, the count,
  ## Match Case, Whole Word, Use Regular Expression, Find in Selection,
  ## previous / next, close; the replace row under it, with VS Code's
  ## Preserve Case toggle after its field), driven by the shared find
  ## session.
  let w = createEl("div")
  w.setClass("find-widget ct-find-widget")
  w.setAttr("role", "dialog")
  w.setAttr("aria-label", "Find / Replace")
  w.setAttr("data-ct-target", "overlay-widget")
  # The widget and its fields are scope elements, so the router's path ends
  # in `find-query` / `replace-query` (`findInputFocus`,
  # `replaceInputFocus`) and the pushed find layer's rows apply.
  w.setAttr("data-scope-kind", "overlay")
  w.setAttr("data-scope-id", "find")
  w.setStyle("position", "absolute")
  w.setStyle("top", "0px")
  w.setStyle("right", cstring($(2 * ScrollbarPx) & "px"))
  w.setStyle("width", cstring($FindWidgetInitialWidthPx & "px"))
  w.setStyle("box-sizing", "border-box")
  w.setStyle("overflow", "hidden")
  w.setStyle("display", "none")
  w.setStyle("flex-direction", "column")
  w.setStyle("z-index", "20")
  w.setHtml(cstring("""<div class="ct-find-part" style="display:flex;align-items:center;gap:2px">
<input class="ct-find-input" type="text" aria-label="Find" placeholder="Find" spellcheck="false">
<span class="matchesCount ct-find-count" aria-live="polite"></span>
<button class="ct-find-case" title="Match Case" aria-pressed="false">Aa</button>
<button class="ct-find-word" title="Match Whole Word" aria-pressed="false">ab</button>
<button class="ct-find-regex" title="Use Regular Expression" aria-pressed="false">.*</button>
<button class="ct-find-in-selection" title="Find in Selection" aria-pressed="false">&#x2261;</button>
<button class="ct-find-prev" title="Previous Match">&#x2191;</button>
<button class="ct-find-next" title="Next Match">&#x2193;</button>
<button class="ct-find-close" title="Close">&#x00D7;</button></div>
<div class="ct-replace-part" style="display:none;align-items:center;gap:2px">
<input class="ct-replace-input" type="text" aria-label="Replace" placeholder="Replace" spellcheck="false">
<button class="ct-replace-preserve-case" title="Preserve Case (Alt+P)" aria-pressed="false">AB</button>
<button class="ct-replace-one" title="Replace">Replace</button>
<button class="ct-replace-all" title="Replace All">All</button></div>"""))
  ed.overlayWidgetsLayer.appendChild(w)
  ed.findWidget = w
  ed.findInput = w.querySelector(cstring".ct-find-input")
  ed.replaceInput = w.querySelector(cstring".ct-replace-input")
  ed.findCount = w.querySelector(cstring".ct-find-count")
  for (field, id, which) in [(ed.findInput, "find-query", ffFind),
                             (ed.replaceInput, "replace-query", ffReplace)]:
    field.setAttr("data-scope-kind", "input")
    field.setAttr("data-scope-id", cstring(id))
    # One scope per field: a closure made in a loop captures the loop's
    # variables, so without it every field reported the last one.
    closureScope:
      let theField = which
      field.addListener("focus", proc(ev: JsObject) =
        ed.find.focusField(theField))
  ed.replaceInput.addListener("input", proc(ev: JsObject) =
    ed.find.setReplace($ed.replaceInput.value.to(cstring)))
  ed.findInput.addListener("input", proc(ev: JsObject) =
    var r: FindReveal
    let value = $ed.findInput.value.to(cstring)
    discard ed.runCoreStep("find", proc(d: var EditingDocument): EditingOutcome =
      r = ed.find.setQuery(d, value)
      eoMoved)
    ed.afterFindMove(r))
  proc keys(ev: JsObject) =
    # The widget's own keys when the window's router left them to the
    # field: Enter / Shift+Enter walk, Escape closes (VS Code keeps the
    # match selected).
    let key = $jsStr(ev.key)
    var op = ""
    if key == "Enter":
      op = if ev.shiftKey.to(bool): "find.previous" else: "find.next"
      if ev.target == ed.replaceInput: op = "find.replace-one"
    elif key == "Escape": op = "find.close"
    elif key == "F3": op = if ev.shiftKey.to(bool): "find.previous" else: "find.next"
    if op.len > 0:
      discard ev.preventDefault()
      discard ev.stopPropagation()
      discard ed.findCommand(op)
  ed.findInput.addListener("keydown", keys)
  ed.replaceInput.addListener("keydown", keys)
  for (sel, op) in [(".ct-find-case", "find.toggle-case"),
                    (".ct-find-word", "find.toggle-whole-word"),
                    (".ct-find-regex", "find.toggle-regex"),
                    (".ct-find-in-selection", "find.toggle-in-selection"),
                    (".ct-find-prev", "find.previous"),
                    (".ct-find-next", "find.next"),
                    (".ct-find-close", "find.close"),
                    (".ct-replace-preserve-case", "find.toggle-preserve-case"),
                    (".ct-replace-one", "find.replace-one"),
                    (".ct-replace-all", "find.replace-all")]:
    # One scope per button: a closure made in a loop captures the loop's
    # variables, so without it every button ran the last operation.
    closureScope:
      let b = w.querySelector(cstring(sel))
      let theOp = op
      b.addListener("mousedown", proc(ev: JsObject) =  # ir1-gate: propagation
        discard ev.preventDefault()
        discard ev.stopPropagation())
      b.addListener("click", proc(ev: JsObject) =
        discard ev.stopPropagation()
        discard ed.findCommand(theOp))
  # A press on the widget is not the editor's, but Monaco still reports it
  # to the editor's mouse-down listeners, as an overlay widget with no
  # position (the desktop's handlers guard on that).
  w.addListener("mousedown", proc(ev: JsObject) =  # ir1-gate: hit test (to the editor's mouse-down)
    let h = ed.hitAt(jsNum(ev.clientX), jsNum(ev.clientY), ev.target)
    ed.fire("mouseDown", ed.mouseEventOf(ev, h))
    discard ev.stopPropagation())

# ---------------------------------------------------------------------------
# Construction
# ---------------------------------------------------------------------------

const DesktopMonarchDefinitions =
  staticRead("../view_vocabulary/monarch_desktop_languages.json")
    ## The desktop's own Monarch definitions (`languages/nimLanguage.js`),
    ## exported by `scripts/monarch-languages.mjs` and gated fresh by
    ## `ci/test/monarch-languages-fresh.sh`.
var desktopLanguagesAdded = false

proc lexerForLanguage*(path, language: string): LexerId =
  # Nim and Web3/ZK languages (`.sol`, `.cairo`, `.move`, `.circom`, `.leo`,
  # `.masm`, `.sw`, `.ak`, `.cdc`, `.tolk`) are coloured here with the
  # desktop's own Monarch definitions (`monarch_desktop_languages.json`).
  let desktop = desktopLexerForLanguage(path, language)
  if desktop != lxNone:
    if not desktopLanguagesAdded:
      desktopLanguagesAdded = true
      addMonarchDefinitions(DesktopMonarchDefinitions)
    return desktop
  if language in ["assembly", "asm"] or lowerExtension(path) in [".asm", ".s"]:
    return lxAsm
  result = lexerForPath(path)
  if result == lxNone and language.len > 0:
    result = lexerForPath("x." & (case language
      of "python": "py"
      of "rust": "rs"
      of "javascript": "js"
      of "typescript": "ts"
      of "ruby": "rb"
      of "cpp": "cpp"
      of "c": "c"
      of "go": "go"
      of "java": "java"
      of "shell": "sh"
      of "yaml": "yaml"
      of "nim": "nim"
      else: language))


proc monacoTokenize*(text, language: string): JsObject =
  ## Monaco's `monaco.editor.tokenize(text, languageId)`, answered by the
  ## tokenizer the shared editor colours with: per line, its tokens as
  ## `{offset, type, language}`, offsets in UTF-16 code units, the state
  ## carried from line to line, and none for an empty line, as Monaco gives
  ## them. `nil` for a language the shared editor does not colour, which the
  ## caller leaves to Monaco.
  let lexer = lexerForLanguage("", language)
  if lexer == lxNone: return nil
  result = jsArray()
  var context = ""
  for line in text.splitLines:
    let tokens = jsArray()
    for t in monacoLineTokens(lexer, line, context):
      if line.len == 0: break
      let tok = jsNew()
      tok["offset"] = monacoColumnOf(line, min(t.start, line.len)) - 1
      tok["type"] = cstring(t.tokenType)
      tok["language"] = cstring(language)
      tokens.jsPush(tok)
    if line.len > 0 and jsLen(tokens) == 0:
      let tok = jsNew()
      tok["offset"] = 0
      tok["type"] = cstring""
      tok["language"] = cstring(language)
      tokens.jsPush(tok)
    result.jsPush(tokens)

proc styleBox(e: JsObject; css: openArray[(string, string)]) =
  for (k, v) in css: e.setStyle(cstring(k), cstring(v))

proc layoutTo*(ed: SharedEditor; width, height: int) =
  ed.width = width
  ed.height = height
  ed.layoutFindWidget()
  ed.render()

proc measureHost(ed: SharedEditor) =
  let r = rectOf(ed.host)
  let w = int(jsNum(r.width))
  let h = int(jsNum(r.height))
  # A hidden host (a tab behind another) measures 0 x 0: the editor lays out
  # to nothing and draws no lines, as Monaco's `automaticLayout` does, so a
  # page reading the drawn lines reads the editor on screen.
  if (w != ed.width or h != ed.height) and (w == 0 or h == 0):
    ed.width = 0
    ed.height = 0
    ed.render()
    return
  if w > 0 and h > 0 and (w != ed.width or h != ed.height):
    ed.width = w
    ed.height = h
    ed.maxLineWidthPx = 0
    ed.layoutFindWidget()
    ed.render()
    let ev = jsNew()
    ed.fire("layout", ev)

proc massagedFontFamily*(family: string): string =
  ## The family Monaco draws with: the option's, then Monaco's platform
  ## default (`EDITOR_FONT_DEFAULTS.fontFamily`) as the fallback.
  let fallback = case hostPlatform()
    of pkMac: "Menlo, Monaco, \"Courier New\", monospace"
    of pkWindows: "Consolas, \"Courier New\", monospace"
    else: "\"Droid Sans Mono\", \"monospace\", monospace"
  if family.len == 0: fallback
  elif family.endsWith(fallback): family
  else: family & ", " & fallback

proc defaultLineHeight*(fontSize: int; mac: bool): int =
  ## Monaco's line height for a font size: `fontSize * 1.5` on macOS,
  ## `* 1.35` elsewhere (`EditorFontInfo`'s golden ratio), rounded.
  int(round(float(fontSize) * (if mac: 1.5 else: 1.35)))

proc themeHex(t: DesignToken; dark: bool): string =
  DesignTokenHex[t][if dark: dmDark else: dmLight]

proc themeRules(dark: bool): string =
  ## One theme's colours, scoped to the editor root's theme class (`vs-dark`
  ## or `vs`, the class Monaco's own editors carry), so editors of both
  ## themes can share the page's one stylesheet.
  let scope = if dark: ".ct-shared-editor.vs-dark" else: ".ct-shared-editor.vs"
  let ground = themeHex(dtEditorThemeGround, dark)
  let fg = themeHex(dtEditorThemeRuleDefault, dark)
  let num = themeHex(dtEditorThemeLineNumber, dark)
  let activeNum = themeHex(dtEditorThemeActiveLineNumber, dark)
  let sel = themeHex(dtEditorThemeSelection, dark)
  let pointer = themeHex(dtEditorThemeExecutionPointer, dark)
  # Find-And-Incremental-Search OQ-F6: the find tokens, as Monaco's own
  # editors are now given them, rather than `vs-dark`'s colours.
  let findAll = themeHex(dtEditorThemeFindMatchHighlight, dark)
  let findCurrent = themeHex(dtEditorThemeFindMatch, dark)
  let errCol = themeHex(dtColorsUiIconErrorPrimary, dark)
  let warnCol = themeHex(dtColorsUiIconWarningPrimary, dark)
  let infoCol = themeHex(dtColorsUiIconInformationPrimary, dark)
  let addCol = themeHex(dtColorsUiIconSuccessPrimary, dark)
  let actionCol = themeHex(dtColorsUiBorderAction, dark)
  let gutterSep = if dark: "rgba(255,255,255,0.08)" else: "rgba(0,0,0,0.13)"
  let activeLineTint = if dark: "rgba(255,255,255,0.07)" else: "rgba(0,0,0,0.06)"
  let execLineTint = themeHex(dtEditorThemeExecutionLine, dark)
  let foldFg = if dark: "#c5c5c5" else: "#424242"
  scope & " { background: var(--vscode-editor-background, " & ground & ");\n" &
  "  color: var(--vscode-editor-foreground, " & fg & "); }\n" &
  scope & " .margin { background: var(--vscode-editorGutter-background, " & ground & ");\n" &
  "  box-sizing: border-box; }\n" &
  scope & " .margin .ct-gutter-separator { background: " & gutterSep & "; }\n" &
  scope & " .margin .current-line-margin-both { background: " & activeLineTint & "; border: none; }\n" &
  scope & " .margin .ct-gutter-exec-row { background-color: " & execLineTint & "; }\n" &
  scope & " .margin .ct-gutter-exec-row .current-line-margin-both { background: transparent; }\n" &
  scope & " .view-overlays .current-line { background: " & activeLineTint & "; }\n" &
  # The stopped line keeps its own fill: the caret tint is not laid over it,
  # as in the gutter above, so the editor row reads the same colour as the
  # Variables panel's copy of that line (state.styl `.code-state-line`).
  scope & " .view-overlays .cdr.on ~ .current-line { background: transparent; }\n" &
  scope & " .line-numbers { color: var(--vscode-editorLineNumber-foreground, " & num & "); }\n" &
  scope & " .line-numbers.active-line-number {\n" &
  "  color: var(--vscode-editorLineNumber-activeForeground, " & activeNum & "); font-weight: 400; }\n" &
  scope & "[data-ct-gutter-active-line-number=\"false\"] .line-numbers.active-line-number {\n" &
  "  color: var(--vscode-editorLineNumber-foreground, " & num & "); font-weight: inherit; }\n" &
  scope & " .selected-text { background: var(--vscode-editor-inactiveSelectionBackground, " & sel & "); }\n" &
  scope & ".focused .selected-text { background: var(--vscode-editor-selectionBackground, " & sel & "); }\n" &
  scope & " .cursor { background: var(--vscode-editorCursor-foreground, " & fg & "); }\n" &
  scope & " .ct-fold-toggle { color: var(--vscode-editorGutter-foldingControlForeground, " & foldFg & "); }\n" &
  scope & " .inline-folded { color: " & num & "; }\n" &
  scope & " .scrollbar.vertical .slider, " & scope & " .scrollbar.horizontal .slider { background: " & fg & "; }\n" &
  scope & " .ct-gutter-vcs-added { background: " & (if dark: "#4ADE80" else: "#16A34A") & "; }\n" &
  scope & " .ct-gutter-vcs-modified { background: " & (if dark: "#60A5FA" else: "#2563EB") & "; }\n" &
  scope & " .ct-gutter-vcs-deleted { background: " & (if dark: "#F85149" else: "#DC2626") & "; }\n" &
  scope & " .ct-gutter-vcs-deleted.ct-gutter-vcs-deleted-tri { background: transparent !important; }\n" &
  scope & " .ct-overview-tick-error { background: " & errCol & "; }\n" &
  scope & " .ct-overview-tick-warning { background: " & warnCol & "; }\n" &
  scope & " .ct-overview-tick-info { background: " & infoCol & "; }\n" &
  scope & " .ct-overview-tick-git-added { background: " & addCol & "; }\n" &
  scope & " .ct-overview-tick-git-modified { background: " & warnCol & "; }\n" &
  scope & " .ct-overview-tick-git-deleted { background: " & errCol & "; }\n" &
  scope & " .ct-overview-tick-execution-line { background: " & pointer & "; }\n" &
  scope & " .ct-overview-tick-breakpoint { background: " & errCol & "; }\n" &
  scope & " .ct-overview-tick-breakpoint-disabled { background: " & num & "; }\n" &
  scope & " .ct-overview-tick-tracepoint { background: " & actionCol & "; }\n" &
  scope & " .ct-overview-tick-search-match { background: " & findAll & "; }\n" &
  scope & " .ct-overview-tick-current-search-match { background: " & findCurrent & "; }\n" &
  scope & " .ct-overview-tick-cursor { background: " & activeNum & "; opacity: 0.72; }\n" &
  scope & " .inputarea.ime-input { color: inherit; background: var(--vscode-editor-background, " & ground & ");\n" &
  "  border-bottom: 1px solid " & pointer & "; }\n" &
  scope & " .findMatch { background: var(--vscode-editor-findMatchHighlightBackground, " & findAll & "); }\n" &
  scope & " .currentFindMatch { background: var(--vscode-editor-findMatchBackground, " & findCurrent & "); }\n"

proc installSharedEditorStyles() =
  ## The shared editor's own rules, once per page. The colours are the
  ## design system's editor theme (PLAT-46: `editor-theme/*`, the tokens the
  ## desktop's Monaco theme is generated from and the terminal and GPUI paint
  ## with), read through Monaco's CSS variables first so a page whose Monaco
  ## theme is loaded draws both editors from one source. The forced-colours
  ## block is the high-contrast theme: system colours for the text, the
  ## selection, the caret and the current line, as Monaco's `hc-black` does.
  var present = false
  {.emit: [present, " = !!document.getElementById('ct-shared-editor-styles');"].}
  if present: return
  let css = themeRules(true) & themeRules(false) & """
.ct-shared-editor { cursor: text; }
.ct-shared-editor .margin .ct-gutter-separator {
  position: absolute; top: 0; bottom: 0; width: 1px;
  pointer-events: none; z-index: 4; }
.ct-shared-editor .margin.margin-scrolled .ct-gutter-separator {
  background: var(--vscode-editorGroup-border, rgba(128,128,128,0.28)); }
.ct-shared-editor .glyph-margin-widgets .cgmr { background: transparent; }
.ct-shared-editor .glyph-margin-widgets .cgmr.ct-svg-glyph {
  display: flex; align-items: center; justify-content: center; }
.ct-shared-editor .glyph-margin-widgets .cgmr.ct-svg-glyph:before {
  display: none !important; content: none !important; }
.ct-shared-editor .glyph-margin-widgets .cgmr.ct-svg-glyph .ct-gutter-svg {
  display: block; pointer-events: none; }
.ct-shared-editor .ct-gutter-diag-cell {
  display: flex; align-items: center; justify-content: center;
  pointer-events: auto; cursor: pointer; z-index: 3; }
.ct-shared-editor .ct-gutter-diag-cell .ct-gutter-diag-svg {
  display: block; pointer-events: none; }
.ct-shared-editor[data-ct-gutter-diagnostics="false"] .ct-gutter-diag-cell { display: none; }
.ct-shared-editor[data-ct-gutter-style="compact"] .line-numbers {
  font-size: 0.78rem !important; padding-right: 2px; }
.ct-shared-editor[data-ct-gutter-style="compact"] .ct-fold-toggle {
  font-size: 0.68rem !important; }
.ct-shared-editor[data-ct-gutter-style="compact"] .ct-gutter-vcs-bar {
  width: 2px; }
.ct-shared-editor .ct-gutter-vcs-bar.ct-gutter-vcs-deleted-tri .ct-vcs-del-tri {
  display: block; pointer-events: none; }
.ct-shared-editor .line-numbers {
  text-align: right; box-sizing: border-box;
  font-variant-numeric: tabular-nums;
  padding-left: 0; padding-right: 2px;
  user-select: none; cursor: default; }
.ct-shared-editor .view-line { position: absolute; width: 100%; white-space: pre; }
.ct-shared-editor .view-overlays > div > div { pointer-events: none; }
.ct-shared-editor .current-line { box-sizing: border-box; border: none; }
.ct-shared-editor .bracket-match { box-sizing: border-box;
  border: 1px solid var(--vscode-editorBracketMatch-border, #888); }
.ct-shared-editor .ct-occurrence {
  background: var(--vscode-editor-wordHighlightBackground, rgba(87,87,87,0.72)); }
.ct-shared-editor .ct-whitespace { position: relative; }
.ct-shared-editor .ct-whitespace::before { position: absolute; left: 0;
  color: var(--vscode-editorWhitespace-foreground, rgba(227,228,226,0.16)); }
.ct-shared-editor .ct-whitespace-space::before { content: '\00b7'; }
.ct-shared-editor .ct-whitespace-tab::before { content: '\2192'; }
.ct-shared-editor:not(.focused) .cursor { visibility: hidden; }
.ct-shared-editor.focused .cursor { animation: ct-shared-editor-blink 1s step-end infinite; }
@keyframes ct-shared-editor-blink { 50% { visibility: hidden; } }
.ct-shared-editor .squiggly-error { border-bottom: 2px wavy var(--vscode-editorError-foreground, #f14c4c); }
.ct-shared-editor .squiggly-warning { border-bottom: 2px wavy var(--vscode-editorWarning-foreground, #cca700); }
.ct-shared-editor .squiggly-info, .ct-shared-editor .squiggly-hint {
  border-bottom: 2px dotted var(--vscode-editorInfo-foreground, #3794ff); }
.ct-shared-editor .ct-fold-toggle {
  cursor: pointer; text-align: center;
  font-size: 0.8rem;
  display: flex; align-items: center; justify-content: center;
  transition: opacity 120ms ease; }
.ct-shared-editor .ct-fold-toggle[data-folded="false"] { opacity: 0; }
.ct-shared-editor .margin:hover .ct-fold-toggle[data-folded="false"],
.ct-shared-editor .ct-fold-toggle[data-folded="false"]:focus-visible { opacity: 1; }
.ct-shared-editor .ct-fold-toggle[data-folded="true"] { opacity: 1; }
.ct-shared-editor .ct-fold-toggle:hover { opacity: 1; }
.ct-shared-editor[data-ct-fold-controls="always"] .ct-fold-toggle[data-folded="false"] { opacity: 1; }
.ct-shared-editor[data-ct-fold-controls="never"] .ct-fold-toggle { display: none; }
.ct-shared-editor .ct-fold-chevron { pointer-events: none; display: block; width: 1em; height: 1em; }
.ct-shared-editor .ct-gutter-vcs-bar {
  position: absolute; top: 0; bottom: 0; width: 3px; border-radius: 0;
  pointer-events: none; }
.ct-shared-editor .ct-gutter-vcs-bar.ct-vcs-cap-top {
  top: 1px; border-top-left-radius: 1.5px; border-top-right-radius: 1.5px; }
.ct-shared-editor .ct-gutter-vcs-bar.ct-vcs-cap-bot {
  bottom: 1px; border-bottom-left-radius: 1.5px; border-bottom-right-radius: 1.5px; }
.ct-shared-editor .ct-gutter-vcs-bar.ct-gutter-vcs-deleted-tri {
  top: auto; bottom: -3px; width: 5px; height: 6px; border-radius: 0;
  display: flex; align-items: center; justify-content: flex-start;
  overflow: visible; z-index: 6; }
.ct-shared-editor[data-ct-gutter-git-changes="false"] .ct-gutter-vcs-bar { display: none; }
.ct-shared-editor .monaco-scrollable-element { z-index: 1; }
.ct-shared-editor .diff-hidden-lines-widget { z-index: 3; }
.ct-shared-editor .scrollbar { z-index: 10; background: transparent; }
.ct-shared-editor .scrollbar.vertical { cursor: default; }
.ct-shared-editor .scrollbar.vertical .ct-overview-ruler {
  position: absolute; inset: 0; pointer-events: none; z-index: 1;
  overflow: hidden; }
.ct-shared-editor .scrollbar.vertical .ct-overview-tick {
  position: absolute; border-radius: 1px; pointer-events: auto; cursor: pointer;
  opacity: 0.88; transition: opacity 100ms ease, transform 100ms ease; }
.ct-shared-editor .scrollbar.vertical .ct-overview-tick:hover { opacity: 1; }
/* D-70: a 2x3 tick is drawn small but clicked big: an invisible 11px-tall
   band the full width of the ruler (14px) is its click and tooltip area. */
.ct-shared-editor .scrollbar.vertical .ct-overview-tick::after {
  content: ""; position: absolute; top: -4px; bottom: -4px;
  left: -14px; right: -14px; }
.ct-shared-editor[data-ct-overview-ruler="false"] .ct-overview-ruler { display: none; }
.ct-shared-editor .scrollbar.vertical .slider {
  position: absolute; right: 3px; width: 4px; border-radius: 999px; z-index: 2;
  opacity: 0.10;
  transition: width 140ms ease, right 140ms ease, opacity 140ms ease; }
.ct-shared-editor[data-ct-scrollbar-visibility="hover"] .scrollbar.vertical .slider {
  opacity: 0; }
.ct-shared-editor:hover .scrollbar.vertical .slider,
.ct-shared-editor .scrollbar.vertical:hover .slider {
  right: 2px; width: 6px; opacity: 0.22; }
.ct-shared-editor .scrollbar.vertical.dragging .slider,
.ct-shared-editor .scrollbar.vertical .slider:active {
  right: 2px; width: 6px; opacity: 0.38; }
.ct-shared-editor[data-ct-scrollbar-visibility="never"] .scrollbar.vertical { display: none !important; }
.ct-shared-editor .scrollbar.horizontal { cursor: default; }
.ct-shared-editor .scrollbar.horizontal .slider {
  position: absolute; bottom: 3px; height: 4px; border-radius: 999px; z-index: 2;
  opacity: 0.20;
  transition: height 140ms ease, bottom 140ms ease, opacity 140ms ease; }
.ct-shared-editor[data-ct-scrollbar-visibility="hover"] .scrollbar.horizontal .slider {
  opacity: 0; }
.ct-shared-editor:hover .scrollbar.horizontal .slider,
.ct-shared-editor .scrollbar.horizontal:hover .slider {
  bottom: 2px; height: 6px; opacity: 0.48; }
.ct-shared-editor .scrollbar.horizontal.dragging .slider,
.ct-shared-editor .scrollbar.horizontal .slider:active {
  bottom: 2px; height: 6px; opacity: 0.68; }
.ct-shared-editor[data-ct-scrollbar-visibility="never"]:not([data-ct-vbar-only-hidden]) .scrollbar.horizontal { display: none !important; }
.ct-shared-editor .ct-find-widget { background: var(--vscode-editorWidget-background, #252526);
  border: 1px solid var(--vscode-widget-border, #454545); padding: 4px; gap: 4px; }
.ct-shared-editor .ct-find-widget .ct-find-input,
.ct-shared-editor .ct-find-widget .ct-replace-input { flex: 1 1 auto; min-width: 0; }
@media (forced-colors: active) {
  .ct-shared-editor { forced-color-adjust: none; background: Canvas !important; color: CanvasText !important; }
  .ct-shared-editor .view-line span { color: CanvasText !important; }
  .ct-shared-editor .selected-text, .ct-shared-editor.focused .selected-text { background: Highlight !important; }
  .ct-shared-editor .cursor { background: CanvasText !important; }
  .ct-shared-editor .current-line { background: transparent !important; border: 2px solid Highlight; }
  .ct-shared-editor .line-numbers { color: GrayText !important; }
  .ct-shared-editor .line-numbers.active-line-number { color: CanvasText !important; }
  .ct-shared-editor .scrollbar.vertical .slider,
  .ct-shared-editor .scrollbar.horizontal .slider { background: GrayText !important; opacity: 1 !important; }
}
"""
  let el = createEl("style")
  el.setAttr("id", "ct-shared-editor-styles")
  el.textContent = cstring(css)
  {.emit: ["(document.head || document.documentElement).appendChild(", el, ");"].}

const
  PrepareStepBytes = 16 * 1024
    ## What one core step of the prepare reads (`prepareDerivationStep`).
  PrepareSliceMs = 5.0
    ## The most an idle slice of the prepare holds the page for: a key
    ## pressed during it waits at most this long.
  PrepareSliceSteps = 32
    ## And the most steps it runs (512 KB), whatever the clock says.

proc prepareSlice(ed: SharedEditor; remainingMs: float) =
  ed.prepareQueued = false
  if ed.disposed: return
  let deadline = perfNowMs() + min(PrepareSliceMs, max(0.0, remainingMs))
  inc ed.prepareSlices
  var steps = 0
  var done = false
  while true:
    done = ed.doc.prepareDerivationStep(PrepareStepBytes)
    inc steps
    ed.prepareStepMaxBytes = max(ed.prepareStepMaxBytes, prepareStepBytes)
    if done or steps >= PrepareSliceSteps or perfNowMs() >= deadline: break
  ed.prepareSliceMaxSteps = max(ed.prepareSliceMaxSteps, steps)
  if done:
    inc ed.preparedDerivations
  else:
    ed.prepareQueued = true
    idleSlice(proc(remainingMs: float) = ed.prepareSlice(remainingMs))

proc schedulePrepare(ed: SharedEditor) =
  ## Derive the document for its first key — its line index and its view's
  ## wrap cache, seconds at 100,000 lines if done at once — after the file
  ## is drawn, in idle slices of at most `PrepareSliceMs`, so that key costs
  ## its edit. Opening a file has a budget of 1 s, which ends when the
  ## file is shown and takes a key; this comes after it, starts only once
  ## the first frame is painted (a frame, then a task), and never takes the
  ## page for longer than a slice. A key typed before it finishes is
  ## correct: the core goes on from where the slices stopped.
  if ed.prepareQueued or ed.disposed: return
  ed.prepareQueued = true
  rafLater(proc() =
    discard setTimeoutJs(proc() =
      if ed.disposed: return
      idleSlice(proc(remainingMs: float) = ed.prepareSlice(remainingMs)), 0))

proc reconfigureIndentation*(ed: SharedEditor) =
  ## The tab size and indentation the editor's Monaco-shaped options give
  ## (`tabSize`, `insertSpaces`, `detectIndentation`, set from the editor
  ## settings by `ui/editor_options`), over the settings the editor was made
  ## with, detected from the text as Monaco does (`configureDocument`).
  var settings = ed.settings
  if not ed.options.isNil:
    var problems: seq[string]
    for key in [TabSizeKey, InsertSpacesKey, DetectIndentationKey]:
      let v = ed.options[cstring(key)]
      if not isNilOrUndef(v):
        var word: cstring
        {.emit: [word, " = String(", v, ");"].}
        applyEditorEntry(settings, key, $word, problems)
  settings.configureDocument(ed.doc)

proc newSharedEditor*(host: JsObject; text, path, language: string;
                      readOnly: bool; fontSize: int; fontFamily: string;
                      darkTheme: bool; options: JsObject;
                      model = bkCua): SharedEditor =
  ## Build the editor in `host` over `text`.
  let ed = SharedEditor(id: nextEditorId, path: path, languageId: language,
    readOnly: readOnly, options: options, darkTheme: darkTheme,
    fontSize: max(6, fontSize), charWidth: float(max(6, fontSize)) * 0.6,
    chromeSettings: DefaultEditorChromeSettings,
    gitDiffLines: initTable[int, OverviewMarkerKind]())
  inc nextEditorId
  ed.applyChromeFromOptions(options)
  ed.doc = initEditingDocument(path, text, model, delivery = DesktopDelivery)
  # The editor's settings (`viewmodels/editor_settings`), with the word
  # separators the caller's Monaco-shaped options carry.
  var settings = defaultEditorSettings()
  if not options.isNil and not isNilOrUndef(options["wordSeparators"]):
    settings.wordSeparators = $options["wordSeparators"].to(cstring)
  ed.settings = settings
  ed.reconfigureIndentation()
  ed.doc.setReadOnly(readOnly)
  ed.lastVersionSeen = ed.doc.timeline.version
  ed.decos = initDecorationTable(ed.doc.timeline.version)
  ed.lexer = lexerForLanguage(path, language)
  ed.lineHeight = defaultLineHeight(ed.fontSize, hostPlatform() == pkMac)
  if not options.isNil and not isNilOrUndef(options["lineHeight"]) and
     jsNum(options["lineHeight"]) > 0:
    ed.lineHeight = int(jsNum(options["lineHeight"]))
  if not options.isNil and not isNilOrUndef(options["lineNumbers"]):
    ed.lineNumbersFn = options["lineNumbers"]
  ed.host = host
  installSharedEditorStyles()
  let root = createEl("div")
  root.setClass(cstring("monaco-editor ct-shared-editor no-user-select " &
    (if darkTheme: "vs-dark" else: "vs")))
  root.setAttr(SharedEditorAttribute, "1")
  root.setAttr("role", "code")
  root.setAttr("data-mode-id", cstring(language))
  root.setAttr("data-uri", cstring(path))
  root.styleBox([("position", "relative"), ("overflow", "hidden"),
                 ("width", "100%"), ("height", "100%"),
                 ("font-size", $ed.fontSize & "px"),
                 ("--ct-shared-editor-line-height", $ed.lineHeight & "px")])
  if fontFamily.len > 0:
    root.setStyle("font-family", cstring(massagedFontFamily(fontFamily)))
  ed.root = root
  let guard = createEl("div")
  guard.setClass("overflow-guard")
  guard.styleBox([("position", "absolute"), ("inset", "0"), ("overflow", "hidden")])
  root.appendChild(guard)
  ed.guard = guard
  let margin = createEl("div")
  margin.setClass("margin")
  margin.setAttr("role", "presentation")
  margin.styleBox([("position", "absolute"), ("top", "0"), ("left", "0"),
                   ("height", "100%"), ("overflow", "hidden")])
  guard.appendChild(margin)
  ed.margin = margin
  let mo = createEl("div")
  mo.setClass("margin-view-overlays")
  mo.styleBox([("position", "absolute"), ("left", "0"), ("width", "100%")])
  margin.appendChild(mo)
  ed.marginOverlays = mo
  # Monaco's glyph margin: the column (`.glyph-margin`, what a user aims at)
  # and the layer its decorations are drawn in (`.glyph-margin-widgets`).
  let initGlyphW = $ed.glyphPx & "px"
  let gcol = createEl("div")
  gcol.setClass("glyph-margin")
  gcol.styleBox([("position", "absolute"), ("top", "0"), ("left", "0"),
                 ("width", initGlyphW), ("height", "100%"),
                 ("pointer-events", "none")])
  margin.appendChild(gcol)
  ed.glyphMargin = gcol
  let gl = createEl("div")
  gl.setClass("glyph-margin-widgets")
  gl.styleBox([("position", "absolute"), ("left", "0"),
               ("width", initGlyphW)])
  margin.appendChild(gl)
  ed.glyphLayer = gl
  # Vertical gutter separator positioned to the LEFT of the folding lane so
  # collapse/expand chevrons never graze or overlap the divider.
  let gsep = createEl("div")
  gsep.setClass("ct-gutter-separator")
  gsep.setAttr("role", "presentation")
  gsep.styleBox([("position", "absolute"), ("top", "0"), ("bottom", "0"),
                 ("width", "1px"), ("pointer-events", "none"), ("z-index", "4")])
  margin.appendChild(gsep)
  ed.gutterSeparator = gsep
  let sc = createEl("div")
  sc.setClass("monaco-scrollable-element editor-scrollable")
  sc.setAttr("role", "presentation")
  sc.styleBox([("position", "absolute"), ("top", "0"), ("height", "100%"),
               ("overflow", "hidden"), ("z-index", "1")])
  guard.appendChild(sc)
  ed.scrollable = sc
  let fwzl = createEl("div")
  fwzl.setClass("ct-full-width-zones")
  fwzl.setAttr("role", "presentation")
  fwzl.styleBox([("position", "absolute"), ("top", "0"), ("left", "0"),
                 ("width", "100%"), ("z-index", "3"), ("pointer-events", "none")])
  guard.appendChild(fwzl)
  ed.fullWidthZonesLayer = fwzl
  let lc = createEl("div")
  lc.setClass("lines-content monaco-editor-background")
  # Monaco's: a strictly contained, composited box, so what the page's
  # widgets draw `position: fixed` (the flow's value chips) is placed in the
  # editor's text, not in the window.
  lc.styleBox([("position", "absolute"), ("width", "1000000px"),
               ("height", "1000000px"), ("overflow", "hidden"),
               ("contain", "strict"), ("transform", "translate3d(0px, 0px, 0px)")])
  sc.appendChild(lc)
  ed.linesContent = lc
  let ov = createEl("div")
  ov.setClass("view-overlays")
  ov.setAttr("role", "presentation")
  ov.styleBox([("position", "absolute"), ("width", "100%")])
  lc.appendChild(ov)
  ed.overlays = ov
  let zl = createEl("div")
  zl.setClass("view-zones")
  zl.setAttr("role", "presentation")
  # Above the text layer, whose box spans the document: a zone's own
  # controls (the diff's boundary handles, a loop slider) take the pointer,
  # and the press still bubbles to the editor as Monaco's does.
  zl.styleBox([("position", "absolute"), ("width", "100%"), ("z-index", "1")])
  lc.appendChild(zl)
  ed.zonesLayer = zl
  let ll = createEl("div")
  ll.setClass("view-lines monaco-mouse-cursor-text")
  ll.setAttr("role", "presentation")
  ll.setAttr("aria-hidden", "true")
  ll.styleBox([("position", "absolute"), ("width", "100%"),
               ("white-space", "pre"), ("tab-size", "4")])
  lc.appendChild(ll)
  ed.linesLayer = ll
  let wl = createEl("div")
  wl.setClass("contentWidgets")
  wl.styleBox([("position", "absolute"), ("top", "0"), ("left", "0")])
  lc.appendChild(wl)
  ed.widgetsLayer = wl
  let cl = createEl("div")
  cl.setClass("cursors-layer cursor-line-style cursor-solid")
  cl.setAttr("role", "presentation")
  cl.styleBox([("position", "absolute"), ("top", "0"), ("left", "0")])
  lc.appendChild(cl)
  ed.cursorsLayer = cl
  let ta = createEl("textarea")
  ta.setClass("inputarea monaco-mouse-cursor-text")
  ta.setAttr("role", "textbox")
  ta.setAttr("aria-roledescription", "editor")
  ta.setAttr("aria-multiline", "true")
  ta.setAttr("aria-autocomplete", "both")
  ta.setAttr("autocorrect", "off")
  ta.setAttr("autocapitalize", "off")
  ta.setAttr("autocomplete", "off")
  ta.setAttr("spellcheck", "false")
  ta.setAttr("wrap", "off")
  ta.setAttr("tabindex", "0")
  ta.styleBox([("position", "absolute"), ("width", "1px"), ("padding", "0"),
               ("border", "0"), ("margin", "0"), ("resize", "none"),
               ("outline", "none"), ("opacity", "0"), ("overflow", "hidden"),
               ("white-space", "pre"), ("z-index", "-10"),
               ("font-size", "inherit"), ("font-family", "inherit")])
  # First in the overflow guard, as Monaco's text area is: Tab from the text
  # reaches the controls of the view zones and then the overlay widgets (the
  # diff's boundary handles) before it leaves the editor.
  discard guard.insertBefore(ta, guard.firstChild)
  ed.textarea = ta
  let vbar = createEl("div")
  vbar.setClass("scrollbar vertical")
  vbar.setAttr("data-ct-target", "scrollbar")
  vbar.styleBox([("position", "absolute"), ("right", "0"), ("top", "0"),
                 ("width", $ScrollbarPx & "px"), ("height", "100%"),
                 ("z-index", "10")])
  # The rows' backgrounds under the bar, below its marks and its thumb; the
  # `view-overlays` class gives them the overlay rows' colours.
  let vrows = createEl("div")
  vrows.setClass("view-overlays ct-vbar-rows")
  vrows.setAttr("role", "presentation")
  vrows.styleBox([("position", "absolute"), ("left", "0"), ("top", "0"),
                  ("width", "100%"), ("height", "100%"), ("overflow", "hidden"),
                  ("pointer-events", "none")])
  vbar.appendChild(vrows)
  ed.vbarRows = vrows
  let ovr = createEl("div")
  ovr.setClass("ct-overview-ruler")
  ovr.setAttr("role", "presentation")
  ovr.setAttr("data-ct-target", "overview-ruler")
  vbar.appendChild(ovr)
  let vs = createEl("div")
  vs.setClass("slider")
  vs.styleBox([("position", "absolute")])
  vbar.appendChild(vs)
  guard.appendChild(vbar)
  ed.vbar = vbar
  ed.overviewRuler = ovr
  ed.vslider = vs
  # The horizontal scrollbar (D-59), placed and sized by `render`.
  let hbar = createEl("div")
  hbar.setClass("invisible scrollbar horizontal")
  hbar.setAttr("data-ct-target", "scrollbar")
  hbar.styleBox([("position", "absolute"), ("bottom", "0"), ("display", "none"),
                 ("z-index", "10")])
  let hs = createEl("div")
  hs.setClass("slider")
  hs.styleBox([("position", "absolute")])
  hbar.appendChild(hs)
  guard.appendChild(hbar)
  ed.hbar = hbar
  ed.hslider = hs
  let owl = createEl("div")
  owl.setClass("overlayWidgets")
  owl.styleBox([("position", "absolute"), ("top", "0"), ("left", "0"),
                ("width", "100%"), ("z-index", "4")])
  root.appendChild(owl)
  ed.overlayWidgetsLayer = owl
  let ms = createEl("span")
  ms.styleBox([("position", "absolute"), ("visibility", "hidden"),
               ("white-space", "pre")])
  root.appendChild(ms)
  ed.measureSpan = ms
  host.appendChild(root)
  ed.buildFindWidget()
  ed.measureFont()
  vbar.addListener("mousedown", proc(ev: JsObject) =  # ir1-gate: gesture (vertical scrollbar scrub & overview tick jump)
    if int(jsNum(ev.button)) != 0: return
    # Clicking an overview-ruler tick jumps straight to that line (centered).
    if not isNilOrUndef(ev.target) and ev.target != vs and
       hasFn(ev.target, "getAttribute"):
      let tgt = ev.target.getAttribute(cstring"data-ct-target")
      if not isNilOrUndef(tgt) and $jsStr(tgt) == "overview-tick":
        let lineAttr = ev.target.getAttribute(cstring"data-line")
        if not isNilOrUndef(lineAttr):
          try:
            let targetLine = parseInt($jsStr(lineAttr))
            discard ev.preventDefault()
            discard ev.stopPropagation()
            ed.revealLine(targetLine, center = true)
            let h = ed.hitAt(jsNum(ev.clientX), jsNum(ev.clientY), ev.target)
            ed.fire("mouseDown", ed.mouseEventOf(ev, h))
            return
          except ValueError:
            discard
    let vh = ed.textViewportHeight
    let ch = max(1, ed.contentHeight)
    if ch <= vh or vh <= 0: return
    discard ev.preventDefault()
    discard ev.stopPropagation()
    let barRect = rectOf(vbar)
    let sliderRect = rectOf(vs)
    let sliderH = max(20.0, float(vh) * float(vh) / float(ch))
    let trackRange = max(1.0, float(vh) - sliderH)
    let maxTop = float(max(1, ch - vh))
    let clientY0 = jsNum(ev.clientY)
    let hitThumb = ev.target == vs or
      (clientY0 >= jsNum(sliderRect.top) and clientY0 <= jsNum(sliderRect.bottom))
    var grabOffset = clientY0 - jsNum(sliderRect.top)
    if not hitThumb:
      grabOffset = sliderH / 2.0
      let relY = clamp(clientY0 - jsNum(barRect.top) - grabOffset, 0.0, trackRange)
      ed.setScroll(int(round(relY / trackRange * maxTop)), ed.scrollLeft)
    ed.scrollbarDragging = true
    discard vbar.classList.add(cstring"dragging")
    var onMove: proc(mev: JsObject)
    var onUp: proc(uev: JsObject)
    onMove = proc(mev: JsObject) =
      let curBarRect = rectOf(vbar)
      let curVh = ed.textViewportHeight
      let curCh = max(1, ed.contentHeight)
      let curSliderH = max(20.0, float(curVh) * float(curVh) / float(curCh))
      let curRange = max(1.0, float(curVh) - curSliderH)
      let curMaxTop = float(max(1, curCh - curVh))
      let relY = clamp(jsNum(mev.clientY) - jsNum(curBarRect.top) - grabOffset,
                       0.0, curRange)
      ed.setScroll(int(round(relY / curRange * curMaxTop)), ed.scrollLeft)
    onUp = proc(uev: JsObject) =
      ed.scrollbarDragging = false
      discard vbar.classList.remove(cstring"dragging")
      {.emit: ["window.removeEventListener('mousemove', ", onMove, ", true);"].}
      {.emit: ["window.removeEventListener('mouseup', ", onUp, ", true);"].}
    {.emit: ["window.addEventListener('mousemove', ", onMove, ", true);"].}
    {.emit: ["window.addEventListener('mouseup', ", onUp, ", true);"].}
    let h = ed.hitAt(jsNum(ev.clientX), clientY0, ev.target)
    ed.fire("mouseDown", ed.mouseEventOf(ev, h)))
  # The horizontal scrollbar: drag the thumb, or press the track to bring
  # the thumb's middle there and keep dragging — the vertical bar's rules.
  hbar.addListener("mousedown", proc(ev: JsObject) =  # ir1-gate: gesture (horizontal scrollbar scrub)
    if int(jsNum(ev.button)) != 0: return
    let maxLeft0 = ed.maxScrollLeft
    if maxLeft0 <= 0: return
    discard ev.preventDefault()
    discard ev.stopPropagation()
    let barRect = rectOf(hbar)
    let sliderRect = rectOf(hs)
    let sliderW = jsNum(sliderRect.width)
    let trackRange = max(1.0, jsNum(barRect.width) - sliderW)
    let clientX0 = jsNum(ev.clientX)
    let hitThumb = ev.target == hs or
      (clientX0 >= jsNum(sliderRect.left) and clientX0 <= jsNum(sliderRect.right))
    var grabOffset = clientX0 - jsNum(sliderRect.left)
    if not hitThumb:
      grabOffset = sliderW / 2.0
      let relX = clamp(clientX0 - jsNum(barRect.left) - grabOffset, 0.0, trackRange)
      ed.setScroll(ed.scrollTop, int(round(relX / trackRange * float(maxLeft0))))
    ed.hScrollbarDragging = true
    discard hbar.classList.add(cstring"dragging")
    var onMove: proc(mev: JsObject)
    var onUp: proc(uev: JsObject)
    onMove = proc(mev: JsObject) =
      let curBarRect = rectOf(hbar)
      let curRange = max(1.0, jsNum(curBarRect.width) - jsNum(rectOf(hs).width))
      let relX = clamp(jsNum(mev.clientX) - jsNum(curBarRect.left) - grabOffset,
                       0.0, curRange)
      ed.setScroll(ed.scrollTop, int(round(relX / curRange * float(ed.maxScrollLeft))))
    onUp = proc(uev: JsObject) =
      ed.hScrollbarDragging = false
      discard hbar.classList.remove(cstring"dragging")
      {.emit: ["window.removeEventListener('mousemove', ", onMove, ", true);"].}
      {.emit: ["window.removeEventListener('mouseup', ", onUp, ", true);"].}
    {.emit: ["window.addEventListener('mousemove', ", onMove, ", true);"].}
    {.emit: ["window.addEventListener('mouseup', ", onUp, ", true);"].}
    let h = ed.hitAt(clientX0, jsNum(ev.clientY), ev.target)
    ed.fire("mouseDown", ed.mouseEventOf(ev, h)))
  # Listeners.
  # A press inside another shared editor placed in one of this editor's
  # zones (a tracepoint's expression field) is that editor's alone. It
  # bubbles on to this one, which hit-tested it as its own text and took the
  # focus back: the field could not be clicked into, and what was typed next
  # went to the source editor's keys.
  root.addListener("mousedown", proc(ev: JsObject) =  # ir1-gate: hit test (onMouseDown: editor_pointer)
    if ed.ownsPointer(ev): ed.onMouseDown(ev))
  root.addListener("mousemove", proc(ev: JsObject) =
    ed.trackScrollbarProximity(ev)
    if ed.ownsPointer(ev): ed.onMouseMove(ev))
  root.addListener("mouseup", proc(ev: JsObject) =
    if ed.ownsPointer(ev): ed.onMouseUp(ev))
  root.addListener("contextmenu", proc(ev: JsObject) =
    if ed.ownsPointer(ev): ed.onContextMenu(ev))
  root.addListener("wheel", proc(ev: JsObject) = ed.onWheel(ev))
  root.addListener("mouseleave", proc(ev: JsObject) =
    ed.setScrollbarNear(false, false)
    let e = jsNew()
    e["event"] = jsNew()
    e["target"] = nil
    ed.fire("mouseLeave", e))
  ta.addListener("focus", proc(ev: JsObject) =
    ed.focused = true
    discard root.classList.add(cstring"focused")
    if not onSharedEditorFocus.isNil: onSharedEditorFocus(ed)
    ed.fire("focus", jsNew()))
  ta.addListener("blur", proc(ev: JsObject) =
    ed.focused = false
    discard root.classList.remove(cstring"focused")
    ed.fire("blur", jsNew()))
  ta.addListener("compositionstart", proc(ev: JsObject) =
    ed.composing = true
    ta.value = cstring""
    discard ta.classList.add(cstring"ime-input")
    ta.setStyle("opacity", "1")
    ta.setStyle("z-index", "10")
    ta.setStyle("width", "auto")
    root.setAttr("data-ct-composing", "true"))
  ta.addListener("compositionupdate", proc(ev: JsObject) =
    root.setAttr("data-ct-composition", ev.data.to(cstring)))
  ta.addListener("compositionend", proc(ev: JsObject) =
    ed.composing = false
    discard ta.classList.remove(cstring"ime-input")
    ta.setStyle("opacity", "0")
    ta.setStyle("z-index", "-10")
    ta.setStyle("width", "1px")
    discard root.removeAttribute(cstring"data-ct-composing")
    discard root.removeAttribute(cstring"data-ct-composition")
    let committed = $ev.data.to(cstring)
    if not ed.readOnly:
      discard ed.insertText(committed, "ime")
    ed.updateTextarea())
  ta.addListener("input", proc(ev: JsObject) =
    # Text the key router did not consume — a dead key's character, a
    # layout's letter with no canonical key name — arrives as the text
    # area's input. Composition text is taken at `compositionend`.
    if ed.composing or ev.isComposing.to(bool): return
    let kind = $jsStr(ev.inputType)
    if kind in ["insertText", "insertReplacementText"] and
       not isNilOrUndef(ev.data):
      if not ed.readOnly:
        discard ed.insertText($ev.data.to(cstring), "keyboard")
    ed.updateTextarea())
  ta.addListener("copy", proc(ev: JsObject) =
    discard ed.applyNamedOp("clipboard-copy", source = "keyboard")
    let t = ed.selectedText
    if t.len > 0:
      discard ev.clipboardData.setData(cstring"text/plain", cstring(t))
    discard ev.preventDefault())
  ta.addListener("cut", proc(ev: JsObject) =
    let t = ed.selectedText
    if t.len > 0:
      discard ev.clipboardData.setData(cstring"text/plain", cstring(t))
    if not ed.readOnly:
      discard ed.applyNamedOp("clipboard-cut", source = "keyboard")
    discard ev.preventDefault())
  ta.addListener("paste", proc(ev: JsObject) =
    discard ev.preventDefault()
    if ed.readOnly: return
    let t = $ev.clipboardData.getData(cstring"text/plain").to(cstring)
    if t.len == 0: return
    ed.doc.offerClipboard(t)
    discard ed.applyNamedOp("clipboard-paste", source = "paste"))
  sharedEditors.add ed
  ed.measureHost()
  if ed.width == 0:
    discard setTimeoutJs(proc() = ed.measureHost(), 0)
  ed.render()
  ed.schedulePrepare()
  ed

proc observeSize*(ed: SharedEditor) =
  ## Re-measure when the host's size changes (Monaco's `automaticLayout`),
  ## and measure now: Monaco lays out as it is created, and a caller that
  ## reads the layout right away (the review's value bands size their
  ## columns from `getLayoutInfo().contentWidth`) must not read a zero width.
  ed.measureHost()
  let cb = proc() = ed.measureHost()
  let hostEl = ed.host
  let rootEl = ed.root
  {.emit: ["if (typeof ResizeObserver === 'function') { const ro = new ResizeObserver(() => (", cb, ")()); ro.observe(", hostEl, "); ", rootEl, ".__ctResize = ro; }"].}

proc dispose*(ed: SharedEditor) =
  if ed.disposed: return
  ed.disposed = true
  ed.doc.releaseDocument()
  let rootEl = ed.root
  {.emit: ["if (", rootEl, " && ", rootEl, ".__ctResize) ", rootEl, ".__ctResize.disconnect();"].}
  if not ed.root.isNil: ed.root.removeEl()
  var kept: seq[SharedEditor] = @[]
  for e in sharedEditors:
    if e != ed: kept.add e
  sharedEditors = kept
  ed.fire("dispose", jsNew())

proc sharedEditorOfElement*(el: JsObject): SharedEditor =
  ## The shared editor whose DOM holds `el`, or nil.
  if isNilOrUndef(el): return nil
  for ed in sharedEditors:
    if not ed.root.isNil and (ed.root == el or ed.root.contains(el)):
      return ed
  nil

proc focusedSharedEditor*(): SharedEditor =
  ## The shared editor holding the focus anywhere in it (its text area, its
  ## find widget, a tracepoint field in one of its zones), or nil.
  sharedEditorOfElement(docActive())

proc textFocusedSharedEditor*(): SharedEditor =
  ## The shared editor whose OWN text area holds the focus — the keys that are
  ## the document's — or nil.
  let a = docActive()
  for ed in sharedEditors:
    if not ed.textarea.isNil and ed.textarea == a:
      return ed
  nil

# ---------------------------------------------------------------------------
# Zones and widgets
# ---------------------------------------------------------------------------

proc addZone*(ed: SharedEditor; spec: JsObject): int =
  inc ed.nextZoneId
  var h = 0
  if not isNilOrUndef(spec["heightInPx"]): h = int(jsNum(spec["heightInPx"]))
  elif not isNilOrUndef(spec["heightInLines"]):
    h = int(round(jsNum(spec["heightInLines"]) * float(ed.lineHeight)))
  else: h = ed.lineHeight
  let node = spec["domNode"]
  if not isNilOrUndef(node):
    node.setAttr("data-ct-target", "zone")
    # Monaco's `ViewZones._addZone`: 100% wide once, when added. A width the
    # zone's owner sets afterwards (the tracepoint editor's) is kept.
    node.setStyle("width", "100%")
    var wantsFullWidth = false
    {.emit: [wantsFullWidth, " = (typeof ", node, ".getAttribute === 'function' && ",
      node, ".getAttribute('data-ct-full-width') === '1');"].}
    if wantsFullWidth and not ed.fullWidthZonesLayer.isNil:
      node.setStyle("pointer-events", "auto")
      node.setStyle("left", "0px")
      ed.fullWidthZonesLayer.appendChild(node)
    else:
      ed.zonesLayer.appendChild(node)
  var mnode: JsObject = nil
  if not isNilOrUndef(spec["marginDomNode"]):
    mnode = spec["marginDomNode"]
    ed.marginOverlays.parentNode.appendChild(mnode)
  ed.zones.add ZoneRec(id: ed.nextZoneId,
    afterLine: int(jsNum(spec["afterLineNumber"])), heightPx: h,
    order: (if isNilOrUndef(spec["ctOrder"]): 0 else: int(jsNum(spec["ctOrder"]))),
    showInHidden: not isNilOrUndef(spec["showInHiddenAreas"]) and
                  spec["showInHiddenAreas"].to(bool),
    domNode: (if isNilOrUndef(node): nil else: node), marginNode: mnode,
    spec: spec)
  if not ed.onZonesChanged.isNil: ed.onZonesChanged()
  ed.nextZoneId

proc removeZone*(ed: SharedEditor; id: int) =
  var kept: seq[ZoneRec] = @[]
  for z in ed.zones:
    if z.id == id:
      if not z.domNode.isNil: z.domNode.removeEl()
      if not z.marginNode.isNil: z.marginNode.removeEl()
    else: kept.add z
  let changed = kept.len != ed.zones.len
  ed.zones = kept
  if changed and not ed.onZonesChanged.isNil: ed.onZonesChanged()

proc layoutZone*(ed: SharedEditor; id: int) =
  for z in ed.zones.mitems:
    if z.id == id:
      let spec = z.spec
      if not isNilOrUndef(spec["heightInPx"]): z.heightPx = int(jsNum(spec["heightInPx"]))
      elif not isNilOrUndef(spec["heightInLines"]):
        z.heightPx = int(round(jsNum(spec["heightInLines"]) * float(ed.lineHeight)))
      z.afterLine = int(jsNum(spec["afterLineNumber"]))
  if not ed.onZonesChanged.isNil: ed.onZonesChanged()

proc zoneCount*(ed: SharedEditor): int = ed.zones.len

proc removeWidget*(ed: SharedEditor; widget: JsObject) =
  var kept: seq[WidgetRec] = @[]
  for w in ed.widgets:
    var same = false
    let ww = w.widget
    {.emit: [same, " = (", ww, " === ", widget, ") || (!!", ww, ".getId && !!", widget, ".getId && ", ww, ".getId() === ", widget, ".getId());"].}
    if same:
      w.node.removeEl()
    else: kept.add w
  ed.widgets = kept

proc clearWidgetsByPrefix*(ed: SharedEditor; prefix: string) =
  ## Remove every mounted widget whose `getId()` begins with `prefix` (e.g.
  ## `"ct-flow-"` or `"flow-status-widget-"` on `Ctrl+R` re-record teardown).
  if prefix.len == 0: return
  var kept: seq[WidgetRec] = @[]
  var removed = false
  for w in ed.widgets:
    var wid = ""
    if not isNilOrUndef(w.widget["getId"]):
      let idObj = callMethod0(w.widget, "getId")
      if not isNilOrUndef(idObj):
        wid = $jsStr(idObj)
    if wid.startsWith(prefix):
      w.node.removeEl()
      removed = true
    else:
      kept.add w
  ed.widgets = kept
  if removed:
    ed.requestRender()

proc addWidget*(ed: SharedEditor; widget: JsObject; overlay: bool) =
  let node = callMethod0(widget, "getDomNode")
  if isNilOrUndef(node): return
  # Replace any existing widget carrying the same id so repeated renders or
  # re-record handoffs never stack duplicate DOM nodes in `widgetsLayer`.
  ed.removeWidget(widget)
  node.setAttr("data-ct-target", cstring(if overlay: "overlay-widget" else: "widget"))
  # Monaco names each widget's node by the widget's id (`widgetid`, from
  # `getId()`), and what finds a widget in the page reads it there: the
  # flow's value chips are `[widgetid^='ct-flow-']`, line numbered.
  if not isNilOrUndef(widget["getId"]):
    let id = callMethod0(widget, "getId")
    if not isNilOrUndef(id):
      node.setAttr("widgetid", jsStr(id))
  if overlay: ed.overlayWidgetsLayer.appendChild(node)
  else: ed.widgetsLayer.appendChild(node)
  ed.widgets.add WidgetRec(widget: widget, node: node, overlay: overlay)

# ---------------------------------------------------------------------------
# Decorations from the desktop
# ---------------------------------------------------------------------------

proc optionsOf(o: JsObject): DecoOptions =
  proc s(v: JsObject): string =
    if isNilOrUndef(v): "" else: $jsStr(v)
  if isNilOrUndef(o): return
  result.className = s(o["className"])
  result.isWholeLine = not isNilOrUndef(o["isWholeLine"]) and o["isWholeLine"].to(bool)
  result.inlineClassName = s(o["inlineClassName"])
  result.glyphMarginClassName = s(o["glyphMarginClassName"])
  result.linesDecorationsClassName = s(o["linesDecorationsClassName"])
  result.marginClassName = s(o["marginClassName"])
  result.showIfCollapsed = not isNilOrUndef(o["showIfCollapsed"]) and
                           o["showIfCollapsed"].to(bool)
  if not isNilOrUndef(o["after"]):
    result.afterContent = s(o["after"]["content"])
    result.afterClass = s(o["after"]["inlineClassName"])
  if not isNilOrUndef(o["before"]):
    result.beforeContent = s(o["before"]["content"])
    result.beforeClass = s(o["before"]["inlineClassName"])
  let hm = o["hoverMessage"]
  if not isNilOrUndef(hm):
    if not isNilOrUndef(hm["value"]): result.hoverMessage = s(hm["value"])
    elif jsLen(hm) > 0 and not isNilOrUndef(hm[0]) and not isNilOrUndef(hm[0]["value"]):
      result.hoverMessage = s(hm[0]["value"])
  if not isNilOrUndef(o["stickiness"]): result.stickiness = int(jsNum(o["stickiness"]))

proc rangeOffsets(ed: SharedEditor; r: JsObject): tuple[a, b: int] =
  let a = ed.offsetAt(int(jsNum(r["startLineNumber"])), int(jsNum(r["startColumn"])))
  let b = ed.offsetAt(int(jsNum(r["endLineNumber"])), int(jsNum(r["endColumn"])))
  (min(a, b), max(a, b))

proc deltaDecorationsJs*(ed: SharedEditor; old, added: JsObject): JsObject =
  ed.decos.followDocument(ed.doc)
  var oldIds: seq[string] = @[]
  if not isNilOrUndef(old):
    for i in 0 ..< jsLen(old): oldIds.add $jsStr(old[i])
  var reqs: seq[DecoRequest] = @[]
  if not isNilOrUndef(added):
    for i in 0 ..< jsLen(added):
      let d = added[i]
      let (a, b) = ed.rangeOffsets(d["range"])
      reqs.add DecoRequest(fromOffset: a, toOffset: b, options: optionsOf(d["options"]))
  let ids = ed.decos.deltaDecorations(oldIds, reqs)
  result = jsArray()
  for id in ids: result.jsPush(toJs(cstring(id)))
  ed.requestRender()

proc deltaDecorationOffsets*(ed: SharedEditor; old: seq[string];
                             reqs: seq[DecoRequest]): seq[string] =
  ## `deltaDecorations` over the core's byte offsets.
  ed.decos.followDocument(ed.doc)
  result = ed.decos.deltaDecorations(old, reqs)
  ed.requestRender()

proc lineStartOffset*(ed: SharedEditor; line0: int): int =
  ed.ensureIndex()
  ed.index.lineStart(clamp(line0, 0, ed.index.lineCount - 1))

proc lineEndOffset*(ed: SharedEditor; line0: int): int =
  ed.ensureIndex()
  ed.index.lineEnd(clamp(line0, 0, ed.index.lineCount - 1))

type ZoneInfo* = tuple[id, afterLine, heightPx, order: int; showInHidden: bool]

proc zoneInfos*(ed: SharedEditor): seq[ZoneInfo] =
  ## The view zones, in the order they were added.
  for z in ed.zones: result.add (z.id, z.afterLine, z.heightPx, z.order, z.showInHidden)

proc rangeJs(ed: SharedEditor; a, b: int): JsObject =
  let p1 = ed.positionAt(a)
  let p2 = ed.positionAt(b)
  result = jsNew()
  result["startLineNumber"] = p1.lineNumber
  result["startColumn"] = p1.column
  result["endLineNumber"] = p2.lineNumber
  result["endColumn"] = p2.column

# ---------------------------------------------------------------------------
# Text replacement from the desktop (`setValue`, `executeEdits`)
# ---------------------------------------------------------------------------

proc replaceAll*(ed: SharedEditor; text: string) =
  ## `setValue`: the whole text, as ONE change through the core (so it maps
  ## the decorations and is undoable), past the read-only filter — the
  ## desktop sets the text of a read-only editor when it loads a file.
  if text == ed.doc.state.doc: return
  let ro = ed.doc.isReadOnly
  if ro: ed.doc.setReadOnly(false)
  let beforeV = ed.doc.timeline.version
  let beforeText = sameString(ed.doc.state.doc)
  discard ed.doc.applyChangeSet(changeSet(beforeText.len, 0, beforeText.len, text),
                                int64(nowMs()))
  if ro: ed.doc.setReadOnly(true)
  ed.afterDocumentChange(beforeV, beforeText)
  ed.requestRender()
  # A new text is a new document to prepare (the desktop loads a file into
  # an open editor this way).
  ed.schedulePrepare()

proc executeEdits*(ed: SharedEditor; edits: JsObject; force = false): bool =
  ## Monaco's `executeEdits`: each edit's range replaced by its text, as one
  ## change. Refused by a read-only document unless `force`.
  ed.ensureIndex()
  var es: seq[Edit] = @[]
  for i in 0 ..< jsLen(edits):
    let e = edits[i]
    let (a, b) = ed.rangeOffsets(e["range"])
    let t = if isNilOrUndef(e["text"]): "" else: $jsStr(e["text"])
    es.add Edit(fromPos: a, toPos: b, insert: t)
  if es.len == 0: return false
  if ed.doc.isReadOnly and not force: return false
  let ro = ed.doc.isReadOnly
  if ro: ed.doc.setReadOnly(false)
  let beforeV = ed.doc.timeline.version
  let beforeText = sameString(ed.doc.state.doc)
  result = ed.doc.applyChangeSet(changeSetOrdered(beforeText.len, es), int64(nowMs()))
  if ro: ed.doc.setReadOnly(true)
  ed.afterDocumentChange(beforeV, beforeText)
  ed.requestRender()

proc updateWrapCols*(ed: SharedEditor): bool =
  ## The columns a display row holds, from the `wordWrap` and
  ## `wordWrapColumn` options at the text area's width; true when they
  ## changed. The editing core's display motions are handed the same columns
  ## (`wrapSettingsFor`), so a row the editor draws is a row `Up` moves over.
  var cols = 0
  if not ed.options.isNil and not isNilOrUndef(ed.options["wordWrap"]):
    var wordJs: cstring
    let w = ed.options["wordWrap"]
    {.emit: [wordJs, " = String(", w, ");"].}
    let (ok, mode) = parseWordWrapMode($wordJs)
    if ok:
      let column = if isNilOrUndef(ed.options["wordWrapColumn"]): DefaultWordWrapColumn
                   else: max(1, int(jsNum(ed.options["wordWrapColumn"])))
      let viewCols = max(1, int(floor(float(ed.textViewportWidth) /
                                      max(1.0, ed.charWidth))))
      cols = wrapColumnsFor(mode, viewCols, column)
  if cols == ed.wrapCols: return false
  ed.wrapCols = cols
  ed.doc.settings = wrapSettingsFor(cols, ed.doc.settings.policy)
  if cols > 0: ed.scrollLeft = 0
  true

proc setReadOnlyMode*(ed: SharedEditor; readOnly: bool) =
  ed.readOnly = readOnly
  ed.doc.setReadOnly(readOnly)
  ed.requestRender()

proc setSelectionOffsets*(ed: SharedEditor; anchor, head: int) =
  discard ed.runCoreStep("api", proc(d: var EditingDocument): EditingOutcome =
    d.state.selection = singleSelection(anchor, head)
    eoMoved)

proc setMarkers*(ed: SharedEditor; markers: JsObject) =
  ed.markers = @[]
  if isNilOrUndef(markers): return
  for i in 0 ..< jsLen(markers):
    let m = markers[i]
    ed.markers.add (int(jsNum(m["severity"])), int(jsNum(m["startLineNumber"])),
                    int(jsNum(m["startColumn"])), int(jsNum(m["endLineNumber"])),
                    int(jsNum(m["endColumn"])), $jsStr(m["message"]))
  ed.requestRender()

proc setDarkTheme*(ed: SharedEditor; dark: bool) =
  ## The desktop switched its theme (`monaco.editor.setTheme`): the root's
  ## theme class and the token colours follow.
  if ed.darkTheme == dark: return
  ed.darkTheme = dark
  discard ed.root.classList.remove(cstring(if dark: "vs" else: "vs-dark"))
  discard ed.root.classList.add(cstring(if dark: "vs-dark" else: "vs"))
  ed.render()

proc setFont*(ed: SharedEditor; fontSize: int; fontFamily: string) =
  ## Monaco's `fontSize` / `fontFamily` options changed (the desktop's zoom,
  ## a mode switch): the cell re-measured, the line height re-derived.
  if fontSize > 0:
    ed.fontSize = fontSize
    ed.root.setStyle("font-size", cstring($fontSize & "px"))
    if ed.options.isNil or isNilOrUndef(ed.options["lineHeight"]) or
       jsNum(ed.options["lineHeight"]) <= 0:
      ed.lineHeight = defaultLineHeight(fontSize, hostPlatform() == pkMac)
  if fontFamily.len > 0:
    ed.root.setStyle("font-family", cstring(massagedFontFamily(fontFamily)))
  ed.measureFont()
  ed.render()

proc setLineNumbers*(ed: SharedEditor; fn: JsObject) =
  ## The gutter's numbers' renderer (Monaco's `lineNumbers` option).
  ed.lineNumbersFn = fn

proc listenerCount*(ed: SharedEditor; name: string): int =
  if ed.listeners.hasKey(name): ed.listeners[name].len else: 0

proc on*(ed: SharedEditor; name: string; f: JsObject): JsObject = ed.listen(name, f)

proc emitEvent*(ed: SharedEditor; name: string; ev: JsObject) = ed.fire(name, ev)

proc rangeOf*(ed: SharedEditor; a, b: int): JsObject = ed.rangeJs(a, b)

proc decorationRange*(ed: SharedEditor; id: string): JsObject =
  let r = ed.decos.rangeOf(id)
  if not r.found: return nil
  ed.rangeJs(r.fromOffset, r.toOffset)

proc actionsTable*(ed: SharedEditor): var Table[string, JsObject] = ed.actions
proc contextKeysTable*(ed: SharedEditor): var Table[string, JsObject] = ed.contextKeys
