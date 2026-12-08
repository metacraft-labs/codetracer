## src/frontend/tui/markdown_tui.nim
##
## Layer 4 — Ultra-Fast (<30 ms) CodeTracer TUI Rich Document Editor &
## Live Graphical Preview.
##
## Supports `.md`, `.org`, `.adoc`, `.rst`, and `.html` files through the shared
## Layer 1-3 pipeline (`src/common/rich_html`), completely bypassing replay-server,
## DAP, and trace initialization so cold startup stays well under 30 ms!
##
## Keybindings:
##   * Typing / Enter / Backspace / Delete / Tab — live editing with instant re-highlight
##   * Arrow keys / Home / End / PageUp / PageDown — smooth cursor & viewport navigation
##   * Ctrl+P — toggle split-pane Live Graphical Preview (Kitty / Sixel / Octant)
##   * Ctrl+V — cycle preview content: Document -> Custom HTML Visualizer -> Rich Event Log
##   * Ctrl+T — toggle CodeTracer Dark / Light theme
##   * Ctrl+S — save file
##   * Ctrl+Q or Esc — quit cleanly (clearing any active Kitty placement)

import std/[math, monotimes, os, posix, strformat, strutils, termios, times]
import ../../common/rich_html
import ../viewmodel/syntax/rich_html_bridge
when defined(ctRichHtmlTreeSitter):
  import ../viewmodel/syntax/ts_incremental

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
    previewSource*: PreviewSource
    themeKind*: RichThemeKind
    graphicsMode*: RichGraphicsMode
    wrapTmux*: bool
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
    tkCtrlP, tkCtrlV, tkCtrlT, tkCtrlS, tkCtrlQ, tkEsc

  TuiKey* = object
    kind*: TuiKeyKind
    ch*: char

# ---------------------------------------------------------------------------
# POSIX Terminal Size (including native pixel dimensions for 1:1 Kitty render)
# ---------------------------------------------------------------------------

type
  WinSize {.importc: "struct winsize", header: "<sys/ioctl.h>".} = object
    ws_row: cushort
    ws_col: cushort
    ws_xpixel: cushort
    ws_ypixel: cushort

const TIOCGWINSZ = 0x5413'u
proc cIoctl(fd: cint; req: culong; arg: pointer): cint {.importc: "ioctl", header: "<sys/ioctl.h>".}

proc queryTermSize*(): tuple[cols, rows, pxW, pxH: int] =
  var ws: WinSize
  if cIoctl(STDOUT_FILENO, TIOCGWINSZ, addr ws) == 0 and ws.ws_col > 0 and ws.ws_row > 0:
    return (int(ws.ws_col), int(ws.ws_row), int(ws.ws_xpixel), int(ws.ws_ypixel))
  let envCols = try: parseInt(getEnv("COLUMNS", "120")) except ValueError: 120
  let envRows = try: parseInt(getEnv("LINES", "36")) except ValueError: 36
  (max(40, envCols), max(12, envRows), 0, 0)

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
                      previewSource = psDocument;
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
    previewOpen: previewOpen,
    previewSource: previewSource,
    themeKind: themeKind,
    graphicsMode: detectGraphicsMode(graphicsMode),
    wrapTmux: getEnv("TMUX").len > 0,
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

proc applyKey*(s: var MarkdownTuiState; key: TuiKey): bool =
  ## Apply one key event to editor state. Returns `true` to quit.
  s.statusMsg = ""
  case key.kind
  of tkCtrlQ, tkEsc:
    return true
  of tkCtrlP:
    s.previewOpen = not s.previewOpen
    s.previewDirty = true
    s.statusMsg = if s.previewOpen: "Graphical Preview ON" else: "Graphical Preview OFF"
  of tkCtrlV:
    s.previewSource =
      case s.previewSource
      of psDocument: psCustomVisualizer
      of psCustomVisualizer: psEventLog
      of psEventLog: psDocument
    s.previewOpen = true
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
  of tkUp:
    if s.cursorRow > 0: dec s.cursorRow
  of tkDown:
    if s.cursorRow + 1 < s.lines.len: inc s.cursorRow
  of tkLeft:
    if s.cursorCol > 0: dec s.cursorCol
    elif s.cursorRow > 0:
      dec s.cursorRow
      s.cursorCol = s.lines[s.cursorRow].len
  of tkRight:
    if s.cursorCol < s.lines[s.cursorRow].len: inc s.cursorCol
    elif s.cursorRow + 1 < s.lines.len:
      inc s.cursorRow
      s.cursorCol = 0
  of tkHome:
    s.cursorCol = 0
  of tkEnd:
    s.cursorCol = s.lines[s.cursorRow].len
  of tkPageUp:
    s.cursorRow = max(0, s.cursorRow - max(1, s.termRows - 4))
  of tkPageDown:
    s.cursorRow = min(s.lines.len - 1, s.cursorRow + max(1, s.termRows - 4))
  of tkChar:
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

proc renderEditorAndPreview*(s: var MarkdownTuiState): string =
  ## Render complete TUI frame (top bar + syntax-highlighted editor + optional
  ## split-pane Live Graphical Preview + status bar) as one atomic byte string.
  let th = themeFor(s.themeKind)
  let cols = max(40, s.termCols)
  let rows = max(10, s.termRows)
  let bodyRows = rows - 2
  let editorCols = if s.previewOpen: max(24, (cols - 1) div 2) else: cols
  let previewStartCol = editorCols + 2
  let previewCols = if s.previewOpen: max(10, cols - editorCols - 1) else: 0

  var buf = newStringOfCap(cols * rows * 12)
  buf.add "\x1b[?25l"

  # 1. Top title bar
  let fname = if s.filePath.len > 0: extractFilename(s.filePath) else: "untitled.md"
  let dirtyMark = if s.dirty: " *" else: ""
  let modePill = " " & formatShortTag(s.format) & " "
  let previewTag =
    if not s.previewOpen: "Editor Only"
    else:
      case s.previewSource
      of psDocument: "Live Graphical Preview (" & modeLabel(s.graphicsMode) & ")"
      of psCustomVisualizer: "Custom HTML Visualizer (" & modeLabel(s.graphicsMode) & ")"
      of psEventLog: "Rich Event Log (" & modeLabel(s.graphicsMode) & ")"
  buf.add "\x1b[1;1H" & ansiBg(th.panelBg) & ansiFg(th.textHeading)
  let leftHdr = " CodeTracer TUI " & modePill & " " & fname & dirtyMark
  let rightHdr = previewTag & " "
  let padHdr = max(1, cols - leftHdr.len - rightHdr.len)
  buf.add "\x1b[1m" & leftHdr & "\x1b[22m" & repeat(' ', padHdr) & ansiFg(th.accent) & rightHdr & "\x1b[0m"

  # 2. Highlight visible viewport slice (+ lookback for code-block fence state)
  let visEnd = min(s.lines.len, s.scrollRow + bodyRows + 4)
  let visText = if visEnd > 0: s.lines[0 ..< visEnd].join("\n") else: ""
  let hl = highlightDocLines(s.format, visText)
  let gutterW = max(4, ($s.lines.len).len + 2)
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

  # 3. Bottom status bar
  let startupStr = fmt"startup {s.startupMs:.1f}ms"
  let leftStatus = fmt" Ln {s.cursorRow + 1}, Col {s.cursorCol + 1} | {formatDisplayName(s.format)} | {startupStr}"
  let hintStatus =
    if s.statusMsg.len > 0: " " & s.statusMsg & " "
    else: " ^P Preview  ^V Visualizer  ^T Theme  ^S Save  ^Q Quit "
  let padSt = max(1, cols - leftStatus.len - hintStatus.len)
  buf.add "\x1b[" & $rows & ";1H" & ansiBg(th.panelBg) & ansiFg(th.textSubtle)
  buf.add leftStatus & repeat(' ', padSt) & ansiFg(th.textMuted) & hintStatus & "\x1b[0m"

  # 4. Graphical Preview Pane (Layer 1 -> Layer 2 -> Layer 3 -> terminal_graphics)
  if s.previewOpen and previewCols >= 10 and bodyRows >= 4:
    s.ensureFontPack()
    let cellPxW =
      if s.termPixelW > 0 and s.termCols > 0: max(7, s.termPixelW div s.termCols)
      else: 9
    let cellPxH =
      if s.termPixelH > 0 and s.termRows > 0: max(14, s.termPixelH div s.termRows)
      else: 18
    let previewPxW = clamp(previewCols * cellPxW, 280, 1400)
    let previewPxH = clamp(bodyRows * cellPxH, 160, 1400)

    if s.previewDirty or s.cachedDlWidth != previewPxW or
       s.cachedDlTheme != s.themeKind or s.cachedDlSource != s.previewSource:
      s.cachedHtml = s.activePreviewHtml()
      let opts = defaultLayoutOptions(previewPxW, s.themeKind)
      s.cachedDl = layoutRichHtml(s.cachedHtml, opts, makeTtfMeasurer(s.fontPack))
      s.cachedDlWidth = previewPxW
      s.cachedDlTheme = s.themeKind
      s.cachedDlSource = s.previewSource
      s.previewDirty = false

    let maxScrollPx = max(0, s.cachedDl.height - previewPxH)
    let ratio =
      if s.previewSource == psDocument and s.lines.len > 1:
        float64(s.cursorRow) / float64(s.lines.len - 1)
      else:
        0.0
    let scrollPx = int(round(ratio * float64(maxScrollPx)))
    let img = rasterizeDisplayList(s.cachedDl, s.fontPack, scrollY = scrollPx,
                                   viewHeight = previewPxH)
    let em = emitRichImageToTui(img, s.graphicsMode,
                                originRow = 2, originCol = previewStartCol,
                                cols = previewCols, rows = bodyRows,
                                wrapTmux = s.wrapTmux)
    buf.add em.bytes
  else:
    buf.add clearPreviewGraphics(s.graphicsMode, wrapTmux = s.wrapTmux)

  let curScreenRow = clamp(s.cursorRow - s.scrollRow + 2, 2, rows - 1)
  let curScreenCol = clamp(gutterW + s.cursorCol + 1, gutterW + 1, editorCols)
  buf.add "\x1b[" & $curScreenRow & ";" & $curScreenCol & "H\x1b[?25h"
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
  of 22: TuiKey(kind: tkCtrlV)
  of 20: TuiKey(kind: tkCtrlT)
  of 19: TuiKey(kind: tkCtrlS)
  of 17, 3: TuiKey(kind: tkCtrlQ)
  of 13, 10: TuiKey(kind: tkEnter)
  of 127, 8: TuiKey(kind: tkBackspace)
  of 9: TuiKey(kind: tkTab)
  of 27:
    var seqBuf: array[4, char]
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
  writeStdoutAll("\x1b[?1049h\x1b[2J")

  defer:
    let cleanup = clearPreviewGraphics(s.graphicsMode, wrapTmux = s.wrapTmux) &
                  "\x1b[?25h\x1b[?1049l"
    writeStdoutAll(cleanup)
    discard tcSetAttr(STDIN_FILENO, TCSAFLUSH, addr orig)

  writeStdoutAll(s.renderEditorAndPreview())
  while true:
    let (c, r, pw, ph) = queryTermSize()
    if c != s.termCols or r != s.termRows or pw != s.termPixelW or ph != s.termPixelH:
      s.termCols = c; s.termRows = r; s.termPixelW = pw; s.termPixelH = ph
      s.previewDirty = true
      writeStdoutAll(s.renderEditorAndPreview())
    let key = readKeyRaw()
    if key.kind != tkNone:
      if s.applyKey(key):
        break
      writeStdoutAll(s.renderEditorAndPreview())

# ---------------------------------------------------------------------------
# Fast CLI Entrypoint (< 30 ms cold startup!)
# ---------------------------------------------------------------------------

func parseGraphicsModeFlag(val: string): RichGraphicsMode =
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
  var previewSrc = psDocument
  var themeKind = rtkDark
  var gfxMode = rgmAuto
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
  --html-demo            Open built-in Custom HTML Debug Visualizer (SVG + table)
  --event-log-demo       Open built-in Rich Event Log HTML Stream
  --theme=dark|light     Choose CodeTracer Dark or Light theme
  --tier=auto|kitty|kitty-rgba|sixel|octant|halfblock|ascii
  --export-png <path>    Render Graphical Preview directly to a PNG file and exit
  --width <px>           Viewport width in pixels for --export-png (default 820)
  --once, --bench-startup Render Frame 0 headlessly, report startup ms, and exit"""
      return 0
    elif a in ["--once", "--bench-startup"]:
      onceMode = true
    elif a == "--preview":
      previewOpen = true
    elif a == "--html-demo":
      previewOpen = true
      previewSrc = psCustomVisualizer
    elif a == "--event-log-demo":
      previewOpen = true
      previewSrc = psEventLog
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
    previewSource = previewSrc,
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
