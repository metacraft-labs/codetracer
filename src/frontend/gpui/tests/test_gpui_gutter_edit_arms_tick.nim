## test_gpui_gutter_edit_arms_tick.nim — CTFEAT-M5: a keystroke in a GPUI
## Edit window ARMS the window's tick for the editor gutter's debounce.
##
## GPUI has one tick (`armHoverTick`), shared by every activity. The gutter's
## re-diff is due a debounce after an edit; a key that drew the edit without
## arming the tick left that re-diff waiting for whatever woke the loop next —
## a pointer move, or the VCS refresh five seconds later. `editKey` now arms
## it as it redraws (`armGutterAfterEdit`).
##
## Read from the SHIPPED BINARY's own record: `codetracer-gpui --edit
## <file> --edit-keys=<key> --report-plan` with the gesture trace on, a real
## git repository, the key delivered through the shim's focus dispatch. The
## trace must show, once the key arrived, the tick armed for the gutter
## (`tick armed -1<ms>`: the gutter's arming, `-1000 - wait`). Falsified by
## removing the `armGutterAfterEdit()` call in `editKey`: the key's run then
## records no gutter arming after the key (measured 2026-12-18).
##
## Run (needs `just build-gpui`):
##   nim c -r --path:src/frontend/viewmodel src/frontend/gpui/tests/test_gpui_gutter_edit_arms_tick.nim

import std/[os, osproc, sequtils, streams, strtabs, strutils, tempfiles, unittest]
import ../../../common/assertion_tally

import ./gpui_child_env

const ExpectedAssertions = 9

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")

proc git(dir: string; args: varargs[string]) =
  var line = "git -C " & quoteShell(dir)
  for a in args: line.add " " & quoteShell(a)
  let (output, rc) = execCmdEx(line)
  doAssert rc == 0, output

proc run(file, stateDir: string; keys: string): (int, seq[string]) =
  var args = @["--edit", "--report-plan", "--width=1280", "--height=800"]
  if keys.len > 0: args.add "--edit-keys=" & keys
  args.add file
  let env = gpuiChildEnv(shimDir, stateDir)
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  env["CODETRACER_GPUI_EDIT_TRACE"] = "1"
  env["CODETRACER_GUTTER_LSP"] = "0"
  let p = startProcess("/bin/sh", args = @["-c", gpuiRunScript("2>&1"), bin] & args,
                       env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  var lines: seq[string] = @[]
  for l in output.splitLines():
    if l.startsWith("gesture ") or l.startsWith("edit-key ") or
       l.startsWith("codetracer-gpui: gutter "):
      lines.add l
  (rc, lines)

proc gutterArmingsAfterKey(lines: seq[string]): int =
  ## The gutter's tick armings recorded once the key arrived: from the
  ## router's line for it (`gesture edit key …`, before the edit is applied;
  ## the `edit-key` cost line is written after the redraw and its arming).
  var afterKey = false
  for l in lines:
    if l.startsWith("gesture edit key ") or l.startsWith("edit-key "):
      afterKey = true
    elif afterKey and l.startsWith("gesture tick armed -1"):
      inc result

suite "CTFEAT-M5: a GPUI keystroke arms the gutter's tick":
  test "the key's edit arms the tick for the gutter's debounce":
    ck fileExists(bin)
    let dir = createTempDir("gutter-arm-", "")
    defer: removeDir(dir)
    let project = dir / "project"
    createDir(project)
    let file = project / "vault.nim"
    writeFile(file, "proc a(): int =\n  1\n")
    git(project, "init", "-q", "-b", "main")
    git(project, "-c", "user.email=t@t", "-c", "user.name=t", "add", "vault.nim")
    git(project, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "base")

    let (rc, lines) = run(file, dir / "state", "shift-q")
    checkpoint(lines.join("\n"))
    ck rc == 0
    ck lines.anyIt(it.startsWith("edit-key "))
    ck gutterArmingsAfterKey(lines) >= 1
    # The gutter then settled on the edited buffer: the typed line differs
    # from HEAD.
    let report = lines.filterIt(it.startsWith("codetracer-gpui: gutter "))
    ck report.len == 1
    ck "synced=true" in report[0]
    ck "vcs-hunks=0" notin report[0]

    # CONTROL: the same window with no key — the file as committed — has a
    # clean, settled gutter, so the hunk above is the key's.
    let (rc2, idle) = run(file, dir / "state2", "")
    ck rc2 == 0
    ck idle.anyIt(it.startsWith("codetracer-gpui: gutter ") and
                  "vcs-hunks=0" in it)

  whenEveryTestRan "every assertion ran":
    echo "CHECKS: ", countedAssertions
    check countedAssertions == ExpectedAssertions
