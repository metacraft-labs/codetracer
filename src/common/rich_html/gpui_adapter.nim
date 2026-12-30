## rich_html/gpui_adapter.nim
##
## Layer 3 — GPUI Native Paint Adapter for CodeTracer's shared Rich HTML Renderer.
##
## Lowers Layer 2's backend-agnostic `RichDisplayList` directly into GPUI's native
## scene primitives (`GpuiQuad` for filled/rounded/bordered boxes, `GpuiTextRun`
## for shaped text, and `GpuiVectorPath` for inline SVG lines/circles/polylines).
##
## ZERO layout duplication with TUI Graphical Preview — GPUI and TUI consume the
## exact same `RichDisplayList` from `layout_engine.nim`!

import ./layout_engine

type
  GpuiQuad* = object
    x*, y*, w*, h*: float32
    cornerRadius*: float32
    background*: RgbaColor
    borderColor*: RgbaColor
    borderWidth*: float32

  GpuiTextRun* = object
    x*, y*: float32
    text*: string
    color*: RgbaColor
    fontFamily*: RichFontFamily
    fontSizePx*: float32
    bold*, italic*, underline*, strikethrough*: bool

  GpuiVectorKind* = enum
    gvkLine
    gvkCircle
    gvkPolyline

  GpuiVectorPath* = object
    kind*: GpuiVectorKind
    x*, y*, x2*, y2*, radius*: float32
    points*: seq[RichPoint]
    closed*: bool
    fillColor*: RgbaColor
    strokeColor*: RgbaColor
    strokeWidth*: float32
    hasFill*, hasStroke*: bool

  GpuiPaintBatch* = object
    width*, height*: int
    background*: RgbaColor
    quads*: seq[GpuiQuad]
    textRuns*: seq[GpuiTextRun]
    vectors*: seq[GpuiVectorPath]

proc lowerDisplayListToGpui*(dl: RichDisplayList;
                             scrollY = 0; viewHeight = 0): GpuiPaintBatch =
  ## Lower `dl` (optionally clipped to `[scrollY .. scrollY + viewHeight)`) into
  ## native GPUI paint quads, text runs, and vector paths.
  let sy = float32(max(0, scrollY))
  let clip = viewHeight > 0
  let fh = float32(viewHeight)

  result = GpuiPaintBatch(
    width: dl.width,
    height: if clip: viewHeight else: dl.height,
    background: dl.bgColor,
    quads: newSeqOfCap[GpuiQuad](dl.ops.len div 2 + 8),
    textRuns: newSeqOfCap[GpuiTextRun](dl.ops.len div 2 + 8),
    vectors: @[],
  )

  for op in dl.ops:
    case op.kind
    of ropRect, ropRoundedRect:
      let oy = op.y - sy
      if clip and (oy + op.h < 0 or oy > fh): continue
      result.quads.add GpuiQuad(
        x: op.x, y: oy, w: op.w, h: op.h,
        cornerRadius: if op.kind == ropRoundedRect: op.radius else: 0.0'f32,
        background: if op.hasFill: op.color else: rgba(0, 0, 0, 0),
        borderColor: if op.hasStroke: op.strokeColor else: rgba(0, 0, 0, 0),
        borderWidth: if op.hasStroke: max(1.0'f32, op.strokeWidth) else: 0.0'f32,
      )
    of ropRule, ropBorder:
      let y1 = op.y - sy
      if clip and (y1 < -2 or y1 > fh + 2): continue
      result.quads.add GpuiQuad(
        x: op.x, y: y1,
        w: max(1.0'f32, abs(op.x2 - op.x)),
        h: max(1.0'f32, op.strokeWidth),
        background: op.strokeColor,
      )
    of ropText:
      let by = op.y - sy
      if clip and (by + float32(op.fontSize) < 0 or by - float32(op.fontSize) * 1.5'f32 > fh):
        continue
      result.textRuns.add GpuiTextRun(
        x: op.x, y: by,
        text: op.text,
        color: op.color,
        fontFamily: op.fontFamily,
        fontSizePx: float32(op.fontSize),
        bold: op.bold,
        italic: op.italic,
        underline: op.underline,
        strikethrough: op.strikethrough,
      )
    of ropLine:
      let y1 = op.y - sy
      let y2 = op.y2 - sy
      if clip and (max(y1, y2) < -4 or min(y1, y2) > fh + 4): continue
      result.vectors.add GpuiVectorPath(
        kind: gvkLine, x: op.x, y: y1, x2: op.x2, y2: y2,
        strokeColor: op.strokeColor, strokeWidth: max(1.0'f32, op.strokeWidth),
        hasStroke: true,
      )
    of ropCircle:
      let cy = op.y - sy
      if clip and (cy + op.radius < -4 or cy - op.radius > fh + 4): continue
      result.vectors.add GpuiVectorPath(
        kind: gvkCircle, x: op.x, y: cy, radius: op.radius,
        fillColor: op.color, strokeColor: op.strokeColor,
        strokeWidth: max(1.0'f32, op.strokeWidth),
        hasFill: op.hasFill, hasStroke: op.hasStroke,
      )
    of ropPolyline:
      var shifted = newSeq[RichPoint](op.points.len)
      for i, p in op.points:
        shifted[i] = RichPoint(x: p.x, y: p.y - sy)
      result.vectors.add GpuiVectorPath(
        kind: gvkPolyline, points: shifted, closed: op.closed,
        fillColor: op.color, strokeColor: op.strokeColor,
        strokeWidth: max(1.0'f32, op.strokeWidth),
        hasFill: op.hasFill, hasStroke: op.hasStroke,
      )

func totalPrimitives*(b: GpuiPaintBatch): int {.inline.} =
  b.quads.len + b.textRuns.len + b.vectors.len
