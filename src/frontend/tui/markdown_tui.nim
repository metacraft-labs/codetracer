## src/frontend/tui/markdown_tui.nim
##
## Layer 4 — Ultra-Fast (<30 ms) CodeTracer TUI Rich Document Editor &
## Live Graphical Preview.
##
## Supports `.md`, `.org`, `.adoc`, `.rst`, and `.html` files through the shared
## Layer 1-3 pipeline (`src/common/rich_html`), completely bypassing replay-server,
## DAP, and trace initialization so cold startup stays well under 30 ms!
##
## Production terminal graphics features:
##   * Zero-dither 6x6x6 RLE horizontal strip-chunked square-pixel Sixel
##     (`\x1bP9;0q"1;1;W;H`) that never overflows tmux's 1 MiB DCS buffer
##   * Dynamic Retina HiDPI ÷2 logical-point cell scaling for Sixel (preserving
##     full resolution for Kitty & iTerm2 PNG)
##   * DEC Synchronized Output (`\x1b[?2026h` ... `\x1b[?2026l`) atomic frames
##   * 60 ms debounced `SIGWINCH` resize clear-and-repaint
##   * Proportional right-edge scrollbar (`┃`/`│`) + SGR 1006 mouse-wheel scroll
##   * `--preview-only` full-pane graphical preview mode (`Ctrl+F`)
##
## Keybindings:
##   * Typing / Enter / Backspace / Delete / Tab — live editing with instant re-highlight
##   * Arrow keys / Home / End / PageUp / PageDown / Mouse Wheel — smooth navigation
##   * Ctrl+P — toggle split-pane Live Graphical Preview (Kitty / Sixel / iTerm2 / Octant)
##   * Ctrl+F — toggle full-pane Graphical Preview (`--preview-only`)
##   * Ctrl+G — cycle graphics tier live (Sixel -> Octant -> iTerm2 -> Kitty -> HalfBlock)
##   * Ctrl+V — cycle preview content: Document -> Custom HTML Visualizer -> Rich Event Log
##   * Ctrl+T — toggle CodeTracer Dark / Light theme
##   * Ctrl+S — save file
##   * Ctrl+Q or Esc — quit cleanly (clearing any active Kitty placement)

import std/[math, monotimes, os, posix, strformat, strutils, termios, times]
import ../../common/rich_html
import ../../common/terminal_graphics/raster
import ../viewmodel/syntax/rich_html_bridge
when defined(ctRichHtmlTreeSitter):
  import ../viewmodel/syntax/ts_incremental

const
  SyncOutputBegin* = "\x1b[?2026h"
  SyncOutputEnd* = "\x1b[?2026l"
  ResizeDebounceMs* = 60.0
  DefaultSixelStripRows* = 12
  HiDpiCellWThreshold* = 12
  HiDpiCellHThreshold* = 26

proc encodeFastSixelStrips*(img: RgbaImage; originRow, originCol, cols, rows,
                            cellPxW, cellPxH: int;
                            stripRows = DefaultSixelStripRows): string =
  ## Blazing-fast, zero-dither 6x6x6 RLE Sixel encoder emitted as horizontal
  ## strips (default 12 rows per DCS sequence, each strictly << 64 KiB) with
  ## square-pixel `\x1bP9;0q"1;1;W;H` raster headers so it is physically
  ## impossible to overflow tmux's 1 MiB per-DCS cap, even on 14x34 Retina.
  let c = max(1, cols)
  let r = max(1, rows)
  let cw = max(1, cellPxW)
  let ch = max(1, cellPxH)
  let targetW = max(1, c * cw)
  let targetH = max(1, r * ch)
  let srcW = max(1, img.width)
  let srcH = max(1, img.height)
  let perStrip = max(1, stripRows)
  result = newStringOfCap(65536)

  var palIdx: array[216, int16]
  var bandUsed: array[216, bool]
  var usedCols = newSeqOfCap[int](64)
  var rowRowBuf = newSeq[int16](targetW * 6)

  var r0 = 0
  while r0 < r:
    let stripR = min(perStrip, r - r0)
    let yStart = r0 * ch
    let stripH = stripR * ch

    # Build palette only for colors appearing in this strip (6x6x6 cube)
    for k in 0 ..< 216: palIdx[k] = -1
    var palDefs = newStringOfCap(1024)
    var nextCid = 0

    var stripBuf = newStringOfCap(16384)
    stripBuf.add "\x1bP9;0q\"1;1;" & $targetW & ";" & $stripH

    # First pass over strip to assign compact palette IDs
    var bandY = 0
    while bandY < stripH:
      let maxDy = min(5, stripH - 1 - bandY)
      for dy in 0 .. maxDy:
        let sy = min(srcH - 1, ((yStart + bandY + dy) * srcH) div targetH)
        let srcRowOff = sy * srcW * 4
        var x = 0
        while x < targetW:
          let sx = min(srcW - 1, (x * srcW) div targetW)
          let p = srcRowOff + sx * 4
          let qr = (int(img.pixels[p]) * 5 + 127) div 255
          let qg = (int(img.pixels[p + 1]) * 5 + 127) div 255
          let qb = (int(img.pixels[p + 2]) * 5 + 127) div 255
          let key = qr * 36 + qg * 6 + qb
          if palIdx[key] < 0:
            palIdx[key] = int16(nextCid)
            palDefs.add "#" & $nextCid & ";2;" & $(qr * 20) & ";" & $(qg * 20) & ";" & $(qb * 20)
            inc nextCid
          inc x
      bandY += 6

    stripBuf.add palDefs

    # Second pass: emit 6-pixel bands with RLE
    bandY = 0
    while bandY < stripH:
      let maxDy = min(5, stripH - 1 - bandY)
      usedCols.setLen(0)
      for dy in 0 .. maxDy:
        let sy = min(srcH - 1, ((yStart + bandY + dy) * srcH) div targetH)
        let srcRowOff = sy * srcW * 4
        let dstRowOff = dy * targetW
        for x in 0 ..< targetW:
          let sx = min(srcW - 1, (x * srcW) div targetW)
          let p = srcRowOff + sx * 4
          let qr = (int(img.pixels[p]) * 5 + 127) div 255
          let qg = (int(img.pixels[p + 1]) * 5 + 127) div 255
          let qb = (int(img.pixels[p + 2]) * 5 + 127) div 255
          let cid = palIdx[qr * 36 + qg * 6 + qb]
          rowRowBuf[dstRowOff + x] = cid
          if not bandUsed[cid]:
            bandUsed[cid] = true
            usedCols.add int(cid)

      for ci, cid in usedCols:
        if ci > 0: stripBuf.add '$'
        stripBuf.add "#" & $cid
        var runCh = '\0'
        var runLen = 0
        for x in 0 ..< targetW:
          var mask = 0
          for dy in 0 .. maxDy:
            if rowRowBuf[dy * targetW + x] == int16(cid):
              mask = mask or (1 shl dy)
          let ch = chr(63 + mask)
          if ch == runCh:
            inc runLen
          else:
            if runLen >= 4:
              stripBuf.add "!" & $runLen & $runCh
            elif runLen > 0:
              for _ in 0 ..< runLen: stripBuf.add runCh
            runCh = ch
            runLen = 1
        if runLen >= 4:
          stripBuf.add "!" & $runLen & $runCh
        elif runLen > 0:
          for _ in 0 ..< runLen: stripBuf.add runCh
        bandUsed[cid] = false

      if bandY + 6 < stripH:
        stripBuf.add '-'
      bandY += 6

    stripBuf.add "\x1b\\"
    # Position this strip at its exact pane row/col (raw unwrapped Sixel for tmux 3.8!)
    result.add "\x1b[" & $(originRow + r0) & ";" & $originCol & "H"
    result.add stripBuf
    r0 += stripR

type
  PreviewSource* = enum
    psDocument
    psCustomVisualizer
    psEventLog

  MarkdownTuiState* = object
    filePath*: string
    format*: RichDocFormat
    lines*: seq[string]
    cursorRow*: int
    cursorCol*: int
    scrollRow*: int
    dirty*: bool
    termCols*: int
    termRows*: int
    termPixelW*: int
    termPixelH*: int
    previewOpen*: bool
    previewOnly*: bool
    previewScrollPx*: int
    previewViewH*: int
    previewSource*: PreviewSource
    themeKind*: RichThemeKind
    graphicsMode*: RichGraphicsMode
    wrapTmux*: bool
    syncOutput*: bool
    startupMs*: float64
    statusMsg*: string
    fontPack*: FontPack
    cachedHtml*: string
    cachedDl*: RichDisplayList
    cachedDlWidth*: int
    cachedDlTheme*: RichThemeKind
    cachedDlSource*: PreviewSource
    previewDirty*: bool

  TuiKeyKind* = enum
    tkNone, tkChar, tkEnter, tkBackspace, tkDelete, tkTab,
    tkUp, tkDown, tkLeft, tkRight, tkHome, tkEnd, tkPageUp, tkPageDown,
    tkWheelUp, tkWheelDown,
    tkCtrlP, tkCtrlF, tkCtrlG, tkCtrlV, tkCtrlT, tkCtrlS, tkCtrlQ, tkEsc

  TuiKey* = object
    kind*: TuiKeyKind
    ch*: char

# ---------------------------------------------------------------------------
# POSIX Terminal Size, Retina HiDPI Scaling & SIGWINCH Debounce
# ---------------------------------------------------------------------------

type
  WinSize {.importc: "struct winsize", header: "<sys/ioctl.h>".} = object
    ws_row: cushort
    ws_col: cushort
    ws_xpixel: cushort
    ws_ypixel: cushort

const TIOCGWINSZ = 0x5413'u
proc cIoctl(fd: cint; req: culong; arg: pointer): cint {.importc: "ioctl", header: "<sys/ioctl.h>".}
var SIGWINCH {.importc: "SIGWINCH", header: "<signal.h>".}: cint

var gWinchFlag {.volatile.}: cint = 0

proc handleSigWinch(sig: cint) {.noconv.} =
  discard sig
  gWinchFlag = 1

proc queryTermSize*(): tuple[cols, rows, pxW, pxH: int] =
  var ws: WinSize
  if cIoctl(STDOUT_FILENO, TIOCGWINSZ, addr ws) == 0 and ws.ws_col > 0 and ws.ws_row > 0:
    return (int(ws.ws_col), int(ws.ws_row), int(ws.ws_xpixel), int(ws.ws_ypixel))
  let envCols = try: parseInt(getEnv("COLUMNS", "120")) except ValueError: 120
  let envRows = try: parseInt(getEnv("LINES", "36")) except ValueError: 36
  (max(40, envCols), max(12, envRows), 0, 0)

func resolvePreviewCellPx*(termCols, termRows, termPixelW, termPixelH: int;
                           mode: RichGraphicsMode): tuple[cellW, cellH, hidpi: int] =
  ## Compute terminal cell pixel size with Retina HiDPI ÷2 logical-point scaling
  ## for Sixel (`cellH >= 26` or `cellW >= 12`) while preserving full physical
  ## resolution for Kitty and iTerm2 PNG.
  let rawCellW =
    if termPixelW > 0 and termCols > 0: clamp(termPixelW div termCols, 6, 24)
    else: 9
  var rawCellH =
    if termPixelH > 0 and termRows > 0: max(12, termPixelH div termRows)
    else: 18
  # Guard against stale SSH TIOCGWINSZ ypixel after window height shrink (e.g. 14x99!)
  if rawCellH > rawCellW * 3:
    rawCellH = (rawCellW * 24) div 10
  rawCellH = clamp(rawCellH, 12, 40)
  let hidpi = if rawCellW >= HiDpiCellWThreshold or rawCellH >= HiDpiCellHThreshold: 2 else: 1
  if mode == rgmSixel and hidpi == 2:
    (max(6, (rawCellW + 1) div 2), max(12, (rawCellH + 1) div 2), hidpi)
  else:
    (rawCellW, rawCellH, hidpi)

func shouldFlushResize*(resizePending: bool; elapsedMs: float64;
                        debounceMs = ResizeDebounceMs): bool {.inline.} =
  ## Return true once a pending SIGWINCH resize has been quiescent for `debounceMs`.
  resizePending and elapsedMs >= debounceMs

func parseSgrMouseKey*(sgrBody: string): TuiKey =
  ## Parse the parameter payload of an SGR 1006 mouse sequence (`btn;x;y`).
  let parts = sgrBody.split(';')
  if parts.len >= 1:
    try:
      let btn = parseInt(parts[0])
      if btn == 64: return TuiKey(kind: tkWheelUp)
      if btn == 65: return TuiKey(kind: tkWheelDown)
    except ValueError:
      discard
  TuiKey(kind: tkNone)

# ---------------------------------------------------------------------------
# State Init & Editing Operations
# ---------------------------------------------------------------------------

proc ensureUnifiedSyntaxHighlighter*() =
  ## Lazily wire `rich_html`'s code-block highlighter hook to the unified
  ## `SyntaxHighlightVM` core if no custom hook is already installed.
  ## Performs zero grammar parsing at startup — Monarch and (when compiled with
  ## `-d:ctRichHtmlTreeSitter`) Tree-sitter initialize lazily only when a
  ## visible code fence actually needs highlighting.
  if getRichCodeBlockHighlighter().isNil:
    when defined(ctRichHtmlTreeSitter):
      installUnifiedSyntaxHighlighter(
        tier1Factory = proc(): SyntaxTier1Backend = newTreeSitterBackend())
    else:
      installUnifiedSyntaxHighlighter()

proc initMarkdownTui*(filePath = ""; initialContent = "";
                      themeKind = rtkDark;
                      graphicsMode = rgmAuto;
                      previewOpen = false;
                      previewOnly = false;
                      previewSource = psDocument;
                      syncOutput = true;
                      startupMs = 0.0): MarkdownTuiState =
  ensureUnifiedSyntaxHighlighter()
  var content = initialContent
  var fmt = dfMarkdown
  if filePath.len > 0:
    fmt = detectDocFormat(filePath)
    if content.len == 0 and fileExists(filePath):
      content = readFile(filePath)
  if content.len == 0:
    content = SampleMarkdownDoc
  let (c, r, pw, ph) = queryTermSize()
  var lns = content.splitLines()
  if lns.len == 0: lns = @[""]
  MarkdownTuiState(
    filePath: filePath,
    format: fmt,
    lines: lns,
    termCols: c,
    termRows: r,
    termPixelW: pw,
    termPixelH: ph,
    previewOpen: previewOpen or previewOnly,
    previewOnly: previewOnly,
    previewScrollPx: 0,
    previewViewH: 600,
    previewSource: previewSource,
    themeKind: themeKind,
    graphicsMode: detectGraphicsMode(graphicsMode),
    wrapTmux: getEnv("TMUX").len > 0,
    syncOutput: syncOutput,
    startupMs: startupMs,
    previewDirty: true,
  )

proc ensureFontPack*(s: var MarkdownTuiState) =
  if s.fontPack.isNil:
    s.fontPack = loadDefaultFontPack()

proc clampCursor*(s: var MarkdownTuiState) =
  if s.lines.len == 0: s.lines = @[""]
  s.cursorRow = clamp(s.cursorRow, 0, s.lines.len - 1)
  s.cursorCol = clamp(s.cursorCol, 0, s.lines[s.cursorRow].len)
  let bodyRows = max(1, s.termRows - 2)
  if s.cursorRow < s.scrollRow:
    s.scrollRow = s.cursorRow
  elif s.cursorRow >= s.scrollRow + bodyRows:
    s.scrollRow = s.cursorRow - bodyRows + 1

proc fullText*(s: MarkdownTuiState): string =
  s.lines.join("\n")

proc clampPreviewScroll*(s: var MarkdownTuiState) =
  let maxScroll = max(0, s.cachedDl.height - max(1, s.previewViewH))
  s.previewScrollPx = clamp(s.previewScrollPx, 0, maxScroll)

proc syncPreviewToCursor*(s: var MarkdownTuiState) =
  if s.previewSource == psDocument and not s.previewOnly and s.lines.len > 1:
    let maxScroll = max(0, s.cachedDl.height - max(1, s.previewViewH))
    let ratio = float64(s.cursorRow) / float64(s.lines.len - 1)
    s.previewScrollPx = clamp(int(round(ratio * float64(maxScroll))), 0, maxScroll)

proc nextGraphicsMode*(m: RichGraphicsMode): RichGraphicsMode =
  case m
  of rgmSixel: rgmOctant
  of rgmOctant: rgmITerm2
  of rgmITerm2: rgmKittyPng
  of rgmKittyPng: rgmHalfBlock
  else: rgmSixel

proc applyKey*(s: var MarkdownTuiState; key: TuiKey): bool =
  ## Apply one key event to editor state. Returns `true` to quit.
  s.statusMsg = ""
  let previewNav = s.previewOnly or (s.previewOpen and s.previewSource != psDocument)
  let stepPx = 64
  let pagePx = max(160, (s.previewViewH * 85) div 100)
  case key.kind
  of tkCtrlQ, tkEsc:
    return true
  of tkCtrlP:
    s.previewOpen = not s.previewOpen
    if not s.previewOpen: s.previewOnly = false
    s.previewDirty = true
    s.statusMsg = if s.previewOpen: "Graphical Preview ON" else: "Graphical Preview OFF"
  of tkCtrlF:
    s.previewOnly = not s.previewOnly
    if s.previewOnly: s.previewOpen = true
    s.previewDirty = true
    s.statusMsg = if s.previewOnly: "Full Graphical Preview" else: "Split Editor + Preview"
  of tkCtrlG:
    s.graphicsMode = nextGraphicsMode(s.graphicsMode)
    s.previewDirty = true
    s.statusMsg = "Graphics tier: " & modeLabel(s.graphicsMode)
  of tkCtrlV:
    s.previewSource =
      case s.previewSource
      of psDocument: psCustomVisualizer
      of psCustomVisualizer: psEventLog
      of psEventLog: psDocument
    s.previewOpen = true
    s.previewScrollPx = 0
    s.previewDirty = true
    s.statusMsg =
      case s.previewSource
      of psDocument: "Preview: Live Document"
      of psCustomVisualizer: "Preview: Custom HTML Debug Visualizer"
      of psEventLog: "Preview: Rich Event Log Stream"
  of tkCtrlT:
    s.themeKind = if s.themeKind == rtkDark: rtkLight else: rtkDark
    s.previewDirty = true
    s.statusMsg = if s.themeKind == rtkDark: "Theme: CodeTracer Dark" else: "Theme: CodeTracer Light"
  of tkCtrlS:
    if s.filePath.len > 0:
      try:
        writeFile(s.filePath, s.fullText())
        s.dirty = false
        s.statusMsg = "Saved " & extractFilename(s.filePath)
      except CatchableError as e:
        s.statusMsg = "Save failed: " & e.msg
    else:
      s.statusMsg = "No file path set"
  of tkWheelUp:
    if previewNav:
      s.previewScrollPx -= stepPx * 2
      s.clampPreviewScroll()
    else:
      s.cursorRow = max(0, s.cursorRow - 4)
      s.syncPreviewToCursor()
  of tkWheelDown:
    if previewNav:
      s.previewScrollPx += stepPx * 2
      s.clampPreviewScroll()
    else:
      s.cursorRow = min(s.lines.len - 1, s.cursorRow + 4)
      s.syncPreviewToCursor()
  of tkUp:
    if previewNav:
      s.previewScrollPx -= stepPx
      s.clampPreviewScroll()
    else:
      if s.cursorRow > 0: dec s.cursorRow
      s.syncPreviewToCursor()
  of tkDown:
    if previewNav:
      s.previewScrollPx += stepPx
      s.clampPreviewScroll()
    else:
      if s.cursorRow + 1 < s.lines.len: inc s.cursorRow
      s.syncPreviewToCursor()
  of tkLeft:
    if not previewNav:
      if s.cursorCol > 0: dec s.cursorCol
      elif s.cursorRow > 0:
        dec s.cursorRow
        s.cursorCol = s.lines[s.cursorRow].len
  of tkRight:
    if not previewNav:
      if s.cursorCol < s.lines[s.cursorRow].len: inc s.cursorCol
      elif s.cursorRow + 1 < s.lines.len:
        inc s.cursorRow
        s.cursorCol = 0
  of tkHome:
    if previewNav:
      s.previewScrollPx = 0
    else:
      s.cursorCol = 0
  of tkEnd:
    if previewNav:
      s.previewScrollPx = max(0, s.cachedDl.height - max(1, s.previewViewH))
    else:
      s.cursorCol = s.lines[s.cursorRow].len
  of tkPageUp:
    if previewNav:
      s.previewScrollPx -= pagePx
      s.clampPreviewScroll()
    else:
      s.cursorRow = max(0, s.cursorRow - max(1, s.termRows - 4))
      s.syncPreviewToCursor()
  of tkPageDown:
    if previewNav:
      s.previewScrollPx += pagePx
      s.clampPreviewScroll()
    else:
      s.cursorRow = min(s.lines.len - 1, s.cursorRow + max(1, s.termRows - 4))
      s.syncPreviewToCursor()
  of tkChar:
    if previewNav:
      case key.ch
      of 'j', ' ':
        s.previewScrollPx += (if key.ch == ' ': pagePx else: stepPx)
        s.clampPreviewScroll()
      of 'k', 'b':
        s.previewScrollPx -= (if key.ch == 'b': pagePx else: stepPx)
        s.clampPreviewScroll()
      of 'g':
        s.previewScrollPx = 0
      of 'G':
        s.previewScrollPx = max(0, s.cachedDl.height - max(1, s.previewViewH))
      of 'q':
        return true
      else: discard
    else:
      let ln = s.lines[s.cursorRow]
      s.lines[s.cursorRow] = ln[0 ..< s.cursorCol] & $key.ch & ln[s.cursorCol .. ^1]
      inc s.cursorCol
      s.dirty = true
      s.previewDirty = true
  of tkTab:
    let ln = s.lines[s.cursorRow]
    s.lines[s.cursorRow] = ln[0 ..< s.cursorCol] & "  " & ln[s.cursorCol .. ^1]
    s.cursorCol += 2
    s.dirty = true
    s.previewDirty = true
  of tkEnter:
    let ln = s.lines[s.cursorRow]
    let left = ln[0 ..< s.cursorCol]
    let right = ln[s.cursorCol .. ^1]
    s.lines[s.cursorRow] = left
    s.lines.insert(right, s.cursorRow + 1)
    inc s.cursorRow
    s.cursorCol = 0
    s.dirty = true
    s.previewDirty = true
  of tkBackspace:
    if s.cursorCol > 0:
      let ln = s.lines[s.cursorRow]
      s.lines[s.cursorRow] = ln[0 ..< s.cursorCol - 1] & ln[s.cursorCol .. ^1]
      dec s.cursorCol
      s.dirty = true
      s.previewDirty = true
    elif s.cursorRow > 0:
      let cur = s.lines[s.cursorRow]
      let prevLen = s.lines[s.cursorRow - 1].len
      s.lines[s.cursorRow - 1].add cur
      s.lines.delete(s.cursorRow)
      dec s.cursorRow
      s.cursorCol = prevLen
      s.dirty = true
      s.previewDirty = true
  of tkDelete:
    let ln = s.lines[s.cursorRow]
    if s.cursorCol < ln.len:
      s.lines[s.cursorRow] = ln[0 ..< s.cursorCol] & ln[s.cursorCol + 1 .. ^1]
      s.dirty = true
      s.previewDirty = true
    elif s.cursorRow + 1 < s.lines.len:
      s.lines[s.cursorRow].add s.lines[s.cursorRow + 1]
      s.lines.delete(s.cursorRow + 1)
      s.dirty = true
      s.previewDirty = true
  of tkNone:
    discard
  s.clampCursor()
  false

# ---------------------------------------------------------------------------
# True-Color ANSI Editor Renderer (CodeTracer Design Tokens)
# ---------------------------------------------------------------------------

func ansiFg(c: RgbaColor): string {.inline.} =
  "\x1b[38;2;" & $int(c.r) & ";" & $int(c.g) & ";" & $int(c.b) & "m"

func ansiBg(c: RgbaColor): string {.inline.} =
  "\x1b[48;2;" & $int(c.r) & ";" & $int(c.g) & ";" & $int(c.b) & "m"

func spanStyleAnsi(k: RichSpanKind; th: RichTheme): string =
  case k
  of rskPlain: ansiFg(th.textBody)
  of rskHeading1: "\x1b[1m" & ansiFg(th.textHeading)
  of rskHeading2: "\x1b[1m" & ansiFg(th.link)
  of rskHeading3: "\x1b[1m" & ansiFg(th.accent)
  of rskHeading4: "\x1b[1m" & ansiFg(th.tokType)
  of rskHeadingMarker: ansiFg(th.textMuted)
  of rskBold: "\x1b[1m" & ansiFg(th.textHeading)
  of rskItalic: "\x1b[3m" & ansiFg(th.textBody)
  of rskBoldItalic: "\x1b[1;3m" & ansiFg(th.textHeading)
  of rskStrike: "\x1b[9m" & ansiFg(th.textMuted)
  of rskInlineCode: ansiFg(th.codeInlineFg) & ansiBg(th.codeInlineBg)
  of rskLinkText: "\x1b[4m" & ansiFg(th.link)
  of rskLinkUrl: ansiFg(th.textMuted)
  of rskListBullet: "\x1b[1m" & ansiFg(th.accent)
  of rskCheckboxDone: "\x1b[1m" & ansiFg(th.toneSuccessFg)
  of rskCheckboxTodo: ansiFg(th.textMuted)
  of rskCheckboxPartial: "\x1b[1m" & ansiFg(th.toneWarnFg)
  of rskQuoteBar: ansiFg(th.accent)
  of rskQuoteText: "\x1b[3m" & ansiFg(th.textSubtle)
  of rskRule: ansiFg(th.borderPrimary)
  of rskFence: ansiFg(th.textMuted)
  of rskTablePipe: ansiFg(th.borderPrimary)
  of rskTableHeader: "\x1b[1m" & ansiFg(th.textHeading)
  of rskBadgeTodo: "\x1b[1m" & ansiFg(th.toneAccentFg) & ansiBg(th.toneAccentBg)
  of rskBadgeDone: "\x1b[1m" & ansiFg(th.toneSuccessFg) & ansiBg(th.toneSuccessBg)
  of rskBadgeNext: "\x1b[1m" & ansiFg(th.toneInfoFg) & ansiBg(th.toneInfoBg)
  of rskBadgeWarn: "\x1b[1m" & ansiFg(th.toneWarnFg) & ansiBg(th.toneWarnBg)
  of rskPriority: "\x1b[1m" & ansiFg(th.toneWarnFg)
  of rskTag: ansiFg(th.toneAccentFg)
  of rskDirective: ansiFg(th.tokMeta)
  of rskDrawer: ansiFg(th.textMuted)
  of rskAdmonition: "\x1b[1m" & ansiFg(th.toneInfoFg)
  of rskCodePlain: ansiFg(th.textBody)
  of rskCodeKw: "\x1b[1m" & ansiFg(th.tokKw)
  of rskCodeType: ansiFg(th.tokType)
  of rskCodeStr: ansiFg(th.tokStr)
  of rskCodeNum: ansiFg(th.tokNum)
  of rskCodeCmt: "\x1b[3m" & ansiFg(th.tokCmt)
  of rskCodeFn: ansiFg(th.tokFn)
  of rskCodeOp: ansiFg(th.tokOp)
  of rskCodeMeta: ansiFg(th.tokMeta)
  of rskCodePunct: ansiFg(th.tokPunct)

proc activePreviewHtml*(s: MarkdownTuiState): string =
  case s.previewSource
  of psDocument: docToBlessedHtml(s.format, s.fullText())
  of psCustomVisualizer: SampleCustomVisualizerHtml
  of psEventLog: SampleEventLogHtml

proc drawScrollbarCol*(buf: var string; screenCol, topRow, bodyRows: int;
                       offset, viewSpan, totalSpan: int; th: RichTheme) =
  ## Draw a crisp 1-column proportional vertical scrollbar (`┃` thumb over `│` track).
  if bodyRows <= 0: return
  let thumbLen =
    if totalSpan <= viewSpan or totalSpan <= 0: bodyRows
    else: clamp(int(round(float64(bodyRows) * float64(viewSpan) / float64(totalSpan))), 2, bodyRows)
  let maxOff = max(1, totalSpan - viewSpan)
  let maxTop = max(0, bodyRows - thumbLen)
  let thumbTop =
    if totalSpan <= viewSpan: 0
    else: clamp(int(round(float64(maxTop) * float64(offset) / float64(maxOff))), 0, maxTop)
  for r in 0 ..< bodyRows:
    let screenRow = topRow + r
    buf.add "\x1b[" & $screenRow & ";" & $screenCol & "H" & ansiBg(th.panelBg)
    if r >= thumbTop and r < thumbTop + thumbLen:
      buf.add ansiFg(th.accent) & "┃"
    else:
      buf.add ansiFg(th.borderSubtle) & "│"
  buf.add "\x1b[0m"

proc renderEditorAndPreview*(s: var MarkdownTuiState): string =
  ## Render complete TUI frame (top bar + syntax-highlighted editor + optional
  ## split-pane or full-pane Live Graphical Preview + proportional vertical scrollbars
  ## + status bar) as one atomic byte string wrapped in DEC `?2026` sync markers.
  let th = themeFor(s.themeKind)
  let cols = max(40, s.termCols)
  let rows = max(10, s.termRows)
  let bodyRows = rows - 2
  let editorCols =
    if s.previewOnly: 0
    elif s.previewOpen: max(22, (cols - 2) div 2)
    else: cols - 1
  let previewStartCol =
    if s.previewOnly: 1
    elif s.previewOpen: editorCols + 2
    else: cols + 1
  # Reserve 1 rightmost column for the graphical preview vertical scrollbar
  let previewCols =
    if s.previewOnly: max(10, cols - 1)
    elif s.previewOpen: max(10, cols - editorCols - 2)
    else: 0

  var buf = newStringOfCap(cols * rows * 12)
  if s.syncOutput:
    buf.add SyncOutputBegin
  buf.add "\x1b[?25l"

  # 1. Top title bar
  let fname = if s.filePath.len > 0: extractFilename(s.filePath) else: "untitled.md"
  let dirtyMark = if s.dirty: " *" else: ""
  let modePill = " " & formatShortTag(s.format) & " "
  let previewTag =
    if not s.previewOpen: "Editor Only"
    else:
      let layoutLbl = if s.previewOnly: "Full" else: "Split"
      case s.previewSource
      of psDocument: layoutLbl & " Preview (" & modeLabel(s.graphicsMode) & ")"
      of psCustomVisualizer: "Custom HTML Visualizer (" & modeLabel(s.graphicsMode) & ")"
      of psEventLog: "Rich Event Log (" & modeLabel(s.graphicsMode) & ")"
  let leftHdr = " CodeTracer TUI " & modePill & " " & fname & dirtyMark
  let rightHdr = previewTag & " "
  var hdrLine = leftHdr
  if leftHdr.len + rightHdr.len + 1 <= cols:
    hdrLine = leftHdr & repeat(' ', cols - leftHdr.len - rightHdr.len) & rightHdr
  else:
    let maxL = max(8, cols - rightHdr.len - 1)
    let truncL = if leftHdr.len > maxL: leftHdr[0 ..< maxL] else: leftHdr
    hdrLine = truncL & repeat(' ', max(1, cols - truncL.len - rightHdr.len)) & rightHdr
  if hdrLine.len > cols: hdrLine = hdrLine[0 ..< cols]
  buf.add "\x1b[1;1H" & ansiBg(th.panelBg) & ansiFg(th.textHeading)
  let splitAt = max(0, hdrLine.len - rightHdr.len)
  buf.add "\x1b[1m" & hdrLine[0 ..< splitAt] & "\x1b[22m" & ansiFg(th.accent) & hdrLine[splitAt .. ^1] & "\x1b[0m"

  # 2. Editor pane (when not previewOnly) + clear preview canvas
  var gutterW = 4
  if not s.previewOnly:
    let visEnd = min(s.lines.len, s.scrollRow + bodyRows + 4)
    let visText = if visEnd > 0: s.lines[0 ..< visEnd].join("\n") else: ""
    let hl = highlightDocLines(s.format, visText)
    gutterW = max(4, ($s.lines.len).len + 2)
    let textW = max(8, editorCols - gutterW)

    for r in 0 ..< bodyRows:
      let screenRow = r + 2
      let docRow = s.scrollRow + r
      buf.add "\x1b[" & $screenRow & ";1H"
      let isCur = docRow == s.cursorRow
      let lineBg =
        if isCur: th.panelBg
        elif docRow < hl.len and hl[docRow].inCodeBlock: th.codeBg
        else: th.canvasBg
      buf.add ansiBg(lineBg)

      if docRow < s.lines.len:
        let numStr = align($(docRow + 1), gutterW - 1) & " "
        buf.add (if isCur: ansiFg(th.accent) else: ansiFg(th.textMuted)) & numStr
        var colUsed = 0
        if docRow < hl.len:
          for sp in hl[docRow].spans:
            if colUsed >= textW: break
            var chunk = sp.text
            if colUsed + chunk.len > textW:
              chunk = chunk[0 ..< (textW - colUsed)]
            buf.add "\x1b[22;23;24;29m" & ansiBg(lineBg) & spanStyleAnsi(sp.kind, th) & chunk
            colUsed += chunk.len
        if colUsed < textW:
          buf.add "\x1b[22;23;24;29m" & ansiBg(lineBg) & repeat(' ', textW - colUsed)
      else:
        buf.add ansiFg(th.textMuted) & align("~", gutterW - 1) & " " & repeat(' ', textW)

      if s.previewOpen:
        buf.add "\x1b[0m" & ansiBg(th.canvasBg) & ansiFg(th.borderSubtle) & "│"
        buf.add ansiBg(th.canvasBg) & repeat(' ', previewCols)
      buf.add "\x1b[0m"

    if not s.previewOpen:
      drawScrollbarCol(buf, cols, 2, bodyRows, s.scrollRow, bodyRows, s.lines.len, th)
  else:
    for r in 0 ..< bodyRows:
      let screenRow = r + 2
      buf.add "\x1b[" & $screenRow & ";1H" & ansiBg(th.canvasBg) & repeat(' ', previewCols) & "\x1b[0m"

  # 3. Graphical Preview Pane (Layer 1 -> Layer 2 -> Layer 3 -> terminal_graphics)
  var scrollInfo = ""
  if s.previewOpen and previewCols >= 10 and bodyRows >= 4:
    s.ensureFontPack()
    let (cellW, cellH, _) = resolvePreviewCellPx(
      s.termCols, s.termRows, s.termPixelW, s.termPixelH, s.graphicsMode
    )
    var previewPxW = max(120, previewCols * cellW)
    var previewPxH = max(80, bodyRows * cellH)
    const MaxLogicalDim = 1800
    if previewPxW > MaxLogicalDim or previewPxH > MaxLogicalDim:
      let scale = min(float64(MaxLogicalDim) / float64(previewPxW),
                      float64(MaxLogicalDim) / float64(previewPxH))
      previewPxW = max(120, int(round(float64(previewPxW) * scale)))
      previewPxH = max(80, int(round(float64(previewPxH) * scale)))
    s.previewViewH = previewPxH

    if s.previewDirty or s.cachedDlWidth != previewPxW or
       s.cachedDlTheme != s.themeKind or s.cachedDlSource != s.previewSource:
      s.cachedHtml = s.activePreviewHtml()
      let opts = defaultLayoutOptions(previewPxW, s.themeKind)
      s.cachedDl = layoutRichHtml(s.cachedHtml, opts, makeTtfMeasurer(s.fontPack))
      s.cachedDlWidth = previewPxW
      s.cachedDlTheme = s.themeKind
      s.cachedDlSource = s.previewSource
      s.previewDirty = false

    s.clampPreviewScroll()
    let maxScrollPx = max(0, s.cachedDl.height - previewPxH)
    let pct =
      if maxScrollPx <= 0: 100
      else: clamp(int(round(float64(s.previewScrollPx) * 100.0 / float64(maxScrollPx))), 0, 100)
    scrollInfo = fmt" | {s.previewScrollPx}/{s.cachedDl.height}px ({pct}%)"

    let img = rasterizeDisplayList(s.cachedDl, s.fontPack, scrollY = s.previewScrollPx,
                                   viewHeight = previewPxH)
    if s.graphicsMode == rgmSixel:
      # Emit RAW unwrapped strip-chunked Sixel at exact 1x logical cell pixels
      # so Retina iTerm2 + tmux 3.8 render 1:1 strictly inside pane bounds!
      buf.add "\x1b[s"
      buf.add encodeFastSixelStrips(img, 2, previewStartCol, previewCols, bodyRows,
                                    cellW, cellH)
      buf.add "\x1b[u"
    else:
      let em = emitRichImageToTui(img, s.graphicsMode,
                                  originRow = 2, originCol = previewStartCol,
                                  cols = previewCols, rows = bodyRows,
                                  wrapTmux = s.wrapTmux)
      buf.add em.bytes
    # Draw crisp vertical scrollbar in column `cols` (strictly outside image cells)
    drawScrollbarCol(buf, cols, 2, bodyRows, s.previewScrollPx, previewPxH, s.cachedDl.height, th)
  else:
    buf.add clearPreviewGraphics(s.graphicsMode, wrapTmux = s.wrapTmux)

  # 4. Bottom status bar (strictly <= cols visual cells so row `rows` NEVER wraps!)
  let leftStatus =
    if s.previewOnly:
      fmt" {formatShortTag(s.format)}{scrollInfo} | {modeLabel(s.graphicsMode)}"
    else:
      fmt" Ln {s.cursorRow + 1}/{s.lines.len}{scrollInfo} | {modeLabel(s.graphicsMode)}"
  let hintStatus =
    if s.statusMsg.len > 0: " " & s.statusMsg & " "
    else: " j/k/Wheel ^F Split ^G Tier ^V Viz ^T Theme ^Q "
  var lSt = leftStatus
  var rSt = hintStatus
  if lSt.len + rSt.len + 1 > cols:
    let maxR = max(0, cols - lSt.len - 1)
    rSt = if rSt.len > maxR: rSt[0 ..< maxR] else: rSt
  let padSt = max(0, cols - lSt.len - rSt.len)
  buf.add "\x1b[" & $rows & ";1H" & ansiBg(th.panelBg) & ansiFg(th.textSubtle)
  buf.add lSt & repeat(' ', padSt) & ansiFg(th.textMuted) & rSt & "\x1b[0m"

  if not s.previewOnly:
    let curScreenRow = clamp(s.cursorRow - s.scrollRow + 2, 2, rows - 1)
    let curScreenCol = clamp(gutterW + s.cursorCol + 1, gutterW + 1, editorCols)
    buf.add "\x1b[" & $curScreenRow & ";" & $curScreenCol & "H\x1b[?25h"
  if s.syncOutput:
    buf.add SyncOutputEnd
  buf

# ---------------------------------------------------------------------------
# Minimal Raw POSIX Key Reader & Interactive Loop
# ---------------------------------------------------------------------------

proc readKeyRaw(): TuiKey =
  var b: char
  let n = posix.read(STDIN_FILENO, addr b, 1)
  if n <= 0: return TuiKey(kind: tkNone)
  case ord(b)
  of 16: TuiKey(kind: tkCtrlP)
  of 6: TuiKey(kind: tkCtrlF)
  of 7: TuiKey(kind: tkCtrlG)
  of 22: TuiKey(kind: tkCtrlV)
  of 20: TuiKey(kind: tkCtrlT)
  of 19: TuiKey(kind: tkCtrlS)
  of 17, 3: TuiKey(kind: tkCtrlQ)
  of 13, 10: TuiKey(kind: tkEnter)
  of 127, 8: TuiKey(kind: tkBackspace)
  of 9: TuiKey(kind: tkTab)
  of 27:
    var seqBuf: array[32, char]
    let m = posix.read(STDIN_FILENO, addr seqBuf[0], 1)
    if m <= 0: return TuiKey(kind: tkEsc)
    if seqBuf[0] == '[':
      let m2 = posix.read(STDIN_FILENO, addr seqBuf[1], 1)
      if m2 <= 0: return TuiKey(kind: tkEsc)
      case seqBuf[1]
      of 'A': return TuiKey(kind: tkUp)
      of 'B': return TuiKey(kind: tkDown)
      of 'C': return TuiKey(kind: tkRight)
      of 'D': return TuiKey(kind: tkLeft)
      of 'H': return TuiKey(kind: tkHome)
      of 'F': return TuiKey(kind: tkEnd)
      of '<':
        # SGR 1006 mouse sequence: ESC [ < btn ; x ; y (M|m)
        var sgr = ""
        for _ in 0 ..< 24:
          var ch: char
          if posix.read(STDIN_FILENO, addr ch, 1) <= 0: break
          if ch == 'M' or ch == 'm': break
          sgr.add ch
        return parseSgrMouseKey(sgr)
      of '3', '5', '6':
        discard posix.read(STDIN_FILENO, addr seqBuf[2], 1)
        case seqBuf[1]
        of '3': return TuiKey(kind: tkDelete)
        of '5': return TuiKey(kind: tkPageUp)
        of '6': return TuiKey(kind: tkPageDown)
        else: discard
      else: discard
    TuiKey(kind: tkNone)
  else:
    if ord(b) >= 32 and ord(b) < 127:
      TuiKey(kind: tkChar, ch: b)
    else:
      TuiKey(kind: tkNone)

proc writeStdoutAll(s: string) =
  if s.len == 0: return
  var off = 0
  while off < s.len:
    let wrote = posix.write(STDOUT_FILENO, unsafeAddr s[off], s.len - off)
    if wrote <= 0: break
    off += wrote

proc runInteractive*(s: var MarkdownTuiState) =
  var orig: Termios
  discard tcGetAttr(STDIN_FILENO, addr orig)
  var raw = orig
  raw.c_iflag = raw.c_iflag and not (BRKINT or ICRNL or INPCK or ISTRIP or IXON)
  raw.c_oflag = raw.c_oflag and not (OPOST)
  raw.c_cflag = raw.c_cflag or CS8
  raw.c_lflag = raw.c_lflag and not (ECHO or ICANON or IEXTEN or ISIG)
  raw.c_cc[VMIN] = 0.char
  raw.c_cc[VTIME] = 1.char
  discard tcSetAttr(STDIN_FILENO, TCSAFLUSH, addr raw)

  gWinchFlag = 0
  posix.signal(SIGWINCH, handleSigWinch)
  writeStdoutAll("\x1b[?1049h\x1b[2J\x1b[?1000h\x1b[?1006h")

  defer:
    posix.signal(SIGWINCH, SIG_DFL)
    let cleanup = "\x1b[?1006l\x1b[?1000l" &
                  clearPreviewGraphics(s.graphicsMode, wrapTmux = s.wrapTmux) &
                  "\x1b[?25h\x1b[?1049l"
    writeStdoutAll(cleanup)
    discard tcSetAttr(STDIN_FILENO, TCSAFLUSH, addr orig)

  writeStdoutAll(s.renderEditorAndPreview())
  var resizePending = false
  var lastResizeEvent = getMonoTime()
  var pendingCols = s.termCols
  var pendingRows = s.termRows
  var pendingPxW = s.termPixelW
  var pendingPxH = s.termPixelH

  while true:
    let (c, r, pw, ph) = queryTermSize()
    if gWinchFlag != 0 or c != pendingCols or r != pendingRows or
       pw != pendingPxW or ph != pendingPxH:
      gWinchFlag = 0
      pendingCols = c
      pendingRows = r
      pendingPxW = pw
      pendingPxH = ph
      resizePending = true
      lastResizeEvent = getMonoTime()

    if resizePending:
      let elapsedMs = float64(inMicroseconds(getMonoTime() - lastResizeEvent)) / 1000.0
      if shouldFlushResize(resizePending, elapsedMs, ResizeDebounceMs):
        resizePending = false
        s.termCols = pendingCols
        s.termRows = pendingRows
        s.termPixelW = pendingPxW
        s.termPixelH = pendingPxH
        s.previewDirty = true
        writeStdoutAll("\x1b[2J" & s.renderEditorAndPreview())

    let key = readKeyRaw()
    if key.kind != tkNone:
      if s.applyKey(key):
        break
      writeStdoutAll(s.renderEditorAndPreview())

# ---------------------------------------------------------------------------
# Fast CLI Entrypoint (< 30 ms cold startup!)
# ---------------------------------------------------------------------------

func parseGraphicsModeFlag*(val: string): RichGraphicsMode =
  case val.toLowerAscii()
  of "kitty", "kitty-png": rgmKittyPng
  of "kitty-rgba": rgmKittyRgba
  of "iterm2": rgmITerm2
  of "sixel": rgmSixel
  of "octant": rgmOctant
  of "quadrant": rgmQuadrant
  of "halfblock": rgmHalfBlock
  of "ascii": rgmAscii
  else: rgmAuto

proc runMarkdownTuiCli*(args: seq[string]): int =
  let t0 = getMonoTime()
  var filePath = ""
  var onceMode = false
  var previewOpen = false
  var previewOnly = false
  var previewSrc = psDocument
  var themeKind = rtkDark
  var gfxMode = rgmAuto
  var syncOutput = true
  var exportPngPath = ""
  var exportWidth = 820

  var i = 0
  while i < args.len:
    let a = args[i]
    if a in ["-h", "--help"]:
      echo """ct-md-tui — Ultra-fast (<30ms) CodeTracer TUI Rich Document Editor & Graphical Preview
Usage: ct-md-tui [file.md|.org|.adoc|.rst|.html] [options]
Options:
  --preview              Start with Live Graphical Preview split open (Ctrl+P)
  --preview-only         Start in Full-Pane Graphical Preview mode (toggle Ctrl+F)
  --html-demo            Open built-in Custom HTML Debug Visualizer (SVG + table)
  --event-log-demo       Open built-in Rich Event Log HTML Stream
  --theme=dark|light     Choose CodeTracer Dark or Light theme
  --tier=auto|iterm2|kitty|kitty-rgba|sixel|octant|halfblock|ascii
  --no-sync              Disable DEC ?2026 Synchronized Output framing
  --export-png <path>    Render Graphical Preview directly to a PNG file and exit
  --width <px>           Viewport width in pixels for --export-png (default 820)
  --once, --bench-startup Render Frame 0 headlessly, report startup ms, and exit"""
      return 0
    elif a in ["--once", "--bench-startup"]:
      onceMode = true
    elif a == "--preview":
      previewOpen = true
    elif a == "--preview-only":
      previewOpen = true
      previewOnly = true
    elif a == "--html-demo":
      previewOpen = true
      previewSrc = psCustomVisualizer
    elif a == "--event-log-demo":
      previewOpen = true
      previewSrc = psEventLog
    elif a == "--no-sync":
      syncOutput = false
    elif a.startsWith("--theme="):
      themeKind = if a[8 .. ^1].toLowerAscii() == "light": rtkLight else: rtkDark
    elif a.startsWith("--tier="):
      gfxMode = parseGraphicsModeFlag(a[7 .. ^1])
    elif a == "--export-png" and i + 1 < args.len:
      exportPngPath = args[i + 1]
      inc i
    elif a == "--width" and i + 1 < args.len:
      try: exportWidth = max(320, parseInt(args[i + 1]))
      except ValueError: discard
      inc i
    elif not a.startsWith("-"):
      filePath = a
    inc i

  var state = initMarkdownTui(
    filePath = filePath,
    themeKind = themeKind,
    graphicsMode = gfxMode,
    previewOpen = previewOpen,
    previewOnly = previewOnly,
    previewSource = previewSrc,
    syncOutput = syncOutput,
  )

  if exportPngPath.len > 0:
    state.ensureFontPack()
    let html = state.activePreviewHtml()
    let err = renderRichHtmlToPng(html, exportPngPath, widthPx = exportWidth,
                                  themeKind = themeKind, pack = state.fontPack)
    if err.len > 0:
      stderr.writeLine "ct-md-tui: export failed: " & err
      return 1
    let elapsedMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0
    echo fmt"Exported {exportPngPath} ({exportWidth}px, {themeKind}) in {elapsedMs:.2f} ms"
    return 0

  if onceMode:
    let frame = state.renderEditorAndPreview()
    let elapsedMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0
    state.startupMs = elapsedMs
    echo fmt"OK ct-md-tui format={formatShortTag(state.format)} lines={state.lines.len} frame_bytes={frame.len} startup_ms={elapsedMs:.3f}"
    return 0

  state.startupMs = float64(inMicroseconds(getMonoTime() - t0)) / 1000.0
  state.runInteractive()
  0
