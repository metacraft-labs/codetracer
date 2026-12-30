## test_gpui_about_window.nim — Help > About CodeTracer in the shipped GPUI
## window (codetracer-pm GUI/About-Dialog.md): the Help folder ends with the
## item, choosing it shows the shared About model over the window — the
## Version and Build fields, then the Licenses section — and Escape closes it.
##
## Run (needs `build/bin/codetracer-gpui` and the `isonim-gpui` shim):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/gpui/tests/test_gpui_about_window.nim
##
## Every case runs the shipped binary over an Edit window
## (`--edit --report-window-plan --window-ops=…`) and reads the plan it drew:
## its own menu, its own content overlay, the notices file its build found.
## No mocks.

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ../../../common/assertion_tally
import ./gpui_child_env
import host/native_notices   # the shipped notices, as the window reads them

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 14

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  W = 1440
  H = 900

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")

proc windowPlan(ops: string; trace: var string): JsonNode =
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let state = createTempDir("gpui-about-", "")
  defer: removeDir(state)
  createDir(state / "project")
  writeFile(state / "project" / "main.py", "x = 1\n")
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
  args.add state / "project" / "main.py"
  let errFile = genTempPath("gpui-about-", ".err")
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)),
             bin] & args, env = env, workingDir = state, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  trace = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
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

proc textOf(n: JsonNode): string =
  if n{"kind"}.getStr == "TextNode": return n{"text"}.getStr
  for c in n{"children"}.getElems:
    let t = textOf(c)
    if t.len > 0:
      if result.len > 0: result.add "\n"
      result.add t

proc menuLabels(plan: JsonNode): seq[string] =
  for n in plan.nodesWith("data-ct-menu-item"):
    result.add n.attr("data-ct-menu-item")

suite "Help > About CodeTracer in the GPUI window":
  test "the Help folder ends with About CodeTracer":
    var t = ""
    let labels = windowPlan("menu:Help", t).menuLabels
    checkpoint labels.join(" | ")
    ck labels.len >= 2
    ck labels.len >= 2 and labels[^1] == "About CodeTracer"
    ck "Report a Problem..." in labels

  test "choosing it shows the version, the build and the licenses":
    var t = ""
    let plan = windowPlan("menu:Help,menuitem:About CodeTracer", t)
    var boxes: seq[JsonNode]
    for n in plan.nodesWith("data-ct-event-content"):
      if n.attr("data-ct-event-content") == "About CodeTracer": boxes.add n
    ck boxes.len == 1
    let text = if boxes.len == 1: boxes[0].textOf else: ""
    checkpoint text
    ck "About CodeTracer" in text
    ck "Version: " in text
    ck "Build:   GPUI · " in text
    ck "Licenses" in text
    # The first notices of the shipped file, under the heading.
    ck " — " in text
    let shipped = loadNotices()
    ck shipped.problem == "" and shipped.entries.len > 0
    # The first shipped component's heading: the window was handed the
    # notices, not an empty Licenses section.
    ck shipped.entries.len > 0 and disclosureHeading(shipped.entries[0]) in text
    ck "gesture content About CodeTracer" in t

  test "Escape closes it":
    var t = ""
    let plan = windowPlan("menu:Help,menuitem:About CodeTracer,key:escape", t)
    var open = 0
    for n in plan.nodesWith("data-ct-event-content"):
      if n.attr("data-ct-event-content") == "About CodeTracer": inc open
    ck open == 0
    ck "gesture content About CodeTracer" in t

whenEveryTestRan "the declared count was reached":
  check countedAssertions == ExpectedAssertions
