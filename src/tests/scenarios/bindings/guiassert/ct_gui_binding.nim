## ct_gui_binding.nim — CodeTracer's GuiAssert binding: the GPUI window
## flavour of the CodeTracer scenario pack (`../../pack/codetracer.pack.yaml`),
## for DemoVideoScript-GuiAssert.
##
## The window is read by VISION and nothing else: GuiAssert's capture of the
## pixels, its OCR engine for text, and classical measurements for what text
## does not carry (the execution pointer's colour, the caret's bar, a
## highlighted band). The window cooperates in nothing — no plan, no element
## tree, no test channel — exactly as the screen oracle reads it
## (`src/tests/visual/screen_oracle/`, PLAT-39), whose measured conventions
## this follows: the window is dark, so text is inverted before the engine
## reads it; the gutter's line numbers are read as a column and checked
## against each other, because a single OCR'd digit is not trusted on its
## own.
##
## * Stages: the pack's one implementation (`../../stages/ct_stages.nim`);
##   `open-recording` / `open-project` start the windowed `codetracer-gpui`
##   on the adapter's private X display.
## * The surface: the session strip (the top bar's tabs), the editor (its
##   file from its tab, its lines from the gutter column and the code beside
##   it, the line the pointer is on, the line the caret is on), the status
##   line (the replay's location).
## * Conditions: `replay-idle` — the status line names where the replay is.
## * The binding resolver: `../../resolver/ct_resolver.nim`, the shared
##   keymap router as the GPUI window builds it (native key delivery).
##
## What vision cannot read is declared unreadable: a scenario that needs it
## is `unsupported` here, never answered from elsewhere.

import std/[algorithm, exitprocs, json, options, os, strutils, tables, math]
from std/unicode import toLower, runeLen
import demo_video_script_guiassert
import ../../stages/ct_stages
import ../../resolver/ct_resolver
import ../../../../frontend/viewmodel/keymap/[context_keys, keymap_router]
import ../../../../frontend/viewmodel/viewmodels/product_mode
import ../../../../common/key_names
import std/sequtils
import ../../../visual/screen_oracle/pane_grammar
import ../../../../frontend/gpui/app/pane_names
import ct_docking_layout/layout_model
import headless_app/codetracer_panes
import ./code_digits

proc gpuiBinary*(): string =
  result = getEnv("CODETRACER_GPUI_WINDOW_BIN")
  if result.len == 0: result = repo() / "build" / "bin" / "codetracer-gpui-window"
  if not fileExists(result):
    raise newException(IOError, "the windowed GPUI front-end is not built at " & result &
      " (codetracer-gpui against isonim-gpui's windowed shim, -d:gpuiShimPath=…)")

proc shimDir*(): string =
  result = getEnv("ISONIM_GPUI_WINDOWED_SHIM_DIR")
  if result.len == 0: result = repo().parentDir / "isonim-gpui/rust/target/windowed/debug"

var stageStates* = initTable[string, StageState]()

proc removeStageRoots() {.noconv.} =
  for _, s in stageStates: s.removeStage()

proc stageState(ctx: GuiContext): StageState =
  if not ctx.state.hasKey("$stage"):
    let s = newStageState()
    ctx.state["$stage"] = %s.root
    if stageStates.len == 0: addExitProc(removeStageRoots)
    stageStates[s.root] = s
  stageStates[ctx.state["$stage"].getStr]

const
  CellW = 8                ## a terminal cell, as the window's pixels
  CellH = 20
  MaxCells = 400

proc windowSize(width, height: int): (int, int) =
  ## The window's size for the stage's `width` × `height`, in the window's
  ## pixels. A size small enough to be a terminal's (columns × rows: a
  ## scenario written for every front-end says how much it shows in the
  ## terminal's unit) is that many cells of 8 × 20 px, so the terminal's
  ## 200 × 50 is this window's default 1600 × 1000.
  var w = if width > 0: width else: 1600
  var h = if height > 0: height else: 1000
  if w <= MaxCells and h <= MaxCells:
    w *= CellW
    h *= CellH
  # within the private display (2048 x 1536)
  (min(w, 2000), min(h, 1500))

proc launchGpui(ctx: GuiContext; s: StageState) =
  let (w, h) = windowSize(s.launch.width, s.launch.height)
  var argv = @[gpuiBinary(), "--width=" & $w, "--height=" & $h]
  if s.launch.keymap.len > 0: argv.add "--keymap=" & s.launch.keymap
  for flag in s.launch.flags: argv.add flag
  if s.launch.recording.len > 0: argv.add s.launch.recording
  else:
    argv.add "--edit"
    argv.add(if s.launch.file.len > 0: s.launch.project / s.launch.file else: s.launch.project)
  for k, v in s.launch.env: ctx.env[k] = v
  var lib = @[shimDir()]
  for v in [getEnv("CODETRACER_GPUI_RUNTIME_LIB_PATH"), getEnv("LD_LIBRARY_PATH")]:
    if v.len > 0: lib.add v
  ctx.env["LD_LIBRARY_PATH"] = lib.join(":")
  ctx.env.del("LD_PRELOAD")
  # The host's interactive-shell state is not the app's: a shell the app
  # starts (the Shell pane's) would run the host's prompt hook — the repro
  # shell hook a workstation installs, which walks the directories and may
  # activate a dev environment between commands — and direnv's. So the
  # prompt command, the repro hook's own state and direnv's are dropped.
  # (A system rc file can install the hook again: a scenario that starts a
  # shell starts it with --norc, as the Shell drafts do.)
  ctx.env.del("PROMPT_COMMAND")
  var hostShellState: seq[string]
  for k, _ in ctx.env:
    if k.startsWith("__REPRO") or k.startsWith("DIRENV_"): hostShellState.add k
  for k in hostShellState: ctx.env.del(k)
  if getEnv("CT_GUI_BINDING_DEBUG").len > 0: ctx.env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  # The pointer's shapes are the cursor theme's: a window on a display with
  # no theme it can load keeps the X server's own `X` cursor whatever it
  # asks for. So the window gets a theme that exists here, named outright
  # (the person's XCURSOR_THEME may name one this display cannot find), and
  # without one the pointer's shape is declared unreadable.
  var dirs = getEnv("XCURSOR_PATH").split(':')
  dirs.add "/run/current-system/sw/share/icons"
  var theme, themeDir = ""
  for want in ["Adwaita", "default", ""]:
    for d in dirs:
      if d.len == 0 or not dirExists(d) or theme.len > 0: continue
      if want.len > 0:
        if dirExists(d / want / "cursors"):
          theme = want
          themeDir = d
      else:
        for kind, sub in walkDir(d):
          if theme.len == 0 and kind in {pcDir, pcLinkToDir} and dirExists(sub / "cursors"):
            theme = sub.extractFilename
            themeDir = d
    if theme.len > 0: break
  if theme.len > 0:
    ctx.env["XCURSOR_PATH"] = themeDir
    ctx.env["XCURSOR_THEME"] = theme
    ctx.env["XCURSOR_SIZE"] = "24"
  ctx.state["$cursorTheme"] = %theme
  let cwd = getCurrentDir()
  setCurrentDir(s.launch.workDir)
  # The window is named after what it shows (`<program> — CodeTracer`).
  try: ctx.startApp(argv, "CodeTracer", 60_000, titleContains = true)
  finally: setCurrentDir(cwd)

# --- pixels -------------------------------------------------------------------------------

proc rgb(f: Frame; x, y: int): (int, int, int) =
  let i = (y * f.image.width + x) * 3
  (ord(f.image.pixels[i]), ord(f.image.pixels[i + 1]), ord(f.image.pixels[i + 2]))

proc textImage(f: Frame; x, y, w, h: int; scale = 2): GrayImage =
  ## The region as the OCR engine reads best: gray, inverted (the window's
  ## text is light on dark), scaled up and smoothed.
  let x0 = max(0, x)
  let y0 = max(0, y)
  let ww = max(1, min(w, f.image.width - x0))
  let hh = max(1, min(h, f.image.height - y0))
  result = newImage(GrayImage, ww * scale, hh * scale)
  for yy in 0 ..< hh * scale:
    for xx in 0 ..< ww * scale:
      let l = f.luma(x0 + xx div scale, y0 + yy div scale)
      result.pixels[yy * ww * scale + xx] = char(255 - l)
  result = smooth(result, 1)

proc words(ctx: GuiContext; f: Frame; x, y, w, h: int; psm = 11): seq[Word] =
  ## The words in a region, in frame pixels.
  const scale = 2
  for wd in ctx.recognize(textImage(f, x, y, w, h, scale), psm):
    var m = wd
    m.x = x + wd.x div scale
    m.y = y + wd.y div scale
    m.w = wd.w div scale
    m.h = wd.h div scale
    if m.text.strip.len > 0: result.add m

proc wordsInk(ctx: GuiContext; f: Frame; x, y, w, h: int; level: int; psm = 7): seq[Word] =
  ## The words in a region read as ink on paper: every pixel lighter than
  ## `level` black, the rest white, scaled 4x. For small text drawn dim on a
  ## dark ground (the find field's `3 of 12`), which the gray reading loses.
  const scale = 4
  let x0 = max(0, x)
  let y0 = max(0, y)
  let ww = max(1, min(w, f.image.width - x0))
  let hh = max(1, min(h, f.image.height - y0))
  var img = newImage(GrayImage, ww * scale, hh * scale)
  # Interpolated before the threshold (bilinear), so a glyph's edges are
  # cut where its ink crosses the level rather than at whole source pixels.
  proc lum(x, y: int): float =
    float(f.luma(clamp(x, 0, f.image.width - 1), clamp(y, 0, f.image.height - 1)))
  for yy in 0 ..< hh * scale:
    let sy = (float(yy) + 0.5) / float(scale) - 0.5
    let iy = int(floor(sy))
    let fy = sy - float(iy)
    for xx in 0 ..< ww * scale:
      let sx = (float(xx) + 0.5) / float(scale) - 0.5
      let ix = int(floor(sx))
      let fx = sx - float(ix)
      let v = (lum(x0 + ix, y0 + iy) * (1 - fx) + lum(x0 + ix + 1, y0 + iy) * fx) * (1 - fy) +
              (lum(x0 + ix, y0 + iy + 1) * (1 - fx) + lum(x0 + ix + 1, y0 + iy + 1) * fx) * fy
      img.pixels[yy * ww * scale + xx] = (if v > float(level): char(0) else: char(255))
  for wd in ctx.recognize(img, psm):
    var m = wd
    m.x = x0 + wd.x div scale
    m.y = y0 + wd.y div scale
    m.w = wd.w div scale
    m.h = wd.h div scale
    if m.text.strip.len > 0: result.add m

proc fl(i: int): float = float(i)

# --- the window's parts ------------------------------------------------------------------

const
  TopBarH = 36            ## the top bar: menu, transport, omnibox, session tabs
  StripH = 26             ## a box's strip of pane tabs
  FooterH = 32            ## the status line
  StripTabH = 24          ## a strip's tab, top to bottom
  CopyButtonW = 34        ## the status line's copy button, at its right end
  LocationTailW = 400     ## the status line's location as far as it is read

proc isSourceName(t: string): bool =
  let base = t.split('/')[^1]
  let dot = base.rfind('.')
  dot > 0 and dot < base.len - 1 and base[dot + 1 .. ^1].allCharsInSet(Letters) and
    base[dot + 1 .. ^1].len <= 5

type EditorBox = object
  file: string
  left, right, top, bottom: int

proc findEditor(ctx: GuiContext; f: Frame): Option[EditorBox] =
  ## The editor: the box whose strip names a source file (`nim-project/tracing.nim`).
  let strip = ctx.words(f, 0, TopBarH, f.image.width, StripH + 4)
  var labels = strip
  labels.sort(proc (a, b: Word): int = cmp(a.x, b.x))
  for i, wd in labels:
    if wd.text.isSourceName:
      var right = f.image.width
      for j in i + 1 ..< labels.len:
        let t = labels[j].text
        if t.len >= 3 and t == t.toUpperAscii and t[0] in Letters:
          right = labels[j].x - 8
          break
      return some(EditorBox(file: wd.text.split('/')[^1], left: max(0, wd.x - 10),
                            right: right, top: TopBarH + StripH,
                            bottom: f.image.height - FooterH))
  none(EditorBox)

type EditorRow = object
  numbersRight: int
  number: int
  y, h: int
  text: string
  textLeft: int

proc wordsL(ctx: GuiContext; f: Frame; x, y, w, h: int; psm = 6): seq[Word]
proc normLabel(s: string): string
proc inkRuns(f: Frame; y0, y1, x0, x1: int): seq[(int, int)]

proc editorRows(ctx: GuiContext; f: Frame; b: EditorBox): seq[EditorRow] =
  ## The editor's rows: the gutter's numbers read as a column, the row
  ## rhythm checked against them, and each row's code.
  let ws = ctx.words(f, b.left, b.top, b.right - b.left, b.bottom - b.top)
  var nums: seq[Word]
  var code: seq[Word]
  for w in ws:
    let t = w.text.strip(chars = {'|', '.', ',', ';', ' '})
    if t.len > 0 and t.allCharsInSet(Digits) and w.x < b.left + 110: nums.add w
    elif w.x >= b.left + 90: code.add w
  # the numbers once more, as a column of their own on per-line grounds
  # (a short file's lone digits are lost in the whole box's sparse read)
  var column: seq[Word]
  for w in ctx.wordsL(f, b.left + 30, b.top, 70, b.bottom - b.top, psm = 6):
    # the execution arrow beside the number reads as `>` or `»`
    var t = ""
    for ch in w.text:
      if ch in Digits: t.add ch
      elif ch in {'|', '.', ',', ';', ' ', '>'} or ord(ch) >= 128: discard
      else:
        t = ""
        break
    if t.len > 0:
      var m = w
      m.text = t
      column.add m
  if column.len > nums.len: nums = column
  if nums.len < 2: return
  nums.sort(proc (a, c: Word): int = cmp(a.y, c.y))
  # the row pitch: the most common gap between consecutive numbers' tops
  var gaps = initCountTable[int]()
  for i in 1 ..< nums.len:
    let g = nums[i].y - nums[i - 1].y
    if g > 10 and g < 60: gaps.inc g
  if gaps.len == 0: return
  let pitch = gaps.largest.key
  # the line number of the first row: the vote of every number read, each
  # corrected by its row's distance from the first (one misread digit loses)
  let y0 = nums[0].y
  var votes = initCountTable[int]()
  for n in nums:
    let k = int(round((n.y - y0) / pitch))
    try: votes.inc parseInt(n.text.strip(chars = {'|', '.', ',', ';', ' '})) - k
    except ValueError: discard
  if votes.len == 0: return
  var first = votes.largest.key
  var top = y0 - (pitch - nums[0].h) div 2
  # rows above the first number the engine read (a lone `1` is often lost):
  # the rhythm continues up to the box's top, down to line 1
  while first > 1 and top - pitch >= b.top - 2:
    dec first
    top -= pitch
  var rows = int((nums[^1].y - y0) / pitch + 0.5) + 1 + (y0 - (pitch - nums[0].h) div 2 - top) div pitch
  # and below the last one, while there is code on the row
  for c in code:
    let k = (c.y + c.h div 2 - top) div pitch
    if k + 1 > rows and top + (k + 1) * pitch <= b.bottom: rows = k + 1
  for k in 0 ..< rows:
    let y = top + k * pitch
    var parts: seq[Word]
    for c in code:
      if c.y + c.h div 2 >= y and c.y + c.h div 2 < y + pitch: parts.add c
    parts.sort(proc (a, c: Word): int = cmp(a.x, c.x))
    var text = ""
    for p in parts:
      if text.len > 0: text.add " "
      text.add p.text
    var nr = 0
    for n in nums: nr = max(nr, n.x + n.w)
    result.add EditorRow(numbersRight: nr, number: first + k, y: y, h: pitch, text: text,
                         textLeft: (if parts.len > 0: parts[0].x else: b.left + 110))
  # a row the editor draws between two lines (a loop's iteration control, an
  # inline note on a row of its own) carries no number in the gutter: it is
  # no line, and the lines after it are numbered from the numbers read
  var kept: seq[EditorRow]
  for r in result:
    var ink = false
    for (a, z) in inkRuns(f, r.y + r.h div 4, r.y + r.h - r.h div 4, b.left + 30, r.numbersRight + 1):
      if z - a >= 2: ink = true
    if ink: kept.add r
  if kept.len > 0 and kept.len < result.len:
    var votes2 = initCountTable[int]()
    for n in nums:
      let cy = n.y + n.h div 2
      for k, r in kept:
        if cy >= r.y and cy < r.y + r.h:
          try: votes2.inc parseInt(n.text.strip(chars = {'|', '.', ',', ';', ' '})) - k
          except ValueError: discard
    if votes2.len > 0:
      let first2 = votes2.largest.key
      for k in 0 ..< kept.len: kept[k].number = first2 + k
      result = kept

proc inkRuns(f: Frame; y0, y1, x0, x1: int): seq[(int, int)] =
  ## The runs of columns holding ink (text lighter than the ground) in a band.
  var start = -1
  var gap = 0
  for x in x0 ..< min(x1, f.image.width):
    var ink = false
    for y in max(0, y0) ..< min(y1, f.image.height):
      if f.luma(x, y) > 110:
        ink = true
        break
    if ink:
      if start < 0: start = x
      gap = 0
    elif start >= 0:
      inc gap
      if gap >= 2:
        result.add (start, x - gap)
        start = -1
        gap = 0
  if start >= 0: result.add (start, min(x1, f.image.width) - 1)

proc codeLeft(f: Frame; b: EditorBox; rows: seq[EditorRow]; numbersRight: int): int =
  ## Column 0 of the code: the leftmost text any row starts with, a fold
  ## chevron excepted. The chevrons are drawn in a lane of their own left of
  ## column 0, so the lane is a narrow mark with a gap after it at the
  ## leftmost ink of any row, where no plain row starts, and met
  ##
  ## * on two or more rows, or
  ## * on one (a file with one foldable line: `def scale` in `extra.py`)
  ##   whose text goes on 4 to 12 px to its right, when another row's text
  ##   is on the code's columns counted from there (at that column, or
  ##   indented from it).
  ##
  ## A narrow first letter at column 0 (`x` of `xprint(1)`) starts where
  ## plain rows do, or is followed by a letter that touches it or by a
  ## blank, two columns on; a narrow letter further in (`r` of an indented
  ## `return`, its `e` a column on) is not the leftmost ink.
  var firsts: seq[seq[(int, int)]]
  for r in rows:
    firsts.add inkRuns(f, r.y + r.h div 5, r.y + r.h - r.h div 5, numbersRight + 4, b.right - 4)
  proc mark(runs: seq[(int, int)]): bool =
    runs.len > 1 and runs[0][1] - runs[0][0] <= 9 and runs[1][0] - runs[0][1] >= 3
  var leftmost = high(int)
  for runs in firsts:
    if runs.len > 0: leftmost = min(leftmost, runs[0][0])
  var marks: seq[int]
  var plainAtLeft = false
  for i, runs in firsts:
    if runs.len == 0 or runs[0][0] > leftmost + 1: continue
    if runs.mark: marks.add i
    else: plainAtLeft = true
  var lane = -1
  if not plainAtLeft and marks.len >= 2:
    lane = leftmost
  elif not plainAtLeft and marks.len == 1:
    let i = marks[0]
    let col0 = firsts[i][1][0]
    if col0 - firsts[i][0][0] in 4 .. 12:
      for j, other in firsts:
        if j == i or other.len == 0 or other[0][0] < col0 - 1: continue
        let cells = float(other[0][0] - col0) / 9.792
        if abs(cells - round(cells)) * 9.792 <= 1.5: lane = leftmost
  result = high(int)
  for runs in firsts:
    if runs.len == 0: continue
    var first = runs[0]
    if lane >= 0 and abs(first[0] - lane) <= 1 and runs.mark:
      first = runs[1]
    result = min(result, first[0])
  if result == high(int): result = numbersRight + 20

proc readCode(ctx: GuiContext; f: Frame; b: EditorBox; rows: var seq[EditorRow]; left: int) =
  ## The rows' code, read once more from column 0 rightwards as a block of
  ## lines on per-line grounds (`wordsL`, bicubic at 3x): the whole-box read
  ## smooths the code face's small letters together (`calc` read `cale`) and
  ## takes a fold chevron left of column 0 for the line's first letter. A row
  ## the block read finds no words on keeps its first reading.
  let top = rows[0].y
  let bottom = min(b.bottom, rows[^1].y + rows[^1].h)
  if bottom - top < 8: return
  let x0 = max(b.left, left - 3)
  let ws = ctx.wordsL(f, x0, top, b.right - 4 - x0, bottom - top, psm = 6)
  for r in rows.mitems:
    var parts: seq[Word]
    for w in ws:
      let cy = w.y + w.h div 2
      if cy >= r.y and cy < r.y + r.h: parts.add w
    if parts.len == 0: continue
    parts.sort(proc (a, c: Word): int = cmp(a.x, c.x))
    var text = ""
    var lastRight = -1
    var lastEnd = 0
    for p in parts:
      # Words a column or more apart are separated by as many blanks as the
      # code face's advance says (an indent inside the line, `x  = 1`). Two
      # counts, each too high in a case of its own, and the smaller is taken:
      # the gap between inks (a word ending in `,` ends its ink mid-cell, and
      # `value, factor` read as `value,  factor`), and the columns from where
      # each word starts (a word the engine read with a letter fewer).
      let startCol = int(round(float(p.x - left) / 9.792))
      if text.len > 0:
        let px = p.x - lastRight
        let blanks = min(int(round(float(px) / 9.792)), startCol - lastEnd)
        # (none when the engine split one word with no blank between: words
        # that touch)
        text.add repeat(' ', if px >= 4: max(1, blanks) else: max(0, blanks))
      text.add p.text
      lastRight = p.x + p.w
      lastEnd = startCol + p.text.runeLen
    # the caret, a bar before the line's first letter, reads as `|`
    if text.len > 1 and text[0] == '|' and text[1] != ' ': text = text[1 .. ^1]
    r.text = text
    r.textLeft = parts[0].x

proc pointerRow(f: Frame; b: EditorBox; rows: seq[EditorRow]): int =
  ## The execution pointer: the yellow ▸ in the band left of the numbers.
  for r in rows:
    for y in r.y ..< r.y + r.h:
      for x in b.left ..< b.left + 40:
        if y < 0 or y >= f.image.height or x >= f.image.width: continue
        let (cr, cg, cb) = f.rgb(x, y)
        if cr > 180 and cg > 120 and cb < 90 and cr - cb > 120:
          return r.number
  0

proc caretRow(f: Frame; b: EditorBox; rows: seq[EditorRow]): int =
  ## The caret: a light vertical bar one row tall, with background above and
  ## below it — what neither a glyph (shorter) nor an indent guide (running
  ## through the rows) is.
  proc lit(x, y0, y1: int): int =
    for y in y0 ..< y1:
      if y >= 0 and y < f.image.height and x >= 0 and x < f.image.width and
         f.luma(x, y) > 150: inc result
  for r in rows:
    let need = (r.h * 2) div 3
    let tall = (r.h * 85) div 100
    for x in b.left + 90 ..< b.right - 2:
      let run = lit(x, r.y, r.y + r.h)
      if run < need: continue
      let ends = (r.y - 3 < 0 or f.luma(x, r.y - 3) < 110) and
                 (r.y + r.h + 2 >= f.image.height or f.luma(x, r.y + r.h + 2) < 110)
      if not ends: continue
      if f.luma(x + 2, r.y + r.h div 2) < 110 and f.luma(x - 2, r.y + r.h div 2) < 110:
        return r.number
      # between two letters (`r|eturn`) the glyphs touch the bar: it is still
      # the caret when it is (nearly) the row's whole height, which no
      # glyph's stroke is, and the columns beside it are not
      if run >= tall and lit(x - 3, r.y, r.y + r.h) < tall and lit(x + 3, r.y, r.y + r.h) < tall:
        return r.number
  0

proc sessionTabs(ctx: GuiContext; f: Frame): seq[(string, int)] =
  ## The session tabs: the titles right of the omnibox in the top bar,
  ## grouped by the gaps between them (a tab's `×` is not a word).
  let ws = ctx.words(f, 0, 0, f.image.width, TopBarH)
  var omniRight = -1
  for w in ws:
    if w.text.toLowerAscii.startsWith(":command") or w.text == "command":
      omniRight = max(omniRight, w.x + w.w)
  if omniRight < 0: return
  var rest: seq[Word]
  for w in ws:
    # A tab's close `×` and the strip's `+` are no title: OCR reads them as
    # `x`, `+` or with stray marks around (`_+_`), never with a letter or a
    # digit beside them.
    var titled = false
    for c in w.text:
      if c.isAlphaNumeric: titled = true
    if w.x > omniRight + 24 and w.x < f.image.width - 120 and titled and
       w.text notin ["x", "X"]:
      rest.add w
  rest.sort(proc (a, b: Word): int = cmp(a.x, b.x))
  var cur = ""
  var curX, lastRight = -1
  for w in rest:
    if cur.len > 0 and w.x - lastRight > 28:
      result.add (cur, curX)
      cur = ""
    if cur.len == 0: curX = w.x
    else: cur.add " "
    cur.add w.text
    lastRight = w.x + w.w
  if cur.len > 0: result.add (cur, curX)

proc wordsS(ctx: GuiContext; f: Frame; x, y, w, h: int; psm = 11): seq[Word]

proc locationWord(t: string; needTick: bool): string =
  ## `…/main.py:111#68` as `main.py:111#68`, or "" when `t` is no location
  ## (with `needTick`, no location naming its tick).
  let c = t.rfind(':')
  if c <= 0 or not t.contains('/') or c + 1 >= t.len or t[c + 1] notin Digits: return ""
  let tail = t[c + 1 .. ^1]
  let hash = tail.find('#')
  if needTick and (hash <= 0 or hash + 1 >= tail.len or
                   not tail[hash + 1 .. ^1].allCharsInSet(Digits)): return ""
  t.split('/')[^1]

proc statusLocation(ctx: GuiContext; f: Frame): string =
  ## Where the replay is, as the status line says it (`…/tracing.nim:18#0`),
  ## from the footer's last `LocationTailW` pixels (the location ends at the
  ## copy button). The small text is read twice, plainly and from its
  ## stretched image, and of the two readings that name a tick the one with
  ## the longer tick is taken: OCR drops one of two narrow repeated digits
  ## (`main.py:22#11` read `#1`, on one reading or the other depending on
  ## the path before it) but does not invent one. Measured on the frames of
  ## two CI-runner and two local runs.
  let y = f.image.height - FooterH
  let x = max(f.image.width div 2, f.image.width - CopyButtonW - LocationTailW)
  let width = f.image.width - CopyButtonW - x
  var plain, best = ""
  proc tickLen(loc: string): int = loc.len - loc.rfind('#') - 1
  for reading in [ctx.words(f, x, y, width, FooterH, psm = 7),
                  ctx.wordsS(f, x, y, width, FooterH, psm = 7)]:
    for w in reading:
      let full = locationWord(w.text, needTick = true)
      if full.len > 0:
        if best.len == 0 or tickLen(full) > tickLen(best): best = full
        break
      if plain.len == 0: plain = locationWord(w.text, needTick = false)
  if best.len > 0: best else: plain

# --- gpui batch: the window's boxes, their strips and their rows ---------------------------
#
# The window is a grid of boxes on a darker ground: each box is a strip of
# pane tabs (the active one on a lighter ground, joined to the box's body)
# over the body that draws the active pane. Measured on the windowed
# `codetracer-gpui` (1600x1000, dark theme): the ground is (27,27,27), a box
# body and an inactive tab (40,40,40), the active tab (51,51,51), the strip
# 24 px, the gaps 4 px. Nothing here is a coordinate of a particular layout:
# the boxes are found from the ground around them, the tabs from the gaps
# between them, the labels and the rows by OCR.

type
  PaneTab = object
    x0, x1, y0, y1: int
    label: string
    active: bool
    band: bool               ## the focused box's whole strip (its tabs are cut from it)
    cut: (int, int)          ## on a band: the selected tab, on the window's ground
    ring: int                ## a focused one-tab box's: its focus ring's colour's luma, else 0
  PaneBox = object
    left, right, top, bottom: int   ## the body, below the strip
    stripTop: int
    tabs: seq[PaneTab]
  TextRow = object
    y0, y1, x0, x1: int
    text: string
    words: seq[Word]
    ground: (int, int, int)          ## the row's ground, left of its text

proc stretchedText(f: Frame; x, y, w, h: int; scale = 3): GrayImage =
  ## The region as the OCR engine reads dim text best: its commonest gray
  ## (the ground) to white, its brightest to black, the rest stretched
  ## between them, then scaled up bilinearly. Measured on the window's
  ## strips: an inactive tab's dim label (luma ~100 on 40) reads `VCSs` with a
  ## plain inversion and `VCS` stretched.
  let x0 = max(0, x)
  let y0 = max(0, y)
  let ww = max(1, min(w, f.image.width - x0))
  let hh = max(1, min(h, f.image.height - y0))
  var hist: array[256, int]
  var hi = 0
  var src = newSeq[int](ww * hh)
  for yy in 0 ..< hh:
    for xx in 0 ..< ww:
      let l = f.luma(x0 + xx, y0 + yy)
      src[yy * ww + xx] = l
      inc hist[l]
      hi = max(hi, l)
  var lo = 0
  for v in 0 .. 255:
    if hist[v] > hist[lo]: lo = v
  let span = max(1, hi - lo)
  proc ink(v: int): int =
    if v <= lo: 255 else: 255 - min(255, (v - lo) * 255 div span)
  result = newImage(GrayImage, ww * scale, hh * scale)
  for yy in 0 ..< hh * scale:
    let fy = (yy.float + 0.5) / scale.float - 0.5
    let ya = max(0, min(hh - 1, int(floor(fy))))
    let yb = min(hh - 1, ya + 1)
    let ty = max(0.0, min(1.0, fy - ya.float))
    for xx in 0 ..< ww * scale:
      let fx = (xx.float + 0.5) / scale.float - 0.5
      let xa = max(0, min(ww - 1, int(floor(fx))))
      let xb = min(ww - 1, xa + 1)
      let tx = max(0.0, min(1.0, fx - xa.float))
      let v = (ink(src[ya * ww + xa]).float * (1 - tx) + ink(src[ya * ww + xb]).float * tx) * (1 - ty) +
              (ink(src[yb * ww + xa]).float * (1 - tx) + ink(src[yb * ww + xb]).float * tx) * ty
      result.pixels[yy * ww * scale + xx] = char(int(v + 0.5))

proc wordsS(ctx: GuiContext; f: Frame; x, y, w, h: int; psm = 11): seq[Word] =
  ## The words in a region read from its stretched image, in frame pixels.
  const scale = 3
  for wd in ctx.recognize(stretchedText(f, x, y, w, h, scale), psm):
    var m = wd
    m.x = max(0, x) + wd.x div scale
    m.y = max(0, y) + wd.y div scale
    m.w = wd.w div scale
    m.h = wd.h div scale
    if m.text.strip.len > 0: result.add m

proc cubic(p0, p1, p2, p3, t: float): float =
  ## Catmull-Rom between p1 and p2.
  0.5 * ((2 * p1) + (-p0 + p2) * t + (2 * p0 - 5 * p1 + 4 * p2 - p3) * t * t +
         (-p0 + 3 * p1 - 3 * p2 + p3) * t * t * t)

proc lineGroundText(f: Frame; x, y, w, h: int; scale = 3): GrayImage =
  ## A pane body as the OCR engine reads its rows best: every scanline's own
  ## commonest gray is its ground (a selected row's band is a ground too, so
  ## its text keeps its contrast), ink is what is lighter than that, darkest
  ## where it is brightest; scaled up bicubically. Measured over the window's
  ## call trace and event log: per-scanline grounds read `2 + 3 = 5` on the
  ## current row where one ground for the region read `2 + 3 = b`.
  let x0 = max(0, x)
  let y0 = max(0, y)
  let ww = max(1, min(w, f.image.width - x0))
  let hh = max(1, min(h, f.image.height - y0))
  var ink = newSeq[int](ww * hh)
  var hi = 1
  for yy in 0 ..< hh:
    var hist: array[256, int]
    for xx in 0 ..< ww: inc hist[f.luma(x0 + xx, y0 + yy)]
    var g = 0
    for v in 0 .. 255:
      if hist[v] > hist[g]: g = v
    for xx in 0 ..< ww:
      let v = max(0, f.luma(x0 + xx, y0 + yy) - g)
      ink[yy * ww + xx] = v
      hi = max(hi, v)
  proc at(xx, yy: int): float =
    let cx = max(0, min(ww - 1, xx))
    let cy = max(0, min(hh - 1, yy))
    255.0 - float(min(255, ink[cy * ww + cx] * 255 div hi))
  result = newImage(GrayImage, ww * scale, hh * scale)
  for yy in 0 ..< hh * scale:
    let fy = (yy.float + 0.5) / scale.float - 0.5
    let iy = int(floor(fy))
    let ty = fy - iy.float
    for xx in 0 ..< ww * scale:
      let fx = (xx.float + 0.5) / scale.float - 0.5
      let ix = int(floor(fx))
      let tx = fx - ix.float
      var col: array[4, float]
      for k in 0 .. 3:
        col[k] = cubic(at(ix - 1, iy - 1 + k), at(ix, iy - 1 + k), at(ix + 1, iy - 1 + k),
                       at(ix + 2, iy - 1 + k), tx)
      let v = cubic(col[0], col[1], col[2], col[3], ty)
      result.pixels[yy * ww * scale + xx] = char(max(0, min(255, int(v + 0.5))))

proc wordsL(ctx: GuiContext; f: Frame; x, y, w, h: int; psm = 6): seq[Word] =
  ## The words of a pane body, read from its line-ground image.
  const scale = 3
  for wd in ctx.recognize(lineGroundText(f, x, y, w, h, scale), psm):
    var m = wd
    m.x = max(0, x) + wd.x div scale
    m.y = max(0, y) + wd.y div scale
    m.w = wd.w div scale
    m.h = wd.h div scale
    if m.text.strip.len > 0: result.add m

proc groundOf(f: Frame): (int, int, int) =
  ## The window's ground: the colour of the left edge, mid-window.
  f.rgb(1, f.image.height div 2)

proc near(a, b: (int, int, int); tol = 4): bool =
  abs(a[0] - b[0]) <= tol and abs(a[1] - b[1]) <= tol and abs(a[2] - b[2]) <= tol

proc isGround(f: Frame; g: (int, int, int); x, y: int): bool =
  if x < 0 or y < 0 or x >= f.image.width or y >= f.image.height: return true
  near(f.rgb(x, y), g)

proc stripLabelWords(ctx: GuiContext; f: Frame; y, h: int): seq[Word] =
  ctx.wordsS(f, 0, y, f.image.width, h, psm = 11)

proc paneBoxes(ctx: GuiContext; f: Frame): seq[PaneBox] =
  ## Every box below the top bar and above the footer, with its tabs.
  let g = f.groundOf
  let w = f.image.width
  let footer = f.image.height - FooterH
  var strips: Table[int, seq[PaneTab]]
  var found: seq[PaneTab]
  for y in TopBarH - 6 ..< footer - 40:
    for x in 0 ..< w:
      # (two rows of ground above the corner: the top bar's menu button can
      # end three rows above the first strip in a short window)
      if f.isGround(g, x, y) or not f.isGround(g, x - 1, y) or not f.isGround(g, x, y - 1) or
         not f.isGround(g, x + 3, y - 2):
        continue
      # a tab's top-left corner (its rounded corner: the same tab is met again
      # a row or two lower, a pixel or two further left)
      var dup = false
      for t in found:
        if y - t.y0 <= 8 and x >= t.x0 - 6 and x <= t.x1: dup = true
      if dup: continue
      let ym = y + 6
      let open = not f.isGround(g, x + 1, ym)
      let c = f.rgb(x + 1, ym)
      var x0 = x
      var x1 = x
      var y1 = ym
      if open:
        while x0 > 0 and not f.isGround(g, x0 - 1, ym): dec x0
        while x1 + 1 < w and not f.isGround(g, x1 + 1, ym): inc x1
        while y1 + 1 < footer and near(f.rgb(x + 1, y1 + 1), c, 2): inc y1
      let tabH = y1 - y + 1
      if not open or x1 - x0 < 30:
        # the focused box's strip: one band of the focus colour across the
        # box, the selected tab cut out of it on the window's ground
        # (Native-Front-End-Parity.md §2, measured: (58,58,58) around a
        # (27,27,27) tab)
        let cb = f.rgb(x + 1, y + 2)
        if f.isGround(g, x + 1, y + 2): continue
        var bx1 = x
        while bx1 + 1 < w and near(f.rgb(bx1 + 1, y + 2), cb, 2): inc bx1
        # the band's depth, down a column that is neither its outline (which
        # runs on down the focused box's sides) nor the cut-out tab
        var by1 = -1
        for col in [x + 3, (x + bx1) div 2, bx1 - 3]:
          var yy = y + 2
          while yy + 1 < footer and near(f.rgb(col, yy + 1), cb, 2): inc yy
          if yy - y >= 22 and yy - y <= 40: by1 = yy
        if by1 < 0 and bx1 - x >= 150:
          # a focused box whose ONE tab is the cut-out: the ring's top edge
          # runs the box's width and its sides go on down, with the tab on
          # the window's ground between them (no band to measure)
          var sides = true
          for yy in y + 2 .. y + 22:
            if not near(f.rgb(x, yy), cb, 2) or not near(f.rgb(bx1, yy), cb, 2): sides = false
          if sides and f.isGround(g, x + 3, y + 12):
            let sel = PaneTab(x0: x + 1, x1: bx1 - 1, y0: y, y1: y + StripTabH - 1, active: true,
                              ring: max(1, cb[0]))
            found.add sel
            strips.mgetOrPut(y, @[]).add sel
          continue
        if bx1 - x < 150 or by1 < 0: continue
        var cut = (-1, -1)
        var cx = x + 3
        let cy = by1 - 3
        while cx < bx1 - 3:
          if f.isGround(g, cx, cy):
            var cx1 = cx
            while cx1 + 1 < bx1 and f.isGround(g, cx1 + 1, cy): inc cx1
            if cx1 - cx >= 30 and cut[0] < 0: cut = (cx, cx1)
            cx = cx1 + 1
          else: inc cx
        let band = PaneTab(x0: x, x1: bx1, y0: y, y1: by1, band: true, cut: cut)
        found.add band
        strips.mgetOrPut(y, @[]).add band
        if cut[0] < 0:
          # the band stops at the selected tab, which is drawn on the box's
          # own ground beside it (the selected tab last in its strip)
          let ym2 = y + 8
          let c2 = f.rgb(bx1 + 2, ym2)
          if not f.isGround(g, bx1 + 2, ym2) and not near(c2, cb, 2):
            var xr = bx1 + 2
            while xr + 1 < w and near(f.rgb(xr + 1, ym2), c2, 2): inc xr
            if xr - bx1 >= 30:
              let sel = PaneTab(x0: bx1 + 1, x1: xr, y0: y, y1: by1, active: true)
              found.add sel
              strips.mgetOrPut(y, @[]).add sel
        continue
      if tabH < 16 or tabH > 34: continue
      # the focused box's band running on past this tab, over a selected tab
      # cut out of it on the window's ground (the selected tab not first)
      let topC = f.rgb(x + 1, y + 2)
      var cutTo = -1
      if x1 + 3 < w and near(f.rgb(x1 + 3, y + 2), topC, 2) and f.isGround(g, x1 + 3, ym):
        cutTo = x1 + 1
        while cutTo + 1 < w and f.isGround(g, cutTo + 1, ym): inc cutTo
        if cutTo - x1 < 30: cutTo = -1
      let tab = PaneTab(x0: x0, x1: x1, y0: y, y1: y1,
                        active: cutTo < 0 and not near(f.rgb(x + 1, y1 + 2), g, 4))
      found.add tab
      strips.mgetOrPut(y, @[]).add tab
      if cutTo > 0:
        let sel = PaneTab(x0: x1 + 1, x1: cutTo, y0: y, y1: y1, active: true)
        found.add sel
        strips.mgetOrPut(y, @[]).add sel
  if getEnv("CT_GUI_BINDING_DEBUG").len > 0:
    for t in found:
      stderr.writeLine "tab ", t.x0, "..", t.x1, " y ", t.y0, "..", t.y1, " band=", t.band,
        " active=", t.active, " cut=", t.cut
  # tabs of one strip met on neighbouring rows (rounded corners) are one strip
  var ys: seq[int]
  for y in strips.keys: ys.add y
  ys.sort()
  for i in 1 ..< ys.len:
    if ys[i] - ys[i - 1] <= 6 and strips.hasKey(ys[i - 1]):
      strips.mgetOrPut(ys[i], @[]).add strips[ys[i - 1]]
      strips.del(ys[i - 1])
  for y0, inStrip in strips:
    var tabs = inStrip
    tabs.sort(proc (a, b: PaneTab): int = cmp(a.x0, b.x0))
    var y = y0
    for t in tabs: y = min(y, t.y0)
    let labels = ctx.stripLabelWords(f, y, tabs[0].y1 - y + 1)
    # a focused strip's band: its tabs are its labels, grouped by the gaps
    # between them; the one over the cut-out ground is the selected one
    var split: seq[PaneTab]
    for t in tabs:
      if not t.band:
        split.add t
        continue
      var ws: seq[Word]
      for wd in labels:
        let cx = wd.x + wd.w div 2
        if cx >= t.x0 and cx <= t.x1: ws.add wd
      ws.sort(proc (a, b: Word): int = cmp(a.x, b.x))
      var groups: seq[(int, int)]
      for wd in ws:
        if groups.len > 0 and wd.x - groups[^1][1] <= 30: groups[^1][1] = wd.x + wd.w
        else: groups.add (wd.x, wd.x + wd.w)
      for (gx0, gx1) in groups:
        let mid = (gx0 + gx1) div 2
        split.add PaneTab(x0: max(t.x0, gx0 - 8), x1: min(t.x1, gx1 + 8), y0: t.y0, y1: t.y1,
                          active: mid >= t.cut[0] and mid <= t.cut[1], band: true)
    tabs = split
    for t in tabs.mitems:
      var parts: seq[Word]
      for wd in labels:
        let cx = wd.x + wd.w div 2
        if cx >= t.x0 and cx <= t.x1 and wd.text.strip.len > 0: parts.add wd
      parts.sort(proc (a, b: Word): int = cmp(a.x, b.x))
      # the previous tab's pin and close icons, cut into this tab's group on
      # a focused strip, OCR as short stray glyphs before its label
      while parts.len > 1 and parts[0].text.strip.len <= 2: parts.delete(0)
      var dirty = false
      for p in parts:
        # the pin and close icons OCR as stray glyphs
        if p.x > t.x1 - 46 and p.text.strip.len <= 2: continue
        let s = p.text.strip(chars = {'|', '*', '#', '+', '~', '%', '&', '@', ' '})
        # a file's tab: a short mark after its name is the unsaved-changes
        # dot (`●`, which the engine reads as `e`, `@`, `©` or `»`)
        var alnum = 0
        for ch in s:
          if ch in Letters + Digits: inc alnum
        if t.label.isSourceName and (p.text.strip.len <= 2 or alnum <= 1):
          dirty = true
          continue
        if s.len == 0 or (s.len == 1 and s[0] notin Letters): continue
        if t.label.len > 0: t.label.add " "
        t.label.add s
      if dirty: t.label.add " ●"
      # the pin and close icons after a caption read as a short stray word
      # (`FILES S?X`): dropped while what is left names a pane
      if not t.label.split(' ')[0].isSourceName:
        let toks = t.label.splitWhitespace
        var k = toks.len
        while k > 1 and toks[k - 1].len <= 3:
          dec k
          let shorter = toks[0 ..< k].join(" ")
          if shorter.normLabel != shorter.toUpperAscii.splitWhitespace.join(" "):
            t.label = shorter
            break
    # a strip's tabs are captions (upper case) or a file's name: a rounded
    # box of lower-case words is something drawn inside a pane (an editor's
    # inline value, its loop control), not a strip
    var captions = false
    for t in tabs:
      let first = t.label.split(' ')[0]
      var letters = 0
      for ch in t.label:
        if ch in Letters: inc letters
      # (a docked pane revealed over the window names itself in its own case:
      # `Find in Files`)
      let known = t.label.len > 0 and
                  t.label.normLabel != t.label.toUpperAscii.splitWhitespace.join(" ")
      if first.isSourceName or known or (letters >= 2 and t.label == t.label.toUpperAscii):
        captions = true
    if not captions: continue
    # boxes: the body under each tab, followed to the ground around it
    var seen: seq[int]
    for t in tabs:
      let yb = t.y1 + 8
      if t.ring > 0:
        # a focused one-tab box: its body is inside its ring, whose sides run
        # down to its bottom edge (the body may be drawn on the ground)
        var b = t.y1
        while b + 1 < footer + 4 and f.rgb(t.x0 - 1, b + 1)[0] == t.ring: inc b
        var box = PaneBox(left: t.x0, right: t.x1, top: t.y1 + 1, bottom: b - 1, stripTop: y)
        box.tabs.add t
        result.add box
        continue
      if f.isGround(g, t.x0 + 2, yb): continue
      var l = t.x0 + 2
      while l > 0 and not f.isGround(g, l - 1, yb): dec l
      var again = false
      for s0 in seen:
        if abs(s0 - l) <= 4: again = true
      if again: continue
      seen.add l
      var r = t.x0 + 2
      while r + 1 < w and not f.isGround(g, r + 1, yb): inc r
      var b = yb
      while b + 1 < footer + 4 and not f.isGround(g, l + 1, b + 1): inc b
      var box = PaneBox(left: l, right: r, top: t.y1 + 1, bottom: b, stripTop: y)
      for t2 in tabs:
        if t2.x0 >= l - 2 and t2.x0 < r: box.tabs.add t2
      result.add box
  result.sort(proc (a, b: PaneBox): int = cmp((a.stripTop, a.left), (b.stripTop, b.left)))
  var unique: seq[PaneBox]
  for b in result:
    var dup = false
    for u in unique:
      if abs(u.left - b.left) <= 4 and abs(u.right - b.right) <= 4 and
         abs(u.bottom - b.bottom) <= 4 and abs(u.top - b.top) <= 4: dup = true
    if not dup: unique.add b
  result = unique

proc footerDocks(ctx: GuiContext; f: Frame): seq[PaneTab] =
  ## The footer's dock labels: the panes pinned to the window's bottom edge,
  ## each a label on its own small ground.
  let g = f.groundOf
  let y0 = f.image.height - FooterH
  let ym = y0 + FooterH div 2
  var x = 0
  var segs: seq[PaneTab]
  while x < f.image.width:
    if not f.isGround(g, x, ym) and f.isGround(g, x - 1, ym):
      let c = f.rgb(x + 1, ym - 8)
      if not near(c, g, 4):
        var x1 = x
        while x1 + 1 < f.image.width and not f.isGround(g, x1 + 1, ym - 8): inc x1
        if x1 - x >= 24 and x1 - x < 300: segs.add PaneTab(x0: x, x1: x1, y0: y0, y1: y0 + FooterH - 1)
        x = x1 + 1
        continue
    inc x
  if segs.len == 0: return
  let ws = ctx.wordsS(f, 0, y0, f.image.width, FooterH, psm = 11)
  for s in segs.mitems:
    var parts: seq[Word]
    for wd in ws:
      let cx = wd.x + wd.w div 2
      if cx >= s.x0 and cx <= s.x1: parts.add wd
    parts.sort(proc (a, b: Word): int = cmp(a.x, b.x))
    for p in parts:
      if s.label.len > 0: s.label.add " "
      s.label.add p.text.strip
    if s.label.len > 0: result.add s

proc textRows(ws: seq[Word]): seq[TextRow] =
  ## Words grouped into the rows they are drawn on.
  var ws = ws
  ws.sort(proc (a, b: Word): int = cmp(a.y + a.h div 2, b.y + b.h div 2))
  for wd in ws:
    let cy = wd.y + wd.h div 2
    if result.len > 0 and abs(cy - (result[^1].y0 + result[^1].y1) div 2) <= max(6, wd.h * 6 div 10):
      result[^1].words.add wd
      result[^1].y0 = min(result[^1].y0, wd.y)
      result[^1].y1 = max(result[^1].y1, wd.y + wd.h)
    else:
      result.add TextRow(y0: wd.y, y1: wd.y + wd.h, words: @[wd])
  for r in result.mitems:
    r.words.sort(proc (a, b: Word): int = cmp(a.x, b.x))
    r.x0 = r.words[0].x
    r.x1 = r.words[^1].x + r.words[^1].w
    for wd in r.words:
      if r.text.len > 0: r.text.add " "
      r.text.add wd.text

proc bodyRows(ctx: GuiContext; f: Frame; b: PaneBox; top = 0): seq[TextRow] =
  let t = (if top > 0: top else: b.top)
  # the right edge is the list's scrubber, whose thumb reads as a glyph
  for r in textRows(ctx.wordsL(f, b.left + 2, t, b.right - b.left - 16, b.bottom - t)):
    var row = r
    row.ground = f.rgb(b.left + 3, (r.y0 + r.y1) div 2)
    result.add row

proc bodyGround(f: Frame; b: PaneBox): (int, int, int) =
  ## The body's own ground: the commonest colour down its left inset.
  var counts = initCountTable[int]()
  for y in b.top ..< b.bottom:
    let (r, g, bb) = f.rgb(b.left + 1, y)
    counts.inc (r shl 16) or (g shl 8) or bb
  if counts.len == 0: return (40, 40, 40)
  let k = counts.largest.key
  ((k shr 16) and 255, (k shr 8) and 255, k and 255)

proc normLabel(s: string): string =
  ## A strip tab's caption as the pack names the pane: the window draws the
  ## desktop's caption (`CALLTRACE`, `EVENT LOG`), which is the pane's own
  ## name (`Call Trace`, `Event Log`) by the product's caption rule
  ## (`pane_names.desktopTabTitle`), read back here. An editor tab's caption
  ## names a file, never a pane, and is answered as drawn: read as a cut
  ## caption, `request-session/demo_server.py` began `REQUESTS`.
  if s.split(' ')[0].isSourceName: return s
  let drawn = s.toUpperAscii.splitWhitespace.join(" ")
  for k in PaneKind:
    if desktopTabTitle(k) == drawn or desktopTabTitle(k).replace(" ", "") == drawn.replace(" ", ""):
      return gpuiPaneName(k)
  # an inactive tab's dim caption loses a letter to the engine now and then
  # (`VCS` read `\CS`): the one caption a single character away, when only
  # one is (and the caption is long enough for one letter not to decide it)
  let flat = drawn.replace(" ", "")
  var close: seq[PaneKind]
  if flat.len >= 3:
    for k in PaneKind:
      let want = desktopTabTitle(k).replace(" ", "")
      if want.len == flat.len:
        var diff = 0
        for i in 0 ..< want.len:
          if want[i] != flat[i]: inc diff
        if diff == 1: close.add k
  if close.len == 1: return gpuiPaneName(close[0])
  # the tab's pin, drawn right after the caption, read as one or two more
  # characters (`VERIFICATIONS?`): one pane's whole caption and at most two
  # more, when no other caption is also a start of it
  var extended: seq[PaneKind]
  if flat.len >= 5:
    for k in PaneKind:
      let want = desktopTabTitle(k).replace(" ", "")
      if want.len >= 5 and flat.startsWith(want) and flat.len - want.len in 1 .. 2:
        extended.add k
  if extended.len == 1: return gpuiPaneName(extended[0])
  # a caption the tab is too narrow for, cut and followed by the pin's ink
  # (`PIXEL HISS>` for PIXEL HISTORY): its letters, the last one misread at
  # the cut, starting exactly one pane's caption
  var letters = ""
  for c in flat:
    if c.isAlphaAscii: letters.add c
    else: break
  for cut in [letters, (if letters.len > 0: letters[0 ..< letters.len - 1] else: "")]:
    if cut.len < 6: continue
    var starts: seq[PaneKind]
    for k in PaneKind:
      let want = desktopTabTitle(k).replace(" ", "")
      if want.len > cut.len and want.startsWith(cut): starts.add k
    if starts.len == 1: return gpuiPaneName(starts[0])
  # a short caption (the footer's `BUILD`) is the first word of one pane's
  # name when it is the first word of no other's
  var prefixed: seq[PaneKind]
  if drawn.len >= 4 and ' ' notin drawn:
    for k in PaneKind:
      if desktopTabTitle(k).split(' ')[0] == drawn: prefixed.add k
  if prefixed.len == 1: return gpuiPaneName(prefixed[0])
  drawn

proc rowNode(role: string; b: PaneBox; r: TextRow; props: JsonNode;
             keys: seq[(string, string)]): SurfaceNode =
  result = node(role, fl(b.left), fl(r.y0 - 3), fl(b.right - b.left), fl(r.y1 - r.y0 + 6), props, keys)
  # where its text is drawn, for the `text-start` / `text-end` / `expander`
  # anchors
  result.props["$x0"] = %r.x0
  result.props["$x1"] = %r.x1

proc addPaneTabs(t: var Tree; boxes: seq[PaneBox]; docks: seq[PaneTab]) =
  for b in boxes:
    for tab in b.tabs:
      if tab.label.len == 0: continue
      let lbl = if tab.label.split(' ')[0].isSourceName: tab.label else: tab.label.normLabel
      t.add(t.root, node("pane-tab", fl(tab.x0), fl(tab.y0), fl(tab.x1 - tab.x0 + 1),
                         fl(tab.y1 - tab.y0 + 1), %*{"label": lbl, "active": tab.active},
                         @[("label", lbl)]))
  for d in docks:
    # the pane's own name (`Event Log`), as the strip's tabs are named
    let lbl = d.label.normLabel
    t.add(t.root, node("dock-label", fl(d.x0), fl(d.y0), fl(d.x1 - d.x0 + 1), fl(d.y1 - d.y0 + 1),
                       %*{"label": lbl}, @[("label", lbl)]))

proc activeLabel(b: PaneBox): string =
  for t in b.tabs:
    if t.active: return t.label.normLabel
  # a docked pane revealed over the window: its strip is one chip naming it
  for t in b.tabs:
    if t.label.len > 0: return t.label.normLabel
  ""

proc highlighted(f: Frame; b: PaneBox; r: TextRow; ground: (int, int, int)): bool =
  ## A row drawn on a ground of its own (the selected or current row): its
  ## ground differs from the body's at both ends of the row.
  let cy = (r.y0 + r.y1) div 2
  let a = f.rgb(b.left + 3, cy)
  let z = f.rgb(b.right - 12, cy)
  not near(a, ground, 3) and near(a, z, 6)

proc readCallTrace(ctx: GuiContext; f: Frame; t: var Tree; b: PaneBox) =
  let ground = f.bodyGround(b)
  # the search field is the body's first band; the rows are below it
  let rows = ctx.bodyRows(f, b, b.top + 34)
  let pane = node("call-trace", fl(b.left), fl(b.top), fl(b.right - b.left), fl(b.bottom - b.top),
                  %*{"count": 0})
  pane.unreadable["focused"] = "keyboard focus has no mark of its own on this pane"
  t.add(t.root, pane)
  var indents: seq[int]
  var calls: seq[(TextRow, string, string)]
  for r in rows:
    # `<toggle> callee #i (arguments) => return`: the callee is what stands
    # before the `#i` (`<end of program>` is several words), after the toggle
    var name = ""
    let toks = r.text.splitWhitespace
    var hashAt = -1
    for i, tk in toks:
      if hashAt < 0 and i > 0 and tk.len >= 2 and tk[0] == '#': hashAt = i
    if hashAt > 0:
      var nameToks = toks[0 ..< hashAt]
      # the toggle before the callee reads as a stray glyph or two
      while nameToks.len > 1:
        var alnum = 0
        for ch in nameToks[0]:
          if ch in Letters + Digits + {'<', '_'}: inc alnum
        if nameToks[0].len <= 2 or alnum == 0 or (alnum == 1 and nameToks[0].len <= 4):
          nameToks.delete(0)
        else: break
      name = nameToks.join(" ")
    else:
      let (ok, parsed) = parseCallRow(r.text)
      if not ok: continue
      name = parsed
    if name.len == 0: continue
    # the arguments as drawn, with the return after them (`(left: 2, right: 3) → 5`)
    var args = ""
    let o = r.text.find('(')
    if o >= 0: args = r.text[o .. ^1].strip
    calls.add (r, name, args)
    if r.x0 notin indents: indents.add r.x0
  indents.sort()
  for (r, name, args) in calls:
    var depth = 0
    for i, x in indents:
      if abs(x - r.x0) <= 3:
        depth = i
        break
    let cur = f.highlighted(b, r, ground)
    let n = rowNode("call", b, r, %*{"name": name, "arguments": args, "current": cur,
                                     "depth": depth, "text": r.text},
                    @[("name", name)])
    n.unreadable["selected"] = "the selected call and the current call are drawn alike"
    # where the callee's name is drawn, for the `name` anchor (a press on the
    # arguments acts on the argument under it)
    for wd in r.words:
      if wd.text.len > 0 and name.split(' ')[0] in wd.text:
        n.props["$name"] = %(wd.x + min(wd.w div 2, 12))
        break
    t.add(pane, n)
  pane.props["count"] = %calls.len

proc readEventLog(ctx: GuiContext; f: Frame; t: var Tree; b: PaneBox) =
  ## The event log's table: the header names its columns (`tick`, `#`,
  ## `output`), and each row's output is the text under `output` — read by
  ## column, because a single OCR'd digit in the `#` column is not trusted.
  let ground = f.bodyGround(b)
  let rows = ctx.bodyRows(f, b)
  let pane = node("event-log", fl(b.left), fl(b.top), fl(b.right - b.left), fl(b.bottom - b.top),
                  %*{"count": 0, "total": 0})
  pane.unreadable["focused"] = "keyboard focus has no mark of its own on this pane"
  pane.unreadable["search"] = "the search field's text is not read by this binding"
  t.add(t.root, pane)
  var outputX = -1
  var tickX = -1
  var headerBottom = -1
  for r in rows:
    var o, tk = -1
    for wd in r.words:
      let low = wd.text.toLowerAscii
      if low.startsWith("output"): o = wd.x
      if low == "tick": tk = wd.x
    if o >= 0 and tk >= 0:
      outputX = o
      tickX = tk
      headerBottom = r.y1
      break
  var n = 0
  for r in rows:
    let (okTotal, total) = parseFooterTotal(r.text)
    if okTotal:
      pane.props["total"] = %total
      continue
    if outputX < 0 or r.y0 <= headerBottom: continue
    var output = ""
    var tick = -1
    for wd in r.words:
      if wd.x >= outputX - 6:
        if output.len > 0: output.add " "
        output.add wd.text
      elif abs(wd.x - tickX) <= 24 and tick < 0:
        try: tick = parseInt(wd.text.strip(chars = {'|', '.', ',', ' '}))
        except ValueError: discard
    if output.len == 0: continue
    var kind = ""
    for ch in EventChannels:
      if output.startsWith(ch & ":") or output.startsWith(ch & " "):
        kind = ch
        output = output[ch.len + 1 .. ^1].strip
    let e = rowNode("event", b, r, %*{"text": output, "kind": kind, "tick": tick,
                                      "current": f.highlighted(b, r, ground)},
                    @[("text", output)])
    e.unreadable["future"] = "a future row is told by a dimmer colour, which this binding does not read"
    t.add(pane, e)
    inc n
  pane.props["count"] = %n

const
  CodeFacePx = 16.0
    ## The size the window sets code in (`chrome.CodeFontPx`), the Variables
    ## pane's values included: Space Mono's 612-unit advance at it is the
    ## 9.792 px the editor's columns are measured with.
  CodeFaceAdvance = CodeFacePx * SpaceMonoAdvanceUnits / SpaceMonoUnitsPerEm

proc glyphCoverage*(f: Frame; x0, x1, y0, y1: int; ground: (int, int, int)): Coverage =
  ## A glyph's patch of the frame as coverage: how far each pixel's colour is
  ## from the row's ground, as a share of the farthest (the glyph's own
  ## colour, which its fully covered pixels are drawn in).
  let xa = max(0, x0)
  let ya = max(0, y0)
  let xb = min(f.image.width, x1)
  let yb = min(f.image.height, y1)
  result = Coverage(w: max(0, xb - xa), h: max(0, yb - ya))
  result.a = newSeq[float](result.w * result.h)
  var far = 0
  for y in ya ..< yb:
    for x in xa ..< xb:
      let (r, g, bb) = f.rgb(x, y)
      let d = max(abs(r - ground[0]), max(abs(g - ground[1]), abs(bb - ground[2])))
      result.a[(y - ya) * result.w + (x - xa)] = float(d)
      far = max(far, d)
  if far < 40: return Coverage(w: result.w, h: result.h, a: newSeq[float](result.w * result.h))
  for v in result.a.mitems:
    v = v / float(far)
    if v < 0.06: v = 0.0        # the ground's own noise

proc inkBands*(f: Frame; x0, x1, y0, y1: int): int =
  ## How many separate bands of rows hold ink (`inkRuns`' rule) in columns
  ## `x0` … `x1` between rows `y0` and `y1`: 2 for a colon, 1 for a point.
  var inBand = false
  for y in max(0, y0) ..< min(y1, f.image.height):
    var ink = false
    for x in max(0, x0) .. min(x1, f.image.width - 1):
      if f.luma(x, y) > 110:
        ink = true
        break
    if ink and not inBand: inc result
    inBand = ink

func isCodeNumber(s: string): bool =
  ## A number as the Variables pane prints one: digits, a sign, a point.
  var digits = 0
  for i, c in s:
    if c in Digits: inc digits
    elif c == '-' and i == 0: discard
    elif c == '.' and i > 0: discard
    else: return false
  digits > 0

proc checkedNumber(f: Frame; r: TextRow; value: string): tuple[ok: bool, value, why: string] =
  ## A numeric value the OCR engine read, read again glyph by glyph against
  ## the code face's own digits (`code_digits`): confirmed, corrected, or not
  ## read at all. The engine reads a lone 6 of this face as an 8 (codetracer-pm
  ## issues/2026-11-25-the-gpui-scenario-binding-reads-a-variables-lone-digit-
  ## 6-as-8.md), so its digits are never reported on its word alone.
  ##
  ## The value's glyphs are the last `value.len` runs of ink of the row's
  ## `name:value` word, after the colon's narrow run; each is one cell of the
  ## monospaced face. A row that does not segment that way is not read.
  result = (false, value, "")
  var wi = -1
  for i, wd in r.words:
    if ':' in wd.text:
      wi = i
      break
  if wi < 0:
    result.why = "the row has no name:value word to find the value's glyphs in"
    return
  # the value is the word's tail after the colon, or the next word when the
  # engine split it off (`left:` `6`)
  var last = r.words[wi]
  let tail = last.text[last.text.find(':') + 1 .. ^1]
  if tail.strip.len == 0 and wi + 1 < r.words.len: last = r.words[wi + 1]
  let y0 = r.y0 - 3
  let y1 = r.y1 + 3
  let runs = inkRuns(f, y0, y1, r.words[wi].x - 2, last.x + last.w + 3)
  let n = value.len
  let adv = CodeFaceAdvance
  # the run before the value must be the colon: narrow, and two dots one
  # above the other (a point, also narrow, is one dot: `1.5` the engine read
  # as `5` must not have its point taken for the colon)
  if runs.len < n + 1 or runs[^(n + 1)][1] - runs[^(n + 1)][0] + 1 > int(adv * 0.4) or
      inkBands(f, runs[^(n + 1)][0], runs[^(n + 1)][1], y0, y1) != 2:
    result.why = "its " & $n & " glyph(s) do not follow the colon as separate cells"
    return
  let cells = runs[^n .. ^1]
  for j, c in cells:
    if c[1] - c[0] + 1 > int(ceil(adv)):
      result.why = "glyph " & $(j + 1) & " is wider than one cell of the code face"
      return
    if j > 0 and abs(float(c[0] - cells[j - 1][0]) - adv) > 2.5:
      result.why = "glyph " & $(j + 1) & " is not one cell after the one before it"
      return
  var read = ""
  for j, c in cells:
    let ch = value[j]
    let d = readDigitCached(f.glyphCoverage(c[0] - 1, c[1] + 2, y0, y1, r.ground), CodeFacePx)
    if ch notin Digits:
      # a sign or a point is taken on the engine's word only when its glyph
      # is no digit of the face
      if d.digit >= 0:
        result.why = "glyph " & $(j + 1) & " is the digit " & $d.digit & " where the engine read '" &
          ch & "'"
        return
      read.add ch
      continue
    if getEnv("CT_GUI_BINDING_DEBUG").len > 0:
      stderr.writeLine "  digit @", c[0], " ocr=", ch, " outline=", d.digit,
        " score=", d.score.formatFloat(ffDecimal, 3), " next=", d.runnerUp.formatFloat(ffDecimal, 3),
        " contrast=", d.contrast.formatFloat(ffDecimal, 3)
    if d.digit < 0:
      result.why = "glyph " & $(j + 1) & " matches no digit of the code face clearly (correlation " &
        d.score.formatFloat(ffDecimal, 2) & ", contrast to its closest rival " &
        d.contrast.formatFloat(ffDecimal, 2) & ")"
      return
    read.add char(ord('0') + d.digit)
  result = (true, read, "")

proc readVariables(ctx: GuiContext; f: Frame; t: var Tree; b: PaneBox) =
  let rows = ctx.bodyRows(f, b)
  let pane = node("variables", fl(b.left), fl(b.top), fl(b.right - b.left), fl(b.bottom - b.top),
                  %*{"count": 0})
  pane.unreadable["focused"] = "keyboard focus has no mark of its own on this pane"
  t.add(t.root, pane)
  var n = 0
  # A name's first letter is lost to the engine now and then (`value` read
  # `alue`, its glyph inside the word's box): each row is read again
  # stretched (cached with the frame), and that reading's name replaces this
  # one only when it is this one with one or two letters before it restored.
  for r in rows:
    var (ok, name, value, typ) = splitVariableRow(r.text)
    if not ok: continue
    let again = ctx.wordsS(f, b.left, r.y0 - 3, min(320, b.right - b.left), r.y1 - r.y0 + 6, psm = 7)
    for wd in again:
      let c = wd.text.find(':')
      if c <= 0: continue
      let other = wd.text[0 ..< c]
      if other.len > name.len and other.len - name.len <= 2 and other.endsWith(name):
        name = other
      break
    var why = ""
    if value.isCodeNumber:
      let checked = f.checkedNumber(r, value)
      if checked.ok: value = checked.value
      else:
        why = checked.why
        value = ""
    let v = rowNode("variable", b, r, %*{"name": name, "value": value, "type": typ},
                    @[("name", name)])
    v.unreadable["expanded"] = "an expanded value is told by its disclosure glyph"
    if why.len > 0:
      v.unreadable["value"] = "the number's digits were not read reliably: " & why
    t.add(pane, v)
    inc n
  pane.props["count"] = %n

proc readFiles(ctx: GuiContext; f: Frame; t: var Tree; b: PaneBox) =
  let ground = f.bodyGround(b)
  let rows = ctx.bodyRows(f, b)
  let pane = node("filesystem", fl(b.left), fl(b.top), fl(b.right - b.left), fl(b.bottom - b.top),
                  %*{"count": rows.len})
  pane.unreadable["focused"] = "keyboard focus has no mark of its own on this pane"
  t.add(t.root, pane)
  for r in rows:
    var words = r.words
    # the disclosure chevron and the folder/file icon OCR as stray glyphs
    while words.len > 1 and words[0].text.len <= 2:
      words.delete(0)
    var name = ""
    for wd in words:
      if name.len > 0: name.add " "
      name.add wd.text
    let kind = if name.isSourceName or name.contains('.'): "file" else: "folder"
    let n = rowNode("file-node", b, r, %*{"name": name, "kind": kind,
                                          "selected": f.highlighted(b, r, ground)},
                    @[("name", name)])
    n.unreadable["expanded"] = "a folder's open state is told by its chevron"
    t.add(pane, n)

proc readTerminalOutput(ctx: GuiContext; f: Frame; t: var Tree; b: PaneBox) =
  let rows = ctx.bodyRows(f, b)
  var lines: seq[string]
  for r in rows: lines.add r.text
  t.add(t.root, node("terminal-output", fl(b.left), fl(b.top), fl(b.right - b.left),
                     fl(b.bottom - b.top), %*{"text": lines, "count": lines.len}))

proc zeroForO(s: string): string =
  ## A zero the engine read as a letter O: the UI face's 0 is as round as
  ## its O, and a pane's row has no column grid to tell them apart (the
  ## Video Player's `Frame 0` read `Frame O`). Digits with an O among them
  ## (`1O`) are a number; so is a lone O that ends the row or comes before a
  ## number (`Frame O`, `O / 12`). A lone O between words is a control's
  ## round icon (the Variables row's `Int O B`), and a word with any other
  ## letter (`OK`, `On`) keeps its O.
  var words = s.split(' ')
  for i, w in words.mpairs:
    var core = w
    var tail = ""
    while core.len > 0 and core[^1] in {',', '.', ':', ';', ')'}:
      tail = core[^1] & tail
      core.setLen(core.len - 1)
    if core.len == 0: continue
    let digits = core.countIt(it in Digits)
    let numberNext = i == words.high or words[i + 1].anyIt(it in Digits)
    if core.allIt(it in Digits or it in {'O', 'o'}) and
       ((core == "O" and numberNext) or (digits > 0 and digits < core.len)):
      w = core.multiReplace(("O", "0"), ("o", "0")) & tail
  words.join(" ")

proc readGenericPane(ctx: GuiContext; f: Frame; t: var Tree; b: PaneBox; title: string) =
  let ground = f.bodyGround(b)
  var rows = ctx.bodyRows(f, b)
  for r in rows.mitems: r.text = zeroForO(r.text)
  var lines, tabs: seq[string]
  for r in rows: lines.add r.text
  for tab in b.tabs:
    if tab.label.len > 0: tabs.add(if tab.label.split(" ")[0].isSourceName: tab.label else: tab.label.normLabel)
  let pane = node("pane", fl(b.left), fl(b.top), fl(b.right - b.left), fl(b.bottom - b.top),
                  %*{"title": title, "text": lines, "count": rows.len, "tabs": tabs},
                  @[("title", title)])
  pane.unreadable["hbar"] = "the horizontal scrollbar is not read by this binding"
  t.add(t.root, pane)
  for r in rows:
    t.add(pane, rowNode("row", b, r, %*{"text": r.text, "selected": f.highlighted(b, r, ground)},
                        @[("text", r.text)]))

type Overlay = object
  x0, x1, y0, y1: int
  border: (int, int, int)

proc overlays(f: Frame; boxes: seq[PaneBox]): seq[Overlay] =
  ## What is drawn OVER the grid — a menu, the omnibox's results, a
  ## right-click menu, an event's content, a tooltip: a rectangle with a
  ## one-pixel border of its own colour, which no pane box has (a box meets
  ## the ground directly; the focused box's outline runs along the box's own
  ## edges and is excluded).
  let w = f.image.width
  let h = f.image.height
  var seen: seq[Overlay]
  for y in TopBarH - 4 ..< h - 4:
    var x = 1
    while x < w - 80:
      let c = f.rgb(x, y)
      if near(c, f.rgb(x, y - 1), 3) or near(c, f.rgb(x, y + 1), 3):
        inc x
        continue
      var x1 = x
      while x1 + 1 < w and near(f.rgb(x1 + 1, y), c, 2) and
            not near(f.rgb(x1 + 1, y + 1), c, 3): inc x1
      if x1 - x < 80:
        x = x1 + 1
        continue
      # the left side (below a rounded corner, a few pixels further left):
      # down the border colour
      var lx = -1
      var probe = y + 10
      # the side is looked for a little below the corner, and further down
      # when a highlighted first entry covers it there (a menu's selected row
      # is drawn over its border)
      for py in [y + 10, y + 32, y + 56]:
        if lx >= 0: break
        for dx in -10 .. 10:
          # a side that starts at this edge, not a line running on through it
          # (the focused box's outline)
          if lx < 0 and x + dx >= 0 and py < h and near(f.rgb(x + dx, py), c, 2) and
             not near(f.rgb(x + dx, y - 2), c, 2):
            lx = x + dx
            probe = py
      if lx < 0:
        x = x1 + 1
        continue
      var y1 = probe
      while y1 + 1 < h and near(f.rgb(lx, y1 + 1), c, 2): inc y1
      if y1 - y < 14:
        x = x1 + 1
        continue
      let rx = x1 + (x - lx)
      var inside = false
      for o in seen:
        # (a menu's folder level opening against its right edge is no part
        # of it)
        if x >= o.x0 - 2 and x <= o.x1 - 3 and y >= o.y0 - 2 and y <= o.y1 + 2: inside = true
        # (nor is a pane's field that a menu drawn over it cuts short — the
        # event log's Find event under a right-click menu at its foot: the
        # field's top runs into the menu's side, and the menu's side is all
        # the side it has)
        # (one row tall: a submenu opening against a menu's side is taller)
        if y >= o.y0 and y <= o.y1 + 6 and abs(rx - o.x0) <= 12 and y1 - y < 30:
          inside = true
      var isBox = false
      for b in boxes:
        if (abs(b.left - x) <= 3 and abs(b.right - x1) <= 3) or
           (abs(b.left - lx) <= 3 and abs(b.right - rx) <= 3): isBox = true
        # a pane's edge that something drawn over it cuts short (a menu
        # over the line between two panes): its left side and its top on
        # one of a box's own edges
        if abs(b.left - lx) <= 3 and
           (abs(y - b.top) <= 12 or abs(y - b.stripTop) <= 12 or abs(y - b.bottom) <= 12):
          isBox = true
      # a pane's own bordered field (the search, the watch expression) is
      # one row on the pane's surface; what is drawn over the panes is taller
      # or on the window's ground
      # (a one-entry right-click menu is as short; a field runs across its
      # pane or heads its body)
      var spansBox = false
      for b in boxes:
        if lx >= b.left - 4 and rx <= b.right + 4 and y >= b.top - 4 and y <= b.bottom and
           ((rx - lx) * 10 >= (b.right - b.left) * 8 or y - b.top <= 16): spansBox = true
      # (and a one-row strip wider than any one-entry menu is a field — the
      # event log's Find event — whatever its ground)
      let field = (y1 - y < 40 and not near(f.rgb(lx + 6, y + 4), f.groundOf, 3) and
                   y > TopBarH + 4 and spansBox) or
                  (y1 - y < 30 and rx - lx > 500 and y > TopBarH + 4)
      if not inside and not isBox and not field and not near(c, f.groundOf, 3):
        seen.add Overlay(x0: lx, x1: rx, y0: y, y1: y1, border: c)
      x = x1 + 1
  seen

proc textLuma(f: Frame; r: TextRow): int =
  ## The brightest ink of a row's words: an enabled entry is drawn brighter
  ## than a disabled one.
  for wd in r.words:
    for yy in wd.y ..< wd.y + wd.h:
      for xx in wd.x ..< wd.x + wd.w:
        if xx >= 0 and yy >= 0 and xx < f.image.width and yy < f.image.height:
          result = max(result, f.luma(xx, yy))

proc splitHint(r: TextRow): (string, string) =
  ## An entry's label and the hint drawn after it (a chord, a location),
  ## told apart by the wide gap between them.
  var label, hint = ""
  var lastRight = -1
  proc chordLike(t: string): bool =
    ## a word that starts a hint: a chord (`CTRL+F10`, `Shift+F9`, `F3`) or
    ## a gesture in angle brackets (`<click …>`)
    let u = t.toUpperAscii
    u.startsWith("CTRL+") or u.startsWith("ALT+") or u.startsWith("SHIFT+") or
      u.startsWith("META+") or u.startsWith("CMD+") or t.startsWith("<") or
      (u.len >= 2 and u.len <= 3 and u[0] == 'F' and u[1 .. ^1].allCharsInSet(Digits))
  for wd in r.words:
    if hint.len == 0 and label.len > 0 and (wd.x - lastRight > 24 or chordLike(wd.text)):
      hint = wd.text
    elif hint.len > 0:
      hint.add " " & wd.text
    else:
      if label.len > 0: label.add " "
      label.add wd.text
    lastRight = wd.x + wd.w
  (label, hint)

const OmnibarPlaceholderText = "Navigate to file or run a :command"

proc omniboxField(f: Frame): (int, int, int, int) =
  ## The omnibox's field in the top bar: the widest bordered box there.
  var best = (0, 0, 0, 0)
  for y in 2 ..< TopBarH div 2:
    var x = 1
    while x < f.image.width - 200:
      let c = f.rgb(x, y)
      if near(c, f.rgb(x, y - 1), 3):
        inc x
        continue
      var x1 = x
      while x1 + 1 < f.image.width and near(f.rgb(x1 + 1, y), c, 2): inc x1
      if x1 - x > 200 and x1 - x > best[1] - best[0]:
        var y1 = y
        while y1 + 1 < TopBarH and near(f.rgb(x, y1 + 1), c, 2): inc y1
        if y1 - y >= 14: best = (x, x1, y, y1)
      x = x1 + 1
  best

proc readOverlays(ctx: GuiContext; f: Frame; t: var Tree; boxes: seq[PaneBox]) =
  let w = f.image.width
  let h = f.image.height
  # the omnibox: its field's text (the placeholder is no query), then the
  # results drawn under it
  let (fx0, fx1, fy0, fy1) = f.omniboxField
  var omni: SurfaceNode = nil
  if fx1 > fx0:
    var q = ""
    for r in textRows(ctx.wordsS(f, fx0 + 22, fy0 + 2, fx1 - fx0 - 24, fy1 - fy0 - 3, psm = 7)):
      if q.len > 0: q.add " "
      q.add r.text
    # the caret, a bar between two characters, reads as `|`
    q = q.replace("|", "").strip
    if q.endsWith("]") and q.count('[') == 0: q = q[0 ..< q.len - 1].strip
    if q.replace(" ", "") == OmnibarPlaceholderText.replace(" ", ""): q = ""
    omni = node("omnibox", fl(fx0), fl(fy0), fl(fx1 - fx0), fl(fy1 - fy0), %*{"query": q, "count": 0})
    omni.unreadable["focused"] = "the field draws the same border open or closed"
    t.add(t.root, omni)
  var level = 0
  var dropdownRights: seq[int]
  for o in f.overlays(boxes):
    let rows = textRows(ctx.wordsL(f, o.x0 + 2, o.y0 + 2, o.x1 - o.x0 - 3, o.y1 - o.y0 - 3))
    if rows.len == 0: continue
    let big = (o.x1 - o.x0) * (o.y1 - o.y0) > (w * h) div 6
    if o.y0 <= TopBarH + 6 and omni != nil and o.x0 >= fx0 - 4 and o.x0 <= fx0 + 40:
      omni.props["count"] = %rows.len
      for r in rows:
        let (lbl, detail) = splitHint(r)
        let sel = not near(f.rgb(o.x0 + 4, (r.y0 + r.y1) div 2), f.rgb(o.x1 - 4, o.y1 - 4), 3)
        t.add(omni, node("option", fl(o.x0), fl(r.y0 - 3), fl(o.x1 - o.x0), fl(r.y1 - r.y0 + 6),
                         %*{"label": lbl, "detail": detail, "selected": sel}, @[("label", lbl)]))
    elif (o.y0 <= TopBarH + 6 and o.x0 < w div 3) or
         dropdownRights.anyIt(abs(o.x0 - it) <= 8):
      # the program menu: one dropdown per level, left to right, each
      # folder's level opening against the right edge of the one before
      inc level
      dropdownRights.add o.x1
      let d = node("dropdown", fl(o.x0), fl(o.y0), fl(o.x1 - o.x0), fl(o.y1 - o.y0),
                   %*{"level": level, "count": rows.len}, @[("level", $level)])
      t.add(t.root, d)
      let ground = f.rgb(o.x1 - 3, o.y1 - 3)
      for r in rows:
        var (lbl, hint) = splitHint(r)
        # a folder's arrow after its label (`File >`) is no part of it
        for arrow in [" >", " ›", " »", ">", "›", "»"]:
          if lbl.endsWith(arrow) and lbl.len > arrow.len:
            lbl = lbl[0 ..< lbl.len - arrow.len].strip
            break
        if hint in [">", "›", "»"]: hint = ""
        let sel = not near(f.rgb(o.x0 + 3, (r.y0 + r.y1) div 2), ground, 3)
        let it = node("dropdown-item", fl(o.x0), fl(r.y0 - 3), fl(o.x1 - o.x0), fl(r.y1 - r.y0 + 6),
                      %*{"label": lbl, "shortcut": hint, "selected": sel}, @[("label", lbl)])
        it.unreadable["folder"] = "a folder's arrow is not read by this binding"
        t.add(d, it)
    elif big:
      var lines: seq[string]
      for r in rows[1 .. ^1]: lines.add r.text
      t.add(t.root, node("popup", fl(o.x0), fl(o.y0), fl(o.x1 - o.x0), fl(o.y1 - o.y0),
                         %*{"title": rows[0].text, "text": lines}))
    elif o.x1 - o.x0 < 190:
      # narrower than any right-click menu (`window_clicks.ContextMenuMinPx`,
      # 200 px): an editor's inline widget (a loop's `iteration 3 from 5`),
      # no menu
      discard
    else:
      # a right-click menu: its entries, the enabled ones drawn brighter
      var bright = 0
      for r in rows: bright = max(bright, f.textLuma(r))
      let m = node("context-menu", fl(o.x0), fl(o.y0), fl(o.x1 - o.x0), fl(o.y1 - o.y0),
                   %*{"count": rows.len})
      t.add(t.root, m)
      for r in rows:
        let (label, hint) = splitHint(r)
        let enabled = f.textLuma(r) >= bright - 40
        t.add(m, node("menu-item", fl(o.x0), fl(r.y0 - 3), fl(o.x1 - o.x0), fl(r.y1 - r.y0 + 6),
                      %*{"label": label, "enabled": enabled, "shortcut": hint}, @[("label", label)]))

proc statusMessage(ctx: GuiContext; f: Frame; docks: seq[PaneTab]): string =
  ## The status line's note: the footer's words right of its docked labels
  ## and left of the replay's location.
  let y0 = f.image.height - FooterH
  var left = f.image.width div 5
  for d in docks: left = max(left, d.x1 + 8)
  var right = f.image.width
  let ws = ctx.wordsS(f, 0, y0, f.image.width, FooterH, psm = 11)
  for w in ws:
    let c = w.text.rfind(':')
    if w.text.contains('/') and c > 0: right = min(right, w.x)
  var parts: seq[Word]
  for w in ws:
    if w.x >= left and w.x + w.w <= right: parts.add w
  parts.sort(proc (a, b: Word): int = cmp(a.x, b.x))
  # the test-certificate indicator (`No certificates`, `2 certificates`)
  # stands before the location; it is no note
  var cut = parts.len
  for i, p in parts:
    if p.text.toLowerAscii.startsWith("certificate"):
      cut = max(0, i - 1)
      break
  for p in parts[0 ..< cut]:
    if result.len > 0: result.add " "
    result.add p.text

# --- the top bar's buttons ------------------------------------------------------------------
#
# The bar draws the desktop's controls as marks with no text: a thin
# separator (1 px wide, 16 px high) before each group of 28 px buttons 36 px
# apart, the first 9 px after it (`window_top_bar`). Which button is which is
# not written anywhere on screen, so the binding names them by their place in
# the bar's groups — the desktop's order, as the product declares it
# (`barGroups`): history, the four motion pairs (reverse, forward), run to
# entry, reset, run tests, stop. A group count that is not the full bar's
# (a narrow window drops buttons) names nothing.

const
  BarGroupLabels = [
    @["History back", "History forward"], @["Reverse next", "Next"],
    @["Reverse step in", "Step in"], @["Reverse step out", "Step out"],
    @["Reverse continue", "Continue"], @["Run to entry"], @["Reset operation"],
    @["Record and replay tests in a new window"], @["Stop and return to editing"]]
  BarButtonPx = 28
  BarButtonPitch = 36
  BarSeparatorLead = 9

proc barSeparators(f: Frame; x1: int): seq[int] =
  ## The x of every separator in the bar, left of `x1`: a column lighter than
  ## the bar's ground for 14 or more of its rows, with ground beside it.
  let g = f.rgb(2, 2)
  for x in 2 ..< min(x1, f.image.width - 2):
    var run, best = 0
    for y in 4 ..< TopBarH - 4:
      if not near(f.rgb(x, y), g, 6) and near(f.rgb(x - 2, y), g, 6) and near(f.rgb(x + 2, y), g, 6):
        inc run
        best = max(best, run)
      else: run = 0
    if best >= 14 and best <= 20 and (result.len == 0 or x - result[^1] > 3): result.add x

proc readToolbar(ctx: GuiContext; f: Frame; t: var Tree; omniLeft: int; overlays: seq[Overlay]) =
  var seps = f.barSeparators(if omniLeft > 0: omniLeft else: f.image.width div 2)
  # the menu button's own edges (lit while it is hovered or open) are thin
  # lines too, left of the groups: the groups' separators are the last ones
  if seps.len > BarGroupLabels.len: seps = seps[seps.len - BarGroupLabels.len .. ^1]
  if getEnv("CT_GUI_BINDING_DEBUG").len > 0: stderr.writeLine "bar separators ", seps
  if seps.len != BarGroupLabels.len: return
  let bar = node("toolbar", fl(seps[0]), 0, fl(omniLeft - seps[0]), fl(TopBarH))
  t.add(t.root, bar)
  for gi, labels in BarGroupLabels:
    for k, label in labels:
      let x = seps[gi] + BarSeparatorLead + k * BarButtonPitch
      # an enabled mark is drawn brighter than a disabled one
      var bright = 0
      for yy in 8 ..< TopBarH - 8:
        for xx in x + 4 ..< x + BarButtonPx - 4:
          if xx < f.image.width: bright = max(bright, f.luma(xx, yy))
      # its tooltip: the box drawn just below the bar, under the button
      var tip = ""
      for o in overlays:
        if o.y0 <= TopBarH + 30 and o.x0 <= x + BarButtonPx and o.x1 >= x:
          for r in textRows(ctx.wordsS(f, o.x0 + 2, o.y0 + 2, o.x1 - o.x0 - 3, o.y1 - o.y0 - 3, psm = 7)):
            if tip.len > 0: tip.add " "
            tip.add r.text
      var chord = ""
      let o = tip.rfind('(')
      if o >= 0 and tip.endsWith(")"): chord = tip[o + 1 .. ^2]
      t.add(bar, node("toolbar-button", fl(x), 3, fl(BarButtonPx), fl(BarButtonPx),
                      %*{"label": label, "enabled": bright > 140, "tooltip": tip,
                         "tooltip-chord": chord, "tooltip-shown": tip.len > 0},
                      @[("label", label)]))

proc readPanes(ctx: GuiContext; f: Frame; t: var Tree) =
  ## The boxes' strips (pane tabs), the footer's docked labels, and the
  ## active pane of every box that is not the editor.
  let boxes = ctx.paneBoxes(f)
  let docks = ctx.footerDocks(f)
  t.addPaneTabs(boxes, docks)
  for n in t.kids(t.root):
    if n.role == "status-line": n.props["message"] = %ctx.statusMessage(f, docks)
  for b in boxes:
    var label = b.activeLabel
    if label.len == 0: continue
    if label.toLowerAscii.split(" ")[0].isSourceName:
      # the editor: its own role above; its box is also a pane by its title
      for tab in b.tabs:
        if tab.active: ctx.readGenericPane(f, t, b, tab.label)
      continue
    case label
    of "Call Trace": ctx.readCallTrace(f, t, b)
    of "Event Log": ctx.readEventLog(f, t, b)
    of "Variables": ctx.readVariables(f, t, b)
    of "Files": ctx.readFiles(f, t, b)
    of "Terminal Output": ctx.readTerminalOutput(f, t, b)
    else: discard
    # every box is also a pane by its title, its rows as drawn
    ctx.readGenericPane(f, t, b, label)
  ctx.readOverlays(f, t, boxes)
  ctx.readToolbar(f, t, f.omniboxField[0], f.overlays(boxes))
  # the program menu's root button: the first mark in the top bar, at its
  # left end (an icon; the pack calls it "Menu")
  block menuButton:
    let runs = inkRuns(f, 6, TopBarH - 6, 0, 80)
    if runs.len == 0: break menuButton
    var x0 = runs[0][0]
    var x1 = runs[0][1]
    for r in runs[1 .. ^1]:
      if r[0] - x1 <= 6: x1 = r[1]
    let bar = node("menu-bar", 0, 0, fl(f.image.width), fl(TopBarH))
    t.add(t.root, bar)
    let m = node("menu", fl(x0 - 4), 4, fl(x1 - x0 + 8), fl(TopBarH - 8),
                 %*{"label": "Menu"}, @[("label", "Menu")])
    m.unreadable["open"] = "whether the menu is open is read from its dropdown"
    t.add(bar, m)
  # the editor's gutter marks: a breakpoint is a red dot left of the line's
  # number (the execution pointer, yellow, is read by `pointerRow`)
  for ed in t.kids(t.root):
    if ed.role != "editor": continue
    for ln in t.kids(ed):
      if ln.role != "line": continue
      var red = false
      let left = int(ed.x)
      for y in int(ln.y) ..< int(ln.y + ln.h):
        for x in left ..< left + 70:
          if x >= f.image.width or y < 0 or y >= f.image.height: continue
          let (cr, cg, cb) = f.rgb(x, y)
          if cr > 170 and cg < 110 and cb < 110 and cr - cg > 90: red = true
      ln.props["breakpoint"] = %red
  # where the replay is, from the status line's location (`main.py:1#123`)
  var loc = ""
  for n in t.kids(t.root):
    if n.role == "status-line": loc = n.props{"location"}.getStr
  let hash = loc.rfind('#')
  if hash > 0 and hash + 1 < loc.len and loc[hash + 1 .. ^1].allCharsInSet(Digits):
    let rp = node("replay-position", 0, fl(f.image.height - FooterH), fl(f.image.width), fl(FooterH),
                  %*{"tick": parseInt(loc[hash + 1 .. ^1])})
    rp.unreadable["total"] = "the window does not draw the recording's last tick"
    rp.unreadable["paused"] = "the window draws no paused state"
    t.add(t.root, rp)
  if getEnv("CT_GUI_BINDING_DEBUG").len > 0:
    for b in boxes:
      var ls: seq[string]
      for tab in b.tabs: ls.add tab.label & (if tab.active: "*" else: "")
      stderr.writeLine "box ", b.left, "..", b.right, " x ", b.top, "..", b.bottom, " ", ls.join(" | ")
    for d in docks: stderr.writeLine "dock ", d.label, " ", d.x0, "..", d.x1

proc readFindField(ctx: GuiContext; f: Frame; left, top, right: int): Option[SurfaceNode] =
  # the in-document find, when open: a field over the editor's first row,
  # its query then `n of m`
  var ws = ctx.wordsS(f, left + 8, top + 2, right - left - 16, 30, psm = 7)
  proc counterAt(ws: seq[Word]): int =
    result = -1
    for i in 1 ..< ws.len - 1:
      if ws[i].text == "of" and ws[i - 1].text.allCharsInSet(Digits) and
         ws[i + 1].text.allCharsInSet(Digits): result = i
  var at = counterAt(ws)
  var widget = false     # the field's case toggle, `Aa`
  for wd in ws:
    if wd.text.startsWith("Aa"): widget = true
  var counter = ""
  if getEnv("CT_GUI_BINDING_DEBUG").len > 0:
    var t: seq[string]
    for wd in ws: t.add wd.text & "@" & $wd.x
    stderr.writeLine "find-field words ", $t, " counter-at ", at, " widget ", widget
  if at < 0 and widget:
    # The counter is drawn dim and small: read the field's right part again
    # as ink on paper (its words run together there: `3of12`), and take the
    # query from the first reading, left of where the counter starts. OCR
    # misreads its digits often (`20f11`, `Sof11` for 3 of 11), so it is read
    # at three ink levels and a reading whose two numbers are digits wins;
    # otherwise the counter is reported AS READ (`S of 11`), never with a
    # digit guessed for a letter.
    proc split(joined: string): tuple[a, b: string] =
      # `n of m` run together: an o-like letter (`o`, `0`, `O`) and `f`
      # between two short runs.
      for i in 1 ..< joined.len - 2:
        if joined[i] in {'o', '0', 'O'} and joined[i + 1] == 'f' and
           i <= 4 and joined.len - i - 2 in 1 .. 4:
          return (joined[0 ..< i], joined[i + 2 .. ^1])
    var fallback = ""
    var startX = high(int)
    # The counter ends just left of the `Aa` toggle. Read the run before the
    # toggle, not a fixed span from the box's right edge: one that began at
    # `right - 150` started inside the counter's first digit (the `3` of
    # `3 of 12` at x 565, the span at 570), and every ink reading lost it.
    var inkX = right - 150
    var inkW = 140
    for wd in ws:
      if wd.text.startsWith("Aa"):
        inkX = wd.x - 90
        inkW = 90
        break
    for level in [77, 100, 60]:
      let part = ctx.wordsInk(f, inkX, top + 2, inkW, 30, level = level)
      var joined = ""
      var sx = high(int)
      for wd in part:
        if wd.text.startsWith("Aa"): break
        joined.add wd.text
        sx = min(sx, wd.x)
      if getEnv("CT_GUI_BINDING_DEBUG").len > 0:
        stderr.writeLine "find-field ink right part at ", level, ": ", joined
      let (a, b) = split(joined)
      if a.len == 0: continue
      startX = min(startX, sx)
      if a.allCharsInSet(Digits) and b.allCharsInSet(Digits):
        counter = a & " of " & b
        break
      if fallback.len == 0: fallback = a & " of " & b
    if counter.len == 0:
      # The ink readings can lose the counter's first digit (`of12` for
      # `3 of 12`), which leaves nothing before `of`. The gray reading may
      # still hold the whole counter, run together and misread (`Z0f12`):
      # read it there, as read.
      for wd in ws:
        if wd.text.startsWith("Aa"): break
        let (a, b) = split(wd.text)
        if a.len == 0: continue
        startX = min(startX, wd.x)
        if a.allCharsInSet(Digits) and b.allCharsInSet(Digits):
          counter = a & " of " & b
          break
        if fallback.len == 0: fallback = a & " of " & b
    if counter.len == 0: counter = fallback
    if counter.len > 0:
      var q: seq[Word]
      for wd in ws:
        if wd.x + wd.w < startX - 4: q.add wd
      ws = q
  if counter.len > 0:
    var q = ""
    for wd in ws:
      if q.len > 0: q.add " "
      q.add wd.text
    q = q.strip(leading = false, chars = {'|', ' '})
    return some(node("find-field", fl(left), fl(top), fl(right - left), 30,
                     %*{"query": q, "count": counter}))
  if at >= 0:
    var q = ""
    for wd in ws[0 ..< at - 1]:
      if q.len > 0: q.add " "
      q.add wd.text
    q = q.strip(leading = false, chars = {'|', ' '})
    let fw = node("find-field", fl(left), fl(top), fl(right - left), 30,
                  %*{"query": q, "count": ws[at - 1].text & " of " & ws[at + 1].text})
    return some(fw)
  if widget:
    # The field is open (its `Aa` toggle is drawn) but no reading gave its
    # counter: the field is there, with its query, and its count unread. A
    # wait for the field ran out with the field open, its counter lost to
    # OCR (codetracer-pm issues/2026-11-30-gpui-find-ctrl-f-scenario-reads-
    # no-find-field-while-the-field-is-drawn.md).
    var q = ""
    for wd in ws:
      if wd.x + wd.w >= right - 150 - 4: break
      if q.len > 0: q.add " "
      q.add wd.text
    q = q.strip(leading = false, chars = {'|', ' '})
    let fw = node("find-field", fl(left), fl(top), fl(right - left), 30, %*{"query": q})
    fw.unreadable["count"] = "the field's match counter is drawn dim and small, and no reading of it gave `n of m`"
    result = some(fw)

proc readWelcome(ctx: GuiContext; f: Frame; t: var Tree) =
  ## A new tab's Welcome Screen (`Welcome to CodeTracer`, its recent lists and
  ## its row of start actions), which holds no pane: the pack's `welcome`,
  ## its text line by line and each action by its label.
  let top = TopBarH + 20
  let head = ctx.words(f, 0, top, min(700, f.image.width), 90)
  var heading = ""
  for w in head:
    if heading.len > 0: heading.add " "
    heading.add w.text
  if not heading.contains("Welcome"): return
  let bodyH = f.image.height - FooterH - top
  let ws = ctx.words(f, 0, top, f.image.width, bodyH)
  # the words in lines (a line's words within half a row of its first), each
  # line's words in labels (a label's words within a gap of 24 px)
  var sorted = ws
  sorted.sort(proc (a, b: Word): int = cmp(a.y, b.y))
  var lines: seq[seq[Word]]
  for w in sorted:
    if lines.len > 0 and abs(w.y - lines[^1][0].y) <= 8: lines[^1].add w
    else: lines.add @[w]
  let wel = node("welcome", 0, fl(top), fl(f.image.width), fl(bodyH),
                 %*{"heading": heading.strip, "text": newJArray()})
  wel.unreadable["sections"] = "the screen's parts are told by their frames, which this binding does not read"
  t.add(t.root, wel)
  for line in lines:
    var l = line
    l.sort(proc (a, b: Word): int = cmp(a.x, b.x))
    var labels: seq[tuple[text: string, x0, x1, y0, y1: int]]
    for w in l:
      if labels.len > 0 and w.x - labels[^1].x1 <= 24:
        labels[^1].text.add " " & w.text
        labels[^1].x1 = w.x + w.w
        labels[^1].y1 = max(labels[^1].y1, w.y + w.h)
      else:
        labels.add (w.text, w.x, w.x + w.w, w.y, w.y + w.h)
    var text = ""
    for lb in labels:
      if text.len > 0: text.add "  "
      text.add lb.text
    wel.props["text"].add %text
    # the start actions: the row whose labels include Record new trace
    var actions = false
    for lb in labels:
      if lb.text == "Record new trace": actions = true
    if actions:
      for lb in labels:
        t.add(wel, node("welcome-action", fl(lb.x0 - 6), fl(lb.y0 - 6),
                        fl(lb.x1 - lb.x0 + 12), fl(lb.y1 - lb.y0 + 12),
                        %*{"label": lb.text}, @[("label", lb.text)]))

proc readSurface*(ctx: GuiContext; f: Frame): Tree =
  # a replay names its position (`main.py:1#1`) on the status line; an Edit
  # window names none
  let mode = if ctx.statusLocation(f).contains('#'): "debug" else: "edit"
  result.root = node("window", 0, 0, fl(f.image.width), fl(f.image.height), %*{"mode": mode})
  result.root.visible = true
  result.root.unreadable["title"] = "the window title is not drawn in the window"
  # the pointer is drawn by the X server, not in the window's pixels: its
  # shape is asked of the server (the cursor's image, through XFixes)
  try:
    if ctx.state{"$cursorTheme"}.getStr("").len == 0:
      raise newException(ValueError, "no cursor theme on this machine: the window draws the X server's own cursor")
    let shape = ctx.pointerShape()
    if shape.len > 0: result.root.props["pointer"] = %shape
    else: result.root.unreadable["pointer"] = "the pointer's image is none of the known shapes"
  except CatchableError as e:
    result.root.unreadable["pointer"] = "the pointer's shape could not be read: " & e.msg
  let loc = ctx.statusLocation(f)
  let tabs = ctx.sessionTabs(f)
  # one session draws no tab: the strip still has the one session
  let count = if tabs.len == 0 and loc.len > 0: 1 else: tabs.len
  let strip = node("session-strip", 0, 0, fl(f.image.width), fl(TopBarH),
                   %*{"count": count, "active": ""})
  strip.unreadable["active"] = "which tab is in front is told by its colour, which this binding does not read"
  result.add(result.root, strip)
  for (t, x) in tabs:
    let tab = node("session-tab", fl(x), 0, fl(8 * t.len), fl(TopBarH), %*{"title": t}, @[("title", t)])
    tab.unreadable["active"] = "which tab is in front is told by its colour"
    result.add(strip, tab)
  let box = ctx.findEditor(f)
  if box.isSome:
    let b = box.get
    # the in-document find, when open (the editor's box is found here even
    # when the field over its first row hides it from the boxes' walk)
    let ff = ctx.readFindField(f, b.left, b.top, b.right)
    if ff.isSome: result.add(result.root, ff.get)
    var rows = ctx.editorRows(f, b)
    let left = if rows.len > 0: codeLeft(f, b, rows, rows[0].numbersRight) else: b.left + 110
    if rows.len > 0: ctx.readCode(f, b, rows, left)
    if getEnv("CT_GUI_BINDING_DEBUG").len > 0:
      for r in rows: stderr.writeLine "row ", r.number, " y=", r.y, " h=", r.h, " ", r.text
    var current = pointerRow(f, b, rows)
    var caret = caretRow(f, b, rows)
    if caret == 0 and ctx.running:
      # the caret may be between blinks (the off phase is about half a
      # second): look again over most of a blink period
      for attempt in 0 ..< 4:
        if caret != 0: break
        sleep(150)
        caret = caretRow(ctx.grab(), b, rows)
    let ed = node("editor", fl(b.left), fl(b.top), fl(b.right - b.left), fl(b.bottom - b.top),
                  %*{"file": b.file, "active": true, "focused": caret > 0,
                     "current-line": current, "caret-line": caret,
                     "first-visible": (if rows.len > 0: rows[0].number else: 0),
                     "last-visible": (if rows.len > 0: rows[^1].number else: 0)},
                  @[("file", b.file)])
    ed.focused = caret > 0
    result.add(result.root, ed)
    for r in rows:
      let ln = node("line", fl(b.left), fl(r.y), fl(b.right - b.left), fl(r.h),
                    %*{"number": r.number, "text": r.text, "current": r.number == current,
                       "caret": r.number == caret},
                    @[("number", $r.number)])
      ln.props["codeLeft"] = %left
      result.add(ed, ln)
  result.add(result.root, node("status-line", 0, fl(f.image.height - FooterH), fl(f.image.width),
                               fl(FooterH), %*{"location": loc}))
  ctx.readPanes(f, result)
  if box.isNone: ctx.readWelcome(f, result)

proc roles(): JsonNode =
  %*{
    "window": {"properties": ["mode", "pointer"], "affordances": []},
    "session-strip": {"properties": ["count"], "affordances": []},
    "session-tab": {"properties": ["title"], "affordances": ["click", "context-click"]},
    "welcome": {"properties": ["heading", "text"], "affordances": []},
    "welcome-action": {"properties": ["label"], "affordances": ["click"]},
    "editor": {"properties": ["file", "active", "focused", "current-line", "caret-line",
                              "first-visible", "last-visible"],
               "affordances": ["click", "context-click", "wheel", "focusable", "text-entry"]},
    # `rows` (a soft-wrapped line's display rows) and `menu-item.checked`
    # (View > Word Wrap's checkmark) are not read: a continuation row has no
    # number to anchor it by OCR and a loop control's band is indistinguishable
    # from it by height, and the checkmark is one glyph tesseract misreads. A
    # word-wrap scenario is therefore `unsupported` here; the window's own
    # suites (`test_gpui_word_wrap*.nim`, `test_zgui_word_wrap.nim`) grade it.
    "line": {"properties": ["number", "text", "current", "caret", "breakpoint"],
             "affordances": ["click", "double-click", "context-click"]},
    "status-line": {"properties": ["location", "message"], "affordances": []},
    # --- gpui batch ---
    "pane-tab": {"properties": ["label", "active"],
                 "affordances": ["click", "context-click", "drag-source"]},
    "dock-label": {"properties": ["label"], "affordances": ["click", "context-click"]},
    "call-trace": {"properties": ["count"], "affordances": ["wheel"]},
    "call": {"properties": ["name", "arguments", "current", "depth"],
             "affordances": ["click", "double-click", "context-click"]},
    "event-log": {"properties": ["count", "total"], "affordances": ["wheel"]},
    "event": {"properties": ["text", "kind", "current"],
              "affordances": ["click", "double-click", "context-click"]},
    "variables": {"properties": ["count"], "affordances": ["wheel"]},
    "variable": {"properties": ["name", "type", "value"],
                 "affordances": ["click", "double-click", "context-click"]},
    "filesystem": {"properties": ["count"], "affordances": ["wheel"]},
    "file-node": {"properties": ["name", "kind", "selected"],
                  "affordances": ["click", "double-click", "context-click"]},
    "terminal-output": {"properties": ["text", "count"], "affordances": ["wheel"]},
    "pane": {"properties": ["title", "text", "count", "tabs"],
             "affordances": ["click", "wheel", "context-click"]},
    "row": {"properties": ["text", "selected"],
            "affordances": ["click", "double-click", "context-click"]},
    "replay-position": {"properties": ["tick"], "affordances": []},
    "context-menu": {"properties": ["count"], "affordances": []},
    "menu-item": {"properties": ["label", "enabled", "shortcut"], "affordances": ["click"]},
    "popup": {"properties": ["title", "text"], "affordances": ["click"]},
    "omnibox": {"properties": ["query", "count"], "affordances": ["click"]},
    "option": {"properties": ["label", "detail", "selected"], "affordances": ["click"]},
    "dropdown": {"properties": ["level", "count"], "affordances": []},
    "dropdown-item": {"properties": ["label", "shortcut", "selected"], "affordances": ["click"]},
    "menu-bar": {"properties": [], "affordances": []},
    "menu": {"properties": ["label"], "affordances": ["click"]},
    "find-field": {"properties": ["query", "count"], "affordances": []},
    "toolbar": {"properties": [], "affordances": []},
    "toolbar-button": {"properties": ["label", "enabled", "tooltip", "tooltip-chord",
                                      "tooltip-shown"], "affordances": ["click"]}}

proc ctGuiBinding*(): GuiBinding =
  GuiBinding(
    name: "codetracer-gpui",
    roles: roles(),
    stage: proc (ctx: GuiContext; use: string; args: JsonNode) =
      let s = ctx.stageState()
      s.runStage(use, args)
      if use in ["open-recording", "open-project"]: ctx.launchGpui(s),
    surface: proc (ctx: GuiContext; f: Frame): Tree = ctx.readSurface(f),
    condition: proc (ctx: GuiContext; f: Frame; name: string): Option[bool] =
      case name
      of "replay-idle": some(ctx.statusLocation(f).len > 0)
      of "ready": some(ctx.paneBoxes(f).len > 0)
      else: none(bool),
    resolveChord: proc (ctx: GuiContext; operation: string): Option[string] =
      let s = ctx.stageState()
      let router = routerFor(baseOf(s.launch.keymap),
                             KeyDelivery(frontEnd: feGpui, platform: hostPlatform(),
                                         keyProtocol: kpNative),
                             s.configDir / "keybindings.json")
      let t = ctx.readSurface(ctx.grab())
      var scope = ResolverScope(product: pmDebug, replayLoaded: true)
      for n in t.kids(t.root):
        if n.role == "editor" and n.focused:
          scope.editorFocused = true
          scope.editorReadOnly = true
      router.resolveChord(operation, scope),
    anchor: proc (ctx: GuiContext; n: SurfaceNode; anchor: string): Option[(int, int)] =
      if n.role != "line" and anchor in ["scrubber-start", "scrubber-end"]:
        # a list's scrubber: the track down the body's right edge (its ends
        # a few pixels in, past the thumb's rounding)
        var x = int(n.x + n.w) - 5
        # The track's column, by its thumb: a run 6-16 px wide of one colour
        # off the body's ground, down 20 px or more, in the pane's last 40 px
        # (a list inset in its pane, the VCS pane's, draws it short of the
        # edge, where the press would miss it).
        let fr = ctx.grab()
        let right = int(n.x + n.w) - 2
        let ground = fr.rgb(right - 1, int(n.y) + 8)
        block find:
          for yy in countup(int(n.y) + 8, int(n.y + n.h) - 8, 12):
            var xx = right
            while xx > right - 40:
              let c = fr.rgb(xx, yy)
              if not near(c, ground, 6):
                var x0 = xx
                while x0 > right - 40 and near(fr.rgb(x0 - 1, yy), c, 2): dec x0
                let wid = xx - x0 + 1
                var tall = 0
                while yy + tall < int(n.y + n.h) and near(fr.rgb((x0 + xx) div 2, yy + tall), c, 2):
                  inc tall
                if wid >= 6 and wid <= 16 and tall >= 20:
                  x = (x0 + xx) div 2
                  break find
                xx = x0 - 1
              else: dec xx
        # The track's ends: 4 px in on a list's edge track; a track inset in
        # its pane (the VCS pane's, `ChromePaddingPx`, 12 px, from every
        # side) starts and ends that far in, and a press 4 px in misses it.
        let pad = if x < right - 12: 12 + 4 else: 4
        return some((x, if anchor == "scrubber-start": int(n.y) + pad
                        else: int(n.y + n.h) - pad))
      if n.role != "line":
        # a row of a pane: its text's ends, and a call's toggle before it
        let midY = int(n.y + n.h / 2)
        let x0 = n.props{"$x0"}.getInt(-1)
        let x1 = n.props{"$x1"}.getInt(-1)
        if x0 < 0: return none((int, int))
        case anchor
        of "text-start": return some((x0 + 3, midY))
        of "text-end": return some((max(x0 + 3, x1 - 3), midY))
        of "expander":
          # the toggle's box, by its pixels: OCR reads the expanded box (⊟)
          # as the row's first word but not always the collapsed one (⊞), so
          # the row's text can start at the box or after it. A box is a run
          # of ink 8-16 px wide; the guides beside it are 1 px, a leaf's dot
          # narrower than 8.
          let runs = inkRuns(ctx.grab(), midY - 5, midY + 5, int(n.x) + 2, x0 + 16)
          # Before the text first (the text starts after the box); else
          # the run the text starts with is the box.
          var before, at = -1
          for (a, b) in runs:
            let w = b - a + 1
            if w < 8 or w > 16: continue
            if b < x0 - 2: before = (a + b) div 2
            elif at < 0 and abs(a - x0) <= 3: at = (a + b) div 2
          let box = if before >= 0: before elif at >= 0: at else: x0 + 6
          if getEnv("CT_GUI_BINDING_DEBUG").len > 0:
            stderr.writeLine "anchor expander on ", n.keyText, " x0=", x0, " y=", midY,
              " runs=", runs, " -> ", box
          return some((box, midY))
        of "row-end":
          # the row's last ink, past its text: a button drawn at the row's
          # right end (the Tests headline's ▶), which OCR does not read as a
          # word. The pane's own right edge and scrollbar are left out.
          let runs = inkRuns(ctx.grab(), midY - 5, midY + 5, x0,
                             int(n.x + n.w) - 8)
          if runs.len == 0: return none((int, int))
          let (a, b) = runs[^1]
          return some(((a + b) div 2, midY))
        of "name":
          let nx = n.props{"$name"}.getInt(-1)
          return (if nx >= 0: some((nx, midY)) else: none((int, int)))
        else: return none((int, int))
      let midY = int(n.y + n.h / 2)
      let left = n.props{"codeLeft"}.getInt(int(n.x) + 110)
      # the line's first character: the first ink at or right of column 0
      let f = ctx.grab()
      let runs = inkRuns(f, int(n.y) + int(n.h) div 5, int(n.y + n.h) - int(n.h) div 5,
                         left - 1, int(n.x + n.w) - 4)
      let textLeft = if runs.len > 0: runs[0][0] else: left
      if getEnv("CT_GUI_BINDING_DEBUG").len > 0:
        stderr.writeLine "anchor ", anchor, " on ", n.keyText, " -> ", textLeft + 3, ",", midY,
          " (column 0 at ", left, ")"
      case anchor
      of "gutter": some((int(n.x) + 20, midY))
      of "text-start": some((textLeft + 3, midY))
      of "text-end":
        # the last ink of the line's text (the editor's own right edge excepted)
        var textRight = textLeft
        for r in runs:
          if r[1] < int(n.x + n.w) - 14: textRight = r[1]
        some((max(textLeft + 3, textRight - 3), midY))
      else:
        # `column(c)`: the c-th character, at the code face's advance
        # (Space Mono at 16 px: 9.792 px, measured by the window's own font
        # report)
        if anchor.startsWith("column(") and anchor.endsWith(")"):
          try:
            let c = parseInt(anchor[7 ..< anchor.len - 1])
            some((left + int(float(c - 1) * 9.792 + 4.5), midY))
          except ValueError: none((int, int))
        else: none((int, int)))
