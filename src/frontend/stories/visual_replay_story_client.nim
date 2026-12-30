## The visual replay player behind the frame viewer, pixel history and shader
## debugger stories: a stand-in `VisualReplayClient` with canned answers, and
## the fixture the frame viewer story applies (`applyFrameViewer`).
##
## Plain Nim, compiled to JavaScript for StoryBook and the IsoNim Editor
## (`storybook_components.nim`) and natively for the tests, so a test drives
## the story's ViewModel through the same client the story uses.

import std/options

import isonim/core/async_compat

import ../viewmodel/viewmodels/[frame_viewer_vm, visual_replay_client]

const StoryFrameGeid* = 120'u64
  ## The event the frame viewer story opens at: the first frame's clear.

proc storyFrameSvg*(frame: int): string =
  let fill = if frame mod 2 == 0: "%232c7be5" else: "%23d9730d"
  let accent = if frame mod 2 == 0: "%23f4d35e" else: "%234ade80"
  "data:image/svg+xml;charset=utf-8," &
    "<svg xmlns='http://www.w3.org/2000/svg' width='320' height='180' viewBox='0 0 320 180'>" &
    "<rect width='320' height='180' fill='%230b1020'/>" &
    "<rect x='24' y='22' width='272' height='136' fill='" & fill & "'/>" &
    "<circle cx='" & $(92 + frame * 72) & "' cy='88' r='42' fill='" & accent & "'/>" &
    "<rect x='44' y='132' width='" & $(96 + frame * 48) & "' height='10' fill='%23ffffff' opacity='0.85'/>" &
    "</svg>"

proc storyDrawCalls*(): seq[VisualReplayDrawCall] =
  @[
    VisualReplayDrawCall(index: 0, geid: 120'u64,
                         name: "glClear", pipeline: "Framebuffer clear"),
    VisualReplayDrawCall(index: 1, geid: 180'u64,
                         name: "glDrawElements", pipeline: "Mesh pass"),
    VisualReplayDrawCall(index: 2, geid: 220'u64,
                         name: "glDrawArrays", pipeline: "Overlay pass"),
  ]

proc storyFuture[T](value: T): VisualReplayFuture[T] =
  ## An answer that is already there. On JavaScript it is marked settled, so
  ## `drainPlatformCallbacks` applies it at once instead of on a later
  ## microtask.
  newCompletedFuture(value)

proc createStoryFrameViewerClient*(): VisualReplayClient =
  ## The visual replay player the frame viewer, pixel history and shader
  ## debugger stories talk to: two frames of 320x180, three draw calls, and
  ## one pixel's history and shader trace, answered at once.
  VisualReplayClient(
    playerUrl: "http://127.0.0.1:56123",
    getInfoProc: proc(): VisualReplayFuture[VisualReplayInfo] =
      storyFuture(VisualReplayInfo(frameCount: 2, width: 320, height: 180)),
    getFrameByGeidProc: proc(geid: uint64): VisualReplayFuture[VisualReplayFrame] =
      let frame = if geid >= 200'u64: 1 else: 0
      storyFuture(VisualReplayFrame(
        imageSrc: storyFrameSvg(frame),
        geid: some(geid),
        frame: some(frame),
        width: 320,
        height: 180,
      )),
    getFrameByFrameProc: proc(frame: int): VisualReplayFuture[VisualReplayFrame] =
      let normalizedFrame = max(0, min(frame, 1))
      storyFuture(VisualReplayFrame(
        imageSrc: storyFrameSvg(normalizedFrame),
        geid: some(uint64(120 + normalizedFrame * 100)),
        frame: some(normalizedFrame),
        width: 320,
        height: 180,
      )),
    getFrameByDrawProc: proc(draw: int): VisualReplayFuture[VisualReplayFrame] =
      let normalizedDraw = max(0, min(draw, 2))
      let geid = uint64(120 + normalizedDraw * 50)
      storyFuture(VisualReplayFrame(
        imageSrc: storyFrameSvg(normalizedDraw mod 2),
        geid: some(geid),
        frame: some(normalizedDraw mod 2),
        width: 320,
        height: 180,
      )),
    getDrawCallsProc: proc(frame: int): VisualReplayFuture[seq[VisualReplayDrawCall]] =
      storyFuture(storyDrawCalls()),
    getPixelHistoryProc: proc(x, y, frame: int):
        VisualReplayFuture[seq[VisualReplayPixelHistoryEntry]] =
      storyFuture(@[
        VisualReplayPixelHistoryEntry(
          geid: 210'u64,
          drawCallIndex: 1,
          fragmentIndex: 0,
          primitiveId: 4,
          preColor: VisualReplayPixelColor(r: 0.05, g: 0.07, b: 0.11, a: 1.0),
          shaderOutput: VisualReplayPixelColor(r: 0.25, g: 0.48, b: 0.90, a: 1.0),
          postColor: VisualReplayPixelColor(r: 0.25, g: 0.48, b: 0.90, a: 1.0),
          passed: true,
          testStatus: VisualReplayPixelTestStatus(
            depth: "pass", stencil: "pass", blend: "applied", cull: "pass")),
        VisualReplayPixelHistoryEntry(
          geid: 220'u64,
          drawCallIndex: 2,
          fragmentIndex: 0,
          primitiveId: 9,
          preColor: VisualReplayPixelColor(r: 0.25, g: 0.48, b: 0.90, a: 1.0),
          shaderOutput: VisualReplayPixelColor(r: 0.91, g: 0.45, b: 0.07, a: 1.0),
          postColor: VisualReplayPixelColor(r: 0.25, g: 0.48, b: 0.90, a: 1.0),
          passed: false,
          failureReason: "depth_failed",
          testStatus: VisualReplayPixelTestStatus(
            depth: "failed", stencil: "pass", blend: "unchanged", cull: "pass")),
      ]),
    getShaderDebugProc: proc(request: VisualReplayShaderDebugRequest):
        VisualReplayFuture[VisualReplayShaderDebugInfo] =
      storyFuture(VisualReplayShaderDebugInfo(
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
                name: "v_uv", valueType: "vec2", value: "[0.50, 0.50]"),
            ],
            registers: @[
              VisualReplayShaderValue(
                name: "%12", valueType: "ptr", value: "input.v_uv"),
            ]),
          VisualReplayShaderStep(
            stepIndex: 1,
            instruction: "OpStore %out_color",
            sourceLine: 6,
            variables: @[
              VisualReplayShaderValue(
                name: "base", valueType: "vec4", value: "[0.50, 0.50, 0.25, 1.00]"),
              VisualReplayShaderValue(
                name: "out_color", valueType: "vec4", value: "[0.50, 0.50, 0.25, 1.00]"),
            ],
            registers: @[
              VisualReplayShaderValue(
                name: "%out", valueType: "vec4", value: "story pixel"),
            ]),
        ])),
  )

proc applyFrameViewer*(vm: FrameViewerVM) =
  ## The frame viewer story's state: the first frame, at `StoryFrameGeid`,
  ## with its draw calls. Loaded as the app loads it, by asking the
  ## ViewModel's client (`vm.client`, the story's stand-in) for the player's
  ## info and the frame; the frame's answer asks for its draw calls. The
  ## stand-in answers at once, so the answers are applied before returning
  ## and the story is shown loaded from its first paint.
  vm.loadInfo()
  vm.loadFrameForGeid(StoryFrameGeid)
  drainPlatformCallbacks()
