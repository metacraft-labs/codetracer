## test_extent_distribution.nim — `distributeExtent`: an integer extent
## divided among sibling panes in the proportions of their shares.
##
## Laws, over a sweep of totals (0 to `MaxTotal`) and share lists (equal,
## unequal and fractional shares, zero, tiny and negative ones, all zero,
## one to seven siblings), and worked examples:
##
##   * a total smaller than the number of shares is refused: the result is
##     empty;
##   * otherwise there is one entry per share, and they sum to the total
##     EXACTLY;
##   * every entry is at least 1 — a share of 0.0, or one too small to round
##     to a unit, included — so no pane is given an empty rectangle;
##   * where every share is positive and its exact part
##     (`total * share / sum of shares`) is a unit or more, each entry is
##     that part rounded down or up: the split follows the proportions;
##   * the units left after rounding down go to the largest fractional
##     remainders first, ties to the lower index;
##   * the result depends on the total and the shares alone: a width that
##     comes back gives the same columns.

import std/[math, unittest]
import ./assertion_tally

import ct_docking_layout/extent_distribution

const ExpectedAssertions = 20

var countedAssertions = 0
var lawChecks = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const MaxTotal = 160
  ## The sweep's largest total; every total from 0 up is tried.

let shareLists = @[
  @[1.0], @[1.0, 1.0], @[1.0, 2.0], @[3.0, 1.0], @[0.25, 0.75],
  @[1.0, 1.0, 1.0], @[0.5, 0.25, 0.25], @[0.1, 0.2, 0.7], @[2.5, 2.5, 5.0],
  @[0.0, 1.0], @[0.0, 0.0, 1.0], @[1e-9, 1.0], @[5.0, 0.0, 5.0],
  @[-1.0, 2.0, 3.0], @[0.0, 0.0, 0.0], @[1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0],
  @[7.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1e-6]]
  ## The sweep's share lists.

iterator sweep(): (int, seq[float]) =
  ## Every total from 0 to `MaxTotal`, with every share list.
  for shares in shareLists:
    for total in 0 .. MaxTotal:
      yield (total, shares)

proc exactParts(total: int; shares: seq[float]): seq[float] =
  ## Each share's exact part of `total`, `total * share / sum of shares`,
  ## when every share is positive and every part is a unit or more; empty
  ## otherwise (the proportion laws below then do not apply).
  var sum = 0.0
  for s in shares:
    if s <= 0.0: return @[]
    sum += s
  for s in shares:
    let part = float(total) * s / sum
    if part < 1.0: return @[]
    result.add part

proc withinAUnit(got: seq[int]; parts: seq[float]): bool =
  ## Every entry is its exact part rounded down or up.
  for i, part in parts:
    if abs(float(got[i]) - part) >= 1.0 + 1e-9:
      return false
  true

proc largestRemaindersFirst(got: seq[int]; parts: seq[float]): bool =
  ## Every entry is its exact part rounded down, or rounded down plus the one
  ## leftover unit; an entry that got a leftover unit has a remainder not
  ## clearly smaller than one that did not, and on an exact tie the lower
  ## index.
  var extra = newSeq[bool](parts.len)
  for i, part in parts:
    let over = got[i] - int(floor(part))
    if over != 0 and over != 1:
      return false
    extra[i] = over == 1
  for i in 0 ..< parts.len:
    for j in 0 ..< parts.len:
      if extra[i] and not extra[j]:
        let ri = parts[i] - floor(parts[i])
        let rj = parts[j] - floor(parts[j])
        if rj > ri + 1e-6 or (rj == ri and j < i):
          return false
  true

suite "distributeExtent: an integer extent split in proportion":

  test "a total below the number of shares is refused with an empty result":
    ck distributeExtent(2, [1.0, 1.0, 1.0]).len == 0
    ck distributeExtent(0, [1.0]).len == 0 and
       distributeExtent(-4, [1.0, 2.0]).len == 0
    var refused = true
    for (total, shares) in sweep():
      if total < shares.len:
        inc lawChecks
        if distributeExtent(total, shares).len != 0: refused = false
    ck refused

  test "the entries sum to the total exactly, one entry per share":
    var oneEach, exact = true
    for (total, shares) in sweep():
      if total >= shares.len:
        inc lawChecks
        let got = distributeExtent(total, shares)
        if got.len != shares.len: oneEach = false
        if sum(got) != total: exact = false
    ck oneEach
    ck exact

  test "every entry is at least one unit, zero and tiny shares included":
    ck distributeExtent(3, [5.0, 0.0, 1.0]) == @[1, 1, 1]
    let zero = distributeExtent(4, [0.0, 1.0])
    ck zero.len == 2 and zero[0] >= 1 and zero[0] + zero[1] == 4
    let tiny = distributeExtent(1000, [1e-9, 1.0])
    ck tiny.len == 2 and tiny[0] >= 1 and tiny[0] + tiny[1] == 1000
    var neverEmpty = true
    for (total, shares) in sweep():
      if total >= shares.len:
        inc lawChecks
        let got = distributeExtent(total, shares)
        if got.len == 0 or min(got) < 1: neverEmpty = false
    ck neverEmpty

  test "the split follows the proportions of the shares":
    ck distributeExtent(4, [3.0, 1.0]) == @[3, 1]
    ck distributeExtent(100, [1.0, 3.0]) == @[25, 75]
    ck distributeExtent(60, [0.5, 0.25, 0.25]) == @[30, 15, 15]
    var proportional = true
    for (total, shares) in sweep():
      let parts = exactParts(total, shares)
      if parts.len > 0:
        inc lawChecks
        if not withinAUnit(distributeExtent(total, shares), parts):
          proportional = false
    ck proportional

  test "leftover units go to the largest remainders first, ties to the lower index":
    ck distributeExtent(10, [1.0, 2.0]) == @[3, 7]
    ck distributeExtent(10, [2.0, 1.0]) == @[7, 3]
    ck distributeExtent(10, [1.0, 1.0, 1.0]) == @[4, 3, 3]
    ck distributeExtent(11, [1.0, 1.0, 1.0]) == @[4, 4, 3]
    ck distributeExtent(90, [0.5, 0.25, 0.25]) == @[45, 23, 22]
    var ordered = true
    for (total, shares) in sweep():
      let parts = exactParts(total, shares)
      if parts.len > 0:
        inc lawChecks
        if not largestRemaindersFirst(distributeExtent(total, shares), parts):
          ordered = false
    ck ordered

  test "a width that comes back gives the same columns":
    var same = true
    for shares in shareLists:
      var widening: seq[seq[int]] = @[]
      for total in 0 .. MaxTotal:
        widening.add distributeExtent(total, shares)
      for total in countdown(MaxTotal, 0):
        inc lawChecks
        if distributeExtent(total, shares) != widening[total]: same = false
    ck same

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions, " (", lawChecks, " law evaluations)"
  check countedAssertions == ExpectedAssertions
