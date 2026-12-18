## test_m2_async_calltrace_gpui_plan.nim — the M2 async Call Trace in the
## SHIPPED GPUI binary: its window's own root builder and its own pointer and
## key handlers (`--report-window-plan --window-ops=…`), a real `replay-server`
## and a real recording (the patched Godot engine's GDScript coroutine
## recording, copied to a scratch folder first: the engine writes its link
## cache beside the trace).
##
## What it proves, each through the window's production handlers:
## * the async links load on their own: the Physical / Logical toggle is
##   drawn without anything asking for them;
## * a connector (`click:asynclink:<id>-forward`) follows its link;
## * Step Into Async (`debugger.step-into-async`, bound by the user's
##   `keybindings.json`) moves, and one with nothing to follow says why;
## * the toggle (`click:ctmode:logical`) draws the Logical rows, and a click
##   on a Logical row (`click:logical:<i>`) goes to that row's call.
##
## No mocks: the shipped binary, a real recording, a real `replay-server`.

import replay_prerequisite
import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ./gpui_child_env

const
  W = 1440
  H = 1400
  UserRows = """[
  { "key": "ctrl+alt+k", "command": "debugger.step-into-async" },
  { "key": "ctrl+alt+h", "command": "debugger.reverse-step-into-async" }
]
"""

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                     repo.parentDir / "isonim-gpui/rust/target/debug")

proc fixtureCopy(): string =
  let src = repo / "src/db-backend/tests/fixtures/gdscript/gf_coroutine"
  doAssert fileExists(src / "gdscript_trace.ct"),
    "committed GDScript coroutine recording missing: " & src
  result = createTempDir("m2-async-gpui-trace-", "")
  for kind, path in walkDir(src):
    if kind == pcFile and not path.endsWith("async_links.jsonl"):
      copyFile(path, result / path.extractFilename)

let gdscript = fixtureCopy()

proc run(ops: string): tuple[plan: JsonNode; trace: string] =
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin & " (just build-gpui)")
  let state = createTempDir("m2-async-gpui-plan-", "")
  writeFile(state / "keybindings.json", UserRows)
  var env = newStringTable()
  for k, v in envPairs(): env[k] = v
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env["CODETRACER_TUI_LAYOUT_DIR"] = state
  env["XDG_STATE_HOME"] = state
  env["XDG_CONFIG_HOME"] = state / "config"
  env["CODETRACER_HOME"] = state / "ct-home"
  env["CODETRACER_KEYBINDINGS"] = state / "keybindings.json"
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  let errFile = genTempPath("m2-async-gpui-plan-", ".err")
  let args = @["--report-window-plan", "--width=" & $W, "--height=" & $H,
               "--window-ops=" & ops, gdscript]
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)), bin] & args,
    env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  result.trace = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  removeDir(state)
  if rc != 0:
    checkpoint(result.trace)
    raise newException(IOError, "the window plan run failed (" & ops & ")")
  result.plan = parseJson(output)

suite "M2 async Call Trace on GPUI":
  test "the links load by themselves: the mode toggle is drawn":
    let r = run("wait:2000")
    check "data-calltrace-mode-toggle" in $r.plan
    check "\"0-forward\"" in $r.plan     # the `work` row's `↗` connector

  test "a connector follows its link, and back":
    let r = run("wait:2000,click:asynclink:0-forward:left,wait:1000," &
                "click:asynclink:0-reverse:left,wait:1000")
    if "async link 0 tick=13" notin r.trace: checkpoint(r.trace)
    check "async link 0 tick=13" in r.trace
    check "async link 0 tick=5" in r.trace

  test "Step Into Async moves, and one with nothing to follow says why":
    let r = run("wait:2000,key:h:control+alt,wait:800," &
                "click:asynclink:0-forward:left,wait:1000," &
                "key:h:control+alt,wait:1000")
    if "operation debugger.reverse-step-into-async" notin r.trace:
      checkpoint(r.trace)
    check "operation debugger.reverse-step-into-async" in r.trace
    # From the first stop (tick 0) nothing was registered before it.
    check "async notice: Step Into Async:" in r.trace
    # From the resumed `work` (13), reverse goes back to the `await` (5).
    check "control reverse-step-into-async tick=5" in r.trace

  test "Logical mode, and a Logical row's click goes to its call":
    let r = run("wait:2000,click:asynclink:0-forward:left,wait:1000," &
                "click:ctmode:logical:left,wait:800," &
                "click:logical:0:left,wait:1000")
    check "calltrace mode logical" in r.trace
    check "data-logical-row" in $r.plan
    check "⇣ await → work" in $r.plan
    if "calltrace logical #0 tick=0" notin r.trace: checkpoint(r.trace)
    check "calltrace logical #0 tick=0" in r.trace
