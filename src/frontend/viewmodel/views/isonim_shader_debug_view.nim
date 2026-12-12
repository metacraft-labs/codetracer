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

when defined(js):
  const ShaderDebugPolishCss = """
/* Desktop GUI Shader Debugger: syntax highlighting + Variables-panel-aligned rows */
.isonim-shader-debug {
  container-type: inline-size;
  background: #1b1b1b;
  color: #f3f3f3;
  font-family: "SpaceGrotesk", sans-serif;
}

.isonim-shader-debug > div:has(.shader-debug-body),
.isonim-shader-debug > div > div:has(> .shader-debug-body) {
  display: flex;
  flex-direction: column;
  flex: 1 1 auto;
  min-height: 0;
}

.isonim-shader-debug .shader-debug-header {
  background: #222222;
  border-bottom: 1px solid #3a3a3a;
  padding: 5px 8px;
}

.isonim-shader-debug .shader-debug-title {
  color: #f3f3f3;
  font-weight: 600;
  font-size: 12px;
  white-space: nowrap;
}

.isonim-shader-debug .shader-debug-context {
  color: #919198;
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 10.5px;
  font-variant-numeric: tabular-nums;
}

.isonim-shader-debug .shader-debug-toolbar {
  display: flex !important;
  align-items: center !important;
  background: #1e1e21;
  border-bottom: 1px solid #333338;
  padding: 4px 8px !important;
  gap: 5px !important;
  box-sizing: border-box;
  overflow: hidden;
}

.isonim-shader-debug .shader-debug-stage {
  color: #8be9fd;
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 10.5px;
  font-weight: 500;
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  flex: 0 1 auto;
}

.isonim-shader-debug .shader-debug-step-label {
  color: #c8c8ce;
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 10.5px;
  font-variant-numeric: tabular-nums;
  margin-right: auto;
  white-space: nowrap;
  flex: 0 0 auto;
}

.isonim-shader-debug .shader-debug-toolbar button {
  display: inline-flex !important;
  align-items: center !important;
  justify-content: center !important;
  min-width: max-content !important;
  width: max-content !important;
  max-width: none !important;
  height: 22px !important;
  padding: 0 9px !important;
  margin: 0 !important;
  border: 1px solid #3a3a3a !important;
  border-radius: 4px !important;
  background: #222222 !important;
  color: #dddddd !important;
  font-family: "SpaceGrotesk", sans-serif !important;
  font-size: 10.5px !important;
  font-weight: 500 !important;
  line-height: 1 !important;
  white-space: nowrap !important;
  text-align: center !important;
  cursor: pointer;
  flex: 0 0 auto !important;
  box-sizing: border-box !important;
}

.isonim-shader-debug .shader-debug-toolbar button:hover {
  background: #333333;
  border-color: #565656;
  color: #ffffff;
}

.isonim-shader-debug .shader-debug-body {
  display: grid;
  grid-template-columns: minmax(0, 1.48fr) minmax(175px, 0.72fr);
  min-height: 0;
  flex: 1 1 auto;
}

/* On narrow docked panes (< 500px), stack Shader Source ABOVE Inspector so
   neither shader code nor variable/register values are ever squished/clipped! */
@container (max-width: 500px) {
  .isonim-shader-debug .shader-debug-body {
    grid-template-columns: minmax(0, 1fr) !important;
    grid-template-rows: minmax(0, 1fr) auto;
  }
  .isonim-shader-debug .shader-debug-source {
    border-right: none !important;
    border-bottom: 1px solid #333338;
  }
}

.isonim-shader-debug .shader-debug-source {
  background: #161616;
  border-right: 1px solid #333338;
  padding: 3px 0;
  max-height: none !important;
  overflow: auto;
}

.isonim-shader-debug .shader-debug-source-line {
  display: grid;
  grid-template-columns: 26px minmax(0, 1fr);
  min-height: 15px;
  line-height: 15px;
  align-items: baseline;
  padding-right: 6px;
}

.isonim-shader-debug .shader-debug-source-line.current {
  background: rgba(129, 140, 248, 0.16);
  box-shadow: inset 2px 0 0 #818cf8;
}

.isonim-shader-debug .shader-debug-line-number {
  padding: 0 5px 0 3px;
  color: #72727a;
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 10px;
  font-variant-numeric: tabular-nums;
  text-align: right;
  user-select: none;
}

.isonim-shader-debug .shader-debug-source-line.current .shader-debug-line-number {
  color: #c7d2fe;
  font-weight: 600;
}

.isonim-shader-debug .shader-debug-line-code {
  font-family: "SpaceMono", "FiraMono", "DejaVu Sans Mono", monospace;
  font-size: 10.25px;
  white-space: pre-wrap;
  overflow-wrap: anywhere;
  overflow: visible;
  color: #f3f3f3;
}

/* Exact CodeTracer dark-theme editor syntax tokens (design_tokens.nim) */
.isonim-shader-debug .shader-tok-keyword  { color: #ff79c6; font-weight: 500; }
.isonim-shader-debug .shader-tok-type     { color: #8be9fd; }
.isonim-shader-debug .shader-tok-function { color: #50fa7b; }
.isonim-shader-debug .shader-tok-number   { color: #bd93f9; font-variant-numeric: tabular-nums; }
.isonim-shader-debug .shader-tok-string   { color: #f1fa8c; }
.isonim-shader-debug .shader-tok-comment  { color: #6272a4; font-style: italic; }
.isonim-shader-debug .shader-tok-preproc  { color: #ffb86c; }
.isonim-shader-debug .shader-tok-punct    { color: #c8c8c8; }
.isonim-shader-debug .shader-tok-plain    { color: #f3f3f3; }

/* Inspector & Variables-panel-aligned value rows (matches state.styl) */
.isonim-shader-debug .shader-debug-inspector {
  background: #1b1b1b;
  padding: 3px 6px 5px 6px;
  overflow: auto;
}

.isonim-shader-debug .shader-debug-instruction {
  display: flex;
  flex-direction: column;
  align-items: flex-start;
  gap: 1px;
  padding: 2px 6px;
  margin-bottom: 4px;
  border-radius: 4px;
  background: #222226;
  border: 1px solid #333338;
}

.isonim-shader-debug .shader-debug-instruction-label {
  color: #8c8c94;
  font-size: 8.5px;
  font-weight: 600;
  letter-spacing: 0.04em;
  text-transform: uppercase;
  flex: 0 0 auto;
}

.isonim-shader-debug .shader-debug-instruction-value {
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 9.5px;
  line-height: 12.5px;
  color: #f3f3f3;
  width: 100%;
  white-space: pre-wrap;
  overflow-wrap: anywhere;
  overflow: visible;
}

.isonim-shader-debug .shader-debug-values-section {
  margin-bottom: 4px;
}

.isonim-shader-debug .shader-debug-values-section:last-child {
  margin-bottom: 0;
}

.isonim-shader-debug .shader-debug-values-title {
  color: #8c8c94;
  font-size: 9px;
  font-weight: 600;
  letter-spacing: 0.04em;
  text-transform: uppercase;
  margin-bottom: 1px;
}

.isonim-shader-debug .shader-debug-values-table {
  display: flex !important;
  flex-direction: column;
  gap: 0;
  border-top: 1px solid #2e2e34;
}

.isonim-shader-debug .shader-debug-value-row {
  display: grid !important;
  grid-template-columns: minmax(0, 1fr) auto;
  row-gap: 0;
  column-gap: 5px;
  padding: 2px 1px 2px 1px;
  border-bottom: 1px solid #26262b;
}

.isonim-shader-debug .shader-debug-value-name,
.isonim-shader-debug .shader-debug-value-type,
.isonim-shader-debug .shader-debug-value-current {
  min-width: 0;
  padding: 0;
  border-bottom: none;
}

/* Matches .value-name / .value-type / value data in Variables panel (state.styl) */
.isonim-shader-debug .shader-debug-value-name {
  color: #f3f3f3;
  font-family: "SpaceGrotesk", sans-serif;
  font-size: 10.5px;
  font-weight: 600;
  line-height: 13px;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.isonim-shader-debug .shader-debug-value-type {
  color: #8be9fd;
  opacity: 0.88;
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 9.5px;
  line-height: 13px;
  text-align: right;
  white-space: nowrap;
}

.isonim-shader-debug .shader-debug-value-current {
  grid-column: 1 / -1;
  color: #bd93f9;
  font-family: "SpaceMono", "FiraMono", monospace;
  font-size: 9.5px;
  line-height: 12.5px;
  font-variant-numeric: tabular-nums;
  white-space: pre-wrap;
  overflow-wrap: anywhere;
  overflow: visible;
}

.isonim-shader-debug .shader-debug-values-empty {
  color: #787882;
  font-size: 11.5px;
  padding: 4px 2px;
}
"""

  proc ensureShaderDebugStyles(css: cstring) {.importjs: """
    (function(css) {
      if (typeof document === 'undefined' || !document.head) return;
      var existing = document.getElementById('ct-shader-debug-polish-css');
      if (existing) {
        if (existing.textContent !== css) existing.textContent = css;
        return;
      }
      var st = document.createElement('style');
      st.id = 'ct-shader-debug-polish-css';
      st.textContent = css;
      document.head.appendChild(st);
    })(#)""".}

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
        button(class = "shader-debug-step-first",
               onclick = onStepFirst(vm)):
          text "First"
        button(class = "shader-debug-step-back",
               onclick = onStepBack(vm)):
          text "Back"
        button(class = "shader-debug-step-forward",
               onclick = onStepForward(vm)):
          text "Step"
        button(class = "shader-debug-step-last",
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
  when defined(js):
    ensureShaderDebugStyles(cstring(ShaderDebugPolishCss))
  var emptySlot, bodySlot: N
  let panel = ui(r):
    tdiv(class = "shader-debug-component isonim-shader-debug"):
      tdiv(class = "shader-debug-header"):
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
