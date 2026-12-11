## test_find_replace_gpui_plan.nim — the find widget's replace row, Replace,
## Replace All, Select All Matches, Preserve Case and the remembered queries
## (Find-And-Incremental-Search.md §3.8, §3.9) in GPUI's folder window, read
## off the SHIPPED binary's window plan (`codetracer-gpui --edit
## --report-window-plan --window-ops=…`: the window's own key handlers, the
## widget's attributes and the gesture trace).
##
## Every key here goes through the window's router into the shared
## `find_vm.FindVM`; the widget is drawn from it. The desktop widget's replace
## row — its field, Replace, All — is the reference the row mirrors.
##
## The widget is the shared `find_widget_view`, and the operations are the
## shared `find_dispatch`'s, as on zgui. Also held here: CUA follows VS Code
## (OQ-F8) — a query with no match leaves the selection on the last match,
## and `Escape` on an empty field only closes — and the replace row carries
## VS Code's Preserve Case toggle, `AB` (OQ-F9).
##
## Under Emacs the row opens on `Alt+%` (`query-replace`, Emacs-Keymap.md
## §3.6). Its find layer binds `Enter` in the find field only (isearch's
## exit), so `Enter` in the replace field is that field's own key — which the
## desktop widget answers with Replace, and so must this one: it used to
## close the session and replace nothing.
##
## No mocks: the binary, the engine and the folder on disk are the product's.

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles,
            unittest]
import ../../../common/assertion_tally

import ./gpui_child_env
import ../app/leaves   # the widget's attribute names

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 31

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  W = 1440
  H = 1000
  FolderText = "def area(width, height):\n" &
               "    return width * height\n" &
               "\n" &
               "def perimeter(width, height):\n" &
               "    return 2 * (width + height)\n" &
               "\n" &
               "print(area(3, 4), perimeter(3, 4))\n"

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")

proc windowPlan(ops: string; trace: var string; keymap = "cua"): JsonNode =
  ## The folder window's plan after `ops`, over a one-file folder.
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let project = createTempDir("find-replace-folder-", "")
  writeFile(project / "shapes.py", FolderText)
  let state = createTempDir("find-replace-gpui-", "")
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env["CODETRACER_TUI_LAYOUT_DIR"] = state
  env["XDG_STATE_HOME"] = state
  env["XDG_CONFIG_HOME"] = state / "config"
  env["CODETRACER_HOME"] = state / "ct-home"
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  env["CODETRACER_KEYBINDINGS"] = state / "keybindings.json"
  let args = @["--edit", "--report-window-plan", "--width=" & $W,
               "--height=" & $H, "--keymap=" & keymap,
               "--window-ops=" & ops, project]
  let errFile = genTempPath("find-replace-gpui-", ".err")
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)),
             bin] & args, env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  trace = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  removeDir(state)
  removeDir(project)
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & trace)
    raise newException(IOError, "the window plan run failed (" & ops & ")")
  parseJson(output)

proc attr(n: JsonNode; name: string): string =
  let a = n{"attributes"}
  if a != nil and a.kind == JObject: a{name}.getStr else: ""

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  proc walk(n: JsonNode; acc: var seq[JsonNode]) =
    if n.kind != JObject: return
    if n{"attributes"}.kind == JObject and n["attributes"].hasKey(attribute):
      acc.add n
    for c in n{"children"}.getElems: walk(c, acc)
  walk(plan, result)

proc widget(plan: JsonNode): JsonNode =
  let w = plan.nodesWith(FindWidgetAttribute)
  if w.len == 1: w[0] else: newJObject()

proc lastFind(trace: string): string =
  ## The window's last `find …` trace line.
  for line in trace.splitLines:
    if line.startsWith("gesture find open="): result = line["gesture ".len .. ^1]

proc field(line, name: string): string =
  let at = line.find(name & "=")
  if at < 0: return ""
  let rest = line[at + name.len + 1 .. ^1]
  let stop = rest.find(" ")
  if stop < 0: rest else: rest[0 ..< stop]

proc toggles(plan: JsonNode): seq[string] =
  for n in plan.nodesWith("data-ct-find-toggle"):
    result.add n.attr("data-ct-find-toggle")

proc hasGesture(trace, text: string): bool =
  for line in trace.splitLines:
    if line == "gesture " & text: return true
  false

suite "the replace row (folder window, CUA)":
  test "Ctrl+H shows the row; a second Ctrl+H gives its field the keys":
    var t1, t2: string
    let open = windowPlan("key:h:control,type:area", t1)
    ck open.widget.attr("data-ct-find-field") == "area"
    ck open.widget{"attributes"} != nil and
         open.widget["attributes"].hasKey("data-ct-replace-field")
    ck open.widget.attr("data-ct-find-focus") == "find"
    ck open.widget.attr("data-ct-find-count") == "1 of 2"
    let typed = windowPlan("key:h:control,type:area,key:h:control,type:size", t2)
    ck typed.widget.attr("data-ct-find-focus") == "replace"
    ck typed.widget.attr("data-ct-replace-field") == "size"
    ck typed.widget.attr("data-ct-find-field") == "area"   # the query kept

  test "Enter in the replace field replaces one and moves on":
    var t: string
    let plan = windowPlan("key:h:control,type:area,key:h:control,type:size," &
                          "key:enter", t)
    ck plan.widget.attr("data-ct-find-count") == "1 of 1"

  test "Ctrl+Alt+Enter replaces every match at once":
    var t: string
    let plan = windowPlan("key:h:control,type:width,key:h:control,type:w," &
                          "key:enter:control+alt", t)
    ck t.hasGesture("find: replaced 4")
    ck plan.widget.attr("data-ct-find-count") == "no matches"

  test "the replace row carries VS Code's Preserve Case toggle; Alt+P flips it":
    var t0, t: string
    let off = windowPlan("key:h:control,type:area", t0)
    ck off.toggles == @["Aa", "ab", ".*", "\u2261", "AB", "Replace", "All"]
    ck off.widget.attr("data-ct-preserve-case") == "off"
    let plan = windowPlan("key:h:control,type:area,key:h:control,key:p:alt", t)
    ck plan.widget.attr("data-ct-preserve-case") == "on"
    # Without the replace row there is no Preserve Case toggle.
    var t2: string
    let find = windowPlan("key:f:control,type:area", t2)
    ck "AB" notin find.toggles

  test "Alt+Enter selects every match and closes":
    var t: string
    let plan = windowPlan("key:f:control,type:height,key:enter:alt", t)
    ck t.hasGesture("find: selected 4")
    ck plan.nodesWith(FindWidgetAttribute).len == 0

suite "the replace row (folder window, Emacs)":
  test "Alt+% shows the row; a second Alt+% gives its field the keys":
    var t1, t2: string
    let open = windowPlan("key:%:alt,type:area", t1, keymap = "emacs")
    ck open.widget{"attributes"} != nil and
         open.widget["attributes"].hasKey("data-ct-replace-field")
    ck open.widget.attr("data-ct-find-focus") == "find"
    ck open.widget.attr("data-ct-find-count") == "1 of 2"
    let typed = windowPlan("key:%:alt,type:area,key:%:alt,type:size", t2,
                           keymap = "emacs")
    ck typed.widget.attr("data-ct-find-focus") == "replace"
    ck typed.widget.attr("data-ct-replace-field") == "size"

  test "Enter in the replace field replaces one and moves on, as the desktop's":
    var t: string
    let plan = windowPlan("key:%:alt,type:area,key:%:alt,type:size," &
                          "key:enter", t, keymap = "emacs")
    # Still open, the replace field still has the keys: a replace, not
    # isearch's exit.
    ck t.lastFind.field("open") == "true"
    ck plan.widget.attr("data-ct-find-focus") == "replace"
    # The first `area` is `size` now; the second, the only one left, is the
    # current match (`size` is as long as `area`, so it has not moved).
    ck plan.widget.attr("data-ct-find-count") == "1 of 1"
    let second = FolderText.rfind("area")
    ck t.lastFind.field("selection") == $second & "-" &
                                          $(second + "area".len)

suite "remembered queries (folder window, CUA)":
  test "Up in the field gives back an earlier query":
    var t: string
    let plan = windowPlan("key:f:control,type:perimeter,key:enter," &
                          "key:escape,key:f:control,type:x,key:up", t)
    ck plan.widget.attr("data-ct-find-field") == "perimeter"
    # `Enter` walked to the second `perimeter` and `Escape` kept it, so the
    # reopened session's origin is there.
    ck plan.widget.attr("data-ct-find-count") == "2 of 2"

suite "CUA follows VS Code (OQ-F8; folder window)":
  test "a query with no match leaves the selection on the last match":
    var t: string
    let plan = windowPlan("key:f:control,type:perimeter,type:zz,key:escape," &
                          "key:f:control", t)
    # Reopened, Ctrl+F seeds from the selection: still the `perimeter` the
    # query found before it stopped matching, not the word at the origin.
    ck plan.widget.attr("data-ct-find-field") == "perimeter"

  test "Escape on an empty field only closes":
    var t1, t2: string
    discard windowPlan("key:f:control,type:height,key:escape", t1)
    let kept = t1.lastFind.field("selection")
    ck kept == $FolderText.find("height") & "-" &
               $(FolderText.find("height") + "height".len)
    discard windowPlan("key:f:control,type:height,key:escape,key:f:control," &
                       "key:backspace,key:escape", t2)
    ck t2.lastFind.field("open") == "false"
    ck t2.lastFind.field("selection") == kept

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
