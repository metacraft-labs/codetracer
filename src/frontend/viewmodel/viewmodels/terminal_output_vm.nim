## viewmodels/terminal_output_vm.nim
##
## TerminalOutputVM — the ViewModel of the Terminal Output pane, read by all
## three front-ends (the desktop's IsoNim view, the terminal's pane, the GPUI
## window's pane).
##
## Spec: `codetracer-specs/spec/GUI/Core-Panes/Terminal-Output-Pane.md`.
##
## Holds reactive state for:
## - the recorded writes (``events``) and, derived from them by the shared
##   model (`terminal_output_model`), the LINE VIEW's lines — each a sequence
##   of fragments carrying their text and their decoded SGR attributes as data
##   (PLAT-52: until then the desktop's `ansi_up` HTML) — and the SCREEN
##   VIEW's emulator model, with its snapshots and marks;
## - whether the pane is still waiting for its first load;
## - a position the pane holds itself (``heldTicks``): only a materialized
##   live history, which has no engine to move, sets one;
## - which view is shown (lines or screen), remembered per recording;
## - the built-in scrubber, which is REAL-TIME (the user, 2026-10-06):
##   dragging it moves the recording position (`ct/event-jump`) to each write
##   it crosses, and the screen shows the write under the pointer while that
##   move is in flight.
##
## Derives:
## - ``currentRRTicks`` — the position the pane shows: the store's debugger
##   position, or the position the pane holds until the debugger next moves
##   (fragments are past / active / future against it, and the screen view
##   shows the screen as of it);
## - ``isLoading`` / ``isEmpty`` — the two overlays;
## - ``screenOffered`` — the output contains screen control;
## - ``shownWrite`` — the write whose screen the screen view shows (the
##   write under a dragged scrubber, else the last write at or before the
##   current tick).
##
## Usage::
##
##   let vm = createTerminalOutputVM(store)
##   vm.setEvents(@[TerminalOutputEvent(content: "\e[31mred\e[0m\n",
##                                      rrTicks: 5)])
##   echo vm.lines.val[0].fragments[0].style.fg   # indexed 1
##
## THE LINE VIEW IS WINDOWED (Viewport-Driven-Loading V1, Decided Q3). A view
## reports what it shows (`setViewport`, in lines), and the ViewModel asks the
## engine for that window of LINES — `ct/load-terminal-lines`, the 20/10
## buffers every windowed list uses — with the total; `lines` then holds the
## window, from `linesStart`. Only the screen view loads every write
## (`ct/load-terminal`), because its scrubber spans all of them, and only once
## it is shown. A host that never reports a viewport may still hand the whole
## output to `setEvents` (the headless suites, a recording opened offline);
## then `lines` is every line.

import std/[json, math, options, strutils, tables]
import ./action_sink

import isonim/core/[signals, computation, owner, batch, async_compat,
                    split_effect]
import isonim/viewmodel

import ../backend/backend_service
import ../store/[replay_data_store, types]
import ../viewport
import ./terminal_output_model

export viewport

export terminal_output_model

type
  TerminalHcrMarker* = object
    ## Live Hot Code Reload event marker placed on the scrubber track.
    generation*: int
    symbol*: string
    label*: string
    writeIndex*: int
    elapsedMs*: int64
    fraction*: float

  TerminalOutputVM* = ref object of ViewModel
    actionSink*: ActionSink
      ## Set in a mirror session: user actions go to the primary
      ## (`action_sink`); nil on a primary.
    store*: ReplayDataStore

    # -- Mutable state --
    events*: Signal[seq[TerminalOutputEvent]]
      ## The recorded writes, in order.
    lines*: Signal[seq[TerminalLine]]
      ## The line view (derived from ``events`` by ``setEvents``; set directly
      ## by ``setLines``).
    initialLoad*: Signal[bool]
      ## True until the first load lands.
    heldTicks: Signal[Option[uint64]]
      ## A position the pane holds itself, none for none. Only a
      ## materialized live history sets one (its writes have no engine to
      ## move); the next move of the debugger drops it.
    view*: Signal[TerminalView]
      ## The view shown.
    scrubPreview*: Signal[int]
      ## The write a dragged scrubber is on, -1 when none is dragged.
    scrubSent*: int
      ## The write the drag last moved the recording position to, so a drag
      ## sends one jump per write it crosses, not one per pointer event.
    scrubHeld*: bool
      ## The scrubber is held (a plain field: the move's landing reads it
      ## inside the store's effect, which must not subscribe to it).
    scrubInFlight*: bool
      ## A drag's move was sent and the recording position has not moved
      ## since: the next write the pointer reaches waits in ``scrubPending``.
    scrubPending*: int
      ## The newest write the pointer reached while a move was in flight, -1
      ## for none. It supersedes every older one: a fast drag across many
      ## writes queues ONE move behind the one the engine is making.
    externalJumpPin*: bool
      ## True while an external pane jump (e.g. Cell History Level 2 origin)
      ## is landing: preserves ``scrubPreview`` on the materialized write even
      ## though the origin step's ``rrTicks`` precedes the buffered flush write.
    lastTicks*: uint64
      ## The recording position as last seen (a plain field, read where a
      ## signal read would subscribe).
    screenVersion*: Signal[int]
      ## Bumped whenever ``screen`` is rebuilt, so readers of it re-run.
    screen*: TerminalScreenModel
      ## The screen view's model over ``events`` (nil before a load).
    recordingKey*: string
      ## What the view choice is remembered under (the recording's path).
    viewMemory*: Table[string, TerminalView]
      ## The choices remembered so far, by recording. A host loads it at start
      ## and persists it from ``onViewChosen``.
    viewChosen*: bool
      ## The user chose the view for this recording.
    onViewChosen*: proc(memory: Table[string, TerminalView]) {.closure.}
      ## Called after the user chose a view, with the updated memory.

    # -- The line window (Viewport-Driven-Loading Q3) --
    viewport*: Signal[Viewport]
      ## What the view shows, in lines (`setViewport`).
    viewportGate: ViewportGate
    linesStart*: Signal[int]
      ## The output line `lines.val[0]` is.
    linesTotal*: Signal[int]
      ## How many lines the whole output has; -1 until the engine answered a
      ## window (`lines` is then the whole output, from `setEvents`).
    windowCurrentLine*: Signal[int]
      ## The engine's line of the current position (windowed only).
    offeredByEngine*: Signal[bool]
      ## The engine's answer to "does the output drive a screen", known
      ## before the writes are loaded.
    writesTotal*: Signal[int]
      ## How many writes the output has (the engine's count).
    namedWrites: Table[int, TerminalOutputEvent]
      ## The writes the held lines name, by write index, without their text.
    writesAsked: bool
      ## The screen view's `ct/load-terminal` was sent.
    lineTicks: uint64
      ## The tick the current line was last asked for (a window's answer
      ## names it too).

    # -- Derived state --
    currentRRTicks*: Memo[uint64]
      ## The position the pane shows: ``heldTicks`` while the pane holds one,
      ## else the store's debugger position (0 without a store).
    isLoading*: Memo[bool]
    isEmpty*: Memo[bool]
    screenOffered*: Memo[bool]
    shownWrite*: Memo[int]

    # -- Scrubber refinements (§§5-9): Cell Picker, Raw mode, Live/Recorded --
    paneMode*: Signal[TerminalPaneMode]
    hasLiveProcess*: Signal[bool]
    cellPickerActive*: Signal[bool]
    rawFilter*: Signal[RawStreamFilter]
    rawHexMode*: Signal[bool]
    rawOverlayOpen*: Signal[bool]
      ## When true, renders the raw byte-event stream directly as the Coarse
      ## Scrubber track background so raw tokens pan & highlight in lockstep.
    precisionZoom*: Signal[float]
      ## Slider 3 zoom level in `[0.0 .. 1.0]`: `0.0` = full timeline range,
      ## `1.0` = tightest precision window (`MinPrecisionWindowWrites` writes).
      ## Defaults to `0.72` so the Precision Scrubber opens usefully zoomed in.
    precisionAnchor*: int
      ## Stable center slot for Scrubber 2's zoomed window so clicking `‹`/`›`
      ## or dragging Scrubber 2 moves the thumb smoothly across fixed bounds
      ## without the window sliding under the pointer. Re-centers automatically
      ## whenever `cur` leaves the window or `precisionZoom` changes.
    paneCols*: Signal[int]
      ## Dynamically measured terminal column count for real PTY reflow.
    paneRows*: Signal[int]
      ## Dynamically measured terminal row count for real PTY reflow.
    liveElapsedMs*: Signal[int64]
      ## Running session clock in milliseconds while snapped to LIVE.
    recordedDurationMs*: int64
      ## Frozen replay timeline duration floor captured when leaving LIVE so
      ## recorded write timestamps remain strictly monotonic across LIVE <-> REPLAY.
    hcrMarkers*: Signal[seq[TerminalHcrMarker]]
      ## Hot Code Reload event markers rendered on the scrubber track.
    eventTimestampsMs*: seq[int64]
      ## Optional per-write timestamps (ms); synthesized monotonically when empty.
    liveVersion*: Signal[int]
    selectedCellCol*: Signal[int]
    selectedCellRow*: Signal[int]
    liveStatusMessage*: Signal[string]
    liveModel*: TerminalOutputModel
    captureLiveHistory*: bool
      ## When true, live PTY writes are coalesced at safe ANSI/Kitty frame
      ## boundaries into `liveHistoryEvents` so dragging the scrubber backward
      ## replays the live nested terminal session (including Kitty PNG frames!).
    liveHistoryEvents*: seq[TerminalOutputEvent]
    liveHistoryTimestampsMs*: seq[int64]
    liveHistoryResizes*: seq[TerminalResizeEvent]
    liveHistoryInitCols*: int
    liveHistoryInitRows*: int
    liveHistoryBuf*: string
    liveHistoryLastFlushMs*: int64
    liveHistoryMaterializedCount*: int
    cachedRawTokens*: seq[RawOutputToken]
    cachedRawTokensEventsLen*: int
    cachedRawTokensFilter*: RawStreamFilter
    onCellClick*: proc(col, row: int) {.closure.}
      ## Fired when a cell (or terminal graphic overlay) is clicked in Screen view.
    onLiveStartRequest*: proc(): bool {.closure.}
      ## Optional host callback invoked when the user switches to `Live` mode
      ## and wants to attach/start the real PTY session (`CODETRACER::shell-session-*`).

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

proc windowed*(vm: TerminalOutputVM): bool =
  ## The engine serves the line view by window.
  vm.linesTotal.val >= 0

proc lineCount*(vm: TerminalOutputVM): int =
  ## How many lines the output has — the line view's scroll range.
  if vm.windowed: vm.linesTotal.val else: vm.lines.val.len

proc heldLine*(vm: TerminalOutputVM; index: int): Option[TerminalLine] =
  ## Output line `index`, when it is held.
  let at = index - (if vm.windowed: vm.linesStart.val else: 0)
  let held = vm.lines.val
  if at >= 0 and at < held.len: some(held[at]) else: none(TerminalLine)

proc setViewport*(vm: TerminalOutputVM; v: Viewport) =
  ## The lines the view shows — the ONE way a view tells this ViewModel what
  ## it shows (Viewport-Driven-Loading V1). Debounced on the store's
  ## `viewportScheduler`; the window is then asked for.
  # A mirror reports its measured size to the primary and keeps it too.
  discard vm.actionSink.forwards("viewport", "set", %*{
    "pane": "terminalOutput", "rows": v.rows, "depth": v.cols,
    "firstRow": v.firstRow})
  vm.viewportGate.submit(v)

proc setLines*(vm: TerminalOutputVM; lines: seq[TerminalLine]) =
  ## Replace the rendered lines wholesale (a caller that built them itself).
  vm.initialLoad.val = false
  vm.lines.val = lines

proc pickView(vm: TerminalOutputVM; offered: bool) =
  ## The view a newly loaded output opens in: the one the user chose for this
  ## recording if they did, else the screen view when the output drives a
  ## screen.
  if vm.recordingKey.len > 0 and vm.recordingKey in vm.viewMemory:
    vm.viewChosen = true
    let remembered = vm.viewMemory[vm.recordingKey]
    vm.view.val = (if remembered == tvScreen and not offered: tvLines else: remembered)
  else:
    vm.viewChosen = false
    vm.view.val = defaultViewFor(offered)

proc applyLinesWindow*(vm: TerminalOutputVM; w: TerminalLinesWindow;
                       askedAtTicks: uint64) =
  ## Apply one `ct/load-terminal-lines` answer: the window, the totals, and
  ## the current line when the answer is for the position the debugger is
  ## still at. The first answer picks the view.
  if not w.ok:
    return
  let first = not vm.windowed
  batch(proc() =
    for named in w.namedWrites:
      vm.namedWrites[named.eventIndex] = named
    vm.linesStart.val = w.start
    vm.linesTotal.val = w.total
    vm.writesTotal.val = w.writes
    vm.offeredByEngine.val = w.screenOffered
    vm.lines.val = w.lines
    if askedAtTicks == vm.currentRRTicks.val:
      vm.windowCurrentLine.val = w.currentLine
      vm.lineTicks = askedAtTicks
    vm.initialLoad.val = false
    if first:
      vm.pickView(w.screenOffered))

proc setEvents*(vm: TerminalOutputVM; events: seq[TerminalOutputEvent];
                cols = DefaultScreenCols; rows = DefaultScreenRows;
                resizes: seq[TerminalResizeEvent] = @[]) =
  ## The recorded writes arrived: build the line view and the screen model
  ## from them, and pick the view — the one the user chose for this recording
  ## if they did, else the screen view when the output drives a screen.
  vm.screen = newTerminalScreenModel(events, cols, rows, resizes)
  vm.events.val = events
  vm.cachedRawTokensEventsLen = -1
  vm.scrubPreview.val = -1
  vm.scrubSent = -1
  vm.scrubHeld = false
  vm.scrubInFlight = false
  vm.scrubPending = -1
  vm.externalJumpPin = false
  vm.recordedDurationMs = 0'i64
  if not vm.liveModel.isNil:
    vm.liveModel.recordedEvents = events
    vm.liveModel.recordedResizes = resizes
    vm.liveModel.recordedScreen = vm.screen
  if vm.windowed:
    # The screen view's writes: the line window and the view stay.
    vm.screenVersion.val = vm.screenVersion.val + 1
    return
  vm.initialLoad.val = false
  vm.lines.val = buildTerminalLines(events)
  vm.pickView(vm.screen.offered)
  vm.screenVersion.val = vm.screenVersion.val + 1

proc loadWrites*(vm: TerminalOutputVM) =
  ## Ask the engine for the recording's writes (`ct/load-terminal`) and hand
  ## them to `setEvents`, once per recording. For a host that does not feed
  ## them: the desktop's shell asks for them itself and calls `setEvents`
  ## (`ui/terminal_output`), but the WebAssembly panes' core
  ## (`web_core/web_core.nim`) has no shell of its own. Nothing is asked
  ## where the engine serves the line view by window — the ViewModel loads
  ## those lines itself — or while an earlier ask is in flight.
  if vm.isNil or vm.store.isNil or vm.windowed or vm.writesAsked:
    return
  vm.writesAsked = true
  let fut = vm.store.backend.send("ct/load-terminal", newJObject())
  onComplete(fut,
    proc(response: JsonNode) =
      if responseSucceeded(response) and not vm.windowed:
        # A JSON ARRAY of writes, which `responseBody` does not pass through.
        let body = if isResponseEnvelope(response): response.getOrDefault("body")
                   else: response
        vm.setEvents(terminalEventsFromJson(body), cols = 104, rows = 28)
      else:
        vm.writesAsked = false,
    proc(message: string) =
      vm.writesAsked = false)

proc clearLines*(vm: TerminalOutputVM) =
  ## Reset to the pre-load state (a new trace).
  vm.initialLoad.val = true
  vm.screen = nil
  vm.events.val = @[]
  vm.lines.val = @[]
  vm.linesStart.val = 0
  vm.linesTotal.val = -1
  vm.windowCurrentLine.val = -1
  vm.offeredByEngine.val = false
  vm.writesTotal.val = 0
  vm.namedWrites.clear()
  vm.writesAsked = false
  vm.scrubPreview.val = -1
  vm.scrubSent = -1
  vm.scrubHeld = false
  vm.scrubInFlight = false
  vm.scrubPending = -1
  vm.externalJumpPin = false
  vm.recordedDurationMs = 0'i64
  # The picked cell was one of the replaced recording's (`selectScreenCell`).
  vm.selectedCellCol.val = -1
  vm.selectedCellRow.val = -1
  vm.screenVersion.val = vm.screenVersion.val + 1

proc setRecordingKey*(vm: TerminalOutputVM; key: string;
                      memory: Table[string, TerminalView]) =
  ## Which recording this is, and what was remembered so far.
  vm.recordingKey = key
  vm.viewMemory = memory

proc setView*(vm: TerminalOutputVM; view: TerminalView) =
  ## The user chose a view. The screen view is offered only for output with
  ## screen control; asking for it otherwise keeps the line view.
  if vm.actionSink.forwards("terminalOutput", "setView",
      %*{"view": sinkArg(view)}):
    return
  let v = if view == tvScreen and not vm.screenOffered.val: tvLines else: view
  vm.view.val = v
  vm.viewChosen = true
  if vm.recordingKey.len > 0:
    vm.viewMemory[vm.recordingKey] = v
    if not vm.onViewChosen.isNil:
      vm.onViewChosen(vm.viewMemory)

proc toggleView*(vm: TerminalOutputVM) =
  if vm.actionSink.forwards("terminalOutput", "toggleView", %*{}):
    return
  vm.setView(if vm.view.val == tvLines: tvScreen else: tvLines)

proc formatScrubberClock*(ms: int64): string =
  ## Format elapsed / rewound milliseconds as tabular `MM:SS.d`.
  let clamped = max(0'i64, ms)
  let totalTenths = clamped div 100
  let tenths = int(totalTenths mod 10)
  let totalSecs = totalTenths div 10
  let secs = int(totalSecs mod 60)
  let mins = int(totalSecs div 60)
  align($mins, 2, '0') & ":" & align($secs, 2, '0') & "." & $tenths

proc canSnapLive*(vm: TerminalOutputVM): bool =
  ## True when a live PTY process is attached or startable via host hook.
  not vm.isNil and (vm.hasLiveProcess.val or not vm.onLiveStartRequest.isNil)

proc writeTimestampMs*(vm: TerminalOutputVM; writeIdx: int): int64 =
  ## Timestamp (ms) for recorded write `writeIdx` — used to smoothly rewind
  ## the scrubber clock when scrubbing backward in Replay mode.
  let evs = vm.events.val
  if evs.len == 0 or writeIdx < 0:
    return 0'i64
  let idx = min(writeIdx, evs.len - 1)
  if idx < vm.eventTimestampsMs.len and vm.eventTimestampsMs[idx] >= 0:
    return vm.eventTimestampsMs[idx]
  let durationRef =
    if vm.recordedDurationMs > 0'i64: vm.recordedDurationMs
    else: vm.liveElapsedMs.val
  let liveFloor = max(int64(evs.len) * 850'i64, durationRef)
  if evs.len == 1:
    return max(0'i64, liveFloor - 400'i64)
  let firstTick = evs[0].rrTicks
  let lastTick = evs[^1].rrTicks
  let frac =
    if lastTick > firstTick:
      float(evs[idx].rrTicks - firstTick) / float(lastTick - firstTick)
    else:
      float(idx) / float(evs.len - 1)
  int64(frac * float(max(0'i64, liveFloor - 300'i64)))

proc displayedClockMs*(vm: TerminalOutputVM): int64 =
  ## Running elapsed clock while snapped to LIVE; rewound event clock in Replay.
  if vm.isNil:
    return 0'i64
  if vm.paneMode.val == tmdLive:
    vm.liveElapsedMs.val
  else:
    vm.writeTimestampMs(vm.shownWrite.val)

proc setLiveElapsedMs*(vm: TerminalOutputVM; ms: int64) =
  if vm.isNil:
    return
  let clamped = max(0'i64, ms)
  if vm.liveElapsedMs.val != clamped:
    vm.liveElapsedMs.val = clamped

proc appendStrSafe(dst: var string; src: string) =
  ## Append `src` to `dst` without hitting Nim JS's `Array.push.apply` V8
  ## call-stack limit when live PTY chunks exceed ~65 KB (e.g. Kitty PNGs).
  if src.len == 0:
    return
  if dst.len == 0:
    dst = src
  else:
    when defined(js):
      dst = dst & src
    else:
      dst.add src

proc flushLiveHistoryChunk*(vm: TerminalOutputVM; force = false) =
  ## Coalesce buffered live PTY bytes into a clean scrubbable event at safe
  ## ANSI/Kitty boundaries (never splitting an escape or Kitty chunk mid-flight).
  if vm.isNil or not vm.captureLiveHistory or vm.liveHistoryBuf.len == 0:
    return
  if not force and not vm.liveModel.isNil:
    if vm.liveModel.liveScreen.kittyPending or
       not vm.liveModel.liveScreen.isScannerGround():
      return
  if vm.liveHistoryEvents.len == 0 and vm.liveHistoryInitCols <= 0:
    vm.liveHistoryInitCols = max(20, vm.paneCols.val)
    vm.liveHistoryInitRows = max(6, vm.paneRows.val)
  let idx = vm.liveHistoryEvents.len
  let prevTs =
    if vm.liveHistoryTimestampsMs.len > 0: vm.liveHistoryTimestampsMs[^1]
    else: 0'i64
  let ts = max(prevTs + 80'i64, max(vm.liveElapsedMs.val, int64(idx) * 200'i64))
  let ticks = uint64(1000 + idx * 100)
  vm.liveHistoryEvents.add TerminalOutputEvent(
    content: vm.liveHistoryBuf,
    rrTicks: ticks,
    eventIndex: idx,
    logIndex: idx,
    path: "codetracer-tui",
    line: 1,
    stdout: true,
  )
  vm.liveHistoryTimestampsMs.add ts
  vm.liveHistoryBuf.setLen(0)
  vm.liveHistoryLastFlushMs = ts

proc updateHcrMarkerFractions(vm: TerminalOutputVM) =
  let list = vm.hcrMarkers.val
  if list.len == 0:
    return
  let denom = float(max(1, max(vm.events.val.len, vm.liveHistoryEvents.len)))
  var updated = list
  for i in 0 ..< updated.len:
    if updated[i].writeIndex >= 0:
      updated[i].fraction = clamp(float(updated[i].writeIndex) / denom, 0.06, 0.82)
  vm.hcrMarkers.val = updated

proc materializeLiveHistory*(vm: TerminalOutputVM) =
  ## Materialize captured live PTY frames into `vm.events` + `vm.screen` so
  ## outer Replay scrubbing & Raw byte-event inspection operate directly over
  ## the real live PTY session (including Kitty PNG/RGBA frames & HCR markers!).
  if vm.isNil or not vm.captureLiveHistory:
    return
  vm.flushLiveHistoryChunk(force = false)
  if vm.liveHistoryEvents.len == 0:
    return
  if vm.liveHistoryEvents.len == vm.liveHistoryMaterializedCount and
     not vm.screen.isNil and vm.events.val.len == vm.liveHistoryEvents.len:
    if vm.screen.offered and vm.view.val != tvScreen:
      vm.view.val = tvScreen
    return
  let initCols =
    if vm.liveHistoryInitCols > 0: vm.liveHistoryInitCols
    else: max(20, vm.paneCols.val)
  let initRows =
    if vm.liveHistoryInitRows > 0: vm.liveHistoryInitRows
    else: max(6, vm.paneRows.val)
  vm.eventTimestampsMs = vm.liveHistoryTimestampsMs
  vm.setEvents(vm.liveHistoryEvents, cols = initCols, rows = initRows,
               resizes = vm.liveHistoryResizes)
  vm.liveHistoryMaterializedCount = vm.liveHistoryEvents.len
  if not vm.screen.isNil and vm.screen.offered:
    vm.view.val = tvScreen
  vm.updateHcrMarkerFractions()

proc toggleRawOverlay*(vm: TerminalOutputVM) =
  ## Toggle translucent scrubber over the raw byte-event ribbon.
  if vm.isNil:
    return
  if not vm.rawOverlayOpen.val and vm.captureLiveHistory:
    vm.materializeLiveHistory()
  vm.rawOverlayOpen.val = not vm.rawOverlayOpen.val

proc addHcrMarker*(vm: TerminalOutputVM; generation: int; symbol: string;
                   elapsedMs = -1'i64; writeIndex = -1; fraction = -1.0) =
  ## Record a live Hot Code Reload marker on the scrubber track.
  if vm.isNil:
    return
  if vm.captureLiveHistory:
    vm.flushLiveHistoryChunk(force = true)
  let n = max(vm.events.val.len, vm.liveHistoryEvents.len)
  let ts = if elapsedMs >= 0: elapsedMs else: vm.liveElapsedMs.val
  let wIdx =
    if writeIndex >= 0: writeIndex
    elif vm.captureLiveHistory and vm.paneMode.val == tmdLive:
      max(0, vm.liveHistoryEvents.len)
    elif vm.paneMode.val == tmdLive: max(0, n)
    else: max(0, vm.shownWrite.val)
  let frac =
    if fraction >= 0.0 and fraction <= 1.0:
      fraction
    elif vm.captureLiveHistory and n > 0:
      clamp(float(wIdx) / float(max(1, n)), 0.06, 0.90)
    elif vm.paneMode.val == tmdLive:
      0.86
    elif n <= 1:
      0.5
    else:
      float(min(wIdx, n - 1)) / float(n - 1)
  let label =
    if symbol.len > 0: "HCR gen " & $generation & " — " & symbol
    else: "HCR gen " & $generation
  var list = vm.hcrMarkers.val
  # Replace existing marker of the same generation + symbol if re-reported
  var updated = false
  for i in 0 ..< list.len:
    if list[i].generation == generation and list[i].symbol == symbol:
      list[i] = TerminalHcrMarker(
        generation: generation, symbol: symbol, label: label,
        writeIndex: wIdx, elapsedMs: ts, fraction: frac)
      updated = true
      break
  if not updated:
    list.add TerminalHcrMarker(
      generation: generation, symbol: symbol, label: label,
      writeIndex: wIdx, elapsedMs: ts, fraction: frac)
  vm.hcrMarkers.val = list

proc resizePane*(vm: TerminalOutputVM; cols, rows: int) =
  ## Dynamically update terminal `(cols, rows)` from actual container geometry
  ## and propagate real `TIOCSWINSZ` resize to the live PTY child (zero CSS scale).
  if vm.isNil:
    return
  let c = max(20, min(320, cols))
  let r = max(6, min(120, rows))
  if c == vm.paneCols.val and r == vm.paneRows.val:
    return
  vm.paneCols.val = c
  vm.paneRows.val = r
  if vm.captureLiveHistory:
    if vm.liveHistoryEvents.len == 0 and vm.liveHistoryBuf.len == 0:
      vm.liveHistoryInitCols = c
      vm.liveHistoryInitRows = r
    else:
      vm.flushLiveHistoryChunk(force = false)
      let evIdx = vm.liveHistoryEvents.len
      vm.liveHistoryResizes.add TerminalResizeEvent(
        eventIndex: evIdx,
        rrTicks: uint64(1000 + evIdx * 100),
        cols: c,
        rows: r,
      )
      vm.liveHistoryMaterializedCount = -1
  if not vm.liveModel.isNil:
    vm.liveModel.resizePane(c, r)
    vm.liveVersion.val = vm.liveVersion.val + 1

proc switchToRecorded*(vm: TerminalOutputVM; snapshotEventIndex = -1): bool

proc toggleCellPicker*(vm: TerminalOutputVM) =
  ## Toggle Terminal Cell Picker (`P`, Terminal-Output-Pane.md §5.3).
  ## When invoked from LIVE mode, seamlessly transitions to Recorded Screen
  ## at the latest write so the user can inspect any cell immediately.
  if vm.isNil:
    return
  if vm.paneMode.val == tmdLive:
    discard vm.switchToRecorded()
    if vm.screenOffered.val:
      vm.view.val = tvScreen
    vm.cellPickerActive.val = true
    return
  if vm.view.val != tvScreen:
    if vm.screenOffered.val:
      vm.view.val = tvScreen
    else:
      vm.cellPickerActive.val = false
      return
  vm.cellPickerActive.val = not vm.cellPickerActive.val

proc cancelCellPicker*(vm: TerminalOutputVM) =
  vm.cellPickerActive.val = false

proc setRawFilter*(vm: TerminalOutputVM; filter: RawStreamFilter) =
  vm.rawFilter.val = filter
  if not vm.liveModel.isNil:
    vm.liveModel.rawFilter = filter

proc setRawHexMode*(vm: TerminalOutputVM; hexMode: bool) =
  vm.rawHexMode.val = hexMode
  if not vm.liveModel.isNil:
    vm.liveModel.rawHexMode = hexMode

proc rawTokens*(vm: TerminalOutputVM): seq[RawOutputToken] =
  let evs = vm.events.val
  let filt = vm.rawFilter.val
  if vm.cachedRawTokensEventsLen == evs.len and
     vm.cachedRawTokensFilter == filt and
     (evs.len == 0 or vm.cachedRawTokens.len > 0):
    return vm.cachedRawTokens
  result = tokenizeRawOutput(evs, filt)
  vm.cachedRawTokens = result
  vm.cachedRawTokensEventsLen = evs.len
  vm.cachedRawTokensFilter = filt

proc rawHexRows*(vm: TerminalOutputVM; bytesPerRow = 16): seq[HexDumpRow] =
  formatRawHexAscii(vm.events.val, vm.rawFilter.val, bytesPerRow)

proc switchToRecorded*(vm: TerminalOutputVM; snapshotEventIndex = -1): bool =
  if vm.liveElapsedMs.val > 0'i64 and vm.recordedDurationMs <= 0'i64:
    vm.recordedDurationMs = vm.liveElapsedMs.val
  if vm.captureLiveHistory:
    vm.materializeLiveHistory()
  if vm.liveModel.isNil:
    vm.liveModel = newTerminalOutputModel(
      vm.events.val, cols = vm.paneCols.val, rows = vm.paneRows.val,
      hasLiveProcess = vm.hasLiveProcess.val)
  result = vm.liveModel.switchToRecorded(snapshotEventIndex)
  vm.paneMode.val = vm.liveModel.mode
  vm.liveStatusMessage.val = ""

proc switchToLive*(vm: TerminalOutputVM): tuple[ok: bool; reason: string] =
  if not vm.hasLiveProcess.val and not vm.onLiveStartRequest.isNil:
    if vm.onLiveStartRequest():
      vm.hasLiveProcess.val = true
  if vm.liveModel.isNil:
    vm.liveModel = newTerminalOutputModel(
      vm.events.val, cols = vm.paneCols.val, rows = vm.paneRows.val,
      hasLiveProcess = vm.hasLiveProcess.val)
  vm.liveModel.hasLiveProcess = vm.hasLiveProcess.val
  if vm.liveModel.liveCols != vm.paneCols.val or vm.liveModel.liveRows != vm.paneRows.val:
    vm.liveModel.resizePane(vm.paneCols.val, vm.paneRows.val)
  result = vm.liveModel.switchToLive()
  vm.paneMode.val = vm.liveModel.mode
  if result.ok:
    vm.cellPickerActive.val = false
    vm.scrubPreview.val = -1
    vm.scrubSent = -1
    vm.scrubHeld = false
    vm.scrubInFlight = false
    vm.scrubPending = -1
    vm.externalJumpPin = false
    vm.liveStatusMessage.val = ""
    vm.liveVersion.val = vm.liveVersion.val + 1
  else:
    vm.liveStatusMessage.val = result.reason

proc feedLiveOutput*(vm: TerminalOutputVM; data: string) =
  ## Feed bytes from a live PTY child into `liveModel` and refresh live screen.
  if vm.isNil:
    return
  if vm.liveModel.isNil:
    vm.liveModel = newTerminalOutputModel(
      vm.events.val, cols = vm.paneCols.val, rows = vm.paneRows.val,
      hasLiveProcess = true)
  vm.liveModel.hasLiveProcess = true
  vm.hasLiveProcess.val = true
  vm.liveModel.feedLiveOutput(data)
  # Reply automatically to Kitty capability queries (`a=q`) & DA1 fences!
  if vm.liveModel.liveScreen.kittyReplies.len > 0:
    let replies = vm.liveModel.liveScreen.kittyReplies
    vm.liveModel.liveScreen.kittyReplies.setLen(0)
    for rep in replies:
      discard vm.liveModel.sendLiveKey(rep)
  # Record coalesced live PTY frames for real outer-level scrubbing across HCR!
  let frameComplete =
    not vm.liveModel.liveScreen.kittyPending and
    vm.liveModel.liveScreen.isScannerGround()
  if vm.captureLiveHistory and data.len > 0:
    appendStrSafe(vm.liveHistoryBuf, data)
    if frameComplete:
      let elapsed = vm.liveElapsedMs.val
      if vm.liveHistoryEvents.len == 0 or
         vm.liveHistoryBuf.len >= 4096 or
         (elapsed - vm.liveHistoryLastFlushMs) >= 320 or
         ("\x1b_G" in vm.liveHistoryBuf):
        vm.flushLiveHistoryChunk(force = false)
        vm.updateHcrMarkerFractions()
  # Skip full DOM re-render during intermediate Kitty multi-chunk transfers (`m=1`)
  # so a 35-chunk PNG frame triggers ONE crisp 60fps render instead of 35 rebuilds!
  if frameComplete:
    vm.liveVersion.val = vm.liveVersion.val + 1

proc sendLiveInput*(vm: TerminalOutputVM; data: string): bool =
  if vm.isNil or vm.liveModel.isNil:
    return false
  vm.liveModel.sendLiveKey(data)

proc sendLiveMouse*(vm: TerminalOutputVM; button, col, row: int;
                    pressed: bool): bool =
  if vm.isNil or vm.liveModel.isNil:
    return false
  vm.liveModel.sendLiveMouse(button, col, row, pressed)

proc selectScreenCell*(vm: TerminalOutputVM; col, row: int) =
  ## Pick cell `(col, row)` in Recorded Screen view: highlights the cell,
  ## turns off picker mode if active, and invokes `onCellClick`.
  if vm.isNil or vm.paneMode.val != tmdRecorded:
    return
  let c = max(0, col)
  let r = max(0, row)
  vm.selectedCellCol.val = c
  vm.selectedCellRow.val = r
  vm.cellPickerActive.val = false
  if not vm.onCellClick.isNil:
    vm.onCellClick(c, r)

proc eventOf*(vm: TerminalOutputVM; eventIndex: int): TerminalOutputEvent =
  ## The write with this index (an empty one when there is none).
  let evs = vm.events.val
  if eventIndex >= 0 and eventIndex < evs.len and
     evs[eventIndex].eventIndex == eventIndex:
    return evs[eventIndex]
  for e in evs:
    if e.eventIndex == eventIndex:
      return e
  if eventIndex in vm.namedWrites:
    return vm.namedWrites[eventIndex]
  TerminalOutputEvent(eventIndex: -1)

proc eventJumpArgs*(ev: TerminalOutputEvent): JsonNode =
  ## The `ct/event-jump` request for one write (a `ProgramEvent` of kind
  ## `Write`). `kind` is `EventLogKind`'s integer (Write = 0); the engine
  ## reads `kind` and `directLocationRRTicks`, and requires the other keys.
  %*{
    "kind": 0,
    "content": "",
    "highLevelPath": ev.path,
    "highLevelLine": ev.line,
    "metadata": "",
    "maxRRTicks": 0,
    "directLocationRRTicks": ev.rrTicks,
    "eventIndex": ev.logIndex,
  }

proc jumpToEvent*(vm: TerminalOutputVM; eventIndex: int) =
  ## Go to the moment write `eventIndex` was produced (K32): the fragment's
  ## write, through `ct/event-jump`. A no-op for an unknown index.
  if vm.actionSink.forwards("terminalOutput", "jumpToEvent",
      %*{"eventIndex": eventIndex}):
    return
  var ev = vm.eventOf(eventIndex)
  if ev.eventIndex < 0:
    # Lines set directly (no events): the fragment knows its tick.
    for line in vm.lines.val:
      for fragment in line.fragments:
        if fragment.eventIndex == eventIndex:
          ev = TerminalOutputEvent(eventIndex: eventIndex,
                                   logIndex: eventIndex,
                                   rrTicks: fragment.rrTicks)
    if ev.eventIndex < 0:
      return
  if vm.captureLiveHistory and vm.liveHistoryMaterializedCount > 0:
    let evs = vm.events.val
    for i, e in evs:
      if e.eventIndex == ev.eventIndex:
        vm.scrubPreview.val = i
        vm.heldTicks.val = some(e.rrTicks)
        return
  vm.store.requestHistoricalNavigation("ct/event-jump", eventJumpArgs(ev))

proc jumpToWrite*(vm: TerminalOutputVM; write: int) =
  ## Move the recording position to write `write` (the scrubber's release,
  ## the step keys).
  if vm.actionSink.forwards("terminalOutput", "jumpToWrite",
      %*{"write": write}):
    return
  let evs = vm.events.val
  if write < 0 or write >= evs.len:
    return
  vm.jumpToEvent(evs[write].eventIndex)

proc clickRawToken*(vm: TerminalOutputVM; idx: int): int =
  ## Click a token in `Raw` view or Raw strip: switches to Replay if currently
  ## snapped to LIVE, dispatches `ct/event-jump` to its emitting write, and
  ## returns the `eventIndex` (or -1 if out of bounds).
  let toks = vm.rawTokens()
  result = terminal_output_model.clickRawToken(toks, idx)
  if result >= 0:
    if vm.paneMode.val == tmdLive:
      discard vm.switchToRecorded(snapshotEventIndex = result)
    vm.jumpToEvent(result)

proc sendScrub(vm: TerminalOutputVM; write: int) =
  ## Move the recording position to write `write` for the scrubber. Reads no
  ## signal (it runs inside the store's effect when a move lands). A move to
  ## the tick the debugger is already at changes nothing a landing could be
  ## seen by, so it is not left in flight.
  vm.scrubSent = write
  if vm.screen.isNil or write < 0 or write >= vm.screen.writes.len:
    return
  let ev = vm.screen.writes[write]
  if vm.captureLiveHistory and vm.liveHistoryMaterializedCount > 0:
    vm.scrubInFlight = false
    vm.heldTicks.val = some(ev.rrTicks)
    return
  vm.scrubInFlight = ev.rrTicks != vm.lastTicks
  vm.store.requestHistoricalNavigation("ct/event-jump", eventJumpArgs(ev))

proc pinWriteFromExternalJump*(vm: TerminalOutputVM; eventIndex: int) =
  ## Keep the Terminal Output screen & scrubber synced to the write that
  ## materialized `eventIndex` when an external pane (e.g. Cell History) jumps
  ## to its Level 2 origin (whose `rrTicks` precedes the buffered flush write).
  if vm.isNil or eventIndex < 0:
    return
  let evs = vm.events.val
  for i, ev in evs:
    if ev.eventIndex == eventIndex:
      vm.scrubPreview.val = i
      vm.externalJumpPin = true
      break

proc landScrub(vm: TerminalOutputVM; rrTicks: uint64) =
  ## The recording position moved to `rrTicks`: the move in flight landed,
  ## so the newest write the pointer reached meanwhile is sent now. A
  ## position the pane held gives way to the debugger's.
  let moved = rrTicks != vm.lastTicks
  vm.lastTicks = rrTicks
  if not moved:
    return
  vm.heldTicks.val = none(uint64)
  if not vm.scrubInFlight:
    if vm.externalJumpPin:
      vm.externalJumpPin = false
      return
    if not vm.scrubHeld and vm.scrubPreview.val >= 0:
      vm.scrubPreview.val = -1
    return
  vm.scrubInFlight = false
  let pending = vm.scrubPending
  vm.scrubPending = -1
  if pending >= 0 and pending != vm.scrubSent:
    vm.sendScrub(pending)
  if not vm.scrubHeld and not vm.scrubInFlight:
    vm.scrubSent = -1
    vm.scrubPreview.val = -1

proc scrubTo*(vm: TerminalOutputVM; write: int) =
  ## The screen's scrubber is dragged onto write `write`. The scrubber is
  ## REAL-TIME (the user, 2026-10-06; Terminal-Output-Pane.md §3): the drag
  ## moves the recording position live, so every other pane follows as the
  ## thumb moves. Coalesced: a jump is sent only when the write under the
  ## pointer changes, at most one is in flight, and a write reached while one
  ## is in flight waits — superseded by any newer one — until it lands.
  ## `scrubPreview` shows the write under the pointer meanwhile.
  if vm.actionSink.forwards("terminalOutput", "scrubTo",
      %*{"write": write}):
    return
  let n = vm.events.val.len
  if n == 0:
    return
  let w = max(0, min(n - 1, write))
  if vm.scrubHeld and vm.scrubPreview.val == w:
    return
  vm.externalJumpPin = false
  vm.scrubPreview.val = w
  vm.scrubHeld = true
  if w == vm.scrubSent:
    vm.scrubPending = -1
  elif vm.scrubInFlight:
    vm.scrubPending = w
  else:
    vm.sendScrub(w)

proc releaseScrub*(vm: TerminalOutputVM): int =
  ## The scrubber is released: the drag already moved the recording position
  ## (`scrubTo`); a release on a write the drag has not sent yet sends it —
  ## after the move in flight, if there is one. Answers the write, -1 when no
  ## scrub was in progress.
  result = vm.scrubPreview.val
  vm.scrubHeld = false
  if result >= 0 and result != vm.scrubSent:
    if vm.scrubInFlight:
      vm.scrubPending = result
    else:
      vm.sendScrub(result)
  if vm.captureLiveHistory and vm.liveHistoryMaterializedCount > 0:
    vm.scrubSent = -1
    return
  if not vm.scrubInFlight:
    vm.scrubSent = -1
    vm.scrubPreview.val = -1

proc cancelScrub*(vm: TerminalOutputVM) =
  if vm.actionSink.forwards("terminalOutput", "cancelScrub", %*{}):
    return
  vm.scrubPreview.val = -1
  vm.scrubSent = -1
  vm.scrubHeld = false
  vm.scrubInFlight = false
  vm.scrubPending = -1
  vm.externalJumpPin = false

proc scrubberMaxSlot*(vm: TerminalOutputVM): int =
  ## Maximum integer slot on the unified scrubber track.
  ## When LIVE is available, slot `n` (one past the last recorded write `n-1`)
  ## is the right-edge LIVE snap position.
  let n =
    if vm.captureLiveHistory: max(vm.events.val.len, vm.liveHistoryEvents.len)
    else: vm.events.val.len
  if vm.canSnapLive():
    n
  else:
    max(0, n - 1)

proc scrubberCurrentSlot*(vm: TerminalOutputVM): int =
  ## Current integer slot on the unified scrubber track.
  let n =
    if vm.captureLiveHistory: max(vm.events.val.len, vm.liveHistoryEvents.len)
    else: vm.events.val.len
  if vm.paneMode.val == tmdLive:
    vm.scrubberMaxSlot()
  else:
    let w = vm.shownWrite.val
    if w < 0: 0 else: min(w, max(0, n - 1))

const
  CoarseLiveSnapThreshold* = 0.985
    ## Only the far-right 1.5% LIVE zone on the Coarse scrubber snaps to LIVE,
    ## keeping the recorded range linearly aligned 1:1 with `scrubberProgressPct`
    ## with zero systematic thumb overshoot and zero LIVE/REPLAY oscillation.

proc coarseSlotForFrac*(vm: TerminalOutputVM; frac: float): int =
  ## Exact inverse of `scrubberProgressPct`: maps normalized track fraction
  ## `[0.0 .. 1.0]` linearly onto `[0 .. scrubberMaxSlot()]` so the Coarse
  ## thumb stays directly under the pointer at every pixel.
  if vm.isNil:
    return 0
  let f = clamp(frac, 0.0, 1.0)
  let n =
    if vm.captureLiveHistory: max(vm.events.val.len, vm.liveHistoryEvents.len)
    else: vm.events.val.len
  if vm.canSnapLive():
    if f >= CoarseLiveSnapThreshold:
      return n
    if n <= 0:
      return 0
    return max(0, min(n - 1, int(round(f * float(n)))))
  if n <= 1:
    return 0
  max(0, min(n - 1, int(round(f * float(n - 1)))))

proc scrubToSlot*(vm: TerminalOutputVM; slot: int;
                  recenterPrecision = true) =
  ## Unified scrubber seek: dragging/snapping to the far-right LIVE slot enters
  ## LIVE mode automatically; dragging to any earlier slot enters Replay mode
  ## and seeks to that write. When `recenterPrecision` is true (Coarse drag),
  ## `precisionAnchor` glides smoothly with the cursor so the Fine bracket &
  ## thumb never sawtooth/teleport.
  if vm.isNil:
    return
  if vm.captureLiveHistory:
    vm.materializeLiveHistory()
  let n = vm.events.val.len
  if vm.canSnapLive() and slot >= n:
    if recenterPrecision:
      vm.precisionAnchor = n
    discard vm.switchToLive()
    return
  if n == 0:
    return
  let clamped = max(0, min(n - 1, slot))
  if recenterPrecision:
    vm.precisionAnchor = clamped
  if vm.paneMode.val == tmdLive:
    discard vm.switchToRecorded(snapshotEventIndex = clamped)
  vm.scrubTo(clamped)

proc stepTarget*(vm: TerminalOutputVM; delta: int): int =
  ## The write a step of `delta` writes from the shown one lands on, -1 when
  ## there is none that way.
  let n = vm.events.val.len
  if n == 0:
    return -1
  let at = vm.shownWrite.val
  let target = if at < 0 and delta > 0: delta - 1 else: at + delta
  if target < 0 or target >= n or target == at:
    return -1
  target

proc stepWrite*(vm: TerminalOutputVM; delta: int): int =
  ## The pane's previous / next write keys: move the recording position to
  ## the write before / after the one shown. Answers the write, or -1.
  result = vm.stepTarget(delta)
  if result >= 0:
    if vm.paneMode.val == tmdLive:
      discard vm.switchToRecorded(snapshotEventIndex = result)
    vm.jumpToWrite(result)

const
  MinPrecisionWindowWrites* = 6
    ## Tightest Precision Scrubber window span (in writes) at zoom = 1.0.

proc setPrecisionZoom*(vm: TerminalOutputVM; zoom: float) =
  ## Adjust Slider 3 (Precision Scrubber zoom level in `0.0..1.0`).
  ## Re-centers the precision window around the current cursor slot.
  if vm.isNil:
    return
  let clamped = max(0.0, min(1.0, zoom))
  vm.precisionAnchor = vm.scrubberCurrentSlot()
  if abs(vm.precisionZoom.val - clamped) > 1e-4:
    vm.precisionZoom.val = clamped

proc precisionWindowSpan*(vm: TerminalOutputVM): int =
  ## Number of integer slots spanned by Scrubber 2 (Precision Scrubber) at the
  ## current `precisionZoom` level.
  let maxSlot = vm.scrubberMaxSlot()
  if maxSlot <= 1:
    return max(1, maxSlot)
  let minSpan = min(maxSlot, MinPrecisionWindowWrites)
  let z = max(0.0, min(1.0, vm.precisionZoom.val))
  # Exponential interpolation gives smooth tactile control from full-range down to 6 writes.
  let ratio = float(maxSlot) / float(max(1, minSpan))
  let span = int(round(float(maxSlot) / pow(ratio, z)))
  max(minSpan, min(maxSlot, span))

proc precisionWindowRange*(vm: TerminalOutputVM): tuple[lo, hi, span: int] =
  ## Active zoomed `[lo .. hi]` slot window around `precisionAnchor` for
  ## Scrubber 2 (Precision Scrubber). Stays rock-steady while `cur` moves
  ## inside `[lo .. hi]` (precision dragging / 1-step stepping), and re-centers
  ## smoothly whenever `cur` leaves the window (coarse scrubbing).
  let maxSlot = vm.scrubberMaxSlot()
  if maxSlot <= 0:
    return (0, 0, 0)
  let span = vm.precisionWindowSpan()
  if span >= maxSlot:
    return (0, maxSlot, maxSlot)
  let cur = max(0, min(maxSlot, vm.scrubberCurrentSlot()))
  let half = span div 2
  proc boundsFor(center: int): tuple[lo, hi: int] =
    var lo = center - half
    var hi = lo + span
    if lo < 0:
      lo = 0
      hi = min(maxSlot, span)
    elif hi > maxSlot:
      hi = maxSlot
      lo = max(0, maxSlot - span)
    (lo, hi)
  if vm.precisionAnchor < 0:
    vm.precisionAnchor = cur
  var (lo, hi) = boundsFor(vm.precisionAnchor)
  if cur < lo or cur > hi:
    vm.precisionAnchor = cur
    (lo, hi) = boundsFor(cur)
  (lo, hi, max(1, hi - lo))

proc precisionProgressPct*(vm: TerminalOutputVM): float =
  ## Percentage `[0.0 .. 100.0]` of the current cursor within Scrubber 2's
  ## zoomed `[lo .. hi]` window.
  let win = vm.precisionWindowRange()
  if win.span <= 0:
    return if vm.paneMode.val == tmdLive: 100.0 else: 0.0
  let cur = max(win.lo, min(win.hi, vm.scrubberCurrentSlot()))
  100.0 * (float(cur - win.lo) / float(win.span))

proc scrubPrecisionFrac*(vm: TerminalOutputVM; frac: float) =
  ## Scrub within Scrubber 2's zoomed `[lo .. hi]` vicinity window (`frac` in `0..1`).
  ## Keeps `precisionAnchor` locked so `[lo .. hi]` never slides under the pointer.
  if vm.isNil:
    return
  if vm.captureLiveHistory:
    vm.materializeLiveHistory()
  let win = vm.precisionWindowRange()
  if win.span <= 0:
    return
  let clamped = max(0.0, min(1.0, frac))
  let target = win.lo + int(round(clamped * float(win.span)))
  vm.scrubToSlot(target, recenterPrecision = false)

proc stepByteGroup*(vm: TerminalOutputVM; delta: int): int =
  ## Fine byte-group stepper (`‹` / `›`): steps by EXACTLY 1 terminal-affecting
  ## write/escape group backward or forward. Stepping backward from LIVE enters
  ## Replay at the latest recorded write; stepping forward past the last write
  ## when live snaps cleanly into LIVE!
  if vm.isNil or delta == 0:
    return -1
  let stepDir = if delta < 0: -1 else: 1
  if vm.captureLiveHistory:
    vm.materializeLiveHistory()
  let n = vm.events.val.len
  if vm.paneMode.val == tmdLive:
    if stepDir < 0 and n > 0:
      let target = n - 1
      discard vm.switchToRecorded(snapshotEventIndex = target)
      vm.scrubPreview.val = target
      if not vm.screen.isNil and
         vm.screen.writeAtTick(vm.events.val[target].rrTicks) != target:
        vm.externalJumpPin = true
      vm.jumpToWrite(target)
      return target
    return -1
  if stepDir > 0 and vm.canSnapLive() and n > 0 and vm.shownWrite.val >= n - 1:
    discard vm.switchToLive()
    return n
  result = vm.stepWrite(stepDir)
  if result >= 0:
    vm.scrubPreview.val = result
    if not vm.screen.isNil and
       vm.screen.writeAtTick(vm.events.val[result].rrTicks) != result:
      vm.externalJumpPin = true

proc shownScreen*(vm: TerminalOutputVM): TermScreen =
  ## The screen the screen view shows now.
  discard vm.screenVersion.val
  if vm.screen.isNil:
    return newTermScreen()
  vm.screen.screenAfter(vm.shownWrite.val)

proc currentLine*(vm: TerminalOutputVM): int =
  ## The line of the current recording position (the line view scrubber's
  ## mark), -1 before the first write.
  if vm.windowed: vm.windowCurrentLine.val
  else: lineOfTick(vm.lines.val, vm.currentRRTicks.val)

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createTerminalOutputVM*(store: ReplayDataStore): TerminalOutputVM =
  ## Create a TerminalOutputVM inside a reactive root owned by
  ## ``withViewModel``; disposed via ``vm.dispose()``. ``currentRRTicks``
  ## derives from the store's debugger position.
  withViewModel proc(dispose: proc()): TerminalOutputVM =
    let events = createSignal(newSeq[TerminalOutputEvent]())
    let lines = createSignal(newSeq[TerminalLine]())
    let initialLoad = createSignal(true)
    let heldTicks = createSignal(none(uint64))
    # Only the tick: a debugger change that is not a move (its status, its
    # location at the same tick) is nothing the pane shows or lands.
    let debuggerTicks = createMemo[uint64] proc(): uint64 =
      if store.isNil: 0'u64 else: store.debugger.val.rrTicks
    let currentRRTicks = createMemo[uint64] proc(): uint64 =
      heldTicks.val.get(debuggerTicks.val)
    let view = createSignal(tvLines)
    let scrubPreview = createSignal(-1)
    let screenVersion = createSignal(0)
    let viewport = createSignal(Viewport())
    let linesStart = createSignal(0)
    let linesTotal = createSignal(-1)
    let windowCurrentLine = createSignal(-1)
    let offeredByEngine = createSignal(false)
    let writesTotal = createSignal(0)
    let viewportGate = newViewportGate(
      proc(): ViewportScheduler =
        if store.isNil: nil else: store.viewportScheduler,
      proc(v: Viewport) = viewport.val = v)

    let isLoading = createMemo[bool] proc(): bool =
      initialLoad.val and lines.val.len == 0

    let isEmpty = createMemo[bool] proc(): bool =
      (not initialLoad.val) and
        (if linesTotal.val >= 0: linesTotal.val == 0 else: lines.val.len == 0)

    let vm = TerminalOutputVM(
      store: store,
      events: events,
      lines: lines,
      initialLoad: initialLoad,
      heldTicks: heldTicks,
      currentRRTicks: currentRRTicks,
      view: view,
      scrubPreview: scrubPreview,
      scrubSent: -1,
      scrubPending: -1,
      screenVersion: screenVersion,
      viewport: viewport,
      viewportGate: viewportGate,
      linesStart: linesStart,
      linesTotal: linesTotal,
      windowCurrentLine: windowCurrentLine,
      offeredByEngine: offeredByEngine,
      writesTotal: writesTotal,
      isLoading: isLoading,
      isEmpty: isEmpty,
      paneMode: createSignal(tmdRecorded),
      hasLiveProcess: createSignal(false),
      cellPickerActive: createSignal(false),
      rawFilter: createSignal(rsfAll),
      rawHexMode: createSignal(false),
      rawOverlayOpen: createSignal(false),
      precisionZoom: createSignal(0.72),
      precisionAnchor: -1,
      paneCols: createSignal(104),
      paneRows: createSignal(28),
      liveElapsedMs: createSignal(0'i64),
      hcrMarkers: createSignal(newSeq[TerminalHcrMarker]()),
      liveVersion: createSignal(0),
      selectedCellCol: createSignal(-1),
      selectedCellRow: createSignal(-1),
      liveStatusMessage: createSignal(""),
      disposeProc: dispose,
    )

    vm.screenOffered = createMemo[bool] proc(): bool =
      discard screenVersion.val
      offeredByEngine.val or (not vm.screen.isNil and vm.screen.offered)

    vm.shownWrite = createMemo[int] proc(): int =
      discard screenVersion.val
      let preview = scrubPreview.val
      if preview >= 0: preview
      elif vm.screen.isNil: -1
      else: vm.screen.writeAtTick(currentRRTicks.val)

    if not store.isNil:
      # A move of the debugger lands the scrub move in flight, which may send
      # the next one; what that reads (the store's session) is not this
      # effect's dependency, so it is the untracked half.
      createSplitEffect(
        proc(): uint64 = debuggerTicks.val,
        proc(ticks: uint64): EffectCleanup =
          vm.landScrub(ticks)
          nil)

    if not store.isNil and not store.backend.isNil:
      # THE LINE WINDOW (Viewport-Driven-Loading V2, Q3): the lines the view
      # shows plus the 20/10 buffers, asked once per distinct window. An
      # unmeasured view asks nothing. The answer names the current line for
      # the position it was asked at.
      var lastWindow = RowWindow(start: -1, count: 0)
      createEffect proc() =
        let w = listWindow(viewport.val)
        if w.count <= 0 or w == lastWindow:
          return
        lastWindow = w
        let ticks = untrack(proc(): uint64 = currentRRTicks.val)
        let fut = store.backend.send("ct/load-terminal-lines", %*{
          "start": w.start, "count": w.count, "atRRTicks": ticks})
        onComplete(fut,
          proc(response: JsonNode) =
            if responseSucceeded(response):
              vm.applyLinesWindow(
                terminalLinesWindowFromJson(responseBody(response)), ticks),
          proc(message: string) = discard)

      # THE CURRENT LINE follows the position: one count-0 request per tick,
      # once the engine serves the line view.
      vm.lineTicks = high(uint64)
      createEffect proc() =
        let ticks = currentRRTicks.val
        if linesTotal.val < 0 or ticks == vm.lineTicks:
          return
        vm.lineTicks = ticks
        let fut = store.backend.send("ct/load-terminal-lines", %*{
          "start": 0, "count": 0, "atRRTicks": ticks})
        onComplete(fut,
          proc(response: JsonNode) =
            if not responseSucceeded(response):
              return
            let w = terminalLinesWindowFromJson(responseBody(response))
            if w.ok and ticks == vm.currentRRTicks.val:
              vm.windowCurrentLine.val = w.currentLine,
          proc(message: string) = discard)

      # THE SCREEN VIEW loads every write, once it is shown: its scrubber
      # spans all of them.
      createEffect proc() =
        if view.val != tvScreen or not offeredByEngine.val or
           linesTotal.val < 0 or vm.writesAsked:
          return
        vm.writesAsked = true
        let fut = store.backend.send("ct/load-terminal", newJObject())
        onComplete(fut,
          proc(response: JsonNode) =
            # The answer is a JSON ARRAY of writes, which `responseBody`
            # (an object or nothing) does not pass through.
            if responseSucceeded(response):
              let body = if isResponseEnvelope(response):
                           response.getOrDefault("body")
                         else: response
              vm.setEvents(terminalEventsFromJson(body), cols = 104, rows = 28),
          proc(message: string) =
            vm.writesAsked = false)

    vm
