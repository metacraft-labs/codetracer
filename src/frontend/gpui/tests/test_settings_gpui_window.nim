## test_settings_gpui_window.nim — CTFEAT-M6, the Settings tab IN THE SHIPPED
## GPUI WINDOW: opened with its key, driven from the keyboard through the
## window's own key handler (`editKey` -> `settingsKey` -> the router ->
## `settings_leaf.settingsKey`), its edits written to a real `config.toml` and
## `keybindings.json` in a scratch `CODETRACER_HOME`, closed with `Escape`,
## and the editor back with its own tab label and its document untouched by
## the keys typed while Settings was shown.
##
## Run (needs `build/bin/codetracer-gpui` and the `isonim-gpui` shim):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/gpui/tests/test_settings_gpui_window.nim
##
## Every case runs the binary over an Edit window (`--edit
## --report-window-plan --window-ops=…`): the window's own handlers, its own
## configuration reader and writer, its own state root. No mocks.

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ./gpui_child_env

const
  W = 1440
  H = 900
  Text = "x = 1\ny = 2\n"
  Secret = "sk-SECRET-123"

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")

type Run = object
  state, project, configDir: string

proc newRun(configToml = ""; text = Text): Run =
  result.state = createTempDir("gpui-settings-", "")
  result.project = result.state / "project"
  result.configDir = result.state / "ct-home" / "config"
  createDir(result.project)
  createDir(result.configDir)
  writeFile(result.project / "main.py", text)
  if configToml.len > 0:
    writeFile(result.configDir / "config.toml", configToml)

proc configToml(run: Run): string =
  let f = run.configDir / "config.toml"
  if fileExists(f): readFile(f) else: ""

proc keybindings(run: Run): string =
  let f = run.configDir / "keybindings.json"
  if fileExists(f): readFile(f) else: ""

proc windowPlan(run: Run; ops: string; trace: var string): JsonNode =
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let env = gpuiChildEnv(shimDir, run.state)
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  # The child's CodeTracer state is this run's (gpuiChildEnv sets the same
  # CODETRACER_HOME; named here too so the home-redirect sweep sees it), and
  # XDG_CONFIG_HOME is pointed away from the developer's as well.
  env["CODETRACER_HOME"] = run.state / "ct-home"
  env["XDG_CONFIG_HOME"] = run.state / "xdg-config"
  var args = @["--edit", "--report-window-plan", "--width=" & $W,
               "--height=" & $H]
  if ops.len > 0: args.add "--window-ops=" & ops
  args.add run.project / "main.py"
  let errFile = genTempPath("gpui-settings-", ".err")
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)), bin] & args,
    env = env, workingDir = run.state, options = {})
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
  if n.hasKey("attributes") and n["attributes"].kind == JObject:
    n["attributes"]{name}.getStr
  else: ""

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  proc walk(n: JsonNode; acc: var seq[JsonNode]) =
    if n.kind != JObject: return
    if n.hasKey("attributes") and n["attributes"].kind == JObject and
       n["attributes"].hasKey(attribute):
      acc.add n
    for c in n{"children"}.getElems: walk(c, acc)
  walk(plan, result)

proc planText(n: JsonNode): string =
  ## Every text in the plan, one per line.
  if n.kind == JObject:
    for k in ["text", "textContent"]:
      if n.hasKey(k) and n[k].kind == JString:
        result.add n[k].getStr & "\n"
    for c in n{"children"}.getElems: result.add planText(c)
  elif n.kind == JArray:
    for c in n.getElems: result.add planText(c)

proc settingsRoot(plan: JsonNode): JsonNode =
  for n in plan.nodesWith("data-ct-settings-category"):
    return n
  nil

proc traced(trace, prefix: string): seq[string] =
  for line in trace.splitLines:
    if line.startsWith("gesture " & prefix):
      result.add line["gesture ".len .. ^1]

proc rowText(plan: JsonNode; line: int): string =
  for n in plan.nodesWith("data-ct-row"):
    if n.attr("data-ct-row") == $line and n.attr("data-ct-sticky-line").len == 0:
      result.add planText(n).replace("\n", "")

proc editorTabText(plan: JsonNode): string =
  ## The editor's tab in its strip: the label it is drawn with.
  for n in plan.nodesWith("data-ct-tab-pane"):
    if n.attr("data-ct-tab-pane") == "editor":
      return planText(n).strip()
  "<no editor tab>"

proc rowsOf(plan: JsonNode; line: int): int =
  ## How many display rows the editor draws `line` on.
  for n in plan.nodesWith("data-ct-row"):
    if n.attr("data-ct-row") == $line and n.attr("data-ct-sticky-line").len == 0:
      inc result

proc backspaces(n: int): string =
  for i in 0 ..< n:
    result.add ",key:backspace"

suite "CTFEAT-M6: the Settings tab in the GPUI window":

  test "Ctrl+, opens it over the editor, which keeps its keys from the editor":
    let run = newRun()
    defer: removeDir(run.state)
    var t = ""
    let plan = run.windowPlan("key:comma:control,type:z", t)
    let root = plan.settingsRoot()
    check not root.isNil
    check t.traced("settings opened").len == 1
    # The `z` typed went to the page (type-to-search), not into main.py.
    check t.traced("settings key z").len == 1
    check not root.isNil and root.attr("data-ct-settings-search") == "z"
    check "z" notin plan.rowText(1)
    check "x = 1" in plan.rowText(1)
    check plan.editorTabText() == "Settings"

  test "keyboard: a bool and a string saved to config.toml, a shortcut " &
       "to keybindings.json, Escape closes and the editor is back":
    let run = newRun()
    defer: removeDir(run.state)
    var t = ""
    let ops = @[
      "key:comma:control",
      # Search for the bool, leave the search on its row, toggle it.
      "key:/", "type:insertSpaces", "key:enter", "key:space",
      # Search for the string, edit it.
      "key:/" & backspaces(12), "type:agentHarbor.model",
      "key:enter", "key:enter", "type:m1", "key:enter",
      # Clear the search, go to Keyboard Shortcuts (Left from Appearance
      # wraps to Advanced; one more is Keyboard Shortcuts).
      "key:/" & backspaces(25), "key:enter",
      "key:home", "key:left", "key:left",
      # The first shortcut row: record Alt+F8, save it.
      "key:down", "key:down", "key:enter", "key:f8:alt", "key:enter",
      # A character while Settings is shown (it starts a search), then
      # Escape (ends the search), Escape (closes the tab).
      "type:q", "key:escape", "key:escape",
      ].join(",")
    let plan = run.windowPlan(ops, t)
    let cfg = run.configToml()
    checkpoint(cfg)
    check "insertSpaces = false" in cfg
    check "model = \"m1\"" in cfg
    let kb = run.keybindings()
    checkpoint(kb)
    check "Alt+F8" in kb
    # Closed: no page drawn, the editor's tab names its file again, and the
    # document never saw a key typed while Settings was shown.
    check plan.settingsRoot().isNil
    check t.traced("settings closed").len == 1
    check plan.editorTabText().endsWith("main.py")
    check plan.rowText(1).endsWith("x = 1")
    check "q" notin plan.rowText(1) and "m1" notin plan.rowText(1)

  test "word wrap set on the Settings tab applies to the editor at once":
    const Long = "s = \"alpha bravo charlie delta echo foxtrot golf hotel " &
                 "india juliet kilo lima mike november oscar papa quebec\""
    let run = newRun("[editor]\nwordWrapColumn = 40\n", "x = 1\n" & Long & "\n")
    defer: removeDir(run.state)
    var t = ""
    check run.windowPlan("", t).rowsOf(2) == 1
    # Search the setting, then Enter twice cycles off -> on -> wordWrapColumn.
    let plan = run.windowPlan("key:comma:control,key:/,type:editor.wordWrap," &
                              "key:enter,key:enter,key:enter,key:escape", t)
    checkpoint(run.configToml())
    check "wordWrap = \"wordWrapColumn\"" in run.configToml()
    check plan.settingsRoot().isNil
    check plan.rowsOf(2) >= 2

  test "the API key is never drawn":
    let run = newRun("[agentHarbor]\napiKey = \"" & Secret & "\"\n")
    defer: removeDir(run.state)
    var t = ""
    # Appearance -> ... -> Agent & Sharing is five categories right.
    let plan = run.windowPlan("key:comma:control,key:right,key:right,key:right," &
                              "key:right,key:right", t)
    let root = plan.settingsRoot()
    check not root.isNil and root.attr("data-ct-settings-category") == "agent-sharing"
    let text = planText(plan)
    check "agentHarbor.apiKey" in text
    check Secret notin text
    check Secret notin t

  test "File > Close Current File closes the Settings tab":
    let run = newRun()
    defer: removeDir(run.state)
    var t = ""
    let plan = run.windowPlan("menu:File,menuitem:Settings...,menu:File," &
                              "menuitem:Close Current File", t)
    check t.traced("settings opened").len == 1
    check plan.settingsRoot().isNil
    check plan.editorTabText().endsWith("main.py")

  test "Ctrl+W closes the Settings tab, not the window's tab":
    let run = newRun()
    defer: removeDir(run.state)
    var t = ""
    let plan = run.windowPlan("key:comma:control,key:w:control", t)
    check plan.settingsRoot().isNil
    check plan.editorTabText().endsWith("main.py")
    check t.traced("settings closed").len == 1
    check "x = 1" in plan.rowText(1)

  test "the old keymap preference moves into config.toml once":
    let run = newRun()
    defer: removeDir(run.state)
    writeFile(run.state / "keymap", "vim\n")
    var t = ""
    discard run.windowPlan("", t)
    checkpoint(t)
    check "keymap = \"vim\"" in run.configToml()
