## Shared ViewModel per-condition inline Flow highlight planner.
##
## Replaces whole-line `.flow-taken` / `.flow-not-taken` decorations with
## exact-column inline highlights strictly over the evaluated condition
## expression(s) on conditional headers (`if` / `else if` / `elif` / `elsif` /
## `elseif` / `unless` / `while` / `when` / postfix `if`/`unless`) across all
## supported languages — including multi-line conditions spanning `L..L+k`:
##
##   * Keywords (`if`, `else if`, `elif`, `elsif`, `elseif`, `unless`, `while`),
##     outer grouping parens, `{`, `:`, `then`, inline bodies (`if x > 0: return x`,
##     `if (x > 0) return x;`, `if x > 0 then return x end`), Go/C++17 init
##     clauses (`if err := run(); err != nil`), and comments receive NO
##     red/green background.
##   * Plain `else` lines (with no condition) receive NO red/green highlight;
##     only their untaken body remains dimmed by `line-flow-skip`.
##   * Compound boolean conditions (`&&`, `||`, `and`, `or`, Noir `&`/`|`)
##     highlight each evaluated sub-condition independently based on
##     short-circuit semantics and recorded runtime Flow values.
##   * On native targets with bundled tree-sitter grammars registered via
##     `registerAstConditionExtractor`, AST extraction drives the condition tree
##     directly; on JS/WASM and for languages without a compiled grammar, the
##     hardened language-aware multi-line parser provides full parity.
##
## Pure Nim (`std` + `common/flow_condition_types` only): compiles cleanly on
## C, JS, and WASM with zero DOM, TUI, or link-time C library dependencies.

import std/[algorithm, strutils, tables]
import ../../../common/flow_condition_types

export flow_condition_types

type
  AstCondNodeKind* = enum
    acnkAtom
    acnkAnd
    acnkOr

  AstCondNode* = ref object
    kind*: AstCondNodeKind
    startByte*: int   ## 0-based inclusive byte offset into full source buffer
    endByte*: int     ## 0-based exclusive byte offset into full source buffer
    children*: seq[AstCondNode]

  AstCondHeader* = object
    headerLine*: int  ## 1-based line number of the conditional header
    root*: AstCondNode
    negated*: bool    ## true for `unless` (branch taken iff condition is false)

  AstConditionExtractor* = proc(sourceText: string; languageId: string): seq[AstCondHeader]

  LangSyntaxProfile* = object
    lang*: string
    singleQuoteStrings*: bool
    hashComments*: bool
    slashComments*: bool
    dashComments*: bool
    cBlockComments*: bool
    nimBlockComments*: bool
    luaBlockComments*: bool
    backtickStrings*: bool
    bitwiseBoolOps*: bool
    allowInitClause*: bool
    allowIfLet*: bool
    allowUnless*: bool
    allowPostfixCond*: bool
    allowWhen*: bool
    allowBashTest*: bool
    allowSingleEqCmp*: bool

  TriBool = enum
    tbUnknown
    tbFalse
    tbTrue

var globalAstConditionExtractor: AstConditionExtractor = nil

proc registerAstConditionExtractor*(extractor: AstConditionExtractor) =
  ## Register a tree-sitter (or other AST) condition extractor used by
  ## `computeFileConditionHighlights` when no explicit `astExtractor` is passed.
  globalAstConditionExtractor = extractor

proc clearAstConditionExtractor*() =
  ## Unregister the global AST condition extractor (primarily for tests).
  globalAstConditionExtractor = nil

proc hasAstConditionExtractor*(): bool =
  not globalAstConditionExtractor.isNil

# ---------------------------------------------------------------------------
# Language identification & syntax profiles
# ---------------------------------------------------------------------------

func normalizeLanguageId*(langOrPath: string): string =
  ## Normalize a language identifier (`"py"`, `"rust"`, `"noir"`, `"c++"`, ...)
  ## or source file path (`"src/main.nr"`, `"foo/bar.py"`) to a canonical
  ## lowercase language id. Returns `""` when unrecognised or empty.
  var raw = langOrPath.strip()
  if raw.len == 0:
    return ""
  # Extract basename if this looks like a path.
  var slash = -1
  for i in countdown(raw.high, 0):
    if raw[i] == '/' or raw[i] == '\\':
      slash = i
      break
  if slash >= 0:
    raw = raw[slash + 1 .. ^1]
  let dot = raw.rfind('.')
  let token =
    if dot >= 0 and dot < raw.high: raw[dot + 1 .. ^1].toLowerAscii()
    else: raw.toLowerAscii()

  case token
  of "nr", "noir": "noir"
  of "rs", "rust": "rust"
  of "c", "h": "c"
  of "cpp", "cc", "cxx", "hpp", "hh", "hxx", "c++": "cpp"
  of "py", "pyi", "python", "python3": "python"
  of "js", "mjs", "cjs", "jsx", "javascript": "javascript"
  of "ts", "tsx", "mts", "cts", "typescript": "typescript"
  of "go", "golang": "go"
  of "nim", "nims", "nimble": "nim"
  of "rb", "ruby", "gemspec", "rake": "ruby"
  of "lua": "lua"
  of "sol", "solidity": "solidity"
  of "cairo": "cairo"
  of "move": "move"
  of "sh", "bash", "zsh", "shell", "shellscript": "bash"
  of "sql": "sql"
  of "java": "java"
  of "cs", "csharp", "c#": "csharp"
  of "zig": "zig"
  of "php": "php"
  of "kt", "kts", "kotlin": "kotlin"
  of "swift": "swift"
  of "ak", "aiken": "aiken"
  of "sw", "sway": "sway"
  of "cdc", "cadence": "cadence"
  of "circom": "circom"
  of "leo": "leo"
  of "tolk": "tolk"
  of "masm": "masm"
  of "hs", "haskell": "haskell"
  of "pl", "pm", "perl": "perl"
  else: token

func syntaxProfileFor*(langOrPath: string): LangSyntaxProfile =
  let lang = normalizeLanguageId(langOrPath)
  result.lang = lang
  case lang
  of "python":
    result.singleQuoteStrings = true
    result.hashComments = true
  of "ruby":
    result.singleQuoteStrings = true
    result.hashComments = true
    result.allowUnless = true
    result.allowPostfixCond = true
  of "perl":
    result.singleQuoteStrings = true
    result.hashComments = true
    result.allowUnless = true
    result.allowPostfixCond = true
  of "javascript", "typescript":
    result.singleQuoteStrings = true
    result.slashComments = true
    result.cBlockComments = true
    result.backtickStrings = true
  of "lua":
    result.singleQuoteStrings = true
    result.dashComments = true
    result.luaBlockComments = true
  of "sql":
    result.singleQuoteStrings = true
    result.dashComments = true
    result.cBlockComments = true
    result.allowSingleEqCmp = true
  of "haskell":
    result.dashComments = true
  of "bash":
    result.singleQuoteStrings = true
    result.hashComments = true
    result.allowBashTest = true
    result.allowSingleEqCmp = true
  of "php":
    result.singleQuoteStrings = true
    result.hashComments = true
    result.slashComments = true
    result.cBlockComments = true
  of "nim":
    result.hashComments = true
    result.nimBlockComments = true
    result.allowWhen = true
  of "noir":
    result.slashComments = true
    result.cBlockComments = true
    result.bitwiseBoolOps = true
    result.allowIfLet = true
  of "rust":
    result.slashComments = true
    result.cBlockComments = true
    result.allowIfLet = true
  of "go":
    result.slashComments = true
    result.cBlockComments = true
    result.backtickStrings = true
    result.allowInitClause = true
  of "c", "cpp":
    result.slashComments = true
    result.cBlockComments = true
    result.allowInitClause = true
  of "solidity":
    result.singleQuoteStrings = true
    result.slashComments = true
    result.cBlockComments = true
  of "cairo", "move", "sway", "aiken":
    result.slashComments = true
    result.cBlockComments = true
    result.allowIfLet = true
    if lang == "aiken":
      result.allowWhen = true
  of "cadence", "circom", "leo", "tolk", "java", "csharp", "zig", "kotlin", "swift":
    result.slashComments = true
    result.cBlockComments = true
    if lang in ["csharp"]:
      result.allowInitClause = true
    if lang in ["swift"]:
      result.allowIfLet = true
    if lang in ["kotlin"]:
      result.allowWhen = true
  else:
    # Generic / unspecified language (preserves single-line backward compat).
    result.hashComments = true
    result.slashComments = true
    result.cBlockComments = true
    result.bitwiseBoolOps = true
    result.allowInitClause = true
    result.allowIfLet = true
    result.allowUnless = true
    result.allowWhen = true

# ---------------------------------------------------------------------------
# Basic lexical helpers (language-aware strings, chars, lifetimes, comments)
# ---------------------------------------------------------------------------

func isIdentChar(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

func matchKeywordAt(text: string; pos, limit: int; kw: string): bool =
  if pos < 0 or pos + kw.len > limit:
    return false
  for j in 0 ..< kw.len:
    if text[pos + j] != kw[j]:
      return false
  if pos > 0 and isIdentChar(text[pos - 1]):
    return false
  if pos + kw.len < limit and isIdentChar(text[pos + kw.len]):
    return false
  true

func singleQuoteLiteralEnd(text: string; i, limit: int;
                           profile: LangSyntaxProfile): int =
  ## If `text[i] == '\''` begins a string or char literal under `profile`,
  ## return the exclusive index just past its closing `'`; otherwise return -1
  ## (e.g. a Rust/Noir lifetime `'a` or `'static`).
  if i >= limit or text[i] != '\'':
    return -1
  if profile.singleQuoteStrings:
    # Triple single-quoted string (`'''...'''`) in Python.
    if profile.lang == "python" and i + 2 < limit and
       text[i + 1] == '\'' and text[i + 2] == '\'':
      var j = i + 3
      while j + 2 < limit:
        if text[j] == '\\':
          j += 2
          continue
        if text[j] == '\'' and text[j + 1] == '\'' and text[j + 2] == '\'':
          return j + 3
        inc j
      return limit
    var j = i + 1
    while j < limit:
      let c = text[j]
      if c == '\\' and profile.lang != "sql":
        j += 2
        continue
      if c == '\'':
        if profile.lang == "sql" and j + 1 < limit and text[j + 1] == '\'':
          j += 2
          continue
        return j + 1
      if c == '\n':
        return j
      inc j
    return limit

  # Non-single-quote-string languages (Rust/Noir/C/C++/Go/Nim/Java/Zig/...):
  # Match character literals `'a'`, `'\n'`, `'\''`, `'\x7f'`, `'\u{1234}'`
  # while NEVER treating a lifetime `'a` or `'static` as a literal.
  if i + 2 < limit and text[i + 1] != '\\' and text[i + 1] != '\n' and
     text[i + 1] != '\'' and text[i + 2] == '\'':
    return i + 3
  if i + 3 < limit and text[i + 1] == '\\':
    var j = i + 2
    if j < limit:
      inc j
    while j < limit and j - i <= 12 and text[j] != '\n':
      if text[j] == '\'':
        return j + 1
      inc j
  # Generic/unknown language fallback: if a closed single-quoted literal on the
  # same line contains characters that cannot be a Rust lifetime (e.g. `#`, `/`,
  # spaces, quotes), treat it as a single-quoted string.
  if profile.lang.len == 0:
    var j = i + 1
    var sawNonIdent = false
    while j < limit and text[j] != '\n':
      if text[j] == '\\':
        sawNonIdent = true
        j += 2
        continue
      if text[j] == '\'':
        if sawNonIdent:
          return j + 1
        return -1
      if not isIdentChar(text[j]):
        sawNonIdent = true
      inc j
  -1

func doubleQuoteLiteralEnd(text: string; i, limit: int;
                           profile: LangSyntaxProfile): int =
  ## If `text[i] == '"'`, return exclusive index just past the closing `"`.
  if i >= limit or text[i] != '"':
    return -1
  if profile.lang in ["python", "nim", "kotlin", "swift"] and i + 2 < limit and
     text[i + 1] == '"' and text[i + 2] == '"':
    var j = i + 3
    while j + 2 < limit:
      if text[j] == '\\' and profile.lang == "python":
        j += 2
        continue
      if text[j] == '"' and text[j + 1] == '"' and text[j + 2] == '"':
        return j + 3
      inc j
    return limit
  var j = i + 1
  while j < limit:
    let c = text[j]
    if c == '\\':
      j += 2
      continue
    if c == '"':
      return j + 1
    if c == '\n':
      return j
    inc j
  limit

func backtickLiteralEnd(text: string; i, limit: int;
                        profile: LangSyntaxProfile): int =
  if not profile.backtickStrings or i >= limit or text[i] != '`':
    return -1
  var j = i + 1
  while j < limit:
    if text[j] == '\\' and profile.lang != "go":
      j += 2
      continue
    if text[j] == '`':
      return j + 1
    inc j
  limit

func skipLiteral(text: string; i, limit: int; profile: LangSyntaxProfile): int =
  ## If `text[i]` starts a string/char literal, return index just past it; else -1.
  if i >= limit:
    return -1
  case text[i]
  of '"': doubleQuoteLiteralEnd(text, i, limit, profile)
  of '\'': singleQuoteLiteralEnd(text, i, limit, profile)
  of '`': backtickLiteralEnd(text, i, limit, profile)
  else: -1

func maskComments*(source: string; profile: LangSyntaxProfile): string =
  ## Produce a same-length copy of `source` where all comment bytes (except
  ## `\n` and `\r`) are replaced with `' '` so byte offsets remain 1-to-1.
  result = source
  let n = source.len
  var i = 0
  while i < n:
    let litEnd = skipLiteral(source, i, n, profile)
    if litEnd > i:
      i = litEnd
      continue

    let c = source[i]
    # Nim nested block comments `#[ ... ]#`.
    if profile.nimBlockComments and c == '#' and i + 1 < n and source[i + 1] == '[':
      var depth = 1
      result[i] = ' '
      result[i + 1] = ' '
      i += 2
      while i < n and depth > 0:
        if source[i] == '#' and i + 1 < n and source[i + 1] == '[':
          inc depth
          result[i] = ' '
          result[i + 1] = ' '
          i += 2
        elif source[i] == ']' and i + 1 < n and source[i + 1] == '#':
          dec depth
          result[i] = ' '
          result[i + 1] = ' '
          i += 2
        else:
          if source[i] notin {'\n', '\r'}:
            result[i] = ' '
          inc i
      continue

    # C-style block comments `/* ... */`.
    if profile.cBlockComments and c == '/' and i + 1 < n and source[i + 1] == '*':
      result[i] = ' '
      result[i + 1] = ' '
      i += 2
      while i < n:
        if source[i] == '*' and i + 1 < n and source[i + 1] == '/':
          result[i] = ' '
          result[i + 1] = ' '
          i += 2
          break
        if source[i] notin {'\n', '\r'}:
          result[i] = ' '
        inc i
      continue

    # Lua block comments `--[[ ... ]]`.
    if profile.luaBlockComments and c == '-' and i + 3 < n and
       source[i + 1] == '-' and source[i + 2] == '[' and source[i + 3] == '[':
      for k in i ..< i + 4:
        result[k] = ' '
      i += 4
      while i < n:
        if source[i] == ']' and i + 1 < n and source[i + 1] == ']':
          result[i] = ' '
          result[i + 1] = ' '
          i += 2
          break
        if source[i] notin {'\n', '\r'}:
          result[i] = ' '
        inc i
      continue

    # Line comments: `//`, `#`, `--`.
    let isSlashLine = profile.slashComments and c == '/' and i + 1 < n and source[i + 1] == '/'
    let isHashLine = profile.hashComments and c == '#'
    let isDashLine = profile.dashComments and c == '-' and i + 1 < n and source[i + 1] == '-'
    if isSlashLine or isHashLine or isDashLine:
      while i < n and source[i] notin {'\n', '\r'}:
        result[i] = ' '
        inc i
      continue

    inc i

func trimSpan(text: string; a, b: int): tuple[startIdx, endIdx: int] =
  var s = a
  var e = b
  while s < e and text[s] in {' ', '\t', '\r', '\n'}:
    inc s
  while e > s and text[e - 1] in {' ', '\t', '\r', '\n'}:
    dec e
  (s, e)

func isWrappedByMatchingParens(text: string; s, e: int;
                               profile: LangSyntaxProfile): bool =
  ## True when `text[s ..< e]` begins with `(` and its matching `)` is at `e - 1`.
  if e - s < 2 or text[s] != '(' or text[e - 1] != ')':
    return false
  var depth = 0
  var i = s
  while i < e:
    let litEnd = skipLiteral(text, i, e, profile)
    if litEnd > i:
      i = litEnd
      continue
    let c = text[i]
    if c == '(':
      inc depth
    elif c == ')':
      dec depth
      if depth == 0 and i < e - 1:
        return false
    inc i
  depth == 0

func unwrapOuterParens(text: string; a, b: int;
                       profile: LangSyntaxProfile): tuple[startIdx, endIdx: int] =
  var (s, e) = trimSpan(text, a, b)
  while isWrappedByMatchingParens(text, s, e, profile):
    (s, e) = trimSpan(text, s + 1, e - 1)
  (s, e)

func findMatchingClose(text: string; openIdx, limit: int;
                       openCh, closeCh: char;
                       profile: LangSyntaxProfile): int =
  ## Return index of matching `closeCh` for `text[openIdx] == openCh`, or -1.
  if openIdx >= limit or text[openIdx] != openCh:
    return -1
  var depth = 0
  var i = openIdx
  while i < limit:
    let litEnd = skipLiteral(text, i, limit, profile)
    if litEnd > i:
      i = litEnd
      continue
    let c = text[i]
    if c == openCh:
      inc depth
    elif c == closeCh:
      dec depth
      if depth == 0:
        return i
    inc i
  -1

func startsWithBinaryContinuation(text: string; pos, limit: int;
                                  profile: LangSyntaxProfile): bool =
  ## True when `text[pos ..< limit]` starts with an infix/postfix operator that
  ## continues an expression after a closing `)`.
  if pos >= limit:
    return false
  let c = text[pos]
  if c in {'.', '[', '+', '-', '*', '/', '%', '&', '|', '^', '=', '!', '<', '>', '~'}:
    return true
  for kw in ["and", "or", "in", "not", "is", "as"]:
    if matchKeywordAt(text, pos, limit, kw):
      return true
  if profile.allowBashTest and pos + 2 < limit and text[pos] == '-':
    let flag = text[pos .. pos + 2]
    if flag in ["-eq", "-ne", "-gt", "-ge", "-lt", "-le", "-a ", "-o "]:
      return true
  false

func startsWithLogicalContinuation(text: string; pos, limit: int;
                                   profile: LangSyntaxProfile): bool =
  ## True when `text[pos ..< limit]` begins with a logical operator (`&&`, `||`,
  ## `and`, `or`, or Noir `&`/`|`) indicating multi-line condition continuation.
  if pos >= limit:
    return false
  if pos + 1 < limit and text[pos .. pos + 1] in ["&&", "||"]:
    return true
  if matchKeywordAt(text, pos, limit, "and") or matchKeywordAt(text, pos, limit, "or"):
    return true
  if profile.bitwiseBoolOps and text[pos] in {'&', '|'}:
    let next = if pos + 1 < limit: text[pos + 1] else: '\0'
    if next != '=':
      return true
  false

func endsWithLogicalContinuation(text: string; lineStart, lineEnd: int;
                                 profile: LangSyntaxProfile): bool =
  ## True when the last non-whitespace token on `text[lineStart ..< lineEnd]`
  ## is a line-continuing logical operator or explicit `\` continuation.
  var e = lineEnd
  while e > lineStart and text[e - 1] in {' ', '\t', '\r'}:
    dec e
  if e <= lineStart:
    return false
  if text[e - 1] == '\\':
    return true
  if e - lineStart >= 2 and text[e - 2 ..< e] in ["&&", "||"]:
    return true
  if e - lineStart >= 3 and matchKeywordAt(text, e - 3, e, "and"):
    return true
  if e - lineStart >= 2 and matchKeywordAt(text, e - 2, e, "or"):
    return true
  if profile.bitwiseBoolOps and text[e - 1] in {'&', '|'}:
    let prev = if e - 2 >= lineStart: text[e - 2] else: '\0'
    if prev != text[e - 1]:
      return true
  false

func findLastTopLevelSemicolon(text: string; s, e: int;
                               profile: LangSyntaxProfile): int =
  ## Find the last `;` at bracket depth 0 outside strings in `text[s ..< e]`.
  result = -1
  var parenDepth = 0
  var bracketDepth = 0
  var braceDepth = 0
  var i = s
  while i < e:
    let litEnd = skipLiteral(text, i, e, profile)
    if litEnd > i:
      i = litEnd
      continue
    case text[i]
    of '(': inc parenDepth
    of ')':
      if parenDepth > 0: dec parenDepth
    of '[': inc bracketDepth
    of ']':
      if bracketDepth > 0: dec bracketDepth
    of '{': inc braceDepth
    of '}':
      if braceDepth > 0: dec braceDepth
    of ';':
      if parenDepth == 0 and bracketDepth == 0 and braceDepth == 0:
        result = i
    else:
      discard
    inc i

func stripInitClause(masked: string; s, e: int;
                     profile: LangSyntaxProfile): tuple[startIdx, endIdx: int] =
  ## Strip Go / C++17+ init clauses like `err := run(); err != nil` or
  ## `auto x = f(); x > 0` so only the condition expression is highlighted.
  result = (s, e)
  if not profile.allowInitClause:
    return
  let semi = findLastTopLevelSemicolon(masked, s, e, profile)
  if semi >= s and semi + 1 < e:
    let after = unwrapOuterParens(masked, semi + 1, e, profile)
    if after.startIdx < after.endIdx:
      return after

func findPostfixConditional(masked: string; lineStart, lineEnd: int;
                            profile: LangSyntaxProfile):
    tuple[found: bool, condStart: int, negated: bool] =
  ## Find Ruby/Perl postfix `stmt if cond` or `stmt unless cond` on one line.
  if not profile.allowPostfixCond:
    return (false, 0, false)
  var parenDepth = 0
  var bracketDepth = 0
  var braceDepth = 0
  var i = lineStart
  while i < lineEnd:
    let litEnd = skipLiteral(masked, i, lineEnd, profile)
    if litEnd > i:
      i = litEnd
      continue
    case masked[i]
    of '(': inc parenDepth
    of ')':
      if parenDepth > 0: dec parenDepth
    of '[': inc bracketDepth
    of ']':
      if bracketDepth > 0: dec bracketDepth
    of '{': inc braceDepth
    of '}':
      if braceDepth > 0: dec braceDepth
    else:
      if parenDepth == 0 and bracketDepth == 0 and braceDepth == 0:
        if matchKeywordAt(masked, i, lineEnd, "if"):
          return (true, i + 2, false)
        if profile.allowUnless and matchKeywordAt(masked, i, lineEnd, "unless"):
          return (true, i + 6, true)
    inc i
  (false, 0, false)

func extractConditionFromMasked*(
    masked: string;
    lineStart, lineEnd: int;
    profile: LangSyntaxProfile):
    tuple[found: bool, startIdx: int, endIdx: int, negated: bool] =
  ## Extract the 0-based `[startIdx, endIdx)` byte range (possibly spanning
  ## multiple lines of `masked`) of the condition expression starting on the
  ## line `masked[lineStart ..< lineEnd]`.
  ##
  ## Returns `found = false` for plain `else` lines (`} else {`, `else:`, `else`)
  ## and non-conditional lines.
  let totalLen = masked.len
  var (s, e) = trimSpan(masked, lineStart, lineEnd)
  if s >= e:
    return (false, 0, 0, false)

  # Skip leading closing braces (e.g. `} else if cond {` or `} else {`).
  while s < e and masked[s] in {'}', ' ', '\t'}:
    inc s
  if s >= e:
    return (false, 0, 0, false)

  var condStart = -1
  var negated = false
  if matchKeywordAt(masked, s, e, "else"):
    var afterElse = s + 4
    while afterElse < e and masked[afterElse] in {' ', '\t'}:
      inc afterElse
    if matchKeywordAt(masked, afterElse, e, "if"):
      condStart = afterElse + 2
    else:
      # Plain `else` line has no condition expression.
      return (false, 0, 0, false)
  elif matchKeywordAt(masked, s, e, "elif"):
    condStart = s + 4
  elif matchKeywordAt(masked, s, e, "elsif"):
    condStart = s + 5
  elif matchKeywordAt(masked, s, e, "elseif"):
    condStart = s + 6
  elif matchKeywordAt(masked, s, e, "if"):
    condStart = s + 2
    # C++17 `if constexpr (...)` / C++23 `if consteval`
    var afterIf = condStart
    while afterIf < e and masked[afterIf] in {' ', '\t'}:
      inc afterIf
    if matchKeywordAt(masked, afterIf, e, "constexpr"):
      condStart = afterIf + 9
  elif profile.allowUnless and matchKeywordAt(masked, s, e, "unless"):
    condStart = s + 6
    negated = true
  elif matchKeywordAt(masked, s, e, "while"):
    condStart = s + 5
  elif profile.allowWhen and matchKeywordAt(masked, s, e, "when"):
    condStart = s + 4
  else:
    let pf = findPostfixConditional(masked, s, e, profile)
    if pf.found:
      condStart = pf.condStart
      negated = pf.negated
    else:
      return (false, 0, 0, false)

  # Advance past horizontal whitespace after the keyword.
  while condStart < totalLen and masked[condStart] in {' ', '\t'}:
    inc condStart
  if condStart >= totalLen:
    return (false, 0, 0, false)

  # Bash `if [[ ... ]]; then` or `if [ ... ]; then`.
  if profile.allowBashTest and masked[condStart] == '[':
    if condStart + 1 < totalLen and masked[condStart + 1] == '[':
      # Find matching `]]`.
      var j = condStart + 2
      while j + 1 < totalLen:
        let litEnd = skipLiteral(masked, j, totalLen, profile)
        if litEnd > j:
          j = litEnd
          continue
        if masked[j] == ']' and masked[j + 1] == ']':
          let trimmed = unwrapOuterParens(masked, condStart + 2, j, profile)
          if trimmed.startIdx < trimmed.endIdx:
            return (true, trimmed.startIdx, trimmed.endIdx, negated)
          return (false, 0, 0, false)
        inc j
    else:
      let closeBr = findMatchingClose(masked, condStart, totalLen, '[', ']', profile)
      if closeBr > condStart + 1:
        let trimmed = unwrapOuterParens(masked, condStart + 1, closeBr, profile)
        if trimmed.startIdx < trimmed.endIdx:
          return (true, trimmed.startIdx, trimmed.endIdx, negated)
        return (false, 0, 0, false)

  # C-style parenthesized header: `if (cond) {`, `if (cond) return x;`,
  # `if (\n  a &&\n  b\n) {`, `if (auto x = f(); x > 0) {`.
  if masked[condStart] == '(':
    let closeParen = findMatchingClose(masked, condStart, totalLen, '(', ')', profile)
    if closeParen > condStart:
      var after = closeParen + 1
      while after < totalLen and masked[after] in {' ', '\t'}:
        inc after
      var continuesExpr = false
      if after < totalLen and masked[after] notin {'\n', '\r'}:
        if startsWithBinaryContinuation(masked, after, totalLen, profile):
          continuesExpr = true
      elif after < totalLen and masked[after] in {'\n', '\r'}:
        # Only continue past `)` across a newline if the next line starts with a
        # logical operator (e.g. `if (a)\n  && (b) {`).
        var nextLinePos = after
        while nextLinePos < totalLen and masked[nextLinePos] in {'\r', '\n', ' ', '\t'}:
          inc nextLinePos
        if startsWithLogicalContinuation(masked, nextLinePos, totalLen, profile):
          continuesExpr = true
      if not continuesExpr:
        var (cs, ce) = unwrapOuterParens(masked, condStart, closeParen + 1, profile)
        (cs, ce) = stripInitClause(masked, cs, ce, profile)
        if cs < ce:
          return (true, cs, ce, negated)
        return (false, 0, 0, false)

  # General multi-line scan for unparenthesized or compound conditions:
  # stops at depth-0 `{`, `:` (not `::` / `:=`), `then`, `do`, `;` (Bash),
  # or end-of-line when no parens/brackets are open and no binary logical
  # continuation operator connects the next line.
  var parenDepth = 0
  var bracketDepth = 0
  var braceDepth = 0
  var curLineStart = lineStart
  var i = condStart
  var condEnd = totalLen
  while i < totalLen:
    let litEnd = skipLiteral(masked, i, totalLen, profile)
    if litEnd > i:
      i = litEnd
      continue
    let c = masked[i]
    if c == '\n':
      if parenDepth == 0 and bracketDepth == 0 and braceDepth == 0:
        var nextStart = i + 1
        while nextStart < totalLen and masked[nextStart] in {' ', '\t'}:
          inc nextStart
        let contPrev = endsWithLogicalContinuation(masked, curLineStart, i, profile)
        let contNext = nextStart < totalLen and masked[nextStart] notin {'\n', '\r'} and
                       startsWithLogicalContinuation(masked, nextStart, totalLen, profile)
        if not contPrev and not contNext:
          condEnd = i
          break
      curLineStart = i + 1
      inc i
      continue
    case c
    of '(': inc parenDepth
    of ')':
      if parenDepth > 0: dec parenDepth
    of '[': inc bracketDepth
    of ']':
      if bracketDepth > 0: dec bracketDepth
    of '{':
      if parenDepth == 0 and bracketDepth == 0 and braceDepth == 0:
        condEnd = i
        break
      inc braceDepth
    of '}':
      if braceDepth > 0: dec braceDepth
    of ':':
      if parenDepth == 0 and bracketDepth == 0 and braceDepth == 0:
        let prev = if i > condStart: masked[i - 1] else: '\0'
        let next = if i + 1 < totalLen: masked[i + 1] else: '\0'
        # Exclude `::` scope operator and `:=` Go short var / Python walrus!
        if prev != ':' and next notin {':', '='}:
          condEnd = i
          break
    of ';':
      if parenDepth == 0 and bracketDepth == 0 and braceDepth == 0 and
         (profile.allowBashTest or profile.lang == "ruby"):
        condEnd = i
        break
    else:
      if parenDepth == 0 and bracketDepth == 0 and braceDepth == 0:
        if matchKeywordAt(masked, i, totalLen, "then"):
          condEnd = i
          break
        if profile.lang == "ruby" and matchKeywordAt(masked, i, totalLen, "do"):
          condEnd = i
          break
    inc i

  # Strip trailing line-continuation backslash if any.
  var (cs, ce) = trimSpan(masked, condStart, condEnd)
  while ce > cs and masked[ce - 1] == '\\':
    dec ce
    (cs, ce) = trimSpan(masked, cs, ce)
  (cs, ce) = unwrapOuterParens(masked, cs, ce, profile)
  (cs, ce) = stripInitClause(masked, cs, ce, profile)
  if cs >= ce:
    return (false, 0, 0, false)
  (true, cs, ce, negated)

func extractConditionRange*(line: string; languageId: string = ""):
    tuple[found: bool, startIdx: int, endIdx: int] =
  ## Extract the 0-based `[startIdx, endIdx)` byte range of the condition
  ## expression on a single conditional header line.
  ##
  ## Returns `found = false` for plain `else` lines (`} else {`, `else:`) and
  ## non-conditional lines.
  let profile = syntaxProfileFor(languageId)
  let masked = maskComments(line, profile)
  let res = extractConditionFromMasked(masked, 0, masked.len, profile)
  (res.found, res.startIdx, res.endIdx)

# ---------------------------------------------------------------------------
# Compound boolean expression splitting (multi-line & language-aware)
# ---------------------------------------------------------------------------

func findTopLevelOp(masked: string; s, e: int; symOp, wordOp: string;
                    profile: LangSyntaxProfile): seq[tuple[opStart, opEnd: int]] =
  ## Find all occurrences of `symOp` (`&&`, `||`, `&`, `|`) or keyword `wordOp`
  ## (`and`, `or`, `-a`, `-o`) at parenthesis/bracket/brace depth 0 outside
  ## string/char literals.
  result = @[]
  var parenDepth = 0
  var bracketDepth = 0
  var braceDepth = 0
  var i = s
  while i < e:
    let litEnd = skipLiteral(masked, i, e, profile)
    if litEnd > i:
      i = litEnd
      continue
    let c = masked[i]
    case c
    of '(': inc parenDepth
    of ')':
      if parenDepth > 0: dec parenDepth
    of '[': inc bracketDepth
    of ']':
      if bracketDepth > 0: dec bracketDepth
    of '{': inc braceDepth
    of '}':
      if braceDepth > 0: dec braceDepth
    else:
      discard

    if parenDepth == 0 and bracketDepth == 0 and braceDepth == 0:
      if symOp.len > 0 and i + symOp.len <= e and masked[i ..< i + symOp.len] == symOp:
        var ok = true
        if symOp == "&":
          # Exclude `&&`, `&=`, and unary borrow `&x`.
          let prev = if i > s: masked[i - 1] else: '\0'
          let next = if i + 1 < e: masked[i + 1] else: '\0'
          if prev == '&' or next in {'&', '='}:
            ok = false
          else:
            var k = i - 1
            while k >= s and masked[k] in {' ', '\t', '\r', '\n'}: dec k
            if k < s or masked[k] notin {'a'..'z', 'A'..'Z', '0'..'9', '_', ')', ']'}:
              ok = false
        elif symOp == "|":
          let prev = if i > s: masked[i - 1] else: '\0'
          let next = if i + 1 < e: masked[i + 1] else: '\0'
          if prev == '|' or next in {'|', '='}:
            ok = false
        if ok:
          result.add((i, i + symOp.len))
          i += symOp.len
          continue
      if wordOp.len > 0 and matchKeywordAt(masked, i, e, wordOp):
        result.add((i, i + wordOp.len))
        i += wordOp.len
        continue
      if profile.allowBashTest and wordOp in ["and", "or"]:
        let flag = if wordOp == "and": "-a" else: "-o"
        if i + 2 <= e and masked[i ..< i + 2] == flag:
          let beforeOk = i == s or masked[i - 1] in {' ', '\t', '\r', '\n'}
          let afterOk = i + 2 == e or masked[i + 2] in {' ', '\t', '\r', '\n'}
          if beforeOk and afterOk:
            result.add((i, i + 2))
            i += 2
            continue
    inc i

func parseCondTreeMasked*(masked: string; a, b: int;
                          profile: LangSyntaxProfile): AstCondNode =
  let (s, e) = unwrapOuterParens(masked, a, b, profile)
  if s >= e:
    return AstCondNode(kind: acnkAtom, startByte: s, endByte: e)

  # Lowest precedence first: `||` / `or` / Noir boolean `|`.
  var orOps = findTopLevelOp(masked, s, e, "||", "or", profile)
  if orOps.len == 0 and profile.bitwiseBoolOps:
    orOps = findTopLevelOp(masked, s, e, "|", "", profile)
  if orOps.len > 0:
    var children: seq[AstCondNode] = @[]
    var cur = s
    for op in orOps:
      children.add(parseCondTreeMasked(masked, cur, op.opStart, profile))
      cur = op.opEnd
    children.add(parseCondTreeMasked(masked, cur, e, profile))
    return AstCondNode(kind: acnkOr, startByte: s, endByte: e, children: children)

  # Next precedence: `&&` / `and` / Noir boolean `&`.
  var andOps = findTopLevelOp(masked, s, e, "&&", "and", profile)
  if andOps.len == 0 and profile.bitwiseBoolOps:
    andOps = findTopLevelOp(masked, s, e, "&", "", profile)
  if andOps.len > 0:
    var children: seq[AstCondNode] = @[]
    var cur = s
    for op in andOps:
      children.add(parseCondTreeMasked(masked, cur, op.opStart, profile))
      cur = op.opEnd
    children.add(parseCondTreeMasked(masked, cur, e, profile))
    return AstCondNode(kind: acnkAnd, startByte: s, endByte: e, children: children)

  AstCondNode(kind: acnkAtom, startByte: s, endByte: e)

# ---------------------------------------------------------------------------
# Lightweight multi-language runtime truthiness evaluator for sub-conditions
# ---------------------------------------------------------------------------

func parseBoolText(raw: string): TriBool =
  let t = raw.strip().toLowerAscii()
  if t == "true": tbTrue
  elif t == "false": tbFalse
  else: tbUnknown

func isNullishText(raw: string): bool =
  let t = raw.strip().toLowerAscii()
  t in ["null", "nil", "none", "undefined", "nullptr"]

func unquoteStringLiteral(raw: string): tuple[isQuoted: bool, text: string] =
  let s = raw.strip()
  if s.len >= 2 and ((s[0] == '"' and s[^1] == '"') or
                     (s[0] == '\'' and s[^1] == '\'') or
                     (s[0] == '`' and s[^1] == '`')):
    return (true, s[1 .. ^2])
  (false, s)

func isBoolLikeFieldName(name: string): bool =
  let low = name.strip().toLowerAscii()
  if low.len == 0:
    return false
  if low.startsWith("is_") or low.startsWith("has_") or low.startsWith("can_") or
     low.startsWith("should_") or low.startsWith("was_") or low.startsWith("allow_"):
    return true
  if low in ["active", "enabled", "disabled", "valid", "invalid", "ok", "flag",
             "ready", "done", "empty", "found", "matched", "settled",
             "solvent", "insolvent", "open", "closed", "verified", "paused"]:
    return true
  let clean = name.strip()
  for prefix in ["is", "has", "can"]:
    if clean.len > prefix.len and clean.startsWith(prefix) and
       clean[prefix.len] in {'A'..'Z'}:
      return true
  false

func splitPositionalTupleArgs(structText: string): seq[string] =
  result = @[]
  let trimmed = structText.strip()
  let openIdx = trimmed.find('(')
  if openIdx < 0 or trimmed.len < 2 or trimmed[^1] != ')':
    return
  var depth = 0
  var inStr = false
  var argStart = openIdx + 1
  for i in openIdx + 1 ..< trimmed.len - 1:
    let c = trimmed[i]
    if c == '"':
      inStr = not inStr
    elif not inStr:
      if c in {'(', '[', '{'}:
        inc depth
      elif c in {')', ']', '}'}:
        if depth > 0: dec depth
      elif depth == 0 and c in {':', '='}:
        return @[]
      elif depth == 0 and c == ',':
        result.add(trimmed[argStart ..< i].strip())
        argStart = i + 1
  let lastArg = trimmed[argStart ..< trimmed.len - 1].strip()
  if lastArg.len > 0:
    result.add(lastArg)

func extractStructField(structText, fieldName: string): tuple[found: bool, val: string] =
  let key = fieldName.strip()
  if key.len == 0 or structText.len == 0:
    return (false, "")
  var i = 0
  while i < structText.len:
    if matchKeywordAt(structText, i, structText.len, key):
      var j = i + key.len
      while j < structText.len and structText[j] in {' ', '\t'}:
        inc j
      if j < structText.len and structText[j] in {':', '='}:
        inc j
        while j < structText.len and structText[j] in {' ', '\t'}:
          inc j
        let valStart = j
        var depth = 0
        var inStr = false
        while j < structText.len:
          let c = structText[j]
          if c == '"':
            inStr = not inStr
          elif not inStr:
            if c in {'(', '[', '{'}: inc depth
            elif c in {')', ']', '}'}:
              if depth == 0: break
              dec depth
            elif c == ',' and depth == 0:
              break
          inc j
        let v = structText[valStart ..< j].strip()
        if v.len > 0:
          return (true, v)
    inc i

  if isBoolLikeFieldName(key):
    let args = splitPositionalTupleArgs(structText)
    var boolMatch = ""
    var boolCount = 0
    for arg in args:
      let low = arg.toLowerAscii()
      if low == "true" or low == "false":
        boolMatch = low
        inc boolCount
    if boolCount == 1:
      return (true, boolMatch)
  (false, "")

func stripBashVarDecor(expr: string): string =
  ## Turn `$a`, `"$a"`, `${a}` into `a` for variable table lookup in Bash.
  var s = expr.strip()
  if s.len >= 2 and s[0] == '"' and s[^1] == '"':
    s = s[1 .. ^2].strip()
  if s.startsWith("${") and s.endsWith("}") and s.len > 3:
    return s[2 .. ^2].strip()
  if s.startsWith("$") and s.len > 1:
    return s[1 .. ^1].strip()
  s

func lookupExprValue(expr: string; values: Table[string, string];
                     profile: LangSyntaxProfile): tuple[found: bool, val: string] =
  let clean = expr.strip()
  if clean.len == 0:
    return (false, "")
  if values.hasKey(clean):
    return (true, values[clean])
  if profile.allowBashTest:
    let stripped = stripBashVarDecor(clean)
    if stripped != clean and values.hasKey(stripped):
      return (true, values[stripped])
  # Dotted field access like `note.is_active` from recorded `note`.
  let dotIdx = clean.find('.')
  if dotIdx > 0 and dotIdx < clean.len - 1:
    let baseName = clean[0 ..< dotIdx].strip()
    let fieldRest = clean[dotIdx + 1 .. ^1].strip()
    if values.hasKey(baseName):
      let (ok, fieldVal) = extractStructField(values[baseName], fieldRest)
      if ok:
        return (true, fieldVal)
  (false, "")

func tryParseNumber(raw: string): tuple[ok: bool, val: float] =
  var s = raw.strip()
  if s.len == 0:
    return (false, 0.0)
  s = s.replace("_", "")
  if s.len > 2 and (s.startsWith("0x") or s.startsWith("0X")):
    try:
      return (true, float(parseHexInt(s)))
    except CatchableError:
      return (false, 0.0)
  var numEnd = s.len
  for suffix in ["u256", "i256", "u128", "i128", "usize", "isize", "u64", "i64",
                 "u32", "i32", "u16", "i16", "u8", "i8", "f64", "f32", "ull", "ll", "ul", "u", "l"]:
    if s.endsWith(suffix) and s.len > suffix.len and s[s.len - suffix.len - 1] in {'0'..'9'}:
      numEnd = s.len - suffix.len
      break
  let candidate = s[0 ..< numEnd]
  try:
    return (true, parseFloat(candidate))
  except CatchableError:
    return (false, 0.0)

func findTopLevelArithOp(expr: string; ops: set[char];
                         profile: LangSyntaxProfile):
    tuple[found: bool, op: char, lhs: string, rhs: string] =
  # Forward scan so string/char literal handling matches `skipLiteral`,
  # remembering the rightmost depth-0 binary operator (left-associative).
  var parenDepth = 0
  var bracketDepth = 0
  var lastIdx = -1
  var lastOp = '\0'
  var i = 0
  while i < expr.len:
    let litEnd = skipLiteral(expr, i, expr.len, profile)
    if litEnd > i:
      i = litEnd
      continue
    let c = expr[i]
    case c
    of '(': inc parenDepth
    of ')':
      if parenDepth > 0: dec parenDepth
    of '[': inc bracketDepth
    of ']':
      if bracketDepth > 0: dec bracketDepth
    else:
      discard
    if parenDepth == 0 and bracketDepth == 0 and c in ops:
      var k = i - 1
      while k >= 0 and expr[k] in {' ', '\t', '\r', '\n'}:
        dec k
      if k >= 0 and expr[k] in {'a'..'z', 'A'..'Z', '0'..'9', '_', ')', ']'}:
        lastIdx = i
        lastOp = c
    inc i
  if lastIdx >= 0:
    return (true, lastOp, expr[0 ..< lastIdx].strip(), expr[lastIdx + 1 .. ^1].strip())
  (false, '\0', "", "")

func resolveOperandText(expr: string; values: Table[string, string];
                        profile: LangSyntaxProfile): tuple[found: bool, val: string] =
  let (s, e) = unwrapOuterParens(expr, 0, expr.len, profile)
  let clean = expr[s ..< e].strip()
  if clean.len == 0:
    return (false, "")
  # Direct exact match (including Bash `$a` / `"$a"` BEFORE treating `"$a"` as a string literal).
  if profile.allowBashTest:
    let bashVar = stripBashVarDecor(clean)
    if bashVar != clean and values.hasKey(bashVar):
      return (true, values[bashVar])
  let low = clean.toLowerAscii()
  if low == "true" or low == "false":
    return (true, low)
  if isNullishText(clean):
    return (true, low)
  if clean.len >= 2 and ((clean[0] == '"' and clean[^1] == '"') or
                         (clean[0] == '\'' and clean[^1] == '\'') or
                         (clean[0] == '`' and clean[^1] == '`')):
    return (true, clean)
  let (isNum, _) = tryParseNumber(clean)
  if isNum:
    return (true, clean)
  # Strip simple cast like `x as u64`.
  let asIdx = clean.find(" as ")
  if asIdx > 0:
    let baseExpr = clean[0 ..< asIdx].strip()
    let looked = lookupExprValue(baseExpr, values, profile)
    if looked.found:
      return looked
  let direct = lookupExprValue(clean, values, profile)
  if direct.found:
    return direct
  # Simple arithmetic sub-expressions like `(vault_u64 - total_debit)`.
  var arith = findTopLevelArithOp(clean, {'+', '-'}, profile)
  if not arith.found:
    arith = findTopLevelArithOp(clean, {'*'}, profile)
  if arith.found and arith.lhs.len > 0 and arith.rhs.len > 0:
    let lhsRes = resolveOperandText(arith.lhs, values, profile)
    let rhsRes = resolveOperandText(arith.rhs, values, profile)
    if lhsRes.found and rhsRes.found:
      let (lOk, lVal) = tryParseNumber(lhsRes.val)
      let (rOk, rVal) = tryParseNumber(rhsRes.val)
      if lOk and rOk:
        let computed =
          case arith.op
          of '+': lVal + rVal
          of '-': lVal - rVal
          of '*': lVal * rVal
          else: 0.0
        return (true, $computed)
  (false, "")

func findTopLevelComparison(expr: string; profile: LangSyntaxProfile):
    tuple[found: bool, op: string, lhs: string, rhs: string] =
  var parenDepth = 0
  var bracketDepth = 0
  var braceDepth = 0
  var i = 0
  while i < expr.len:
    let litEnd = skipLiteral(expr, i, expr.len, profile)
    if litEnd > i:
      i = litEnd
      continue
    let c = expr[i]
    case c
    of '(': inc parenDepth
    of ')':
      if parenDepth > 0: dec parenDepth
    of '[': inc bracketDepth
    of ']':
      if bracketDepth > 0: dec bracketDepth
    of '{': inc braceDepth
    of '}':
      if braceDepth > 0: dec braceDepth
    else:
      discard
    if parenDepth == 0 and bracketDepth == 0 and braceDepth == 0:
      # 3-character JS/TS strict equality operators.
      if i + 2 < expr.len:
        let three = expr[i .. i + 2]
        if three in ["===", "!=="]:
          return (true, three, expr[0 ..< i].strip(), expr[i + 3 .. ^1].strip())
      # 2-character comparisons (including Lua `~=` and SQL `<>`).
      if i + 1 < expr.len:
        let two = expr[i .. i + 1]
        if two in ["==", "!=", ">=", "<=", "~=", "<>"]:
          return (true, two, expr[0 ..< i].strip(), expr[i + 2 .. ^1].strip())
      # 1-character `<`, `>`, and single `=` in Bash/SQL.
      if c in {'>', '<'}:
        let prev = if i > 0: expr[i - 1] else: '\0'
        let next = if i + 1 < expr.len: expr[i + 1] else: '\0'
        if not (c == '>' and prev in {'-', '=', '>'}) and
           not (c == '<' and (next == '<' or prev in {':', '<'})) and
           not (c == '>' and next == '>'):
          return (true, $c, expr[0 ..< i].strip(), expr[i + 1 .. ^1].strip())
      if profile.allowSingleEqCmp and c == '=':
        let prev = if i > 0: expr[i - 1] else: '\0'
        let next = if i + 1 < expr.len: expr[i + 1] else: '\0'
        if prev notin {'=', '!', '>', '<', '~', ':'} and next != '=':
          return (true, "==", expr[0 ..< i].strip(), expr[i + 1 .. ^1].strip())
      # Python / Nim keyword comparisons: `not in`, `in`, `is not`, `is`.
      if matchKeywordAt(expr, i, expr.len, "not"):
        var after = i + 3
        while after < expr.len and expr[after] in {' ', '\t', '\r', '\n'}:
          inc after
        if matchKeywordAt(expr, after, expr.len, "in"):
          return (true, "not in", expr[0 ..< i].strip(), expr[after + 2 .. ^1].strip())
      if matchKeywordAt(expr, i, expr.len, "in"):
        return (true, "in", expr[0 ..< i].strip(), expr[i + 2 .. ^1].strip())
      if matchKeywordAt(expr, i, expr.len, "is"):
        var after = i + 2
        while after < expr.len and expr[after] in {' ', '\t', '\r', '\n'}:
          inc after
        if matchKeywordAt(expr, after, expr.len, "not"):
          return (true, "is not", expr[0 ..< i].strip(), expr[after + 3 .. ^1].strip())
        return (true, "is", expr[0 ..< i].strip(), expr[i + 2 .. ^1].strip())
      # Bash test numeric operators: `-eq`, `-ne`, `-gt`, `-ge`, `-lt`, `-le`.
      if profile.allowBashTest and c == '-' and i + 2 < expr.len:
        let flag = expr[i .. i + 2]
        let beforeOk = i > 0 and expr[i - 1] in {' ', '\t'}
        let afterOk = i + 3 < expr.len and expr[i + 3] in {' ', '\t'}
        if beforeOk and afterOk and flag in ["-eq", "-ne", "-gt", "-ge", "-lt", "-le"]:
          let mapped =
            case flag
            of "-eq": "=="
            of "-ne": "!="
            of "-gt": ">"
            of "-ge": ">="
            of "-lt": "<"
            of "-le": "<="
            else: "=="
          return (true, mapped, expr[0 ..< i].strip(), expr[i + 3 .. ^1].strip())
    inc i
  (false, "", "", "")

func evalCollectionMembership(needleVal, haystackVal: string): TriBool =
  let h = haystackVal.strip()
  let (_, needleUnq) = unquoteStringLiteral(needleVal)
  # Container like `[1, 2, 3]`, `(1, 2)`, `{a, b}`.
  if h.len >= 2 and ((h[0] == '[' and h[^1] == ']') or
                     (h[0] == '{' and h[^1] == '}') or
                     (h[0] == '(' and h[^1] == ')')):
    let inner = h[1 .. ^2].strip()
    if inner.len == 0:
      return tbFalse
    for item in inner.split(','):
      let (_, itemUnq) = unquoteStringLiteral(item.strip())
      if itemUnq == needleUnq:
        return tbTrue
    return tbFalse
  # Substring check for quoted strings.
  let (hQuoted, hUnq) = unquoteStringLiteral(h)
  if hQuoted:
    return if needleUnq in hUnq: tbTrue else: tbFalse
  tbUnknown

func evalIfLetPattern(clean: string; values: Table[string, string];
                      profile: LangSyntaxProfile): TriBool =
  ## Evaluate Rust/Noir/Swift `let Some(x) = opt` or `let Ok(v) = res` when
  ## `opt` / `res` is recorded in `values`.
  if not matchKeywordAt(clean, 0, clean.len, "let"):
    return tbUnknown
  let eqIdx = clean.find('=')
  if eqIdx <= 3 or eqIdx + 1 >= clean.len:
    return tbUnknown
  if clean[eqIdx - 1] in {'=', '!', '<', '>'} or clean[eqIdx + 1] == '=':
    return tbUnknown
  let pat = clean[3 ..< eqIdx].strip()
  let rhsExpr = clean[eqIdx + 1 .. ^1].strip()
  let rhsRes = lookupExprValue(rhsExpr, values, profile)
  if not rhsRes.found:
    return tbUnknown
  let rhsVal = rhsRes.val.strip()
  if pat.startsWith("Some("):
    if rhsVal.startsWith("Some("): return tbTrue
    if rhsVal == "None": return tbFalse
  elif pat == "None":
    if rhsVal == "None": return tbTrue
    if rhsVal.startsWith("Some("): return tbFalse
  elif pat.startsWith("Ok("):
    if rhsVal.startsWith("Ok("): return tbTrue
    if rhsVal.startsWith("Err("): return tbFalse
  elif pat.startsWith("Err("):
    if rhsVal.startsWith("Err("): return tbTrue
    if rhsVal.startsWith("Ok("): return tbFalse
  tbUnknown

func evalAtomTruthiness(expr: string; values: Table[string, string];
                        profile: LangSyntaxProfile): TriBool =
  let (s, e) = unwrapOuterParens(expr, 0, expr.len, profile)
  let clean = expr[s ..< e].strip()
  if clean.len == 0:
    return tbUnknown

  # Direct exact match (e.g. recorded expression/call value `is_valid(x)`).
  if values.hasKey(clean):
    let b = parseBoolText(values[clean])
    if b != tbUnknown:
      return b

  # Unary negation: `!x` or `not x`.
  if clean.startsWith("!") and not clean.startsWith("!="):
    let inner = evalAtomTruthiness(clean[1 .. ^1], values, profile)
    if inner == tbTrue: return tbFalse
    if inner == tbFalse: return tbTrue
    return tbUnknown
  if clean.len > 4 and matchKeywordAt(clean, 0, clean.len, "not"):
    let inner = evalAtomTruthiness(clean[3 .. ^1], values, profile)
    if inner == tbTrue: return tbFalse
    if inner == tbFalse: return tbTrue
    return tbUnknown

  # Literal bools.
  let litBool = parseBoolText(clean)
  if litBool != tbUnknown:
    return litBool

  # Rust/Swift `let Some(x) = opt`.
  if profile.allowIfLet:
    let letRes = evalIfLetPattern(clean, values, profile)
    if letRes != tbUnknown:
      return letRes

  # Binary comparison (`===`, `!==`, `==`, `!=`, `>=`, `<=`, `>`, `<`, `~=`, `<>`,
  # `in`, `not in`, `is`, `is not`, Bash `-eq`/`-ne`/...).
  let cmp = findTopLevelComparison(clean, profile)
  if cmp.found:
    let lhsRes = resolveOperandText(cmp.lhs, values, profile)
    let rhsRes = resolveOperandText(cmp.rhs, values, profile)
    if lhsRes.found and rhsRes.found:
      if cmp.op in ["in", "not in"]:
        let mem = evalCollectionMembership(lhsRes.val, rhsRes.val)
        if mem != tbUnknown:
          if cmp.op == "in": return mem
          return if mem == tbTrue: tbFalse else: tbTrue
        return tbUnknown
      if cmp.op in ["is", "is not"]:
        let lNull = isNullishText(lhsRes.val)
        let rNull = isNullishText(rhsRes.val)
        let same =
          if lNull or rNull: lNull and rNull
          else: lhsRes.val.strip() == rhsRes.val.strip()
        let ok = if cmp.op == "is": same else: not same
        return if ok: tbTrue else: tbFalse

      let (lNumOk, lNum) = tryParseNumber(lhsRes.val)
      let (rNumOk, rNum) = tryParseNumber(rhsRes.val)
      if lNumOk and rNumOk:
        let ok =
          case cmp.op
          of "==", "===": lNum == rNum
          of "!=", "!==", "~=", "<>": lNum != rNum
          of ">=": lNum >= rNum
          of "<=": lNum <= rNum
          of ">": lNum > rNum
          of "<": lNum < rNum
          else: false
        return if ok: tbTrue else: tbFalse

      let lNull = isNullishText(lhsRes.val)
      let rNull = isNullishText(rhsRes.val)
      let (lQ, lText) = unquoteStringLiteral(lhsRes.val)
      let (rQ, rText) = unquoteStringLiteral(rhsRes.val)
      let equal =
        if lNull or rNull: lNull and rNull
        elif lQ or rQ: lText == rText
        else: lhsRes.val.strip() == rhsRes.val.strip()
      if cmp.op in ["==", "==="]:
        return if equal: tbTrue else: tbFalse
      if cmp.op in ["!=", "!==", "~=", "<>"]:
        return if not equal: tbTrue else: tbFalse
    return tbUnknown

  # Simple identifier or struct field lookup.
  let looked = lookupExprValue(clean, values, profile)
  if looked.found:
    let b = parseBoolText(looked.val)
    if b != tbUnknown:
      return b
    if isNullishText(looked.val):
      return tbFalse
    let (numOk, numVal) = tryParseNumber(looked.val)
    if numOk:
      return if numVal != 0.0: tbTrue else: tbFalse
  tbUnknown

func evalTreeTruthiness(node: AstCondNode; source: string;
                        values: Table[string, string];
                        profile: LangSyntaxProfile): TriBool =
  case node.kind
  of acnkAtom:
    evalAtomTruthiness(source[node.startByte ..< node.endByte], values, profile)
  of acnkAnd:
    var sawUnknown = false
    for child in node.children:
      let t = evalTreeTruthiness(child, source, values, profile)
      if t == tbFalse:
        return tbFalse
      elif t == tbUnknown:
        sawUnknown = true
    if sawUnknown: tbUnknown else: tbTrue
  of acnkOr:
    var sawUnknown = false
    for child in node.children:
      let t = evalTreeTruthiness(child, source, values, profile)
      if t == tbTrue:
        return tbTrue
      elif t == tbUnknown:
        sawUnknown = true
    if sawUnknown: tbUnknown else: tbFalse

# ---------------------------------------------------------------------------
# Multi-line span projection
# ---------------------------------------------------------------------------

proc projectByteRangeToLines(
    startByte, endByte: int;
    kind: ConditionHighlightKind;
    masked: string;
    lineStarts: seq[int];
    lineLens: seq[int];
    firstLine: int;
    outByLine: var Table[int, seq[ConditionHighlightSpan]]) =
  if endByte <= startByte or lineStarts.len == 0:
    return
  # Binary search for first line containing `startByte`.
  var lo = 0
  var hi = lineStarts.high
  while lo < hi:
    let mid = (lo + hi + 1) div 2
    if lineStarts[mid] <= startByte:
      lo = mid
    else:
      hi = mid - 1
  var idx = lo
  while idx < lineStarts.len and lineStarts[idx] < endByte:
    let lStart = lineStarts[idx]
    let lEnd = lStart + lineLens[idx]
    let segStart = max(startByte, lStart)
    let segEnd = min(endByte, lEnd)
    if segEnd > segStart:
      let (ts, te) = trimSpan(masked, segStart, segEnd)
      if te > ts:
        let lineNo = firstLine + idx
        outByLine.mgetOrPut(lineNo, @[]).add(ConditionHighlightSpan(
          startCol: (ts - lStart) + 1,
          endCol: (te - lStart) + 1,
          kind: kind,
        ))
    inc idx

proc emitLeafSpansMulti(
    node: AstCondNode;
    kind: ConditionHighlightKind;
    masked: string;
    lineStarts, lineLens: seq[int];
    firstLine: int;
    outByLine: var Table[int, seq[ConditionHighlightSpan]]) =
  case node.kind
  of acnkAtom:
    projectByteRangeToLines(
      node.startByte, node.endByte, kind, masked,
      lineStarts, lineLens, firstLine, outByLine)
  of acnkAnd, acnkOr:
    for child in node.children:
      emitLeafSpansMulti(child, kind, masked, lineStarts, lineLens, firstLine, outByLine)

proc emitNodeSpansMulti(
    node: AstCondNode;
    source, masked: string;
    expectedOutcome: TriBool;
    values: Table[string, string];
    profile: LangSyntaxProfile;
    lineStarts, lineLens: seq[int];
    firstLine: int;
    outByLine: var Table[int, seq[ConditionHighlightSpan]]) =
  case node.kind
  of acnkAtom:
    let outcome =
      if expectedOutcome != tbUnknown: expectedOutcome
      else: evalAtomTruthiness(source[node.startByte ..< node.endByte], values, profile)
    let kind =
      case outcome
      of tbTrue: chkTrue
      of tbFalse: chkFalse
      of tbUnknown: chkSkipped
    projectByteRangeToLines(
      node.startByte, node.endByte, kind, masked,
      lineStarts, lineLens, firstLine, outByLine)

  of acnkAnd:
    if expectedOutcome == tbTrue:
      for child in node.children:
        emitNodeSpansMulti(child, source, masked, tbTrue, values, profile,
                           lineStarts, lineLens, firstLine, outByLine)
      return

    if expectedOutcome == tbFalse:
      var childTruths = newSeq[TriBool](node.children.len)
      var anyKnown = false
      for i, child in node.children:
        childTruths[i] = evalTreeTruthiness(child, source, values, profile)
        if childTruths[i] != tbUnknown:
          anyKnown = true

      if not anyKnown:
        projectByteRangeToLines(
          node.startByte, node.endByte, chkFalse, masked,
          lineStarts, lineLens, firstLine, outByLine)
        return

      var shortCircuited = false
      for i, child in node.children:
        if shortCircuited:
          emitLeafSpansMulti(child, chkSkipped, masked, lineStarts, lineLens, firstLine, outByLine)
          continue
        let t = childTruths[i]
        if t == tbTrue:
          emitNodeSpansMulti(child, source, masked, tbTrue, values, profile,
                             lineStarts, lineLens, firstLine, outByLine)
        elif t == tbFalse:
          emitNodeSpansMulti(child, source, masked, tbFalse, values, profile,
                             lineStarts, lineLens, firstLine, outByLine)
          shortCircuited = true
        else:
          var laterAllTrue = true
          for j in i + 1 ..< node.children.len:
            if childTruths[j] != tbTrue:
              laterAllTrue = false
              break
          if i == node.children.high or laterAllTrue:
            emitNodeSpansMulti(child, source, masked, tbFalse, values, profile,
                               lineStarts, lineLens, firstLine, outByLine)
            shortCircuited = true
          else:
            emitLeafSpansMulti(child, chkFalse, masked, lineStarts, lineLens, firstLine, outByLine)
            shortCircuited = true
      return

    var stopped = false
    for child in node.children:
      if stopped:
        emitLeafSpansMulti(child, chkSkipped, masked, lineStarts, lineLens, firstLine, outByLine)
      else:
        let t = evalTreeTruthiness(child, source, values, profile)
        emitNodeSpansMulti(child, source, masked, t, values, profile,
                           lineStarts, lineLens, firstLine, outByLine)
        if t == tbFalse:
          stopped = true

  of acnkOr:
    if expectedOutcome == tbFalse:
      for child in node.children:
        emitNodeSpansMulti(child, source, masked, tbFalse, values, profile,
                           lineStarts, lineLens, firstLine, outByLine)
      return

    if expectedOutcome == tbTrue:
      var childTruths = newSeq[TriBool](node.children.len)
      var anyKnown = false
      for i, child in node.children:
        childTruths[i] = evalTreeTruthiness(child, source, values, profile)
        if childTruths[i] != tbUnknown:
          anyKnown = true

      if not anyKnown:
        projectByteRangeToLines(
          node.startByte, node.endByte, chkTrue, masked,
          lineStarts, lineLens, firstLine, outByLine)
        return

      var shortCircuited = false
      for i, child in node.children:
        if shortCircuited:
          emitLeafSpansMulti(child, chkSkipped, masked, lineStarts, lineLens, firstLine, outByLine)
          continue
        let t = childTruths[i]
        if t == tbFalse:
          emitNodeSpansMulti(child, source, masked, tbFalse, values, profile,
                             lineStarts, lineLens, firstLine, outByLine)
        elif t == tbTrue:
          emitNodeSpansMulti(child, source, masked, tbTrue, values, profile,
                             lineStarts, lineLens, firstLine, outByLine)
          shortCircuited = true
        else:
          var laterAllFalse = true
          for j in i + 1 ..< node.children.len:
            if childTruths[j] != tbFalse:
              laterAllFalse = false
              break
          if i == node.children.high or laterAllFalse:
            emitNodeSpansMulti(child, source, masked, tbTrue, values, profile,
                               lineStarts, lineLens, firstLine, outByLine)
            shortCircuited = true
          else:
            emitLeafSpansMulti(child, chkTrue, masked, lineStarts, lineLens, firstLine, outByLine)
            shortCircuited = true
      return

    var stopped = false
    for child in node.children:
      if stopped:
        emitLeafSpansMulti(child, chkSkipped, masked, lineStarts, lineLens, firstLine, outByLine)
      else:
        let t = evalTreeTruthiness(child, source, values, profile)
        emitNodeSpansMulti(child, source, masked, t, values, profile,
                           lineStarts, lineLens, firstLine, outByLine)
        if t == tbTrue:
          stopped = true

# ---------------------------------------------------------------------------
# Public planning APIs: file-level (multi-line + AST) and single-line
# ---------------------------------------------------------------------------

proc computeFileConditionHighlights*(
    sourceLines: openArray[string];
    languageId: string;
    lineBranchOutcomes: Table[int, bool];
    varValuesByLine: Table[int, Table[string, string]] =
      initTable[int, Table[string, string]]();
    firstLine: int = 1;
    astExtractor: AstConditionExtractor = nil):
    Table[int, seq[ConditionHighlightSpan]] =
  ## Plan per-condition inline Flow highlight spans across a whole file or
  ## source window (`sourceLines` starting at 1-based `firstLine`).
  ##
  ## * Uses `astExtractor` (or the registered global tree-sitter AST extractor)
  ##   when available for `languageId`, seamlessly falling back to the hardened
  ##   multi-line language-aware parser when a language has no compiled grammar
  ##   or on JS/WASM targets.
  ## * Multi-line conditions spanning `L..L+k` emit exact per-line `[startCol,
  ##   endCol)` spans for every line holding condition sub-expressions.
  ## * Plain `else` lines NEVER receive green/red spans.
  result = initTable[int, seq[ConditionHighlightSpan]]()
  if sourceLines.len == 0 or lineBranchOutcomes.len == 0:
    return

  let profile = syntaxProfileFor(languageId)
  var fullSource = ""
  var lineStarts = newSeq[int](sourceLines.len)
  var lineLens = newSeq[int](sourceLines.len)
  for i, ln in sourceLines:
    lineStarts[i] = fullSource.len
    lineLens[i] = ln.len
    fullSource.add(ln)
    if i < sourceLines.high:
      fullSource.add('\n')

  let masked = maskComments(fullSource, profile)

  # Optional tree-sitter AST extraction (native C target with bundled grammars).
  var astByHeader = initTable[int, AstCondHeader]()
  let extractor =
    if not astExtractor.isNil: astExtractor
    else: globalAstConditionExtractor
  if not extractor.isNil and languageId.len > 0:
    let headers = extractor(fullSource, languageId)
    for hdr in headers:
      if not hdr.root.isNil:
        let absLine = firstLine + hdr.headerLine - 1
        astByHeader[absLine] = hdr

  var headerLines: seq[int] = @[]
  for ln in lineBranchOutcomes.keys:
    headerLines.add(ln)
  headerLines.sort()

  let emptyVals = initTable[string, string]()
  for lineNo in headerLines:
    let idx = lineNo - firstLine
    if idx < 0 or idx >= sourceLines.len:
      continue
    let branchTaken = lineBranchOutcomes[lineNo]
    let vals =
      if varValuesByLine.hasKey(lineNo): varValuesByLine[lineNo]
      else: emptyVals

    var tree: AstCondNode = nil
    var negated = false
    if astByHeader.hasKey(lineNo):
      tree = astByHeader[lineNo].root
      negated = astByHeader[lineNo].negated
    else:
      let lStart = lineStarts[idx]
      let lEnd = lStart + lineLens[idx]
      let extracted = extractConditionFromMasked(masked, lStart, lEnd, profile)
      if extracted.found:
        tree = parseCondTreeMasked(masked, extracted.startIdx, extracted.endIdx, profile)
        negated = extracted.negated

    if tree.isNil:
      continue

    let effectiveTaken = if negated: not branchTaken else: branchTaken
    let expected = if effectiveTaken: tbTrue else: tbFalse
    emitNodeSpansMulti(tree, fullSource, masked, expected, vals, profile,
                       lineStarts, lineLens, firstLine, result)

  for ln in result.keys:
    result[ln].sort(proc(a, b: ConditionHighlightSpan): int =
      cmp(a.startCol, b.startCol))

proc computeConditionHighlights*(
    lineText: string;
    branchTaken: bool;
    varValues: Table[string, string] = initTable[string, string]();
    languageId: string = ""):
    seq[ConditionHighlightSpan] =
  ## Compute exact 1-based inline condition highlight spans for a single branch
  ## line (delegates to the shared multi-line planner on a 1-line slice).
  let outcomes = {1: branchTaken}.toTable
  let valsByLine = {1: varValues}.toTable
  let planned = computeFileConditionHighlights(
    [lineText], languageId, outcomes, valsByLine, firstLine = 1,
    astExtractor = nil)
  planned.getOrDefault(1, @[])

proc computeBooleanExprHighlights*(
    lineText: string;
    varValues: Table[string, string] = initTable[string, string]();
    explicitOutcome: int = 0;
    languageId: string = ""): seq[ConditionHighlightSpan] =
  ## Compute exact 1-based inline condition highlight spans for an executed
  ## standalone boolean comparison or compound boolean expression line (such as
  ## an implicit/explicit return expression `(vault_u64 - total_debit) >= min_reserve`).
  result = @[]
  let profile = syntaxProfileFor(languageId)
  let masked = maskComments(lineText, profile)
  if extractConditionFromMasked(masked, 0, masked.len, profile).found:
    return
  var (s, e) = trimSpan(masked, 0, masked.len)
  if s >= e:
    return
  for kw in ["else", "let", "var", "const", "mut", "fn", "pub", "for",
             "assert", "match", "switch", "case", "def", "proc", "func"]:
    if matchKeywordAt(masked, s, e, kw):
      return
  if matchKeywordAt(masked, s, e, "return"):
    s += 6
    (s, e) = trimSpan(masked, s, e)
  while e > s and masked[e - 1] in {';', ' ', '\t'}:
    dec e
  if s >= e:
    return
  let exprSlice = masked[s ..< e]
  # Reject assignment lines (single `=` not part of `==`, `!=`, `>=`, `<=`, `~=`).
  var hasAssign = false
  var depth = 0
  var i = 0
  while i < exprSlice.len:
    let litEnd = skipLiteral(exprSlice, i, exprSlice.len, profile)
    if litEnd > i:
      i = litEnd
      continue
    let c = exprSlice[i]
    if c in {'(', '[', '{'}: inc depth
    elif c in {')', ']', '}'} and depth > 0: dec depth
    elif depth == 0 and c == '=':
      let prev = if i > 0: exprSlice[i - 1] else: '\0'
      let next = if i + 1 < exprSlice.len: exprSlice[i + 1] else: '\0'
      if prev notin {'=', '!', '>', '<', '~', '+', '-', '*', '/', '%', ':'} and next != '=':
        hasAssign = true
        break
    inc i
  if hasAssign:
    return
  let tree = parseCondTreeMasked(masked, s, e, profile)
  let isCompound = tree.kind != acnkAtom
  let hasCmp = findTopLevelComparison(exprSlice, profile).found
  if not isCompound and not hasCmp:
    return
  let expected =
    if explicitOutcome > 0: tbTrue
    elif explicitOutcome < 0: tbFalse
    else: evalTreeTruthiness(tree, lineText, varValues, profile)
  if expected == tbUnknown:
    return
  var byLine = initTable[int, seq[ConditionHighlightSpan]]()
  emitNodeSpansMulti(tree, lineText, masked, expected, varValues, profile,
                     @[0], @[lineText.len], 1, byLine)
  result = byLine.getOrDefault(1, @[])
  result.sort(proc(a, b: ConditionHighlightSpan): int =
    cmp(a.startCol, b.startCol))
