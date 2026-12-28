## rich_html/rgba_raster.nim
##
## Layer 3 — Shared Offscreen Anti-Aliased RGBA Rasterizer.
##
## Turns a Layer 2 `RichDisplayList` into a crisp 8-bit `RgbaImage`
## (`common/terminal_graphics/raster.nim`) using:
##   * Pure-Nim TrueType (`truetype_raster.nim`) for SpaceGrotesk / SpaceMono /
##     DejaVu anti-aliased typography
##   * Signed-distance-field (SDF) anti-aliased rounded rectangles, circles,
##     lines, and SVG polylines/polygons
##   * Viewport-windowed clipping (`scrollY`, `viewHeight`) for <2 ms live TUI
##     preview repaints!

import std/[algorithm, math]
import ../terminal_graphics/raster
import ../png
import ./layout_engine
import ./truetype_raster

# ---------------------------------------------------------------------------
# Fast sRGB over-compositing
# ---------------------------------------------------------------------------

func toPx(v: float32): int {.inline.} =
  ## A page's number as a pixel position. Bounded as a float: a value past the
  ## range of `int`, or no number at all, has no value there.
  if v != v: 0 else: int(clamp(v, -1e9'f32, 1e9'f32))

proc blendPixel(px: var seq[byte]; w, h, x, y: int; col: RgbaColor; cov: uint8) {.inline.} =
  if x < 0 or x >= w or y < 0 or y >= h or cov == 0 or col.a == 0:
    return
  let effA = (int(col.a) * int(cov) + 127) div 255
  if effA <= 0: return
  let idx = (y * w + x) * 4
  if effA >= 255:
    px[idx] = col.r
    px[idx + 1] = col.g
    px[idx + 2] = col.b
    px[idx + 3] = 255
  else:
    let invA = 255 - effA
    px[idx] = uint8((int(col.r) * effA + int(px[idx]) * invA + 127) div 255)
    px[idx + 1] = uint8((int(col.g) * effA + int(px[idx + 1]) * invA + 127) div 255)
    px[idx + 2] = uint8((int(col.b) * effA + int(px[idx + 2]) * invA + 127) div 255)
    px[idx + 3] = 255

proc fillRectRaw(px: var seq[byte]; w, h: int; x0, y0, rw, rh: float32; col: RgbaColor) =
  if col.a == 0 or rw <= 0 or rh <= 0: return
  let ix0 = clamp(toPx(floor(x0)), 0, w)
  let iy0 = clamp(toPx(floor(y0)), 0, h)
  let ix1 = clamp(toPx(ceil(x0 + rw)), 0, w)
  let iy1 = clamp(toPx(ceil(y0 + rh)), 0, h)
  if col.a == 255:
    for y in iy0 ..< iy1:
      let rowBase = y * w * 4
      for x in ix0 ..< ix1:
        let idx = rowBase + x * 4
        px[idx] = col.r
        px[idx + 1] = col.g
        px[idx + 2] = col.b
        px[idx + 3] = 255
  else:
    for y in iy0 ..< iy1:
      for x in ix0 ..< ix1:
        blendPixel(px, w, h, x, y, col, 255'u8)

func roundedBoxSdf(dx, dy, hx, hy, r: float32): float32 {.inline.} =
  let qx = abs(dx) - hx + r
  let qy = abs(dy) - hy + r
  let outDist = sqrt(max(qx, 0.0'f32) * max(qx, 0.0'f32) +
                     max(qy, 0.0'f32) * max(qy, 0.0'f32))
  let inDist = min(max(qx, qy), 0.0'f32)
  outDist + inDist - r

proc drawRoundedRect(px: var seq[byte]; w, h: int; x, y, rw, rh, rad: float32;
                     fillCol, strokeCol: RgbaColor; hasFill, hasStroke: bool;
                     strokeW: float32) =
  if rw <= 0 or rh <= 0: return
  let r = min(rad, min(rw, rh) * 0.5'f32)
  let cx = x + rw * 0.5'f32
  let cy = y + rh * 0.5'f32
  let hx = rw * 0.5'f32
  let hy = rh * 0.5'f32
  let pad = strokeW + 2.0'f32
  let ix0 = clamp(toPx(floor(x - pad)), 0, w - 1)
  let iy0 = clamp(toPx(floor(y - pad)), 0, h - 1)
  let ix1 = clamp(toPx(ceil(x + rw + pad)), 0, w - 1)
  let iy1 = clamp(toPx(ceil(y + rh + pad)), 0, h - 1)

  # Fast interior fill when radius is small and fill is opaque
  let innerX0 = toPx(ceil(x + r + strokeW + 1.0'f32))
  let innerX1 = toPx(floor(x + rw - r - strokeW - 1.0'f32))
  let innerY0 = toPx(ceil(y + r + strokeW + 1.0'f32))
  let innerY1 = toPx(floor(y + rh - r - strokeW - 1.0'f32))

  for py in iy0 .. iy1:
    let fy = float32(py) + 0.5'f32 - cy
    let inInnerY = hasFill and py >= innerY0 and py <= innerY1 and innerX1 > innerX0
    for pxI in ix0 .. ix1:
      if inInnerY and pxI >= innerX0 and pxI <= innerX1:
        if fillCol.a == 255:
          let idx = (py * w + pxI) * 4
          px[idx] = fillCol.r; px[idx + 1] = fillCol.g
          px[idx + 2] = fillCol.b; px[idx + 3] = 255
        else:
          blendPixel(px, w, h, pxI, py, fillCol, 255'u8)
        continue
      let fx = float32(pxI) + 0.5'f32 - cx
      let d = roundedBoxSdf(fx, fy, hx, hy, r)
      if hasFill and d < 0.75'f32:
        let cov = clamp(0.5'f32 - d, 0.0'f32, 1.0'f32)
        if cov > 0.0'f32:
          blendPixel(px, w, h, pxI, py, fillCol, uint8(round(cov * 255.0'f32)))
      if hasStroke:
        let sd = abs(d + strokeW * 0.5'f32) - strokeW * 0.5'f32
        if sd < 0.75'f32:
          let cov = clamp(0.5'f32 - sd, 0.0'f32, 1.0'f32)
          if cov > 0.0'f32:
            blendPixel(px, w, h, pxI, py, strokeCol, uint8(round(cov * 255.0'f32)))

proc drawCircle(px: var seq[byte]; w, h: int; cx, cy, r: float32;
                fillCol, strokeCol: RgbaColor; hasFill, hasStroke: bool;
                strokeW: float32) =
  let pad = r + strokeW + 2.0'f32
  let ix0 = clamp(toPx(floor(cx - pad)), 0, w - 1)
  let iy0 = clamp(toPx(floor(cy - pad)), 0, h - 1)
  let ix1 = clamp(toPx(ceil(cx + pad)), 0, w - 1)
  let iy1 = clamp(toPx(ceil(cy + pad)), 0, h - 1)
  for py in iy0 .. iy1:
    let dy = float32(py) + 0.5'f32 - cy
    for pxI in ix0 .. ix1:
      let dx = float32(pxI) + 0.5'f32 - cx
      let d = sqrt(dx * dx + dy * dy) - r
      if hasFill and d < 0.75'f32:
        let cov = clamp(0.5'f32 - d, 0.0'f32, 1.0'f32)
        if cov > 0.0'f32:
          blendPixel(px, w, h, pxI, py, fillCol, uint8(round(cov * 255.0'f32)))
      if hasStroke:
        let sd = abs(d) - strokeW * 0.5'f32
        if sd < 0.75'f32:
          let cov = clamp(0.5'f32 - sd, 0.0'f32, 1.0'f32)
          if cov > 0.0'f32:
            blendPixel(px, w, h, pxI, py, strokeCol, uint8(round(cov * 255.0'f32)))

proc drawSegmentAA(px: var seq[byte]; w, h: int; x0, y0, x1, y1, sw: float32; col: RgbaColor) =
  ## SDF capsule anti-aliased line segment.
  if col.a == 0: return
  let halfW = max(0.5'f32, sw * 0.5'f32)
  # Fast axis-aligned hairline
  if abs(y1 - y0) < 0.01'f32:
    fillRectRaw(px, w, h, min(x0, x1), y0 - halfW, abs(x1 - x0), max(1.0'f32, sw), col)
    return
  if abs(x1 - x0) < 0.01'f32:
    fillRectRaw(px, w, h, x0 - halfW, min(y0, y1), max(1.0'f32, sw), abs(y1 - y0), col)
    return
  let pad = halfW + 1.5'f32
  let ix0 = clamp(toPx(floor(min(x0, x1) - pad)), 0, w - 1)
  let iy0 = clamp(toPx(floor(min(y0, y1) - pad)), 0, h - 1)
  let ix1 = clamp(toPx(ceil(max(x0, x1) + pad)), 0, w - 1)
  let iy1 = clamp(toPx(ceil(max(y0, y1) + pad)), 0, h - 1)
  let vx = x1 - x0
  let vy = y1 - y0
  let lenSq = max(1e-6'f32, vx * vx + vy * vy)
  for py in iy0 .. iy1:
    let fy = float32(py) + 0.5'f32 - y0
    for pxI in ix0 .. ix1:
      let fx = float32(pxI) + 0.5'f32 - x0
      let t = clamp((fx * vx + fy * vy) / lenSq, 0.0'f32, 1.0'f32)
      let dx = fx - vx * t
      let dy = fy - vy * t
      let dist = sqrt(dx * dx + dy * dy) - halfW
      if dist < 0.75'f32:
        let cov = clamp(0.5'f32 - dist, 0.0'f32, 1.0'f32)
        if cov > 0.0'f32:
          blendPixel(px, w, h, pxI, py, col, uint8(round(cov * 255.0'f32)))

proc fillPolygonAA(px: var seq[byte]; w, h: int; pts: seq[RichPoint];
                   scrollY: float32; col: RgbaColor) =
  if pts.len < 3 or col.a == 0: return
  var minY = 1e9'f32; var maxY = -1e9'f32
  for p in pts:
    let sy = p.y - scrollY
    if sy < minY: minY = sy
    if sy > maxY: maxY = sy
  let iy0 = clamp(toPx(floor(minY)), 0, h - 1)
  let iy1 = clamp(toPx(ceil(maxY)), 0, h - 1)
  var xs: seq[float32] = @[]
  for py in iy0 .. iy1:
    let fy = float32(py) + 0.5'f32
    xs.setLen(0)
    for i in 0 ..< pts.len:
      let a = pts[i]
      let b = pts[(i + 1) mod pts.len]
      let ay = a.y - scrollY
      let by = b.y - scrollY
      if (ay <= fy and by > fy) or (by <= fy and ay > fy):
        let t = (fy - ay) / (by - ay)
        xs.add a.x + t * (b.x - a.x)
    if xs.len < 2: continue
    xs.sort()
    var k = 0
    while k + 1 < xs.len:
      let x0 = clamp(toPx(floor(xs[k])), 0, w - 1)
      let x1 = clamp(toPx(ceil(xs[k + 1])), 0, w - 1)
      for pxI in x0 .. x1:
        blendPixel(px, w, h, pxI, py, col, 255'u8)
      k += 2

# ---------------------------------------------------------------------------
# TrueType Text Blitting
# ---------------------------------------------------------------------------

func fontRoleFor(fam: RichFontFamily; bold, italic: bool): FontRole =
  case fam
  of rffSans:
    if bold: frSansBold else: frSansRegular
  of rffMono:
    if bold: frMonoBold
    elif italic: frMonoItalic
    else: frMonoRegular

proc drawTextOp(px: var seq[byte]; w, h: int; op: RichDrawOp;
                scrollY: float32; pack: FontPack) =
  let baseY = op.y - scrollY
  if baseY + float32(op.fontSize) < 0 or baseY - float32(op.fontSize) * 1.5'f32 > float32(h):
    return
  let role = fontRoleFor(op.fontFamily, op.bold, op.italic)
  var penX = op.x
  let startX = penX

  if pack.hasTrueType():
    var i = 0
    let s = op.text
    while i < s.len:
      let b0 = uint32(uint8(s[i]))
      var cp: uint32
      if b0 < 0x80'u32:
        cp = b0; inc i
      elif (b0 and 0xE0'u32) == 0xC0'u32 and i + 1 < s.len:
        cp = ((b0 and 0x1F'u32) shl 6) or (uint32(uint8(s[i + 1])) and 0x3F'u32)
        i += 2
      elif (b0 and 0xF0'u32) == 0xE0'u32 and i + 2 < s.len:
        cp = ((b0 and 0x0F'u32) shl 12) or
             ((uint32(uint8(s[i + 1])) and 0x3F'u32) shl 6) or
             (uint32(uint8(s[i + 2])) and 0x3F'u32)
        i += 3
      elif (b0 and 0xF8'u32) == 0xF0'u32 and i + 3 < s.len:
        cp = ((b0 and 0x07'u32) shl 18) or
             ((uint32(uint8(s[i + 1])) and 0x3F'u32) shl 12) or
             ((uint32(uint8(s[i + 2])) and 0x3F'u32) shl 6) or
             (uint32(uint8(s[i + 3])) and 0x3F'u32)
        i += 4
      else:
        cp = ord('?').uint32; inc i

      let g = pack.getGlyph(role, cp, op.fontSize, op.italic)
      if g.width > 0 and g.height > 0:
        let gx0 = toPx(round(penX)) + g.bearingX
        let gy0 = toPx(round(baseY)) - g.bearingY
        for row in 0 ..< g.height:
          let dy = gy0 + row
          if dy < 0 or dy >= h: continue
          let rowOff = row * g.width
          for col in 0 ..< g.width:
            let a = g.alpha[rowOff + col]
            if a > 0:
              blendPixel(px, w, h, gx0 + col, dy, op.color, a)
      penX += g.advance
  else:
    # Minimal fallback horizontal bar representation if zero TTF fonts exist on disk
    let tw = fallbackMeasure(op.text, op.fontFamily, op.fontSize, op.bold, op.italic)
    fillRectRaw(px, w, h, penX, baseY - float32(op.fontSize) * 0.55'f32,
                tw, max(2.0'f32, float32(op.fontSize) * 0.28'f32), op.color)
    penX += tw

  if op.underline and penX > startX:
    fillRectRaw(px, w, h, startX, baseY + 2.0'f32, penX - startX, 1.0'f32, op.color)
  if op.strikethrough and penX > startX:
    fillRectRaw(px, w, h, startX, baseY - float32(op.fontSize) * 0.32'f32,
                penX - startX, 1.2'f32, op.color)

# ---------------------------------------------------------------------------
# Public Rasterization & Measurer API
# ---------------------------------------------------------------------------

proc makeTtfMeasurer*(pack: FontPack): TextMeasurer =
  let p = pack
  result = proc(text: string; family: RichFontFamily; pxSize: int;
                bold, italic: bool): float32 =
    if p.isNil or not p.hasTrueType():
      return fallbackMeasure(text, family, pxSize, bold, italic)
    p.measureTextWidth(text, fontRoleFor(family, bold, italic), pxSize, italic)

const MaxCanvasBytes* = 256 * 1024 * 1024
  ## The most a page's canvas may take by default: at 760 pixels wide, some
  ## 88000 rows.

proc rasterizeDisplayList*(dl: RichDisplayList; pack: FontPack;
                           scrollY = 0; viewHeight = 0;
                           maxBytes = MaxCanvasBytes): RgbaImage =
  ## Rasterize `dl` (or its `[scrollY .. scrollY + viewHeight)` slice) to an
  ## 8-bit anti-aliased `RgbaImage`. A canvas over `maxBytes` is a
  ## `ValueError`, raised before anything is allocated.
  let w = max(1, dl.width)
  let h = if viewHeight > 0: viewHeight else: max(1, dl.height)
  if h > maxBytes div 4 div w:
    raise newException(ValueError, "a page of " & $w & "x" & $h &
      " pixels is over the limit of " & $maxBytes & " bytes")
  var px = newSeq[byte](w * h * 4)

  # Fill canvas background
  let bg = dl.bgColor
  for i in 0 ..< w * h:
    let b = i * 4
    px[b] = bg.r; px[b + 1] = bg.g; px[b + 2] = bg.b; px[b + 3] = 255

  let sy = float32(max(0, scrollY))
  let fh = float32(h)

  for op in dl.ops:
    case op.kind
    of ropRect:
      let oy = op.y - sy
      if oy + op.h < 0 or oy > fh: continue
      if op.hasFill:
        fillRectRaw(px, w, h, op.x, oy, op.w, op.h, op.color)
    of ropRoundedRect:
      let oy = op.y - sy
      if oy + op.h < -4 or oy > fh + 4: continue
      drawRoundedRect(px, w, h, op.x, oy, op.w, op.h, op.radius,
                      op.color, op.strokeColor, op.hasFill, op.hasStroke,
                      max(1.0'f32, op.strokeWidth))
    of ropBorder, ropLine, ropRule:
      let y1 = op.y - sy
      let y2 = op.y2 - sy
      if max(y1, y2) < -4 or min(y1, y2) > fh + 4: continue
      drawSegmentAA(px, w, h, op.x, y1, op.x2, y2, max(1.0'f32, op.strokeWidth), op.strokeColor)
    of ropCircle:
      let cy = op.y - sy
      if cy + op.radius < -4 or cy - op.radius > fh + 4: continue
      drawCircle(px, w, h, op.x, cy, op.radius, op.color, op.strokeColor,
                 op.hasFill, op.hasStroke, max(1.0'f32, op.strokeWidth))
    of ropPolyline:
      if op.points.len >= 2:
        if op.hasFill and op.closed:
          fillPolygonAA(px, w, h, op.points, sy, op.color)
        if op.hasStroke:
          let sw = max(1.0'f32, op.strokeWidth)
          for i in 0 ..< op.points.len - 1:
            drawSegmentAA(px, w, h, op.points[i].x, op.points[i].y - sy,
                          op.points[i + 1].x, op.points[i + 1].y - sy, sw, op.strokeColor)
          if op.closed and op.points.len >= 3:
            drawSegmentAA(px, w, h, op.points[^1].x, op.points[^1].y - sy,
                          op.points[0].x, op.points[0].y - sy, sw, op.strokeColor)
    of ropText:
      drawTextOp(px, w, h, op, sy, pack)

  initRgbaImage(w, h, px)

proc renderRichHtmlToImage*(rawHtml: string; widthPx = 760; maxHeightPx = 0;
                            themeKind = rtkDark; pack: FontPack = nil;
                            css = ""): tuple[dl: RichDisplayList; img: RgbaImage] =
  let fp = if pack.isNil: loadDefaultFontPack() else: pack
  var opts = defaultLayoutOptions(widthPx, themeKind)
  if css.len > 0:
    opts.cssRules = parseLightweightCss(css)
  let dl = layoutRichHtml(rawHtml, opts, makeTtfMeasurer(fp))
  let vh = if maxHeightPx > 0: min(dl.height, maxHeightPx) else: dl.height
  let img = rasterizeDisplayList(dl, fp, scrollY = 0, viewHeight = vh)
  (dl, img)

proc renderRichHtmlToPng*(rawHtml: string; outPath: string; widthPx = 760;
                          maxHeightPx = 0; themeKind = rtkDark;
                          pack: FontPack = nil; css = ""): string =
  ## Renders sanitized Blessed HTML to PNG via `common/png.writePng`.
  ## Returns "" on success, or an error message.
  try:
    let (_, img) = renderRichHtmlToImage(rawHtml, widthPx, maxHeightPx, themeKind, pack, css)
    writePng(outPath, img.width, img.height, img.pixels)
  except ValueError as e:
    e.msg
