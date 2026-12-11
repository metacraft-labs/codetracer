## test_host_find_in_files.nim — the Find in Files runner
## (`viewmodel/host/find_in_files`) and its matcher (`viewmodel/host/text_match`),
## graded on what a caller sees:
##
##   * the scope a search reads: a source folder spelled with a trailing
##     separator, or named twice, is still searched once;
##   * how a search starts and ends: with no root it ends at once and its last
##     batch says why; an empty pattern finds nothing, on either engine;
##   * the order of its rows: several source folders are searched in the order
##     the scope lists them, by the walker as by `rg`;
##   * the service's state: `running` while a search is in flight, and not
##     once it has ended or been cancelled (the native hosts poll and pump
##     only while it is);
##   * what `rg` says and what the matcher refuses: `rg`'s refusal is named a
##     regular expression only when it is one; an escaped backslash is not an
##     escape of its own; every form of look-around is refused, in `rg`'s own
##     words; an empty pattern occurs nowhere.
##
## WHY THE C BACKEND ONLY. Most cases drive a search to its end through the
## real `rg` (`engine = fieRipgrep`, then `runToCompletion`) over a real corpus
## in a temporary directory, or ask `rg` itself. Only the C backend can: on the
## JS backend `rg`'s output arrives as node events that a synchronous suite
## cannot wait for, and a WASM module cannot spawn a process at all. The
## agreement suite of the two engines, compiled on all three backends, is
## `src/frontend/viewmodel/tests/unit/test_plat57_find_in_files.nim`.
##
## `rg` must be on `PATH` (the dev shell carries it). A case that needs it
## checks for it first and FAILS when it is missing; nothing here skips.
##
## No mocks: the real runner, the real walker, the real `rg`, real files.

import std/[os, osproc, streams, tempfiles, unittest]
import ../../../common/assertion_tally

import ../../viewmodel/host/find_in_files   # re-exports `text_match`
import ../../viewmodel/store/types          # SearchResultLine, TextMatchOptions

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's assertion count.
const ExpectedAssertions = 41

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

# ---------------------------------------------------------------------------
# Helpers. None of them calls `check`: each answers a value and the test
# asserts it, so a failure is reported at the line that states the claim.
# ---------------------------------------------------------------------------

func opts(regex = false; caseSensitive = false;
          wholeWord = false): TextMatchOptions =
  ## The pane's toggles. The zero value is the default search: a literal,
  ## case-insensitive, any occurrence.
  TextMatchOptions(regex: regex, caseSensitive: caseSensitive,
                   wholeWord: wholeWord)

proc rowKey(r: SearchResultLine): string =
  ## A row as one comparable string: path, line, match start + length, text.
  r.path & ":" & $r.line & ":" & $r.matchStart & "+" & $r.matchLength &
    ":" & r.text

proc rowKeys(rows: seq[SearchResultLine]): seq[string] =
  for r in rows: result.add rowKey(r)

proc rowPaths(rows: seq[SearchResultLine]): seq[string] =
  for r in rows: result.add r.path

proc rowsOf(pattern: string; options: TextMatchOptions;
            scope: FindInFilesScope; engine: FindInFilesEngine):
    tuple[rows: seq[SearchResultLine], engine: FindInFilesEngine] =
  ## Every row a search, driven to its end, handed to its sink, and the
  ## engine that answered: the walker answers an `rg` request when `rg` is
  ## not on `PATH`, so a case that means `rg` checks which one did.
  var rows: seq[SearchResultLine] = @[]
  let sink = proc(b: FindInFilesBatch) =
    for r in b.rows: rows.add r
  let run = newFindInFilesService().search(1, pattern, options, scope, sink,
                                           engine = engine)
  run.runToCompletion()
  (rows, run.engine)

proc endOf(pattern: string; options: TextMatchOptions;
           scope: FindInFilesScope; engine: FindInFilesEngine):
    tuple[rows, batches: int, done: bool, note: string] =
  ## How a search, driven to its end, ended: how many rows and batches its
  ## sink was handed, whether the last batch was marked done, and its note.
  var rows, batches = 0
  var done = false
  var note = ""
  let sink = proc(b: FindInFilesBatch) =
    rows += b.rows.len
    inc batches
    done = b.done
    note = b.note
  let run = newFindInFilesService().search(1, pattern, options, scope, sink,
                                           engine = engine)
  run.runToCompletion()
  (rows, batches, done, note)

proc rgAsked(pattern: string; options: TextMatchOptions;
             roots: seq[string]): tuple[code: int, errors: string] =
  ## `rg` itself, given the runner's own argument vector (`rgArguments`)
  ## with no refusal of ours in front of it: its exit status and what it
  ## wrote to its error stream.
  let p = startProcess(ripgrepOnPath(),
                       args = rgArguments(pattern, options, roots),
                       options = {})
  discard p.outputStream.readAll()
  result.errors = p.errorStream.readAll()
  result.code = p.waitForExit()
  p.close()

suite "the scope a search reads":

  test "a source folder spelled with a trailing separator still holds the folders inside it":
    # `findInFilesScope`: the source folders that exist, a folder inside
    # another searched once, as part of its parent. The parent's trailing
    # separator does not hide that `deep` is inside it: the scope is the
    # parent alone, and the file under `deep` is listed once.
    let root = createTempDir("ct-fif-nested-", "")
    createDir(root / "proj" / "deep")
    writeFile(root / "proj" / "deep" / "d.txt", "needle\n")
    let scope = findInFilesScope("", false,
                                 [(root / "proj") & "/", root / "proj" / "deep"])
    ck scope.roots == @[root / "proj"]
    ck rowKeys(rowsOf("needle", opts(), scope, fieWalker).rows) ==
       @[(root / "proj" / "deep" / "d.txt") & ":1:0+6:needle"]
    removeDir(root)

  test "a source folder named twice is searched once":
    # A recording can name one folder twice, with and without a trailing
    # separator. `findInFilesScope` keeps each root once, so each match in
    # it is one row, not two.
    let root = createTempDir("ct-fif-twice-", "")
    createDir(root / "proj")
    writeFile(root / "proj" / "p.txt", "needle\n")
    let scope = findInFilesScope("", false,
                                 [root / "proj", (root / "proj") & "/"])
    ck scope.roots == @[root / "proj"]
    ck rowsOf("needle", opts(), scope, fieWalker).rows.len == 1
    removeDir(root)

suite "how a search starts and ends":

  test "a scope with no root: the search ends at once, and its last batch says why":
    # `FindInFilesBatch.note`: non-empty on the last batch when the search
    # could not run at all (no root), so the pane can say why it found
    # nothing. The walker is asked for by name: `rg` given no path at all
    # reads its standard input, or else the current directory, so no engine
    # may start without a root.
    let none = findInFilesScope("", false, [])
    ck none.roots.len == 0 and none.reason.len > 0
    let ended = endOf("needle", opts(), none, fieWalker)
    ck ended.rows == 0 and ended.batches == 1 and ended.done
    ck ended.note == none.reason
    # A scope built with no reason still tells the pane something.
    let bare = endOf("needle", opts(), FindInFilesScope(), fieWalker)
    ck bare.batches == 1 and bare.done and
       bare.note == "there is nothing to search"

  test "an empty pattern finds nothing and ends at once, on either engine":
    # `TextMatcher`: an empty pattern occurs nowhere. `rg` given an empty
    # pattern matches every line, so the search ends before it starts.
    ck ripgrepOnPath().len > 0
    let root = createTempDir("ct-fif-empty-", "")
    writeFile(root / "a.txt", "one\ntwo\n")
    let scope = findInFilesScope("", false, [root])
    let viaRg = endOf("", opts(), scope, fieRipgrep)
    ck viaRg.rows == 0 and viaRg.batches == 1 and viaRg.done
    let viaWalker = endOf("", opts(), scope, fieWalker)
    ck viaWalker.rows == 0 and viaWalker.batches == 1 and viaWalker.done
    removeDir(root)

suite "the order of a search's rows":

  test "two source folders are searched in the order the scope lists them, by both engines":
    # `FindInFilesScope.roots`: searched in order — here `zeta` before
    # `alpha`, although `alpha` sorts first by name. `rg --sort path` sorts
    # the entries of each directory and searches the paths it is given in
    # the order given; the walker gives the same rows in the same order.
    ck ripgrepOnPath().len > 0
    let root = createTempDir("ct-fif-roots-", "")
    createDir(root / "zeta")
    createDir(root / "alpha")
    writeFile(root / "zeta" / "z.txt", "needle in zeta\n")
    writeFile(root / "alpha" / "a.txt", "needle in alpha\n")
    let scope = findInFilesScope("", false, [root / "zeta", root / "alpha"])
    ck scope.roots == @[root / "zeta", root / "alpha"]
    let viaWalker = rowsOf("needle", opts(), scope, fieWalker)
    ck rowPaths(viaWalker.rows) ==
       @[root / "zeta" / "z.txt", root / "alpha" / "a.txt"]
    let viaRg = rowsOf("needle", opts(), scope, fieRipgrep)
    ck viaRg.engine == fieRipgrep and
       rowKeys(viaRg.rows) == rowKeys(viaWalker.rows)
    removeDir(root)

suite "the service's state":

  test "running while a search is in flight, not once it has ended or been cancelled":
    # The native hosts poll quickly, and pump, only while their service is
    # `running`: a search that has ended, or that was cancelled, must stop
    # reading as running, and a cancelled one never calls its sink again.
    let root = createTempDir("ct-fif-running-", "")
    let files = WalkerFilesPerPump + 1     # more than one pump can read
    for f in 0 ..< files:
      writeFile(root / ("f" & $f & ".txt"), "needle\n")
    let scope = findInFilesScope("", false, [root])
    let service = newFindInFilesService()
    ck not service.running                 # nothing started yet
    var rows, batches = 0
    let sink = proc(b: FindInFilesBatch) =
      rows += b.rows.len
      inc batches
    discard service.search(1, "needle", opts(), scope, sink,
                           engine = fieWalker)
    ck service.running
    let more = service.pump()              # one pump leaves a file unread
    ck more and service.running
    var pumps = 0
    while service.pump() and pumps < 100:
      inc pumps
    ck rows == files
    ck not service.running                 # ended: the host may rest
    # A second search, cancelled through the service before it reads a file.
    discard service.search(2, "needle", opts(), scope, sink,
                           engine = fieWalker)
    ck service.running
    let before = batches
    service.cancel()
    ck not service.running
    let after = service.pump()
    ck not after and batches == before
    removeDir(root)

suite "what rg says, and what the matcher refuses":

  test "rg's refusal is named a regular expression only when it is one":
    # `rgRefusal`: the reason `rg` gave, named a refused regular expression
    # when it is one. A path `rg` could not search, or an argument it did
    # not take, is no fault of the pattern, and the pane must not say it is.
    ck rgRefusal("rg: /gone: No such file or directory (os error 2)\n") ==
       "/gone: No such file or directory (os error 2)"
    ck rgRefusal("error: unexpected argument '--frobnicate' found\n\n" &
                 "Usage: rg [OPTIONS] PATTERN [PATH ...]\n") ==
       "unexpected argument '--frobnicate' found"

  test "an empty pattern occurs nowhere, as a literal or as a regular expression":
    # `TextMatcher`: an empty pattern occurs nowhere: not at the start of a
    # line, and not in an empty line either.
    for options in [opts(), opts(regex = true)]:
      let c = compileTextMatcher("", options)
      ck c.ok and not c.matcher.firstMatch("some text").found and
         not c.matcher.firstMatch("").found

  test "a backslash escaped before n or a digit is neither a line break nor a back-reference":
    # `refusalOf` refuses `\n` (a line break) and `\1` (a back-reference),
    # as `rg` does. `\\n` and `\\0` are an escaped backslash followed by a
    # letter or a digit, which both engines accept: a search of source code
    # for the escapes `\n` and `\0` as they are written.
    let line = "printf(\"a\\n\\0\");"
    let c = compileTextMatcher("\\\\n", opts(regex = true))
    ck c.ok and c.matcher.firstMatch(line) == (true, 9, 11)
    ck matchSpans(line, "\\\\0", opts(regex = true)) == @[11 .. 12]
    # The same search through the runner: one row, on either engine.
    ck ripgrepOnPath().len > 0
    let root = createTempDir("ct-fif-escape-", "")
    writeFile(root / "main.c", line & "\nputs(\"no escape\");\n")
    let scope = findInFilesScope("", false, [root])
    let expected = @[(root / "main.c") & ":1:9+2:" & line]
    ck rowKeys(rowsOf("\\\\n", opts(regex = true), scope, fieWalker).rows) ==
       expected
    let viaRg = rowsOf("\\\\n", opts(regex = true), scope, fieRipgrep)
    ck viaRg.engine == fieRipgrep and rowKeys(viaRg.rows) == expected
    removeDir(root)

  test "every form of look-around is refused before either engine runs, in rg's words":
    # `refusalOf`: the `regex` crate `rg` is built on has no look-around
    # (https://docs.rs/regex/latest/regex/#syntax), while nim-regex has all
    # four forms. Each is refused here with the reason `rg` itself gives, so
    # the walker never answers a pattern `rg` refuses.
    let lookAround = "invalid regular expression: look-around, including " &
                     "look-ahead and look-behind, is not supported"
    ck ripgrepOnPath().len > 0
    let root = createTempDir("ct-fif-lookaround-", "")
    for pattern in ["(?=a)b", "(?!a)b", "(?<=a)b", "(?<!a)b"]:
      checkpoint("pattern " & pattern)
      let c = compileTextMatcher(pattern, opts(regex = true))
      ck not c.ok and c.error == lookAround
      let asked = rgAsked(pattern, opts(regex = true), @[root])
      ck asked.code == 2 and rgRefusal(asked.errors) == lookAround
    removeDir(root)

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
