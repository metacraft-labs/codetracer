## test_frame_viewer_pane.nim — PLAT-15, Tier 1: the frame viewer, the
## magnifier's hand-off to `pixel_history_vm`, and the degradation path, driven
## through REAL ViewModels and the REAL renderer with no terminal attached.
##
## ## WHICH TIER THIS FILE IS, AND WHAT ONLY IT CAN SAY
##
## The campaign runs two tiers and this is the first. `TerminalTestHarness` is
## `isonim_tui`'s own harness — the real renderer, the real compositor and the
## real `HeadlessDriver`, with no pty — so this file can assert
##
##   * that a REAL `FrameViewerVM` and a REAL `PixelHistoryVM` over a real
##     `VisualReplayClient` produce the pane's model, which is the wiring
##     PLAT-14's bound 5 says did not exist;
##   * that the bytes the pane produces are the bytes a DRIVER is handed,
##     compared as an EQUALITY (PLAT-14's standard, kept);
##   * that the coordinate `pixel_history_vm` RECEIVES is the magnifier's,
##     asserted on the request the client recorded rather than on a status.
##
## The second tier — a real pty, a real terminal state machine, the picture
## read back off a terminal's cells — is
## `tests/real_terminal/test_real_frame_viewer.nim`. It is a separate file and
## a separate lane because the two answer different questions, and
## **cross-tier equivalence is blind to a defect both tiers share**: an
## in-process harness and a pty both read what this repository emitted, so only
## a claim about a coordinate compared with the SOURCE IMAGE's own formula can
## catch a magnifier that is consistently wrong.
##
## ## NO MOCKS, AND NONE IS JUSTIFIED
##
## Metacraft policy asks that every mock be justified in a test file's header.
## There is none.
##
##   * `TerminalTestHarness` is not a mock, and this repository has said so
##     since CTUI-2: it is the shipped renderer with no terminal attached.
##   * `FrameViewerVM` and `PixelHistoryVM` are the shipped ViewModels,
##     constructed by their own constructors.
##   * `VisualReplayClient` is a RECORD OF PROCS and its own header publishes
##     this exact use: *"Production code can provide an HTTP-backed client;
##     tests and StoryBook pass a fake client at this same boundary."* Supplying
##     those procs is using the injection point, not substituting for the
##     component — the ViewModel under test is real, its signals are real, and
##     the futures are the platform's own.
##   * The raster is built in code rather than read from a PNG, for
##     `cell_render_test.nim`'s reason: this build has no PNG decoder, so
##     reading one would mean adding a dependency in order to test a function
##     that does not use it.
##
## ## COUNTED ASSERTIONS (§4c) AND TEMPLATES, NEVER PROCS (§13)
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which the `test` template
## injects into its own scope; inside a `proc` that symbol is invisible, `check`
## takes its `else` branch, and the case still prints `[OK]` while
## `programResult` goes to 1. Every assertion below goes through `ck`/`ckEq`,
## which are templates.

import std/[base64, options, strutils, unittest]
import ../../../../common/assertion_tally
from std/unicode import runeLen, runeAtPos, toUTF8

import isonim/core/async_compat
import isonim_tui

import codetracer_embed

import ../frame_viewer_binding
import ../../../../common/png
import ../theme/capabilities
import ../theme/image_capability
import ../views/shell
import ../runtime
import ../tui_app
import ../views/scrubber_track

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
const ExpectedAssertions = 194

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

template ckEq(a, b: untyped) =
  inc countedAssertions
  check a == b

# ---------------------------------------------------------------------------
# The fixture, and its formula
# ---------------------------------------------------------------------------

const
  FrameWidth = 32
  FrameHeight = 24
  SceneBoundaries = @[0, 12, 30]
    ## PLAT-51: the frames the fixture's `/info` flags `clear`.

func expectedChannel(x, y: int): Rgb =
  ## THE FIXTURE'S FORMULA, evaluated in this file — never read back out of the
  ## raster the renderer was handed. Every pixel is a different colour, so "the
  ## magnifier shows pixel (x, y)" is falsifiable.
  Rgb(r: uint8(20 + 5 * x), g: uint8(7 + 9 * y),
      b: uint8(60 + ((x * 3 + y * 11) mod 100)))

proc frameRaster(): RgbaImage =
  var px = newSeq[byte](FrameWidth * FrameHeight * 4)
  for y in 0 ..< FrameHeight:
    for x in 0 ..< FrameWidth:
      let c = expectedChannel(x, y)
      let i = (y * FrameWidth + x) * 4
      px[i] = c.r
      px[i + 1] = c.g
      px[i + 2] = c.b
      px[i + 3] = 255'u8
  initRgbaImage(FrameWidth, FrameHeight, px)

# ---------------------------------------------------------------------------
# The client's own injection point
# ---------------------------------------------------------------------------

type
  RecordedClient = ref object
    ## The requests the ViewModels actually issued. Asserting on THESE rather
    ## than on a ViewModel's own signal is what makes "the coordinate reached
    ## `pixel_history_vm`" a claim about an effect: a signal could be written
    ## by the caller, and a request could not.
    client: VisualReplayClient
    pixelRequests: seq[(int, int, int)]
    drawCallRequests: int

proc recordingClient(imageSrc = "data:image/png;base64,AAAA"): RecordedClient =
  ## `imageSrc` is every frame's `src`. The default is NOT a valid PNG (four
  ## base64 characters), which is the damaged-file case; a test that wants a
  ## frame the decoder can read passes a real one.
  result = RecordedClient(pixelRequests: @[], drawCallRequests: 0)
  let rec = result
  rec.client = VisualReplayClient(
    playerUrl: "http://player.test/",
    getInfoProc: proc(): VisualReplayFuture[VisualReplayInfo] =
      newCompletedFuture(VisualReplayInfo(frameCount: 40, width: FrameWidth,
                                          height: FrameHeight,
                                          clearFrames: SceneBoundaries)),
    getFrameByGeidProc: proc(geid: uint64): VisualReplayFuture[VisualReplayFrame] =
      newCompletedFuture(VisualReplayFrame(imageSrc: imageSrc,
                                           geid: some(geid), frame: some(3),
                                           width: FrameWidth,
                                           height: FrameHeight)),
    getFrameByFrameProc: proc(frame: int): VisualReplayFuture[VisualReplayFrame] =
      newCompletedFuture(VisualReplayFrame(imageSrc: imageSrc,
                                           geid: some(uint64(900 + frame)),
                                           frame: some(frame),
                                           width: FrameWidth,
                                           height: FrameHeight)),
    getFrameByDrawProc: proc(draw: int): VisualReplayFuture[VisualReplayFrame] =
      newCompletedFuture(VisualReplayFrame(imageSrc: imageSrc,
                                           geid: some(uint64(800 + draw)),
                                           frame: some(3),
                                           width: FrameWidth,
                                           height: FrameHeight)),
    getDrawCallsProc: proc(frame: int): VisualReplayFuture[seq[VisualReplayDrawCall]] =
      inc rec.drawCallRequests
      newCompletedFuture(@[
        VisualReplayDrawCall(index: 0, geid: 100'u64, name: "glClear",
                             pipeline: "clear"),
        VisualReplayDrawCall(index: 1, geid: 101'u64, name: "glDrawElements",
                             pipeline: "mesh")]),
    getPixelHistoryProc: proc(x, y, frame: int):
        VisualReplayFuture[seq[VisualReplayPixelHistoryEntry]] =
      rec.pixelRequests.add (x, y, frame)
      newCompletedFuture(@[
        VisualReplayPixelHistoryEntry(
          geid: 100'u64, drawCallIndex: 0, passed: true,
          testStatus: VisualReplayPixelTestStatus(
            depth: "pass", stencil: "pass", blend: "applied", cull: "pass")),
        VisualReplayPixelHistoryEntry(
          geid: 101'u64, drawCallIndex: 1, passed: false,
          failureReason: "depth_failed",
          testStatus: VisualReplayPixelTestStatus(
            depth: "failed", stencil: "pass", blend: "unchanged",
            cull: "pass"))]),
    getShaderDebugProc: proc(request: VisualReplayShaderDebugRequest):
        VisualReplayFuture[VisualReplayShaderDebugInfo] =
      newCompletedFuture(VisualReplayShaderDebugInfo(shaderStage: "fragment")))

# ---------------------------------------------------------------------------
# Capabilities, resolved by the product's own resolver
# ---------------------------------------------------------------------------

proc capabilityFor(term: string; pinned = false;
                   tier = itHalfBlock): ImageCapability =
  ## The capability a terminal resolves to, through
  ## `resolveImageCapability` — the product's own function, never a constructed
  ## `ImageCapability`. A hand-built one would let this suite pass against a
  ## resolver that had stopped resolving.
  let env = initTerminalEnv(term = term, colorterm = "truecolor",
                            lang = "en_US.UTF-8")
  var flags = initCapabilityFlags()
  if pinned:
    flags.imageTier = tier
    flags.imageTierPinned = true
  let ienv =
    if term == "xterm-kitty": initImageEnv(kittyWindowId = "1")
    else: initImageEnv()
  resolveImageCapability(env, ienv, resolveCapabilities(env, flags), flags)

proc loadedFrames(rec: RecordedClient): FrameViewerVM =
  result = createFrameViewerVM(rec.client)
  result.loadInfo()
  result.loadFrameByIndex(3)
  drainPlatformCallbacks()

# ---------------------------------------------------------------------------

suite "PLAT-15 §4: the pane declares its tier, the frame and the size":

  test "the title names the frame, its pixel extent and the resolved tier":
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let cap = capabilityFor("xterm-256color")
    let model = frameViewerModelFor(frames, history, cap,
                                    initDegradedStateSnapshot(),
                                    raster = frameRaster(), hasRaster = true,
                                    pictureCols = 60, pictureRows = 10)
    let title = model.titleText()
    checkpoint(title)
    # THE VIEWMODEL'S OWN NUMBERS reached the pane.
    ckEq model.frameIndex, 3
    ckEq model.frameCount, 40
    ckEq model.sourceWidth, FrameWidth
    ckEq model.sourceHeight, FrameHeight
    ck title.contains("frame 3/40")
    ck title.contains("32x24px")
    # §4: THE TIER IS IN THE TITLE, as `describe`'s own string and not a second
    # spelling of it.
    ck title.contains(describe(cap))
    ck title.contains("image-tier=half-block")
    # …and the tier a DIFFERENT terminal resolves to is a DIFFERENT title, so
    # the assertion above is about this capability and not about any string
    # being present (§7a).
    let kitty = capabilityFor("xterm-kitty")
    ckEq kitty.tier, itProtocol
    var kittyModel = model
    kittyModel.capability = kitty
    ck kittyModel.titleText().contains("image-tier=protocol")
    ck not kittyModel.titleText().contains("image-tier=half-block")

  test "a magnified pane names the OVERLAY's tier when it differs":
    # A tier-0 terminal magnifies at tier 1 (`magnifier.magnifierTier`), and a
    # title that still said `protocol` over a half-block picture would be the
    # untrustworthy screen §4's sentence exists to prevent.
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let model = frameViewerModelFor(frames, history, capabilityFor("xterm-kitty"),
                                    initDegradedStateSnapshot(),
                                    raster = frameRaster(), hasRaster = true,
                                    pictureCols = 60, pictureRows = 10)
    let magnified = model.openMagnifierAt(4, 2, viewCols = 40, viewRows = 8)
    ck magnified.magnified
    ckEq magnified.drawableTierFor(), itHalfBlock
    ck magnified.titleText().contains("magnifier=half-block")
    # THE TWIN: unmagnified, the same model names no overlay tier.
    ck not model.titleText().contains("magnifier=")

suite "PLAT-15 §5: the coordinate pixel_history_vm receives is the magnifier's":

  test "the picked pixel reaches the client as the pixel the magnifier named":
    # THE HAND-OFF, asserted on the REQUEST the client recorded rather than on
    # a signal the caller could have written.
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let model = frameViewerModelFor(frames, history,
                                    capabilityFor("xterm-256color"),
                                    initDegradedStateSnapshot(),
                                    raster = frameRaster(), hasRaster = true,
                                    pictureCols = 60, pictureRows = 10)
    var magnified = model.openMagnifierAt(5, 3, viewCols = 40, viewRows = 8)
    magnified = magnified.moveCursorBy(2, -1)
    let (wantX, wantY) = magnified.magnifier.pickedPixel()
    ckEq rec.pixelRequests.len, 0
    ck requestPixelHistory(history, magnified)
    drainPlatformCallbacks()
    ckEq rec.pixelRequests.len, 1
    ckEq rec.pixelRequests[0], (wantX, wantY, 3)
    # AND THE VIEWMODEL AGREES WITH THE REQUEST.
    ck history.selectedPixel.val.isSome
    ckEq history.selectedPixel.val.get.x, wantX
    ckEq history.selectedPixel.val.get.y, wantY
    ckEq history.entries.val.len, 2

  test "without the magnification step there is no request at all":
    # §5: "The coordinate is never inferred from a cell position without the
    # magnification step." The enforcement is that there is no overload taking
    # a cell — this is the half that can be tested: an unmagnified model
    # produces NO request, and the magnified twin above produces one, through
    # the same function.
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let model = frameViewerModelFor(frames, history,
                                    capabilityFor("xterm-256color"),
                                    initDegradedStateSnapshot(),
                                    raster = frameRaster(), hasRaster = true,
                                    pictureCols = 60, pictureRows = 10)
    ck not model.magnified
    ck not requestPixelHistory(history, model)
    drainPlatformCallbacks()
    ckEq rec.pixelRequests.len, 0
    ck history.selectedPixel.val.isNone

  test "a magnifier over an undecoded frame is refused, not guessed":
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let model = frameViewerModelFor(frames, history,
                                    capabilityFor("xterm-256color"),
                                    initDegradedStateSnapshot(),
                                    pictureCols = 60, pictureRows = 10)
    ck not model.hasRaster
    var raised = false
    try:
      discard model.openMagnifierAt(2, 1, viewCols = 40, viewRows = 8)
    except MagnifierError as e:
      raised = true
      ck e.msg.contains("no decoded frame")
      ck e.msg.contains("not a PNG this build can decode")
    ck raised

  test "the magnifier CURSOR is on the screen, in an attribute every rung has":
    # §2.6: "It never silently omits an overlay, a selection marker or a
    # magnifier cursor." The marker is `reverse` and not a colour, because
    # `reverse` is the one attribute that survives every rung of CTUI-11's
    # ladder including monochrome — a coloured cursor would vanish on exactly
    # the terminal where the picture is already coarsest.
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let model = frameViewerModelFor(frames, history,
                                    capabilityFor("xterm-256color"),
                                    initDegradedStateSnapshot(),
                                    raster = frameRaster(), hasRaster = true,
                                    pictureCols = 60, pictureRows = 10)
    let magnified = model.openMagnifierAt(4, 2, viewCols = 40, viewRows = 8)
    let grid = renderMagnifier(magnified.raster, magnified.magnifier,
                               magnified.capability.tier)
    let (cc, cr) = magnified.magnifier.cursorCell()
    let row = gridRowSpans(grid, cr, 40, cc, cr,
                           magnified.magnifier.zoomCols,
                           magnified.magnifier.zoomRows)
    # THE CURSOR'S OWN CELLS CARRY IT — as many cells as the zoom says one
    # source pixel occupies, so the marker covers the WHOLE pixel rather than
    # half of it.
    var reversed = 0
    var plain = 0
    for span in row:
      if span.style.reverse: inc reversed
      else: inc plain
    checkpoint("reversed spans " & $reversed & ", plain " & $plain)
    ckEq reversed, magnified.magnifier.zoomCols
    # …AND THE REST OF THE ROW DOES NOT, so "the cursor is marked" is
    # distinguishable from "this row is all reverse" (§7a).
    ck plain > 0
    # A ROW THE CURSOR IS NOT ON carries no marker at all, through the same
    # function.
    let otherRow = gridRowSpans(grid, (cr + magnified.magnifier.zoomRows) mod
                                       grid.rows,
                                40, cc, cr, magnified.magnifier.zoomCols,
                                magnified.magnifier.zoomRows)
    var otherReversed = 0
    for span in otherRow:
      if span.style.reverse: inc otherReversed
    ckEq otherReversed, 0

suite "PLAT-15 §2.6: a pane that cannot draw says why, and keeps drawing":

  test "an octant pin draws its 2x4 cells, and names the tier":
    # PLAT-14 RESIDUE 3, CLOSED. `--image-tier=octant` used to resolve and then
    # refuse at draw time; the octant table is verified against Unicode 16 now
    # (`cell_render.octantGlyph`), so the pinned tier draws the frame.
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    history.loadPixelHistory(7, 5, 3)
    drainPlatformCallbacks()
    let cap = capabilityFor("xterm-256color", pinned = true, tier = itOctant)
    ckEq cap.tier, itOctant
    let model = frameViewerModelFor(frames, history, cap,
                                    initDegradedStateSnapshot(),
                                    raster = frameRaster(), hasRaster = true,
                                    pictureCols = 60, pictureRows = 10)
    ckEq model.gap, fdgNone
    ckEq frameDependencyState(model.gap), pdsSatisfied
    ckEq model.degradedMessage, ""
    let screen = frameViewerScreen(model, 70, 16)
    checkpoint("picture rows " & $screen.pictureRows & ", degraded rows " &
               $screen.degradedRows & ", history rows " & $screen.historyRows)
    ck screen.pictureRows > 0
    ckEq screen.degradedRows, 0
    ck screen.historyRows > 0
    ckEq screen.tierDrawn, itOctant
    ck rowText(screen.rows[0]).contains("image-tier=octant")
    # THE WORK BOUND at 2x4: 256 candidate masks per cell, as an EQUALITY.
    ckEq screen.candidatesEvaluated,
         screen.pictureCols * screen.pictureRows * candidatesPerCell(itOctant)
    ckEq candidatesPerCell(itOctant), 256

  test "the frame is DITHERED: a field between two ramp steps draws as both":
    # §2's dithering, at the pane: grey 31 is inside the ASCII ramp's '.' bin,
    # so the renderer without diffusion draws every cell '.'; the pane draws
    # the frame with diffusion, so ' ' appears among the '.'s.
    var px = newSeq[byte](FrameWidth * FrameHeight * 4)
    for i in 0 ..< FrameWidth * FrameHeight:
      px[i * 4] = 31; px[i * 4 + 1] = 31; px[i * 4 + 2] = 31; px[i * 4 + 3] = 255
    let grey = initRgbaImage(FrameWidth, FrameHeight, px)
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let cap = capabilityFor("xterm-256color", pinned = true, tier = itAscii)
    let model = frameViewerModelFor(frames, history, cap,
                                    initDegradedStateSnapshot(),
                                    raster = grey, hasRaster = true,
                                    pictureCols = 60, pictureRows = 10)
    let screen = frameViewerScreen(model, 70, 16)
    ck screen.pictureRows > 0
    var blanks, dots = 0
    for r in 0 ..< screen.pictureRows:
      let text = rowText(screen.rows[screen.pictureTop + r])
      for ch in text[0 ..< min(text.len, screen.pictureCols)]:
        if ch == ' ': inc blanks
        elif ch == '.': inc dots
    checkpoint("blanks " & $blanks & ", dots " & $dots)
    ck blanks > 0
    ck dots > 0
    # THE TWIN: the same raster through the renderer WITHOUT diffusion is one
    # glyph everywhere, so the mix above is the pane's dithering.
    let plain = renderCells(grey, itAscii,
                            fitToCells(FrameWidth, FrameHeight,
                                       DefaultCellAspect, 70, 10))
    var plainGlyphs: seq[string] = @[]
    for c in plain.cells:
      if c.glyph notin plainGlyphs: plainGlyphs.add c.glyph
    ckEq plainGlyphs, @["."]

  test "the POSITIVE TWIN: a drawable tier draws, same model, same pane":
    # Without this the case above is satisfied by a pane that never draws.
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    history.loadPixelHistory(7, 5, 3)
    drainPlatformCallbacks()
    let model = frameViewerModelFor(frames, history,
                                    capabilityFor("xterm-256color"),
                                    initDegradedStateSnapshot(),
                                    raster = frameRaster(), hasRaster = true,
                                    pictureCols = 60, pictureRows = 10)
    ckEq model.gap, fdgNone
    ckEq frameDependencyState(model.gap), pdsSatisfied
    ckEq frameViewerDegradation(initDegradedStateSnapshot(), model.gap), pdNone
    ckEq model.degradedMessage, ""
    let screen = frameViewerScreen(model, 70, 16)
    ck screen.pictureRows > 0
    ckEq screen.degradedRows, 0
    ck screen.historyRows > 0
    ckEq screen.tierDrawn, itHalfBlock
    # THE WORK BOUND, as an EQUALITY in the one unit this package counts —
    # candidate masks evaluated. No timing is asserted anywhere in this file.
    ckEq screen.candidatesEvaluated,
         screen.pictureCols * screen.pictureRows *
         candidatesPerCell(itHalfBlock)

  test "an ENCODED frame on a cell terminal is PLAT-14's bound 3, reported":
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let model = frameViewerModelFor(frames, history,
                                    capabilityFor("xterm-256color"),
                                    initDegradedStateSnapshot(),
                                    pictureCols = 60, pictureRows = 10)
    # The ViewModel's `frameImageSrc` is a `data:` URL, so the pane has a
    # LENGTH in bytes and no pixels.
    ck model.encodedBytes > 0
    ck not model.hasRaster
    ckEq model.gap, fdgNoDecoder
    ckEq frameDependencyState(model.gap), pdsUnsupported
    ck model.degradedMessage.contains("not a PNG this build can decode")
    ck model.degradedMessage.contains("iTerm2")
    # AND THE SAME ENCODED FRAME ON A KITTY TERMINAL MEETS A DIFFERENT WALL —
    # which is what keeps the gap above from being "this pane refuses every
    # encoded frame" (§7a). Tier 0 needs no decoder IN THIS PROCESS, and this
    # pane still cannot PAINT it, because a tier-0 frame is a payload rather
    # than cells. The REASON changes, and a gap is nothing but its reason.
    #
    # THIS ASSERTION WAS `ckEq kitty.gap, fdgNone` UNTIL PLAT-15'S LANDING PASS.
    # It was the only case in three files that put a tier-0 model past
    # `resolveGap`, it never painted one, and the pane it blessed raised a
    # `CellRenderError` out of `shellScreen` — see the case below, which paints.
    let kitty = frameViewerModelFor(frames, history, capabilityFor("xterm-kitty"),
                                    initDegradedStateSnapshot(),
                                    pictureCols = 60, pictureRows = 10)
    ckEq kitty.capability.tier, itProtocol
    ckEq kitty.gap, fdgProtocolNotPainted
    ck kitty.gap != model.gap
    ck not kitty.degradedMessage.contains("not a PNG this build can decode")
    ck kitty.degradedMessage.contains("paints cells")
    ck kitty.degradedMessage.contains("--image-tier=half-block")
    # THE POSITIVE TWIN FOR THE DECODER GAP, through the same function: the same
    # cell terminal with a DECODED raster draws, so `fdgNoDecoder` is about the
    # absent decoder and not about this pane never drawing an encoded frame.
    let decoded = frameViewerModelFor(frames, history,
                                      capabilityFor("xterm-256color"),
                                      initDegradedStateSnapshot(),
                                      raster = frameRaster(), hasRaster = true,
                                      pictureCols = 60, pictureRows = 10)
    ckEq decoded.gap, fdgNone

  test "an UNMAGNIFIED tier-0 pane reports, keeps drawing, and does not raise":
    # THE CASE THIS FILE DID NOT HAVE. Every paint and emit case in all three
    # PLAT-15 files was `xterm-256color`; the one `xterm-kitty` paint is
    # MAGNIFIED, so it routes through `magnifierTier(itProtocol) = itHalfBlock`
    # and is safe, and the Tier-2 child sets `magnified = true` unconditionally.
    # So the ordinary tier-0 path — a graphics terminal, a frame, no magnifier —
    # was painted by nothing, and `renderCells` raised on it.
    #
    # Both shapes are driven, because they reach the refusal by different
    # routes: a DECODED raster (the tier is the only reason) and the ENCODED
    # payload the binding actually produces (`frameImageSrc` is a string, so
    # nothing in this repository walks through `rasterFrame` today).
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    history.loadPixelHistory(7, 5, 3)
    drainPlatformCallbacks()
    let kitty = capabilityFor("xterm-kitty")
    ckEq kitty.tier, itProtocol
    for hasPixels in [true, false]:
      let model = frameViewerModelFor(
        frames, history, kitty, initDegradedStateSnapshot(),
        raster = (if hasPixels: frameRaster() else: RgbaImage()),
        hasRaster = hasPixels, pictureCols = 60, pictureRows = 10)
      checkpoint("hasRaster " & $hasPixels & " -> " & $model.gap)
      ck not model.magnified
      ckEq model.drawableTierFor(), itProtocol
      ckEq model.gap, fdgProtocolNotPainted
      ckEq frameDependencyState(model.gap), pdsUnsupported
      ckEq frameViewerDegradation(initDegradedStateSnapshot(), model.gap),
           pdDependencyMissing
      # §2.6: THE PICTURE REGION SAYS WHY AND THE REST OF THE PANE IS DRAWN.
      # This whole block used to raise `CellRenderError` from `renderCells`.
      let screen = frameViewerScreen(model, 70, 16)
      ckEq screen.pictureRows, 0
      ckEq screen.candidatesEvaluated, 0
      ck screen.degradedRows >= 2
      ck screen.historyRows > 0
      # §4: THE TIER IS STILL IN THE TITLE, and it is the one that resolved.
      ck rowText(screen.rows[0]).contains("image-tier=protocol")
      var sawRemedy = false
      for row in screen.rows:
        if rowText(row).contains("--image-tier=half-block"):
          sawRemedy = true
      ck sawRemedy
      # AND THROUGH THE SHELL, which is the WIRED path and the one the
      # exception escaped: `paintFrameViewer` is called by `shellScreen` and a
      # raise there takes the whole screen, not one pane.
      var shell = newShellModel(100, 30)
      shell.frameViewer = model
      let painted = shellScreen(shell, 100, 30)
      ck painted.frameViewerOverlay.width > 0
      ckEq painted.frameViewer.pictureRows, 0
      ck painted.frameViewer.degradedRows >= 2
    # THE POSITIVE TWIN, THROUGH THE SAME SHELL: a cell terminal with the same
    # raster paints a picture, so "the shell survived" is distinguishable from
    # "the shell draws no frame viewer at all" (§7a).
    var drawable = newShellModel(100, 30)
    drawable.frameViewer = frameViewerModelFor(
      frames, history, capabilityFor("xterm-256color"),
      initDegradedStateSnapshot(), raster = frameRaster(), hasRaster = true,
      pictureCols = 60, pictureRows = 10)
    let drawn = shellScreen(drawable, 100, 30)
    ckEq drawable.frameViewer.gap, fdgNone
    ck drawn.frameViewer.pictureRows > 0
    ckEq drawn.frameViewer.tierDrawn, itHalfBlock
    # AND THE EMITTER REFUSES THE SAME TIER-0 MODEL BY THE SAME GAP — one
    # refusal, from `resolveGap`, rather than a second `itProtocol` test of its
    # own (which is now unreachable and gone).
    let tier0 = frameViewerModelFor(
      frames, history, kitty, initDegradedStateSnapshot(),
      raster = frameRaster(), hasRaster = true,
      pictureCols = 60, pictureRows = 10)
    var raised = false
    try:
      discard emitFrameViewerPicture(tier0, 60, 11)
    except EmitError as e:
      raised = true
      checkpoint(e.msg)
      ck e.msg.contains("protocol-not-painted")
      ck e.msg.contains("not painted as cells")
    ck raised

  test "no player at all is pdsABSENT, which is a different remedy":
    # `PluginDependencyState`'s own doc: "telling a user to install a tool on a
    # host that could not run it either way is the retry that cannot succeed".
    # This pane is the first consumer in the tree whose fifth axis carries BOTH
    # values, and the two are asserted side by side so the distinction is a
    # measurement rather than a typed constant.
    let rec = recordingClient()
    let history = createPixelHistoryVM(rec.client)
    let model = frameViewerModelFor(nil, history, capabilityFor("xterm-256color"),
                                    initDegradedStateSnapshot(),
                                    pictureCols = 60, pictureRows = 10)
    ckEq model.gap, fdgPlayerAbsent
    ckEq frameDependencyState(model.gap), pdsAbsent
    ck frameDependencyState(fdgNoDecoder) != frameDependencyState(fdgPlayerAbsent)
    ck model.degradedMessage.contains("ct-gfx-player")
    ckEq frameViewerDegradation(initDegradedStateSnapshot(), model.gap),
         pdDependencyMissing

  test "the session's own rows still OUTRANK this pane's, one precedence":
    # There is no second precedence: `DegradationPrecedence` is the array that
    # already decides, and a trace that will not replay outranks a frame that
    # will not draw. Asserted with BOTH conditions true at once, which is the
    # only state that can tell one precedence from two.
    var snapshot = initDegradedStateSnapshot()
    snapshot.availability = raUnreplayable
    ckEq frameViewerDegradation(snapshot, fdgNoDecoder),
         pdPermanentlyUnreplayable
    # …and with the session healthy the same gap resolves to this pane's row.
    ckEq frameViewerDegradation(initDegradedStateSnapshot(), fdgNoDecoder),
         pdDependencyMissing
    # THE SENSITIVITY SET IS A SUBSET OF WHAT ALREADY EXISTS: no row was added
    # to `PaneDegradation` by this milestone.
    var union: set[PaneDegradation] = {}
    for s in AllPaneDegradations:
      union = union + s
    for row in FrameViewerPaneDegradations:
      ck row in union

suite "PLAT-15: the bytes reach a driver":

  test "a cell-tier picture arrives at the headless driver, byte for byte":
    let harness = newTerminalTestHarness(80, 24)
    defer: harness.dispose()
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let model = frameViewerModelFor(frames, history,
                                    capabilityFor("xterm-256color"),
                                    initDegradedStateSnapshot(),
                                    raster = frameRaster(), hasRaster = true,
                                    pictureCols = 60, pictureRows = 10)
    let emitted = emitFrameViewerPicture(model, 60, 11)
    ckEq emitted.tier, itHalfBlock
    ckEq emitted.protocol, ipNone
    ck emitted.emittedBytes > 0
    harness.clearBytesEmitted()
    harness.driver.writeRaw(emitted.bytes)
    # THE DRIVER SAW EXACTLY THOSE BYTES.
    ckEq harness.bytesEmitted(), emitted.bytes
    # §3: A CELL TIER LEAVES NO GRAPHICS ESCAPE ON SCREEN — with the positive
    # twin first, through the SAME predicate, so "found nothing" is not what
    # satisfies it (§7a).
    ck containsGraphicsEscape(kittyTransmit(@[1'u8, 2, 3], 4))
    ck not containsGraphicsEscape(harness.bytesEmitted())
    # A TRUE-COLOUR CELL EMISSION CARRIES SGR. Without this the line above is
    # satisfied by an emitter that produced nothing at all.
    ck harness.bytesEmitted().contains("\x1b[38;2;")

  test "a PNG frame is DECODED and drawn at a cell tier":
    # PLAT-14 bound 3, closed: the frame arrives as a `data:` URL holding a
    # real PNG (this module's own encoder wrote it, and `png_test.nim` grades
    # the decoder against an independent one), the binding decodes it, and
    # the half-block picture carries the fixture's pixels.
    let raster = frameRaster()
    let png = encodePng(FrameWidth, FrameHeight, raster.pixels)
    let rec = recordingClient("data:image/png;base64," & base64.encode(png))
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let model = frameViewerModelFor(frames, history,
                                    capabilityFor("xterm-256color"),
                                    initDegradedStateSnapshot(),
                                    pictureCols = 60, pictureRows = 10)
    ck model.hasRaster
    ckEq model.gap, fdgNone
    ckEq model.raster.width, FrameWidth
    ckEq model.raster.pixels, raster.pixels
    let screen = frameViewerScreen(model, 70, 16)
    ck screen.pictureRows > 0
    ckEq screen.degradedRows, 0

  test "a pane that cannot draw refuses to emit rather than emitting nothing":
    # An ENCODED frame on a cell terminal (PLAT-14 bound 3): the pane has a
    # length and no pixels, so there is nothing to emit.
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    let model = frameViewerModelFor(
      frames, history, capabilityFor("xterm-256color"),
      initDegradedStateSnapshot(), pictureCols = 60, pictureRows = 10)
    ckEq model.gap, fdgNoDecoder
    var raised = false
    try:
      discard emitFrameViewerPicture(model, 60, 11)
    except EmitError as e:
      raised = true
      ck e.msg.contains("no-decoder")
      ck e.msg.contains("not a PNG this build can decode")
    ck raised

suite "PLAT-15: the overlay in the shell":

  test "closed, the frame viewer changes no cell of the screen":
    var model = newShellModel(100, 30)
    let closed = shellScreen(model, 100, 30)
    ck not model.frameViewer.open
    ckEq closed.frameViewerOverlay, CellArea()
    ckEq closed.frameViewer.pictureRows, 0
    # OPENING IT CHANGES THE SCREEN — so "closed changes nothing" is a
    # measurement and not a tautology.
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let history = createPixelHistoryVM(rec.client)
    model.frameViewer = frameViewerModelFor(
      frames, history, capabilityFor("xterm-256color"),
      initDegradedStateSnapshot(), raster = frameRaster(), hasRaster = true,
      pictureCols = 60, pictureRows = 10)
    let opened = shellScreen(model, 100, 30)
    ck opened.frameViewerOverlay.width > 0
    ck opened.frameViewer.pictureRows > 0
    ck opened.rows != closed.rows
    # AND THE CHANGE IS CONFINED TO THE OVERLAY'S OWN RECTANGLE. An overlay
    # that repainted a row it does not own would be CTUI-3's "silently
    # misdrawn screen".
    let rect = opened.frameViewerOverlay
    var rowsOutside = 0
    for r in 0 ..< closed.rows.len:
      if r < rect.row or r >= rect.row + rect.height:
        ckEq opened.rows[r], closed.rows[r]
        inc rowsOutside
    ck rowsOutside > 0
    checkpoint("rows outside the overlay compared: " & $rowsOutside)

suite "PLAT-51: the pane's OWN scrubber (CodeTracer-TUI-Graphics.md §4)":
  # The Timeline pane, which used to carry this pane's transport (CTUI-8), is
  # removed from every product; the frame viewer's slider is its own, along
  # its bottom row, as the desktop Video Player's Scrub Slider is. Driven
  # through the runtime's own entry point (`handleToken`, the SGR bytes a
  # terminal sends) and the shell's own painter (`shellScreenOf`); the host's
  # half is `frame_viewer_binding.applyFrameSeek`, which `tui_session`'s
  # `pcFrameSeek` arm calls, called here on the REAL ViewModel.

  proc sgr(code, row, col: int; release = false; motion = false): string =
    "\x1b[<" & $(code + (if motion: 32 else: 0)) & ";" & $(col + 1) & ";" &
      $(row + 1) & (if release: "m" else: "M")

  proc frameRuntime(frames: FrameViewerVM): TuiRuntime =
    let caps = resolveCapabilities(
      initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                      lang = "en_US.UTF-8"), initCapabilityFlags())
    result = newTuiRuntime(newTuiApp(), caps, 120, 40)
    discard result.enableLayoutBinding()
    result.app.frameViewer = frameViewerModelFor(
      frames, createPixelHistoryVM(frames.client),
      capabilityFor("xterm-256color"), initDegradedStateSnapshot(),
      raster = frameRaster(), hasRaster = true, pictureCols = 60,
      pictureRows = 10)

  proc glyphAt(screen: ShellScreen; row, col: int): string =
    var c = 0
    for span in screen.styledRows[row]:
      let w = span.text.runeLen
      if col >= c and col < c + w:
        return span.text.runeAtPos(col - c).toUTF8
      c += w

  test "the bottom row is a slider over EVERY frame, marking scene boundaries":
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let rt = frameRuntime(frames)
    let screen = rt.shellScreenOf()
    let area = screen.frameViewerOverlay
    let fv = screen.frameViewer
    ckEq fv.scrubberRow, area.row + area.height - 1
    ckEq fv.scrubberWidth, area.width
    # The thumb is at frame 3 of 40 — the first frame at the first cell, the
    # last at the last.
    ckEq fv.scrubberThumbCol, area.col + frameColumn(40, 3, area.width)
    ckEq screen.glyphAt(fv.scrubberRow, fv.scrubberThumbCol), ThumbFullGlyph
    # The scene boundaries `/info` reported, where they are on the track (0
    # is not covered by the thumb at 3 on a track this wide).
    ck frameColumn(40, 0, area.width) != frameColumn(40, 3, area.width)
    for f in SceneBoundaries:
      let x = frameColumn(40, f, area.width)
      ck x in fv.sceneMarkCols
      ckEq screen.glyphAt(fv.scrubberRow, area.col + x), SceneMarkGlyph
    # The rest of the row is the track.
    ckEq screen.glyphAt(fv.scrubberRow,
                        area.col + frameColumn(40, 20, area.width)),
         TrackHorizontalGlyph
    # The picture and the history kept their rows above it.
    ck fv.pictureRows > 0
    ck fv.pictureRows + fv.historyRows + 1 < area.height

  test "a press jumps there, a drag follows, the release settles":
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let rt = frameRuntime(frames)
    let screen = rt.shellScreenOf()
    let area = screen.frameViewerOverlay
    let row = screen.frameViewer.scrubberRow
    # A press on the track's LAST cell: the last frame — and the ViewModel
    # is asked for it.
    var o = rt.handleToken(sgr(0, row, area.col + area.width - 1), 0)
    ckEq o.paneClick.kind, pcFrameSeek
    ckEq o.paneClick.index, 39'i64
    ckEq o.paneClick.behaviour, "drag"
    ck rt.app.frameViewer.scrubbing
    ckEq rt.app.frameViewer.frameIndex, 39
    applyFrameSeek(frames, rt.app.frameViewer, int(o.paneClick.index))
    drainPlatformCallbacks()
    ckEq frames.currentFrame.val, 39
    ckEq frames.currentGeid.val, some(939'u64)
    # Held, the pointer moves to the first cell: frame 0, live.
    o = rt.handleToken(sgr(0, row, area.col, motion = true), 0)
    ckEq o.paneClick.kind, pcFrameSeek
    ckEq o.paneClick.index, 0'i64
    applyFrameSeek(frames, rt.app.frameViewer, 0)
    drainPlatformCallbacks()
    ckEq frames.currentFrame.val, 0
    # The same frame again is not a second request (one per frame crossed).
    o = rt.handleToken(sgr(0, row, area.col, motion = true), 0)
    ckEq o.paneClick.kind, pcNone
    # The drag follows the pointer in x only: a motion off the row still
    # scrubs.
    let mid = area.col + frameColumn(40, 20, area.width)
    o = rt.handleToken(sgr(0, row - 3, mid, motion = true), 0)
    ckEq o.paneClick.index, 20'i64
    # The release settles where it is let go.
    o = rt.handleToken(sgr(0, row, mid, release = true), 0)
    ckEq o.paneClick.kind, pcFrameSeek
    ckEq o.paneClick.behaviour, "release"
    ckEq o.paneClick.index, 20'i64
    ck not rt.app.frameViewer.scrubbing
    applyFrameSeek(frames, rt.app.frameViewer, 20)
    drainPlatformCallbacks()
    ckEq frames.currentFrame.val, 20
    # The pane, rebuilt from the ViewModel as the host does, shows it.
    let rebuilt = frameViewerModelFor(
      frames, nil, capabilityFor("xterm-256color"),
      initDegradedStateSnapshot())
    ck rebuilt.titleText().contains("frame 20/40")
    rt.app.frameViewer.open = true
    let after = rt.shellScreenOf()
    ckEq after.frameViewer.scrubberThumbCol, mid
    # A motion after the release is nobody's.
    o = rt.handleToken(sgr(0, row, area.col, motion = true), 0)
    ckEq o.paneClick.kind, pcNone
    ckEq rt.app.frameViewer.frameIndex, 20

  test "a press elsewhere in the pane is not the scrubber's; one frame has none":
    let rec = recordingClient()
    let frames = rec.loadedFrames()
    let rt = frameRuntime(frames)
    let screen = rt.shellScreenOf()
    let area = screen.frameViewerOverlay
    let o = rt.handleToken(sgr(0, area.row + 1, area.col + 2), 0)
    ck o.paneClick.kind != pcFrameSeek
    ck not rt.app.frameViewer.scrubbing
    ckEq rt.app.frameViewer.frameIndex, 3
    var single = rt.app.frameViewer
    single.frameCount = 1
    let alone = frameViewerScreen(single, 60, 20)
    ckEq alone.scrubberRow, -1
    ckEq frameViewerScreen(rt.app.frameViewer, 60, 20).scrubberRow, 19

whenEveryTestRan "every assertion in this file ran":
  echo "CHECKS: " & $countedAssertions
  checkpoint("counted assertions: " & $countedAssertions)
  ckEq countedAssertions, ExpectedAssertions
