## LAYER RULE — a ViewModel module (`src/frontend/viewmodel/`): it produces
## Monaco token types, never a colour, and imports no view. Pure Nim
## (`std/*` + `./monarch` only): no terminal renderer, no tree-sitter FFI, no
## I/O.
##
## viewmodel/syntax/css_shader_tokens.nim — Stateful line tokenizers for:
##   1. **CSS / SCSS / Less** (`cssTokenizeLine`): selectors (`.class`, `#id`,
##      `:pseudo`, tags, `@at-rules`), property names (`background-color`,
##      `backdrop-filter`, `--custom-var`), functions (`rgba()`, `blur()`,
##      `calc()`, `var()`), hex colors (`#4f46e5`), numeric values + units
##      (`4px`, `0.46`, `100%`, `1.25rem`), strings, `!important`, and multi-line
##      `/* ... */` comments.
##   2. **Shaders — GLSL / WGSL / HLSL** (`shaderTokenizeLine`): preprocessor
##      directives (`#version`), WGSL `@stage`/`@location` attributes, keywords,
##      vector/matrix/sampler types, `gl_*` builtins, function calls, swizzles,
##      numbers, strings, and comments.
##
## Both emit standard Monaco token types (`MonarchToken`) that resolve through
## `token_class.classForMonacoToken` to the CodeTracer editor theme palette,
## ensuring high-contrast, cohesive colors across `Source` and `Shader Debug`.

import std/[strutils]

import ./monarch

type
  CssLineState* = object
    inBlockComment*: bool
    braceDepth*: int
    inValue*: bool
    parenDepth*: int

  ShaderLineState* = object
    inBlockComment*: bool

func encodeCssState*(s: CssLineState): string =
  (if s.inBlockComment: "1" else: "0") & ":" & $s.braceDepth & ":" &
    (if s.inValue: "1" else: "0") & ":" & $s.parenDepth

func decodeCssState*(s: string): CssLineState =
  let parts = s.split(':')
  if parts.len >= 4:
    result.inBlockComment = parts[0] == "1"
    try: result.braceDepth = parseInt(parts[1])
    except ValueError: discard
    result.inValue = parts[2] == "1"
    try: result.parenDepth = parseInt(parts[3])
    except ValueError: discard

func encodeShaderState*(s: ShaderLineState): string =
  if s.inBlockComment: "1" else: "0"

func decodeShaderState*(s: string): ShaderLineState =
  ShaderLineState(inBlockComment: s == "1")

func isIdentStart(c: char): bool =
  c in {'a' .. 'z', 'A' .. 'Z', '_', '-'}

func isIdentCont(c: char): bool =
  c in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_', '-'}

func isHexDigit(c: char): bool =
  c in {'0' .. '9', 'a' .. 'f', 'A' .. 'F'}

func addTok(toks: var seq[MonarchToken]; start: int; kind: string) =
  if toks.len > 0 and toks[^1].start == start:
    toks[^1].tokenType = kind
  elif toks.len == 0 or toks[^1].tokenType != kind:
    toks.add MonarchToken(start: start, tokenType: kind)

const
  CssValueKeywords = [
    "auto", "none", "inherit", "initial", "unset", "revert", "transparent",
    "currentcolor", "block", "inline", "inline-block", "flex", "inline-flex",
    "grid", "inline-grid", "contents", "table", "relative", "absolute",
    "fixed", "sticky", "static", "hidden", "visible", "scroll", "clip",
    "solid", "dashed", "dotted", "double", "groove", "ridge", "inset",
    "outset", "center", "left", "right", "top", "bottom", "middle",
    "baseline", "stretch", "start", "end", "flex-start", "flex-end",
    "space-between", "space-around", "space-evenly", "row", "column",
    "row-reverse", "column-reverse", "wrap", "nowrap", "pointer", "default",
    "text", "move", "grab", "grabbing", "not-allowed", "crosshair", "bold",
    "bolder", "lighter", "normal", "italic", "oblique", "underline",
    "line-through", "uppercase", "lowercase", "capitalize", "ellipsis",
    "pre", "pre-wrap", "break-word", "anywhere", "ease", "ease-in",
    "ease-out", "ease-in-out", "linear", "step-start", "step-end",
    "forwards", "backwards", "both", "infinite", "alternate", "running",
    "paused", "cover", "contain", "no-repeat", "repeat", "repeat-x",
    "repeat-y", "border-box", "content-box", "padding-box", "monospace",
    "sans-serif", "serif", "system-ui", "from", "to", "and", "not", "only",
    "screen", "print", "all", "important", "transform", "opacity", "color",
    "background", "background-color", "border-color", "filter", "box-shadow",
    "width", "height", "visibility"
  ]

  ShaderKeywords = [
    "uniform", "in", "out", "inout", "layout", "location", "binding", "set",
    "const", "flat", "smooth", "noperspective", "varying", "attribute",
    "precision", "highp", "mediump", "lowp", "void", "return", "if", "else",
    "for", "while", "do", "switch", "case", "default", "break", "continue",
    "discard", "struct", "fn", "let", "var", "override", "alias", "true",
    "false", "buffer", "shared", "coherent", "volatile", "restrict",
    "readonly", "writeonly", "centroid", "sample", "patch", "invariant",
    "precise", "cbuffer", "tbuffer", "register", "packoffset", "static",
    "inline", "loop", "unroll", "branch", "flatten"
  ]

  ShaderTypes = [
    "float", "double", "int", "uint", "bool", "half",
    "f32", "f16", "i32", "u32", "i64", "u64",
    "vec2", "vec3", "vec4", "dvec2", "dvec3", "dvec4",
    "ivec2", "ivec3", "ivec4", "uvec2", "uvec3", "uvec4",
    "bvec2", "bvec3", "bvec4",
    "mat2", "mat3", "mat4", "mat2x2", "mat2x3", "mat2x4",
    "mat3x2", "mat3x3", "mat3x4", "mat4x2", "mat4x3", "mat4x4",
    "mat2x2f", "mat3x3f", "mat4x4f", "vec2f", "vec3f", "vec4f",
    "vec2i", "vec3i", "vec4i", "vec2u", "vec3u", "vec4u",
    "float2", "float3", "float4", "half2", "half3", "half4",
    "int2", "int3", "int4", "uint2", "uint3", "uint4",
    "float2x2", "float3x3", "float4x4",
    "sampler", "sampler1D", "sampler2D", "sampler3D", "samplerCube",
    "sampler2DShadow", "sampler2DArray", "samplerBuffer", "image2D",
    "texture_2d", "texture_3d", "texture_cube", "texture_storage_2d",
    "Texture2D", "SamplerState", "RWTexture2D"
  ]

func inWordList(word: string; list: openArray[string]): bool =
  for item in list:
    if item == word:
      return true
  false

func looksLikeSelectorHeader(line: string; fromPos: int): bool =
  ## Inside a nested block (`@media`, `@keyframes`, SCSS), detect whether the
  ## current statement opens a child `{` block (so we colour it as a selector
  ## rather than a property declaration).
  var i = fromPos
  var inStr = '\0'
  while i < line.len:
    let c = line[i]
    if inStr != '\0':
      if c == '\\' and i + 1 < line.len: inc i, 2; continue
      if c == inStr: inStr = '\0'
      inc i; continue
    if c in {'"', '\''}:
      inStr = c
      inc i; continue
    if c == '/' and i + 1 < line.len and line[i + 1] == '/':
      break
    if c == '/' and i + 1 < line.len and line[i + 1] == '*':
      let close = line.find("*/", i + 2)
      if close < 0: break
      i = close + 2; continue
    if c == '{':
      return true
    if c == ';':
      return false
    inc i
  false

proc cssTokenizeLine*(line: string; state: var CssLineState): seq[MonarchToken] =
  ## Tokenize one CSS / SCSS / Less line into Monaco token scopes with
  ## multi-line block-comment, brace-depth, and property/value state.
  let n = line.len
  if n == 0:
    return @[]
  var i = 0
  var selectorLine = (state.braceDepth == 0) or
                     ((not state.inValue) and looksLikeSelectorHeader(line, 0))
  var inAttrBracket = false

  while i < n:
    # Continue multi-line /* ... */ comment
    if state.inBlockComment:
      result.addTok(i, "comment.css")
      let close = line.find("*/", i)
      if close < 0:
        return
      i = close + 2
      state.inBlockComment = false
      continue

    let c = line[i]
    # Whitespace
    if c in {' ', '\t', '\r'}:
      result.addTok(i, "")
      while i < n and line[i] in {' ', '\t', '\r'}:
        inc i
      continue

    # Comments: /* ... */ and // ...
    if c == '/' and i + 1 < n and line[i + 1] == '*':
      result.addTok(i, "comment.css")
      let close = line.find("*/", i + 2)
      if close < 0:
        state.inBlockComment = true
        return
      i = close + 2
      continue
    if c == '/' and i + 1 < n and line[i + 1] == '/':
      result.addTok(i, "comment.css")
      return

    # Strings
    if c in {'"', '\''}:
      let q = c
      result.addTok(i, "string.css")
      inc i
      while i < n:
        if line[i] == '\\' and i + 1 < n:
          inc i, 2
        elif line[i] == q:
          inc i
          break
        else:
          inc i
      continue

    # Braces
    if c == '{':
      result.addTok(i, "delimiter.bracket.css")
      inc state.braceDepth
      state.inValue = false
      selectorLine = looksLikeSelectorHeader(line, i + 1)
      inc i
      continue
    if c == '}':
      result.addTok(i, "delimiter.bracket.css")
      state.braceDepth = max(0, state.braceDepth - 1)
      state.inValue = false
      selectorLine = (state.braceDepth == 0) or
                     looksLikeSelectorHeader(line, i + 1)
      inc i
      continue

    # Parentheses & square brackets
    if c == '(':
      result.addTok(i, "delimiter.bracket.css")
      inc state.parenDepth
      inc i
      continue
    if c == ')':
      result.addTok(i, "delimiter.bracket.css")
      state.parenDepth = max(0, state.parenDepth - 1)
      inc i
      continue
    if c == '[':
      result.addTok(i, "delimiter.bracket.css")
      inAttrBracket = true
      inc i
      continue
    if c == ']':
      result.addTok(i, "delimiter.bracket.css")
      inAttrBracket = false
      inc i
      continue

    # Semicolon ends property value
    if c == ';':
      result.addTok(i, "delimiter.css")
      state.inValue = false
      selectorLine = (state.braceDepth == 0) or
                     looksLikeSelectorHeader(line, i + 1)
      inc i
      continue

    # Comma
    if c == ',':
      result.addTok(i, "delimiter.css")
      inc i
      continue

    # At-rules: @media, @keyframes, @supports, @layer, @import
    if c == '@':
      result.addTok(i, "namespace.css")
      inc i
      while i < n and isIdentCont(line[i]):
        inc i
      continue

    # !important
    if c == '!':
      let start = i
      inc i
      while i < n and line[i] in {'a' .. 'z', 'A' .. 'Z'}:
        inc i
      result.addTok(start, "keyword.css")
      continue

    # Selector mode vs Declaration mode
    let inDecl = state.braceDepth > 0 and not selectorLine

    # Colon: pseudo-class/element in selector mode, property separator in decl mode
    if c == ':':
      if not inDecl or state.inValue:
        let start = i
        if i + 1 < n and line[i + 1] == ':':
          inc i, 2
        else:
          inc i
        if i < n and isIdentStart(line[i]):
          while i < n and isIdentCont(line[i]):
            inc i
          result.addTok(start, "namespace.css")
        else:
          result.addTok(start, "delimiter.css")
      else:
        result.addTok(i, "delimiter.css")
        state.inValue = true
        inc i
      continue

    # Hash: #id selector OR #hex color literal in value
    if c == '#':
      let start = i
      inc i
      if inDecl and state.inValue:
        while i < n and isHexDigit(line[i]):
          inc i
        # Color hex literals (#4f46e5, #fff, #1b1b1b) -> rose-coral accent
        result.addTok(start, "regexp.css")
      else:
        while i < n and isIdentCont(line[i]):
          inc i
        # #id selector -> crisp teal
        result.addTok(start, "type.css")
      continue

    # Class selector (.card, .ct-btn) or decimal number (.5rem)
    if c == '.':
      if i + 1 < n and line[i + 1] in {'0' .. '9'}:
        let start = i
        inc i
        while i < n and line[i] in {'0' .. '9'}:
          inc i
        if i < n and (line[i] == '%' or line[i] in {'a' .. 'z', 'A' .. 'Z'}):
          if line[i] == '%': inc i
          else:
            while i < n and line[i] in {'a' .. 'z', 'A' .. 'Z'}: inc i
        result.addTok(start, "number.css")
        continue
      if not inDecl and i + 1 < n and isIdentStart(line[i + 1]):
        let start = i
        inc i
        while i < n and isIdentCont(line[i]):
          inc i
        # .class selector -> warm gold-amber
        result.addTok(start, "metatag.css")
        continue
      result.addTok(i, "delimiter.css")
      inc i
      continue

    # Numbers + CSS units (4px, 0.46, 100%, -1.5rem, 135deg, 200ms)
    if c in {'0' .. '9'} or
       (c in {'-', '+'} and i + 1 < n and
        (line[i + 1] in {'0' .. '9'} or
         (line[i + 1] == '.' and i + 2 < n and line[i + 2] in {'0' .. '9'})) and
        (inDecl and state.inValue)):
      let start = i
      if c in {'-', '+'}: inc i
      while i < n and line[i] in {'0' .. '9'}: inc i
      if i < n and line[i] == '.' and i + 1 < n and line[i + 1] in {'0' .. '9'}:
        inc i
        while i < n and line[i] in {'0' .. '9'}: inc i
      if i < n and line[i] == '%':
        inc i
      elif i < n and line[i] in {'a' .. 'z', 'A' .. 'Z'}:
        while i < n and line[i] in {'a' .. 'z', 'A' .. 'Z'}: inc i
      result.addTok(start, "number.css")
      continue

    # Identifiers: properties, functions, custom properties, tags, keywords
    if isIdentStart(c):
      let start = i
      while i < n and isIdentCont(line[i]):
        inc i
      let word = line[start ..< i]
      let lower = word.toLowerAscii()
      let isFunc = i < n and line[i] == '('
      if isFunc:
        # CSS functions: rgba(), blur(), calc(), var(), linear-gradient()
        result.addTok(start, "support.function.css")
      elif word.startsWith("--"):
        # CSS custom property (`--surface-card`)
        result.addTok(start, "attribute.name.css")
      elif inAttrBracket:
        result.addTok(start, "attribute.name.css")
      elif inDecl and not state.inValue:
        # CSS property name (`background-color`, `backdrop-filter`, `border-radius`)
        result.addTok(start, "attribute.name.css")
      elif inDecl and state.inValue:
        if inWordList(lower, CssValueKeywords):
          result.addTok(start, "string.css")
        else:
          result.addTok(start, "identifier.css")
      else:
        # Selector tag or media-query feature/keyword
        if state.parenDepth > 0:
          # Inside `@media (min-width: 800px)`
          var look = i
          while look < n and line[look] in {' ', '\t'}: inc look
          if look < n and line[look] == ':':
            result.addTok(start, "attribute.name.css")
          elif inWordList(lower, CssValueKeywords):
            result.addTok(start, "keyword.css")
          else:
            result.addTok(start, "tag.css")
        elif inWordList(lower, ["and", "not", "only", "screen", "print", "from", "to"]):
          result.addTok(start, "keyword.css")
        else:
          result.addTok(start, "tag.css")
      continue

    # Operators / combinators
    if c in {'>', '+', '~', '*', '=', '/', '|', '^', '$'}:
      result.addTok(i, "operator.css")
      inc i
      continue

    result.addTok(i, "delimiter.css")
    inc i

proc shaderTokenizeLine*(line: string;
                         state: var ShaderLineState): seq[MonarchToken] =
  ## Tokenize one GLSL / WGSL / HLSL shader line into Monaco token scopes.
  let n = line.len
  if n == 0:
    return @[]
  var i = 0
  var prevWasDot = false

  while i < n:
    if state.inBlockComment:
      result.addTok(i, "comment.glsl")
      let close = line.find("*/", i)
      if close < 0:
        return
      i = close + 2
      state.inBlockComment = false
      continue

    let c = line[i]
    if c in {' ', '\t', '\r'}:
      result.addTok(i, "")
      while i < n and line[i] in {' ', '\t', '\r'}: inc i
      continue

    # Comments
    if c == '/' and i + 1 < n and line[i + 1] == '/':
      result.addTok(i, "comment.glsl")
      return
    if c == '/' and i + 1 < n and line[i + 1] == '*':
      result.addTok(i, "comment.glsl")
      let close = line.find("*/", i + 2)
      if close < 0:
        state.inBlockComment = true
        return
      i = close + 2
      continue

    # Preprocessor directives: #version, #define, #include, #extension
    if c == '#':
      let start = i
      inc i
      while i < n and line[i] in {'a' .. 'z', 'A' .. 'Z', '_'}: inc i
      result.addTok(start, "metatag.glsl")
      prevWasDot = false
      continue

    # WGSL attributes: @fragment, @vertex, @location, @binding, @group
    if c == '@':
      let start = i
      inc i
      while i < n and line[i] in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'}: inc i
      result.addTok(start, "tag.glsl")
      prevWasDot = false
      continue

    # Strings
    if c in {'"', '\''}:
      let q = c
      result.addTok(i, "string.glsl")
      inc i
      while i < n:
        if line[i] == '\\' and i + 1 < n: inc i, 2
        elif line[i] == q: inc i; break
        else: inc i
      prevWasDot = false
      continue

    # Numbers (int, hex, float, scientific, f/u suffix)
    if c in {'0' .. '9'} or
       (c == '.' and i + 1 < n and line[i + 1] in {'0' .. '9'}):
      let start = i
      if c == '0' and i + 1 < n and line[i + 1] in {'x', 'X'}:
        inc i, 2
        while i < n and isHexDigit(line[i]): inc i
      else:
        while i < n and line[i] in {'0' .. '9'}: inc i
        if i < n and line[i] == '.':
          inc i
          while i < n and line[i] in {'0' .. '9'}: inc i
        if i < n and line[i] in {'e', 'E'}:
          inc i
          if i < n and line[i] in {'+', '-'}: inc i
          while i < n and line[i] in {'0' .. '9'}: inc i
      if i < n and line[i] in {'f', 'F', 'u', 'U', 'i', 'I', 'h', 'H'}:
        inc i
      result.addTok(start, "number.glsl")
      prevWasDot = false
      continue

    # Identifiers, keywords, types, builtins, functions, swizzles
    if c in {'a' .. 'z', 'A' .. 'Z', '_'}:
      let start = i
      while i < n and line[i] in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'}:
        inc i
      let word = line[start ..< i]
      var look = i
      while look < n and line[look] in {' ', '\t'}: inc look
      let isCall = look < n and line[look] == '('
      if prevWasDot:
        result.addTok(start, "attribute.name.glsl")
      elif word.startsWith("gl_") or word.startsWith("SV_"):
        result.addTok(start, "namespace.glsl")
      elif inWordList(word, ShaderKeywords):
        result.addTok(start, "keyword.glsl")
      elif inWordList(word, ShaderTypes):
        result.addTok(start, "type.glsl")
      elif isCall:
        result.addTok(start, "support.function.glsl")
      elif word.len > 0 and word[0] in {'A' .. 'Z'}:
        result.addTok(start, "type.identifier.glsl")
      else:
        result.addTok(start, "identifier.glsl")
      prevWasDot = false
      continue

    # Brackets & delimiters & operators
    if c in {'(', ')', '{', '}', '[', ']'}:
      result.addTok(i, "delimiter.bracket.glsl")
      prevWasDot = false
      inc i
      continue
    if c == '.':
      result.addTok(i, "delimiter.glsl")
      prevWasDot = true
      inc i
      continue
    if c in {',', ';', ':'}:
      result.addTok(i, "delimiter.glsl")
      prevWasDot = false
      inc i
      continue
    if c in {'+', '-', '*', '/', '%', '=', '!', '<', '>', '&', '|', '^', '~', '?'}:
      result.addTok(i, "operator.glsl")
      prevWasDot = false
      inc i
      continue

    result.addTok(i, "delimiter.glsl")
    prevWasDot = false
    inc i

func looksLikeCssSource*(lines: openArray[string]; stageHint = ""): bool =
  ## Auto-detect whether `Shader Debug` source lines represent CSS / UI
  ## compositing rules rather than GLSL/WGSL/HLSL shader code.
  let hint = stageHint.toLowerAscii()
  if "css" in hint or "style" in hint or "dom" in hint or "compositor" in hint:
    return true
  var cssScore = 0
  var shaderScore = 0
  for raw in lines:
    let s = raw.strip()
    if s.len == 0: continue
    if s.startsWith("#version") or s.startsWith("layout(") or
       s.startsWith("uniform ") or s.startsWith("void main") or
       s.startsWith("@fragment") or s.startsWith("@vertex") or
       s.startsWith("fn ") or "vec4" in s or "vec3" in s or
       "gl_Frag" in s or "gl_Position" in s or "sampler2D" in s:
      inc shaderScore, 3
    if s.startsWith("@media") or s.startsWith("@keyframes") or
       s.startsWith("@layer") or s.startsWith("/*") or
       (s.startsWith(".") and s.endsWith("{")) or
       "background-color:" in s or "backdrop-filter:" in s or
       "border-radius:" in s or "rgba(" in s or "px;" in s or
       "rem;" in s or "!important" in s or "var(--" in s or
       ":hover" in s or "::before" in s:
      inc cssScore, 2
  cssScore > shaderScore
