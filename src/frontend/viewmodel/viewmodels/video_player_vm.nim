## VideoPlayerVM — playback chrome over the visual replay frame viewer.
##
## Owns playback state (play / pause, rate, direction, target frame), the
## pixel-picker toggle, and the magnifier cursor position. Frame fetching and
## image-source signals stay on the underlying FrameViewerVM, which already
## coalesces requests through its serial counter.
##
## The playback state machine is split out into pure helpers so it can be
## unit-tested without a DOM. See video_player_vm_test.nim.
##
## Spec: codetracer-specs/GUI/Debugging-Features/Visual-Replay.md
## Milestones: codetracer-specs/GUI/Debugging-Features/Visual-Replay.milestones.org

import std/[math, options, strformat, tables]

import isonim/core/[graph, owner, signals]
import isonim/viewmodel

import frame_viewer_vm
import visual_replay_client

const
  ## Nominal frame rate the recording is paced at.  Spec
  ## (Visual-Replay.md §Frame Rate and Buffering):
  ##   "The base rate (1×) targets the recording's nominal frame rate
  ##    read from gfxfrm.idx (typically 60 fps)."
  ##
  ## The /info endpoint does not surface this number today, so we hold
  ## it as a constant here.  When the backend learns to report the
  ## nominal rate, pipe it onto FrameViewerVM and read from a signal
  ## instead — the tick math below already accepts a parameterised
  ## interval.
  NominalFrameRateHz* = 60

  ## Hysteresis: the buffering flag is sticky for this many milliseconds
  ## after the median falls back below threshold so the indicator
  ## doesn't flicker on a single fast frame.  Spec calls for "1 s"
  ## hysteresis; we use 1000 ms exactly.
  BufferingClearHysteresisMs* = 1_000

  ## Tightest time-window span (in frames) for Scrubber 2 (Fine time scrubber)
  ## when Slider 3 (Precision) is set to maximum (1.0).
  MinVideoPrecisionWindowFrames* = 6

  ## Default Live Graphical Preview rate (Visual-Replay.md § Live Graphical Preview):
  ## 1 FPS by default, selectable right in the Visual Replay panel chrome.
  DefaultLivePreviewFps* = 1.0
  LivePreviewFpsChoices* = [0.0, 0.5, 1.0, 2.0, 5.0, 15.0]

  ## Spatial viewport zoom bounds and discrete button steps (distinct from Row 2
  ## Precision time-window scaling).
  MinSpatialZoom* = 0.25
  MaxSpatialZoom* = 8.0
  SpatialZoomSteps* = [0.25, 0.5, 0.75, 1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0]

type
  VideoPlayerDirection* = enum
    Forward, Reverse

  VideoPlayerPlayState* = enum
    Paused, Playing

  ## Playback rate — restricted to the documented 1× / 2× / 4× / 8× cycle.
  VideoPlayerRate* = enum
    Rate1x = 1
    Rate2x = 2
    Rate4x = 4
    Rate8x = 8

  VideoPlayerPickerState* = enum
    PickerOff, PickerActive

  SpatialZoomMode* = enum
    ## Image-space viewport scaling mode (Visual-Replay.md § Aspect-Ratio-Preserving
    ## Scaling & Spatial Viewport Controls). Strictly separate from Row 2's
    ## `Precision` time-window span slider.
    szFit         ## Scale to fit panel with black letterboxing/pillarboxing
    szActual100   ## Native 1:1 source-pixel scale
    szCustom      ## Custom spatial zoom factor (`spatialZoom`, 0.25 .. 8.0)

  ViewportToolMode* = enum
    ## History/Replay canvas interaction tool. In LIVE mode canvas pointer events
    ## follow/pass through to the live running program rather than panning or
    ## inspecting pixels.
    vtInspectPixel
    vtPan

  ViewportLayout* = object
    ## Computed aspect-ratio-preserving image rectangle inside the stage (CSS px).
    imageLeft*: float
    imageTop*: float
    imageWidth*: float
    imageHeight*: float
    effectiveScale*: float
    fitScale*: float
    maxPanX*: float
    maxPanY*: float
    clampedPanX*: float
    clampedPanY*: float

  VideoPlayerSessionSnapshot* = object
    ## Per-session Visual Replay state preserved across multi-process / multi-tab
    ## switches (e.g., graphical client <-> continuously-recorded server).
    liveSessionAvailable*: bool
    isLiveMode*: bool
    livePreviewFps*: float
    currentFrame*: int
    frameCount*: int
    precisionZoom*: float
    precisionAnchor*: int
    spatialZoomMode*: SpatialZoomMode
    spatialZoom*: float
    panX*: float
    panY*: float
    viewportTool*: ViewportToolMode
    selectedPixel*: Option[FrameViewerPixel]

  MagnifierPosition* = object
    ## Cursor position used to drive the loupe overlay. Coordinates are in
    ## *source pixel* space (not display space) so the loupe samples the same
    ## pixels regardless of canvas zoom.
    sourceX*: int
    sourceY*: int
    ## Display-space coordinates for positioning the loupe DOM overlay.
    displayX*: float
    displayY*: float

  VideoPlayerAction* = enum
    ## Enumerates the M4 keyboard shortcuts so the dispatcher can be unit-
    ## tested independently of the global ClientAction enum and the JS-only
    ## handler-array wiring in ui_js.nim.  The names mirror the ClientAction
    ## entries one-for-one — see ``frontend.nim`` (codetracer_features) — but
    ## live here because the VM dispatcher is what executes them.
    VpaTogglePlay,
    VpaRewind,
    VpaFastForward,
    VpaStepFrameBack,
    VpaStepFrameForward,
    VpaStepDrawBack,
    VpaStepDrawForward,
    VpaJumpStart,
    VpaJumpEnd,
    VpaTogglePicker,
    VpaCancelPicker

const
  VideoPlayerOperations*: array[VideoPlayerAction, string] = [
    VpaTogglePlay: "video-player.toggle-play",
    VpaRewind: "video-player.rewind",
    VpaFastForward: "video-player.fast-forward",
    VpaStepFrameBack: "video-player.step-frame-back",
    VpaStepFrameForward: "video-player.step-frame-forward",
    VpaStepDrawBack: "video-player.step-draw-back",
    VpaStepDrawForward: "video-player.step-draw-forward",
    VpaJumpStart: "video-player.jump-start",
    VpaJumpEnd: "video-player.jump-end",
    VpaTogglePicker: "video-player.toggle-picker",
    VpaCancelPicker: "video-player.cancel-picker"]
    ## Each action as the operation that names it (Input-Routing §3): what a
    ## key's row and a transport button's press both run, through each
    ## front-end's operation tables.

type
  ScrubAxis* = enum
    ## The pane's two scrubbers (CodeTracer-TUI-Graphics.md §4): the frame
    ## scrubber over the recording's frames, and the nested draw-call
    ## scrubber over the shown frame's draw calls.
    scrubFrame
    scrubDraw

  ScrubGesture* = object
    ## One scrubber's drag (Visual-Replay.md § Scrub Slider), as a value: the
    ## pane shows `position` at once; the player is asked for it at most
    ## every `ScrubCoalesceMs` while held (`requested` is what it was last
    ## asked for), and once more where it is released.
    held*: bool
    position*: int
    requested*: int
      ## -1 before the first request of this drag.
    lastRequestMs*: float
    resumePlaying*: bool
      ## Playback was running when the drag began: the release resumes it at
      ## the previous rate and direction ("Dragging while playing implicitly
      ## pauses; releasing resumes at the previous rate").

  VideoPlayerVM* = ref object of ViewModel
    frameVm*: FrameViewerVM
    scrubRevision*: Signal[int]
      ## Bumped by every change to the two gestures, and read by every read of
      ## where a scrubber is (`scrubPosition`). The gestures are plain fields;
      ## without this a reactive label followed no drag and, having returned
      ## the gesture's position without reading the frame while held, lost its
      ## dependency on the frame and froze on the pressed one for good.
    frameScrub*: ScrubGesture
    drawScrub*: ScrubGesture
      ## The two scrubbers' drags (`beginScrub` / `dragScrub` / `pumpScrub` /
      ## `releaseScrub`). Shared by every front-end, so the desktop's slider,
      ## the terminal's bottom row and the GPUI track coalesce and release
      ## alike.
    stageWidth, stageHeight: int
      ## The frame stage's size in device pixels (`setStageSize`).
    reactiveOwner: OwnerBase

    playState*: Signal[VideoPlayerPlayState]
    direction*: Signal[VideoPlayerDirection]
    rate*: Signal[VideoPlayerRate]
    ## Direction + rate to resume to when togglePlay is pressed from paused.
    ## Reset to (Forward, Rate1x) for a fresh session.
    resumeDirection: VideoPlayerDirection
    resumeRate: VideoPlayerRate

    pickerState*: Signal[VideoPlayerPickerState]
    magnifier*: Signal[Option[MagnifierPosition]]
    ## RGBA channel values (0..1) sampled from the mirror canvas at the
    ## magnifier centre. Populated by the view's JS sampling routine and
    ## surfaced here so the loupe footer can render it reactively.
    magnifierCenterColor*: Signal[Option[VisualReplayPixelColor]]

    bufferingDegraded*: Signal[bool]
    ## Timestamp (ms from the JS monotonic clock) of the last tick at
    ## which the median fetch latency was *below* the inter-frame
    ## interval.  Used to drive the 1-second hysteresis on the buffering
    ## flag — once latency drops back under threshold, the flag stays
    ## sticky until this much time has passed.  -1 means "never seen a
    ## fast tick since the last degrade".
    bufferingLastUnderMs*: float
    ## Time of the previous rAF tick.  0.0 sentinels "this is the first
    ## tick after Playing was entered" so the math doesn't burn a single
    ## huge frame jump from a stale "now".
    lastTickMs*: float
    ## Floating accumulator for partial-frame advance — at 8× we tick a
    ## new frame every two rAF callbacks; at 1× we tick approximately
    ## every callback.  Carrying the fractional remainder over keeps the
    ## perceived rate stable instead of dropping every other frame at
    ## low rates.
    frameAccumulator*: float

    ## 3-Scrubber Precision Time-Window state (shared visual & interaction model
    ## with `TerminalOutputVM`):
    ##   * Scrubber 1 (Coarse): full timeline `0 .. frameCount-1`
    ##   * Scrubber 2 (Fine): time-zoomed vicinity around `precisionAnchor`
    ##   * Slider 3 (Precision): controls time-window span in `[0.0 .. 1.0]`
    ##     (`0.0` = full timeline, `1.0` = tightest `MinVideoPrecisionWindowFrames`).
    precisionZoom*: Signal[float]
    precisionAnchor*: int

    ## Live Graphical Preview (Visual-Replay.md § Live Graphical Preview):
    ##   * `liveSessionAvailable`: true when attached to a live graphical target
    ##   * `isLiveMode`: true while snapped to the right LIVE edge; scrubbing off
    ##     the live edge immediately switches to History/Replay mode (`false`)
    ##   * `livePreviewFps`: `1.0` (1 FPS) default; selectable from `0` (Paused),
    ##     `0.5`, `1`, `2`, `5`, `15` FPS right in the panel chrome.
    liveSessionAvailable*: Signal[bool]
    isLiveMode*: Signal[bool]
    livePreviewFps*: Signal[float]
    lastLivePollMs*: float
    onLivePreviewRequest*: proc() {.closure.}

    ## Aspect-Ratio-Preserving Spatial Viewport state (distinct from Row 2
    ## `Precision` time-window scaling):
    spatialZoomMode*: Signal[SpatialZoomMode]
    spatialZoom*: Signal[float]
    panX*: Signal[float]
    panY*: Signal[float]
    viewportTool*: Signal[ViewportToolMode]
    stageCssWidth*, stageCssHeight*: float
    ## Bumped when the stage's CSS size changes, so text that depends on it
    ## (the fitted zoom percentage) re-renders on a panel resize.
    stageCssRev*: Signal[int]

    ## Per-session Visual Replay snapshot store for multi-process choreography
    ## (preserves per-process live/history, FPS, frame, Precision, and viewport
    ## state across session/process switches with zero cross-session bleed).
    activeSessionKey*: string
    sessionSnapshots*: Table[string, VideoPlayerSessionSnapshot]

# ---------------------------------------------------------------------------
# Pure state-machine helpers (no I/O, no signals — easy to unit-test).
# ---------------------------------------------------------------------------

proc nextRate*(rate: VideoPlayerRate): VideoPlayerRate =
  ## Double the rate, wrapping 8× back to 1× as documented in Visual-Replay.md.
  case rate
  of Rate1x: Rate2x
  of Rate2x: Rate4x
  of Rate4x: Rate8x
  of Rate8x: Rate1x

proc pressFastForward*(
    state: VideoPlayerPlayState;
    direction: VideoPlayerDirection;
    rate: VideoPlayerRate):
    tuple[state: VideoPlayerPlayState; direction: VideoPlayerDirection;
          rate: VideoPlayerRate] =
  ## Compute the next (state, direction, rate) tuple after a Fast-Forward press.
  ##
  ## Rules (Visual-Replay.md §Playback State Machine):
  ## - From paused → play forward 1×.
  ## - From playing forward → double the rate (wrapping 8× → 1×).
  ## - From playing reverse → flip to forward 1× regardless of current rate.
  if state == Paused or direction == Reverse:
    (Playing, Forward, Rate1x)
  else:
    (Playing, Forward, nextRate(rate))

proc pressRewind*(
    state: VideoPlayerPlayState;
    direction: VideoPlayerDirection;
    rate: VideoPlayerRate):
    tuple[state: VideoPlayerPlayState; direction: VideoPlayerDirection;
          rate: VideoPlayerRate] =
  ## Symmetric to pressFastForward.
  if state == Paused or direction == Forward:
    (Playing, Reverse, Rate1x)
  else:
    (Playing, Reverse, nextRate(rate))

proc pressTogglePlay*(
    state: VideoPlayerPlayState;
    resumeDirection: VideoPlayerDirection;
    resumeRate: VideoPlayerRate):
    tuple[state: VideoPlayerPlayState; direction: VideoPlayerDirection;
          rate: VideoPlayerRate] =
  ## Pause → resume at the last non-paused state.
  ## Play  → pause; caller is expected to capture the current (dir, rate) into
  ## the resume slots *before* calling this so the next press restores them.
  if state == Paused:
    (Playing, resumeDirection, resumeRate)
  else:
    (Paused, resumeDirection, resumeRate)

proc isStartupSpinnerVisible*(
    visualReplayAvailable: bool;
    playerUrl: string;
    frameCount: int;
    errorMessage: string): bool =
  ## Spec (Visual-Replay.md §Status Indicators / "Player connecting"):
  ##   "Spinner badge over centre of canvas, 'Starting player…'.
  ##    ct_gfx_player process launched; waiting for /info to succeed."
  ##
  ## Pure decision so the view can call this from a reactive computed
  ## without smuggling DOM state into the rule.  Visible iff the
  ## session is visual-capable, a player URL exists, /info hasn't
  ## reported a frame count yet, and no terminal error is showing.
  visualReplayAvailable and playerUrl.len > 0 and frameCount == 0 and
    errorMessage.len == 0

proc previousRate*(rate: VideoPlayerRate): VideoPlayerRate =
  ## Inverse of nextRate — used by buffering detection to downgrade one
  ## step when the fetch latency outpaces the inter-frame interval.
  ## At Rate1x there is no slower step in the spec'd cycle; we stay at
  ## 1× and let the caller cap the buffering flag instead.
  case rate
  of Rate1x: Rate1x
  of Rate2x: Rate1x
  of Rate4x: Rate2x
  of Rate8x: Rate4x

proc nominalIntervalMs*(rate: VideoPlayerRate;
                        nominalRateHz: int = NominalFrameRateHz): float =
  ## Wall-clock ms between successive frames at the given playback rate.
  ## At 60 fps base: 1× → 16.66 ms, 2× → 8.33 ms, 4× → 4.16 ms, 8× → 2.08 ms.
  ## Spec: Visual-Replay.md §Frame Rate and Buffering.
  let safeHz = max(1, nominalRateHz)
  1000.0 / (float(safeHz) * float(int(rate)))

type
  BufferingDetectionInput* = object
    medianFetchMs*: int
    rate*: VideoPlayerRate
    nominalRateHz*: int
    playing*: bool
    currentlyDegraded*: bool
    lastUnderMs*: float
    nowMs*: float

  BufferingDetectionOutcome* = object
    ## Result of a single buffering-detection tick.
    ## - ``newDegraded``:  the value to write to bufferingDegraded.val.
    ## - ``shouldDegrade``: rate should drop one step.
    ## - ``lastUnderMs``:  the value to write back to bufferingLastUnderMs.
    newDegraded*: bool
    shouldDegrade*: bool
    lastUnderMs*: float

proc detectBuffering*(input: BufferingDetectionInput;
                      clearHysteresisMs: int = BufferingClearHysteresisMs):
                      BufferingDetectionOutcome =
  ## Pure decision function for the buffering indicator + degrade step.
  ##
  ## Inputs:
  ## - ``medianFetchMs``: most recent median latency.  -1 = no samples yet.
  ## - ``rate``: current playback rate.
  ## - ``nominalRateHz``: 60 today; piped through for testability.
  ## - ``playing``: paused → clear the flag immediately.
  ## - ``currentlyDegraded``: the previous bufferingDegraded value.
  ## - ``lastUnderMs``: timestamp of the last under-threshold tick;
  ##   ``-1.0`` sentinels "never seen one since last degrade".
  ## - ``nowMs``: monotonic clock.
  ##
  ## Outputs:
  ## - ``newDegraded``: write back to bufferingDegraded.val.
  ## - ``shouldDegrade``: caller should drop the rate one step.
  ## - ``lastUnderMs``: write back to bufferingLastUnderMs.
  ##
  ## Hysteresis (spec): the indicator stays on for clearHysteresisMs
  ## (1 s default) after latency falls back below threshold so a single
  ## fast frame doesn't blink the flag off.
  ##
  ## Spec: Visual-Replay.md §Frame Rate and Buffering — "If frame fetch
  ## latency exceeds the inter-frame interval at the current rate, the
  ## player visibly degrades to the next-lower rate and shows a yellow
  ## buffering indicator next to the rate badge."
  if not input.playing:
    return BufferingDetectionOutcome(
      newDegraded: false, shouldDegrade: false, lastUnderMs: -1.0)

  if input.medianFetchMs < 0:
    ## No samples — preserve the previous state.  Don't clear; don't
    ## degrade; don't perturb the hysteresis timer.
    return BufferingDetectionOutcome(
      newDegraded: input.currentlyDegraded,
      shouldDegrade: false,
      lastUnderMs: input.lastUnderMs)

  let intervalMs = nominalIntervalMs(input.rate, input.nominalRateHz)
  let over = float(input.medianFetchMs) > intervalMs

  if over:
    ## Degrade exactly once per over-threshold transition; don't keep
    ## stepping the rate down on every tick because the median is
    ## sampled across multiple frames and one step reliably halves the
    ## work per second.  Subsequent ticks just keep the indicator on.
    let shouldDrop = not input.currentlyDegraded and input.rate != Rate1x
    return BufferingDetectionOutcome(
      newDegraded: true, shouldDegrade: shouldDrop, lastUnderMs: -1.0)

  ## Under threshold.  Start the hysteresis clock if this is the first
  ## under-threshold tick since a degrade, otherwise check whether
  ## clearHysteresisMs have elapsed and drop the flag if so.
  if not input.currentlyDegraded:
    return BufferingDetectionOutcome(
      newDegraded: false, shouldDegrade: false, lastUnderMs: input.nowMs)
  let lastUnder =
    if input.lastUnderMs < 0: input.nowMs else: input.lastUnderMs
  let elapsedUnder = input.nowMs - lastUnder
  if elapsedUnder >= float(clearHysteresisMs):
    BufferingDetectionOutcome(
      newDegraded: false, shouldDegrade: false, lastUnderMs: -1.0)
  else:
    BufferingDetectionOutcome(
      newDegraded: true, shouldDegrade: false, lastUnderMs: lastUnder)

type
  PlaybackTickInput* = object
    rate*: VideoPlayerRate
    direction*: VideoPlayerDirection
    nominalRateHz*: int
    currentFrame*: int
    frameCount*: int
    accumulator*: float       ## carried from the previous tick
    elapsedMs*: float         ## now - lastTickMs

  PlaybackTickOutcome* = object
    ## Result of the pure tick math.
    ## - ``targetFrame``: where to seek (or the unchanged currentFrame
    ##   if no whole-frame advance happened this tick).
    ## - ``advanced``: true when targetFrame differs from currentFrame.
    ## - ``accumulator``: write back to vm.frameAccumulator.
    ## - ``shouldPause``: clamp triggered (start or end of timeline);
    ##   caller should call ``pause()``.
    targetFrame*: int
    advanced*: bool
    accumulator*: float
    shouldPause*: bool

proc computeTickAdvance*(input: PlaybackTickInput): PlaybackTickOutcome =
  ## Pure rAF tick math.  Computes how many frames to advance the
  ## current frame index given the rate, direction, elapsed wall-clock
  ## milliseconds since the last tick, and any fractional carry from
  ## the previous tick.
  ##
  ## Formula (per spec §Frame Rate and Buffering):
  ##   delta = (elapsedMs / nominalIntervalMs(1×)) × rate × directionSign
  ##         = elapsedMs × nominalRateHz × rate / 1000  × directionSign
  ##
  ## The integer portion seeks; the fractional portion is carried over
  ## via ``accumulator`` so a 1× playback at 60 fps doesn't blink
  ## every-other-frame just because of sub-millisecond rAF jitter.
  ##
  ## Clamps at ``[0, frameCount-1]`` and reports ``shouldPause = true``
  ## so the caller can park playback at the timeline edge (spec: "If
  ## the target is at the timeline edge, clamp and pause.").
  let safeHz = max(1, input.nominalRateHz)
  let directionSign = (if input.direction == Forward: 1.0 else: -1.0)
  let perFrameMs = 1000.0 / float(safeHz)
  ## Fractional frames covered by this tick.  Same formula in both
  ## directions; the sign rides on directionSign so negative values
  ## walk the accumulator backwards.
  let deltaFrames = directionSign *
    (input.elapsedMs / perFrameMs) * float(int(input.rate))
  let accum = input.accumulator + deltaFrames
  ## Take the integer whole-frame portion and leave the fraction in
  ## the accumulator.  ``int`` truncates towards zero which is what we
  ## want — the sign rides on the carry, never on the seek count.
  let wholeFrames = int(accum)
  let remainder = accum - float(wholeFrames)
  let rawTarget = input.currentFrame + wholeFrames

  if input.frameCount <= 0:
    ## We don't have a frame count yet (the /info handshake hasn't
    ## completed).  Advance the integer count anyway so test
    ## scaffolding without a frame count can still exercise the math,
    ## but don't pretend we hit a clamp.
    return PlaybackTickOutcome(
      targetFrame: max(0, rawTarget),
      advanced: wholeFrames != 0,
      accumulator: remainder,
      shouldPause: false)

  let lastFrame = input.frameCount - 1
  if rawTarget < 0:
    ## Walked past the start of the timeline — clamp to 0, pause, drop
    ## the carry so a subsequent resume doesn't immediately re-trigger.
    PlaybackTickOutcome(
      targetFrame: 0, advanced: input.currentFrame != 0,
      accumulator: 0.0, shouldPause: true)
  elif rawTarget > lastFrame:
    ## Walked past the end of the timeline — clamp to the last frame
    ## and pause.
    PlaybackTickOutcome(
      targetFrame: lastFrame,
      advanced: input.currentFrame != lastFrame,
      accumulator: 0.0, shouldPause: true)
  else:
    ## Inside the timeline — advance (possibly by 0) and carry the
    ## fractional remainder for the next tick.
    PlaybackTickOutcome(
      targetFrame: rawTarget, advanced: wholeFrames != 0,
      accumulator: remainder, shouldPause: false)

type
  ScrubTick* = object
    ## Layout descriptor for one tick mark under the scrub slider.
    ## Pure data so the tests can pin the math without a DOM.
    frame*: int          ## frame index in the timeline
    leftPercent*: float  ## position as 0..100 % across the slider track

proc layoutScrubTicks*(clearFrames: openArray[int]; frameCount: int):
    seq[ScrubTick] =
  ## Compute the geometry of clear-frame tick marks under the scrub
  ## slider.  Returns one ``ScrubTick`` per frame flagged ``clear`` in
  ## ``gfxfrm.idx`` (i.e. scene boundaries / framebuffer-cleared
  ## frames); the indices arrive on ``VisualReplayInfo.clearFrames``
  ## via the ``/info`` endpoint and ride to the view through
  ## ``FrameViewerVM.clearFrames``.
  if frameCount <= 1 or clearFrames.len == 0:
    return @[]
  let lastFrame = frameCount - 1
  for f in clearFrames:
    if f < 0 or f > lastFrame: continue
    let pct = float(f) / float(lastFrame) * 100.0
    result.add(ScrubTick(frame: f, leftPercent: pct))

const
  ScrubCoalesceMs* = 60.0
    ## Visual-Replay.md § Scrub Slider: "Continuous dragging issues
    ## getFrameByFrame requests at most every 60 ms".

type
  ScrubStep* = object
    ## What one scrub event does: the gesture after it, and the position the
    ## player is asked for now (-1 for none).
    gesture*: ScrubGesture
    request*: int

proc scrubStep*(g: ScrubGesture; position: int; nowMs: float;
                release: bool): ScrubStep =
  ## THE COALESCING RULE, pure. A drag event asks for its position when no
  ## request of this drag has gone yet or `ScrubCoalesceMs` passed since the
  ## last one, and the position differs from what was last asked; a release
  ## asks for its position unless that is exactly what was last asked (the
  ## frame it settles on is then already on its way).
  result.gesture = g
  result.gesture.position = position
  result.request = -1
  let due = g.requested < 0 or nowMs - g.lastRequestMs >= ScrubCoalesceMs
  if position != g.requested and (release or due):
    result.request = position
    result.gesture.requested = position
    result.gesture.lastRequestMs = nowMs
  if release:
    result.gesture.held = false

proc scrubPending*(g: ScrubGesture; nowMs: float): bool =
  ## A held drag whose last position was not asked for because it came
  ## inside the coalescing window, and the window has passed: the idle tick
  ## asks for it now (`pumpScrub`), so a drag that stops moving still lands
  ## on the frame under the pointer.
  g.held and g.position != g.requested and
    nowMs - g.lastRequestMs >= ScrubCoalesceMs

const
  VideoTransportOrder* = [VpaJumpStart, VpaRewind, VpaTogglePlay,
                          VpaFastForward, VpaJumpEnd, VpaStepDrawBack,
                          VpaStepDrawForward, VpaStepFrameBack,
                          VpaStepFrameForward, VpaTogglePicker]
    ## The transport's controls, left to right (Visual-Replay.md § Video
    ## Player Pane's layout): every front-end draws them in this order.
  VideoTransportLabels*: array[VideoPlayerAction, string] = [
    VpaTogglePlay: ">",
    VpaRewind: "<<",
    VpaFastForward: ">>",
    VpaStepFrameBack: "f<",
    VpaStepFrameForward: "f>",
    VpaStepDrawBack: "d<",
    VpaStepDrawForward: "d>",
    VpaJumpStart: "|<",
    VpaJumpEnd: ">|",
    VpaTogglePicker: "pick",
    VpaCancelPicker: ""]
    ## The native front-ends' spelling of the transport's icons (§ Transport
    ## Controls): `|<` Jump to Start, `<<` Rewind, `>` / `||` Play / Pause,
    ## `>>` Fast Forward, `>|` Jump to End, `d<` `d>` the draw-call step,
    ## `f<` `f>` the frame step, `pick` the Pixel Picker — ASCII, so the
    ## terminal's every tier and any GPUI font draws them.

func videoTransportLabel*(action: VideoPlayerAction; playing: bool): string =
  if action == VpaTogglePlay and playing: "||" else: VideoTransportLabels[action]

func videoTransportStatus*(playing, reverse: bool; rate: int; buffering,
                           loading: bool; error: string): string =
  ## Right of the controls (§ Status Indicators): the rate badge while
  ## playing (`2x >`, `1x <` reversed) with `buffering` beside it when
  ## degraded, `paused` otherwise, `loading` while a frame is on its way, the
  ## player's error instead of all of it.
  if error.len > 0:
    return error
  if playing:
    result = $rate & "x " & (if reverse: "<" else: ">")
    if buffering:
      result.add " buffering"
  else:
    result = "paused"
  if loading:
    result.add "  loading"

proc rateNumber*(rate: VideoPlayerRate): int =
  case rate
  of Rate1x: 1
  of Rate2x: 2
  of Rate4x: 4
  of Rate8x: 8

proc stepFrameDelta*(direction: int; currentFrame, frameCount: int): int =
  ## Compute the target frame for a Step-Frame press. direction is ±1.
  ## Clamps at [0, frameCount-1] when frameCount > 0; otherwise allows any
  ## non-negative value.
  let raw = currentFrame + direction
  if frameCount > 0:
    max(0, min(raw, frameCount - 1))
  else:
    max(0, raw)

# ---------------------------------------------------------------------------
# Side-effecting wrappers — drive the underlying FrameViewerVM.
# ---------------------------------------------------------------------------

proc applyPlayState(vm: VideoPlayerVM; state: VideoPlayerPlayState;
                    direction: VideoPlayerDirection;
                    rate: VideoPlayerRate) =
  let wasPlaying = vm.playState.val == Playing
  vm.playState.val = state
  vm.direction.val = direction
  vm.rate.val = rate
  if state == Playing:
    vm.resumeDirection = direction
    vm.resumeRate = rate
    if not wasPlaying:
      ## Reset tick state when entering Playing so the first ``tickPlayback``
      ## call captures ``now`` as the baseline (avoids a huge initial jump
      ## if the rAF callback fires with a stale ``lastTickMs`` from a
      ## previous Playing session).  ``-1.0`` is the "no baseline yet"
      ## sentinel — ``performance.now()`` can legitimately return 0.0.
      vm.lastTickMs = -1.0
      vm.frameAccumulator = 0.0
  else:
    ## Paused: clear the buffering flag and tick state.  Same contract as
    ## ``pause()`` so callers (togglePlay, fastForward → reverse flip,
    ## etc.) get a consistent "no playback, no indicator" baseline.
    vm.bufferingDegraded.val = false
    vm.bufferingLastUnderMs = -1.0
    vm.lastTickMs = -1.0
    vm.frameAccumulator = 0.0

proc fastForward*(vm: VideoPlayerVM) =
  let next = pressFastForward(vm.playState.val, vm.direction.val, vm.rate.val)
  vm.applyPlayState(next.state, next.direction, next.rate)

proc rewind*(vm: VideoPlayerVM) =
  let next = pressRewind(vm.playState.val, vm.direction.val, vm.rate.val)
  vm.applyPlayState(next.state, next.direction, next.rate)

proc togglePlay*(vm: VideoPlayerVM) =
  if vm.playState.val == Playing:
    ## Capture current direction/rate so the next toggle resumes here.
    vm.resumeDirection = vm.direction.val
    vm.resumeRate = vm.rate.val
  let next = pressTogglePlay(vm.playState.val, vm.resumeDirection, vm.resumeRate)
  vm.applyPlayState(next.state, next.direction, next.rate)

proc pause*(vm: VideoPlayerVM) =
  ## Force a transition to Paused (used implicitly when entering picker mode
  ## or when the user scrubs the slider mid-playback).
  if vm.playState.val == Playing:
    vm.resumeDirection = vm.direction.val
    vm.resumeRate = vm.rate.val
    vm.playState.val = Paused
  ## Spec: "When paused, clear bufferingDegraded immediately."  The flag is
  ## meaningless when no requests are being issued, and a stale yellow dot
  ## while paused would confuse users into thinking the player is broken.
  vm.bufferingDegraded.val = false
  vm.bufferingLastUnderMs = -1.0
  vm.lastTickMs = -1.0
  vm.frameAccumulator = 0.0

proc tickPlayback*(vm: VideoPlayerVM; nowMs: float) =
  ## Pure-side rAF tick entry point.  The JS rAF loop installed in the
  ## view calls this on every frame; the math is delegated to
  ## ``computeTickAdvance`` and ``detectBuffering`` so the logic can be
  ## unit-tested headlessly via ``video_player_polish_test.nim``.
  ##
  ## Spec: Visual-Replay.md §Frame Rate and Buffering.
  if vm.playState.val != Playing:
    return
  if vm.frameVm.error.val.len > 0:
    ## Errors during playback should park us at the error overlay;
    ## the controls are visibly disabled per spec.
    vm.pause()
    return
  ## First tick after entering Playing — capture the timestamp and
  ## skip the advance so the next tick has a meaningful elapsed-ms.
  ## ``-1.0`` is the explicit "no baseline yet" sentinel; a literal
  ## 0.0 ``nowMs`` is a valid timestamp (some hosts seed
  ## ``performance.now()`` from page-load time).
  if vm.lastTickMs < 0.0:
    vm.lastTickMs = nowMs
    return

  let elapsed = nowMs - vm.lastTickMs
  vm.lastTickMs = nowMs

  ## Sample the median BEFORE the new fetch — if a slow request is
  ## already in flight from a previous tick, ``frameVm.medianFetchMs``
  ## already reflects the past samples, and the detector should use
  ## those rather than risk being poisoned by the (potentially fast)
  ## stub completion of the request we're about to issue on this tick.
  let medianAtTick = vm.frameVm.medianFetchMs.val

  let advance = computeTickAdvance(PlaybackTickInput(
    rate: vm.rate.val,
    direction: vm.direction.val,
    nominalRateHz: NominalFrameRateHz,
    currentFrame: vm.frameVm.currentFrame.val,
    frameCount: vm.frameVm.frameCount.val,
    accumulator: vm.frameAccumulator,
    elapsedMs: elapsed,
  ))
  vm.frameAccumulator = advance.accumulator

  let detect = detectBuffering(BufferingDetectionInput(
    medianFetchMs: medianAtTick,
    rate: vm.rate.val,
    nominalRateHz: NominalFrameRateHz,
    playing: true,
    currentlyDegraded: vm.bufferingDegraded.val,
    lastUnderMs: vm.bufferingLastUnderMs,
    nowMs: nowMs,
  ))
  vm.bufferingDegraded.val = detect.newDegraded
  vm.bufferingLastUnderMs = detect.lastUnderMs
  if detect.shouldDegrade:
    vm.rate.val = previousRate(vm.rate.val)
    vm.resumeRate = vm.rate.val

  ## Issue the frame request after the detection decision so the new
  ## sample only influences the *next* tick, never the one that
  ## triggered it.
  if advance.advanced and
      advance.targetFrame != vm.frameVm.currentFrame.val:
    vm.frameVm.loadFrameByIndex(advance.targetFrame)

  if advance.shouldPause:
    vm.pause()

# ---------------------------------------------------------------------------
# Pure Live Graphical Preview & Spatial Viewport math helpers.
# ---------------------------------------------------------------------------

proc normalizeLivePreviewFps*(fps: float): float =
  ## Snap a requested live preview FPS to the nearest supported choice in
  ## `LivePreviewFpsChoices` (`0` = Paused, `0.5`, `1`, `2`, `5`, `15`).
  if fps <= 0.0:
    return 0.0
  var best = DefaultLivePreviewFps
  var bestDist = 1e9
  for c in LivePreviewFpsChoices:
    let d = abs(c - fps)
    if d < bestDist:
      bestDist = d
      best = c
  best

proc livePreviewIntervalMs*(fps: float): float =
  ## Interval in milliseconds between live preview frame requests.
  ## Returns `0.0` when live preview is Paused (`fps <= 0`).
  if fps <= 0.0:
    return 0.0
  1000.0 / fps

proc livePreviewFpsLabel*(fps: float): string =
  ## Compact toolbar label for the in-panel Live FPS selector.
  if fps <= 0.0:
    "Paused"
  elif abs(fps - 0.5) < 0.05:
    "0.5 FPS"
  else:
    $int(round(fps)) & " FPS"

proc computeFitScale*(stageW, stageH, srcW, srcH: float): float =
  ## Aspect-ratio-preserving Fit scale inside `stageW x stageH` for a
  ## `srcW x srcH` framebuffer. Never stretches; returns 1.0 if sizes are invalid.
  if stageW <= 0.0 or stageH <= 0.0 or srcW <= 0.0 or srcH <= 0.0:
    return 1.0
  min(stageW / srcW, stageH / srcH)

proc computeViewportLayout*(stageW, stageH, srcW, srcH: float;
                            mode: SpatialZoomMode;
                            customZoom, panX, panY: float): ViewportLayout =
  ## Compute exact CSS pixel geometry for the aspect-ratio-preserving image
  ## inside the black-letterboxed stage, with pan clamped to overflow bounds.
  let fitScale = computeFitScale(stageW, stageH, srcW, srcH)
  let effScale =
    case mode
    of szFit: fitScale
    of szActual100: 1.0
    of szCustom: clamp(customZoom, MinSpatialZoom, MaxSpatialZoom)
  let imgW = if srcW > 0.0: srcW * effScale else: 0.0
  let imgH = if srcH > 0.0: srcH * effScale else: 0.0
  let maxPanX = max(0.0, (imgW - stageW) * 0.5)
  let maxPanY = max(0.0, (imgH - stageH) * 0.5)
  let cPanX =
    if mode == szFit: 0.0
    else: clamp(panX, -maxPanX, maxPanX)
  let cPanY =
    if mode == szFit: 0.0
    else: clamp(panY, -maxPanY, maxPanY)
  ViewportLayout(
    imageLeft: (stageW - imgW) * 0.5 + cPanX,
    imageTop: (stageH - imgH) * 0.5 + cPanY,
    imageWidth: imgW,
    imageHeight: imgH,
    effectiveScale: effScale,
    fitScale: fitScale,
    maxPanX: maxPanX,
    maxPanY: maxPanY,
    clampedPanX: cPanX,
    clampedPanY: cPanY,
  )

proc mapStagePointToSourcePixel*(stageX, stageY: float;
                                 layout: ViewportLayout;
                                 srcW, srcH: int): Option[tuple[x, y: int]] =
  ## Reverse-map a pointer point in stage-local CSS coordinates back through
  ## letterbox offset, spatial zoom, and pan to exact native `(x, y)` framebuffer
  ## coordinates. Returns `none` if the point lies in the black letterbox/pillarbox
  ## margin outside the rendered frame image.
  if srcW <= 0 or srcH <= 0 or layout.imageWidth <= 0.0 or layout.imageHeight <= 0.0:
    return none(tuple[x, y: int])
  let relX = stageX - layout.imageLeft
  let relY = stageY - layout.imageTop
  if relX < 0.0 or relY < 0.0 or relX >= layout.imageWidth or relY >= layout.imageHeight:
    return none(tuple[x, y: int])
  let px = clamp(int(floor((relX / layout.imageWidth) * float(srcW))), 0, srcW - 1)
  let py = clamp(int(floor((relY / layout.imageHeight) * float(srcH))), 0, srcH - 1)
  some((px, py))

proc nextSpatialZoomStep*(currentScale: float; delta: int): float =
  ## Step spatial magnification up (`delta > 0`) or down (`delta < 0`) along
  ## `SpatialZoomSteps`.
  if delta > 0:
    for s in SpatialZoomSteps:
      if s > currentScale + 0.01:
        return s
    return MaxSpatialZoom
  elif delta < 0:
    for i in countdown(SpatialZoomSteps.high, 0):
      if SpatialZoomSteps[i] < currentScale - 0.01:
        return SpatialZoomSteps[i]
    return MinSpatialZoom
  clamp(currentScale, MinSpatialZoom, MaxSpatialZoom)

proc applyFrameSize(vm: VideoPlayerVM)

proc enterHistoryMode*(vm: VideoPlayerVM) =
  ## Switch out of live recreator preview into History / Replay mode so exact
  ## recorded frame reconstruction, spatial pan/zoom, and pixel debugging take over.
  if vm.isNil: return
  if vm.isLiveMode.val:
    vm.isLiveMode.val = false

proc snapToLive*(vm: VideoPlayerVM) =
  ## Snap back to the right-hand LIVE edge of a live graphical session.
  ## Resumes live preview polling at the session's configured `livePreviewFps`.
  if vm.isNil: return
  if not vm.liveSessionAvailable.val:
    return
  vm.pause()
  if vm.pickerState.val == PickerActive:
    vm.pickerState.val = PickerOff
    vm.magnifier.val = none(MagnifierPosition)
    vm.magnifierCenterColor.val = none(VisualReplayPixelColor)
  let last = max(0, vm.frameVm.frameCount.val - 1)
  vm.isLiveMode.val = true
  vm.lastLivePollMs = -1.0
  if vm.frameVm.frameCount.val > 0 and vm.frameVm.currentFrame.val != last:
    vm.frameVm.loadFrameByIndex(last)
  if not vm.onLivePreviewRequest.isNil and vm.livePreviewFps.val > 0.0:
    vm.onLivePreviewRequest()

proc setLiveSessionAvailable*(vm: VideoPlayerVM; available: bool;
                              enterLive = true) =
  ## Attach or detach live graphical preview capability for the current session.
  if vm.isNil: return
  vm.liveSessionAvailable.val = available
  if available and enterLive:
    vm.isLiveMode.val = true
    vm.lastLivePollMs = -1.0
  elif not available:
    vm.isLiveMode.val = false

proc setLivePreviewFps*(vm: VideoPlayerVM; fps: float) =
  ## Set the per-session Live Graphical Preview rate (`0` = Paused, `0.5`, `1`,
  ## `2`, `5`, `15` FPS). Takes effect immediately.
  if vm.isNil: return
  let snapped = normalizeLivePreviewFps(fps)
  vm.livePreviewFps.val = snapped
  vm.lastLivePollMs = -1.0

proc tickLivePreview*(vm: VideoPlayerVM; nowMs: float): bool =
  ## Periodic live-preview throttle tick driven by the view's rAF loop (or
  ## unit tests). Only fires when `isLiveMode` is true and `livePreviewFps > 0`.
  ## Immediately stops requesting live frames the moment the user scrubs into
  ## History mode. Returns `true` when a live preview frame refresh was issued.
  if vm.isNil or not vm.isLiveMode.val:
    return false
  let fps = vm.livePreviewFps.val
  if fps <= 0.0:
    return false
  let intervalMs = livePreviewIntervalMs(fps)
  if vm.lastLivePollMs < 0.0 or (nowMs - vm.lastLivePollMs) >= intervalMs - 1e-6:
    vm.lastLivePollMs = nowMs
    if not vm.onLivePreviewRequest.isNil:
      vm.onLivePreviewRequest()
    elif vm.frameVm.frameCount.val > 0:
      vm.frameVm.loadFrameByIndex(vm.frameVm.frameCount.val - 1)
    return true
  false

proc canPanOrInspect*(vm: VideoPlayerVM): bool =
  ## Spec § Live vs. History/Replay viewport interaction modality:
  ## Canvas panning and pixel inspection are active in History/Replay mode
  ## (scrubbed off LIVE, or offline `.ct` trace), and suppressed during LIVE
  ## pass-through.
  not vm.isNil and not vm.isLiveMode.val

proc setViewportTool*(vm: VideoPlayerVM; tool: ViewportToolMode;
                      exitLiveIfNeeded = true) =
  if vm.isNil: return
  if exitLiveIfNeeded and vm.isLiveMode.val:
    vm.enterHistoryMode()
  vm.viewportTool.val = tool
  if tool == vtPan and vm.pickerState.val == PickerActive:
    vm.pickerState.val = PickerOff
    vm.magnifier.val = none(MagnifierPosition)
    vm.magnifierCenterColor.val = none(VisualReplayPixelColor)

proc currentViewportLayout*(vm: VideoPlayerVM;
                            stageW = 0.0; stageH = 0.0): ViewportLayout =
  let sw = if stageW > 0.0: stageW else: vm.stageCssWidth
  let sh = if stageH > 0.0: stageH else: vm.stageCssHeight
  let fw = float(vm.frameVm.frameWidth.val)
  let fh = float(vm.frameVm.frameHeight.val)
  computeViewportLayout(sw, sh, fw, fh,
    vm.spatialZoomMode.val, vm.spatialZoom.val,
    vm.panX.val, vm.panY.val)

proc clampPanToStage*(vm: VideoPlayerVM; stageW = 0.0; stageH = 0.0) =
  if vm.isNil: return
  let layout = vm.currentViewportLayout(stageW, stageH)
  if abs(vm.panX.val - layout.clampedPanX) > 1e-4:
    vm.panX.val = layout.clampedPanX
  if abs(vm.panY.val - layout.clampedPanY) > 1e-4:
    vm.panY.val = layout.clampedPanY

proc setSpatialFit*(vm: VideoPlayerVM) =
  if vm.isNil: return
  vm.spatialZoomMode.val = szFit
  vm.panX.val = 0.0
  vm.panY.val = 0.0
  vm.applyFrameSize()

proc setSpatialActual100*(vm: VideoPlayerVM) =
  if vm.isNil: return
  if vm.isLiveMode.val:
    vm.enterHistoryMode()
  vm.spatialZoomMode.val = szActual100
  vm.spatialZoom.val = 1.0
  vm.panX.val = 0.0
  vm.panY.val = 0.0
  vm.applyFrameSize()

proc setSpatialZoom*(vm: VideoPlayerVM; scale: float;
                     stageW = 0.0; stageH = 0.0) =
  if vm.isNil: return
  if vm.isLiveMode.val:
    vm.enterHistoryMode()
  let clamped = clamp(scale, MinSpatialZoom, MaxSpatialZoom)
  vm.spatialZoom.val = clamped
  if abs(clamped - 1.0) < 1e-4:
    vm.spatialZoomMode.val = szActual100
  else:
    vm.spatialZoomMode.val = szCustom
  vm.clampPanToStage(stageW, stageH)
  vm.applyFrameSize()

proc stepSpatialZoom*(vm: VideoPlayerVM; delta: int;
                      stageW = 0.0; stageH = 0.0) =
  if vm.isNil: return
  let layout = vm.currentViewportLayout(stageW, stageH)
  let baseScale =
    if vm.spatialZoomMode.val == szFit and layout.fitScale > 0.0:
      layout.fitScale
    elif vm.spatialZoomMode.val == szActual100:
      1.0
    else:
      vm.spatialZoom.val
  let target = nextSpatialZoomStep(baseScale, delta)
  vm.setSpatialZoom(target, stageW, stageH)

proc panBy*(vm: VideoPlayerVM; dx, dy: float;
            stageW = 0.0; stageH = 0.0): bool =
  ## Pan the zoomed canvas by `(dx, dy)` CSS pixels. Clamped to overflow bounds;
  ## no-op in LIVE mode or Fit mode.
  if vm.isNil or not vm.canPanOrInspect():
    return false
  if vm.spatialZoomMode.val == szFit:
    return false
  let nextX = vm.panX.val + dx
  let nextY = vm.panY.val + dy
  let sw = if stageW > 0.0: stageW else: vm.stageCssWidth
  let sh = if stageH > 0.0: stageH else: vm.stageCssHeight
  let fw = float(vm.frameVm.frameWidth.val)
  let fh = float(vm.frameVm.frameHeight.val)
  let layout = computeViewportLayout(sw, sh, fw, fh,
    vm.spatialZoomMode.val, vm.spatialZoom.val, nextX, nextY)
  vm.panX.val = layout.clampedPanX
  vm.panY.val = layout.clampedPanY
  true

proc spatialZoomLabel*(vm: VideoPlayerVM): string =
  if vm.isNil: return "Fit"
  case vm.spatialZoomMode.val
  of szFit: "Fit"
  of szActual100: "100%"
  of szCustom: $int(round(vm.spatialZoom.val * 100.0)) & "%"

proc spatialZoomPercent*(vm: VideoPlayerVM): string =
  ## The image's zoom as a percentage in every mode. In Fit it is the scale
  ## the fit gives for the current panel size, so the desktop's zoom box
  ## never repeats the Fit button's word (Nikolay, 2026-12-16). "–" until
  ## the stage and the frame have a size.
  if vm.isNil: return "–"
  if not vm.stageCssRev.isNil:
    discard vm.stageCssRev.val   # re-read on a panel resize
  if vm.spatialZoomMode.val != szFit:
    return vm.spatialZoomLabel()
  if vm.stageCssWidth <= 0.0 or vm.stageCssHeight <= 0.0 or
      vm.frameVm.frameWidth.val <= 0 or vm.frameVm.frameHeight.val <= 0:
    return "–"
  $int(round(vm.currentViewportLayout().effectiveScale * 100.0)) & "%"

proc selectPixelFromStagePoint*(vm: VideoPlayerVM;
                                stageX, stageY: float;
                                stageW = 0.0; stageH = 0.0): Option[tuple[x, y: int]] =
  ## Map a click in stage-local CSS coordinates through aspect-ratio letterbox +
  ## spatial zoom + pan back to native `(x, y)` framebuffer coordinates and
  ## select that pixel (History/Replay mode only).
  if vm.isNil or not vm.canPanOrInspect():
    return none(tuple[x, y: int])
  let layout = vm.currentViewportLayout(stageW, stageH)
  let mapped = mapStagePointToSourcePixel(
    stageX, stageY, layout,
    vm.frameVm.frameWidth.val, vm.frameVm.frameHeight.val)
  if mapped.isSome:
    let p = mapped.get
    vm.frameVm.selectPixel(p.x, p.y)
  mapped

proc captureSessionSnapshot*(vm: VideoPlayerVM): VideoPlayerSessionSnapshot =
  ## Capture all per-session Visual Replay state for clean preservation across
  ## multi-process / multi-session switches.
  if vm.isNil:
    return VideoPlayerSessionSnapshot(
      livePreviewFps: DefaultLivePreviewFps,
      precisionZoom: 0.72,
      precisionAnchor: -1,
      spatialZoomMode: szFit,
      spatialZoom: 1.0,
      viewportTool: vtInspectPixel,
    )
  VideoPlayerSessionSnapshot(
    liveSessionAvailable: vm.liveSessionAvailable.val,
    isLiveMode: vm.isLiveMode.val,
    livePreviewFps: vm.livePreviewFps.val,
    currentFrame: vm.frameVm.currentFrame.val,
    frameCount: vm.frameVm.frameCount.val,
    precisionZoom: vm.precisionZoom.val,
    precisionAnchor: vm.precisionAnchor,
    spatialZoomMode: vm.spatialZoomMode.val,
    spatialZoom: vm.spatialZoom.val,
    panX: vm.panX.val,
    panY: vm.panY.val,
    viewportTool: vm.viewportTool.val,
    selectedPixel: vm.frameVm.selectedPixel.val,
  )

proc restoreSessionSnapshot*(vm: VideoPlayerVM; snap: VideoPlayerSessionSnapshot) =
  ## Restore a previously captured per-session Visual Replay snapshot with zero
  ## cross-session bleed.
  if vm.isNil: return
  vm.pause()
  vm.liveSessionAvailable.val = snap.liveSessionAvailable
  vm.isLiveMode.val = snap.isLiveMode
  vm.livePreviewFps.val = normalizeLivePreviewFps(snap.livePreviewFps)
  vm.lastLivePollMs = -1.0
  vm.frameVm.frameCount.val = snap.frameCount
  vm.frameVm.currentFrame.val = snap.currentFrame
  vm.precisionAnchor = snap.precisionAnchor
  vm.precisionZoom.val = clamp(snap.precisionZoom, 0.0, 1.0)
  vm.spatialZoomMode.val = snap.spatialZoomMode
  vm.spatialZoom.val = clamp(snap.spatialZoom, MinSpatialZoom, MaxSpatialZoom)
  vm.panX.val = snap.panX
  vm.panY.val = snap.panY
  vm.viewportTool.val = snap.viewportTool
  vm.frameVm.selectedPixel.val = snap.selectedPixel
  vm.applyFrameSize()

proc switchSessionState*(vm: VideoPlayerVM; nextSessionKey: string) =
  ## Save the active session's Visual Replay state under `activeSessionKey` and
  ## restore `nextSessionKey`'s preserved state (or clean defaults for a fresh
  ## session). Guarantees zero cross-session bleed when switching between a
  ## graphical client and a companion server session.
  if vm.isNil or nextSessionKey == vm.activeSessionKey:
    return
  if vm.activeSessionKey.len > 0:
    vm.sessionSnapshots[vm.activeSessionKey] = vm.captureSessionSnapshot()
  vm.activeSessionKey = nextSessionKey
  if vm.sessionSnapshots.hasKey(nextSessionKey):
    vm.restoreSessionSnapshot(vm.sessionSnapshots[nextSessionKey])
  else:
    vm.restoreSessionSnapshot(VideoPlayerSessionSnapshot(
      liveSessionAvailable: false,
      isLiveMode: false,
      livePreviewFps: DefaultLivePreviewFps,
      currentFrame: 0,
      frameCount: 0,
      precisionZoom: 0.72,
      precisionAnchor: -1,
      spatialZoomMode: szFit,
      spatialZoom: 1.0,
      panX: 0.0,
      panY: 0.0,
      viewportTool: vtInspectPixel,
      selectedPixel: none(FrameViewerPixel),
    ))

proc stepFrame*(vm: VideoPlayerVM; delta: int) =
  ## Step-Frame (±1). No-op when playing — the spec ties this to the paused
  ## state. Callers wiring keyboard shortcuts may choose to auto-pause first.
  if vm.playState.val == Playing: return
  vm.enterHistoryMode()
  let target = stepFrameDelta(delta, vm.frameVm.currentFrame.val,
                              vm.frameVm.frameCount.val)
  vm.frameVm.loadFrameByIndex(target)

proc stepDrawCall*(vm: VideoPlayerVM; delta: int) =
  ## Step by a single draw call (Visual-Replay.md § Transport Controls):
  ## within the shown frame when the player said what its draw calls are —
  ## "underflow rolls into the previous frame at its last draw", "overflow
  ## rolls into the next frame at draw 0" — and otherwise over the
  ## recording's draw-call list through /frame?draw=N.
  if vm.playState.val == Playing: return
  vm.enterHistoryMode()
  let count = vm.frameVm.frameDrawCount.val
  if count > 0:
    let frame = vm.frameVm.currentFrame.val
    let shown =
      if vm.frameVm.drawInFrame.val >= 0: vm.frameVm.drawInFrame.val
      else: count - 1
    let target = shown + delta
    if target >= 0 and target < count:
      vm.frameVm.loadDrawInFrame(target)
    elif target < 0:
      if frame > 0:
        # A frame request shows that frame's last draw.
        vm.frameVm.loadFrameByIndex(frame - 1)
    else:
      let frames = vm.frameVm.frameCount.val
      if frames <= 0 or frame + 1 < frames:
        vm.frameVm.loadDrawInFrame(0, frame + 1)
    return
  let calls = vm.frameVm.drawCalls.val
  let currentIdx =
    if vm.frameVm.selectedDrawCall.val.isSome:
      vm.frameVm.selectedDrawCall.val.get
    else:
      0
  let target =
    if calls.len == 0:
      max(0, currentIdx + delta)
    else:
      max(0, min(currentIdx + delta, calls.len - 1))
  vm.frameVm.loadFrameForDraw(target, seekSource = false)

proc jumpToStart*(vm: VideoPlayerVM) =
  vm.pause()
  vm.enterHistoryMode()
  vm.frameVm.loadFrameByIndex(0)

proc jumpToEnd*(vm: VideoPlayerVM) =
  vm.pause()
  let last = max(0, vm.frameVm.frameCount.val - 1)
  if vm.liveSessionAvailable.val:
    vm.snapToLive()
  else:
    vm.frameVm.loadFrameByIndex(last)

proc scrubTo*(vm: VideoPlayerVM; frame: int; recenterPrecision = true) =
  ## Scrub slider: implicit pause, then load the requested frame. Scrubbing off
  ## the right-hand LIVE edge immediately switches into History/Replay mode;
  ## snapping all the way to the right on a live session restores LIVE mode.
  vm.pause()
  let maxFrame = max(0, vm.frameVm.frameCount.val - 1)
  let clamped = if vm.frameVm.frameCount.val > 0: clamp(frame, 0, maxFrame) else: max(0, frame)
  if recenterPrecision:
    vm.precisionAnchor = clamped
  if vm.liveSessionAvailable.val and maxFrame > 0 and clamped >= maxFrame:
    vm.snapToLive()
  else:
    vm.enterHistoryMode()
    vm.frameVm.loadFrameByIndex(clamped)

# ---------------------------------------------------------------------------
# Picker mode and magnifier.
# ---------------------------------------------------------------------------

proc gestureOf(vm: VideoPlayerVM; axis: ScrubAxis): ScrubGesture =
  case axis
  of scrubFrame: vm.frameScrub
  of scrubDraw: vm.drawScrub

proc setGesture(vm: VideoPlayerVM; axis: ScrubAxis; g: ScrubGesture) =
  case axis
  of scrubFrame: vm.frameScrub = g
  of scrubDraw: vm.drawScrub = g
  vm.scrubRevision.val = vm.scrubRevision.val + 1

proc askScrub(vm: VideoPlayerVM; axis: ScrubAxis; position: int) =
  case axis
  of scrubFrame: vm.frameVm.loadFrameByIndex(position)
  of scrubDraw: vm.frameVm.loadDrawInFrame(position)

proc clampScrub(vm: VideoPlayerVM; axis: ScrubAxis; position: int): int =
  let count =
    case axis
    of scrubFrame: vm.frameVm.frameCount.val
    of scrubDraw: vm.frameVm.frameDrawCount.val
  if count > 0: max(0, min(position, count - 1)) else: max(0, position)

proc beginScrub*(vm: VideoPlayerVM; axis: ScrubAxis; position: int;
                 nowMs: float; recenterPrecision = true) =
  ## A press on a scrubber: the drag holds it, playback pauses (and is
  ## resumed on the release), and the pressed position is asked for.
  ## Scrubbing off the right-hand LIVE edge immediately enters History mode.
  var g = ScrubGesture(held: true, position: -1, requested: -1,
                       lastRequestMs: 0.0,
                       resumePlaying: vm.playState.val == Playing)
  if g.resumePlaying:
    vm.pause()
  let p = vm.clampScrub(axis, position)
  if axis == scrubFrame and recenterPrecision:
    vm.precisionAnchor = p
  if axis == scrubDraw or
      (vm.frameVm.frameCount.val > 0 and p < vm.frameVm.frameCount.val - 1):
    vm.enterHistoryMode()
  let step = scrubStep(g, p, nowMs, release = false)
  vm.setGesture(axis, step.gesture)
  if step.request >= 0:
    vm.askScrub(axis, step.request)

proc dragScrub*(vm: VideoPlayerVM; axis: ScrubAxis; position: int;
                nowMs: float; recenterPrecision = true): bool =
  ## The pointer moved while the scrubber is held: the pane shows
  ## `position` at once; the player is asked for it only outside the
  ## coalescing window. Whether a request went.
  if not vm.gestureOf(axis).held:
    return false
  let clampedPos = vm.clampScrub(axis, position)
  if axis == scrubFrame and recenterPrecision:
    vm.precisionAnchor = clampedPos
  if axis == scrubDraw or
      (vm.frameVm.frameCount.val > 0 and clampedPos < vm.frameVm.frameCount.val - 1):
    vm.enterHistoryMode()
  let step = scrubStep(vm.gestureOf(axis), clampedPos,
                       nowMs, release = false)
  vm.setGesture(axis, step.gesture)
  if step.request >= 0:
    vm.askScrub(axis, step.request)
  step.request >= 0

proc pumpScrub*(vm: VideoPlayerVM; nowMs: float): bool =
  ## The idle tick: a held drag's coalesced position asked for once its
  ## window has passed. Whether a request went.
  for axis in ScrubAxis:
    let g = vm.gestureOf(axis)
    if scrubPending(g, nowMs):
      var next = g
      next.requested = g.position
      next.lastRequestMs = nowMs
      vm.setGesture(axis, next)
      vm.askScrub(axis, g.position)
      result = true

proc releaseScrub*(vm: VideoPlayerVM; axis: ScrubAxis; position: int;
                   nowMs: float) =
  ## The release settles on `position` (asked for unless it already was)
  ## and resumes playback when the drag paused it.
  ## Snapping a frame scrub all the way to the right on a live session restores
  ## LIVE mode.
  let before = vm.gestureOf(axis)
  if not before.held:
    return
  let clampedPos = vm.clampScrub(axis, position)
  let step = scrubStep(before, clampedPos, nowMs,
                       release = true)
  vm.setGesture(axis, step.gesture)
  if step.request >= 0:
    vm.askScrub(axis, step.request)
  if axis == scrubFrame and vm.liveSessionAvailable.val and
      vm.frameVm.frameCount.val > 0 and clampedPos >= vm.frameVm.frameCount.val - 1:
    vm.isLiveMode.val = true
    vm.lastLivePollMs = -1.0
  elif before.resumePlaying:
    vm.applyPlayState(Playing, vm.resumeDirection, vm.resumeRate)

proc scrubPosition*(vm: VideoPlayerVM; axis: ScrubAxis): int =
  ## Where a scrubber's thumb is: under the pointer while held, else the
  ## frame (or the draw call within it) shown.
  discard vm.scrubRevision.val
  let g = vm.gestureOf(axis)
  if g.held: return g.position
  case axis
  of scrubFrame: vm.frameVm.currentFrame.val
  of scrubDraw: vm.frameVm.drawInFrame.val

proc coarseMaxFrame*(vm: VideoPlayerVM): int =
  ## Highest frame index on the Coarse scrubber (`0` when empty).
  if vm.isNil: return 0
  max(0, vm.frameVm.frameCount.val - 1)

proc coarseProgressPct*(vm: VideoPlayerVM): float =
  ## Percentage `[0.0 .. 100.0]` of the current frame along the Coarse scrubber.
  let maxFrame = vm.coarseMaxFrame()
  if maxFrame <= 0:
    return 0.0
  let cur = max(0, min(vm.scrubPosition(scrubFrame), maxFrame))
  100.0 * (float(cur) / float(maxFrame))

proc setPrecisionZoom*(vm: VideoPlayerVM; zoom: float) =
  ## Adjust Slider 3 (Precision time-window control in `0.0 .. 1.0`).
  ## Re-centers the Fine scrubber window around the current frame.
  if vm.isNil:
    return
  let clamped = max(0.0, min(1.0, zoom))
  vm.precisionAnchor = vm.scrubPosition(scrubFrame)
  if abs(vm.precisionZoom.val - clamped) > 1e-4:
    vm.precisionZoom.val = clamped

proc precisionWindowSpan*(vm: VideoPlayerVM): int =
  ## Frame span covered by Scrubber 2 (Fine time scrubber) at the current
  ## `precisionZoom` level.
  let maxFrame = vm.coarseMaxFrame()
  if maxFrame <= 1:
    return max(1, maxFrame)
  let minSpan = min(maxFrame, MinVideoPrecisionWindowFrames)
  let z = max(0.0, min(1.0, vm.precisionZoom.val))
  let ratio = float(maxFrame) / float(max(1, minSpan))
  let span = int(round(float(maxFrame) / pow(ratio, z)))
  max(minSpan, min(maxFrame, span))

proc precisionWindowRange*(vm: VideoPlayerVM): tuple[lo, hi, span: int] =
  ## Active time-zoomed `[lo .. hi]` frame window around `precisionAnchor` for
  ## Scrubber 2 (Fine time scrubber). Stays rock-steady while the cursor moves
  ## inside `[lo .. hi]` (Fine dragging / 1-frame stepping), and re-centers
  ## smoothly whenever the cursor leaves the window (Coarse scrubbing / jump).
  let maxFrame = vm.coarseMaxFrame()
  if maxFrame <= 0:
    return (0, 0, 0)
  let span = vm.precisionWindowSpan()
  let cur = max(0, min(vm.scrubPosition(scrubFrame), maxFrame))
  proc boundsFor(center: int): tuple[lo, hi: int] =
    let half = span div 2
    var lo = center - half
    var hi = lo + span
    if lo < 0:
      lo = 0
      hi = min(maxFrame, span)
    elif hi > maxFrame:
      hi = maxFrame
      lo = max(0, maxFrame - span)
    (lo, hi)
  if vm.precisionAnchor < 0:
    vm.precisionAnchor = cur
  var (lo, hi) = boundsFor(vm.precisionAnchor)
  if cur < lo or cur > hi:
    vm.precisionAnchor = cur
    (lo, hi) = boundsFor(cur)
  (lo, hi, max(1, hi - lo))

proc precisionProgressPct*(vm: VideoPlayerVM): float =
  ## Percentage `[0.0 .. 100.0]` of the current frame within Scrubber 2's
  ## time-zoomed `[lo .. hi]` window.
  let win = vm.precisionWindowRange()
  if win.span <= 0:
    return 0.0
  let cur = max(win.lo, min(win.hi, vm.scrubPosition(scrubFrame)))
  100.0 * (float(cur - win.lo) / float(win.span))

proc precisionFrameAtFrac*(vm: VideoPlayerVM; frac: float): int =
  ## Map a normalized `[0.0 .. 1.0]` drag fraction on Scrubber 2 (Fine) to
  ## the corresponding integer frame inside the active `[lo .. hi]` window.
  if vm.isNil:
    return 0
  let win = vm.precisionWindowRange()
  if win.span <= 0:
    return win.lo
  let clamped = max(0.0, min(1.0, frac))
  win.lo + int(round(clamped * float(win.span)))

proc scrubPrecisionFrac*(vm: VideoPlayerVM; frac: float) =
  ## Convenience headless/pointer scrubber for Scrubber 2 (Fine): maps `frac`
  ## into `[win.lo .. win.hi]` and seeks directly via `scrubTo` while keeping
  ## `precisionAnchor` locked so `[win.lo .. win.hi]` never shifts under the pointer.
  if vm.isNil:
    return
  let target = vm.precisionFrameAtFrac(frac)
  vm.scrubTo(target, recenterPrecision = false)

proc frameLabel*(vm: VideoPlayerVM): string =
  ## The frame shown, over the last frame's index (the desktop's label,
  ## Visual-Replay.md § Video Player Pane): `Frame 30 / 59`; the thumb's
  ## frame while the scrubber is held.
  let total = vm.frameVm.frameCount.val
  let at = vm.scrubPosition(scrubFrame)
  if total > 0: "Frame " & $at & " / " & $(total - 1)
  else: "Frame " & $at

proc drawLabel*(vm: VideoPlayerVM): string =
  ## The draw call shown within its frame, over the frame's last draw call's
  ## index: `Draw 1 / 3` — or, when the player did not say what the frame's
  ## draw calls are, over the recording's draw-call list.
  let count = vm.frameVm.frameDrawCount.val
  if count > 0:
    let at = vm.scrubPosition(scrubDraw)
    return "Draw " & $(if at >= 0: at else: count - 1) & " / " & $(count - 1)
  let calls = vm.frameVm.drawCalls.val
  if vm.frameVm.selectedDrawCall.val.isSome:
    "Draw " & $vm.frameVm.selectedDrawCall.val.get & " / " &
      (if calls.len > 0: $(calls.len - 1) else: "?")
  elif calls.len > 0:
    "Draw 0 / " & $(calls.len - 1)
  else:
    ""

proc applyFrameSize(vm: VideoPlayerVM) =
  ## Frames at the stage's size (Viewport-Driven-Loading, Decided Q5) — and
  ## at the framebuffer's own while the pixel picker is on or spatial zoom is
  ## active (`100%` / custom), so pixels are sampled 1:1 without downscaling.
  if vm.pickerState.val == PickerActive or vm.spatialZoomMode.val != szFit:
    vm.frameVm.setFrameSize(0, 0)
  elif vm.stageWidth > 0 and vm.stageHeight > 0:
    vm.frameVm.setFrameSize(vm.stageWidth, vm.stageHeight)

proc setStageSize*(vm: VideoPlayerVM; width, height: int) =
  ## The size, in device pixels, the frame stage shows the frame at. A hidden
  ## stage (no size) changes nothing.
  if width <= 0 or height <= 0:
    return
  vm.stageWidth = width
  vm.stageHeight = height
  vm.applyFrameSize()

proc setStageCssSize*(vm: VideoPlayerVM; width, height: float) =
  ## Track the stage's CSS pixel box for aspect-ratio-preserving Fit/100%/zoom
  ## layout and pan clamping.
  if width <= 0.0 or height <= 0.0:
    return
  let changed = width != vm.stageCssWidth or height != vm.stageCssHeight
  vm.stageCssWidth = width
  vm.stageCssHeight = height
  vm.clampPanToStage(width, height)
  if changed and not vm.stageCssRev.isNil:
    vm.stageCssRev.val = vm.stageCssRev.val + 1

proc enterPickerMode*(vm: VideoPlayerVM) =
  vm.pause()
  vm.enterHistoryMode()
  vm.viewportTool.val = vtInspectPixel
  vm.pickerState.val = PickerActive
  vm.applyFrameSize()

proc exitPickerMode*(vm: VideoPlayerVM) =
  vm.pickerState.val = PickerOff
  vm.applyFrameSize()
  vm.magnifier.val = none(MagnifierPosition)
  vm.magnifierCenterColor.val = none(VisualReplayPixelColor)

proc cancelPicker*(vm: VideoPlayerVM) =
  ## Spec: "Press Escape, or click the Picker button again. → Exit picker mode
  ## without committing." (Visual-Replay.md §Pixel Picker Mode → Activation).
  ##
  ## A pure no-op when picker mode is already off so callers wired to a global
  ## Escape handler don't accidentally fight other consumers of the key.
  if vm.pickerState.val != PickerActive: return
  vm.exitPickerMode()

proc togglePicker*(vm: VideoPlayerVM) =
  if vm.pickerState.val == PickerActive:
    vm.exitPickerMode()
  else:
    vm.enterPickerMode()

proc updateMagnifier*(vm: VideoPlayerVM;
                     renderedX, renderedY: float;
                     renderedWidth, renderedHeight: float) =
  ## Map a display-space cursor position to source-pixel coordinates and store
  ## both for the view to render the loupe overlay.
  if vm.pickerState.val != PickerActive: return
  if renderedWidth <= 0 or renderedHeight <= 0 or
      vm.frameVm.frameWidth.val <= 0 or vm.frameVm.frameHeight.val <= 0:
    vm.magnifier.val = none(MagnifierPosition)
    vm.magnifierCenterColor.val = none(VisualReplayPixelColor)
    return
  let sx = int(renderedX / renderedWidth * float(vm.frameVm.frameWidth.val))
  let sy = int(renderedY / renderedHeight * float(vm.frameVm.frameHeight.val))
  let clampedX = max(0, min(sx, vm.frameVm.frameWidth.val - 1))
  let clampedY = max(0, min(sy, vm.frameVm.frameHeight.val - 1))
  vm.magnifier.val = some(MagnifierPosition(
    sourceX: clampedX,
    sourceY: clampedY,
    displayX: renderedX,
    displayY: renderedY,
  ))

proc commitPickedPixel*(vm: VideoPlayerVM) =
  ## Commit the magnifier's current source-pixel coordinates as the selected
  ## pixel and exit picker mode. No-op when the magnifier has no position.
  let pos = vm.magnifier.val
  if pos.isNone: return
  let p = pos.get
  vm.frameVm.selectPixel(p.sourceX, p.sourceY)
  vm.exitPickerMode()

# ---------------------------------------------------------------------------
# Construction.
# ---------------------------------------------------------------------------

proc parseVideoPlayerActionName*(name: string): Option[VideoPlayerAction] =
  ## Parse a spec-defined ClientAction name into a typed VideoPlayerAction.
  ## Used by the JS-side ``__CODETRACER_TEST__.videoPlayerAction`` hook so
  ## Playwright specs can drive every shortcut by name without depending on
  ## focused-and-hovered Video Player state.  Accepts the names verbatim
  ## (case sensitive) to match the spec table in Visual-Replay.md.
  case name
  of "VideoPlayerTogglePlay":       some(VpaTogglePlay)
  of "VideoPlayerRewind":           some(VpaRewind)
  of "VideoPlayerFastForward":      some(VpaFastForward)
  of "VideoPlayerStepFrameBack":    some(VpaStepFrameBack)
  of "VideoPlayerStepFrameForward": some(VpaStepFrameForward)
  of "VideoPlayerStepDrawBack":     some(VpaStepDrawBack)
  of "VideoPlayerStepDrawForward":  some(VpaStepDrawForward)
  of "VideoPlayerJumpStart":        some(VpaJumpStart)
  of "VideoPlayerJumpEnd":          some(VpaJumpEnd)
  of "VideoPlayerTogglePicker":     some(VpaTogglePicker)
  of "VideoPlayerCancelPicker":     some(VpaCancelPicker)
  else: none(VideoPlayerAction)

proc dispatchVideoPlayerAction*(vm: VideoPlayerVM;
                                action: VideoPlayerAction): bool =
  ## Route an M4 keyboard ClientAction onto the matching VideoPlayerVM proc.
  ##
  ## Returns ``true`` when the action was consumed (handler ran), ``false``
  ## when the dispatcher chose to let the key fall through.  The only
  ## fall-through case today is ``VpaCancelPicker`` while picker mode is
  ## inactive — Escape must reach other consumers (modals, search bars, the
  ## debugger) in that situation.  All other actions return ``true`` even
  ## when the underlying VM proc is a documented no-op (e.g. stepFrame while
  ## playing); the key was meant for the Video Player.
  ##
  ## Pure with respect to focus scoping — caller is expected to gate this
  ## proc on Video Player focus before invoking.  Lives here (not in
  ## ``ui_js.nim``) so it can be unit-tested without a DOM.
  ##
  ## Spec: Visual-Replay.md §Keyboard Shortcuts.
  if vm.isNil: return false
  case action
  of VpaTogglePlay:
    vm.togglePlay()
    true
  of VpaRewind:
    vm.rewind()
    true
  of VpaFastForward:
    vm.fastForward()
    true
  of VpaStepFrameBack:
    ## Spec: "(paused only)".  The VM proc itself enforces this contract
    ## (no-op while playing); we still report consumption so the key does
    ## not bubble to debugger handlers that would step the wrong subsystem.
    vm.stepFrame(-1)
    true
  of VpaStepFrameForward:
    vm.stepFrame(1)
    true
  of VpaStepDrawBack:
    vm.stepDrawCall(-1)
    true
  of VpaStepDrawForward:
    vm.stepDrawCall(1)
    true
  of VpaJumpStart:
    vm.jumpToStart()
    true
  of VpaJumpEnd:
    vm.jumpToEnd()
    true
  of VpaTogglePicker:
    vm.togglePicker()
    true
  of VpaCancelPicker:
    ## Only consume Escape when picker mode is actually active; otherwise the
    ## key must fall through to other Escape consumers (modals, search bars,
    ## conventional Component.onEscape methods).
    if vm.pickerState.val != PickerActive:
      return false
    vm.cancelPicker()
    true

proc createVideoPlayerVM*(frameVm: FrameViewerVM): VideoPlayerVM =
  ## Wrap an existing FrameViewerVM with the playback chrome state. The
  ## FrameViewerVM is shared with the (legacy) frame viewer pane and the
  ## downstream pixel-history / shader-debug panes, so the underlying signals
  ## stay coherent across all consumers.
  withViewModel proc(dispose: proc()): VideoPlayerVM =
    let vm = VideoPlayerVM(
      frameVm: frameVm,
      reactiveOwner: getOwner(),
      playState: createSignal(Paused),
      direction: createSignal(Forward),
      rate: createSignal(Rate1x),
      resumeDirection: Forward,
      resumeRate: Rate1x,
      pickerState: createSignal(PickerOff),
      magnifier: createSignal(none(MagnifierPosition)),
      magnifierCenterColor: createSignal(none(VisualReplayPixelColor)),
      bufferingDegraded: createSignal(false),
      bufferingLastUnderMs: -1.0,
      lastTickMs: -1.0,
      frameAccumulator: 0.0,
      scrubRevision: createSignal(0),
      frameScrub: ScrubGesture(requested: -1, position: -1),
      drawScrub: ScrubGesture(requested: -1, position: -1),
      precisionZoom: createSignal(0.72),
      precisionAnchor: -1,
      liveSessionAvailable: createSignal(false),
      isLiveMode: createSignal(false),
      livePreviewFps: createSignal(DefaultLivePreviewFps),
      lastLivePollMs: -1.0,
      spatialZoomMode: createSignal(szFit),
      spatialZoom: createSignal(1.0),
      panX: createSignal(0.0),
      panY: createSignal(0.0),
      viewportTool: createSignal(vtInspectPixel),
      stageCssWidth: 0.0,
      stageCssRev: createSignal(0),
      stageCssHeight: 0.0,
      activeSessionKey: "",
      sessionSnapshots: initTable[string, VideoPlayerSessionSnapshot](),
      disposeProc: dispose,
    )
    vm
