## Pure per-condition inline Flow highlight planner.
##
## Replaces whole-line `.flow-taken` / `.flow-not-taken` decorations with
## exact-column inline highlights strictly over the evaluated condition
## expression(s) on `if` / `else if` / `elif` lines:
##
##   * `if` / `else if` / `elif` keywords, outer grouping parens, `{`, `:`,
##     and trailing comments receive NO red/green background.
##   * Plain `else` lines (with no condition) receive NO red/green highlight;
##     only their untaken body remains dimmed by `line-flow-skip`.
##   * Compound boolean conditions (`&&`, `||`, `and`, `or`) highlight each
##     evaluated sub-condition independently based on short-circuit semantics
##     and recorded runtime Flow values (e.g. `if a && b` with `a == true`
##     and `b == false` highlights `a` green and `b` red on the same line;
##     if `a == false`, `a` is red and `b` is marked skipped/dimmed).
##
## Deliberately has no DOM/JS imports so it compiles on both C and JS backends
## and can be exhaustively unit-tested headlessly.

import std/[strutils, tables]

const
  FlowConditionTrueClass* = "flow-cond-true"
  FlowConditionFalseClass* = "flow-cond-false"
  FlowConditionSkippedClass* = "flow-cond-skipped"

type
  ConditionHighlightKind* = enum
    chkTrue     ## Evaluated to true (subtle inline green)
    chkFalse    ## Evaluated to false (subtle inline red)
    chkSkipped  ## Short-circuited / not evaluated (subtle dim)

  ConditionHighlightSpan* = object
    startCol*: int  ## 1-based inclusive start column (Monaco range startColumn)
    endCol*: int    ## 1-based exclusive end column (Monaco range endColumn)
    kind*: ConditionHighlightKind

  CondNodeKind = enum
    cnkAtom
    cnkAnd
    cnkOr

  CondNode = ref object
    kind: CondNodeKind
    startIdx: int  ## 0-based inclusive index into lineText
    endIdx: int    ## 0-based exclusive index into lineText
    children: seq[CondNode]

  TriBool = enum
    tbUnknown
    tbFalse
    tbTrue

func conditionHighlightClass*(kind: ConditionHighlightKind): string =
  case kind
  of chkTrue: FlowConditionTrueClass
  of chkFalse: FlowConditionFalseClass
  of chkSkipped: FlowConditionSkippedClass

func isIdentChar(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

func stripLineCommentEnd(line: string): int =
  ## Return exclusive end index of code on `line` before any `//` or `#`
  ## comment outside string/char literals.
  var inSingle = false
  var inDouble = false
  var escaped = false
  var i = 0
  while i < line.len:
    let c = line[i]
    if escaped:
      escaped = false
      inc i
      continue
    if (inSingle or inDouble) and c == '\\':
      escaped = true
      inc i
      continue
    if c == '\'' and not inDouble:
      # Avoid treating Rust/Noir lifetime `'a` as a char literal unless closed.
      if inSingle:
        inSingle = false
      elif i + 2 < line.len and (line[i + 2] == '\'' or (line[i + 1] == '\\' and i + 3 < line.len and line[i + 3] == '\'')):
        inSingle = true
      inc i
      continue
    if c == '"' and not inSingle:
      inDouble = not inDouble
      inc i
      continue
    if not inSingle and not inDouble:
      if c == '/' and i + 1 < line.len and line[i + 1] == '/':
        return i
      if c == '#':
        return i
    inc i
  line.len

func trimSpan(line: string; a, b: int): tuple[startIdx, endIdx: int] =
  var s = a
  var e = b
  while s < e and line[s] in {' ', '\t', '\r', '\n'}:
    inc s
  while e > s and line[e - 1] in {' ', '\t', '\r', '\n'}:
    dec e
  (s, e)

func isWrappedByMatchingParens(line: string; s, e: int): bool =
  ## True when `line[s ..< e]` begins with `(` and its matching `)` is at `e - 1`.
  if e - s < 2 or line[s] != '(' or line[e - 1] != ')':
    return false
  var depth = 0
  var inSingle = false
  var inDouble = false
  var escaped = false
  for i in s ..< e:
    let c = line[i]
    if escaped:
      escaped = false
      continue
    if (inSingle or inDouble) and c == '\\':
      escaped = true
      continue
    if c == '"' and not inSingle:
      inDouble = not inDouble
      continue
    if c == '\'' and not inDouble:
      if inSingle:
        inSingle = false
      elif i + 2 < e and (line[i + 2] == '\'' or (line[i + 1] == '\\' and i + 3 < e and line[i + 3] == '\'')):
        inSingle = true
      continue
    if inSingle or inDouble:
      continue
    if c == '(':
      inc depth
    elif c == ')':
      dec depth
      if depth == 0 and i < e - 1:
        return false
  depth == 0

func unwrapOuterParens(line: string; a, b: int): tuple[startIdx, endIdx: int] =
  var (s, e) = trimSpan(line, a, b)
  while isWrappedByMatchingParens(line, s, e):
    (s, e) = trimSpan(line, s + 1, e - 1)
  (s, e)

func matchKeywordAt(line: string; pos, limit: int; kw: string): bool =
  if pos + kw.len > limit:
    return false
  for j in 0 ..< kw.len:
    if line[pos + j] != kw[j]:
      return false
  if pos > 0 and isIdentChar(line[pos - 1]):
    return false
  if pos + kw.len < limit and isIdentChar(line[pos + kw.len]):
    return false
  true

func extractConditionRange*(line: string): tuple[found: bool, startIdx: int, endIdx: int] =
  ## Extract the 0-based `[startIdx, endIdx)` byte range of the condition
  ## expression on an `if` / `else if` / `elif` line.
  ##
  ## Returns `found = false` for plain `else` lines (e.g. `} else {`, `else:`)
  ## and non-conditional lines.
  let codeEnd = stripLineCommentEnd(line)
  var (s, e) = trimSpan(line, 0, codeEnd)
  if s >= e:
    return (false, 0, 0)

  # Skip leading closing braces (e.g. `} else if cond {` or `} else {`).
  while s < e and line[s] in {'}', ' ', '\t'}:
    inc s
  if s >= e:
    return (false, 0, 0)

  var condStart = -1
  if matchKeywordAt(line, s, e, "else"):
    var afterElse = s + 4
    while afterElse < e and line[afterElse] in {' ', '\t'}:
      inc afterElse
    if matchKeywordAt(line, afterElse, e, "if"):
      condStart = afterElse + 2
    else:
      # Plain `else` line has no condition expression.
      return (false, 0, 0)
  elif matchKeywordAt(line, s, e, "elif"):
    condStart = s + 4
  elif matchKeywordAt(line, s, e, "elsif"):
    condStart = s + 5
  elif matchKeywordAt(line, s, e, "if"):
    condStart = s + 2
  elif matchKeywordAt(line, s, e, "while"):
    condStart = s + 5
  else:
    return (false, 0, 0)

  # Skip whitespace between keyword and condition.
  var condEnd = e
  # Strip trailing block openers `{`, `:`, or `then` outside strings.
  while condEnd > condStart and line[condEnd - 1] in {' ', '\t'}:
    dec condEnd
  if condEnd > condStart and line[condEnd - 1] in {'{', ':'}:
    dec condEnd
  while condEnd > condStart and line[condEnd - 1] in {' ', '\t'}:
    dec condEnd
  if condEnd - condStart >= 4 and matchKeywordAt(line, condEnd - 4, condEnd, "then"):
    condEnd -= 4
  (condStart, condEnd) = unwrapOuterParens(line, condStart, condEnd)
  if condStart >= condEnd:
    return (false, 0, 0)
  (true, condStart, condEnd)

func findTopLevelOp(line: string; s, e: int; symOp, wordOp: string): seq[tuple[opStart, opEnd: int]] =
  ## Find all occurrences of `symOp` (`&&` / `||`) or keyword `wordOp`
  ## (`and` / `or`) at parenthesis/bracket depth 0 outside string literals.
  result = @[]
  var parenDepth = 0
  var bracketDepth = 0
  var braceDepth = 0
  var inSingle = false
  var inDouble = false
  var escaped = false
  var i = s
  while i < e:
    let c = line[i]
    if escaped:
      escaped = false
      inc i
      continue
    if (inSingle or inDouble) and c == '\\':
      escaped = true
      inc i
      continue
    if c == '"' and not inSingle:
      inDouble = not inDouble
      inc i
      continue
    if c == '\'' and not inDouble:
      if inSingle:
        inSingle = false
      elif i + 2 < e and (line[i + 2] == '\'' or (line[i + 1] == '\\' and i + 3 < e and line[i + 3] == '\'')):
        inSingle = true
      inc i
      continue
    if inSingle or inDouble:
      inc i
      continue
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
      if symOp.len > 0 and i + symOp.len <= e and line[i ..< i + symOp.len] == symOp:
        var ok = true
        if symOp == "&":
          # Exclude `&&`, `&=`, and unary borrow `&x` (must have an operand char before `&`).
          let prev = if i > s: line[i - 1] else: '\0'
          let next = if i + 1 < e: line[i + 1] else: '\0'
          if prev == '&' or next in {'&', '='}:
            ok = false
          else:
            var k = i - 1
            while k >= s and line[k] in {' ', '\t'}: dec k
            if k < s or line[k] notin {'a'..'z', 'A'..'Z', '0'..'9', '_', ')', ']'}:
              ok = false
        elif symOp == "|":
          let prev = if i > s: line[i - 1] else: '\0'
          let next = if i + 1 < e: line[i + 1] else: '\0'
          if prev == '|' or next in {'|', '='}:
            ok = false
        if ok:
          result.add((i, i + symOp.len))
          i += symOp.len
          continue
      if wordOp.len > 0 and matchKeywordAt(line, i, e, wordOp):
        result.add((i, i + wordOp.len))
        i += wordOp.len
        continue
    inc i

func parseCondTree(line: string; a, b: int): CondNode =
  let (s, e) = unwrapOuterParens(line, a, b)
  if s >= e:
    return CondNode(kind: cnkAtom, startIdx: s, endIdx: e)

  # Lowest precedence first: `||` / `or` / Noir boolean `|`.
  var orOps = findTopLevelOp(line, s, e, "||", "or")
  if orOps.len == 0:
    orOps = findTopLevelOp(line, s, e, "|", "")
  if orOps.len > 0:
    var children: seq[CondNode] = @[]
    var cur = s
    for op in orOps:
      children.add(parseCondTree(line, cur, op.opStart))
      cur = op.opEnd
    children.add(parseCondTree(line, cur, e))
    return CondNode(kind: cnkOr, startIdx: s, endIdx: e, children: children)

  # Next precedence: `&&` / `and` / Noir boolean `&`.
  var andOps = findTopLevelOp(line, s, e, "&&", "and")
  if andOps.len == 0:
    andOps = findTopLevelOp(line, s, e, "&", "")
  if andOps.len > 0:
    var children: seq[CondNode] = @[]
    var cur = s
    for op in andOps:
      children.add(parseCondTree(line, cur, op.opStart))
      cur = op.opEnd
    children.add(parseCondTree(line, cur, e))
    return CondNode(kind: cnkAnd, startIdx: s, endIdx: e, children: children)

  CondNode(kind: cnkAtom, startIdx: s, endIdx: e)

# ---------------------------------------------------------------------------
# Lightweight runtime truthiness evaluator for sub-conditions
# ---------------------------------------------------------------------------

func parseBoolText(raw: string): TriBool =
  let t = raw.strip().toLowerAscii()
  if t == "true": tbTrue
  elif t == "false": tbFalse
  else: tbUnknown

func isBoolLikeFieldName(name: string): bool =
  let low = name.strip().toLowerAscii()
  if low.len == 0:
    return false
  if low.startsWith("is_") or low.startsWith("has_") or low.startsWith("can_") or
     low.startsWith("should_") or low.startsWith("was_") or low.startsWith("allow_"):
    return true
  if low in ["active", "enabled", "disabled", "valid", "invalid", "ok", "flag",
             "ready", "done", "empty", "found", "matched", "settled",
             "solvent", "insolvent", "open", "closed", "verified"]:
    return true
  # camelCase boolean prefixes like `isActive`, `hasValue`, `canSettle`.
  let clean = name.strip()
  for prefix in ["is", "has", "can"]:
    if clean.len > prefix.len and clean.startsWith(prefix) and
       clean[prefix.len] in {'A'..'Z'}:
      return true
  false

func splitPositionalTupleArgs(structText: string): seq[string] =
  ## Split positional struct/tuple representations like `Note(250, true)` into
  ## top-level arguments. Returns empty if named (`:` or `=`) or not parenthesized.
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
  ## Extract `fieldName`'s value from a formatted struct value string such as
  ## `Note { amount: 100, is_active: true }`, `{ is_active: false }`, or
  ## Noir positional struct syntax `Note(100, true)` when unambiguous.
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

  # Positional tuple-style struct (e.g. Noir `Note(250, true)`): if the field
  # name is boolean-like and there is a unique boolean positional argument,
  # resolve it unambiguously.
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

func lookupExprValue(expr: string; values: Table[string, string]): tuple[found: bool, val: string] =
  let clean = expr.strip()
  if clean.len == 0:
    return (false, "")
  if values.hasKey(clean):
    return (true, values[clean])
  # Handle dotted field access like `note.is_active` from recorded `note`.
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
  # Strip common integer type suffixes like `10u64`, `0usize`, `5i32`, `10_000`.
  s = s.replace("_", "")
  # Handle hex `0x...`
  if s.len > 2 and (s.startsWith("0x") or s.startsWith("0X")):
    try:
      return (true, float(parseHexInt(s)))
    except CatchableError:
      return (false, 0.0)
  # Strip trailing type suffix if digits precede it.
  var numEnd = s.len
  for suffix in ["u128", "i128", "usize", "isize", "u64", "i64", "u32", "i32", "u16", "i16", "u8", "i8", "f64", "f32"]:
    if s.endsWith(suffix) and s.len > suffix.len and s[s.len - suffix.len - 1] in {'0'..'9'}:
      numEnd = s.len - suffix.len
      break
  let candidate = s[0 ..< numEnd]
  try:
    return (true, parseFloat(candidate))
  except CatchableError:
    return (false, 0.0)

func findTopLevelArithOp(expr: string; ops: set[char]): tuple[found: bool, op: char, lhs: string, rhs: string] =
  var parenDepth = 0
  var bracketDepth = 0
  var inSingle = false
  var inDouble = false
  var i = expr.len - 1
  while i >= 0:
    let c = expr[i]
    if c == '"' and not inSingle:
      inDouble = not inDouble
      dec i
      continue
    if c == '\'' and not inDouble:
      inSingle = not inSingle
      dec i
      continue
    if inSingle or inDouble:
      dec i
      continue
    case c
    of ')': inc parenDepth
    of '(':
      if parenDepth > 0: dec parenDepth
    of ']': inc bracketDepth
    of '[':
      if bracketDepth > 0: dec bracketDepth
    else:
      discard
    if parenDepth == 0 and bracketDepth == 0 and c in ops:
      # Require a left operand (avoid unary `-x` or `+x`).
      var k = i - 1
      while k >= 0 and expr[k] in {' ', '\t'}:
        dec k
      if k >= 0 and expr[k] in {'a'..'z', 'A'..'Z', '0'..'9', '_', ')', ']'}:
        return (true, c, expr[0 ..< i].strip(), expr[i + 1 .. ^1].strip())
    dec i
  (false, '\0', "", "")

func resolveOperandText(expr: string; values: Table[string, string]): tuple[found: bool, val: string] =
  let (s, e) = unwrapOuterParens(expr, 0, expr.len)
  let clean = expr[s ..< e].strip()
  if clean.len == 0:
    return (false, "")
  let low = clean.toLowerAscii()
  if low == "true" or low == "false":
    return (true, low)
  if clean.len >= 2 and ((clean[0] == '"' and clean[^1] == '"') or (clean[0] == '\'' and clean[^1] == '\'')):
    return (true, clean)
  let (isNum, _) = tryParseNumber(clean)
  if isNum:
    return (true, clean)
  # Strip simple cast like `x as u64` when resolving the left-hand variable.
  let asIdx = clean.find(" as ")
  if asIdx > 0:
    let baseExpr = clean[0 ..< asIdx].strip()
    let looked = lookupExprValue(baseExpr, values)
    if looked.found:
      return looked
  let direct = lookupExprValue(clean, values)
  if direct.found:
    return direct
  # Evaluate simple arithmetic sub-expressions like `(vault_u64 - total_debit)`.
  var arith = findTopLevelArithOp(clean, {'+', '-'})
  if not arith.found:
    arith = findTopLevelArithOp(clean, {'*'})
  if arith.found and arith.lhs.len > 0 and arith.rhs.len > 0:
    let lhsRes = resolveOperandText(arith.lhs, values)
    let rhsRes = resolveOperandText(arith.rhs, values)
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

func findTopLevelComparison(expr: string): tuple[found: bool, op: string, lhs: string, rhs: string] =
  var parenDepth = 0
  var bracketDepth = 0
  var inSingle = false
  var inDouble = false
  var i = 0
  while i < expr.len:
    let c = expr[i]
    if c == '"' and not inSingle:
      inDouble = not inDouble
      inc i
      continue
    if c == '\'' and not inDouble:
      inSingle = not inSingle
      inc i
      continue
    if inSingle or inDouble:
      inc i
      continue
    case c
    of '(': inc parenDepth
    of ')':
      if parenDepth > 0: dec parenDepth
    of '[': inc bracketDepth
    of ']':
      if bracketDepth > 0: dec bracketDepth
    else:
      discard
    if parenDepth == 0 and bracketDepth == 0:
      if i + 1 < expr.len:
        let two = expr[i .. i + 1]
        if two in ["==", "!=", ">=", "<="]:
          return (true, two, expr[0 ..< i].strip(), expr[i + 2 .. ^1].strip())
      if c in {'>', '<'}:
        # Skip `->` or `=>` or `<<` / `>>` or `::<`
        let prev = if i > 0: expr[i - 1] else: '\0'
        let next = if i + 1 < expr.len: expr[i + 1] else: '\0'
        if not (c == '>' and prev in {'-', '=', '>'}) and
           not (c == '<' and (next == '<' or prev in {':', '<'})) and
           not (c == '>' and next == '>'):
          return (true, $c, expr[0 ..< i].strip(), expr[i + 1 .. ^1].strip())
    inc i
  (false, "", "", "")

func evalAtomTruthiness(expr: string; values: Table[string, string]): TriBool =
  let (s, e) = unwrapOuterParens(expr, 0, expr.len)
  let clean = expr[s ..< e].strip()
  if clean.len == 0:
    return tbUnknown

  # Direct exact match (e.g. recorded expression value).
  if values.hasKey(clean):
    let b = parseBoolText(values[clean])
    if b != tbUnknown:
      return b

  # Unary negation: `!x` or `not x`.
  if clean.startsWith("!") and not clean.startsWith("!="):
    let inner = evalAtomTruthiness(clean[1 .. ^1], values)
    if inner == tbTrue: return tbFalse
    if inner == tbFalse: return tbTrue
    return tbUnknown
  if clean.len > 4 and matchKeywordAt(clean, 0, clean.len, "not"):
    let inner = evalAtomTruthiness(clean[3 .. ^1], values)
    if inner == tbTrue: return tbFalse
    if inner == tbFalse: return tbTrue
    return tbUnknown

  # Literal bools.
  let litBool = parseBoolText(clean)
  if litBool != tbUnknown:
    return litBool

  # Binary comparison (`==`, `!=`, `>=`, `<=`, `>`, `<`).
  let cmp = findTopLevelComparison(clean)
  if cmp.found:
    let lhsRes = resolveOperandText(cmp.lhs, values)
    let rhsRes = resolveOperandText(cmp.rhs, values)
    if lhsRes.found and rhsRes.found:
      let (lNumOk, lNum) = tryParseNumber(lhsRes.val)
      let (rNumOk, rNum) = tryParseNumber(rhsRes.val)
      if lNumOk and rNumOk:
        let ok =
          case cmp.op
          of "==": lNum == rNum
          of "!=": lNum != rNum
          of ">=": lNum >= rNum
          of "<=": lNum <= rNum
          of ">": lNum > rNum
          of "<": lNum < rNum
          else: false
        return if ok: tbTrue else: tbFalse
      if cmp.op == "==":
        return if lhsRes.val.strip() == rhsRes.val.strip(): tbTrue else: tbFalse
      if cmp.op == "!=":
        return if lhsRes.val.strip() != rhsRes.val.strip(): tbTrue else: tbFalse
    return tbUnknown

  # Simple identifier or struct field lookup.
  let looked = lookupExprValue(clean, values)
  if looked.found:
    let b = parseBoolText(looked.val)
    if b != tbUnknown:
      return b
    let (numOk, numVal) = tryParseNumber(looked.val)
    if numOk:
      return if numVal != 0.0: tbTrue else: tbFalse
  tbUnknown

func evalTreeTruthiness(node: CondNode; line: string;
                        values: Table[string, string]): TriBool =
  case node.kind
  of cnkAtom:
    evalAtomTruthiness(line[node.startIdx ..< node.endIdx], values)
  of cnkAnd:
    var sawUnknown = false
    for child in node.children:
      let t = evalTreeTruthiness(child, line, values)
      if t == tbFalse:
        return tbFalse
      elif t == tbUnknown:
        sawUnknown = true
    if sawUnknown: tbUnknown else: tbTrue
  of cnkOr:
    var sawUnknown = false
    for child in node.children:
      let t = evalTreeTruthiness(child, line, values)
      if t == tbTrue:
        return tbTrue
      elif t == tbUnknown:
        sawUnknown = true
    if sawUnknown: tbUnknown else: tbFalse

proc emitLeafSpans(node: CondNode; kind: ConditionHighlightKind;
                   outSpans: var seq[ConditionHighlightSpan]) =
  case node.kind
  of cnkAtom:
    if node.endIdx > node.startIdx:
      outSpans.add(ConditionHighlightSpan(
        startCol: node.startIdx + 1,
        endCol: node.endIdx + 1,
        kind: kind,
      ))
  of cnkAnd, cnkOr:
    for child in node.children:
      emitLeafSpans(child, kind, outSpans)

proc emitNodeSpans(node: CondNode; line: string; expectedOutcome: TriBool;
                   values: Table[string, string];
                   outSpans: var seq[ConditionHighlightSpan]) =
  case node.kind
  of cnkAtom:
    let outcome =
      if expectedOutcome != tbUnknown: expectedOutcome
      else: evalAtomTruthiness(line[node.startIdx ..< node.endIdx], values)
    let kind =
      case outcome
      of tbTrue: chkTrue
      of tbFalse: chkFalse
      of tbUnknown: chkSkipped
    if node.endIdx > node.startIdx:
      outSpans.add(ConditionHighlightSpan(
        startCol: node.startIdx + 1,
        endCol: node.endIdx + 1,
        kind: kind,
      ))

  of cnkAnd:
    if expectedOutcome == tbTrue:
      # Every operand of an AND that evaluated true MUST have evaluated true.
      for child in node.children:
        emitNodeSpans(child, line, tbTrue, values, outSpans)
      return

    if expectedOutcome == tbFalse:
      # Walk left-to-right with short-circuit semantics.
      var childTruths = newSeq[TriBool](node.children.len)
      var anyKnown = false
      for i, child in node.children:
        childTruths[i] = evalTreeTruthiness(child, line, values)
        if childTruths[i] != tbUnknown:
          anyKnown = true

      if not anyKnown:
        # No runtime evidence for which sub-term failed: highlight the whole
        # condition span red rather than guessing an individual operand.
        if node.endIdx > node.startIdx:
          outSpans.add(ConditionHighlightSpan(
            startCol: node.startIdx + 1,
            endCol: node.endIdx + 1,
            kind: chkFalse,
          ))
        return

      var shortCircuited = false
      for i, child in node.children:
        if shortCircuited:
          emitLeafSpans(child, chkSkipped, outSpans)
          continue
        let t = childTruths[i]
        if t == tbTrue:
          emitNodeSpans(child, line, tbTrue, values, outSpans)
        elif t == tbFalse:
          emitNodeSpans(child, line, tbFalse, values, outSpans)
          shortCircuited = true
        else:
          # Unknown operand in a false AND: if all earlier were true and this
          # is the last operand (or all later are true), this operand MUST be
          # the one that evaluated false!
          var laterAllTrue = true
          for j in i + 1 ..< node.children.len:
            if childTruths[j] != tbTrue:
              laterAllTrue = false
              break
          if i == node.children.high or laterAllTrue:
            emitNodeSpans(child, line, tbFalse, values, outSpans)
            shortCircuited = true
          else:
            emitLeafSpans(child, chkFalse, outSpans)
            shortCircuited = true
      return

    # Unknown overall outcome: evaluate left-to-right best effort.
    var stopped = false
    for child in node.children:
      if stopped:
        emitLeafSpans(child, chkSkipped, outSpans)
      else:
        let t = evalTreeTruthiness(child, line, values)
        emitNodeSpans(child, line, t, values, outSpans)
        if t == tbFalse:
          stopped = true

  of cnkOr:
    if expectedOutcome == tbFalse:
      # Every operand of an OR that evaluated false MUST have evaluated false.
      for child in node.children:
        emitNodeSpans(child, line, tbFalse, values, outSpans)
      return

    if expectedOutcome == tbTrue:
      # Walk left-to-right with short-circuit semantics.
      var childTruths = newSeq[TriBool](node.children.len)
      var anyKnown = false
      for i, child in node.children:
        childTruths[i] = evalTreeTruthiness(child, line, values)
        if childTruths[i] != tbUnknown:
          anyKnown = true

      if not anyKnown:
        if node.endIdx > node.startIdx:
          outSpans.add(ConditionHighlightSpan(
            startCol: node.startIdx + 1,
            endCol: node.endIdx + 1,
            kind: chkTrue,
          ))
        return

      var shortCircuited = false
      for i, child in node.children:
        if shortCircuited:
          emitLeafSpans(child, chkSkipped, outSpans)
          continue
        let t = childTruths[i]
        if t == tbFalse:
          emitNodeSpans(child, line, tbFalse, values, outSpans)
        elif t == tbTrue:
          emitNodeSpans(child, line, tbTrue, values, outSpans)
          shortCircuited = true
        else:
          var laterAllFalse = true
          for j in i + 1 ..< node.children.len:
            if childTruths[j] != tbFalse:
              laterAllFalse = false
              break
          if i == node.children.high or laterAllFalse:
            emitNodeSpans(child, line, tbTrue, values, outSpans)
            shortCircuited = true
          else:
            emitLeafSpans(child, chkTrue, outSpans)
            shortCircuited = true
      return

    var stopped = false
    for child in node.children:
      if stopped:
        emitLeafSpans(child, chkSkipped, outSpans)
      else:
        let t = evalTreeTruthiness(child, line, values)
        emitNodeSpans(child, line, t, values, outSpans)
        if t == tbTrue:
          stopped = true

proc computeConditionHighlights*(
    lineText: string;
    branchTaken: bool;
    varValues: Table[string, string] = initTable[string, string]()):
    seq[ConditionHighlightSpan] =
  ## Compute exact 1-based inline condition highlight spans for a branch line.
  ##
  ## * Plain `else` lines return `@[]` (no red/green highlight).
  ## * Single `if cond {` returns one span strictly covering `cond`.
  ## * Compound `if a && b {` / `if a || b {` / `if a and b:` / `if a or b:`
  ##   returns one span per sub-condition with independent true/false/skipped
  ##   classification based on short-circuit evaluation and `varValues`.
  result = @[]
  let extracted = extractConditionRange(lineText)
  if not extracted.found:
    return
  let tree = parseCondTree(lineText, extracted.startIdx, extracted.endIdx)
  let expected = if branchTaken: tbTrue else: tbFalse
  emitNodeSpans(tree, lineText, expected, varValues, result)

proc computeBooleanExprHighlights*(
    lineText: string;
    varValues: Table[string, string] = initTable[string, string]();
    explicitOutcome: int = 0): seq[ConditionHighlightSpan] =
  ## Compute exact 1-based inline condition highlight spans for an executed
  ## standalone boolean comparison or compound boolean expression line (such as
  ## an implicit/explicit return expression `(vault_u64 - total_debit) >= min_reserve`).
  ##
  ## * Returns `@[]` for `if` / `else` / `while` headers (handled by
  ##   `computeConditionHighlights`), declarations, assignments, assertions,
  ##   and bare literals like `false`.
  ## * `explicitOutcome`: `> 0` for known true, `< 0` for known false, `0` to
  ##   evaluate from `varValues`. Returns `@[]` when the outcome is unknown.
  result = @[]
  if extractConditionRange(lineText).found:
    return
  let codeEnd = stripLineCommentEnd(lineText)
  var (s, e) = trimSpan(lineText, 0, codeEnd)
  if s >= e:
    return
  # Skip plain `else` / declarations / statements that are not standalone boolean expressions.
  for kw in ["else", "let", "var", "const", "mut", "fn", "pub", "for", "assert", "match", "switch", "case", "def", "proc", "func"]:
    if matchKeywordAt(lineText, s, e, kw):
      return
  if matchKeywordAt(lineText, s, e, "return"):
    s += 6
    (s, e) = trimSpan(lineText, s, e)
  while e > s and lineText[e - 1] in {';', ' ', '\t'}:
    dec e
  if s >= e:
    return
  let exprSlice = lineText[s ..< e]
  # Reject assignment lines (single `=` not part of `==`, `!=`, `>=`, `<=`).
  var hasAssign = false
  var depth = 0
  var inSingle = false
  var inDouble = false
  for i in 0 ..< exprSlice.len:
    let c = exprSlice[i]
    if c == '"' and not inSingle: inDouble = not inDouble
    elif c == '\'' and not inDouble: inSingle = not inSingle
    elif not inSingle and not inDouble:
      if c in {'(', '[', '{'}: inc depth
      elif c in {')', ']', '}'} and depth > 0: dec depth
      elif depth == 0 and c == '=':
        let prev = if i > 0: exprSlice[i - 1] else: '\0'
        let next = if i + 1 < exprSlice.len: exprSlice[i + 1] else: '\0'
        if prev notin {'=', '!', '>', '<', '+', '-', '*', '/', '%'} and next != '=':
          hasAssign = true
          break
  if hasAssign:
    return
  let tree = parseCondTree(lineText, s, e)
  let isCompound = tree.kind != cnkAtom
  let hasCmp = findTopLevelComparison(exprSlice).found
  if not isCompound and not hasCmp:
    return
  let expected =
    if explicitOutcome > 0: tbTrue
    elif explicitOutcome < 0: tbFalse
    else: evalTreeTruthiness(tree, lineText, varValues)
  if expected == tbUnknown:
    return
  emitNodeSpans(tree, lineText, expected, varValues, result)
