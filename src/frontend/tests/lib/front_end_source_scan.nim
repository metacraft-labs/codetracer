## The front end's Nim source, read the way the compiler reads it, for the
## suites in `src/frontend/tests/` that check what the shipped modules say.
##
## `scanNim` separates a module into its code and its string literals with
## every comment taken out, so a sentence ABOUT a message or a command line
## (in a comment) is not mistaken for one. On top of it:
##
## * `messageWords` tells a literal shaped like an IPC message name
##   (`upload-trace-file`, `CODETRACER::upload-trace-file-received`) from the
##   front end's other literals;
## * `ctVectors` reads the argument vectors the front end writes for
##   `codetracerExe`, the `ct` it runs;
## * `scanFrontend` does both over every module under `src/frontend/` that
##   ships.
##
## Its users are `desktop_online_recording_delete_test.nim`, whose first suite
## checks this module on text whose answer is known, and
## `desktop_ct_commands_exist_test.nim`, which checks the vector shape and the
## reader it adds.
##
## It reads text. A message name or an argument vector built at run time is
## not a literal and is not seen.

import std/[algorithm, os, sequtils, strutils]

type
  Literal* = object
    value*: string ## the literal's text, with its simple escapes resolved
    line*: int     ## the 1-based line of its opening quote

  Scanned* = object
    code*: string            ## the source, with every comment blanked out
    literals*: seq[Literal]  ## every string literal outside a comment

  Vector* = object
    words*: seq[string] ## the literals the vector starts with, in order
    line*: int          ## the line `codetracerExe` is written on

  Finding* = object
    path*: string        ## repo-relative
    line*: int
    words*: seq[string]  ## a message name's words, or a `ct` vector's

proc unescaped(c: char): char =
  ## The character a backslash escape stands for, for the escapes a message
  ## name or a command word could carry; any other escaped character stands
  ## for itself.
  case c
  of 'n': '\n'
  of 't': '\t'
  of 'r': '\r'
  else: c

proc readLiteral*(source: string; at: int): tuple[value: string, next: int] =
  ## Read the string literal whose opening quote is at `at`: its text, and
  ## the index just past its closing quote.
  ##
  ## A quote that follows an identifier character opens a raw string: `r"…"`
  ## and the generalized raw string literals `cstring"…"` and `fmt"…"`,
  ## where a backslash is a backslash and `""` is a quote. A `"""` opens a
  ## triple-quoted string, also raw, which ends at the last three quotes of
  ## the first run of three or more. A string still open at the end of its
  ## line ends there.
  ## https://nim-lang.org/docs/manual.html#lexical-analysis-string-literals
  let n = source.len
  if at + 2 < n and source[at + 1] == '"' and source[at + 2] == '"':
    var j = at + 3
    while j < n:
      if source[j] == '"' and j + 2 < n and source[j + 1] == '"' and
          source[j + 2] == '"':
        var k = j
        while k < n and source[k] == '"':
          inc k
        result.value.add repeat('"', k - j - 3)
        result.next = k
        return
      result.value.add source[j]
      inc j
    result.next = n
    return
  let raw = at > 0 and source[at - 1] in IdentChars
  var j = at + 1
  while j < n and source[j] != '\n':
    let c = source[j]
    if raw:
      if c == '"':
        if j + 1 < n and source[j + 1] == '"':
          result.value.add '"'
          j += 2
          continue
        result.next = j + 1
        return
    else:
      if c == '\\' and j + 1 < n:
        result.value.add unescaped(source[j + 1])
        j += 2
        continue
      if c == '"':
        result.next = j + 1
        return
    result.value.add c
    inc j
  result.next = j

proc charLiteralEnd(source: string; at: int): int =
  ## The index just past the character literal whose `'` is at `at`, or -1
  ## when that `'` opens none: after an identifier character it is a numeric
  ## literal's type suffix (`1'u8`).
  let n = source.len
  result = -1
  if at > 0 and source[at - 1] in IdentChars:
    return
  var j = at + 1
  if j < n and source[j] == '\\':
    j += 2
    while j < n and source[j] notin {'\'', '\n'}:
      inc j
  else:
    inc j
  if j < n and source[j] == '\'':
    result = j + 1

proc scanNim*(source: string): Scanned =
  ## Separate Nim source into its code and its string literals.
  ##
  ## Removed: `#` and `##` line comments, and `#[ … ]#` / `##[ … ]##` block
  ## comments, which nest. Kept intact in `code`: string literals and
  ## character literals, so a `#` inside `"#id"` or `'#'` opens no comment
  ## and a `'"'` opens no string. Every newline survives, so the line numbers
  ## of `code` are the source's.
  ## https://nim-lang.org/docs/manual.html#lexical-analysis-comments
  let n = source.len
  var i = 0
  var line = 1
  result.code = newStringOfCap(n)
  while i < n:
    let c = source[i]
    if c == '#':
      let opensBlock = (i + 1 < n and source[i + 1] == '[') or
        (i + 2 < n and source[i + 1] == '#' and source[i + 2] == '[')
      if opensBlock:
        var depth = 0
        while i < n:
          if source[i] == '#' and i + 1 < n and source[i + 1] == '[':
            inc depth
            i += 2
          elif source[i] == ']' and i + 1 < n and source[i + 1] == '#':
            dec depth
            i += 2
            if depth == 0:
              while i < n and source[i] == '#':
                inc i
              break
          else:
            if source[i] == '\n':
              result.code.add '\n'
              inc line
            inc i
      else:
        while i < n and source[i] != '\n':
          inc i
      continue
    var next = i + 1
    if c == '"':
      let literal = readLiteral(source, i)
      result.literals.add Literal(value: literal.value, line: line)
      next = literal.next
    elif c == '\'' and charLiteralEnd(source, i) > 0:
      next = charLiteralEnd(source, i)
    for p in i ..< next:
      result.code.add source[p]
      if source[p] == '\n':
        inc line
    i = next

proc lineOf*(code: string; at: int): int =
  ## The 1-based line of the character at `at`.
  result = 1
  for p in 0 ..< at:
    if code[p] == '\n':
      inc result

proc vectorWords(code: string; j: var int): seq[string] =
  ## The elements of the argument vector `j` is inside, from `j` on, that are
  ## string literals standing alone, up to the first element that is not one
  ## (`cstring"--id=" & id`, `txHash`) or the vector's end. `j` is left after
  ## what was read.
  let n = code.len
  while j < n:
    while j < n and code[j] in Whitespace:
      inc j
    var k = j
    while k < n and code[k] in IdentChars:
      inc k
    if k >= n or code[k] != '"':
      break
    let literal = readLiteral(code, k)
    j = literal.next
    while j < n and code[j] in Whitespace:
      inc j
    if j >= n or code[j] notin {',', ']'}:
      break
    result.add literal.value
    if code[j] == ']':
      break
    inc j

proc ctVectors*(code: string): seq[Vector] =
  ## Every argument vector the code writes for `codetracerExe`, as the string
  ## literals it starts with. Two shapes are read:
  ##
  ## * `@[…]` as the argument after `codetracerExe`:
  ##   `readProcessOutput(codetracerExe.cstring, @[cstring"upload", …])`,
  ##   `startProcess(codetracerExe, @[cstring"record"].concat(args), …)`;
  ## * `codetracerExe` as the first element of a vector, which is how another
  ##   program is handed `ct`'s command line:
  ##   `@[codetracerExe.cstring, cstring"install", …]` for `pkexec`.
  ##
  ## Collection stops at the first element that is not a literal on its own,
  ## so `words[0]` is the `ct` command whenever the vector names one.
  const Exe = "codetracerExe"
  let n = code.len
  var at = code.find(Exe)
  while at >= 0:
    let after = at + Exe.len
    let standsAlone = (at == 0 or code[at - 1] notin IdentChars) and
      (after >= n or code[after] notin IdentChars)
    if standsAlone:
      var j = after
      template skipSpace() =
        while j < n and code[j] in Whitespace:
          inc j
      skipSpace()
      if code.continuesWith(".cstring", j):
        j += ".cstring".len
      skipSpace()
      var before = at - 1
      while before >= 0 and code[before] in Whitespace:
        dec before
      let firstElement = before >= 1 and code[before] == '[' and
        code[before - 1] == '@'
      if firstElement:
        if j < n and code[j] == ',':
          inc j
          result.add Vector(words: vectorWords(code, j),
                            line: lineOf(code, at))
      else:
        while j < n and code[j] == ')':
          inc j
          skipSpace()
        if j < n and code[j] == ',':
          inc j
          skipSpace()
          if code.continuesWith("@[", j):
            j += 2
            result.add Vector(words: vectorWords(code, j),
                              line: lineOf(code, at))
    at = code.find(Exe, after)

proc messageWords*(literal: string): seq[string] =
  ## The words of a literal shaped like an IPC message name
  ## (`upload-trace-file`, `CODETRACER::upload-trace-file-received`), or
  ## none for any other literal.
  var name = literal
  name.removePrefix("CODETRACER::")
  if '-' notin name or name.anyIt(it notin {'a' .. 'z', '0' .. '9', '-'}):
    return
  let words = name.split('-')
  if words.allIt(it.len > 0):
    result = words

# ---------------------------------------------------------------------------
# The front end's own modules.
# ---------------------------------------------------------------------------

proc repoRootPath*(): string =
  ## This file is `<root>/src/frontend/tests/lib/front_end_source_scan.nim`.
  currentSourcePath().parentDir.parentDir.parentDir.parentDir.parentDir

const TestDirectories = ["tests", "test", "test_support", "testing", "fixtures"]

proc frontendModules*(root: string): seq[string] =
  ## Every `.nim` module under `src/frontend/` that ships, repo-relative and
  ## sorted. Test suites, their support code and their fixtures are left
  ## out, since a test may name an old message or command in order to say it
  ## is gone. A name is not enough to tell: `ui/test_results.nim` ships.
  let frontend = root / "src" / "frontend"
  for path in walkDirRec(frontend, relative = true):
    if not path.endsWith(".nim"):
      continue
    let parts = path.split(DirSep)
    if parts[0 ..< ^1].anyIt(it in TestDirectories):
      continue
    if parts[^1].endsWith("_test.nim") or parts[^1].endsWith("_test_plan.nim"):
      continue
    result.add "src/frontend/" & parts.join("/")
  result.sort()

proc where*(f: Finding): string =
  f.path & ":" & $f.line

proc scanFrontend*(root: string): tuple[modules: seq[string],
                                        messages: seq[Finding],
                                        vectors: seq[Finding]] =
  ## Every message-name literal and every `ct` argument vector in the front
  ## end's modules.
  result.modules = frontendModules(root)
  for path in result.modules:
    let scanned = scanNim(readFile(root / path))
    for literal in scanned.literals:
      let words = messageWords(literal.value)
      if words.len > 0:
        result.messages.add Finding(path: path, line: literal.line,
                                    words: words)
    for vector in ctVectors(scanned.code):
      result.vectors.add Finding(path: path, line: vector.line,
                                 words: vector.words)
