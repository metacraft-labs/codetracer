## The desktop app runs only `ct` commands that `ct` has.
##
## LANE: `frontend-native-units` (found by `ci/lib/test-lane-files.sh`'s
## discovery over `src/frontend/tests/*_test.nim`; no list names it).
##
## Compile and run:
##   nim c -r src/frontend/tests/desktop_ct_commands_exist_test.nim
##
## ## Why
##
## The desktop's main process runs `ct` for much of its work: recording,
## replaying, building, uploading, downloading, installing. It names the
## command as the first word of an argument vector, and nothing ties that word
## to the commands `ct` declares. A command that leaves `ct` leaves every such
## call compiling, and failing each time it runs. That is how the desktop's
## delete action for an uploaded recording came to spawn `ct cmdDelete` long
## after `cmdDelete` had been commented out of `ct`
## (`desktop_online_recording_delete_test.nim` keeps that action out).
##
## ## What it checks
##
## Every argument vector a shipped front-end module writes for `codetracerExe`
## (read by `lib/front_end_source_scan.nim`) must start with a command `ct`
## dispatches:
##
## * a member of `StartupCommand` (`src/ct/codetracerconf.nim`), the commands
##   `ct`'s command-line description declares (`src/ct/cli/
##   ct_cli_description.nim`; the CLI surface suites in `src/tests/cli/` hold
##   the two together). The word is compared as that parser compares it,
##   `commandMatching ignoreStyle`: ASCII case and `_` do not matter, `-` does;
## * or a word `src/ct/codetracer.nim` dispatches itself before the parser
##   runs (`ct test …`, `ct shell-session`), read from its `args[0] == "…"`
##   comparisons and its `case args[0]` arms. Those compare exactly.
##
## ## The known exception
##
## `KnownMissing` names a command the desktop runs although `ct` does not have
## it, while what to do about it is still open. An entry must stay true in both
## halves: when no module writes the command any more, or `ct` has it again,
## the suite fails and asks for the entry to go, so the list cannot outlive
## its reason.
##
## ## What it cannot see
##
## It reads text. A vector assembled in a variable (`install.nim`'s first
## `args`, `shell_sessions.nim`'s) is not read, nor is any word after the first
## (`arb replay`, `test run`), nor an option name.

import std/[os, sequtils, strutils, unittest]
import ../../common/assertion_tally
import ../../ct/codetracerconf
import lib/front_end_source_scan

var countedAssertions = 0
const ExpectedAssertions = 15

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const KnownMissing = [
  (command: "report-bug",
   why: "the bug report form's send (`onSendBugReportAndLogs` in " &
     "`index/online_sharing.nim`) runs `ct report-bug`, which is commented " &
     "out of `StartupCommand`. Whether the command comes back or the form " &
     "stops running it is still to be decided."),
]

proc entryPointWords(code: string): seq[string] =
  ## The command words `ct`'s entry point compares `args[0]` with before its
  ## command-line parser runs: the literal of each `args[0] == "…"`, and the
  ## literals of each `of "…"` arm of a `case args[0]`. `code` is a module's
  ## code with its comments taken out (`scanNim`), so a comparison in a
  ## comment is not read.
  const Subject = "args[0]"
  let n = code.len
  var at = code.find(Subject)
  while at >= 0:
    let after = at + Subject.len
    if at == 0 or code[at - 1] notin IdentChars:
      var j = after
      while j < n and code[j] == ' ':
        inc j
      if code.continuesWith("==", j):
        j += 2
        while j < n and code[j] == ' ':
          inc j
        if j < n and code[j] == '"':
          result.add readLiteral(code, j).value
      else:
        var lineStart = at
        while lineStart > 0 and code[lineStart - 1] != '\n':
          dec lineStart
        if code[lineStart ..< at].strip() == "case":
          # The arms are the lines after the `case`, at the indentation of
          # the first of them, up to the first line at that indentation that
          # is not an `of` arm (an `else:`, or the next statement).
          var p = after
          while p < n and code[p] != '\n':
            inc p
          inc p
          var armIndent = -1
          while p < n:
            var e = p
            while e < n and code[e] != '\n':
              inc e
            let text = code[p ..< e]
            let body = text.strip()
            if body.len > 0:
              let indent = text.len - text.strip(trailing = false).len
              if armIndent < 0:
                armIndent = indent
              if indent < armIndent or
                  (indent == armIndent and not body.startsWith("of ")):
                break
              if indent == armIndent:
                var q = p + indent + "of ".len
                while q < e and code[q] != ':':
                  if code[q] == '"':
                    let literal = readLiteral(code, q)
                    result.add literal.value
                    q = literal.next
                  else:
                    inc q
            p = e + 1
    at = code.find(Subject, after)

proc parserCommands(): seq[string] =
  ## The commands `ct`'s command-line parser dispatches, spelled as declared.
  for command in StartupCommand:
    result.add $command

proc dispatches(word: string; commands, entryWords: seq[string]): bool =
  ## Whether `ct` runs a command when `word` is its first argument: a word its
  ## entry point compares exactly, or a parser command under
  ## `commandMatching ignoreStyle`, which compares as `cmpIgnoreStyle` does.
  ## https://nim-lang.org/docs/strutils.html#cmpIgnoreStyle%2Cstring%2Cstring
  word in entryWords or commands.anyIt(cmpIgnoreStyle(it, word) == 0)

# ---------------------------------------------------------------------------
# The readers, on text whose answer is known.
# ---------------------------------------------------------------------------

suite "the readers this guard adds":
  test "ct inside a vector handed to another program is read":
    let code = scanNim("""
var privArgs = @[
  codetracerExe.cstring,
  cstring"install",
  cstring"--no-path",
  flag,
]
let res = await readProcessOutputStreaming(cstring"pkexec", privArgs, forward)
let child = nodeSpawn(cstring(codetracerExe), args, cwd)
""").code
    let vectors = ctVectors(code)
    ck vectors.mapIt(it.words) == @[@["install", "--no-path"]]
    ck vectors.mapIt(it.line) == @[2]

  test "the words ct's entry point dispatches itself are read":
    let code = scanNim("""
if args.len > 0 and args[0] == "test":
  if testArgs[0] == "run": discard
# if args[0] == "commented": discard
if args.len > 0:
  case args[0]
  of "review":
    if x: quit(runReviewCli(args))
  of "agent", "agents":
    discard
  of "shell-session":
    quit(0)
  else:
    discard
let other = "not-a-command"
""").code
    ck entryPointWords(code) ==
      @["test", "review", "agent", "agents", "shell-session"]

# ---------------------------------------------------------------------------
# The front end and ct.
# ---------------------------------------------------------------------------

suite "the desktop runs only ct commands that ct has":
  let root = repoRootPath()
  let scan = scanFrontend(root)
  let named = scan.vectors.filterIt(it.words.len > 0)
  let commands = parserCommands()
  let entryWords = entryPointWords(
    scanNim(readFile(root / "src" / "ct" / "codetracer.nim")).code)

  test "ct's commands are read from ct itself":
    ck "record" in commands
    ck "upload" in commands
    # A member written in backquotes keeps the spelling `ct` accepts.
    ck "set-default-org" in commands
    ck "test" in entryWords
    ck "shell-session" in entryWords

  test "the scan reads the desktop's ct command lines":
    ck named.anyIt(it.path == "src/frontend/index/online_sharing.nim" and
                   it.words[0] == "upload")
    ck named.anyIt(it.path == "src/frontend/index/traces.nim" and
                   it.words[0] == "record")
    ck named.anyIt(it.path == "src/frontend/index/traces.nim" and
                   it.words[0] == "test")
    # The privileged step's `pkexec ct install …`.
    ck named.anyIt(it.path == "src/frontend/index/install.nim" and
                   it.words[0] == "install")

  test "every ct command line names a command ct has":
    var offenders: seq[Finding]
    for vector in named:
      let word = vector.words[0]
      if not dispatches(word, commands, entryWords) and
          not KnownMissing.anyIt(it.command == word):
        offenders.add vector
    if offenders.len > 0:
      echo "A front-end module runs a `ct` command that `ct` does not have, ",
        "so the call can only fail. Run a command `ct` declares, or bring ",
        "the command back:"
      for f in offenders:
        echo "  ", f.where, ": ct ", f.words.join(" ")
    ck offenders.len == 0

  test "each known exception is still one":
    for entry in KnownMissing:
      let written = named.anyIt(it.words[0] == entry.command)
      let missing = not dispatches(entry.command, commands, entryWords)
      if not written:
        echo "No front-end module runs `ct ", entry.command, "` any more: ",
          "remove its KnownMissing entry."
      if not missing:
        echo "`ct` has `", entry.command, "` again: remove its KnownMissing ",
          "entry."
      if written and missing:
        echo "Known: `ct ", entry.command, "`: ", entry.why
      ck written
      ck missing

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
