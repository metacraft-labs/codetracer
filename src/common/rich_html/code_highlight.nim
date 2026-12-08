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

proc highlightCodeLine*(line, rawLang: string): seq[CodeSpan] =
  ## Tokenize a single line of source code into styled spans.
  let lang = normalizeLang(rawLang)
  let hashComment = lang in ["nim", "python", "bash", "toml", "yaml", ""]
  let slashComment = lang in ["rust", "js", "go", "c", "css"]
  let dashComment = lang == "sql"

  var i = 0
  let n = line.len
  while i < n:
    let ch = line[i]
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

    # Strings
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

proc codeLineToBlessedHtml*(line, lang: string): string =
  let spans = highlightCodeLine(line, lang)
  result = newStringOfCap(line.len * 2)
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
