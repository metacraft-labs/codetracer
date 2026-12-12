## Small, injectable client boundary for the visual replay player.
##
## Production code can provide an HTTP-backed client; tests and StoryBook pass a
## fake client at this same boundary.

import std/[json, options, sequtils, strutils]

import isonim/core/async_compat

type
  VisualReplayFuture*[T] = PlatformFuture[T]

  VisualReplayInfo* = object
    frameCount*: int
    width*: int
    height*: int
    live*: bool
      ## True when the recreator/player is attached to a live running graphical
      ## process streaming new frames to the right-hand LIVE edge.
    clearFrames*: seq[int]
      ## M5-followup (Visual-Replay.milestones.org "M5-followup:
      ## clear-frame ticks need /info endpoint extension"): frame
      ## indices flagged ``clearMask == 1`` in the FRM2/FRM3/FRM4 frame
      ## index, used to render tick marks under the scrub slider.  May
      ## be empty for legacy traces (gaMetal / VK with all-zero
      ## clearMasks / pre-FRM2 streams) — callers must treat an empty
      ## seq as "no ticks", never as an error.

  VisualReplayFrame* = object
    imageSrc*: string
    geid*: Option[uint64]
    frame*: Option[int]
    width*: int
    height*: int
      ## The image's own size — the framebuffer scaled to fit the size the
      ## client asked for (`maxFrameWidth` / `maxFrameHeight`).
    sourceWidth*: int
    sourceHeight*: int
      ## The framebuffer's size (`X-Source-Width` / `X-Source-Height`), the
      ## space pixel coordinates are in; 0 when the player did not say (the
      ## image is then the framebuffer).
    drawIndex*: int
      ## The draw call the image shows the framebuffer after, counted over
      ## the whole recording (`X-Draw`); -1 when the player did not say.
    frameDrawStart*: int
    frameDrawCount*: int
      ## The shown frame's draw calls: the first one's whole-recording index
      ## and how many there are (`X-Frame-Draw-Start` / `X-Frame-Draw-Count`).
      ## `frameDrawCount` is 0 when the player did not say, and the
      ## draw-call scrubber then has no range to offer.
    pixels*: string
      ## THE IMAGE'S RGBA8888 BYTES, `width * height * 4`, for a native
      ## front-end that draws pixels rather than an `<img>` (the terminal's
      ## cell tiers, the GPUI window). Empty on the desktop, whose frames
      ## arrive as `imageSrc`.

  VisualReplayDrawCall* = object
    index*: int
    geid*: uint64
    name*: string
    pipeline*: string

  VisualReplayPixelColor* = object
    r*: float
    g*: float
    b*: float
    a*: float

  VisualReplayPixelTestStatus* = object
    depth*: string
    stencil*: string
    blend*: string
    cull*: string

  VisualReplayPixelHistoryEntry* = object
    geid*: uint64
    drawCallIndex*: int
    fragmentIndex*: int
    primitiveId*: int
    preColor*: VisualReplayPixelColor
    shaderOutput*: VisualReplayPixelColor
    postColor*: VisualReplayPixelColor
    preDepth*: float
    postDepth*: float
    passed*: bool
    failureReason*: string
    testStatus*: VisualReplayPixelTestStatus

  VisualReplayShaderDebugRequest* = object
    x*: int
    y*: int
    frame*: Option[int]
    geid*: Option[uint64]
    drawCallIndex*: Option[int]
    fragmentIndex*: Option[int]
    primitiveId*: Option[int]

  VisualReplayShaderValue* = object
    name*: string
    value*: string
    valueType*: string

  VisualReplayShaderStep* = object
    stepIndex*: int
    instruction*: string
    sourceLine*: int
    variables*: seq[VisualReplayShaderValue]
    registers*: seq[VisualReplayShaderValue]

  VisualReplayShaderDebugInfo* = object
    shaderStage*: string
    entryPoint*: string
    source*: string
    sourceLines*: seq[string]
    steps*: seq[VisualReplayShaderStep]

  VisualReplayClient* = ref object
    playerUrl*: string
    maxFrameWidth*: int
    maxFrameHeight*: int
      ## The size, in device pixels, the frames are shown at: every frame
      ## request asks the player to scale the framebuffer to fit it
      ## (Viewport-Driven-Loading, Decided Q5 — "Frames sized"). 0 for no
      ## limit. Set by `FrameViewerVM.setFrameSize`.
    getInfoProc*: proc(): VisualReplayFuture[VisualReplayInfo]
    getFrameByGeidProc*: proc(geid: uint64): VisualReplayFuture[VisualReplayFrame]
    getFrameByFrameProc*: proc(frame: int): VisualReplayFuture[VisualReplayFrame]
    getFrameByDrawProc*: proc(draw: int): VisualReplayFuture[VisualReplayFrame]
    getFrameByFrameDrawProc*: proc(frame, draw: int):
      VisualReplayFuture[VisualReplayFrame]
      ## Draw call `draw` of frame `frame`, counted within that frame
      ## (`/frame?frame=F&draw=K`): the nested draw-call scrubber's request.
      ## nil for a client that cannot ask it (`getFrameInFrame` then falls
      ## back to the whole-recording index).
    getDrawCallsProc*: proc(frame: int): VisualReplayFuture[seq[VisualReplayDrawCall]]
    getPixelHistoryProc*: proc(x, y, frame: int):
      VisualReplayFuture[seq[VisualReplayPixelHistoryEntry]]
    getShaderDebugProc*: proc(request: VisualReplayShaderDebugRequest):
      VisualReplayFuture[VisualReplayShaderDebugInfo]

proc normalizedPlayerUrl*(playerUrl: string): string =
  result = playerUrl.strip
  while result.len > 1 and result.endsWith("/"):
    result.setLen(result.len - 1)

proc infoUrl*(playerUrl: string): string =
  normalizedPlayerUrl(playerUrl) & "/info"

proc frameByGeidUrl*(playerUrl: string; geid: uint64): string =
  normalizedPlayerUrl(playerUrl) & "/frame?geid=" & $geid

proc frameByFrameUrl*(playerUrl: string; frame: int): string =
  normalizedPlayerUrl(playerUrl) & "/frame?frame=" & $frame

proc frameByDrawUrl*(playerUrl: string; draw: int): string =
  normalizedPlayerUrl(playerUrl) & "/frame?draw=" & $draw

proc frameByFrameDrawUrl*(playerUrl: string; frame, draw: int): string =
  ## Draw call `draw` WITHIN frame `frame` (MCR-Visual-Replay.md, `GET
  ## /frame?frame=<F>&draw=<K>`).
  normalizedPlayerUrl(playerUrl) & "/frame?frame=" & $frame & "&draw=" & $draw

proc fittedFrameSize*(sourceWidth, sourceHeight,
                      maxWidth, maxHeight: int): tuple[width, height: int] =
  ## The size the player scales a `sourceWidth` x `sourceHeight` framebuffer
  ## to for `maxWidth` x `maxHeight` (MCR-Visual-Replay.md, `GET /frame`):
  ## the largest that fits both, aspect kept, never enlarged, each side
  ## rounded down and at least 1. A limit of 0 is no limit on that side.
  var scale = 1.0
  if maxWidth > 0 and sourceWidth > maxWidth:
    scale = min(scale, maxWidth / sourceWidth)
  if maxHeight > 0 and sourceHeight > maxHeight:
    scale = min(scale, maxHeight / sourceHeight)
  if scale >= 1.0:
    return (sourceWidth, sourceHeight)
  (max(1, int(float(sourceWidth) * scale)),
   max(1, int(float(sourceHeight) * scale)))

proc sizedFrameUrl*(url: string; maxWidth, maxHeight: int): string =
  ## `url` (a `/frame?…` request) asking the player to scale the frame to
  ## fit `maxWidth` x `maxHeight` (MCR-Visual-Replay.md, `GET /frame`'s
  ## reply format); unchanged for no limit.
  result = url
  if maxWidth > 0:
    result.add "&maxWidth=" & $maxWidth
  if maxHeight > 0:
    result.add "&maxHeight=" & $maxHeight

proc sizedFrameUrl*(client: VisualReplayClient; url: string): string =
  sizedFrameUrl(url, client.maxFrameWidth, client.maxFrameHeight)

proc drawCallsUrl*(playerUrl: string; frame: int): string =
  ## The draw calls of ONE frame (MCR-Visual-Replay.md, `GET
  ## /draw-calls?frame=<F>`) — never the whole recording's.
  normalizedPlayerUrl(playerUrl) & "/draw-calls?frame=" & $frame

proc pixelHistoryUrl*(playerUrl: string; x, y, frame: int): string =
  normalizedPlayerUrl(playerUrl) & "/pixel-history?x=" & $x &
    "&y=" & $y & "&frame=" & $frame

proc shaderDebugUrl*(playerUrl: string): string =
  normalizedPlayerUrl(playerUrl) & "/shader-debug"

proc pixelHistoryRequestToJson*(x, y, frame: int): JsonNode =
  %*{
    "x": x,
    "y": y,
    "frame": frame,
  }

proc shaderDebugRequestToJson*(request: VisualReplayShaderDebugRequest): JsonNode =
  result = %*{
    "x": request.x,
    "y": request.y,
  }
  if request.frame.isSome:
    result["frame"] = %request.frame.get
  if request.geid.isSome:
    result["geid"] = %request.geid.get
  if request.drawCallIndex.isSome:
    result["draw"] = %request.drawCallIndex.get
    result["draw_call_index"] = %request.drawCallIndex.get
  if request.fragmentIndex.isSome:
    result["fragment_index"] = %request.fragmentIndex.get
  if request.primitiveId.isSome:
    result["primitive_id"] = %request.primitiveId.get

proc normalizeColor(color: VisualReplayPixelColor): VisualReplayPixelColor =
  if color.r > 1.0 or color.g > 1.0 or color.b > 1.0 or color.a > 1.0:
    VisualReplayPixelColor(
      r: color.r / 255.0,
      g: color.g / 255.0,
      b: color.b / 255.0,
      a: color.a / 255.0)
  else:
    color

proc colorFromJson(node: JsonNode): VisualReplayPixelColor =
  if node.kind == JArray and node.len >= 4:
    return normalizeColor(VisualReplayPixelColor(
      r: node[0].getFloat(0.0),
      g: node[1].getFloat(0.0),
      b: node[2].getFloat(0.0),
      a: node[3].getFloat(1.0)))
  else:
    return normalizeColor(VisualReplayPixelColor(
      r: node{"r"}.getFloat(0.0),
      g: node{"g"}.getFloat(0.0),
      b: node{"b"}.getFloat(0.0),
      a: node{"a"}.getFloat(1.0)))

proc hasReason(reason, name: string): bool =
  reason.toLowerAscii.contains(name.toLowerAscii)

proc testStatusFromJson(node: JsonNode; passed: bool;
                        failureReason: string): VisualReplayPixelTestStatus =
  let tests = node{"testStatus"}
  if not tests.isNil and tests.kind == JObject:
    return VisualReplayPixelTestStatus(
      depth: tests{"depth"}.getStr("pass"),
      stencil: tests{"stencil"}.getStr("pass"),
      blend: tests{"blend"}.getStr(if passed: "applied" else: "skipped"),
      cull: tests{"cull"}.getStr("pass"))

  let failures = node{"failure_reason"}
  proc status(flagName, reasonName: string): string =
    if node{flagName}.getBool(false) or
        failureReason.hasReason(reasonName) or
        (not failures.isNil and failures.kind == JArray and failures.getElems.anyIt(
          it.getStr("").hasReason(reasonName))):
      "failed"
    else:
      "pass"

  VisualReplayPixelTestStatus(
    depth: status("depth_failed", "depth"),
    stencil: status("stencil_failed", "stencil"),
    blend: if node{"blend"}.getBool(false) or node{"blending"}.getBool(false):
      "applied" else: "unchanged",
    cull: if node{"backface_culled"}.getBool(false) or
      node{"cull_failed"}.getBool(false) or failureReason.hasReason("cull"):
        "failed" else: "pass")

proc pixelHistoryEntryFromJson*(node: JsonNode): VisualReplayPixelHistoryEntry =
  let passed = node{"passed"}.getBool(false)
  let failureReason =
    if not node{"failure_reason"}.isNil and node{"failure_reason"}.kind == JArray:
      node["failure_reason"].getElems.mapIt(it.getStr("")).join(", ")
    else:
      node{"failure_reason"}.getStr(node{"failureReason"}.getStr(""))
  proc pickColor(names: openArray[string]; fallback: JsonNode): JsonNode =
    for name in names:
      if node.hasKey(name):
        return node[name]
    fallback
  VisualReplayPixelHistoryEntry(
    geid: uint64(node{"geid"}.getBiggestInt(node{"eventId"}.getBiggestInt(0))),
    drawCallIndex: node{"draw_call_index"}.getInt(
      node{"drawCallIndex"}.getInt(node{"draw"}.getInt(0))),
    fragmentIndex: node{"fragment_index"}.getInt(node{"fragmentIndex"}.getInt(0)),
    primitiveId: node{"primitive_id"}.getInt(node{"primitiveID"}.getInt(-1)),
    preColor: colorFromJson(pickColor(["pre_color", "preColor", "preMod"],
                                      %*[0, 0, 0, 1])),
    shaderOutput: colorFromJson(pickColor(
      ["shader_output", "shaderOutput", "shaderOut"], %*[0, 0, 0, 1])),
    postColor: colorFromJson(pickColor(["post_color", "postColor", "postMod"],
                                       %*[0, 0, 0, 1])),
    preDepth: node{"pre_depth"}.getFloat(node{"preDepth"}.getFloat(0.0)),
    postDepth: node{"post_depth"}.getFloat(node{"postDepth"}.getFloat(0.0)),
    passed: passed,
    failureReason: failureReason,
    testStatus: testStatusFromJson(node, passed, failureReason))

proc drawCallFromJson*(node: JsonNode): VisualReplayDrawCall =
  VisualReplayDrawCall(
    index: node{"index"}.getInt(0),
    geid: uint64(node{"geid"}.getBiggestInt(0)),
    name: node{"name"}.getStr("draw"),
    pipeline: node{"pipeline"}.getStr(""),
  )

proc frameFromJson*(node: JsonNode): VisualReplayFrame =
  result = VisualReplayFrame(
    imageSrc: node{"imageSrc"}.getStr(node{"url"}.getStr("")),
    width: node{"width"}.getInt(0),
    height: node{"height"}.getInt(0),
    sourceWidth: node{"sourceWidth"}.getInt(0),
    sourceHeight: node{"sourceHeight"}.getInt(0),
    drawIndex: node{"drawIndex"}.getInt(-1),
    frameDrawStart: node{"frameDrawStart"}.getInt(-1),
    frameDrawCount: node{"frameDrawCount"}.getInt(0),
  )
  if node.hasKey("geid"):
    result.geid = some(uint64(node["geid"].getBiggestInt))
  if node.hasKey("frame"):
    result.frame = some(node["frame"].getInt)

proc infoFromJson*(node: JsonNode): VisualReplayInfo =
  ## Parse the ``/info`` response.  Legacy / pre-M5-followup players
  ## omit the ``clearFrames`` field entirely; treat that as an empty
  ## seq so the GUI degrades to "no ticks" rather than erroring.
  ## Non-integer / out-of-range entries are skipped defensively — the
  ## scrub-slider helper (``layoutScrubTicks``) already filters values
  ## outside ``[0, frameCount)`` so we only need to keep the parsing
  ## resilient.
  result = VisualReplayInfo(
    frameCount: node{"frameCount"}.getInt(node{"frames"}.getInt(0)),
    width: node{"width"}.getInt(0),
    height: node{"height"}.getInt(0),
    live: node{"live"}.getBool(false),
  )
  let clearFrames = node{"clearFrames"}
  if not clearFrames.isNil and clearFrames.kind == JArray:
    for item in clearFrames.items:
      case item.kind
      of JInt:
        result.clearFrames.add(int(item.getBiggestInt))
      else:
        discard

proc stringValueFromJson(node: JsonNode): string =
  if node.isNil:
    return ""
  case node.kind
  of JString:
    node.getStr("")
  of JNull:
    ""
  else:
    $node

proc shaderValueFromJson(node: JsonNode): VisualReplayShaderValue =
  VisualReplayShaderValue(
    name: node{"name"}.getStr(node{"id"}.getStr("")),
    value: stringValueFromJson(node{"value"}),
    valueType: node{"type"}.getStr(node{"valueType"}.getStr("")),
  )

proc shaderValuesFromJson(node: JsonNode): seq[VisualReplayShaderValue] =
  if node.isNil:
    return
  if node.kind == JArray:
    for item in node.items:
      result.add(shaderValueFromJson(item))
  elif node.kind == JObject:
    for name, value in node.pairs:
      result.add(VisualReplayShaderValue(
        name: name,
        value: stringValueFromJson(value),
        valueType: ""))

proc shaderStepFromJson(node: JsonNode; fallbackIndex: int): VisualReplayShaderStep =
  let line = node{"line"}.getInt(
    node{"sourceLine"}.getInt(node{"source_line"}.getInt(0)))
  VisualReplayShaderStep(
    stepIndex: node{"step"}.getInt(node{"stepIndex"}.getInt(fallbackIndex)),
    instruction: node{"instruction"}.getStr(node{"opcode"}.getStr("")),
    sourceLine: line,
    variables: shaderValuesFromJson(node{"variables"}),
    registers: shaderValuesFromJson(node{"registers"}),
  )

proc shaderDebugInfoFromJson*(node: JsonNode): VisualReplayShaderDebugInfo =
  let source = node{"source"}.getStr(
    node{"shaderSource"}.getStr(node{"fragmentShaderSource"}.getStr("")))
  result = VisualReplayShaderDebugInfo(
    shaderStage: node{"stage"}.getStr(node{"shaderStage"}.getStr("fragment")),
    entryPoint: node{"entryPoint"}.getStr(node{"entry"}.getStr("main")),
    source: source,
    sourceLines: @[],
    steps: @[],
  )
  let sourceLines = node{"sourceLines"}
  if not sourceLines.isNil and sourceLines.kind == JArray:
    for line in sourceLines.items:
      result.sourceLines.add(line.getStr(""))
  elif source.len > 0:
    result.sourceLines = source.splitLines()

  let stepNodes = node{"steps"}
  let traceNodes = node{"trace"}
  let steps =
    if not stepNodes.isNil and stepNodes.kind == JArray: stepNodes
    elif not traceNodes.isNil and traceNodes.kind == JArray: traceNodes
    else: newJArray()
  var index = 0
  for item in steps.items:
    result.steps.add(shaderStepFromJson(item, index))
    inc index

proc getInfo*(client: VisualReplayClient): VisualReplayFuture[VisualReplayInfo] =
  assert client.getInfoProc != nil, "VisualReplayClient.getInfoProc is not set"
  client.getInfoProc()

proc getFrameByGeid*(client: VisualReplayClient;
                     geid: uint64): VisualReplayFuture[VisualReplayFrame] =
  assert client.getFrameByGeidProc != nil,
    "VisualReplayClient.getFrameByGeidProc is not set"
  client.getFrameByGeidProc(geid)

proc getFrameByFrame*(client: VisualReplayClient;
                      frame: int): VisualReplayFuture[VisualReplayFrame] =
  assert client.getFrameByFrameProc != nil,
    "VisualReplayClient.getFrameByFrameProc is not set"
  client.getFrameByFrameProc(frame)

proc getFrameByDraw*(client: VisualReplayClient;
                     draw: int): VisualReplayFuture[VisualReplayFrame] =
  assert client.getFrameByDrawProc != nil,
    "VisualReplayClient.getFrameByDrawProc is not set"
  client.getFrameByDrawProc(draw)

proc getFrameInFrame*(client: VisualReplayClient; frame, draw,
                      frameDrawStart: int): VisualReplayFuture[VisualReplayFrame] =
  ## Draw call `draw` of frame `frame`, counted within the frame. A client
  ## without the frame-scoped request asks for the whole-recording index
  ## `frameDrawStart + draw`, which names the same draw call — or, with the
  ## frame's start unknown too, for the frame itself (its last draw).
  if client.getFrameByFrameDrawProc != nil:
    client.getFrameByFrameDrawProc(frame, draw)
  elif frameDrawStart >= 0:
    client.getFrameByDraw(frameDrawStart + draw)
  else:
    client.getFrameByFrame(frame)

proc getDrawCalls*(client: VisualReplayClient; frame: int):
    VisualReplayFuture[seq[VisualReplayDrawCall]] =
  assert client.getDrawCallsProc != nil,
    "VisualReplayClient.getDrawCallsProc is not set"
  client.getDrawCallsProc(frame)

proc getPixelHistory*(client: VisualReplayClient; x, y, frame: int):
    VisualReplayFuture[seq[VisualReplayPixelHistoryEntry]] =
  assert client.getPixelHistoryProc != nil,
    "VisualReplayClient.getPixelHistoryProc is not set"
  client.getPixelHistoryProc(x, y, frame)

proc getShaderDebug*(client: VisualReplayClient;
                     request: VisualReplayShaderDebugRequest):
    VisualReplayFuture[VisualReplayShaderDebugInfo] =
  assert client.getShaderDebugProc != nil,
    "VisualReplayClient.getShaderDebugProc is not set"
  client.getShaderDebugProc(request)

proc createJsonVisualReplayClient*(
    playerUrl: string;
    getJson: proc(url: string): VisualReplayFuture[JsonNode];
    postJson: proc(url: string; body: JsonNode): VisualReplayFuture[JsonNode] = nil
  ): VisualReplayClient =
  ## Create a client from a JSON transport. This is the preferred production
  ## adapter shape because tests can assert exact endpoint URLs independently
  ## of HTTP mechanics.
  let baseUrl = normalizedPlayerUrl(playerUrl)
  let client = VisualReplayClient(playerUrl: baseUrl)
  client.getInfoProc = proc(): VisualReplayFuture[VisualReplayInfo] =
      let fut = getJson(infoUrl(baseUrl))
      when defined(js):
        result = newPromise proc(resolve: proc(value: VisualReplayInfo)) =
          async_compat.onComplete(fut,
            onSuccess = proc(node: JsonNode) = resolve(infoFromJson(node)),
            onError = proc(msg: string) =
              raise newException(CatchableError, msg))
      else:
        result = newFuture[VisualReplayInfo]("visual replay info")
        let outFuture = result
        async_compat.onComplete(fut,
          onSuccess = proc(node: JsonNode) = outFuture.complete(infoFromJson(node)),
          onError = proc(msg: string) =
            outFuture.fail(newException(CatchableError, msg)))
  client.getFrameByGeidProc = proc(geid: uint64): VisualReplayFuture[VisualReplayFrame] =
      let fut = getJson(client.sizedFrameUrl(frameByGeidUrl(baseUrl, geid)))
      when defined(js):
        result = newPromise proc(resolve: proc(value: VisualReplayFrame)) =
          async_compat.onComplete(fut,
            onSuccess = proc(node: JsonNode) = resolve(frameFromJson(node)),
            onError = proc(msg: string) =
              raise newException(CatchableError, msg))
      else:
        result = newFuture[VisualReplayFrame]("visual replay frame geid")
        let outFuture = result
        async_compat.onComplete(fut,
          onSuccess = proc(node: JsonNode) = outFuture.complete(frameFromJson(node)),
          onError = proc(msg: string) =
            outFuture.fail(newException(CatchableError, msg)))
  client.getFrameByFrameProc = proc(frame: int): VisualReplayFuture[VisualReplayFrame] =
      let fut = getJson(client.sizedFrameUrl(frameByFrameUrl(baseUrl, frame)))
      when defined(js):
        result = newPromise proc(resolve: proc(value: VisualReplayFrame)) =
          async_compat.onComplete(fut,
            onSuccess = proc(node: JsonNode) = resolve(frameFromJson(node)),
            onError = proc(msg: string) =
              raise newException(CatchableError, msg))
      else:
        result = newFuture[VisualReplayFrame]("visual replay frame index")
        let outFuture = result
        async_compat.onComplete(fut,
          onSuccess = proc(node: JsonNode) = outFuture.complete(frameFromJson(node)),
          onError = proc(msg: string) =
            outFuture.fail(newException(CatchableError, msg)))
  client.getFrameByDrawProc = proc(draw: int): VisualReplayFuture[VisualReplayFrame] =
      let fut = getJson(client.sizedFrameUrl(frameByDrawUrl(baseUrl, draw)))
      when defined(js):
        result = newPromise proc(resolve: proc(value: VisualReplayFrame)) =
          async_compat.onComplete(fut,
            onSuccess = proc(node: JsonNode) = resolve(frameFromJson(node)),
            onError = proc(msg: string) =
              raise newException(CatchableError, msg))
      else:
        result = newFuture[VisualReplayFrame]("visual replay frame draw")
        let outFuture = result
        async_compat.onComplete(fut,
          onSuccess = proc(node: JsonNode) = outFuture.complete(frameFromJson(node)),
          onError = proc(msg: string) =
            outFuture.fail(newException(CatchableError, msg)))
  client.getFrameByFrameDrawProc = proc(frame, draw: int):
      VisualReplayFuture[VisualReplayFrame] =
      let fut = getJson(client.sizedFrameUrl(
        frameByFrameDrawUrl(baseUrl, frame, draw)))
      when defined(js):
        result = newPromise proc(resolve: proc(value: VisualReplayFrame)) =
          async_compat.onComplete(fut,
            onSuccess = proc(node: JsonNode) = resolve(frameFromJson(node)),
            onError = proc(msg: string) =
              raise newException(CatchableError, msg))
      else:
        result = newFuture[VisualReplayFrame]("visual replay frame in frame")
        let outFuture = result
        async_compat.onComplete(fut,
          onSuccess = proc(node: JsonNode) = outFuture.complete(frameFromJson(node)),
          onError = proc(msg: string) =
            outFuture.fail(newException(CatchableError, msg)))
  client.getDrawCallsProc = proc(frame: int): VisualReplayFuture[seq[VisualReplayDrawCall]] =
      let fut = getJson(drawCallsUrl(baseUrl, frame))
      when defined(js):
        result = newPromise proc(resolve: proc(value: seq[VisualReplayDrawCall])) =
          async_compat.onComplete(fut,
            onSuccess = proc(node: JsonNode) =
              var calls: seq[VisualReplayDrawCall] = @[]
              for item in node.items:
                calls.add(drawCallFromJson(item))
              resolve(calls),
            onError = proc(msg: string) =
              raise newException(CatchableError, msg))
      else:
        result = newFuture[seq[VisualReplayDrawCall]]("visual replay draw calls")
        let outFuture = result
        async_compat.onComplete(fut,
          onSuccess = proc(node: JsonNode) =
            var calls: seq[VisualReplayDrawCall] = @[]
            for item in node.items:
              calls.add(drawCallFromJson(item))
            outFuture.complete(calls),
          onError = proc(msg: string) =
            outFuture.fail(newException(CatchableError, msg)))
  client.getPixelHistoryProc = proc(x, y, frame: int):
        VisualReplayFuture[seq[VisualReplayPixelHistoryEntry]] =
      # The player takes a pixel history as a POST (MCR-Visual-Replay.md,
      # `POST /pixel-history`), as the desktop's HTTP client sends it; a
      # transport with no POST asks with a GET.
      let fut =
        if postJson.isNil: getJson(pixelHistoryUrl(baseUrl, x, y, frame))
        else: postJson(pixelHistoryUrl(baseUrl, x, y, frame),
                       pixelHistoryRequestToJson(x, y, frame))
      when defined(js):
        result = newPromise proc(resolve: proc(value: seq[VisualReplayPixelHistoryEntry])) =
          async_compat.onComplete(fut,
            onSuccess = proc(node: JsonNode) =
              var entries: seq[VisualReplayPixelHistoryEntry] = @[]
              let items =
                if node.kind == JArray: node
                elif node.hasKey("modifications"): node["modifications"]
                elif node.hasKey("entries"): node["entries"]
                else: newJArray()
              for item in items.items:
                entries.add(pixelHistoryEntryFromJson(item))
              resolve(entries),
            onError = proc(msg: string) =
              raise newException(CatchableError, msg))
      else:
        result = newFuture[seq[VisualReplayPixelHistoryEntry]](
          "visual replay pixel history")
        let outFuture = result
        async_compat.onComplete(fut,
          onSuccess = proc(node: JsonNode) =
            var entries: seq[VisualReplayPixelHistoryEntry] = @[]
            let items =
              if node.kind == JArray: node
              elif node.hasKey("modifications"): node["modifications"]
              elif node.hasKey("entries"): node["entries"]
              else: newJArray()
            for item in items.items:
              entries.add(pixelHistoryEntryFromJson(item))
            outFuture.complete(entries),
          onError = proc(msg: string) =
            outFuture.fail(newException(CatchableError, msg)))
  client.getShaderDebugProc = proc(request: VisualReplayShaderDebugRequest):
        VisualReplayFuture[VisualReplayShaderDebugInfo] =
      assert postJson != nil,
        "VisualReplayClient shader debug transport requires JSON POST"
      let fut = postJson(shaderDebugUrl(baseUrl), shaderDebugRequestToJson(request))
      when defined(js):
        result = newPromise proc(resolve: proc(value: VisualReplayShaderDebugInfo)) =
          async_compat.onComplete(fut,
            onSuccess = proc(node: JsonNode) = resolve(shaderDebugInfoFromJson(node)),
            onError = proc(msg: string) =
              raise newException(CatchableError, msg))
      else:
        result = newFuture[VisualReplayShaderDebugInfo]("visual replay shader debug")
        let outFuture = result
        async_compat.onComplete(fut,
          onSuccess = proc(node: JsonNode) =
            outFuture.complete(shaderDebugInfoFromJson(node)),
          onError = proc(msg: string) =
            outFuture.fail(newException(CatchableError, msg)))
  client
