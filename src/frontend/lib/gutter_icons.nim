## Pure designer-grade SVG icon geometry for CodeTracer's editor gutters
## (SharedEditor, Monaco, and Gallery stories; C and JS compatible).
##
## Every glyph is crafted on a `16×16` pixel grid (`viewBox="0 0 16 16"`) with
## optical centering (right-pointing execution triangles shifted slightly right
## of geometric center so their visual centroid lands dead-center at (8, 8))
## and crisp separating keylines (`paint-order="stroke fill"`) so yellow-on-red
## and yellow-on-indigo never vibrate or clip facets in Dark (`#282828`/`#404040`)
## or Light (`#efeeec`/`#d9d6d1`) themes.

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
  ## Crisp `16×16` SVG markup for a debug gutter glyph, optionally with the
  ## optically-centered execution pointer nested directly inside/over the mark.
  let sz = $sizePx
  let bpRed = if dark: "#E5484D" else: "#DC2626"
  let bpCondFill = if dark: "rgba(229,72,77,0.14)" else: "rgba(220,38,38,0.08)"
  let bpCondActiveCore = if dark: "#261718" else: "#FAF9F7"
  let tpIndigo = if dark: "#6366F1" else: "#4F46E5"
  let disStroke = if dark: "#8B8B94" else: "#78716C"
  let disFill = if dark: "rgba(148,163,184,0.16)" else: "rgba(120,113,108,0.12)"
  let disActiveCore = if dark: "#2B2B2E" else: "#EAE8E4"

  # Execution pointer palette: crisp non-vibrating yellow/amber with sleek keylines.
  let execSoloFill = if dark: "#FACC15" else: "#CA8A04"
  let execSoloStroke = if dark: "#713F12" else: "#713F12"
  let execOnRedFill = "#FACC15"
  let execOnRedKeyline = if dark: "#1C1917" else: "#7F1D1D"
  let execOnCondFill = if dark: "#FACC15" else: "#D97706"
  let execOnCondKeyline = if dark: "#1C1917" else: "#92400E"
  let execOnTpFill = "#FACC15"
  let execOnTpKeyline = "#1E1B4B"

  var body = ""
  if not nested:
    # Resting-only glyph (used in Option A where execution pointer sits in its own lane).
    case kind
    of dgkNone:
      return ""
    of dgkBreakpoint:
      body = "<circle cx='8' cy='8' r='5.0' fill='" & bpRed & "'/>"
    of dgkBreakpointConditional:
      body = "<circle cx='8' cy='8' r='4.6' fill='" & bpCondFill & "' stroke='" &
        bpRed & "' stroke-width='2.0'/>"
    of dgkBreakpointDisabled:
      body = "<circle cx='8' cy='8' r='4.6' fill='" & disFill & "' stroke='" &
        disStroke & "' stroke-width='1.7'/>"
    of dgkTracepoint:
      body = "<path d='M8 2.1 L13.9 8.0 L8 13.9 L2.1 8.0 Z' fill='" & tpIndigo &
        "' stroke='" & tpIndigo & "' stroke-width='0.4' stroke-linejoin='round'/>"
    of dgkBreakpointTracepoint:
      body = "<path d='M8 1.3 L14.7 8.0 L8 14.7 L1.3 8.0 Z' fill='none' stroke='" &
        tpIndigo & "' stroke-width='1.6' stroke-linejoin='round'/>" &
        "<circle cx='8' cy='8' r='3.6' fill='" & bpRed & "'/>"
  else:
    case kind
    of dgkNone:
      if not execActive:
        return ""
      body = "<path d='M5.2 3.5 L12.4 8.0 L5.2 12.5 Z' fill='" & execSoloFill &
        "' stroke='" & execSoloStroke & "' stroke-width='0.85' stroke-linejoin='round' paint-order='stroke fill'/>"
    of dgkBreakpoint:
      if not execActive:
        body = "<circle cx='8' cy='8' r='5.1' fill='" & bpRed & "'/>"
      else:
        # Enlarged red disc + optically centered yellow triangle (centroid x=8.13)
        # with sleek 1.25px dark separating keyline so yellow-on-red stays crisp.
        body = "<circle cx='8' cy='8' r='6.7' fill='" & bpRed & "'/>" &
          "<path d='M6.5 5.0 L11.4 8.0 L6.5 11.0 Z' fill='" & execOnRedFill &
          "' stroke='" & execOnRedKeyline & "' stroke-width='1.25' stroke-linejoin='round' paint-order='stroke fill'/>"
    of dgkBreakpointConditional:
      if not execActive:
        body = "<circle cx='8' cy='8' r='4.7' fill='" & bpCondFill & "' stroke='" &
          bpRed & "' stroke-width='2.0'/>"
      else:
        # Hollow red ring enclosing clean core + crisp centered play triangle.
        body = "<circle cx='8' cy='8' r='6.4' fill='" & bpCondActiveCore &
          "' stroke='" & bpRed & "' stroke-width='1.75'/>" &
          "<path d='M6.6 5.2 L11.1 8.0 L6.6 10.8 Z' fill='" & execOnCondFill &
          "' stroke='" & execOnCondKeyline & "' stroke-width='0.65' stroke-linejoin='round' paint-order='stroke fill'/>"
    of dgkBreakpointDisabled:
      if not execActive:
        body = "<circle cx='8' cy='8' r='4.7' fill='" & disFill & "' stroke='" &
          disStroke & "' stroke-width='1.7'/>"
      else:
        body = "<circle cx='8' cy='8' r='6.4' fill='" & disActiveCore &
          "' stroke='" & disStroke & "' stroke-width='1.6'/>" &
          "<path d='M6.6 5.2 L11.1 8.0 L6.6 10.8 Z' fill='" & execSoloFill &
          "' stroke='" & execSoloStroke & "' stroke-width='0.65' stroke-linejoin='round' paint-order='stroke fill'/>"
    of dgkTracepoint:
      if not execActive:
        body = "<path d='M8 2.1 L13.9 8.0 L8 13.9 L2.1 8.0 Z' fill='" & tpIndigo &
          "' stroke='" & tpIndigo & "' stroke-width='0.4' stroke-linejoin='round'/>"
      else:
        # Generous indigo diamond + compact optically centered triangle strictly
        # inside all 4 angled facets (>= 1.6 units indigo padding on every corner).
        body = "<path d='M8 0.8 L15.2 8.0 L8 15.2 L0.8 8.0 Z' fill='" & tpIndigo &
          "' stroke='" & tpIndigo & "' stroke-width='0.35' stroke-linejoin='round'/>" &
          "<path d='M6.6 5.4 L11.0 8.0 L6.6 10.6 Z' fill='" & execOnTpFill &
          "' stroke='" & execOnTpKeyline & "' stroke-width='1.2' stroke-linejoin='round' paint-order='stroke fill'/>"
    of dgkBreakpointTracepoint:
      if not execActive:
        body = "<path d='M8 1.3 L14.7 8.0 L8 14.7 L1.3 8.0 Z' fill='none' stroke='" &
          tpIndigo & "' stroke-width='1.6' stroke-linejoin='round'/>" &
          "<circle cx='8' cy='8' r='3.6' fill='" & bpRed & "'/>"
      else:
        # Clean airy composition: indigo outer diamond + hollow red inner ring +
        # crisp centered play arrow (avoids dense 4-layer solid soup).
        let ringFill = if dark: "#24224A" else: "#F4F3FF"
        body = "<path d='M8 0.7 L15.3 8.0 L8 15.3 L0.7 8.0 Z' fill='" & ringFill &
          "' stroke='" & tpIndigo & "' stroke-width='1.4' stroke-linejoin='round'/>" &
          "<circle cx='8' cy='8' r='5.0' fill='none' stroke='" & bpRed &
          "' stroke-width='1.45'/>" &
          "<path d='M6.8 5.6 L10.6 8.0 L6.8 10.4 Z' fill='" & execOnCondFill &
          "' stroke='" & execOnCondKeyline & "' stroke-width='0.4' stroke-linejoin='round' paint-order='stroke fill'/>"

  "<svg xmlns='http://www.w3.org/2000/svg' class='ct-gutter-svg' viewBox='0 0 16 16' width='" & sz & "' height='" & sz &
    "' shape-rendering='geometricPrecision' aria-hidden='true'>" & body & "</svg>"

func diagnosticIconSvg*(kind: GutterDiagnosticKind; dark: bool; sizePx = 13): string =
  ## Crisp `13×13` diagnostic or quick-fix SVG for the IDE-Full gutter lane.
  if kind == gdkNone:
    return ""
  let sz = $sizePx
  let body =
    case kind
    of gdkNone: ""
    of gdkError:
      let bg = if dark: "#F85149" else: "#DC2626"
      "<circle cx='8' cy='8' r='6.3' fill='" & bg & "'/>" &
      "<path d='M5.5 5.5 L10.5 10.5 M10.5 5.5 L5.5 10.5' stroke='#FFFFFF' stroke-width='1.85' stroke-linecap='round'/>"
    of gdkWarning:
      let bg = if dark: "#E5B567" else: "#D97706"
      let fg = if dark: "#1C1917" else: "#FFFFFF"
      "<path d='M7.2 2.2 C7.55 1.55 8.45 1.55 8.8 2.2 L14.5 12.6 C14.85 13.25 14.4 14.0 13.65 14.0 L2.35 14.0 C1.6 14.0 1.15 13.25 1.5 12.6 Z' fill='" & bg & "'/>" &
      "<path d='M8 5.5 L8 9.6' stroke='" & fg & "' stroke-width='1.7' stroke-linecap='round'/>" &
      "<circle cx='8' cy='11.9' r='0.95' fill='" & fg & "'/>"
    of gdkInfo, gdkHint:
      let bg = if dark: "#58A6FF" else: "#2563EB"
      let fg = if dark: "#0F172A" else: "#FFFFFF"
      "<circle cx='8' cy='8' r='6.3' fill='" & bg & "'/>" &
      "<circle cx='8' cy='4.8' r='1.0' fill='" & fg & "'/>" &
      "<path d='M8 7.1 L8 11.4' stroke='" & fg & "' stroke-width='1.7' stroke-linecap='round'/>"
    of gdkQuickFix:
      let col = if dark: "#FACC15" else: "#D97706"
      let glow = if dark: "rgba(250,204,21,0.18)" else: "rgba(217,119,6,0.16)"
      "<path d='M5.6 9.9 C4.4 8.9 3.8 7.6 3.8 6.2 A4.2 4.2 0 1 1 12.2 6.2 C12.2 7.6 11.6 8.9 10.4 9.9 L10.0 11.1 L6.0 11.1 Z' fill='" & glow & "' stroke='" & col & "' stroke-width='1.35' stroke-linejoin='round'/>" &
      "<path d='M6.3 12.8 L9.7 12.8 M7.0 14.5 L9.0 14.5' stroke='" & col & "' stroke-width='1.3' stroke-linecap='round'/>"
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
