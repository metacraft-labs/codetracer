## The whole-pixel places of a row the browser lays out in fractions
## (`ah_session_views.snapRow`, over `fitExactWidths`), which the GPUI
## initiative bar draws its tabs at (`ah_initiative_tab_bar.barTabPlaces`).
##
## A browser keeps a flex row's widths in fractions of a pixel; gpui rounds
## every length it is given before its layout runs. A view that hands each
## tab its own rounded (or truncated) width loses up to a pixel per tab, and
## the losses add up: the bar's `+N` chip ended 2.4px left of the web's. The
## helper snaps both edges of each item from the exact running total, so:
##
## * every edge is within half a pixel of the exact running sum;
## * the row's end does not drift as the row gets longer;
## * the items are contiguous: each starts `gap` after the one before ends,
##   which is how GPUI places them from their widths;
## * the widths it is given are the browser's: `fitExactWidths` keeps the
##   fractions the whole-pixel `fitWidths` rounds away, and agrees with it
##   once rounded.
##
## No mocks: the helpers are pure arithmetic, called as the view calls them.

import std/[math, unittest]

import ../agent_harbor/ah_session_views

const Gap = 4

proc fractionalWidths(n: int): seq[float] =
  ## `n` widths in the browser's 1/64 px units, each with a fraction that
  ## the old per-tab truncation dropped: the bar's own measurements first
  ## (the active tab, the last tab and a long name at laptop size), then a
  ## deterministic spread over every fraction from 1/64 to 63/64.
  const measured = [321.875, 189.8125, 180.21875, 335.703125, 246.609375]
  for k in 0 ..< n:
    if k < measured.len: result.add measured[k]
    else: result.add 128.0 + float((k * 37) mod 128) + float(1 + (k * 29) mod 63) / 64.0

proc exactEdges(widths: seq[float]; gap: int): seq[tuple[x0, x1: float]] =
  var edge = 0.0
  for w in widths:
    result.add (x0: edge, x1: edge + w)
    edge += w + float(gap)

suite "a fractional row snapped to whole pixels":
  test "every edge is within half a pixel of the exact running sum, at any length":
    for n in 1 .. 64:
      let widths = fractionalWidths(n)
      let placed = snapRow(widths, Gap)
      let exact = exactEdges(widths, Gap)
      check placed.len == n
      for k in 0 ..< n:
        check abs(float(placed[k].x) - exact[k].x0) <= 0.5
        check abs(float(placed[k].x + placed[k].w) - exact[k].x1) <= 0.5

  test "the row's end does not drift with the number of items":
    # A per-item rounding error adds up: after 64 items whose fractions
    # average a half, truncation is ~32px short. Snapped from the running
    # total, the end is the exact end rounded, whatever the count.
    for n in [1, 2, 3, 4, 8, 16, 32, 64]:
      let widths = fractionalWidths(n)
      let placed = snapRow(widths, Gap)
      let exactEnd = exactEdges(widths, Gap)[^1].x1
      let drawnEnd = placed[^1].x + placed[^1].w
      check drawnEnd == int(round(exactEnd))

  test "each item starts a gap after the one before it ends, from the given start":
    let widths = fractionalWidths(12)
    let placed = snapRow(widths, Gap, start = 7)
    check placed[0].x == 7
    for k in 1 ..< placed.len:
      check placed[k].x == placed[k - 1].x + placed[k - 1].w + Gap
    for p in placed: check p.w >= 0

  test "the laptop bar's measured tabs land where the web record puts them":
    # The active tab (321.875 wide at x 0) and the next tab: the web's
    # 325.875 is drawn at 326, not at the 325 a truncated width gave.
    let placed = snapRow([321.875, 189.8125], Gap)
    check placed[0] == (x: 0, w: 322)
    check placed[1].x == 326
    check placed[1].x + placed[1].w == int(round(321.875 + 4 + 189.8125))

  test "an empty row has no places":
    check snapRow(newSeq[float](), Gap).len == 0

suite "the exact flex shrink the row is placed from":
  test "a row that fits keeps its clamped widths, fractions and all":
    let bases = @[321.875, 189.8125, 100.25]
    let lo = @[128.0, 128.0, 128.0]
    let hi = @[384.0, 256.0, 256.0]
    check fitExactWidths(bases, lo, hi, 2000.0, float(Gap)) == @[321.875, 189.8125, 128.0]

  test "a full row shrinks in proportion to the bases and fills the budget exactly":
    let bases = @[300.5, 200.25, 150.125]
    let lo = @[0.0, 0.0, 0.0]
    let hi = @[Inf, Inf, Inf]
    let budget = 500.0
    let got = fitExactWidths(bases, lo, hi, budget, float(Gap))
    var total = float(Gap * 2)
    for w in got: total += w
    check abs(total - budget) < 1e-6
    check abs(got[0] / got[1] - bases[0] / bases[1]) < 1e-9

  test "a tab held at its minimum is frozen and the others share the rest":
    let bases = @[400.0, 140.0]
    let lo = @[128.0, 128.0]
    let hi = @[Inf, Inf]
    let got = fitExactWidths(bases, lo, hi, 400.0, float(Gap))
    check got[1] == 128.0
    check abs(got[0] - (400.0 - 128.0 - float(Gap))) < 1e-9

  test "rounded, it is the whole-pixel fit the session strip uses":
    let widths = @[300, 200, 150, 170]
    let budget = 700
    let whole = fitWidths(widths, budget, 128, Gap)
    var lo, hi, bases: seq[float]
    for w in widths:
      bases.add float(w)
      lo.add 128.0
      hi.add Inf
    let exact = fitExactWidths(bases, lo, hi, float(budget), float(Gap))
    var sumWhole = 0
    var sumExact = 0.0
    for k in 0 ..< widths.len:
      check abs(float(whole[k]) - exact[k]) < 1.0
      sumWhole += whole[k]
      sumExact += exact[k]
    check sumWhole == int(round(sumExact))
