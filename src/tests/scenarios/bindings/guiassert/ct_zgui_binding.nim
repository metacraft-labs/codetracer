## ct_zgui_binding.nim — CodeTracer's GuiAssert binding for the zgui window
## (`codetracer-zgui`, `ct replay --ui=zgui`): the zgui flavour of the
## CodeTracer scenario pack (`../../pack/codetracer.pack.yaml`), for
## DemoVideoScript-GuiAssert.
##
## Like the GPUI binding beside it (`ct_gui_binding.nim`), the window is read
## by VISION and nothing else — GuiAssert's capture of the pixels and its OCR
## engine — and driven by OS-level input on the adapter's private X display
## (zgui's winit platform runs on X11 there). The window cooperates in
## nothing: no element tree, no test channel, no `--facts-out`.
##
## What is read follows zgui's own stylesheet (`src/frontend/zgui/app/
## zgui_leaves.nim`, the vocabulary's and the top bar's), whose measures are
## the window's:
##
## * a pane group (`.ct-tabs`) is a box with a 1 px `#3c3c3c` border, a tab
##   strip on `#252526` at its top, and its body on the editor ground; the
##   tab in front is drawn on the ground. A group is found by its strip, and
##   named by the tab in front.
## * the editor (its tab names the file it shows) is the shared editor's frame
##   (`view_vocabulary/editor_frame_view`, as the desktop draws it): lines
##   `defaultLineHeight` tall, scrolled by the pixel; the line numbers
##   right-aligned in the gutter, then the decorations and folding lanes, then
##   the code. The line numbers are read as a column and checked against each
##   other, because a single OCR'd digit is not trusted on its own: the rows
##   are consecutive, so where line 1's row would start is the place most
##   numbers agree on. The stopped line carries the execution band
##   (`editor-theme/executionLine`) across the code.
## * the call trace is a list (`name #index(arguments) => return`, indented
##   by depth), the event log a table under its `tick # kind output` header,
##   the Variables pane a tree of `name: value` rows — the vocabulary's rows,
##   parsed with the screen oracle's grammar (`pane_grammar`).
## * the caret's line is the one in the current-line box (a border at the
##   row's top and bottom). The caret itself is hidden while the editor does
##   not have the keyboard, as the desktop's is, so its column is not read.
## * the session strip, under the top bar, is a band on `#181818` holding one
##   tab per open recording: a tab on `#2b2b2b`, the one shown on `#3f3f46`
##   (`app/zgui_sessions.nim`).
## * the Low Level Code pane (`app/zgui_low_level.nim`) is a header band —
##   on `#2d2d30`, on `#094771` while the listing has the keyboard — whose
##   lines are its statements (an error, `Originating address: 0x…`, what a
##   step does), over 18 px rows: the execution pointer's `▶` in a 14 px
##   column, a 136 px offset column, then the instruction; a row the
##   debugger's line marks on `#264f78`, a source line's row on `#1e1e1e`.
##
## * Stages: the pack's one implementation (`../../stages/ct_stages.nim`);
##   `open-recording` starts `codetracer-zgui` on the recording.
## * Conditions: `replay-idle` — the editor draws the execution pointer.
## * The binding resolver: `../../resolver/ct_resolver.nim`, the shared keymap
##   router as a native window builds it (zgui receives keys, as GPUI does).
##
## What vision cannot read here is declared unreadable: a scenario that needs
## it is `unsupported` on this flavour, never answered from elsewhere.

import std/[algorithm, exitprocs, json, options, os, strutils, tables]
import demo_video_script_guiassert
import ../../stages/ct_stages
import ../../resolver/ct_resolver
import ../../../../frontend/viewmodel/keymap/[context_keys, keymap_router]
import ../../../../frontend/viewmodel/viewmodels/product_mode
import ../../../../common/key_names
import ../../../visual/screen_oracle/pane_grammar
from ../../../../frontend/view_vocabulary/editor_frame_view import defaultLineHeight,
  LineDecorationsPx, FoldingPx, GutterTextGapPx, ScrollbarPx
from ../../../../frontend/lib/monaco_appearance import DefaultEditorFontSize

proc zguiBinary*(): string =
  ## The zgui front-end: `CODETRACER_ZGUI_BIN` (what `ct replay --ui=zgui`
  ## also honours), else `just build-zgui`'s.
  result = getEnv("CODETRACER_ZGUI_BIN")
  if result.len == 0: result = repo() / "build" / "bin" / "codetracer-zgui"
  if not fileExists(result):
    raise newException(IOError, "the zgui front-end is not built at " & result &
      " (just build-zgui)")

var stageStates = initTable[string, StageState]()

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
  ## The window's size for the stage's `width` × `height`: a size small
  ## enough to be a terminal's is that many cells of 8 × 20 px (the GPUI
  ## binding's rule), so the terminal's 200 × 50 is 1600 × 1000 here too.
  var w = if width > 0: width else: 1600
  var h = if height > 0: height else: 1000
  if w <= MaxCells and h <= MaxCells:
    w *= CellW
    h *= CellH
  (min(w, 2000), min(h, 1500))

proc launchZgui(ctx: GuiContext; s: StageState) =
  if s.launch.recording.len == 0:
    raise newException(ValueError, "the zgui front-end opens recordings only " &
      "(`ct edit --ui=zgui` is refused by name)")
  let (w, h) = windowSize(s.launch.width, s.launch.height)
  var argv = @[zguiBinary(), "--width=" & $w, "--height=" & $h]
  if s.launch.keymap.len > 0: argv.add "--keymap=" & s.launch.keymap
  argv.add s.launch.recording
  for k, v in s.launch.env: ctx.env[k] = v
  ctx.env.del("LD_PRELOAD")
  # zgui draws through wgpu: on a display with no GPU, Mesa's software
  # Vulkan driver from the dev shell's runtime set (as `just test-zgui` does).
  let runtime = getEnv("CODETRACER_GPUI_RUNTIME_LIB_PATH")
  if getEnv("VK_ICD_FILENAMES").len == 0 and runtime.len > 0:
    for d in runtime.split(':'):
      let icd = d.parentDir / "share" / "vulkan" / "icd.d" / "lvp_icd.x86_64.json"
      if d.endsWith("/lib") and fileExists(icd):
        ctx.env["VK_ICD_FILENAMES"] = icd
        ctx.env["ZGUI_BACKENDS"] = "vulkan"
        break
  ctx.env.del("PROMPT_COMMAND")
  let cwd = getCurrentDir()
  setCurrentDir(s.launch.workDir)
  # The window is named after the recording (`<folder> — CodeTracer`).
  try: ctx.startApp(argv, "CodeTracer", 60_000, titleContains = true)
  finally: setCurrentDir(cwd)

# --- pixels -------------------------------------------------------------------------------

type Rgb = (int, int, int)

const
  Ground: Rgb = (40, 40, 40)         ## the editor ground, a pane body's and the tab in front
  StripGround: Rgb = (37, 37, 38)    ## `.ct-tabstrip`, `.ct-dock-strip`
  Border: Rgb = (60, 60, 60)         ## `.ct-tabs`' border
  PointerInk: Rgb = (255, 204, 0)    ## `.ct-ptr`'s `▶`
  RowPx = defaultLineHeight(DefaultEditorFontSize, mac = defined(macosx))
    ## the shared editor's line height
  GutterScanPx = 120                 ## the gutter's width, and then some: the numbers are read in it
  ExecutionBand: Rgb = (64, 64, 64)  ## `editor-theme/executionLine`, dark (`.on`)
  FocusInk: Rgb = (0, 120, 212)      ## `.ct-tab-focused`'s bar
  SessionsGround: Rgb = (24, 24, 24) ## `.ct-sessions`
  SessionTabGround: Rgb = (43, 43, 43)      ## `.ct-session-tab`
  SessionActiveGround: Rgb = (63, 63, 70)   ## `.ct-session-tab-active`
  LowHeaderGround: Rgb = (45, 45, 48)       ## `.ct-ll-header`
  LowHeaderFocused: Rgb = (9, 71, 113)      ## `.ct-ll-header-focused`
  LowActiveGround: Rgb = (38, 79, 120)      ## `.ct-ll-active`
  LowSourceGround: Rgb = (30, 30, 30)       ## `.ct-ll-source`
  LowRowPx = 18                             ## `LowLevelRowPx`
  LowPointerPx = 14                         ## `.ct-ll-ptr`
  LowOffsetPx = 136                         ## `.ct-ll-offset`

proc rgb(f: Frame; x, y: int): Rgb =
  let i = (y * f.image.width + x) * 3
  (ord(f.image.pixels[i]), ord(f.image.pixels[i + 1]), ord(f.image.pixels[i + 2]))

proc near(a, b: Rgb; tol = 3): bool =
  abs(a[0] - b[0]) <= tol and abs(a[1] - b[1]) <= tol and abs(a[2] - b[2]) <= tol

proc fl(i: int): float = float(i)

proc textImage(f: Frame; x, y, w, h: int; scale = 2): GrayImage =
  ## The region as the OCR engine reads best: gray, inverted (the window's
  ## text is light on dark), scaled up and smoothed.
  let x0 = clamp(x, 0, f.image.width - 1)
  let y0 = clamp(y, 0, f.image.height - 1)
  let ww = max(1, min(w, f.image.width - x0))
  let hh = max(1, min(h, f.image.height - y0))
  result = newImage(GrayImage, ww * scale, hh * scale)
  for yy in 0 ..< hh * scale:
    for xx in 0 ..< ww * scale:
      let l = f.luma(x0 + xx div scale, y0 + yy div scale)
      result.pixels[yy * ww * scale + xx] = char(255 - l)
  result = smooth(result, 1)

proc words(ctx: GuiContext; f: Frame; x, y, w, h: int; psm = 6): seq[Word] =
  ## The words in a region, in frame pixels.
  const scale = 2
  for wd in ctx.recognize(textImage(f, x, y, w, h, scale), psm):
    var m = wd
    m.x = x + wd.x div scale
    m.y = y + wd.y div scale
    m.w = wd.w div scale
    m.h = wd.h div scale
    if m.text.strip.len > 0: result.add m

type TextRow = object
  y0, y1, x0, x1: int
  text: string
  words: seq[Word]

proc textRows(ws: seq[Word]): seq[TextRow] =
  ## Words grouped into the rows they are drawn on.
  var ws = ws
  ws.sort(proc (a, b: Word): int = cmp(a.y + a.h div 2, b.y + b.h div 2))
  for wd in ws:
    let cy = wd.y + wd.h div 2
    # a box the engine drew over two rows (it joins a word to the one
    # above it now and then: `kind` over `stdout`) is held to a row's
    # height, so it does not pull the next row into this one
    if result.len > 0 and abs(cy - (result[^1].y0 + result[^1].y1) div 2) <= max(6, min(wd.h, 20) * 6 div 10):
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

# --- the window's parts ------------------------------------------------------------------

type
  Tab = object
    label: string
    x0, x1: int
    active: bool
    focused: bool
      ## the pane holding the keyboard: its tab carries an accent bar on top

  Group = object
    ## One `.ct-tabs` box: its strip's rows, its body, its tabs.
    left, right: int           ## inside the border
    stripTop, stripBottom: int
    bodyBottom: int
    tabs: seq[Tab]

proc stripRuns(f: Frame; y: int): seq[(int, int)] =
  ## The runs of the strip's colour on row `y`, 24 px or longer.
  var x = 0
  let w = f.image.width
  while x < w:
    if near(f.rgb(x, y), StripGround, 1):
      var e = x
      while e + 1 < w and near(f.rgb(e + 1, y), StripGround, 1): inc e
      if e - x + 1 >= 24: result.add (x, e)
      x = e + 1
    else: inc x

proc groups(ctx: GuiContext; f: Frame): seq[Group] =
  ## The pane groups: each found by a band of strip-coloured rows 20-34 px
  ## tall that starts under a border row, widened to the borders either side.
  let h = f.image.height
  var y = 1
  var seen: seq[(int, int, int)]      # (top, left, right) of strips found
  while y < h - 18:
    for (a, b) in f.stripRuns(y):
      # the strip's top row: the row above is a border (or the top bar's edge)
      if not near(f.rgb((a + b) div 2, y - 1), Border, 4): continue
      var dup = false
      for (t, l, r) in seen:
        if t == y and a >= l and b <= r: dup = true
      if dup: continue
      var bottom = y
      let mid = (a + b) div 2
      while bottom + 1 < h and near(f.rgb(mid, bottom + 1), StripGround, 1): inc bottom
      let tall = bottom - y + 1
      if tall < 18 or tall > 36: continue
      # widen to the group's borders: the tab in front is drawn on the
      # ground, so the strip's colour does not run the whole width
      var left = a
      while left > 0 and not near(f.rgb(left - 1, y + 2), Border, 4): dec left
      var right = b
      while right + 1 < f.image.width and not near(f.rgb(right + 1, y + 2), Border, 4): inc right
      var bodyBottom = bottom + 1
      while bodyBottom + 1 < h and not near(f.rgb(left + 2, bodyBottom + 1), Border, 4) and
            not near(f.rgb(left + 2, bodyBottom + 1), StripGround, 1):
        inc bodyBottom
      seen.add (y, left, right)
      var g = Group(left: left, right: right, stripTop: y, stripBottom: bottom,
                    bodyBottom: bodyBottom)
      # the tabs: the strip's words, a gap wider than a space between two
      # labels; the one in front is the one drawn on the ground
      var ws = ctx.words(f, left, y, right - left + 1, tall, psm = 7)
      ws.sort(proc (p, q: Word): int = cmp(p.x, q.x))
      for wd in ws:
        if g.tabs.len > 0 and wd.x - g.tabs[^1].x1 <= 10:
          g.tabs[^1].label.add " " & wd.text
          g.tabs[^1].x1 = wd.x + wd.w
        else:
          g.tabs.add Tab(label: wd.text, x0: wd.x, x1: wd.x + wd.w)
      # the tab in front is on the ground (40, 40, 40), the others on the
      # strip (37, 37, 38): three levels apart, so told apart exactly
      for t in g.tabs.mitems:
        t.active = near(f.rgb(max(left, t.x0 - 4), y + tall div 2), Ground, 0)
        var accent = 0
        for x in t.x0 .. t.x1:
          if near(f.rgb(x, y), FocusInk, 12): inc accent
        t.focused = t.active and accent * 2 >= t.x1 - t.x0
      result.add g
    inc y

proc focusedGroup(g: Group): bool =
  for t in g.tabs:
    if t.active and t.focused: return true
  false

proc activeTab(g: Group): string =
  for t in g.tabs:
    if t.active: return t.label
  ""

proc labelIs(label, want: string): bool =
  ## A tab's label as OCR read it against a pane's name: the engine joins
  ## the words of a short label now and then (`EventLog`).
  label.toLowerAscii.replace(" ", "") == want.toLowerAscii.replace(" ", "")

proc isSourceName(t: string): bool =
  let dot = t.rfind('.')
  dot > 0 and dot < t.len - 1 and t[dot + 1 .. ^1].allCharsInSet(Letters) and
    t[dot + 1 .. ^1].len <= 5 and not t.contains(' ')

proc rowNode(role: string; g: Group; r: TextRow; props: JsonNode;
             keys: seq[(string, string)]): SurfaceNode =
  result = node(role, fl(g.left), fl(r.y0 - 3), fl(g.right - g.left), fl(r.y1 - r.y0 + 6), props, keys)
  result.props["$x0"] = %r.x0
  result.props["$x1"] = %r.x1

proc bodyRows(ctx: GuiContext; f: Frame; g: Group; top = -1): seq[TextRow] =
  ## The body's text, row by row; a row the body's bottom edge cuts through
  ## (its glyphs under 12 px tall) is not read.
  let t = if top >= 0: top else: g.stripBottom + 1
  for r in textRows(ctx.words(f, g.left + 2, t, g.right - g.left - 4, g.bodyBottom - t)):
    if r.y1 - r.y0 >= 12 or r.y1 < g.bodyBottom - 4: result.add r

proc highlighted(f: Frame; g: Group; r: TextRow): bool =
  ## A row drawn on a ground of its own (the selected or current row).
  let cy = (r.y0 + r.y1) div 2
  let c = f.rgb(g.left + 8, cy)
  not near(c, Ground, 2) and not near(c, Border, 2)

# --- the editor ------------------------------------------------------------------------------

proc readEditor(ctx: GuiContext; f: Frame; t: var Tree; g: Group) =
  ## The editor, as the shared editor's frame draws it (`editor_frame_view`):
  ## `RowPx` lines, scrolled to any pixel, the line numbers right-aligned in
  ## the gutter and the code after the decorations and folding lanes.
  let file = g.activeTab
  let top = g.stripBottom + 1
  let height = g.bodyBottom - top + 1
  # The line numbers, as one column: the integers right-aligned in the
  # gutter. A row is placed by the number it carries (the frame scrolls by
  # the pixel, so the rows need not start at the body's top): every number
  # votes for where line 0 would be, and the place most numbers agree on wins.
  var numbers: seq[(int, int, int)]   # (number, centre y, right edge)
  for wd in ctx.words(f, g.left + 2, top, GutterScanPx, height):
    var n = 0
    try: n = parseInt(wd.text.strip(chars = {'|', '.', ',', ' ', ':'}))
    except ValueError: continue
    if n > 0: numbers.add (n, wd.y + wd.h div 2, wd.x + wd.w)
  var rights = initCountTable[int]()
  for (_, _, r) in numbers: rights.inc(r div 4)
  let numbersRight = if rights.len > 0: rights.largest.key * 4 + 3 else: g.left + GutterScanPx
  var starts: seq[int]     # where each number puts line 1's row top
  for (n, cy, r) in numbers:
    if abs(r - numbersRight) <= 8: starts.add cy - RowPx div 2 - (n - 1) * RowPx
  var origin = 0           # the top of line 1's row, in frame pixels
  var first = 0
  var best = 0
  for s in starts:
    var agree = 0
    for o in starts:
      if abs(o - s) <= 3: inc agree
    if agree > best:
      best = agree
      origin = s
  if best > 0:
    # The first line whose row starts in the body (an OCR'd number's centre
    # is good to a pixel or two either way).
    let above = top - 3 - origin
    first = if above <= 0: 1 else: (above + RowPx - 1) div RowPx + 1
  # The code, read once as a block and given to the rows by height. It
  # starts after the number column's lanes; its left edge is the leftmost
  # word a row starts at column 1 with, else the lanes' width past the
  # numbers.
  let codeFrom = numbersRight + LineDecorationsPx
  let code = textRows(ctx.words(f, codeFrom, top, g.right - codeFrom, height))
  var codeLeft = numbersRight + LineDecorationsPx + FoldingPx + GutterTextGapPx
  for r in code:
    if r.x0 >= codeFrom and r.x0 < codeLeft: codeLeft = r.x0
  # Where a row's own ground is read: the right of the code area, clear of
  # the scrollbar, where a line's text seldom reaches.
  let sampleFrom = max(codeLeft + 8, g.right - ScrollbarPx - 70)
  let sampleTo = g.right - ScrollbarPx - 8
  var current = 0
  var caret = 0
  var lines: seq[(int, int, string, int, int)]   # (number, y, text, x0, x1)
  if first > 0:
    var n = first
    while origin + (n - 1) * RowPx + RowPx <= g.bodyBottom + 1:
      let y = origin + (n - 1) * RowPx
      # The stopped line: the execution band across the code area.
      var band, samples = 0
      for x in sampleFrom ..< sampleTo:
        inc samples
        if near(f.rgb(x, y + RowPx div 2), ExecutionBand, 2): inc band
      if samples > 0 and band * 4 >= samples: current = n
      # The caret's line: the current-line box, a border at the row's top and
      # bottom drawn on whatever ground the row has. While the window does not
      # have the keyboard the caret itself is hidden, as the desktop's is.
      # The row's ground: the colour most of its middle is drawn on (a
      # glyph's pixel is not the ground).
      var grounds = initCountTable[Rgb]()
      for x in sampleFrom ..< sampleTo: grounds.inc(f.rgb(x, y + RowPx div 2))
      let ground = if grounds.len > 0: grounds.largest.key else: Ground
      # A border is a two-pixel line of one colour that is neither the row's
      # ground nor what lies just outside it.
      proc edge(x, a, outside: int): bool =
        let c = f.rgb(x, a)
        not near(c, ground, 2) and near(c, f.rgb(x, a + 1), 1) and
          not near(c, f.rgb(x, outside), 2)
      var boxed = 0
      for x in sampleFrom ..< sampleTo:
        for dy in -2 .. 2:
          let a = y + dy
          let b = a + RowPx - 2
          if a - 1 < top or b + 2 >= f.image.height: continue
          if edge(x, a, a - 1) and edge(x, b, b + 2) and near(f.rgb(x, a), f.rgb(x, b), 2):
            inc boxed
            break
      if caret == 0 and samples > 0 and boxed * 2 >= samples: caret = n
      var text = ""
      var x0, x1 = codeLeft
      for r in code:
        let cy = (r.y0 + r.y1) div 2
        if cy >= y and cy < y + RowPx:
          text = r.text
          x0 = r.x0
          x1 = r.x1
      lines.add (n, y, text, x0, x1)
      inc n
  let ed = node("editor", fl(g.left), fl(top), fl(g.right - g.left), fl(g.bodyBottom - top),
                %*{"file": file, "active": true, "current-line": current,
                   "caret-line": caret, "focused": g.focusedGroup,
                   "first-visible": (if lines.len > 0: lines[0][0] else: 0),
                   "last-visible": (if lines.len > 0: lines[^1][0] else: 0)},
                @[("file", file)])
  ed.focused = g.focusedGroup
  t.add(t.root, ed)
  for (n, y, text, x0, x1) in lines:
    let ln = node("line", fl(g.left), fl(y), fl(g.right - g.left), fl(RowPx),
                  %*{"number": n, "text": text, "current": n == current,
                     "caret": n == caret},
                  @[("number", $n)])
    ln.props["$codeLeft"] = %codeLeft
    ln.props["$x0"] = %x0
    ln.props["$x1"] = %x1
    t.add(ed, ln)

# --- the panes -------------------------------------------------------------------------------

proc readCallTrace(ctx: GuiContext; f: Frame; t: var Tree; g: Group) =
  let pane = node("call-trace", fl(g.left), fl(g.stripBottom + 1), fl(g.right - g.left),
                  fl(g.bodyBottom - g.stripBottom), %*{"count": 0})
  pane.props["focused"] = %g.focusedGroup
  t.add(t.root, pane)
  var indents: seq[int]
  var calls: seq[(TextRow, string, string)]
  for r in ctx.bodyRows(f, g):
    # `callee #i(arguments) => return`: the callee stands before ` #i`
    let hashAt = r.text.find(" #")
    var name = ""
    if hashAt > 0: name = r.text[0 ..< hashAt].strip
    else:
      let (ok, parsed) = parseCallRow(r.text)
      if not ok: continue
      name = parsed
    if name.len == 0: continue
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
    let n = rowNode("call", g, r, %*{"name": name, "arguments": args,
                                     "current": f.highlighted(g, r), "depth": depth},
                    @[("name", name), ("arguments", args)])
    n.unreadable["selected"] = "the selected call and the current call are drawn alike"
    n.unreadable["expanded"] = "the zgui call trace draws no disclosure glyph"
    t.add(pane, n)
  pane.props["count"] = %calls.len

proc readEventLog(ctx: GuiContext; f: Frame; t: var Tree; g: Group) =
  ## The table under its `tick # kind output` header: each row's output is
  ## the text under `output`, read by column.
  let pane = node("event-log", fl(g.left), fl(g.stripBottom + 1), fl(g.right - g.left),
                  fl(g.bodyBottom - g.stripBottom), %*{"count": 0})
  pane.props["focused"] = %g.focusedGroup
  pane.unreadable["total"] = "the zgui event log draws no footer"
  t.add(t.root, pane)
  let rows = ctx.bodyRows(f, g)
  if getEnv("CT_ZGUI_BINDING_DEBUG").len > 0:
    # the rows as read, for a reader of a failed run
    for r in rows:
      stderr.writeLine "event-log row y", r.y0, "-", r.y1, ": ", r.text
  var outputX, tickX, headerBottom = -1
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
    if outputX < 0 or (r.y0 + r.y1) div 2 <= headerBottom: continue
    var output = ""
    var tick = -1
    var kind = ""
    for wd in r.words:
      if wd.x >= outputX - 6:
        if output.len > 0: output.add " "
        output.add wd.text
      elif abs(wd.x - tickX) <= 24 and tick < 0:
        try: tick = parseInt(wd.text.strip(chars = {'|', '.', ',', ' '}))
        except ValueError: discard
      elif wd.text in EventChannels: kind = wd.text
    if output.len == 0: continue
    let e = rowNode("event", g, r, %*{"text": output, "kind": kind, "tick": tick,
                                      "current": f.highlighted(g, r)},
                    @[("text", output)])
    e.unreadable["future"] = "a future row is not drawn apart in the zgui event log"
    t.add(pane, e)
    inc n
  pane.props["count"] = %n

proc readVariables(ctx: GuiContext; f: Frame; t: var Tree; g: Group) =
  let pane = node("variables", fl(g.left), fl(g.stripBottom + 1), fl(g.right - g.left),
                  fl(g.bodyBottom - g.stripBottom), %*{"count": 0})
  pane.props["focused"] = %g.focusedGroup
  t.add(t.root, pane)
  var n = 0
  for r in ctx.bodyRows(f, g):
    let (ok, name, value, typ) = splitVariableRow(r.text)
    if not ok: continue
    let v = rowNode("variable", g, r, %*{"name": name, "value": value, "type": typ},
                    @[("name", name)])
    v.unreadable["expanded"] = "an expanded value is told by its disclosure glyph"
    t.add(pane, v)
    inc n
  pane.props["count"] = %n

# --- the session strip ----------------------------------------------------------------------

proc readSessions(ctx: GuiContext; f: Frame; t: var Tree) =
  ## The strip under the top bar: its band found by its ground down the
  ## window's left edge, its tabs as the runs of a tab's ground across a row
  ## near their top, above their text.
  var top = -1
  for y in 0 ..< min(f.image.height - 1, 120):
    if near(f.rgb(2, y), SessionsGround, 2):
      var bottom = y
      while bottom + 1 < f.image.height and near(f.rgb(2, bottom + 1), SessionsGround, 2):
        inc bottom
      if bottom - y + 1 >= 20:
        top = y
        break
  if top < 0:
    let strip = node("session-strip", 0, 0, fl(f.image.width), 0, %*{"count": 0, "active": ""})
    strip.unreadable["count"] = "no session strip is drawn in the window"
    t.add(t.root, strip)
    return
  let probe = top + 4    # inside a tab, above its text
  var tabs: seq[(int, int, bool)]
  var x = 0
  while x < f.image.width:
    let c = f.rgb(x, probe)
    let active = near(c, SessionActiveGround, 2)
    if active or near(c, SessionTabGround, 2):
      var e = x
      while e + 1 < f.image.width and near(f.rgb(e + 1, probe), c, 2): inc e
      if e - x + 1 >= 16: tabs.add (x, e, active)
      x = e + 1
    else: inc x
  var activeTitle = ""
  var kids: seq[SurfaceNode]
  for (a, b, active) in tabs:
    var title = ""
    for wd in ctx.words(f, a, top + 2, b - a + 1, 22, psm = 7):
      if title.len > 0: title.add " "
      title.add wd.text
    if active: activeTitle = title
    let tab = node("session-tab", fl(a), fl(top + 3), fl(b - a + 1), 20,
                   %*{"title": title, "active": active}, @[("title", title)])
    tab.props["$x0"] = %(a + 6)
    tab.props["$x1"] = %(b - 6)
    kids.add tab
  let strip = node("session-strip", 0, fl(top), fl(f.image.width), 26,
                   %*{"count": tabs.len, "active": activeTitle})
  t.add(t.root, strip)
  for k in kids: t.add(strip, k)

# --- the Low Level Code pane --------------------------------------------------------------------

proc normalisedAddress(line: string): string =
  ## The header's load address as OCR read it, its hex digits' look-alikes
  ## (`O` for `0` and the like) read back as the digits they must be.
  const Prefix = "Originating address:"
  let at = line.find(':')
  if at < 0: return line
  var hex = line[at + 1 .. ^1].strip.replace(" ", "")
  if hex.len >= 2 and hex[0] in {'O', 'o', 'Q', 'D'}: hex[0] = '0'
  var digits = ""
  for i, ch in hex:
    if i == 1 and ch in {'x', 'X'}: digits.add 'x'
    elif i < 2: digits.add ch
    else:
      digits.add(case ch
        of 'O', 'o', 'Q', 'D': '0'
        of 'l', 'I', 'i', '|': '1'
        of 'S', 's': '5'
        of 'Z', 'z': '2'
        of 'G': '6'
        else: ch)
  Prefix & " " & digits

proc readLowLevel(ctx: GuiContext; f: Frame; t: var Tree; g: Group) =
  let top = g.stripBottom + 1
  let probeX = g.left + 3
  # the header band, on one of its two grounds
  let headerColour = f.rgb(probeX, top + 2)
  let focused = near(headerColour, LowHeaderFocused, 3)
  var headerBottom = top
  if focused or near(headerColour, LowHeaderGround, 3):
    while headerBottom + 1 < g.bodyBottom and near(f.rgb(probeX, headerBottom + 1), headerColour, 3):
      inc headerBottom
  var stepping, address, error = ""
  for r in textRows(ctx.words(f, g.left + 2, top, g.right - g.left - 4, headerBottom - top + 1)):
    let low = r.text.toLowerAscii
    if low.startsWith("steps by"): stepping = r.text.strip
    elif low.startsWith("originating"): address = normalisedAddress(r.text)
    elif "kept in step" in low or "syncing is off" in low: discard
    elif error.len == 0: error = r.text.strip
  let pane = node("low-level-code", fl(g.left), fl(top), fl(g.right - g.left),
                  fl(g.bodyBottom - top),
                  %*{"count": 0, "stepping": stepping, "address": address,
                     "focused": focused, "error": error, "pointer": ""})
  pane.props["$headerX"] = %((g.left + g.right) div 2)
  pane.props["$headerY"] = %((top + headerBottom) div 2)
  pane.unreadable["sync"] = "the zgui listing draws no source-sync control"
  pane.unreadable["pointer-index"] = "a row's place in the whole listing is not drawn"
  t.add(t.root, pane)
  # the rows: read as one block, given to the 18 px rows by height
  let rowsTop = headerBottom + 1
  let rowCount = max(0, (g.bodyBottom - rowsTop) div LowRowPx)
  let textLeft = g.left + LowPointerPx + LowOffsetPx
  let words = ctx.words(f, g.left + LowPointerPx, rowsTop, g.right - g.left - LowPointerPx - 2,
                        rowCount * LowRowPx)
  var count = 0
  for i in 0 ..< rowCount:
    let y = rowsTop + i * LowRowPx
    if y + LowRowPx > g.bodyBottom: break
    let ground = f.rgb(g.right - 4, y + LowRowPx div 2)
    let source = near(ground, LowSourceGround, 2)
    let active = near(ground, LowActiveGround, 3)
    var ink = 0
    for x in g.left + 1 ..< g.left + LowPointerPx:
      for yy in y + 4 ..< y + 14:
        if near(f.rgb(x, yy), PointerInk, 40): inc ink
    var offset, text = ""
    var x0, x1 = -1
    for wd in words:
      let cy = wd.y + wd.h div 2
      if cy < y or cy >= y + LowRowPx: continue
      if wd.x < textLeft - 4:
        if offset.len > 0: offset.add " "
        offset.add wd.text
      else:
        if text.len > 0: text.add " "
        text.add wd.text
        if x0 < 0: x0 = wd.x
        x1 = wd.x + wd.w
    if offset.len == 0 and text.len == 0: continue
    if source:
      var number = 0
      try: number = parseInt(offset.strip)
      except ValueError: discard
      let sl = node("source-line", fl(g.left), fl(y), fl(g.right - g.left), fl(LowRowPx),
                    %*{"number": number, "active": false}, @[("number", $number)])
      sl.unreadable["active"] = "a source line's row is drawn alike, marked or not"
      t.add(pane, sl)
      continue
    let sp = text.find(' ')
    let name = if sp < 0: text else: text[0 ..< sp]
    let args = if sp < 0: "" else: text[sp + 1 .. ^1].strip
    let n = node("instruction", fl(g.left), fl(y), fl(g.right - g.left), fl(LowRowPx),
                 %*{"offset": offset, "name": name, "args": args, "active": active,
                    "executing": ink >= 6},
                 @[("offset", offset)])
    n.props["$x0"] = %(if x0 >= 0: x0 else: textLeft)
    n.props["$x1"] = %(if x1 >= 0: x1 else: textLeft + 6)
    n.unreadable["source"] = "the zgui listing draws no source column"
    n.unreadable["focused"] = "the listing's cursor is not drawn apart"
    if ink >= 6:
      pane.props["pointer"] = %offset
      pane.props["$pointerY"] = %(y + LowRowPx div 2)
    t.add(pane, n)
    inc count
  pane.props["count"] = %count

proc readSurface*(ctx: GuiContext; f: Frame): Tree =
  result.root = node("window", 0, 0, fl(f.image.width), fl(f.image.height), %*{"mode": "debug"})
  result.root.visible = true
  result.root.unreadable["title"] = "the window title is not drawn in the window"
  ctx.readSessions(f, result)
  for g in ctx.groups(f):
    for tab in g.tabs:
      result.add(result.root, node("pane-tab", fl(tab.x0), fl(g.stripTop), fl(tab.x1 - tab.x0),
                                   fl(g.stripBottom - g.stripTop + 1),
                                   %*{"label": tab.label, "active": tab.active},
                                   @[("label", tab.label)]))
    let label = g.activeTab
    if label.isSourceName: ctx.readEditor(f, result, g)
    elif label.labelIs("Call Trace"): ctx.readCallTrace(f, result, g)
    elif label.labelIs("Event Log"): ctx.readEventLog(f, result, g)
    elif label.labelIs("Variables"): ctx.readVariables(f, result, g)
    elif label.labelIs("Low Level Code"): ctx.readLowLevel(f, result, g)

proc roles(): JsonNode =
  %*{
    "window": {"properties": ["mode"], "affordances": []},
    "pane-tab": {"properties": ["label", "active"], "affordances": ["click"]},
    "editor": {"properties": ["file", "active", "focused", "current-line", "caret-line", "first-visible",
                             "last-visible"],
               "affordances": ["click", "wheel"]},
    # `rows` (a soft-wrapped line's display rows) and `menu-item.checked`
    # (View > Word Wrap's checkmark) are not read: a continuation row has no
    # number to anchor it by OCR and a loop control's band is indistinguishable
    # from it by height, and the checkmark is one glyph tesseract misreads. A
    # word-wrap scenario is therefore `unsupported` here; the window's own
    # suites (`test_gpui_word_wrap*.nim`, `test_zgui_word_wrap.nim`) grade it.
    "line": {"properties": ["number", "text", "current", "caret"], "affordances": ["click"]},
    "call-trace": {"properties": ["count", "focused"], "affordances": []},
    "call": {"properties": ["name", "arguments", "current", "depth"], "affordances": ["click"]},
    "event-log": {"properties": ["count", "focused"], "affordances": []},
    "event": {"properties": ["text", "kind", "current"], "affordances": ["click"]},
    "variables": {"properties": ["count", "focused"], "affordances": []},
    "variable": {"properties": ["name", "type", "value"], "affordances": []},
    "session-strip": {"properties": ["count", "active"], "affordances": []},
    "session-tab": {"properties": ["title", "active"], "affordances": ["click"]},
    "low-level-code": {"properties": ["count", "stepping", "address", "focused", "pointer",
                                      "error"],
                       "affordances": ["click", "focusable"]},
    "instruction": {"properties": ["offset", "name", "args", "active", "executing"],
                    "affordances": ["click"]},
    "source-line": {"properties": ["number"], "affordances": []}}

proc ctZguiBinding*(): GuiBinding =
  GuiBinding(
    name: "codetracer-zgui",
    roles: roles(),
    stage: proc (ctx: GuiContext; use: string; args: JsonNode) =
      let s = ctx.stageState()
      s.runStage(use, args)
      if use == "open-recording": ctx.launchZgui(s),
    surface: proc (ctx: GuiContext; f: Frame): Tree = ctx.readSurface(f),
    condition: proc (ctx: GuiContext; f: Frame; name: string): Option[bool] =
      case name
      of "replay-idle":
        # the editor draws the execution pointer
        let t = ctx.readSurface(f)
        var stopped = false
        for n in t.kids(t.root):
          if n.role == "editor" and n.props{"current-line"}.getInt(0) > 0: stopped = true
        some(stopped)
      else: none(bool),
    resolveChord: proc (ctx: GuiContext; operation: string): Option[string] =
      let s = ctx.stageState()
      let router = routerFor(baseOf(s.launch.keymap),
                             KeyDelivery(frontEnd: feGpui, platform: hostPlatform(),
                                         keyProtocol: kpNative),
                             s.configDir / "keybindings.json")
      # the scope the window reads keys in: the editor's own when its tab
      # carries the focus mark, the listing's when its header does
      var scope = ResolverScope(product: pmDebug, replayLoaded: true)
      let t = ctx.readSurface(ctx.grab())
      for n in t.kids(t.root):
        if n.role == "editor" and n.focused:
          scope.editorFocused = true
          scope.editorReadOnly = true
        elif n.role == "low-level-code" and n.props{"focused"}.getBool:
          scope.focusedPane = "lowLevelCode"
      router.resolveChord(operation, scope),
    anchor: proc (ctx: GuiContext; n: SurfaceNode; anchor: string): Option[(int, int)] =
      if n.role == "low-level-code":
        case anchor
        of "header":
          return some((n.props{"$headerX"}.getInt, n.props{"$headerY"}.getInt))
        of "pointer":
          let y = n.props{"$pointerY"}.getInt(-1)
          if y < 0: return none((int, int))
          return some((int(n.x) + 200, y))
        else: return none((int, int))
      let midY = int(n.y + n.h / 2)
      let x0 = n.props{"$x0"}.getInt(-1)
      let x1 = n.props{"$x1"}.getInt(-1)
      if x0 < 0: return none((int, int))
      case anchor
      of "text-start", "name": some((x0 + 3, midY))
      of "text-end": some((max(x0 + 3, x1 - 3), midY))
      else: none((int, int)))
