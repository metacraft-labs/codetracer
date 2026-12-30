## test_gpui_word_wrap_window.nim — soft word wrap in the shipped GPUI window
## (codetracer-pm GUI/Editor-Word-Wrap.md §4): the configured default,
## `Alt+Z`, View > Word Wrap and its checkmark, the omnibox's View: Toggle
## Word Wrap, a press on a continuation row, and the toggle across a restart
## in both persistence modes.
##
## Run (needs `build/bin/codetracer-gpui` and the `isonim-gpui` shim):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/gpui/tests/test_gpui_word_wrap_window.nim
##
## Every case runs the shipped binary over an Edit window
## (`--edit --report-window-plan --window-ops=…`): its own key, menu and
## omnibox handlers, its own configuration reader, its own state root. A
## "restart" is a second run over the SAME state directory and
## configuration. No mocks.

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ../../../common/assertion_tally
import ./gpui_child_env

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 21

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  W = 1440
  H = 900
  LongLine = "s = \"alpha bravo charlie delta echo foxtrot golf hotel india " &
             "juliet kilo lima mike november oscar papa quebec romeo sierra tango\""
  Text = "x = 1\n" & LongLine & "\ny = 2\n"
  ColumnConfig = "editor:\n  wordWrap: wordWrapColumn\n  wordWrapColumn: 40\n"
  PersistentConfig = "editor:\n  wordWrap: \"off\"\n  wordWrapColumn: 40\n" &
                     "  wordWrapPersistence: persistent\n"

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")

type Run = object
  state, project: string

proc newRun(config: string): Run =
  ## A state directory and a project of this case's own, with `config` as
  ## the user's configuration file.
  result.state = createTempDir("gpui-word-wrap-", "")
  result.project = result.state / "project"
  createDir(result.project)
  writeFile(result.project / "main.py", Text)
  if config.len > 0:
    createDir(result.state / "ct-home" / "config")
    writeFile(result.state / "ct-home" / "config" / ".config.yaml", config)

proc windowPlan(run: Run; ops: string; trace: var string): JsonNode =
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env["CODETRACER_TUI_LAYOUT_DIR"] = run.state / "layout"
  env["XDG_STATE_HOME"] = run.state
  env["XDG_CONFIG_HOME"] = run.state / "config"
  env["CODETRACER_HOME"] = run.state / "ct-home"
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  env["CODETRACER_KEYBINDINGS"] = run.state / "keybindings.json"
  var args = @["--edit", "--report-window-plan", "--width=" & $W,
               "--height=" & $H]
  if ops.len > 0: args.add "--window-ops=" & ops
  args.add run.project / "main.py"
  let errFile = genTempPath("gpui-word-wrap-", ".err")
  # The configuration is found from the working directory up, then in the
  # configuration directory: run from the state directory, which has none.
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)),
             bin] & args, env = env, workingDir = run.state, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  trace = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & trace)
    raise newException(IOError, "the window plan run failed (" & ops & ")")
  parseJson(output)

proc windowPlan(run: Run; ops = ""): JsonNode =
  var t = ""
  windowPlan(run, ops, t)

proc attr(n: JsonNode; name: string): string =
  if n{"attributes"}.kind == JObject: n["attributes"]{name}.getStr else: ""

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  proc walk(n: JsonNode; acc: var seq[JsonNode]) =
    if n.kind != JObject: return
    if n{"attributes"}.kind == JObject and n["attributes"].hasKey(attribute):
      acc.add n
    for c in n{"children"}.getElems: walk(c, acc)
  walk(plan, result)

proc rowsOf(plan: JsonNode; line: int): int =
  ## How many display rows the editor draws `line` on.
  for n in plan.nodesWith("data-ct-row"):
    if n.attr("data-ct-row") == $line and n.attr("data-ct-sticky-line").len == 0:
      inc result

proc checkedOf(plan: JsonNode; label: string): string =
  for n in plan.nodesWith("data-ct-menu-item"):
    if n.attr("data-ct-menu-item") == label:
      return n.attr("data-ct-menu-checked")
  "<no item>"

proc traced(trace, prefix: string): seq[string] =
  for line in trace.splitLines:
    if line.startsWith("gesture " & prefix):
      result.add line["gesture ".len .. ^1]

suite "soft word wrap in the GPUI window":
  test "the configured default wraps, and the menu says so":
    let run = newRun(ColumnConfig)
    defer: removeDir(run.state)
    ck run.windowPlan().rowsOf(2) == 4
    ck run.windowPlan().rowsOf(1) == 1
    ck run.windowPlan("menu:View").checkedOf("Word Wrap") == "true"

  test "Alt+Z toggles the file's wrap":
    let run = newRun(ColumnConfig)
    defer: removeDir(run.state)
    var t = ""
    let plan = run.windowPlan("key:z:alt", t)
    ck plan.rowsOf(2) == 1
    ck t.traced("word wrap off").len == 1
    ck run.windowPlan("key:z:alt,key:z:alt").rowsOf(2) == 4

  test "View > Word Wrap toggles, and its checkmark follows":
    let run = newRun("")
    defer: removeDir(run.state)
    ck run.windowPlan("menu:View").checkedOf("Word Wrap") == "false"
    let plan = run.windowPlan("menu:View,menuitem:Word Wrap")
    # Off by default, so on at the editor's width: more than one row.
    ck plan.rowsOf(2) > 1
    ck run.windowPlan("menu:View,menuitem:Word Wrap,menu:View").checkedOf(
      "Word Wrap") == "true"

  test "the omnibox's View: Toggle Word Wrap toggles":
    let run = newRun(ColumnConfig)
    defer: removeDir(run.state)
    var t = ""
    let plan = run.windowPlan("key:p:control,type::Toggle Word Wrap,key:enter", t)
    ck t.traced("word wrap off").len == 1
    ck plan.rowsOf(2) == 1

  test "a press on a continuation row lands in that row's text":
    let run = newRun(ColumnConfig)
    defer: removeDir(run.state)
    var t = ""
    # The second display row starts at column 36 ("foxtrot"); its column 45
    # is the line's.
    discard run.windowPlan("click:code:2/1@45", t)
    let carets = t.traced("caret ")
    ck carets.len > 0
    ck carets.len > 0 and carets[^1] == "caret 2:45"

  test "ephemeral (the default): a toggle is forgotten at a restart":
    let run = newRun(ColumnConfig)
    defer: removeDir(run.state)
    ck run.windowPlan("key:z:alt").rowsOf(2) == 1
    ck run.windowPlan().rowsOf(2) == 4
    ck not fileExists(run.state / "layout" / "word-wrap")

  test "persistent: a toggle is remembered across a restart, and so is its undo":
    let run = newRun(PersistentConfig)
    defer: removeDir(run.state)
    ck run.windowPlan("key:z:alt").rowsOf(2) > 1
    ck run.windowPlan().rowsOf(2) > 1
    ck readFile(run.state / "layout" / "word-wrap").startsWith("on\t")
    ck run.windowPlan("key:z:alt").rowsOf(2) == 1
    ck run.windowPlan().rowsOf(2) == 1

whenEveryTestRan "the declared count was reached":
  check countedAssertions == ExpectedAssertions
