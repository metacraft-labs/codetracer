## view_vocabulary/editor_frame_view.nim — the shared editor's DOM, written
## through any IsoNim renderer.
##
## The desktop's shared editor (`ui/shared_editor`) draws Monaco's DOM: the
## class names and the shape Monaco's own editor has (`.monaco-editor`,
## `.margin` with `.margin-view-overlays` and the glyph margin, `.view-lines >
## .view-line` with a span per token, `.view-overlays`, `.view-zones`,
## `.cursors-layer`), so the desktop's stylesheets, its theme's variables and
## the Playwright page objects read either editor alike. This module writes
## that DOM from values — `editor_dom_frame`'s spans, line decorations and
## layout — through the renderer operations every IsoNim renderer has
## (`createElement`, `createTextNode`, `setAttribute`, `setStyle`,
## `appendChild`, `insertBefore`, `clearChildren`), so the same element tree
## is built by the browser's DOM and by a native renderer (zgui's, for the
## story-parity harness) alike.
##
## ## WHAT IS HERE AND WHAT IS NOT
##
## A frame of the shared editor is written, measured, and written again: the
## browser measures every column's x in the lines just written, and the
## selection, the carets and the widgets are placed from those measurements.
## Only the FIRST write is a function of values alone, and that is what
## `renderEditorFrame` is: the layers' geometry, the lines with their token
## spans and injected content (the value chips), the gutter rows, the glyph
## cells and the overlay rows. It returns the nodes the measurement reads
## (each line's element, the element of each of its spans) and the overlay
## rows the second write appends to. The second write's pieces that are not
## measurement are here too, as separate procs a caller runs after measuring
## (`renderOverlayRect`, `renderEditorCarets`, `renderEditorScroll`,
## `placeEditorZone`).
##
## The viewport is rebuilt every frame, as the shared editor rebuilds it;
## nothing here diffs. A view zone's node is the caller's: it is made, sized
## and removed by its owner, and only placed here.
##
## The frame itself is derived in `editor_frame_model`, once for every front
## end that draws this DOM.
##
## ## RENDERER OPERATIONS ARE `mixin`
##
## The generic procs name the renderer operations with `mixin`, so a renderer
## supplies them where the proc is instantiated: a native instantiation sees
## the renderer's own overloads, not `MockRenderer`'s.
##
## ## NO MOCKS
##
## Nothing here constructs a stand-in. The suites draw frames through the
## renderers themselves (`test_editor_frame_view.nim` in the ViewModel unit
## suites, `zgui/tests/test_zgui_story_mount.nim` through zgui).

import std/[math, strutils, tables]

import ../viewmodel/editor/[decoration, document_version]
import ../viewmodel/viewmodels/editor_chrome_settings
from ../viewmodel/keymap/context_keys import hostPlatform, PlatformKind
import ../viewmodel/syntax/[lexical, token_class]
from ../viewmodel/syntax/monarch import addMonarchDefinitions
import ../tui/app/theme/editor_theme
import ../styles/generated/design_tokens
import ./editor_dom_frame

export editor_dom_frame, editor_chrome_settings

const
  GlyphInsetPx* = 4
    ## Clear space left of the breakpoint / tracepoint marks (as
    ## `ui/shared_editor.nim`'s, Nikolay 2026-12-14): the lane grows by it and
    ## the marks keep their 12px slot.
  GlyphGapPx* = 4
    ## Clear space right of the marks, before the current line's triangle: a
    ## tracepoint's ring overlapped it by about 1.4px; 4px leaves at least 2px
    ## between the ring and the triangle (3.5px from a plain dot) (Nikolay, 2026-12-14).
  GlyphMarginPx* = GlyphInsetPx + 12 + GlyphGapPx
  LineDecorationsPx* = 6
  FoldingPx* = 19
  GutterPointerPadPx* = 10
  GutterTextGapPx* = 10
  ScrollbarPx* = 12
    ## The vertical scrollbar's strip, right of the text (Nikolay, 2026-12-18;
    ## was 10). The handle inside stays PANEL_SCROLLBAR_SIZE (8px,
    ## text_editor.styl), flush with the edge. Same as shared_editor.nim.
  SharedEditorAttribute* = "data-ct-shared-editor"
    ## On the editor's root: present on the shared editor, never on Monaco's.
  FoldedEllipsis* = " ⋯ "
    ## Monaco's folded-line ellipsis.
  FoldChevronCollapsedPath* = "M10.08 8.0L5.707 3.68L6.347 3.04L10.987 7.733L10.987 8.32L6.347 13.013L5.707 12.373Z"
  FoldChevronExpandedPath* = "M8.0 10.08L12.32 5.707L12.96 6.347L8.267 10.987L7.68 10.987L2.987 6.347L3.627 5.707Z"

# ---------------------------------------------------------------------------
# Values
# ---------------------------------------------------------------------------

type
  EditorFrameLine* = object
    ## One drawn line.
    line1*: int
    top*: int
      ## The line's top in the content, zones and folds included.
    spans*: seq[FrameSpan]
    deco*: LineDecorations
    rowStarts*: seq[int]
      ## Soft wrap: the byte column each display row starts at (`@[0]`, or
      ## empty, for one row); no span crosses a row (`lineSpans`' `breaks`).
    active*: bool
      ## The primary caret's line (the number is the active one).
    highlighted*: bool
      ## A caret's line: the margin's current-line highlight.
    currentLine*: bool
      ## The overlay's `.current-line` box (a caret's line, no selection,
      ## `renderLineHighlight` not `none`).
    foldable*, folded*: bool
    numberLabel*: string
      ## What the number cell holds: the line's number, or Monaco's
      ## `lineNumbers` function's answer.
    numberMarkup*: bool
      ## `numberLabel` is markup (the desktop's gutter, `lib/monaco_appearance
      ## .editorGutterLineHtml`), parsed as the browser's `innerHTML` parses
      ## it; otherwise it is the cell's text.

  EditorFrameGeometry* = object
    lineHeight*: int
    gutterPx*: int
    gutterGapPx*: int
    glyphPx*, decoPx*, foldPx*: int
    width*: int
      ## The editor's width (the gutter included).
    viewportHeight*: int
      ## Positive viewport height when clipped vertically (0 draws every line).
    scrollTop*, scrollLeft*: int
    layerHeightPx*, layerWidthPx*: int
      ## The text and overlay layers' box (see `layerBox`).
    contentHeight*: int
      ## The document's height, zones and folds included.
    foldGlyphText*: bool
      ## Draw the folding control as an inline SVG chevron: the page has no
      ## codicon font for its chevron.
    chrome*: EditorChromeSettings
      ## Scrollbar overview-ruler and gutter chrome configuration.
    lineCount*: int
      ## Total logical lines in the document (for overview-ruler projection).

  EditorFrame* = object
    geometry*: EditorFrameGeometry
    lines*: seq[EditorFrameLine]
    tokenColours*: array[TokenClass, string]
      ## The colour each token class is painted with ("" leaves the class's
      ## colour to the stylesheet). `tcPlain` is never painted inline.
    overviewMarkers*: seq[OverviewMarker]
      ## Logical markers projected into the scrollbar overview ruler.

  EditorLayers*[N] = object
    ## The editor's skeleton (`buildEditorSkeleton`): the nodes a frame is
    ## written into.
    root*, guard*, margin*, marginOverlays*, glyphColumn*, glyphLayer*,
      gutterSeparator*, scrollable*, linesContent*, overlays*, zonesLayer*,
      fullWidthZonesLayer*, linesLayer*, widgetsLayer*, cursorsLayer*,
      vbar*, overviewRuler*, vslider*, overlayWidgets*, measureSpan*: N

  EditorFrameNodes*[N] = object
    ## What a frame wrote that the measurement and the second write need,
    ## parallel to `EditorFrame.lines`.
    lineElements*: seq[seq[N]]
      ## Each line's `.view-line`s, one per display row.
    spanElements*: seq[seq[N]]
      ## Each line's span elements, parallel to its `spans` (the text of a
      ## span is its element's only child).
    overlayRows*: seq[seq[N]]
      ## Each line's rows in `.view-overlays`, one per display row.
    gutterRows*: seq[N]
    glyphCells*: seq[N]

  EditorSkeletonSpec* = object
    languageId*, path*: string
    darkTheme*: bool
    fontSize*: int
    lineHeight*: int
    fontFamily*: string
      ## As Monaco draws it (`massagedFontFamily`); "" leaves it inherited.

  EditorCaret* = object
    line1*: int
    x*: float
    top*: int
    primary*: bool

  EditorZonePlacement* = object
    ## Where a view zone is drawn this frame.
    hidden*: bool
    top*: int
    heightPx*: int

# ---------------------------------------------------------------------------
# Geometry and appearance rules
# ---------------------------------------------------------------------------

proc defaultLineHeight*(fontSize: int; mac: bool): int =
  ## Monaco's line height for a font size: `fontSize * 1.5` on macOS,
  ## `* 1.35` elsewhere (`EditorFontInfo`'s golden ratio), rounded.
  int(round(float(fontSize) * (if mac: 1.5 else: 1.35)))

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

proc gutterWidthPx*(charWidth: float; lineCount, glyphPx, decoPx, foldPx: int;
                    minChars = -1; monacoGutter = false; numbers = true): int =
  ## The gutter as wide as the largest line number needs, plus compact room for
  ## the pointer lane and the glyph, decoration and folding lanes.
  ##
  ## When `monacoGutter` is true (e.g. unified diff's original-revision strip),
  ## honor Monaco's exact `lineNumbersMinChars` digit width. For the main shared
  ## editor, size directly from the document's digit count + `GutterPointerPadPx`
  ## so 2-digit files stay compact instead of carrying inflated Monaco custom-HTML
  ## padding.
  ##
  ## Without `numbers` (`editor.lineNumbers: off`) there is no number field:
  ## the lanes and the pointer's pad alone, as Monaco drops the field.
  let chars = max(2, len($lineCount))
  let lanes = glyphPx + decoPx + foldPx
  if not numbers:
    return (if glyphPx > 0 or foldPx > 0: GutterPointerPadPx else: 4) + lanes
  if monacoGutter:
    let digits = if minChars >= 0: max(minChars, len($lineCount)) else: chars
    return int(round(charWidth * float(digits))) + lanes
  let ptrPad = if glyphPx > 0 or foldPx > 0: GutterPointerPadPx else: 4
  result = int(ceil(charWidth * float(chars))) + ptrPad + lanes

proc contentLeftPx*(g: EditorFrameGeometry): int =
  ## Left x-offset of the scrollable text viewport (`gutterPx + gutterGapPx`).
  g.gutterPx + g.gutterGapPx

proc layerBox*(contentHeight, scrollTop, height, width, gutterPx,
               contentWidthPx: int): tuple[h, w: int] =
  ## Monaco's text and overlay layers have a box: a page that asks whether
  ## `.view-lines` is visible (a zero-height box is not), or presses its
  ## middle, finds it over the drawn text: as wide as the view or the widest
  ## line, and from the document's start to the end of the text or of the
  ## view, whichever comes first.
  (max(1, min(contentHeight, scrollTop + height)),
   max(max(1, width - gutterPx), contentWidthPx))

proc tokenColour*(cls: TokenClass; dark: bool): string =
  DesignTokenHex[tokenClassToken(cls)][if dark: dmDark else: dmLight]

proc tokenColours*(dark: bool): array[TokenClass, string] =
  for c in TokenClass: result[c] = tokenColour(c, dark)

proc spanClass*(s: FrameSpan): string =
  ## A span's class: Monaco's numbered token class first (`mtk1` is its
  ## default colour), then the token kind by name, then the decorations'.
  var cls = ""
  if s.kind == skText:
    cls = "mtk" & $(ord(s.tokenClass) - ord(tcPlain) + 1) & " mtk-" & $s.tokenClass
  for c in s.classes:
    if c.len > 0: cls.add " " & c
  cls.strip

const DesktopMonarchDefinitions =
  staticRead("monarch_desktop_languages.json")
    ## The desktop's own Monarch definitions (`languages/nimLanguage.js`),
    ## exported by `scripts/monarch-languages.mjs` and gated fresh by
    ## `ci/test/monarch-languages-fresh.sh`.
var desktopLanguagesAdded = false

proc editorLexerFor*(path, language: string): LexerId =
  ## The tokenizer the shared editor colours `path` with: the extension's,
  ## else Monaco's language id's. Nim and Web3/ZK languages (`.sol`, `.cairo`,
  ## `.move`, `.circom`, `.leo`, `.masm`, `.sw`, `.ak`, `.cdc`, `.tolk`) use
  ## CodeTracer's own desktop Monarch definitions (`monarch_desktop_languages.json`).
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

proc editorStyleThemeRules(dark: bool): string =
  ## One theme's colours, scoped to the editor root's theme class (`vs-dark`
  ## or `vs`, the class Monaco's own editors carry), so editors of both
  ## themes can share the page's one stylesheet.
  proc hex(t: DesignToken): string = DesignTokenHex[t][if dark: dmDark else: dmLight]
  let scope = if dark: ".ct-shared-editor.vs-dark" else: ".ct-shared-editor.vs"
  let ground = hex(dtEditorThemeGround)
  let fg = hex(dtEditorThemeRuleDefault)
  let num = hex(dtEditorThemeLineNumber)
  let activeNum = hex(dtEditorThemeActiveLineNumber)
  let sel = hex(dtEditorThemeSelection)
  let pointer = hex(dtEditorThemeExecutionPointer)
  # Find-And-Incremental-Search OQ-F6: the find tokens, as Monaco's own
  # editors are now given them, rather than `vs-dark`'s colours.
  let findAll = hex(dtEditorThemeFindMatchHighlight)
  let findCurrent = hex(dtEditorThemeFindMatch)
  let errCol = hex(dtColorsUiIconErrorPrimary)
  let warnCol = hex(dtColorsUiIconWarningPrimary)
  let infoCol = hex(dtColorsUiIconInformationPrimary)
  let addCol = hex(dtColorsUiIconSuccessPrimary)
  let actionCol = hex(dtColorsUiBorderAction)
  let gutterSep = if dark: "rgba(255,255,255,0.08)" else: "rgba(0,0,0,0.09)"
  let activeLineTint = if dark: "rgba(255,255,255,0.045)" else: "rgba(0,0,0,0.04)"
  let execLineTint = hex(dtEditorThemeExecutionLine)
  scope & " { background: var(--vscode-editor-background, " & ground & ");\n" &
  "  color: var(--vscode-editor-foreground, " & fg & "); }\n" &
  scope & " .margin { background: var(--vscode-editorGutter-background, " & ground & ");\n" &
  "  box-sizing: border-box; }\n" &
  scope & " .margin .ct-gutter-separator { background: " & gutterSep & "; }\n" &
  scope & " .margin .current-line-margin-both { background: " & activeLineTint & "; border: none; }\n" &
  scope & " .margin .ct-gutter-exec-row { background-color: " & execLineTint & "; }\n" &
  scope & " .margin .ct-gutter-exec-row .current-line-margin-both { background: transparent; }\n" &
  scope & " .line-numbers { color: var(--vscode-editorLineNumber-foreground, " & num & "); }\n" &
  scope & " .line-numbers.active-line-number {\n" &
  "  color: var(--vscode-editorLineNumber-activeForeground, " & activeNum & "); font-weight: 500; }\n" &
  scope & "[data-ct-gutter-active-line-number=\"false\"] .line-numbers.active-line-number {\n" &
  "  color: var(--vscode-editorLineNumber-foreground, " & num & "); font-weight: inherit; }\n" &
  scope & " .selected-text { background: var(--vscode-editor-inactiveSelectionBackground, " & sel & "); }\n" &
  scope & ".focused .selected-text { background: var(--vscode-editor-selectionBackground, " & sel & "); }\n" &
  scope & " .cursor { background: var(--vscode-editorCursor-foreground, " & fg & "); }\n" &
  scope & " .ct-fold-toggle, " & scope & " .inline-folded { color: " & num & "; }\n" &
  scope & " .scrollbar.vertical .slider { background: " & fg & "; }\n" &
  scope & " .ct-gutter-vcs-added { background: " & addCol & "; }\n" &
  scope & " .ct-gutter-vcs-modified { background: " & warnCol & "; }\n" &
  scope & " .ct-gutter-vcs-deleted { background: " & errCol & "; }\n" &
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

proc editorFrameStylesheet*(): string =
  ## The shared editor's own rules: the page installs them once. The colours
  ## are the design system's editor theme (`editor-theme/*`, the tokens the
  ## desktop's Monaco theme is generated from and the terminal and GPUI paint
  ## with), read through Monaco's CSS variables first so a page whose Monaco
  ## theme is loaded draws both editors from one source. The forced-colours
  ## block is the high-contrast theme: system colours for the text, the
  ## selection, the caret and the current line, as Monaco's `hc-black` does.
  editorStyleThemeRules(true) & editorStyleThemeRules(false) & """
.ct-shared-editor { cursor: text; }
.ct-shared-editor .margin .ct-gutter-separator {
  position: absolute; top: 0; bottom: 0; width: 1px;
  pointer-events: none; z-index: 4; }
.ct-shared-editor .margin.margin-scrolled .ct-gutter-separator {
  background: var(--vscode-editorGroup-border, rgba(128,128,128,0.28)); }
.ct-shared-editor .glyph-margin-widgets .cgmr { background: transparent; }
.ct-shared-editor .line-numbers {
  text-align: right; box-sizing: border-box;
  font-variant-numeric: tabular-nums;
  padding-left: 0; padding-right: 2px;
  user-select: none; cursor: default; }
.ct-shared-editor .view-line { position: absolute; width: 100%; white-space: pre; }
.ct-shared-editor .view-overlays > div > div { pointer-events: none; }
.ct-shared-editor .current-line { box-sizing: border-box;
  border: 2px solid var(--vscode-editor-lineHighlightBorder, rgba(128,128,128,0.15)); }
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
  position: absolute; top: 1px; bottom: 1px; width: 3px; border-radius: 1.5px;
  pointer-events: none; }
.ct-shared-editor[data-ct-gutter-git-changes="false"] .ct-gutter-vcs-bar { display: none; }
.ct-shared-editor .monaco-scrollable-element { z-index: 1; }
.ct-shared-editor .diff-hidden-lines-widget { z-index: 3; }
.ct-shared-editor .scrollbar { z-index: 10; background: transparent; }
.ct-shared-editor .scrollbar.vertical { cursor: default; }
.ct-shared-editor .scrollbar.vertical .ct-overview-ruler {
  position: absolute; inset: 0; pointer-events: none; z-index: 1; }
.ct-shared-editor .scrollbar.vertical .ct-overview-tick {
  position: absolute; border-radius: 1px; pointer-events: auto; cursor: pointer;
  opacity: 0.88; transition: opacity 100ms ease, transform 100ms ease; }
.ct-shared-editor .scrollbar.vertical .ct-overview-tick:hover { opacity: 1; }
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
.ct-shared-editor .ct-find-widget { background: var(--vscode-editorWidget-background, #252526);
  border: 1px solid var(--vscode-widget-border, #454545); padding: 4px; gap: 4px; }
@media (forced-colors: active) {
  .ct-shared-editor { forced-color-adjust: none; background: Canvas !important; color: CanvasText !important; }
  .ct-shared-editor .view-line span { color: CanvasText !important; }
  .ct-shared-editor .selected-text, .ct-shared-editor.focused .selected-text { background: Highlight !important; }
  .ct-shared-editor .cursor { background: CanvasText !important; }
  .ct-shared-editor .current-line { border-color: Highlight; }
  .ct-shared-editor .line-numbers { color: GrayText !important; }
  .ct-shared-editor .line-numbers.active-line-number { color: CanvasText !important; }
  .ct-shared-editor .scrollbar.vertical .slider { background: GrayText !important; opacity: 1 !important; }
}
"""

# ---------------------------------------------------------------------------
# Markup: the number cell's
# ---------------------------------------------------------------------------

type
  MarkupNodeKind* = enum
    mkElement
    mkText

  MarkupNode* = object
    ## An element or a text node of a markup fragment, as the browser's HTML
    ## parser builds it.
    case kind*: MarkupNodeKind
    of mkElement:
      tag*: string
      attributes*: seq[(string, string)]
      children*: seq[MarkupNode]
    of mkText:
      text*: string

const VoidElements = ["area", "br", "col", "embed", "hr", "img", "input",
                      "link", "meta", "source", "track", "wbr"]

proc decodeEntities(s: string): string =
  ## The character references a gutter's markup uses.
  var i = 0
  while i < s.len:
    if s[i] == '&':
      let semi = s.find(';', i + 1)
      if semi > i and semi - i <= 10:
        let name = s[i + 1 ..< semi]
        var decoded = ""
        case name
        of "amp": decoded = "&"
        of "lt": decoded = "<"
        of "gt": decoded = ">"
        of "quot": decoded = "\""
        of "apos", "#39": decoded = "'"
        of "nbsp": decoded = " "
        else:
          if name.len > 1 and name[0] == '#':
            try:
              let code = if name[1] in {'x', 'X'}: parseHexInt(name[2 .. ^1])
                         else: parseInt(name[1 .. ^1])
              if code > 0 and code < 0x110000:
                var r = ""
                let c = code
                if c < 0x80: r.add char(c)
                elif c < 0x800:
                  r.add char(0xC0 or (c shr 6))
                  r.add char(0x80 or (c and 0x3F))
                elif c < 0x10000:
                  r.add char(0xE0 or (c shr 12))
                  r.add char(0x80 or ((c shr 6) and 0x3F))
                  r.add char(0x80 or (c and 0x3F))
                else:
                  r.add char(0xF0 or (c shr 18))
                  r.add char(0x80 or ((c shr 12) and 0x3F))
                  r.add char(0x80 or ((c shr 6) and 0x3F))
                  r.add char(0x80 or (c and 0x3F))
                decoded = r
            except ValueError: discard
        if decoded.len > 0:
          result.add decoded
          i = semi + 1
          continue
    result.add s[i]
    inc i

proc parseMarkup*(html: string): seq[MarkupNode] =
  ## A markup fragment's nodes, as `innerHTML` builds them for the
  ## well-formed fragments the desktop's gutter hands Monaco's `lineNumbers`
  ## (`lib/monaco_appearance.editorGutterLineHtml`): elements with quoted or
  ## bare attributes, text with character references, void elements and
  ## `/>`. A stray end tag closes the innermost element of its name, as the
  ## browser's parser does; an unclosed element ends with the fragment.
  var stack: seq[MarkupNode] = @[MarkupNode(kind: mkElement, tag: "")]
  proc addNode(stack: var seq[MarkupNode]; n: MarkupNode) =
    if n.kind == mkText and n.text.len == 0: return
    if n.kind == mkText and stack[^1].children.len > 0 and
       stack[^1].children[^1].kind == mkText:
      stack[^1].children[^1].text.add n.text
    else:
      stack[^1].children.add n
  proc closeTop(stack: var seq[MarkupNode]) =
    let n = stack.pop()
    stack.addNode(n)
  var i = 0
  while i < html.len:
    if html[i] == '<' and i + 1 < html.len and html[i + 1] == '/':
      let gt = html.find('>', i)
      if gt < 0: break
      let name = html[i + 2 ..< gt].strip.toLowerAscii
      var depth = -1
      for k in countdown(stack.high, 1):
        if stack[k].tag == name:
          depth = k
          break
      if depth > 0:
        while stack.len > depth: stack.closeTop()
      i = gt + 1
    elif html[i] == '<' and i + 1 < html.len and html[i + 1] in Letters:
      var j = i + 1
      while j < html.len and html[j] notin {' ', '\t', '\n', '\r', '/', '>'}: inc j
      var el = MarkupNode(kind: mkElement, tag: html[i + 1 ..< j].toLowerAscii)
      var selfClosing = false
      while j < html.len and html[j] != '>':
        if html[j] in {' ', '\t', '\n', '\r'}:
          inc j
        elif html[j] == '/':
          selfClosing = true
          inc j
        else:
          selfClosing = false
          var k = j
          while k < html.len and html[k] notin {' ', '\t', '\n', '\r', '/', '>', '='}: inc k
          let name = html[j ..< k].toLowerAscii
          var value = ""
          j = k
          if j < html.len and html[j] == '=':
            inc j
            if j < html.len and html[j] in {'\'', '"'}:
              let q = html[j]
              let e = html.find(q, j + 1)
              let stop = if e < 0: html.len else: e
              value = decodeEntities(html[j + 1 ..< stop])
              j = min(html.len, stop + 1)
            else:
              var e = j
              while e < html.len and html[e] notin {' ', '\t', '\n', '\r', '>'}: inc e
              value = decodeEntities(html[j ..< e])
              j = e
          var seen = false
          for (n, _) in el.attributes:
            if n == name: seen = true
          if not seen: el.attributes.add (name, value)
      i = j + 1
      if selfClosing or el.tag in VoidElements:
        stack.addNode(el)
      else:
        stack.add el
    else:
      var j = html.find('<', i + 1)
      if j < 0: j = html.len
      stack.addNode(MarkupNode(kind: mkText, text: decodeEntities(html[i ..< j])))
      i = j
  while stack.len > 1: stack.closeTop()
  stack[0].children

proc renderMarkup*[R, N](r: R; parent: N; nodes: openArray[MarkupNode]) =
  ## `nodes` built under `parent`, attribute by attribute in document order.
  mixin createElement, createTextNode, setAttribute, appendChild
  for n in nodes:
    case n.kind
    of mkText:
      r.appendChild(parent, r.createTextNode(n.text))
    of mkElement:
      let el = r.createElement(n.tag)
      for (k, v) in n.attributes: r.setAttribute(el, k, v)
      renderMarkup[R, N](r, el, n.children)
      r.appendChild(parent, el)

# ---------------------------------------------------------------------------
# The skeleton
# ---------------------------------------------------------------------------

proc styleBox[R, N](r: R; e: N; css: openArray[(string, string)]) =
  mixin setStyle
  for (k, v) in css: r.setStyle(e, k, v)

proc buildEditorSkeleton*[R, N](r: R; s: EditorSkeletonSpec): EditorLayers[N] =
  ## The editor's layers, in Monaco's shape, under a new root (not yet in any
  ## host: the caller appends `result.root`). The text area, the find widget
  ## and the listeners are the caller's: the text area goes first in
  ## `result.guard`, as Monaco's does.
  mixin createElement, setAttribute, setStyle, appendChild
  let root = r.createElement("div")
  r.setAttribute(root, "class", "monaco-editor ct-shared-editor no-user-select " &
    (if s.darkTheme: "vs-dark" else: "vs"))
  r.setAttribute(root, SharedEditorAttribute, "1")
  r.setAttribute(root, "role", "code")
  r.setAttribute(root, "data-mode-id", s.languageId)
  r.setAttribute(root, "data-uri", s.path)
  styleBox[R, N](r, root, [("position", "relative"), ("overflow", "hidden"),
                 ("width", "100%"), ("height", "100%"),
                 ("font-size", $s.fontSize & "px"),
                 ("--ct-shared-editor-line-height", $s.lineHeight & "px")])
  if s.fontFamily.len > 0:
    r.setStyle(root, "font-family", s.fontFamily)
  result.root = root
  let guard = r.createElement("div")
  r.setAttribute(guard, "class", "overflow-guard")
  styleBox[R, N](r, guard, [("position", "absolute"), ("inset", "0"), ("overflow", "hidden")])
  r.appendChild(root, guard)
  result.guard = guard
  let margin = r.createElement("div")
  r.setAttribute(margin, "class", "margin")
  r.setAttribute(margin, "role", "presentation")
  styleBox[R, N](r, margin, [("position", "absolute"), ("top", "0"), ("left", "0"),
                   ("height", "100%"), ("overflow", "hidden")])
  r.appendChild(guard, margin)
  result.margin = margin
  let mo = r.createElement("div")
  r.setAttribute(mo, "class", "margin-view-overlays")
  styleBox[R, N](r, mo, [("position", "absolute"), ("left", "0"), ("width", "100%")])
  r.appendChild(margin, mo)
  result.marginOverlays = mo
  # Monaco's glyph margin: the column (`.glyph-margin`, what a user aims at)
  # and the layer its decorations are drawn in (`.glyph-margin-widgets`).
  let gcol = r.createElement("div")
  r.setAttribute(gcol, "class", "glyph-margin")
  styleBox[R, N](r, gcol, [("position", "absolute"), ("top", "0"), ("left", "0"),
                 ("width", $GlyphMarginPx & "px"), ("height", "100%"),
                 ("pointer-events", "none")])
  r.appendChild(margin, gcol)
  result.glyphColumn = gcol
  let gl = r.createElement("div")
  r.setAttribute(gl, "class", "glyph-margin-widgets")
  styleBox[R, N](r, gl, [("position", "absolute"), ("left", "0"),
               ("width", $GlyphMarginPx & "px")])
  r.appendChild(margin, gl)
  result.glyphLayer = gl
  # Vertical gutter separator rendered on the LEFT of the folding chevron lane
  # so fold buttons sit cleanly to the right of the divider with breathing room.
  let gsep = r.createElement("div")
  r.setAttribute(gsep, "class", "ct-gutter-separator")
  r.setAttribute(gsep, "role", "presentation")
  styleBox[R, N](r, gsep, [("position", "absolute"), ("top", "0"), ("bottom", "0"),
                 ("width", "1px"), ("pointer-events", "none"), ("z-index", "4")])
  r.appendChild(margin, gsep)
  result.gutterSeparator = gsep
  let sc = r.createElement("div")
  r.setAttribute(sc, "class", "monaco-scrollable-element editor-scrollable")
  r.setAttribute(sc, "role", "presentation")
  styleBox[R, N](r, sc, [("position", "absolute"), ("top", "0"), ("height", "100%"),
               ("overflow", "hidden"), ("z-index", "1")])
  r.appendChild(guard, sc)
  result.scrollable = sc
  let fwzl = r.createElement("div")
  r.setAttribute(fwzl, "class", "ct-full-width-zones")
  r.setAttribute(fwzl, "role", "presentation")
  styleBox[R, N](r, fwzl, [("position", "absolute"), ("top", "0"), ("left", "0"),
                 ("width", "100%"), ("z-index", "3"), ("pointer-events", "none")])
  r.appendChild(guard, fwzl)
  result.fullWidthZonesLayer = fwzl
  let lc = r.createElement("div")
  r.setAttribute(lc, "class", "lines-content monaco-editor-background")
  # Monaco's: a strictly contained, composited box, so what the page's
  # widgets draw `position: fixed` (the flow's value chips) is placed in the
  # editor's text, not in the window.
  styleBox[R, N](r, lc, [("position", "absolute"), ("width", "1000000px"),
               ("height", "1000000px"), ("overflow", "hidden"),
               ("contain", "strict"), ("transform", "translate3d(0px, 0px, 0px)")])
  r.appendChild(sc, lc)
  result.linesContent = lc
  let ov = r.createElement("div")
  r.setAttribute(ov, "class", "view-overlays")
  r.setAttribute(ov, "role", "presentation")
  styleBox[R, N](r, ov, [("position", "absolute"), ("width", "100%")])
  r.appendChild(lc, ov)
  result.overlays = ov
  let zl = r.createElement("div")
  r.setAttribute(zl, "class", "view-zones")
  r.setAttribute(zl, "role", "presentation")
  # Above the text layer, whose box spans the document: a zone's own
  # controls (the diff's boundary handles, a loop slider) take the pointer,
  # and the press still bubbles to the editor as Monaco's does.
  styleBox[R, N](r, zl, [("position", "absolute"), ("width", "100%"), ("z-index", "1")])
  r.appendChild(lc, zl)
  result.zonesLayer = zl
  let ll = r.createElement("div")
  r.setAttribute(ll, "class", "view-lines monaco-mouse-cursor-text")
  r.setAttribute(ll, "role", "presentation")
  r.setAttribute(ll, "aria-hidden", "true")
  styleBox[R, N](r, ll, [("position", "absolute"), ("width", "100%"),
               ("white-space", "pre"), ("tab-size", "4")])
  r.appendChild(lc, ll)
  result.linesLayer = ll
  let wl = r.createElement("div")
  r.setAttribute(wl, "class", "contentWidgets")
  styleBox[R, N](r, wl, [("position", "absolute"), ("top", "0"), ("left", "0")])
  r.appendChild(lc, wl)
  result.widgetsLayer = wl
  let cl = r.createElement("div")
  r.setAttribute(cl, "class", "cursors-layer cursor-line-style cursor-solid")
  r.setAttribute(cl, "role", "presentation")
  styleBox[R, N](r, cl, [("position", "absolute"), ("top", "0"), ("left", "0")])
  r.appendChild(lc, cl)
  result.cursorsLayer = cl
  let vbar = r.createElement("div")
  r.setAttribute(vbar, "class", "scrollbar vertical")
  r.setAttribute(vbar, "data-ct-target", "scrollbar")
  styleBox[R, N](r, vbar, [("position", "absolute"), ("right", "0"), ("top", "0"),
                 ("width", $ScrollbarPx & "px"), ("height", "100%"),
                 ("z-index", "10")])
  let ovr = r.createElement("div")
  r.setAttribute(ovr, "class", "ct-overview-ruler")
  r.setAttribute(ovr, "role", "presentation")
  r.setAttribute(ovr, "data-ct-target", "overview-ruler")
  r.appendChild(vbar, ovr)
  let vs = r.createElement("div")
  r.setAttribute(vs, "class", "slider")
  styleBox[R, N](r, vs, [("position", "absolute")])
  r.appendChild(vbar, vs)
  r.appendChild(guard, vbar)
  result.vbar = vbar
  result.overviewRuler = ovr
  result.vslider = vs
  let owl = r.createElement("div")
  r.setAttribute(owl, "class", "overlayWidgets")
  styleBox[R, N](r, owl, [("position", "absolute"), ("top", "0"), ("left", "0"),
                ("width", "100%"), ("z-index", "4")])
  r.appendChild(root, owl)
  result.overlayWidgets = owl
  let ms = r.createElement("span")
  styleBox[R, N](r, ms, [("position", "absolute"), ("visibility", "hidden"),
               ("white-space", "pre")])
  r.appendChild(root, ms)
  result.measureSpan = ms

# ---------------------------------------------------------------------------
# The frame: the first write
# ---------------------------------------------------------------------------

proc spanElement*[R, N](r: R; s: FrameSpan;
                        colours: array[TokenClass, string]): N =
  ## One span of a line: its classes, its inline colour, the byte column it
  ## starts at and its kind, and its text.
  mixin createElement, createTextNode, setAttribute, setStyle, appendChild
  result = r.createElement("span")
  if s.kind == skText and s.tokenClass != tcPlain and
     colours[s.tokenClass].len > 0:
    r.setStyle(result, "color", colours[s.tokenClass])
  let cls = spanClass(s)
  if cls.len > 0: r.setAttribute(result, "class", cls)
  r.setAttribute(result, "data-col", $s.fromCol)
  r.setAttribute(result, "data-kind", $s.kind)
  r.appendChild(result, r.createTextNode(s.text))

proc lineContentElement*[R, N](r: R; spans: openArray[FrameSpan];
                               colours: array[TokenClass, string]): N =
  ## A line's content as it is drawn inside a `.view-line`: a span holding
  ## a span per frame span.
  mixin createElement, appendChild
  result = r.createElement("span")
  for sp in spans:
    r.appendChild(result, spanElement[R, N](r, sp, colours))

when defined(js):
  import isonim/web/dom_api as isonim_dom
  proc createSvgDomNode(tag: cstring): isonim_dom.Element
    {.importjs: "document.createElementNS('http://www.w3.org/2000/svg', #)".}

proc createSvgNode[R, N](r: R; tag: string): N =
  mixin createElement
  when defined(js):
    when N is isonim_dom.Element:
      createSvgDomNode(cstring(tag))
    else:
      r.createElement(tag)
  else:
    r.createElement(tag)

proc appendFoldChevron*[R, N](r: R; parent: N; folded: bool) =
  ## Exact Codicon filled-outline inline SVG chevron for pages without the
  ## codicon font.
  mixin setAttribute, appendChild
  let svg = createSvgNode[R, N](r, "svg")
  r.setAttribute(svg, "class", "ct-fold-chevron")
  r.setAttribute(svg, "viewBox", "0 0 16 16")
  r.setAttribute(svg, "width", "13")
  r.setAttribute(svg, "height", "13")
  r.setAttribute(svg, "aria-hidden", "true")
  let path = createSvgNode[R, N](r, "path")
  r.setAttribute(path, "d",
    if folded: FoldChevronCollapsedPath else: FoldChevronExpandedPath)
  r.setAttribute(path, "fill", "currentColor")
  r.appendChild(svg, path)
  r.appendChild(parent, svg)

func gutterVcsClass*(deco: LineDecorations): string =
  ## Derive the VCS gutter-bar class from line/margin/decoration classes.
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

proc gutterRow[R, N](r: R; g: EditorFrameGeometry; l: EditorFrameLine): N =
  mixin createElement, createTextNode, setAttribute, setStyle, appendChild
  let row = r.createElement("div")
  r.setStyle(row, "position", "absolute")
  r.setStyle(row, "top", $l.top & "px")
  r.setStyle(row, "width", "100%")
  r.setStyle(row, "height", $g.lineHeight & "px")
  r.setAttribute(row, "data-line", $l.line1)
  var mcls = ""
  for c in l.deco.marginClasses: mcls.add c & " "
  if l.active or l.highlighted: mcls.add "current-line-margin"
  if mcls.len > 0: r.setAttribute(row, "class", mcls.strip)
  # Monaco's row: the current line's margin highlight, the line decorations
  # that exist, the number, and the folding control where a block starts —
  # an element only where there is something to draw, in this order, since
  # the page paints every `div` of the margin's rows with the gutter's
  # ground (`text_editor.styl`) and an empty cell would cover the number.
  if l.active or l.highlighted:
    let hl = r.createElement("div")
    r.setAttribute(hl, "class", "current-line current-line-margin-both")
    r.setStyle(hl, "position", "absolute")
    r.setStyle(hl, "top", "0px")
    r.setStyle(hl, "left", "0px")
    r.setStyle(hl, "width", "100%")
    r.setStyle(hl, "height", "100%")
    r.setStyle(hl, "pointer-events", "none")
    r.appendChild(row, hl)
  if l.deco.lineDecoClasses.len > 0:
    let ldeco = r.createElement("div")
    var lcls = "cldr"
    for c in l.deco.lineDecoClasses: lcls.add " " & c
    r.setAttribute(ldeco, "class", lcls)
    r.setStyle(ldeco, "position", "absolute")
    r.setStyle(ldeco, "left", $(g.gutterPx - g.decoPx - g.foldPx) & "px")
    r.setStyle(ldeco, "width", $g.decoPx & "px")
    r.setStyle(ldeco, "height", $g.lineHeight & "px")
    r.setAttribute(ldeco, "data-ct-target", "decorations")
    r.appendChild(row, ldeco)
  let vcsCls = gutterVcsClass(l.deco)
  if vcsCls.len > 0 and g.decoPx > 0:
    let vcsBar = r.createElement("div")
    r.setAttribute(vcsBar, "class", "ct-gutter-vcs-bar " & vcsCls)
    r.setAttribute(vcsBar, "data-ct-target", "decorations")
    r.setStyle(vcsBar, "left", $(g.gutterPx - g.decoPx - g.foldPx + 1) & "px")
    r.appendChild(row, vcsBar)
  let num = r.createElement("div")
  r.setAttribute(num, "class",
    if l.active: "line-numbers active-line-number" else: "line-numbers")
  r.setStyle(num, "position", "absolute")
  r.setStyle(num, "left", $g.glyphPx & "px")
  r.setStyle(num, "width", $(g.gutterPx - g.glyphPx - g.decoPx - g.foldPx) & "px")
  r.setStyle(num, "height", $g.lineHeight & "px")
  r.setStyle(num, "line-height", $g.lineHeight & "px")
  r.setAttribute(num, "data-ct-target", "number")
  if l.numberMarkup:
    renderMarkup[R, N](r, num, parseMarkup(l.numberLabel))
  elif l.numberLabel.len > 0:
    r.appendChild(num, r.createTextNode(l.numberLabel))
  r.appendChild(row, num)
  if l.foldable and g.foldPx > 0:
    let foldLeft = max(0, g.gutterPx - g.foldPx) + 1
    let foldW = max(0, g.gutterPx - foldLeft)
    let fold = r.createElement("div")
    r.setStyle(fold, "position", "absolute")
    r.setStyle(fold, "left", $foldLeft & "px")
    r.setStyle(fold, "top", "0px")
    r.setStyle(fold, "width", $foldW & "px")
    r.setStyle(fold, "height", $g.lineHeight & "px")
    r.setAttribute(fold, "data-ct-target", "fold")
    r.setAttribute(fold, "class",
      if l.folded: "cldr codicon codicon-folding-collapsed ct-fold-toggle"
      else: "cldr codicon codicon-folding-expanded ct-fold-toggle")
    r.setAttribute(fold, "data-folded", if l.folded: "true" else: "false")
    # The chevron is the codicon font's where the page has Monaco's styles;
    # a page without them gets a geometric inline SVG chevron.
    if g.foldGlyphText:
      appendFoldChevron[R, N](r, fold, l.folded)
    r.appendChild(row, fold)
  row

proc glyphCell[R, N](r: R; g: EditorFrameGeometry; l: EditorFrameLine): N =
  ## A line's glyph-margin cell, in the glyph layer (`.glyph-margin-widgets`)
  ## as Monaco draws its glyph decorations: a `.cgmr` per line at the line's
  ## top, carrying the decorations' `glyphMarginClassName`s.
  mixin createElement, setAttribute, setStyle
  result = r.createElement("div")
  var gcls = "cgmr codicon"
  for c in l.deco.glyphClasses: gcls.add " " & c
  r.setAttribute(result, "class", gcls)
  r.setStyle(result, "position", "absolute")
  r.setStyle(result, "left", "0px")
  r.setStyle(result, "top", $l.top & "px")
  r.setStyle(result, "width", $GlyphMarginPx & "px")
  r.setStyle(result, "box-sizing", "border-box")
  r.setStyle(result, "padding-left", $GlyphInsetPx & "px")
  r.setStyle(result, "padding-right", $GlyphGapPx & "px")
  r.setStyle(result, "height", $g.lineHeight & "px")
  r.setAttribute(result, "data-line", $l.line1)
  r.setAttribute(result, "data-ct-target", "glyph")

proc fillBox[R, N](r: R; e: N) =
  mixin setStyle
  r.setStyle(e, "position", "absolute")
  r.setStyle(e, "left", "0px")
  r.setStyle(e, "width", "100%")
  r.setStyle(e, "height", "100%")

proc effectiveChrome*(c: EditorChromeSettings): EditorChromeSettings =
  if c.scrollbar.overviewRuler.lanes == 0:
    DefaultEditorChromeSettings
  else:
    c.normalized

proc renderOverviewRuler*[R, N](r: R; layers: EditorLayers[N];
                                markers: openArray[OverviewMarker];
                                lineCount, viewportHeightPx: int;
                                cfg: OverviewRulerConfig) =
  ## Render proportional overview-ruler tick elements inside `layers.overviewRuler`.
  mixin createElement, setAttribute, setStyle, appendChild, clearChildren
  r.clearChildren(layers.overviewRuler)
  let ticks = projectOverviewRuler(markers, lineCount, viewportHeightPx,
                                   cfg, ScrollbarPx)
  for t in ticks:
    let el = r.createElement("div")
    r.setAttribute(el, "class", "ct-overview-tick ct-overview-tick-" & $t.kind)
    r.setAttribute(el, "data-line", $t.line1)
    r.setAttribute(el, "data-kind", $t.kind)
    r.setAttribute(el, "data-lane", $t.lane)
    r.setAttribute(el, "data-ct-target", "overview-tick")
    r.setAttribute(el, "title", t.tooltip)
    r.setStyle(el, "top", $t.topPx & "px")
    r.setStyle(el, "height", $t.heightPx & "px")
    r.setStyle(el, "left", $t.leftPx & "px")
    r.setStyle(el, "width", $t.widthPx & "px")
    r.appendChild(layers.overviewRuler, el)

proc writeFrameGeometry[R, N](r: R; layers: EditorLayers[N]; frame: EditorFrame) =
  ## The layers' geometry and the chrome's attributes for `frame`.
  mixin setAttribute, setStyle
  let g = frame.geometry
  let chrome = effectiveChrome(g.chrome)
  r.setAttribute(layers.root, "data-ct-scrollbar-visibility", $chrome.scrollbar.visibility)
  r.setAttribute(layers.root, "data-ct-overview-ruler",
    if chrome.scrollbar.overviewRuler.enabled: "true" else: "false")
  r.setAttribute(layers.root, "data-ct-overview-lanes", $chrome.scrollbar.overviewRuler.lanes)
  r.setAttribute(layers.root, "data-ct-fold-controls", $chrome.gutter.showFoldControls)
  r.setAttribute(layers.root, "data-ct-gutter-git-changes",
    if chrome.gutter.showGitChanges: "true" else: "false")
  r.setAttribute(layers.root, "data-ct-gutter-active-line-number",
    if chrome.gutter.highlightActiveLineNumber: "true" else: "false")
  let showVbar =
    case chrome.scrollbar.visibility
    of svNever: false
    of svAlways: g.viewportHeight > 0
    of svAuto, svHover: g.contentHeight > g.viewportHeight and g.viewportHeight > 0
  let vbarW = if showVbar: ScrollbarPx else: 0
  r.setStyle(layers.margin, "width", $g.gutterPx & "px")
  r.setAttribute(layers.margin, "class",
    if g.scrollLeft > 0: "margin margin-scrolled" else: "margin")
  if g.gutterPx > 0:
    let sepLeft = if g.foldPx > 0: max(0, g.gutterPx - g.foldPx)
                  else: max(0, g.gutterPx - 1)
    let hlWidth = if g.foldPx > 0: max(0, g.gutterPx - g.foldPx) else: g.gutterPx
    r.setStyle(layers.margin, "--ct-gutter-sep-left", $hlWidth & "px")
    r.setStyle(layers.gutterSeparator, "display", "block")
    r.setStyle(layers.gutterSeparator, "left", $sepLeft & "px")
  else:
    r.setStyle(layers.gutterSeparator, "display", "none")
  r.setStyle(layers.glyphLayer, "display", if g.glyphPx == 0: "none" else: "block")
  r.setStyle(layers.scrollable, "left", $g.contentLeftPx & "px")
  r.setStyle(layers.scrollable, "width", $(max(0, g.width - g.contentLeftPx - vbarW)) & "px")
  r.setStyle(layers.fullWidthZonesLayer, "top", $(-g.scrollTop) & "px")
  r.setStyle(layers.fullWidthZonesLayer, "width", $(max(0, g.width - vbarW)) & "px")
  r.setStyle(layers.linesContent, "top", $(-g.scrollTop) & "px")
  r.setStyle(layers.linesContent, "left", $(-g.scrollLeft) & "px")
  r.setStyle(layers.marginOverlays, "top", $(-g.scrollTop) & "px")
  r.setStyle(layers.glyphLayer, "top", $(-g.scrollTop) & "px")

proc writeFrameLine[R, N](r: R; layers: EditorLayers[N]; g: EditorFrameGeometry;
                          tokenColours: array[TokenClass, string];
                          l: EditorFrameLine):
    tuple[rows, spans, ovs: seq[N]; gutter, glyph: N] =
  ## One line's text rows, gutter row, glyph cell and overlay rows, appended
  ## to their layers.
  mixin createElement, createTextNode, setAttribute, setStyle, appendChild
  # Soft wrap: one `.view-line` per display row (Monaco's structure), each
  # holding the spans that start in its row.
  let rowCount = max(1, l.rowStarts.len)
  var spans = newSeqOfCap[N](l.spans.len)
  var rowEls = newSeqOfCap[N](rowCount)
  var nextSpan = 0
  for k in 0 ..< rowCount:
    let vl = r.createElement("div")
    r.setAttribute(vl, "class", "view-line")
    r.setAttribute(vl, "data-line", $l.line1)
    r.setAttribute(vl, "data-row", $k)
    r.setStyle(vl, "top", $(l.top + k * g.lineHeight) & "px")
    r.setStyle(vl, "height", $g.lineHeight & "px")
    r.setStyle(vl, "line-height", $g.lineHeight & "px")
    let outer = r.createElement("span")
    let last = k == rowCount - 1
    while nextSpan < l.spans.len and
          (last or l.spans[nextSpan].fromCol < l.rowStarts[k + 1]):
      let el = spanElement[R, N](r, l.spans[nextSpan], tokenColours)
      spans.add el
      r.appendChild(outer, el)
      inc nextSpan
    if last and l.folded and l.foldable:
      let ell = r.createElement("span")
      r.setAttribute(ell, "class", "inline-folded")
      r.appendChild(ell, r.createTextNode(FoldedEllipsis))
      r.appendChild(outer, ell)
    r.appendChild(vl, outer)
    r.appendChild(layers.linesLayer, vl)
    rowEls.add vl
  let row = gutterRow[R, N](r, g, l)
  r.appendChild(layers.marginOverlays, row)
  let cell = glyphCell[R, N](r, g, l)
  r.appendChild(layers.glyphLayer, cell)
  var ovs = newSeqOfCap[N](rowCount)
  for k in 0 ..< rowCount:
    let ov = r.createElement("div")
    r.setStyle(ov, "position", "absolute")
    r.setStyle(ov, "top", $(l.top + k * g.lineHeight) & "px")
    r.setStyle(ov, "width", "100%")
    r.setStyle(ov, "height", $g.lineHeight & "px")
    r.setAttribute(ov, "data-line", $l.line1)
    r.setAttribute(ov, "data-row", $k)
    for c in l.deco.lineClasses:
      let cd = r.createElement("div")
      r.setAttribute(cd, "class", "cdr " & c)
      fillBox[R, N](r, cd)
      r.appendChild(ov, cd)
    if l.currentLine:
      let cl = r.createElement("div")
      r.setAttribute(cl, "class", "current-line")
      fillBox[R, N](r, cl)
      r.appendChild(ov, cl)
    r.appendChild(layers.overlays, ov)
    ovs.add ov
  result = (rows: rowEls, spans: spans, ovs: ovs, gutter: row, glyph: cell)

proc writeLayerSizes[R, N](r: R; layers: EditorLayers[N]; g: EditorFrameGeometry) =
  mixin setStyle
  let layerH = $g.layerHeightPx & "px"
  let layerW = $g.layerWidthPx & "px"
  for layer in [layers.linesLayer, layers.overlays]:
    r.setStyle(layer, "height", layerH)
    r.setStyle(layer, "width", layerW)
  # Monaco's view zones are as wide as what scrolls (`ViewZones.render`:
  # `max(scrollWidth, contentWidth)`), so a zone's `width: 100%` content (a
  # tracepoint editor, its results table) fits the view, not the 1e6 px box.
  r.setStyle(layers.zonesLayer, "width", layerW)

proc writeOverviewRuler[R, N](r: R; layers: EditorLayers[N]; frame: EditorFrame) =
  let g = frame.geometry
  let chrome = effectiveChrome(g.chrome)
  let rulerVh = if g.viewportHeight > 0: g.viewportHeight else: g.contentHeight
  let rulerLines = if g.lineCount > 0: g.lineCount else: max(1, frame.lines.len)
  renderOverviewRuler[R, N](r, layers, frame.overviewMarkers, rulerLines,
                            rulerVh, chrome.scrollbar.overviewRuler)

proc renderEditorFrame*[R, N](r: R; layers: EditorLayers[N];
                              frame: EditorFrame): EditorFrameNodes[N] =
  ## The frame's first write: the layers' geometry, then every line's text,
  ## gutter row, glyph cell and overlay row, each layer cleared and rebuilt.
  ## What is measured next, and the measured rectangles, carets, widgets and
  ## zones, are the caller's (see the module's header). A later frame of the
  ## same editor is written by `updateEditorFrame`, which rewrites only the
  ## lines that changed.
  mixin clearChildren
  let g = frame.geometry
  writeFrameGeometry[R, N](r, layers, frame)
  r.clearChildren(layers.linesLayer)
  writeLayerSizes[R, N](r, layers, g)
  r.clearChildren(layers.marginOverlays)
  r.clearChildren(layers.glyphLayer)
  r.clearChildren(layers.overlays)
  result.lineElements = newSeqOfCap[seq[N]](frame.lines.len)
  result.spanElements = newSeqOfCap[seq[N]](frame.lines.len)
  result.overlayRows = newSeqOfCap[seq[N]](frame.lines.len)
  for l in frame.lines:
    let w = writeFrameLine[R, N](r, layers, g, frame.tokenColours, l)
    result.lineElements.add w.rows
    result.spanElements.add w.spans
    result.overlayRows.add w.ovs
    result.gutterRows.add w.gutter
    result.glyphCells.add w.glyph
  writeOverviewRuler[R, N](r, layers, frame)

func linesDrawnAlike(a, b: EditorFrameGeometry): bool =
  ## Whether a line drawn under `a` is drawn the same under `b`: what a line's
  ## own elements carry (its height, the gutter's columns), not the scroll.
  a.lineHeight == b.lineHeight and a.gutterPx == b.gutterPx and
    a.glyphPx == b.glyphPx and a.decoPx == b.decoPx and a.foldPx == b.foldPx and
    a.gutterGapPx == b.gutterGapPx and a.foldGlyphText == b.foldGlyphText and
    a.chrome == b.chrome

proc updateEditorFrame*[R, N](r: R; layers: EditorLayers[N];
                              prev: EditorFrame; prevNodes: EditorFrameNodes[N];
                              frame: EditorFrame):
    tuple[nodes: EditorFrameNodes[N]; written: int] =
  ## A later frame of the editor `prev` was drawn into, keyed by line: a line
  ## drawn the same way keeps its elements, a changed or new line is written,
  ## a line no longer drawn is removed (the desktop's keyed renderer, which
  ## writes only what changed). `written` counts the lines written; a frame
  ## whose lines are drawn differently throughout (another line height,
  ## another gutter) is written whole.
  mixin removeChild
  if not linesDrawnAlike(prev.geometry, frame.geometry) or
     prev.tokenColours != frame.tokenColours or
     prevNodes.lineElements.len != prev.lines.len:
    result.nodes = renderEditorFrame[R, N](r, layers, frame)
    result.written = frame.lines.len
    return
  let g = frame.geometry
  writeFrameGeometry[R, N](r, layers, frame)
  writeLayerSizes[R, N](r, layers, g)
  var byLine = initTable[int, int]()
  for i, l in prev.lines: byLine[l.line1] = i
  var kept = newSeq[bool](prev.lines.len)
  for l in frame.lines:
    let i = byLine.getOrDefault(l.line1, -1)
    if i >= 0 and prev.lines[i] == l:
      kept[i] = true
      result.nodes.lineElements.add prevNodes.lineElements[i]
      result.nodes.spanElements.add prevNodes.spanElements[i]
      result.nodes.overlayRows.add prevNodes.overlayRows[i]
      result.nodes.gutterRows.add prevNodes.gutterRows[i]
      result.nodes.glyphCells.add prevNodes.glyphCells[i]
    else:
      let w = writeFrameLine[R, N](r, layers, g, frame.tokenColours, l)
      inc result.written
      result.nodes.lineElements.add w.rows
      result.nodes.spanElements.add w.spans
      result.nodes.overlayRows.add w.ovs
      result.nodes.gutterRows.add w.gutter
      result.nodes.glyphCells.add w.glyph
  for i in 0 ..< prev.lines.len:
    if kept[i]: continue
    for el in prevNodes.lineElements[i]: r.removeChild(layers.linesLayer, el)
    for el in prevNodes.overlayRows[i]: r.removeChild(layers.overlays, el)
    r.removeChild(layers.marginOverlays, prevNodes.gutterRows[i])
    r.removeChild(layers.glyphLayer, prevNodes.glyphCells[i])
  writeOverviewRuler[R, N](r, layers, frame)

# ---------------------------------------------------------------------------
# The second write's pieces: what is placed from measurements
# ---------------------------------------------------------------------------

proc renderOverlayRect*[R, N](r: R; row: N; cls: string;
                              left, width: float): N {.discardable.} =
  ## A measured rectangle (a selection, a bracket match, a range decoration,
  ## a find match, a marker) in a line's overlay row.
  mixin createElement, setAttribute, setStyle, appendChild
  result = r.createElement("div")
  r.setAttribute(result, "class", cls)
  r.setStyle(result, "position", "absolute")
  r.setStyle(result, "left", $left & "px")
  r.setStyle(result, "width", $max(1.0, width) & "px")
  r.setStyle(result, "height", "100%")
  r.appendChild(row, result)

proc renderEditorCarets*[R, N](r: R; layers: EditorLayers[N];
                               carets: openArray[EditorCaret]; lineHeight: int) =
  ## The carets, at their measured x, in the cursors layer.
  mixin createElement, setAttribute, setStyle, appendChild, clearChildren
  r.clearChildren(layers.cursorsLayer)
  for c in carets:
    let el = r.createElement("div")
    r.setAttribute(el, "class",
      if c.primary: "cursor ct-primary-cursor" else: "cursor ct-secondary-cursor")
    r.setStyle(el, "position", "absolute")
    r.setStyle(el, "left", $c.x & "px")
    r.setStyle(el, "top", $c.top & "px")
    r.setStyle(el, "height", $lineHeight & "px")
    r.setStyle(el, "width", "2px")
    r.setAttribute(el, "data-line", $c.line1)
    r.appendChild(layers.cursorsLayer, el)

proc renderEditorScroll*[R, N](r: R; layers: EditorLayers[N];
                               contentHeight, viewportHeight, scrollTop: int) =
  ## The vertical scrollbar for the content's height, and the content's
  ## height on its layer.
  mixin setStyle
  let ch = max(1, contentHeight)
  let vh = viewportHeight
  if ch > vh and vh > 0:
    let sliderH = max(20.0, float(vh) * float(vh) / float(ch))
    let sliderTop = (float(vh) - sliderH) * float(scrollTop) / float(max(1, ch - vh))
    r.setStyle(layers.vbar, "display", "block")
    r.setStyle(layers.vslider, "height", $sliderH & "px")
    r.setStyle(layers.vslider, "top", $sliderTop & "px")
  else:
    r.setStyle(layers.vbar, "display", "none")
  r.setStyle(layers.linesContent, "height", $ch & "px")

proc placeEditorZone*[R, N](r: R; node: N; p: EditorZonePlacement) =
  ## A view zone's node where the frame puts it. Its width is its owner's.
  mixin setStyle
  if p.hidden:
    r.setStyle(node, "display", "none")
    return
  r.setStyle(node, "display", "block")
  r.setStyle(node, "position", "absolute")
  r.setStyle(node, "top", $p.top & "px")
  r.setStyle(node, "height", $p.heightPx & "px")

proc placeEditorZoneMargin*[R, N](r: R; node: N; p: EditorZonePlacement) =
  ## A view zone's margin node, beside the zone.
  mixin setStyle
  r.setStyle(node, "position", "absolute")
  r.setStyle(node, "top", $p.top & "px")
  r.setStyle(node, "height", $p.heightPx & "px")
