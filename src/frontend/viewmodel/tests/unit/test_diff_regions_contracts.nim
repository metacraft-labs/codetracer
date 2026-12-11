## test_diff_regions_contracts.nim — promises of the unified diff's model
## (`view_vocabulary/diff_regions`) that its main suite
## (`test_diff_regions.nim`) does not reach, held through the exported procs
## against Monaco 0.54's behaviour for the same texts and options:
##
##   * which unchanged runs collapse: a run after lines added or removed at
##     the very top is not the file's start, and an inner run of exactly
##     twice the context plus the minimum still collapses;
##   * a boundary drag rounds to the nearest line (`round(delta /
##     lineHeight)`), in both directions;
##   * hidden spans merged with a span that lies inside another keep the
##     outer span's end (a fold within a collapsed region);
##   * word marks over non-ASCII text cover whole words and never split a
##     UTF-8 character;
##   * a run that both removes and adds lines is marked word by word, not
##     whole-line.
##
## No mocks: every value is the shipped type, built by the shipped code from
## real texts.

import std/unittest
import ../../../../common/assertion_tally

import ../../../view_vocabulary/[editor_dom_frame, diff_regions]

var countedAssertions = 0
const ExpectedAssertions = 18

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc numbered(prefix: string; n: int): seq[string] =
  for i in 1 .. n: result.add prefix & $i

proc onCharBoundaries(line: string; s: CharSpan): bool =
  ## Whether a mark starts and ends between UTF-8 characters: neither edge is
  ## a continuation byte.
  proc continuation(i: int): bool =
    i < line.len and (ord(line[i]) and 0xC0) == 0x80
  s.fromCol < s.toCol and not continuation(s.fromCol) and not continuation(s.toCol)

suite "which unchanged runs collapse":
  test "a run after lines added or removed at the top is not the file's start":
    let old = numbered("l", 20)
    # One line added above the first: the equal run that follows starts at
    # old line 1 but new line 2, so it is not the file's start. It runs to
    # the file's end, so it keeps context on its inner side: the three lines
    # right after the change stay shown.
    let added = @["new"] & old
    let hs = lineDiff(old, added)
    ck hs == @[DiffHunk(oldFrom: 0, oldTo: 0, newFrom: 0, newTo: 1)]
    ck unchangedRegions(hs, old.len, added.len, 3, 3) ==
       @[UnchangedRegion(originalLine: 4, modifiedLine: 5, lineCount: 17)]
    # the first line removed: the same, from the other revision's side
    let removed = old[1 .. ^1]
    ck unchangedRegions(lineDiff(old, removed), old.len, removed.len, 3, 3) ==
       @[UnchangedRegion(originalLine: 5, modifiedLine: 4, lineCount: 16)]

  test "an inner run of exactly twice the context plus the minimum collapses":
    let a = numbered("l", 30)
    var b = a
    b[4] = "x"      # line 5
    b[14] = "y"     # line 15: lines 6 .. 14 between, 9 = 2 * 3 + 3
    let hs = lineDiff(a, b)
    ck hs.len == 2
    ck unchangedRegions(hs, a.len, b.len, 3, 3) ==
       @[UnchangedRegion(originalLine: 9, modifiedLine: 9, lineCount: 3),
         UnchangedRegion(originalLine: 19, modifiedLine: 19, lineCount: 12)]
    # one line fewer between the changes (8) leaves only the run at the end
    var c = a
    c[4] = "x"
    c[13] = "y"
    ck unchangedRegions(lineDiff(a, c), a.len, c.len, 3, 3) ==
       @[UnchangedRegion(originalLine: 18, modifiedLine: 18, lineCount: 13)]

suite "a collapsed region's boundaries":
  test "a boundary drag rounds to the nearest line, in both directions":
    let r = UnchangedRegion(originalLine: 1, modifiedLine: 1, lineCount: 12)
    # 1.6 and 0.6 line heights (18 px lines) down, then 1.6 back up
    ck draggedVisibleTop(0, 100.0, 100.0 + 1.6 * 18.0, 18, r) == 2
    ck draggedVisibleTop(0, 100.0, 100.0 + 0.6 * 18.0, 18, r) == 1
    ck draggedVisibleTop(5, 100.0, 100.0 - 1.6 * 18.0, 18, r) == 3
    # the lower boundary: 1.6 line heights UP shows two more lines
    ck draggedVisibleBottom(0, 100.0, 100.0 - 1.6 * 18.0, 18, r) == 2

  test "a hidden span inside another keeps the outer span's end":
    # a fold within a collapsed region, from either list
    ck mergeSpans(@[(2, 10)], @[(4, 6)]) == @[(2, 10)]
    ck mergeSpans(@[(4, 6), (20, 22)], @[(2, 10)]) == @[(2, 10), (20, 22)]

suite "word-level marks":
  test "a changed non-ASCII word is marked whole, never inside a character":
    let a = @["let caf\xC3\xA9 = 1"]     # café
    let b = @["let caf\xC3\xA8 = 1"]     # cafè
    let ic = innerChanges(a, b, lineDiff(a, b)[0])
    ck ic.deleted.len == 1 and
       a[0][ic.deleted[0].fromCol ..< ic.deleted[0].toCol] == "caf\xC3\xA9"
    ck ic.inserted.len == 1 and
       b[0][ic.inserted[0].fromCol ..< ic.inserted[0].toCol] == "caf\xC3\xA8"
    var whole = true
    for s in ic.deleted:
      if not onCharBoundaries(a[s.line], s): whole = false
    for s in ic.inserted:
      if not onCharBoundaries(b[s.line], s): whole = false
    ck whole

  test "a run that both removes and adds lines has no whole-line marks":
    let a = @["a", "b", "c"]
    let b = @["a", "X", "c"]
    let hs = lineDiff(a, b)
    ck hs == @[DiffHunk(oldFrom: 1, oldTo: 2, newFrom: 1, newTo: 2)]
    let w = wholeLineMarks(hs[0])
    ck w.deletedLines.len == 0 and w.insertedLines.len == 0
    # its marks are the words that changed
    let ic = innerChanges(a, b, hs[0])
    ck ic.deleted.len == 1 and ic.inserted.len == 1

whenEveryTestRan "the file's assertions all ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
