## Headless tests for FrameViewerVM.
##
## MOCK POLICY (workspace rule: every mock justified in the header). One
## stand-in, `FakeVisualReplayClient`: a `VisualReplayClient` whose requests
## are answered in-process instead of by a visual replay player, because the
## player needs a recorded graphics trace and a GPU, and because the tests
## must choose what each request answers, when, and whether it fails. It also
## records every request, which a real player would not report and which the
## tests assert ("the draw calls are asked for once"). By default an answer
## is an already-settled future. A request given a latency (`latencies`)
## answers on the C backend through a real `Deferred` settled by a timer on
## the nim-everywhere clock, driven by `FakeAsyncContext`, so the tests
## decide the order in which answers arrive. The JS backend's futures are
## promises whose callbacks run on a microtask a synchronous test cannot
## wait for, so there a request with a latency answers at the next drain,
## and the checks that need one answer to arrive after another are C-only,
## marked where they are. The ViewModel, its signals, its async values and
## its owner are the real ones.

import std/[json, options, strutils, tables, unittest]

import nim_everywhere/fake_time
from nim_everywhere/time import scheduleAt
import isonim/core/[clock, computation, owner, signals]
import isonim/services/deferred
import isonim/viewmodel
import backend/mock_backend
import store/replay_data_store
import vm_test_helpers
import viewmodels/frame_viewer_vm
import viewmodels/pixel_history_vm
import viewmodels/shader_debug_vm
import viewmodels/visual_replay_client

type
  FakeVisualReplayClient = ref object
    client: VisualReplayClient
    geidRequests: seq[uint64]
    frameRequests: seq[int]
    drawRequests: seq[int]
    drawCallRequests: int
    pixelHistoryRequests: seq[PixelHistoryPixel]
    shaderDebugRequests: seq[VisualReplayShaderDebugRequest]
    failFrames: bool
    clock: TestClock
      ## When set, every frame request advances it by `frameCostMs` before
      ## answering: the request "takes" that long on fake time.
    frameCostMs: float
    latencies: Table[string, int]
      ## Requests that answer after a latency, in milliseconds of fake time,
      ## by key: `geid:<g>`, `frame:<f>`, `draw:<d>`, `calls:<f>`, `info`
      ## (see the header for the JS backend).
    tagDrawCalls: bool
      ## When set, the draw calls of frame `f` are named `f<f>-<name>`, so a
      ## test can tell whose list is shown.
    failInfo: bool

proc spendFrameCost(fake: FakeVisualReplayClient) =
  if not fake.clock.isNil:
    fake.clock.advance(fake.frameCostMs)

proc answer[T](fake: FakeVisualReplayClient; key: string; value: T;
               failure = ""): VisualReplayFuture[T] =
  ## `value`, or the failure `failure` when it is not empty, answered after
  ## the latency the test gave `key` (at once when it gave none).
  when not defined(js):
    let ms = fake.latencies.getOrDefault(key, 0)
    if ms > 0:
      let d = newDeferred[T](key)
      discard scheduleAt(ms, proc() =
        if failure.len > 0: d.reject(failure)
        else: d.resolve(value))
      return d.future
  if failure.len > 0: newFailedFuture[T](failure)
  else: newCompletedFuture(value)

proc makeFakeClient(): FakeVisualReplayClient =
  result = FakeVisualReplayClient()
  let fake = result
  fake.client = VisualReplayClient(
    playerUrl: "http://player.test/",
    getInfoProc: proc(): VisualReplayFuture[VisualReplayInfo] =
      fake.answer("info",
        VisualReplayInfo(frameCount: 4, width: 320, height: 200),
        if fake.failInfo: "info failed" else: ""),
    getFrameByGeidProc: proc(geid: uint64): VisualReplayFuture[VisualReplayFrame] =
      fake.geidRequests.add(geid)
      fake.spendFrameCost()
      fake.answer("geid:" & $geid, VisualReplayFrame(
        imageSrc: "frame-geid-" & $geid,
        geid: some(geid),
        frame: some(2),
        width: 320,
        height: 200,
      ), if fake.failFrames: "player failed" else: ""),
    getFrameByFrameProc: proc(frame: int): VisualReplayFuture[VisualReplayFrame] =
      fake.frameRequests.add(frame)
      fake.spendFrameCost()
      fake.answer("frame:" & $frame, VisualReplayFrame(
        imageSrc: "frame-index-" & $frame,
        geid: some(uint64(100 + frame)),
        frame: some(frame),
        width: 320,
        height: 200,
      ), if fake.failFrames: "frame failed" else: ""),
    getFrameByDrawProc: proc(draw: int): VisualReplayFuture[VisualReplayFrame] =
      fake.drawRequests.add(draw)
      fake.spendFrameCost()
      fake.answer("draw:" & $draw, VisualReplayFrame(
        imageSrc: "frame-draw-" & $draw,
        geid: some(uint64(200 + draw)),
        frame: some(draw),
        width: 320,
        height: 200,
      ), if fake.failFrames: "draw failed" else: ""),
    getDrawCallsProc: proc(frame: int): VisualReplayFuture[seq[VisualReplayDrawCall]] =
      inc fake.drawCallRequests
      let tag = if fake.tagDrawCalls: "f" & $frame & "-" else: ""
      fake.answer("calls:" & $frame, @[
        VisualReplayDrawCall(index: 0, geid: 100'u64,
                             name: tag & "glClear", pipeline: "clear"),
        VisualReplayDrawCall(index: 1, geid: 101'u64,
                             name: tag & "glDrawElements", pipeline: "mesh"),
      ]),
    getPixelHistoryProc: proc(x, y, frame: int):
        VisualReplayFuture[seq[VisualReplayPixelHistoryEntry]] =
      fake.pixelHistoryRequests.add(PixelHistoryPixel(x: x, y: y, frame: frame))
      newCompletedFuture(@[
        VisualReplayPixelHistoryEntry(
          geid: 101'u64,
          drawCallIndex: 1,
          fragmentIndex: 0,
          primitiveId: 7,
          preColor: VisualReplayPixelColor(r: 0.0, g: 0.0, b: 0.0, a: 1.0),
          shaderOutput: VisualReplayPixelColor(r: 1.0, g: 0.0, b: 0.0, a: 1.0),
          postColor: VisualReplayPixelColor(r: 1.0, g: 0.0, b: 0.0, a: 1.0),
          passed: true,
          testStatus: VisualReplayPixelTestStatus(
            depth: "pass", stencil: "pass", blend: "applied", cull: "pass")),
        VisualReplayPixelHistoryEntry(
          geid: 102'u64,
          drawCallIndex: 2,
          fragmentIndex: 0,
          primitiveId: 8,
          preColor: VisualReplayPixelColor(r: 1.0, g: 0.0, b: 0.0, a: 1.0),
          shaderOutput: VisualReplayPixelColor(r: 0.0, g: 1.0, b: 0.0, a: 1.0),
          postColor: VisualReplayPixelColor(r: 1.0, g: 0.0, b: 0.0, a: 1.0),
          passed: false,
          failureReason: "depth_failed",
          testStatus: VisualReplayPixelTestStatus(
            depth: "failed", stencil: "pass", blend: "unchanged", cull: "pass")),
      ]),
    getShaderDebugProc: proc(request: VisualReplayShaderDebugRequest):
        VisualReplayFuture[VisualReplayShaderDebugInfo] =
      fake.shaderDebugRequests.add(request)
      newCompletedFuture(VisualReplayShaderDebugInfo(
        shaderStage: "fragment",
        entryPoint: "main",
        source: "",
        sourceLines: @[
          "#version 450",
          "layout(location = 0) in vec2 v_uv;",
          "layout(location = 0) out vec4 out_color;",
          "void main() {",
          "  vec4 base = vec4(v_uv, 0.25, 1.0);",
          "  out_color = base;",
          "}",
        ],
        steps: @[
          VisualReplayShaderStep(
            stepIndex: 0,
            instruction: "OpLoad %v_uv",
            sourceLine: 2,
            variables: @[
              VisualReplayShaderValue(
                name: "v_uv", valueType: "vec2", value: "[0.25, 0.25]"),
            ],
            registers: @[
              VisualReplayShaderValue(
                name: "%12", valueType: "ptr", value: "input.v_uv"),
            ]),
          VisualReplayShaderStep(
            stepIndex: 1,
            instruction: "OpCompositeConstruct %base",
            sourceLine: 5,
            variables: @[
              VisualReplayShaderValue(
                name: "base", valueType: "vec4", value: "[0.25, 0.25, 0.25, 1.00]"),
            ],
            registers: @[
              VisualReplayShaderValue(
                name: "%18", valueType: "vec4", value: "base"),
            ]),
          VisualReplayShaderStep(
            stepIndex: 2,
            instruction: "OpStore %out_color",
            sourceLine: 6,
            variables: @[
              VisualReplayShaderValue(
                name: "out_color", valueType: "vec4", value: "[0.25, 0.25, 0.25, 1.00]"),
            ],
            registers: @[
              VisualReplayShaderValue(
                name: "%out", valueType: "vec4", value: "rgba"),
            ]),
        ])),
  )

suite "VisualReplayClient URL construction":
  test "constructs player endpoint URLs":
    check infoUrl("http://localhost:9000/") == "http://localhost:9000/info"
    check frameByGeidUrl("http://localhost:9000/", 42'u64) ==
      "http://localhost:9000/frame?geid=42"
    check frameByFrameUrl("http://localhost:9000/", 3) ==
      "http://localhost:9000/frame?frame=3"
    check frameByDrawUrl("http://localhost:9000/", 7) ==
      "http://localhost:9000/frame?draw=7"
    check drawCallsUrl("http://localhost:9000/", 4) ==
      "http://localhost:9000/draw-calls?frame=4"
    check pixelHistoryUrl("http://localhost:9000/", 12, 34, 2) ==
      "http://localhost:9000/pixel-history?x=12&y=34&frame=2"
    check shaderDebugUrl("http://localhost:9000/") ==
      "http://localhost:9000/shader-debug"

suite "FrameViewerVM frame loading":
  test "fetches frame for GEID and updates draw calls":
    let fake = makeFakeClient()
    let vm = createFrameViewerVM(fake.client)

    vm.loadFrameForGeid(42'u64)
    drain()
    drain()

    check fake.geidRequests == @[42'u64]
    check vm.currentGeid.val == some(42'u64)
    check vm.currentFrame.val == 2
    check vm.frameImageSrc.val == "frame-geid-42"
    check vm.loading.val == false
    check vm.error.val == ""
    check fake.drawCallRequests == 1
    check vm.drawCalls.val.len == 2

    vm.dispose()

  test "test_geid_change_fetches_new_frame":
    createRoot proc(dispose: proc()) =
      let fake = makeFakeClient()
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createFrameViewerVM(fake.client, store)
      vm.frameImageSrc.val = "stale-frame"

      store.updateCurrentGeid(some(77'u64))

      check fake.geidRequests == @[77'u64]
      check vm.loading.val
      check vm.frameImageSrc.val == ""
      check vm.currentGeid.val == some(77'u64)

      drain()
      drain()

      check vm.loading.val == false
      check vm.frameImageSrc.val == "frame-geid-77"
      check vm.currentFrame.val == 2
      check vm.error.val == ""

      store.updateCurrentGeid(some(88'u64))
      check fake.geidRequests == @[77'u64, 88'u64]
      check vm.loading.val
      check vm.frameImageSrc.val == ""

      drain()
      check vm.frameImageSrc.val == "frame-geid-88"
      check vm.loading.val == false

      dispose()

  test "switches by frame index and clears GEID before response":
    let fake = makeFakeClient()
    let vm = createFrameViewerVM(fake.client)

    vm.loadFrameForGeid(42'u64)
    drain()
    vm.loadFrameByIndex(3)
    drain()
    drain()

    check fake.frameRequests == @[3]
    check vm.currentFrame.val == 3
    check vm.currentGeid.val == some(103'u64)
    check vm.frameImageSrc.val == "frame-index-3"
    check vm.loading.val == false

    vm.dispose()

  test "draw-call scrubber fetches draw frame and routes GEID seek":
    createRoot proc(dispose: proc()) =
      let fake = makeFakeClient()
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createFrameViewerVM(fake.client, store)

      vm.loadDrawCalls()
      drain()
      vm.scrubToDrawCall(1)
      drain()
      drain()

      check fake.drawRequests == @[1]
      check vm.selectedDrawCall.val == some(1)
      check vm.frameImageSrc.val == "frame-draw-1"
      check vm.currentGeid.val == some(201'u64)
      check mock.receivedCommands.len == 1
      check mock.receivedCommands[0].command == SeekToGeidCommand
      check mock.receivedCommands[0].args["geid"].getBiggestInt == 101

      dispose()

  test "handles player errors and clears stale frame data":
    let fake = makeFakeClient()
    let vm = createFrameViewerVM(fake.client)

    vm.loadFrameByIndex(1)
    drain()
    check vm.frameImageSrc.val == "frame-index-1"

    fake.failFrames = true
    vm.loadFrameByIndex(2)
    drain()

    check vm.loading.val == false
    check vm.error.val == "frame failed"
    check vm.frameImageSrc.val == ""
    check vm.drawCalls.val.len == 0
    check vm.selectedDrawCall.val.isNone

    vm.dispose()

suite "FrameViewerVM selection":
  test "maps rendered pixel coordinates into image pixel coordinates":
    let fake = makeFakeClient()
    let vm = createFrameViewerVM(fake.client)
    vm.frameWidth.val = 320
    vm.frameHeight.val = 200

    vm.selectPixelFromRenderedPoint(80.0, 50.0, 160.0, 100.0)

    check vm.selectedPixel.val.isSome
    check vm.selectedPixel.val.get.x == 160
    check vm.selectedPixel.val.get.y == 100

    vm.selectPixelFromRenderedPoint(0.0, 0.0, 0.0, 100.0)
    check vm.selectedPixel.val.isNone

    vm.dispose()

  test "pixel click maps image coordinates and loads PixelHistoryVM":
    let fake = makeFakeClient()
    let frameVm = createFrameViewerVM(fake.client)
    let pixelVm = createPixelHistoryVM(fake.client)
    frameVm.frameWidth.val = 320
    frameVm.frameHeight.val = 200
    frameVm.currentFrame.val = 3
    frameVm.onPixelSelected =
      proc(x, y, frame: int; geid: Option[uint64]) =
        pixelVm.loadPixelHistory(x, y, frame)

    frameVm.selectPixelFromRenderedPoint(40.0, 25.0, 160.0, 100.0)
    drain()

    check frameVm.selectedPixel.val.isSome
    check frameVm.selectedPixel.val.get.x == 80
    check frameVm.selectedPixel.val.get.y == 50
    check fake.pixelHistoryRequests == @[
      PixelHistoryPixel(x: 80, y: 50, frame: 3)]
    check pixelVm.entries.val.len == 2

    pixelVm.dispose()
    frameVm.dispose()

  test "selected pixel and pixel history entry drive shader debug context":
    let fake = makeFakeClient()
    let frameVm = createFrameViewerVM(fake.client)
    let pixelVm = createPixelHistoryVM(fake.client)
    let shaderVm = createShaderDebugVM(fake.client)
    frameVm.frameWidth.val = 320
    frameVm.frameHeight.val = 200
    frameVm.currentFrame.val = 3
    frameVm.currentGeid.val = some(246'u64)
    frameVm.onPixelSelected =
      proc(x, y, frame: int; geid: Option[uint64]) =
        pixelVm.loadPixelHistory(x, y, frame)
        shaderVm.loadFromPixel(x, y, frame, geid)
    pixelVm.onEntrySelected =
      proc(entry: VisualReplayPixelHistoryEntry) =
        let pixel = pixelVm.selectedPixel.val.get
        shaderVm.loadFromPixelHistoryEntry(pixel.x, pixel.y, pixel.frame, entry)

    frameVm.selectPixelFromRenderedPoint(40.0, 25.0, 160.0, 100.0)
    drain()

    check fake.shaderDebugRequests.len == 1
    check fake.shaderDebugRequests[0].x == 80
    check fake.shaderDebugRequests[0].y == 50
    check fake.shaderDebugRequests[0].frame == some(3)
    check fake.shaderDebugRequests[0].geid == some(246'u64)
    check fake.shaderDebugRequests[0].drawCallIndex.isNone

    pixelVm.selectEntry(1)
    drain()

    check fake.shaderDebugRequests.len == 2
    check fake.shaderDebugRequests[1].x == 80
    check fake.shaderDebugRequests[1].y == 50
    check fake.shaderDebugRequests[1].frame == some(3)
    check fake.shaderDebugRequests[1].geid == some(102'u64)
    check fake.shaderDebugRequests[1].drawCallIndex == some(2)
    check fake.shaderDebugRequests[1].primitiveId == some(8)

    shaderVm.dispose()
    pixelVm.dispose()
    frameVm.dispose()

  test "selects and clears draw calls by index":
    let fake = makeFakeClient()
    let vm = createFrameViewerVM(fake.client)

    vm.loadDrawCalls()
    drain()
    vm.selectDrawCall(1)
    check vm.selectedDrawCall.val == some(1)

    vm.selectDrawCall(99)
    check vm.selectedDrawCall.val.isNone

    vm.dispose()

suite "PixelHistoryVM":
  test "parses real ct_gfx_player pixel history entries":
    let payload = parseJson("""
      [
        {
          "drawCallIndex": 4,
          "geid": 15990,
          "preColor": [0, 0, 0, 255],
          "postColor": [32, 86, 221, 255],
          "passed": true
        }
      ]
    """)

    let entry = pixelHistoryEntryFromJson(payload[0])

    check entry.drawCallIndex == 4
    check entry.geid == 15990'u64
    check entry.preColor.a == 1.0
    check entry.postColor.r > 0.12
    check entry.postColor.r < 0.13
    check entry.postColor.g > 0.33
    check entry.postColor.g < 0.34
    check entry.postColor.b > 0.86
    check entry.postColor.b < 0.87
    check entry.passed
    check entry.testStatus.depth == "pass"

  test "test_pixel_history_vm_loads_entries":
    let fake = makeFakeClient()
    let vm = createPixelHistoryVM(fake.client)

    vm.loadPixelHistory(12, 34, 1)
    drain()

    check fake.pixelHistoryRequests == @[PixelHistoryPixel(x: 12, y: 34, frame: 1)]
    check vm.entries.val.len == 2
    check vm.selectedPixel.val == some(PixelHistoryPixel(x: 12, y: 34, frame: 1))
    check vm.loading.val == false
    check vm.error.val == ""
    check vm.entries.val[0].postColor.r == 1.0
    check vm.entries.val[0].drawCallIndex == 1
    check vm.entries.val[0].geid == 101'u64
    check vm.entries.val[0].testStatus.depth == "pass"
    check vm.entries.val[0].testStatus.blend == "applied"
    check vm.entries.val[1].shaderOutput.g == 1.0
    check vm.entries.val[1].drawCallIndex == 2
    check vm.entries.val[1].geid == 102'u64
    check vm.entries.val[1].testStatus.depth == "failed"
    check vm.entries.val[1].testStatus.cull == "pass"

    vm.dispose()

  test "clicking a pixel history entry routes a GEID seek":
    createRoot proc(dispose: proc()) =
      let fake = makeFakeClient()
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createPixelHistoryVM(fake.client, store)

      vm.loadPixelHistory(10, 20, 0)
      drain()
      vm.selectEntry(1)

      check vm.selectedEntry.val == some(1)
      check mock.receivedCommands.len == 1
      check mock.receivedCommands[0].command == SeekToGeidCommand
      check mock.receivedCommands[0].args["geid"].getBiggestInt == 102

      dispose()

  # M6: explicit source-jump entry-point tests.  The whole-row click path
  # exercised by ``selectEntry`` above is the user-facing affordance, but the
  # public ``jumpToSourceForEntry`` proc is the contract any future
  # alternative trigger (icon button, context menu, keyboard shortcut)
  # should call.  These tests pin the input → backend-command shape and the
  # defensive edge cases the spec leaves underspecified.
  test "jumpToSourceForEntry dispatches ct/seek-to-geid for the entry's GEID":
    createRoot proc(dispose: proc()) =
      let fake = makeFakeClient()
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createPixelHistoryVM(fake.client, store)

      vm.loadPixelHistory(10, 20, 0)
      drain()
      let dispatched = vm.jumpToSourceForEntry(0)

      check dispatched
      # The whole-row click handler is NOT triggered here — we only
      # exercise ``jumpToSourceForEntry`` — so ``selectedEntry`` stays
      # at its initial ``none`` and the seek command is the only call
      # routed through the store.
      check vm.selectedEntry.val.isNone
      check mock.receivedCommands.len == 1
      check mock.receivedCommands[0].command == SeekToGeidCommand
      check mock.receivedCommands[0].args["geid"].getBiggestInt == 101

      dispose()

  test "jumpToSourceForEntry is a no-op for out-of-range indices":
    createRoot proc(dispose: proc()) =
      let fake = makeFakeClient()
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createPixelHistoryVM(fake.client, store)

      vm.loadPixelHistory(10, 20, 0)
      drain()

      check not vm.jumpToSourceForEntry(-1)
      check not vm.jumpToSourceForEntry(999)
      check mock.receivedCommands.len == 0

      dispose()

  test "jumpToSourceForEntry skips entries with no source mapping (geid == 0)":
    createRoot proc(dispose: proc()) =
      let fake = makeFakeClient()
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createPixelHistoryVM(fake.client, store)

      # Inject a synthetic entry whose GEID is 0 — this models a draw
      # call that the backend could not resolve to a source location
      # (e.g. a generated shader-compile step that has no user-facing
      # line).  The spec leaves the UX undefined; the defensive choice
      # is a silent no-op rather than misleading the editor.
      vm.entries.val = @[
        VisualReplayPixelHistoryEntry(
          geid: 0'u64,
          drawCallIndex: 7,
          passed: true,
          testStatus: VisualReplayPixelTestStatus(
            depth: "pass", stencil: "pass", blend: "applied", cull: "pass"))]

      check not vm.jumpToSourceForEntry(0)
      check mock.receivedCommands.len == 0

      dispose()

  test "jumpToSourceForEntry is a no-op when no replay store is wired":
    # When the PixelHistoryVM is constructed without a ReplayDataStore
    # (e.g. early bootstrap or unit tests that don't need backend
    # plumbing), the source-jump path must remain inert — there is no
    # transport to dispatch ``ct/seek-to-geid`` on — but it must still
    # be safe to call from view code.
    let fake = makeFakeClient()
    let vm = createPixelHistoryVM(fake.client)

    vm.loadPixelHistory(10, 20, 0)
    drain()

    check not vm.jumpToSourceForEntry(0)

    vm.dispose()

suite "ShaderDebugVM":
  test "parses real ct_gfx_player shader debug response":
    let payload = parseJson("""
      {
        "drawCallIndex": 236,
        "geid": 16810,
        "vertexShaderSource": "#version 300 es\nvoid main() {}\n",
        "fragmentShaderSource": "#version 300 es\nprecision mediump float;\nout vec4 fragColor;\nvoid main() {\n  fragColor = vec4(1.0);\n}\n",
        "outputColor": [184, 126, 69, 255]
      }
    """)

    let info = shaderDebugInfoFromJson(payload)

    check info.shaderStage == "fragment"
    check info.entryPoint == "main"
    check info.source.contains("fragColor")
    check info.sourceLines.len > 0
    check info.steps.len == 0

  test "test_shader_debug_vm_steps_interpreter_trace":
    let fake = makeFakeClient()
    let vm = createShaderDebugVM(fake.client)

    vm.loadFromPixel(12, 34, 1, some(210'u64))
    drain()

    check fake.shaderDebugRequests.len == 1
    check fake.shaderDebugRequests[0].x == 12
    check fake.shaderDebugRequests[0].y == 34
    check fake.shaderDebugRequests[0].frame == some(1)
    check fake.shaderDebugRequests[0].geid == some(210'u64)
    check vm.debugInfo.val.isSome
    check vm.debugInfo.val.get.steps.len == 3
    check vm.currentStepIndex.val == 0
    check vm.currentSourceLine() == 2
    check vm.currentStep().get.variables[0].name == "v_uv"
    check vm.currentStep().get.registers[0].value == "input.v_uv"
    check vm.currentStep().get.instruction == "OpLoad %v_uv"

    vm.stepForward()
    check vm.currentStepIndex.val == 1
    check vm.currentSourceLine() == 5
    check vm.currentStep().get.variables[0].name == "base"
    check vm.currentStep().get.registers[0].name == "%18"

    vm.stepForward()
    check vm.currentStepIndex.val == 2
    check vm.currentSourceLine() == 6
    check vm.currentStep().get.variables[0].name == "out_color"
    check vm.currentStep().get.registers[0].value == "rgba"

    vm.stepBackward()
    check vm.currentStepIndex.val == 1
    check vm.currentStep().get.instruction == "OpCompositeConstruct %base"

    vm.dispose()

suite "FrameViewerVM loads only what the pane shows":

  test "draw calls are asked for once per frame, by frame":
    let fake = makeFakeClient()
    let vm = createFrameViewerVM(fake.client)
    vm.loadFrameByIndex(1)
    drain()
    drain()
    check fake.drawCallRequests == 1
    # The same frame again: its draw calls are held.
    vm.loadFrameByIndex(1)
    drain()
    drain()
    check fake.drawCallRequests == 1
    vm.loadFrameByIndex(2)
    drain()
    drain()
    check fake.drawCallRequests == 2
    vm.dispose()

  test "frame loads coalesce: one in flight, the latest target next":
    let fake = makeFakeClient()
    let vm = createFrameViewerVM(fake.client)
    # A burst of playback ticks / scrub events before any answer lands.
    vm.loadFrameByIndex(1)
    vm.loadFrameByIndex(2)
    vm.loadFrameByIndex(3)
    check fake.frameRequests == @[1]
    check vm.currentFrame.val == 3
    drain()
    drain()
    # Frame 1 landed; the latest target (3) was asked for, frame 2 never.
    check fake.frameRequests == @[1, 3]
    drain()
    drain()
    check vm.currentFrame.val == 3
    vm.dispose()

suite "FrameViewerVM fetch latency":

  test "a frame fetch is timed on the clock the ViewModel is given":
    # Fake time: each request advances the clock by the cost the test sets,
    # so the median is exact. Time that passes between loads, when no
    # request is out, must not count.
    let clock = newTestClock(1_000.0)
    let fake = makeFakeClient()
    fake.clock = clock
    let vm = createFrameViewerVM(fake.client, clock = clock)
    check vm.medianFetchMs.val == -1

    fake.frameCostMs = 40
    vm.loadFrameForGeid(42'u64)
    drain()
    drain()
    check vm.medianFetchMs.val == 40

    clock.advance(500)
    fake.frameCostMs = 10
    vm.loadFrameByIndex(1)
    drain()
    drain()
    check vm.medianFetchMs.val == 25

    clock.advance(500)
    fake.frameCostMs = 30
    vm.loadFrameForDraw(3)
    drain()
    drain()
    check vm.medianFetchMs.val == 30

    # A failed answer is timed too: a slow error still counts.
    fake.failFrames = true
    fake.frameCostMs = 100
    vm.loadFrameForGeid(43'u64)
    drain()
    drain()
    check vm.error.val == "player failed"
    check vm.medianFetchMs.val == 35
    vm.dispose()

proc step(ctx: FakeAsyncContext; ms: int) =
  ## Advance fake time one millisecond at a time, delivering the answers
  ## that became due and the callbacks they queued.
  for _ in 0 ..< ms:
    ctx.advance(1)
    ctx.runPending()
    drain()
    ctx.runPending()

proc drawCallNames(vm: FrameViewerVM): seq[string] =
  for call in vm.drawCalls.val:
    result.add call.name

suite "FrameViewerVM loads: loading, answer, failure, replaced, disposed":

  test "a first frame is loading until its answer arrives, then shown":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    fake.latencies["geid:7"] = 20
    let vm = createFrameViewerVM(fake.client)
    check not vm.loading.val
    vm.loadFrameForGeid(7'u64)
    check vm.loading.val
    check vm.frameImageSrc.val == ""
    check vm.error.val == ""
    when not defined(js):
      ctx.step(10)
      check vm.loading.val
      check vm.frameImageSrc.val == ""
    ctx.step(20)
    check not vm.loading.val
    check vm.frameImageSrc.val == "frame-geid-7"
    check vm.currentGeid.val == some(7'u64)
    check vm.currentFrame.val == 2
    check vm.error.val == ""
    ctx.step(1)
    check fake.drawCallRequests == 1
    check vm.drawCalls.val.len == 2
    vm.dispose()

  test "a later frame keeps the shown one until its answer arrives":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    fake.latencies["frame:2"] = 20
    let vm = createFrameViewerVM(fake.client)
    vm.loadFrameByIndex(1)
    ctx.step(1)
    check vm.frameImageSrc.val == "frame-index-1"
    vm.loadFrameByIndex(2)
    check vm.currentFrame.val == 2
    check vm.frameImageSrc.val == "frame-index-1"
    check not vm.loading.val
    ctx.step(25)
    check vm.frameImageSrc.val == "frame-index-2"
    check not vm.loading.val
    vm.dispose()

  test "a failure shows as the error, and a new request recovers":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    let vm = createFrameViewerVM(fake.client)
    vm.loadFrameForGeid(4'u64)
    ctx.step(2)
    check vm.frameImageSrc.val == "frame-geid-4"
    check vm.drawCalls.val.len == 2
    vm.selectDrawCall(1)
    fake.failFrames = true
    vm.loadFrameForGeid(5'u64)
    ctx.step(2)
    check not vm.loading.val
    check vm.error.val == "player failed"
    check vm.frameImageSrc.val == ""
    check vm.drawCalls.val.len == 0
    check vm.selectedDrawCall.val.isNone
    # Asking the failed frame again asks the player again.
    fake.failFrames = false
    vm.loadFrameForGeid(5'u64)
    check fake.geidRequests == @[4'u64, 5'u64, 5'u64]
    check vm.loading.val
    check vm.error.val == ""
    ctx.step(2)
    check vm.frameImageSrc.val == "frame-geid-5"
    check vm.error.val == ""
    vm.dispose()

  test "a draw-call failure shows as the error until the list is asked again":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    let vm = createFrameViewerVM(fake.client)
    let calls = fake.client.getDrawCallsProc
    fake.client.getDrawCallsProc =
      proc(frame: int): VisualReplayFuture[seq[VisualReplayDrawCall]] =
        if frame == 1:
          inc fake.drawCallRequests
          return newFailedFuture[seq[VisualReplayDrawCall]]("no draw calls")
        calls(frame)
    vm.loadFrameByIndex(1)
    ctx.step(2)
    check vm.frameImageSrc.val == "frame-index-1"
    check vm.error.val == "no draw calls"
    check vm.drawCalls.val.len == 0
    vm.loadFrameByIndex(2)
    ctx.step(2)
    check vm.error.val == ""
    check vm.drawCalls.val.len == 2
    vm.dispose()

  test "the frame shown, asked for again, is fetched again and shown":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    let vm = createFrameViewerVM(fake.client)
    vm.loadFrameForGeid(4'u64)
    ctx.step(2)
    vm.loadFrameForGeid(4'u64)
    check vm.loading.val
    ctx.step(2)
    check fake.geidRequests == @[4'u64, 4'u64]
    check vm.frameImageSrc.val == "frame-geid-4"
    check not vm.loading.val
    # By number: the frame stays shown meanwhile, and keeps its GEID.
    vm.loadFrameByIndex(1)
    ctx.step(2)
    vm.loadFrameByIndex(1)
    check vm.frameImageSrc.val == "frame-index-1"
    ctx.step(2)
    check fake.frameRequests == @[1, 1]
    check vm.currentGeid.val == some(101'u64)
    vm.dispose()

  test "a live preview of the same frame shows what the player redrew":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    var served = 0
    fake.client.getFrameByFrameProc =
      proc(frame: int): VisualReplayFuture[VisualReplayFrame] =
        inc served
        newCompletedFuture(VisualReplayFrame(
          imageSrc: "live-" & $served, frame: some(frame),
          width: 320, height: 200))
    let vm = createFrameViewerVM(fake.client)
    vm.loadLivePreviewFrame(3)
    ctx.step(2)
    check vm.frameImageSrc.val == "live-1"
    vm.loadLivePreviewFrame(3)
    check vm.frameImageSrc.val == "live-1"
    ctx.step(2)
    check vm.frameImageSrc.val == "live-2"
    vm.dispose()

  test "a live preview left behind is not shown while another frame waits":
    createRoot proc(endRoot: proc()) =
      let ctx = newFakeAsyncContext()
      ctx.install()
      defer: ctx.uninstall()
      let fake = makeFakeClient()
      let vm = createFrameViewerVM(fake.client)
      var live = true
      var shown: seq[string]
      createEffect proc() = shown.add vm.frameImageSrc.val
      vm.loadLivePreviewFrame(3, proc(): bool = live)
      # The user leaves the LIVE edge before the answer.
      live = false
      vm.loadFrameByIndex(1)
      ctx.step(3)
      check fake.frameRequests == @[3, 1]
      check vm.frameImageSrc.val == "frame-index-1"
      check "frame-index-3" notin shown
      vm.dispose()
      endRoot()

  test "a frame by number replaces a load by GEID at once":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    fake.latencies["geid:7"] = 500
    let vm = createFrameViewerVM(fake.client)
    vm.loadFrameForGeid(7'u64)
    vm.loadFrameByIndex(2)
    check fake.frameRequests == @[2]
    ctx.step(2)
    check vm.frameImageSrc.val == "frame-index-2"
    vm.dispose()

  test "a frame fetched again at a new size moves the debugger no more":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    fake.client.getFrameByDrawProc =
      proc(draw: int): VisualReplayFuture[VisualReplayFrame] =
        fake.drawRequests.add(draw)
        newCompletedFuture(VisualReplayFrame(
          imageSrc: "small", geid: some(201'u64), frame: some(1),
          width: 160, height: 100, sourceWidth: 320, sourceHeight: 200))
    let mock = newMockBackendService(autoRespond = true)
    let vm = createFrameViewerVM(fake.client,
                                 createReplayDataStore(mock.toBackendService()))
    vm.loadFrameForDraw(1, seekSource = true)
    ctx.step(2)
    vm.setFrameSize(320, 200)
    ctx.step(2)
    check fake.drawRequests == @[1, 1]
    var seeks = 0
    for command in mock.receivedCommands:
      if command.command == SeekToGeidCommand: inc seeks
    check seeks == 1
    vm.dispose()

  test "a draw-call failure goes with the next frame asked for":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    fake.client.getDrawCallsProc =
      proc(frame: int): VisualReplayFuture[seq[VisualReplayDrawCall]] =
        newFailedFuture[seq[VisualReplayDrawCall]]("no draw calls")
    let vm = createFrameViewerVM(fake.client)
    vm.loadFrameByIndex(1)
    ctx.step(2)
    check vm.error.val == "no draw calls"
    # A live preview asks for no draw calls.
    vm.loadLivePreviewFrame(3)
    ctx.step(2)
    check vm.error.val == ""
    vm.dispose()

  test "an answer to a replaced frame request never lands":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    fake.latencies["geid:7"] = 50
    fake.latencies["geid:8"] = 10
    let vm = createFrameViewerVM(fake.client)
    vm.loadFrameForGeid(7'u64)
    ctx.step(5)
    vm.loadFrameForGeid(8'u64)
    check vm.currentGeid.val == some(8'u64)
    ctx.step(15)
    check vm.frameImageSrc.val == "frame-geid-8"
    # On C the replaced answer arrives here, after the newer one.
    ctx.step(60)
    check vm.frameImageSrc.val == "frame-geid-8"
    check vm.currentGeid.val == some(8'u64)
    check not vm.loading.val
    vm.dispose()

  when not defined(js):
    # C-only: the replaced list has to arrive after the newer one.
    test "the draw calls of a frame left before its list arrived never land":
      let ctx = newFakeAsyncContext()
      ctx.install()
      defer: ctx.uninstall()
      let fake = makeFakeClient()
      fake.tagDrawCalls = true
      fake.latencies["calls:1"] = 50
      fake.latencies["calls:2"] = 5
      let vm = createFrameViewerVM(fake.client)
      vm.loadFrameByIndex(1)
      ctx.step(2)
      check vm.frameImageSrc.val == "frame-index-1"
      vm.loadFrameByIndex(2)
      ctx.step(10)
      check vm.frameImageSrc.val == "frame-index-2"
      check vm.drawCallNames == @["f2-glClear", "f2-glDrawElements"]
      ctx.step(60)
      check vm.drawCallNames == @["f2-glClear", "f2-glDrawElements"]
      vm.dispose()

  test "an answer that arrives after dispose writes nothing":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    fake.latencies["geid:9"] = 20
    fake.latencies["info"] = 20
    let vm = createFrameViewerVM(fake.client)
    vm.loadFrameForGeid(9'u64)
    vm.loadInfo()
    vm.dispose()
    ctx.step(40)
    check vm.frameImageSrc.val == ""
    check vm.currentFrame.val == 0
    check vm.frameCount.val == 0
    check vm.medianFetchMs.val == -1
    check fake.drawCallRequests == 0

  test "a draw-call list that arrives after dispose writes nothing":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    fake.latencies["calls:0"] = 20
    let vm = createFrameViewerVM(fake.client)
    vm.loadDrawCalls()
    check fake.drawCallRequests == 1
    vm.dispose()
    ctx.step(40)
    check vm.drawCalls.val.len == 0

  test "a failure that arrives after dispose writes nothing":
    let ctx = newFakeAsyncContext()
    ctx.install()
    defer: ctx.uninstall()
    let fake = makeFakeClient()
    fake.failFrames = true
    fake.failInfo = true
    fake.latencies["frame:3"] = 20
    let vm = createFrameViewerVM(fake.client)
    vm.loadFrameByIndex(3)
    vm.loadInfo()
    vm.dispose()
    ctx.step(40)
    check vm.error.val == ""
