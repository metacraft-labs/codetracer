## test_zgui_layout_gestures.nim — the tiling gestures in `codetracer-zgui`
## (Layout-Gestures §5.2, §5.3, §6), on a real recording.
##
## The shipped binary runs headless on the `calc` recording, its keys pressed
## through zgui's dispatch and the keymap router as a reader's are, and
## reports the panes its window holds (`--facts-out`):
##
##   * `Ctrl+K Ctrl+M` zooms the editor's region: the window holds the editor
##     and fewer panes than unzoomed; the same chord again holds them all;
##   * `Ctrl+K A`, `z`, `Enter` (the arrange mode) zooms the same way.
##
## No mocks: a real Python recording, a real `replay-server` and zgui's real
## runtime.

import std/[json, os, osproc, tables, unittest]
import ../../../common/assertion_tally

import ../../tui/tests/fixtures/fixture_provider

var countedAssertions = 0
const ExpectedAssertions = 6

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc zguiBinary(): string =
  result = getEnv("CODETRACER_ZGUI_BIN")
  if result.len == 0:
    result = currentSourcePath().parentDir() / "../../../../build/bin/codetracer-zgui"
  doAssert fileExists(result), "codetracer-zgui is not built at " & result &
    " (just build-zgui, or set CODETRACER_ZGUI_BIN)"

let trace = requireFixture(fixtureSpec("calc"))
let work = getTempDir() / "codetracer-zgui-gestures-" & $getCurrentProcessId()
createDir(work)

proc panesAfter(keys: string): seq[string] =
  ## The panes the window holds after pressing `keys`.
  let facts = work / "facts.json"
  removeFile(facts)
  var args = @[zguiBinary(), "--headless", "--width=1600", "--height=1000",
               "--facts-out=" & facts]
  if keys.len > 0: args.add "--keys=" & keys
  args.add trace
  let run = execCmdEx(quoteShellCommand(args))
  if run.exitCode != 0:
    checkpoint(run.output)
    raise newException(IOError, "codetracer-zgui failed (" & keys & ")")
  for k in parseFile(facts){"panes"}.getFields.keys:
    result.add k

suite "codetracer-zgui: the tiling gestures":

  test "Ctrl+K Ctrl+M zooms the editor's region, and again restores it":
    let whole = panesAfter("")
    let zoomed = panesAfter("Ctrl+k,Ctrl+m")
    ck whole.len > 3
    ck "editor" in zoomed and zoomed.len < whole.len
    let back = panesAfter("Ctrl+k,Ctrl+m,Ctrl+k,Ctrl+m")
    ck back.len == whole.len

  test "the arrange mode's z zooms the same way":
    let whole = panesAfter("")
    let zoomed = panesAfter("Ctrl+k,a,z,Enter")
    ck "editor" in zoomed
    ck zoomed.len < whole.len
    ck zoomed.len == panesAfter("Ctrl+k,Ctrl+m").len

removeDir(work)

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
