## rich_html/tui_graphics_bridge.nim
##
## Layer 3 — Terminal Graphics Bridge for CodeTracer's Rich HTML Renderer.
##
## Takes the EXACT `RgbaImage` produced by `rgba_raster.nim` (the same Layer 1-2
## graphical pipeline shared with GUI!) and emits it cleanly into CodeTracer's
## TUI through `src/common/terminal_graphics/{emit,cell_render,tiers,raster}.nim`:
##   * Kitty Graphics Protocol (`a=T,f=100` PNG with named placement `p=`, `C=1`, `q=2`,
##     or fast raw RGBA `a=T,f=32,s=W,v=H` for instant live typing updates)
##   * iTerm2 inline PNG
##   * Sixel (`emitSixelImage`)
##   * Unicode Octants (`itOctant`), Quadrants (`itQuadrant`), Half-Blocks (`itHalfBlock`),
##     and ASCII fallback (`itAscii`) via `renderCells` + `emitCellGrid`!

import std/[base64, os, strutils]
import ../png
import ../terminal_graphics/[tiers, raster, aspect, cell_render, emit]

type
  RichGraphicsMode* = enum
    rgmAuto
    rgmKittyPng
    rgmKittyRgba
    rgmITerm2
    rgmSixel
    rgmOctant
    rgmQuadrant
    rgmHalfBlock
    rgmAscii

  RichTerminalEmission* = object
    bytes*: string
    mode*: RichGraphicsMode
    imageId*: uint32
    emittedBytes*: int

const
  RichPreviewImageId* = 4950'u32
    ## Clear of `control_icons` (4800+) and `FrameImageId` (4900).
  RichPreviewPlacementId* = 1'u32

proc detectGraphicsMode*(override = rgmAuto): RichGraphicsMode =
  if override != rgmAuto:
    return override
  let term = getEnv("TERM").toLowerAscii()
  let termProg = getEnv("TERM_PROGRAM").toLowerAscii()
  if getEnv("KITTY_WINDOW_ID").len > 0 or "kitty" in term or
     "ghostty" in term or termProg in ["ghostty", "wezterm", "kitty"]:
    return rgmKittyPng
  if termProg in ["iterm.app", "iterm2"]:
    return rgmITerm2
  if term in ["mlterm", "foot", "yaft"] or "sixel" in term:
    return rgmSixel
  if getEnv("COLORTERM").toLowerAscii() in ["truecolor", "24bit"]:
    return rgmOctant
  rgmHalfBlock

func modeLabel*(m: RichGraphicsMode): string =
  case m
  of rgmAuto: "Auto"
  of rgmKittyPng: "Kitty-PNG"
  of rgmKittyRgba: "Kitty-RGBA"
  of rgmITerm2: "iTerm2"
  of rgmSixel: "Sixel"
  of rgmOctant: "Octant"
  of rgmQuadrant: "Quadrant"
  of rgmHalfBlock: "HalfBlock"
  of rgmAscii: "ASCII"

func kittyTransmitRgba*(img: RgbaImage; imageId: uint32;
                        cols, rows: int; placementId = 1'u32;
                        holdCursor = true; quiet = true): string =
  ## Fast Kitty `a=T,f=32,s=W,v=H` raw RGBA transmission (skips PNG encoding
  ## when streaming rapid keystroke updates in a local Kitty session).
  let b64 = base64.encode(img.pixels)
  var pos = 0
  result = newStringOfCap(b64.len + 256)
  while pos < b64.len:
    let chunkEnd = min(pos + KittyChunkBytes, b64.len)
    let more = if chunkEnd >= b64.len: 0 else: 1
    var ctrl: seq[string] = @[]
    if pos == 0:
      ctrl.add "a=T"
      ctrl.add "f=32"
      ctrl.add "s=" & $img.width
      ctrl.add "v=" & $img.height
      if imageId != 0: ctrl.add "i=" & $imageId
      if placementId != 0: ctrl.add "p=" & $placementId
      if cols > 0: ctrl.add "c=" & $cols
      if rows > 0: ctrl.add "r=" & $rows
      if holdCursor: ctrl.add "C=1"
      ctrl.add "m=" & $more
    else:
      ctrl.add "m=" & $more
    if quiet: ctrl.add "q=2"
    result.add ApcPrefix
    result.add ctrl.join(",")
    result.add ";"
    result.add b64[pos ..< chunkEnd]
    result.add StringTerminator
    pos = chunkEnd

proc clearPreviewGraphics*(mode: RichGraphicsMode; imageId = RichPreviewImageId;
                           wrapTmux = false): string =
  if mode in {rgmKittyPng, rgmKittyRgba}:
    result = kittyDelete(imageId, quiet = true)
    if wrapTmux:
      result = tmuxPassthroughEach(result)

proc emitRichImageToTui*(img: RgbaImage; mode: RichGraphicsMode;
                         originRow, originCol, cols, rows: int;
                         imageId = RichPreviewImageId;
                         placementId = RichPreviewPlacementId;
                         wrapTmux = false): RichTerminalEmission =
  ## Emit `img` at 1-based terminal cell `(originRow, originCol)` spanning
  ## `cols x rows` cells via `src/common/terminal_graphics/emit.nim`.
  let effMode = detectGraphicsMode(mode)
  let c = max(1, cols)
  let r = max(1, rows)
  let posEsc = "\x1b[" & $max(1, originRow) & ";" & $max(1, originCol) & "H"

  case effMode
  of rgmKittyPng, rgmAuto:
    let pngStr = encodePng(img.width, img.height, img.pixels)
    let pngBytes = cast[seq[byte]](pngStr)
    let em = emitProtocolImage(
      ipKitty, pngBytes, imageId, placementId, c, r,
      alreadyUploaded = false, wrapForTmux = wrapTmux, placement = ppReservedCells,
    )
    let body = "\x1b[s" & posEsc & em.bytes & "\x1b[u"
    RichTerminalEmission(bytes: body, mode: rgmKittyPng, imageId: imageId, emittedBytes: body.len)

  of rgmKittyRgba:
    var raw = kittyTransmitRgba(img, imageId, c, r, placementId, holdCursor = true, quiet = true)
    if wrapTmux: raw = tmuxPassthroughEach(raw)
    let body = "\x1b[s" & posEsc & raw & "\x1b[u"
    RichTerminalEmission(bytes: body, mode: rgmKittyRgba, imageId: imageId, emittedBytes: body.len)

  of rgmITerm2:
    let pngStr = encodePng(img.width, img.height, img.pixels)
    let pngBytes = cast[seq[byte]](pngStr)
    let em = emitProtocolImage(
      ipITerm2, pngBytes, 0'u32, 0'u32, c, r,
      alreadyUploaded = false, wrapForTmux = wrapTmux, placement = ppReservedCells,
    )
    let body = "\x1b[s" & posEsc & em.bytes & "\x1b[u"
    RichTerminalEmission(bytes: body, mode: rgmITerm2, imageId: 0'u32, emittedBytes: body.len)

  of rgmSixel:
    let (cw, ch) = DefaultSixelCellPx
    let em = emitSixelImage(img, c, r, cw, ch, wrapForTmux = wrapTmux)
    let body = "\x1b[s" & posEsc & em.bytes & "\x1b[u"
    RichTerminalEmission(bytes: body, mode: rgmSixel, imageId: 0'u32, emittedBytes: body.len)

  of rgmOctant, rgmQuadrant, rgmHalfBlock, rgmAscii:
    let tier =
      case effMode
      of rgmOctant: itOctant
      of rgmQuadrant: itQuadrant
      of rgmHalfBlock: itHalfBlock
      else: itAscii
    let writing = if effMode == rgmAscii: cwNone else: cwTrueColor
    let fit = fitToCells(img.width, img.height, DefaultCellAspect, c, r)
    let grid = renderCells(img, tier, fit)
    let em = emitCellImage(grid, writing, originRow = max(1, originRow),
                           originCol = max(1, originCol))
    RichTerminalEmission(bytes: em.bytes, mode: effMode, imageId: 0'u32, emittedBytes: em.bytes.len)
