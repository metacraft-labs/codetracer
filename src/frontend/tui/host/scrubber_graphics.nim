## LAYER RULE — `src/frontend/tui/host/` is the NATIVE HOST half of the TUI.
## See `host/native_host.nim`'s header for the full rule.
##
## host/scrubber_graphics.nim — Crisp Kitty / Sixel graphical controls for the
## Video Player pane:
##   1. Vector-rasterised transport icon strip (JumpStart, Rewind, StepBack,
##      StepDrawBack, Play/Pause, StepDrawForward, StepForward, FastForward,
##      JumpEnd, PixelPicker) consistent with `control_icons.nim`.
##   2. Zahary's 2-Row 3-Scrubber Precision Deck:
##      - Row 1: Full-width Coarse Scrubber (anti-aliased pill track, azure
##        progress fill, highlighted teal Precision Viewport bracket, amber
##        scene-boundary diamonds, circular playhead thumb).
##      - Row 2 (left): Precision Scrubber (zoomed vicinity with per-frame tick
##        marks, teal fill, precision diamond thumb).
##      - Row 2 (right): Zoom / Precision Slider (compact pill track, azure
##        fill, circular slider knob).
##   3. Optional nested Draw-Call Scrubber (segmented track, gold fill, thumb).
##
## Pure pixel synthesis + protocol string builder; `main.nim` appends the bytes
## to the frame epilogue alongside `controlIconBytes` and `frameImageBytes`.

import std/[base64, math]

import ../../../common/terminal_graphics/[raster, path_raster, emit, tiers]
import ../app/views/frame_viewer
from codetracer_embed import VideoPlayerAction, VpaTogglePlay, VpaRewind,
  VpaFastForward, VpaStepFrameBack, VpaStepFrameForward, VpaStepDrawBack,
  VpaStepDrawForward, VpaJumpStart, VpaJumpEnd, VpaTogglePicker,
  VpaCancelPicker

const
  ScrubberImageIdCoarse* = 4950'u32
  ScrubberImageIdPrecision* = 4951'u32
  ScrubberImageIdZoom* = 4952'u32
  ScrubberImageIdDraw* = 4953'u32
  ScrubberImageIdTransport* = 4954'u32
    ## Fixed image IDs clear of `control_icons` (4800..4835) and
    ## `FrameImageId` (4900).
  AllScrubberImageIds = [
    ScrubberImageIdCoarse,
    ScrubberImageIdPrecision,
    ScrubberImageIdZoom,
    ScrubberImageIdDraw,
    ScrubberImageIdTransport,
  ]
  KittyChunk = 4096
  DefaultCanvasHeight = 40

type
  ScrubberGraphicsState* = object
    ## Tracks what graphical scrubber/transport strips are currently placed.
    signature*: string
    activeIds*: set[0 .. 4]
    protocol*: ImageProtocol

  Rgba* = tuple[r, g, b, a: uint8]

func rgba(r, g, b: int; a = 255): Rgba =
  (uint8(clamp(r, 0, 255)), uint8(clamp(g, 0, 255)),
   uint8(clamp(b, 0, 255)), uint8(clamp(a, 0, 255)))

proc blendPixel(img: var RgbaImage; x, y: int; col: Rgba; cov: float) =
  ## Alpha-over composite `col` with coverage `cov` (0..1) into `img`.
  if x < 0 or x >= img.width or y < 0 or y >= img.height or cov <= 0.0:
    return
  let sa = (float(col.a) / 255.0) * clamp(cov, 0.0, 1.0)
  if sa <= 0.0:
    return
  let idx = (y * img.width + x) * 4
  let da = float(img.pixels[idx + 3]) / 255.0
  let outA = sa + da * (1.0 - sa)
  if outA <= 1e-6:
    return
  let invOut = 1.0 / outA
  let r = (float(col.r) * sa + float(img.pixels[idx + 0]) * da * (1.0 - sa)) * invOut
  let g = (float(col.g) * sa + float(img.pixels[idx + 1]) * da * (1.0 - sa)) * invOut
  let b = (float(col.b) * sa + float(img.pixels[idx + 2]) * da * (1.0 - sa)) * invOut
  img.pixels[idx + 0] = uint8(clamp(int(round(r)), 0, 255))
  img.pixels[idx + 1] = uint8(clamp(int(round(g)), 0, 255))
  img.pixels[idx + 2] = uint8(clamp(int(round(b)), 0, 255))
  img.pixels[idx + 3] = uint8(clamp(int(round(outA * 255.0)), 0, 255))

proc newClearImage(w, h: int): RgbaImage =
  initRgbaImage(max(1, w), max(1, h), newSeq[byte](max(1, w) * max(1, h) * 4))

proc fillRoundedRect(img: var RgbaImage; x0, y0, x1, y1, radius: float;
                     col: Rgba) =
  ## SDF anti-aliased rounded rectangle.
  if x1 <= x0 or y1 <= y0:
    return
  let cx = (x0 + x1) * 0.5
  let cy = (y0 + y1) * 0.5
  let hx = (x1 - x0) * 0.5
  let hy = (y1 - y0) * 0.5
  let r = min(radius, min(hx, hy))
  let minX = max(0, int(floor(x0 - 1.5)))
  let maxX = min(img.width - 1, int(ceil(x1 + 1.5)))
  let minY = max(0, int(floor(y0 - 1.5)))
  let maxY = min(img.height - 1, int(ceil(y1 + 1.5)))
  for py in minY .. maxY:
    let qy = abs(float(py) + 0.5 - cy) - (hy - r)
    for px in minX .. maxX:
      let qx = abs(float(px) + 0.5 - cx) - (hx - r)
      let ox = max(qx, 0.0)
      let oy = max(qy, 0.0)
      let dist = sqrt(ox * ox + oy * oy) + min(max(qx, qy), 0.0) - r
      let cov = clamp(0.5 - dist, 0.0, 1.0)
      if cov > 0.0:
        img.blendPixel(px, py, col, cov)

proc strokeRoundedRect(img: var RgbaImage; x0, y0, x1, y1, radius,
                       thickness: float; col: Rgba) =
  ## SDF anti-aliased rounded rectangle outline.
  if x1 <= x0 or y1 <= y0:
    return
  let cx = (x0 + x1) * 0.5
  let cy = (y0 + y1) * 0.5
  let hx = (x1 - x0) * 0.5
  let hy = (y1 - y0) * 0.5
  let r = min(radius, min(hx, hy))
  let halfT = thickness * 0.5
  let minX = max(0, int(floor(x0 - thickness - 1.5)))
  let maxX = min(img.width - 1, int(ceil(x1 + thickness + 1.5)))
  let minY = max(0, int(floor(y0 - thickness - 1.5)))
  let maxY = min(img.height - 1, int(ceil(y1 + thickness + 1.5)))
  for py in minY .. maxY:
    let qy = abs(float(py) + 0.5 - cy) - (hy - r)
    for px in minX .. maxX:
      let qx = abs(float(px) + 0.5 - cx) - (hx - r)
      let ox = max(qx, 0.0)
      let oy = max(qy, 0.0)
      let d = abs(sqrt(ox * ox + oy * oy) + min(max(qx, qy), 0.0) - r) - halfT
      let cov = clamp(0.5 - d, 0.0, 1.0)
      if cov > 0.0:
        img.blendPixel(px, py, col, cov)

proc fillCircle(img: var RgbaImage; cx, cy, r: float; col: Rgba) =
  let minX = max(0, int(floor(cx - r - 1.5)))
  let maxX = min(img.width - 1, int(ceil(cx + r + 1.5)))
  let minY = max(0, int(floor(cy - r - 1.5)))
  let maxY = min(img.height - 1, int(ceil(cy + r + 1.5)))
  for py in minY .. maxY:
    let dy = float(py) + 0.5 - cy
    for px in minX .. maxX:
      let dx = float(px) + 0.5 - cx
      let d = sqrt(dx * dx + dy * dy) - r
      let cov = clamp(0.5 - d, 0.0, 1.0)
      if cov > 0.0:
        img.blendPixel(px, py, col, cov)

proc fillDiamond(img: var RgbaImage; cx, cy, rx, ry: float; col: Rgba) =
  let minX = max(0, int(floor(cx - rx - 1.5)))
  let maxX = min(img.width - 1, int(ceil(cx + rx + 1.5)))
  let minY = max(0, int(floor(cy - ry - 1.5)))
  let maxY = min(img.height - 1, int(ceil(cy + ry + 1.5)))
  let norm = sqrt(rx * rx + ry * ry) / max(1e-4, rx * ry)
  for py in minY .. maxY:
    let dy = abs(float(py) + 0.5 - cy)
    for px in minX .. maxX:
      let dx = abs(float(px) + 0.5 - cx)
      let d = (dx / rx + dy / ry - 1.0) / norm
      let cov = clamp(0.5 - d, 0.0, 1.0)
      if cov > 0.0:
        img.blendPixel(px, py, col, cov)

proc canvasDims(cols, cellWidthPx, cellHeightPx: int): tuple[w, h: int] =
  let cw = if cellWidthPx > 0: cellWidthPx else: 10
  let ch = if cellHeightPx > 0: cellHeightPx else: 20
  let h = max(28, min(52, max(DefaultCanvasHeight, ch)))
  let w = max(16, int(round(float(h) * float(max(1, cols) * cw) / float(ch))))
  (w, h)

proc renderCoarseScrubberImage*(widthCols, frameCount, frameIndex,
                                winFirst, winLast: int;
                                sceneMarks: openArray[int];
                                cellWidthPx, cellHeightPx: int;
                                dark = true): RgbaImage =
  ## Render Row 1: Full-width anti-aliased Coarse Scrubber with recessed track,
  ## azure progress fill, teal Precision Viewport bracket, amber scene marks,
  ## and crisp circular playhead thumb.
  let (w, h) = canvasDims(widthCols, cellWidthPx, cellHeightPx)
  result = newClearImage(w, h)
  let cy = float(h) * 0.5
  let padX = float(h) * 0.34
  let trackX0 = padX
  let trackX1 = max(trackX0 + 4.0, float(w) - padX)
  let trackLen = trackX1 - trackX0
  let trackH = max(5.0, float(h) * 0.22)
  let ty0 = cy - trackH * 0.5
  let ty1 = cy + trackH * 0.5
  let tr = trackH * 0.5

  let trackBg = if dark: rgba(46, 52, 64, 240) else: rgba(212, 218, 226, 255)
  let trackRim = if dark: rgba(74, 84, 102, 180) else: rgba(168, 178, 192, 200)
  let fillCol = if dark: rgba(90, 157, 212, 245) else: rgba(51, 97, 138, 245)
  let vpBand = if dark: rgba(78, 201, 176, 78) else: rgba(31, 102, 123, 60)
  let vpCap = if dark: rgba(78, 201, 176, 220) else: rgba(31, 102, 123, 215)
  let markCol = if dark: rgba(215, 186, 125, 235) else: rgba(168, 114, 26, 235)
  let thumbShadow = rgba(12, 15, 20, 140)
  let thumbRing = if dark: rgba(90, 157, 212, 255) else: rgba(51, 97, 138, 255)
  let thumbCore = if dark: rgba(243, 243, 243, 255) else: rgba(255, 255, 255, 255)

  let denom = float(max(1, frameCount - 1))
  let frac = clamp(float(frameIndex) / denom, 0.0, 1.0)
  let thumbX = trackX0 + frac * trackLen

  # Recessed track & subtle rim
  result.fillRoundedRect(trackX0, ty0, trackX1, ty1, tr, trackBg)
  result.strokeRoundedRect(trackX0, ty0, trackX1, ty1, tr, 1.0, trackRim)

  # Filled progress up to playhead
  if thumbX > trackX0 + 1.0:
    result.fillRoundedRect(trackX0, ty0, thumbX, ty1, tr, fillCol)

  # Precision Viewport highlight band + crisp vertical end-caps
  if frameCount > 1 and winLast >= winFirst and
     (winFirst > 0 or winLast < frameCount - 1):
    let vx0 = trackX0 + clamp(float(winFirst) / denom, 0.0, 1.0) * trackLen
    let vx1 = max(vx0 + 3.0,
                  trackX0 + clamp(float(winLast) / denom, 0.0, 1.0) * trackLen)
    let bandH = trackH * 1.95
    result.fillRoundedRect(vx0, cy - bandH * 0.5, vx1, cy + bandH * 0.5,
                           3.0, vpBand)
    result.fillRoundedRect(vx0 - 1.0, cy - bandH * 0.55, vx0 + 1.2,
                           cy + bandH * 0.55, 1.0, vpCap)
    result.fillRoundedRect(vx1 - 1.2, cy - bandH * 0.55, vx1 + 1.0,
                           cy + bandH * 0.55, 1.0, vpCap)

  # Scene boundary diamond markers
  for f in sceneMarks:
    if f >= 0 and f < frameCount:
      let mx = trackX0 + clamp(float(f) / denom, 0.0, 1.0) * trackLen
      if abs(mx - thumbX) > float(h) * 0.25:
        result.fillDiamond(mx, cy, float(h) * 0.13, float(h) * 0.19, markCol)

  # Crisp circular playhead thumb with halo + accent ring
  let rOuter = max(5.5, float(h) * 0.28)
  result.fillCircle(thumbX, cy + 1.0, rOuter + 1.5, thumbShadow)
  result.fillCircle(thumbX, cy, rOuter, thumbRing)
  result.fillCircle(thumbX, cy, rOuter * 0.62, thumbCore)

proc renderPrecisionScrubberImage*(widthCols, winFirst, winLast,
                                   frameIndex: int;
                                   cellWidthPx, cellHeightPx: int;
                                   dark = true): RgbaImage =
  ## Render Row 2 (left): Zoomed Precision Scrubber with per-frame tick marks,
  ## teal active fill, and a crisp precision diamond thumb.
  let (w, h) = canvasDims(widthCols, cellWidthPx, cellHeightPx)
  result = newClearImage(w, h)
  let cy = float(h) * 0.5
  let padX = float(h) * 0.30
  let trackX0 = padX
  let trackX1 = max(trackX0 + 4.0, float(w) - padX)
  let trackLen = trackX1 - trackX0
  let trackH = max(4.5, float(h) * 0.20)
  let ty0 = cy - trackH * 0.5
  let ty1 = cy + trackH * 0.5
  let tr = trackH * 0.5

  let trackBg = if dark: rgba(42, 50, 58, 240) else: rgba(210, 222, 226, 255)
  let trackRim = if dark: rgba(78, 201, 176, 110) else: rgba(31, 102, 123, 120)
  let tickCol = if dark: rgba(130, 165, 172, 125) else: rgba(70, 115, 125, 130)
  let fillCol = if dark: rgba(78, 201, 176, 235) else: rgba(31, 128, 128, 235)
  let thumbShadow = rgba(10, 14, 18, 145)
  let thumbEdge = if dark: rgba(78, 201, 176, 255) else: rgba(24, 112, 112, 255)
  let thumbCore = if dark: rgba(243, 243, 243, 255) else: rgba(255, 255, 255, 255)

  let span = max(1, winLast - winFirst)
  let frac = clamp(float(frameIndex - winFirst) / float(span), 0.0, 1.0)
  let thumbX = trackX0 + frac * trackLen

  # Track + subtle teal-tinted rim
  result.fillRoundedRect(trackX0, ty0, trackX1, ty1, tr, trackBg)
  result.strokeRoundedRect(trackX0, ty0, trackX1, ty1, tr, 1.0, trackRim)

  # Per-frame tick marks (subsampled cleanly when span is large)
  let maxTicks = max(4, int(trackLen / 6.0))
  let step = max(1, int(ceil(float(span) / float(maxTicks))))
  var f = 0
  while f <= span:
    let tx = trackX0 + (float(f) / float(span)) * trackLen
    let major = (f mod (step * 5) == 0) or f == 0 or f == span
    let th = if major: float(h) * 0.24 else: float(h) * 0.14
    result.fillRoundedRect(tx - 0.6, cy - th, tx + 0.6, cy + th, 0.5, tickCol)
    f += step

  # Active precision fill
  if thumbX > trackX0 + 1.0:
    result.fillRoundedRect(trackX0, ty0, thumbX, ty1, tr, fillCol)

  # Precision diamond thumb
  let rx = max(5.0, float(h) * 0.24)
  let ry = max(6.0, float(h) * 0.30)
  result.fillDiamond(thumbX, cy + 1.0, rx + 1.3, ry + 1.3, thumbShadow)
  result.fillDiamond(thumbX, cy, rx, ry, thumbEdge)
  result.fillDiamond(thumbX, cy, rx * 0.58, ry * 0.58, thumbCore)

proc renderZoomSliderImage*(widthCols: int; zoom: float;
                            cellWidthPx, cellHeightPx: int;
                            dark = true): RgbaImage =
  ## Render Row 2 (right): Zoom / Precision window-width slider.
  let (w, h) = canvasDims(widthCols, cellWidthPx, cellHeightPx)
  result = newClearImage(w, h)
  let cy = float(h) * 0.5
  let padX = float(h) * 0.30
  let trackX0 = padX
  let trackX1 = max(trackX0 + 4.0, float(w) - padX)
  let trackLen = trackX1 - trackX0
  let trackH = max(4.0, float(h) * 0.18)
  let ty0 = cy - trackH * 0.5
  let ty1 = cy + trackH * 0.5
  let tr = trackH * 0.5

  let trackBg = if dark: rgba(46, 52, 64, 240) else: rgba(212, 218, 226, 255)
  let trackRim = if dark: rgba(98, 120, 152, 160) else: rgba(140, 160, 185, 190)
  let fillCol = if dark: rgba(132, 182, 223, 240) else: rgba(51, 97, 138, 240)
  let thumbShadow = rgba(12, 15, 20, 140)
  let thumbRing = if dark: rgba(132, 182, 223, 255) else: rgba(51, 97, 138, 255)
  let thumbCore = if dark: rgba(243, 243, 243, 255) else: rgba(255, 255, 255, 255)

  let thumbX = trackX0 + clamp(zoom, 0.0, 1.0) * trackLen
  result.fillRoundedRect(trackX0, ty0, trackX1, ty1, tr, trackBg)
  result.strokeRoundedRect(trackX0, ty0, trackX1, ty1, tr, 1.0, trackRim)
  if thumbX > trackX0 + 1.0:
    result.fillRoundedRect(trackX0, ty0, thumbX, ty1, tr, fillCol)
  let rOuter = max(5.0, float(h) * 0.25)
  result.fillCircle(thumbX, cy + 1.0, rOuter + 1.3, thumbShadow)
  result.fillCircle(thumbX, cy, rOuter, thumbRing)
  result.fillCircle(thumbX, cy, rOuter * 0.60, thumbCore)

proc renderDrawScrubberImage*(widthCols, drawCount, drawInFrame: int;
                              cellWidthPx, cellHeightPx: int;
                              dark = true): RgbaImage =
  ## Render the nested Draw-Call Scrubber with subtle draw segments and warm
  ## gold progress fill.
  let (w, h) = canvasDims(widthCols, cellWidthPx, cellHeightPx)
  result = newClearImage(w, h)
  let cy = float(h) * 0.5
  let padX = float(h) * 0.30
  let trackX0 = padX
  let trackX1 = max(trackX0 + 4.0, float(w) - padX)
  let trackLen = trackX1 - trackX0
  let trackH = max(4.5, float(h) * 0.19)
  let ty0 = cy - trackH * 0.5
  let ty1 = cy + trackH * 0.5
  let tr = trackH * 0.5

  let trackBg = if dark: rgba(46, 52, 64, 240) else: rgba(212, 218, 226, 255)
  let fillCol = if dark: rgba(215, 201, 138, 240) else: rgba(145, 112, 34, 240)
  let thumbCore = if dark: rgba(243, 243, 243, 255) else: rgba(255, 255, 255, 255)
  let denom = float(max(1, drawCount - 1))
  let frac = clamp(float(max(0, drawInFrame)) / denom, 0.0, 1.0)
  let thumbX = trackX0 + frac * trackLen

  result.fillRoundedRect(trackX0, ty0, trackX1, ty1, tr, trackBg)
  if thumbX > trackX0 + 1.0:
    result.fillRoundedRect(trackX0, ty0, thumbX, ty1, tr, fillCol)
  let rOuter = max(4.5, float(h) * 0.24)
  result.fillCircle(thumbX, cy, rOuter, fillCol)
  result.fillCircle(thumbX, cy, rOuter * 0.58, thumbCore)

proc transportShapes(action: VideoPlayerAction; playing: bool): seq[MarkShape] =
  ## Crisp 16x16 vector marks for Video Player transport buttons, matching the
  ## visual weight and aesthetic of the graphical top bar.
  case action
  of VpaJumpStart:
    @[MarkShape(d: "M3.2 3.2H4.8V12.8H3.2Z", stroked: false),
      MarkShape(d: "M12.8 3.2L6.0 8.0L12.8 12.8Z", stroked: false)]
  of VpaRewind:
    @[MarkShape(d: "M8.2 3.6L2.4 8.0L8.2 12.4Z", stroked: false),
      MarkShape(d: "M14.2 3.6L8.4 8.0L14.2 12.4Z", stroked: false)]
  of VpaStepFrameBack:
    @[MarkShape(d: "M11.8 3.2L5.2 8.0L11.8 12.8Z", stroked: false),
      MarkShape(d: "M3.4 3.6V12.4", stroked: true, strokeWidth: 1.5,
                roundCaps: true)]
  of VpaStepDrawBack:
    @[MarkShape(d: "M10.6 3.2L5.2 8.0L10.6 12.8", stroked: true,
                strokeWidth: 1.7, roundCaps: true)]
  of VpaTogglePlay:
    if playing:
      @[MarkShape(d: "M4.2 3.0H6.8V13.0H4.2Z", stroked: false),
        MarkShape(d: "M9.2 3.0H11.8V13.0H9.2Z", stroked: false)]
    else:
      @[MarkShape(d: "M4.4 2.8L13.2 8.0L4.4 13.2Z", stroked: false)]
  of VpaStepDrawForward:
    @[MarkShape(d: "M5.4 3.2L10.8 8.0L5.4 12.8", stroked: true,
                strokeWidth: 1.7, roundCaps: true)]
  of VpaStepFrameForward:
    @[MarkShape(d: "M4.2 3.2L10.8 8.0L4.2 12.8Z", stroked: false),
      MarkShape(d: "M12.6 3.6V12.4", stroked: true, strokeWidth: 1.5,
                roundCaps: true)]
  of VpaFastForward:
    @[MarkShape(d: "M1.8 3.6L7.6 8.0L1.8 12.4Z", stroked: false),
      MarkShape(d: "M7.8 3.6L13.6 8.0L7.8 12.4Z", stroked: false)]
  of VpaJumpEnd:
    @[MarkShape(d: "M3.2 3.2L10.0 8.0L3.2 12.8Z", stroked: false),
      MarkShape(d: "M11.2 3.2H12.8V12.8H11.2Z", stroked: false)]
  of VpaTogglePicker, VpaCancelPicker:
    @[MarkShape(d: "M8 4.2A3.8 3.8 0 1 0 8 11.8A3.8 3.8 0 1 0 8 4.2Z",
                stroked: true, strokeWidth: 1.4, roundCaps: true),
      MarkShape(d: "M8 1.5V4.0M8 12.0V14.5M1.5 8H4.0M12.0 8H14.5",
                stroked: true, strokeWidth: 1.4, roundCaps: true)]

proc blitAlpha(dst: var RgbaImage; src: RgbaImage; ox, oy: int) =
  for sy in 0 ..< src.height:
    let dy = oy + sy
    if dy < 0 or dy >= dst.height: continue
    for sx in 0 ..< src.width:
      let dx = ox + sx
      if dx < 0 or dx >= dst.width: continue
      let si = (sy * src.width + sx) * 4
      let a = src.pixels[si + 3]
      if a > 0:
        dst.blendPixel(dx, dy,
          (src.pixels[si], src.pixels[si + 1], src.pixels[si + 2], a), 1.0)

proc renderTransportStripImage*(buttons: openArray[TransportButton];
                                t: VideoTransport;
                                cellWidthPx, cellHeightPx: int;
                                inkEnabled, inkMuted: Rgb;
                                dark = true):
    tuple[img: RgbaImage, startCol, totalCols: int] =
  ## Render all visible transport buttons into one unified crisp RGBA strip.
  if buttons.len == 0:
    return (newClearImage(1, 1), 0, 0)
  let startCol = buttons[0].col
  let endCol = buttons[^1].col + buttons[^1].width
  let totalCols = max(1, endCol - startCol)
  let (w, h) = canvasDims(totalCols, cellWidthPx, cellHeightPx)
  var img = newClearImage(w, h)
  let disabled = t.error.len > 0
  let iconSize = max(14, int(round(float(h) * 0.62)))
  let pillAccent = if dark: rgba(66, 114, 168, 220) else: rgba(51, 97, 138, 210)
  let pillIdle = if dark: rgba(46, 52, 64, 150) else: rgba(220, 226, 234, 180)
  let inkBright = if dark: rgb(243, 243, 243) else: rgb(255, 255, 255)
  for b in buttons:
    let x0 = float(b.col - startCol) / float(totalCols) * float(w)
    let x1 = float(b.col + b.width - startCol) / float(totalCols) * float(w)
    let bx0 = x0 + 2.0
    let bx1 = max(bx0 + 4.0, x1 - 2.0)
    let by0 = float(h) * 0.12
    let by1 = float(h) * 0.88
    let active = (not disabled) and
                 ((b.action == VpaTogglePlay and t.playing) or
                  (b.action == VpaTogglePicker and t.picker))
    if active:
      img.fillRoundedRect(bx0, by0, bx1, by1, float(h) * 0.22, pillAccent)
    elif b.action == VpaTogglePlay and not disabled:
      img.fillRoundedRect(bx0, by0, bx1, by1, float(h) * 0.22, pillIdle)
    let ink =
      if disabled: inkMuted
      elif active: inkBright
      else: inkEnabled
    let glyphImg = rasterizeShapes(transportShapes(b.action, t.playing),
                                   "0 0 16 16", iconSize, iconSize,
                                   ink, rgb(0, 0, 0), groundAlpha = 0)
    let ox = int(round((x0 + x1) * 0.5)) - (iconSize div 2)
    let oy = (h - iconSize) div 2
    img.blitAlpha(glyphImg, ox, oy)
  (img, startCol, totalCols)

proc kittyTransmitAndPlace(img: RgbaImage; id: uint32;
                           row, col, cols: int): string =
  ## Move cursor to `(row, col)` (0-based) and transmit+display `img` via Kitty
  ## raw RGBA (`a=T,f=32`) over `cols x 1` cells without advancing cursor.
  result = "\x1b[" & $(row + 1) & ";" & $(col + 1) & "H"
  let b64 = base64.encode(img.pixels)
  var pos = 0
  while pos < b64.len:
    let stop = min(pos + KittyChunk, b64.len)
    let more = if stop < b64.len: 1 else: 0
    if pos == 0:
      result.add "\x1b_Ga=T,f=32,s=" & $img.width & ",v=" & $img.height &
                 ",i=" & $id & ",p=1,c=" & $cols & ",r=1,C=1,q=2,m=" &
                 $more & ";" & b64[pos ..< stop] & "\x1b\\"
    else:
      result.add "\x1b_Gm=" & $more & ",q=2;" & b64[pos ..< stop] & "\x1b\\"
    pos = stop

proc emitStrip(img: RgbaImage; id: uint32; row, col, cols: int;
               protocol: ImageProtocol; cellW, cellH: int;
               wrapForTmux: bool): string =
  if protocol == ipSixel:
    let cw = if cellW > 0: cellW else: 10
    let ch = if cellH > 0: cellH else: 20
    result = "\x1b[" & $(row + 1) & ";" & $(col + 1) & "H" &
             emitSixelImage(img, cols, 1, cw, ch,
                            wrapForTmux = wrapForTmux).bytes
  else:
    result = kittyTransmitAndPlace(img, id, row, col, cols)
    if wrapForTmux:
      result = tmuxPassthroughEach(result)

proc clearScrubberGraphics*(state: var ScrubberGraphicsState;
                            wrapForTmux = false): string =
  ## Remove all currently placed graphical scrubber/transport strips.
  if state.activeIds.len == 0:
    state.signature = ""
    return ""
  if state.protocol == ipKitty:
    for idx in state.activeIds:
      result.add kittyDelete(AllScrubberImageIds[idx], quiet = true)
    if wrapForTmux and result.len > 0:
      result = tmuxPassthroughEach(result)
  state.activeIds = {}
  state.signature = ""

proc scrubberGraphicsBytes*(state: var ScrubberGraphicsState;
                            screen: FrameViewerScreen;
                            model: FrameViewerModel;
                            inkEnabled, inkMuted: string;
                            dark = true): string =
  ## Emit Kitty/Sixel graphical bytes for the Video Player's transport strip +
  ## 2-row 3-Scrubber Precision Deck (Coarse + Precision + Zoom + Draw).
  ## Returns `""` when unchanged or when graphical controls are not active.
  let cap = model.capability
  let proto = cap.protocol
  if not screen.graphicalControls or not model.pane or
     proto notin {ipKitty, ipSixel} or
     (screen.scrubberRow < 0 and screen.transportRow < 0):
    return state.clearScrubberGraphics(cap.wrapForMultiplexer)

  let (cellW, cellH) = cap.sixelCellPx
  let win = model.precisionWindow()
  let zoomPct = int(round(model.effectivePrecisionZoom() * 1000.0))
  var sig = $proto & "|" & $cellW & "x" & $cellH & "|" &
            $dark & "|" & inkEnabled & "|" & inkMuted & "|" &
            $screen.scrubberRow & ":" & $screen.scrubberCol & ":" &
            $screen.scrubberWidth & ":" & $model.frameCount & ":" &
            $model.frameIndex & ":" & $win.firstFrame & ":" & $win.lastFrame &
            "|" & $screen.precisionScrubberRow & ":" &
            $screen.precisionScrubberCol & ":" & $screen.precisionScrubberWidth &
            "|" & $screen.zoomSliderRow & ":" & $screen.zoomSliderCol & ":" &
            $screen.zoomSliderWidth & ":" & $zoomPct & "|" &
            $screen.drawScrubberRow & ":" & $screen.drawScrubberCol & ":" &
            $screen.drawScrubberWidth & ":" & $model.drawCount & ":" &
            $model.drawInFrame & "|" & $screen.transportRow & ":" &
            $screen.transportButtons.len & ":" & $model.transport.playing & ":" &
            $model.transport.picker & ":" & $(model.transport.error.len > 0)
  for f in model.sceneMarks:
    sig.add "," & $f
  if sig == state.signature:
    return ""

  var body = ""
  if state.protocol == ipKitty and state.activeIds.len > 0:
    for idx in state.activeIds:
      var d = kittyDelete(AllScrubberImageIds[idx], quiet = true)
      if cap.wrapForMultiplexer:
        d = tmuxPassthroughEach(d)
      body.add d
  state.activeIds = {}

  if screen.scrubberRow >= 0 and screen.scrubberWidth > 0:
    let img = renderCoarseScrubberImage(
      screen.scrubberWidth, model.frameCount, model.frameIndex,
      win.firstFrame, win.lastFrame, model.sceneMarks,
      cellW, cellH, dark)
    body.add emitStrip(img, ScrubberImageIdCoarse, screen.scrubberRow,
                       screen.scrubberCol, screen.scrubberWidth, proto,
                       cellW, cellH, cap.wrapForMultiplexer)
    state.activeIds.incl 0

  if screen.precisionScrubberRow >= 0 and screen.precisionScrubberWidth > 0:
    let img = renderPrecisionScrubberImage(
      screen.precisionScrubberWidth, win.firstFrame, win.lastFrame,
      model.frameIndex, cellW, cellH, dark)
    body.add emitStrip(img, ScrubberImageIdPrecision,
                       screen.precisionScrubberRow, screen.precisionScrubberCol,
                       screen.precisionScrubberWidth, proto,
                       cellW, cellH, cap.wrapForMultiplexer)
    state.activeIds.incl 1

  if screen.zoomSliderRow >= 0 and screen.zoomSliderWidth > 0:
    let img = renderZoomSliderImage(
      screen.zoomSliderWidth, model.effectivePrecisionZoom(),
      cellW, cellH, dark)
    body.add emitStrip(img, ScrubberImageIdZoom, screen.zoomSliderRow,
                       screen.zoomSliderCol, screen.zoomSliderWidth, proto,
                       cellW, cellH, cap.wrapForMultiplexer)
    state.activeIds.incl 2

  if screen.drawScrubberRow >= 0 and screen.drawScrubberWidth > 0:
    let img = renderDrawScrubberImage(
      screen.drawScrubberWidth, model.drawCount, model.drawInFrame,
      cellW, cellH, dark)
    body.add emitStrip(img, ScrubberImageIdDraw, screen.drawScrubberRow,
                       screen.drawScrubberCol, screen.drawScrubberWidth, proto,
                       cellW, cellH, cap.wrapForMultiplexer)
    state.activeIds.incl 3

  if screen.transportRow >= 0 and screen.transportButtons.len > 0:
    let (img, startCol, totalCols) = renderTransportStripImage(
      screen.transportButtons, model.transport,
      cellW, cellH, parseHexRgb(inkEnabled), parseHexRgb(inkMuted), dark)
    body.add emitStrip(img, ScrubberImageIdTransport, screen.transportRow,
                       startCol, totalCols, proto,
                       cellW, cellH, cap.wrapForMultiplexer)
    state.activeIds.incl 4

  state.signature = sig
  state.protocol = proto
  if body.len == 0: "" else: "\x1b7" & body & "\x1b8"
