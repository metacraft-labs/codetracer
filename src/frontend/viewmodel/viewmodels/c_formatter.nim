## viewmodels/c_formatter.nim
##
## Deterministic, token-preserving C formatter for generated C listings
## (`*.nim.c`), producing a two-way source mapping between 1-based raw C
## lines/columns and 0-based formatted rows.
##
## LANE: `vm-unit` AND `vm-unit-js`. Pure `std/*` only — no host, no FFI, no
## external process — so desktop, web WASM/JS, TUI, and GPUI produce identical
## formatted rows and identical mappings.

import std/strutils

type
  FormattedCSpan* = object
    ## Provenance of one formatted row in the unformatted `.nim.c` text.
    rawLine1*: int
      ## 1-based line number in the unformatted `.nim.c` file.
    rawStartCol*: int
      ## 0-based inclusive byte offset within `rawLine1`.
    rawEndCol*: int
      ## 0-based exclusive byte offset within `rawLine1`.
    isBookkeeping*: bool
      ## True for `#line` directives and Nim frame/line bookkeeping calls
      ## (`nimln_`, `nimlf_`, `nimfr_`, `popFrame`).

  FormattedCRow* = object
    text*: string
    span*: FormattedCSpan

  FormattedCResult* = object
    rows*: seq[FormattedCRow]
    formattedToRaw*: seq[FormattedCSpan]
      ## Indexed by 0-based formatted row (`rows.len`).
    rawToFormatted*: seq[seq[int]]
      ## Indexed by 1-based `rawLine1` (`0 .. rawLineCount`; slot 0 unused).

const
  IndentSpaces = 2

func isHorizWs(c: char): bool =
  c in {' ', '\t', '\r'}

func isCIdentStart(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '_'}

func isCIdentChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

func isAsciiAlpha(c: char): bool =
  c in {'a'..'z', 'A'..'Z'}

func isAsciiAlnum(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9'}

func allDigits(s: string): bool =
  if s.len == 0:
    return false
  for c in s:
    if c notin {'0'..'9'}:
      return false
  true

func isNimTypeHash(s: string): bool =
  ## Nim C codegen appends an alphanumeric type hash after `__` (typically
  ## 20+ base58/alnum chars, or shorter hashes in unit fixtures).
  if s.len < 4:
    return false
  for c in s:
    if not isAsciiAlnum(c):
      return false
  true

func cleanNimTypeName(raw: string): string =
  ## Strip Nim's `colonObjectType_` ref-object suffix and trailing `_` from a
  ## generated type base name (`NodecolonObjectType_` -> `Node`).
  var s = raw.replace("colonObjectType_", "")
  if "colonObjectType" in s:
    s = s.replace("colonObjectType", "")
  while s.len > 0 and s[^1] == '_':
    s.setLen(s.len - 1)
  if s.len > 0 and isCIdentStart(s[0]):
    s
  else:
    ""

func demangleNimOperatorName(base: string): string =
  ## Map Nim compiler mangled operator/anonymous base names to crisp, valid
  ## C-like identifiers so C syntax highlighting continues to tokenize them
  ## cleanly.
  case base
  of "X5BX5D": "index"
  of "X5BX5Deq": "indexAssign"
  of "X7BX7D": "braceIndex"
  of "X7BX7Deq": "braceIndexAssign"
  of "eqeq": "eq"
  of "colonanonymous": "anonymous"
  else: base

func demangleNimCIdentifier*(ident: string): string =
  ## Display-only demangling for a single Nim-generated C identifier token.
  ## Conservative by design: never touches C/POSIX reserved identifiers
  ## (`__LINE__`, `__builtin_*`), Nim runtime macros/types (`NIM_*`, `N_*`,
  ## `NI`, `NimStringV2`, `nimAddInt`), constant/RTTI tables (`TM__*`,
  ## `NTIv2__*`), or trace-bookkeeping calls (`nimln_`, `nimlf_`, `nimfr_`,
  ## `popFrame`).
  if ident.len == 0:
    return ident
  # 0. Nim / codetracer-nim Itanium-mangled nested proc names:
  #    `_ZN10framecodec11decodeDeltaE5uInt83int` -> `decodeDelta`,
  #    `_ZN6system7eqcopy_E3varI6stringE6string` -> `eqcopy`.
  if ident.startsWith("_ZN") and ident.len > 5:
    var pos = 3
    var lastPart = ""
    var parts = 0
    var ok = true
    while pos < ident.len and ident[pos] != 'E':
      if ident[pos] notin {'0'..'9'}:
        ok = false
        break
      var segLen = 0
      while pos < ident.len and ident[pos] in {'0'..'9'}:
        segLen = segLen * 10 + (ord(ident[pos]) - ord('0'))
        inc pos
      if segLen <= 0 or pos + segLen > ident.len:
        ok = false
        break
      lastPart = ident[pos ..< pos + segLen]
      pos += segLen
      inc parts
    if ok and parts >= 2 and pos < ident.len and ident[pos] == 'E' and
       lastPart.len > 0 and isCIdentStart(lastPart[0]):
      var clean = lastPart
      if clean.len > 1 and clean[^1] == '_':
        clean.setLen(clean.len - 1)
      return demangleNimOperatorName(clean)
  if ident[0] == '_':
    return ident
  for protected in ["TM__", "NTIv2__", "NTI__", "Dl_", "NIM_", "N_"]:
    if ident.startsWith(protected):
      return ident

  # 1. Nim compiler temporaries: `colontmpD_` / `colontmpD__2` -> `tmp` / `tmp2`.
  if ident == "colontmpD_" or ident == "colontmp_":
    return "tmp"
  for tmpPrefix in ["colontmpD__", "colontmp__"]:
    if ident.startsWith(tmpPrefix):
      let digits = ident[tmpPrefix.len .. ^1]
      if allDigits(digits):
        return "tmp" & digits

  # 2. Nim generated struct/enum/container types (`ty*__<hash>`).
  if ident.startsWith("tySequence__"):
    let rest = ident["tySequence__".len .. ^1]
    if rest.endsWith("_Content"):
      let h = rest[0 ..< rest.len - "_Content".len]
      if isNimTypeHash(h):
        return "seq_Content"
    elif isNimTypeHash(rest):
      return "seq"

  for entry in [
    ("tyTuple__", "tuple"),
    ("tyRef__", "ref"),
    ("tyPtr__", "ptr"),
    ("tyProc__", "proc"),
    ("tyArray__", "array"),
    ("tyOpenArray__", "openArray"),
    ("tyUncheckedArray__", "UncheckedArray"),
    ("tyRange__", "range"),
  ]:
    if ident.startsWith(entry[0]):
      let h = ident[entry[0].len .. ^1]
      if isNimTypeHash(h):
        return entry[1]

  if ident.startsWith("tySet_"):
    var rest = ident["tySet_".len .. ^1]
    for sub in ["tyEnum_", "tyObject_", "tyRange_"]:
      if rest.startsWith(sub):
        rest = rest[sub.len .. ^1]
        break
    let sep = rest.rfind("__")
    if sep > 0 and isNimTypeHash(rest[sep + 2 .. ^1]):
      let clean = cleanNimTypeName(rest[0 ..< sep])
      if clean.len > 0:
        return "set_" & clean

  for tyPrefix in ["tyObject_", "tyEnum_", "tyDistinct_",
                   "tyGenericInst_", "tyGenericBody_"]:
    if ident.startsWith(tyPrefix):
      let rest = ident[tyPrefix.len .. ^1]
      let sep = rest.rfind("__")
      if sep > 0 and isNimTypeHash(rest[sep + 2 .. ^1]):
        let clean = cleanNimTypeName(rest[0 ..< sep])
        if clean.len > 0:
          return clean

  # 3. Module/uniqueness suffixes on procs & globals:
  #    `<name>__<modulePath>_u<digits>` (Nim 2.x) or `<name>__<modulePath>_<digits>`,
  #    including `___` when Nim appended a trailing `_` to hooks/operators
  #    (`eqdestroy___system_u2597`, `X5BX5D___mod_u12`, `dollar___pureZjson_u20`).
  let dbl = ident.rfind("__")
  if dbl > 0 and dbl + 2 < ident.len:
    let suffix = ident[dbl + 2 .. ^1]
    let uPos = suffix.rfind('_')
    if uPos > 0 and uPos + 1 < suffix.len:
      let modPart = suffix[0 ..< uPos]
      let numPart = suffix[uPos + 1 .. ^1]
      let validNum =
        (numPart.len >= 2 and numPart[0] == 'u' and allDigits(numPart[1 .. ^1])) or
        allDigits(numPart)
      if validNum and isAsciiAlpha(modPart[0]):
        var base = ident[0 ..< dbl]
        if base.endsWith("_"):
          base.setLen(base.len - 1)
        if base.len > 0 and isCIdentStart(base[0]):
          return demangleNimOperatorName(base)

  # 4. Nim 2.x parameter suffixes: `result_p0` / `n_p0` / `x_p1` -> `result` / `n` / `x`.
  let pPos = ident.rfind("_p")
  if pPos > 0 and pPos + 2 < ident.len:
    let digits = ident[pPos + 2 .. ^1]
    if allDigits(digits):
      let base = ident[0 ..< pPos]
      if base.len > 0 and isCIdentStart(base[0]):
        return base

  ident

proc demangleNimCIdentifiers*(cLine: string): string =
  ## Pure, deterministic, display-only pass that strips Nim C codegen mangling
  ## from identifier tokens in `cLine` while leaving string literals, character
  ## literals, `//` and `/* ... */` comments, numeric literals, and preprocessor
  ## directives (`#include`, `#line`, `#define`, `#undef`, ...) untouched.
  if cLine.len == 0:
    return ""
  var firstNonWs = 0
  while firstNonWs < cLine.len and isHorizWs(cLine[firstNonWs]):
    inc firstNonWs
  if firstNonWs < cLine.len and cLine[firstNonWs] == '#':
    return cLine

  result = newStringOfCap(cLine.len)
  var i = 0
  let n = cLine.len
  while i < n:
    let ch = cLine[i]

    # String or character literal: copy verbatim.
    if ch in {'"', '\''}:
      let quote = ch
      let start = i
      inc i
      while i < n:
        if cLine[i] == '\\' and i + 1 < n:
          i += 2
        elif cLine[i] == quote:
          inc i
          break
        else:
          inc i
      result.add cLine[start ..< i]
      continue

    # `//` line comment: copy remainder verbatim.
    if ch == '/' and i + 1 < n and cLine[i + 1] == '/':
      result.add cLine[i .. ^1]
      break

    # `/* ... */` block comment: copy verbatim through `*/` (or EOL).
    if ch == '/' and i + 1 < n and cLine[i + 1] == '*':
      let closeAt = cLine.find("*/", i + 2)
      if closeAt < 0:
        result.add cLine[i .. ^1]
        break
      result.add cLine[i .. closeAt + 1]
      i = closeAt + 2
      continue

    # Numeric literal (`0x1p0`, `123ULL`, etc.): copy verbatim so suffixes like
    # hex exponents or `0x...` are never confused with identifiers.
    if ch in {'0'..'9'}:
      let start = i
      inc i
      while i < n and isCIdentChar(cLine[i]):
        inc i
      result.add cLine[start ..< i]
      continue

    # C identifier token: demangle safely.
    if isCIdentStart(ch):
      let start = i
      inc i
      while i < n and isCIdentChar(cLine[i]):
        inc i
      result.add demangleNimCIdentifier(cLine[start ..< i])
      continue

    result.add ch
    inc i

func isSingleIdentifier(s: string): bool =
  if s.len == 0 or not isCIdentStart(s[0]):
    return false
  for i in 1 ..< s.len:
    if not isCIdentChar(s[i]):
      return false
  true

proc isBookkeepingStatement*(trimmed: string): bool =
  ## Whether a trimmed C statement or directive is trace/line bookkeeping
  ## rather than an executable user statement.
  let t = trimmed.strip()
  if t.startsWith("#line ") or t.startsWith("#line\t") or t == "#line":
    return true
  for prefix in ["nimln_(", "nimlf_(", "nimfr_(", "popFrame("]:
    if t.startsWith(prefix):
      return true
  false

func skipWs(line: string; pos: int): int =
  result = pos
  while result < line.len and isHorizWs(line[result]):
    inc result

func trimRightCol(line: string; startCol, endCol: int): int =
  result = endCol
  while result > startCol and isHorizWs(line[result - 1]):
    dec result

func endsWithBackslashContinuation(line: string): bool =
  var k = line.high
  while k >= 0 and line[k] in {' ', '\t', '\r'}:
    dec k
  k >= 0 and line[k] == '\\'

func isInlineAggregateBrace(line: string; openIdx: int; segStart: int): bool =
  ## True when `{` at `openIdx` opens an inline aggregate/compound initializer
  ## (`= {0, NIM_NIL};`, `((NimStringV2){3, ...})`) rather than a statement or
  ## declaration block.
  var prev = openIdx - 1
  while prev >= segStart and isHorizWs(line[prev]):
    dec prev
  let afterAssignOrComma = prev >= segStart and line[prev] in {'=', ','}
  # Scan ahead on the same line to see if matching `}` closes without internal `;`.
  var depth = 0
  var inStr = '\0'
  var k = openIdx
  while k < line.len:
    let ch = line[k]
    if inStr != '\0':
      if ch == '\\' and k + 1 < line.len:
        k += 2
        continue
      if ch == inStr:
        inStr = '\0'
      inc k
      continue
    if ch in {'"', '\''}:
      inStr = ch
      inc k
      continue
    if ch == '/' and k + 1 < line.len and line[k + 1] == '/':
      break
    if ch == ';' and depth > 0:
      return false
    if ch == '{':
      inc depth
    elif ch == '}':
      dec depth
      if depth == 0:
        if afterAssignOrComma:
          return true
        let next = skipWs(line, k + 1)
        if next < line.len and line[next] in {',', ')'}:
          return true
        # Compound literal `(Type){...};` inside an expression.
        if prev >= segStart and line[prev] == ')' and
           next < line.len and line[next] == ';':
          # Distinguish `fn(args) { }` (rare on one line without `;` inside) vs
          # `x = (Type){a, b};`: check if `=` or `return` preceded `(Type)`.
          let head = line[segStart .. prev].strip()
          if '=' in head or head.startsWith("return ") or head.startsWith("return("):
            return true
        return false
    inc k
  afterAssignOrComma

proc emitRow(res: var FormattedCResult; rawLine1, startCol, endCol: int;
             indentLevel: int; rawSlice: string; forceBookkeeping = false;
             demangleNim = false) =
  let trimmed = rawSlice.strip()
  # Evaluate bookkeeping strictly on the raw unmangled statement so display-only
  # demangling can never alter `isBookkeeping` or provenance spans.
  let isBk = forceBookkeeping or isBookkeepingStatement(trimmed)
  let display = if demangleNim and trimmed.len > 0:
                  demangleNimCIdentifiers(trimmed)
                else:
                  trimmed
  let text = if display.len == 0: ""
             else: repeat(' ', max(0, indentLevel) * IndentSpaces) & display
  let span = FormattedCSpan(
    rawLine1: rawLine1,
    rawStartCol: startCol,
    rawEndCol: max(startCol, endCol),
    isBookkeeping: isBk)
  let idx = res.rows.len
  res.rows.add FormattedCRow(text: text, span: span)
  res.formattedToRaw.add span
  if rawLine1 >= 1 and rawLine1 < res.rawToFormatted.len:
    res.rawToFormatted[rawLine1].add idx

proc formatGeneratedC*(rawText: string; demangleNim = true): FormattedCResult =
  ## Format `rawText` (a generated `.nim.c` file) into clean 2-space-indented,
  ## single-statement-per-line rows while recording exact raw `(line, col)`
  ## provenance in `formattedToRaw` and `rawToFormatted`. When `demangleNim` is
  ## true (default), applies the display-only `demangleNimCIdentifiers` pass to
  ## emitted C code rows without altering raw provenance spans, bookkeeping
  ## classification, strings, comments, or preprocessor directives.
  let split = rawText.splitLines()
  let rawCount = if split.len > 0 and split[^1].len == 0: split.len - 1
                 else: split.len
  result.rows = @[]
  result.formattedToRaw = @[]
  result.rawToFormatted = newSeq[seq[int]](rawCount + 1)
  if rawCount == 0:
    return

  var braceDepth = 0
  var parenDepth = 0
  var inBlockComment = false
  var inMacroContinuation = false
  var prevBlank = false

  for rawIdx in 0 ..< rawCount:
    let rawLine1 = rawIdx + 1
    let line = split[rawIdx]
    let firstNonWs = skipWs(line, 0)

    # 1. Continuation of a multi-line `/* ... */` block comment.
    if inBlockComment:
      prevBlank = false
      let closeAt = line.find("*/")
      if closeAt < 0:
        emitRow(result, rawLine1, firstNonWs, line.len, braceDepth,
                line[firstNonWs .. ^1], demangleNim = false)
        continue
      let afterComment = skipWs(line, closeAt + 2)
      emitRow(result, rawLine1, firstNonWs, closeAt + 2, braceDepth,
              line[firstNonWs .. closeAt + 1], demangleNim = false)
      inBlockComment = false
      if afterComment >= line.len:
        continue
      # Remainder of line after `*/` falls through below starting at `afterComment`.

    # 2. Continuation of a backslash-continued `#define` / preprocessor directive.
    if inMacroContinuation:
      prevBlank = false
      emitRow(result, rawLine1, firstNonWs, line.len, 1,
              line[firstNonWs .. ^1], forceBookkeeping = false,
              demangleNim = false)
      inMacroContinuation = endsWithBackslashContinuation(line)
      continue

    # 3. Blank raw line (collapse consecutive blanks inside `{...}` to one).
    if firstNonWs >= line.len:
      if not (prevBlank and braceDepth > 0):
        emitRow(result, rawLine1, 0, 0, 0, "", demangleNim = false)
      prevBlank = true
      continue

    prevBlank = false

    # 4. Preprocessor directive (`#define`, `#include`, `#line`, `#undef`, ...).
    if line[firstNonWs] == '#':
      let slice = line[firstNonWs .. ^1]
      emitRow(result, rawLine1, firstNonWs, line.len, 0, slice,
              demangleNim = false)
      inMacroContinuation = endsWithBackslashContinuation(line)
      continue

    # 5. Ordinary C line: scan lexically and split statements / braces / labels.
    var i = if inBlockComment: 0 else: firstNonWs
    # Note: if line started inside a block comment that closed mid-line above,
    # advance `i` past the already-emitted `*/`.
    if not inBlockComment and rawIdx >= 0:
      let existing = result.rawToFormatted[rawLine1]
      if existing.len > 0:
        i = skipWs(line, result.formattedToRaw[existing[^1]].rawEndCol)

    var segStart = i
    var ternaryDepth = 0

    while i < line.len:
      let ch = line[i]

      # String or character literal.
      if ch in {'"', '\''}:
        let quote = ch
        inc i
        while i < line.len:
          if line[i] == '\\' and i + 1 < line.len:
            i += 2
          elif line[i] == quote:
            inc i
            break
          else:
            inc i
        continue

      # `// ...` line comment runs to end of raw line.
      if ch == '/' and i + 1 < line.len and line[i + 1] == '/':
        i = line.len
        break

      # `/* ... */` block comment.
      if ch == '/' and i + 1 < line.len and line[i + 1] == '*':
        let closeAt = line.find("*/", i + 2)
        if closeAt < 0:
          inBlockComment = true
          i = line.len
          break
        i = closeAt + 2
        continue

      # Parentheses and square brackets (`for (a; b; c)` stays intact!).
      if ch in {'(', '['}:
        inc parenDepth
        inc i
        continue
      if ch in {')', ']'}:
        parenDepth = max(0, parenDepth - 1)
        inc i
        continue

      if parenDepth == 0:
        if ch == '?':
          inc ternaryDepth
          inc i
          continue

        # Colon: ternary `:` vs `case`/`default:` vs `goto` label (`LA3_:`, `BeforeRet_:`).
        if ch == ':' and not (i + 1 < line.len and line[i + 1] == ':'):
          if ternaryDepth > 0:
            dec ternaryDepth
            inc i
            continue
          let head = line[segStart ..< i].strip()
          let isSwitchLabel = head == "default" or head.startsWith("case ") or
                              head.startsWith("case(")
          let isGotoLabel = not isSwitchLabel and isSingleIdentifier(head)
          if isSwitchLabel or isGotoLabel:
            var endCol = i + 1
            let afterColon = skipWs(line, endCol)
            if isGotoLabel and afterColon < line.len and line[afterColon] == ';':
              # Keep Nim's `LA3_: ;` empty label statement together on one row.
              endCol = afterColon + 1
            emitRow(result, rawLine1, segStart, endCol,
                    max(0, braceDepth - 1), line[segStart ..< endCol],
                    demangleNim = demangleNim)
            i = skipWs(line, endCol)
            segStart = i
            continue

        # Statement terminator `;` at top level.
        if ch == ';':
          let endCol = i + 1
          emitRow(result, rawLine1, segStart, endCol, braceDepth,
                  line[segStart ..< endCol], demangleNim = demangleNim)
          i = skipWs(line, endCol)
          segStart = i
          ternaryDepth = 0
          continue

        # Opening brace `{`.
        if ch == '{':
          if isInlineAggregateBrace(line, i, segStart):
            # Advance past matching `}` on the same line so `};` emits as one statement.
            var subDepth = 1
            inc i
            while i < line.len and subDepth > 0:
              if line[i] in {'"', '\''}:
                let q = line[i]
                inc i
                while i < line.len:
                  if line[i] == '\\' and i + 1 < line.len: i += 2
                  elif line[i] == q: inc i; break
                  else: inc i
                continue
              if line[i] == '{': inc subDepth
              elif line[i] == '}': dec subDepth
              inc i
            continue
          let endCol = i + 1
          emitRow(result, rawLine1, segStart, endCol, braceDepth,
                  line[segStart ..< endCol], demangleNim = demangleNim)
          inc braceDepth
          i = skipWs(line, endCol)
          segStart = i
          ternaryDepth = 0
          continue

        # Closing brace `}`.
        if ch == '}':
          if i > segStart and line[segStart ..< i].strip().len > 0:
            let preEnd = trimRightCol(line, segStart, i)
            emitRow(result, rawLine1, segStart, preEnd, braceDepth,
                    line[segStart ..< preEnd], demangleNim = demangleNim)
          braceDepth = max(0, braceDepth - 1)
          var endCol = i + 1
          let afterBrace = skipWs(line, endCol)
          if afterBrace < line.len and line[afterBrace] in {';', ','}:
            # Keep `};` and `},` intact on one row.
            endCol = afterBrace + 1
            emitRow(result, rawLine1, i, endCol, braceDepth,
                    line[i ..< endCol], demangleNim = false)
            i = skipWs(line, endCol)
            segStart = i
            ternaryDepth = 0
            continue
          if afterBrace < line.len and
             (line[afterBrace .. ^1].startsWith("else ") or
              line[afterBrace .. ^1].startsWith("else{") or
              line[afterBrace .. ^1] == "else"):
            # Let `} else ...` continue as the start of the next header segment!
            segStart = i
            inc i
            continue
          emitRow(result, rawLine1, i, endCol, braceDepth, "}",
                  demangleNim = false)
          i = afterBrace
          segStart = i
          ternaryDepth = 0
          continue

      inc i

    if segStart < line.len:
      let tailEnd = trimRightCol(line, segStart, line.len)
      if tailEnd > segStart:
        emitRow(result, rawLine1, segStart, tailEnd, braceDepth,
                line[segStart ..< tailEnd], demangleNim = demangleNim)

proc primaryFormattedRow*(f: FormattedCResult; rawLine1: int): int =
  ## Primary 0-based formatted row for 1-based `rawLine1`:
  ## 1. first non-bookkeeping row with substantive statement/header tokens,
  ## 2. else first non-bookkeeping row (e.g. standalone `{` or `}`),
  ## 3. else first row emitted from `rawLine1` (e.g. bookkeeping-only line),
  ## 4. `-1` when `rawLine1` is out of range or produced no rows.
  if rawLine1 <= 0 or rawLine1 >= f.rawToFormatted.len:
    return -1
  let candidates = f.rawToFormatted[rawLine1]
  if candidates.len == 0:
    return -1
  for r in candidates:
    if not f.formattedToRaw[r].isBookkeeping:
      let t = f.rows[r].text.strip()
      if t.len > 0 and t notin ["{", "}", "};"]:
        return r
  for r in candidates:
    if not f.formattedToRaw[r].isBookkeeping:
      return r
  candidates[0]

proc rawLine1OfFormattedRow*(f: FormattedCResult; formattedRow0: int): int =
  ## 1-based raw `.nim.c` line that `formattedRow0` came from, or `0` when out
  ## of bounds.
  if formattedRow0 < 0 or formattedRow0 >= f.formattedToRaw.len:
    0
  else:
    f.formattedToRaw[formattedRow0].rawLine1
