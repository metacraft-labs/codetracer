## FrameViewerVM — ViewModel for MCR visual replay frames.
##
## The frame shown and the draw calls of its frame are two async values
## owned by the ViewModel (`isonim/services/async_value`): each is the
## player's answer to a question (`FrameAsk`, the frame number). A frame
## request always asks the player, also for the frame shown: a live
## recording may have redrawn it, and another player may answer. So whether a load is running and why
## it failed are derived from the values (`loading`, `error`), an answer to
## a replaced question never lands, and an answer that arrives after the
## ViewModel was disposed writes nothing. What an answer changes (the image,
## the frame's position, a seek of the debugger) is applied by the value's
## settle hook. Frame loads by index keep ONE REQUEST IN FLIGHT
## (UI-Data-Loading-Guidelines Pattern 6): playback ticks and scrub events
## arrive faster than frames load, so a newer target waits for the
## running load and replaces any target already waiting.

import std/[algorithm, options, strutils]

import isonim/core/[async_compat, batch, clock, computation, graph, owner,
                    signals]
import isonim/services/async_value
import isonim/viewmodel

# `loading` and `error` are memos: their readers read them with `val`.
export computation.Memo, computation.val

import ../store/replay_data_store
import visual_replay_client

const
  FrameFetchWindowSize* = 8
    ## Ring-buffer size for fetch-latency samples.  Eight samples is wide
    ## enough to dampen single-frame jitter (one slow request followed by
    ## seven fast ones won't trip the degrade flag) but narrow enough to
    ## react inside ~150 ms at 60 fps so the buffering signal feels live.
    ## Spec: codetracer-specs/GUI/Debugging-Features/Visual-Replay.md
    ## §Frame Rate and Buffering — "median fetch time over the last N
    ## frames".

type
  FrameViewerPixel* = object
    x*: int
    y*: int

  FrameViewerPixelSelectionHandler* = proc(x, y, frame: int;
                                           geid: Option[uint64])

  FrameFetchRing* = object
    ## Pure ring-buffer of fetch durations in milliseconds.  Kept as a
    ## value-type so the median-detection helpers can be unit-tested
    ## without instantiating a FrameViewerVM.
    samples*: array[FrameFetchWindowSize, int]
    count*: int             ## Number of valid samples (<= FrameFetchWindowSize).
    nextSlot*: int          ## Write cursor; wraps modulo window size.

  FramePicture* = object
    ## The shown frame's pixels, for a front-end that draws them itself (the
    ## terminal's cell tiers, the GPUI window): RGBA8888, `width * height *
    ## 4` bytes, `width` x `height` being the IMAGE's size (the framebuffer
    ## scaled to fit the size asked for). `frame` is the frame it shows.
    width*, height*: int
    pixels*: string
    frame*: int

  FrameAskKind = enum
    fakGeid         ## the frame at a GEID
    fakIndex        ## a frame by its number
    fakDraw         ## the framebuffer after a draw call of the recording
    fakDrawInFrame  ## the framebuffer after a draw call within a frame
    fakLive         ## the live recreator's latest frame (`loadLivePreviewFrame`)

  FrameAsk = object
    ## One frame request: the question of `FrameViewerVM.frameLoad`.
    kind: FrameAskKind
    geid: uint64              ## fakGeid
    target: int
      ## The frame (fakIndex, fakDrawInFrame, fakLive) or the draw call of
      ## the recording (fakDraw).
    draw, start: int
      ## fakDrawInFrame: the draw call within the frame, and the frame's
      ## first draw call when known (-1 otherwise).
    sourceGeid: Option[uint64]
      ## fakDraw: the draw call's own GEID, which the debugger moves to
      ## (`FrameViewerVM.seekOnLanding`).

  FrameViewerVM* = ref object of ViewModel
    client*: VisualReplayClient
    store*: ReplayDataStore
    reactiveOwner: OwnerBase
    clock: ClockBase
      ## The clock fetch latencies are measured on: the real monotonic clock
      ## in production, a `TestClock` in tests (`createFrameViewerVM`).
    frameAsk: Signal[Option[FrameAsk]]
      ## The frame request whose answer `frameLoad` holds; none before the
      ## first.
    frameLoad: AsyncValue[VisualReplayFrame]
    waitingFrame: Option[FrameAsk]
      ## A frame asked for by number while another load by number was in
      ## flight: asked when that load settles, the latest request winning.
    seekOnLanding: bool
      ## The draw call's frame asked for last moves the debugger when it
      ## lands. Once: the same frame fetched again at a new size does not.
    liveApplies: proc(): bool {.closure.}
      ## Whether a live preview frame still applies when it lands (nil:
      ## always); given by the last `loadLivePreviewFrame`.
    drawCallsFor: Signal[Option[int]]
      ## The frame whose draw calls `drawCallsLoad` holds.
    drawCallsLoad: AsyncValue[seq[VisualReplayDrawCall]]
    notice: Signal[string]
      ## A message from outside the loads (the player's connection, its
      ## process, `/info`), shown as `error` while no load has failed.
    lastStoreGeid: Option[uint64]
    fetchRing: FrameFetchRing
    imageWidth, imageHeight: int
      ## The shown image's own size — the framebuffer scaled to the size it
      ## was asked for (`setFrameSize`).

    visualReplayAvailable*: Signal[bool]
    playerUrl*: Signal[string]
    currentGeid*: Signal[Option[uint64]]
    currentFrame*: Signal[int]
    frameCount*: Signal[int]
    frameImageSrc*: Signal[string]
    frameWidth*: Signal[int]
    frameHeight*: Signal[int]
    loading*: Memo[bool]
      ## A frame load runs and no image is shown: the "Loading frame"
      ## state. Derived from the frame load.
    error*: Memo[string]
      ## Why the frame shown, or its draw calls, failed to load; otherwise
      ## the last message from outside the loads (`showError`,
      ## `setVisualReplayConnection`, `loadInfo`); "" when there is none.
    selectedPixel*: Signal[Option[FrameViewerPixel]]
    drawCalls*: Signal[seq[VisualReplayDrawCall]]
    selectedDrawCall*: Signal[Option[int]]
    onPixelSelected*: FrameViewerPixelSelectionHandler

    ## M5-followup (Visual-Replay.milestones.org): clear-frame indices
    ## from ``/info``, fed into ``layoutScrubTicks`` to render scrub-
    ## slider tick marks at scene boundaries.  Updated once per
    ## ``loadInfo``; empty seq on legacy traces / traces with no
    ## flagged frames.
    clearFrames*: Signal[seq[int]]

    ## Median fetch latency over the last FrameFetchWindowSize samples
    ## (milliseconds).  Updated each time a frame request completes; -1
    ## when no samples have been recorded yet so consumers can
    ## distinguish "no data" from "0 ms" without an extra signal.
    ##
    ## Consumed by VideoPlayerVM to drive the M5 buffering detection.
    medianFetchMs*: Signal[int]
    picture*: Signal[FramePicture]
      ## The last frame's pixels, KEPT while the next one loads (unlike
      ## `frameImageSrc`, which a load clears): a scrub shows the frame it
      ## left until the one it asked for lands. Empty pixels when the client
      ## sends images rather than pixels (the desktop's).
    shownDraw*: Signal[int]
      ## The draw call the shown image is the framebuffer after, counted
      ## over the whole recording; -1 when the player did not say.
    frameDrawStart*: Signal[int]
    frameDrawCount*: Signal[int]
      ## The shown frame's draw calls: the first one's whole-recording index
      ## and how many (0 when the player did not say). The nested draw-call
      ## scrubber's range.
    drawInFrame*: Signal[int]
      ## Which of them is shown, counted within the frame; -1 when unknown.

# ---------------------------------------------------------------------------
# Pure ring-buffer helpers (no signals, no I/O) — unit-tested directly.
# ---------------------------------------------------------------------------

proc recordFetchSample*(ring: var FrameFetchRing; durationMs: int) =
  ## Append a fetch duration sample to the ring buffer, evicting the
  ## oldest sample when the window is full.  Negative durations are
  ## clamped to 0 — the only time we'd see one is from a clock-skew
  ## hiccup, and reporting a negative would propagate as a phantom
  ## "instant" sample to the median which is worse than the clamp.
  let clamped = if durationMs < 0: 0 else: durationMs
  ring.samples[ring.nextSlot] = clamped
  ring.nextSlot = (ring.nextSlot + 1) mod FrameFetchWindowSize
  if ring.count < FrameFetchWindowSize:
    inc ring.count

proc medianFetchMsFromRing*(ring: FrameFetchRing): int =
  ## Compute the median of the buffered samples; returns ``-1`` when the
  ## ring is empty so callers can distinguish "no data" from "0 ms".
  if ring.count == 0:
    return -1
  var values: seq[int] = @[]
  for i in 0 ..< ring.count:
    values.add(ring.samples[i])
  values.sort()
  if (ring.count and 1) == 1:
    values[ring.count div 2]
  else:
    ## Average of the two middle samples for an even-sized window.  Using
    ## integer division here is fine — the buffering threshold below
    ## uses an explicit hysteresis margin so a 1 ms truncation never
    ## flips the flag on its own.
    (values[ring.count div 2 - 1] + values[ring.count div 2]) div 2

proc resetFetchRing*(ring: var FrameFetchRing) =
  ## Drop every pending sample.  Used when the underlying player URL
  ## changes (a new player means historical latencies are meaningless).
  ring.count = 0
  ring.nextSlot = 0
  for i in 0 ..< FrameFetchWindowSize:
    ring.samples[i] = 0

# ---------------------------------------------------------------------------
# Fetch-latency timing, on the clock the ViewModel was given.
# ---------------------------------------------------------------------------

proc nowMs*(): float {.deprecated:
    "time is read from the clock passed to createFrameViewerVM".} =
  ## The real monotonic clock in milliseconds (`performance.now()` on JS).
  ## Kept for callers of the earlier export; the ViewModel itself reads
  ## the clock it was constructed with.
  newRealClock().now()

proc nowMs(vm: FrameViewerVM): float =
  vm.clock.now()

proc recordFetchLatency(vm: FrameViewerVM; startMs: float) =
  ## Wrap the ring-buffer write + signal update so all three frame
  ## fetchers share the same accounting.  ``startMs`` is captured before
  ## the request is issued; we subtract from ``vm.nowMs()`` once the async
  ## callback fires (success or failure path — both feed the median so a
  ## slow error response still triggers degradation rather than
  ## hiding the network problem).
  let elapsed = int(vm.nowMs() - startMs)
  vm.fetchRing.recordFetchSample(elapsed)
  vm.medianFetchMs.val = medianFetchMsFromRing(vm.fetchRing)

proc setFrame(vm: FrameViewerVM; frame: VisualReplayFrame) =
  vm.frameImageSrc.val = frame.imageSrc
  # PIXELS ARE THE FRAMEBUFFER'S: a click on a scaled image maps to the
  # framebuffer's coordinates, which pixel history and the shader debugger
  # take. The image's own size is kept to know when it is too small.
  vm.frameWidth.val = (if frame.sourceWidth > 0: frame.sourceWidth
                       else: frame.width)
  vm.frameHeight.val = (if frame.sourceHeight > 0: frame.sourceHeight
                        else: frame.height)
  vm.imageWidth = frame.width
  vm.imageHeight = frame.height
  if frame.geid.isSome:
    vm.currentGeid.val = frame.geid
  if frame.frame.isSome:
    vm.currentFrame.val = frame.frame.get
  if frame.pixels.len > 0 and
     frame.pixels.len == frame.width * frame.height * 4:
    vm.picture.val = FramePicture(width: frame.width, height: frame.height,
                                  pixels: frame.pixels,
                                  frame: vm.currentFrame.val)
  vm.shownDraw.val = frame.drawIndex
  if frame.frameDrawCount > 0 and frame.frameDrawStart >= 0:
    vm.frameDrawStart.val = frame.frameDrawStart
    vm.frameDrawCount.val = frame.frameDrawCount
    vm.drawInFrame.val =
      if frame.drawIndex >= frame.frameDrawStart:
        frame.drawIndex - frame.frameDrawStart
      else: -1
  else:
    vm.frameDrawStart.val = -1
    vm.frameDrawCount.val = 0
    vm.drawInFrame.val = -1

proc stillApplies(vm: FrameViewerVM; ask: FrameAsk): bool =
  ## Whether the answer to `ask` may be shown: a live preview only while its
  ## asker still wants it.
  ask.kind != fakLive or vm.liveApplies.isNil or vm.liveApplies()

proc showsFailure(vm: FrameViewerVM; ask: FrameAsk): bool =
  ## Whether a failure of `ask` is shown (as `error`, with the image
  ## cleared). A live preview fails quietly while a frame is shown, or once
  ## its frame no longer applies.
  ask.kind != fakLive or
    (vm.frameImageSrc.val.len == 0 and vm.stillApplies(ask))

proc askDrawCalls(vm: FrameViewerVM; frame: int) =
  ## The draw calls of `frame`. A frame whose list is held, or being asked
  ## for, is not asked for again (the list is not fetched after every frame
  ## load), unless asking it failed.
  if vm.drawCallsFor.value == some(frame):
    if vm.drawCallsLoad.status == AsyncStatus.failed:
      vm.drawCallsLoad.refresh(pending = true)
  else:
    vm.drawCallsFor.val = some(frame)

proc loadDrawCalls*(vm: FrameViewerVM) =
  ## The draw calls of the frame shown.
  untrack(proc() = vm.askDrawCalls(vm.currentFrame.val))

proc askFrame(vm: FrameViewerVM; ask: FrameAsk; blank: bool) =
  ## Ask the player for `ask`, replacing the request in flight (whose
  ## answer then never lands) and the one waiting. `blank` clears the image
  ## shown until the answer arrives. An equal request asks the player again.
  ## The draw calls that failed to load are forgotten with their error; the
  ## frame that lands asks for its own.
  untrack proc() =
    batch proc() =
      vm.waitingFrame = none(FrameAsk)
      vm.notice.val = ""
      if blank:
        vm.frameImageSrc.val = ""
      if vm.drawCallsLoad.status == AsyncStatus.failed:
        vm.drawCallsFor.val = none(int)
      if vm.frameAsk.value == some(ask):
        # Shown as a wait when nothing is shown, or the error of a failure.
        vm.frameLoad.refresh(pending = blank or
          vm.frameLoad.status == AsyncStatus.failed)
      else:
        vm.frameAsk.val = some(ask)

proc fetchFrame(vm: FrameViewerVM; ask: FrameAsk):
    VisualReplayFuture[VisualReplayFrame] =
  ## The player's request for `ask`, timed: its latency feeds
  ## `medianFetchMs` whether it is answered or fails, and whether or not
  ## its answer is still wanted.
  let startMs = vm.nowMs()
  result =
    case ask.kind
    of fakGeid: vm.client.getFrameByGeid(ask.geid)
    of fakIndex, fakLive: vm.client.getFrameByFrame(ask.target)
    of fakDraw: vm.client.getFrameByDraw(ask.target)
    of fakDrawInFrame:
      vm.client.getFrameInFrame(ask.target, ask.draw, ask.start)
  vm.own(result,
    proc(frame: VisualReplayFrame) = vm.recordFetchLatency(startMs),
    proc(message: string) = vm.recordFetchLatency(startMs))

proc seekToFrame(vm: FrameViewerVM; ask: FrameAsk; frame: VisualReplayFrame) =
  ## Move the debugger to the GEID of a frame asked for by draw call: the
  ## draw call's own GEID when the request named one, else the frame's.
  let targetGeid =
    if ask.sourceGeid.isSome: ask.sourceGeid
    else: frame.geid
  if targetGeid.isSome:
    vm.lastStoreGeid = targetGeid
    vm.store.requestSeekToGeid(targetGeid.get)

proc showFrame(vm: FrameViewerVM; ask: FrameAsk; frame: VisualReplayFrame) =
  ## Show `frame`, the answer to `ask`, unless it is a live preview that no
  ## longer applies; then move the debugger and ask for the frame's draw
  ## calls, as `ask` says.
  if not vm.stillApplies(ask):
    return
  vm.setFrame(frame)
  if ask.kind == fakDraw and vm.seekOnLanding:
    vm.seekOnLanding = false
    if not vm.store.isNil:
      vm.seekToFrame(ask, frame)
  if ask.kind in {fakGeid, fakIndex, fakDraw}:
    vm.askDrawCalls(vm.currentFrame.val)

proc clearFailedFrame(vm: FrameViewerVM; ask: FrameAsk) =
  ## `ask` failed: no frame, and no draw calls, are shown (`error` says
  ## why), unless the failure is one that is not shown (`showsFailure`).
  if vm.showsFailure(ask):
    vm.frameImageSrc.val = ""
    vm.drawCallsFor.val = none(int)
    vm.drawCalls.val = @[]
    vm.selectedDrawCall.val = none(int)

proc landFrame(vm: FrameViewerVM; ask: FrameAsk;
               outcome: Outcome[VisualReplayFrame]) =
  ## The settle hook of `frameLoad`: apply the answer to `ask`, the current
  ## request. A frame asked for meanwhile is asked next; the answer is still
  ## shown (if it applies), but its draw calls are not asked for.
  let waiting = vm.waitingFrame
  vm.waitingFrame = none(FrameAsk)
  if waiting.isSome and waiting.get != ask:
    if outcome.kind == OutcomeKind.answered and vm.stillApplies(ask):
      vm.setFrame(outcome.value)
    # Only a frame by number waits (`loadFrameByIndex`).
    vm.currentFrame.val = waiting.get.target
    vm.currentGeid.val = none(uint64)
    vm.askFrame(waiting.get, blank = false)
  elif outcome.kind == OutcomeKind.answered:
    vm.showFrame(ask, outcome.value)
  elif outcome.kind == OutcomeKind.failed:
    vm.clearFailedFrame(ask)

proc landDrawCalls(vm: FrameViewerVM;
                   outcome: Outcome[seq[VisualReplayDrawCall]]) =
  ## The settle hook of `drawCallsLoad`.
  case outcome.kind
  of OutcomeKind.answered:
    let calls = outcome.value
    vm.drawCalls.val = calls
    if vm.selectedDrawCall.val.isSome and
        vm.selectedDrawCall.val.get >= calls.len:
      vm.selectedDrawCall.val = none(int)
  of OutcomeKind.failed:
    vm.drawCalls.val = @[]
    vm.selectedDrawCall.val = none(int)
  else:
    discard

proc loadFrameForGeid*(vm: FrameViewerVM; geid: uint64) =
  vm.currentGeid.val = some(geid)
  vm.askFrame(FrameAsk(kind: fakGeid, geid: geid), blank = true)

proc loadFrameByIndex*(vm: FrameViewerVM; frame: int) =
  ## Show frame `frame`, one request at a time: while a load by number (or a
  ## live preview) is in flight the frame waits for it, replacing the one
  ## already waiting; a load by GEID or draw call is replaced at once. The
  ## frame shown stays until the new one lands, so a scrub does not blank
  ## to "Loading frame".
  let nextFrame = max(frame, 0)
  let ask = FrameAsk(kind: fakIndex, target: nextFrame)
  if untrack(proc(): bool =
      vm.frameLoad.inFlight and vm.frameAsk.val.isSome and
        vm.frameAsk.val.get.kind in {fakIndex, fakLive}):
    vm.waitingFrame = some(ask)
    vm.currentFrame.val = nextFrame
    return
  vm.currentFrame.val = nextFrame
  vm.currentGeid.val = none(uint64)
  vm.askFrame(ask, blank = false)

proc reloadCurrentFrame*(vm: FrameViewerVM) =
  ## Re-fetch the currently displayed frame and its draw-call list from the
  ## visual replay player (e.g. after a live `reprobuild` hot reload updated
  ## the target IsoNim app's rendered view).
  if vm.isNil:
    return
  untrack proc() =
    let frame = vm.currentFrame.val
    let ask = FrameAsk(kind: fakIndex, target: frame)
    if vm.frameAsk.val == some(ask):
      vm.frameLoad.refresh()
    else:
      vm.loadFrameByIndex(frame)
    if vm.drawCallsFor.val == some(frame):
      vm.drawCallsLoad.refresh()

proc loadLivePreviewFrame*(vm: FrameViewerVM; frame: int;
                           shouldApply: proc(): bool = nil) =
  ## Flicker-free live recreator preview fetch: requests `frame` without
  ## blanking `frameImageSrc`, and only applies the landed frame if
  ## `shouldApply` still returns true (i.e. the user has not scrubbed off the
  ## LIVE edge into History mode while the request was in flight). Skipped
  ## while another frame load is in flight; its failure shows only when no
  ## frame is shown.
  if vm.isNil or untrack(proc(): bool = vm.frameLoad.inFlight):
    return
  vm.liveApplies = shouldApply
  vm.askFrame(FrameAsk(kind: fakLive, target: max(frame, 0)), blank = false)

proc loadFrameForDraw*(vm: FrameViewerVM; draw: int;
                       seekSource: bool = false;
                       sourceGeid: Option[uint64] = none(uint64)) =
  let nextDraw = max(draw, 0)
  vm.selectedDrawCall.val = some(nextDraw)
  if sourceGeid.isSome:
    vm.lastStoreGeid = sourceGeid
  vm.seekOnLanding = seekSource
  vm.askFrame(FrameAsk(kind: fakDraw, target: nextDraw,
                       sourceGeid: sourceGeid),
              blank = true)

proc loadDrawInFrame*(vm: FrameViewerVM; draw: int; frame = -1) =
  ## Show the framebuffer after draw call `draw` OF THE FRAME SHOWN, counted
  ## within that frame — the nested draw-call scrubber (CodeTracer-TUI-
  ## Graphics.md §4: "a second axis, … a nested scrubber INSIDE this pane").
  ## Clamped to the frame's draw calls when the player said how many there
  ## are. `frame` names another frame (the draw step's roll into the next
  ## one); its draw calls are then not known yet and `draw` is not clamped.
  let current = untrack(proc(): int = vm.currentFrame.val)
  let other = frame >= 0 and frame != current
  let target = if frame >= 0: frame else: current
  let count = if other: 0 else: untrack(proc(): int = vm.frameDrawCount.val)
  let k = if count > 0: max(0, min(draw, count - 1)) else: max(0, draw)
  let start =
    if other: -1 else: untrack(proc(): int = vm.frameDrawStart.val)
  if not other:
    vm.drawInFrame.val = k
  vm.askFrame(FrameAsk(kind: fakDrawInFrame, target: target, draw: k,
                       start: start),
              blank = true)

proc setFrameSize*(vm: FrameViewerVM; width, height: int) =
  ## The size, in device pixels, the frame is shown at (Viewport-Driven-
  ## Loading, Decided Q5 — "Frames sized"): every frame is asked for scaled
  ## to fit it. 0 for no limit (the framebuffer as it is — the loupe's 1:1
  ## pixels). The frame shown is fetched again, keeping it shown meanwhile,
  ## only when the pane grew past the image while the framebuffer is larger
  ## still; a smaller pane keeps the larger image.
  let w = max(0, width)
  let h = max(0, height)
  if w == vm.client.maxFrameWidth and h == vm.client.maxFrameHeight:
    return
  vm.client.maxFrameWidth = w
  vm.client.maxFrameHeight = h
  untrack proc() =
    if vm.frameImageSrc.val.len == 0 or vm.frameAsk.val.isNone:
      return
    let want = fittedFrameSize(vm.frameWidth.val, vm.frameHeight.val, w, h)
    if want.width > vm.imageWidth or want.height > vm.imageHeight:
      vm.frameLoad.refresh()

proc showError*(vm: FrameViewerVM; message: string) =
  ## Show `message` as the error, from outside the loads (the player's
  ## process, its connection). A load that fails shows its own error over
  ## it; the next frame request clears it. "" clears it.
  vm.notice.val = message

proc loadInfo*(vm: FrameViewerVM) =
  ## Ask the player for the recording's extent (`/info`). An answer that
  ## arrives after the ViewModel was disposed writes nothing.
  vm.own(vm.client.getInfo(),
    proc(info: VisualReplayInfo) =
      vm.frameCount.val = info.frameCount
      if vm.frameWidth.val == 0: vm.frameWidth.val = info.width
      if vm.frameHeight.val == 0: vm.frameHeight.val = info.height
      ## M5-followup: surface the clear-frame indices so the scrub
      ## slider can render tick marks.  An empty seq is the normal
      ## case for legacy traces — the view degrades to no ticks via
      ## ``layoutScrubTicks``'s empty-input early return.
      vm.clearFrames.val = info.clearFrames,
    proc(message: string) = vm.notice.val = message)

proc selectPixel*(vm: FrameViewerVM; x, y: int) =
  let clampedX = max(0, min(x, max(vm.frameWidth.val - 1, 0)))
  let clampedY = max(0, min(y, max(vm.frameHeight.val - 1, 0)))
  vm.selectedPixel.val = some(FrameViewerPixel(x: clampedX, y: clampedY))
  if not vm.onPixelSelected.isNil:
    vm.onPixelSelected(clampedX, clampedY, vm.currentFrame.val, vm.currentGeid.val)

proc selectPixelFromRenderedPoint*(vm: FrameViewerVM;
                                   renderedX, renderedY: float;
                                   renderedWidth, renderedHeight: float) =
  if renderedWidth <= 0 or renderedHeight <= 0 or
      vm.frameWidth.val <= 0 or vm.frameHeight.val <= 0:
    vm.selectedPixel.val = none(FrameViewerPixel)
    return
  let px = int(renderedX / renderedWidth * float(vm.frameWidth.val))
  let py = int(renderedY / renderedHeight * float(vm.frameHeight.val))
  vm.selectPixel(px, py)

proc selectDrawCall*(vm: FrameViewerVM; index: int) =
  if index >= 0 and index < vm.drawCalls.val.len:
    vm.selectedDrawCall.val = some(index)
  else:
    vm.selectedDrawCall.val = none(int)

proc scrubToDrawCall*(vm: FrameViewerVM; index: int; seekSource = true) =
  if index >= 0 and index < vm.drawCalls.val.len:
    let call = vm.drawCalls.val[index]
    vm.loadFrameForDraw(call.index, seekSource = seekSource,
                        sourceGeid = some(call.geid))
  else:
    vm.selectedDrawCall.val = none(int)

proc nextFrame*(vm: FrameViewerVM) =
  let limit = vm.frameCount.val
  let nextValue =
    if limit > 0: min(vm.currentFrame.val + 1, limit - 1)
    else: vm.currentFrame.val + 1
  vm.loadFrameByIndex(nextValue)

proc previousFrame*(vm: FrameViewerVM) =
  vm.loadFrameByIndex(max(vm.currentFrame.val - 1, 0))

proc setVisualReplayConnection*(vm: FrameViewerVM;
                                available: bool;
                                playerUrl: string;
                                errorMessage = "") =
  vm.visualReplayAvailable.val = available
  vm.playerUrl.val = playerUrl
  if not available:
    vm.notice.val = "Visual replay is absent for this session."
  elif errorMessage.len > 0:
    vm.notice.val = errorMessage
  elif playerUrl.len == 0:
    vm.notice.val = "Visual replay is available, but no player is connected."
  elif untrack(proc(): bool = vm.notice.val.startsWith("Visual replay is")):
    vm.notice.val = ""

proc bindReplayStore*(vm: FrameViewerVM; store: ReplayDataStore) =
  if store.isNil or vm.store == store:
    return
  vm.store = store
  let boundStore = store

  proc attachEffect() =
    createEffect proc() =
      let geid = boundStore.currentGeid.val
      if vm.store == boundStore and geid.isSome and vm.lastStoreGeid != geid:
        vm.lastStoreGeid = geid
        vm.loadFrameForGeid(geid.get)

  if vm.reactiveOwner.isNil:
    attachEffect()
  else:
    runWithOwner(vm.reactiveOwner, attachEffect)

proc createFrameViewerVM*(client: VisualReplayClient;
                          store: ReplayDataStore = nil;
                          clock: ClockBase = nil): FrameViewerVM =
  ## `clock` times the frame fetches (`medianFetchMs`). nil is the real
  ## monotonic clock, which production uses; a test passes a `TestClock`
  ## and advances it to make the latencies exact.
  let fetchClock = if clock.isNil: ClockBase(newRealClock()) else: clock
  withViewModel proc(dispose: proc()): FrameViewerVM =
    let vm = FrameViewerVM(
      client: client,
      clock: fetchClock,
      reactiveOwner: getOwner(),
      frameAsk: createSignal(none(FrameAsk)),
      drawCallsFor: createSignal(none(int)),
      notice: createSignal(""),
      visualReplayAvailable: createSignal(false),
      playerUrl: createSignal(client.playerUrl),
      currentGeid: createSignal(none(uint64)),
      currentFrame: createSignal(0),
      frameCount: createSignal(0),
      frameImageSrc: createSignal(""),
      frameWidth: createSignal(0),
      frameHeight: createSignal(0),
      selectedPixel: createSignal(none(FrameViewerPixel)),
      drawCalls: createSignal(newSeq[VisualReplayDrawCall]()),
      selectedDrawCall: createSignal(none(int)),
      medianFetchMs: createSignal(-1),
      clearFrames: createSignal(newSeq[int]()),
      picture: createSignal(FramePicture(frame: -1)),
      shownDraw: createSignal(-1),
      frameDrawStart: createSignal(-1),
      frameDrawCount: createSignal(0),
      drawInFrame: createSignal(-1),
      disposeProc: dispose,
    )
    # The questions are options: none asks nothing, and the call and the
    # settle hook receive the `some` (`createAsync`).
    vm.frameLoad = createAsync(
      proc(): Option[FrameAsk] = vm.frameAsk.val,
      proc(ask: Option[FrameAsk]): VisualReplayFuture[VisualReplayFrame] =
        vm.fetchFrame(ask.get),
      onSettled = proc(ask: Option[FrameAsk];
                       outcome: Outcome[VisualReplayFrame]) =
        vm.landFrame(ask.get, outcome))
    vm.drawCallsLoad = createAsync(
      proc(): Option[int] = vm.drawCallsFor.val,
      proc(frame: Option[int]): VisualReplayFuture[seq[VisualReplayDrawCall]] =
        vm.client.getDrawCalls(frame.get),
      onSettled = proc(frame: Option[int];
                       outcome: Outcome[seq[VisualReplayDrawCall]]) =
        vm.landDrawCalls(outcome))
    vm.loading = createMemo(proc(): bool =
      vm.frameLoad.inFlight and vm.frameImageSrc.val.len == 0)
    vm.error = createMemo(proc(): string =
      let ask = vm.frameAsk.val
      if vm.frameLoad.status == AsyncStatus.failed and ask.isSome and
          vm.showsFailure(ask.get):
        vm.frameLoad.error
      elif vm.drawCallsLoad.status == AsyncStatus.failed:
        vm.drawCallsLoad.error
      else:
        vm.notice.val)
    vm.bindReplayStore(store)
    vm
