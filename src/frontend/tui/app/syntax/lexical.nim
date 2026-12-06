## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule. This module reaches `std/*` and
## its own siblings and nothing else — in particular NOT `isonim_tui` and not
## the tree-sitter runtime — so a front-end that links no terminal renderer
## (GPUI's editor, PLAT-47 B1) classifies source with exactly the code the
## terminal does.
##
## app/syntax/lexical.nim — PLAT-47. The desktop's tokenizers, by path: which
## Monaco tokenizer lexes a file (`lexerForPath`), its tokens per line with the
## state running on from line to line (`monacoLineTokens`), the state each
## line of a window STARTS in (`lexerContexts`, `LexerContextCache`), and a
## line as classified runs of its own text (`tokenRuns`).
##
## Split out of `highlighter.nim`, which re-exports it: the terminal's cell
## spans (`lexicalLineSpans`) and GPUI's text runs are two renderings of one
## classification — `monacoLineTokens` resolved through
## `editor_theme.classForMonacoToken` — so the two editors cannot colour one
## token differently.

import std/[strutils]

import ./token_class
import ./monarch
import ./json_tokens
import ./asm_tokens
import ./css_shader_tokens
import ../theme/editor_theme

export token_class, css_shader_tokens

func textChecksum*(lines: seq[string]): uint32
  ## A cheap FNV-1a over lines and their boundaries (defined below).

type
  GrammarId* = enum
    ## Which of the eleven vendored grammars a path selects, or neither of the
    ## two fallbacks.
    giNone
    giNim
    giAiken
    giCairo
    giCadence
    giCircom
    giLeo
    giMasm
    giMoveOnAptos
    giSway
    giTolk
    giToml         ## TOML: `.toml`, and the lock files written in it

  LexerId* = enum
    ## Which of the desktop's Monaco tokenizers a path selects when no grammar
    ## claims it (see "Tier 2" below; `monacoLanguageOf` names each one's
    ## Monaco language).
    lxNone
    lxPython
    lxRust         ## Rust, and Noir — the desktop's editor opens `.nr` as Rust
    lxC
    lxCpp
    lxGo
    lxJavaScript
    lxTypeScript
    lxJava
    lxRuby
    lxShell
    lxJson
    lxYaml
    lxMarkdown
    lxIni
    lxToml         ## TOML for a medium without tree-sitter (GPUI): this
                   ## module's own line tokenizer (`tomlLineTokens`) — Monaco
                   ## has none. `lexerForPath` never answers it;
                   ## `lineLexerForPath` does.
    lxNim          ## CodeTracer's own Monarch definition, the desktop's Nim
                   ## colouring (the desktop's shared editor; no extension
                   ## selects it here — the terminal has the Nim grammar)
    lxAsm          ## Assembly / disassembly (`ViewInstructions`, `.low-level-code`,
                   ## `.asm` / `.s` files in the shared editor)
    lxCss          ## CSS / SCSS / Less stylesheets and UI compositing rules
    lxShader       ## GLSL / WGSL / HLSL GPU shaders (and Shader Debug)
    lxSolidity     ## Desktop SharedEditor Monarch definitions (`web3Languages.js`):
    lxCairo        ## not in `LexerExtensions` so the terminal keeps its vendored
    lxMove         ## tree-sitter grammars while the desktop SharedEditor colours
    lxCircom       ## `.sol`, `.cairo`, `.move`, `.circom`, `.leo`, `.masm`,
    lxLeo          ## `.sw`, `.ak`, `.cdc`, and `.tolk` natively.
    lxMasm
    lxSway
    lxAiken
    lxCadence
    lxTolk
    lxPhp          ## Desktop SharedEditor Monarch definitions (`webLanguages.js`):
    lxElixir       ## `.php` / `.phtml` and `.ex` / `.exs` / `.heex`.

const GrammarExtensions*: seq[(string, GrammarId)] = @[
  (".nim", giNim), (".nims", giNim), (".nimble", giNim),
  (".ak", giAiken),
  (".cairo", giCairo),
  (".cdc", giCadence),
  (".circom", giCircom),
  (".leo", giLeo),
  (".masm", giMasm),
  (".move", giMoveOnAptos),
  (".sw", giSway),
  (".tolk", giTolk),
  (".toml", giToml)]
  ## The eleven vendored grammars, by the extension each language uses. A `seq`
  ## of pairs rather than a `case`, so `test_syntax_highlighting_ansi.nim` can
  ## assert the COUNT of grammars reached — eleven, which is the number
  ## `scripts/build-tui-grammars.sh` archives — instead of testing whichever
  ## ones somebody remembered.

const GrammarFileNames*: seq[(string, GrammarId)] = @[
  ("cargo.lock", giToml), ("poetry.lock", giToml), ("uv.lock", giToml),
  ("pdm.lock", giToml), ("pipfile", giToml)]
  ## Files a grammar claims by NAME (lowercased), because their extension says
  ## nothing or says the wrong thing: `.lock` is TOML for Cargo, Poetry, uv
  ## and PDM, JSON for Nix flakes and Composer (`LexerFileNames`), and
  ## neither for Yarn or Bundler, so the extension alone cannot pick a
  ## tokenizer. Consulted before the extension.

const LexerExtensions*: seq[(string, LexerId)] = @[
  (".py", lxPython), (".pyi", lxPython),
  (".rs", lxRust), (".nr", lxRust),
  (".c", lxC), (".h", lxC),
  (".cpp", lxCpp), (".cc", lxCpp), (".hpp", lxCpp),
  (".go", lxGo),
  (".js", lxJavaScript), (".mjs", lxJavaScript), (".cjs", lxJavaScript),
  (".jsx", lxJavaScript),
  (".ts", lxTypeScript), (".tsx", lxTypeScript), (".mts", lxTypeScript),
  (".cts", lxTypeScript),
  (".java", lxJava),
  (".rb", lxRuby), (".gemspec", lxRuby),
  (".sh", lxShell), (".bash", lxShell), (".zsh", lxShell),
  (".json", lxJson),
  (".yaml", lxYaml), (".yml", lxYaml),
  (".md", lxMarkdown), (".markdown", lxMarkdown),
  (".ini", lxIni), (".cfg", lxIni),
  (".css", lxCss)]
  ## Every extension here opens in the desktop's editor in the same Monaco
  ## language (`diff_document.editorLanguageForPath`;
  ## `test_plat47_monaco_lexers.nim` asserts it). TOML is not here: Monaco has
  ## no TOML tokenizer, so the terminal parses it with its tree-sitter grammar
  ## (`GrammarExtensions`) instead.

const LexerFileNames*: seq[(string, LexerId)] = @[
  ("flake.lock", lxJson), ("composer.lock", lxJson), ("pipfile.lock", lxJson)]
  ## JSON lock files, by name (lowercased); see `GrammarFileNames`.

func lowerBaseName*(path: string): string =
  ## The path's last component, lowercased. Both separators, as
  ## `lowerExtension`.
  var cut = 0
  for i in countdown(path.high, 0):
    if path[i] == '/' or path[i] == '\\':
      cut = i + 1
      break
  path[cut .. ^1].toLowerAscii()

func lowerExtension*(path: string): string =
  ## The path's extension, lowercased, INCLUDING the dot; "" when it has none.
  ##
  ## Split on both separators, because a recorded path is whatever a recorder
  ## interned and a Windows recording carries backslashes on a Linux replay
  ## host — the same reason `ct/trace/ctfs_sources.safePayloadPath` splits on
  ## both.
  var base = path
  for i in countdown(base.high, 0):
    if base[i] == '/' or base[i] == '\\':
      base = base[i + 1 .. ^1]
      break
  let dot = base.rfind('.')
  if dot < 0 or dot == base.high:
    return ""
  base[dot .. ^1].toLowerAscii()

proc grammarForPath*(path: string): GrammarId =
  ## Which vendored grammar claims `path`, or `giNone`.
  let base = lowerBaseName(path)
  for (name, grammar) in GrammarFileNames:
    if name == base:
      return grammar
  let ext = lowerExtension(path)
  if ext.len == 0:
    return giNone
  for (candidate, grammar) in GrammarExtensions:
    if candidate == ext:
      return grammar
  giNone

proc lineLexerForPath*(path: string): LexerId
  ## The line tokenizer a medium WITHOUT tree-sitter colours `path` with
  ## (defined at the end of this module).

proc lexerForPath*(path: string): LexerId =
  ## Which lexical fallback claims `path`, or `lxNone`.
  let base = lowerBaseName(path)
  for (name, lexer) in LexerFileNames:
    if name == base:
      return lexer
  let ext = lowerExtension(path)
  if ext.len == 0:
    return lxNone
  for (candidate, lexer) in LexerExtensions:
    if candidate == ext:
      return lexer
  if ext in [".scss", ".less", ".styl"]:
    return lxCss
  if ext in [".glsl", ".vert", ".frag", ".comp", ".geom", ".tesc", ".tese",
             ".wgsl", ".hlsl", ".slang", ".shader"]:
    return lxShader
  lxNone


# ---------------------------------------------------------------------------
# Tier 2: the desktop's own tokenizers
# ---------------------------------------------------------------------------
#
# PLAT-47 requires the terminal's editor to look like the desktop's, and the
# desktop colours source with Monaco's tokenizers. Sharing the THEME is not
# enough: the generic line scanner this tier used to be classified most
# non-blank characters differently from Monaco (multi-line comments and
# strings, the keyword sets Monaco uses, the operators Monaco leaves in the
# default colour, capitalised names), measured against `monaco.editor.tokenize`
# captured from the real Electron app.
#
# So every language here is lexed by MONACO'S tokenizer for it: the Monarch
# definitions themselves, exported from the pinned `monaco-editor` and run by
# `monarch.nim` (Python, Rust — Noir too, which the desktop's editor opens as
# Rust —, C and C++, Go, JavaScript, TypeScript, Java, Ruby, shell, YAML,
# Markdown, INI), and the JSON language service's scanner, ported
# (`json_tokens.nim`). TOML has no Monaco tokenizer at all: the terminal parses
# it with its tree-sitter grammar (Tier 1) rather than drawing it plain.
#
# A token's colour is the rule the desktop's theme applies to its type
# (`editor_theme.classForMonacoToken`), and the tokenizer's state runs on from
# line to line — which is how a docstring or a block comment stays one. A
# WINDOW that starts inside such a construct starts in the state the file's
# earlier lines leave (`lexerContexts`, carried with the window by
# `SourceVM.heldLineContexts`), not in the tokenizer's initial state.
#
# `tests/test_plat47_monaco_lexers.nim` compares every character of one sample
# per language with the desktop's capture, and `test_plat47_editor_theme.nim`
# every character of `calc`.

func monacoLanguageOf*(lexer: LexerId): string =
  ## The Monaco language whose tokenizer lexes `lexer`'s files. C is Monaco's
  ## `c` language, which Monaco registers with the C++ definition.
  case lexer
  of lxNone: ""
  of lxPython: "python"
  of lxRust: "rust"
  of lxC, lxCpp: "cpp"
  of lxGo: "go"
  of lxJavaScript: "javascript"
  of lxTypeScript: "typescript"
  of lxJava: "java"
  of lxRuby: "ruby"
  of lxShell: "shell"
  of lxJson: "json"
  of lxYaml: "yaml"
  of lxMarkdown: "markdown"
  of lxIni: "ini"
  of lxToml: ""
  of lxNim: "nim"
  of lxAsm: "assembly"
  of lxCss: "css"
  of lxShader: "glsl"
  of lxSolidity: "solidity"
  of lxCairo: "cairo"
  of lxMove: "move"
  of lxCircom: "circom"
  of lxLeo: "leo"
  of lxMasm: "masm"
  of lxSway: "sway"
  of lxAiken: "aiken"
  of lxCadence: "cadence"
  of lxTolk: "tolk"
  of lxPhp: "php"
  of lxElixir: "elixir"

proc desktopLexerForLanguage*(path, language: string): LexerId =
  ## CodeTracer's own desktop Monarch tokenizers (`monarch_desktop_languages.json`)
  ## selected by path extension or language id, or `lxNone` when the file uses
  ## Monaco's built-in definitions (`lexerForPath`).
  let ext = lowerExtension(path)
  let lang = language.toLowerAscii()
  if lang == "nim" or ext in [".nim", ".nims", ".nimble"]:
    return lxNim
  if lang in ["solidity", "sol"] or ext == ".sol":
    return lxSolidity
  if lang == "cairo" or ext == ".cairo":
    return lxCairo
  if lang == "move" or ext == ".move":
    return lxMove
  if lang == "circom" or ext == ".circom":
    return lxCircom
  if lang == "leo" or ext == ".leo":
    return lxLeo
  if lang in ["masm", "miden"] or ext == ".masm":
    return lxMasm
  if lang == "sway" or ext == ".sw":
    return lxSway
  if lang == "aiken" or ext == ".ak":
    return lxAiken
  if lang == "cadence" or ext == ".cdc":
    return lxCadence
  if lang == "tolk" or ext == ".tolk":
    return lxTolk
  if lang == "php" or ext in [".php", ".phtml"]:
    return lxPhp
  if lang in ["elixir", "ex", "exs"] or ext in [".ex", ".exs", ".heex"]:
    return lxElixir
  lxNone

# ---------------------------------------------------------------------------
# TOML, for a medium that links no tree-sitter
#
# The terminal parses TOML with tree-sitter-toml (`highlighter.tomlByteSpans`);
# GPUI's editor colours row by row through `tokenRuns` and links no
# tree-sitter runtime. This is the same classification as a line tokenizer:
# every token type below resolves (`editor_theme.classForMonacoToken`) to the
# class the tree-sitter walk paints that text, and
# `test_config_formats_highlighting.nim` holds the two to one answer on every
# character of its samples.
#
#   table header (brackets, keys, dots)   metatag.toml            tcMetatag
#   key, bare or quoted                   type.toml               tcType
#   string, quotes included               string.toml             tcString
#   escape in a basic string or key       string.escape.toml      tcStringEscape
#   integer, float, date, time            number.toml             tcNumber
#   true / false                          keyword.toml            tcKeyword
#   = , . { }                             delimiter.toml          tcPunctuation
#   an array's [ ]                        delimiter.bracket.toml  tcBracket
#   comment                               comment.toml            tcComment
#
# The context carries what runs on from line to line: an open multi-line
# string (three double or three single quotes) and the arrays and inline
# tables still open.
# ---------------------------------------------------------------------------

const TomlContextTag = "toml:"

func isBareKeyChar(c: char): bool =
  c in {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}

func escapeLenAt(line: string; i: int): int =
  ## The length of tree-sitter-toml's `escape_sequence` at `i`, or 0:
  ## a backslash and one of `btnfr"\`, or `u` + 4 / `U` + 8 hex digits.
  if i + 1 >= line.len or line[i] != '\\': return 0
  let c = line[i + 1]
  if c in {'b', 't', 'n', 'f', 'r', '"', '\\'}: return 2
  let want = if c == 'u': 4 elif c == 'U': 8 else: 0
  if want == 0 or i + 2 + want > line.len: return 0
  for k in i + 2 ..< i + 2 + want:
    if line[k] notin {'0'..'9', 'a'..'f', 'A'..'F'}: return 0
  2 + want

func valueRunLenAt(line: string; i: int): int =
  ## A value-position run of number/date/time characters, joined across the
  ## single space TOML allows between a date and its time.
  var j = i
  while j < line.len and line[j] in {'0'..'9', 'A'..'Z', 'a'..'z', '_', ':',
                                      '.', '+', '-'}:
    inc j
  if j - i == 10 and j + 3 < line.len and line[j] == ' ' and
     line[i + 4] == '-' and line[j + 1] in {'0'..'9'} and
     line[j + 2] in {'0'..'9'} and line[j + 3] == ':':
    inc j
    while j < line.len and line[j] in {'0'..'9', 'A'..'Z', 'a'..'z', ':',
                                        '.', '+', '-'}:
      inc j
  j - i

type TomlEmitter = object
  tokens: seq[MonarchToken]
  last: string

proc emit(e: var TomlEmitter; at: int; t: string) =
  if e.tokens.len == 0 or t != e.last:
    e.tokens.add MonarchToken(start: at, tokenType: t)
    e.last = t

proc tomlMultiline(e: var TomlEmitter; line: string; i: var int;
                   str: var string) =
  ## Inside an open multi-line string: to its closing delimiter (and `str`
  ## cleared) or to the end of the line.
  let q = if str == "b": '"' else: '\''
  while i < line.len:
    if line[i] == q and i + 2 < line.len and line[i + 1] == q and
       line[i + 2] == q:
      var stop = i + 3
      # Up to two quotes may stand before the closing delimiter.
      while stop < line.len and stop - i < 5 and line[stop] == q: inc stop
      e.emit(i, "string.toml")
      i = stop
      str = ""
      return
    let esc = if str == "b": escapeLenAt(line, i) else: 0
    if esc > 0:
      e.emit(i, "string.escape.toml")
      i += esc
    else:
      e.emit(i, "string.toml")
      inc i

proc tomlLineTokens*(line: string; context: var string): seq[MonarchToken] =
  ## One TOML line's tokens from `context`, leaving `context` as the line
  ## leaves it (see the table above).
  var str = ""              # "" | "b" (basic) | "l" (literal) multi-line open
  var stack = ""            # 'a' array, 't' inline table, innermost last
  if context.startsWith(TomlContextTag):
    let body = context[TomlContextTag.len .. ^1]
    let bar = body.find('|')
    if bar >= 0:
      str = body[0 ..< bar]
      stack = body[bar + 1 .. ^1]
  var e = TomlEmitter()
  var i = 0
  defer:
    context = TomlContextTag & str & "|" & stack
  if str.len > 0:
    tomlMultiline(e, line, i, str)
    if str.len > 0:
      return e.tokens
  var expectKey = stack.len == 0 or stack[^1] == 't'
  # A table header: only at the start of a line, outside every container.
  var j = i
  while j < line.len and line[j] in {' ', '\t'}: inc j
  if stack.len == 0 and j < line.len and line[j] == '[':
    if j > i: e.emit(i, "")
    i = j
    while i < line.len:
      let c = line[i]
      if c in {' ', '\t'}:
        e.emit(i, "")
        inc i
      elif c == '#':
        break
      elif c == '"' or c == '\'':
        e.emit(i, "metatag.toml")
        inc i
        while i < line.len and line[i] != c:
          if c == '"' and line[i] == '\\' and i + 1 < line.len: inc i
          inc i
        if i < line.len: inc i
      else:
        e.emit(i, "metatag.toml")
        inc i
        if c == ']' and (i >= line.len or line[i] != ']'):
          break
    expectKey = true
  while i < line.len:
    let c = line[i]
    if c in {' ', '\t'}:
      e.emit(i, "")
      inc i
    elif c == '#':
      e.emit(i, "comment.toml")
      break
    elif c == '=':
      e.emit(i, "delimiter.toml")
      inc i
      expectKey = false
    elif c == ',' or c == '.':
      e.emit(i, "delimiter.toml")
      inc i
      if c == ',': expectKey = stack.len > 0 and stack[^1] == 't'
    elif c == '{':
      e.emit(i, "delimiter.toml")
      inc i
      stack.add 't'
      expectKey = true
    elif c == '}':
      e.emit(i, "delimiter.toml")
      inc i
      if stack.len > 0: stack.setLen(stack.len - 1)
      expectKey = false
    elif c == '[':
      e.emit(i, "delimiter.bracket.toml")
      inc i
      stack.add 'a'
      expectKey = false
    elif c == ']':
      e.emit(i, "delimiter.bracket.toml")
      inc i
      if stack.len > 0: stack.setLen(stack.len - 1)
      expectKey = stack.len > 0 and stack[^1] == 't'
    elif c == '"' or c == '\'':
      if not expectKey and i + 2 < line.len and line[i + 1] == c and
         line[i + 2] == c:
        e.emit(i, "string.toml")
        i += 3
        str = if c == '"': "b" else: "l"
        tomlMultiline(e, line, i, str)
        if str.len > 0: break
        continue
      let body = if expectKey: "type.toml" else: "string.toml"
      e.emit(i, body)
      inc i
      while i < line.len and line[i] != c:
        let esc = if c == '"': escapeLenAt(line, i) else: 0
        if esc > 0:
          e.emit(i, "string.escape.toml")
          i += esc
        else:
          e.emit(i, body)
          inc i
      if i < line.len:
        e.emit(i, body)
        inc i
    elif expectKey and isBareKeyChar(c):
      e.emit(i, "type.toml")
      while i < line.len and isBareKeyChar(line[i]): inc i
    elif not expectKey and (line.continuesWith("true", i) or
                            line.continuesWith("false", i)):
      e.emit(i, "keyword.toml")
      i += (if c == 't': 4 else: 5)
    elif not expectKey and c in {'0'..'9', '+', '-', 'i', 'n'}:
      let n = valueRunLenAt(line, i)
      e.emit(i, "number.toml")
      i += max(1, n)
    else:
      e.emit(i, "")
      inc i
  e.tokens

# ---------------------------------------------------------------------------
# Embedded languages (Monaco's `nextEmbedded`)
#
# The desktop's Markdown tokenizer hands a fenced code block (a fence naming
# `rust`, `python`, ...) to the tokenizer of the language the fence names, and
# takes over again at the closing fence: `monarch.tokenizeLine` stops at the
# opening rule and says so (`EmbedSignal`), and `leavingEmbeddedOffset` finds
# the closing one. The fence's name resolves as Monaco resolves it
# (`getLanguageIdByLanguageName`: the ids and aliases the desktop registers,
# case-insensitive). A name the terminal has no tokenizer for is tokenized as
# Monaco tokenizes a language it has no tokenizer for: one default token,
# drawn plain.
#
# The context of a line inside an embedded block carries the embedded
# language's own context after the outer one: `<outer>\x1e<name>\x1d<inner>`.
# ---------------------------------------------------------------------------

const EmbeddedLanguageNames: seq[(string, LexerId)] = @[
  ("python", lxPython), ("py", lxPython),
  ("rust", lxRust),
  ("cpp", lxCpp), ("c++", lxCpp), ("c", lxC),
  ("go", lxGo),
  ("javascript", lxJavaScript), ("js", lxJavaScript),
  ("typescript", lxTypeScript), ("ts", lxTypeScript),
  ("java", lxJava),
  ("ruby", lxRuby), ("rb", lxRuby),
  ("shell", lxShell), ("sh", lxShell),
  ("yaml", lxYaml), ("yml", lxYaml),
  ("ini", lxIni),
  ("markdown", lxMarkdown),
  ("json", lxJson),
  # By MIME type, Monaco's second lookup (`getLanguageIdByMimeType`): the
  # Markdown tokenizer's HTML `<script>` embeds `text/javascript`.
  ("text/javascript", lxJavaScript), ("text/typescript", lxTypeScript),
  ("text/x-java-source", lxJava), ("text/x-java", lxJava),
  ("application/x-yaml", lxYaml), ("text/x-yaml", lxYaml)]
  ## The names Monaco's `languagesRegistry` maps to each language the terminal
  ## has a Monaco tokenizer for: every id and alias in its
  ## `monaco.contribution`, lowercased (`_lowercaseNameMap`), then its MIME
  ## types.

proc embeddedLexerFor*(name: string): LexerId =
  ## The tokenizer a fence's language name selects, or `lxNone`.
  let lower = name.toLowerAscii()
  if lower in ["css", "scss", "less", "text/css"]:
    return lxCss
  if lower in ["glsl", "wgsl", "hlsl", "shader", "vert", "frag"]:
    return lxShader
  for (n, lexer) in EmbeddedLanguageNames:
    if n == lower:
      return lexer
  lxNone

proc initialContext*(lexer: LexerId): string =
  ## The tokenizer state a file starts in, as the opaque context string.
  if lexer == lxJson:
    encodeJsonState(JsonLineState())
  elif lexer == lxAsm:
    encodeAsmState(AsmLineState())
  elif lexer == lxCss:
    encodeCssState(CssLineState())
  elif lexer == lxShader:
    encodeShaderState(ShaderLineState())
  elif lexer == lxToml:
    TomlContextTag & "|"
  elif lexer == lxNone:
    ""
  else:
    let lang = monarchLanguage(monacoLanguageOf(lexer))
    if lang.isNil: "" else: encodeState(lang.initialState())

proc monacoLineTokens*(lexer: LexerId; line: string;
                   context: var string): seq[MonarchToken]

proc embeddedTokens(name: string; text: string; context: var string;
                    offset: int): seq[MonarchToken] =
  ## `text`, part of a line, in the embedded language `name`.
  let lexer = embeddedLexerFor(name)
  if lexer == lxNone:
    return @[MonarchToken(start: offset, tokenType: "")]
  if context.len == 0:
    context = initialContext(lexer)
  for t in monacoLineTokens(lexer, text, context):
    result.add MonarchToken(start: t.start + offset, tokenType: t.tokenType)

proc monarchLineTokens(lang: MonarchLanguage; line: string;
                       context: var string; offset: int): seq[MonarchToken] =
  ## A Monarch language's line, its embedded languages included.
  var outer = context
  var name = ""
  var inner = ""
  var embedded = false
  let sep = context.find('\x1e')
  if sep >= 0:
    outer = context[0 ..< sep]
    let rest = context[sep + 1 .. ^1]
    let sep2 = rest.find('\x1d')
    if sep2 >= 0:
      name = rest[0 ..< sep2]
      inner = rest[sep2 + 1 .. ^1]
      embedded = true
  var state = decodeState(outer)
  if state.len == 0:
    state = lang.initialState()
  var text = line
  var at = 0
  if embedded:
    let pop = lang.leavingEmbeddedOffset(line, state)
    if pop < 0:
      result = embeddedTokens(name, line, inner, offset)
      context = encodeState(state) & "\x1e" & name & "\x1d" & inner
      return
    if pop > 0:
      result = embeddedTokens(name, line[0 ..< pop], inner, offset)
    text = line[pop .. ^1]
    at = pop
  var signal: EmbedSignal
  for t in lang.tokenizeLine(text, state, signal):
    result.add MonarchToken(start: t.start + at + offset, tokenType: t.tokenType)
  if signal.popped:
    embedded = false
  if signal.entering.len > 0:
    embedded = true
    name = signal.entering
    inner = ""
  context =
    if embedded: encodeState(state) & "\x1e" & name & "\x1d" & inner
    else: encodeState(state)
  let restAt = at + signal.enterAt
  if signal.entering.len > 0 and restAt < line.len:
    # The rest of the opening line is the embedded language's already.
    result.add lang.monarchLineTokens(line[restAt .. ^1], context,
                                      offset + restAt)

proc monacoLineTokens*(lexer: LexerId; line: string;
                   context: var string): seq[MonarchToken] =
  ## One line's Monaco tokens, from `context` (the state the line starts in,
  ## "" for the file's first line), leaving `context` as the line leaves it.
  case lexer
  of lxNone:
    result = @[]
  of lxJson:
    var s = if context.len == 0: JsonLineState() else: decodeJsonState(context)
    result = jsonTokenizeLine(line, s)
    context = encodeJsonState(s)
  of lxAsm:
    var s = if context.len == 0: AsmLineState() else: decodeAsmState(context)
    result = asmTokenizeLine(line, s)
    context = encodeAsmState(s)
  of lxCss:
    var s = if context.len == 0: CssLineState() else: decodeCssState(context)
    result = cssTokenizeLine(line, s)
    context = encodeCssState(s)
  of lxShader:
    var s = if context.len == 0: ShaderLineState() else: decodeShaderState(context)
    result = shaderTokenizeLine(line, s)
    context = encodeShaderState(s)
  of lxToml:
    result = tomlLineTokens(line, context)
  else:
    let lang = monarchLanguage(monacoLanguageOf(lexer))
    if lang.isNil:
      return @[]
    result = lang.monarchLineTokens(line, context, 0)

proc lexerContexts*(path: string; allLines: seq[string];
                    firstLine, lastLine: int): seq[string] =
  ## The context each of lines `firstLine .. lastLine` (1-based) STARTS in:
  ## the tokenizer state the whole file's earlier lines leave. What a source
  ## provider, which holds the whole file when it slices a window, hands the
  ## window along with its text, so a window that opens inside a docstring or
  ## a block comment is coloured as the desktop colours those lines. Empty for
  ## a path no tokenizer claims.
  let lexer = lineLexerForPath(path)
  if lexer == lxNone or lastLine < firstLine:
    return @[]
  var context = initialContext(lexer)
  let stopAt = min(lastLine, allLines.len)
  for i in 1 .. stopAt:
    if i >= firstLine:
      result.add context
    discard monacoLineTokens(lexer, allLines[i - 1], context)
  while result.len < lastLine - firstLine + 1:
    result.add context

type
  LexerContextCache* = ref object
    ## `lexerContexts` for the files a session keeps reopening windows of:
    ## the context of every line up to the furthest one asked for, per file
    ## text, so scrolling a window down a 10,000-line file lexes each line
    ## once rather than once per fetch. Bounded (`MaxContextFiles`), keyed by
    ## the path AND the text (length and checksum), so a new revision of a
    ## file is lexed afresh.
    files: seq[ContextEntry]

  ContextEntry = object
    path: string
    textLen: int
    textHash: uint32
    lexer: LexerId
    contexts: seq[string]   ## contexts[i]: the state line i + 1 starts in

const MaxContextFiles* = 4

proc newLexerContextCache*(): LexerContextCache =
  LexerContextCache(files: @[])


proc contextsFor*(cache: LexerContextCache; path: string;
                  allLines: seq[string]; firstLine, lastLine: int): seq[string] =
  ## `lexerContexts(path, allLines, firstLine, lastLine)`, served from and
  ## extended into `cache`.
  if cache.isNil:
    return lexerContexts(path, allLines, firstLine, lastLine)
  let lexer = lineLexerForPath(path)
  if lexer == lxNone or lastLine < firstLine:
    return @[]
  var textLen = 0
  for l in allLines: textLen += l.len + 1
  let hash = textChecksum(allLines)
  var idx = -1
  for i, e in cache.files:
    if e.path == path and e.textLen == textLen and e.textHash == hash:
      idx = i
      break
  if idx < 0:
    cache.files.add ContextEntry(path: path, textLen: textLen, textHash: hash,
                                 lexer: lexer,
                                 contexts: @[initialContext(lexer)])
    if cache.files.len > MaxContextFiles:
      cache.files.delete(0)
    idx = cache.files.high
  let need = min(lastLine, allLines.len)
  var context = cache.files[idx].contexts[^1]
  while cache.files[idx].contexts.len < need:
    let line = cache.files[idx].contexts.len   # 1-based line to lex
    discard monacoLineTokens(lexer, allLines[line - 1], context)
    cache.files[idx].contexts.add context
  for line in firstLine .. lastLine:
    result.add(if line - 1 < cache.files[idx].contexts.len:
                 cache.files[idx].contexts[line - 1]
               else: cache.files[idx].contexts[^1])

type
  TokenRun* = object
    ## One run of a line's text in one class: `text` is a substring of the
    ## line, and the runs of a line concatenate to exactly the line.
    text*: string
    class*: TokenClass

proc tokenRuns*(lexer: LexerId; line: string;
                context: var string): seq[TokenRun] =
  ## One line as classified runs covering ALL of it — the plain text between
  ## tokens included, as `tcPlain` — starting in `context` and leaving
  ## `context` as the line leaves it. Adjacent runs of one class are joined.
  ## For a medium that draws text runs rather than cells (GPUI's editor).
  result = @[]
  if line.len == 0:
    discard monacoLineTokens(lexer, line, context)
    return
  let tokens = monacoLineTokens(lexer, line, context)
  var at = 0
  proc push(acc: var seq[TokenRun]; text: string; cls: TokenClass) =
    if text.len == 0: return
    if acc.len > 0 and acc[^1].class == cls:
      acc[^1].text.add text
    else:
      acc.add TokenRun(text: text, class: cls)
  for i, t in tokens:
    let start = max(at, min(t.start, line.len))
    if start > at:
      result.push(line[at ..< start], tcPlain)
      at = start
    let stop = if i + 1 < tokens.len: min(tokens[i + 1].start, line.len)
               else: line.len
    if stop <= at:
      continue
    result.push(line[at ..< stop], classForMonacoToken(t.tokenType))
    at = stop
  if at < line.len:
    result.push(line[at .. ^1], tcPlain)

func textChecksum*(lines: seq[string]): uint32 =
  ## A cheap FNV-1a over the window's bytes and its line boundaries.
  ##
  ## Not a cryptographic digest and not claimed to be one: its job is to make
  ## "the window scrolled" a cache MISS, and a scroll changes both the length
  ## and the content. `sourceDigest` — the identity triple's own field, carried
  ## in the key beside this — is what distinguishes two BUILDS.
  result = 2166136261'u32
  for line in lines:
    for ch in line:
      result = (result xor uint32(ord(ch))) * 16777619'u32
    result = (result xor 10'u32) * 16777619'u32

proc lineLexerForPath*(path: string): LexerId =
  ## The line tokenizer a medium WITHOUT tree-sitter colours `path` with: the
  ## path's Monaco tokenizer, or for TOML this module's own
  ## (`tomlLineTokens`). The other tree-sitter languages have no line
  ## tokenizer and are left plain there. GPUI's editor and the window
  ## contexts (`lexerContexts`) ask this; the terminal parses tree-sitter
  ## languages instead.
  let grammar = grammarForPath(path)
  if grammar == giToml: lxToml
  elif grammar != giNone: lxNone
  else: lexerForPath(path)
