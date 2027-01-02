## test_terminal_output_scrubber.nim — Headless ViewModel test suite for
## `Terminal-Output-Pane.md` §§5–11 (Per-Cell Write History, `CellHistoryVM`,
## Two-Level Buffered-Write Attribution, Kitty APC / Sixel DCS Graphics
## Attribution, `Raw` Output Stream Mode, `Live` <-> `Recorded` Toggle, and
## Recorded PTY Geometry / `TIOCSWINSZ` Resize Replay).
##
## LANE: `vm-unit`, `vm-unit-js`, and `vm-unit-wasm`, by the directory glob.
## Pure ViewModel + `MockBackendService` (zero Electron, zero TTY, zero GPUI).

import std/[json, options, strutils, tables, unittest]
import ../../../../common/assertion_tally

import isonim/core/[async_compat, computation, signals]
import isonim/testing/mock_dom
import isonim/viewmodel

import ../../backend/[backend_service, mock_backend]
import ../../store/[replay_data_store, types]
import ../../viewmodels/[
  terminal_output_model,
  terminal_output_vm,
  cell_history_vm,
  origin_chain_types,
  origin_chain_vm,
]
import ../../views/[isonim_terminal_output_view, isonim_cell_history_view]

# Single-line declaration read by `ci/lib/run-nim-test-lane.sh`.
# 343 -> 342 (2026-12-31): `CellHistoryHeading` was deleted (only tests read it).
# 342 -> 365: the cases of the ViewModel's own origin and tick.
const ExpectedAssertions = 365

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc drain() = drainPlatformCallbacks()

proc mkEv(content: string; ticks: uint64; index: int;
          stdout = true; path = "posix_driver.nim"; line = 214): TerminalOutputEvent =
  TerminalOutputEvent(
    content: content,
    rrTicks: ticks,
    eventIndex: index,
    logIndex: index,
    path: path,
    line: line,
    stdout: stdout,
  )

suite "Terminal Output Scrubber §5.2: Per-cell write history & zero hot-path bloat":

  test "TermCell stays compact and disabled attribution allocates zero sidecar entries":
    ck sizeof(TermCell) <= 12
    let events = @[
      mkEv("\e[1;1Hhello", 10'u64, 0),
      mkEv("\e[1;1H\e[31mH", 20'u64, 1),
    ]
    let m = newTerminalScreenModel(events, 40, 12)
    ck not m.cellAttribution
    ck m.cellWrites.len == 0
    let scr = m.screenAfter(1)
    ck scr.cellAt(0, 0).ch == int32('H')
    ck m.cellWrites.len == 0

  test "records overwrites, SGR style changes, erases, scrolls, and alt-screen transitions":
    let events = @[
      mkEv("\e[1;1HA", 10'u64, 0),
      mkEv("\e[1;1H\e[31mA", 20'u64, 1),         # same glyph 'A', new SGR -> cwkStyle
      mkEv("\e[1;1HB", 30'u64, 2),               # overwrite glyph -> cwkText
      mkEv("\e[1;1H\e[K", 40'u64, 3),            # erase line -> cwkClear
      mkEv("\e[1;1HX\e[2;1HY", 50'u64, 4),       # row0='X', row1='Y'
      mkEv("\e[1S", 60'u64, 5),                  # scroll up 1: row0 gets 'Y' -> cwkScroll
      mkEv("\e[?1049h", 70'u64, 6),              # enter alt screen -> cwkAltScreen
      mkEv("\e[1;1HZ", 80'u64, 7),               # write 'Z' on alt screen -> cwkText
      mkEv("\e[?1049l", 90'u64, 8),              # leave alt screen (restores 'Y') -> cwkAltScreen
    ]
    let m = newTerminalScreenModel(events, 20, 6, cellAttribution = true)
    ck m.cellAttribution
    ck m.cellWrites.len > 0
    let hist = m.cellHistoryAt(0, 0)
    var kinds: seq[CellWriteKind] = @[]
    for h in hist: kinds.add h.kind
    ck cwkText in kinds
    ck cwkStyle in kinds
    ck cwkClear in kinds
    ck cwkScroll in kinds
    ck cwkAltScreen in kinds
    # First write: blank -> 'A'
    ck hist[0].kind == cwkText and hist[0].beforeCh == 0 and hist[0].afterCh == int32('A')
    # Second write: 'A' plain -> 'A' red (style-only!)
    ck hist[1].kind == cwkStyle and hist[1].beforeCh == int32('A') and
       hist[1].afterCh == int32('A') and hist[1].afterAttr.fg == termIndexed(1)
    # Last write restores 'Y' when leaving alt screen
    ck hist[^1].kind == cwkAltScreen and hist[^1].beforeCh == int32('Z') and
       hist[^1].afterCh == int32('Y')
    # Disabling releases sidecar memory
    m.disableCellAttribution()
    ck not m.cellAttribution
    ck m.cellWrites.len == 0

  test "snapshot + delta reconstruction is identical to full replay from byte 0":
    var events: seq[TerminalOutputEvent] = @[]
    for i in 0 ..< 55:
      let ch = chr(ord('A') + (i mod 26))
      var payload = "\e[2;4H\e[3" & $(1 + (i mod 7)) & "m" & $ch
      if i == 10:
        payload = "\e]7770;ct-cell-origin;1;3;applyOverlay;shell.nim;91;9;95\x07" & payload
      elif i == 25:
        payload = "\e[2J" & payload
      elif i == 35:
        payload = "\e[?1049h" & payload
      elif i == 42:
        payload = "\e[?1049l" & payload
      events.add mkEv(payload, uint64(10 * (i + 1)), i)
    let m = newTerminalScreenModel(events, 30, 10, cellAttribution = true)
    for w in [0, 10, 15, 16, 17, 25, 31, 32, 35, 42, 54]:
      let snap = m.cellHistoryAt(3, 1, upToWrite = w)
      let full = m.cellHistoryFullReplay(3, 1, upToWrite = w)
      ck snap == full

suite "Terminal Output Scrubber §6: Two-level buffered-write attribution":

  test "Level 1 flush fallback when no resolver or compositor marker exists":
    let events = @[mkEv("\e[1;5H!", 100'u64, 7, stdout = false,
                        path = "stdio.nim", line = 88)]
    let m = newTerminalScreenModel(events, 40, 10, cellAttribution = true)
    let hist = m.cellHistoryAt(4, 0)
    ck hist.len == 1
    let a = hist[0].attribution
    ck a.eventIndex == 7
    ck a.rrTicks == 100'u64
    ck a.fd == 2 and not a.stdout
    ck a.byteOffset == 6 and a.byteLen == 1
    ck a.flushLocation.file == "stdio.nim" and a.flushLocation.line == 88
    ck not a.hasOrigin
    ck a.mechanism == wamFlushFallback

  test "Level 2 Mechanism A (Value Origin resolver) jumps from PosixDriver.flush to renderDropOverlay":
    let events = @[mkEv("\e[13;41H\e[48;2;79;70;229m#", 4180'u64, 418,
                        stdout = true, path = "posix_driver.nim", line = 214)]
    let resolver: OriginResolverProc = proc(ev: TerminalOutputEvent; col, row,
                                            byteOffset, byteLen: int):
        Option[CellOriginLocation] =
      if ev.eventIndex == 418 and col == 40 and row == 12:
        return some(CellOriginLocation(
          file: "drop_overlay_leaf.nim",
          line: 42,
          procName: "renderDropOverlay",
          eventIndex: 410,
          rrTicks: 4100'u64,
        ))
      none(CellOriginLocation)
    let m = newTerminalScreenModel(events, 80, 24, cellAttribution = true,
                                   originResolver = resolver)
    let hist = m.cellHistoryAt(40, 12)
    ck hist.len == 1
    let a = hist[0].attribution
    ck a.hasOrigin
    ck a.mechanism == wamValueOrigin
    ck a.originLocation.procName == "renderDropOverlay"
    ck a.originLocation.file == "drop_overlay_leaf.nim"
    ck a.originLocation.line == 42
    ck a.originLocation.eventIndex == 410
    ck a.originLocation.rrTicks == 4100'u64
    # Level 1 emission moment is still preserved alongside Level 2
    ck a.eventIndex == 418 and a.flushLocation.line == 214

  test "Level 2 Mechanism B (out-of-band CellProvenanceRecord & in-band OSC 7770)":
    let events = @[
      mkEv("\e[3;6HX", 200'u64, 20, path = "posix_driver.nim", line = 214),
      mkEv("\e]7770;ct-cell-origin;2;5;applyOverlay;shell.nim;91;29;290\x07\e[3;6HY",
           300'u64, 30, path = "posix_driver.nim", line = 214),
    ]
    let prov = @[CellProvenanceRecord(
      eventIndex: 20, col: 5, row: 2,
      procName: "computeDropOverlayRect", file: "drop_overlay_leaf.nim", line: 34,
      originEventIndex: 18, originRRTicks: 180'u64,
    )]
    let m = newTerminalScreenModel(events, 40, 10, cellAttribution = true,
                                   compositorProvenance = prov)
    let hist = m.cellHistoryAt(5, 2)
    ck hist.len == 2
    # Entry 0: out-of-band compositor record
    ck hist[0].attribution.hasOrigin
    ck hist[0].attribution.mechanism == wamCompositorMarker
    ck hist[0].attribution.originLocation.procName == "computeDropOverlayRect"
    ck hist[0].attribution.originLocation.eventIndex == 18
    # Entry 1: in-band OSC 7770 marker
    ck hist[1].attribution.hasOrigin
    ck hist[1].attribution.mechanism == wamCompositorMarker
    ck hist[1].attribution.originLocation.procName == "applyOverlay"
    ck hist[1].attribution.originLocation.file == "shell.nim"
    ck hist[1].attribution.originLocation.line == 91
    ck hist[1].attribution.originLocation.eventIndex == 29

suite "Terminal Output Scrubber §5.1 / §5.3: CellHistoryVM symmetry with PixelHistoryVM":

  test "header format, tab bring-forward, Level 2 primary & Level 1 secondary jump":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    let cellVm = createCellHistoryVM(store)
    ck cellVm.headerText() == "No cell selected"
    ck ShowValueOriginLabel == "Show value origin"

    let events = @[
      mkEv("\e[13;41H.", 1020'u64, 102, path = "posix_driver.nim", line = 214),
      mkEv("\e[13;41H#", 4180'u64, 418, path = "posix_driver.nim", line = 214),
    ]
    let prov = @[CellProvenanceRecord(
      eventIndex: 418, col: 40, row: 12,
      procName: "applyOverlay", file: "shell.nim", line: 91,
      originEventIndex: 412, originRRTicks: 4120'u64,
    )]
    let screenModel = newTerminalScreenModel(events, 80, 24,
                                             compositorProvenance = prov)
    var selectedEvents: seq[CellHistoryCell] = @[]
    var activatedLevels: seq[int] = @[]
    var emissionLevels: seq[int] = @[]
    cellVm.onCellSelected = proc(c: CellHistoryCell) = selectedEvents.add c
    cellVm.onEntryActivated = proc(e: CellWriteRef; payload: JsonNode) =
      activatedLevels.add payload["attributionLevel"].getInt()
    cellVm.onEmissionActivated = proc(e: CellWriteRef; payload: JsonNode) =
      emissionLevels.add payload["attributionLevel"].getInt()

    cellVm.selectCell(40, 12, screenModel)
    ck cellVm.selectedCol.val == 40
    ck cellVm.selectedRow.val == 12
    ck cellVm.selectedEventIndex.val == 418
    ck cellVm.headerText() == "Event 418 · Cell (40, 12)"
    ck cellVm.entries.val.len == 2
    ck cellVm.tabBringForwardCount.val == 1
    ck selectedEvents.len == 1 and selectedEvents[0].col == 40

    # Primary activation on entry 1 prefers Level 2 origin (event 412)
    mock.clearReceivedCommands()
    let jump2 = cellVm.activateEntry(1)
    drain()
    ck jump2.isSome
    ck jump2.get["eventIndex"].getInt() == 412
    ck jump2.get["directLocationRRTicks"].getBiggestInt() == 4120
    ck jump2.get["attributionLevel"].getInt() == 2
    ck activatedLevels == @[2]
    let cmd2 = mock.findCommand("ct/event-jump")
    ck cmd2.isSome

    # Secondary Level 1 emission jump on entry 1 goes to flush (event 418)
    mock.clearReceivedCommands()
    let jump1 = cellVm.activateEmissionEntry(1)
    drain()
    ck jump1.isSome
    ck jump1.get["eventIndex"].getInt() == 418
    ck jump1.get["attributionLevel"].getInt() == 1
    ck emissionLevels == @[1]

    # Primary activation on entry 0 (no Level 2) falls back cleanly to Level 1 (event 102)
    let fallback = cellVm.activateEntry(0)
    ck fallback.isSome
    ck fallback.get["eventIndex"].getInt() == 102
    ck fallback.get["attributionLevel"].getInt() == 1

  test "cell-history.show-value-origin emits exact breadcrumb & named refusal (never a fake chain)":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    let origin = createOriginChainVM(store)
    let cellVm = createCellHistoryVM(store)
    let events = @[mkEv("\e[13;41H#", 4180'u64, 418, stdout = true)]
    let screenModel = newTerminalScreenModel(events, 80, 24)
    cellVm.selectCell(40, 12, screenModel)
    drain()
    mock.clearReceivedCommands()

    ck not origin.sidePanelOpen.val
    ck cellVm.showValueOriginForEntry(0, origin)
    drain()
    ck origin.sidePanelOpen.val
    ck origin.breadcrumbStack.val.len == 1
    ck origin.breadcrumbStack.val[0].variableName == "cell 40, 12 event 418"
    let refusal = origin.refusal.val
    ck "no CPU-side origin" in refusal
    ck "cell 40, 12" in refusal
    ck "event 418" in refusal
    ck "write fd=1" in refusal
    ck origin.activeChain.val.isNone
    ck mock.findCommand("ct/originChain").isNone

    # Status-line / footer shared words (TUI / GPUI / zgui)
    let words = cellVm.valueOriginWordsForEntry(0, nil)
    ck words == refusal
    ck cellVm.valueOriginWordsForEntry(99, origin) == NoCellHistoryEntryText

    # When a Level 2 chain builder is provided, it populates activeChain with zero refusal
    cellVm.originChainBuilder = proc(e: CellWriteRef): Option[OriginChain] =
      some(OriginChain(
        queryVariable: "cell 40, 12",
        hops: @[OriginHop(kind: okTrivialCopy, targetExpr: "cell.glyph", stepId: 412)],
        terminator: Terminator(kind: tkwLiteral, expression: "'#'"),
      ))
    ck cellVm.showValueOriginForEntry(0, origin)
    ck origin.refusal.val == ""
    ck origin.activeChain.val.isSome
    ck origin.activeChain.val.get.hops.len == 1

suite "Terminal Output Scrubber §7: Raw output mode, pills, Hex+ASCII & stream filter":

  test "tokenizes CSI, 24-bit SGR, OSC, C0, UTF-8, invalid UTF-8, Kitty & Sixel pills":
    let kittyData = "\e_Ga=T,f=32,i=4900,s=640,v=360;" & repeat("A", 120) & "\e\\"
    let sixelData = "\eP9;0q\"1;1;64;32#0;2;100;0;0~~~~-~~~~\e\\"
    let events = @[
      mkEv("\e[12;40H\e[48;2;79;70;229mHi\r\n", 100'u64, 0, stdout = true),
      mkEv("\e]6973;action=42;status=ok\x07\xff", 200'u64, 1, stdout = false),
      mkEv(kittyData, 300'u64, 2, stdout = true),
      mkEv(sixelData, 400'u64, 3, stdout = true),
    ]
    let toks = tokenizeRawOutput(events)
    ck toks.len == 9
    ck toks[0].kind == rtCsi and toks[0].pill == "CSI 12;40H" and
       toks[0].byteOffset == 0 and toks[0].byteLen == 8
    ck toks[1].kind == rtSgr and toks[1].pill == "SGR 48;2;79;70;229m" and
       toks[1].sgrSwatchHex == "#4f46e5"
    ck toks[2].kind == rtText and toks[2].pill == "Hi"
    ck toks[3].kind == rtControl and toks[3].pill == "CR"
    ck toks[4].kind == rtControl and toks[4].pill == "LF"
    ck toks[5].kind == rtOsc and "OSC 6973;action=42;status=ok BEL" == toks[5].pill
    ck toks[6].kind == rtInvalidUtf8 and toks[6].pill == "\\xff"
    ck toks[7].kind == rtKittyGraphics and toks[7].collapsed and
       "KITTY a=T,f=32" in toks[7].pill and "640x360" in toks[7].pill
    ck toks[8].kind == rtSixelGraphics and toks[8].collapsed and
       "SIXEL P9;0q" in toks[8].pill

    # Past / active / future temporal styling relative to cursor tick 200
    ck rawTokenTense(200'u64, toks[0]) == ttPast
    ck rawTokenTense(200'u64, toks[5]) == ttActive
    ck rawTokenTense(200'u64, toks[7]) == ttFuture

    # Stream filtering: stdout vs stderr
    let stdoutOnly = tokenizeRawOutput(events, rsfStdout)
    let stderrOnly = tokenizeRawOutput(events, rsfStderr)
    ck stderrOnly.len == 2
    for t in stdoutOnly: ck t.stdout
    for t in stderrOnly: ck not t.stdout

    # Hex + ASCII dump matches exact raw bytes 1-to-1
    let hexRows = formatRawHexAscii(@[mkEv("\e[31mAB\n", 10'u64, 0)])
    ck hexRows.len == 1
    ck hexRows[0].byteLen == 8
    ck hexRows[0].hasEscape
    ck hexRows[0].hexText == "1b 5b 33 31 6d 41 42 0a"
    ck hexRows[0].asciiText == ".[31mAB."

    # Clicking any Raw token on TerminalOutputVM dispatches ct/event-jump
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    let vm = createTerminalOutputVM(store)
    vm.setEvents(events)
    vm.setView(tvRaw)
    ck vm.view.val == tvRaw
    mock.clearReceivedCommands()
    let jumped = vm.clickRawToken(7)   # Kitty graphics pill -> eventIndex 2
    drain()
    ck jumped == 2
    let cmd = mock.findCommand("ct/event-jump")
    ck cmd.isSome
    ck cmd.get.args["directLocationRRTicks"].getBiggestInt() == 300

    # View memory round-trips "raw" cleanly
    let mem = viewMemoryFromJson("""{"/rec": "raw"}""")
    ck mem["/rec"] == tvRaw

suite "Terminal Output Scrubber §8: Live PTY <-> Recorded mode state machine":

  test "Live input/mouse forwarding, Live->Recorded->Live drain & resize sync, offline refusal":
    var sentInput: seq[string] = @[]
    var sentResizes: seq[(int, int)] = @[]
    let recEvents = @[
      mkEv("\e[1;1Hframe0", 10'u64, 0),
      mkEv("\e[1;1Hframe1", 20'u64, 1),
      mkEv("\e[1;1Hframe2", 30'u64, 2),
    ]
    let m = newTerminalOutputModel(recEvents, cols = 100, rows = 30,
                                   hasLiveProcess = true)
    m.liveInputSink = proc(d: string) = sentInput.add d
    m.liveResizeSink = proc(c, r: int) = sentResizes.add (c, r)
    ck m.mode == tmdLive
    ck m.inputForwarded

    # Feed live PTY output and send keyboard + SGR-1006 & SGR-1016 mouse
    m.feedLiveOutput("live-hello\r\n")
    ck m.liveScreen.screenRowText(0).strip == "live-hello"
    ck m.sendLiveKey("j")
    ck m.sendLiveMouse(0, 12, 5, pressed = true, pixelMode = false)
    ck m.sendLiveMouse(0, 240, 120, pressed = false, pixelMode = true)
    ck sentInput.len == 3
    ck sentInput[1] == "\e[<0;12;5M"
    ck sentInput[2] == "\e[<0;240;120m"

    # Switch Live -> Recorded at event 1: preserves geometry, blocks input forwarding
    ck m.switchToRecorded(snapshotEventIndex = 1)
    ck m.mode == tmdRecorded
    ck not m.inputForwarded
    ck m.scrubberWrite == 1
    ck m.recordedScreen.cols == 100 and m.recordedScreen.rows == 30
    ck not m.sendLiveKey("x")

    # Background child output + pane resize during Recorded inspection are queued
    m.feedLiveOutput("after-hcr\r\n")
    m.resizePane(120, 40)
    ck m.livePendingBytes == "after-hcr\r\n"
    ck m.liveResizePending
    ck sentResizes.len == 0

    # Switch Recorded -> Live: drains pending output, re-syncs PTY size, keeps scrubberWrite
    let back = m.switchToLive()
    ck back.ok
    ck m.mode == tmdLive
    ck m.inputForwarded
    ck m.livePendingBytes.len == 0
    ck not m.liveResizePending
    ck m.liveScreen.cols == 120 and m.liveScreen.rows == 40
    ck sentResizes == @[(120, 40)]
    ck m.liveScreen.screenRowText(1).strip == "after-hcr"
    ck m.scrubberWrite == 1

    # Offline recording refuses Live mode cleanly
    let offline = newTerminalOutputModel(recEvents, hasLiveProcess = false)
    ck offline.mode == tmdRecorded
    let denied = offline.switchToLive()
    ck not denied.ok
    ck denied.reason == NoLiveProcessMessage

suite "Terminal Output Scrubber §9: Recorded PTY geometry & TIOCSWINSZ resize replay":

  test "multi-resize 120x40 -> 80x24 -> 140x45 restores exact geometry & cwkResize markers":
    var events: seq[TerminalOutputEvent] = @[]
    for i in 0 ..< 40:
      if i == 5:
        events.add mkEv("\e[31;101H@", uint64(10 * (i + 1)), i)
      elif i == 22:
        events.add mkEv("\e[1;1Hmid", uint64(10 * (i + 1)), i)
      elif i == 36:
        events.add mkEv("\e[31;101H*", uint64(10 * (i + 1)), i)
      else:
        events.add mkEv("\e[2;2H" & $i, uint64(10 * (i + 1)), i)
    let resizes = @[
      TerminalResizeEvent(eventIndex: 18, rrTicks: 185'u64, cols: 80, rows: 24),
      TerminalResizeEvent(eventIndex: 34, rrTicks: 345'u64, cols: 140, rows: 45),
    ]
    let m = newTerminalScreenModel(events, cols = 120, rows = 40,
                                   resizes = resizes, cellAttribution = true)
    # Scrubbing forward AND backward across snapshot boundaries restores exact (cols, rows)
    let s10 = m.screenAfter(10)
    ck s10.cols == 120 and s10.rows == 40
    ck s10.cellAt(30, 100).ch == int32('@')
    let s25 = m.screenAfter(25)
    ck s25.cols == 80 and s25.rows == 24
    let s38 = m.screenAfter(38)
    ck s38.cols == 140 and s38.rows == 45
    ck s38.cellAt(30, 100).ch == int32('*')
    # Scrub back before first resize
    let sBack = m.screenAfter(6)
    ck sBack.cols == 120 and sBack.rows == 40
    ck sBack.cellAt(30, 100).ch == int32('@')

    # Scrubber carries smResize marks
    var resizeMarks = 0
    for mk in m.marks:
      if mk.kind == smResize: inc resizeMarks
    ck resizeMarks == 2

    # Cell history for (100, 30) includes cwkResize boundary with outOfBounds flags
    let hist = m.cellHistoryAt(100, 30)
    let full = m.cellHistoryFullReplay(100, 30)
    ck hist == full
    var foundShrinkOob = false
    var foundExpandIn = false
    for h in hist:
      if h.kind == cwkResize and h.resizeDetail == "resize 120x40 -> 80x24" and h.outOfBounds:
        foundShrinkOob = true
      if h.kind == cwkResize and h.resizeDetail == "resize 80x24 -> 140x45" and not h.outOfBounds:
        foundExpandIn = true
    ck foundShrinkOob
    ck foundExpandIn

suite "Terminal Output Scrubber §5.4: Kitty APC & Sixel DCS graphics attribution":

  test "tracks placements across snapshots and attributes image clicks to ImageWidget":
    let kittyPlace = "\e[3;5H\e_Ga=T,f=32,i=4900,s=320,v=160,c=10,r=4;QUFBQQ==\e\\"
    let kittyDelete = "\e_Ga=d,d=i,i=4900\e\\"
    let sixelPlace = "\e[10;2H\eP9;0q\"1;1;40;32#0;2;100;0;0~~~~-~~~~\e\\"
    var events: seq[TerminalOutputEvent] = @[
      mkEv(kittyPlace, 100'u64, 0, path = "frame_image.nim", line = 119),
    ]
    for i in 1 ..< 20:
      events.add mkEv("\e[1;1Htick" & $i, uint64(100 + i * 10), i)
    events.add mkEv(kittyDelete, 400'u64, 20)
    events.add mkEv(sixelPlace, 500'u64, 21, path = "frame_image.nim", line = 116)

    let resolver: OriginResolverProc = proc(ev: TerminalOutputEvent; col, row,
                                            byteOffset, byteLen: int):
        Option[CellOriginLocation] =
      if ev.eventIndex in {0, 21}:
        return some(CellOriginLocation(
          file: "image_widget.nim", line: 77,
          procName: "ImageWidget.render",
          eventIndex: ev.eventIndex, rrTicks: ev.rrTicks,
        ))
      none(CellOriginLocation)

    let m = newTerminalScreenModel(events, 60, 20, cellAttribution = true,
                                   originResolver = resolver)
    # Placement at col 4..13, row 2..5 exists at write 0 and write 18 (across snapshot!)
    let g0 = m.graphicsAt(0, 6, 3)
    ck g0.len == 1 and g0[0].protocol == tgpKitty and g0[0].id == 4900'u32
    let g18 = m.graphicsAt(18, 6, 3)
    ck g18.len == 1 and g18[0].id == 4900'u32
    # Deleted at write 20, restored when scrubbing back to write 10
    ck m.graphicsAt(20, 6, 3).len == 0
    ck m.graphicsAt(10, 6, 3).len == 1
    # Sixel placement at write 21 covering col 1..5, row 9..10
    let g21 = m.graphicsAt(21, 2, 9)
    ck g21.len == 1 and g21[0].protocol == tgpSixel

    # CellHistoryVM attributes click on Kitty image cell back to ImageWidget.render
    let cellVm = createCellHistoryVM()
    cellVm.selectCell(6, 3, m)
    ck cellVm.entries.val.len == 1
    ck cellVm.entries.val[0].kind == cwkGraphics
    ck "KITTY a=T,f=32" in cellVm.entries.val[0].graphicsLabel
    ck cellVm.entries.val[0].attribution.hasOrigin
    ck cellVm.entries.val[0].attribution.originLocation.procName == "ImageWidget.render"

suite "Terminal Output position: the current tick derives from the debugger":
  # The pane's position is the store's debugger position, read through a
  # memo; the scrubber's landing is a reaction to that memo. A position the
  # pane holds itself (a materialized live history, which has no engine to
  # move) is the only local one, and the next MOVE of the debugger ends it.

  proc jumpCount(backend: MockBackendService): int =
    for c in backend.receivedCommands:
      if c.command == "ct/event-jump":
        inc result

  proc screenEvents(): seq[TerminalOutputEvent] =
    @[mkEv("\e[?1049h\e[1;1Ha", 10'u64, 0),
      mkEv("\e[1;1Hb", 20'u64, 1),
      mkEv("\e[1;1Hc", 30'u64, 2),
      mkEv("\e[?1049l", 40'u64, 3)]

  proc liveHistoryVm(store: ReplayDataStore): TerminalOutputVM =
    ## A pane over three captured live writes (ticks 1000, 1100, 1200).
    result = createTerminalOutputVM(store)
    result.captureLiveHistory = true
    for chunk in ["\e[?1049h\e[1;1Hone", "\e[1;1Htwo", "\e[1;1Hthree"]:
      result.feedLiveOutput(chunk)
      result.flushLiveHistoryChunk(force = true)
    result.materializeLiveHistory()

  test "the current tick is derived from the store, not a signal a host writes":
    ck (TerminalOutputVM().currentRRTicks is Memo[uint64])

  test "the shown write follows the debugger's tick":
    let backend = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(backend.toBackendService())
    let termVm = createTerminalOutputVM(store)
    termVm.setEvents(screenEvents())
    ck termVm.shownWrite.val == -1
    store.updateDebuggerPosition(20'u64)
    ck termVm.currentRRTicks.val == 20'u64
    ck termVm.shownWrite.val == 1
    store.updateDebuggerPosition(40'u64)
    ck termVm.shownWrite.val == 3
    termVm.dispose()

  test "a scrub lands once per move, and a change that is not a move lands nothing":
    let backend = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(backend.toBackendService())
    let termVm = createTerminalOutputVM(store)
    termVm.setEvents(screenEvents())
    backend.clearReceivedCommands()
    termVm.scrubTo(2)
    ck backend.jumpCount() == 1
    ck termVm.scrubInFlight
    # The pointer crosses write 1 while the move is in flight: it waits.
    termVm.scrubTo(1)
    ck backend.jumpCount() == 1
    # The debugger's location changes at the same tick: not a move.
    store.updateDebuggerPosition(0'u64, file = "elsewhere.nim", line = 3)
    ck backend.jumpCount() == 1
    ck termVm.scrubInFlight
    # The move lands: the waiting write is sent, once.
    store.updateDebuggerPosition(30'u64)
    ck backend.jumpCount() == 2
    store.updateDebuggerPosition(30'u64, file = "elsewhere.nim", line = 4)
    ck backend.jumpCount() == 2
    # Its own landing ends the drag's queue: nothing more is sent.
    store.updateDebuggerPosition(20'u64)
    ck backend.jumpCount() == 2
    ck termVm.shownWrite.val == 1
    termVm.dispose()

  test "a live-history position stays until the debugger moves":
    let backend = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(backend.toBackendService())
    let termVm = liveHistoryVm(store)
    ck termVm.events.val.len == 3
    termVm.jumpToEvent(1)
    ck termVm.currentRRTicks.val == 1100'u64
    # A debugger change that is not a move leaves the pane where it is.
    store.updateDebuggerPosition(0'u64, file = "elsewhere.nim", line = 3)
    ck termVm.currentRRTicks.val == 1100'u64
    # A move takes the pane back to the debugger, and coming back to the
    # earlier tick does not bring the held position back.
    store.updateDebuggerPosition(500'u64)
    ck termVm.currentRRTicks.val == 500'u64
    store.updateDebuggerPosition(0'u64)
    ck termVm.currentRRTicks.val == 0'u64
    termVm.dispose()

  test "nothing breaks when there is no store":
    let termVm = createTerminalOutputVM(nil)
    termVm.setEvents(screenEvents())
    ck termVm.currentRRTicks.val == 0'u64
    ck termVm.shownWrite.val == -1
    termVm.dispose()
    let liveVm = liveHistoryVm(nil)
    liveVm.jumpToEvent(2)
    ck liveVm.currentRRTicks.val == 1200'u64
    ck liveVm.shownWrite.val == 2
    liveVm.dispose()

suite "Terminal Output & Cell History IsoNim DOM Views (MockRenderer)":

  proc findAllByAttr(n: MockNode; attr, val: string): seq[MockNode] =
    if n.isNil: return
    if n.attributes.getOrDefault(attr, "") == val:
      result.add n
    for ch in n.children:
      result.add findAllByAttr(ch, attr, val)

  proc findAllByClass(n: MockNode; cls: string): seq[MockNode] =
    if n.isNil: return
    if cls in n.attributes.getOrDefault("class", "").splitWhitespace():
      result.add n
    for ch in n.children:
      result.add findAllByClass(ch, cls)

  proc collectText(n: MockNode): string =
    if n.isNil: return ""
    if n.kind == mnkText: return n.text
    for ch in n.children:
      result.add collectText(ch)

  test "renders 3-way Screen/Line/Raw switcher, Raw pills/Hex, Kitty overlay, and CellHistory panel":
    let backend = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(backend.toBackendService())
    let termVm = createTerminalOutputVM(store)
    let cellVm = createCellHistoryVM(store)
    let originVm = createOriginChainVM(store)

    let kittyPlace = "\e[3;5H\e_Ga=T,f=32,i=4900,s=320,v=160,c=10,r=4;QUFBQQ==\e\\"
    let oscOrigin = "\e]7770;ct-cell-origin;1;0;ct_drop_overlay_split_rect;src/frontend/tui/app/layout/drop_overlay_leaf.nim;46;0;100\e\\"
    let events = @[
      mkEv(oscOrigin & "\e[2;1H\e[38;2;255;120;64mX\e[0m", 100'u64, 0,
           path = "src/frontend/tui/host/terminal_driver.nim", line = 88, stdout = true),
      mkEv(kittyPlace, 200'u64, 1, path = "frame_image.nim", line = 119, stdout = true),
      mkEv("err-line\n", 300'u64, 2, path = "err.nim", line = 12, stdout = false),
    ]
    termVm.setEvents(events, 40, 12)
    termVm.onCellClick = proc(col, row: int) =
      cellVm.selectCell(col, row, termVm.screen, upToWrite = termVm.shownWrite.val)

    let r = MockRenderer()
    let termPanel = renderTerminalOutputPanel[MockRenderer, MockNode](r, termVm)
    var originClicks = 0
    let cellPanel = renderCellHistoryPanel[MockRenderer, MockNode](
      r, cellVm,
      onShowValueOrigin = proc(idx: int) =
        inc originClicks
        discard cellVm.showValueOriginForEntry(idx, originVm))
    # No cell picked yet: the panel says so for the stylesheet (data-empty).
    ck cellPanel.attributes.getOrDefault("data-empty", "") == "true"

    # Unified scrubber bar controls (zero top toolbar, zero emoji, bespoke SVG icons!)
    ck findAllByAttr(termPanel, "data-view", "screen").len == 1
    ck findAllByAttr(termPanel, "data-view", "lines").len == 1
    ck findAllByAttr(termPanel, "data-raw-toggle", "overlay").len == 1
    ck findAllByAttr(termPanel, "data-cell-picker", "toggle").len == 1
    ck findAllByAttr(termPanel, "data-scrubber-step", "-1").len == 1
    ck findAllByAttr(termPanel, "data-scrubber-step", "1").len == 1
    ck findAllByAttr(termPanel, "data-scrubber-live-snap", "true").len == 1
    ck findAllByAttr(termPanel, "data-icon", "cell-picker").len == 1
    ck "🎯" notin collectText(termPanel)

    # Dynamic PTY resize reflows paneCols x paneRows & propagates liveResizeSink
    var ptyResizes: seq[(int, int)] = @[]
    termVm.liveModel = newTerminalOutputModel(events, cols = 80, rows = 24, hasLiveProcess = true)
    termVm.liveModel.liveResizeSink = proc(c, r: int) = ptyResizes.add((c, r))
    termVm.hasLiveProcess.val = true
    discard termVm.switchToLive()
    termVm.resizePane(132, 38)
    ck termVm.paneCols.val == 132
    ck termVm.paneRows.val == 38
    ck ptyResizes.len >= 1 and ptyResizes[^1] == (132, 38)

    # Running clock in LIVE & rewinding clock when stepping backward into Replay
    termVm.setLiveElapsedMs(12_400'i64)
    ck formatScrubberClock(termVm.displayedClockMs()) == "00:12.4"
    ck termVm.scrubberCurrentSlot() == events.len
    let stepped = termVm.stepByteGroup(-1)
    ck stepped == events.len - 1
    ck termVm.paneMode.val == tmdRecorded
    ck termVm.displayedClockMs() < 12_400'i64

    # Stepping forward from the last write snaps back to LIVE
    let snapped = termVm.stepByteGroup(1)
    ck snapped == events.len
    ck termVm.paneMode.val == tmdLive

    # HCR event markers render cleanly on the scrubber track
    termVm.addHcrMarker(1, "ct_drop_overlay_split_rect", elapsedMs = 12_400'i64, fraction = 0.88)
    let hcrMarks = findAllByClass(termPanel, "ct-term-hcr-mark")
    ck hcrMarks.len == 1
    ck hcrMarks[0].attributes.getOrDefault("data-hcr-gen", "") == "1"
    ck hcrMarks[0].attributes.getOrDefault("data-hcr-symbol", "") == "ct_drop_overlay_split_rect"

    # Translucent scrubber over Raw byte-event ribbon
    discard termVm.switchToRecorded()
    termVm.toggleRawOverlay()
    ck termVm.rawOverlayOpen.val
    ck findAllByClass(termPanel, "raw-translucent").len == 1
    ck findAllByClass(termPanel, "is-open").len >= 1
    let ribbonPills = findAllByClass(termPanel, "terminal-raw-pill")
    ck ribbonPills.len >= 4
    termVm.toggleRawOverlay()
    ck not termVm.rawOverlayOpen.val

    # Screen view renders Kitty graphics overlay at write 1
    store.updateDebuggerPosition(200'u64)
    let overlays = findAllByClass(termPanel, "terminal-graphics-overlay")
    ck overlays.len == 1
    ck overlays[0].attributes.getOrDefault("data-graphics-protocol", "") == "kitty"

    # Clicking cell (0, 1) populates CellHistory panel with OSC 7770 drop_overlay_leaf.nim origin
    termVm.selectScreenCell(0, 1)
    ck "Event 0 · Cell (0, 1)" in collectText(cellPanel)
    let histRows = findAllByClass(cellPanel, "cell-history-entry")
    ck histRows.len >= 1
    ck cellPanel.attributes.getOrDefault("data-empty", "") == "false"
    ck "ct_drop_overlay_split_rect:46" in collectText(cellPanel)
    ck "drop_overlay_leaf.nim" in collectText(cellPanel)
    ck findAllByClass(cellPanel, "cell-history-kind-chip").len >= 1

    # Clicking Show value origin button fires origin chain refusal cleanly
    let originBtns = findAllByClass(cellPanel, "cell-history-origin-btn")
    ck originBtns.len >= 1
    originBtns[0].fireEvent("click")
    ck originClicks == 1

    # External jump pin (Cell History Level 2 origin whose rrTicks precedes flush)
    # preserves shownWrite on the materialized write across the landing tick.
    termVm.pinWriteFromExternalJump(1)
    ck termVm.shownWrite.val == 1
    store.updateDebuggerPosition(150'u64)
    ck termVm.shownWrite.val == 1
    store.updateDebuggerPosition(100'u64)
    ck termVm.shownWrite.val == 0

    # Full-pane Raw view fallback still works cleanly (pills & Hex/ASCII + stderr filter)
    termVm.setView(tvRaw)
    let pills = findAllByClass(termPanel, "terminal-raw-pill")
    ck pills.len >= 4
    ck findAllByAttr(termPanel, "data-raw-kind", "kitty").len == 1
    ck findAllByAttr(termPanel, "data-raw-kind", "sgr").len >= 1

    # Filter stderr only + Hex/ASCII toggle
    termVm.setRawFilter(rsfStderr)
    termVm.setRawHexMode(true)
    let hexRows = findAllByClass(termPanel, "terminal-raw-hex-row")
    ck hexRows.len == 1
    ck "err-line" in collectText(hexRows[0])

    # Clicking Live with no live process attached shows honest status message
    termVm.hasLiveProcess.val = false
    termVm.liveModel.hasLiveProcess = false
    discard termVm.switchToLive()
    ck NoLiveProcessMessage in collectText(termPanel)

  test "reassembles chunked Kitty f=100 PNGs in Live & Recorded modes and captures live history across HCR":
    let backend = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(backend.toBackendService())
    let termVm = createTerminalOutputVM(store)
    termVm.captureLiveHistory = true
    var ptyReplies: seq[string] = @[]
    termVm.liveModel = newTerminalOutputModel(@[], cols = 80, rows = 24, hasLiveProcess = true)
    termVm.liveModel.liveInputSink = proc(d: string) = ptyReplies.add d
    termVm.hasLiveProcess.val = true
    discard termVm.switchToLive()

    let r = MockRenderer()
    let termPanel = renderTerminalOutputPanel[MockRenderer, MockNode](r, termVm)

    # Kitty capability probe (`a=q`) + DA1 fence reply automatically over live PTY
    termVm.feedLiveOutput("\e_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\e\\\e[c")
    ck ptyReplies.len == 2
    ck ptyReplies[0] == "\e_Gi=31;OK\e\\"
    ck ptyReplies[1] == "\e[?62;4c"

    # Multi-chunk Kitty f=100 PNG (m=1 -> m=0) renders real <img> in Live mode!
    termVm.setLiveElapsedMs(1_000'i64)
    termVm.feedLiveOutput("\e[2;3H\e_Ga=T,f=100,i=4900,p=1,c=20,r=8,C=1,m=1,q=2;iVBORw0K\e\\")
    ck termVm.liveModel.liveScreen.kittyPending
    termVm.feedLiveOutput("\e_Gm=0,q=2;GgAAAANS\e\\")
    ck not termVm.liveModel.liveScreen.kittyPending
    ck termVm.liveModel.liveScreen.graphics.len == 1
    ck termVm.liveModel.liveScreen.graphics[0].imageDataUri == "data:image/png;base64,iVBORw0KGgAAAANS"
    let liveImgs = findAllByClass(termPanel, "terminal-graphics-img")
    ck liveImgs.len == 1
    ck liveImgs[0].attributes.getOrDefault("src", "") == "data:image/png;base64,iVBORw0KGgAAAANS"

    # Mark HCR event, then emit updated Kitty PNG frame
    termVm.setLiveElapsedMs(2_000'i64)
    termVm.addHcrMarker(1, "reproos_settings.views")
    termVm.setLiveElapsedMs(3_000'i64)
    termVm.feedLiveOutput("\e_Ga=d,d=i,i=4900,q=2\e\\\e[2;3H\e_Ga=T,f=100,i=4900,p=1,c=20,r=8,C=1,m=0,q=2;UPDATEDPNG==\e\\")
    ck termVm.liveModel.liveScreen.graphics[0].imageDataUri == "data:image/png;base64,UPDATEDPNG=="

    # Scrubbing backward across the HCR marker replays BEFORE-HCR vs AFTER-HCR Kitty PNG!
    let preHcrSlot = max(0, termVm.hcrMarkers.val[0].writeIndex - 1)
    termVm.scrubToSlot(preHcrSlot)
    ck termVm.paneMode.val == tmdRecorded
    let replayBeforeImgs = findAllByClass(termPanel, "terminal-graphics-img")
    ck replayBeforeImgs.len == 1
    ck replayBeforeImgs[0].attributes.getOrDefault("src", "") == "data:image/png;base64,iVBORw0KGgAAAANS"

    termVm.scrubToSlot(termVm.events.val.len - 1)
    let replayAfterImgs = findAllByClass(termPanel, "terminal-graphics-img")
    ck replayAfterImgs.len == 1
    ck replayAfterImgs[0].attributes.getOrDefault("src", "") == "data:image/png;base64,UPDATEDPNG=="

    # Translucent Raw background layer renders INSIDE the scrubber dock (not stacked above!)
    termVm.toggleRawOverlay()
    ck findAllByAttr(termPanel, "data-raw-kind", "kitty").len >= 1
    ck findAllByClass(termPanel, "ct-term-raw-bg-track").len == 1
    ck findAllByClass(termPanel, "ct-term-raw-ribbon-top").len == 0

  test "column-alignment grid pins every ASCII run & non-ASCII glyph to exact cell columns":
    let backend = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(backend.toBackendService())
    let termVm = createTerminalOutputVM(store)
    let row0 = "\e[1;1H\e[1m▶ Files\e[0m   │ Code           │ State"
    let row1 = "\e[2;1H  ▾ app   │ def main():    │ x = 1"
    let row2 = "\e[3;1H  ⏮ ⏴ ⏵   │   return 0     │ ok   "
    let row3 = "\e[4;1H  plain   │   pass         │ done "
    termVm.setEvents(@[mkEv(row0 & row1 & row2 & row3, 100'u64, 0)], cols = 38, rows = 4)
    store.updateDebuggerPosition(100'u64)
    termVm.setView(tvScreen)
    termVm.selectScreenCell(4, 1)

    let r = MockRenderer()
    let panel = renderTerminalOutputPanel[MockRenderer, MockNode](r, termVm)
    let rows = findAllByClass(panel, "terminal-screen-row")
    ck rows.len == 4

    # Verify every row's vertical `│` dividers sit at the EXACT same columns (10 and 27)
    # and every child span carries an explicit exact cell width CSS declaration!
    for rIdx in 0 ..< 4:
      var dividerCols: seq[int] = @[]
      var totalRowCells = 0
      for ch in rows[rIdx].children:
        let txt = collectText(ch)
        if txt == "│":
          dividerCols.add parseInt(ch.attributes.getOrDefault("data-col", "-1"))
        let wCss = ch.styles.getOrDefault("width", "")
        if "terminal-cell-glyph" in ch.attributes.getOrDefault("class", ""):
          let cw = parseInt(ch.attributes.getOrDefault("data-cell-width", "0"))
          ck cw >= 1
          totalRowCells += cw
        else:
          let cc = parseInt(ch.attributes.getOrDefault("data-cell-count", "0"))
          totalRowCells += cc
        ck "--ct-cell-w" in wCss
      ck dividerCols == @[10, 27]
      ck totalRowCells == 38

  test "fine 1-step stepping moves by exactly 1 write over a 50-write timeline (even with shared ticks)":
    let backend = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(backend.toBackendService())
    let termVm = createTerminalOutputVM(store)
    var evs: seq[TerminalOutputEvent] = @[]
    for i in 0 ..< 50:
      # Pair every two writes onto a shared tick to verify stepping never jumps across shared ticks!
      let ticks = uint64(100 + (i div 2) * 10)
      evs.add mkEv("\e[1;1Hstep-" & $i, ticks, i)
    termVm.setEvents(evs, cols = 40, rows = 6)
    store.updateDebuggerPosition(evs[^1].rrTicks)
    termVm.setView(tvScreen)
    ck termVm.shownWrite.val == 49
    let pctBefore = scrubberProgressPct(termVm)
    # Single click on `‹` moves by EXACTLY 1 write (49 -> 48), ~2% track delta!
    let stepped1 = termVm.stepByteGroup(-1)
    ck stepped1 == 48
    ck termVm.shownWrite.val == 48
    let pctAfter1 = scrubberProgressPct(termVm)
    ck pctBefore - pctAfter1 > 1.0 and pctBefore - pctAfter1 < 3.0
    # Landing the shared tick does NOT snap back to 49!
    store.updateDebuggerPosition(evs[48].rrTicks)
    ck termVm.shownWrite.val == 48
    # Another single click moves 48 -> 47, then forward 47 -> 48
    ck termVm.stepByteGroup(-1) == 47
    ck termVm.shownWrite.val == 47
    ck termVm.stepByteGroup(1) == 48
    ck termVm.shownWrite.val == 48

  test "3-scrubber precision timeline: Coarse + Precision zoomed vicinity + Zoom slider + Raw track":
    let backend = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(backend.toBackendService())
    let termVm = createTerminalOutputVM(store)
    var evs: seq[TerminalOutputEvent] = @[]
    for i in 0 ..< 60:
      evs.add mkEv("\e[1;1H\e[32mframe-" & $i, uint64(100 + i * 10), i)
    termVm.setEvents(evs, cols = 40, rows = 6)
    store.updateDebuggerPosition(evs[30].rrTicks)
    termVm.setView(tvScreen)

    let r = MockRenderer()
    let panel = renderTerminalOutputPanel[MockRenderer, MockNode](r, termVm)

    # All 3 scrubbers rendered (`coarse`, `precision`, `zoom`) with unambiguous time labels
    ck findAllByAttr(panel, "data-scrubber-role", "coarse").len == 1
    ck findAllByAttr(panel, "data-scrubber-role", "precision").len == 1
    ck findAllByAttr(panel, "data-scrubber-role", "zoom").len == 1
    let fineLbls = findAllByAttr(panel, "data-scrubber-label", "fine")
    let precLbls = findAllByAttr(panel, "data-scrubber-label", "precision")
    ck fineLbls.len == 1 and collectText(fineLbls[0]) == "Fine"
    ck precLbls.len == 1 and collectText(precLbls[0]) == "Precision"
    ck findAllByAttr(panel, "data-icon", "precision").len == 1
    ck findAllByAttr(panel, "data-icon", "zoom").len == 0

    # Default zoom (0.72) magnifies a tight window around write 30
    let wDefault = termVm.precisionWindowRange()
    ck wDefault.span < 20 and wDefault.span >= MinPrecisionWindowWrites
    ck wDefault.lo < 30 and wDefault.hi > 30

    # Slider 3 at 0.0 zooms out to full range (0..59)
    termVm.setPrecisionZoom(0.0)
    let wFull = termVm.precisionWindowRange()
    ck wFull.lo == 0 and wFull.hi == 59 and wFull.span == 59

    # Slider 3 at 1.0 zooms in to tightest 6-write precision window
    termVm.setPrecisionZoom(1.0)
    let wTight = termVm.precisionWindowRange()
    ck wTight.span == MinPrecisionWindowWrites
    ck wTight.lo <= 30 and wTight.hi >= 30

    # Scrubbing Precision Scrubber to 0.0 / 1.0 lands on exact window boundaries
    termVm.scrubPrecisionFrac(0.0)
    ck termVm.shownWrite.val == wTight.lo
    termVm.scrubPrecisionFrac(1.0)
    ck termVm.shownWrite.val >= wTight.lo + MinPrecisionWindowWrites

    # Raw mode replaces Scrubber 1 (Coarse) track background cleanly
    termVm.toggleRawOverlay()
    ck findAllByClass(panel, "ct-term-raw-bg-track").len == 1
    ck findAllByClass(panel, "ct-term-zoom-window").len == 1
    ck findAllByClass(panel, "ct-term-precision-tick").len == MinPrecisionWindowWrites + 1

  test "Kitty f=32 RGBA32 icons/scrubbers + materializeLiveHistory switches windowed view to tvScreen":
    var scr = newTermScreen(40, 10)
    # Transmit 1x1 red RGBA32 icon via a=t + place via a=p
    scr.feed("\e_Ga=t,f=32,s=1,v=1,i=4801,q=2,m=0;/wAA/w==\e\\\e[1;3H\e_Ga=p,i=4801,p=1,c=2,r=1,C=1,q=2\e\\")
    ck scr.graphics.len == 1
    ck scr.graphics[0].imageDataUri == "kitty-rgba:1x1;/wAA/w=="
    # Transmit+display multi-chunk f=32 scrubber strip via a=T
    scr.feed("\e[2;1H\e_Ga=T,f=32,s=2,v=1,i=4950,p=1,c=10,r=1,C=1,q=2,m=1;/wAA/w==\e\\\e_Gm=0,q=2;AP8A/w==\e\\")
    ck scr.graphics.len == 2
    ck scr.graphics[1].imageDataUri == "kitty-rgba:2x1;/wAA/w==AP8A/w=="

    let backend = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(backend.toBackendService())
    let termVm = createTerminalOutputVM(store)
    termVm.captureLiveHistory = true
    termVm.linesTotal.val = 1 # simulates windowed=true initial trace
    termVm.view.val = tvLines
    termVm.feedLiveOutput("\e[?1049h\e[1;1HLive TUI")
    termVm.materializeLiveHistory()
    ck termVm.screen.offered
    ck termVm.view.val == tvScreen

  test "Coarse drag stays 1:1 with pointer, glides precision window smoothly, and preserves monotonic replay clock":
    let backend = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(backend.toBackendService())
    let termVm = createTerminalOutputVM(store)
    var evs: seq[TerminalOutputEvent] = @[]
    for i in 0 ..< 53:
      evs.add mkEv("\e[1;1Hrow-" & $i, uint64(100 + i * 10), i)
    termVm.setEvents(evs, cols = 40, rows = 6)
    termVm.liveModel = newTerminalOutputModel(evs, cols = 40, rows = 6, hasLiveProcess = true)
    termVm.hasLiveProcess.val = true
    discard termVm.switchToLive()
    termVm.setLiveElapsedMs(59_100'i64)
    termVm.setPrecisionZoom(0.72)

    # Clicking at 94% on Coarse track enters Replay without snapping back to LIVE
    # (old bug: >= 0.93 snapped back to LIVE and oscillated when track resized!)
    let slot94 = termVm.coarseSlotForFrac(0.94)
    ck slot94 < evs.len
    termVm.scrubToSlot(slot94)
    ck termVm.paneMode.val == tmdRecorded
    let pct94 = scrubberProgressPct(termVm)
    ck abs(pct94 - 94.0) <= 2.5

    # Only far-right LIVE zone (>= 0.985) snaps back to LIVE, and resets scrub state cleanly
    ck termVm.coarseSlotForFrac(0.99) == evs.len
    termVm.scrubToSlot(evs.len)
    ck termVm.paneMode.val == tmdLive
    ck not termVm.scrubHeld
    ck not termVm.scrubInFlight
    ck termVm.scrubPreview.val == -1

    # Advancing liveElapsedMs after returning to LIVE does NOT make earlier Replay timestamps drift forward!
    termVm.setLiveElapsedMs(64_000'i64)
    termVm.scrubToSlot(52)
    let ts52 = termVm.displayedClockMs()
    termVm.scrubToSlot(50)
    let ts50 = termVm.displayedClockMs()
    ck ts50 < ts52

    # Dragging Coarse smoothly glides precisionAnchor (zero sawtooth jump on Fine thumb!)
    termVm.scrubToSlot(30, recenterPrecision = true)
    let p30 = termVm.precisionProgressPct()
    termVm.scrubToSlot(25, recenterPrecision = true)
    let p25 = termVm.precisionProgressPct()
    ck abs(p30 - p25) < 10.0

    # Dragging Fine keeps precisionWindowRange rock-steady under the pointer
    let winBefore = termVm.precisionWindowRange()
    termVm.scrubPrecisionFrac(0.0)
    let winAfterLo = termVm.precisionWindowRange()
    termVm.scrubPrecisionFrac(1.0)
    let winAfterHi = termVm.precisionWindowRange()
    ck winAfterLo == winBefore and winAfterHi == winBefore

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
