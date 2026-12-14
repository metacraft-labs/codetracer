## test_zgui_find_window.nim — the in-document find in the real
## `codetracer-zgui` window, on a real recording.
##
## The shipped binary is run headless on the `calc` recording, and real keys
## go through zgui's own key delivery (`--keys`: zgui's headless platform
## queues each key and dispatches it to the focused element in the next
## frame, so it reaches the window's key path exactly as a reader's key
## does): `Alt+V` gives the editor the keyboard, `Ctrl+F` opens the find
## widget, `r e t u r n` is typed into it, and in a second run `Enter` walks
## to the next match. What the window then shows is read back out of zgui's
## document (`--facts-out`): the widget's field and count as drawn, and each
## drawn match mark with the line its row is on.
##
## The cases hold:
##
##   * the widget is open over the editor with the typed query, and its count
##     is `k of N`, where N is the query's occurrences in the program's source
##     (CUA's find ignores case);
##   * the marks the editor draws are on lines that contain the query, exactly
##     one of them is the current match, and the current match is on the line
##     of the k-th occurrence;
##   * `Enter` moves the current match to the next occurrence, wrapping, and
##     the editor draws it there.
##
## ## NO MOCKS
##
## A real Python recording, a real `replay-server` child of the binary, zgui's
## real runtime and its real key delivery.

import std/[json, os, osproc, strutils, unittest]
import ../../../common/assertion_tally

import ../../tui/tests/fixtures/fixture_provider

var countedAssertions = 0
const ExpectedAssertions = 14

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const Query = "return"

proc zguiBinary(): string =
  result = getEnv("CODETRACER_ZGUI_BIN")
  if result.len == 0:
    result = currentSourcePath().parentDir() / "../../../../build/bin/codetracer-zgui"
  doAssert fileExists(result), "codetracer-zgui is not built at " & result &
    " (just build-zgui, or set CODETRACER_ZGUI_BIN)"

let trace = requireFixture(fixtureSpec("calc"))
let source = readFile(currentSourcePath().parentDir() /
                      "../../../../test-programs/calc/main.py")
let work = getTempDir() / "codetracer-zgui-find-" & $getCurrentProcessId()
createDir(work)

proc occurrenceLines(): seq[int] =
  ## The 1-based line of every occurrence of the query, in document order,
  ## case folded (CUA's find).
  let lower = source.toLowerAscii
  var at = lower.find(Query)
  while at >= 0:
    result.add source[0 ..< at].count('\n') + 1
    at = lower.find(Query, at + Query.len)

proc runWith(keys: seq[string]; name: string): JsonNode =
  let facts = work / name & ".json"
  let run = execCmdEx(quoteShellCommand([zguiBinary(), "--headless",
    "--keys=" & keys.join(","), "--width=1600", "--height=1000",
    "--facts-out=" & facts, trace]))
  if run.exitCode != 0 or not fileExists(facts):
    checkpoint "codetracer-zgui exited " & $run.exitCode & ":\n" & run.output
    return newJObject()
  parseJson(readFile(facts))

proc typed(): seq[string] =
  result = @["Alt+v", "Ctrl+f"]
  for ch in Query: result.add $ch

proc indexOf(count: string): tuple[k, n: int] =
  ## `3 of 7` -> (3, 7); (0, 0) when it does not read so.
  let parts = count.split(" of ")
  if parts.len != 2: return (0, 0)
  try: (parseInt(parts[0]), parseInt(parts[1]))
  except ValueError: (0, 0)

proc currentLine(find: JsonNode): int =
  for m in find["marks"]: (if m["current"].getBool: return m["line"].getInt)

let lines = occurrenceLines()
let sourceLines = source.splitLines()

suite "the in-document find in the real zgui window":

  test "Ctrl+F and a query: the widget, its count and the marks on their lines":
    let doc = runWith(typed(), "typed")
    ck doc.hasKey("find")
    if doc.hasKey("find"):
      let find = doc["find"]
      ck find["open"].getBool
      ck find["widget"].kind == JObject
      if find["widget"].kind == JObject:
        ck find["widget"]["field"].getStr == Query
        let (k, n) = indexOf(find["widget"]["count"].getStr)
        ck n == lines.len and n > 1
        ck k >= 1 and k <= n
        var currents = 0
        var onQueryLines = true
        for m in find["marks"]:
          let line = m["line"].getInt
          if line < 1 or line > sourceLines.len or
             Query notin sourceLines[line - 1].toLowerAscii:
            onQueryLines = false
            checkpoint "a mark on line " & $line & ", which has no " & Query
          if m["current"].getBool: inc currents
        ck find["marks"].len > 0
        ck onQueryLines
        ck currents == 1
        # The jump: the current match is drawn on the k-th occurrence's line.
        if k >= 1 and k <= lines.len:
          ck find.currentLine == lines[k - 1]

  test "Enter walks to the next occurrence and the editor draws it there":
    let before = runWith(typed(), "before")
    let after = runWith(typed() & @["Enter"], "after")
    ck before.hasKey("find") and after.hasKey("find")
    if before.hasKey("find") and after.hasKey("find") and
       before["find"]["widget"].kind == JObject and
       after["find"]["widget"].kind == JObject:
      let (k, n) = indexOf(before["find"]["widget"]["count"].getStr)
      let (k2, n2) = indexOf(after["find"]["widget"]["count"].getStr)
      ck n2 == n
      ck k2 == (if k == n: 1 else: k + 1)
      if k2 >= 1 and k2 <= lines.len:
        ck after["find"].currentLine == lines[k2 - 1]

  whenEveryTestRan "the suite ran every assertion":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
