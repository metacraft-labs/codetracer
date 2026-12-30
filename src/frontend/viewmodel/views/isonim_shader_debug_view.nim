## IsoNim DOM-rendering view for the visual replay Shader Debugger panel.

import std/[options, sets, strformat, strutils]

import isonim/core/[computation, signals]
import isonim/dsl/[ui, components]
import isonim/testing/mock_dom

import ../viewmodels/shader_debug_vm
import ../viewmodels/visual_replay_client

# The generic procs expand the DSL at their instantiation site.
export signals, computation, components

# ---------------------------------------------------------------------------
# Shader syntax highlighter (GLSL / WGSL / HLSL / SPIR-V) using CodeTracer's
# design-system editor syntax palette (`design_tokens.nim`).
# ---------------------------------------------------------------------------

type
  ShaderTokenKind* = enum
    stkPlain = "plain"
    stkKeyword = "keyword"
    stkType = "type"
    stkFunction = "function"
    stkNumber = "number"
    stkString = "string"
    stkComment = "comment"
    stkPreproc = "preproc"
    stkPunct = "punct"

  ShaderToken* = object
    kind*: ShaderTokenKind
    text*: string

const
  ShaderKeywords = toHashSet([
    "void", "fn", "let", "var", "const", "uniform", "in", "out", "inout",
    "layout", "location", "binding", "set", "struct", "return", "if", "else",
    "for", "while", "do", "switch", "case", "default", "discard", "break",
    "continue", "true", "false", "flat", "smooth", "noperspective", "centroid",
    "precision", "highp", "mediump", "lowp", "varying", "attribute", "buffer",
    "shared", "coherent", "readonly", "writeonly", "invariant", "override",
    "alias", "workgroup", "private", "storage", "function", "loop", "cbuffer",
    "register", "packoffset", "static", "groupshared", "OpFunction", "OpReturn",
    "OpStore", "OpLoad", "OpVariable", "OpCompositeConstruct", "OpFMul",
    "OpFAdd", "OpFSub", "OpDot", "OpSampledImage", "OpImageSampleImplicitLod",
  ])

  ShaderTypes = toHashSet([
    "float", "double", "int", "uint", "bool", "half",
    "vec2", "vec3", "vec4", "dvec2", "dvec3", "dvec4",
    "ivec2", "ivec3", "ivec4", "uvec2", "uvec3", "uvec4",
    "bvec2", "bvec3", "bvec4",
    "mat2", "mat3", "mat4", "mat2x2", "mat2x3", "mat2x4",
    "mat3x2", "mat3x3", "mat3x4", "mat4x2", "mat4x3", "mat4x4",
    "sampler", "sampler1D", "sampler2D", "sampler3D", "samplerCube",
    "sampler2DShadow", "sampler2DArray", "isampler2D", "usampler2D",
    "f16", "f32", "i32", "u32", "vec2f", "vec3f", "vec4f",
    "vec2i", "vec3i", "vec4i", "vec2u", "vec3u", "vec4u",
    "mat2x2f", "mat3x3f", "mat4x4f", "texture_2d", "texture_cube",
    "float2", "float3", "float4", "float2x2", "float3x3", "float4x4",
    "int2", "int3", "int4", "uint2", "uint3", "uint4", "Texture2D", "SamplerState",
  ])

proc isIdentStart(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '_', '@', '%'}

proc isIdentCont(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc tokenizeShaderLine*(line: string): seq[ShaderToken] =
  ## Pure single-line tokenizer for GLSL/WGSL/HLSL/SPIR-V shader listings.
  ## Concatenating all returned tokens reproduces `line` verbatim.
  let n = line.len
  var i = 0
  while i < n:
    let c = line[i]
    # Whitespace run
    if c in {' ', '\t'}:
      let start = i
      while i < n and line[i] in {' ', '\t'}: inc i
      result.add ShaderToken(kind: stkPlain, text: line[start ..< i])
      continue
    # Line comment (`// ...` or SPIR-V `; ...`)
    if (c == '/' and i + 1 < n and line[i + 1] == '/') or c == ';':
      if c == '/' or (c == ';' and (i == 0 or line[i - 1] in {' ', '\t'})):
        result.add ShaderToken(kind: stkComment, text: line[i ..< n])
        break
    # Block comment fragment (`/* ... */`)
    if c == '/' and i + 1 < n and line[i + 1] == '*':
      let start = i
      i += 2
      while i + 1 < n and not (line[i] == '*' and line[i + 1] == '/'):
        inc i
      if i + 1 < n: i += 2
      else: i = n
      result.add ShaderToken(kind: stkComment, text: line[start ..< i])
      continue
    # Preprocessor directive (`#version`, `#define`, ...)
    if c == '#':
      let start = i
      inc i
      while i < n and line[i] in {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
        inc i
      result.add ShaderToken(kind: stkPreproc, text: line[start ..< i])
      continue
    # String literal
    if c == '"' or c == '\'':
      let quote = c
      let start = i
      inc i
      while i < n and line[i] != quote:
        if line[i] == '\\' and i + 1 < n: inc i
        inc i
      if i < n: inc i
      result.add ShaderToken(kind: stkString, text: line[start ..< i])
      continue
    # Numeric literal
    if c in {'0'..'9'} or (c == '.' and i + 1 < n and line[i + 1] in {'0'..'9'}):
      let start = i
      if c == '0' and i + 1 < n and line[i + 1] in {'x', 'X'}:
        i += 2
        while i < n and line[i] in {'0'..'9', 'a'..'f', 'A'..'F', 'u', 'U'}: inc i
      else:
        while i < n and line[i] in {'0'..'9', '.', 'e', 'E', 'f', 'F', 'u', 'U', 'h', 'H'}:
          if line[i] in {'e', 'E'} and i + 1 < n and line[i + 1] in {'+', '-'}:
            i += 2
          else:
            inc i
      result.add ShaderToken(kind: stkNumber, text: line[start ..< i])
      continue
    # Identifier / keyword / type / function call / WGSL attribute (`@fragment`)
    if isIdentStart(c):
      let start = i
      inc i
      while i < n and isIdentCont(line[i]): inc i
      let word = line[start ..< i]
      var look = i
      while look < n and line[look] == ' ': inc look
      let kind =
        if word.startsWith("@"): stkPreproc
        elif word in ShaderKeywords: stkKeyword
        elif word in ShaderTypes: stkType
        elif look < n and line[look] == '(': stkFunction
        else: stkPlain
      result.add ShaderToken(kind: kind, text: word)
      continue
    # Punctuation / operator
    let start = i
    inc i
    result.add ShaderToken(kind: stkPunct, text: line[start ..< i])

proc displayIf(cond: bool): string =
  if cond: "block" else: "none"

proc sourceLineClass(vm: ShaderDebugVM; lineNumber: int): string =
  if vm.currentSourceLine() == lineNumber:
    "shader-debug-source-line current"
  else:
    "shader-debug-source-line"

proc onStepBack(vm: ShaderDebugVM): proc() =
  result = proc() = vm.stepBackward()

proc onStepForward(vm: ShaderDebugVM): proc() =
  result = proc() = vm.stepForward()

proc onStepFirst(vm: ShaderDebugVM): proc() =
  result = proc() = vm.stepFirst()

proc onStepLast(vm: ShaderDebugVM): proc() =
  result = proc() = vm.stepLast()

proc renderShaderValueRow[R, N](r: R; value: proc(): VisualReplayShaderValue): N =
  ui(r):
    tdiv(class = "shader-debug-value-row"):
      span(class = "shader-debug-value-name"):
        text value().name
      span(class = "shader-debug-value-type"):
        text value().valueType
      span(class = "shader-debug-value-current"):
        text value().value

proc renderShaderValues[R, N](r: R; title, emptyText, tableClass: string;
                              values: proc(): seq[VisualReplayShaderValue]): N =
  ## One "Variables" / "Registers" section of the current step: its rows, or
  ## the empty line when the step has none.
  var slot: N
  let section = ui(r):
    tdiv(class = "shader-debug-values-section"):
      tdiv(class = "shader-debug-values-title"):
        text title
      tdiv(ref = slot):
        discard
  let emptyBody = proc(): N =
    ui(r):
      tdiv(class = "shader-debug-values-empty"):
        text emptyText
  let tableBody = proc(): N =
    var table: N
    let t = ui(r):
      tdiv(class = tableClass, ref = table):
        discard
    indexEach[VisualReplayShaderValue, R, N](r, table, values,
      proc(value: proc(): VisualReplayShaderValue; index: int): N =
        renderShaderValueRow[R, N](r, value))
    t
  show(r, slot, proc(): bool = values().len == 0, emptyBody, tableBody)
  section

proc renderShaderDebugBody[R, N](r: R; vm: ShaderDebugVM): N =
  ## The toolbar, the shader source and the current step's inspector, shown
  ## while a shader trace is loaded.
  mixin appendChild, clearChildren, createElement, setAttribute, createTextNode
  var source, inspector: N
  let body = ui(r):
    tdiv:
      tdiv(class = "shader-debug-toolbar"):
        span(class = "shader-debug-stage"):
          text stageText(vm)
        span(class = "shader-debug-step-label"):
          text stepText(vm)
        button(class = "shader-debug-step-first", title = "First step",
               onclick = onStepFirst(vm)):
          text "First"
        button(class = "shader-debug-step-back", title = "Step back",
               onclick = onStepBack(vm)):
          text "Back"
        button(class = "shader-debug-step-forward", title = "Step forward",
               onclick = onStepForward(vm)):
          text "Step"
        button(class = "shader-debug-step-last", title = "Last step",
               onclick = onStepLast(vm)):
          text "Last"
      tdiv(class = "shader-debug-body"):
        tdiv(class = "shader-debug-source", ref = source):
          discard
        tdiv(class = "shader-debug-inspector", ref = inspector):
          discard
  indexEach[string, R, N](r, source,
    proc(): seq[string] = sourceLinesOf(vm),
    proc(line: proc(): string; index: int): N =
      var codeEl: N
      let row = ui(r):
        tdiv(class = sourceLineClass(vm, index + 1)):
          span(class = "shader-debug-line-number"):
            text lineNumberText(index + 1)
          code(class = "shader-debug-line-code", ref = codeEl):
            discard
      createEffect proc() =
        r.clearChildren(codeEl)
        let tokens = tokenizeShaderLine(line())
        for tok in tokens:
          let sp = r.createElement("span")
          r.setAttribute(sp, "class", "shader-tok-" & $tok.kind)
          r.appendChild(sp, r.createTextNode(tok.text))
          r.appendChild(codeEl, sp)
      row)
  show(r, inspector,
    proc(): bool = vm.currentStep().isSome,
    proc(): N =
      var sections: N
      let current = ui(r):
        tdiv(ref = sections):
          tdiv(class = "shader-debug-instruction"):
            span(class = "shader-debug-instruction-label"):
              text "Instruction"
            span(class = "shader-debug-instruction-value"):
              text instructionText(vm)
      let variables: N = renderShaderValues[R, N](r, "Variables",
        "No variables", "shader-debug-values-table shader-debug-variables-table",
        proc(): seq[VisualReplayShaderValue] = variablesOf(vm))
      let registers: N = renderShaderValues[R, N](r, "Registers",
        "No registers", "shader-debug-values-table shader-debug-registers-table",
        proc(): seq[VisualReplayShaderValue] = registersOf(vm))
      r.appendChild(sections, variables)
      r.appendChild(sections, registers)
      current)
  body

proc renderShaderDebugPanel*[R, N](r: R; vm: ShaderDebugVM): N =
  ## The Shader Debugger panel, under any renderer (Shared-DOM-Front-Ends
  ## D3); every region follows the ViewModel reactively, so a loaded trace or
  ## a step redraws in place. The panel host (`ui/panel_host`) mounts it.
  var emptySlot, bodySlot: N
  let panel = ui(r):
    tdiv(class = "shader-debug-component isonim-shader-debug"):
      # ONE MESSAGE IN AN EMPTY PANEL (D-78, part89): while the centred
      # hint shows, the title bar (the panel's name and "nothing selected")
      # is not drawn, so the hint is the panel's one message.
      tdiv(class = "shader-debug-header", display = displayIf(not showsEmptyHint(vm))):
        span(class = "shader-debug-title"):
          text ShaderDebugHeading
        span(class = "shader-debug-context"):
          text contextText(vm)
      tdiv(class = "shader-debug-loading", display = displayIf(vm.loading.val)):
        text ShaderDebugLoadingText
      tdiv(class = "shader-debug-error", display = displayIf(vm.error.val.len > 0)):
        text vm.error.val
      tdiv(ref = emptySlot):
        discard
      tdiv(ref = bodySlot):
        discard
  show(r, emptySlot,
    proc(): bool = showsEmptyHint(vm),
    proc(): N =
      ui(r):
        tdiv(class = "shader-debug-empty"):
          text ShaderDebugEmptyText)
  show(r, bodySlot,
    proc(): bool = vm.debugInfo.val.isSome,
    proc(): N = renderShaderDebugBody[R, N](r, vm))
  panel
