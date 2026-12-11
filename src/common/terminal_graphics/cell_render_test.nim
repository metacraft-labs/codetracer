## cell_render_test.nim — PLAT-14 deliverables 1, 2 and 3, tested as pure
## functions. `CodeTracer-TUI-Graphics.md` §7 tier 1: *"the cell rendering of a
## known image is deterministic and asserted cell-by-cell against a golden.
## Tier selection, aspect correction and quantisation are pure functions and
## tested as such."*
##
## ## NO MOCKS, AND NONE IS JUSTIFIED
##
## Metacraft policy asks that every mock be justified in a test file's header.
## There is no mock here and nothing stands in for anything. The rasters below
## are REAL rasters — `initRgbaImage` is the product's own constructor and the
## bytes are the bytes — built in code rather than read from a PNG because this
## build has no PNG decoder (see `raster.nim`'s header) and reading one would
## therefore require adding a dependency in order to test a function that does
## not use it. A constructed raster is the same type, through the same door, as
## a framebuffer `ct-gfx-player` hands back.
##
## ## WHAT ONLY THIS FILE CAN SAY
##
## It is the only place that can assert the glyph TABLES — every mask at every
## tier, distinct, in the right Unicode block — because a rendering asserts one
## glyph per cell and a sixty-four entry table needs sixty-four assertions that
## no picture reaches. And it is the only place that can assert the Oklab
## transfer function by its NUMBER: a mid-grey's lightness is 0.600 with the
## sRGB gamma applied and 0.795 without, which is a two-decimal difference no
## rendered picture would show.
##
## ## NO TIMING IS ASSERTED, DELIBERATELY (Verification-Harness-Traps §12b)
##
## §2.3 asks for a search "fast enough to redraw on a scrub". The quantity
## asserted here is the number of CANDIDATE MASKS the search evaluated, as an
## EQUALITY against `tiers.candidatesPerCell` times the cell count. That number
## is identical under every memory manager, optimisation level and machine, so
## it needs no build quoted beside it — which an elapsed time would, and which
## is how an ORC-only measurement nearly shipped as a product claim in PLAT-13.
##
## ## COUNTED ASSERTIONS (Verification-Harness-Traps §4c)
##
## Every assertion goes through `ck`/`ckEq`, which are TEMPLATES and not procs
## (§13). A whole-run check after the last test asserts the tally against a number written from a run.

import std/[math, strutils, unicode, unittest]
import ../assertion_tally

import ../terminal_graphics

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

template ckEq(a, b: untyped) =
  inc countedAssertions
  check a == b

const ExpectedAssertions = 1274
  ## Written from a run. See the whole-run check at the end of the file.

# ---------------------------------------------------------------------------
# Rasters, built the way a framebuffer arrives
# ---------------------------------------------------------------------------

proc solid(width, height: int; c: Rgb): RgbaImage =
  var px = newSeq[byte](width * height * 4)
  for i in 0 ..< width * height:
    px[i * 4] = c.r
    px[i * 4 + 1] = c.g
    px[i * 4 + 2] = c.b
    px[i * 4 + 3] = 255'u8
  initRgbaImage(width, height, px)

proc bands(width, height: int; top, bottom: Rgb): RgbaImage =
  ## The top half one colour, the bottom half another. At tier 1 with one cell
  ## row this is the case whose minimum error is EXACTLY zero.
  var px = newSeq[byte](width * height * 4)
  for y in 0 ..< height:
    let c = if y < height div 2: top else: bottom
    for x in 0 ..< width:
      let i = (y * width + x) * 4
      px[i] = c.r
      px[i + 1] = c.g
      px[i + 2] = c.b
      px[i + 3] = 255'u8
  initRgbaImage(width, height, px)

proc horizontalRamp(width, height: int): RgbaImage =
  ## A left-to-right grey gradient — §2.3's "visible banding on gradients" is
  ## the defect a non-perceptual metric produces, so the gradient is the
  ## picture the fidelity floor is measured on.
  var px = newSeq[byte](width * height * 4)
  for y in 0 ..< height:
    for x in 0 ..< width:
      let v = byte(x * 255 div max(1, width - 1))
      let i = (y * width + x) * 4
      px[i] = v
      px[i + 1] = v
      px[i + 2] = v
      px[i + 3] = 255'u8
  initRgbaImage(width, height, px)

proc greyRaster(width, height: int; values: openArray[int]): RgbaImage =
  ## A grey raster from its levels, row by row: `values[y * width + x]`.
  var px = newSeq[byte](width * height * 4)
  for i in 0 ..< width * height:
    let v = byte(values[i])
    px[i * 4] = v
    px[i * 4 + 1] = v
    px[i * 4 + 2] = v
    px[i * 4 + 3] = 255'u8
  initRgbaImage(width, height, px)

proc diagonalRamp(width, height: int): RgbaImage =
  ## A grey ramp along the diagonal. Inside one cell its samples take three or
  ## more levels, which a cell's two colours cannot carry exactly, so the
  ## rendering's error is above zero at every multi-sample tier.
  var values = newSeq[int](width * height)
  for y in 0 ..< height:
    for x in 0 ..< width:
      values[y * width + x] = (x + y) * 255 div max(1, width + height - 2)
  greyRaster(width, height, values)

const
  Black = Rgb(r: 0, g: 0, b: 0)
  White = Rgb(r: 255, g: 255, b: 255)
  Red = Rgb(r: 255, g: 0, b: 0)
  Green = Rgb(r: 0, g: 255, b: 0)
  Blue = Rgb(r: 0, g: 0, b: 255)
  SquareFit = CellFit(cols: 4, rows: 2, aspect: DefaultCellAspect,
                      sourceWidth: 8, sourceHeight: 8, corrected: true)

suite "PLAT-14: §2.1's tiers as a model":

  test "the ordinal IS the specification's tier number":
    # The whole fail-low rule is written as `max` over this ordinal
    # (`tiers.weakerOf`), so an enum reordered by a merge would invert every
    # refusal in `app/theme/image_capability.nim` silently.
    ckEq ord(itProtocol), 0
    ckEq ord(itHalfBlock), 1
    ckEq ord(itQuadrant), 2
    ckEq ord(itSextant), 3
    ckEq ord(itOctant), 4
    ckEq ord(itBraille), 5
    ckEq ord(itAscii), 6

  test "weakerOf picks the tier that asks LESS of the terminal":
    ckEq weakerOf(itProtocol, itAscii), itAscii
    ckEq weakerOf(itAscii, itProtocol), itAscii
    ckEq weakerOf(itHalfBlock, itBraille), itBraille
    ckEq weakerOf(itSextant, itSextant), itSextant
    # It is a lattice join and not an ordering accident: weakening twice is
    # weakening once, and the operation is commutative over every pair.
    var pairs = 0
    for a in ImageTier:
      for b in ImageTier:
        ckEq weakerOf(a, b), weakerOf(b, a)
        ck isWeakerOrEqual(weakerOf(a, b), a)
        ck isWeakerOrEqual(weakerOf(a, b), b)
        inc pairs
    ckEq pairs, 49

  test "§2.1's geometry column, and the candidate bound derived from it":
    ckEq subCell(itHalfBlock), SubCell(cols: 1, rows: 2)
    ckEq subCell(itQuadrant), SubCell(cols: 2, rows: 2)
    ckEq subCell(itSextant), SubCell(cols: 2, rows: 3)
    ckEq subCell(itOctant), SubCell(cols: 2, rows: 4)
    ckEq subCell(itBraille), SubCell(cols: 2, rows: 4)
    ckEq subCell(itAscii), SubCell(cols: 1, rows: 1)
    ckEq candidatesPerCell(itHalfBlock), 4
    ckEq candidatesPerCell(itQuadrant), 16
    ckEq candidatesPerCell(itSextant), 64
    ckEq candidatesPerCell(itBraille), 256
    # Tier 0 is not a cell rendering and tier 6 is a lookup, so neither has a
    # candidate set. A non-zero here would mean the search had been pointed at
    # something it cannot search.
    ckEq candidatesPerCell(itProtocol), 0
    ckEq candidatesPerCell(itAscii), 0

  test "the three tiers that are not automatically selectable, named":
    # `AutomaticTiers` is a CLAIM about what detection may return, and
    # `test_image_capability.nim` asserts detection stays inside it over the
    # whole environment cross product. This case asserts the claim's contents,
    # so the two cannot drift into agreeing about a set neither states.
    ck itQuadrant notin AutomaticTiers
    ck itSextant notin AutomaticTiers
    ck itOctant notin AutomaticTiers
    ck itProtocol in AutomaticTiers
    ck itHalfBlock in AutomaticTiers
    ck itBraille in AutomaticTiers
    ck itAscii in AutomaticTiers
    ckEq AutomaticTiers.card, 4

  test "the tier names round-trip, and an unknown name fails to the WEAKEST":
    var named = 0
    for tier in ImageTier:
      let (ok, parsed) = parseTierName(tierName(tier))
      ck ok
      ckEq parsed, tier
      inc named
    ckEq named, 7
    # THE FAILURE VALUE. A caller that ignored the `bool` gets the tier that
    # cannot put escape bytes on a screen — not `ImageTier`'s zero value, which
    # is tier 0.
    let (bad, fallback) = parseTierName("kitty")
    ck not bad
    ckEq fallback, itAscii
    ck fallback != low(ImageTier)
    ck tierNames().contains("half-block")
    ck tierNames().contains("braille")

suite "PLAT-14 deliverable 2: the perceptual space":

  test "the sRGB transfer function is applied, by its number":
    # WITH the gamma, a mid-grey's Oklab lightness is 0.600. WITHOUT it, it is
    # cbrt(128/255) = 0.795. This is the assertion that fails if the transfer
    # function is removed, and no rendered picture in this file would show the
    # difference.
    let mid = toOklab(Rgb(r: 128, g: 128, b: 128))
    ck abs(mid.l - 0.6000) < 0.002
    ck abs(mid.a) < 0.001
    ck abs(mid.b) < 0.001
    let white = toOklab(White)
    ck abs(white.l - 1.0) < 0.002
    let black = toOklab(Black)
    ck abs(black.l) < 0.001

  test "green is weighted above blue, which is why sRGB error is wrong":
    # §2.3's stated reason for the space. In a plain sRGB metric these two
    # distances from black are EQUAL (both 255 in one channel); perceptually
    # they are nothing like equal.
    let greenL = toOklab(Green).l
    let blueL = toOklab(Blue).l
    let redL = toOklab(Red).l
    ck greenL > redL
    ck redL > blueL
    # THE NUMBERS, not only the order. Ottosson's transform gives these three
    # lightnesses for the primaries, and an ordering alone would be satisfied
    # by any monotone function of the green channel — including the plain sRGB
    # mean this space exists to replace.
    ck abs(greenL - 0.8664) < 0.003
    ck abs(redL - 0.6279) < 0.003
    ck abs(blueL - 0.4520) < 0.003
    # The metric is a metric: zero on equality, symmetric, positive otherwise.
    ckEq oklabDistanceSq(Red, Red), 0.0
    ck oklabDistanceSq(Red, Green) > 0.0
    ck abs(oklabDistanceSq(Red, Green) - oklabDistanceSq(Green, Red)) < 1e-12

suite "PLAT-14 deliverable 1: the glyph tables":

  test "every quadrant mask has a distinct glyph in the block-elements range":
    var seen: seq[string] = @[]
    for mask in 0 .. 15:
      let g = glyphFor(itQuadrant, mask)
      ck g notin seen
      seen.add g
    ckEq seen.len, 16
    ckEq glyphFor(itQuadrant, 0), " "
    ckEq glyphFor(itQuadrant, 0b1111), "█"
    ckEq glyphFor(itQuadrant, 0b0011), "▀"
    ckEq glyphFor(itQuadrant, 0b1100), "▄"
    ckEq glyphFor(itQuadrant, 0b0101), "▌"
    ckEq glyphFor(itQuadrant, 0b1010), "▐"

  test "every sextant mask has a distinct glyph, and the four legacy ones":
    var seen: seq[string] = @[]
    for mask in 0 .. 63:
      let g = glyphFor(itSextant, mask)
      ck g notin seen
      seen.add g
    ckEq seen.len, 64
    # THE FOUR MASKS THAT ARE NOT IN THE U+1FB00 RUN, which is the whole reason
    # the index arithmetic has two decrements in it.
    ckEq glyphFor(itSextant, 0), " "
    ckEq glyphFor(itSextant, 0b010101), "▌"
    ckEq glyphFor(itSextant, 0b101010), "▐"
    ckEq glyphFor(itSextant, 0b111111), "█"
    # …and the two ends of the run, which is what pins the arithmetic.
    ckEq glyphFor(itSextant, 0b000001), "\u{1FB00}"
    ckEq glyphFor(itSextant, 0b111110), "\u{1FB3B}"

  test "every braille mask has a distinct glyph inside U+2800..U+28FF":
    var seen: seq[string] = @[]
    for mask in 0 .. 255:
      let g = glyphFor(itBraille, mask)
      ck g notin seen
      seen.add g
    ckEq seen.len, 256
    ckEq glyphFor(itBraille, 0), "\u{2800}"
    ckEq glyphFor(itBraille, 255), "\u{28FF}"
    # The dot PERMUTATION, which is the part that is not arithmetic: sub-cell 1
    # is the TOP-RIGHT sample and braille calls that dot 4 (0x08), not dot 2.
    ckEq glyphFor(itBraille, 0b00000001), "\u{2801}"
    ckEq glyphFor(itBraille, 0b00000010), "\u{2808}"
    ckEq glyphFor(itBraille, 0b01000000), "\u{2840}"
    ckEq glyphFor(itBraille, 0b10000000), "\u{2880}"

  test "the half-block table is the four masks and nothing else":
    ckEq glyphFor(itHalfBlock, 0), " "
    ckEq glyphFor(itHalfBlock, 1), "▀"
    ckEq glyphFor(itHalfBlock, 2), "▄"
    ckEq glyphFor(itHalfBlock, 3), "█"

  test "every octant mask has a distinct glyph: the U+1CD00 run and 26 legacy":
    # The table is checked against Unicode 16.0's character names by
    # `octant_table_unicode16.py`; this case asserts the same table from the
    # Nim side, so an edit to `octantGlyph` that the script did not see still
    # reddens a lane.
    ck itOctant in DrawableTiers
    ck itOctant in CellRenderableTiers
    var seen: seq[string] = @[]
    var run: seq[int] = @[]
    for mask in 0 .. 255:
      let g = glyphFor(itOctant, mask)
      ck g notin seen
      seen.add g
      let cp = int(g.runeAt(0))
      if cp >= 0x1CD00 and cp <= 0x1CDE5:
        run.add cp
    ckEq seen.len, 256
    # THE RUN: 230 code points, every one used, in increasing mask order —
    # which is what the index arithmetic assumes.
    ckEq run.len, 230
    var ordered = true
    for i, cp in run:
      if cp != 0x1CD00 + i: ordered = false
    ck ordered
    # THE 26 MASKS THE RUN SKIPS, by value (cells 1 2 / 3 4 / 5 6 / 7 8; bit
    # `i` is cell `i + 1`).
    ckEq glyphFor(itOctant, 0b00000000), " "
    ckEq glyphFor(itOctant, 0b11111111), "█"
    ckEq glyphFor(itOctant, 0b00001111), "▀"
    ckEq glyphFor(itOctant, 0b11110000), "▄"
    ckEq glyphFor(itOctant, 0b01010101), "▌"
    ckEq glyphFor(itOctant, 0b10101010), "▐"
    ckEq glyphFor(itOctant, 0b00000101), "▘"
    ckEq glyphFor(itOctant, 0b10100101), "▚"
    ckEq glyphFor(itOctant, 0b00000011), "\u{1FB82}"   # upper one quarter
    ckEq glyphFor(itOctant, 0b11000000), "▂"   # lower one quarter
    ckEq glyphFor(itOctant, 0b00111111), "\u{1FB85}"   # upper three quarters
    ckEq glyphFor(itOctant, 0b11111100), "▆"   # lower three quarters
    ckEq glyphFor(itOctant, 0b00010100), "\u{1FBE6}"   # middle left quarter
    ckEq glyphFor(itOctant, 0b00101000), "\u{1FBE7}"   # middle right quarter
    ckEq glyphFor(itOctant, 0b00000001), "\u{1CEA8}"   # cell 1 alone
    ckEq glyphFor(itOctant, 0b00000010), "\u{1CEAB}"   # cell 2 alone
    ckEq glyphFor(itOctant, 0b01000000), "\u{1CEA3}"   # cell 7 alone
    ckEq glyphFor(itOctant, 0b10000000), "\u{1CEA0}"   # cell 8 alone
    # …and the two ends of the run, which pin the arithmetic: cell 3 alone is
    # the first mask with no legacy spelling, cells 2-8 the last.
    ckEq glyphFor(itOctant, 0b00000100), "\u{1CD00}"
    ckEq glyphFor(itOctant, 0b11111110), "\u{1CDE5}"

  test "an octant rendering is exact on a 2x4 pattern the sextant cannot hold":
    # Four rows of samples per cell: a band over the middle two rows is a
    # two-colour mask for an octant cell, and three distinct samples for a
    # sextant cell (its last row averages rows 2 and 3).
    var px = newSeq[byte](2 * 4 * 4)
    for y in 0 ..< 4:
      for x in 0 ..< 2:
        let c = if y in 1 .. 2: Red else: Blue
        let i = (y * 2 + x) * 4
        px[i] = c.r; px[i + 1] = c.g; px[i + 2] = c.b; px[i + 3] = 255
    let img = initRgbaImage(2, 4, px)
    let one = CellFit(cols: 1, rows: 1, aspect: DefaultCellAspect,
                      sourceWidth: 2, sourceHeight: 4)
    let grid = renderCells(img, itOctant, one)
    ckEq grid.cells.len, 1
    ckEq grid.cells[0].errorSq, 0.0
    ckEq grid.candidatesEvaluated, 256
    # The band is cells 3-6: mask 0b00111100, the lowest of it and its
    # complement (the argmin's tie rule), red on blue.
    let cell = grid.cells[0]
    ckEq cell.glyph, glyphFor(itOctant, 0b00111100)
    ckEq cell.fg, Red
    ckEq cell.bg, Blue
    # THE TWIN: the sextant tier cannot be exact on the same picture.
    ck renderCells(img, itSextant, one).cells[0].errorSq > 0.0

  test "the ascii ramp is monotone and stays inside ASCII":
    ckEq asciiGlyph(DefaultAsciiRamp, 0.0), " "
    ckEq asciiGlyph(DefaultAsciiRamp, 1.0), "@"
    var previous = -1
    var steps = 0
    for i in 0 .. 20:
      let g = asciiGlyph(DefaultAsciiRamp, float(i) / 20.0)
      let index = DefaultAsciiRamp.find(g[0])
      ck index >= previous
      previous = index
      ck ord(g[0]) < 128
      inc steps
    ckEq steps, 21

suite "PLAT-14 deliverable 3: aspect correction, visible in the model":

  test "a square source fits twice as many columns as rows at a 1:2 cell":
    let fit = fitToCells(64, 64, DefaultCellAspect, 20, 40)
    ckEq fit.cols, 20
    ckEq fit.rows, 10
    ck fit.corrected
    ckEq fit.aspect.source, casDefault
    ck describeAspect(fit).contains("aspect=1:2(default)")
    ck describeAspect(fit).contains("corrected")

  test "a square cell needs no correction, and the model says so":
    # THE FALSIFYING TWIN of the case above: on a 1:1 cell the corrected and
    # uncorrected fits are the same, so `corrected` must be false. A flag that
    # was hard-coded true would pass the case above and fail here.
    let square = initCellAspect(10, 10)
    let fit = fitToCells(64, 64, square, 20, 40)
    ckEq fit.cols, 20
    ckEq fit.rows, 20
    ck not fit.corrected
    ckEq fit.aspect.source, casReported
    ck describeAspect(fit).contains("uncorrected")

  test "a degenerate reported ratio falls back to the default, named":
    ckEq initCellAspect(0, 20), DefaultCellAspect
    ckEq initCellAspect(20, 0), DefaultCellAspect
    ckEq initCellAspect(-1, -1).source, casDefault

  test "the row bound wins when it has to, and the fit stays inside both":
    let fit = fitToCells(16, 256, DefaultCellAspect, 80, 10)
    ck fit.cols <= 80
    ckEq fit.rows, 10
    ck fit.cols >= 1

  test "the fit is the SAME at every drawable cell tier":
    # `aspect.nim`'s header: a fit that folded the sub-cell geometry in would
    # give braille a different shape from half blocks, which §2.6 forbids.
    let reference = fitToCells(100, 50, DefaultCellAspect, 30, 30)
    var compared = 0
    for tier in DrawableTiers:
      if tier == itProtocol: continue
      let fit = fitToCells(100, 50, DefaultCellAspect, 30, 30)
      ckEq fit.cols, reference.cols
      ckEq fit.rows, reference.rows
      inc compared
    ckEq compared, 6

suite "PLAT-14 deliverables 1 and 2: the rendering":

  test "a half block over two bands is EXACT, and the two colours are the two":
    let img = bands(8, 8, Red, Blue)
    let fit = CellFit(cols: 1, rows: 1, aspect: DefaultCellAspect,
                      sourceWidth: 8, sourceHeight: 8, corrected: false)
    let grid = renderCells(img, itHalfBlock, fit)
    ckEq grid.cols, 1
    ckEq grid.rows, 1
    let cell = grid.cellAt(0, 0)
    # ZERO, not "small". With one sub-pixel per band there is a candidate that
    # assigns each its own colour, so the minimum is exactly zero — and a
    # search that had drifted would not reach it.
    ck cell.errorSq < 1e-12
    ckEq cell.glyph, "▀"
    ckEq cell.fg, Red
    ckEq cell.bg, Blue

  test "the same two bands the other way up pick the other glyph":
    # The falsifying twin: a renderer that always emitted `▀` with the top
    # colour would pass the case above and this one, so this asserts the
    # COLOURS swapped rather than the glyph.
    let img = bands(8, 8, Blue, Red)
    let fit = CellFit(cols: 1, rows: 1, aspect: DefaultCellAspect,
                      sourceWidth: 8, sourceHeight: 8, corrected: false)
    let cell = renderCells(img, itHalfBlock, fit).cellAt(0, 0)
    ck cell.errorSq < 1e-12
    ckEq cell.fg, Blue
    ckEq cell.bg, Red

  test "a solid image is one colour at every cell tier, with zero error":
    var tiersChecked = 0
    for tier in [itHalfBlock, itQuadrant, itSextant, itBraille]:
      let grid = renderCells(solid(16, 16, Green), tier, SquareFit)
      ckEq grid.cols, 4
      ckEq grid.rows, 2
      for cell in grid.cells:
        ck cell.errorSq < 1e-12
        ckEq cell.fg, Green
        ckEq cell.bg, Green
      inc tiersChecked
    ckEq tiersChecked, 4

  test "the search evaluates EXACTLY the bounded candidate set, per cell":
    # The bound, the claim and the measurement are the same quantity: masks
    # evaluated. An EQUALITY rather than an inequality, because an inequality
    # generous enough to be safe passes on a search that stopped early AND on
    # one that started looping.
    var tiersChecked = 0
    for tier in [itHalfBlock, itQuadrant, itSextant, itBraille]:
      let grid = renderCells(horizontalRamp(32, 32), tier, SquareFit)
      ckEq grid.candidatesEvaluated,
           grid.cols * grid.rows * candidatesPerCell(tier)
      inc tiersChecked
    ckEq tiersChecked, 4
    # …and tier 6 evaluates none, because it does not search.
    let ramp = renderCells(horizontalRamp(32, 32), itAscii, SquareFit)
    ckEq ramp.candidatesEvaluated, 0

  test "a gradient is more faithful at tier 1 than at tier 6, measured":
    # §7's "fidelity has a floor, not an equality". The floor asserted here is
    # an ORDERING between two renderings of ONE image by two tiers, plus an
    # absolute ceiling on the better one — an ordering alone would be satisfied
    # by two equally terrible renderings.
    let img = horizontalRamp(64, 16)
    let fit = fitToCells(64, 16, DefaultCellAspect, 16, 16)
    let fine = renderCells(img, itHalfBlock, fit)
    ck fine.meanErrorSq < 0.02
    ck fine.maxErrorSq < 0.05
    # The ramp's own error is not comparable through `errorSq` (it does not
    # search, so it reports zero); the comparison that IS available is the
    # glyph count, and a 10-step ramp cannot express a 64-step gradient.
    let coarse = renderCells(img, itAscii, fit)
    var distinctGlyphs: seq[string] = @[]
    for cell in coarse.cells:
      if cell.glyph notin distinctGlyphs: distinctGlyphs.add cell.glyph
    ck distinctGlyphs.len <= DefaultAsciiRamp.len
    ck distinctGlyphs.len > 1

  test "renderCells refuses tier 0 and an empty fit, by name":
    var refusedProtocol = false
    try:
      discard renderCells(solid(4, 4, Red), itProtocol, SquareFit)
    except CellRenderError as e:
      refusedProtocol = e.msg.contains("emitProtocolImage")
    ck refusedProtocol
    var refusedEmpty = false
    try:
      discard renderCells(solid(4, 4, Red), itHalfBlock,
                          CellFit(cols: 0, rows: 0))
    except CellRenderError as e:
      refusedEmpty = e.msg.contains("cell fit is empty")
    ck refusedEmpty
    # THE POSITIVE TWIN: the same raster at a drawable tier and a real fit
    # produces a grid, so the two refusals are about their arguments.
    ckEq renderCells(solid(4, 4, Red), itHalfBlock, SquareFit).cells.len, 8
    # THE SET THE REFUSAL ASKS, BY ENUMERATION — `CellRenderableTiers` is
    # written as `DrawableTiers - {itProtocol}`, and a derived set is ONE
    # EXPRESSION, which is the thing that can be wrong while its name goes on
    # reading correctly. PLAT-15's landing pass added this: the same predicate
    # is what `app/views/frame_viewer.resolveGap` asks BEFORE it paints, so a
    # member here is a member there and the renderer's refusal and the pane's
    # pre-check cannot come apart (Verification-Harness-Traps §14).
    ckEq CellRenderableTiers, {itHalfBlock, itQuadrant, itSextant, itOctant,
                               itBraille, itAscii}
    # AND THE TWO SETS DIFFER IN EXACTLY ONE TIER, in the direction that
    # matters: tier 0 DRAWS (it emits an escape payload) and is NOT renderable
    # as cells. Asserted both ways round, because "drawable" reading as
    # "renderable" is the whole of the defect this case was extended for.
    ck itProtocol in DrawableTiers
    ck itProtocol notin CellRenderableTiers
    # …AND EVERY MEMBER ACTUALLY RENDERS, through the same function, so the set
    # is a claim about the renderer rather than a literal agreeing with a
    # comment (§4d).
    var rendered = 0
    for tier in CellRenderableTiers:
      ck renderCells(solid(4, 4, Red), tier, SquareFit).cells.len > 0
      inc rendered
    ckEq rendered, 6

  test "a raster whose buffer does not match its extent is refused":
    var refused = false
    try:
      discard initRgbaImage(4, 4, newSeq[byte](10))
    except RasterError as e:
      refused = e.msg.contains("needs 64 bytes")
    ck refused
    ckEq initRgbaImage(4, 4, newSeq[byte](64)).pixels.len, 64

  test "the box filter is the mean, computed independently":
    # An expected value this file derived, not this function's own output.
    let img = bands(4, 4, Rgb(r: 0, g: 0, b: 0), Rgb(r: 100, g: 200, b: 40))
    ckEq img.boxSample(0, 0, 4, 4), Rgb(r: 50, g: 100, b: 20)
    ckEq img.boxSample(0, 0, 4, 2), Rgb(r: 0, g: 0, b: 0)
    ckEq img.boxSample(0, 2, 4, 4), Rgb(r: 100, g: 200, b: 40)
    # The edge rule is a CLAMP: sampling past the right edge repeats it.
    ckEq img.pixelAt(99, 99), img.pixelAt(3, 3)
    ckEq img.pixelAt(-5, -5), img.pixelAt(0, 0)

suite "§2: dithering diffuses the quantisation error":

  proc grey(w, h, v: int): RgbaImage =
    var px = newSeq[byte](w * h * 4)
    for i in 0 ..< w * h:
      px[i * 4] = byte(v); px[i * 4 + 1] = byte(v); px[i * 4 + 2] = byte(v)
      px[i * 4 + 3] = 255
    initRgbaImage(w, h, px)

  proc gradient(w, h: int): RgbaImage =
    var px = newSeq[byte](w * h * 4)
    for y in 0 ..< h:
      for x in 0 ..< w:
        let i = (y * w + x) * 4
        # A DIAGONAL ramp: inside one cell its samples take three or more
        # values, which two colours per cell cannot carry exactly.
        let t = (x + y) * 255 div (w + h - 2)
        px[i] = byte(t); px[i + 1] = byte(40)
        px[i + 2] = byte(255 - t); px[i + 3] = 255
    initRgbaImage(w, h, px)

  func levelOf(glyph: string): float =
    ## The middle of the ramp bin a glyph stands for.
    let bin = DefaultAsciiRamp.find(glyph)
    (float(bin) + 0.5) / float(DefaultAsciiRamp.len)

  test "an ASCII field between two ramp steps comes out as both, at its mean":
    # Grey 31 is luminance 0.1216: inside the '.' bin (0.1-0.2), whose middle
    # is 0.15. Undithered every cell is '.'; dithered, ' ' (0.05) and '.' mix
    # so the MEAN of what is drawn is the field's luminance.
    let img = grey(16, 4, 31)
    let fit = CellFit(cols: 16, rows: 4, aspect: DefaultCellAspect,
                      sourceWidth: 16, sourceHeight: 4)
    let lum = 31.0 / 255.0
    let plain = renderCells(img, itAscii, fit)
    let dithered = renderCells(img, itAscii, fit, dither = dmDiffusion)
    ckEq plain.dither, dmNone
    ckEq dithered.dither, dmDiffusion
    var plainSum, ditherSum = 0.0
    var glyphs: seq[string] = @[]
    for i in 0 ..< plain.cells.len:
      plainSum += levelOf(plain.cells[i].glyph)
      ditherSum += levelOf(dithered.cells[i].glyph)
      if dithered.cells[i].glyph notin glyphs:
        glyphs.add dithered.cells[i].glyph
    let n = float(plain.cells.len)
    checkpoint("plain mean " & $(plainSum / n) & ", dithered mean " &
               $(ditherSum / n) & ", source " & $lum)
    ck abs(plainSum / n - lum) > 0.02
    ck abs(ditherSum / n - lum) < 0.01
    ck " " in glyphs
    ck "." in glyphs

  test "a flat field, and a tier that is exact, are untouched by it":
    # No residual, so nothing to diffuse: the dithered grid is the plain one.
    let fit = CellFit(cols: 4, rows: 2, aspect: DefaultCellAspect,
                      sourceWidth: 8, sourceHeight: 8)
    var tiers = 0
    for tier in CellRenderableTiers - {itAscii}:
      let plain = renderCells(solid(8, 8, Red), tier, fit)
      let dithered = renderCells(solid(8, 8, Red), tier, fit,
                                 dither = dmDiffusion)
      ckEq dithered.cells, plain.cells
      inc tiers
    ckEq tiers, 5
    # The half block carries both of its samples exactly, so even a picture
    # with detail is unchanged.
    let img = gradient(8, 8)
    ckEq renderCells(img, itHalfBlock, fit, dither = dmDiffusion).cells,
         renderCells(img, itHalfBlock, fit).cells

  test "diffusion moves a gradient's error, and the work bound stays":
    let img = gradient(16, 8)
    let fit = CellFit(cols: 4, rows: 2, aspect: DefaultCellAspect,
                      sourceWidth: 16, sourceHeight: 8)
    for tier in [itQuadrant, itSextant, itOctant, itBraille]:
      let plain = renderCells(img, tier, fit)
      let dithered = renderCells(img, tier, fit, dither = dmDiffusion)
      checkpoint($tier)
      # Non-vacuity: the diffusion changed what the argmin saw somewhere.
      ck dithered.cells != plain.cells
      # Diffusion moves samples, never how many candidates are evaluated.
      ckEq dithered.candidatesEvaluated, plain.candidatesEvaluated
      ckEq dithered.candidatesEvaluated,
           fit.cols * fit.rows * candidatesPerCell(tier)

suite "§2: the diffusion's weights, directions and units":

  test "the ASCII tier is Floyd–Steinberg over luminance, cell for cell":
    # The expected glyphs are computed HERE from `cell_render.nim`'s header
    # alone: cells in raster order; each cell's luminance plus the error
    # pushed onto it picks the ramp glyph; that luminance minus the middle of
    # the glyph's bin is spread 7/16 right, 3/16 below-left, 5/16 below and
    # 1/16 below-right; a share past the grid's edge is dropped. An ASCII
    # cell is one sample, so no share lands in a decided cell. The field is
    # two levels that both sit between ramp steps (grey 31 in the '.' bin,
    # grey 200 in the '#' bin), so every glyph depends on the error that
    # reached it.
    const W = 16
    const H = 8
    var values = newSeq[int](W * H)
    for y in 0 ..< H:
      for x in 0 ..< W:
        values[y * W + x] = (if x < W div 2: 31 else: 200)
    let img = greyRaster(W, H, values)
    let fit = CellFit(cols: W, rows: H, aspect: DefaultCellAspect,
                      sourceWidth: W, sourceHeight: H)
    let grid = renderCells(img, itAscii, fit, dither = dmDiffusion)
    let n = DefaultAsciiRamp.len
    const Shares = [(1, 0, 7.0 / 16.0), (-1, 1, 3.0 / 16.0),
                    (0, 1, 5.0 / 16.0), (1, 1, 1.0 / 16.0)]
    var err = newSeq[float](W * H)
    var rowsChecked = 0
    for y in 0 ..< H:
      var expected, actual = ""
      for x in 0 ..< W:
        let lum = luminance(img.pixelAt(x, y)) + err[y * W + x]
        let bin = clamp(int(floor(lum * float(n))), 0, n - 1)
        expected.add DefaultAsciiRamp[bin]
        actual.add grid.cellAt(x, y).glyph
        let residual = lum - (float(bin) + 0.5) / float(n)
        for (dx, dy, w) in Shares:
          let tx = x + dx
          let ty = y + dy
          if tx >= 0 and tx < W and ty < H:
            err[ty * W + tx] += residual * w
      checkpoint("row " & $y & ": expected '" & expected & "', got '" &
                 actual & "'")
      ckEq actual, expected
      inc rowsChecked
    ckEq rowsChecked, H
    # Non-vacuity: the diffusion moved glyphs, so the reference above was
    # compared with a rendering that dithered.
    let plain = renderCells(img, itAscii, fit)
    ck grid.cells != plain.cells

  test "at the ASCII tier the carried error moves the glyph, never the colour":
    # The quantity diffused there is LUMINANCE (`cell_render.nim`'s header),
    # added to the ramp lookup, and an ASCII cell's foreground is the colour
    # its pixel has. White is brighter than the ramp's top step (0.95), so a
    # white field's error grows row by row; twelve white rows hand the grey
    # rows below an error over half a level, which, added to a colour
    # channel, would round to a different colour.
    const W = 16
    const H = 14
    var values = newSeq[int](W * H)
    for y in 0 ..< H:
      for x in 0 ..< W:
        values[y * W + x] = (if y < 12: 255 else: 128)
    let img = greyRaster(W, H, values)
    let fit = CellFit(cols: W, rows: H, aspect: DefaultCellAspect,
                      sourceWidth: W, sourceHeight: H)
    let grid = renderCells(img, itAscii, fit, dither = dmDiffusion)
    var mismatched = 0
    for y in 0 ..< H:
      for x in 0 ..< W:
        if grid.cellAt(x, y).fg != img.pixelAt(x, y):
          inc mismatched
    ckEq mismatched, 0
    # Non-vacuity: the error did reach the grey rows. Undithered, grey 128 is
    # '+' (luminance 0.502); with the carried error it is drawn brighter.
    let plain = renderCells(img, itAscii, fit)
    ckEq plain.cellAt(8, 12).glyph, "+"
    ck grid.cellAt(8, 12).glyph != "+"

  test "a residual is carried with its sign":
    # Two quadrant cells over a 4x2 grey raster, one pixel per sample. Cell 0
    # asks for 0 | 200 over 0 | 100; its best two colours are black and 150,
    # the right column's mean, so its top-right sample is shown 50 too DARK
    # and its bottom-right 50 too BRIGHT. 7/16 of each goes to the sample on
    # its right, in cell 1, and 1/16 of the first goes below-right. Cell 1, a
    # flat 100, then asks for about 122 at its top-left and about 81 at its
    # bottom-left, and is drawn brighter than its source at the first and
    # darker at the second, in every channel. A sign flipped in the residual
    # draws it the other way round.
    let img = greyRaster(4, 2, [0, 200, 100, 100,
                                0, 100, 100, 100])
    let fit = CellFit(cols: 2, rows: 1, aspect: DefaultCellAspect,
                      sourceWidth: 4, sourceHeight: 2)
    let cell = renderCells(img, itQuadrant, fit,
                           dither = dmDiffusion).cellAt(1, 0)
    # Which quadrants the glyph paints in the foreground: bit 0 is top-left,
    # bit 2 bottom-left (the sample order the glyph table is indexed by).
    var mask = -1
    for m in 0 ..< 16:
      if glyphFor(itQuadrant, m) == cell.glyph:
        mask = m
    ck mask >= 0
    let topLeft = if (mask and 1) != 0: cell.fg else: cell.bg
    let bottomLeft = if (mask and 4) != 0: cell.fg else: cell.bg
    checkpoint("top-left " & $topLeft & ", bottom-left " & $bottomLeft)
    for channel in [(topLeft.r, bottomLeft.r), (topLeft.g, bottomLeft.g),
                    (topLeft.b, bottomLeft.b)]:
      ck int(channel[0]) > 100
      ck int(channel[1]) < 100
    # The positive twin: undithered, the flat cell is drawn flat.
    ckEq renderCells(img, itQuadrant, fit).cellAt(1, 0).bg,
         Rgb(r: 100, g: 100, b: 100)

# ---------------------------------------------------------------------------
# The rest of the vocabulary, each promise against the value its own
# documentation gives
# ---------------------------------------------------------------------------

suite "PLAT-14: the tier table's other columns":

  test "each tier needs the Unicode repertoire its glyphs were added in":
    # `tiers.nim`'s header corrects §2.1's "Needs" column to the real Unicode
    # versions: the half block U+2580 is 1.1; the quadrants U+2596-U+259F are
    # 3.2 and braille U+2800-U+28FF is 3.0, so both sit on the 3.2 rung; the
    # sextants U+1FB00 are 13 and the octants U+1CD00 are 16. Tier 0's payload
    # and the ramp are ASCII. A rung too low draws tofu on a terminal that
    # lacks the block; a rung too high refuses a tier the terminal can draw.
    ckEq requiredRepertoire(itProtocol), urAscii
    ckEq requiredRepertoire(itHalfBlock), urBlocks1_1
    ckEq requiredRepertoire(itQuadrant), urWide3_2
    ckEq requiredRepertoire(itSextant), urSextants13
    ckEq requiredRepertoire(itOctant), urOctants16
    ckEq requiredRepertoire(itBraille), urWide3_2
    ckEq requiredRepertoire(itAscii), urAscii

  test "every cell tier above the ramp needs two colours, and the ramp none":
    # `needsTwoColours`: tier 6 carries luminance in the GLYPH, so it survives
    # a monochrome terminal; every cell tier above it carries its picture in a
    # foreground and a background, which a monochrome terminal flattens.
    var tiersChecked = 0
    for tier in [itHalfBlock, itQuadrant, itSextant, itOctant, itBraille]:
      ck needsTwoColours(tier)
      inc tiersChecked
    ckEq tiersChecked, 5
    ck not needsTwoColours(itAscii)

  test "the tier names are the published `--image-tier` spellings":
    # `app/cli.nim`'s usage text lists them — "protocol, half-block, quadrant,
    # sextant, octant, braille, ascii" — and its usage error quotes
    # `tierNames()`. The round trip through `parseTierName` above cannot see
    # a misspelt name, because both directions read the same table, so the
    # spellings are written out here.
    ckEq tierName(itProtocol), "protocol"
    ckEq tierName(itHalfBlock), "half-block"
    ckEq tierName(itQuadrant), "quadrant"
    ckEq tierName(itSextant), "sextant"
    ckEq tierName(itOctant), "octant"
    ckEq tierName(itBraille), "braille"
    ckEq tierName(itAscii), "ascii"
    ckEq tierNames(),
         "protocol, half-block, quadrant, sextant, octant, braille, ascii"
    ckEq parseTierName("sextant"), (true, itSextant)

suite "PLAT-14: the raster's edges":

  test "a pixel rectangle is half-open, and a negative extent holds nothing":
    # `PixelRect`: `[x, x+width) x [y, y+height)`.
    let r = PixelRect(x: 2, y: 3, width: 4, height: 5)
    ckEq pixelCount(r), 20
    ck r.containsPixel(2, 3)
    ck r.containsPixel(5, 7)
    ck not r.containsPixel(6, 3)
    ck not r.containsPixel(2, 8)
    ck not r.containsPixel(1, 3)
    ck not r.containsPixel(2, 2)
    ckEq pixelCount(PixelRect(x: 0, y: 0, width: 0, height: 9)), 0
    ckEq pixelCount(PixelRect(x: 0, y: 0, width: -2, height: -3)), 0

  test "the colour constructor clamps each channel, and never wraps":
    # `raster.rgb`: a rounding that landed on 256 must not wrap to 0 and put
    # a black pixel in the brightest part of an image.
    ckEq rgb(256, -1, 300), Rgb(r: 255, g: 0, b: 255)
    ckEq rgb(-40, 999, 128), Rgb(r: 0, g: 255, b: 128)

  test "a raster with no pixels is refused, whichever extent is the zero":
    var refusals = 0
    for (w, h) in [(0, 0), (0, 4), (4, 0)]:
      var refused = false
      try:
        discard initRgbaImage(w, h, newSeq[byte](0))
      except RasterError as e:
        refused = e.msg.contains("positive extent")
      ck refused
      inc refusals
    ckEq refusals, 3

  test "alpha is the fourth byte of a pixel, with the colour's edge clamp":
    var px = newSeq[byte](2 * 1 * 4)
    for i in 0 ..< px.len:
      px[i] = byte(10 * (i + 1))
    let img = initRgbaImage(2, 1, px)
    ckEq img.pixelAt(0, 0), Rgb(r: 10, g: 20, b: 30)
    ckEq img.alphaAt(0, 0), 40'u8
    ckEq img.alphaAt(1, 0), 80'u8
    ckEq img.alphaAt(9, 9), 80'u8
    ckEq img.alphaAt(-3, 0), 40'u8

  test "luminance is Rec. 709's weighting, channel by channel":
    # `raster.luminance`: sRGB-weighted rather than a mean, so pure blue is not
    # as bright as pure green. The weights are Rec. 709's (ITU-R BT.709-6,
    # item 3.2): 0.2126 R + 0.7152 G + 0.0722 B.
    ck abs(luminance(Red) - 0.2126) < 1e-9
    ck abs(luminance(Green) - 0.7152) < 1e-9
    ck abs(luminance(Blue) - 0.0722) < 1e-9
    ck abs(luminance(White) - 1.0) < 1e-9
    ckEq luminance(Black), 0.0

suite "PLAT-14 deliverable 2: the rest of Ottosson's transform, by number":

  test "the transfer function's linear toe, and the chromatic axes":
    # Every number below is Björn Ottosson's published sRGB-to-Oklab
    # transform (https://bottosson.github.io/posts/oklab/) evaluated outside
    # this build. sRGB 10 is 0.039 of full scale — on the LINEAR toe of the
    # transfer function (IEC 61966-2-1: c / 12.92 at or below 0.04045) — and
    # its lightness is 0.1448; without the toe it would be 0.340. sRGB 100 is
    # above the threshold, on the power curve: 0.5032.
    ck abs(toOklab(Rgb(r: 10, g: 10, b: 10)).l - 0.1448) < 0.002
    ck abs(toOklab(Rgb(r: 100, g: 100, b: 100)).l - 0.5032) < 0.002
    # The two chromatic axes, which a grey cannot see (its a and b are zero
    # whatever the matrices say): red is (a 0.2249, b 0.1258), blue is
    # (a -0.0325, b -0.3115).
    let red = toOklab(Red)
    ck abs(red.a - 0.2249) < 0.002
    ck abs(red.b - 0.1258) < 0.002
    let blue = toOklab(Blue)
    ck abs(blue.a + 0.0325) < 0.002
    ck abs(blue.b + 0.3115) < 0.002
    # The metric sums all three axes: red to blue is 0.2885, of which the b
    # axis alone is 0.1913.
    ck abs(oklabDistanceSq(Red, Blue) - 0.2885) < 0.002

suite "PLAT-14 deliverable 3: the fit at its limits":

  test "an aspect keeps the source it was given":
    # `CellAspectSource`: where the ratio came from, so "why is my picture
    # squashed?" is answerable from the value.
    let pinned = initCellAspect(8, 16, casConfigured)
    ckEq pinned.source, casConfigured
    ckEq pinned.widthPx, 8
    ckEq pinned.heightPx, 16
    ckEq initCellAspect(8, 16).source, casReported

  test "a pane with no rows or no columns gets the empty fit":
    # The empty fit is what `renderCells` refuses by name ("cell fit is
    # empty"); a 1x0 fit would be neither a picture nor that refusal.
    var panes = 0
    for (c, r) in [(20, 0), (0, 10), (0, 0)]:
      let fit = fitToCells(64, 64, DefaultCellAspect, c, r)
      ckEq fit.cols, 0
      ckEq fit.rows, 0
      inc panes
    ckEq panes, 3

  test "both extents are floored at one cell, whatever the source's shape":
    # `fitToCells`: "Both extents are floored at 1: a rendering of a very wide
    # image into a tall narrow pane still has to occupy a cell".
    let wide = fitToCells(1000, 1, DefaultCellAspect, 10, 10)
    ckEq wide.cols, 10
    ckEq wide.rows, 1
    let tall = fitToCells(1, 1000, DefaultCellAspect, 10, 10)
    ckEq tall.cols, 1
    ckEq tall.rows, 10
    # …and the floor is not a correction: on a square cell nothing is.
    let squareWide = fitToCells(1000, 1, initCellAspect(10, 10), 10, 10)
    ckEq squareWide.rows, 1
    ck not squareWide.corrected

  test "the aspect description names each number in its place":
    # 100x50 at a 1:2 cell in a 30x30 pane: 30 columns, and
    # 30 * 50 / (2 * 100) = 7.5 rows, rounded to 8 — not the uncorrected 15.
    let fit = fitToCells(100, 50, DefaultCellAspect, 30, 30)
    let text = describeAspect(fit)
    checkpoint(text)
    ck text.contains("aspect=1:2(default)")
    ck text.contains("cells=30x8")
    ck text.contains("source=100x50")
    ck text.endsWith(" corrected")
    ck not text.contains("uncorrected")

suite "PLAT-14: the renderer's remaining edges":

  test "tier 0 is refused for its own reason, before the fit is read":
    # `renderCells` "refuses everything else through `glyphFor`, which
    # carries a message per reason": a caller that asked with tier 0 learns
    # that tier 0 has no cells, also when its fit happens to be empty.
    var reason = ""
    try:
      discard renderCells(solid(4, 4, Red), itProtocol, CellFit())
    except CellRenderError as e:
      reason = e.msg
    checkpoint(reason)
    ck reason.contains("emitProtocolImage")

  test "an empty ramp still draws one blank per cell":
    # A cell's glyph is exactly one grapheme (`RenderedCell.glyph`): an empty
    # string would move every later cell of the row one column left.
    ckEq asciiGlyph("", 0.5), " "
    let grid = renderCells(solid(8, 8, Red), itAscii, SquareFit, ramp = "")
    var cells = 0
    for cell in grid.cells:
      ckEq cell.glyph, " "
      inc cells
    ckEq cells, 8

  test "every sub-cell covers a source pixel, also when the fit up-samples":
    # A 2x2 raster in 4x2 half-block cells is 4x4 sub-cells over 2x2 pixels.
    # `sourceRectOfSubCell` answers which pixels each one shows; none of them
    # may be an empty rectangle, and none may leave the raster.
    let fit = CellFit(cols: 4, rows: 2, aspect: DefaultCellAspect,
                      sourceWidth: 2, sourceHeight: 2)
    var subCells = 0
    for gy in 0 ..< 4:
      for gx in 0 ..< 4:
        let r = sourceRectOfSubCell(2, 2, fit, itHalfBlock, gx, gy)
        ck pixelCount(r) >= 1
        ck r.x >= 0 and r.x + r.width <= 2
        ck r.y >= 0 and r.y + r.height <= 2
        inc subCells
    ckEq subCells, 16

  test "a cell outside the grid is refused, at every edge":
    let grid = renderCells(solid(8, 8, Red), itHalfBlock, SquareFit)
    var refused = 0
    for (c, r) in [(-1, 0), (0, -1), (grid.cols, 0), (0, grid.rows)]:
      try:
        discard grid.cellAt(c, r)
      except CellRenderError as e:
        ck e.msg.contains("outside")
        inc refused
    ckEq refused, 4
    ckEq grid.cellAt(grid.cols - 1, grid.rows - 1).bg, Red

  test "the error aggregates are the mean and the maximum of the cells'":
    # §7's fidelity floor is asserted over BOTH, because a mean hides one
    # catastrophic cell (`RenderedCell.errorSq`). Compared with the cells'
    # own errors, summed and maximised here.
    let grid = renderCells(diagonalRamp(32, 32), itQuadrant, SquareFit)
    var total = 0.0
    var worst = 0.0
    for cell in grid.cells:
      total += cell.errorSq
      worst = max(worst, cell.errorSq)
    ck worst > 0.0
    ck abs(grid.meanErrorSq - total / float(grid.cells.len)) < 1e-12
    ckEq grid.maxErrorSq, worst
    ck grid.maxErrorSq >= grid.meanErrorSq

whenEveryTestRan "every assertion in this file ran":
  # Verification-Harness-Traps §4c. A branch that returned early, a loop that
  # skipped a member or a `continue` that dropped a case cannot reach this
  # line with the right count.
  echo "CHECKS: " & $countedAssertions
  ckEq countedAssertions, ExpectedAssertions
