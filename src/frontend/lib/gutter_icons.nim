## SVG icon geometry for CodeTracer's editor gutters (SharedEditor, Monaco,
## and the Gallery stories; C and JS compatible).
##
## Every glyph sits on a `16×16` grid (`viewBox="0 0 16 16"`) and is copied
## from the Figma design system, page "Gutter": debug marks + current-line
## arrow from frame "Gutter NEW glyph components", problem icons from
## "3 · Problems New".

import std/strutils
import ../viewmodel/viewmodels/editor_chrome_settings

type
  DebugGlyphKind* = enum
    dgkNone = "none"
    dgkBreakpoint = "breakpoint"
    dgkBreakpointConditional = "breakpoint-conditional"
    dgkBreakpointDisabled = "breakpoint-disabled"
    dgkTracepoint = "tracepoint"
    dgkBreakpointTracepoint = "breakpoint-tracepoint"

func classifyDebugGlyph*(classes: openArray[string]): DebugGlyphKind =
  ## Derive the single highest-priority debug glyph kind from Monaco /
  ## SharedEditor glyph-margin class names.
  var hasBp = false
  var hasCond = false
  var hasDisabled = false
  var hasTp = false
  var hasBpTp = false
  for c in classes:
    for tok in c.splitWhitespace:
      case tok
      of "gutter-glyph-breakpoint-tracepoint": hasBpTp = true
      of "gutter-glyph-breakpoint-disabled": hasDisabled = true
      of "gutter-glyph-conditional": hasCond = true
      of "gutter-glyph-breakpoint": hasBp = true
      of "gutter-glyph-tracepoint": hasTp = true
      else: discard
  if hasBpTp or (hasBp and hasTp): dgkBreakpointTracepoint
  elif hasDisabled: dgkBreakpointDisabled
  elif hasCond: dgkBreakpointConditional
  elif hasBp: dgkBreakpoint
  elif hasTp: dgkTracepoint
  else: dgkNone

func debugGlyphSvg*(kind: DebugGlyphKind; execActive: bool; dark: bool;
                    nested = true; sizePx = 16): string =
  ## `16×16` SVG for a debug gutter glyph, optionally with the yellow
  ## current-line arrow nested inside the mark. Drawn from the Figma design
  ## system, page "Gutter", frame "Gutter NEW glyph components"
  ## (`gutter/debug-mark`, Kind × Current line × Theme): shapes, sizes and
  ## colours below are Figma's own, on the same 16×16 grid. Arrows are plain
  ## triangles with no outline.
  let sz = $sizePx
  let bpRed = if dark: "#E5484D" else: "#DC2626"
  let bpCondFillOpacity = if dark: "0.14" else: "0.08"
  let bpCondActiveCore = if dark: "#261718" else: "#FAF9F7"
  let tpIndigo = if dark: "#6366F1" else: "#4F46E5"
  let bpTpActiveCore = if dark: "#24224A" else: "#F4F3FF"
  let disFill = if dark: "#94A3B8" else: "#78716C"
  let disFillOpacity = if dark: "0.16" else: "0.12"
  let disStroke = if dark: "#A0A0A7" else: "#78716C"
  let disActiveStroke = if dark: "#ECECEC" else: "#78716C"

  # Current-line arrow colours (Figma): plain + on a disabled mark use the
  # theme's own yellow; on a solid red/indigo mark it is always bright yellow;
  # on a hollow conditional / BP+TP mark light theme uses amber.
  let arrowPlain = if dark: "#FACC15" else: "#CA8A04"
  let arrowOnSolid = "#FACC15"
  let arrowOnHollow = if dark: "#FACC15" else: "#D97706"

  proc arrow(d, col: string): string =
    "<path d='" & d & "' fill='" & col & "'/>"

  # Resting marks (no current-line arrow). Shared by nested and lane layouts.
  proc resting(k: DebugGlyphKind): string =
    case k
    of dgkNone: ""
    of dgkBreakpoint:
      "<circle cx='8' cy='8' r='5.1' fill='" & bpRed & "'/>"
    of dgkBreakpointConditional:
      "<circle cx='8' cy='8' r='4.7' fill='" & bpRed & "' fill-opacity='" & bpCondFillOpacity &
        "' stroke='" & bpRed & "' stroke-width='2'/>"
    of dgkBreakpointDisabled:
      # Dashed ring: four arcs around a faint disc.
      "<circle cx='8' cy='8' r='4.7' fill='" & disFill & "' fill-opacity='" & disFillOpacity & "'/>" &
        "<path d='M12.3434 6.20088C12.5732 6.75505 12.7 7.36271 12.7 7.99999C12.7 8.63727 12.5732 9.24492 12.3434 9.79909M9.79915 3.65663C9.24499 3.42682 8.63733 3.29999 8.00005 3.29999C7.36277 3.29999 6.75511 3.42682 6.20095 3.65663M3.65669 6.20088C3.42688 6.75505 3.30005 7.36271 3.30005 7.99999C3.30005 8.63727 3.42688 9.24492 3.65669 9.79909M6.20095 12.3433C6.75511 12.5732 7.36277 12.7 8.00005 12.7C8.63733 12.7 9.24499 12.5732 9.79915 12.3433' fill='none' stroke='" &
        disStroke & "' stroke-width='1.7' stroke-linecap='round'/>"
    of dgkTracepoint:
      "<path d='M8 2.1 L13.9 8 L8 13.9 L2.1 8 Z' fill='" & tpIndigo &
        "' stroke='" & tpIndigo & "' stroke-width='0.4' stroke-linejoin='round'/>"
    of dgkBreakpointTracepoint:
      "<path d='M8 1.3 L14.7 8 L8 14.7 L1.3 8 Z' fill='none' stroke='" & tpIndigo &
        "' stroke-width='1.6' stroke-linejoin='round'/>" &
        "<circle cx='8' cy='8' r='3.6' fill='" & bpRed & "'/>"

  var body = ""
  if not nested or not execActive:
    if kind == dgkNone:
      return ""
    body = resting(kind)
  else:
    case kind
    of dgkNone:
      body = arrow("M5.2 3.5 L12.4 8 L5.2 12.5 Z", arrowPlain)
    of dgkBreakpoint:
      body = "<circle cx='8' cy='8' r='6.7' fill='" & bpRed & "'/>" &
        arrow("M5.95 4 L11.95 8 L5.95 12 Z", arrowOnSolid)
    of dgkBreakpointConditional:
      body = "<circle cx='8' cy='8' r='6.4' fill='" & bpCondActiveCore &
        "' stroke='" & bpRed & "' stroke-width='1.75'/>" &
        arrow("M5.85 4 L11.85 8 L5.85 12 Z", arrowOnHollow)
    of dgkBreakpointDisabled:
      # Larger dashed ring (eight arcs), no fill.
      body = "<path d='M14.2782 6.75097C14.3581 7.15494 14.4 7.57258 14.4 8.00001C14.4 8.42743 14.3581 8.84507 14.2782 9.24904M13.322 4.44407C12.8547 3.74614 12.2538 3.14524 11.5559 2.67799M9.24901 1.72182C8.84504 1.64191 8.4274 1.60001 7.99998 1.60001C7.57255 1.60001 7.15491 1.64191 6.75094 1.72182M4.44404 2.67799C3.74611 3.14524 3.14521 3.74614 2.67796 4.44407M1.72179 6.75097C1.64188 7.15494 1.59998 7.57258 1.59998 8.00001C1.59998 8.42743 1.64188 8.84507 1.72179 9.24904M2.67796 11.5559C3.14521 12.2539 3.74611 12.8548 4.44404 13.322M6.75094 14.2782C7.15491 14.3581 7.57255 14.4 7.99998 14.4C8.4274 14.4 8.84504 14.3581 9.24901 14.2782M11.5559 13.322C12.2538 12.8548 12.8547 12.2539 13.322 11.5559' fill='none' stroke='" &
        disActiveStroke & "' stroke-width='1.6' stroke-linecap='round'/>" &
        arrow("M5.85 4 L11.85 8 L5.85 12 Z", arrowPlain)
    of dgkTracepoint:
      body = "<path d='M8 0.8 L15.2 8 L8 15.2 L0.8 8 Z' fill='" & tpIndigo &
        "' stroke='" & tpIndigo & "' stroke-width='0.35' stroke-linejoin='round'/>" &
        arrow("M5.8 4 L11.8 8 L5.8 12 Z", arrowOnSolid)
    of dgkBreakpointTracepoint:
      body = "<path d='M8 0.7 L15.3 8 L8 15.3 L0.7 8 Z' fill='" & bpTpActiveCore &
        "' stroke='" & tpIndigo & "' stroke-width='1.4' stroke-linejoin='round'/>" &
        "<circle cx='8' cy='8' r='5' fill='none' stroke='" & bpRed & "' stroke-width='1.45'/>" &
        arrow("M6.2 5 L11.2 8 L6.2 11 Z", arrowOnHollow)

  "<svg xmlns='http://www.w3.org/2000/svg' class='ct-gutter-svg' viewBox='0 0 16 16' width='" & sz & "' height='" & sz &
    "' shape-rendering='geometricPrecision' aria-hidden='true'>" & body & "</svg>"

func diagnosticIconSvg*(kind: GutterDiagnosticKind; dark: bool; sizePx = 13): string =
  ## Problem icon (error, warning, info/hint, quick fix), shown at 13px, for the
  ## IDE-Full gutter lane. Drawn from the Figma design system, page "Gutter",
  ## frame "3 · Problems New" (gutt-*-icon-dark / -light, quick-fix-gutt-*):
  ## the shapes below are Figma's own paths, placed on the same 16×16 grid.
  if kind == gdkNone:
    return ""
  let sz = $sizePx
  let body =
    case kind
    of gdkNone: ""
    of gdkError:
      # Red circle (14px, 1px inset) with a thin light cross.
      let bg = if dark: "#EF4444" else: "#DC2626"
      "<circle cx='8' cy='8' r='7' fill='" & bg & "'/>" &
      "<path d='M11 5 L5 11 M5 5 L11 11' fill='none' stroke='#DDDDDD' stroke-width='1' stroke-linejoin='round'/>"
    of gdkWarning:
      # Rounded triangle (16×14, 0.8px down) with a tapered "!".
      let bg = if dark: "#FDBA74" else: "#EA580C"
      let fg = if dark: "#242424" else: "#F3F3F3"
      "<g transform='translate(0 0.8)'>" &
      "<path d='M9.09589 0.586157C8.99256 0.409675 8.83557 0.261568 8.64221 0.158146C8.44885 0.0547241 8.22662 0 8 0C7.77338 0 7.55115 0.0547241 7.35779 0.158146C7.16443 0.261568 7.00744 0.409675 6.90411 0.586157L0.131722 12.4377C0.0372653 12.6018 -0.00770579 12.7842 0.00107906 12.9677C0.00986391 13.1512 0.0721131 13.3297 0.181915 13.4862C0.291717 13.6427 0.445426 13.7721 0.628445 13.862C0.811464 13.9519 1.01772 13.9994 1.22762 14H14.7724C14.9823 13.9994 15.1885 13.9519 15.3716 13.862C15.5546 13.7721 15.7083 13.6427 15.8181 13.4862C15.9279 13.3297 15.9901 13.1512 15.9989 12.9677C16.0077 12.7842 15.9627 12.6018 15.8683 12.4377L9.09589 0.586157Z' fill='" & bg & "'/>" &
      "<path d='M8.8 5.4C8.8 4.95817 8.44183 4.6 8 4.6C7.55817 4.6 7.2 4.95817 7.2 5.4L7.6 9C7.6 9 7.55817 9.4 8 9.4C8.44183 9.4 8.4 9 8.4 9L8.8 5.4ZM7.9998 11.8C8.44163 11.8 8.7998 11.4418 8.7998 11C8.7998 10.5581 8.44163 10.2 7.9998 10.2C7.55798 10.2 7.1998 10.5581 7.1998 11C7.1998 11.4418 7.55798 11.8 7.9998 11.8Z' fill-rule='evenodd' clip-rule='evenodd' fill='" & fg & "'/>" &
      "</g>"
    of gdkInfo, gdkHint:
      # Blue circle (14px, 1px inset) with a serif "i".
      let bg = if dark: "#93C5FD" else: "#2563EB"
      let fg = if dark: "#242424" else: "#F3F3F3"
      "<circle cx='8' cy='8' r='7' fill='" & bg & "'/>" &
      "<path transform='translate(6 4)' d='M2 3C2.27614 3 2.5 3.22386 2.5 3.5V6.5H4V7.5H0V6.5H1.5V4H0V3H2ZM2 0C2.55228 0 3 0.44772 3 1C3 1.55228 2.55228 2 2 2C1.44772 2 1 1.55228 1 1C1 0.44772 1.44772 0 2 0Z' fill='" & fg & "'/>"
    of gdkQuickFix:
      # Lightbulb outline, 1.5px stroke, no fill.
      let col = if dark: "#FCD34D" else: "#F59E0B"
      "<g transform='translate(2.4154 0.25)' fill='none' stroke='" & col & "' stroke-width='1.5'>" &
      "<path d='M10.4191 5.61798C10.425 4.75502 10.1999 3.90619 9.76704 3.15962C9.33418 2.41305 8.70937 1.79595 7.95748 1.37238C7.2056 0.948821 6.35404 0.734234 5.49122 0.750902C4.6284 0.76757 3.78576 1.01489 3.0508 1.46717C2.31583 1.91946 1.71532 2.56023 1.31162 3.32296C0.907915 4.0857 0.715729 4.94259 0.755013 5.80468C0.794297 6.66676 1.06362 7.50262 1.53502 8.22548C2.00642 8.94833 2.66272 9.53183 3.43577 9.9154V11.5269C3.43577 11.6694 3.49237 11.806 3.59311 11.9068C3.69385 12.0075 3.83048 12.0641 3.97295 12.0641H7.19601C7.33848 12.0641 7.47512 12.0075 7.57586 11.9068C7.6766 11.806 7.73319 11.6694 7.73319 11.5269V9.9154C8.53625 9.51975 9.21305 8.90797 9.68752 8.14881C10.162 7.38965 10.4153 6.51321 10.4191 5.61798Z' stroke-linecap='round'/>" &
      "<path d='M3.43581 14.7499H7.73322' stroke-linejoin='round'/>" &
      "</g>"
  "<svg xmlns='http://www.w3.org/2000/svg' class='ct-gutter-diag-svg' viewBox='0 0 16 16' width='" & sz & "' height='" & sz &
    "' shape-rendering='geometricPrecision' aria-hidden='true'>" & body & "</svg>"

func vcsDeletedTriangleSvg*(dark: bool): string =
  ## Crisp `5×6` bottom-anchored right-pointing red triangle for VCS deleted lines.
  let col = if dark: "#F85149" else: "#DC2626"
  "<svg xmlns='http://www.w3.org/2000/svg' class='ct-vcs-del-tri' viewBox='0 0 6 7' width='5' height='6' " &
    "shape-rendering='geometricPrecision' aria-hidden='true'>" &
    "<path d='M0.5 0.5 L5.5 3.5 L0.5 6.5 Z' fill='" & col & "'/></svg>"

func parseDiagnosticKind*(word: string): GutterDiagnosticKind =
  case word.strip.toLowerAscii
  of "error": gdkError
  of "warning", "warn": gdkWarning
  of "info": gdkInfo
  of "hint": gdkHint
  of "quick-fix", "quickfix", "lightbulb", "fix": gdkQuickFix
  else: gdkNone

func svgToCssDataUri*(svg: string): string =
  ## Encode an inline SVG string into a CSS `url("data:image/svg+xml,...")`
  ## literal with zero external dependencies (C and JS compile-time safe).
  var enc = newStringOfCap(svg.len + 64)
  for ch in svg:
    case ch
    of '%': enc.add "%25"
    of '#': enc.add "%23"
    of '<': enc.add "%3C"
    of '>': enc.add "%3E"
    of '"': enc.add "%27"
    of ' ': enc.add "%20"
    else: enc.add ch
  "url(\"data:image/svg+xml," & enc & "\")"

func monacoNestedGlyphCss*(): string =
  ## Generate CSS rules for Monaco `.cgmr:before` debug/execution SVG glyphs
  ## directly from `debugGlyphSvg` across ALL 4 styles (`rail`, `nested`,
  ## `ide-full`, `compact`) and both Dark (`.vs-dark`) and Light (`.vs`) themes,
  ## guaranteeing 1:1 pixel parity with `SharedEditor`.
  const allStylesSel =
    ":is([data-ct-gutter-style=\"rail\"],[data-ct-gutter-style=\"nested\"],[data-ct-gutter-style=\"ide-full\"],[data-ct-gutter-style=\"compact\"])"
  const nestedSel =
    ":is([data-ct-gutter-style=\"nested\"],[data-ct-gutter-style=\"ide-full\"],[data-ct-gutter-style=\"compact\"])"
  result = """
.monaco-editor:not(.ct-shared-editor)""" & allStylesSel & """ .cgmr:not(.ct-svg-glyph) {
  display: flex !important;
  align-items: center;
  justify-content: center;
  background-color: transparent !important;
}
.monaco-editor:not(.ct-shared-editor)""" & allStylesSel & """ .cgmr:not(.ct-svg-glyph):before {
  content: "" !important;
  display: block !important;
  width: 16px !important;
  height: 16px !important;
  border-radius: 0 !important;
  box-shadow: none !important;
  transform: none !important;
  background-color: transparent !important;
  background-repeat: no-repeat !important;
  background-position: center !important;
  background-size: 16px 16px !important;
}
.monaco-editor:not(.ct-shared-editor)[data-ct-gutter-style="rail"] .cgmr:not(.ct-svg-glyph):before {
  width: 15px !important;
  height: 15px !important;
  background-size: 15px 15px !important;
}
.monaco-editor:not(.ct-shared-editor)[data-ct-gutter-style="compact"] .cgmr:not(.ct-svg-glyph):before {
  width: 13px !important;
  height: 13px !important;
  background-size: 13px 13px !important;
}
"""
  for isDark in [true, false]:
    let themeCls = if isDark: ".vs-dark" else: ".vs"
    # Unified resting SVG marks for ALL 4 styles (including Option A `rail`)
    let baseAll = ".monaco-editor" & themeCls & ":not(.ct-shared-editor)" & allStylesSel & " .cgmr:not(.ct-svg-glyph)"
    let restingPairs = [
      (".gutter-glyph-breakpoint", dgkBreakpoint),
      (".gutter-glyph-conditional", dgkBreakpointConditional),
      (".gutter-glyph-breakpoint.gutter-glyph-conditional", dgkBreakpointConditional),
      (".gutter-glyph-breakpoint-disabled", dgkBreakpointDisabled),
      (".gutter-glyph-tracepoint", dgkTracepoint),
      (".gutter-glyph-breakpoint-tracepoint", dgkBreakpointTracepoint),
    ]
    for (sel, kind) in restingPairs:
      let uri = svgToCssDataUri(debugGlyphSvg(kind, false, isDark, nested = true, sizePx = 16))
      result.add baseAll & sel & ":before { background-image: " & uri & " !important; }\n"

    # Active nested execution-pointer SVG marks for `nested`, `ide-full`, `compact`
    let baseNested = ".monaco-editor" & themeCls & ":not(.ct-shared-editor)" & nestedSel & " .cgmr:not(.ct-svg-glyph)"
    let activePairs = [
      (".ct-glyph-exec-active", dgkNone),
      (".gutter-glyph-breakpoint.ct-glyph-exec-active", dgkBreakpoint),
      (".gutter-glyph-conditional.ct-glyph-exec-active", dgkBreakpointConditional),
      (".gutter-glyph-breakpoint.gutter-glyph-conditional.ct-glyph-exec-active", dgkBreakpointConditional),
      (".gutter-glyph-breakpoint-disabled.ct-glyph-exec-active", dgkBreakpointDisabled),
      (".gutter-glyph-tracepoint.ct-glyph-exec-active", dgkTracepoint),
      (".gutter-glyph-breakpoint-tracepoint.ct-glyph-exec-active", dgkBreakpointTracepoint),
    ]
    for (sel, kind) in activePairs:
      let uri = svgToCssDataUri(debugGlyphSvg(kind, true, isDark, nested = true, sizePx = 16))
      result.add baseNested & sel & ":before { background-image: " & uri & " !important; }\n"
