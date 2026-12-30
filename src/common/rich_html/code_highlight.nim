## rich_html/code_highlight.nim
##
## Shared lightweight syntax highlighter for fenced / source code blocks across
## all Layer 1 document formats (Markdown, Org-mode, AsciiDoc, reStructuredText)
## AND both TUI ANSI rendering and Blessed-HTML Graphical Preview!
##
## Zero external dependencies (pure `std/strutils`), compiles on C, JS, WASM.

import std/strutils
import ./blessed_dom

type
  CodeTokenKind* = enum
    ctkPlain
    ctkKeyword
    ctkType
    ctkString
    ctkNumber
    ctkComment
    ctkFunc
    ctkOperator
    ctkMeta
    ctkPunct

  CodeSpan* = object
    kind*: CodeTokenKind
    text*: string

  CodeBlockHighlighter* = proc(lang, code: string): seq[seq[CodeSpan]]
    ## Pluggable whole-block syntax highlighter hook (e.g. wired to
    ## `SyntaxHighlightVM` via `syntax/rich_html_bridge.nim`) returning one
    ## `seq[CodeSpan]` per line of `code` while preserving multi-line comments,
    ## multi-line strings, and Tree-sitter / Monarch language accuracy.

var gRichCodeBlockHighlighter: CodeBlockHighlighter = nil

proc setRichCodeBlockHighlighter*(cb: CodeBlockHighlighter) =
  ## Install (or clear with `nil`) the global whole-block code highlighter used
  ## by `highlightCodeBlock`, `docToBlessedHtml`, and `highlightDocLines`.
  {.cast(gcsafe).}:
    gRichCodeBlockHighlighter = cb

proc getRichCodeBlockHighlighter*(): CodeBlockHighlighter =
  ## Return the currently installed global whole-block code highlighter (or `nil`).
  {.cast(gcsafe).}:
    result = gRichCodeBlockHighlighter

const
  NimKeywords = [
    "proc", "func", "method", "iterator", "template", "macro", "converter",
    "type", "var", "let", "const", "if", "elif", "else", "case", "of",
    "for", "while", "in", "notin", "is", "isnot", "and", "or", "not", "xor",
    "return", "yield", "break", "continue", "block", "try", "except", "finally",
    "raise", "import", "from", "export", "include", "as", "discard", "when",
    "object", "enum", "tuple", "ref", "ptr", "distinct", "nil", "true", "false",
    "defer", "do", "static", "result",
  ]
  NimTypes = [
    "int", "int8", "int16", "int32", "int64", "uint", "uint8", "uint16",
    "uint32", "uint64", "float", "float32", "float64", "bool", "char", "byte",
    "string", "cstring", "seq", "array", "openArray", "Table", "Option",
    "Result", "JsonNode", "RgbaImage", "RichNode", "RichDisplayList",
  ]
  RustKeywords = [
    "fn", "let", "mut", "const", "static", "struct", "enum", "trait", "impl",
    "for", "while", "loop", "if", "else", "match", "in", "return", "break",
    "continue", "pub", "mod", "use", "crate", "super", "self", "Self", "where",
    "async", "await", "move", "ref", "unsafe", "type", "as", "dyn", "true", "false",
  ]
  RustTypes = [
    "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32", "u64",
    "u128", "usize", "f32", "f64", "bool", "char", "str", "String", "Vec",
    "Option", "Result", "Box", "Arc", "Rc", "HashMap", "Dom", "NodeId",
  ]
  PyKeywords = [
    "def", "class", "return", "if", "elif", "else", "for", "while", "in",
    "not", "and", "or", "is", "import", "from", "as", "with", "try", "except",
    "finally", "raise", "pass", "break", "continue", "yield", "lambda", "async",
    "await", "None", "True", "False", "self", "assert",
  ]
  JsKeywords = [
    "function", "const", "let", "var", "return", "if", "else", "for", "while",
    "switch", "case", "break", "continue", "class", "extends", "new", "this",
    "import", "export", "default", "from", "async", "await", "try", "catch",
    "finally", "throw", "typeof", "instanceof", "interface", "type", "enum",
    "true", "false", "null", "undefined",
  ]
  GoKeywords = [
    "func", "var", "const", "type", "struct", "interface", "map", "chan",
    "package", "import", "return", "if", "else", "for", "range", "switch",
    "case", "default", "break", "continue", "go", "defer", "select", "true",
    "false", "nil",
  ]
  CKeywords = [
    "int", "char", "void", "float", "double", "long", "short", "unsigned",
    "signed", "const", "static", "extern", "struct", "union", "enum", "typedef",
    "return", "if", "else", "for", "while", "do", "switch", "case", "break",
    "continue", "sizeof", "include", "define", "nullptr", "NULL", "true", "false",
    "class", "public", "private", "template", "typename", "auto", "namespace",
  ]
  BashKeywords = [
    "if", "then", "else", "elif", "fi", "for", "do", "done", "while", "case",
    "esac", "function", "in", "export", "local", "return", "exit", "echo",
    "set", "unset", "cd", "pwd", "grep", "awk", "sed", "flock", "env",
  ]
  SqlKeywords = [
    "SELECT", "FROM", "WHERE", "JOIN", "LEFT", "RIGHT", "INNER", "ON", "AS",
    "GROUP", "BY", "ORDER", "LIMIT", "INSERT", "INTO", "VALUES", "UPDATE",
    "SET", "DELETE", "CREATE", "TABLE", "INDEX", "AND", "OR", "NOT", "NULL",
  ]

func normalizeLang*(lang: string): string =
  let l = lang.strip().toLowerAscii()
  case l
  of "nim", "nimble", "nims": "nim"
  of "rs", "rust": "rust"
  of "py", "python", "python3": "python"
  of "js", "jsx", "javascript", "mjs", "ts", "tsx", "typescript": "js"
  of "go", "golang": "go"
  of "c", "h", "cpp", "cxx", "cc", "hpp", "c++": "c"
  of "sh", "bash", "zsh", "shell", "console": "bash"
  of "json", "jsonc": "json"
  of "toml", "ini": "toml"
  of "yaml", "yml": "yaml"
  of "sql": "sql"
  of "html", "xml", "svg": "html"
  of "css": "css"
  of "ak", "aiken": "aiken"
  else: l

func isKeyword(lang, word: string): bool =
  case lang
  of "nim": word in NimKeywords
  of "rust": word in RustKeywords
  of "python": word in PyKeywords
  of "js": word in JsKeywords
  of "go": word in GoKeywords
  of "c": word in CKeywords
  of "bash": word in BashKeywords
  of "sql": word.toUpperAscii() in SqlKeywords
  of "json", "toml", "yaml": word in ["true", "false", "null"]
  else: word in NimKeywords or word in RustKeywords

func isTypeName(lang, word: string): bool =
  case lang
  of "nim": word in NimTypes or (word.len > 1 and word[0] in {'A'..'Z'})
  of "rust": word in RustTypes or (word.len > 1 and word[0] in {'A'..'Z'})
  of "go", "js", "python", "c":
    word.len > 1 and word[0] in {'A'..'Z'} and not word.allCharsInSet({'A'..'Z', '_', '0'..'9'})
  else: false

proc pushSpan(spans: var seq[CodeSpan]; kind: CodeTokenKind; text: string) =
  if text.len == 0: return
  if spans.len > 0 and spans[^1].kind == kind:
    spans[^1].text.add text
  else:
    spans.add CodeSpan(kind: kind, text: text)

type
  FallbackBlockState = object
    nimCommentDepth: int    ## nesting depth of `#[ ... ]#` / `##[ ... ]##`
    cBlockComment: bool     ## inside `/* ... */`
    tripleQuoteChar: char   ## `'"'` or `'\''` when inside `"""..."""` / `'''...'''`

proc highlightFallbackLineWithState(line, lang: string;
                                    st: var FallbackBlockState): seq[CodeSpan] =
  let hashComment = lang in ["nim", "python", "bash", "toml", "yaml", ""]
  let slashComment = lang in ["rust", "js", "go", "c", "css", "aiken"]
  let dashComment = lang == "sql"
  let supportsNimBlock = lang == "nim"
  let supportsCBlock = lang in ["rust", "js", "go", "c", "css"]
  let supportsTriple = lang in ["python", "nim"]

  var i = 0
  let n = line.len
  while i < n:
    # Continue open Nim nested block comment `#[ ... ]#`
    if st.nimCommentDepth > 0:
      var j = i
      while j < n and st.nimCommentDepth > 0:
        if j + 1 < n and line[j] == '#' and line[j + 1] == '[':
          inc st.nimCommentDepth
          j += 2
        elif j + 2 < n and line[j] == '#' and line[j + 1] == '#' and line[j + 2] == '[':
          inc st.nimCommentDepth
          j += 3
        elif j + 2 < n and line[j] == ']' and line[j + 1] == '#' and line[j + 2] == '#':
          dec st.nimCommentDepth
          j += 3
        elif j + 1 < n and line[j] == ']' and line[j + 1] == '#':
          dec st.nimCommentDepth
          j += 2
        else:
          inc j
      result.pushSpan(ctkComment, line[i ..< j])
      i = j
      continue

    # Continue open C-style block comment `/* ... */`
    if st.cBlockComment:
      let closePos = line.find("*/", i)
      if closePos < 0:
        result.pushSpan(ctkComment, line[i .. ^1])
        break
      result.pushSpan(ctkComment, line[i ..< closePos + 2])
      st.cBlockComment = false
      i = closePos + 2
      continue

    # Continue open triple-quoted string `"""..."""` or `'''...'''`
    if st.tripleQuoteChar != '\0':
      let q = st.tripleQuoteChar
      let delim = repeat(q, 3)
      var j = i
      var closed = false
      while j < n:
        if lang == "python" and line[j] == '\\' and j + 1 < n:
          j += 2
          continue
        if j + 2 < n and line[j] == q and line[j + 1] == q and line[j + 2] == q:
          j += 3
          closed = true
          break
        inc j
      discard delim
      result.pushSpan(ctkString, line[i ..< j])
      if closed:
        st.tripleQuoteChar = '\0'
      i = j
      continue

    let ch = line[i]

    # Start of Nim block comment `#[` or `##[`
    if supportsNimBlock and ch == '#':
      if i + 2 < n and line[i + 1] == '#' and line[i + 2] == '[':
        st.nimCommentDepth = 1
        result.pushSpan(ctkComment, "##[")
        i += 3
        continue
      elif i + 1 < n and line[i + 1] == '[':
        st.nimCommentDepth = 1
        result.pushSpan(ctkComment, "#[")
        i += 2
        continue

    # Start of C-style block comment `/*`
    if supportsCBlock and ch == '/' and i + 1 < n and line[i + 1] == '*':
      st.cBlockComment = true
      result.pushSpan(ctkComment, "/*")
      i += 2
      continue

    # Start of triple-quoted string `"""` or `'''`
    if supportsTriple and ch in {'"', '\''} and i + 2 < n and
       line[i + 1] == ch and line[i + 2] == ch and
       (ch == '"' or lang == "python"):
      st.tripleQuoteChar = ch
      result.pushSpan(ctkString, line[i .. i + 2])
      i += 3
      continue

    # Line comments
    if (hashComment and ch == '#') or
       (slashComment and ch == '/' and i + 1 < n and line[i + 1] == '/') or
       (dashComment and ch == '-' and i + 1 < n and line[i + 1] == '-'):
      result.pushSpan(ctkComment, line[i .. ^1])
      break

    # Preprocessor / decorators / attributes
    if (lang == "c" and ch == '#') or
       (lang in ["python", "js"] and ch == '@') or
       (lang == "rust" and ch == '#' and i + 1 < n and line[i + 1] == '['):
      var j = i + 1
      while j < n and line[j] notin {' ', '\t', '(', '{'}:
        inc j
      result.pushSpan(ctkMeta, line[i ..< j])
      i = j
      continue

    # TOML section headers `[section]`
    if lang == "toml" and ch == '[' and i == 0:
      let close = line.find(']', i + 1)
      if close > i:
        result.pushSpan(ctkMeta, line[i .. close])
        i = close + 1
        continue

    # Single-line strings
    if ch in {'"', '\''} or (lang == "js" and ch == '`'):
      let q = ch
      var j = i + 1
      while j < n:
        if line[j] == '\\' and j + 1 < n:
          j += 2
          continue
        if line[j] == q:
          inc j
          break
        inc j
      # In JSON, `"key":` is a key/meta token
      var k = j
      while k < n and line[k] in {' ', '\t'}: inc k
      if lang == "json" and k < n and line[k] == ':':
        result.pushSpan(ctkMeta, line[i ..< j])
      else:
        result.pushSpan(ctkString, line[i ..< j])
      i = j
      continue

    # Numbers
    if ch in {'0'..'9'}:
      var j = i + 1
      while j < n and line[j] in {'0'..'9', 'a'..'f', 'A'..'F', 'x', 'X', 'b', 'o', '.', '_', '\''}:
        inc j
      result.pushSpan(ctkNumber, line[i ..< j])
      i = j
      continue

    # Identifiers / Keywords / Types / Functions
    if ch in {'a'..'z', 'A'..'Z', '_'}:
      var j = i + 1
      while j < n and line[j] in {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
        inc j
      let word = line[i ..< j]
      var kind = ctkPlain
      if isKeyword(lang, word):
        kind = ctkKeyword
      elif isTypeName(lang, word):
        kind = ctkType
      elif j < n and line[j] == '(':
        kind = ctkFunc
      elif lang in ["toml", "yaml", "css"] and j < n and line[j] in {'=', ':'}:
        kind = ctkMeta
      result.pushSpan(kind, word)
      i = j
      continue

    # Operators & punctuation
    if ch in {'=', '+', '-', '*', '/', '%', '<', '>', '!', '&', '|', '^', '~', ':'}:
      result.pushSpan(ctkOperator, $ch)
      inc i
      continue
    if ch in {'(', ')', '[', ']', '{', '}', ',', ';', '.'}:
      result.pushSpan(ctkPunct, $ch)
      inc i
      continue

    # Whitespace / other
    var j = i + 1
    while j < n and line[j] in {' ', '\t'}:
      inc j
    result.pushSpan(ctkPlain, line[i ..< j])
    i = j

proc highlightCodeLine*(line, rawLang: string): seq[CodeSpan] =
  ## Tokenize a single line of source code into styled spans.
  var st = FallbackBlockState()
  highlightFallbackLineWithState(line, normalizeLang(rawLang), st)

proc highlightCodeBlock*(lines: openArray[string]; rawLang: string;
                         highlighter: CodeBlockHighlighter = nil): seq[seq[CodeSpan]] =
  ## Highlight a full multi-line code block into per-line `seq[CodeSpan]`.
  ## Delegates to `highlighter` (when non-nil) or the globally installed
  ## `setRichCodeBlockHighlighter` hook (such as `SyntaxHighlightVM` via
  ## `rich_html_bridge.nim`), falling back to the built-in stateful multi-line
  ## scanner when no hook handles the language.
  if lines.len == 0:
    return @[]
  let cb = if not highlighter.isNil: highlighter else: getRichCodeBlockHighlighter()
  if not cb.isNil:
    let code = lines.join("\n")
    let hooked = cb(rawLang, code)
    if hooked.len == lines.len:
      return hooked
  let lang = normalizeLang(rawLang)
  var st = FallbackBlockState()
  result = newSeq[seq[CodeSpan]](lines.len)
  for idx, ln in lines:
    result[idx] = highlightFallbackLineWithState(ln, lang, st)

proc highlightCodeBlock*(code, rawLang: string;
                         highlighter: CodeBlockHighlighter = nil): seq[seq[CodeSpan]] =
  highlightCodeBlock(code.splitLines(), rawLang, highlighter)

func tokenCssClass*(k: CodeTokenKind): string =
  case k
  of ctkPlain: ""
  of ctkKeyword: "ct-tok-kw"
  of ctkType: "ct-tok-type"
  of ctkString: "ct-tok-str"
  of ctkNumber: "ct-tok-num"
  of ctkComment: "ct-tok-cmt"
  of ctkFunc: "ct-tok-fn"
  of ctkOperator: "ct-tok-op"
  of ctkMeta: "ct-tok-meta"
  of ctkPunct: "ct-tok-punct"

proc codeSpansToBlessedHtml*(spans: openArray[CodeSpan]): string =
  result = newStringOfCap(spans.len * 16)
  for sp in spans:
    let cls = tokenCssClass(sp.kind)
    if cls.len == 0:
      result.add escapeHtml(sp.text)
    else:
      result.add "<span class=\""
      result.add cls
      result.add "\">"
      result.add escapeHtml(sp.text)
      result.add "</span>"

proc codeLineToBlessedHtml*(line, lang: string): string =
  codeSpansToBlessedHtml(highlightCodeLine(line, lang))

proc codeBlockToBlessedHtml*(lines: openArray[string]; lang: string;
                             highlighter: CodeBlockHighlighter = nil): string =
  ## Highlight a whole multi-line code block and emit Blessed HTML `<span>`s.
  let lineSpans = highlightCodeBlock(lines, lang, highlighter)
  result = newStringOfCap(lines.len * 48)
  for i, spans in lineSpans:
    if i > 0:
      result.add "\n"
    result.add codeSpansToBlessedHtml(spans)
