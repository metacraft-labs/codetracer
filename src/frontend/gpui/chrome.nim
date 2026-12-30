## chrome.nim — PLAT-37. The colours `codetracer-gpui` paints its window with.
##
## ## Why this module exists at all, and what it is NOT
##
## PLAT-20 through PLAT-23 built a shadow tree and never opened a window, so
## nothing in this front-end had ever needed a colour. The whole of
## `gpui/app/leaves.nim` sets **two** styles, both `display: flex`, and
## `gpui_app.rs`'s `apply_styles_to_div` does not even read that key — so the
## tree this front-end produces, handed to a real renderer, paints
## default-coloured text on a default background. PLAT-37's claim is *"there
## is a window and its pixels are not the pixels of a blank screen"*, plus the
## OCR join, and neither is reachable from a tree with no colours in it.
##
## **This is NOT a design-system alignment claim, and reading it as one would
## be the tier confusion PLAT-37's instrument contract is written against.**
## Alignment with the Electron design is PLAT-35's, measured per question and
## per scenario, and `PLAT35-VG5` (*"the two front-ends open on different
## default layouts"*) and `PLAT35-VG8` (*"the GPUI state pane publishes no text
## role"*) are filed and stay filed. What is here is the minimum a frame needs
## to exist and be legible: a surface, a foreground, a pane fill, and a title
## colour. Four values.
##
## **Where the four values came from, said plainly rather than implied.** They
## are chosen here, in this milestone, and they are not read out of
## `codetracer-design-system` — because that repository publishes no hex for
## any member of `layout_questions.DesignTokenAlphabet` (checked 2026-09-22:
## `grep -rl 'editor.code.foreground' ../codetracer-design-system` is empty,
## and the Electron front-end resolves a token from a rendered CLASS, never
## from a colour, in `src/tests/gui/tools/layout-answers.ts`'s `q7`). Inventing
## a palette and calling it the design system's would be worse than choosing
## one and saying so. When a published mapping exists, this module is where it
## lands and these constants are what it replaces.
##
## ## The one property that IS asserted rather than asserted-by-eye
##
## A chrome whose foreground and background are close together is a window
## that opens, paints, and photographs as a blank screen — the exact failure
## PLAT-37 exists to make impossible, arriving through the palette instead of
## through the renderer. So contrast is COMPUTED, from the WCAG 2.x relative
## luminance definition, and the floor is a constant the suite reads.
##
## https://www.w3.org/TR/WCAG21/#dfn-relative-luminance
## https://www.w3.org/TR/WCAG21/#dfn-contrast-ratio

import std/[strutils, math]

import ../styles/generated/design_tokens
# `FamilyClass` — the face class a text role's DECLARED metric names. The
# window applies the face the answer already publishes rather than declaring
# it a second time; see `fontFamilyForMetric`.
import ../../common/view_vocabulary

type
  ChromeRole* = enum
    ## The closed set of things this front-end paints. Closed on purpose: a
    ## role added here is a role `chromeContrastFloorHolds` must then account
    ## for, which is what stops the palette growing a member nobody looked at.
    crWindowBackground = "window.background"
    crWindowForeground = "window.foreground"
    crPaneBackground = "pane.background"
    crPaneTitleForeground = "pane.title.foreground"
    crTabActiveForeground = "tab.active.foreground"
      ## PLAT-47, PLAT-49. The active tab of a strip: a foreground of its own
      ## (ui/text/primary/headings).
    crTabInactiveForeground = "tab.inactive.foreground"
      ## PLAT-47. Every other tab: the desktop's disabled title tier.
    crTabStripBackground = "tab.strip.background"
      ## PLAT-49. The tab strip's own ground, distinct from the pane body —
      ## the user's direction, 2026-10-01. PLAT-50: the desktop's ground
      ## behind its tabs, ui/surface/primary/default — the window's own, so
      ## two strips side by side run on across the gap between them (the
      ## user, 2026-10-02).
    crTabActiveBackground = "tab.active.background"
      ## PLAT-49. The active tab's own background (ui/surface/primary/
      ## tertiary), so the selected tab is unmistakable.
    crInputBackground = "input.background"
      ## PLAT-49. The omnibar's field: an input box on its own surface
      ## (ui/surface/input/default).
    crFocusOutline = "focus.outline"
      ## PLAT-47. The focused pane's 1px outline: the desktop's selected-panel
      ## stroke (`SELECTED_PANEL_BORDER_COLOR`, ui/border/primary). PLAT-51:
      ## subtler (ui/border/secondary), and the focused pane's tab strip's
      ## ground.
    crMenuBackground = "menu.background"
      ## PLAT-50. An open dropdown's ground — the menu, the omnibar's results,
      ## a right-click menu: the desktop's dropdown surface.
    crMenuBorder = "menu.border"
      ## PLAT-50. Its 1px border (ui/border/primary).
    crFieldBorder = "field.border"
      ## PLAT-50. The omnibox's and the menu button's 1px border, and the
      ## `--dividers=subtle` line (ui/border/secondary).
    crTabFocusedForeground = "tab.focused.foreground"
      ## PLAT-51. An inactive tab on the FOCUSED pane's strip: the disabled
      ## tier reads 2.36:1 / 2.44:1 on the focus colour, under the floor, so
      ## the subdued body tier (ui/text/primary/body-subtle) — still apart
      ## from the active tab's headings and bold. The terminal has no
      ## counterpart: since 2026-11-30 its focused strip keeps the unfocused
      ## strip's colours and only its active tab changes
      ## (`srTabActiveFocused`).

const
  CodeFontPx* = 16
    ## The code font's size, in device pixels, in BOTH front-ends: the
    ## desktop's `data.ui.fontSize` (`frontend/utils.nim:1039`), which it
    ## hands Monaco as `fontSize`, and this front-end's own default
    ## (`leaves.nim`'s `if sizePx != 16` — 16 is the size it does not bother
    ## to set). One number because the two have to agree for a row to hold
    ## the same text.

  MonacoGoldenLineHeightRatio* = when defined(macosx): 1.5 else: 1.35
    ## Monaco's `GOLDEN_LINE_HEIGHT_RATIO`, VERBATIM from the copy this
    ## product ships
    ## (`node_modules/monaco-editor/esm/vs/editor/common/config/fontInfo.js:12`,
    ## `platform.isMacintosh ? 1.5 : 1.35`, commented there "Determined from
    ## empirical observations").
    ##
    ## **IT IS PLATFORM-DEPENDENT, AND THAT IS THE WHOLE POINT.** Parity is
    ## with the Electron front-end ON THE SAME HOST, and the Electron front-end
    ## draws a different row pitch on macOS than on Linux because Monaco does.

func monacoLineHeightPx*(fontSizePx: int; lineHeightOption: int = 0): int =
  ## **Monaco's own line-height rule, transcribed.** The row pitch the desktop
  ## editor draws for a given font size, so this front-end can DERIVE the
  ## pitch the reference uses instead of carrying a copy of one platform's
  ## answer.
  ##
  ## The source is `BareFontInfo._create` in the Monaco this product ships,
  ## `node_modules/monaco-editor/esm/vs/editor/common/config/fontInfo.js:34-45`:
  ##
  ## ```js
  ## if (lineHeight === 0) { lineHeight = GOLDEN_LINE_HEIGHT_RATIO * fontSize; }
  ## else if (lineHeight < MINIMUM_LINE_HEIGHT) { lineHeight = lineHeight * fontSize; }
  ## lineHeight = Math.round(lineHeight);
  ## if (lineHeight < MINIMUM_LINE_HEIGHT) { lineHeight = MINIMUM_LINE_HEIGHT; }
  ## ```
  ##
  ## `lineHeightOption` is Monaco's `editor.lineHeight`, and the desktop
  ## leaves it at its default: `editor.nim`'s `createMonacoEditor` call passes
  ## `fontSize` and `fontFamily` and NO `lineHeight`, so the option is
  ## `EDITOR_FONT_DEFAULTS.lineHeight`, which is 0
  ## (`editorOptions.js:2917`) — the automatic branch. The other two branches
  ## are transcribed anyway, because a rule with its cases missing is a rule
  ## that silently stops being Monaco's the day somebody sets the option.
  ##
  ## The editor zoom multiplier is deliberately NOT here: this front-end has
  ## no zoom control, so transcribing `EditorZoom.getZoomLevel()` would be
  ## inventing a second answer for a level that is always 0.
  const MinimumLineHeightPx = 8  ## Monaco's `MINIMUM_LINE_HEIGHT`.
  var h: float
  if lineHeightOption == 0:
    h = MonacoGoldenLineHeightRatio * float(fontSizePx)
  elif lineHeightOption < MinimumLineHeightPx:
    # "Values too small to be line heights in pixels are in ems."
    h = float(lineHeightOption) * float(fontSizePx)
  else:
    h = float(lineHeightOption)
  result = int(round(h))
  if result < MinimumLineHeightPx:
    result = MinimumLineHeightPx

const
  WindowChrome*: array[ChromeRole, string] = [
    # PLAT-50 (the user, 2026-10-02: "design tokens only; TUI and GPUI"): the
    # window's own four colours were chosen here (PLAT-37's #12161c /
    # #e6edf3 / #1b222c / #7ee3c8, said so above) and are now the DESKTOP'S,
    # measured on the real app (`plat50-desktop-capture.spec.ts`): the ground
    # behind and between its panes — its body, its caption bar, its
    # splitters — is ui/surface/primary/default (#1b1b1b); a pane is
    # ui/surface/base/panel (#282828); body text and headings their text
    # tiers.
    DesignTokenHex[dtColorsUiSurfacePrimaryDefault][dmDark],
    DesignTokenHex[dtColorsUiTextPrimaryBody][dmDark],
    DesignTokenHex[dtColorsUiSurfaceBasePanel][dmDark],
    DesignTokenHex[dtColorsUiTextPrimaryHeadings][dmDark],
    # PLAT-47: the tab strip and the focus outline are the DESKTOP'S, read
    # from the design system the desktop's stylesheets are generated from
    # (Dark), not chosen here — see `components/golden_layout.styl`.
    DesignTokenHex[dtColorsUiTextPrimaryHeadings][dmDark],
    DesignTokenHex[dtColorsUiTextPrimaryDisabled][dmDark],
    # PLAT-50: the strip's ground is the desktop's ground behind its tabs —
    # ui/surface/primary/default, the window's own (PLAT-49 had it on card,
    # because raised was indistinguishable from the old #12161c). The active
    # tab keeps its own background (PLAT-49).
    DesignTokenHex[dtColorsUiSurfacePrimaryDefault][dmDark],
    DesignTokenHex[dtColorsUiSurfacePrimaryTertiary][dmDark],
    DesignTokenHex[dtColorsUiSurfaceInputDefault][dmDark],
    # PLAT-51 (Native-Front-End-Parity.md §2): the focus colour SUBTLER — one
    # step closer to the ground on the border ramp, ui/border/secondary
    # (the terminal's `srBorderFocused`); the focused pane's tab strip takes
    # it as its ground too.
    DesignTokenHex[dtColorsUiBorderSecondary][dmDark],
    # PLAT-50: the desktop's dropdown surface (`dropdown-surface-chrome()`)
    # and its border, and the field / menu button border.
    DesignTokenHex[dtColorsUiSurfacePrimaryDefault][dmDark],
    DesignTokenHex[dtColorsUiBorderPrimary][dmDark],
    DesignTokenHex[dtColorsUiBorderSecondary][dmDark],
    DesignTokenHex[dtColorsUiTextPrimaryBodySubtle][dmDark],
  ]

  FocusOutlinePx* = 1
    ## The focused pane's outline width, in device pixels — the desktop's
    ## `SELECTED_PANEL_BORDER` (0.0625rem, measured 1px). Every pane carries
    ## an outline this wide so focus moving never moves a pane's content;
    ## an unfocused pane's is the window's own background, i.e. invisible.

  MinimumContrastRatio* = 4.5
    ## WCAG 2.x AA for body text. It is a FLOOR on a computed quantity and not
    ## a description of the values above: raising it is how a future palette is
    ## held to the same standard, and lowering it would be the silent repair
    ## §36a names.
    ##
    ## HISTORY: introduced 2026-09-22 at 4.5. It has never been lowered.

  WindowFontFamily* = "Space Grotesk"
    ## **SINCE 2026-10-17 THE DESIGN SYSTEM'S FACE, ON EVERY PLATFORM**, as in
    ## the Electron front-end (`styles/components/font_family.styl`): the
    ## files are registered by `design_fonts.registerDesignFonts` before
    ## launch. Before that this was the platform's sans, per platform, for
    ## the reason below — which still holds for any family the text system
    ## does not have: name a family it can resolve, or text falls back to a
    ## face with no bold.
    ##
    ## The window's text face, named rather than left to GPUI's default
    ## (`.SystemUIFont`). Measured 2026-09-29 on the window lane: with the
    ## default alias the text rendered in the fallback sans's Book face and a
    ## `font-weight: bold` tab drew exactly as heavy as a regular one — the
    ## alias resolved no bold face — so the active tab was bold in the plan
    ## and not on screen. Naming the family lets the text system find its
    ## Bold. DejaVu Sans is what that fallback already was on that host, so
    ## no metric moved there.
    ##
    ## **IT IS PER PLATFORM SINCE 2026-10-02, AND THE SINGLE VALUE WAS A
    ## SILENT NO-OP ON macOS.** The family is resolved by the platform's own
    ## text system — `MacTextSystem` on macOS, `CosmicTextSystem` on Linux —
    ## and only the second consults fontconfig. The dev shell exports
    ## `FONTCONFIG_FILE=…/fonts.conf`, which is where DejaVu comes from and
    ## which Core Text never reads; `ls /System/Library/Fonts` on
    ## aarch64-darwin / macOS 15 answers `Courier.ttc`, `Menlo.ttc`,
    ## `SFNSMono.ttf` and no DejaVu at all. So a name no font has, and a
    ## fallback to whatever the text system picks — which is how a
    ## `font-family` that is set, drawn and asserted still produced the
    ## proportional default the 2026-10-02 reviews reported.
    ##
    ## `Helvetica Neue` and `Menlo` are chosen because they have shipped in
    ## `/System/Library/Fonts` since OS X 10.6 and are addressable by exactly
    ## these names; `.SystemUIFont` and `SF Mono` are not reliably resolvable
    ## by name, which is the defect this constant exists against.

  MonoFontFamily* = "Space Mono"
    ## Space Mono since 2026-10-17, as the Electron front-end sets code and
    ## program data (registered by `design_fonts`). Previously Menlo / DejaVu
    ## Sans Mono:
    ##
    ## **The face the editor, the gutter and the inline values are set in.**
    ##
    ## PLAT-35, 2026-10-02, and it is a correction of a sentence this tree
    ## carried rather than a new choice. `app/leaves.nim`'s `GutterGap` said
    ## *"the face drawn is the window's proportional default (the shim does
    ## not draw `font-family`, so `gpuiMetricFor`'s mono is declared rather
    ## than applied — `PLAT35-VG1`)"*. The second clause is FALSE and was
    ## measured false: `gpui_app.rs`'s `apply_styles_to_div` reads
    ## `"font-family" | "font_family"` into `styles.font_family` and calls
    ## `el.font_family(...)` on it. Nothing was applying the declared face
    ## because nothing was setting the key.
    ##
    ## The first macOS capture of this front-end's own scene is what made the
    ## consequence visible rather than arguable. Three of the six review
    ## readings on 2026-10-02 reported it, and one of them named the
    ## mechanism exactly: *"code is set in a proportional sans, not monospace
    ## (`total = add(total, i)` glyph widths vary); columns do not line up"*,
    ## and *"the `▶` on line 6 displaces the `6` rightward, so numbers 2/6/10
    ## each sit at a different x"*. The gutter's lanes are fixed-WIDTH in
    ## characters (`gutterText` is
    ## `<pointer><mark><lane gap><right-aligned number><gap>` since 2026-10-03
    ## — `<padding><pointer><mark><number><gap>` before that, which is
    ## `PLAT35-F14`; every lane is still one glyph), which aligns the numbers
    ## in a monospaced face and in no other.
    ##
    ## Each value is `WindowFontFamily`'s own monospace sibling on its
    ## platform, so the two faces come from one family and a host that has
    ## one has the other — and the per-platform split is not cosmetic: the
    ## first attempt at this fix set one name for both platforms and
    ## **re-captured six byte-identical frames**, which is the measurement
    ## that found it. See `WindowFontFamily`.
    ## The brief's third design goal is the requirement being met:
    ## *"monospace for code, gutter and inline values; proportional for pane
    ## titles and variable names"* — which is also `gpuiMetricFor`'s table,
    ## already written and until now unapplied.
    ##
    ## **THE FALSE SENTENCE IS NOW CORRECTED IN `app/leaves.nim`, 2026-10-03,
    ## AND THE COUNT THIS PARAGRAPH CARRIED WAS WRONG — AS WAS THE FIRST
    ## CORRECTION OF IT.** It said that `run-plat20-mutations.py`,
    ## `run-plat21-mutations.py`, `run-plat22-mutations.py` and
    ## `run-plat35-visual-mutations.py` each digest `app/leaves.nim`
    ## byte-for-byte into a `*-control.sha256`, so editing the comment moved
    ## FOUR digests. A first correction read only the harnesses under
    ## `src/frontend/gpui/tests/` and said THREE. Measured at review on
    ## 2026-10-03 against `c05d8443a`, by parsing EVERY `*-control.sha256` in
    ## the tree: it is **SIX** — plat20, plat22, plat35-visual, and also
    ## `run-plat42-surface-mutations.py`, `run-plat47-parity-mutations.py`
    ## and `run-plat49-chrome-mutations.py`, which live under
    ## `src/frontend/tui/tests/` and hold `leaves.nim` as a subject across the
    ## medium boundary. The exclusion every draft got right stands:
    ## `run-plat21-mutations.py`'s subjects are `gpui_binding`, `fact_reader`,
    ## `pane_views`, `gpui_gaps`, `mappings`, `surfaces` and
    ## `terminal_binding`, and `leaves.nim` is not among them.
    ##
    ## `leaves.nim`'s own `GutterGap` header carries the full table and, for
    ## each of the six, THE RE-GRADE THAT WAS ATTEMPTED AND WHAT IT ANSWERED.
    ## One of them — plat20 — grades on this host (14 of 14 KILLED) and its
    ## digest IS re-recorded; the other five refuse for reasons named there.
    ##
    ## **EDITING *THIS* FILE MOVES THREE**, measured the same way —
    ## `run-plat37-window-mutations.py`, `run-plat47-parity-mutations.py` and
    ## `run-plat49-chrome-mutations.py` — and all three were GREEN at the
    ## parent commit, so all three were RUN rather than reasoned about:
    ##
    ##   * `plat37-window` REFUSES — *"an arm in this selection is graded
    ##     against the LIVE corpus and `build/plat37/manifest.json` is not
    ##     here"*. That manifest comes from the WINDOWED capture lane
    ##     (`ci/test/plat37-window-frame.sh`), which is Wayland-only and is
    ##     TCC-refused on aarch64-darwin — the measurement this module's own
    ##     header and `ci/test/plat35-gpui-capture.sh` both already carry.
    ##   * `plat47-parity` and `plat49-chrome` answer *"REFUSING TO RUN:
    ##     `REPLAY_SERVER_BIN` is not exported"*. Their needle scans pass with
    ##     `0 problems`; only the environment is missing.
    ##
    ## None of those three is re-recorded here, because none could be
    ## re-graded here, and recording a digest without a re-grade is
    ## `Verification-Harness-Traps` §39.

  EditorLinePx* = monacoLineHeightPx(CodeFontPx)
    ## One editor line: the row pitch the desktop's Monaco computes for
    ## `CodeFontPx`, DERIVED rather than copied — 24 px on macOS, 22 px
    ## elsewhere. The window's row pitch (`window_geometry.GpuiEditorRowPx`)
    ## and the row's drawn `line-height` (`leaves.renderEditorRow`) are this
    ## one number.
    ##
    ## ## Why this is a derivation and not the constant it replaced
    ##
    ## It WAS the literal `22` from 2026-10-17 until this change, recorded as
    ## "the desktop's Monaco `lineHeight`, measured on the Electron
    ## front-end". 22 is `round(1.35 * 16)` — Monaco's **Linux** answer. On
    ## macOS Monaco answers `round(1.5 * 16)` = 24, and the PLAT-37 parity
    ## lane measured exactly that gap: against codetracer 596cb6e50 on
    ## aarch64-darwin the OCR-free pitch instrument read GPUI 22.0-22.5 points
    ## against Electron 23.5-24.5 across six scenario frames, with the Electron
    ## side at 24.0 or 24.5 in four of the five that hold an editor
    ## (PARITY-S5). A literal cannot be right on both platforms; the rule can.
  EditorPadSidePx* = 0
    ## The editor reaches its pane's left and right edges (the desktop's
    ## Monaco fills its panel).
  ChromeGapPx* = 4
    ## The gap between two panes: the desktop's GoldenLayout splitter
    ## (`.lm_splitter` 4px, measured on the Electron front-end's computed
    ## styles, 2026-10-17). 8 px until then.
  WindowEdgePx* = 4
    ## The window's own side padding around the arrangement: the desktop's
    ## layout root sits 4 px in from either edge, directly under the caption
    ## bar and directly above the status bar (`#ROOT` / `.lm_root`, measured
    ## 2026-10-17). Until then the window was padded `ChromePaddingPx` on
    ## every side.
  ChromePaddingPx* = 12
    ## A pane's own inner padding, in device pixels. Here rather than in
    ## `main.nim` because the leaves' hit-tests subtract exactly this, and two
    ## spellings of one number is §30.

func hexChannel(hex: string; index: int): float =
  ## One 8-bit channel of `#rrggbb`, as 0.0 .. 1.0.
  ##
  ## `func`, and it raises `ValueError` on a malformed string rather than
  ## defaulting to zero: a palette entry that is not a colour must fail where
  ## it is written, not paint black and look like a rendering defect.
  let body = if hex.len > 0 and hex[0] == '#': hex[1 .. ^1] else: hex
  if body.len != 6:
    raise newException(ValueError, "not a #rrggbb colour: '" & hex & "'")
  float(parseHexInt(body[index * 2 .. index * 2 + 1])) / 255.0

func relativeLuminance*(hex: string): float =
  ## WCAG 2.x relative luminance of an sRGB colour.
  var linear: array[3, float]
  for i in 0 .. 2:
    let c = hexChannel(hex, i)
    linear[i] =
      if c <= 0.04045: c / 12.92
      else: pow((c + 0.055) / 1.055, 2.4)
  0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]

func contrastRatio*(a, b: string): float =
  ## The WCAG contrast ratio between two colours, in 1.0 .. 21.0. Symmetric,
  ## which is why the lighter of the two is chosen rather than assumed.
  let (la, lb) = (relativeLuminance(a), relativeLuminance(b))
  let (lighter, darker) = if la >= lb: (la, lb) else: (lb, la)
  (lighter + 0.05) / (darker + 0.05)

func chromeOf*(role: ChromeRole): string =
  WindowChrome[role]

func fontFamilyFor*(family: FamilyClass): string =
  ## The window's face for a declared family class. An exhaustive `case`, so
  ## a third class does not compile until it has a face.
  case family
  of fcMono: MonoFontFamily
  of fcProportional: WindowFontFamily

func fontFamilyForMetric*(metric: string): string =
  ## The face a DECLARED text metric names, or "" when it names none.
  ##
  ## **THE APPLIED FACE IS DERIVED FROM THE ANSWERED ONE, which is the whole
  ## point of parsing a string here instead of taking a `TextRole`.**
  ## `metric` is what `leaves.gpuiMetricFor` stamped on the element and what
  ## the tier-3 `text-metrics-per-role` question compares against the
  ## Electron front-end's `getComputedStyle` reading. Deriving the face from
  ## it makes *the face the gate compares* and *the face the renderer draws*
  ## one fact, so they cannot drift apart; a second `case` over `TextRole`
  ## here would be two spellings of one declaration
  ## (`Verification-Harness-Traps` §30), and the failure mode of that drift
  ## is a front-end that ANSWERS `mono` and DRAWS proportional — exactly the
  ## state measured on 2026-10-02.
  ##
  ## "" rather than a default face for an unparseable metric: an element with
  ## no declared metric keeps the window's inherited face, and an element
  ## whose metric this build cannot read must not be silently restyled.
  if metric.len == 0:
    return ""
  let face = metric.split('/')[0]
  for family in FamilyClass:
    if $family == face:
      return fontFamilyFor(family)
  ""

func paneWidthPx*(viewportWidth, paneCount: int): int =
  ## How wide one pane is when `paneCount` of them tile the window's width.
  ##
  ## Derived rather than declared, because the number that matters is the one
  ## the renderer receives: `gpui_app.rs`'s `apply_styles_to_div` accepts
  ## `100%` / `full` or a pixel value and NOTHING ELSE — no `50%`, no `1fr` —
  ## so a front-end that wants two panes side by side has to do this division
  ## itself. Returns at least 1 so a degenerate viewport produces a visible
  ## sliver rather than a zero-width div the renderer silently drops.
  if paneCount <= 0:
    return max(1, viewportWidth - 2 * WindowEdgePx)
  let usable = viewportWidth - 2 * WindowEdgePx - (paneCount - 1) * ChromeGapPx
  max(1, usable div paneCount)

func tabStyle*(active: bool; focused = false): seq[(string, string)] =
  ## PLAT-47 deliverable 8, revisited by PLAT-49's finding 4 (the user,
  ## 2026-10-01, over PLAT-47's "follow the desktop's single #282828"): how
  ## one tab of a strip is styled. Shaped by colour and weight alone — no
  ## brackets, no rule — but the SELECTED tab has a background AND a
  ## foreground of its own, bold; every other tab sits on the strip's own
  ## ground (`stripStyle`) in the disabled tier. The window's chrome applies
  ## exactly this list (`main.paintWindowChrome`).
  ##
  ## PLAT-51: on the FOCUSED pane's strip the other tabs sit on the focus
  ## colour (the strip's ground there), in `crTabFocusedForeground` (the
  ## disabled tier is under the contrast floor there). PLAT-68: the ACTIVE
  ## tab there is lifted off the focus colour onto the window's ground
  ## (`crTabStripBackground`, ui/surface/primary/default — the terminal's
  ## `srTabActiveFocused`), keeping its foreground and weight: on one ground
  ## the selected and the unselected tabs could not be told apart.
  if active:
    @[("color", chromeOf(crTabActiveForeground)), ("font-weight", "bold"),
      ("background-color",
       chromeOf(if focused: crTabStripBackground else: crTabActiveBackground))]
  else:
    @[("color", chromeOf(if focused: crTabFocusedForeground
                         else: crTabInactiveForeground))]

func stripStyle*(focused = false): seq[(string, string)] =
  ## PLAT-49: a tab strip's own ground, distinct from the pane body under it.
  ## PLAT-51 (Native-Front-End-Parity.md §2): the FOCUSED pane's strip takes
  ## the focus colour (`crFocusOutline`) as its ground.
  @[("background-color",
     chromeOf(if focused: crFocusOutline else: crTabStripBackground))]

func paneOutlineStyle*(focused: bool): seq[(string, string)] =
  ## PLAT-47 deliverable 9, GPUI's half: every pane box's 1px BORDER — the
  ## desktop's selected-panel colour around the focused pane, the window's
  ## own background (invisible) around the rest. The same width around every
  ## pane, so focus moving never moves content, and closed on all four sides
  ## by construction: the border belongs to the pane's own box, around its
  ## tab strip and its body together, as the desktop's does.
  ##
  ## A BORDER since isonim-gpui's shim draws `border-*` (part B's B2). Until
  ## then the shim drew fills and padding only, and this was a frame: a fill
  ## one pixel wider than the pane, padded by `FocusOutlinePx`.
  @[("border-width", $FocusOutlinePx & "px"),
    ("border-color",
     chromeOf(if focused: crFocusOutline else: crWindowBackground))]
