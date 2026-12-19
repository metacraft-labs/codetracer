## shader_trace_adapter.nim — Projects a GPU shader execution trace
## (`VisualReplayShaderDebugInfo`) into CodeTracer's standard debugger
## ViewModels (`ReplayDataStore`, `StateVM`, `CalltraceVM`, `LowLevelCodeVM`,
## and Omniscience `FlowDisplayScenario` / `FlowTimelineScenario`).
##
## Compiles cleanly on both C (headless VM tests) and JS (Desktop / Web /
## IsoNim Editor) with zero DOM dependencies.

import std/[json, options, strutils, tables]

import isonim/core/signals

import ../store/[replay_data_store, types]
import ./flow_layout
import ./low_level_code_vm
import ./visual_replay_client

const
  PbrShaderPath* = "shaders/pbr_lighting.frag"

type
  ShaderFlowLine* = object
    line*: int
    text*: string
    active*: bool
    dimmed*: bool
    values*: seq[FlowExprValueInput]

  ShaderFlowDisplay* = object
    path*: string
    title*: string
    subtitle*: string
    stopLine*: int
    lines*: seq[ShaderFlowLine]

  ShaderFlowTimeline* = object
    path*: string
    title*: string
    subtitle*: string
    stopLine*: int
    sourceLines*: seq[string]
    nonLoopLines*: seq[ShaderFlowLine]
    loops*: seq[TimelineLoopSpec]
    defaultFocusedLoopId*: int
    defaultZoomScale*: float

  ShaderCallFrameSpec* = object
    index*: int64
    name*: string
    depth*: int
    line*: int
    stepIndex*: int
    hasChildren*: bool
    args*: seq[CallArg]

proc shaderContextLabel*(info: VisualReplayShaderDebugInfo;
                         req: VisualReplayShaderDebugRequest): string =
  ## Compact caption-bar / process-switcher label for an active GPU shader
  ## execution target, e.g. `GPU: fragment main · px (160, 90) · draw 5`.
  let stage = if info.shaderStage.len > 0: info.shaderStage else: "shader"
  let entry = if info.entryPoint.len > 0: info.entryPoint else: "main"
  result = "GPU: " & stage & " " & entry & " · px (" & $req.x & ", " & $req.y & ")"
  if req.drawCallIndex.isSome:
    result.add " · draw " & $req.drawCallIndex.get
  elif req.geid.isSome:
    result.add " · GEID " & $req.geid.get

proc isColorVectorName(name: string): bool =
  let lower = name.toLowerAscii()
  lower.contains("color") or lower.contains("albedo") or lower.contains("rgb") or
    lower.contains("radiance") or lower == "lo" or lower == "hdr" or
    lower == "contrib" or lower == "base" or lower == "diffuse" or
    lower == "specular" or lower == "ambient"

proc splitTopLevelArgs(raw: string): seq[string] =
  var depth = 0
  var start = 0
  for i, c in raw:
    case c
    of '(', '[', '{': inc depth
    of ')', ']', '}':
      if depth > 0: dec depth
    of ',':
      if depth == 0:
        let item = raw[start ..< i].strip()
        if item.len > 0: result.add(item)
        start = i + 1
    else: discard
  if start < raw.len:
    let tail = raw[start .. ^1].strip()
    if tail.len > 0: result.add(tail)

proc parseShaderVectorComponents*(varName, valueType, valueText: string): seq[Variable] =
  ## Expand GLSL/WGSL/HLSL vector (`vec2`/`vec3`/`vec4`/`ivec*`/`uvec*`/`float3`)
  ## or struct (`{ field: val, ... }`) renderings into standard `StateVM`
  ## expandable child `Variable` rows.
  let trimmed = valueText.strip()
  let lowerType = valueType.toLowerAscii()
  var inner = ""
  if trimmed.startsWith("[") and trimmed.endsWith("]"):
    inner = trimmed[1 .. ^2].strip()
  elif trimmed.startsWith("{") and trimmed.endsWith("}"):
    inner = trimmed[1 .. ^2].strip()
  elif trimmed.contains("(") and trimmed.endsWith(")"):
    let lp = trimmed.find('(')
    inner = trimmed[lp + 1 .. ^2].strip()
  if inner.len == 0:
    return @[]

  let parts = splitTopLevelArgs(inner)
  if parts.len == 0:
    return @[]

  # Struct-style `key: val` entries
  if parts[0].contains(':'):
    for part in parts:
      let colon = part.find(':')
      if colon <= 0: continue
      let k = part[0 ..< colon].strip()
      let v = part[colon + 1 .. ^1].strip()
      let subType =
        if v.startsWith("vec3") or v.startsWith("float3"): "vec3"
        elif v.startsWith("vec4") or v.startsWith("float4"): "vec4"
        elif v.startsWith("vec2") or v.startsWith("float2"): "vec2"
        else: "float"
      let subChildren =
        if subType.startsWith("vec"): parseShaderVectorComponents(k, subType, v)
        else: @[]
      result.add(Variable(
        name: k,
        value: v,
        typeName: subType,
        hasChildren: subChildren.len > 0,
        children: subChildren))
    return result

  # Vector components (`vec2`/`vec3`/`vec4`, `float2`/`float3`/`float4`, etc.)
  let isVec = lowerType.contains("vec") or lowerType.startsWith("float2") or
    lowerType.startsWith("float3") or lowerType.startsWith("float4") or
    lowerType.startsWith("int2") or lowerType.startsWith("int3") or lowerType.startsWith("int4")
  if not isVec:
    return @[]

  let scalarType =
    if lowerType.startsWith("ivec") or lowerType.startsWith("int"): "int"
    elif lowerType.startsWith("uvec") or lowerType.startsWith("uint"): "uint"
    elif lowerType.startsWith("bvec"): "bool"
    else: "float"
  let names =
    if isColorVectorName(varName) and parts.len in [3, 4]:
      @["r", "g", "b", "a"]
    else:
      @["x", "y", "z", "w"]
  for i, p in parts:
    let compName = if i < names.len: names[i] else: $i
    result.add(Variable(
      name: compName,
      value: p,
      typeName: scalarType,
      hasChildren: false,
      children: @[]))

proc formatShaderDisplayValue(valueType, valueText: string): string =
  let trimmed = valueText.strip()
  let lowerType = valueType.toLowerAscii()
  if (lowerType.startsWith("vec") or lowerType.startsWith("ivec") or
      lowerType.startsWith("uvec")) and trimmed.startsWith("[") and trimmed.endsWith("]"):
    return valueType & "(" & trimmed[1 .. ^2].strip() & ")"
  trimmed

proc isShaderUniformOrInput(name: string): bool =
  name.startsWith("u_") or name.startsWith("v_") or name.startsWith("gl_")

proc shaderValueToVariable*(sv: VisualReplayShaderValue): Variable =
  let formatted = formatShaderDisplayValue(sv.valueType, sv.value)
  let children = parseShaderVectorComponents(sv.name, sv.valueType, sv.value)
  Variable(
    name: sv.name,
    value: formatted,
    tooltip: sv.name & ": " & sv.valueType & " = " & formatted,
    typeName: sv.valueType,
    hasChildren: children.len > 0,
    children: children)

proc shaderStepToLocals*(info: VisualReplayShaderDebugInfo; stepIndex: int): seq[Variable] =
  ## Local variables for the standard `Variables` panel (`StateVM`), expanding
  ## vectors and structs into real tree children.
  if info.steps.len == 0: return @[]
  let idx = clamp(stepIndex, 0, info.steps.high)
  let step = info.steps[idx]
  for sv in step.variables:
    if not isShaderUniformOrInput(sv.name):
      result.add(shaderValueToVariable(sv))
  # If a minimal backend trace only had `v_uv` stage inputs, keep them visible
  # in locals so the Variables panel is never empty.
  if result.len == 0:
    for sv in step.variables:
      result.add(shaderValueToVariable(sv))

proc shaderStepToUniforms*(info: VisualReplayShaderDebugInfo; stepIndex: int): seq[Variable] =
  ## Uniforms and stage inputs (`u_*`, `v_*`) mapped into `store.locals.globals`
  ## so the standard `Variables` panel surfaces them cleanly under Globals/Uniforms.
  if info.steps.len == 0: return @[]
  let idx = clamp(stepIndex, 0, info.steps.high)
  let step = info.steps[idx]
  var hasNonUniform = false
  for sv in step.variables:
    if not isShaderUniformOrInput(sv.name):
      hasNonUniform = true
      break
  if not hasNonUniform:
    return @[]
  for sv in step.variables:
    if isShaderUniformOrInput(sv.name):
      result.add(shaderValueToVariable(sv))

proc inferFunctionAtLine(sourceLines: seq[string]; line1: int; fallback: string): string =
  ## Scan upward from 1-based `line1` for the enclosing GLSL/WGSL/HLSL function name.
  if line1 <= 0 or sourceLines.len == 0:
    return fallback
  let limit = min(line1, sourceLines.len)
  for i in countdown(limit - 1, 0):
    let s = sourceLines[i].strip()
    if s.len == 0 or s.startsWith("//") or s.startsWith("#"):
      continue
    if s.startsWith("if") or s.startsWith("for") or s.startsWith("while") or
       s.startsWith("else") or s.startsWith("switch") or s.startsWith("return"):
      continue
    let lp = s.find('(')
    if lp > 0 and (s.endsWith("{") or s.contains(") {")):
      let head = s[0 ..< lp].strip()
      let tokens = head.splitWhitespace()
      if tokens.len >= 2:
        return tokens[^1]
  fallback

proc shaderTraceToCallLines*(info: VisualReplayShaderDebugInfo; path: string):
    tuple[lines: seq[CallLine], args: Table[string, seq[CallArg]]] =
  ## Derive a standard `CalltraceVM` call tree from a shader execution trace's
  ## step sequence (entry point + helper function transitions).
  result.lines = @[]
  result.args = initTable[string, seq[CallArg]]()
  let entry = if info.entryPoint.len > 0: info.entryPoint else: "main"
  if info.steps.len == 0:
    return

  var entryLine = 1
  for i, ln in info.sourceLines:
    if ln.contains(entry & "("):
      entryLine = i + 1
      break

  var nextId = 0'i64
  var hasHelperCalls = false
  var helperEntries: seq[tuple[id: int64, fnName: string, line: int, stepIdx: int, args: seq[CallArg]]] = @[]
  var lastFn = entry

  for sIdx, step in info.steps:
    let fnName = inferFunctionAtLine(info.sourceLines, step.sourceLine, entry)
    if fnName != entry and fnName != lastFn:
      hasHelperCalls = true
      inc nextId
      var callArgs: seq[CallArg] = @[]
      for sv in step.variables:
        if sv.name in ["uv", "idx", "i", "albedo", "hdr", "n", "v"]:
          let formatted = formatShaderDisplayValue(sv.valueType, sv.value)
          callArgs.add(CallArg(name: sv.name, text: formatted, tooltip: sv.valueType & " " & formatted))
          if callArgs.len >= 3: break
      helperEntries.add((nextId, fnName, step.sourceLine, sIdx, callArgs))
    lastFn = fnName

  var entryArgs: seq[CallArg] = @[]
  for sv in info.steps[0].variables:
    if sv.name.startsWith("v_"):
      let formatted = formatShaderDisplayValue(sv.valueType, sv.value)
      entryArgs.add(CallArg(name: sv.name, text: formatted, tooltip: sv.valueType & " " & formatted))
      if entryArgs.len >= 2: break

  result.lines.add(CallLine(
    index: 0,
    name: entry,
    displayName: entry & " [" & info.shaderStage & "]",
    depth: 0,
    rrTicks: 1'u64,
    location: Location(file: path, line: entryLine, column: 1, callstackDepth: 1),
    hasChildren: hasHelperCalls,
    isExpanded: hasHelperCalls,
    callKey: "shader-call-0"))
  result.args["shader-call-0"] = entryArgs

  for h in helperEntries:
    let key = "shader-call-" & $h.id
    result.lines.add(CallLine(
      index: h.id,
      name: h.fnName,
      depth: 1,
      rrTicks: uint64(h.stepIdx + 1),
      location: Location(file: path, line: h.line, column: 1, callstackDepth: 2),
      hasChildren: false,
      isExpanded: false,
      callKey: key))
    result.args[key] = h.args

proc shaderTraceToAsmJson*(info: VisualReplayShaderDebugInfo; path: string): JsonNode =
  ## Project the shader's SPIR-V / GPU ISA instructions and SSA register state
  ## into `LowLevelCodeVM.applyAsmAnswer`'s standard JSON shape, grouped under
  ## their GLSL/WGSL source lines.
  var instrs = newJArray()
  for i, step in info.steps:
    let raw = step.instruction.strip()
    let sp = raw.find(' ')
    let opName = if sp > 0: raw[0 ..< sp] else: (if raw.len > 0: raw else: "OpNop")
    let opArgs = if sp > 0: raw[sp + 1 .. ^1].strip() else: ""
    var regNote = ""
    if step.registers.len > 0:
      var parts: seq[string] = @[]
      for r in step.registers:
        parts.add(r.name & " = " & r.value)
      regNote = "; " & parts.join(", ")
    instrs.add(%*{
      "name": opName,
      "args": opArgs,
      "other": regNote,
      "offset": i,
      "highLevelPath": path,
      "highLevelLine": step.sourceLine
    })
  %*{"address": 0, "instructions": instrs, "error": ""}

proc applyShaderStepToStore*(store: ReplayDataStore;
                             lowLevelVm: LowLevelCodeVM;
                             info: VisualReplayShaderDebugInfo;
                             req: VisualReplayShaderDebugRequest;
                             stepIndex: int;
                             path: string = PbrShaderPath) =
  ## Synchronize `ReplayDataStore` (standard `StateVM` + `CalltraceVM` +
  ## `DebuggerState`) and `LowLevelCodeVM` (SPIR-V + SSA registers) with a
  ## shader execution step.
  if store.isNil or info.steps.len == 0:
    return
  let idx = clamp(stepIndex, 0, info.steps.high)
  let step = info.steps[idx]
  let lineNo = max(1, step.sourceLine)
  let codeLine =
    if lineNo - 1 < info.sourceLines.len: info.sourceLines[lineNo - 1].strip()
    else: ""

  store.debugger.val = DebuggerState(
    location: Location(
      file: path,
      line: lineNo,
      column: 1,
      callstackDepth: if inferFunctionAtLine(info.sourceLines, lineNo, info.entryPoint) == info.entryPoint: 1 else: 2),
    rrTicks: uint64(idx + 1),
    status: dsIdle,
    threadId: 1'u32)
  store.timeline.val = TimelineState(
    minRRTicks: 1'u64,
    maxRRTicks: uint64(info.steps.len),
    currentRRTicks: uint64(idx + 1))

  store.locals.codeStateLine.val = $lineNo & CodeStateLineSeparator & codeLine
  store.locals.locals.val = shaderStepToLocals(info, idx)
  store.locals.globals.val = shaderStepToUniforms(info, idx)

  let (callLines, callArgs) = shaderTraceToCallLines(info, path)
  store.calltrace.lines.val = callLines
  store.calltrace.args.val = callArgs
  store.calltrace.totalCallsCount.val = uint64(callLines.len)
  var activeCallIdx = 0'i64
  for cl in callLines:
    if cl.rrTicks <= uint64(idx + 1):
      activeCallIdx = cl.index
  store.calltrace.currentLineIndex.val = activeCallIdx
  store.calltrace.finished.val = true

  if not lowLevelVm.isNil:
    let asmJson = shaderTraceToAsmJson(info, path)
    let fnName = inferFunctionAtLine(info.sourceLines, lineNo, info.entryPoint)
    lowLevelVm.applyAsmAnswer(asmJson, AsmFunctionLocation(
      path: path, name: fnName, key: "shader:" & path, line: lineNo))
    var srcMap = initTable[string, string]()
    for i, ln in info.sourceLines:
      srcMap[sourceKey(path, i + 1)] = ln
    lowLevelVm.sourceText.val = srcMap
    lowLevelVm.setActiveOffset(int64(idx))

# ---------------------------------------------------------------------------
# Realistic PBR Fragment Shader Fixture (GLSL + helper calls + 3-light loop +
# if/else specular/shadow branch + SPIR-V steps & SSA registers)
# ---------------------------------------------------------------------------

const PbrShaderSourceLines* = @[
  "#version 450",
  "layout(location = 0) in vec2 v_uv;",
  "layout(location = 1) in vec3 v_normal;",
  "layout(location = 0) out vec4 out_color;",
  "uniform vec3 u_view_dir;",
  "uniform int u_light_count;",
  "",
  "vec3 sample_albedo(vec2 uv) {",
  "  vec3 base = vec3(0.78, 0.42, 0.24);",
  "  return base * (0.85 + 0.15 * uv.y);",
  "}",
  "",
  "vec3 eval_point_light(int i, vec3 n, vec3 v, vec3 albedo) {",
  "  float ndl = max(dot(n, u_light_dir(i)), 0.0);",
  "  if (ndl > 0.0) {",
  "    float spec = pow(max(dot(reflect(-u_light_dir(i), n), v), 0.0), 32.0);",
  "    return (albedo * ndl + vec3(spec)) * u_light_atten(i);",
  "  } else {",
  "    return vec3(0.0);",
  "  }",
  "}",
  "",
  "vec3 tonemap_aces(vec3 hdr) {",
  "  return clamp((hdr * (2.51 * hdr + 0.03)) / (hdr * (2.43 * hdr + 0.59) + 0.14), 0.0, 1.0);",
  "}",
  "",
  "void main() {",
  "  vec3 n = normalize(v_normal);",
  "  vec3 albedo = sample_albedo(v_uv);",
  "  vec3 lo = vec3(0.04) * albedo;",
  "  for (int i = 0; i < u_light_count; i++) {",
  "    vec3 contrib = eval_point_light(i, n, u_view_dir, albedo);",
  "    lo += contrib;",
  "  }",
  "  vec3 mapped = tonemap_aces(lo);",
  "  out_color = vec4(mapped, 1.0);",
  "}",
]

proc pbrFragmentShaderRequest*(): VisualReplayShaderDebugRequest =
  VisualReplayShaderDebugRequest(
    x: 160,
    y: 90,
    frame: some(12),
    geid: some(418'u64),
    drawCallIndex: some(5),
    fragmentIndex: some(0),
    primitiveId: some(84))

proc pbrFragmentShaderDebugInfo*(): VisualReplayShaderDebugInfo =
  let baseInputs = @[
    VisualReplayShaderValue(name: "v_uv", valueType: "vec2", value: "[0.50, 0.50]"),
    VisualReplayShaderValue(name: "v_normal", valueType: "vec3", value: "[0.00, 0.60, 0.80]"),
    VisualReplayShaderValue(name: "u_view_dir", valueType: "vec3", value: "[0.00, 0.28, 0.96]"),
    VisualReplayShaderValue(name: "u_light_count", valueType: "int", value: "3"),
  ]
  VisualReplayShaderDebugInfo(
    shaderStage: "fragment",
    entryPoint: "main",
    source: PbrShaderSourceLines.join("\n"),
    sourceLines: PbrShaderSourceLines,
    steps: @[
      VisualReplayShaderStep(
        stepIndex: 0, sourceLine: 28,
        instruction: "OpExtInst %vec3 %glsl Normalize %12",
        variables: baseInputs & @[
          VisualReplayShaderValue(name: "n", valueType: "vec3", value: "[0.00, 0.60, 0.80]"),
        ],
        registers: @[
          VisualReplayShaderValue(name: "%12", valueType: "vec3", value: "vec3(0.00, 0.60, 0.80)"),
          VisualReplayShaderValue(name: "%14", valueType: "vec3", value: "Normalize(%12)"),
        ]),
      VisualReplayShaderStep(
        stepIndex: 1, sourceLine: 9,
        instruction: "OpCompositeConstruct %vec3 0.78 0.42 0.24",
        variables: baseInputs & @[
          VisualReplayShaderValue(name: "uv", valueType: "vec2", value: "[0.50, 0.50]"),
          VisualReplayShaderValue(name: "base", valueType: "vec3", value: "[0.78, 0.42, 0.24]"),
        ],
        registers: @[
          VisualReplayShaderValue(name: "%18", valueType: "vec2", value: "vec2(0.50, 0.50)"),
          VisualReplayShaderValue(name: "%19", valueType: "vec3", value: "vec3(0.78, 0.42, 0.24)"),
        ]),
      VisualReplayShaderStep(
        stepIndex: 2, sourceLine: 29,
        instruction: "OpFunctionCall %vec3 %sample_albedo %v_uv",
        variables: baseInputs & @[
          VisualReplayShaderValue(name: "n", valueType: "vec3", value: "[0.00, 0.60, 0.80]"),
          VisualReplayShaderValue(name: "albedo", valueType: "vec3", value: "[0.72, 0.39, 0.22]"),
        ],
        registers: @[
          VisualReplayShaderValue(name: "%22", valueType: "vec3", value: "vec3(0.72, 0.39, 0.22)"),
        ]),
      VisualReplayShaderStep(
        stepIndex: 3, sourceLine: 30,
        instruction: "OpVectorTimesScalar %vec3 %22 0.04",
        variables: baseInputs & @[
          VisualReplayShaderValue(name: "n", valueType: "vec3", value: "[0.00, 0.60, 0.80]"),
          VisualReplayShaderValue(name: "albedo", valueType: "vec3", value: "[0.72, 0.39, 0.22]"),
          VisualReplayShaderValue(name: "lo", valueType: "vec3", value: "[0.03, 0.02, 0.01]"),
        ],
        registers: @[
          VisualReplayShaderValue(name: "%25", valueType: "vec3", value: "vec3(0.03, 0.02, 0.01)"),
        ]),
      VisualReplayShaderStep(
        stepIndex: 4, sourceLine: 14,
        instruction: "OpDot %float %n %light_dir_0",
        variables: baseInputs & @[
          VisualReplayShaderValue(name: "i", valueType: "int", value: "0"),
          VisualReplayShaderValue(name: "n", valueType: "vec3", value: "[0.00, 0.60, 0.80]"),
          VisualReplayShaderValue(name: "albedo", valueType: "vec3", value: "[0.72, 0.39, 0.22]"),
          VisualReplayShaderValue(name: "ndl", valueType: "float", value: "0.84"),
        ],
        registers: @[
          VisualReplayShaderValue(name: "%31", valueType: "float", value: "0.8400"),
        ]),
      VisualReplayShaderStep(
        stepIndex: 5, sourceLine: 16,
        instruction: "OpExtInst %float %glsl Pow %34 32.0",
        variables: baseInputs & @[
          VisualReplayShaderValue(name: "i", valueType: "int", value: "0"),
          VisualReplayShaderValue(name: "ndl", valueType: "float", value: "0.84"),
          VisualReplayShaderValue(name: "spec", valueType: "float", value: "0.31"),
          VisualReplayShaderValue(name: "albedo", valueType: "vec3", value: "[0.72, 0.39, 0.22]"),
        ],
        registers: @[
          VisualReplayShaderValue(name: "%35", valueType: "float", value: "0.3120"),
        ]),
      VisualReplayShaderStep(
        stepIndex: 6, sourceLine: 33,
        instruction: "OpFAdd %vec3 %lo %contrib",
        variables: baseInputs & @[
          VisualReplayShaderValue(name: "i", valueType: "int", value: "1"),
          VisualReplayShaderValue(name: "n", valueType: "vec3", value: "[0.00, 0.60, 0.80]"),
          VisualReplayShaderValue(name: "albedo", valueType: "vec3", value: "[0.72, 0.39, 0.22]"),
          VisualReplayShaderValue(name: "contrib", valueType: "vec3", value: "[0.28, 0.19, 0.14]"),
          VisualReplayShaderValue(name: "lo", valueType: "vec3", value: "[0.91, 0.61, 0.44]"),
        ],
        registers: @[
          VisualReplayShaderValue(name: "%42", valueType: "vec3", value: "vec3(0.28, 0.19, 0.14)"),
          VisualReplayShaderValue(name: "%43", valueType: "vec3", value: "vec3(0.91, 0.61, 0.44)"),
        ]),
      VisualReplayShaderStep(
        stepIndex: 7, sourceLine: 24,
        instruction: "OpExtInst %vec3 %glsl FClamp %51 0.0 1.0",
        variables: baseInputs & @[
          VisualReplayShaderValue(name: "hdr", valueType: "vec3", value: "[1.06, 0.72, 0.51]"),
          VisualReplayShaderValue(name: "mapped", valueType: "vec3", value: "[0.80, 0.61, 0.45]"),
        ],
        registers: @[
          VisualReplayShaderValue(name: "%52", valueType: "vec3", value: "vec3(0.80, 0.61, 0.45)"),
        ]),
      VisualReplayShaderStep(
        stepIndex: 8, sourceLine: 36,
        instruction: "OpStore %out_color %55",
        variables: baseInputs & @[
          VisualReplayShaderValue(name: "n", valueType: "vec3", value: "[0.00, 0.60, 0.80]"),
          VisualReplayShaderValue(name: "albedo", valueType: "vec3", value: "[0.72, 0.39, 0.22]"),
          VisualReplayShaderValue(name: "lo", valueType: "vec3", value: "[1.06, 0.72, 0.51]"),
          VisualReplayShaderValue(name: "mapped", valueType: "vec3", value: "[0.80, 0.61, 0.45]"),
          VisualReplayShaderValue(name: "out_color", valueType: "vec4", value: "[0.80, 0.61, 0.45, 1.00]"),
        ],
        registers: @[
          VisualReplayShaderValue(name: "%55", valueType: "vec4", value: "vec4(0.80, 0.61, 0.45, 1.00)"),
        ]),
    ])
