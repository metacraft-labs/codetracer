## test_plat51b_pty.nim — PLAT-51 part B (deliverables 8-11), Tier 2: the
## shipped `codetracer-tui` in a real PTY (TermAssert + libvterm), a real
## `replay-server` behind it, driven by the bytes a terminal sends.
##
##   * 9, THE FOCUS HIGHLIGHT (Native-Front-End-Parity.md §2): the focused
##     pane's ACTIVE TAB on a ground of its own (`srTabActiveFocused`, a tint
##     of the unfocused active tab's; since 2026-11-30 the strip's ground and
##     other tabs are an unfocused strip's; the ring's side lines stay
##     ui/border/secondary), on ONE strip, moving with Tab; `:set focus-highlight off` removes it and the
##     choice is REMEMBERED across a restart (`tui-preferences` beside the
##     remembered layout); `--focus-highlight=on|off` on the command line;
##   * 11, LIVE REFLOW (Layout-ViewModel §4.3a): a divider held mid-drag has
##     already moved — the panes are re-laid-out, read back from the cells
##     before the release; the remembered layout is not written until the
##     release; one `:undo-layout` restores; with `--live-resize=off` the
##     arrangement stays and a guide is drawn, and `Esc` cancels;
##   * 10, GOLDENLAYOUT'S DROP ZONES (Layout-ViewModel §4.2.2): with no
##     SGR-pixel answer a report is decided at its cell's CENTRE; when the
##     terminal answers DECRQM 1016 (and `CSI 16 t`) the reports are PIXELS
##     and a pixel on the other side of a GoldenLayout boundary from its
##     cell's centre is decided where it is; the outer 50 px band splits the
##     whole layout;
##   * 8, THE WELCOME SCREEN OF A NEW TAB (Multi-Window-Tab-Management.md
##     rule 3): the "+" opens it; "Record new trace" runs a REAL `ct record`
##     of a Python program and the recording opens in that tab; "Open folder"
##     turns the tab into an editing session on the folder.
##
## The terminal's answers in the 1016 case are bytes WRITTEN TO THE CHILD'S
## INPUT — what a terminal that supports SGR-pixel reporting sends back to the
## probe (`\e[?1016;2$y`, `\e[6;40;20t`, the DA1 sentinel). libvterm answers
## none of them, so without them the probe runs to its timeout, which is the
## other case. That is the terminal's side of the conversation, not a stand-in
## for the product: every decision is the shipped binary's.
##
## No mocks: the real binary, real recordings, a real engine, a real `ct
## record`, a real pty.

import std/[monotimes, os, sets, strutils, times, unicode, unittest]

import term_assert
import nim_libvterm

import ../fixtures/fixture_provider
import ./lifecycle_support
import ../../app/theme/colour_math
import ../../app/theme/roles
import ../../../styles/generated/design_tokens

const EditorTabText = " calc/main.py "
  ## The lone editor's tab: the file's folder and name since 2026-10-17
  ## (`product_mode.editorTabLabel`, as the desktop's tab), not the name alone.

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 43

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 200
  Rows = 50
  StatusRow = Rows - 1
  PixelW = 20
  PixelH = 40
    ## The cell the 1016 case's terminal reports (`CSI 6 ; 40 ; 20 t`).

type Snapshot = seq[seq[Cell]]

var spawned = 0

proc freshDir(tag: string): string =
  inc spawned
  result = getTempDir() / ("plat51b-pty-" & tag & "-" & $getCurrentProcessId() &
                           "-" & $spawned)
  removeDir(result)
  createDir(result)


proc ctUnderTest(): string =
  ## The ONE `ct` the "Record new trace" case may run: `CT_BIN` when the
  ## environment names one, else this checkout's debug build. It is resolved
  ## once and pinned into the child's `CT_BIN`, so the binary the case checks
  ## is the binary the terminal front-end runs — never another `ct` that
  ## `native_host.findCtBinary` would fall through to (`PATH`, or one beside
  ## the engine) when this one is missing.
  let named = getEnv("CT_BIN", "")
  if named.len > 0: named
  else: lifecycle_support.repoRoot() / "src" / "build-debug-repro" / "bin" / "ct"

proc builder(args: seq[string]; layoutDir: string;
             subject = ""): TuiTestBuilder =
  let target =
    if subject.len > 0: subject
    else:
      let resolved = resolveFixture("calc")
      doAssert resolved.outcome == foRecorded
      resolved.tracePath
  result = newTuiTest(tuiBinary(), @["--theme=dark"] & args & @[target])
    .width(Cols).height(Rows).transcript()
    .envRemove("TERM_PROGRAM", "NO_COLOR", "LC_ALL", "LC_CTYPE", "TMUX", "STY",
               "NERD_FONT", "NERDFONT", "COLORFGBG")
    .envSet("TERM", "xterm-256color").envSet("LANG", "en_US.UTF-8")
    .envSet("COLORTERM", "truecolor")
    .envSet("XDG_STATE_HOME", layoutDir / "xdg")
    .envSet("CODETRACER_HOME", layoutDir / "ct-home")
    .envSet("CODETRACER_TUI_LAYOUT_DIR", layoutDir)
  let ct = ctUnderTest()
  if fileExists(ct):
    result = result.envSet("CT_BIN", ct)
  else:
    result = result.envRemove("CT_BIN")

proc open(args: seq[string]; layoutDir: string): TuiTestSession =
  result = builder(args, layoutDir).spawn()
  settleOnDebugger(result, Cols, Rows)

proc snap(sess: var TuiTestSession): Snapshot =
  discard sess.drainOutput(80)
  for r in 0 ..< Rows:
    var row: seq[Cell] = @[]
    for c in 0 ..< Cols:
      row.add sess.cellAt(r, c)
    result.add row

proc text(s: Snapshot; r: int): string =
  for c in s[r]:
    result.add(if int(c.rune) == 0: " " else: $c.rune)

proc cellFind(line, needle: string; start = 0): int =
  let at = line.find(needle, start)
  if at < 0: -1 else: line[0 ..< at].runeLen

proc status(sess: var TuiTestSession): string =
  discard sess.drainOutput(40)
  sess.regionText(StatusRow, 0, Cols, 1).split('\n')[0]

proc findRow(s: Snapshot; needle: string): (int, int) =
  for r in 0 ..< Rows:
    let c = s.text(r).cellFind(needle)
    if c >= 0:
      return (r, c)
  (-1, -1)

proc waitFor(sess: var TuiTestSession; needle: string; timeoutMs = 20000):
    (int, int) =
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while getMonoTime() < deadline:
    let at = sess.snap().findRow(needle)
    if at[0] >= 0:
      return at
    sleep(40)
  raise newException(AssertionFailedError, "never showed '" & needle & "'")

proc waitStatus(sess: var TuiTestSession; needle: string;
                timeoutMs = 20000): string =
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while getMonoTime() < deadline:
    result = sess.status()
    if result.contains(needle):
      return
    sleep(30)
  raise newException(AssertionFailedError,
    "status never said '" & needle & "': " & result)

proc snapWhen(sess: var TuiTestSession; settled: proc(s: Snapshot): bool;
              timeoutMs = 15000): Snapshot =
  ## THE BARRIER FOR A REPORT'S EFFECT: the first frame for which `settled`
  ## holds, or the last frame read when the deadline passes (the check after
  ## it then fails on what the terminal showed). A fixed sleep before the read
  ## raced the product's next frame on a loaded host: the plat51 harness's
  ## control run read a mid-drag divider, a guide and two drop decisions
  ## before they were drawn.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  result = sess.snap()
  while getMonoTime() < deadline and not settled(result):
    sleep(40)
    result = sess.snap()

proc decisionOf(status: string): string

proc decisionWhen(sess: var TuiTestSession; want: string;
                  timeoutMs = 15000): string =
  ## The drop decision the status line names once it is `want`, or the last
  ## one it named when the deadline passes.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  result = sess.status().decisionOf()
  while getMonoTime() < deadline and result != want:
    sleep(40)
    result = sess.status().decisionOf()

proc report(sess: var TuiTestSession; code, x, y: int; release = false) =
  ## An SGR report at 1-based `(x, y)` — cells, or pixels under 1016.
  sess.send("\x1b[<" & $code & ";" & $x & ";" & $y &
            (if release: "m" else: "M"))

proc cellReport(sess: var TuiTestSession; code, row, col: int;
                release = false) =
  sess.report(code, col + 1, row + 1, release)

proc click(sess: var TuiTestSession; row, col: int) =
  sess.cellReport(0, row, col)
  sess.cellReport(0, row, col, release = true)

proc quit(sess: var TuiTestSession) =
  sess.send(":quit\r")
  discard sess.waitExit(initDuration(seconds = 15))
  sess.terminate()
  sess.close()

proc bgHex(c: Cell): string =
  if c.bg.kind == ckRgb: hexOf((c.bg.r.int, c.bg.g.int, c.bg.b.int)) else: ""

let focusHex = DesignTokenHex[dtColorsUiBorderSecondary][dmDark]
  ## The RING's colour: the focused pane's side lines.
let groundHex = DesignTokenHex[RoleSpecs[srTabActiveFocused].bg][dmDark]
  ## The focused pane's ACTIVE TAB'S ground — the only cells of a strip that
  ## change with the focus (the user, 2026-11-30); a tint of the unfocused
  ## active tab's (ui/surface/primary/tertiary-hover).

proc focusCells(s: Snapshot): seq[(int, int)] =
  ## Every body cell on the focused active tab's ground.
  for r in 1 ..< StatusRow:
    for c in 0 ..< Cols:
      if s[r][c].bgHex == groundHex:
        result.add (r, c)

proc fgHex(c: Cell): string =
  if c.fg.kind == ckRgb: hexOf((c.fg.r.int, c.fg.g.int, c.fg.b.int)) else: ""

let stripHex = DesignTokenHex[dtColorsUiSurfacePrimaryDefault][dmDark]

proc edgeProblems(s: Snapshot; cells: seq[(int, int)];
                  checkedLeft, checkedRight, bodyRows: var int): seq[string] =
  ## The focused pane's strip and its two edges, read off the terminal's
  ## cells. `cells` is its active tab; the strip runs from the divider left
  ## of it to the divider right of it. Since 2026-11-30 only the active tab
  ## shows the focus, so:
  ##   * every other cell of the focused strip is on the UNFOCUSED strip's
  ##     ground (`srTabBar`) — the strip itself does not change;
  ##   * both dividers on the strip row are ordinary strip-row dividers — the
  ##     strip colour on the strip ground (PLAT-50's rule) — so no ground
  ##     leaks past the pane (the user, 2026-10-09);
  ##   * on the pane's body rows both side lines are the focus colour and
  ##     neither cell is on the focused tab's ground.
  if cells.len == 0:
    return @["no focused tab"]
  let row = cells[0][0]
  var cmin = Cols
  var cmax = -1
  for (_, c) in cells:
    cmin = min(cmin, c)
    cmax = max(cmax, c)
  var left = cmin - 1
  while left >= 0 and $s[row][left].rune != "▏": dec left
  var right = cmax + 1
  while right < Cols and $s[row][right].rune != "▏": inc right
  let where = "strip row " & $row & " cols " & $(left + 1) & ".." &
              $(right - 1) & ": "
  for c in left + 1 ..< right:
    if c >= cmin and c <= cmax: continue
    if s[row][c].bgHex != stripHex:
      result.add where & "col " & $c & " is not on the unfocused strip's " &
        "ground: " & s[row][c].bgHex
  for col in [left, right]:
    if col < 0 or col >= Cols: continue
    if col == left: inc checkedLeft else: inc checkedRight
    let c = s[row][col]
    if c.bgHex != stripHex or c.fgHex != stripHex:
      result.add where & "the divider at col " & $col & " is not an " &
        "ordinary strip divider: " & c.fgHex & " on " & c.bgHex
  for r in row + 1 ..< StatusRow:
    var any = false
    for col in [left, right]:
      if col >= 0 and col < Cols and $s[r][col].rune == "▏" and
         s[r][col].fgHex == focusHex:
        any = true
        inc bodyRows
        if s[r][col].bgHex == groundHex:
          result.add "body row " & $r & " col " & $col & " is on the focus ground"
    if not any: break

proc rowsOf(cells: seq[(int, int)]): HashSet[int] =
  result.init()
  for (r, _) in cells:
    result.incl r

proc dividerCols(s: Snapshot; row: int): seq[int] =
  for c in 0 ..< Cols:
    if $s[row][c].rune == "▏":
      result.add c

suite "PLAT-51 part B on a real terminal: the focus highlight":

  test "one strip on the focus colour, moving with Tab; :set off is remembered; the flag":
    let dir = freshDir("focus")
    var sess = open(@[], dir)
    let first = sess.snap().focusCells()
    checkpoint("focus cells at start: " & $first.len & " rows " &
               $first.rowsOf())
    # ONE strip row, a strip's worth of cells.
    ck first.len >= 6 and first.rowsOf().len == 1
    # F6 (the CUA base's next pane, PLAT-68) moves the focus, and the strip
    # with it.
    sess.send("\e[17~")
    var moved: seq[(int, int)] = @[]
    let deadline = getMonoTime() + initDuration(seconds = 10)
    while getMonoTime() < deadline:
      moved = sess.snap().focusCells()
      if moved != first and moved.len > 0: break
      sleep(50)
    ck moved.len >= 3 and moved != first and moved.rowsOf().len == 1
    # Off at runtime: no cell on the focus colour.
    sess.send(":set focus-highlight off\r")
    discard sess.waitStatus("focus-highlight")
    ck sess.snapWhen(proc(s: Snapshot): bool = s.focusCells().len == 0)
      .focusCells().len == 0
    sess.quit()
    # REMEMBERED: the preference beside the remembered layout, and a restart
    # reads it.
    let prefs = dir / "tui-preferences"
    ck fileExists(prefs) and readFile(prefs).contains("focus-highlight=off")
    var again = open(@[], dir)
    ck again.snap().focusCells().len == 0
    again.quit()
    # The command line overrides the remembered choice, for that run.
    var forced = open(@["--focus-highlight=on"], dir)
    ck forced.snap().focusCells().len >= 6
    forced.quit()
    var fresh = open(@["--focus-highlight=off"], freshDir("focus-flag"))
    ck fresh.snap().focusCells().len == 0
    fresh.quit()

  test "the focused pane's edges: its ground stops at its own cells; the lines are the dividers'":
    # The user, 2026-10-09: the focus ground leaked into the first cell of
    # the pane on the right, and the divider line was drawn in its own
    # ground. Every pane focused in turn (Tab), at a size where the shared
    # default puts panes side by side.
    var sess = open(@[], freshDir("edges"))
    var seen: seq[seq[(int, int)]] = @[]
    var problems: seq[string] = @[]
    var checkedLeft, checkedRight, bodyRows = 0
    for step in 0 ..< 8:
      # THE EDGES ARE READ OFF A SETTLED FRAME: the new focus ground, and the
      # same ground on a second read 150 ms later. A frame read while the
      # terminal is still drawing the move (the old pane's ground half
      # cleared, the dividers not yet repainted) reported an edge problem
      # under load that no settled screen has.
      var cells: seq[(int, int)] = @[]
      var settled: Snapshot
      let deadline = getMonoTime() + initDuration(seconds = 10)
      while getMonoTime() < deadline:
        cells = sess.snap().focusCells()
        if cells.len > 0 and cells notin seen:
          sleep(150)
          settled = sess.snap()
          if settled.focusCells() == cells: break
        sleep(50)
      if cells.len > 0 and cells notin seen:
        if settled.len == 0: settled = sess.snap()
        seen.add cells
        problems.add settled.edgeProblems(cells, checkedLeft,
                                          checkedRight, bodyRows)
      sess.send("\e[17~")              # F6, the next pane
    sess.quit()
    checkpoint("focus positions " & $seen.len & ", left edges " &
               $checkedLeft & ", right edges " & $checkedRight &
               ", body-row line cells " & $bodyRows)
    for p in problems: checkpoint(p)
    ck seen.len >= 4
    ck checkedLeft >= 1
    ck checkedRight >= 1
    ck bodyRows >= 2
    ck problems.len == 0

suite "PLAT-51 part B on a real terminal: live reflow while a divider is dragged":

  test "mid-drag the panes are re-laid-out; the release writes; one undo restores":
    let dir = freshDir("live")
    var sess = open(@[], dir)
    let row = 10
    let s0 = sess.snap()
    let divs = s0.dividerCols(row)
    ck divs.len >= 2
    let d = divs[0]
    let srcAt = s0.text(1).cellFind(EditorTabText)
    sess.cellReport(0, row, d)
    for dc in [2, 4, 6, 8]:
      sess.cellReport(32, row, d + dc)
    let mid = sess.snapWhen(proc(s: Snapshot): bool =
      let cols = s.dividerCols(row)
      d notin cols and (d + 8 in cols or d + 7 in cols or d + 9 in cols) and
      s.text(1).cellFind(EditorTabText) > srcAt)
    let midDivs = mid.dividerCols(row)
    checkpoint("dividers before " & $divs & ", mid-drag " & $midDivs)
    # THE DIVIDER HAS MOVED BEFORE THE RELEASE, and the pane right of it
    # was laid out again: its tab label moved with it.
    ck d notin midDivs and (d + 8 in midDivs or d + 7 in midDivs or
                            d + 9 in midDivs)
    ck mid.text(1).cellFind(EditorTabText) > srcAt
    # The committed layout has not been written yet.
    ck not fileExists(dir / "tui-layout.json")
    sess.cellReport(0, row, d + 8, release = true)
    let deadline = getMonoTime() + initDuration(seconds = 10)
    while getMonoTime() < deadline and not fileExists(dir / "tui-layout.json"):
      sleep(50)
    ck fileExists(dir / "tui-layout.json")
    ck sess.snap().dividerCols(row) == midDivs
    # One undo: the divider is back.
    sess.send(":undo-layout\r")
    discard sess.waitStatus("layout undone")
    ck sess.snapWhen(proc(s: Snapshot): bool = s.dividerCols(row) == divs)
      .dividerCols(row) == divs
    sess.quit()

  test "with --live-resize=off a guide is drawn and nothing moves; Esc cancels":
    var sess = open(@["--live-resize=off"], freshDir("guide"))
    let row = 10
    let initial = sess.snap()
    let (filesRow, filesCol) = initial.findRow(" Files ")
    let (vcsRow, vcsCol) = initial.findRow(" VCS ")
    ck filesRow >= 0 and vcsRow >= 0
    # Isolate guide cancellation from initial keyboard-focus chrome by
    # selecting the visible Files tab before taking the comparison frame.
    sess.click(filesRow, filesCol + 2)
    var s0 = sess.snap()
    let focusDeadline = getMonoTime() + initDuration(seconds = 20)
    while getMonoTime() < focusDeadline:
      if s0[filesRow][filesCol + 1].bgHex == groundHex:
        break
      sleep(30)
      s0 = sess.snap()
    ck vcsRow >= 0 and s0[filesRow][filesCol + 1].bgHex == groundHex
    let divs = s0.dividerCols(row)
    let d = divs[0]
    sess.cellReport(0, row, d)
    for dc in [2, 4, 6, 8]:
      sess.cellReport(32, row, d + dc)
    # The guide: the edge the release would make, drawn down the body near
    # the pointer's column (the glyph `binding.ResizeGuideGlyph`).
    proc guideRowsOf(m: Snapshot): int =
      for r in 2 ..< StatusRow - 1:
        var drawn = false
        for c in d + 6 .. d + 10:
          if $m[r][c].rune != $s0[r][c].rune or m[r][c].bgHex != s0[r][c].bgHex:
            drawn = true
        if drawn: inc result
    let mid = sess.snapWhen(proc(s: Snapshot): bool = s.guideRowsOf() >= 10)
    ck mid.dividerCols(row) == divs
    let guideRows = mid.guideRowsOf()
    checkpoint("guide rows: " & $guideRows)
    ck guideRows >= 10
    sess.send("\x1b")
    discard sess.waitStatus("cancelled")
    proc changedOf(m: Snapshot): int =
      for r in 1 ..< StatusRow:
        for c in 0 ..< Cols:
          if m[r][c].bgHex != s0[r][c].bgHex: inc result
    let changed = sess.snapWhen(proc(s: Snapshot): bool = s.changedOf() == 0)
      .changedOf()
    ck changed == 0
    sess.quit()

# ---------------------------------------------------------------------------
# Drop zones: cells and pixels
# ---------------------------------------------------------------------------

type Box = object
  left, right, top, bottom: int      ## cells, inclusive

proc decisionOf(status: string): string =
  for d in ["splitBefore(editor, row", "splitAfter(editor, row",
            "splitBefore(editor, column", "splitAfter(editor, column",
            "intoStack(editor", "splitRoot(right)"]:
    if status.contains("would " & d): return d
  ""

proc segmentIn(b: Box; x, y: float): string =
  ## GoldenLayout's body segments with the smaller middle, RESTATED in cell
  ## units over the editor's content (its box below its strip). Used only to
  ## CHOOSE a sample where a pixel and its cell's centre disagree; the
  ## verdict is the binary's status line.
  let x1 = float(b.left)
  let w = float(b.right - b.left + 1)
  let y1 = float(b.top + 1)
  let h = float(b.bottom - b.top)
  let fx = (x - x1) / w
  let fy = (y - y1) / h
  if fx <= 0 or fx >= 1 or fy <= 0 or fy >= 1: return ""
  if fx < 0.25: return "splitBefore(editor, row"
  if fx > 1/3 and fx < 2/3 and fy > 1/3 and fy < 2/3: return "intoStack(editor"
  if fx > 0.75: return "splitAfter(editor, row"
  # GoldenLayout's tests are strict: on a boundary no segment matches.
  if fx > 0.25 and fx < 0.75 and fy < 0.5: return "splitBefore(editor, column"
  if fx > 0.25 and fx < 0.75 and fy > 0.5: return "splitAfter(editor, column"
  ""

proc editorBox(s: Snapshot): Box =
  ## The Source pane's BOX, read off the screen: its tab on the strip row,
  ## the dividers either side of it on a body row (its own divider column is
  ## a splitter, in no stack's area); the whole body tall.
  let at = s.text(1).cellFind(EditorTabText)
  let divs = s.dividerCols(10)
  var left = 0
  var right = Cols - 1
  for dv in divs:
    if dv < at: left = dv + 1
    elif right == Cols - 1: right = dv - 1
  Box(left: left, right: right, top: 1, bottom: StatusRow - 1)

proc discriminating(b: Box): tuple[row, col, px, py: int; atPixel,
                                   atCentre: string] =
  ## A cell of the editor and a pixel in it whose GoldenLayout decisions
  ## differ — searched along every row and every column of the box, across
  ## both axes' boundaries (a box whose sides divide evenly puts some
  ## boundaries on cell edges, where a pixel and a centre cannot disagree).
  for row in b.top + 1 .. b.bottom:
    for col in b.left .. b.right:
      let centre = segmentIn(b, float(col) + 0.5, float(row) + 0.5)
      if centre.len == 0: continue
      for j in 0 ..< PixelH:
        for i in 0 ..< PixelW:
          let px = col * PixelW + i
          let py = row * PixelH + j
          let atPx = segmentIn(b, float(px) / PixelW, float(py) / PixelH)
          if atPx.len > 0 and atPx != centre:
            return (row, col, px, py, atPx, centre)
  (-1, -1, -1, -1, "", "")

suite "PLAT-51 part B on a real terminal: GoldenLayout's decisions, cells and pixels":

  test "without 1016 a report is its cell's centre; with 1016 it is its pixel":
    # The cell-mode terminal first: the decision at the chosen cell is the
    # one its CENTRE gets.
    var cells = open(@[], freshDir("cells"))
    let s0 = cells.snap()
    let box = s0.editorBox()
    let pick = discriminating(box)
    let row = pick.row
    checkpoint("editor box " & $box & "; pick " & $pick)
    ck pick.col >= 0
    let (vr, vc) = s0.findRow(" Variables ")
    ck vr > 0
    cells.cellReport(0, vr, vc + 2)
    cells.cellReport(32, vr, vc + 6)
    discard cells.waitStatus("would ")
    cells.cellReport(32, row, pick.col)
    let atCell = cells.decisionWhen(pick.atCentre)
    checkpoint("cell report: " & cells.status())
    ck atCell == pick.atCentre
    cells.send("\x1b")
    cells.quit()

    # The SGR-pixel terminal: it answers the probe — DECRQM 1016 "reset",
    # the cell size, and the DA1 sentinel — and from then on reports pixels.
    # Answered once the question is ON THE WIRE: bytes typed before the
    # product put the terminal in raw mode are discarded by that switch, as
    # they would be from any terminal.
    var px = builder(@[], freshDir("pixels"))
      .envSet("CT_TUI_PROBE_TIMEOUT_MS", "4000").spawn()
    let asked = getMonoTime() + initDuration(seconds = 20)
    while getMonoTime() < asked and
          not px.transcriptBytes().contains("\x1b[?1016$p"):
      discard px.drainOutput(20)
    px.send("\x1b[?1016;2$y\x1b[6;" & $PixelH & ";" & $PixelW & "t" &
            "\x1b[?62;22c")
    settleOnDebugger(px, Cols, Rows)
    let sent = px.transcriptBytes()
    checkpoint("probe asked 1016: " & $sent.contains("\x1b[?1016$p") &
               ", cell size: " & $sent.contains("\x1b[16t") &
               ", switched 1016 on: " & $sent.contains("\x1b[?1016h"))
    # THE PRODUCT SWITCHED SGR-PIXEL REPORTING ON, having been answered.
    ck sent.contains("\x1b[?1016h")
    let p0 = px.snap()
    let pbox = p0.editorBox()
    ck pbox == box
    let (pr, pc) = p0.findRow(" Variables ")
    proc centreOf(r, c: int): (int, int) =
      (c * PixelW + PixelW div 2 + 1, r * PixelH + PixelH div 2 + 1)
    let (sx, sy) = centreOf(pr, pc + 2)
    px.report(0, sx, sy)
    px.report(32, sx + 4 * PixelW, sy)
    discard px.waitStatus("would ")
    let y = row * PixelH + PixelH div 2 + 1
    # The pixel: decided where it is.
    px.report(32, pick.px + 1, pick.py + 1)
    let atPixel = px.decisionWhen(pick.atPixel)
    checkpoint("pixel report: " & px.status())
    ck atPixel == pick.atPixel
    # The same cell's centre, as a pixel: the cell report's decision.
    px.report(32, pick.col * PixelW + PixelW div 2 + 1, y)
    ck px.decisionWhen(pick.atCentre) == pick.atCentre
    # GoldenLayout's 50 px ground band along the right edge: the whole
    # layout splits there.
    px.report(32, Cols * PixelW - 10, y)
    let band = px.decisionWhen("splitRoot(right)")
    checkpoint("right band: " & px.status())
    ck band == "splitRoot(right)"
    px.send("\x1b")
    px.quit()

# ---------------------------------------------------------------------------
# The Welcome Screen
# ---------------------------------------------------------------------------

suite "PLAT-51 part B on a real terminal: a new tab's Welcome Screen":

  test "Record new trace runs a real ct record and opens the recording in the tab":
    let ct = ctUnderTest()
    checkpoint("ct under test: " & ct)
    if not fileExists(ct):
      checkpoint("prerequisite missing: " & ct &
                 " (just build-once, or CT_BIN); the terminal is not run " &
                 "against any other ct")
    ck fileExists(ct)
    if fileExists(ct):
      let dir = freshDir("record")
      let work = dir / "program"
      createDir(work)
      let program = work / "greeter.py"
      writeFile(program, "def greet(name):\n    return 'hello ' + name\n\n" &
                         "print(greet('plat51'))\n")
      var sess = open(@[], dir)
      let plus = sess.snap().text(0).cellFind(" + ")
      ck plus > 0
      sess.click(0, plus + 1)
      discard sess.waitFor("Welcome to CodeTracer")
      let (rr, rc) = sess.waitFor(" Record new trace ")
      sess.click(rr, rc + 2)
      discard sess.waitFor("Program to record")
      sess.send(program)
      sess.send("\r")
      # The recording runs in the background; when it is done it opens HERE.
      discard sess.waitFor("greet #", timeoutMs = 240000)
      let top = sess.snap().text(0)
      checkpoint("top bar: " & top)
      ck top.contains("greeter")
      ck not sess.snap().text(2).contains("Welcome to CodeTracer")
      # Recorded under the product's state root.
      var recorded = 0
      if dirExists(dir / "recordings"):
        for kind, path in walkDir(dir / "recordings"):
          if kind == pcDir and path.extractFilename.startsWith("greeter-"):
            inc recorded
      ck recorded == 1
      sess.quit()

  test "Open folder turns the tab into an editing session on that folder":
    let dir = freshDir("folder")
    let project = dir / "plat51proj"
    createDir(project)
    writeFile(project / "main.py", "answer = 42\nprint(answer)\n")
    var sess = open(@[], dir)
    let plus = sess.snap().text(0).cellFind(" + ")
    sess.click(0, plus + 1)
    discard sess.waitFor("Welcome to CodeTracer")
    let (fr, fc) = sess.waitFor(" Open folder ")
    sess.click(fr, fc + 2)
    discard sess.waitFor("Folder to open")
    sess.send(project)
    sess.send("\r")
    discard sess.waitFor("plat51proj", timeoutMs = 30000)
    let (mr, _) = sess.waitFor("main.py", timeoutMs = 30000)
    ck mr > 0
    ck sess.snap().text(0).contains("plat51proj")
    ck sess.snap().findRow("Welcome to CodeTracer")[0] < 0
    sess.quit()

suite "M74 (#841) on a real terminal: the File menu reaches the welcome flow":

  test "Alt+F, New Trace Tab shows a welcome tab; its Open local trace opens the fixture":
    # codetracer#841: File › New Trace Tab was greyed out. Here it is chosen
    # with the bytes a terminal sends — `Alt+F` (`ESC f`, CUA-Keymap.md §3.8's
    # File mnemonic under the default CUA base), `Down` to the item, `Enter`
    # — and the welcome tab it opens is used end to end: its "Open local
    # trace" form opens the recording, through the shipped host, in the tab.
    let calc = resolveFixture("calc")
    require calc.outcome == foRecorded
    let dir = freshDir("file-menu")
    var sess = open(@[], dir)
    let name = calc.tracePath.strip(chars = {'/'}).extractFilename
    # A session tab is drawn as its title and its close control (`" calc-… ×
    # "`), and only once there are several sessions: one recording shows its
    # name in the header alone.
    let tab = name & " ×"
    checkpoint("top bar before: " & sess.snap().text(0))
    ck sess.snap().text(0).count(tab) == 0
    sess.send("\x1bf")
    discard sess.waitFor(" New Trace Tab ")
    # The folder opens on its first item (Open Trace…); New Trace Tab is the
    # fourth.
    for _ in 0 ..< 3:
      sess.send("\x1b[B")
    sess.send("\r")
    discard sess.waitFor("Welcome to CodeTracer")
    let (lr, lc) = sess.waitFor(" Open local trace ")
    sess.click(lr, lc + 2)
    discard sess.waitFor("Recording to open")
    sess.send(calc.tracePath)
    sess.send("\r")
    # The recording opens in the welcome tab's place, as a session of its
    # own: the strip shows two sessions of that recording, and no Welcome
    # Screen.
    let deadline = getMonoTime() + initDuration(seconds = 60)
    var top = ""
    while getMonoTime() < deadline:
      top = sess.snap().text(0)
      if top.count(tab) >= 2 and
         sess.snap().findRow("Welcome to CodeTracer")[0] < 0:
        break
      sleep(100)
    checkpoint("top bar after: " & top)
    ck top.count(tab) == 2
    ck sess.snap().findRow("Welcome to CodeTracer")[0] < 0
    sess.quit()

suite "PLAT-51 part B real terminal: assertion count":
  test "every assertion ran":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
