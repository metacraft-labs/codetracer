## stale_guard_scan.nim
##
## A source scan for hand-written stale guards, for the gate
## `test_no_legacy_apis`. Test support, not product code.
##
## A stale guard is the check an answer makes before it is applied: "is my
## request still the latest one?". IsoNim's async values make it, so product
## code should not. It has one shape under any name:
##
##   inc vm.requestSerial                 # a number counted up per request
##   let serial = vm.requestSerial        # taken when the request is sent
##   ... proc(answer) =                   # compared when the answer comes
##     if serial != vm.requestSerial: return
##
## So the scan looks for the shape and not for a name: a COUNTER compared
## (`==`, `!=`) with a value FROM AN EARLIER CALL.
##
##  * A counter is a field (`vm.x`, `vm.x.val`), a table held in one
##    (`store.requests[path]`) or a module's own `var` that the same file
##    counts up by one (`inc x`, `x += 1`, `x = x + 1`, `let n = x + 1` with
##    `x = n`) and never lowers or sets to anything but 0. A cursor, a score
##    or a selection is set too, so it is none. Handing the number on under
##    its own name (`request.serial = vm.serial`, or by way of `let n =
##    vm.serial` in the same routine) to a field the file does not count
##    sets no counter. Fields are told apart as they are written: `vm.x` and
##    `self.x` are two.
##  * A value from an earlier call is a parameter of the routine the
##    comparison is in, or a name declared in a routine around it. A value
##    the same routine took itself is a synchronous "did it move?" check.
##    A dotted value counts when it reads a field of the counter's own name
##    (`reply.generation == self.generation`).
##
## Only the file that counts is read against its counter, so a field that
## happens to have the same name elsewhere is no finding.
##
## What it does not see:
##
##  * a counter compared in another file than the one that counts it, or
##    with `<` or `>`;
##  * a copy of the counter (`if id != pending.id`, where `pending.id` was
##    taken from it), or a number the answer carries under another name than
##    the counter's;
##  * a number that is unpacked from the answer into a local first, and one
##    captured by a `do` block;
##  * a counter whose number is handed on through a parameter (`r.serial =
##    serial`), which looks like a counter being set;
##  * a counter that is a local of a routine around the answer;
##  * a guard that compares the QUESTION instead of a number (`if
##    vm.query.val == query`), which has the shape of any other comparison.
##
## `hasCode` lets a gate hold a list of such guards, known from reading,
## against the source.
##
## The source is read as tokens, so comments and strings do not count and a
## statement may run over several lines.

import std/[sets, strutils]

type
  TokenKind = enum tkIdent, tkNumber, tkLiteral, tkSign, tkEnd

  Token = object
    kind: TokenKind
    text: string
    line, col: int ## 1-based line, 0-based column
    first: bool    ## the first token on its line

  Routine = object
    ## A routine with a body; the numbers are indexes of tokens.
    start, bodyStart, bodyEnd: int
    params: HashSet[string]

  Declared = tuple[name: string; at: int]
    ## A name a `let`, `var`, `const` or `for` declares, and its token.

  Assignment = tuple[target: seq[string]; value: string]
    ## `value` is the name or the dotted path assigned, "" for anything else.

  StaleGuard* = object
    ## A counter compared with a value from an earlier call.
    line*: int     ## 1-based line of the comparison
    name*: string  ## the counter: the field's (or the variable's) name

const
  OperatorChars = {'=', '+', '-', '*', '/', '<', '>', '@', '$', '~', '&',
                   '%', '|', '!', '?', '^', '.', ':', '\\'}
  RoutineWords = ["proc", "func", "method", "iterator", "template", "macro",
                  "converter"]
  Arithmetic = ["+", "-", "*", "/", "&"]

proc startsAt(text: string; part: string; at: int): bool =
  text.continuesWith(part, at)

proc tokensOf(text: string): seq[Token] =
  ## The tokens of `text`, without comments, and one `tkEnd` at the end.
  let n = text.len
  var i = 0
  var line = 1
  var lineStart = 0
  var first = true
  while i < n:
    let c = text[i]
    if c == '\n':
      inc i
      inc line
      lineStart = i
      first = true
      continue
    if c in {' ', '\t', '\r'}:
      inc i
      continue
    if c == '#':
      if text.startsAt("#[", i) or text.startsAt("##[", i):
        var depth = 0
        while i < n:
          if text.startsAt("#[", i):
            inc depth
            i += 2
          elif text.startsAt("]#", i):
            dec depth
            i += 2
            if depth == 0: break
          else:
            if text[i] == '\n':
              inc line
              lineStart = i + 1
            inc i
      else:
        while i < n and text[i] != '\n': inc i
      continue
    var token = Token(kind: tkSign, line: line, col: i - lineStart,
                      first: first)
    first = false
    if text.startsAt("\"\"\"", i):
      i += 3
      # A fourth quote in a row belongs to the text, not to its end.
      while i < n and not (text.startsAt("\"\"\"", i) and
                           not text.startsAt("\"\"\"\"", i)):
        if text[i] == '\n':
          inc line
          lineStart = i + 1
        inc i
      i += 3
      token.kind = tkLiteral
    elif c == '"':
      # `r"..."`, `cstring"..."`: a backslash is text, a doubled quote is one.
      let raw = i > 0 and text[i - 1] in IdentChars
      inc i
      while i < n and text[i] != '\n':
        if text[i] == '\\' and not raw:
          i += 2
          continue
        if text[i] == '"':
          if raw and i + 1 < n and text[i + 1] == '"':
            i += 2
            continue
          break
        inc i
      if i < n and text[i] == '"': inc i
      token.kind = tkLiteral
    elif c == '\'' and i > 0 and text[i - 1] in IdentChars:
      # A number's type suffix (`1'u64`).
      token.text = "'"
      inc i
    elif c == '\'':
      var j = i + 1
      j += (if j < n and text[j] == '\\': 2 else: 1)
      while j < n and text[j] notin {'\'', '\n'}: inc j
      i = if j < n and text[j] == '\'': j + 1 else: i + 1
      token.kind = tkLiteral
    elif c == '`':
      var j = text.find('`', i + 1)
      if j < 0: j = n
      token.kind = tkIdent
      token.text = text[i + 1 ..< j]
      i = j + 1
    elif c in IdentChars:
      var j = i
      while j < n and text[j] in IdentChars: inc j
      token.kind = if c in Digits: tkNumber else: tkIdent
      token.text = text[i ..< j]
      i = j
    elif c in OperatorChars:
      var j = i
      while j < n and text[j] in OperatorChars: inc j
      token.text = text[i ..< j]
      i = j
    else:
      token.text = $c
      inc i
    result.add token
  # Two, so that looking one token past the end is always in range.
  for _ in 0 .. 1:
    result.add Token(kind: tkEnd, line: line, col: 0, first: true)

proc at(tokens: seq[Token]; i: int): Token =
  ## Token `i`, or the end when `i` is past it.
  if i < tokens.len: tokens[i] else: tokens[^1]

proc isSign(t: Token; s: string): bool =
  t.kind == tkSign and t.text == s

proc isSignIn(t: Token; signs: openArray[string]): bool =
  t.kind == tkSign and t.text in signs

proc closing(tokens: seq[Token]; open: int): int =
  ## The index of the bracket that closes the one at `open`, or the end's.
  result = open
  var depth = 0
  while tokens.at(result).kind != tkEnd:
    let t = tokens[result]
    if t.isSignIn(["(", "[", "{"]): inc depth
    elif t.isSignIn([")", "]", "}"]):
      dec depth
      if depth == 0: return
    inc result

proc pathAt(tokens: seq[Token]; start: int): tuple[names: seq[string];
                                                   next: int] =
  ## The dotted path that starts at the identifier `start`, and the index
  ## after it. An entry of a table reads as the table (`t[k]`,
  ## `t.getOrDefault(k)`), and what a signal or an option holds as the signal
  ## or the option (`s.val`, `o.get`).
  result.names = @[tokens[start].text]
  var i = start + 1
  while true:
    let t = tokens.at(i)
    if t.isSign(".") and tokens.at(i + 1).kind == tkIdent:
      if tokens[i + 1].text == "getOrDefault" and tokens.at(i + 2).isSign("("):
        i = tokens.closing(i + 2) + 1
      else:
        result.names.add tokens[i + 1].text
        i += 2
    elif t.isSign("[") and not t.first:
      i = tokens.closing(i) + 1
    else:
      break
  while result.names.len > 1 and result.names[^1] in ["val", "get"]:
    result.names.setLen(result.names.len - 1)
  result.next = i

proc addNames(tokens: seq[Token]; start: int; declared: var seq[Declared]) =
  ## The names declared from `start` on: `a`, `a, b` or `(a, b)`.
  var i = start
  while true:
    let t = tokens.at(i)
    if t.kind == tkIdent:
      # `for a, b in xs`: the names end where one follows another.
      if i > start and tokens[i - 1].kind == tkIdent: break
      declared.add (t.text, i)
    elif not t.isSignIn(["(", ",", "*"]): break
    inc i

proc declarationsOf(tokens: seq[Token]): tuple[all: seq[Declared];
                                               moduleVars: HashSet[string]] =
  ## Every name the file declares with `let`, `var`, `const` or `for`, and
  ## those of its module-level `var`s.
  for i, t in tokens:
    if t.kind != tkIdent or t.text notin ["let", "var", "const", "for"]:
      continue
    let before = result.all.len
    let next = tokens.at(i + 1)
    if next.first and next.col > t.col and t.text != "for":
      # A section: one declaration per line at the first one's column.
      var j = i + 1
      while tokens.at(j).kind != tkEnd and
            not (tokens[j].first and tokens[j].col < next.col):
        if tokens[j].first and tokens[j].col == next.col:
          tokens.addNames(j, result.all)
        inc j
    else:
      tokens.addNames(i + 1, result.all)
    if t.text == "var" and t.first and t.col == 0:
      for k in before ..< result.all.len:
        result.moduleVars.incl result.all[k].name

proc paramsOf(tokens: seq[Token]; open, close: int): HashSet[string] =
  ## The parameter names in the brackets `open` .. `close`.
  var depth = 0
  var run: seq[string]
  for i in open ..< close:
    let t = tokens[i]
    if t.isSignIn(["(", "[", "{"]):
      inc depth
      run.setLen(0)
    elif t.isSignIn([")", "]", "}"]):
      dec depth
    elif depth == 1:
      if t.kind == tkIdent:
        run.add t.text
      elif t.isSignIn([":", "="]):
        for name in run: result.incl name
        run.setLen(0)
      elif not t.isSign(","):
        run.setLen(0)

proc routinesOf(tokens: seq[Token]): seq[Routine] =
  ## Every routine and lambda with a body. The body ends at the first line
  ## that is indented no deeper than the line the routine starts on.
  var indent = 0
  for i, t in tokens:
    if t.kind == tkEnd: break
    if t.first: indent = t.col
    if t.kind != tkIdent or t.text notin RoutineWords: continue
    var j = i + 1
    if tokens.at(j).kind == tkIdent: inc j
    if tokens.at(j).isSign("*"): inc j
    if tokens.at(j).isSign("["): j = tokens.closing(j) + 1
    var routine = Routine(start: i)
    if tokens.at(j).isSign("("):
      let close = tokens.closing(j)
      routine.params = tokens.paramsOf(j, close)
      j = close + 1
    # A `=` after the type and the pragmas opens the body; a routine type
    # (a field, a parameter) has none.
    var hasBody = false
    while tokens.at(j).kind != tkEnd:
      let u = tokens[j]
      if u.first and u.col <= indent: break
      if u.isSign("="):
        hasBody = true
        break
      if u.isSignIn([",", ";", ")", "]", "}"]): break
      if u.isSignIn(["(", "[", "{"]): j = tokens.closing(j)
      inc j
    if not hasBody: continue
    routine.bodyStart = j + 1
    var e = j + 1
    while tokens.at(e).kind != tkEnd and
          not (tokens[e].first and tokens[e].col <= indent):
      inc e
    routine.bodyEnd = e
    result.add routine

proc countersOf(tokens: seq[Token]; declared: seq[Declared];
                moduleVars: HashSet[string]): HashSet[string] =
  ## The fields and module variables the file only ever counts up.
  proc holds(path: seq[string]): bool =
    # A field, or a variable of the module: what outlives one call.
    path.len > 1 or path[0] in moduleVars
  var steps: seq[tuple[name: string; counter: seq[string]]] # `n = x + 1`
  var taken: seq[tuple[name, counter: string]]
    # `let n = vm.x`, since the last routine began
  var countedPaths: HashSet[string] # as written: `vm.x`
  var assigned: seq[Assignment]
  proc noteCounter(names, paths: var HashSet[string]; path: seq[string]) =
    names.incl path[^1]
    paths.incl path.join(".")
  var declarations: HashSet[int]
  for d in declared: declarations.incl d.at
  for i, t in tokens:
    if t.kind != tkIdent: continue
    if i > 0 and tokens[i - 1].isSign("."): continue
    if t.text in RoutineWords: taken.setLen(0)
    if t.text in ["inc", "dec"]:
      let arg = if tokens.at(i + 1).isSign("("): i + 2 else: i + 1
      if tokens.at(arg).kind == tkIdent:
        let path = tokens.pathAt(arg).names
        if t.text == "dec": assigned.add (path, "")
        elif holds(path): result.noteCounter(countedPaths, path)
        continue
    let (path, next) = tokens.pathAt(i)
    let sign = tokens.at(next)
    let value = tokens.at(next + 1)
    if path.len > 2 and path[^1] == "inc":
      result.noteCounter(countedPaths, path[0 ..< ^1])
    elif path.len > 2 and path[^1] == "dec":
      assigned.add (path[0 ..< ^1], "")
    elif sign.isSign("+=") and value.text == "1":
      if holds(path): result.noteCounter(countedPaths, path)
    elif sign.isSign("-="):
      assigned.add (path, "")
    elif sign.isSign("="):
      if value.kind == tkNumber and value.text == "0": continue
      # `call(serial = n)` names a parameter; it sets no variable.
      if path.len == 1 and i > 0 and tokens[i - 1].isSignIn(["(", ","]):
        continue
      if value.kind == tkIdent:
        let (source, after) = tokens.pathAt(next + 1)
        let follows = tokens.at(after)
        if follows.isSign("+") and tokens.at(after + 1).text == "1":
          if source == path:
            if holds(path): result.noteCounter(countedPaths, path)
            continue
          if path.len == 1:
            steps.add (path[0], source)
            continue
        if follows.first or follows.isSignIn([";", ")"]):
          if i in declarations: taken.add (path[0], source[^1])
          else:
            var value = source.join(".")
            for n in taken:
              if n.name == value: value = "." & n.counter
            assigned.add (path, value)
          continue
      # What a declaration starts from is no change of the variable.
      if i notin declarations: assigned.add (path, "")
  # `let n = x + 1` and `x = n`, in two statements.
  for step in steps:
    if not holds(step.counter): continue
    for a in assigned:
      if a.target == step.counter and a.value == step.name:
        result.noteCounter(countedPaths, step.counter)
  proc handsOn(a: Assignment): bool =
    # `request.x = vm.x`, or by way of `let n = vm.x` or a module's `x`: the
    # number under its own name, in a field that nothing here counts.
    if a.target.len < 2 or a.target.join(".") in countedPaths: return false
    let name = a.target[^1]
    if a.value.endsWith("." & name): return true
    a.value == name and name in moduleVars
  # Set to something else or lowered: a value, not a counter.
  for a in assigned:
    if not holds(a.target) or a.target[^1] notin result or
       handsOn(a): continue
    var isStep = false
    for step in steps:
      if step.name == a.value and step.counter[^1] == a.target[^1]:
        isStep = true
    if not isStep: result.excl a.target[^1]

proc hasCode*(text, code: string): bool =
  ## Whether the source `text` contains `code`, token for token: layout and
  ## comments make no difference, and comments and strings do not count.
  let tokens = tokensOf(text)
  var wanted = tokensOf(code)
  while wanted.len > 0 and wanted[^1].kind == tkEnd: wanted.setLen(wanted.high)
  if wanted.len == 0: return false
  for i in 0 .. tokens.len - wanted.len:
    var same = true
    for k, w in wanted:
      if tokens[i + k].kind != w.kind or tokens[i + k].text != w.text:
        same = false
        break
    if same: return true
  false

proc staleGuards*(text: string): seq[StaleGuard] =
  ## Every stale guard in `text`, the source of one module (see the module
  ## documentation), in order.
  let tokens = tokensOf(text)
  let (declared, moduleVars) = declarationsOf(tokens)
  let routines = routinesOf(tokens)
  let counters = countersOf(tokens, declared, moduleVars)

  proc declaredIn(name: string; a, b: int): bool =
    for d in declared:
      if d.name == name and d.at >= a and d.at < b: return true
    false

  proc isFromEarlierCall(name: string; at: int): bool =
    var inner = -1
    for k, r in routines:
      if r.bodyStart <= at and at < r.bodyEnd and
         (inner < 0 or r.bodyStart > routines[inner].bodyStart):
        inner = k
    if inner < 0: return false
    if name in routines[inner].params: return true
    if declaredIn(name, routines[inner].bodyStart, at): return false
    for k, r in routines:
      if k != inner and r.bodyStart <= at and at < r.bodyEnd and
         (name in r.params or
          declaredIn(name, r.bodyStart, routines[inner].start)):
        return true
    false

  for i, t in tokens:
    if t.kind != tkIdent: continue
    if i > 0 and (tokens[i - 1].isSign(".") or
                  tokens[i - 1].isSignIn(Arithmetic)): continue
    let (left, next) = tokens.pathAt(i)
    if not tokens.at(next).isSignIn(["==", "!="]) or
       tokens.at(next + 1).kind != tkIdent: continue
    let (right, after) = tokens.pathAt(next + 1)
    let follows = tokens.at(after)
    # An operand of a sum, or a call.
    if follows.isSignIn(Arithmetic) or
       (follows.isSign("(") and not follows.first): continue
    for (held, other) in [(left, right), (right, left)]:
      if held.len < 2 and held[0] notin moduleVars: continue
      if held[^1] notin counters: continue
      if other[0] in ["nil", "true", "false"]: continue
      if other.len > 1 and other[^1] != held[^1]: continue
      if isFromEarlierCall(other[0], i):
        result.add StaleGuard(line: t.line, name: held[^1])
        break
