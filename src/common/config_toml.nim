## config_toml.nim — Pure TOML configuration parser, comment-preserving updater,
## and legacy `.config.yaml` importer for CodeTracer (`CFG-AREQ2`).
##
## Compiles cleanly on C, JavaScript, and wasm32 with zero external runtime
## dependencies so `common/config.nim`, `frontend/index/config.nim`,
## `frontend/config.nim`, and headless `SettingsPageVM` all share one
## authoritative TOML engine.
##
## Design invariants:
## 1. Strict syntax validation: malformed TOML returns `ok = false` with 1-based
##    `errorLine` and a descriptive `errorMessage` so external edits surface a
##    non-destructive diagnostic banner without corrupting live settings.
## 2. Comment-preserving writes: `updateTomlKey` edits values in place while
##    preserving `#` comments (full-line and inline), blank lines, section
##    ordering, and key formatting.
## 3. Clean legacy YAML transition: `yamlConfigToToml` and `isLikelyToml` allow
##    reading and migrating existing `.config.yaml` files without data loss.

import std/[strutils, tables]

type
  TomlValueKind* = enum
    tvString
    tvInt
    tvFloat
    tvBool
    tvArray

  TomlValue* = object
    case kind*: TomlValueKind
    of tvString:
      strVal*: string
    of tvInt:
      intVal*: int64
    of tvFloat:
      floatVal*: float64
    of tvBool:
      boolVal*: bool
    of tvArray:
      arrayVal*: seq[TomlValue]

  TomlParseResult* = object
    ok*: bool
    values*: OrderedTable[string, TomlValue]
    errorLine*: int
    errorMessage*: string

func tomlStr*(s: string): TomlValue =
  TomlValue(kind: tvString, strVal: s)

func tomlInt*(v: int64): TomlValue =
  TomlValue(kind: tvInt, intVal: v)

func tomlFloat*(v: float64): TomlValue =
  TomlValue(kind: tvFloat, floatVal: v)

func tomlBool*(v: bool): TomlValue =
  TomlValue(kind: tvBool, boolVal: v)

func tomlArray*(items: openArray[TomlValue]): TomlValue =
  TomlValue(kind: tvArray, arrayVal: @items)

func tomlStringArray*(items: openArray[string]): TomlValue =
  var arr: seq[TomlValue] = @[]
  for item in items:
    arr.add tomlStr(item)
  TomlValue(kind: tvArray, arrayVal: arr)

func `==`*(a, b: TomlValue): bool =
  if a.kind != b.kind:
    return false
  case a.kind
  of tvString: a.strVal == b.strVal
  of tvInt: a.intVal == b.intVal
  of tvFloat: a.floatVal == b.floatVal
  of tvBool: a.boolVal == b.boolVal
  of tvArray:
    if a.arrayVal.len != b.arrayVal.len:
      return false
    for i in 0 ..< a.arrayVal.len:
      if a.arrayVal[i] != b.arrayVal[i]:
        return false
    true

func escapeTomlString*(s: string): string =
  result = "\""
  for c in s:
    case c
    of '\\': result.add "\\\\"
    of '"': result.add "\\\""
    of '\b': result.add "\\b"
    of '\f': result.add "\\f"
    of '\n': result.add "\\n"
    of '\r': result.add "\\r"
    of '\t': result.add "\\t"
    else:
      if ord(c) < 0x20:
        result.add "\\u00" & toHex(ord(c), 2)
      else:
        result.add c
  result.add "\""

func isBareTomlKey*(s: string): bool =
  if s.len == 0:
    return false
  for c in s:
    if c notin {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}:
      return false
  true

func formatTomlKey*(k: string): string =
  if isBareTomlKey(k): k else: escapeTomlString(k)

func formatTomlValue*(v: TomlValue): string =
  case v.kind
  of tvString:
    escapeTomlString(v.strVal)
  of tvInt:
    $v.intVal
  of tvFloat:
    $v.floatVal
  of tvBool:
    if v.boolVal: "true" else: "false"
  of tvArray:
    var parts: seq[string] = @[]
    for item in v.arrayVal:
      parts.add formatTomlValue(item)
    "[" & parts.join(", ") & "]"

func asString*(v: TomlValue; default = ""): string =
  case v.kind
  of tvString: v.strVal
  of tvInt: $v.intVal
  of tvFloat: $v.floatVal
  of tvBool: (if v.boolVal: "true" else: "false")
  of tvArray: default

func asBool*(v: TomlValue; default = false): bool =
  case v.kind
  of tvBool: v.boolVal
  of tvString:
    case v.strVal.strip().toLowerAscii()
    of "true", "on", "yes", "1": true
    of "false", "off", "no", "0": false
    else: default
  of tvInt: v.intVal != 0
  else: default

func asInt*(v: TomlValue; default = 0): int =
  case v.kind
  of tvInt: int(v.intVal)
  of tvFloat: int(v.floatVal)
  of tvString:
    try: parseInt(v.strVal.strip())
    except ValueError: default
  else: default

func asStringSeq*(v: TomlValue): seq[string] =
  result = @[]
  if v.kind == tvArray:
    for item in v.arrayVal:
      result.add item.asString()

# ---------------------------------------------------------------------------
# Strict TOML parser
# ---------------------------------------------------------------------------

func findUnquotedComment(line: string): int =
  ## Index of `#` outside basic/literal strings, or -1.
  var inBasic = false
  var inLiteral = false
  var i = 0
  while i < line.len:
    let c = line[i]
    if inBasic:
      if c == '\\' and i + 1 < line.len:
        i += 2
        continue
      if c == '"':
        inBasic = false
    elif inLiteral:
      if c == '\'':
        inLiteral = false
    else:
      if c == '"':
        inBasic = true
      elif c == '\'':
        inLiteral = true
      elif c == '#':
        return i
    inc i
  -1

func splitCodeAndComment(line: string): tuple[code, comment: string] =
  let idx = findUnquotedComment(line)
  if idx < 0:
    (line, "")
  else:
    var cStart = idx
    while cStart > 0 and line[cStart - 1] in {' ', '\t'}:
      dec cStart
    (line[0 ..< cStart], line[cStart .. ^1])

func parseBasicString(src: string; pos: var int): tuple[ok: bool; val, err: string] =
  if pos >= src.len or src[pos] != '"':
    return (false, "", "expected '\"'")
  inc pos
  var outStr = ""
  while pos < src.len:
    let c = src[pos]
    if c == '"':
      inc pos
      return (true, outStr, "")
    if c == '\\':
      inc pos
      if pos >= src.len:
        return (false, "", "unterminated escape sequence in string")
      let esc = src[pos]
      inc pos
      case esc
      of '"': outStr.add '"'
      of '\\': outStr.add '\\'
      of 'b': outStr.add '\b'
      of 'f': outStr.add '\f'
      of 'n': outStr.add '\n'
      of 'r': outStr.add '\r'
      of 't': outStr.add '\t'
      of 'u':
        if pos + 4 > src.len:
          return (false, "", "incomplete \\u escape in string")
        try:
          let code = parseHexInt(src[pos ..< pos + 4])
          pos += 4
          if code < 128: outStr.add chr(code)
          else: outStr.add '?'
        except ValueError:
          return (false, "", "invalid hex in \\u escape")
      else:
        return (false, "", "invalid escape sequence '\\" & $esc & "'")
    elif ord(c) < 0x20 and c != '\t':
      return (false, "", "unescaped control character in basic string")
    else:
      outStr.add c
      inc pos
  (false, "", "unterminated basic string")

func parseLiteralString(src: string; pos: var int): tuple[ok: bool; val, err: string] =
  if pos >= src.len or src[pos] != '\'':
    return (false, "", "expected '''")
  inc pos
  var outStr = ""
  while pos < src.len:
    let c = src[pos]
    if c == '\'':
      inc pos
      return (true, outStr, "")
    if ord(c) < 0x20 and c != '\t':
      return (false, "", "unescaped control character in literal string")
    outStr.add c
    inc pos
  (false, "", "unterminated literal string")

func skipWs(src: string; pos: var int) =
  while pos < src.len and src[pos] in {' ', '\t'}:
    inc pos

func skipWsAndComments(src: string; pos: var int) =
  while pos < src.len:
    if src[pos] in {' ', '\t', '\r', '\n'}:
      inc pos
    elif src[pos] == '#':
      while pos < src.len and src[pos] != '\n':
        inc pos
    else:
      break

func parseDottedKey(src: string; pos: var int): tuple[ok: bool; parts: seq[string]; err: string] =
  result.parts = @[]
  while true:
    skipWs(src, pos)
    if pos >= src.len:
      return (false, @[], "expected key")
    let c = src[pos]
    if c == '"':
      let s = parseBasicString(src, pos)
      if not s.ok: return (false, @[], s.err)
      result.parts.add s.val
    elif c == '\'':
      let s = parseLiteralString(src, pos)
      if not s.ok: return (false, @[], s.err)
      result.parts.add s.val
    else:
      let start = pos
      while pos < src.len and src[pos] in {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}:
        inc pos
      if pos == start:
        return (false, @[], "invalid character '" & $c & "' in key")
      result.parts.add src[start ..< pos]
    skipWs(src, pos)
    if pos < src.len and src[pos] == '.':
      inc pos
      continue
    break
  result.ok = true

func parseTomlVal(src: string; pos: var int): tuple[ok: bool; val: TomlValue; err: string]

func parseTomlArray(src: string; pos: var int): tuple[ok: bool; val: TomlValue; err: string] =
  if pos >= src.len or src[pos] != '[':
    return (false, TomlValue(), "expected '['")
  inc pos
  var items: seq[TomlValue] = @[]
  while true:
    skipWsAndComments(src, pos)
    if pos >= src.len:
      return (false, TomlValue(), "unterminated array '['")
    if src[pos] == ']':
      inc pos
      return (true, TomlValue(kind: tvArray, arrayVal: items), "")
    let elem = parseTomlVal(src, pos)
    if not elem.ok:
      return elem
    items.add elem.val
    skipWsAndComments(src, pos)
    if pos >= src.len:
      return (false, TomlValue(), "unterminated array '['")
    if src[pos] == ',':
      inc pos
      continue
    elif src[pos] == ']':
      inc pos
      return (true, TomlValue(kind: tvArray, arrayVal: items), "")
    else:
      return (false, TomlValue(), "expected ',' or ']' in array")

func parseTomlVal(src: string; pos: var int): tuple[ok: bool; val: TomlValue; err: string] =
  skipWs(src, pos)
  if pos >= src.len:
    return (false, TomlValue(), "missing value")
  let c = src[pos]
  if c == '"':
    let s = parseBasicString(src, pos)
    if not s.ok: return (false, TomlValue(), s.err)
    return (true, tomlStr(s.val), "")
  if c == '\'':
    let s = parseLiteralString(src, pos)
    if not s.ok: return (false, TomlValue(), s.err)
    return (true, tomlStr(s.val), "")
  if c == '[':
    return parseTomlArray(src, pos)
  # Bare scalar token (bool, int, float)
  let start = pos
  while pos < src.len and src[pos] notin {' ', '\t', '\r', '\n', '#', ',', ']', '}'}:
    inc pos
  let tok = src[start ..< pos]
  if tok.len == 0:
    return (false, TomlValue(), "missing value")
  if tok == "true":
    return (true, tomlBool(true), "")
  if tok == "false":
    return (true, tomlBool(false), "")
  let cleaned = tok.replace("_", "")
  if '.' in cleaned or 'e' in cleaned or 'E' in cleaned:
    try:
      return (true, tomlFloat(parseFloat(cleaned)), "")
    except ValueError:
      return (false, TomlValue(), "invalid value '" & tok & "'")
  try:
    return (true, tomlInt(parseBiggestInt(cleaned)), "")
  except ValueError:
    return (false, TomlValue(), "invalid value '" & tok & "' (strings must be quoted)")

func arrayBracketBalance(s: string): int =
  ## Net `[` minus `]` outside quotes and `#` comments.
  var inBasic = false
  var inLiteral = false
  var i = 0
  while i < s.len:
    let c = s[i]
    if inBasic:
      if c == '\\' and i + 1 < s.len:
        i += 2
        continue
      if c == '"': inBasic = false
    elif inLiteral:
      if c == '\'': inLiteral = false
    else:
      if c == '"': inBasic = true
      elif c == '\'': inLiteral = true
      elif c == '#': break
      elif c == '[': inc result
      elif c == ']': dec result
    inc i

proc parseTomlConfig*(text: string): TomlParseResult =
  ## Parse a TOML configuration document into a flattened `OrderedTable` of
  ## dotted keys (e.g. `"editor.wordWrap"`, `"editor.scrollbar.visibility"`).
  result.ok = true
  result.values = initOrderedTable[string, TomlValue]()
  let lines = text.splitLines()
  var currentTable: seq[string] = @[]
  var i = 0
  while i < lines.len:
    let lineNo = i + 1
    let rawLine = lines[i]
    let (codeOnly, _) = splitCodeAndComment(rawLine)
    let trimmed = codeOnly.strip()
    if trimmed.len == 0:
      inc i
      continue

    if trimmed[0] == '[':
      if trimmed.len >= 2 and trimmed[1] == '[':
        return TomlParseResult(ok: false, errorLine: lineNo,
          errorMessage: "array-of-tables syntax '[[...]]' is not used in config.toml")
      if not trimmed.endsWith("]"):
        return TomlParseResult(ok: false, errorLine: lineNo,
          errorMessage: "unclosed table header '['")
      let inner = trimmed[1 .. ^2].strip()
      var pos = 0
      let parsed = parseDottedKey(inner, pos)
      skipWs(inner, pos)
      if not parsed.ok or pos != inner.len:
        return TomlParseResult(ok: false, errorLine: lineNo,
          errorMessage: "invalid table header '[" & inner & "]': " &
            (if parsed.err.len > 0: parsed.err else: "unexpected trailing tokens"))
      currentTable = parsed.parts
      inc i
      continue

    # Key = value assignment (possibly multi-line array)
    var pos = 0
    let keyParsed = parseDottedKey(trimmed, pos)
    if not keyParsed.ok:
      return TomlParseResult(ok: false, errorLine: lineNo,
        errorMessage: "invalid key: " & keyParsed.err)
    skipWs(trimmed, pos)
    if pos >= trimmed.len or trimmed[pos] != '=':
      return TomlParseResult(ok: false, errorLine: lineNo,
        errorMessage: "expected '=' after key '" & keyParsed.parts.join(".") & "'")
    inc pos
    var rhs = trimmed[pos .. ^1].strip()
    var balance = arrayBracketBalance(rhs)
    let startLine = lineNo
    while balance > 0:
      inc i
      if i >= lines.len:
        return TomlParseResult(ok: false, errorLine: startLine,
          errorMessage: "unterminated multi-line array for key '" &
            keyParsed.parts.join(".") & "'")
      let (nextCode, _) = splitCodeAndComment(lines[i])
      rhs.add "\n" & nextCode
      balance += arrayBracketBalance(nextCode)

    var vPos = 0
    let valParsed = parseTomlVal(rhs, vPos)
    if not valParsed.ok:
      return TomlParseResult(ok: false, errorLine: startLine,
        errorMessage: valParsed.err)
    skipWsAndComments(rhs, vPos)
    if vPos != rhs.len:
      return TomlParseResult(ok: false, errorLine: startLine,
        errorMessage: "unexpected trailing token '" & rhs[vPos .. ^1].strip() & "'")

    var fullParts = currentTable
    for p in keyParsed.parts:
      fullParts.add p
    let fullKey = fullParts.join(".")
    if result.values.hasKey(fullKey):
      return TomlParseResult(ok: false, errorLine: startLine,
        errorMessage: "duplicate key '" & fullKey & "'")
    result.values[fullKey] = valParsed.val
    inc i

# ---------------------------------------------------------------------------
# Comment-preserving updater
# ---------------------------------------------------------------------------

func splitDottedKey*(dottedKey: string): tuple[tablePath, leafKey: string] =
  let dot = dottedKey.rfind('.')
  if dot < 0:
    ("", dottedKey)
  else:
    (dottedKey[0 ..< dot], dottedKey[dot + 1 .. ^1])

func parseLineHeader(line: string): tuple[isHeader: bool; path: string] =
  let (codeOnly, _) = splitCodeAndComment(line)
  let trimmed = codeOnly.strip()
  if trimmed.len >= 2 and trimmed[0] == '[' and trimmed[^1] == ']' and
     not trimmed.startsWith("[["):
    let inner = trimmed[1 .. ^2].strip()
    var pos = 0
    let parsed = parseDottedKey(inner, pos)
    skipWs(inner, pos)
    if parsed.ok and pos == inner.len:
      return (true, parsed.parts.join("."))
  (false, "")

func parseLineAssignmentKey(line: string): tuple[
    isAssign: bool; keyParts: seq[string]; eqIdx: int] =
  let (codeOnly, _) = splitCodeAndComment(line)
  let trimmed = codeOnly.strip()
  if trimmed.len == 0 or trimmed[0] == '[':
    return (false, @[], -1)
  var pos = 0
  let parsed = parseDottedKey(trimmed, pos)
  if not parsed.ok:
    return (false, @[], -1)
  skipWs(trimmed, pos)
  if pos >= trimmed.len or trimmed[pos] != '=':
    return (false, @[], -1)
  # Locate the `=` in the original line
  let leadSpaces = codeOnly.len - codeOnly.strip(leading = true, trailing = false).len
  (true, parsed.parts, leadSpaces + pos)

proc updateTomlKey*(text, dottedKey: string; val: TomlValue): string =
  ## Update `dottedKey` in `text` to `val` while preserving all `#` comments,
  ## blank lines, section ordering, and formatting.
  ##
  ## If `dottedKey` already exists (either under its `[table]` header or as a
  ## dotted key under an ancestor table), its value is replaced in place and
  ## any inline `#` comment on that line is kept.
  ##
  ## Otherwise, the key is inserted at the end of its matching `[table]` section
  ## (or a new `[table]` section is appended if none exists yet).
  let hadTrailingNewline = text.len == 0 or text.endsWith("\n")
  var lines =
    if text.len == 0: @[]
    else:
      var raw = text
      if raw.endsWith("\r\n"): raw = raw[0 .. ^3]
      elif raw.endsWith("\n"): raw = raw[0 .. ^2]
      raw.splitLines()

  let formatted = formatTomlValue(val)
  let (targetTable, leafKey) = splitDottedKey(dottedKey)

  var currentTable = ""
  var sectionStart = -1
  var sectionLastContent = -1
  var firstHeaderIdx = -1

  var i = 0
  while i < lines.len:
    let line = lines[i]
    let hdr = parseLineHeader(line)
    if hdr.isHeader:
      if firstHeaderIdx < 0:
        firstHeaderIdx = i
      currentTable = hdr.path
      if currentTable == targetTable:
        sectionStart = i
        sectionLastContent = i
      inc i
      continue

    if currentTable == targetTable and sectionStart >= 0:
      if line.strip().len > 0:
        sectionLastContent = i

    let assign = parseLineAssignmentKey(line)
    if assign.isAssign:
      let fullKey =
        if currentTable.len > 0: currentTable & "." & assign.keyParts.join(".")
        else: assign.keyParts.join(".")
      if fullKey == dottedKey:
        let (codeOnly, comment) = splitCodeAndComment(line)
        let prefix = line[0 .. assign.eqIdx]
        let afterEq = codeOnly[assign.eqIdx + 1 .. ^1]
        var balance = arrayBracketBalance(afterEq)
        # Replace first line, keeping any trailing comment
        lines[i] = prefix & " " & formatted & comment
        # Drop continuation lines if previous value was a multi-line array
        while balance > 0 and i + 1 < lines.len:
          let (nextCode, _) = splitCodeAndComment(lines[i + 1])
          balance += arrayBracketBalance(nextCode)
          lines.delete(i + 1)
        result = lines.join("\n")
        if hadTrailingNewline: result.add "\n"
        return
      else:
        # Advance past multi-line arrays on non-matching keys too
        let (codeOnly, _) = splitCodeAndComment(line)
        var balance = arrayBracketBalance(codeOnly[assign.eqIdx + 1 .. ^1])
        while balance > 0 and i + 1 < lines.len:
          inc i
          if currentTable == targetTable and sectionStart >= 0:
            sectionLastContent = i
          let (nextCode, _) = splitCodeAndComment(lines[i])
          balance += arrayBracketBalance(nextCode)
    inc i

  # Key was not present — insert it cleanly.
  let newLine = formatTomlKey(leafKey) & " = " & formatted
  if targetTable.len == 0:
    # Top-level key: insert before the first [table] header (above any blank
    # separator lines preceding that header).
    if firstHeaderIdx >= 0:
      var insertAt = firstHeaderIdx
      while insertAt > 0 and lines[insertAt - 1].strip().len == 0:
        dec insertAt
      lines.insert(newLine, insertAt)
    else:
      lines.add newLine
  elif sectionStart >= 0:
    # Matching [table] already exists: append right after its last content line.
    let insertAt = sectionLastContent + 1
    lines.insert(newLine, insertAt)
  else:
    # Append new [table] section at end.
    if lines.len > 0 and lines[^1].strip().len > 0:
      lines.add ""
    var headerParts: seq[string] = @[]
    for part in targetTable.split('.'):
      headerParts.add formatTomlKey(part)
    lines.add "[" & headerParts.join(".") & "]"
    lines.add newLine

  result = lines.join("\n")
  if hadTrailingNewline:
    result.add "\n"

proc removeTomlKey*(text, dottedKey: string): string =
  ## Remove `dottedKey` from `text` while preserving all other lines and comments.
  let hadTrailingNewline = text.len > 0 and text.endsWith("\n")
  var lines =
    if text.len == 0: @[]
    else:
      var raw = text
      if raw.endsWith("\r\n"): raw = raw[0 .. ^3]
      elif raw.endsWith("\n"): raw = raw[0 .. ^2]
      raw.splitLines()

  var currentTable = ""
  var i = 0
  while i < lines.len:
    let hdr = parseLineHeader(lines[i])
    if hdr.isHeader:
      currentTable = hdr.path
      inc i
      continue
    let assign = parseLineAssignmentKey(lines[i])
    if assign.isAssign:
      let fullKey =
        if currentTable.len > 0: currentTable & "." & assign.keyParts.join(".")
        else: assign.keyParts.join(".")
      if fullKey == dottedKey:
        let (codeOnly, _) = splitCodeAndComment(lines[i])
        var balance = arrayBracketBalance(codeOnly[assign.eqIdx + 1 .. ^1])
        lines.delete(i)
        while balance > 0 and i < lines.len:
          let (nextCode, _) = splitCodeAndComment(lines[i])
          balance += arrayBracketBalance(nextCode)
          lines.delete(i)
        continue
    inc i

  result = lines.join("\n")
  if hadTrailingNewline and result.len > 0:
    result.add "\n"

# ---------------------------------------------------------------------------
# Format detection & legacy `.config.yaml` migration
# ---------------------------------------------------------------------------

func isLikelyToml*(text: string): bool =
  ## Heuristic distinguishing TOML (`[section]` or `key = val`) from legacy
  ## YAML (`key:` or `key: val`). Empty / comment-only files default to TOML.
  for raw in text.splitLines():
    let trimmed = raw.strip()
    if trimmed.len == 0 or trimmed[0] == '#':
      continue
    if trimmed[0] == '[':
      return true
    let eq = trimmed.find('=')
    let colon = trimmed.find(':')
    if eq > 0 and (colon < 0 or eq < colon):
      return true
    if colon > 0:
      return false
  true

func parseYamlScalar(rawVal: string): TomlValue =
  let v = rawVal.strip()
  if v.len == 0 or v == "~" or v == "null":
    return tomlStr("")
  if (v.len >= 2 and v[0] == '"' and v[^1] == '"'):
    var pos = 0
    let parsed = parseBasicString(v, pos)
    if parsed.ok: return tomlStr(parsed.val)
    return tomlStr(v[1 .. ^2])
  if (v.len >= 2 and v[0] == '\'' and v[^1] == '\''):
    return tomlStr(v[1 .. ^2].replace("''", "'"))
  if v == "[]":
    return tomlArray([])
  if v.startsWith("[") and v.endsWith("]"):
    let inner = v[1 .. ^2].strip()
    if inner.len == 0:
      return tomlArray([])
    var items: seq[TomlValue] = @[]
    for part in inner.split(','):
      items.add parseYamlScalar(part)
    return tomlArray(items)
  case v.toLowerAscii()
  of "true": return tomlBool(true)
  of "false": return tomlBool(false)
  else: discard
  try:
    return tomlInt(parseBiggestInt(v))
  except ValueError:
    discard
  tomlStr(v)

proc parseLegacyYamlToFlat*(yamlText: string): OrderedTable[string, TomlValue] =
  ## Parse CodeTracer's legacy `.config.yaml` (mapping hierarchy + simple lists)
  ## into flattened dotted keys so both legacy fallback and one-way migration
  ## produce identical values.
  result = initOrderedTable[string, TomlValue]()
  var stack: seq[tuple[indent: int; name: string]] = @[]
  var activeListKey = ""
  var activeListIndent = -1
  var activeListItems: seq[TomlValue] = @[]

  template flushList() =
    if activeListKey.len > 0 and activeListItems.len > 0:
      result[activeListKey] = tomlArray(activeListItems)
    activeListKey = ""
    activeListIndent = -1
    activeListItems = @[]

  for raw in yamlText.splitLines():
    let (codeOnly, _) = splitCodeAndComment(raw)
    let trimmed = codeOnly.strip()
    if trimmed.len == 0:
      continue
    var indent = 0
    while indent < codeOnly.len and codeOnly[indent] in {' ', '\t'}:
      indent += (if codeOnly[indent] == '\t': 2 else: 1)

    if trimmed.startsWith("- ") or trimmed == "-":
      if activeListKey.len > 0 and indent >= activeListIndent:
        let itemText = if trimmed.len > 2: trimmed[2 .. ^1].strip() else: ""
        activeListItems.add parseYamlScalar(itemText)
      continue
    else:
      flushList()

    while stack.len > 0 and stack[^1].indent >= indent:
      discard stack.pop()

    let colon = trimmed.find(':')
    if colon <= 0:
      continue
    let key = trimmed[0 ..< colon].strip().strip(chars = {'"', '\''})
    let valPart = trimmed[colon + 1 .. ^1].strip()
    var fullParts: seq[string] = @[]
    for s in stack:
      fullParts.add s.name
    fullParts.add key
    let fullKey = fullParts.join(".")

    if valPart.len == 0:
      # Could be a nested table OR a block list (`agentArgs:\n  - "--foo"`).
      stack.add (indent, key)
      activeListKey = fullKey
      activeListIndent = indent
      activeListItems = @[]
    else:
      result[fullKey] = parseYamlScalar(valPart)

  flushList()

proc yamlConfigToToml*(yamlText: string): string =
  ## Convert a legacy `.config.yaml` file into a clean, valid `config.toml`.
  let flat = parseLegacyYamlToFlat(yamlText)
  var topKeys: seq[tuple[key: string; val: TomlValue]] = @[]
  var sections = initOrderedTable[string, seq[tuple[key: string; val: TomlValue]]]()

  for fullKey, val in flat:
    let (tablePath, leafKey) = splitDottedKey(fullKey)
    if tablePath.len == 0:
      topKeys.add (leafKey, val)
    else:
      sections.mgetOrPut(tablePath, @[]).add (leafKey, val)

  var outLines: seq[string] = @[
    "# CodeTracer configuration (migrated from legacy .config.yaml)",
    ""
  ]
  for entry in topKeys:
    outLines.add formatTomlKey(entry.key) & " = " & formatTomlValue(entry.val)
  for tablePath, entries in sections:
    if outLines.len > 0 and outLines[^1].len > 0:
      outLines.add ""
    var headerParts: seq[string] = @[]
    for part in tablePath.split('.'):
      headerParts.add formatTomlKey(part)
    outLines.add "[" & headerParts.join(".") & "]"
    for entry in entries:
      outLines.add formatTomlKey(entry.key) & " = " & formatTomlValue(entry.val)
  outLines.join("\n") & "\n"
