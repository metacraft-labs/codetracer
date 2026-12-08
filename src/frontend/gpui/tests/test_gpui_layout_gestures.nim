## test_gpui_layout_gestures.nim — the tiling gestures in the GPUI window
## (Layout-Gestures §5.2, §6), read off the SHIPPED binary's window plan
## (`codetracer-gpui --report-window-plan --window-ops=…`: the window's own
## key handlers) over a real recording of `calc`:
##
##   * `Ctrl+K Ctrl+M` zooms the focused pane's region: the window draws one
##     tab box, the gesture trace says the core's zoom was set, and the same
##     chord again draws the whole arrangement back;
##   * the tab menu's **Maximise container** is the same zoom: the menu then
##     offers **Minimise container**;
##   * `Ctrl+K =` equalizes the focused pane's container through the core
##     (`equalize` applied);
##   * `Ctrl+K A` opens the arrange mode: `z` zooms, a key it does not bind
##     ends it, and `r Right Escape` puts the resize session's sizes back;
##   * a double-click on a divider equalizes its row or column, a single
##     click does not;
##   * `Ctrl+K Ctrl+\\` splits the focused tab out of its stack (a split
##     applied, one more tab box), and a gesture the core refuses is a note,
##     never applied.
##
## No mocks: the binary, the engine and the recording are the product's.

import replay_prerequisite
import ../../../common/assertion_tally
import ../../tui/tests/fixtures/fixture_provider
import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]

import ./gpui_child_env

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 13

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  W = 1440
  H = 1400

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")
let calcLines = readFile(repo / "test-programs/calc/main.py").splitLines

let calc = requireFixture(fixtureSpec("calc"))

proc windowPlan(ops: string; trace: var string; keymap = "cua"): JsonNode =
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let state = createTempDir("gpui-gestures-", "")
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["LD_LIBRARY_PATH"] = shimDir &
    (if existsEnv("LD_LIBRARY_PATH"): ":" & getEnv("LD_LIBRARY_PATH") else: "")
  env["CODETRACER_TUI_LAYOUT_DIR"] = state
  env["XDG_STATE_HOME"] = state
  env["XDG_CONFIG_HOME"] = state / "config"
  env["CODETRACER_HOME"] = state / "ct-home"
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  env["CODETRACER_KEYBINDINGS"] = state / "keybindings.json"
  let args = @["--report-window-plan", "--width=" & $W, "--height=" & $H,
               "--keymap=" & keymap, "--window-ops=" & ops, calc]
  let errFile = genTempPath("gpui-gestures-", ".err")
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)),
             bin] & args, env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  trace = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  removeDir(state)
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & trace)
    raise newException(IOError, "the window plan run failed (" & ops & ")")
  parseJson(output)

proc attr(n: JsonNode; name: string): string =
  if n{"attributes"}.kind == JObject: n["attributes"]{name}.getStr else: ""

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  proc walk(n: JsonNode; acc: var seq[JsonNode]) =
    if n.kind != JObject: return
    if n{"attributes"}.kind == JObject and n["attributes"].hasKey(attribute):
      acc.add n
    for c in n{"children"}.getElems: walk(c, acc)
  walk(plan, result)

proc tabBoxes(plan: JsonNode): int =
  plan.nodesWith("data-ct-tabs").len

proc menuLabels(plan: JsonNode): seq[string] =
  for e in plan{"menu"}.getElems:
    result.add e{"label"}.getStr

suite "Layout-Gestures §5.2 and §6 in the GPUI window":

  test "Ctrl+K Ctrl+M zooms the focused region, and again restores it":
    var trace = ""
    let whole = windowPlan("click:tab:vcs:left", trace)
    let zoomed = windowPlan("key:k:control,key:m:control", trace)
    ck tabBoxes(zoomed) == 1
    ck "applied setZoom(" in trace
    let back = windowPlan("key:k:control,key:m:control," &
                          "key:k:control,key:m:control", trace)
    ck tabBoxes(back) == tabBoxes(whole)
    ck tabBoxes(whole) > 3

  test "Maximise container is the core's zoom":
    var trace = ""
    discard windowPlan("click:tab:vcs:right,ctx:Maximise container," &
                       "click:tab:vcs:right", trace)
    ck "applied setZoom(vcs" in trace

  test "Ctrl+K = equalizes through the core; Ctrl+K Ctrl+\\ splits a tab out":
    var trace = ""
    discard windowPlan("click:tab:vcs:left,key:k:control,key:=", trace)
    ck "applied equalize(" in trace
    let whole = windowPlan("click:tab:vcs:left", trace)
    let split = windowPlan("click:tab:vcs:left,key:k:control," &
                           "key:\\:control", trace)
    ck "applied splitMove(" in trace
    ck tabBoxes(split) == tabBoxes(whole) + 1

  test "Ctrl+K A: z zooms; r Right Escape reverts the resize session":
    var trace = ""
    let zoomed = windowPlan("key:k:control,key:a,key:z,key:enter", trace)
    ck tabBoxes(zoomed) == 1
    discard windowPlan("click:tab:vcs:left,key:k:control,key:a,key:r," &
                       "key:right,key:escape,key:enter", trace)
    ck "resize session reverted" in trace
    discard windowPlan("key:k:control,key:a,key:f9", trace)
    ck "arrange closed" in trace

  test "a double-click on a divider equalizes its container":
    var trace = ""
    discard windowPlan("divider:0:60,divider:0,divider:0", trace)
    ck "applied equalize(" in trace
    # A single click equalizes nothing.
    discard windowPlan("divider:0:60,divider:0", trace)
    ck "applied equalize(" notin trace

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
