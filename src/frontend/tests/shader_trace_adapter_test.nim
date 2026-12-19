## Headless ViewModel tests for `shader_trace_adapter.nim` — proves that a
## GPU shader execution trace projects cleanly into CodeTracer's standard
## `StateVM` (Variables), `CalltraceVM` (Call Trace), and `LowLevelCodeVM`
## (SPIR-V + SSA registers) with zero DOM dependencies.

import std/[options, tables, unittest]

import isonim/core/signals
import isonim/viewmodel

import ../viewmodel/backend/mock_backend
import ../viewmodel/store/[replay_data_store, types]
import ../viewmodel/viewmodels/[
  calltrace_vm, low_level_code_vm, shader_debug_vm, shader_trace_adapter,
  state_vm, visual_replay_client,
]

suite "First-Class Shader Execution Context ViewModel Adapter":
  test "expands vec2/vec3/vec4 shader values into standard StateVM tree children":
    let uv = shaderValueToVariable(VisualReplayShaderValue(
      name: "v_uv", valueType: "vec2", value: "[0.50, 0.50]"))
    check uv.value == "vec2(0.50, 0.50)"
    check uv.hasChildren
    check uv.children.len == 2
    check uv.children[0].name == "x"
    check uv.children[0].value == "0.50"
    check uv.children[1].name == "y"

    let col = shaderValueToVariable(VisualReplayShaderValue(
      name: "out_color", valueType: "vec4", value: "[0.80, 0.61, 0.45, 1.00]"))
    check col.hasChildren
    check col.children.len == 4
    check col.children[0].name == "r"
    check col.children[1].name == "g"
    check col.children[2].name == "b"
    check col.children[3].name == "a"
    check col.children[3].value == "1.00"

  test "formats GPU context label for caption-bar process/session switcher":
    let info = pbrFragmentShaderDebugInfo()
    let req = pbrFragmentShaderRequest()
    check shaderContextLabel(info, req) == "GPU: fragment main · px (160, 90) · draw 5"

  test "projects shader steps into standard StateVM, CalltraceVM, and LowLevelCodeVM":
    let store = createReplayDataStore(newMockBackendService().toBackendService())
    let stateVm = createStateVM(store)
    let callVm = createCalltraceVM(store)
    let lowVm = createLowLevelCodeVM(store)
    let info = pbrFragmentShaderDebugInfo()
    let req = pbrFragmentShaderRequest()

    applyShaderStepToStore(store, lowVm, info, req, stepIndex = 6)

    # 1. Standard DebuggerState & Timeline reflect shader step
    check store.debugger.val.location.file == PbrShaderPath
    check store.debugger.val.location.line == 33
    check store.timeline.val.maxRRTicks == 9'u64
    check store.timeline.val.currentRRTicks == 7'u64

    # 2. Standard Variables panel (StateVM) receives structured locals & uniforms
    check store.locals.locals.val.len >= 4
    var foundLo = false
    for v in store.locals.locals.val:
      if v.name == "lo":
        foundLo = true
        check v.typeName == "vec3"
        check v.hasChildren
        check v.children.len == 3
        check v.children[0].name == "r"
        check v.children[0].value == "0.91"
    check foundLo
    check store.locals.globals.val.len == 4 # v_uv, v_normal, u_view_dir, u_light_count

    # 3. Standard CalltraceVM receives shader entry + helper calls
    check store.calltrace.lines.val.len >= 4
    check store.calltrace.lines.val[0].name == "main"
    check store.calltrace.lines.val[0].hasChildren
    check store.calltrace.lines.val[1].name == "sample_albedo"
    check store.calltrace.lines.val[2].name == "eval_point_light"
    check store.calltrace.lines.val[3].name == "tonemap_aces"
    check store.calltrace.args.val.hasKey("shader-call-0")

    # 4. Standard LowLevelCodeVM receives SPIR-V instructions grouped under GLSL lines
    check lowVm.instructions.val.len == info.steps.len
    check lowVm.instructions.val[6].name == "OpFAdd"
    check lowVm.instructions.val[6].highLevelLine == 33
    check lowVm.activeOffset.val == 6'i64
    check lowVm.sourceText.val.hasKey(sourceKey(PbrShaderPath, 33))

    # 5. Stepping forward updates active line, out_color, and active SPIR-V offset
    applyShaderStepToStore(store, lowVm, info, req, stepIndex = 8)
    check store.debugger.val.location.line == 36
    check lowVm.activeOffset.val == 8'i64
    var foundOut = false
    for v in store.locals.locals.val:
      if v.name == "out_color":
        foundOut = true
        check v.value == "vec4(0.80, 0.61, 0.45, 1.00)"
    check foundOut

    lowVm.dispose()
    callVm.dispose()
    stateVm.dispose()
