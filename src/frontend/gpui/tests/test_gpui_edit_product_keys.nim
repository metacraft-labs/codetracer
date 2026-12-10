## test_gpui_edit_product_keys.nim — the editor's PRODUCT keys in the GPUI
## Edit window, through the shipped binary: `F9` toggles a breakpoint,
## `Ctrl+Up` / `Ctrl+Down` scroll a line and `Alt+PageUp` / `Alt+PageDown` a
## page, the caret staying where it is.
##
## ## What was wrong
##
## A base's editor table carries rows of the product next to the editing
## vocabulary's: `editor.toggle-breakpoint` on `F9`,
## `editor.scroll-line-up` / `-down` on `Ctrl+Up` / `Ctrl+Down`,
## `editor.scroll-page-up` / `-down` on `Alt+PageUp` / `Alt+PageDown`
## (`viewmodel/keymap/cua_keymap.nim`). The Edit window handed the router
## only the keys of a short list of its own and sent every other key to the
## document's keymap, which resolves those rows too. The editing core hands
## such a key back (`KeyApplication.productOperation`) instead of running it
## — it once raised `OperationError` there — and the window dropped what it
## was handed, so these keys did nothing in an Edit window.
##
## ## What each case asserts
##
## Read off the window plan of `codetracer-gpui --edit --report-window-plan
## --window-ops=…`: the window's own key handler, over a project file of its
## own.
##
##   * `F9` puts a breakpoint on the caret's line (the row's `data-ct-mark`),
##     and a second `F9` takes it away; after the caret moves, on its line;
##   * `Ctrl+Up` moves the drawn rows (`data-ct-row`) up a line and `Ctrl+Down`
##     down a line, clamped at the file's first line;
##   * the caret stays where it was: after `Ctrl+Down` leaves line 1 above the
##     view, a caret move along line 1 brings the view back to it;
##   * `Alt+PageDown` / `Alt+PageUp` move the rows a page.
##
## Run (needs `build/bin/codetracer-gpui` and the `isonim-gpui` shim):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/gpui/tests/test_gpui_edit_product_keys.nim
##
## No mocks: the binary, its key handler and its operation tables are the
## product's.

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ../../../common/assertion_tally
import ./gpui_child_env

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 16

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  W = 1440
  H = 900
  FileLines = 300
    ## Longer than any editor this window draws, so every scroll below has
    ## rows to move over.

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")

proc projectText(): string =
  for i in 1 .. FileLines:
    result.add "value_" & $i & " = " & $i & "\n"

proc windowPlan(ops: string; trace: var string): JsonNode =
  ## The Edit window's plan after `ops`, in a state directory and project of
  ## this run's own (`CODETRACER_HOME` among them: the run never touches the
  ## user's CodeTracer state).
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let state = createTempDir("gpui-edit-product-keys-", "")
  defer: removeDir(state)
  let project = state / "project"
  createDir(project)
  writeFile(project / "main.py", projectText())
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env["CODETRACER_TUI_LAYOUT_DIR"] = state / "layout"
  env["XDG_STATE_HOME"] = state
  env["XDG_CONFIG_HOME"] = state / "config"
  env["CODETRACER_HOME"] = state / "ct-home"
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  env["CODETRACER_KEYBINDINGS"] = state / "keybindings.json"
  var args = @["--edit", "--report-window-plan", "--width=" & $W,
               "--height=" & $H]
  if ops.len > 0: args.add "--window-ops=" & ops
  args.add project / "main.py"
  let errFile = state / "stderr.txt"
  # Run from the state directory, which holds no configuration file.
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)),
             bin] & args, env = env, workingDir = state, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  trace = if fileExists(errFile): readFile(errFile) else: ""
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & trace)
    raise newException(IOError, "the window plan run failed (" & ops & ")")
  parseJson(output)

proc windowPlan(ops = ""): JsonNode =
  var t = ""
  windowPlan(ops, t)

proc attr(n: JsonNode; name: string): string =
  if n{"attributes"}.kind == JObject: n["attributes"]{name}.getStr else: ""

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  proc walk(n: JsonNode; acc: var seq[JsonNode]) =
    if n.kind != JObject: return
    if n{"attributes"}.kind == JObject and n["attributes"].hasKey(attribute):
      acc.add n
    for c in n{"children"}.getElems: walk(c, acc)
  walk(plan, result)

proc rowLines(plan: JsonNode): seq[int] =
  ## The line every drawn editor row shows, top to bottom — not the sticky
  ## scope headers drawn over them (`data-ct-sticky-line`).
  for n in plan.nodesWith("data-ct-row"):
    if n.attr("data-ct-sticky-line").len > 0: continue
    try: result.add parseInt(n.attr("data-ct-row"))
    except ValueError: discard

proc firstLine(plan: JsonNode): int =
  let rows = plan.rowLines
  if rows.len == 0: 0 else: rows[0]

proc markOf(plan: JsonNode; line: int): string =
  ## The gutter mark drawn on `line`'s row (`emNone`, `emBreakpoint`, …).
  for n in plan.nodesWith("data-ct-row"):
    if n.attr("data-ct-sticky-line").len > 0: continue
    if n.attr("data-ct-row") == $line:
      return n.attr("data-ct-mark")
  "<no row>"

let rest = windowPlan()
let restRows = rest.rowLines

suite "the editor's product keys in the GPUI Edit window":

  test "the positive control: the file is longer than the editor":
    checkpoint("rows at rest " & $restRows)
    ck restRows.len >= 10
    ck restRows.len < FileLines and restRows[0] == 1
    ck rest.markOf(1) == "emNone"

  test "F9 toggles a breakpoint on the caret's line":
    var t = ""
    let placed = windowPlan("key:f9", t)
    checkpoint(t)
    ck placed.markOf(1) == "emBreakpoint"
    ck windowPlan("key:f9,key:f9").markOf(1) == "emNone"
    let moved = windowPlan("key:down,key:down,key:f9")
    ck moved.markOf(3) == "emBreakpoint"
    ck moved.markOf(1) == "emNone"

  test "Ctrl+Up scrolls the rows up a line, Ctrl+Down down a line":
    let atEnd = windowPlan("key:end:control").firstLine
    checkpoint("first line with the caret on the last line: " & $atEnd)
    ck atEnd > 2
    ck windowPlan("key:end:control,key:up:control").firstLine == atEnd - 1
    ck windowPlan("key:end:control,key:up:control,key:up:control").firstLine ==
       atEnd - 2
    ck windowPlan("key:down:control").firstLine == 2
    # Clamped at the file's first line.
    ck windowPlan("key:up:control").firstLine == 1

  test "the caret stays where it was, and its next move brings the rows back":
    # `Ctrl+Down` twice leaves line 1 — the caret's — above the view; `Right`
    # moves the caret along line 1, and the view follows it there.
    ck windowPlan("key:down:control,key:down:control").firstLine == 3
    let moved = windowPlan("key:down:control,key:down:control,key:right")
    ck moved.firstLine == 1

  test "Alt+PageDown and Alt+PageUp scroll the rows a page":
    let page = windowPlan("key:pagedown:alt").firstLine - 1
    checkpoint("a page is " & $page & " line(s); " & $restRows.len &
               " row(s) drawn")
    ck page > 1
    ck windowPlan("key:pagedown:alt,key:pageup:alt").firstLine == 1

whenEveryTestRan "the declared count was reached":
  check countedAssertions == ExpectedAssertions
