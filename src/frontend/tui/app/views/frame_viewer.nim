## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/views/frame_viewer.nim — PLAT-15 deliverables 1, 3 and 4.
## `CodeTracer-TUI-Graphics.md` §4 (the frame viewer), §5 (the magnifier) and
## §6.1 (pixel history).
##
## ## THIS IS THE CALLER PLAT-14 DID NOT HAVE
##
## PLAT-14's bound 5 reads: *"NOTHING IS WIRED INTO A PANE. The tiers render,
## the emitter emits, the capability resolves and the media set widens, and no
## pane in `src/frontend/tui/app/views/` calls any of it."* This module is a
## pane in that directory and it calls all of it — `cell_render.renderCells`
## for the picture, `magnifier.renderMagnifier` for §5's overlay,
## `emit.emitCellImage` for the bytes, and `ImageCapability` for the tier and
## the reason. Every rule those modules encode acquires a real caller here for
## the first time, which is why three of PLAT-14's "unreachable" residues are
## reachable now and are handled rather than inherited (see `FrameDrawGap`).
##
## ## THIS PANE PAINTS CELLS, AND TIER 0 IS NOT CELLS
##
## `paintFrameViewer` composes a `StyledGrid` the compositor owns, so the only
## picture it can draw is a `cell_render.CellGrid`. A tier-0 frame is not one:
## it is an escape payload the terminal decodes, emitted out of band by
## `emit.emitProtocolImage`. For the Video Player pane, which holds the frame's
## pixels, the host does exactly that over the cells this pane reserves
## (`protocolRect`, `host/frame_image.frameImageBytes`).
##
## For the OVERLAY, which has no such host, the resolved tier being
## `itProtocol` is a REPORTABLE CONDITION and not a picture:
## `fdgProtocolNotPainted`. **PLAT-15's landing pass is
## why that gap exists.** Before it, `resolveGap` asked `tiers.DrawableTiers`,
## which CONTAINS `itProtocol`, answered `fdgNone` for a Kitty terminal, and
## `renderCells` — which refuses tier 0 by name — raised out of
## `shellScreen`'s whole paint. The pane now asks `tiers.CellRenderableTiers`,
## the set the renderer itself gates on, so the pre-check and the refusal are
## one predicate (Verification-Harness-Traps §14).
##
## ## A PURE FUNCTION OF A VALUE, for the same three reasons every pane here is
##
## `FrameViewerModel` in, `FrameViewerScreen` out.
## `app/frame_viewer_binding.nim` is the only module that knows a ViewModel
## exists, and it is also the only module that names a `PaneDegradation` — the
## same split `app/views/source_pane.nim` and `app/source_binding.nim` make,
## where the view carries `degradedMessage` as text and the binding is what
## resolved §14's row into it.
##
## ## §2.6: DEGRADING NEVER BLANKS THE PANE
##
## *"Degradation never removes information … Where a feature genuinely cannot
## be shown at a tier, the pane says so rather than appearing to work."*
##
## So a `FrameDrawGap` replaces the PICTURE REGION and nothing else. The title
## still names the frame, its size in source pixels and the resolved tier; the
## pixel-history rows still render; the magnifier's reported coordinate still
## prints. `FrameViewerScreen.pictureRows` and `.historyRows` are counted
## separately for exactly this reason — a test can assert that the picture went
## to zero and the rest did not, which a single row count cannot say.
##
## ## THE TIER IS IN THE TITLE, AND SO IS THE REFUSAL
##
## §4: *"The pane declares its tier in its title, because a user needs to know
## whether they are looking at a faithful frame or a 2x3 approximation before
## they trust it."* `ImageCapability.describe` is that string and it is not
## re-derived here: it already names the tier, where the tier came from, the
## protocol, the multiplexer, the link budget and the refusal, and a second
## spelling in a pane would be a second thing to keep true.
##
## ## COLOURS ARE `#RRGGBB` AND THE LADDER QUANTISES THEM
##
## A rendered cell carries an exact `Rgb`, so the span it becomes carries the
## 24-bit spelling. `app/theme/degradation.projectStyle` is what puts it on the
## rung the terminal actually has — 256 colours, sixteen, or monochrome — and
## doing it here instead would be a second quantiser beside the one CTUI-11
## already asserts.

import std/math

import isonim_tui

import ../../../../common/terminal_graphics
import ../layout/profile
import ../theme/image_capability
import ./styled_row
import ./scrubber_track
from codetracer_embed import ThumbSpan, VideoPlayerAction, VpaTogglePlay,
  VpaRewind, VpaFastForward, VpaStepFrameBack, VpaStepFrameForward,
  VpaStepDrawBack, VpaStepDrawForward, VpaJumpStart, VpaJumpEnd,
  VpaTogglePicker, VpaCancelPicker, VideoTransportOrder,
  videoTransportLabel, videoTransportStatus

export styled_row, terminal_graphics, image_capability, profile

type
  FrameDrawGap* = enum
    ## WHY THE PICTURE REGION HAS NO PICTURE. `fdgNone` when it has one.
    ##
    ## Most of the values are PLAT-14 residues, or this pane's own
    ## structure, that became reachable the moment a pane called it, and each is
    ## named here rather than discovered as an exception at draw time.
    fdgNone = "none"
    fdgPlayerAbsent = "player-absent"
      ## No reconstructed frame: `ct-gfx-player` is not connected, or this
      ## recording carries no graphics events. The ONE gap with an
      ## install-shaped remedy, which is why the binding maps it to `pdsAbsent`
      ## and the other three to `pdsUnsupported`.
    fdgNoDecoder = "no-decoder"
      ## PLAT-14 BOUND 3, NARROWED. The frame came back as an ENCODED image this
      ## build cannot decode — a JPEG (there is no JPEG decoder), or a PNG that
      ## does not decode — and the resolved tier is a CELL tier, which consumes
      ## a raster. A PNG frame is decoded (`common/png.decodePng`) and drawn.
    fdgProtocolNotPainted = "protocol-not-painted"
      ## THE RESOLVED TIER IS 0, AND THIS PANE PAINTS CELLS. See the module
      ## header. A tier-0 frame is bytes for the terminal to decode — Kitty's
      ## `f=100`, iTerm2's `File=inline` — emitted by `emit.emitProtocolImage`
      ## from the encoded payload, and it never becomes a `CellGrid`, so
      ## `paintFrameViewer` has no picture to put in the region.
      ##
      ## **IT IS THE ONLY GAP THAT IS NOT A DEGRADATION OF THE TERMINAL'S
      ## ABILITY.** The terminal can draw the frame better than any cell tier;
      ## what is missing is a host in this build that sends the payload (bound
      ## 1). The remedy is therefore a tier flag rather than an install, which
      ## is why the binding maps it to `pdsUnsupported` with the other two.
      ##
      ## A SUBSTITUTION WAS THE ALTERNATIVE AND IS REFUSED. The pane could paint
      ## `magnifier.magnifierTier(itProtocol)` — half blocks — the way §5's
      ## overlay does. §5's substitution is exact (at one or more whole cells
      ## per source pixel a half block's two samples are inside ONE source
      ## pixel); this one would not be, at any fit that down-samples. It would
      ## put a 1x2-sample approximation on screen under a title that reads
      ## `image-tier=protocol`, which is precisely the untrustworthy screen §4's
      ## sentence exists to prevent, and §2.6's "the pane says so rather than
      ## appearing to work" decides it.
    fdgNoRoomForPicture = "no-room"
      ## The rectangle left after the title, the magnifier header and the
      ## pixel-history rows is too small to carry a cell rendering. A reported
      ## condition rather than a blank region, on PLAT-12's rule that a bound
      ## reached is "a reportable condition carrying the rule to edit — never a
      ## blank region".

  PixelHistoryRow* = object
    ## §6.1's "list with a status column and a source location", as a value.
    ## The shape `app/views/call_stack.nim` renders, with pass/fail in place of
    ## a frame index and the four tests §6.1 names as the columns.
    drawCallIndex*: int
    name*: string
    passed*: bool
    depth*: string
    stencil*: string
    blend*: string
    cull*: string
    path*: string
    line*: int

  FrameViewerModel* = object
    ## Everything the pane shows, as a value.
    open*: bool
      ## CLOSED BY DEFAULT, which is what keeps every screen this repository
      ## has a golden for byte-identical: `views/shell.nim` paints the overlay
      ## only when this is true, exactly as it paints the tracepoint dialog
      ## only when that one is open.
    frameIndex*: int
    frameCount*: int
    sourceWidth*: int
    sourceHeight*: int
      ## The reconstructed frame's extent, in **SOURCE PIXELS**.
    raster*: RgbaImage
      ## The frame's pixels, when there are any. `hasRaster` says whether there
      ## are: an `RgbaImage` cannot be empty (`initRgbaImage` refuses a
      ## zero extent), so a default-constructed one is 0x0 and unusable.
    hasRaster*: bool
    rasterKey*: string
      ## PLAT-59: which frame `raster` was made from, so a repaint of the same
      ## frame does not convert its pixels again.
    encodedBytes*: int
      ## The encoded payload's length in **BYTES**, for a tier-0 emission and
      ## for the link-budget decision. Zero when the frame arrived as a raster.
    capability*: ImageCapability
      ## What `app/theme/image_capability.resolveImageCapability` settled on.
      ## The tier, the protocol, the refusal, the multiplexer, the link budget
      ## — one value, carried rather than decomposed, so `describe` is the
      ## title and not a re-derivation of it.
    gap*: FrameDrawGap
    degradedMessage*: string
      ## What the BINDING resolved `gap` into: §8.2's "what is missing and how
      ## to get it". Text here for `source_pane.degradedMessage`'s reason — the
      ## view renders §14's row, it does not decide one.
    magnified*: bool
    magnifier*: Magnifier
      ## §5's second stage. Meaningless unless `magnified`.
    drawCalls*: int
    selectedDrawCall*: int
    history*: seq[PixelHistoryRow]
    historyPixelX*: int
    historyPixelY*: int
      ## The **SOURCE PIXEL** the history below was requested for. Carried
      ## separately from `magnifier.cursorX/cursorY` on purpose: the cursor is
      ## where the user is NOW and this is what the list on screen is ABOUT,
      ## and a pane that printed one for the other would label a stale list
      ## with a live coordinate.
    historyRequested*: bool
    sceneMarks*: seq[int]
      ## PLAT-51: the frames flagged `clear` (scene boundaries,
      ## `FrameViewerVM.clearFrames`), marked on the pane's own scrubber as
      ## the desktop's Scrub Slider marks them.
    scrubbing*: bool
      ## PLAT-51: the pane's scrubber is held — `frameIndex` is the frame
      ## under the pointer.
    pane*: bool
      ## PLAT-59: drawn as the Video Player PANE (Visual-Replay.md § Video
      ## Player Pane): with the transport row and, under the frame scrubber,
      ## the nested draw-call scrubber; the pixel history is a pane of its
      ## own. False for the overlay PLAT-15 drew, which keeps its shape.
    transport*: VideoTransport
    drawCount*: int
      ## The shown frame's draw calls (`FrameViewerVM.frameDrawCount`); 0
      ## when the player did not say, and the draw-call scrubber is then not
      ## drawn.
    drawInFrame*: int
      ## Which of them is shown, -1 when unknown; under the pointer while the
      ## draw-call scrubber is held.
    drawScrubbing*: bool
    frameWords*, drawWords*: string
      ## PLAT-59: the shared labels (`video_player_vm.frameLabel` /
      ## `drawLabel`): `Frame 30 / 59`, `Draw 1 / 3` — the pane's title
      ## says them as the desktop's Video Player does.
    precisionZoom*: float
      ## 3-Scrubber Precision Architecture: normalized zoom level `0.0..1.0`
      ## controlling the Precision Scrubber's window width (0.0 = full timeline,
      ## 1.0 = tightest precision window). Default `0.65` when `precisionZoomSet`
      ## is false.
    precisionZoomSet*: bool
    precisionCenterFrame*: int
      ## Frame at the centre of the Precision Scrubber's zoomed vicinity
      ## (`-1` follows `frameIndex` automatically; stays anchored during a
      ## precision drag so fine scrubbing never fights the pointer).
    precisionScrubbing*: bool
    zoomScrubbing*: bool

  VideoTransport* = object
    ## The transport row's state (Visual-Replay.md § Transport Controls,
    ## § Status Indicators), read from `VideoPlayerVM`.
    playing*: bool
    reverse*: bool
    rate*: int
      ## 1, 2, 4 or 8.
    buffering*: bool
    picker*: bool
    loading*: bool
    error*: string
      ## The player's error ("" for none): the controls are disabled.

  TransportButton* = object
    ## One control on the transport row, where it was painted.
    action*: VideoPlayerAction
    col*, width*: int

  FrameViewerScreen* = object
    ## One painted overlay, plus the counts a test asserts on.
    rows*: seq[StyledRow]
    area*: CellArea
    pictureRows*: int
      ## Rows of CELL RENDERING (or of magnifier) actually painted. Zero when
      ## the pane degraded — and the §2.6 assertion is that this is zero while
      ## `historyRows` and the title are not.
    pictureCols*: int
    historyRows*: int
    degradedRows*: int
    tierDrawn*: ImageTier
      ## The tier the picture was ACTUALLY drawn at, which is
      ## `magnifier.magnifierTier(capability.tier)` while magnified and
      ## `capability.tier` otherwise. Reported rather than inferred, because
      ## §4's "declares its tier" is a claim about what a user is looking at.
    scrubberRow*: int
      ## PLAT-51: the row of the pane's OWN frame scrubber (its bottom row),
      ## -1 when the pane has none (one frame or fewer, or no room).
    scrubberCol*, scrubberWidth*: int
    scrubberThumbCol*: int
      ## The cell the thumb (the frame shown) is painted on.
    sceneMarkCols*: seq[int]
      ## The cells a scene-boundary mark is painted on.
    transportRow*: int
      ## PLAT-59: the transport row, -1 when the pane draws none.
    transportButtons*: seq[TransportButton]
    drawScrubberRow*: int
      ## PLAT-59: the nested draw-call scrubber's row (the pane's bottom),
      ## -1 when it draws none.
    drawScrubberCol*, drawScrubberWidth*: int
    drawScrubberThumbCol*: int
    precisionScrubberRow*: int
      ## 3-Scrubber Row 2 (left): zoomed vicinity Precision Scrubber, -1 if none.
    precisionScrubberCol*, precisionScrubberWidth*: int
    precisionScrubberThumbCol*: int
    precisionStepBackCol*, precisionStepFwdCol*: int
      ## Fine `‹` / `›` 1-frame stepper columns flanking the Precision Scrubber.
    precisionFirstFrame*, precisionLastFrame*: int
    zoomSliderRow*: int
      ## 3-Scrubber Row 2 (right): Zoom / Precision window-width slider, -1 if none.
    zoomSliderCol*, zoomSliderWidth*: int
    zoomSliderThumbCol*: int
    graphicalControls*: bool
      ## True when transport + 3-scrubber tracks reserve blank cells for
      ## Kitty/Sixel graphical rendering (`host/scrubber_graphics.nim`).
    pictureTop*: int
      ## PLAT-59: the first row of the picture, -1 when none was painted —
      ## where a press on the frame is read back from.
    protocolRect*: CellArea
      ## PLAT-59: the cells reserved for a TIER-0 picture — blank here, the
      ## frame TRANSMITTED over them by the host after the frame
      ## (`host/frame_image.frameImageBytes`); empty when the picture is
      ## cells.
    candidatesEvaluated*: int
      ## The only WORK quantity this pane claims: candidate masks the per-cell
      ## argmin evaluated, summed over the picture. An EQUALITY against
      ## `tiers.candidatesPerCell` times the cell count is assertable, and it is
      ## identical on every build and memory manager — so no timing is claimed
      ## anywhere in this module (Verification-Harness-Traps §12b).

const
  FrameViewerTitle* = "FRAME VIEWER"
  PixelHistoryTitle* = "PIXEL HISTORY"
  TitleStyle* = CellStyle(role: srChromeTitle)
  MutedStyle* = CellStyle(role: srChromeMuted)
  DegradedStyle* = CellStyle(role: srChromeError)
  PassStyle* = CellStyle(role: srChromeSuccess)
  FailStyle* = CellStyle(role: srChromeError)
  SelectedStyle* = CellStyle(role: srChromeText, surface: srSurfaceSelection, bold: true)
  PassGlyph* = "+"
  FailGlyph* = "x"
    ## ASCII, deliberately. §2.5's tier exists for `TERM=dumb` and a CI log,
    ## and a pass/fail column that needed a Unicode tick would be the one
    ## column of this pane that vanished on the terminal the ASCII tier is for.
  CursorStyleOverlay* = CellStyle(reverse: true)
    ## §2.6: "It never silently omits an overlay, a selection marker or a
    ## magnifier cursor."
    ##
    ## `reverse` AND NOT A COLOUR, because `reverse` is the one attribute that
    ## survives every rung of CTUI-11's ladder including monochrome — see
    ## `app/theme/degradation.projectStyle`, whose `cdMonochrome` arm turns a
    ## background into exactly this. A coloured cursor would be invisible on a
    ## `TERM=dumb` terminal, which is the tier the cursor matters most on
    ## because the picture there is already coarse.
    ##
    ## AND THE COORDINATE IS PRINTED AS TEXT BESIDE IT. A highlight can be lost
    ## to a terminal that ignores `reverse`; `describeMagnifier`'s line cannot.

func rgbSpelling*(c: Rgb): string =
  ## A rendered colour as the `#RRGGBB` spelling `isonim_tui`'s compositor and
  ## `app/theme/degradation` both understand.
  ##
  ## The 24-bit rung is written here and quantised there, never the other way
  ## round: a pane that emitted `indexed:N` would have made the decision
  ## CTUI-11's ladder makes, one layer too early and with no terminal in scope.
  const Digits = "0123456789abcdef"
  result = "#"
  for v in [c.r, c.g, c.b]:
    result.add Digits[int(v) shr 4]
    result.add Digits[int(v) and 0xF]

func initFrameViewerModel*(): FrameViewerModel =
  ## The CLOSED pane. Named rather than relying on zero-initialisation, for
  ## `store/degraded_state.initDegradedStateSnapshot`'s reason: reordering a
  ## field must not silently change what "no frame viewer" means.
  FrameViewerModel(open: false, frameIndex: 0, frameCount: 0,
                   gap: fdgNone, magnified: false, history: @[],
                   selectedDrawCall: -1, historyRequested: false,
                   precisionZoom: 0.65, precisionZoomSet: false,
                   precisionCenterFrame: -1)

func isEmpty*(model: FrameViewerModel): bool =
  ## Whether the shell should leave the body alone. Closed IS empty.
  not model.open

func transmitsProtocol*(model: FrameViewerModel): bool =
  ## PLAT-59: whether a tier-0 frame is transmitted for this pane: the Video
  ## Player pane, holding the frame's pixels, on a terminal whose protocol
  ## this build emits (Kitty's and iTerm2's PNG, Sixel's pixels).
  model.pane and model.hasRaster and
    model.capability.protocol in {ImageProtocol.ipKitty, ImageProtocol.ipITerm2,
                                  ImageProtocol.ipSixel}

func drawableTierFor*(model: FrameViewerModel): ImageTier =
  ## The tier the PICTURE is drawn at, which is not always the tier the
  ## capability resolved to: §5's overlay renders at a cell tier even on a
  ## tier-0 terminal (`magnifier.magnifierTier`, whose header says why).
  if model.magnified: magnifierTier(model.capability.tier)
  else: model.capability.tier

func resolveGap*(model: FrameViewerModel; pictureCols, pictureRows: int):
    FrameDrawGap =
  ## WHY THIS PANE CANNOT DRAW, or `fdgNone`.
  ##
  ## ONE PREDICATE, and the binding calls this same function rather than
  ## re-deciding (Verification-Harness-Traps §14): the pane needs the answer to
  ## lay out its rectangle and the binding needs it to resolve a
  ## `PaneDegradation`, and two spellings of "can this draw?" is two things
  ## that can disagree while each agrees with itself.
  ##
  ## The ORDER is most-fundamental-first, on `resolveDegradation`'s own rule:
  ## a pane with no frame at all has a more basic problem than a pane whose
  ## tier has no glyph table, and telling a user to change `--image-tier` when
  ## no player is connected would be the instruction that does not help.
  if not model.hasRaster and model.encodedBytes == 0:
    return fdgPlayerAbsent
  let tier = model.drawableTierFor()
  if tier == itProtocol and model.transmitsProtocol:
    # PLAT-59: THE PANE HAS A PRODUCER NOW. The Video Player holds the
    # frame's pixels, and the host transmits them over the cells this pane
    # reserves (`protocolRect`) — the picture is the terminal's own decoding,
    # at the tier the title names.
    if pictureCols <= 0 or pictureRows <= 0:
      return fdgNoRoomForPicture
    return fdgNone
  if tier notin CellRenderableTiers:
    # THE SET THE RENDERER ITSELF GATES ON, and not `DrawableTiers` — which
    # contains `itProtocol`, the one tier `cell_render.renderCells` refuses, so
    # asking it here answered "you may paint this" for a Kitty terminal and the
    # exception escaped the shell (§14; the module header carries the
    # measurement). Tier 0 is the set's only non-member since the octant table
    # was verified, and tier 0 has no cells to paint.
    return fdgProtocolNotPainted
  if not model.hasRaster:
    # PLAT-14 bound 3. An ENCODED frame on a terminal that must render cells.
    # No `tier != itProtocol` guard any more: tier 0 has already returned above,
    # so every tier that reaches this line consumes a raster. The old
    # conjunction was the second half of the same defect — it let tier 0 past
    # the decoder question too, and there was nothing after it that could stop
    # a zero raster reaching `renderCells`.
    return fdgNoDecoder
  if pictureCols <= 0 or pictureRows <= 0:
    return fdgNoRoomForPicture
  fdgNone

func remedyFor*(gap: FrameDrawGap): string =
  ## §8.2's "how to get it", per gap. The ONE place a remedy is written, so the
  ## pane's message and the binding's `PaneDegradation` detail are one string.
  case gap
  of fdgNone: ""
  of fdgPlayerAbsent:
    "start ct-gfx-player for this recording, or open a recording that carries " &
    "graphics events"
  of fdgNoDecoder:
    # THIS REMEDY WAS STALE THE MOMENT `fdgProtocolNotPainted` EXISTED. It used
    # to end "use a Kitty or iTerm2 terminal, or --image-tier=protocol where the
    # path allows it", which sent a user to the tier this pane now reports it
    # cannot paint — a remedy naming a route that answers a different refusal is
    # the instruction that does not help, and it is the neighbour a repair
    # leaves behind (Verification-Harness-Traps §15).
    "this frame is not a PNG this build can decode (a JPEG, or a damaged " &
    "file), so a cell tier cannot draw it, and no --image-tier flag changes " &
    "that: an iTerm2 terminal decodes a JPEG in the TERMINAL"
  of fdgProtocolNotPainted:
    # THE ACTION FIRST, unlike the two remedies above, and for a measured
    # reason: this is the only remedy whose actionable half is a FLAG rather
    # than a sentence, and the pane truncates a remedy to the overlay's width —
    # at 70 columns the explanation alone fills the row and the flag falls off
    # the end, which is a remedy that cannot be acted on.
    "pick --image-tier=half-block (or another cell tier) to draw this frame " &
    "as cells here: a tier-0 frame is TRANSMITTED to the terminal as a " &
    "graphics payload, not painted as cells, and nothing in this build sends " &
    "one from this pane"
  of fdgNoRoomForPicture:
    "give the pane more rows, or close the pixel-history list"

proc titleText*(model: FrameViewerModel): string =
  ## §4's title row: what frame, how big, and AT WHICH TIER.
  ##
  ## The tier string is `ImageCapability.describe` verbatim — the same line
  ## every failure message in the image path quotes — so a user comparing a
  ## pane title with a `--image-tier` refusal is reading one sentence and not
  ## two renderings of it.
  result = FrameViewerTitle
  if model.pane and model.frameWords.len > 0:
    result.add "  " & model.frameWords
    if model.drawWords.len > 0:
      result.add "  " & model.drawWords
  elif model.frameCount > 0:
    result.add "  frame " & $model.frameIndex & "/" & $model.frameCount
  else:
    result.add "  frame " & $model.frameIndex
  if model.sourceWidth > 0 and model.sourceHeight > 0:
    result.add "  " & $model.sourceWidth & "x" & $model.sourceHeight & "px"
  result.add "  " & describe(model.capability)
  if model.magnified:
    # THE OVERLAY'S OWN TIER, when it differs from the frame's. Without this a
    # user magnifying on a Kitty terminal would read `image-tier=protocol` in a
    # title above a half-block picture, which is exactly the untrustworthy
    # screen §4's sentence exists to prevent.
    let drawn = model.drawableTierFor()
    if drawn != model.capability.tier:
      result.add "  magnifier=" & tierName(drawn)

proc historyTitleText*(model: FrameViewerModel): string =
  ## §6.1's list header, naming the **SOURCE PIXEL** the list is about.
  result = PixelHistoryTitle
  if model.historyRequested:
    result.add "  pixel " & $model.historyPixelX & "," & $model.historyPixelY
  else:
    result.add "  no pixel picked"
  result.add "  " & $model.history.len & " draw call(s)"
  if model.drawCalls > 0:
    result.add " of " & $model.drawCalls

proc historyRowSpans*(row: PixelHistoryRow; selected: bool;
                      width: int): StyledRow =
  ## One §6.1 row: `#3 + draw_quad  d:pass s:pass b:pass c:pass  scene.c:114`.
  ##
  ## The four test columns are §6.1's own — "pass/fail for depth, stencil,
  ## blend and cull" — and they are printed even when they all pass, because a
  ## row that only showed the failing test would make "this draw call touched
  ## the pixel and passed everything" indistinguishable from "this row has no
  ## test data".
  result = @[]
  if width <= 0:
    return
  let statusStyle = if row.passed: PassStyle else: FailStyle
  let nameStyle = if selected: SelectedStyle else: DefaultCellStyle
  var parts: seq[StyledSpan] = @[]
  parts.add StyledSpan(text: "#" & $row.drawCallIndex & " ", style: MutedStyle)
  parts.add StyledSpan(text: (if row.passed: PassGlyph else: FailGlyph),
                       style: statusStyle)
  parts.add StyledSpan(text: " " & row.name, style: nameStyle)
  parts.add StyledSpan(
    text: "  d:" & row.depth & " s:" & row.stencil & " b:" & row.blend &
          " c:" & row.cull,
    style: MutedStyle)
  if row.path.len > 0:
    parts.add StyledSpan(text: "  " & pathBaseName(row.path) & ":" & $row.line,
                         style: MutedStyle)
  var used = 0
  for part in parts:
    if used >= width:
      break
    let fitted = truncateToCells(part.text, width - used)
    if fitted.len == 0:
      continue
    result.add StyledSpan(text: fitted, style: part.style)
    used += cellWidthOf(fitted)

proc gridRowSpans*(grid: CellGrid; row: int; width: int;
                   cursorCol = -1; cursorRow = -1;
                   cursorCols = 0; cursorRows = 0): StyledRow =
  ## One row of a rendered picture, as styled spans.
  ##
  ## The cursor block is `cursorCols x cursorRows` CELLS at `(cursorCol,
  ## cursorRow)`, which is one SOURCE PIXEL at the magnifier's zoom — see
  ## `magnifier.cursorCell`. Passing the block rather than a single cell is
  ## what keeps the marker over the whole pixel: a cursor drawn on one cell of
  ## a 2x1-cell pixel would be a half-pixel highlight, which says something
  ## about a coordinate that is not true.
  result = @[]
  if width <= 0 or row < 0 or row >= grid.rows:
    return
  var col = 0
  while col < grid.cols and col < width:
    let cell = grid.cellAt(col, row)
    var style = CellStyle(fg: rgbSpelling(cell.fg))
    if grid.tier != itAscii:
      # §2.5's ramp carries its picture in the GLYPH and `renderCells` leaves
      # an ASCII cell's `bg` at the zero `Rgb` — "no opinion", not black.
      # Painting it would put a black rectangle over the user's own terminal
      # background at every cell, which is the DIFFERENT picture PLAT-14's M32
      # arm exists to keep out of the emitter. The same rule, one layer up.
      style.bg = rgbSpelling(cell.bg)
    if cursorCols > 0 and cursorRows > 0 and
       col >= cursorCol and col < cursorCol + cursorCols and
       row >= cursorRow and row < cursorRow + cursorRows:
      style.reverse = true
    result.add StyledSpan(text: cell.glyph, style: style)
    inc col

const
  SceneMarkGlyph* = canonical(grBoxCross)
    ## A scene boundary on the frame scrubber's track (ASCII `+`).
  DefaultPrecisionZoom* = 0.65
    ## Out-of-the-box zoom level on the Precision Scrubber (`0.0..1.0`):
    ## focuses on a comfortable vicinity around the playhead so cell-quantized
    ## terminal drags scrub smoothly frame-by-frame.
  MinPrecisionWindowFrames* = 8
    ## Tightest Precision Scrubber span at `precisionZoom == 1.0`.
  TransportIconCells* = 3
    ## Width of one graphical transport icon button (matches top bar's 3-cell
    ## aspect-corrected button slot).

func usesGraphicalControls*(model: FrameViewerModel): bool =
  ## True when the Video Player pane paints crisp Kitty/Sixel vector controls
  ## (transport strip + 3-scrubber precision deck) instead of text glyphs.
  model.pane and model.capability.protocol in {ImageProtocol.ipKitty,
                                               ImageProtocol.ipSixel}

func effectivePrecisionZoom*(model: FrameViewerModel): float =
  ## Normalized zoom `0.0..1.0` controlling Precision Scrubber window width.
  if model.precisionZoomSet:
    clamp(model.precisionZoom, 0.0, 1.0)
  else:
    DefaultPrecisionZoom

func precisionWindow*(model: FrameViewerModel):
    tuple[firstFrame, lastFrame: int, zoomFactor: float] =
  ## The `[firstFrame .. lastFrame]` sub-range currently displayed by the
  ## Precision Scrubber and its magnification factor (`>= 1.0`).
  if model.frameCount <= 1:
    return (0, 0, 1.0)
  let total = model.frameCount
  let minSpan = min(total, MinPrecisionWindowFrames)
  let zoom = model.effectivePrecisionZoom()
  let ratio = float(total) / float(max(1, minSpan))
  let spanF = float(total) / pow(ratio, zoom)
  let span = clamp(int(round(spanF)), minSpan, total)
  let center =
    if model.precisionCenterFrame >= 0 and model.precisionCenterFrame < total:
      model.precisionCenterFrame
    else:
      clamp(model.frameIndex, 0, total - 1)
  var firstF = center - (span div 2)
  var lastF = firstF + span - 1
  if firstF < 0:
    firstF = 0
    lastF = min(total - 1, span - 1)
  if lastF >= total:
    lastF = total - 1
    firstF = max(0, total - span)
  let actualSpan = max(1, lastF - firstF + 1)
  let factor = float(total) / float(actualSpan)
  (firstF, lastF, factor)

func formatPrecisionSpan*(firstFrame, lastFrame: int): string =
  ## Compact time-window span readout for the `Precision` slider (e.g. `24f`).
  let span = max(1, lastFrame - firstFrame + 1)
  $span & "f"

func hasFrameScrubber*(model: FrameViewerModel; area: CellArea): bool =
  ## PLAT-51 (CodeTracer-TUI-Graphics.md §4): the pane has its OWN scrubber,
  ## along its bottom row, as the desktop's Video Player does — when there
  ## is more than one frame to scrub and room for the title, one picture row
  ## and the track.
  model.frameCount > 1 and area.width >= 2 and area.height >= 3

func hasPrecisionScrubber*(model: FrameViewerModel; area: CellArea): bool =
  ## 3-Scrubber Row 2: the zoomed Precision Scrubber + Zoom Slider live side
  ## by side directly underneath the full-width Coarse Scrubber in the Video
  ## Player pane when there are multiple frames and room.
  model.pane and model.frameCount > 1 and area.width >= 24 and area.height >= 5

func hasDrawScrubber*(model: FrameViewerModel; area: CellArea): bool =
  ## PLAT-59 (CodeTracer-TUI-Graphics.md §4): "Draw-call granularity … is a
  ## second axis, and it is a nested scrubber INSIDE this pane (under the
  ## frame scrubbers)" — the pane's bottom row, over the shown frame's draw
  ## calls, when it has more than one and there is room.
  model.pane and model.drawCount > 1 and area.width >= 2 and area.height >= 6

func hasTransport*(model: FrameViewerModel; area: CellArea): bool =
  ## PLAT-59: the transport row (Visual-Replay.md § Transport Controls).
  model.pane and area.width >= 2 and area.height >= 3

func drawScrubberRow*(model: FrameViewerModel; area: CellArea): int =
  if model.hasDrawScrubber(area): area.row + area.height - 1 else: -1

func precisionScrubberRow*(model: FrameViewerModel; area: CellArea): int =
  ## 3-Scrubber Row 2: directly beneath the Coarse Scrubber (above draw
  ## scrubber when present).
  if model.hasPrecisionScrubber(area):
    area.row + area.height - 1 - (if model.hasDrawScrubber(area): 1 else: 0)
  else: -1

func frameScrubberRow*(model: FrameViewerModel; area: CellArea): int =
  ## 3-Scrubber Row 1 (Coarse Scrubber): above Precision Scrubber (and Draw
  ## Scrubber when present). For the PLAT-15 overlay (`pane == false`), this
  ## remains the bottom row.
  if model.hasFrameScrubber(area):
    area.row + area.height - 1 -
      (if model.hasDrawScrubber(area): 1 else: 0) -
      (if model.hasPrecisionScrubber(area): 1 else: 0)
  else: -1

func transportRowOf*(model: FrameViewerModel; area: CellArea): int =
  ## Above the 2-row 3-scrubber deck.
  if not model.hasTransport(area):
    return -1
  area.row + area.height - 1 -
    (if model.hasFrameScrubber(area): 1 else: 0) -
    (if model.hasPrecisionScrubber(area): 1 else: 0) -
    (if model.hasDrawScrubber(area): 1 else: 0)

func coarseTrackBounds*(model: FrameViewerModel; area: CellArea):
    tuple[col, width: int] =
  ## Screen columns of the Coarse Scrubber track. For the overlay (`pane ==
  ## false`) or very narrow panes, the track spans the whole width; in the
  ## Video Player pane it is flanked by crisp `0` / `N-1` range labels.
  if not model.hasFrameScrubber(area):
    return (-1, 0)
  if not model.pane or area.width < 24:
    return (area.col, area.width)
  let leftLabel = " 0 "
  let rightLabel = " " & $(model.frameCount - 1) & " "
  let trackW = area.width - leftLabel.len - rightLabel.len
  if trackW < 8:
    return (area.col, area.width)
  (area.col + leftLabel.len, trackW)

type
  Row2Layout* = object
    precLabelCol*: int
    precLabelText*: string
    precStepBackCol*: int
    precStartCol*: int
    precStartText*: string
    precTrackCol*, precTrackWidth*: int
    precEndCol*: int
    precEndText*: string
    precStepFwdCol*: int
    hasZoom*: bool
    zoomLabelCol*: int
    zoomLabelText*: string
    zoomTrackCol*, zoomTrackWidth*: int
    zoomValCol*: int
    zoomValText*: string

func row2Layout*(model: FrameViewerModel; area: CellArea): Row2Layout =
  ## Exact column partitioning for Zahary's 2-row 3-scrubber deck's Row 2:
  ## two labelled shorter time-scrubbing controls side by side:
  ##   ` Fine ‹ 18 [====Fine Track====] 42 ›   Precision [==Span==] 25f `
  if not model.hasPrecisionScrubber(area):
    return
  let win = model.precisionWindow()
  let right = area.col + area.width
  let compact = area.width < 58
  let showPrecision = area.width >= 40
  let precLabel = " Fine "
  let spanLabel = if compact: " Prec " else: " Precision "
  let spanVal = " " & formatPrecisionSpan(win.firstFrame, win.lastFrame) & " "
  let spanBlockW =
    if showPrecision:
      let desired = clamp(area.width * 32 div 100, 18, 38)
      min(desired, area.width - 20)
    else: 0
  let precEndCol = right - spanBlockW - (if showPrecision: 2 else: 0)

  var c = area.col
  result.precLabelCol = c
  result.precLabelText = precLabel
  c += precLabel.len
  result.precStepBackCol = c
  c += 2   # `‹ `
  result.precStartCol = c
  result.precStartText = $win.firstFrame & " "
  c += result.precStartText.len
  let endText = " " & $win.lastFrame
  let tailW = endText.len + 2  # ` 42 ›`
  let trackW = max(4, precEndCol - c - tailW)
  result.precTrackCol = c
  result.precTrackWidth = trackW
  c += trackW
  result.precEndCol = c
  result.precEndText = endText
  c += endText.len + 1
  result.precStepFwdCol = min(right - 1, c)

  if showPrecision and spanBlockW >= 12:
    var zc = right - spanBlockW
    result.hasZoom = true
    result.zoomLabelCol = zc
    result.zoomLabelText = spanLabel
    zc += spanLabel.len
    let zTrackW = max(4, right - zc - spanVal.len)
    result.zoomTrackCol = zc
    result.zoomTrackWidth = zTrackW
    result.zoomValCol = zc + zTrackW
    result.zoomValText = spanVal

func drawTrackBounds*(model: FrameViewerModel; area: CellArea):
    tuple[col, width: int] =
  ## Screen columns of the nested Draw-Call Scrubber track.
  if not model.hasDrawScrubber(area):
    return (-1, 0)
  if area.width < 28:
    return (area.col, area.width)
  let leftLabel = " Draw "
  let rightLabel = " " & $(max(0, model.drawInFrame) + 1) & "/" &
                   $model.drawCount & " "
  let trackW = area.width - leftLabel.len - rightLabel.len
  if trackW < 8:
    return (area.col, area.width)
  (area.col + leftLabel.len, trackW)

func drawAtColumn*(model: FrameViewerModel; area: CellArea; col: int): int =
  ## The draw call (within the shown frame) a press at screen column `col`
  ## on the draw-call scrubber names; -1 when the pane has none.
  if not model.hasDrawScrubber(area):
    return -1
  let b = model.drawTrackBounds(area)
  if b.width <= 1: return 0
  let local = max(0, min(col - b.col, b.width - 1))
  int(round(float(local) / float(b.width - 1) * float(model.drawCount - 1)))

const
  ActiveControlStyle* = CellStyle(role: srChromeText,
                                  surface: srSurfaceSelection, bold: true)
  ScrubberLabelStyle* = CellStyle(role: srChromeMuted)
  ScrubberActiveLabelStyle* = CellStyle(role: srChromeInfo)
  ScrubberFillStyle* = CellStyle(role: srChromeInfo)
  PrecisionFillStyle* = CellStyle(role: srSyntaxType)
  ZoomFillStyle* = CellStyle(role: srSyntaxKeyword)
  DrawFillStyle* = CellStyle(role: srSyntaxMetatag)

func transportLabel*(t: VideoTransport; action: VideoPlayerAction): string =
  videoTransportLabel(action, t.playing)

func transportUnicodeGlyph*(t: VideoTransport; action: VideoPlayerAction): string =
  ## Refined Unicode transport symbols for non-graphical fallback (replacing
  ## raw `[|<][<<][<F]` ASCII brackets).
  case action
  of VpaJumpStart: "⏮"
  of VpaRewind: "⏪"
  of VpaStepFrameBack: "⏴"
  of VpaStepDrawBack: "◁"
  of VpaTogglePlay: (if t.playing: "⏸" else: "▶")
  of VpaStepDrawForward: "▷"
  of VpaStepFrameForward: "⏵"
  of VpaFastForward: "⏩"
  of VpaJumpEnd: "⏭"
  of VpaTogglePicker: "⌖"
  of VpaCancelPicker: "×"

func transportStatus*(t: VideoTransport): string =
  videoTransportStatus(t.playing, t.reverse, t.rate, t.buffering, t.loading,
                       t.error)

func frameColumn*(frameCount, frame, width: int): int =
  ## The cell of the track `frame` is at: the first frame at the first cell,
  ## the last at the last.
  if frameCount <= 1 or width <= 1: 0
  else: int(round(float(max(0, min(frame, frameCount - 1))) /
                  float(frameCount - 1) * float(width - 1)))

func frameAtColumn*(model: FrameViewerModel; area: CellArea; col: int): int =
  ## The frame a press at screen column `col` on the Coarse Scrubber names:
  ## range `0` to `frameCount - 1`. -1 when the pane has no scrubber.
  if not model.hasFrameScrubber(area):
    return -1
  let b = model.coarseTrackBounds(area)
  if b.width <= 1: return 0
  let local = max(0, min(col - b.col, b.width - 1))
  int(round(float(local) / float(b.width - 1) * float(model.frameCount - 1)))

func precisionFrameAtColumn*(model: FrameViewerModel; area: CellArea;
                             col: int): int =
  ## The frame a press/drag at screen column `col` on the Precision Scrubber
  ## names, mapped across `[win.firstFrame .. win.lastFrame]`.
  if not model.hasPrecisionScrubber(area):
    return -1
  let r2 = model.row2Layout(area)
  let win = model.precisionWindow()
  if r2.precTrackWidth <= 1 or win.lastFrame <= win.firstFrame:
    return win.firstFrame
  let local = max(0, min(col - r2.precTrackCol, r2.precTrackWidth - 1))
  win.firstFrame + int(round(float(local) / float(r2.precTrackWidth - 1) *
                             float(win.lastFrame - win.firstFrame)))

func zoomAtColumn*(model: FrameViewerModel; area: CellArea; col: int): float =
  ## Normalized zoom `0.0..1.0` for a press/drag at screen column `col` on the
  ## Zoom / Precision Slider.
  if not model.hasPrecisionScrubber(area):
    return model.effectivePrecisionZoom()
  let r2 = model.row2Layout(area)
  if not r2.hasZoom or r2.zoomTrackWidth <= 1:
    return model.effectivePrecisionZoom()
  let local = max(0, min(col - r2.zoomTrackCol, r2.zoomTrackWidth - 1))
  clamp(float(local) / float(r2.zoomTrackWidth - 1), 0.0, 1.0)

proc paintTransport(g: var StyledGrid; area: CellArea;
                    model: FrameViewerModel;
                    screen: var FrameViewerScreen) =
  ## The transport row: crisp graphical Kitty/Sixel vector buttons when
  ## graphics are active, or refined Unicode icon pills otherwise, followed by
  ## the playback status and frame readout.
  let row = model.transportRowOf(area)
  if row < 0:
    return
  screen.transportRow = row
  var col = area.col
  let right = area.col + area.width
  let disabled = model.transport.error.len > 0
  let graphical = model.usesGraphicalControls()
  let asciiOnly = g.glyphs.tier == tierAscii
  for action in VideoTransportOrder:
    let (label, w) =
      if graphical:
        (spaces(TransportIconCells), TransportIconCells)
      elif asciiOnly:
        let s = " " & model.transport.transportLabel(action) & " "
        (s, cellWidthOf(s))
      else:
        let s = " " & model.transport.transportUnicodeGlyph(action) & " "
        (s, cellWidthOf(s))
    if col + w > right:
      break
    let active = (action == VpaTogglePicker and model.transport.picker) or
                 (action == VpaTogglePlay and model.transport.playing)
    let style =
      if disabled: MutedStyle
      elif active: ActiveControlStyle
      else: DefaultCellStyle
    g.paint(row, col, label, style)
    screen.transportButtons.add TransportButton(action: action, col: col,
                                                width: w)
    col += w
  let status = "  " & model.transport.transportStatus()
  if col < right:
    let style = if disabled: DegradedStyle else: MutedStyle
    g.paint(row, col, truncateToCells(status, right - col), style)
  if model.frameWords.len > 0:
    let readout = " " & model.frameWords & " "
    let rw = cellWidthOf(readout)
    if right - rw > col + cellWidthOf(status):
      g.paint(row, right - rw, readout, MutedStyle)

proc paintRefinedTrack(g: var StyledGrid; row, col, width, thumbIdx: int;
                       fillStyle: CellStyle; thumbGlyph: string;
                       vpStart = -1; vpEnd = -1) =
  ## Clean Unicode fallback track (`━` filled, `─` unfilled, `●`/`◆` thumb)
  ## with optional viewport bracket markers for the Precision window.
  let ascii = g.glyphs.tier == tierAscii
  let filledCh = if ascii: "=" else: "━"
  let emptyCh = if ascii: "-" else: "─"
  let thumbCh = if ascii: "O" else: thumbGlyph
  for i in 0 ..< width:
    if i == thumbIdx:
      g.paint(row, col + i, thumbCh, CellStyle(role: srChromeText, bold: true))
    elif vpStart >= 0 and (i == vpStart or i == vpEnd) and not ascii:
      g.paint(row, col + i, "┃", PrecisionFillStyle)
    elif i < thumbIdx:
      g.paint(row, col + i, filledCh, fillStyle)
    else:
      g.paint(row, col + i, emptyCh, TrackStyle)

proc paintDrawScrubber(g: var StyledGrid; area: CellArea;
                       model: FrameViewerModel;
                       screen: var FrameViewerScreen) =
  ## The nested draw-call scrubber, over the shown frame's draw calls.
  let row = model.drawScrubberRow(area)
  if row < 0:
    return
  let b = model.drawTrackBounds(area)
  let at = frameColumn(model.drawCount, max(0, model.drawInFrame), b.width)
  if b.col > area.col:
    g.paint(row, area.col, " Draw ", ScrubberLabelStyle)
    let rLabel = " " & $(max(0, model.drawInFrame) + 1) & "/" &
                 $model.drawCount & " "
    g.paint(row, b.col + b.width,
            truncateToCells(rLabel, area.col + area.width - (b.col + b.width)),
            ScrubberLabelStyle)
  if model.usesGraphicalControls():
    g.paint(row, b.col, spaces(b.width), DefaultCellStyle)
  else:
    g.paintRefinedTrack(row, b.col, b.width, at, DrawFillStyle, "◆")
  screen.drawScrubberRow = row
  screen.drawScrubberCol = b.col
  screen.drawScrubberWidth = b.width
  screen.drawScrubberThumbCol = b.col + at

proc paintPrecisionAndZoomRow(g: var StyledGrid; area: CellArea;
                              model: FrameViewerModel;
                              screen: var FrameViewerScreen) =
  ## 3-Scrubber Row 2: two labelled shorter scrubbers side by side below the
  ## full-width Coarse Scrubber — `Precision` (zoomed vicinity + `‹`/`›` fine
  ## steppers) on the left and `Zoom` (precision window-width slider) on the
  ## right.
  let row = model.precisionScrubberRow(area)
  if row < 0:
    return
  let r2 = model.row2Layout(area)
  let win = model.precisionWindow()
  let span = max(1, win.lastFrame - win.firstFrame)
  let rel = clamp(model.frameIndex - win.firstFrame, 0, span)
  let precAt =
    if r2.precTrackWidth <= 1: 0
    else: int(round(float(rel) / float(span) * float(r2.precTrackWidth - 1)))
  let ascii = g.glyphs.tier == tierAscii

  g.paint(row, r2.precLabelCol, r2.precLabelText, ScrubberActiveLabelStyle)
  g.paint(row, r2.precStepBackCol, (if ascii: "<" else: "‹"), DefaultCellStyle)
  g.paint(row, r2.precStartCol, r2.precStartText, ScrubberLabelStyle)
  if model.usesGraphicalControls():
    g.paint(row, r2.precTrackCol, spaces(r2.precTrackWidth), DefaultCellStyle)
  else:
    g.paintRefinedTrack(row, r2.precTrackCol, r2.precTrackWidth, precAt,
                        PrecisionFillStyle, "◆")
  g.paint(row, r2.precEndCol, r2.precEndText, ScrubberLabelStyle)
  g.paint(row, r2.precStepFwdCol, (if ascii: ">" else: "›"), DefaultCellStyle)

  screen.precisionScrubberRow = row
  screen.precisionScrubberCol = r2.precTrackCol
  screen.precisionScrubberWidth = r2.precTrackWidth
  screen.precisionScrubberThumbCol = r2.precTrackCol + precAt
  screen.precisionStepBackCol = r2.precStepBackCol
  screen.precisionStepFwdCol = r2.precStepFwdCol
  screen.precisionFirstFrame = win.firstFrame
  screen.precisionLastFrame = win.lastFrame

  if r2.hasZoom:
    let z = model.effectivePrecisionZoom()
    let zAt =
      if r2.zoomTrackWidth <= 1: 0
      else: int(round(z * float(r2.zoomTrackWidth - 1)))
    g.paint(row, r2.zoomLabelCol, r2.zoomLabelText, ScrubberActiveLabelStyle)
    if model.usesGraphicalControls():
      g.paint(row, r2.zoomTrackCol, spaces(r2.zoomTrackWidth), DefaultCellStyle)
    else:
      g.paintRefinedTrack(row, r2.zoomTrackCol, r2.zoomTrackWidth, zAt,
                          ZoomFillStyle, "●")
    g.paint(row, r2.zoomValCol, r2.zoomValText, ScrubberLabelStyle)
    screen.zoomSliderRow = row
    screen.zoomSliderCol = r2.zoomTrackCol
    screen.zoomSliderWidth = r2.zoomTrackWidth
    screen.zoomSliderThumbCol = r2.zoomTrackCol + zAt

proc paintFrameScrubber(g: var StyledGrid; area: CellArea;
                        model: FrameViewerModel;
                        screen: var FrameViewerScreen) =
  ## 3-Scrubber Row 1 (Coarse Scrubber) in the Video Player pane, or PLAT-51's
  ## full-width track on the PLAT-15 overlay (`pane == false`).
  let row = model.frameScrubberRow(area)
  if row < 0:
    return
  let b = model.coarseTrackBounds(area)
  let w = b.width
  let at = frameColumn(model.frameCount, model.frameIndex, w)
  if not model.pane:
    # Preserve PLAT-15 / PLAT-51 overlay rendering byte-for-byte.
    let cells = thumbCells(ThumbSpan(start: at * 8, length: 8), w,
                           vertical = false,
                           modern = g.scrollbars.options.modernUnicode,
                           glyphs = g.glyphs)
    for i, cell in cells:
      g.paint(row, b.col + i, cell.glyph, styleOf(cell.kind))
    for f in model.sceneMarks:
      if f < 0 or f >= model.frameCount:
        continue
      let x = frameColumn(model.frameCount, f, w)
      if x == at:
        continue
      g.paint(row, b.col + x, g.glyphText(grBoxCross), MarkStyle)
      if x notin screen.sceneMarkCols:
        screen.sceneMarkCols.add x
  else:
    if b.col > area.col:
      g.paint(row, area.col, " 0 ", ScrubberLabelStyle)
      let rLabel = " " & $(model.frameCount - 1) & " "
      g.paint(row, b.col + w,
              truncateToCells(rLabel, area.col + area.width - (b.col + w)),
              ScrubberLabelStyle)
    if model.usesGraphicalControls():
      g.paint(row, b.col, spaces(w), DefaultCellStyle)
    else:
      let win = model.precisionWindow()
      let vpStart = frameColumn(model.frameCount, win.firstFrame, w)
      let vpEnd = frameColumn(model.frameCount, win.lastFrame, w)
      g.paintRefinedTrack(row, b.col, w, at, ScrubberFillStyle, "●",
                          vpStart = vpStart, vpEnd = vpEnd)
      for f in model.sceneMarks:
        if f < 0 or f >= model.frameCount:
          continue
        let x = frameColumn(model.frameCount, f, w)
        if x == at:
          continue
        g.paint(row, b.col + x, g.glyphText(grBoxCross), MarkStyle)
        if x notin screen.sceneMarkCols:
          screen.sceneMarkCols.add x
    for f in model.sceneMarks:
      if f >= 0 and f < model.frameCount:
        let x = frameColumn(model.frameCount, f, w)
        if x != at and x notin screen.sceneMarkCols:
          screen.sceneMarkCols.add x
  screen.scrubberRow = row
  screen.scrubberCol = b.col
  screen.scrubberWidth = w
  screen.scrubberThumbCol = b.col + at

proc paintFrameViewer*(g: var StyledGrid; area: CellArea;
                       model: FrameViewerModel): FrameViewerScreen =
  ## Paint the overlay into `area` of `g`, and report what it painted.
  ##
  ## The layout, top to bottom: the title row, the picture (or the report that
  ## replaces it), the magnifier's coordinate line when magnified, the
  ## pixel-history title and its rows. THE TITLE AND THE HISTORY ARE PAINTED
  ## WHETHER OR NOT THE PICTURE IS, which is §2.6 as control flow rather than
  ## as a comment.
  result = FrameViewerScreen(rows: @[], area: area, pictureRows: 0,
                             pictureCols: 0, historyRows: 0, degradedRows: 0,
                             tierDrawn: model.drawableTierFor(),
                             candidatesEvaluated: 0, scrubberRow: -1,
                             scrubberCol: -1, scrubberWidth: 0,
                             scrubberThumbCol: -1, transportRow: -1,
                             drawScrubberRow: -1, drawScrubberCol: -1,
                             drawScrubberThumbCol: -1,
                             precisionScrubberRow: -1,
                             precisionScrubberCol: -1,
                             precisionScrubberThumbCol: -1,
                             precisionStepBackCol: -1,
                             precisionStepFwdCol: -1,
                             zoomSliderRow: -1, zoomSliderCol: -1,
                             zoomSliderThumbCol: -1,
                             graphicalControls: model.usesGraphicalControls(),
                             pictureTop: -1,
                             protocolRect: CellArea())
  if area.width <= 0 or area.height <= 0:
    return

  g.paint(area.row, area.col, truncateToCells(model.titleText(), area.width),
          TitleStyle)
  if area.height <= 1:
    for r in area.row ..< area.row + area.height:
      result.rows.add g.rowSpansIn(r, area.col, area.width)
    return

  # ---- how the rows are divided ------------------------------------------
  #
  # The history list is given what it asks for up to half the body, and the
  # picture takes the rest. The history is bounded FIRST because §6.2's point
  # is that "pixel history is mostly text" — but a list that took the whole
  # pane would leave no picture to pick a pixel WITH, which is the one thing
  # the terminal front-end cannot do without.
  # PLAT-51: the pane's own frame scrubber takes the bottom row.
  let scrubberRows = (if model.hasFrameScrubber(area): 1 else: 0) +
                     (if model.hasPrecisionScrubber(area): 1 else: 0) +
                     (if model.hasDrawScrubber(area): 1 else: 0) +
                     (if model.hasTransport(area): 1 else: 0)
  let body = area.height - 1 - scrubberRows
  let magnifierLine = if model.magnified: 1 else: 0
  let wantHistory =
    if model.history.len > 0 or model.historyRequested: model.history.len + 1
    else: 0
  let historyHeight = max(0, min(wantHistory, body div 2))
  let pictureHeight = max(0, body - historyHeight - magnifierLine)
  let gap = model.resolveGap(area.width, pictureHeight)

  var atRow = area.row + 1

  if gap == fdgNone and model.drawableTierFor() == itProtocol:
    # PLAT-59: TIER 0 — the cells the frame is transmitted over, reserved
    # blank at the fit's extent (the aspect corrected, never enlarged past the
    # rectangle); the host places the picture there after the frame.
    let fit = fitToCells(model.sourceWidth, model.sourceHeight,
                         model.capability.cellAspectOf, area.width,
                         pictureHeight)
    let cols = max(1, min(fit.cols, area.width))
    let rows = max(1, min(fit.rows, pictureHeight))
    for r in 0 ..< rows:
      g.paint(atRow + r, area.col, spaces(cols))
    result.protocolRect = CellArea(col: area.col, row: atRow, width: cols,
                                   height: rows)
    result.pictureTop = atRow
    result.pictureCols = cols
    result.pictureRows = rows
    atRow += rows
  elif gap == fdgNone:
    let tier = model.drawableTierFor()
    let grid =
      if model.magnified:
        renderMagnifier(model.raster, model.magnifier, model.capability.tier)
      else:
        # THE ASPECT IS THE TERMINAL'S CELL (`CSI 16 t`, PLAT-14 bound 9's
        # producer), or §2.4's 1:2 default where it did not say. The frame is
        # DITHERED (error diffusion, `cell_render`'s header); the magnifier
        # above is not, because it must show each pixel's own colour.
        renderCells(model.raster, tier,
                    fitToCells(model.sourceWidth, model.sourceHeight,
                               model.capability.cellAspectOf, area.width,
                               pictureHeight), dither = dmDiffusion)
    result.candidatesEvaluated = grid.candidatesEvaluated
    result.pictureCols = min(grid.cols, area.width)
    result.pictureTop = atRow
    var cursorCol = -1
    var cursorRow = -1
    var cursorCols = 0
    var cursorRows = 0
    if model.magnified:
      let (cc, cr) = model.magnifier.cursorCell()
      cursorCol = cc
      cursorRow = cr
      cursorCols = model.magnifier.zoomCols
      cursorRows = model.magnifier.zoomRows
    for r in 0 ..< min(grid.rows, pictureHeight):
      var at = area.col
      for span in gridRowSpans(grid, r, area.width, cursorCol, cursorRow,
                               cursorCols, cursorRows):
        g.paint(atRow, at, span.text, span.style)
        at += cellWidthOf(span.text)
      inc atRow
      inc result.pictureRows
  else:
    # THE PICTURE REGION SAYS WHY, AND THE PANE KEEPS GOING. Two rows at most:
    # what is missing, and how to get it. `degradedMessage` is what the binding
    # resolved §14's row into; `remedyFor` is the same string the binding's
    # detail quotes, so the pane and the report cannot come to differ.
    let message =
      if model.degradedMessage.len > 0: model.degradedMessage
      else: "this frame cannot be drawn here (" & $gap & ")"
    if pictureHeight >= 1:
      g.paint(atRow, area.col, truncateToCells(message, area.width),
              DegradedStyle)
      inc atRow
      inc result.degradedRows
    if pictureHeight >= 2:
      g.paint(atRow, area.col,
              truncateToCells(remedyFor(gap), area.width), MutedStyle)
      inc atRow
      inc result.degradedRows

  if model.magnified and atRow < area.row + area.height:
    # §5's reported coordinate, AS TEXT. The highlight above can be lost to a
    # terminal that ignores `reverse`; this line cannot, and it is the value
    # `pixel_history_vm` receives.
    g.paint(atRow, area.col,
            truncateToCells(describeMagnifier(model.magnifier), area.width),
            MutedStyle)
    inc atRow

  let bottom = area.row + area.height - scrubberRows
  if historyHeight >= 1 and atRow < bottom:
    g.paint(atRow, area.col,
            truncateToCells(model.historyTitleText(), area.width), TitleStyle)
    inc atRow
    var shown = 0
    while shown < model.history.len and shown < historyHeight - 1 and
          atRow < bottom:
      var at = area.col
      for span in historyRowSpans(model.history[shown],
                                 shown == model.selectedDrawCall, area.width):
        g.paint(atRow, at, span.text, span.style)
        at += cellWidthOf(span.text)
      inc atRow
      inc shown
      inc result.historyRows

  paintTransport(g, area, model, result)
  paintFrameScrubber(g, area, model, result)
  paintPrecisionAndZoomRow(g, area, model, result)
  paintDrawScrubber(g, area, model, result)

  for r in area.row ..< area.row + area.height:
    result.rows.add g.rowSpansIn(r, area.col, area.width)

proc frameViewerScreen*(model: FrameViewerModel;
                        width, height: int): FrameViewerScreen =
  ## The pane on a screen of its own — the shape a Tier-1 test uses, exactly as
  ## `call_stack.callStackScreen` is.
  var g = newStyledGrid(width, height)
  result = paintFrameViewer(
    g, CellArea(col: 0, row: 0, width: width, height: height), model)

proc frameViewerRows*(model: FrameViewerModel;
                      width, height: int): seq[StyledRow] =
  frameViewerScreen(model, width, height).rows

proc frameViewerText*(model: FrameViewerModel;
                      width, height: int): seq[string] =
  ## The pane as plain text, one string per row.
  result = @[]
  for row in frameViewerRows(model, width, height):
    result.add rowText(row)

proc emitFrameViewerPicture*(model: FrameViewerModel;
                             width, height: int;
                             writing = cwTrueColor): EmittedImage =
  ## THE BYTES, for the path that has them.
  ##
  ## §7's rule that a claim about what a terminal is told is a claim about a
  ## BYTE STRING, applied to this pane: `emit.emitCellImage`, for a CELL tier.
  ## Tier 0's bytes are `emit.emitProtocolImage`'s, sent by the host
  ## (`host/frame_image`) from the frame's pixels, not from here. Nothing else
  ## in `app/` produces
  ## terminal bytes for an image, and the reason this exists beside the painter
  ## rather than inside it is that the painter's output is a `StyledGrid` the
  ## compositor owns — a tier-0 emission has no cells and cannot go through it.
  ##
  ## RAISES for a model that cannot draw, by the same rule
  ## `cell_render.glyphFor` raises: a caller must ask `resolveGap` first, and
  ## an emitter that answered an empty string for an undrawable model would
  ## make "nothing was emitted" and "this tier cannot draw" the same value.
  ##
  ## **ONE REFUSAL, FROM `resolveGap`.** An unmagnified tier-0 model used to be
  ## refused twice — once here, by a second `capability.tier == itProtocol`
  ## test, because `resolveGap` answered `fdgNone` for it. That answer was the
  ## PANE's defect (see the module header), and with it repaired the second test
  ## is unreachable: `fdgProtocolNotPainted` returns above, carrying the same
  ## fact in `remedyFor`'s one string. A guard no case can reach is a row that
  ## looks like coverage (Verification-Harness-Traps §32a), so it is gone rather
  ## than kept as defence in depth over a condition that cannot occur.
  let whole = CellArea(col: 0, row: 0, width: width, height: height)
  let scrubberRows = (if model.hasFrameScrubber(whole): 1 else: 0) +
                     (if model.hasPrecisionScrubber(whole): 1 else: 0) +
                     (if model.hasDrawScrubber(whole): 1 else: 0) +
                     (if model.hasTransport(whole): 1 else: 0)
  let pictureHeight = max(0, height - 1 - scrubberRows)
  let gap = model.resolveGap(width, pictureHeight)
  if gap != fdgNone:
    raise newException(EmitError,
      "this frame viewer cannot draw (" & $gap & "): " & remedyFor(gap))
  let tier = model.drawableTierFor()
  if tier == itProtocol:
    # PLAT-59: a tier-0 frame is TRANSMITTED by the host over the cells the
    # pane reserves (`host/frame_image.frameImageBytes`), not emitted as cells.
    raise newException(EmitError,
      "a tier-0 frame is transmitted by the host (host/frame_image), not " &
      "emitted as cells")
  let grid =
    if model.magnified:
      renderMagnifier(model.raster, model.magnifier, model.capability.tier)
    else:
      renderCells(model.raster, tier,
                  fitToCells(model.sourceWidth, model.sourceHeight,
                             model.capability.cellAspectOf, width,
                             pictureHeight), dither = dmDiffusion)
  emitCellImage(grid, writing)
