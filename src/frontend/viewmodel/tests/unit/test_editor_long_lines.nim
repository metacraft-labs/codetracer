## test_editor_long_lines.nim — a long line costs what the caret touches,
## not the line.
##
## On one long line four things read the whole line: a word motion copied
## and segmented it (`Ctrl+Right` on a one-megabyte line, ~120 ms), a
## keystroke re-measured it (`wrap.lineMetrics`, ~120 ms), the caret's
## column was counted by segmenting it again (~170 ms), and a wrapped view's
## renderer wrapped it to draw one screen (`wrapRowsOf`, ~100 ms).
## `benchmarks/editor_core_bench.nim` times those (groups `long-lines` and
## `line-1MB`). This suite holds the fixes to two things a timer cannot:
## they give the whole-line answer, at every position of lines built to
## break them, and the work they do is bounded by what they touch — a count,
## not a clock, so it holds on a loaded host and on every backend.
##
## * Word motions read a window around the caret, cut where no cluster can
##   straddle the cut (`word_classifier.isClusterCut`). The windows here are
##   a few bytes wide, so every line of the population is "long" and every
##   widening path runs.
## * The wrap cache measures a long line in pieces and an edit re-measures
##   the pieces it touched (`wrap.nim`, `LinePiece`).
## * The editing core reads the caret's columns from those pieces
##   (`wrap.caretFactsAt`).
## * `wrapRowsOf` takes the rows a screen needs and measures the line only
##   as far as they reach.

import std/[strutils, unittest]

import isonim_tui/text/width

import ../../editing_core
import ../../editor/[change_set, editor_state, operations, rope, selection,
                     text_store, word_classifier, wrap]
import ../../viewmodels/[horizontal_scroll, word_wrap_setting]

# ---------------------------------------------------------------------------
# The population: lines whose clusters, classes and bytes are hard
# ---------------------------------------------------------------------------

const Pieces = [
  "foo", "bar", "x", ".", "foo.bar", "a.b.c", " ", "  ", "\t", "-->", "()",
  "λx", "€5", "naïve", "é", "ñ", "中文字", "한국어", "각",
  "क्षत्रिय", "क्‍ष", "👩‍👩‍👧", "🇺🇸🇩🇪🇫🇷", "👍🏽", "©‍©",
  "a‍b", "\r", "x\ry", "؀x", "\xC3(", "\xE2\x82", "\xF0abc", "\xFF",
  "\xFE\xFD\xFC", "\x80\x80", "_under_", "q'quote'", "\"s\"", "9.75"]

proc lcg(state: var uint32): uint32 =
  state = state * 1_664_525'u32 + 1_013_904_223'u32
  state shr 8

proc population(count, pieces: int; seed: uint32): seq[string] =
  ## `count` lines of `pieces` pieces each, deterministic in `seed`, plus the
  ## hand-made ones.
  result = @["", "foo", " foo bar ", "foo.bar", ".", "..", "a b", "\t\tx",
             "ééé", "🇺🇸🇩🇪🇫🇷🇯🇵", "\xC3\xC3\xC3",
             "token1 token2 token3 token4"]
  var s = seed
  for i in 0 ..< count:
    var line = ""
    for k in 0 ..< pieces:
      line.add Pieces[int(lcg(s) mod uint32(Pieces.len))]
      if lcg(s) mod 3 == 0: line.add ' '
    result.add line

let Lines = population(60, 12, 0x5eed'u32)

proc clusterSpans(s: string): seq[(int, int)] =
  for c in graphemeClusters(s): result.add (c.start, c.stop)

# ---------------------------------------------------------------------------
# Cuts
# ---------------------------------------------------------------------------

suite "a cut never changes a cluster":
  test "the clusters on either side of every cut are the line's own":
    var cuts = 0
    var inner = 0
    for line in Lines:
      let whole = clusterSpans(line)
      for p in 0 .. line.len:
        if not isClusterCut(line, 0, line.len, p): continue
        inc cuts
        if p > 0 and p < line.len: inc inner
        var joined = clusterSpans(line[0 ..< p])
        for (a, b) in clusterSpans(line[p .. ^1]): joined.add (a + p, b + p)
        check joined == whole
    # Non-vacuity: the population has inner cuts to check, and not every
    # position is one (a cut inside a cluster would be the defect).
    check inner > 500
    var positions = 0
    for line in Lines: positions += line.len + 1
    check cuts < positions

  test "the pair rules decide a cut exactly beside Hangul, a ZWJ and a flag":
    # GB6-8 join only jamo sequences, so two syllables have a cut between
    # them and the jamo of one syllable do not. GB11 joins a ZWJ only to a
    # pictograph, and GB12/13 a regional indicator only to another one.
    let cases = [
      ("한국어", @[3, 6], @[1, 2, 4]),                 # three syllables
      ("\u1100\u1161\u11A8x", @[9], @[3, 6]),         # L V T jamo, then x
      ("a\u200Db", @[4], @[1, 2, 3]),                  # a ZWJ before a letter
      ("👩\u200D👧", newSeq[int](), @[4, 7]),          # a ZWJ before a pictograph
      ("🇺🇸x", @[8], @[4])]                             # a flag, then x
    for (line, cutsAt, notAt) in cases:
      for p in cutsAt: check isClusterCut(line, 0, line.len, p)
      for p in notAt: check not isClusterCut(line, 0, line.len, p)
      let whole = clusterSpans(line)
      for p in 1 ..< line.len:
        if isClusterCut(line, 0, line.len, p):
          var joined = clusterSpans(line[0 ..< p])
          for (a, b) in clusterSpans(line[p .. ^1]): joined.add (a + p, b + p)
          check joined == whole

  test "a cut is found near any position, or the line's edge is used":
    for line in Lines:
      for p in 0 .. line.len:
        let a = cutAtOrBefore(line, 0, line.len, p, search = 8)
        let b = cutAtOrAfter(line, 0, line.len, p, search = 8)
        check a <= p and p <= b
        check a == 0 or (p - a <= 8 and isClusterCut(line, 0, line.len, a))
        check b == line.len or (b - p <= 8 and isClusterCut(line, 0, line.len, b))

# ---------------------------------------------------------------------------
# Word motions over a window
# ---------------------------------------------------------------------------

func wholeLeft(c: WordClassifier; line: string; col: int): int =
  ## `Ctrl+Left` read over the whole line: one window, as wide as the line,
  ## with no open edge.
  c.wordStartLeftOf(line, 0, line.len, col, radius = line.len)

func wholeRight(c: WordClassifier; line: string; col: int): int =
  ## `Ctrl+Right` read over the whole line.
  c.wordEndRightOf(line, 0, line.len, col, radius = line.len)

suite "a word motion over a window lands where it lands over the line":
  test "Ctrl+Left and Ctrl+Right from every byte, at windows of 1 to 8 bytes":
    var compared = 0
    var landedInside = 0
    for seps in [UsualWordSeparators, ".-"]:
      let c = wordClassifier(seps)
      for line in Lines:
        # The line inside a larger text, so positions are offsets of the
        # source and the bytes beside the line are never read.
        let src = "ab.c\n" & line & "\nzz.y"
        let first = 5
        let last = first + line.len
        for col in 0 .. line.len:
          let left = c.wholeLeft(line, col)
          let right = c.wholeRight(line, col)
          if left > 0 and right < line.len: inc landedInside
          for radius in [1, 3, 8]:
            check c.wordStartLeftOf(src, first, last, first + col,
                                    radius) == first + left
            check c.wordEndRightOf(src, first, last, first + col,
                                   radius) == first + right
            inc compared
    check compared > 10_000
    check landedInside > 1_000

  test "a word motion on a long line reads a window, not the line":
    let c = wordClassifier()
    var line = ""
    while line.len < 200_000:
      line.add "token" & $(line.len mod 13) & " "
    wordWindowBytesRead = 0
    let at = 100_003
    let right = c.wordEndRightOf(line, 0, line.len, at)
    let left = c.wordStartLeftOf(line, 0, line.len, at)
    let read = wordWindowBytesRead
    check right == c.wholeRight(line, at)
    check left == c.wholeLeft(line, at)
    check right > at and left < at
    # Two windows of `WordWindowBytes` either side, and the cuts that close
    # them: a few kilobytes, never the line's 200.
    check read <= 4 * (2 * WordWindowBytes + 2 * CutSearchBytes)
    check wordWindowBytesRead >= read + 2 * line.len  # the oracle read it all

# ---------------------------------------------------------------------------
# The wrap cache: a long line in pieces is the line
# ---------------------------------------------------------------------------

proc longLine(seed: uint32; bytes: int): string =
  ## A line of `bytes` or a little more, of the population's pieces: tabs,
  ## wide and zero-width clusters, emoji sequences, malformed bytes.
  var s = seed
  while result.len < bytes:
    result.add Pieces[int(lcg(s) mod uint32(Pieces.len))]
    if lcg(s) mod 3 == 0: result.add ' '
  result = result.replace("\r", "")

proc factsTable(m: LineMetrics): seq[tuple[clusters, column, width: int]] =
  ## `caretFactsAt`'s answer at every byte of a line, from its whole
  ## metrics in one walk: the clusters that start before the byte (one it is
  ## inside of counts), and the column after them.
  result = newSeq[tuple[clusters, column, width: int]](m.byteLen + 1)
  var i = 0
  for b in 0 .. m.byteLen:
    while i < m.clusters.len and m.clusters[i].startByte < b: inc i
    result[b] = (i, (if i < m.clusters.len: m.clusters[i].column
                     else: m.width), m.width)

proc sameAsWhole(c: WrapCache; doc: string; settings: WrapSettings;
                 stride: int): int =
  ## Compare `c` with the cache built from scratch with every line whole
  ## (`initWrapCache`), at every `stride`-th byte and column of every line.
  ## Returns how many positions it compared.
  let w = initWrapCache(doc, settings)
  check c.lineCount == w.lineCount
  check c.rowCount == w.rowCount
  if c.lineCount != w.lineCount or c.rowCount != w.rowCount: return
  for row in 0 ..< w.rowCount:
    check c.rowAt(row) == w.rowAt(row)
  for line in 0 ..< w.lineCount:
    let m = w.metricsOf(line)
    check c.metricsOf(line) == m
    let facts = factsTable(m)
    var b = 0
    while b <= m.byteLen:
      check c.toDisplay(textPos(line, b)) == w.toDisplay(textPos(line, b))
      check c.caretFactsAt(textPos(line, b)) == facts[b]
      inc result
      b += (if m.byteLen > PiecedLineBytes: stride else: 1)
    # The whole line's `toLogical` scans its clusters, so its columns are
    # sampled more sparsely than its bytes.
    let row = w.firstRowOf(line)
    var col = 0
    while col <= w.rowAt(row).width:
      let d = DisplayPos(row: row, column: col)
      check c.toLogical(d) == w.toLogical(d)
      check c.isDisplayClusterBoundary(d) == w.isDisplayClusterBoundary(d)
      inc result
      col += (if m.byteLen > PiecedLineBytes: 31 * stride else: 1)

suite "a long line kept in pieces answers as the whole line":
  for tabSize in [4, TabsAsClusters]:
    test "opened, then edited 40 times, at tab size " & $tabSize:
      let settings = wrapSettings(0, tabSize = tabSize)
      var doc = "short line\n" & longLine(1, 9_000) & "\n\tx\n" &
                longLine(2, 12_000) & "\n" & longLine(3, 5_000)
      var c = initWrapCacheLazy(sharedText(doc), settings)
      var compared = sameAsWhole(c, doc, settings, 5)
      var s = 0xed17'u32
      var pieced = 0
      for step in 0 ..< 40:
        let n = doc.len
        let at = int(lcg(s) mod uint32(n + 1))
        let len = int(lcg(s) mod 4)
        let stop = min(n, at + len)
        var ins = ""
        case lcg(s) mod 6
        of 0: ins = ""
        of 1: ins = "\t"
        of 2: ins = Pieces[int(lcg(s) mod uint32(Pieces.len))]
        of 3: ins = "é "
        of 4: ins = (if step mod 10 == 4: "\n" else: "ab")
        else: ins = "中"
        let next = doc[0 ..< at] & ins & doc[stop .. ^1]
        let cs = changeSet(n, at, stop, ins)
        c = if step mod 2 == 0: updateWrapCache(c, doc, cs, next)
            else: updateWrapCache(c, n, cs, initRope(next))
        doc = next
        if step mod 8 == 7:
          compared += sameAsWhole(c, doc, settings, 7)
      compared += sameAsWhole(c, doc, settings, 3)
      for line in 0 ..< c.lineCount:
        if c.metricsOf(line).byteLen > PiecedLineBytes: inc pieced
      check pieced >= 2
      check compared > 5_000

  test "a keystroke on a long line re-measures the pieces it touched":
    let settings = wrapSettings(0)
    var line = ""
    var k = 0
    while line.len < 400_000:
      line.add (if k mod 50 == 7: "\tid" else: "token" & $(k mod 13) & " ")
      inc k
    var doc = "a\n" & line & "\nb"
    let lazy = initWrapCacheLazy(sharedText(doc), settings)
    # Opening measures nothing; the first question measures the line once
    # (and the two short lines of its chunk).
    bytesMeasured = 0
    discard lazy.toDisplay(textPos(1, 10))
    check bytesMeasured == line.len + 2
    var c = lazy
    for at in [200_001, 200_002, 3, line.len - 2, 123_456]:
      for ins in ["x", "\t", "é"]:
        let n = doc.len
        let next = doc[0 ..< 2 + at] & ins & doc[2 + at .. ^1]
        bytesMeasured = 0
        c = updateWrapCache(c, n, changeSet(n, 2 + at, 2 + at, ins),
                            initRope(next))
        # One or two pieces either side of the edit, and one piece holding a
        # tab after it when a tab moved the columns: a few pieces, never the
        # line's 400 kB.
        check bytesMeasured <= 6 * PieceBytes
        doc = next
    discard sameAsWhole(c, doc, settings, 997)

  test "the first keystroke after opening measures the line once":
    let settings = wrapSettings(0)
    let line = longLine(9, 100_000)
    let doc = line & "\nend"
    let lazy = initWrapCacheLazy(sharedText(doc), settings)
    bytesMeasured = 0
    let next = doc[0 ..< 50_000] & "x" & doc[50_000 .. ^1]
    let c = updateWrapCache(lazy, doc.len,
                            changeSet(doc.len, 50_000, 50_000, "x"),
                            initRope(next))
    # The new line and the short one carried with it, not the old line too.
    check bytesMeasured == line.len + 1 + "end".len
    discard sameAsWhole(c, next, settings, 101)

# ---------------------------------------------------------------------------
# The rows a screen draws
# ---------------------------------------------------------------------------

suite "the rows a screen asks for are the line's rows":
  test "every window of rows, at four widths, on short and long lines":
    var checked = 0
    for line in @[Lines[3], Lines[17], longLine(4, 6_000), longLine(5, 40_000)]:
      for columns in [1, 7, 80, 133]:
        let all = wrapRowsOf(line, columns, DefaultColumnPolicy, 5)
        check all == wrapLine(lineMetrics(line, DefaultColumnPolicy), 5,
                              columns, breakAtWords = true)
        for (first, count) in [(0, 1), (0, 60), (3, 7), (all.len - 1, 5),
                               (all.len, 3), (0, all.len + 9), (2, 0)]:
          let got = wrapRowsOf(line, columns, DefaultColumnPolicy, 5,
                               firstRow = first, maxRows = count)
          let stop = min(all.len, first + count)
          check got == (if first >= stop: @[] else: all[first ..< stop])
          inc checked
    check checked == 4 * 4 * 7

  test "a window reaching past the int range is the rest of the line":
    # `firstRow + maxRows` saturates at `high(int)`, and a count just short
    # of it once overflowed the prefix's byte budget (`(want + 2) * columns`).
    let line = longLine(6, 40_000)
    let all = wrapRowsOf(line, 80, DefaultColumnPolicy, 2)
    check all.len > 10
    check wrapRowsOf(line, 80, DefaultColumnPolicy, 2,
                     maxRows = high(int) - 1) == all
    check wrapRowsOf(line, 80, DefaultColumnPolicy, 2, firstRow = 3,
                     maxRows = high(int) - 4) == all[3 .. ^1]
    check wrapRowsOf(line, 80, DefaultColumnPolicy, 2, firstRow = 3,
                     maxRows = high(int)) == all[3 .. ^1]
    check wrapRowsOf(line, 80, DefaultColumnPolicy, 2,
                     firstRow = high(int) - 5, maxRows = 3).len == 0
    check wrapRowsOf(line, high(int), DefaultColumnPolicy, 2,
                     maxRows = 7) == wrapRowsOf(line, high(int),
                                                DefaultColumnPolicy, 2)

  test "the first screen of a one-megabyte line measures a screen":
    var line = ""
    while line.len < 1_000_000: line.add "token" & $(line.len mod 13) & " "
    bytesMeasured = 0
    let rows = wrapRowsOf(line, 80, DefaultColumnPolicy, firstRow = 0,
                          maxRows = 60)
    let measured = bytesMeasured
    check rows.len == 60
    check rows == wrapRowsOf(line[0 ..< 20_000], 80, DefaultColumnPolicy)[0 ..< 60]
    # 60 rows of at most 80 one-byte cells, and the cut after them.
    check measured < 2 * 62 * 80

# ---------------------------------------------------------------------------
# The caret's columns
# ---------------------------------------------------------------------------

proc caretTruth(d: EditingDocument):
    tuple[pos: TextPos; clusters, column, width: int] =
  ## The caret's line, byte column, cluster column, view column and line
  ## width counted from the document's own text: the line around the head,
  ## segmented whole.
  let t = d.text
  let head = d.state.primaryHead
  let start = if head == 0: 0 else: t.rfind('\n', last = head - 1) + 1
  var stop = t.find('\n', start)
  if stop < 0: stop = t.len
  let line = t[start ..< stop]
  let b = head - start
  result.pos = textPos(t[0 ..< start].count('\n'), b)
  for c in graphemeClusters(line):
    if c.start >= b: break
    inc result.clusters
  result.column = columnAt(line, b, d.viewPolicy)
  result.width = columnAt(line, line.len, d.viewPolicy)

suite "the caret on a long line is read from the line's pieces":
  test "cluster column, view column and the followed view after each key":
    var d = initEditingDocument("long.txt",
                                "head\n" & longLine(6, 30_000) & "\ntail\n")
    var now = 0'i64
    var v: HorizontalView
    var f: CaretFollow
    var s = 0xca7'u32
    var compared = 0
    d.moveCaretTo(1, 100)
    discard d.applyKey(editScopeOf(d), "x", now)
    for step in 0 ..< 60:
      if step mod 6 == 0:
        d.moveCaretTo(1, int(lcg(s) mod 25_000))
      const Keys = ["x", "Backspace", "Ctrl+Right", "Ctrl+Left", "Right",
                    "Delete"]
      now += 1_000
      discard d.applyKey(editScopeOf(d), Keys[int(lcg(s) mod Keys.len)], now)
      let truth = d.caretTruth
      # The core holds the caret's line measured, at the view's policy: the
      # reads below answer from it, which is what makes them cheap.
      var facts: tuple[clusters, column, width: int]
      var policy: ColumnPolicy
      check derivedCaretFacts(d.state.docText, truth.pos, facts, policy)
      check policy == d.viewPolicy
      check facts == (truth.clusters, truth.column, truth.width)
      bytesMeasured = 0
      check d.caretColumn == truth.clusters
      check d.caretViewColumn == truth.column
      check d.caretFollowOf.column == truth.column
      var (v2, f2) = (v, f)
      v2.setContent(d.contentCols)
      v2.setViewport(40)
      discard v2.followCaret(f2, d.caretLine, truth.column, truth.width)
      discard d.followView(v, f, 40)
      check v == v2
      check f == f2
      # None of the reads segmented the line again.
      check bytesMeasured == 0
      if truth.pos.line == 1 and truth.pos.column > 0: inc compared
    check compared > 30
