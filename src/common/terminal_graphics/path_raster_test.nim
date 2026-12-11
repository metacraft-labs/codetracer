## path_raster_test.nim — PLAT-48 deliverable 4's path rasteriser, asserted
## against the rules SVG gives for what it draws.
##
## `path_raster.nim` states what it supports "exactly": the path commands
## `M L H V C S Q T A Z`, absolute and relative, with implicit repeats;
## non-zero fill; strokes with butt or round caps; `viewBox` mapping with
## `xMidYMid meet`; 4x4 supersampling. The desktop's own marks exercise part
## of that (`frontend/viewmodel/tests/unit/test_plat48_topbar_models.nim`
## draws every one of them). This file asserts the rest, each against the rule
## SVG 1.1 gives for it — the path grammar and commands
## (https://www.w3.org/TR/SVG11/paths.html) and the arc implementation notes
## (https://www.w3.org/TR/SVG11/implnote.html#ArcImplementationNotes) — with
## the expected points and pixels worked out in the comments rather than read
## back from the rasteriser.
##
## ## NO MOCKS, AND NONE IS JUSTIFIED
##
## Metacraft policy asks that every mock be justified in a test file's header.
## There is none: the subject is a pure function from strings and numbers to
## points or to a raster, and every case calls it.
##
## ## COUNTED ASSERTIONS (Verification-Harness-Traps §4c)
##
## Every assertion goes through `ck`/`ckEq`, which are TEMPLATES and not procs
## (§13). A whole-run check after the last test asserts the tally against a
## number written from a run.

import std/[math, unittest]
import ../assertion_tally

import ./raster
import ./path_raster

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

template ckEq(a, b: untyped) =
  inc countedAssertions
  check a == b

const ExpectedAssertions = 48
  ## Written from a run. See the whole-run check at the end of the file.

type Polyline = seq[tuple[x, y: float]]

const
  Ink = Rgb(r: 255, g: 255, b: 255)
  Ground = Rgb(r: 0, g: 0, b: 0)
  Box = "0 0 16 16"
    ## A 16-unit viewBox drawn at 16x16 pixels: one unit is one pixel.

func minY(poly: Polyline): float =
  result = Inf
  for p in poly:
    result = min(result, p.y)

func maxY(poly: Polyline): float =
  result = -Inf
  for p in poly:
    result = max(result, p.y)

func near(a, b: float; tolerance: float): bool = abs(a - b) <= tolerance

suite "PLAT-48: path data, command by command":

  test "a moveto's extra pairs are linetos of the same case":
    # SVG 1.1 §8.3.2: "If a moveto is followed by multiple pairs of
    # coordinates, the subsequent pairs are treated as implicit lineto
    # commands", relative after `m` and absolute after `M`.
    ckEq parsePath("m10 10 5 0 0 5"),
         @[@[(x: 10.0, y: 10.0), (x: 15.0, y: 10.0), (x: 15.0, y: 15.0)]]
    ckEq parsePath("M10 10 5 0 0 5"),
         @[@[(x: 10.0, y: 10.0), (x: 5.0, y: 0.0), (x: 0.0, y: 5.0)]]

  test "after a closepath the current point is the subpath's start":
    # SVG 1.1 §8.3.3: after `Z` the next subpath starts at the closed
    # subpath's initial point, so a relative `m` after `z` is measured from
    # (1, 1), not from the last point drawn, (4, 4).
    let polys = parsePath("M1 1 L4 1 L4 4 Z m2 0 l1 0")
    ckEq polys.len, 2
    ckEq polys[0], @[(x: 1.0, y: 1.0), (x: 4.0, y: 1.0), (x: 4.0, y: 4.0),
                     (x: 1.0, y: 1.0)]
    ckEq polys[1], @[(x: 3.0, y: 1.0), (x: 4.0, y: 1.0)]

  test "a cubic reaches the extremum its four points define":
    # From (0, 0) through controls (0, 10) and (10, 20) to (10, 0):
    # y(t) = 30t(1 - t)(1 + t), whose maximum is 20 / sqrt(3) = 11.547 at
    # t = 1 / sqrt(3). A curve that read its first control in place of its
    # second would peak at 7.5.
    let peak = maxY(parsePath("M0 0 C0 10 10 20 10 0")[0])
    checkpoint($peak)
    ck peak > 11.3 and peak <= 20 / sqrt(3.0) + 1e-9

  test "S reflects the previous cubic's second control point":
    # §8.3.6: S's first control point "is assumed to be the reflection of the
    # second control point on the previous command relative to the current
    # point". After `C0 10 10 10 10 0` that is (10, -10), so `S20 -10 20 0`
    # dips to y = -30 t (1 - t), -7.5 at t = 1/2; without the reflection the
    # first control would be the current point and the dip only -4.44.
    let dip = minY(parsePath("M0 0 C0 10 10 10 10 0 S20 -10 20 0")[0])
    checkpoint($dip)
    ck dip > -7.5 - 1e-9 and dip < -7.3

  test "T reflects the previous quadratic's control point":
    # §8.3.7: after `Q5 10 10 0` the reflected control is (15, -10), so
    # `T20 0` dips to -5 at x = 15; without the reflection the control would
    # be the current point and the segment the straight line y = 0.
    let dip = minY(parsePath("M0 0 Q5 10 10 0 T20 0")[0])
    checkpoint($dip)
    ck dip > -5.0 - 1e-9 and dip < -4.8

suite "PLAT-48: elliptical arcs, per SVG's implementation notes":

  test "the sweep flag picks the side an arc passes":
    # F.6.2: sweep-flag 1 draws the arc in the "positive-angle" direction,
    # clockwise on a y-down screen. From (0, 0) to (10, 0) on a radius of 5
    # (a half circle about (5, 0)) it passes through (5, -5); sweep-flag 0
    # passes through (5, 5).
    let positive = parsePath("M0 0 A5 5 0 0 1 10 0")[0]
    ck near(minY(positive), -5.0, 1e-6)
    ck maxY(positive) <= 1e-9
    let negative = parsePath("M0 0 A5 5 0 0 0 10 0")[0]
    ck near(maxY(negative), 5.0, 1e-6)
    ck minY(negative) >= -1e-9
    ck near(positive[^1].x, 10.0, 1e-9) and near(positive[^1].y, 0.0, 1e-9)

  test "the large-arc and sweep flags pick the centre":
    # From (0, 0) to (10, 10) on a radius of 10 the two candidate centres are
    # (0, 10) and (10, 0). F.6.5: the centre's sign is + when the two flags
    # differ, which for large-arc 0 and sweep 1 is (0, 10): the quarter circle
    # that stays inside the square the two points span. The other centre's
    # positive sweep would be the three-quarter circle round (10, 0).
    let quarter = parsePath("M0 0 A10 10 0 0 1 10 10")[0]
    var offCircle, outside = 0
    for p in quarter:
      if not near(hypot(p.x - 0.0, p.y - 10.0), 10.0, 1e-6):
        inc offCircle
      if p.x < -1e-9 or p.x > 10 + 1e-9 or p.y < -1e-9 or p.y > 10 + 1e-9:
        inc outside
    ck quarter.len > 2
    ckEq offCircle, 0
    ckEq outside, 0

  test "a zero radius is a straight line to the endpoint":
    # F.6.2: "If rx = 0 or ry = 0 then this arc is treated as a straight line
    # segment (a 'lineto') joining the endpoints."
    ckEq parsePath("M0 0 A0 5 0 0 1 10 0"),
         @[@[(x: 0.0, y: 0.0), (x: 10.0, y: 0.0)]]

  test "radii too small to reach the endpoint are scaled up until they do":
    # F.6.6: radii that cannot span the endpoints are scaled up uniformly
    # until there is exactly one solution, the half ellipse. A radius of 1
    # between points 10 apart becomes 5: the arc ends at (10, 0) and passes
    # through (5, -5).
    let arc = parsePath("M0 0 A1 1 0 0 1 10 0")[0]
    ck near(arc[^1].x, 10.0, 1e-6) and near(arc[^1].y, 0.0, 1e-6)
    ck near(minY(arc), -5.0, 1e-6)

suite "PLAT-48: painting":

  test "a butt cap ends flush and a round cap half a width further":
    # A stroke 4 units wide from (4, 8) to (12, 8). Pixel (3, 7) — x 3..4,
    # y 7..8 — lies wholly within 2 units of the end (4, 8), so a round cap
    # covers it and a butt cap leaves it alone; pixel (4, 7) is on the stroke
    # either way. The far end mirrors it.
    proc stroke(roundCaps: bool): RgbaImage =
      rasterizeShapes([MarkShape(d: "M4 8 L12 8", stroked: true,
                                 strokeWidth: 4.0, roundCaps: roundCaps)],
                      Box, 16, 16, Ink, Ground)
    let rounded = stroke(true)
    let butt = stroke(false)
    ckEq rounded.pixelAt(3, 7), Ink
    ckEq rounded.pixelAt(12, 8), Ink
    ckEq butt.pixelAt(3, 7), Ground
    ckEq butt.pixelAt(12, 8), Ground
    ckEq butt.pixelAt(4, 7), Ink
    ckEq butt.pixelAt(11, 8), Ink

  test "the viewBox is centred in a raster of another shape":
    # `xMidYMid meet` (SVG 1.1 §7.8): a 16-unit box in a 32x16 raster is
    # scaled by 1 and centred, so it spans pixels 8..23 and the margins are
    # ground; in a 16x32 raster it spans rows 8..23.
    let square = [MarkShape(d: "M0 0H16V16H0Z")]
    let wide = rasterizeShapes(square, Box, 32, 16, Ink, Ground)
    ckEq wide.pixelAt(7, 8), Ground
    ckEq wide.pixelAt(8, 8), Ink
    ckEq wide.pixelAt(23, 8), Ink
    ckEq wide.pixelAt(24, 8), Ground
    let tall = rasterizeShapes(square, Box, 16, 32, Ink, Ground)
    ckEq tall.pixelAt(8, 7), Ground
    ckEq tall.pixelAt(8, 8), Ink
    ckEq tall.pixelAt(8, 23), Ink
    ckEq tall.pixelAt(8, 24), Ground

  test "an edge a quarter into a pixel shades it a quarter":
    # 4x4 supersampling: the edge x = 8.25 leaves one column of pixel 8's
    # sixteen samples (x = 8.125) inside the shape, so its coverage is 1/4
    # and its colour round(255 / 4) = 64. One sample per pixel would leave
    # it ground.
    let img = rasterizeShapes([MarkShape(d: "M0 0H8.25V16H0Z")], Box, 16, 16,
                              Ink, Ground)
    ckEq img.pixelAt(7, 8), Ink
    ckEq img.pixelAt(8, 8), Rgb(r: 64, g: 64, b: 64)
    ckEq img.pixelAt(9, 8), Ground

  test "the samples sit symmetrically in each pixel":
    # So a mark symmetric about the box's centre line is drawn symmetric.
    # The rectangle x 4.1..11.9 has edges between sample positions; with the
    # samples at the centres of a pixel's sixteen sub-squares, pixels 4 and
    # 11 are both wholly covered. Samples shifted towards a corner would cover
    # one of them by three quarters and the other wholly.
    let img = rasterizeShapes([MarkShape(d: "M4.1 4H11.9V12H4.1Z")], Box,
                              16, 16, Ink, Ground)
    var asymmetric = 0
    for y in 0 ..< 16:
      for x in 0 ..< 16:
        if img.pixelAt(x, y) != img.pixelAt(15 - x, y):
          inc asymmetric
    ckEq asymmetric, 0
    ckEq img.pixelAt(4, 8), Ink
    ckEq img.pixelAt(3, 8), Ground

  test "a transparent ground carries the ink's coverage in alpha":
    # `rasterizeShapes`: "`groundAlpha = 0` gives a transparent ground (the
    # ink's coverage is then the alpha channel)" — opaque inside, clear
    # outside, a quarter-covered edge a quarter opaque, and the colour the
    # ink's throughout.
    let img = rasterizeShapes([MarkShape(d: "M4 4H8.25V12H4Z")], Box, 16, 16,
                              Ink, Ground, groundAlpha = 0)
    ckEq img.alphaAt(6, 8), 255'u8
    ckEq img.alphaAt(8, 8), 64'u8
    ckEq img.alphaAt(2, 8), 0'u8
    ckEq img.pixelAt(2, 8), Ink

suite "PLAT-48: colours":

  test "a colour is read with or without its '#'":
    # `parseHexRgb`: "`#rrggbb` (or `rrggbb`) as an `Rgb`; black for anything
    # else".
    ckEq parseHexRgb("ff8000"), rgb(255, 128, 0)
    ckEq parseHexRgb("#ff8000"), rgb(255, 128, 0)
    ckEq parseHexRgb("#ff80"), rgb(0, 0, 0)
    ckEq parseHexRgb("zz8000"), rgb(0, 0, 0)

whenEveryTestRan "every assertion in this file ran":
  # Verification-Harness-Traps §4c. A branch that returned early, a loop that
  # skipped a member or a `continue` that dropped a case cannot reach this
  # line with the right count.
  echo "CHECKS: " & $countedAssertions
  ckEq countedAssertions, ExpectedAssertions
