## The desktop app offers no way to delete an uploaded recording.
##
## LANE: `frontend-native-units` (found by `ci/lib/test-lane-files.sh`'s
## discovery over `src/frontend/tests/*_test.nim`; no list names it).
##
## Compile and run:
##   nim c -r src/frontend/tests/desktop_online_recording_delete_test.nim
##
## ## Why
##
## An uploaded recording is deleted through the sharing service's delete
## route, and that route does not accept the token the desktop app holds. A
## recording is therefore deleted from the web app, by a person signed in
## there who is allowed to delete it. The desktop app has no part in it, and
## any delete action it offers can only fail.
##
## That is what the one it had did. The renderer's `delete-online-trace-file`
## message reached `onDeleteOnlineTraceFile` in the main process
## (`index/online_sharing.nim`), and that handler ran
## `ct cmdDelete --id=… --control-id=…`. `cmdDelete` had been commented out of
## `StartupCommand` (`src/ct/codetracerconf.nim`), so `ct` refused the command
## line, and every delete was answered as a failure, whoever asked and
## whatever their rights. The welcome screen's button that sent the message
## had already gone with the Karax welcome screen, which left a message, two
## handlers and a spawn that nothing could make succeed.
##
## ## What it reads
##
## Source text with the comments taken out, so that a sentence ABOUT the old
## action, such as the paragraph above, is not mistaken for the action:
##
## * every string literal shaped like an IPC message name in the front end's
##   own modules: the main process's (`src/frontend/index/`) and the
##   renderer's (`ui_js.nim`, `renderer.nim`, …). None may name the deletion
##   of something uploaded, online or shared;
## * every argument vector a module writes for `codetracerExe`. None may start
##   a `ct` command that deletes an uploaded recording: the removed
##   `cmdDelete`, a `delete`, or an `artifact delete`.
##
## Each half must also find the desktop's real sharing wiring: the
## `upload-trace-file` message and its answer, and the `ct upload` and
## `ct download` command lines. A scan that cannot see those could not see a
## delete action either, and would pass over nothing.
##
## ## What it cannot see
##
## It reads text. A message name built at run time, or an argument vector
## assembled from variables (`install.nim`'s `args`, `shell_sessions.nim`'s),
## is not a literal and is not checked. It matches the word `delete` only, as
## this code base names the action; a synonym would pass it.

import std/[algorithm, os, sequtils, strutils, unittest]
import ../../common/assertion_tally

var countedAssertions = 0
const ExpectedAssertions = 22

template ck(condition: untyped) =
  inc countedAssertions
  check condition

# ---------------------------------------------------------------------------
# A Nim source scanner: comments out, string literals and code in.
# ---------------------------------------------------------------------------

type
  Literal = object
    value: string ## the literal's text, with its simple escapes resolved
    line: int     ## the 1-based line of its opening quote

  Scanned = object
    code: string            ## the source, with every comment blanked out
    literals: seq[Literal]  ## every string literal outside a comment

  Vector = object
    words: seq[string] ## the literals the vector starts with, in order
    line: int          ## the line `codetracerExe` is written on

proc unescaped(c: char): char =
  ## The character a backslash escape stands for, for the escapes a message
  ## name or a command word could carry; any other escaped character stands
  ## for itself.
  case c
  of 'n': '\n'
  of 't': '\t'
  of 'r': '\r'
  else: c

proc readLiteral(source: string; at: int): tuple[value: string, next: int] =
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

proc scanNim(source: string): Scanned =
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

proc lineOf(code: string; at: int): int =
  ## The 1-based line of the character at `at`.
  result = 1
  for p in 0 ..< at:
    if code[p] == '\n':
      inc result

proc ctVectors(code: string): seq[Vector] =
  ## Every argument vector written as `@[…]` straight after `codetracerExe`
  ## (`readProcessOutput(codetracerExe.cstring, @[cstring"upload", …])`,
  ## `startProcess(codetracerExe, @[cstring"record"].concat(args), …)`), as
  ## the string literals it starts with. Collection stops at the first
  ## element that is not a literal on its own (`cstring"--id=" & id`), so
  ## `words[0]` is the `ct` command whenever the vector names one.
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
      while j < n and code[j] == ')':
        inc j
        skipSpace()
      if j < n and code[j] == ',':
        inc j
        skipSpace()
        if code.continuesWith("@[", j):
          j += 2
          var vector = Vector(line: lineOf(code, at))
          while j < n:
            skipSpace()
            var k = j
            while k < n and code[k] in IdentChars:
              inc k
            if k >= n or code[k] != '"':
              break
            j = readLiteral(code, k).next
            let value = readLiteral(code, k).value
            skipSpace()
            if j >= n or code[j] notin {',', ']'}:
              break
            vector.words.add value
            if code[j] == ']':
              break
            inc j
          result.add vector
    at = code.find(Exe, after)

const UploadedWords = ["online", "upload", "uploaded", "remote", "share",
                       "shared", "sharing", "artifact", "cloud"]

proc messageWords(literal: string): seq[string] =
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

proc deletesSomethingUploaded(literal: string): bool =
  ## Whether the literal names an IPC message that deletes something
  ## uploaded, online or shared.
  let words = messageWords(literal)
  "delete" in words and words.anyIt(it in UploadedWords)

proc startsCtDelete(words: seq[string]): bool =
  ## Whether a `ct` argument vector starts a command that deletes an uploaded
  ## recording: the removed `cmdDelete`, `delete`, or `artifact delete`.
  if words.len == 0:
    return false
  let first = words[0].normalize
  first in ["cmddelete", "delete"] or
    (first == "artifact" and words.len > 1 and words[1].normalize == "delete")

# ---------------------------------------------------------------------------
# The front end's own modules.
# ---------------------------------------------------------------------------

proc repoRootPath(): string =
  ## This file is `<root>/src/frontend/tests/<name>.nim`.
  currentSourcePath().parentDir.parentDir.parentDir.parentDir

const TestDirectories = ["tests", "test", "test_support", "testing", "fixtures"]

proc frontendModules(root: string): seq[string] =
  ## Every `.nim` module under `src/frontend/` that ships, repo-relative and
  ## sorted. Test suites, their support code and their fixtures are left
  ## out, since a test may name the old message in order to say it is gone.
  ## A name is not enough to tell: `ui/test_results.nim` ships.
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

type
  Finding = object
    path: string
    line: int
    words: seq[string] ## the message name's words, or the `ct` vector's

proc where(f: Finding): string =
  f.path & ":" & $f.line

proc scanFrontend(root: string): tuple[modules: seq[string],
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

# ---------------------------------------------------------------------------
# The scanner, on text whose answer is known.
# ---------------------------------------------------------------------------

suite "the scanner reads Nim as the compiler does":
  test "a comment is not code":
    let scanned = scanNim("""
# mainWindow.send("CODETRACER::delete-online-trace-file-received")
## The old "delete-online-trace-file" message.
##[ "delete-online-trace-file" ]##
#[ outer #[ "delete-online-trace-file" ]# still a comment ]#
let kept = "upload-trace-file" # "delete-online-trace-file"
""")
    ck scanned.literals.mapIt(it.value) == @["upload-trace-file"]
    ck scanned.literals[0].line == 5
    ck "delete" notin scanned.code

  test "a quote or a hash inside a literal opens nothing":
    let scanned = scanNim("""
if c == '"': x = "#bug-report-container"
let n = 1'u8; let q = '\''; let s = cstring"say ""hi"" now"
let t = "a \"quoted\" word"
""")
    ck scanned.literals.mapIt(it.value) ==
      @["#bug-report-container", "say \"hi\" now", "a \"quoted\" word"]
    ck scanned.literals.mapIt(it.line) == @[1, 2, 3]

  test "an argument vector is read up to its first computed element":
    let scanned = scanNim("""
let res = await readProcessOutput(
  codetracerExe.cstring,
  @[
    cstring"cmdDelete",
    cstring"--id=" & $response.recordingId,
  ])
discard startProcess(codetracerExe, @[cstring"record"].concat(args), options)
let child = nodeSpawn(cstring(codetracerExe), args, cwd)
let url = "file://" & $codetracerExeDir & "/index.html"
discard runProcess(codetracerExe.cstring, @[cstring"artifact", cstring"delete", id])
discard runProcess(codetracerExe.cstring, @[cstring"trace-metadata", cstring"--recent"])
""")
    let vectors = ctVectors(scanned.code)
    ck vectors.mapIt(it.words) == @[@["cmdDelete"], @["record"],
                                     @["artifact", "delete"],
                                     @["trace-metadata", "--recent"]]
    ck vectors.mapIt(it.line) == @[2, 7, 10, 11]
    ck vectors.mapIt(startsCtDelete(it.words)) == @[true, false, true, false]

  test "a message name is told from other literals":
    ck messageWords("CODETRACER::upload-trace-file-received") ==
      @["upload", "trace", "file", "received"]
    ck messageWords("upload").len == 0
    ck messageWords("--trace-folder=").len == 0
    ck deletesSomethingUploaded("delete-online-trace-file")
    ck deletesSomethingUploaded("CODETRACER::delete-online-trace-file-received")
    ck not deletesSomethingUploaded("file-tree-delete")
    ck not deletesSomethingUploaded("delete-tracepoint")

# ---------------------------------------------------------------------------
# The front end itself.
# ---------------------------------------------------------------------------

suite "the desktop app has no delete action for an uploaded recording":
  let root = repoRootPath()
  let scan = scanFrontend(root)

  test "no IPC message asks to delete something uploaded":
    # The scan reached the main process and the renderer and reads their
    # sharing messages: the main process's handler table registers the
    # upload, and the renderer's registers the upload's answer.
    ck scan.modules.len > 1000
    ck scan.messages.anyIt(it.path == "src/frontend/index/ipc_utils.nim" and
                           it.words == @["upload", "trace", "file"])
    ck scan.messages.anyIt(it.path == "src/frontend/ui_js.nim" and
                           it.words == @["upload", "trace", "file", "received"])
    let offenders = scan.messages.filterIt(it.words.join("-").
                                           deletesSomethingUploaded)
    if offenders.len > 0:
      echo "A front-end module names a message that deletes an uploaded ",
        "recording. The desktop's token cannot delete one, so the action can ",
        "only fail; recordings are deleted in the web app:"
      for f in offenders:
        echo "  ", f.where, ": \"", f.words.join("-"), "\""
    ck offenders.len == 0

  test "no ct command line deletes an uploaded recording":
    # The scan reads the main process's `ct` command lines: the upload and the
    # download it really runs.
    ck scan.vectors.anyIt(it.path == "src/frontend/index/online_sharing.nim" and
                          it.words == @["upload"])
    ck scan.vectors.anyIt(it.path == "src/frontend/index/online_sharing.nim" and
                          it.words == @["download"])
    let offenders = scan.vectors.filterIt(startsCtDelete(it.words))
    if offenders.len > 0:
      echo "A front-end module runs a `ct` command that deletes an uploaded ",
        "recording. `ct` offers the desktop no such command, and the ",
        "desktop's token could not use one:"
      for f in offenders:
        echo "  ", f.where, ": ct ", f.words.join(" ")
    ck offenders.len == 0

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
