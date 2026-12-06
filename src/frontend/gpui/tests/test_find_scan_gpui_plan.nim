## test_find_scan_gpui_plan.nim — the in-document find's bounded scan
## (Find-And-Incremental-Search.md §3.11) in the GPUI window, read off the
## SHIPPED binary's window plan (`codetracer-gpui --report-window-plan
## --window-ops=…`) over a folder window (`--edit`) whose one file is larger
## than a keystroke's scan budget:
##
##   * right after the query is typed the count is partial (`i of n+`,
##     `? of n+`): the keystroke searched only its budget, so the file really
##     is past it and the case below measures the continuation, not a
##     keystroke that happened to finish;
##   * after `wait:` (the window's ticks, as a scripted run has them) the
##     window has carried the scan on to the end of the file a frame at a
##     time, and the widget's count is exact: `k of N`, N the query's
##     occurrences in the file.
##
## No mocks: the binary and the folder on disk are the product's.

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ../../../common/assertion_tally

import ./gpui_child_env
import ../app/leaves   # the widget's attribute name

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 4

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  W = 1440
  H = 1000
  Lines = 80_000
  Every = 800
  Query = "zebra"

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")

proc bigText(): string =
  ## About 1.5 MB, three keystroke budgets: a `zebra` on every 800th line.
  for i in 1 .. Lines:
    if i mod Every == 0: result.add "zebra_" & $i & " = " & $i & "\n"
    else: result.add "value_" & $i & " = " & $i & "\n"

let text = bigText()
let occurrences = text.count(Query)

proc folder(): string =
  result = createTempDir("find-scan-folder-", "")
  writeFile(result / "big.py", text)

proc windowPlan(ops, project: string): JsonNode =
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let state = createTempDir("find-scan-gpui-", "")
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env["CODETRACER_TUI_LAYOUT_DIR"] = state
  env["XDG_STATE_HOME"] = state
  env["XDG_CONFIG_HOME"] = state / "config"
  env["CODETRACER_HOME"] = state / "ct-home"
  env["CODETRACER_KEYBINDINGS"] = state / "keybindings.json"
  let args = @["--edit", "--report-window-plan", "--width=" & $W,
               "--height=" & $H, "--keymap=cua", "--window-ops=" & ops,
               project]
  let errFile = genTempPath("find-scan-gpui-", ".err")
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)), bin] & args,
    env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  let trace = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  removeDir(state)
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & trace)
    raise newException(IOError, "the window plan run failed (" & ops & ")")
  parseJson(output)

proc widgetCount(plan: JsonNode): string =
  ## The find widget's `data-ct-find-count`, "" when there is no widget.
  proc walk(n: JsonNode): string =
    if n.kind != JObject: return ""
    if n{"attributes"}.kind == JObject and
       n["attributes"].hasKey(FindWidgetAttribute):
      return n["attributes"]{"data-ct-find-count"}.getStr
    for c in n{"children"}.getElems:
      let got = walk(c)
      if got.len > 0: return got
    ""
  walk(plan)

suite "the bounded scan in the GPUI window (§3.11)":

  test "a keystroke counts only its budget; the window's frames finish it":
    let dir = folder()
    defer: removeDir(dir)
    ck occurrences == Lines div Every
    let typed = windowPlan("key:f:control,type:" & Query, dir).widgetCount
    checkpoint "after typing: " & typed
    # The keystroke stopped inside the file: the count is not final
    # (`i of n+`, `? of n+`, `? of ?`).
    ck typed.endsWith("+") or typed.endsWith("?")
    let waited = windowPlan("key:f:control,type:" & Query & ",wait:5000",
                            dir).widgetCount
    checkpoint "after the window's frames: " & waited
    ck waited.endsWith(" of " & $occurrences)
    let k = waited.split(" of ")[0]
    ck k.len > 0 and k.allCharsInSet(Digits) and
       parseInt(k) in 1 .. occurrences

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
