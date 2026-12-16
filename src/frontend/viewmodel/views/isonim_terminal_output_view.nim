## views/isonim_terminal_output_view.nim
##
## IsoNim DOM-rendering view for the Terminal Output panel — the desktop's
## view over ``TerminalOutputVM``, the ViewModel the terminal and GPUI
## front-ends draw too.
##
## Spec: `codetracer-specs/spec/GUI/Core-Panes/Terminal-Output-Pane.md`.
##
## Unified Scrubber Bar V2 architecture:
##   * Zero tab-header controls & zero top toolbar row — 100% vertical area for
##     the terminal grid and zero layout shift between Live and Replay.
##   * Real dynamic PTY grid sizing via ResizeObserver monospace cell probing
##     -> `TIOCSWINSZ` resize reflow (zero CSS `transform: scale`!).
##   * Single always-present Loop-Iteration-Picker-style bottom scrubber dock:
##       - Fine byte-group steppers (bespoke 14px SVG chevrons)
##       - Custom pill-thumb scrubber track with right-edge LIVE snap + HCR markers
##       - Running / rewinding tabular-nums clock (`MM:SS.d`)
##       - Compact `Alt Screen | Lines` icon segmented toggle
##       - Compact `Raw` toggle (layered raw byte-event ribbon directly behind
##         the translucent glass scrubber bar, synced in lockstep)
##       - Compact `Cell Picker` crosshair SVG icon button (zero emoji)
##   * Zero `innerHTML` sinks for program output (PLAT-52).

import std/[math, strutils, tables, unicode]
when defined(ctWasmCore):
  import isonim/web/frame_renderer
  import ./frame_mock_events
import ./field_keys

import isonim/core/[signals, computation]
import isonim/testing/mock_dom

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom
  import std/jsffi
  import ./list_scrubber_dom

import ../store/types
import ../viewmodels/terminal_output_vm

export signals, computation

# ---------------------------------------------------------------------------
# Pure helpers
# ---------------------------------------------------------------------------

proc displayIf(cond: bool): string =
  if cond: "block" else: "none"

proc emptyOverlayText(vm: TerminalOutputVM): string =
  if vm.initialLoad.val:
    "Loading record output..."
  else:
    "The current record does not print anything to the terminal."

proc fragmentClass*(focusRRTicks, fragRRTicks: uint64): string =
  $fragmentTense(focusRRTicks, fragRRTicks)

proc scrubberLabel*(vm: TerminalOutputVM): string =
  if vm.paneMode.val == tmdLive:
    return "LIVE · " & formatScrubberClock(vm.liveElapsedMs.val)
  let n = vm.events.val.len
  let w = vm.shownWrite.val
  if n == 0:
    return formatScrubberClock(0) & " · no writes"
  if w < 0:
    return formatScrubberClock(0) & " · 0/" & $n
  formatScrubberClock(vm.displayedClockMs()) & " · " & $(w + 1) & "/" & $n

proc rawKindSlug(k: RawTokenKind): string =
  case k
  of rtText: "text"
  of rtCsi: "csi"
  of rtSgr: "sgr"
  of rtOsc: "osc"
  of rtControl: "control"
  of rtKittyGraphics: "kitty"
  of rtSixelGraphics: "sixel"
  of rtEsc: "esc"
  of rtInvalidUtf8: "invalid"

proc rawPillColors(k: RawTokenKind): tuple[bg, fg, border: string] =
  case k
  of rtCsi: ("rgba(129,140,248,0.22)", "#c7d2fe", "rgba(129,140,248,0.48)")
  of rtSgr: ("rgba(167,139,250,0.22)", "#ddd6fe", "rgba(167,139,250,0.48)")
  of rtOsc: ("rgba(74,222,128,0.20)", "#bbf7d0", "rgba(74,222,128,0.44)")
  of rtControl: ("rgba(250,204,21,0.18)", "#fef08a", "rgba(250,204,21,0.42)")
  of rtKittyGraphics: ("rgba(34,211,238,0.22)", "#a5f3fc", "rgba(34,211,238,0.48)")
  of rtSixelGraphics: ("rgba(251,146,60,0.22)", "#fed7aa", "rgba(251,146,60,0.46)")
  of rtEsc: ("rgba(180,180,180,0.18)", "#e5e5e5", "rgba(180,180,180,0.36)")
  of rtInvalidUtf8: ("rgba(252,165,165,0.24)", "#fecaca", "rgba(252,165,165,0.50)")
  of rtText: ("transparent", "#d4d4d4", "transparent")

proc scrubberProgressPct*(vm: TerminalOutputVM): float =
  let maxSlot = vm.scrubberMaxSlot()
  if maxSlot <= 0:
    return if vm.paneMode.val == tmdLive: 100.0 else: 0.0
  let cur = vm.scrubberCurrentSlot()
  100.0 * (float(max(0, min(cur, maxSlot))) / float(maxSlot))

# ---------------------------------------------------------------------------
# Bespoke 14px CodeTracer-aligned SVG icons (stroke-width 1.5, currentColor)
# ---------------------------------------------------------------------------

const
  SvgStepBack = """<svg width="14" height="14" viewBox="0 0 16 16" fill="none" xmlns="http://www.w3.org/2000/svg" aria-hidden="true"><path d="M9.75 3.75L5.5 8L9.75 12.25" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg>"""
  SvgStepFwd = """<svg width="14" height="14" viewBox="0 0 16 16" fill="none" xmlns="http://www.w3.org/2000/svg" aria-hidden="true"><path d="M6.25 3.75L10.5 8L6.25 12.25" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg>"""
  SvgAltScreen = """<svg width="14" height="14" viewBox="0 0 16 16" fill="none" xmlns="http://www.w3.org/2000/svg" aria-hidden="true"><rect x="2" y="2.75" width="12" height="10.5" rx="1.75" stroke="currentColor" stroke-width="1.5"/><path d="M5 6.5L7 8L5 9.5M8.5 9.5H11" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg>"""
  SvgLinesView = """<svg width="14" height="14" viewBox="0 0 16 16" fill="none" xmlns="http://www.w3.org/2000/svg" aria-hidden="true"><path d="M2.75 4.25H13.25M2.75 8H10.75M2.75 11.75H12.25" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/></svg>"""
  SvgRawStream = """<svg width="14" height="14" viewBox="0 0 16 16" fill="none" xmlns="http://www.w3.org/2000/svg" aria-hidden="true"><path d="M5.5 4.5L2.25 8L5.5 11.5M10.5 4.5L13.75 8L10.5 11.5M8.75 3.5L7.25 12.5" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg>"""
  SvgCellPicker = """<svg width="14" height="14" viewBox="0 0 16 16" fill="none" xmlns="http://www.w3.org/2000/svg" aria-hidden="true"><circle cx="8" cy="8" r="4.25" stroke="currentColor" stroke-width="1.5"/><path d="M8 1.75V4M8 12V14.25M1.75 8H4M12 8H14.25" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/><circle cx="8" cy="8" r="1" fill="currentColor"/></svg>"""
  SvgPrecision = """<svg width="12" height="12" viewBox="0 0 16 16" fill="none" xmlns="http://www.w3.org/2000/svg" aria-hidden="true"><path d="M4 3H2V13H4M12 3H14V13H12" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/><path d="M5.5 5.5V10.5M8 4.25V11.75M10.5 5.5V10.5" stroke="currentColor" stroke-width="1.4" stroke-linecap="round"/></svg>"""

# ---------------------------------------------------------------------------
# JS DOM helpers & CodeTracer Design System stylesheet injection
# ---------------------------------------------------------------------------

when defined(js):
  const TerminalScrubberCss = """
@keyframes ct-live-pulse {
  0%, 100% { opacity: 1; box-shadow: 0 0 0 0 rgba(74, 222, 128, 0.55); }
  50% { opacity: 0.78; box-shadow: 0 0 0 4px rgba(74, 222, 128, 0); }
}

.isonim-terminal-output {
  display: flex !important;
  flex-direction: column !important;
  height: 100% !important;
  min-height: 0 !important;
  background: #1b1b1b;
  color: #f3f3f3;
  position: relative;
  overflow: hidden;
  font-family: "SpaceGrotesk", sans-serif;
}

.isonim-terminal-output .terminal-screen {
  display: flex;
  flex-direction: column;
  flex: 1 1 auto;
  min-height: 0;
  height: 100%;
  outline: none;
  position: relative;
  background: #161616;
}

.isonim-terminal-output .terminal-screen-viewport {
  flex: 1 1 auto;
  min-height: 0;
  overflow: hidden;
  position: relative;
  padding: 4px 6px;
  box-sizing: border-box;
  background: #161616;
}

.isonim-terminal-output .terminal-screen-viewport.is-recorded-scroll {
  overflow: auto;
}

.isonim-terminal-output .terminal-screen-grid-wrap {
  position: relative;
  display: inline-block;
  width: fit-content;
  height: fit-content;
  min-width: 0;
  min-height: 0;
}

.isonim-terminal-output .terminal-screen-grid {
  display: block;
  white-space: pre;
  font-family: "SpaceMono", "FiraMono", "DejaVu Sans Mono", "Noto Sans Mono", monospace;
  font-size: 13px;
  font-weight: 400;
  font-style: normal;
  font-kerning: none;
  font-variant-ligatures: none;
  font-feature-settings: "liga" 0, "calt" 0;
  line-height: 1.25;
  color: #f3f3f3;
  user-select: none;
}

.isonim-terminal-output .terminal-screen-row {
  display: flex;
  flex-wrap: nowrap;
  align-items: stretch;
  white-space: pre;
  height: 1.25em;
  line-height: 1.25em;
  position: relative;
}

.isonim-terminal-output .terminal-screen-run {
  display: inline-block;
  flex: 0 0 auto;
  white-space: pre;
  height: 1.25em;
  line-height: 1.25em;
  box-sizing: border-box;
  overflow: visible;
}

.isonim-terminal-output .terminal-cell-glyph {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  flex: 0 0 auto;
  height: 1.25em;
  line-height: 1.25em;
  box-sizing: border-box;
  overflow: visible;
  text-align: center;
}

.isonim-terminal-output .terminal-cell-probe {
  position: absolute;
  visibility: hidden;
  pointer-events: none;
  white-space: pre;
  font-family: "SpaceMono", "FiraMono", "DejaVu Sans Mono", "Noto Sans Mono", monospace;
  font-size: 13px;
  font-weight: 400;
  font-style: normal;
  font-kerning: none;
  font-variant-ligatures: none;
  font-feature-settings: "liga" 0, "calt" 0;
  line-height: 1.25;
  top: -9999px;
  left: -9999px;
}

/* Always-present 3-Scrubber Precision Timeline Dock (compact 54px = 2x27px Loop-Iteration-Picker rows) */
.isonim-terminal-output .ct-term-scrubber-dock {
  position: relative;
  display: flex;
  flex-direction: column;
  flex: 0 0 54px;
  height: 54px;
  min-height: 54px;
  max-height: 54px;
  box-sizing: border-box;
  z-index: 6;
  background: #222222;
  border-top: 1px solid #3a3a3a;
  overflow: hidden;
}

/* Raw byte-event stream rendered STRICTLY INSIDE Scrubber 1 (Coarse Scrubber) track background */
.isonim-terminal-output .ct-term-raw-strip {
  position: absolute;
  inset: 0;
  width: 100%;
  height: 100%;
  z-index: 1;
  background: #141418;
  border: 1px solid rgba(129, 140, 248, 0.35);
  border-radius: 4px;
  display: none;
  align-items: center;
  overflow: hidden;
  box-sizing: border-box;
  pointer-events: none;
}

.isonim-terminal-output .ct-term-raw-strip.is-open {
  display: flex;
}

.isonim-terminal-output .ct-term-raw-bg-track {
  display: flex;
  align-items: center;
  gap: 4px;
  width: 100%;
  height: 100%;
  padding: 0 8px 4px 8px;
  overflow-x: auto;
  overflow-y: hidden;
  white-space: nowrap;
  scrollbar-width: none;
  box-sizing: border-box;
  -webkit-mask-image: linear-gradient(to right, transparent 0%, black 3%, black 97%, transparent 100%);
  mask-image: linear-gradient(to right, transparent 0%, black 3%, black 97%, transparent 100%);
}

.isonim-terminal-output .ct-term-raw-bg-track::-webkit-scrollbar {
  display: none;
}

.isonim-terminal-output .terminal-raw-pill {
  display: inline-flex;
  align-items: center;
  gap: 3px;
  height: 16px;
  padding: 0 5px;
  border-radius: 3px;
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 9.5px;
  font-weight: 500;
  line-height: 1;
  cursor: pointer;
  flex: 0 0 auto;
  opacity: 0.90;
  transition: background-color 100ms ease, border-color 100ms ease, opacity 100ms ease;
}

.isonim-terminal-output .terminal-raw-pill.future {
  opacity: 0.45;
}

.isonim-terminal-output .terminal-raw-pill.active {
  opacity: 1;
  box-shadow: 0 0 0 1px rgba(129, 140, 248, 0.95), 0 0 6px rgba(129, 140, 248, 0.35);
  filter: brightness(1.16);
}

.isonim-terminal-output .terminal-raw-text {
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 9.5px;
  color: rgba(212, 212, 216, 0.80);
  padding: 0 3px;
  cursor: pointer;
  flex: 0 0 auto;
}

.isonim-terminal-output .terminal-raw-text.active {
  color: #f3f3f3;
  background: rgba(129, 140, 248, 0.28);
  border-radius: 3px;
}

/* Row 1: Coarse Scrubber (0%..100%, LIVE right-edge snap, Raw track replacement) + Mode Controls */
.isonim-terminal-output .ct-term-scrubber-bar {
  position: relative;
  z-index: 2;
  display: flex;
  align-items: center;
  gap: 5px;
  height: 27px;
  padding: 0 6px;
  box-sizing: border-box;
  background: #222222;
  transition: background-color 120ms ease;
}

/* Row 2: Precision Scrubber (zoomed vicinity around cursor) + Zoom / Precision Slider */
.isonim-terminal-output .ct-term-precision-bar {
  position: relative;
  z-index: 2;
  display: flex;
  align-items: center;
  gap: 5px;
  height: 27px;
  padding: 0 6px;
  box-sizing: border-box;
  background: #1e1e21;
  border-top: 1px solid #2e2e32;
}

/* Translucent Coarse track overlay when Raw background layer replaces Coarse track:
   - Raw pills live strictly inside Scrubber 1's `.ct-term-track-wrap` (zero bleed behind controls)
   - Track rail hugs the bottom edge so it NEVER strikes through raw pill text
   - Thumb becomes a crisp translucent vertical playhead over the active raw byte pill */
.isonim-terminal-output .ct-term-scrubber-bar.raw-translucent {
  background: #222222;
}

.isonim-terminal-output .ct-term-scrubber-bar.raw-translucent .ct-term-track-wrap {
  height: 22px;
  padding: 0;
  background: rgba(18, 18, 22, 0.22);
  border-radius: 4px;
}

.isonim-terminal-output .ct-term-scrubber-bar.raw-translucent .ct-term-track-rail {
  position: absolute;
  left: 4px;
  right: 4px;
  bottom: 1px;
  width: auto;
  height: 2px;
  z-index: 3;
  background: rgba(129, 140, 248, 0.26);
}

.isonim-terminal-output .ct-term-scrubber-bar.raw-translucent .ct-term-track-fill {
  background: rgba(129, 140, 248, 0.85);
}

.isonim-terminal-output .ct-term-scrubber-bar.raw-translucent .ct-term-zoom-window {
  display: none !important;
}

.isonim-terminal-output .ct-term-scrubber-bar.raw-translucent .ct-term-track-thumb {
  width: 8px;
  height: 5px;
  top: 50%;
  border-radius: 2px;
  background: #f3f3f3;
  box-shadow: 0 0 0 1px rgba(129, 140, 248, 0.95), 0 0 5px rgba(129, 140, 248, 0.65);
}

/* Subtle zoom-window bracket on Scrubber 1 showing the range magnified by Scrubber 2 */
.isonim-terminal-output .ct-term-zoom-window {
  position: absolute;
  top: -3px;
  height: 9px;
  border-radius: 2px;
  background: rgba(129, 140, 248, 0.16);
  border: 1px solid rgba(129, 140, 248, 0.52);
  box-sizing: border-box;
  pointer-events: none;
}

/* Scrubber 2 (Fine Time Scrubber) labels, bounds + micro-ticks */
.isonim-terminal-output .ct-term-row-label {
  font-family: "SpaceGrotesk", sans-serif;
  font-size: 10px;
  font-weight: 500;
  color: #8c8c94;
  letter-spacing: 0.01em;
  white-space: nowrap;
  user-select: none;
  flex: 0 0 auto;
}

.isonim-terminal-output .ct-term-precision-bound {
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 9.5px;
  font-variant-numeric: tabular-nums;
  color: #8c8c94;
  width: 28px;
  min-width: 28px;
  max-width: 28px;
  text-align: center;
  overflow: hidden;
  white-space: nowrap;
  flex: 0 0 28px;
  user-select: none;
}

.isonim-terminal-output .ct-term-precision-ticks {
  position: absolute;
  inset: 0;
  pointer-events: none;
}

.isonim-terminal-output .ct-term-precision-tick {
  position: absolute;
  top: -2px;
  width: 1px;
  height: 7px;
  background: rgba(243, 243, 243, 0.22);
  transform: translateX(-50%);
}

/* Slider 3 (Zoom / Precision Window Control) */
.isonim-terminal-output .ct-term-zoom-group {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  flex: 0 0 auto;
}

.isonim-terminal-output .ct-term-zoom-icon {
  display: inline-flex;
  align-items: center;
  color: #919198;
  flex: 0 0 auto;
}

.isonim-terminal-output .ct-term-zoom-wrap {
  position: relative;
  width: 68px;
  height: 20px;
  display: flex;
  align-items: center;
  cursor: pointer;
  user-select: none;
  padding: 0 3px;
  box-sizing: border-box;
  flex: 0 0 auto;
}

.isonim-terminal-output .ct-term-zoom-wrap .ct-term-track-thumb {
  width: 6px;
  height: 11px;
  border-radius: 2.5px;
}

.isonim-terminal-output .ct-term-zoom-label {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  min-width: 30px;
  height: 18px;
  padding: 0 5px;
  border-radius: 3px;
  border: 1px solid #3a3a3a;
  background: #222222;
  color: #c8c8ce;
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 9.5px;
  font-variant-numeric: tabular-nums;
  box-sizing: border-box;
  flex: 0 0 auto;
}

.isonim-terminal-output .ct-term-step-group {
  display: inline-flex;
  align-items: center;
  gap: 1px;
  flex: 0 0 auto;
}

/* Matches `.ct-button-image-sm-secondary.ct-button-no-border.flow-loop-button` */
.isonim-terminal-output .ct-term-icon-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 22px;
  height: 22px;
  padding: 0;
  border: 1px solid transparent;
  border-radius: 4px;
  background: transparent;
  color: #c8c8c8;
  cursor: pointer;
  box-sizing: border-box;
  flex: 0 0 auto;
  transition: background-color 100ms ease, color 100ms ease, border-color 100ms ease;
}

.isonim-terminal-output .ct-term-icon-btn:hover {
  background: #333333;
  color: #f3f3f3;
}

.isonim-terminal-output .ct-term-icon-btn.active {
  background: rgba(129, 140, 248, 0.26);
  border-color: #818cf8;
  color: #ffffff;
}

.isonim-terminal-output .ct-term-pill-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 4px;
  height: 22px;
  padding: 0 7px;
  border: 1px solid #3a3a3a;
  border-radius: 4px;
  background: #222222;
  color: #c8c8c8;
  font-family: "SpaceGrotesk", sans-serif;
  font-size: 11px;
  font-weight: 500;
  line-height: 1;
  cursor: pointer;
  box-sizing: border-box;
  flex: 0 0 auto;
  white-space: nowrap;
  transition: background-color 100ms ease, color 100ms ease, border-color 100ms ease;
}

.isonim-terminal-output .ct-term-pill-btn:hover {
  background: #333333;
  border-color: #565656;
  color: #f3f3f3;
}

.isonim-terminal-output .ct-term-pill-btn.active {
  background: rgba(129, 140, 248, 0.28) !important;
  border-color: #818cf8 !important;
  color: #ffffff !important;
  box-shadow: inset 0 0 0 1px rgba(129, 140, 248, 0.32);
}

/* Matches `.review-loop-slider .flow-loop-slider` (.noUi-target / .noUi-connect / .noUi-handle) */
.isonim-terminal-output .ct-term-track-wrap {
  position: relative;
  flex: 1 1 auto;
  min-width: 96px;
  height: 22px;
  display: flex;
  align-items: center;
  cursor: pointer;
  user-select: none;
  padding: 0 4px;
  box-sizing: border-box;
}

.isonim-terminal-output .ct-term-track-rail {
  position: relative;
  width: 100%;
  height: 3px;
  border-radius: 2px;
  background: #565656;
  overflow: visible;
}

.isonim-terminal-output .ct-term-track-fill {
  position: absolute;
  left: 0;
  top: 0;
  bottom: 0;
  border-radius: 2px;
  background: #818cf8;
  pointer-events: none;
}

.isonim-terminal-output .ct-term-track-wrap.is-live .ct-term-track-fill {
  background: #818cf8;
}

.isonim-terminal-output .ct-term-track-live-zone {
  position: absolute;
  right: 0;
  top: -1px;
  width: 4px;
  height: 5px;
  border-radius: 1px;
  background: rgba(74, 222, 128, 0.48);
  pointer-events: none;
}

/* Exact `.flow-loop-slider .noUi-handle` geometry: vertical crisp bar thumb */
.isonim-terminal-output .ct-term-track-thumb {
  position: absolute;
  top: 50%;
  width: 7px;
  height: 14px;
  border-radius: 3px;
  transform: translate(-50%, -50%);
  background: #f3f3f3;
  box-shadow: 0 0 0 1px rgba(0, 0, 0, 0.55);
  pointer-events: none;
}

.isonim-terminal-output .ct-term-track-wrap:hover .ct-term-track-thumb {
  background: #ffffff;
}

.isonim-terminal-output .ct-term-track-wrap.is-live .ct-term-track-thumb {
  background: #4ade80;
  box-shadow: 0 0 0 1px rgba(0, 0, 0, 0.55);
}

.isonim-terminal-output .terminal-scrubber-marks {
  position: absolute;
  inset: 0;
  pointer-events: none;
}

.isonim-terminal-output .terminal-scrubber-mark {
  position: absolute;
  top: -2px;
  width: 2px;
  height: 7px;
  border-radius: 1px;
  transform: translateX(-50%);
  opacity: 0.78;
}

.isonim-terminal-output .ct-term-hcr-marks {
  position: absolute;
  inset: 0;
  pointer-events: none;
}

.isonim-terminal-output .ct-term-hcr-mark {
  position: absolute;
  top: 50%;
  width: 3px;
  height: 12px;
  border-radius: 2px;
  transform: translate(-50%, -50%);
  background: #f59e0b;
  box-shadow: 0 0 0 1px rgba(0, 0, 0, 0.5);
  pointer-events: auto;
  cursor: pointer;
}

.isonim-terminal-output .ct-term-hcr-mark::after {
  content: "";
  position: absolute;
  top: -3px;
  left: 50%;
  width: 4px;
  height: 4px;
  border-radius: 50%;
  transform: translateX(-50%);
  background: #fde68a;
}

.isonim-terminal-output .terminal-scrubber-range,
.isonim-terminal-output .terminal-precision-range,
.isonim-terminal-output .terminal-zoom-range {
  position: absolute;
  opacity: 0;
  width: 1px;
  height: 1px;
  pointer-events: none;
}

/* Matches `.ct-omniscience-loop` readout pill — FIXED WIDTH so LIVE <-> REPLAY
   and changing write counts (9/53 -> 10/53 -> 53/53) cause 0.00px Coarse track resize! */
.isonim-terminal-output .ct-term-clock-pill {
  display: inline-flex;
  align-items: center;
  justify-content: flex-start;
  gap: 5px;
  width: 170px;
  min-width: 170px;
  max-width: 170px;
  height: 22px;
  padding: 0 7px;
  border-radius: 4px;
  border: 1px solid #3a3a3a;
  background: #222222;
  color: #f3f3f3;
  cursor: pointer;
  flex: 0 0 170px;
  box-sizing: border-box;
  overflow: hidden;
  transition: background-color 100ms ease, border-color 100ms ease;
}

.isonim-terminal-output .ct-term-clock-pill:hover {
  border-color: #565656;
  background: #333333;
}

.isonim-terminal-output .ct-term-clock-pill.is-live {
  border-color: rgba(74, 222, 128, 0.42);
  background: rgba(74, 222, 128, 0.10);
}

.isonim-terminal-output .ct-term-clock-dot {
  width: 5px;
  height: 5px;
  border-radius: 50%;
  background: #818cf8;
  flex: 0 0 auto;
}

.isonim-terminal-output .ct-term-clock-pill.is-live .ct-term-clock-dot {
  background: #4ade80;
  animation: ct-live-pulse 1.8s ease-in-out infinite;
}

.isonim-terminal-output .ct-term-live-badge {
  font-family: "SpaceGrotesk", sans-serif;
  font-size: 10px;
  font-weight: 600;
  letter-spacing: 0.04em;
  color: #bbf7d0;
  text-transform: uppercase;
  min-width: 42px;
  text-align: left;
  flex: 0 0 42px;
}

.isonim-terminal-output .ct-term-clock-pill:not(.is-live) .ct-term-live-badge {
  color: #a5b4fc;
}

.isonim-terminal-output .ct-term-clock-time {
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 11px;
  font-variant-numeric: tabular-nums;
  color: #f3f3f3;
  letter-spacing: -0.01em;
  min-width: 46px;
  text-align: left;
  flex: 0 0 46px;
}

.isonim-terminal-output .ct-term-clock-meta {
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 10px;
  font-variant-numeric: tabular-nums;
  color: #919191;
  margin-left: auto;
  text-align: right;
  white-space: nowrap;
  flex: 1 1 auto;
}

.isonim-terminal-output .ct-term-divider {
  width: 1px;
  height: 12px;
  background: #3a3a3a;
  flex: 0 0 auto;
}

/* Segmented Alt Screen | Lines icon switcher */
.isonim-terminal-output .ct-term-view-seg {
  display: inline-flex;
  align-items: center;
  gap: 1px;
  height: 22px;
  /* D-70: no inner padding, so each button is 20px tall (was 16). */
  padding: 0;
  border: 1px solid #3a3a3a;
  border-radius: 4px;
  background: #1b1b1b;
  box-sizing: border-box;
  flex: 0 0 auto;
}

.isonim-terminal-output .ct-term-view-seg .terminal-view-button {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 20px;   /* the global `button` flex-basis makes it 28px wide */
  height: 20px;  /* D-70: 20px, the dense floor (was 16) */
  padding: 0;
  border: 0;
  border-radius: 3px;
  background: transparent;
  color: #919191;
  cursor: pointer;
  transition: background-color 100ms ease, color 100ms ease;
}

.isonim-terminal-output .ct-term-view-seg .terminal-view-button:hover {
  color: #dddddd;
}

.isonim-terminal-output .ct-term-view-seg .terminal-view-button.active {
  background: #333333;
  color: #f3f3f3;
}

.isonim-terminal-output .terminal-live-status {
  position: absolute;
  right: 10px;
  bottom: 38px;
  z-index: 8;
  padding: 3px 8px;
  border-radius: 4px;
  background: rgba(36, 36, 36, 0.92);
  border: 1px solid rgba(253, 186, 116, 0.45);
  color: #fdba74;
  font-size: 11px;
  pointer-events: none;
}

.isonim-terminal-output .terminal-live-status:empty {
  display: none;
}
"""

  proc ensureTerminalScrubberStyles(css: cstring) {.importjs: """
    (function(css) {
      if (typeof document === 'undefined' || !document.head) return;
      var existing = document.getElementById('ct-terminal-scrubber-v2-css');
      if (existing) {
        if (existing.textContent !== css) existing.textContent = css;
        return;
      }
      var st = document.createElement('style');
      st.id = 'ct-terminal-scrubber-v2-css';
      st.textContent = css;
      document.head.appendChild(st);
    })(#)""".}

  proc setStaticSvgIconJs(host: isonim_dom.Node; svgMarkup: cstring) {.importjs: """
    (function(host, svg) {
      if (!host) return;
      host.innerHTML = svg;
    })(#, #)""".}

  proc evKey(ev: isonim_dom.Event): cstring {.importjs: "(#.key || '')".}
  proc evCtrl(ev: isonim_dom.Event): bool {.importjs: "Boolean(#.ctrlKey)".}
  proc evAlt(ev: isonim_dom.Event): bool {.importjs: "Boolean(#.altKey)".}
  proc evMeta(ev: isonim_dom.Event): bool {.importjs: "Boolean(#.metaKey)".}
  proc inputValue(n: isonim_dom.Node): cstring {.importjs: "(#.value || '')".}
  proc setInputValue(n: isonim_dom.Node; v: cstring) {.importjs: "#.value = #".}
  proc stopEvent(ev: isonim_dom.Event) {.importjs: "#.preventDefault()".}
  proc stopEventProp(ev: isonim_dom.Event) {.importjs: "#.stopPropagation()".}
  proc clickColInRow(ev: isonim_dom.Event; rowEl: isonim_dom.Node;
                     totalCols: int): int {.importjs: """
    (function(ev, rowEl, totalCols) {
      if (!rowEl || totalCols <= 0) return 0;
      var target = ev.target;
      if (target && target.getAttribute) {
        var exact = target.getAttribute('data-col');
        if (exact !== null && exact !== '') {
          var parsed = parseInt(exact, 10);
          if (!isNaN(parsed)) return Math.max(0, Math.min(totalCols - 1, parsed));
        }
      }
      var rect = rowEl.getBoundingClientRect();
      if (!rect || rect.width <= 0) return 0;
      var rel = (ev.clientX - rect.left) / rect.width;
      var col = Math.floor(rel * totalCols);
      return Math.max(0, Math.min(totalCols - 1, col));
    })(#, #, #)""".}

  proc wireDynamicPtyResizeObserver(viewport, probe, grid: isonim_dom.Node;
                                    onSize: proc(cols, rows: int)) {.importjs: """
    (function(box, probe, grid, onSize) {
      if (!box || box.__ctDynamicPtyObserved) return;
      box.__ctDynamicPtyObserved = true;
      var timer = null;
      var lastCols = 0, lastRows = 0;
      function measureNow() {
        var bw = box.clientWidth;
        var bh = box.clientHeight;
        if (bw < 60 || bh < 40) return;
        var cs = window.getComputedStyle ? window.getComputedStyle(box) : null;
        var padX = cs ? (parseFloat(cs.paddingLeft || '0') + parseFloat(cs.paddingRight || '0')) : 12;
        var padY = cs ? (parseFloat(cs.paddingTop || '0') + parseFloat(cs.paddingBottom || '0')) : 8;
        var availW = Math.max(40, bw - padX);
        var availH = Math.max(32, bh - padY);
        var cellW = 7.8, cellH = 16.25;
        if (probe) {
          var pr = probe.getBoundingClientRect();
          if (pr && pr.width > 10 && pr.height > 6) {
            cellW = pr.width / 10.0;
            cellH = pr.height;
          }
        }
        if (grid && grid.style) {
          grid.style.setProperty('--ct-cell-w', cellW.toFixed(4) + 'px');
        }
        var cols = Math.max(20, Math.min(320, Math.floor(availW / cellW)));
        var rows = Math.max(6, Math.min(120, Math.floor(availH / cellH)));
        if (cols !== lastCols || rows !== lastRows) {
          lastCols = cols;
          lastRows = rows;
          onSize(cols, rows);
        }
      }
      function scheduleMeasure() {
        if (timer) clearTimeout(timer);
        timer = setTimeout(function() {
          timer = null;
          measureNow();
        }, 50);
      }
      if (typeof ResizeObserver === 'function') {
        new ResizeObserver(function() { scheduleMeasure(); }).observe(box);
      }
      if (typeof requestAnimationFrame === 'function') {
        requestAnimationFrame(measureNow);
      } else {
        setTimeout(measureNow, 16);
      }
    })(#, #, #, #)""".}

  proc wireScrubberTrackPointer(trackEl: isonim_dom.Node;
                                onFrac: proc(frac: float; commit: bool)) {.importjs: """
    (function(track, onFrac) {
      if (!track || track.__ctTrackPointerWired) return;
      track.__ctTrackPointerWired = true;
      var dragging = false;
      var lockedRect = null;
      var rafId = 0;
      var pendingFrac = 0;
      function measureRail() {
        var rail = track.querySelector ? track.querySelector('.ct-term-track-rail') : null;
        var r = (rail || track).getBoundingClientRect();
        if (r && r.width > 0) return { left: r.left, width: r.width };
        return null;
      }
      function calcFrac(ev) {
        var r = lockedRect || measureRail();
        if (!r || r.width <= 0) return 0;
        var f = (ev.clientX - r.left) / r.width;
        return Math.max(0, Math.min(1, f));
      }
      function cancelPending() {
        if (rafId && typeof cancelAnimationFrame === 'function') {
          cancelAnimationFrame(rafId);
        }
        rafId = 0;
      }
      track.addEventListener('pointerdown', function(ev) {
        if (ev.button !== 0) return;
        ev.preventDefault();
        cancelPending();
        dragging = true;
        lockedRect = measureRail();
        if (track.setPointerCapture) {
          try { track.setPointerCapture(ev.pointerId); } catch (e) {}
        }
        onFrac(calcFrac(ev), false);
      });
      track.addEventListener('pointermove', function(ev) {
        if (!dragging) return;
        ev.preventDefault();
        pendingFrac = calcFrac(ev);
        if (typeof requestAnimationFrame === 'function') {
          if (!rafId) {
            rafId = requestAnimationFrame(function() {
              rafId = 0;
              if (dragging) onFrac(pendingFrac, false);
            });
          }
        } else {
          onFrac(pendingFrac, false);
        }
      });
      function finish(ev) {
        if (!dragging) return;
        cancelPending();
        dragging = false;
        var finalFrac = calcFrac(ev);
        lockedRect = null;
        onFrac(finalFrac, true);
      }
      track.addEventListener('pointerup', finish);
      track.addEventListener('pointercancel', finish);
    })(#, #)""".}

  proc applyKittyRgbaSrc(imgNode: isonim_dom.Node; uri: cstring) {.importjs: """
    (function(img, uri) {
      if (!img || !uri || uri.indexOf('kitty-rgba:') !== 0) return;
      var cache = window.__ctKittyRgbaCache || (window.__ctKittyRgbaCache = new Map());
      var hit = cache.get(uri);
      if (hit) { img.src = hit; return; }
      var semi = uri.indexOf(';');
      if (semi < 0) return;
      var dims = uri.slice(11, semi).split('x');
      var w = parseInt(dims[0], 10), h = parseInt(dims[1], 10);
      if (!(w > 0 && h > 0)) return;
      var b64 = uri.slice(semi + 1);
      try {
        var bin = atob(b64);
        var expected = w * h * 4;
        if (bin.length < expected) return;
        var canvas = document.createElement('canvas');
        canvas.width = w;
        canvas.height = h;
        var ctx = canvas.getContext('2d');
        if (!ctx) return;
        var imgData = ctx.createImageData(w, h);
        var dst = imgData.data;
        for (var i = 0; i < expected; i++) dst[i] = bin.charCodeAt(i) & 255;
        ctx.putImageData(imgData, 0, 0);
        var pngUrl = canvas.toDataURL('image/png');
        if (cache.size > 512) cache.clear();
        cache.set(uri, pngUrl);
        img.src = pngUrl;
      } catch (e) {}
    })(#, #)""".}

  proc syncRawRibbonScroll(ribbonEl, trackWrapEl: isonim_dom.Node;
                           pct: float) {.importjs: """
    (function(ribbon, trackWrap, pct) {
      if (!ribbon || !ribbon.querySelector) return;
      var active = ribbon.querySelector('.active[data-raw-kind="kitty"], .active[data-raw-kind="sixel"]')
                   || ribbon.querySelector('.active');
      if (!active) return;
      var anchorX = ribbon.clientWidth * 0.5;
      if (trackWrap && trackWrap.getBoundingClientRect && ribbon.getBoundingClientRect) {
        var rr = ribbon.getBoundingClientRect();
        var tr = trackWrap.getBoundingClientRect();
        if (tr.width > 0 && rr.width > 0) {
          anchorX = (tr.left - rr.left) + tr.width * Math.max(0, Math.min(1, pct / 100.0));
        }
      }
      var target = active.offsetLeft + (active.offsetWidth * 0.5) - anchorX;
      var maxScroll = Math.max(0, ribbon.scrollWidth - ribbon.clientWidth);
      ribbon.scrollLeft = Math.max(0, Math.min(maxScroll, target));
    })(#, #, #)""".}

  proc startLiveClockTicker(panelEl: isonim_dom.Node;
                            isLiveFn: proc(): bool;
                            onTickMs: proc(elapsedMs: int)) {.importjs: """
    (function(panel, isLiveFn, onTickMs) {
      if (!panel || panel.__ctClockTickerStarted) return;
      panel.__ctClockTickerStarted = true;
      var elapsed = 0;
      var lastTs = performance.now();
      var timer = setInterval(function() {
        if (!panel.isConnected) {
          clearInterval(timer);
          return;
        }
        var now = performance.now();
        var dt = now - lastTs;
        lastTs = now;
        if (isLiveFn()) {
          elapsed += Math.max(0, Math.round(dt));
          onTickMs(elapsed);
        }
      }, 100);
    })(#, #, #)""".}

  proc wireLiveGridMouseDrag(grid: isonim_dom.Node;
                             onEvt: proc(btn, col, row: int; pressed: bool)) {.importjs: """
    (function(grid, onEvt) {
      if (grid.__ctLiveMouseWired) return;
      grid.__ctLiveMouseWired = true;
      var dragging = false;
      var lastCol = -1, lastRow = -1;
      function hitCell(ev) {
        var rect = grid.getBoundingClientRect();
        var cols = parseInt(grid.getAttribute('data-cols') || '0', 10);
        var rows = parseInt(grid.getAttribute('data-rows') || '0', 10);
        if (!rect || rect.width <= 0 || rect.height <= 0 || cols <= 0 || rows <= 0) return null;
        var col = Math.floor(((ev.clientX - rect.left) / rect.width) * cols);
        var row = Math.floor(((ev.clientY - rect.top) / rect.height) * rows);
        col = Math.max(0, Math.min(cols - 1, col));
        row = Math.max(0, Math.min(rows - 1, row));
        return { col: col, row: row };
      }
      grid.addEventListener('mousedown', function(ev) {
        if (ev.button !== 0 || (ev.ctrlKey && ev.altKey)) return;
        if (grid.getAttribute('data-write') !== 'live') return;
        var c = hitCell(ev);
        if (!c) return;
        ev.preventDefault();
        dragging = true;
        lastCol = c.col; lastRow = c.row;
        onEvt(0, c.col + 1, c.row + 1, true);
      });
      window.addEventListener('mousemove', function(ev) {
        if (!dragging) return;
        if (grid.getAttribute('data-write') !== 'live') { dragging = false; return; }
        var c = hitCell(ev);
        if (!c) return;
        if (c.col !== lastCol || c.row !== lastRow) {
          lastCol = c.col; lastRow = c.row;
          onEvt(32, c.col + 1, c.row + 1, true);
        }
      });
      window.addEventListener('mouseup', function(ev) {
        if (!dragging) return;
        dragging = false;
        var c = hitCell(ev) || { col: Math.max(0, lastCol), row: Math.max(0, lastRow) };
        onEvt(0, c.col + 1, c.row + 1, false);
      });
    })(#, #)""".}

proc attachSvgIcon[R, N](r: R; host: N; iconName, svgMarkup: string) =
  mixin createElement, setAttribute, appendChild
  when defined(js):
    when N is isonim_dom.Element:
      r.setAttribute(host, "data-icon", iconName)
      setStaticSvgIconJs(isonim_dom.Node(host), cstring(svgMarkup))
      return
  let marker = r.createElement("span")
  r.setAttribute(marker, "class", "ct-svg-icon")
  r.setAttribute(marker, "data-icon", iconName)
  r.appendChild(host, marker)

proc keyToLiveBytes(key: string; ctrl, alt: bool): string =
  if ctrl and key.len == 1:
    let ch = key[0].toLowerAscii
    if ch >= 'a' and ch <= 'z':
      return $chr(ord(ch) - ord('a') + 1)
  case key
  of "Enter": "\r"
  of "Backspace": "\x7f"
  of "Tab": "\t"
  of "Escape": "\x1b"
  of "ArrowUp": "\x1b[A"
  of "ArrowDown": "\x1b[B"
  of "ArrowRight": "\x1b[C"
  of "ArrowLeft": "\x1b[D"
  of "Home": "\x1b[H"
  of "End": "\x1b[F"
  else:
    if key.len == 1 and not ctrl:
      (if alt: "\x1b" & key else: key)
    else:
      ""

proc stepKey*(vm: TerminalOutputVM; key: string): bool =
  if key == "Escape":
    if vm.cellPickerActive.val:
      vm.cancelCellPicker()
      return true
    return false
  case fieldKeyOf(key)
  of fkLeft:
    discard vm.stepByteGroup(-1)
    true
  of fkRight:
    discard vm.stepByteGroup(1)
    true
  else: false

proc valueOf[R, N](r: R; n: N): string =
  mixin fieldValueOf
  template headless(): string =
    when compiles(n.attributes): n.attributes.getOrDefault("value", "")
    else: fieldValueOf(r, n)
  template domOrHeadless(): string =
    when defined(js):
      when N is isonim_dom.Element: $inputValue(isonim_dom.Node(n))
      else: headless()
    else:
      headless()
  when defined(ctWasmCore):
    when N is FrameNode:
      r.inputValue(n)
    else:
      domOrHeadless()
  else:
    domOrHeadless()

proc setValue[R, N](r: R; n: N; v: string) =
  mixin setAttribute
  when defined(js):
    when N is isonim_dom.Element:
      setInputValue(isonim_dom.Node(n), cstring(v))
    else:
      r.setAttribute(n, "value", v)
  else:
    r.setAttribute(n, "value", v)

proc wireScreenKeys[R, N](r: R; node: N; vm: TerminalOutputVM) =
  mixin addEventListener
  when defined(js):
    when N is isonim_dom.Element:
      r.addEventListener(node, KeyDownEvent, proc(ev: isonim_dom.Event) =
        let k = $evKey(ev)
        if vm.paneMode.val == tmdLive:
          if not evMeta(ev):
            let bytes = keyToLiveBytes(k, evCtrl(ev), evAlt(ev))
            if bytes.len > 0 and vm.sendLiveInput(bytes):
              stopEvent(ev)
              stopEventProp(ev)
          return
        if stepKey(vm, k): stopEvent(ev))
    else:
      r.addEventListener(node, KeyDownEvent, proc(ev: MockEvent) =
        if stepKey(vm, ev.key): ev.preventDefault())
  elif N is MockNode or defined(ctWasmCore):
    r.addEventListener(node, KeyDownEvent, proc(ev: MockEvent) =
      if stepKey(vm, ev.key): ev.preventDefault())
  else:
    mixin KeyEvent, eventKey, preventDefault
    r.addEventListener(node, KeyDownEvent, proc(ev: KeyEvent(r)) =
      if stepKey(vm, eventKey(ev)): ev.preventDefault())

proc wireRowCellClick[R, N](r: R; rowNode: N; vm: TerminalOutputVM;
                            rowIdx, totalCols: int) =
  mixin addEventListener
  when defined(js):
    when N is isonim_dom.Element:
      r.addEventListener(rowNode, "click", proc(ev: isonim_dom.Event) =
        if vm.paneMode.val == tmdLive:
          return
        let col = clickColInRow(ev, isonim_dom.Node(rowNode), totalCols)
        vm.selectScreenCell(col, rowIdx))
    else:
      r.addEventListener(rowNode, "click", proc() =
        if vm.paneMode.val == tmdRecorded:
          vm.selectScreenCell(0, rowIdx))
  else:
    r.addEventListener(rowNode, "click", proc() =
      if vm.paneMode.val == tmdRecorded:
        vm.selectScreenCell(0, rowIdx))

proc wireOverlayClick[R, N](r: R; overlayNode: N; vm: TerminalOutputVM;
                            col, row: int) =
  mixin addEventListener
  when defined(js):
    when N is isonim_dom.Element:
      r.addEventListener(overlayNode, "click", proc(ev: isonim_dom.Event) =
        stopEventProp(ev)
        vm.selectScreenCell(col, row))
    else:
      r.addEventListener(overlayNode, "click", proc() =
        vm.selectScreenCell(col, row))
  else:
    r.addEventListener(overlayNode, "click", proc() =
      vm.selectScreenCell(col, row))

# ---------------------------------------------------------------------------
# The builder, generic over the renderer
# ---------------------------------------------------------------------------

proc el[R](r: R; tag, class: string): auto =
  mixin createElement, setAttribute
  result = r.createElement(tag)
  if class.len > 0:
    r.setAttribute(result, "class", class)

proc styledSpan[R](r: R; text: string; style: TermAttrs): auto =
  mixin createElement, setAttribute, appendChild, createTextNode
  result = r.createElement("span")
  let css = cssOf(style)
  if css.len > 0:
    r.setAttribute(result, "style", css)
  r.appendChild(result, r.createTextNode(text))

proc styleToolbarBtn[R, N](r: R; btn: N; active: bool) =
  mixin setStyle
  r.setStyle(btn, "font-size", "11px")
  r.setStyle(btn, "padding", "2px 8px")
  r.setStyle(btn, "border-radius", "4px")
  r.setStyle(btn, "cursor", "pointer")
  r.setStyle(btn, "border",
    if active: "1px solid #6366f1"
    else: "1px solid #3a3a3a")
  r.setStyle(btn, "background",
    if active: "rgba(99,102,241,0.20)"
    else: "#242424")
  r.setStyle(btn, "color", if active: "#f3f3f3" else: "#c8c8c8")

proc cellWidthCss(cells: int): string =
  if cells <= 1:
    "var(--ct-cell-w, 1ch)"
  else:
    "calc(" & $cells & " * var(--ct-cell-w, 1ch))"

proc emitAsciiChunk[R, N](r: R; rowNode: N; text: string; attrs: TermAttrs;
                          startCol, cellCount: int) =
  mixin setAttribute, setStyle, appendChild
  if text.len == 0 or cellCount <= 0:
    return
  let span = styledSpan(r, text, attrs)
  r.setAttribute(span, "class", "terminal-screen-run")
  r.setAttribute(span, "data-col-start", $startCol)
  r.setAttribute(span, "data-col-end", $(startCol + cellCount))
  r.setAttribute(span, "data-cell-count", $cellCount)
  r.setStyle(span, "width", cellWidthCss(cellCount))
  r.appendChild(rowNode, span)

proc emitSingleCellGlyph[R, N](r: R; rowNode: N; glyphText: string;
                               attrs: TermAttrs; col, cellW: int;
                               selected: bool) =
  mixin setAttribute, setStyle, appendChild
  let span = styledSpan(r, glyphText, attrs)
  r.setAttribute(span, "class",
    if selected: "terminal-cell-glyph terminal-cell-selected"
    else: "terminal-cell-glyph")
  r.setAttribute(span, "data-col", $col)
  r.setAttribute(span, "data-cell-width", $cellW)
  r.setStyle(span, "width", cellWidthCss(cellW))
  if selected:
    r.setStyle(span, "outline", "1.5px solid #818cf8")
    r.setStyle(span, "box-shadow", "0 0 8px rgba(129,140,248,0.85)")
    r.setStyle(span, "background-color", "rgba(99,102,241,0.34)")
    r.setStyle(span, "border-radius", "2px")
  r.appendChild(rowNode, span)

proc renderScreenRows[R, N](r: R; grid: N; screen: TermScreen;
                            vm: TerminalOutputVM;
                            selectedCol, selectedRow: int) =
  mixin setAttribute, setStyle, appendChild, createTextNode, addEventListener
  r.setAttribute(grid, "data-cols", $screen.cols)
  r.setAttribute(grid, "data-rows", $screen.rows)
  for row in 0 ..< screen.rows:
    let rowNode = el(r, "div", "terminal-screen-row")
    r.setAttribute(rowNode, "data-row", $row)
    var colCursor = 0
    for run in screen.screenRowRuns(row):
      let runes = toRunes(run.text)
      var asciiBuf = ""
      var asciiStart = colCursor
      var asciiCells = 0
      for ch in runes:
        let w = max(1, runeCells(ch))
        let isSelected = (row == selectedRow and
                          selectedCol >= colCursor and
                          selectedCol < colCursor + w)
        let isNonAscii = int(ch) >= 0x80
        if isSelected or isNonAscii:
          if asciiBuf.len > 0:
            emitAsciiChunk(r, rowNode, asciiBuf, run.attrs, asciiStart, asciiCells)
            asciiBuf.setLen(0)
            asciiCells = 0
          emitSingleCellGlyph(r, rowNode, $ch, run.attrs, colCursor, w, isSelected)
          colCursor += w
          asciiStart = colCursor
        else:
          if asciiBuf.len == 0:
            asciiStart = colCursor
          asciiBuf.add $ch
          asciiCells += w
          colCursor += w
      if asciiBuf.len > 0:
        emitAsciiChunk(r, rowNode, asciiBuf, run.attrs, asciiStart, asciiCells)
    wireRowCellClick[R, N](r, rowNode, vm, row, screen.cols)
    r.appendChild(grid, rowNode)

proc renderTerminalOutputPanel*[R, N](r: R; vm: TerminalOutputVM): N =
  mixin createElement, setAttribute, clearChildren, appendChild, createTextNode, setStyle, addEventListener
  when defined(js):
    when N is isonim_dom.Element:
      ensureTerminalScrubberStyles(cstring(TerminalScrubberCss))

  let panel = r.createElement("div")
  r.setAttribute(panel, "class",
                 "component-container terminal isonim-terminal-output")

  # -- Line view (takes 100% area above the constant-height scrubber dock) --
  let pre = r.createElement("pre")
  r.appendChild(panel, pre)

  # -- Screen view (Recorded & Live — ZERO CSS scaling, real PTY reflow!) --
  let screenNode = el(r, "div", "terminal-screen")
  r.setAttribute(screenNode, "tabindex", "0")

  let viewport = el(r, "div", "terminal-screen-viewport")

  let cellProbe = el(r, "span", "terminal-cell-probe")
  r.appendChild(cellProbe, r.createTextNode("MMMMMMMMMM"))
  r.appendChild(viewport, cellProbe)

  let gridWrap = el(r, "div", "terminal-screen-grid-wrap")
  let grid = el(r, "div", "terminal-screen-grid")
  when defined(js):
    when N is isonim_dom.Element:
      wireLiveGridMouseDrag(isonim_dom.Node(grid), proc(btn, col, row: int; pressed: bool) =
        if vm.paneMode.val == tmdLive:
          discard vm.sendLiveMouse(btn, col, row, pressed))
      wireDynamicPtyResizeObserver(
        isonim_dom.Node(viewport), isonim_dom.Node(cellProbe),
        isonim_dom.Node(grid),
        proc(cols, rows: int) = vm.resizePane(cols, rows))

  let graphicsLayer = el(r, "div", "terminal-graphics-layer")
  r.setStyle(graphicsLayer, "position", "absolute")
  r.setStyle(graphicsLayer, "top", "0")
  r.setStyle(graphicsLayer, "left", "0")
  r.setStyle(graphicsLayer, "right", "0")
  r.setStyle(graphicsLayer, "bottom", "0")
  r.setStyle(graphicsLayer, "pointer-events", "none")

  r.appendChild(gridWrap, grid)
  r.appendChild(gridWrap, graphicsLayer)
  r.appendChild(viewport, gridWrap)
  r.appendChild(screenNode, viewport)
  r.appendChild(panel, screenNode)

  # -- Full-pane Raw fallback (when caller explicitly selects `view == tvRaw`) --
  let rawNode = el(r, "div", "terminal-raw")
  r.setStyle(rawNode, "flex-direction", "column")
  r.setStyle(rawNode, "flex", "1 1 auto")
  r.setStyle(rawNode, "min-height", "0")
  r.setStyle(rawNode, "overflow", "hidden")

  let rawToolbar = el(r, "div", "terminal-raw-toolbar")
  r.setStyle(rawToolbar, "display", "flex")
  r.setStyle(rawToolbar, "align-items", "center")
  r.setStyle(rawToolbar, "gap", "6px")
  r.setStyle(rawToolbar, "padding", "4px 8px")
  r.setStyle(rawToolbar, "border-bottom", "1px solid #3a3a3a")
  r.setStyle(rawToolbar, "flex", "0 0 auto")

  let filterAllBtn = el(r, "button", "terminal-raw-filter-btn")
  r.setAttribute(filterAllBtn, "type", "button")
  r.setAttribute(filterAllBtn, "data-raw-filter", $rsfAll)
  r.appendChild(filterAllBtn, r.createTextNode("All"))
  r.addEventListener(filterAllBtn, "click", proc() = vm.setRawFilter(rsfAll))

  let filterOutBtn = el(r, "button", "terminal-raw-filter-btn")
  r.setAttribute(filterOutBtn, "type", "button")
  r.setAttribute(filterOutBtn, "data-raw-filter", $rsfStdout)
  r.appendChild(filterOutBtn, r.createTextNode("stdout"))
  r.addEventListener(filterOutBtn, "click", proc() = vm.setRawFilter(rsfStdout))

  let filterErrBtn = el(r, "button", "terminal-raw-filter-btn")
  r.setAttribute(filterErrBtn, "type", "button")
  r.setAttribute(filterErrBtn, "data-raw-filter", $rsfStderr)
  r.appendChild(filterErrBtn, r.createTextNode("stderr"))
  r.addEventListener(filterErrBtn, "click", proc() = vm.setRawFilter(rsfStderr))

  let hexToggleBtn = el(r, "button", "terminal-raw-hex-btn")
  r.setAttribute(hexToggleBtn, "type", "button")
  r.setAttribute(hexToggleBtn, "data-raw-hex", "toggle")
  r.appendChild(hexToggleBtn, r.createTextNode("Hex / ASCII"))
  r.addEventListener(hexToggleBtn, "click", proc() =
    vm.setRawHexMode(not vm.rawHexMode.val))

  r.appendChild(rawToolbar, filterAllBtn)
  r.appendChild(rawToolbar, filterOutBtn)
  r.appendChild(rawToolbar, filterErrBtn)
  r.appendChild(rawToolbar, hexToggleBtn)
  r.appendChild(rawNode, rawToolbar)

  let rawBody = el(r, "div", "terminal-raw-body")
  r.setStyle(rawBody, "flex", "1 1 auto")
  r.setStyle(rawBody, "min-height", "0")
  r.setStyle(rawBody, "overflow", "auto")
  r.setStyle(rawBody, "padding", "8px")
  r.setStyle(rawBody, "font-family", "\"SpaceMono\", monospace")
  r.setStyle(rawBody, "font-size", "12px")
  r.setStyle(rawBody, "line-height", "1.6")
  r.appendChild(rawNode, rawBody)
  r.appendChild(panel, rawNode)

  # -- Live status toast (only shown on offline refusal) --
  let liveStatus = el(r, "div", "terminal-live-status")
  r.appendChild(panel, liveStatus)

  # -------------------------------------------------------------------------
  # ALWAYS-PRESENT 3-SCRUBBER PRECISION TIMELINE DOCK (constant 54px = 2x27px!)
  # -------------------------------------------------------------------------
  let scrubberDock = el(r, "div", "terminal-scrubber ct-term-scrubber-dock")

  # === ROW 1: Scrubber 1 (Coarse 0%..100%, LIVE right-edge snap, Raw track replacement) + Mode Controls ===
  let scrubberBar = el(r, "div", "ct-term-scrubber-bar")

  # Scrubber 1: Coarse Scrubber track + Raw background replacement + zoom-window bracket + LIVE snap + HCR marks
  let trackWrap = el(r, "div", "ct-term-track-wrap ct-term-coarse-wrap")
  r.setAttribute(trackWrap, "role", "slider")
  r.setAttribute(trackWrap, "data-scrubber-role", "coarse")
  r.setAttribute(trackWrap, "aria-label", "Coarse terminal timeline scrubber")

  # Raw byte-event stream replaces Scrubber 1's track background when Raw is toggled ON
  let rawStrip = el(r, "div", "ct-term-raw-strip")
  let rawBgTrack = el(r, "div", "ct-term-raw-bg-track")
  r.appendChild(rawStrip, rawBgTrack)
  r.appendChild(trackWrap, rawStrip)

  let trackRail = el(r, "div", "ct-term-track-rail")
  let trackFill = el(r, "div", "ct-term-track-fill")
  let zoomWindow = el(r, "div", "ct-term-zoom-window")
  let liveZone = el(r, "div", "ct-term-track-live-zone")
  let marks = el(r, "div", "terminal-scrubber-marks")
  let hcrMarks = el(r, "div", "ct-term-hcr-marks")
  let trackThumb = el(r, "div", "ct-term-track-thumb")
  r.appendChild(trackRail, trackFill)
  r.appendChild(trackRail, zoomWindow)
  r.appendChild(trackRail, liveZone)
  r.appendChild(trackRail, marks)
  r.appendChild(trackRail, hcrMarks)
  r.appendChild(trackRail, trackThumb)
  r.appendChild(trackWrap, trackRail)

  # Synchronized accessible range input (visually hidden, keeps test & AT parity)
  let range = el(r, "input", "terminal-scrubber-range")
  r.setAttribute(range, "type", "range")
  r.setAttribute(range, "min", "0")
  r.setAttribute(range, "step", "1")
  r.appendChild(trackWrap, range)
  r.appendChild(scrubberBar, trackWrap)

  # Right-edge LIVE / REPLAY badge + tabular running/rewinding clock
  let clockPill = el(r, "button", "ct-term-clock-pill")
  r.setAttribute(clockPill, "type", "button")
  r.setAttribute(clockPill, "data-scrubber-live-snap", "true")
  r.setAttribute(clockPill, "title", "Click to snap to LIVE terminal stream")
  let clockDot = el(r, "span", "ct-term-clock-dot")
  let liveBadge = el(r, "span", "ct-term-live-badge")
  let clockTime = el(r, "span", "ct-term-clock-time")
  let clockMeta = el(r, "span", "ct-term-clock-meta")
  r.appendChild(clockPill, clockDot)
  r.appendChild(clockPill, liveBadge)
  r.appendChild(clockPill, clockTime)
  r.appendChild(clockPill, clockMeta)
  r.addEventListener(clockPill, "click", proc() =
    if vm.paneMode.val == tmdLive:
      if vm.events.val.len > 0:
        discard vm.switchToRecorded(snapshotEventIndex = vm.events.val.len - 1)
    else:
      discard vm.switchToLive())
  r.appendChild(scrubberBar, clockPill)

  let div1 = el(r, "span", "ct-term-divider")
  r.appendChild(scrubberBar, div1)

  # Compact `Alt Screen | Lines` icon segmented toggle
  let viewSeg = el(r, "div", "ct-term-view-seg")
  let screenButton = el(r, "button", "terminal-view-button")
  r.setAttribute(screenButton, "type", "button")
  r.setAttribute(screenButton, "data-view", $tvScreen)
  r.setAttribute(screenButton, "title", "Alt Screen view")
  r.setAttribute(screenButton, "aria-label", "Alt Screen view")
  attachSvgIcon[R, N](r, screenButton, "alt-screen", SvgAltScreen)
  r.addEventListener(screenButton, "click", proc() = vm.setView(tvScreen))

  let linesButton = el(r, "button", "terminal-view-button")
  r.setAttribute(linesButton, "type", "button")
  r.setAttribute(linesButton, "data-view", $tvLines)
  r.setAttribute(linesButton, "title", "Lines stream view")
  r.setAttribute(linesButton, "aria-label", "Lines stream view")
  attachSvgIcon[R, N](r, linesButton, "lines", SvgLinesView)
  r.addEventListener(linesButton, "click", proc() =
    if vm.paneMode.val == tmdLive:
      discard vm.switchToRecorded()
    vm.setView(tvLines))

  r.appendChild(viewSeg, screenButton)
  r.appendChild(viewSeg, linesButton)
  r.appendChild(scrubberBar, viewSeg)

  # Compact `Raw` toggle (replaces Coarse Scrubber track background with live raw byte events)
  let rawOverlayBtn = el(r, "button", "ct-term-pill-btn terminal-raw-overlay-btn")
  r.setAttribute(rawOverlayBtn, "type", "button")
  r.setAttribute(rawOverlayBtn, "data-raw-toggle", "overlay")
  r.setAttribute(rawOverlayBtn, "title", "Replace Coarse Scrubber track with Raw byte-event stream")
  let rawBtnIcon = el(r, "span", "ct-term-btn-icon")
  r.setStyle(rawBtnIcon, "display", "inline-flex")
  r.setStyle(rawBtnIcon, "align-items", "center")
  attachSvgIcon[R, N](r, rawBtnIcon, "raw-stream", SvgRawStream)
  r.appendChild(rawOverlayBtn, rawBtnIcon)
  r.appendChild(rawOverlayBtn, r.createTextNode("Raw"))
  r.addEventListener(rawOverlayBtn, "click", proc() = vm.toggleRawOverlay())
  r.appendChild(scrubberBar, rawOverlayBtn)

  # Compact `Cell Picker` crosshair SVG icon button (zero emoji)
  let pickerButton = el(r, "button", "ct-term-icon-btn terminal-cell-picker-button")
  r.setAttribute(pickerButton, "type", "button")
  r.setAttribute(pickerButton, "data-cell-picker", "toggle")
  r.setAttribute(pickerButton, "title", "Cell Picker: click any terminal cell to inspect Cell History")
  r.setAttribute(pickerButton, "aria-label", "Cell Picker")
  attachSvgIcon[R, N](r, pickerButton, "cell-picker", SvgCellPicker)
  r.addEventListener(pickerButton, "click", proc() = vm.toggleCellPicker())
  r.appendChild(scrubberBar, pickerButton)

  # === ROW 2: Fine 1-Step Steppers + Scrubber 2 (Precision Zoomed Vicinity) + Slider 3 (Zoom Control) ===
  let precisionBar = el(r, "div", "ct-term-precision-bar")

  # Fine 1-step byte-group steppers (`‹` / `›`)
  let stepGroup = el(r, "div", "ct-term-step-group")
  let stepPrevBtn = el(r, "button", "ct-term-icon-btn ct-term-step-prev")
  r.setAttribute(stepPrevBtn, "type", "button")
  r.setAttribute(stepPrevBtn, "data-scrubber-step", "-1")
  r.setAttribute(stepPrevBtn, "title", "Step backward 1 write (←)")
  r.setAttribute(stepPrevBtn, "aria-label", "Previous write step")
  attachSvgIcon[R, N](r, stepPrevBtn, "step-back", SvgStepBack)
  r.addEventListener(stepPrevBtn, "click", proc() = discard vm.stepByteGroup(-1))

  let stepNextBtn = el(r, "button", "ct-term-icon-btn ct-term-step-next")
  r.setAttribute(stepNextBtn, "type", "button")
  r.setAttribute(stepNextBtn, "data-scrubber-step", "1")
  r.setAttribute(stepNextBtn, "title", "Step forward 1 write (→)")
  r.setAttribute(stepNextBtn, "aria-label", "Next write step")
  attachSvgIcon[R, N](r, stepNextBtn, "step-fwd", SvgStepFwd)
  r.addEventListener(stepNextBtn, "click", proc() = discard vm.stepByteGroup(1))

  r.appendChild(stepGroup, stepPrevBtn)
  r.appendChild(stepGroup, stepNextBtn)
  r.appendChild(precisionBar, stepGroup)

  # Scrubber 2: Fine Time Scrubber (zoomed time vicinity around current cursor)
  let fineLabel = el(r, "span", "ct-term-row-label")
  r.setAttribute(fineLabel, "data-scrubber-label", "fine")
  r.setAttribute(fineLabel, "title", "Fine time scrubber within active precision window")
  r.appendChild(fineLabel, r.createTextNode("Fine"))
  r.appendChild(precisionBar, fineLabel)

  let precStartLbl = el(r, "span", "ct-term-precision-bound is-start")
  r.appendChild(precisionBar, precStartLbl)

  let precWrap = el(r, "div", "ct-term-track-wrap ct-term-precision-wrap")
  r.setAttribute(precWrap, "role", "slider")
  r.setAttribute(precWrap, "data-scrubber-role", "precision")
  r.setAttribute(precWrap, "aria-label", "Fine terminal timeline scrubber")
  let precRail = el(r, "div", "ct-term-track-rail")
  let precFill = el(r, "div", "ct-term-track-fill")
  let precTicks = el(r, "div", "ct-term-precision-ticks")
  let precThumb = el(r, "div", "ct-term-track-thumb")
  r.appendChild(precRail, precFill)
  r.appendChild(precRail, precTicks)
  r.appendChild(precRail, precThumb)
  r.appendChild(precWrap, precRail)
  let precRange = el(r, "input", "terminal-precision-range")
  r.setAttribute(precRange, "type", "range")
  r.setAttribute(precRange, "min", "0")
  r.setAttribute(precRange, "step", "1")
  r.appendChild(precWrap, precRange)
  r.appendChild(precisionBar, precWrap)

  let precEndLbl = el(r, "span", "ct-term-precision-bound is-end")
  r.appendChild(precisionBar, precEndLbl)

  let div2 = el(r, "span", "ct-term-divider")
  r.appendChild(precisionBar, div2)

  # Slider 3: Precision time-window span control (controls Fine scrubber granularity)
  let zoomGroup = el(r, "div", "ct-term-zoom-group")
  let zoomIcon = el(r, "span", "ct-term-zoom-icon")
  r.setAttribute(zoomIcon, "title", "Time-window precision span")
  attachSvgIcon[R, N](r, zoomIcon, "precision", SvgPrecision)
  r.appendChild(zoomGroup, zoomIcon)

  let precCtrlLabel = el(r, "span", "ct-term-row-label")
  r.setAttribute(precCtrlLabel, "data-scrubber-label", "precision")
  r.setAttribute(precCtrlLabel, "title", "Adjust time-window span of the Fine scrubber")
  r.appendChild(precCtrlLabel, r.createTextNode("Precision"))
  r.appendChild(zoomGroup, precCtrlLabel)

  let zoomWrap = el(r, "div", "ct-term-zoom-wrap")
  r.setAttribute(zoomWrap, "role", "slider")
  r.setAttribute(zoomWrap, "data-scrubber-role", "zoom")
  r.setAttribute(zoomWrap, "aria-label", "Time-window precision level")
  r.setAttribute(zoomWrap, "title", "Adjust Fine scrubber time-window precision")
  let zoomRail = el(r, "div", "ct-term-track-rail")
  let zoomFill = el(r, "div", "ct-term-track-fill")
  let zoomThumb = el(r, "div", "ct-term-track-thumb")
  r.appendChild(zoomRail, zoomFill)
  r.appendChild(zoomRail, zoomThumb)
  r.appendChild(zoomWrap, zoomRail)
  let zoomRange = el(r, "input", "terminal-zoom-range")
  r.setAttribute(zoomRange, "type", "range")
  r.setAttribute(zoomRange, "min", "0")
  r.setAttribute(zoomRange, "max", "100")
  r.setAttribute(zoomRange, "step", "1")
  r.appendChild(zoomWrap, zoomRange)
  r.appendChild(zoomGroup, zoomWrap)

  let zoomLabel = el(r, "span", "ct-term-zoom-label")
  r.appendChild(zoomGroup, zoomLabel)
  r.appendChild(precisionBar, zoomGroup)

  r.appendChild(scrubberDock, scrubberBar)
  r.appendChild(scrubberDock, precisionBar)
  r.appendChild(panel, scrubberDock)

  # Wire range inputs + pointer drags for all 3 scrubbers
  r.addEventListener(range, "input", proc() =
    let v = valueOf[R, N](r, range)
    if v.len > 0:
      try: vm.scrubToSlot(parseInt(v)) except ValueError: discard)
  r.addEventListener(range, "change", proc() =
    let v = valueOf[R, N](r, range)
    if v.len > 0:
      try: vm.scrubToSlot(parseInt(v)) except ValueError: discard
    if vm.paneMode.val == tmdRecorded:
      discard vm.releaseScrub())

  r.addEventListener(precRange, "input", proc() =
    let v = valueOf[R, N](r, precRange)
    if v.len > 0:
      try: vm.scrubToSlot(parseInt(v), recenterPrecision = false) except ValueError: discard)
  r.addEventListener(precRange, "change", proc() =
    let v = valueOf[R, N](r, precRange)
    if v.len > 0:
      try: vm.scrubToSlot(parseInt(v), recenterPrecision = false) except ValueError: discard
    if vm.paneMode.val == tmdRecorded:
      discard vm.releaseScrub())

  r.addEventListener(zoomRange, "input", proc() =
    let v = valueOf[R, N](r, zoomRange)
    if v.len > 0:
      try: vm.setPrecisionZoom(float(parseInt(v)) / 100.0) except ValueError: discard)

  when defined(js):
    when N is isonim_dom.Element:
      # Scrubber 1: Coarse pointer drag (exact 1:1 bijection with scrubberProgressPct;
      # only the far-right LIVE zone >= 0.985 snaps to LIVE, with zero track resize!)
      wireScrubberTrackPointer(isonim_dom.Node(trackWrap), proc(frac: float; commit: bool) =
        if vm.captureLiveHistory:
          vm.materializeLiveHistory()
        let slot = vm.coarseSlotForFrac(frac)
        vm.scrubToSlot(slot, recenterPrecision = true)
        if commit and vm.paneMode.val == tmdRecorded:
          discard vm.releaseScrub())

      # Scrubber 2: Precision zoomed-vicinity pointer drag
      wireScrubberTrackPointer(isonim_dom.Node(precWrap), proc(frac: float; commit: bool) =
        vm.scrubPrecisionFrac(frac)
        if commit and vm.paneMode.val == tmdRecorded:
          discard vm.releaseScrub())

      # Slider 3: Zoom / Precision window width pointer drag
      wireScrubberTrackPointer(isonim_dom.Node(zoomWrap), proc(frac: float; commit: bool) =
        discard commit
        vm.setPrecisionZoom(frac))

      startLiveClockTicker(
        isonim_dom.Node(panel),
        proc(): bool = vm.paneMode.val == tmdLive,
        proc(elapsedMs: int) = vm.setLiveElapsedMs(int64(elapsedMs)))

  wireScreenKeys[R, N](r, screenNode, vm)

  let overlay = el(r, "div", "empty-overlay")
  let overlayText = r.createTextNode("")
  r.appendChild(overlay, overlayText)
  r.appendChild(panel, overlay)

  # -- View visibility & unified scrubber state effect --
  createRenderEffect proc() =
    let offered = vm.screenOffered.val
    let view = vm.view.val
    let paneMode = vm.paneMode.val
    let pickerOn = vm.cellPickerActive.val
    let rawOn = vm.rawOverlayOpen.val
    let isLive = paneMode == tmdLive
    let screenShown = isLive or (offered and view == tvScreen)
    let rawFullShown = (not isLive) and view == tvRaw
    let lineShown = (not isLive) and (not screenShown) and (not rawFullShown)

    r.setStyle(screenButton, "display",
      if offered or isLive: "inline-flex" else: "none")
    r.setAttribute(screenButton, "class", "terminal-view-button" &
                   (if screenShown: " active" else: ""))
    r.setAttribute(linesButton, "class", "terminal-view-button" &
                   (if lineShown: " active" else: ""))

    r.setAttribute(rawOverlayBtn, "class",
      "ct-term-pill-btn terminal-raw-overlay-btn" &
      (if rawOn or rawFullShown: " active" else: ""))
    r.setAttribute(rawOverlayBtn, "aria-pressed",
      if rawOn or rawFullShown: "true" else: "false")
    r.setAttribute(scrubberBar, "class",
      "ct-term-scrubber-bar" & (if rawOn: " raw-translucent" else: ""))
    r.setAttribute(rawStrip, "class",
      "ct-term-raw-strip" & (if rawOn: " is-open" else: ""))

    r.setAttribute(pickerButton, "class",
      "ct-term-icon-btn terminal-cell-picker-button" &
      (if pickerOn: " active" else: ""))
    r.setAttribute(pickerButton, "aria-pressed", if pickerOn: "true" else: "false")
    r.setAttribute(grid, "data-cell-picker", if pickerOn: "on" else: "off")
    r.setStyle(grid, "cursor", if pickerOn: "crosshair" else: "default")

    r.setAttribute(viewport, "class",
      "terminal-screen-viewport" & (if not isLive: " is-recorded-scroll" else: ""))

    r.clearChildren(liveStatus)
    let msg = vm.liveStatusMessage.val
    if msg.len > 0:
      r.appendChild(liveStatus, r.createTextNode(msg))

    r.setStyle(pre, "display", displayIf(lineShown))
    r.setStyle(screenNode, "display", if screenShown: "flex" else: "none")
    r.setStyle(rawNode, "display", if rawFullShown: "flex" else: "none")
    r.setAttribute(panel, "data-terminal-view",
                   (if isLive: "live"
                    elif screenShown: $tvScreen
                    elif rawFullShown: $tvRaw
                    else: $tvLines))
    r.setAttribute(panel, "data-pane-mode", $paneMode)
    r.setAttribute(panel, "data-raw-overlay", if rawOn: "on" else: "off")

  createRenderEffect proc() =
    let isLive = vm.paneMode.val == tmdLive
    let empty = (not isLive) and vm.lineCount() == 0 and vm.events.val.len == 0
    r.setStyle(overlay, "display", displayIf(empty))
    r.clearChildren(overlay)
    r.appendChild(overlay, r.createTextNode(emptyOverlayText(vm)))

  # -- Line view render effect --
  createRenderEffect proc() =
    let lines = vm.lines.val
    let focus = vm.currentRRTicks.val
    r.clearChildren(pre)
    for line in lines:
      let lineNode = el(r, "div", "terminal-line")
      r.setAttribute(lineNode, "id", "terminal-line-" & $line.lineIndex)
      if line.fragments.len > 0:
        r.setAttribute(lineNode, "data-last-event-index",
                       $line.fragments[^1].eventIndex)
      for frag in line.fragments:
        let fragNode = el(r, "div", fragmentClass(focus, frag.rrTicks))
        r.setAttribute(fragNode, "data-event-index", $frag.eventIndex)
        let content = r.createElement("div")
        r.appendChild(content, styledSpan(r, frag.text, frag.style))
        r.appendChild(fragNode, content)
        r.appendChild(lineNode, fragNode)
      r.appendChild(pre, lineNode)

  # -- 3-Scrubber (Coarse + Precision + Zoom), clock, screen marks & HCR markers render effect --
  createRenderEffect proc() =
    let isLive = vm.paneMode.val == tmdLive
    let n = vm.events.val.len
    let write = vm.shownWrite.val
    let maxSlot = vm.scrubberMaxSlot()
    let curSlot = vm.scrubberCurrentSlot()
    let pct = scrubberProgressPct(vm)
    let zoomVal = vm.precisionZoom.val
    let win = vm.precisionWindowRange()
    let precPct = vm.precisionProgressPct()
    let elapsed = vm.liveElapsedMs.val
    let hcrs = vm.hcrMarkers.val
    discard vm.scrubPreview.val
    discard vm.hasLiveProcess.val
    discard elapsed

    # Scrubber 1: Coarse Scrubber
    r.setAttribute(trackWrap, "class",
      "ct-term-track-wrap ct-term-coarse-wrap" & (if isLive: " is-live" else: " is-replay"))
    r.setAttribute(trackWrap, "aria-valuemin", "0")
    r.setAttribute(trackWrap, "aria-valuemax", $maxSlot)
    r.setAttribute(trackWrap, "aria-valuenow", $curSlot)
    r.setStyle(liveZone, "display", if vm.canSnapLive(): "block" else: "none")
    r.setStyle(trackFill, "width", formatFloat(pct, ffDecimal, 2) & "%")
    r.setStyle(trackThumb, "left", formatFloat(pct, ffDecimal, 2) & "%")

    # Zoom-window bracket on Scrubber 1 showing Scrubber 2's active zoomed range
    if maxSlot > 0 and win.span > 0 and win.span < maxSlot:
      let loPct = 100.0 * clamp(float(win.lo) / float(maxSlot), 0.0, 1.0)
      let hiPct = 100.0 * clamp(float(win.hi) / float(maxSlot), 0.0, 1.0)
      r.setStyle(zoomWindow, "display", "block")
      r.setStyle(zoomWindow, "left", formatFloat(loPct, ffDecimal, 2) & "%")
      r.setStyle(zoomWindow, "width", formatFloat(max(2.0, hiPct - loPct), ffDecimal, 2) & "%")
    else:
      r.setStyle(zoomWindow, "display", "none")

    r.setAttribute(range, "max", $maxSlot)
    setValue[R, N](r, range, $curSlot)
    r.setAttribute(range, "value", $curSlot)

    # Scrubber 2: Precision Scrubber (zoomed vicinity `[win.lo .. win.hi]`)
    r.setAttribute(precWrap, "class",
      "ct-term-track-wrap ct-term-precision-wrap" & (if isLive: " is-live" else: " is-replay"))
    r.setAttribute(precWrap, "aria-valuemin", $win.lo)
    r.setAttribute(precWrap, "aria-valuemax", $win.hi)
    r.setAttribute(precWrap, "aria-valuenow", $curSlot)
    r.setAttribute(precWrap, "data-window-lo", $win.lo)
    r.setAttribute(precWrap, "data-window-hi", $win.hi)
    r.setStyle(precFill, "width", formatFloat(precPct, ffDecimal, 2) & "%")
    r.setStyle(precThumb, "left", formatFloat(precPct, ffDecimal, 2) & "%")
    r.setAttribute(precRange, "min", $win.lo)
    r.setAttribute(precRange, "max", $win.hi)
    setValue[R, N](r, precRange, $curSlot)
    r.setAttribute(precRange, "value", $curSlot)

    r.clearChildren(precStartLbl)
    r.clearChildren(precEndLbl)
    if n > 0:
      r.appendChild(precStartLbl, r.createTextNode($(win.lo + 1)))
      let endDisp = if isLive and win.hi >= n: "LIVE" else: $(min(n, win.hi + 1))
      r.appendChild(precEndLbl, r.createTextNode(endDisp))
    else:
      r.appendChild(precStartLbl, r.createTextNode("0"))
      r.appendChild(precEndLbl, r.createTextNode("0"))

    # Individual write micro-ticks along Precision Scrubber when zoomed in (<= 24 writes)
    r.clearChildren(precTicks)
    if win.span > 0 and win.span <= 24:
      for k in 0 .. win.span:
        let tick = el(r, "span", "ct-term-precision-tick")
        let tPct = 100.0 * (float(k) / float(win.span))
        r.setStyle(tick, "left", formatFloat(tPct, ffDecimal, 2) & "%")
        r.appendChild(precTicks, tick)

    # Slider 3: Zoom / Precision window control
    let zoomPct = 100.0 * clamp(zoomVal, 0.0, 1.0)
    let zoomInt = int(round(zoomPct))
    r.setAttribute(zoomWrap, "aria-valuemin", "0")
    r.setAttribute(zoomWrap, "aria-valuemax", "100")
    r.setAttribute(zoomWrap, "aria-valuenow", $zoomInt)
    r.setStyle(zoomFill, "width", formatFloat(zoomPct, ffDecimal, 2) & "%")
    r.setStyle(zoomThumb, "left", formatFloat(zoomPct, ffDecimal, 2) & "%")
    setValue[R, N](r, zoomRange, $zoomInt)
    r.setAttribute(zoomRange, "value", $zoomInt)
    r.clearChildren(zoomLabel)
    let spanTxt = if win.span > 0: $(win.span) & "w" else: "1w"
    r.appendChild(zoomLabel, r.createTextNode(spanTxt))

    # Clock + LIVE/REPLAY pill
    r.setAttribute(clockPill, "class",
      "ct-term-clock-pill" & (if isLive: " is-live" else: " is-replay"))
    r.clearChildren(liveBadge)
    r.appendChild(liveBadge, r.createTextNode(if isLive: "LIVE" else: "REPLAY"))
    r.clearChildren(clockTime)
    r.appendChild(clockTime, r.createTextNode(formatScrubberClock(vm.displayedClockMs())))
    r.clearChildren(clockMeta)
    if not isLive and n > 0:
      let dispW = if write < 0: 0 else: write + 1
      r.appendChild(clockMeta, r.createTextNode($dispW & "/" & $n))

    # Screen transition marks
    r.clearChildren(marks)
    if not vm.screen.isNil:
      let denom = float(max(1, maxSlot))
      for m in vm.screen.marks:
        let mark = el(r, "span", "terminal-scrubber-mark")
        r.setAttribute(mark, "data-kind", $m.kind)
        r.setAttribute(mark, "data-write", $m.write)
        r.setAttribute(mark, "title", markTitle(m.kind) & " (write " &
                       $(m.write + 1) & ")")
        let mPct = 100.0 * clamp(float(m.write) / denom, 0.0, 1.0)
        r.setStyle(mark, "left", formatFloat(mPct, ffDecimal, 2) & "%")
        r.setStyle(mark, "background-color",
                   case m.kind
                   of smClear: "rgba(250, 204, 21, 0.65)"
                   of smAltEnter: "rgba(165, 180, 252, 0.55)"
                   of smAltLeave: "rgba(74, 222, 128, 0.65)"
                   of smResize: "rgba(167, 139, 250, 0.72)")
        r.appendChild(marks, mark)

    # Live HCR event markers on the scrubber track
    r.clearChildren(hcrMarks)
    for hm in hcrs:
      let marker = el(r, "span", "ct-term-hcr-mark")
      r.setAttribute(marker, "data-hcr-gen", $hm.generation)
      r.setAttribute(marker, "data-hcr-symbol", hm.symbol)
      r.setAttribute(marker, "title",
        hm.label & " (" & formatScrubberClock(hm.elapsedMs) & ")")
      let hPct = 100.0 * clamp(hm.fraction, 0.04, 0.96)
      r.setStyle(marker, "left", formatFloat(hPct, ffDecimal, 2) & "%")
      r.appendChild(hcrMarks, marker)

  proc renderGraphicsLayer(scr: TermScreen; liveMode: bool) =
    # Kitty APC / Sixel DCS graphics overlays (§5.4) — composited in BOTH
    # Live PTY mode (real PNG raster over reserved cells, click-through to PTY)
    # and Recorded Replay mode (real PNG raster or fallback card, click -> Cell History).
    if scr.graphics.len == 0:
      return
    for g in scr.graphics:
      let gx = g.col
      let gy = g.row
      let card = el(r, "div", "terminal-graphics-overlay")
      r.setAttribute(card, "data-graphics-protocol", $g.protocol)
      r.setAttribute(card, "data-col", $gx)
      r.setAttribute(card, "data-row", $gy)
      r.setAttribute(card, "data-cols", $g.cols)
      r.setAttribute(card, "data-rows", $g.rows)
      r.setAttribute(card, "title",
        if liveMode: g.summary
        else: g.summary & " — click to inspect Cell History")
      let leftPct = 100.0 * float(gx) / float(max(1, scr.cols))
      let topPct = 100.0 * float(gy) / float(max(1, scr.rows))
      let widthPct = 100.0 * float(max(1, g.cols)) / float(max(1, scr.cols))
      let heightPct = 100.0 * float(max(1, g.rows)) / float(max(1, scr.rows))
      r.setStyle(card, "position", "absolute")
      r.setStyle(card, "left", formatFloat(leftPct, ffDecimal, 2) & "%")
      r.setStyle(card, "top", formatFloat(topPct, ffDecimal, 2) & "%")
      r.setStyle(card, "width", formatFloat(widthPct, ffDecimal, 2) & "%")
      r.setStyle(card, "height", formatFloat(heightPct, ffDecimal, 2) & "%")
      r.setStyle(card, "box-sizing", "border-box")
      if g.imageDataUri.len > 0:
        r.setAttribute(card, "data-has-image", "true")
        r.setStyle(card, "pointer-events", if liveMode: "none" else: "auto")
        r.setStyle(card, "cursor", if liveMode: "default" else: "pointer")
        r.setStyle(card, "background", "transparent")
        r.setStyle(card, "border", "none")
        r.setStyle(card, "overflow", "hidden")
        r.setStyle(card, "display", "flex")
        r.setStyle(card, "align-items", "center")
        r.setStyle(card, "justify-content", "center")
        let img = el(r, "img", "terminal-graphics-img")
        if g.imageDataUri.startsWith("kitty-rgba:"):
          when defined(js):
            when N is isonim_dom.Element:
              applyKittyRgbaSrc(isonim_dom.Node(img), cstring(g.imageDataUri))
            else:
              r.setAttribute(img, "src", g.imageDataUri)
          else:
            r.setAttribute(img, "src", g.imageDataUri)
        else:
          r.setAttribute(img, "src", g.imageDataUri)
        r.setAttribute(img, "alt", g.summary)
        r.setStyle(img, "width", "100%")
        r.setStyle(img, "height", "100%")
        r.setStyle(img, "object-fit",
          if g.rows == 1 and g.cols >= 4: "fill" else: "contain")
        r.setStyle(img, "display", "block")
        r.setStyle(img, "pointer-events", "none")
        r.appendChild(card, img)
      else:
        r.setStyle(card, "pointer-events", if liveMode: "none" else: "auto")
        r.setStyle(card, "cursor", if liveMode: "default" else: "pointer")
        r.setStyle(card, "border", "1px solid rgba(34,211,238,0.85)")
        r.setStyle(card, "background", "rgba(34,211,238,0.14)")
        r.setStyle(card, "border-radius", "4px")
        r.setStyle(card, "display", "flex")
        r.setStyle(card, "align-items", "center")
        r.setStyle(card, "justify-content", "center")
        r.setStyle(card, "font-size", "11px")
        r.setStyle(card, "color", "#cffafe")
        r.appendChild(card, r.createTextNode(g.summary))
      if not liveMode:
        wireOverlayClick[R, N](r, card, vm, gx, gy)
      r.appendChild(graphicsLayer, card)

  # -- Screen grid & graphics overlays render effect (NO CSS SCALING!) --
  createRenderEffect proc() =
    let offered = vm.screenOffered.val
    let paneMode = vm.paneMode.val
    let isLive = paneMode == tmdLive
    let shown = isLive or (offered and vm.view.val == tvScreen)
    let write = vm.shownWrite.val
    let selCol = vm.selectedCellCol.val
    let selRow = vm.selectedCellRow.val
    discard vm.scrubPreview.val
    discard vm.liveVersion.val
    discard vm.paneCols.val
    discard vm.paneRows.val
    r.clearChildren(grid)
    r.clearChildren(graphicsLayer)
    if not shown:
      return
    if isLive:
      let liveScr =
        if not vm.liveModel.isNil: vm.liveModel.liveScreen
        else: newTermScreen(vm.paneCols.val, vm.paneRows.val)
      r.setAttribute(grid, "data-write", "live")
      renderScreenRows[R, N](r, grid, liveScr, vm, -1, -1)
      renderGraphicsLayer(liveScr, liveMode = true)
      return
    if vm.screen.isNil:
      return
    let screen = vm.shownScreen()
    r.setAttribute(grid, "data-write", $write)
    renderScreenRows[R, N](r, grid, screen, vm, selCol, selRow)
    renderGraphicsLayer(screen, liveMode = false)

  # -- Raw byte-event stream rendered AS THE BACKGROUND OF THE SCRUBBER ITSELF --
  createRenderEffect proc() =
    let rawOn = vm.rawOverlayOpen.val
    let focus = vm.currentRRTicks.val
    let shownW = vm.shownWrite.val
    let pct = scrubberProgressPct(vm)
    discard vm.events.val
    discard vm.rawFilter.val
    r.clearChildren(rawBgTrack)
    if not rawOn:
      return
    let tokens = vm.rawTokens()
    # Center the 140-token Raw background window around the active write (or latest
    # Kitty/Sixel graphic chunk in that write) so scrubbing pans smoothly and highlights
    # the exact raw byte event directly behind the translucent scrubber thumb!
    var anchorIdx = -1
    if shownW >= 0:
      for idx, t in tokens:
        if t.eventIndex == shownW:
          if anchorIdx < 0: anchorIdx = idx
          if t.kind in {rtKittyGraphics, rtSixelGraphics}:
            anchorIdx = idx
            break
    let winStart =
      if anchorIdx >= 0: max(0, min(anchorIdx - 24, max(0, tokens.len - 140)))
      else: 0
    let winEnd = min(tokens.len, winStart + 140)
    for i in winStart ..< winEnd:
      let tok = tokens[i]
      let tokIdx = i
      let isCurWrite = (shownW >= 0 and tok.eventIndex == shownW)
      let tense = if isCurWrite: "active" else: $rawTokenTense(focus, tok)
      if tok.kind == rtText:
        let cleanTxt = tok.pill.replace("\n", "↵").replace("\r", "")
        let displayTxt = if cleanTxt.len > 18: cleanTxt[0 ..< 18] & "…" else: cleanTxt
        if displayTxt.len > 0:
          let sp = el(r, "span", "terminal-raw-text " & tense)
          r.setAttribute(sp, "data-raw-token-index", $tokIdx)
          r.setAttribute(sp, "data-event-index", $tok.eventIndex)
          r.addEventListener(sp, "click", proc() = discard vm.clickRawToken(tokIdx))
          r.appendChild(sp, r.createTextNode(displayTxt))
          r.appendChild(rawBgTrack, sp)
      else:
        let colors = rawPillColors(tok.kind)
        let pill = el(r, "button", "terminal-raw-pill " & tense)
        r.setAttribute(pill, "type", "button")
        r.setAttribute(pill, "data-raw-kind", rawKindSlug(tok.kind))
        r.setAttribute(pill, "data-raw-token-index", $tokIdx)
        r.setAttribute(pill, "data-event-index", $tok.eventIndex)
        r.setAttribute(pill, "title",
          "Event " & $tok.eventIndex & " · offset " & $tok.byteOffset &
          " (" & $tok.byteLen & "B) — click to seek")
        r.setStyle(pill, "background", colors.bg)
        r.setStyle(pill, "color", colors.fg)
        r.setStyle(pill, "border", "1px solid " & colors.border)
        if tok.sgrSwatchHex.len > 0:
          let dot = el(r, "span", "terminal-raw-sgr-swatch")
          r.setStyle(dot, "display", "inline-block")
          r.setStyle(dot, "width", "6px")
          r.setStyle(dot, "height", "6px")
          r.setStyle(dot, "border-radius", "50%")
          r.setStyle(dot, "background", tok.sgrSwatchHex)
          r.appendChild(pill, dot)
        let shortPill = if tok.pill.len > 24: tok.pill[0 ..< 24] & "…" else: tok.pill
        r.appendChild(pill, r.createTextNode(shortPill))
        r.addEventListener(pill, "click", proc() = discard vm.clickRawToken(tokIdx))
        r.appendChild(rawBgTrack, pill)

    when defined(js):
      when N is isonim_dom.Element:
        syncRawRibbonScroll(isonim_dom.Node(rawBgTrack),
                            isonim_dom.Node(trackWrap), pct)

  # -- Full-pane Raw view render effect (when `view == tvRaw`) --
  createRenderEffect proc() =
    let rawShown = vm.paneMode.val == tmdRecorded and vm.view.val == tvRaw
    let filt = vm.rawFilter.val
    let hexMode = vm.rawHexMode.val
    let focus = vm.currentRRTicks.val
    discard vm.events.val
    styleToolbarBtn[R, N](r, filterAllBtn, filt == rsfAll)
    styleToolbarBtn[R, N](r, filterOutBtn, filt == rsfStdout)
    styleToolbarBtn[R, N](r, filterErrBtn, filt == rsfStderr)
    styleToolbarBtn[R, N](r, hexToggleBtn, hexMode)
    r.clearChildren(rawBody)
    if not rawShown:
      return
    if hexMode:
      let rows = vm.rawHexRows()
      for hrow in rows:
        let evIdx = hrow.eventIndex
        let rowEl = el(r, "div", "terminal-raw-hex-row " &
                       fragmentClass(focus, hrow.rrTicks))
        r.setAttribute(rowEl, "data-event-index", $evIdx)
        r.setAttribute(rowEl, "data-stream", if hrow.stdout: "stdout" else: "stderr")
        r.setStyle(rowEl, "display", "flex")
        r.setStyle(rowEl, "gap", "10px")
        r.setStyle(rowEl, "cursor", "pointer")
        r.setStyle(rowEl, "white-space", "pre")
        r.addEventListener(rowEl, "click", proc() = vm.jumpToEvent(evIdx))
        let offEl = el(r, "span", "terminal-raw-hex-offset")
        r.setStyle(offEl, "opacity", "0.6")
        r.appendChild(offEl, r.createTextNode(
          (if hrow.stdout: "out " else: "err ") &
          "0x" & toHex(hrow.byteOffset, 4).toLowerAscii))
        let hexEl = el(r, "span", "terminal-raw-hex-bytes")
        r.setStyle(hexEl, "color", if hrow.hasEscape: "#a5b4fc" else: "inherit")
        r.appendChild(hexEl, r.createTextNode(hrow.hexText))
        let ascEl = el(r, "span", "terminal-raw-hex-ascii")
        r.setStyle(ascEl, "opacity", "0.85")
        r.appendChild(ascEl, r.createTextNode("|" & hrow.asciiText & "|"))
        r.appendChild(rowEl, offEl)
        r.appendChild(rowEl, hexEl)
        r.appendChild(rowEl, ascEl)
        r.appendChild(rawBody, rowEl)
    else:
      let tokens = vm.rawTokens()
      let streamWrap = el(r, "div", "terminal-raw-stream")
      r.setStyle(streamWrap, "display", "flex")
      r.setStyle(streamWrap, "flex-wrap", "wrap")
      r.setStyle(streamWrap, "align-items", "center")
      r.setStyle(streamWrap, "gap", "3px")
      for i, tok in tokens:
        let tokIdx = i
        let tense = $rawTokenTense(focus, tok)
        if tok.kind == rtText:
          let sp = el(r, "span", "terminal-raw-text " & tense)
          r.setAttribute(sp, "data-raw-token-index", $tokIdx)
          r.setAttribute(sp, "data-event-index", $tok.eventIndex)
          r.setStyle(sp, "white-space", "pre-wrap")
          r.setStyle(sp, "cursor", "pointer")
          r.addEventListener(sp, "click", proc() = discard vm.clickRawToken(tokIdx))
          r.appendChild(sp, r.createTextNode(tok.pill))
          r.appendChild(streamWrap, sp)
        else:
          let colors = rawPillColors(tok.kind)
          let pill = el(r, "button", "terminal-raw-pill " & tense)
          r.setAttribute(pill, "type", "button")
          r.setAttribute(pill, "data-raw-kind", rawKindSlug(tok.kind))
          r.setAttribute(pill, "data-raw-token-index", $tokIdx)
          r.setAttribute(pill, "data-event-index", $tok.eventIndex)
          r.setAttribute(pill, "title",
            "Event " & $tok.eventIndex & " · offset " & $tok.byteOffset &
            " (" & $tok.byteLen & "B) — click to jump")
          r.setStyle(pill, "background", colors.bg)
          r.setStyle(pill, "color", colors.fg)
          r.setStyle(pill, "border", "1px solid " & colors.border)
          if tok.sgrSwatchHex.len > 0:
            let dot = el(r, "span", "terminal-raw-sgr-swatch")
            r.setStyle(dot, "display", "inline-block")
            r.setStyle(dot, "width", "8px")
            r.setStyle(dot, "height", "8px")
            r.setStyle(dot, "border-radius", "50%")
            r.setStyle(dot, "background", tok.sgrSwatchHex)
            r.setStyle(dot, "border", "1px solid rgba(255,255,255,0.4)")
            r.appendChild(pill, dot)
          r.appendChild(pill, r.createTextNode(tok.pill))
          r.addEventListener(pill, "click", proc() = discard vm.clickRawToken(tokIdx))
          r.appendChild(streamWrap, pill)
      r.appendChild(rawBody, streamWrap)

  panel

# ---------------------------------------------------------------------------
# The browser's half
# ---------------------------------------------------------------------------

when defined(js):
  proc terminalPreOf(panel: JsObject): JsObject {.importjs:
    "(#.querySelector(':scope > pre') || null)".}
  proc setStyles(el: JsObject; name, value: cstring) {.importjs:
    "#.style.setProperty(#, #)".}
  proc firstLineHeight(el: JsObject): float {.importjs:
    "(function(e){const l=e.querySelector('.terminal-line');return l ? l.getBoundingClientRect().height : 0;})(#)".}
  proc scrollTopOf(el: JsObject): float {.importjs: "#.scrollTop".}
  proc clientHeightOf(el: JsObject): float {.importjs: "#.clientHeight".}
  proc onScrollOrResize(el: JsObject; cb: proc()) {.importjs: """
    (function(e, cb) {
      e.addEventListener('scroll', function() { cb(); }, {passive: true});
      if (typeof ResizeObserver === 'function')
        new ResizeObserver(function() { cb(); }).observe(e);
    })(#, #)""".}

  const FallbackLineHeightPx = 18.0
  const
    LinesAboveProperty = cstring"--ct-terminal-lines-above"
    LinesBelowProperty = cstring"--ct-terminal-lines-below"

  proc decorateTerminalOutput*(panel: isonim_dom.Element;
                               vm: TerminalOutputVM) =
    let p = cast[JsObject](panel)
    let pre = terminalPreOf(p)
    if pre.isNil:
      return
    setStyles(p, "display", "flex")
    setStyles(p, "flex-direction", "column")
    setStyles(pre, "flex", "1 1 auto")
    setStyles(pre, "min-height", "0")
    setStyles(pre, "overflow-y", "auto")
    proc lineHeight(): float =
      let h = firstLineHeight(pre)
      if h > 0.0: h else: FallbackLineHeightPx
    discard attachListScrubber(pre, p,
      total = proc(): int = vm.lineCount(),
      current = proc(): int = vm.currentLine(),
      rowHeight = lineHeight,
      paneId = "terminalOutput")
    createEffect proc() =
      let held = vm.lines.val.len
      let start = vm.linesStart.val
      let total = vm.lineCount()
      let h = lineHeight()
      if vm.windowed:
        setStyles(pre, LinesAboveProperty, cstring($(float(start) * h) & "px"))
        setStyles(pre, LinesBelowProperty,
                  cstring($(float(max(0, total - start - held)) * h) & "px"))
      else:
        setStyles(pre, LinesAboveProperty, "0px")
        setStyles(pre, LinesBelowProperty, "0px")
    discard attachHorizontalScrubber(pre, p, paneId = "terminalOutput",
                                     verticalTrack = true)

  proc mountIsoNimTerminalOutput*(container: isonim_dom.Element;
                                  vm: TerminalOutputVM) =
    let r = WebRenderer()
    let panel = renderTerminalOutputPanel[WebRenderer, isonim_dom.Element](r, vm)
    isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(panel))
    decorateTerminalOutput(panel, vm)
    let pre = terminalPreOf(cast[JsObject](panel))
    if pre.isNil:
      return
    proc report() =
      let fh = firstLineHeight(pre)
      let h = if fh > 0.0: fh else: FallbackLineHeightPx
      let height = clientHeightOf(pre)
      vm.setViewport(Viewport(
        rows: (if height <= 0.0: 0 else: int(ceil(height / h))),
        firstRow: int(floor(scrollTopOf(pre) / h))))
    onScrollOrResize(pre, report)
    report()
