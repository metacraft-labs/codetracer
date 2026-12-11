## test_ssh_tuning_emission_edges.nim — Tier 1. The EDGES of what
## `host/ssh_tuning.nim` sends down the wire.
##
## `test_ssh_tuning.nim` asserts the emission policy over realistic shapes.
## This suite asserts the places where that policy meets a boundary, each one a
## promise the module's doc comments make in so many words, and each one a
## place where a one-token change to the module still passes the other suite:
##
##   * `DefaultJoinGap` — "Two runs on one row separated by this many unchanged
##     cells **or fewer** are emitted as ONE run." A gap of EXACTLY the
##     parameter joins and one cell more does not, at the default (`6`, "the
##     low end of that range") and at another value of the parameter.
##   * THE GHOST-CELL RULE (the module header) — "a run is EXPANDED LEFT onto
##     the head of any wide glyph it starts inside", so a run never begins on
##     the trailing half of a wide glyph: also for a glyph whose head is
##     column 0, where the leftward walk meets the edge of the row.
##   * `emitRuns` — "THE SGR STATE IS TRACKED ACROSS THE WHOLE FRAME, not reset
##     per run … The frame opens from `defaultStyle()` … and closes with a
##     reset": a default cell after a styled one gets its own transition, a
##     cell in the style already in force gets none, and a run that starts in
##     the style the previous run ended in says nothing about it.
##   * `frameBytes` — "Each row is re-glued with an explicit `CSI <row> ; 1 H`"
##     and "The cursor therefore comes to rest on the bottom-right cell exactly
##     when the frame is complete": rows are addressed 1 … rows, the last one
##     carrying the last row's cells.
##   * `initWriteCoalescer` — "`8` is the default ceiling".
##   * `widthFencesOf` — "the width questions this terminal left unanswered …
##     unless the user said (a flag or a setting, for the ambiguous policy)".
##
## ## Where the expected values come from
##
## Every expected byte string is a literal written here from the documented
## escape sequences — CUP `CSI <row> ; <col> H` (1-based), SGR 1 (bold), 22
## (normal intensity), 31 (red foreground), 39 (default foreground), CHA
## `CSI <col> G`, the trailing `CSI 0 m` — and the cells written between them.
## Every "which cells changed" answer is computed by walking the two buffers
## cell by cell (`changedCells`), never by asking `ScreenBuffer.diff`, which
## `dirtyRuns` is built on. The default ceiling and the join gap are the
## numbers the doc comments state.
##
## ## Templates, not procs, for anything that calls `check`
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which only a `test` body
## can see. The helpers below build buffers and capabilities and assert
## nothing, so they are procs.

import std/[strutils, unicode, unittest]
import ../../../common/assertion_tally

import isonim_tui

import ../app/theme/capabilities
import ../host/ssh_tuning

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 73

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 120
  Rows = 40
    ## The 120 x 40 screen `test_ssh_tuning.nim` measures on.

proc textCell(r: Rune; fg = defaultColor(); attrs: set[Attr] = {}): Cell =
  ## A narrow cell.
  Cell(rune: r, fg: fg, bg: defaultColor(), attrs: attrs, width: 1)

proc wideHead(): Cell =
  ## The head of `世`, a wide glyph: it occupies its own column and the next.
  Cell(rune: "世".runeAt(0), fg: defaultColor(), bg: defaultColor(),
       attrs: {}, width: 2)

proc ghost(attrs: set[Attr] = {}): Cell =
  ## The trailing half of a wide glyph (`width == 0`), which no emitter writes.
  Cell(rune: Rune(0), fg: defaultColor(), bg: defaultColor(), attrs: attrs,
       width: 0)

proc filledScreen(cols, rows: int): ScreenBuffer =
  ## A screen with a space written on every cell.
  result = newScreenBuffer(cols, rows)
  for r in 0 ..< rows:
    for c in 0 ..< cols:
      result.setCell(r, c, textCell(Rune(' ')))

proc changedCells(a, b: ScreenBuffer): seq[(int, int)] =
  ## THE ORACLE: every `(row, col)` at which the two screens differ, found by
  ## walking them rather than by asking the module under test.
  result = @[]
  for r in 0 ..< min(a.rowsCount, b.rowsCount):
    for c in 0 ..< min(a.cols, b.cols):
      if a[r, c] != b[r, c]:
        result.add (r, c)

proc capsWith(widths: WidthModel;
              ambiguousFrom: CapabilitySource): TerminalCapabilities =
  ## A resolved profile whose width model and ambiguous-policy source are the
  ## two things `widthFencesOf` reads; everything else is the zero value.
  TerminalCapabilities(colors: cdAnsi256, borders: bmUnicode, widths: widths,
                       ambiguousFrom: ambiguousFrom)

suite "ssh_tuning Tier 1: emission edges":

  test "a gap of exactly joinGap unchanged cells joins; one cell more does not":
    # THE BOUNDARY OF THE JOIN. The other suite's gaps are 1, 3, 19 and 23
    # cells, none of them ON the parameter, so a comparison that had lost its
    # "or fewer" (`<` for `<=`) would pass it; a gap of exactly `joinGap` is
    # the one case that tells the two apart.
    #
    # The default itself, as its doc comment states it: a cursor address
    # costs 6 to 9 bytes, "and 6 is the low end of that range".
    ck DefaultJoinGap == 6
    let base = filledScreen(Cols, Rows)
    # SIX unchanged cells between the two edits: columns 21 … 26.
    var atGap = base
    atGap.setCell(5, 20, textCell(Rune('a')))
    atGap.setCell(5, 27, textCell(Rune('b')))
    ck changedCells(base, atGap) == @[(5, 20), (5, 27)]
    let joined = dirtyRuns(base, atGap)
    checkpoint("gap of 6 at the default joinGap -> " & $joined)
    ck joined == @[DirtyRun(row: 5, startCol: 20, endCol: 28)]
    # THE BYTES ARE WHAT THE JOIN IS FOR: the six unchanged spaces are re-sent
    # (six bytes) instead of a second cursor address (`CSI 6 ; 28 H`, seven).
    ck emitRuns(atGap, joined) == "\x1b[6;21Ha      b\x1b[0m"
    # SEVEN unchanged cells (21 … 27), one more than the parameter: two runs.
    var pastGap = base
    pastGap.setCell(5, 20, textCell(Rune('a')))
    pastGap.setCell(5, 28, textCell(Rune('b')))
    ck changedCells(base, pastGap) == @[(5, 20), (5, 28)]
    ck dirtyRuns(base, pastGap) ==
       @[DirtyRun(row: 5, startCol: 20, endCol: 21),
         DirtyRun(row: 5, startCol: 28, endCol: 29)]
    # The same boundary at another value of the parameter, so "or fewer" is
    # the rule and not something special about six: with `joinGap = 1`, ONE
    # unchanged cell between two edits joins them and TWO do not.
    var oneApart = base
    oneApart.setCell(9, 40, textCell(Rune('c')))
    oneApart.setCell(9, 42, textCell(Rune('d')))
    ck dirtyRuns(base, oneApart, joinGap = 1) ==
       @[DirtyRun(row: 9, startCol: 40, endCol: 43)]
    var twoApart = base
    twoApart.setCell(9, 40, textCell(Rune('c')))
    twoApart.setCell(9, 43, textCell(Rune('d')))
    ck dirtyRuns(base, twoApart, joinGap = 1) ==
       @[DirtyRun(row: 9, startCol: 40, endCol: 41),
         DirtyRun(row: 9, startCol: 43, endCol: 44)]

  test "a change on the ghost of a wide glyph at column 0 is sent from the glyph's head":
    # THE GHOST RULE AT THE EDGE OF THE ROW. The leftward walk stops at
    # column 0, and the glyph whose ghost is column 1 has its head THERE: a
    # walk that stopped one column early would start the run on the ghost,
    # put the cursor between the halves of `世` and write nothing for it.
    #
    # The shape is a highlight that begins one column in: only the ghost's
    # attributes change, so the diff's own region starts on the ghost.
    var base = filledScreen(Cols, Rows)
    base.setCell(3, 0, wideHead())
    base.setCell(3, 1, ghost())
    var next = base
    next.setCell(3, 1, ghost({attrReverse}))
    ck changedCells(base, next) == @[(3, 1)]
    let runs = dirtyRuns(base, next)
    checkpoint("runs after changing the ghost at (3,1): " & $runs)
    ck runs == @[DirtyRun(row: 3, startCol: 0, endCol: 2)]
    # The head is written once, from column 0 (`CSI 4 ; 1 H`), in the default
    # style the frame opens in, and the ghost not at all.
    ck emitRuns(next, runs) == "\x1b[4;1H世\x1b[0m"
    # THE SAME GLYPH FURTHER RIGHT expands the same way, so column 0 is the
    # rule's edge and not an exception to it.
    var mid = filledScreen(Cols, Rows)
    mid.setCell(3, 50, wideHead())
    mid.setCell(3, 51, ghost())
    var midNext = mid
    midNext.setCell(3, 51, ghost({attrReverse}))
    ck changedCells(mid, midNext) == @[(3, 51)]
    ck dirtyRuns(mid, midNext) == @[DirtyRun(row: 3, startCol: 50, endCol: 52)]

  test "the SGR state is tracked across the frame: each cell is drawn in its own style":
    # `emitRuns` remembers what it last told the terminal. Forgetting to
    # remember it is invisible on a screen of default cells — every
    # transition is empty — so each case here mixes a styled cell with a
    # default one, or repeats a style, and asserts the exact bytes.
    #
    # A DEFAULT CELL AFTER A BOLD ONE: bold on (SGR 1) for `a`, then normal
    # intensity (SGR 22) for `b` — without it `b` would be drawn bold.
    var bold = filledScreen(Cols, Rows)
    bold.setCell(2, 4, textCell(Rune('a'), attrs = {attrBold}))
    bold.setCell(2, 5, textCell(Rune('b')))
    ck emitRuns(bold, @[DirtyRun(row: 2, startCol: 4, endCol: 6)]) ==
       "\x1b[3;5H\x1b[1ma\x1b[22mb\x1b[0m"
    # A DEFAULT CELL AFTER A RED ONE: red foreground (SGR 31), then the
    # default foreground (SGR 39).
    var red = filledScreen(Cols, Rows)
    red.setCell(6, 0, textCell(Rune('r'), fg = ansiColor(acRed)))
    red.setCell(6, 1, textCell(Rune('x')))
    ck emitRuns(red, @[DirtyRun(row: 6, startCol: 0, endCol: 2)]) ==
       "\x1b[7;1H\x1b[31mr\x1b[39mx\x1b[0m"
    # THE STYLE ALREADY IN FORCE IS NOT SAID AGAIN: two bold cells, one SGR 1.
    var twice = filledScreen(Cols, Rows)
    twice.setCell(2, 4, textCell(Rune('a'), attrs = {attrBold}))
    twice.setCell(2, 5, textCell(Rune('b'), attrs = {attrBold}))
    ck emitRuns(twice, @[DirtyRun(row: 2, startCol: 4, endCol: 6)]) ==
       "\x1b[3;5H\x1b[1mab\x1b[0m"
    # ACROSS RUNS, which is what "not reset per run" means: a cursor address
    # changes nothing else, so the second run's bold `c` is drawn in the bold
    # the first run left, and its default `d` still gets SGR 22.
    var across = filledScreen(Cols, Rows)
    across.setCell(2, 4, textCell(Rune('a'), attrs = {attrBold}))
    across.setCell(7, 0, textCell(Rune('c'), attrs = {attrBold}))
    across.setCell(7, 1, textCell(Rune('d')))
    ck emitRuns(across, @[DirtyRun(row: 2, startCol: 4, endCol: 5),
                          DirtyRun(row: 7, startCol: 0, endCol: 2)]) ==
       "\x1b[3;5H\x1b[1ma\x1b[8;1Hc\x1b[22md\x1b[0m"

  test "a full frame addresses its rows from 1 and ends on the bottom-right cell":
    # THE FRAME BARRIER. A full frame reaches the bottom-right cell by
    # writing it, which is only true when row k of the buffer is written at
    # terminal row k: one row low, the last row would land past the bottom
    # of a 40-row terminal and scroll the whole frame up by one.
    #
    # Two rows of two cells, every byte written out: the clear, then
    # `CSI 1 ; 1 H` and the first row, then `CSI 2 ; 1 H` and the second,
    # then `encodeAnsi`'s trailing reset.
    var tiny = newScreenBuffer(2, 2)
    tiny.setCell(0, 0, textCell(Rune('a')))
    tiny.setCell(0, 1, textCell(Rune('b')))
    tiny.setCell(1, 0, textCell(Rune('c')))
    tiny.setCell(1, 1, textCell(Rune('d')))
    ck frameBytes(tiny) == "\x1b[2J\x1b[H\x1b[1;1Hab\x1b[2;1Hcd\x1b[0m"
    # The standard profile: every row from 1 to 40 is addressed exactly
    # once, …
    let full = frameBytes(filledScreen(Cols, Rows))
    for row in 1 .. Rows:
      ck full.count("\x1b[" & $row & ";1H") == 1
    # … no row past the bottom is, …
    ck not full.contains("\x1b[" & $(Rows + 1) & ";1H")
    # … the first address follows the clear, and the frame ends with row 40's
    # address, its 120 cells and the reset — so the last cell written is the
    # bottom-right one.
    ck full.startsWith("\x1b[2J\x1b[H\x1b[1;1H")
    ck full.endsWith("\x1b[40;1H" & repeat(' ', Cols) & "\x1b[0m")

  test "the coalescer's default ceiling is eight consecutive held frames":
    # `initWriteCoalescer`'s doc: "`8` is the default ceiling" — at most one
    # painted frame per eight held ones while input keeps arriving. The other
    # suite always passes the ceiling explicitly.
    var c = initWriteCoalescer()
    ck c.maxHeld == 8
    ck c.held == 0
    # A held key repeating faster than the application answers: input is
    # pending on every frame. Eight are held, the ninth paints, and the run
    # starts over — the same eight-and-one twice.
    var painted: seq[bool] = @[]
    for _ in 0 ..< 18:
      painted.add(not c.hold(morePending = true))
    checkpoint("painted, frame by frame: " & $painted)
    ck painted == @[false, false, false, false, false, false, false, false,
                    true,
                    false, false, false, false, false, false, false, false,
                    true]
    ck c.held == 0
    # An explicit ceiling is honoured through the same constructor, so the
    # eight above is the default's and not the only value there is.
    var three = initWriteCoalescer(maxHeld = 3)
    ck three.maxHeld == 3
    var threePainted: seq[bool] = @[]
    for _ in 0 ..< 4:
      threePainted.add(not three.hold(morePending = true))
    ck threePainted == @[false, false, false, true]

  test "an unmeasured ambiguous width is fenced unless a flag or a setting decided it":
    # `widthFencesOf`: what the width probe did not measure is fenced,
    # "unless the user said (a flag or a setting, for the ambiguous policy)".
    # Every other width question is answered here, so the ambiguous policy is
    # the only thing that can fence.
    let unmeasured = WidthModel(ambiguous: apUnknown, unicode13: knYes,
                                pictoWide: knNo, clusters: knYes)
    let measuredNarrow = WidthModel(ambiguous: apNarrow, unicode13: knYes,
                                    pictoWide: knNo, clusters: knYes)
    # UNMEASURED AND UNDECIDED (the resolver's "unmeasured: narrow" default):
    # fenced.
    ck widthFencesOf(capsWith(unmeasured, csDefault)) ==
       WidthFences(ambiguousUnknown: true)
    # UNMEASURED, BUT THE USER SAID — by a flag or by a setting: not fenced,
    # because the width the layout counts is the one the user declared.
    ck widthFencesOf(capsWith(unmeasured, csFlag)) == WidthFences()
    ck widthFencesOf(capsWith(unmeasured, csSetting)) == WidthFences()
    # MEASURED: nothing is left to fence, whoever reported it.
    ck widthFencesOf(capsWith(measuredNarrow, csProbe)) == WidthFences()
    # WHAT THE FENCE IS, on the wire: `…` (U+2026, East Asian Width A) drawn
    # at column 5 is followed by CHA to column 7 (`CSI 7 G`, 1-based) before
    # the `x` after it — and by nothing when the user decided the policy.
    var buf = filledScreen(Cols, Rows)
    buf.setCell(1, 5, textCell("…".runeAt(0)))
    buf.setCell(1, 6, textCell(Rune('x')))
    let run = @[DirtyRun(row: 1, startCol: 5, endCol: 7)]
    ck emitRuns(buf, run, widthFencesOf(capsWith(unmeasured, csDefault))) ==
       "\x1b[2;6H…\x1b[7Gx\x1b[0m"
    ck emitRuns(buf, run, widthFencesOf(capsWith(unmeasured, csFlag))) ==
       "\x1b[2;6H…x\x1b[0m"

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
