## LAYER RULE — `src/frontend/tui/host/` is the NATIVE HOST half of the TUI.
## See `host/native_host.nim`'s header for the full rule.
##
## host/control_icons.nim — PLAT-48 deliverable 4 + Desktop-Parity Graphical
## Top Bar: THE DESKTOP'S OWN CODETRACER LOGO AND DEBUGGER MARKS, DRAWN AS
## ASPECT-CORRECTED, PROPERLY PROPORTIONED PICTURES IN THE TERMINAL.
##
## The desktop draws its brand mark (`src/public/resources/menu/ct_logo_dark.svg`)
## and its debugger toolbar marks (`viewmodel/views/debug_control_marks.ControlMarks`,
## `build_stop.svg`, `run_test_img.svg`) as crisp vector artwork. Here those
## EXACT same SVG path strings are rasterised (`common/terminal_graphics/path_raster`)
## with balanced inner padding and exact cell-aspect correction, then transmitted
## to a Kitty or Sixel terminal over the blank cells `views/top_bar` reserved.
##
## ## Aspect-ratio & proportion fidelity
##
## Terminal cells are tall rectangles (typically ~1:2 to 1:2.25). Placing a raw
## edge-to-edge 32x32 square with `c=2,r=1` stretches the mark to 100% of the
## row height and distorts its aspect ratio whenever `2 * cellW != cellH`.
## When the terminal reports its cell pixel dimensions (`CSI 16 t`, carried in
## `ImageCapability.cellWidthPx` / `cellHeightPx`), each icon is rasterised into
## a canvas matching `cols * cellWidthPx : cellHeightPx` with the mark centred
## at Desktop proportions (`~62%` of row height for toolbar buttons — matching
## Desktop's `1em` mark in the caption bar — and `~76%` for the CodeTracer logo
## — matching Desktop's `1.25em` `#menu-logo-img`).

import std/[base64, math, sets, strutils]

import ../../viewmodel/views/debug_control_marks
import ../../../common/terminal_graphics/[raster, path_raster, emit, tiers]
import ../app/views/top_bar
import ../../viewmodel/viewmodels/transport_icons

const
  IconPixels* = 32
    ## Default square raster size when no cell pixel geometry is supplied.
  IconCanvasHeight* = 48
    ## High-DPI vertical canvas height for aspect-corrected live placement.
  ToolbarIconScale* = 0.62
    ## Toolbar mark height fraction of the row (~1em in a 1.6em bar).
  LogoIconScale* = 0.76
    ## CodeTracer logo height fraction of the row (~1.25em vs 1em icons).
  IconImageIdBase* = 4800'u32
    ## Image ids:
    ##   4800..4808: `TransportControls[0..8]` enabled
    ##   4810..4818: `TransportControls[0..8]` disabled
    ##   4820:       CodeTracer logo (`tpMenuButton`)
    ##   4821..4825: Desktop extra controls enabled (history-back, history-forward,
    ##               reset-operation, run-tests, stop)
    ##   4831..4835: Desktop extra controls disabled
  LogoImageId* = 4820'u32
  ExtraImageIdEnabledBase* = 4821'u32
  ExtraImageIdDisabledBase* = 4831'u32
  KittyChunk = 4096

  # Canonical CodeTracer brand mark — the 2026-12 symbol — copied verbatim from
  # `src/public/resources/menu/ct_logo_dark.svg` (viewBox `0 0 176 185`):
  # bottom curved arrow, centre dot, top curved arrow. Keep it byte-identical
  # to that file's path: when the brand mark changes, change both.
  CodeTracerLogoViewBox* = "0 0 176 185"
  CodeTracerLogoPath* =
    "M29.958 83.748C29.9581 113.185 54.9942 134.015 85.7021 134.015" &
    "H175.968V142.621L117.877 184.282H105.215V161.789H85.7344" &
    "C39.9985 161.789 0 131.57 0 83.7148V71H29.958V83.748Z" &
    "M87.5 68C101.031 68 112 78.969 112 92.5" &
    "C112 106.031 101.031 117 87.5 117" &
    "C73.969 117 63 106.031 63 92.5" &
    "C63 78.969 73.969 68 87.5 68Z" &
    "M70.8828 22.4932H90.2656V22.4609" &
    "C136.002 22.4609 176 52.6794 176 100.534V113.217H146.01V100.534" &
    "C146.01 71.0977 120.974 50.2676 90.2656 50.2676H0V41.6611L58.2539 0" &
    "H70.8828V22.4932Z"

  # Canonical Desktop Stop icon (`src/public/resources/shared/build_stop.svg`).
  StopMarkViewBox* = "0 0 16 16"
  StopMarkPath* =
    "M12.2308 3H3.76923C3.3444 3 3 3.3444 3 3.76923V12.2308" &
    "C3 12.6556 3.3444 13 3.76923 13H12.2308C12.6556 13 13 12.6556 13 12.2308" &
    "V3.76923C13 3.3444 12.6556 3 12.2308 3Z"

  # Canonical Desktop Run Tests icon (`src/public/resources/shared/run_test_img.svg`).
  RunTestsMarkViewBox* = "0 0 21 16"
  RunTestsLeftPath* = "M5.22388 3L0.675924 8L5.22388 13"
  RunTestsSlashPath* = "M13.1653 1.17236L8.16528 15.1636L7.22388 14.8276L12.2239 0.836426L13.1653 1.17236Z"
  RunTestsRightPath* = "M15.1653 3L19.7132 8L15.1653 13"

type
  IconInk* = enum
    iiEnabled = 0
    iiDisabled = 1

  ExtraIconKind* = enum
    eikHistoryBack = 0
    eikHistoryForward = 1
    eikResetOperation = 2
    eikRunTests = 3
    eikStop = 4

  ExtraControlStates* = object
    ## Enabled states for the Desktop-parity extra toolbar controls.
    historyBack*: bool
    historyForward*: bool
    resetOperation*: bool
    runTests*: bool
    stop*: bool

  ControlIconState* = object
    ## What this terminal already holds.
    transmitted*: HashSet[uint32]
    placedSignature*: string
    inks*: array[IconInk, string]
      ## The `#rrggbb` each image was drawn in; a theme switch changes them,
      ## and the images are then drawn and sent again.
    logoInk*: string
    cellWidthPx*, cellHeightPx*: int
    protocol*: ImageProtocol

func iconImageId*(ink: IconInk; controlIndex: int): uint32 =
  IconImageIdBase + 10'u32 * uint32(ord(ink)) + uint32(controlIndex)

func extraIconImageId*(ink: IconInk; kind: ExtraIconKind): uint32 =
  (if ink == iiEnabled: ExtraImageIdEnabledBase else: ExtraImageIdDisabledBase) +
    uint32(ord(kind))

proc shapesOf*(m: ControlMark; strokeBoost = 1.0): seq[MarkShape] =
  ## A desktop mark's paths as the rasteriser's shapes: the SAME `d` strings,
  ## filled or stroked, at the mark's stroke width and caps.
  for s in m.shapes:
    var w = 1.0
    if s.strokeWidth.len > 0:
      try:
        w = parseFloat(s.strokeWidth)
      except ValueError:
        w = 1.0
    if s.stroked:
      w = max(w, w * strokeBoost)
    result.add MarkShape(d: s.d, stroked: s.stroked, strokeWidth: w,
                         roundCaps: s.linecap == "round")

proc extraMarkSpec*(kind: ExtraIconKind; strokeBoost = 1.0):
    tuple[viewBox: string, shapes: seq[MarkShape]] =
  case kind
  of eikHistoryBack:
    let m = markFor("history-back")
    (m.viewBox, m.shapesOf(strokeBoost))
  of eikHistoryForward:
    let m = markFor("history-forward")
    (m.viewBox, m.shapesOf(strokeBoost))
  of eikResetOperation:
    let m = markFor("reset-operation")
    (m.viewBox, m.shapesOf(strokeBoost))
  of eikRunTests:
    (RunTestsMarkViewBox, @[
      MarkShape(d: RunTestsLeftPath, stroked: true,
                strokeWidth: 1.15 * strokeBoost, roundCaps: false),
      MarkShape(d: RunTestsSlashPath, stroked: false),
      MarkShape(d: RunTestsRightPath, stroked: true,
                strokeWidth: 1.15 * strokeBoost, roundCaps: false),
    ])
  of eikStop:
    (StopMarkViewBox, @[
      MarkShape(d: StopMarkPath, stroked: true,
                strokeWidth: 1.2 * strokeBoost, roundCaps: true),
    ])

proc paddedViewBox(viewBox: string; fillFrac: float;
                   canvasW, canvasH: int): string =
  ## Expand `viewBox` symmetrically so `rasterizeShapes` (`xMidYMid meet`)
  ## centres the artwork at `fillFrac` of the canvas height with true 1:1
  ## proportions and balanced margins inside any rectangular `canvasW x canvasH`.
  let vb = parseViewBox(viewBox)
  if vb.w <= 0 or vb.h <= 0 or fillFrac <= 0.0 or fillFrac >= 1.0 or
     canvasW <= 0 or canvasH <= 0:
    return viewBox
  let innerH = vb.h / fillFrac
  let canvasAspect = float(canvasW) / float(canvasH)
  var targetH = innerH
  var targetW = targetH * canvasAspect
  if targetW < vb.w / fillFrac:
    targetW = vb.w / fillFrac
    targetH = targetW / canvasAspect
  let padX = (targetW - vb.w) / 2.0
  let padY = (targetH - vb.h) / 2.0
  $(vb.x - padX) & " " & $(vb.y - padY) & " " & $targetW & " " & $targetH

proc renderIconCanvas*(shapes: openArray[MarkShape]; viewBox: string;
                       canvasW, canvasH: int; fillFrac: float;
                       ink: Rgb): RgbaImage =
  ## Rasterise `shapes` centred inside `canvasW x canvasH` at `fillFrac`
  ## proportion on a transparent ground.
  let vb = paddedViewBox(viewBox, fillFrac, canvasW, canvasH)
  rasterizeShapes(shapes, vb, canvasW, canvasH, ink, rgb(0, 0, 0),
                  groundAlpha = 0)

proc markImage*(controlId: string; ink: Rgb; pixels = IconPixels): RgbaImage =
  ## The desktop's mark for a control, `pixels` square, in `ink` on a
  ## TRANSPARENT ground with balanced breathing margins.
  let m = markFor(controlId)
  renderIconCanvas(m.shapesOf(strokeBoost = 1.2), m.viewBox, pixels, pixels,
                   ToolbarIconScale, ink)

proc logoImage*(ink: Rgb; canvasW = IconPixels;
                canvasH = IconPixels): RgbaImage =
  ## The canonical CodeTracer logo (`ct_logo_dark.svg`), centred inside
  ## `canvasW x canvasH` at Desktop logo proportion.
  let shapes = @[MarkShape(d: CodeTracerLogoPath, stroked: false)]
  renderIconCanvas(shapes, CodeTracerLogoViewBox, canvasW, canvasH,
                   LogoIconScale, ink)

proc extraMarkImage*(kind: ExtraIconKind; ink: Rgb; canvasW = IconPixels;
                     canvasH = IconPixels): RgbaImage =
  ## One of the Desktop-parity extra toolbar marks (`history-back`,
  ## `history-forward`, `reset-operation`, `run-tests`, `stop`).
  let spec = extraMarkSpec(kind, strokeBoost = 1.2)
  renderIconCanvas(spec.shapes, spec.viewBox, canvasW, canvasH,
                   ToolbarIconScale, ink)

proc kittyTransmitRgba*(img: RgbaImage; id: uint32): string =
  ## `a=t` (store, do not display), raw RGBA, quiet, chunked.
  let b64 = base64.encode(img.pixels)
  var pos = 0
  while pos < b64.len:
    let stop = min(pos + KittyChunk, b64.len)
    let more = if stop < b64.len: 1 else: 0
    if pos == 0:
      result.add "\x1b_Ga=t,f=32,s=" & $img.width & ",v=" & $img.height &
                 ",i=" & $id & ",q=2,m=" & $more & ";" & b64[pos ..< stop] &
                 "\x1b\\"
    else:
      result.add "\x1b_Gm=" & $more & ",q=2;" & b64[pos ..< stop] & "\x1b\\"
    pos = stop

proc kittyPlaceAt*(id: uint32; row, col: int;
                   cols = GraphicsControlCells; rows = 1): string =
  ## Move to the cell (1-based on the wire) and place image `id` over `cols`
  ## columns by `rows` rows, without moving the cursor.
  "\x1b[" & $(row + 1) & ";" & $(col + 1) & "H" &
    "\x1b_Ga=p,i=" & $id & ",p=1,c=" & $cols & ",r=" & $rows & ",C=1,q=2\x1b\\"

proc kittyDeletePlacements*(id: uint32): string =
  "\x1b_Ga=d,d=i,i=" & $id & ",q=2\x1b\\"

proc canvasSizeFor(cols, cellWidthPx, cellHeightPx: int):
    tuple[w, h, placeCols: int] =
  ## When real cell pixel metrics are known, render into a high-DPI canvas
  ## matching `cols * cellWidthPx : cellHeightPx` so Kitty/Sixel scaling has
  ## zero aspect distortion and centres the mark cleanly across the button box.
  if cellWidthPx > 0 and cellHeightPx > 0 and cols > 0:
    let h = max(IconPixels, min(64, max(IconCanvasHeight, cellHeightPx)))
    let w = max(16, int(round(float(h) * float(cols * cellWidthPx) /
                              float(cellHeightPx))))
    (w, h, cols)
  else:
    (IconPixels, IconPixels, GraphicsControlCells)

proc extraKindFor(part: TopBarPart): tuple[ok: bool, kind: ExtraIconKind] =
  case part
  of tpHistoryBack: (true, eikHistoryBack)
  of tpHistoryForward: (true, eikHistoryForward)
  of tpResetOperation: (true, eikResetOperation)
  of tpRunTests: (true, eikRunTests)
  of tpStop: (true, eikStop)
  else: (false, eikStop)

proc extraEnabledFor(states: ExtraControlStates; kind: ExtraIconKind): bool =
  case kind
  of eikHistoryBack: states.historyBack
  of eikHistoryForward: states.historyForward
  of eikResetOperation: states.resetOperation
  of eikRunTests: states.runTests
  of eikStop: states.stop

proc resetPlaced*(state: var ControlIconState) =
  ## Forget transmitted image IDs and placements — called whenever a full-screen
  ## clear (`\x1b[2J`) erases active Kitty/Sixel graphics on the terminal.
  state.transmitted.clear()
  state.placedSignature = ""

proc controlIconBytes*(state: var ControlIconState; lay: TopBarLayout;
                       enabled: seq[bool]; inkEnabled, inkDisabled: string;
                       wrapForTmux = false;
                       extra = ExtraControlStates();
                       logoInk = "";
                       cellWidthPx = 0; cellHeightPx = 0;
                       protocol = ipKitty): string =
  ## The bytes that make the terminal show the top bar's CodeTracer logo and
  ## Desktop-parity debugger controls as crisp vector-rasterised pictures —
  ## "" when nothing changed since the last call, or when `effectiveIcons !=
  ## imGraphics`. Supports Kitty (`ipKitty`) and Sixel (`ipSixel`).
  if lay.effectiveIcons != imGraphics:
    if state.placedSignature.len > 0:
      if state.protocol != ipSixel:
        for id in state.transmitted:
          result.add kittyDeletePlacements(id)
      state.placedSignature = ""
    return
  let effLogoInk = if logoInk.len > 0: logoInk else: inkEnabled
  let inks = [iiEnabled: inkEnabled, iiDisabled: inkDisabled]
  if inks != state.inks or effLogoInk != state.logoInk or
     cellWidthPx != state.cellWidthPx or cellHeightPx != state.cellHeightPx or
     protocol != state.protocol:
    state.transmitted.clear()
    state.inks = inks
    state.logoInk = effLogoInk
    state.cellWidthPx = cellWidthPx
    state.cellHeightPx = cellHeightPx
    state.protocol = protocol
    state.placedSignature = ""

  type Placement = object
    id: uint32
    row, col, width: int
    isLogo: bool
    isExtra: bool
    extraKind: ExtraIconKind
    controlIndex: int
    ink: IconInk

  var signature = $protocol & ":" & $cellWidthPx & "x" & $cellHeightPx & "|"
  var placements: seq[Placement] = @[]
  # CTF-M3 4e: the bar is on `lay.barRow`, below any rows of session tabs
  # spilled above it, so each picture goes on its segment's own row, and a
  # move between rows re-places it.
  for s in lay.segments:
    if s.part == tpMenuButton:
      placements.add Placement(id: LogoImageId, row: s.row, col: s.col,
                               width: s.width, isLogo: true, ink: iiEnabled)
      signature.add "L@" & $s.row & "," & $s.col & ":" & $s.width & ";"
    elif s.part == tpControl:
      let on = s.index < enabled.len and enabled[s.index]
      let ink = if on: iiEnabled else: iiDisabled
      let id = iconImageId(ink, s.index)
      placements.add Placement(id: id, row: s.row, col: s.col, width: s.width,
                               controlIndex: s.index, ink: ink)
      signature.add $id & "@" & $s.row & "," & $s.col & ":" & $s.width & ";"
    else:
      let (ok, kind) = extraKindFor(s.part)
      if ok:
        let on = extraEnabledFor(extra, kind)
        let ink = if on: iiEnabled else: iiDisabled
        let id = extraIconImageId(ink, kind)
        placements.add Placement(id: id, row: s.row, col: s.col, width: s.width,
                                 isExtra: true, extraKind: kind, ink: ink)
        signature.add $id & "@" & $s.row & "," & $s.col & ":" & $s.width & ";"

  if signature == state.placedSignature:
    return

  var body = ""
  if protocol == ipSixel:
    let cw = if cellWidthPx > 0: cellWidthPx else: 10
    let ch = if cellHeightPx > 0: cellHeightPx else: 20
    for p in placements:
      let sz = canvasSizeFor(p.width, cw, ch)
      let img =
        if p.isLogo:
          logoImage(parseHexRgb(effLogoInk), sz.w, sz.h)
        elif p.isExtra:
          extraMarkImage(p.extraKind, parseHexRgb(inks[p.ink]), sz.w, sz.h)
        else:
          let m = markFor(TransportControls[p.controlIndex].id)
          renderIconCanvas(m.shapesOf(strokeBoost = 1.2), m.viewBox,
                           sz.w, sz.h, ToolbarIconScale,
                           parseHexRgb(inks[p.ink]))
      body.add "\x1b[" & $(p.row + 1) & ";" & $(p.col + 1) & "H"
      body.add emitSixelImage(img, sz.placeCols, 1, cw, ch,
                              wrapForTmux = wrapForTmux).bytes
    state.placedSignature = signature
    return "\x1b7" & body & "\x1b8"

  for id in state.transmitted:
    body.add kittyDeletePlacements(id)
  for p in placements:
    let sz = canvasSizeFor(p.width, cellWidthPx, cellHeightPx)
    if p.id notin state.transmitted:
      let img =
        if p.isLogo:
          logoImage(parseHexRgb(effLogoInk), sz.w, sz.h)
        elif p.isExtra:
          extraMarkImage(p.extraKind, parseHexRgb(inks[p.ink]), sz.w, sz.h)
        elif cellWidthPx > 0 and cellHeightPx > 0:
          let m = markFor(TransportControls[p.controlIndex].id)
          renderIconCanvas(m.shapesOf(strokeBoost = 1.2), m.viewBox,
                           sz.w, sz.h, ToolbarIconScale,
                           parseHexRgb(inks[p.ink]))
        else:
          markImage(TransportControls[p.controlIndex].id,
                    parseHexRgb(inks[p.ink]))
      body.add kittyTransmitRgba(img, p.id)
      state.transmitted.incl p.id
    body.add kittyPlaceAt(p.id, p.row, p.col, cols = sz.placeCols, rows = 1)
  state.placedSignature = signature
  if wrapForTmux:
    var wrapped = ""
    var i = 0
    while i < body.len:
      let apc = body.find("\x1b_G", i)
      if apc < 0:
        wrapped.add body[i .. ^1]
        break
      wrapped.add body[i ..< apc]
      let stop = body.find("\x1b\\", apc) + 2
      var inner = ""
      for ch in body[apc ..< stop]:
        inner.add(if ch == '\x1b': "\x1b\x1b" else: $ch)
      wrapped.add "\x1bPtmux;" & inner & "\x1b\\"
      i = stop
    body = wrapped
  "\x1b7" & body & "\x1b8"
