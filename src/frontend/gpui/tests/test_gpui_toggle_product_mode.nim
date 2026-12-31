## test_gpui_toggle_product_mode.nim — **`Ctrl+F5` (`session.toggle-product-mode`)
## switches a GPUI replay tab to Edit mode and back**, as the desktop's
## `toggleMode` and the terminal's `kaToggleProductMode` switch a session
## (Mode-Transitions.md §1, §2, §5, §6).
##
## The shipped `codetracer-gpui` (`just build-gpui`) on the real `calc`
## recording, a real `replay-server`, run from a one-file project folder (its
## working directory, the root the terminal's `ct replay` edits), with
## `--report-window-plan`: `--window-ops` keys dispatched through the
## window's own key handlers, the window then printed as a plan. Asserted:
##
##   * THE CONTROL: with no `Ctrl+F5`, the replay tab is in Debug mode — the
##     call trace's tab is drawn, Edit mode's Build Output is not, and the
##     project's file is on no screen;
##   * `Ctrl+F5` reaches the operation through the keymap and the window
##     performs it: the tab shows the Edit arrangement over the working
##     directory, in the same tab (no Welcome or folder tab is opened), with
##     the project's file in an editor a typed key changes (§5a);
##   * `Ctrl+F5` again shows the replay, and the edit is neither saved nor
##     lost: three round trips later the unsaved text is on screen again
##     (§5, §6) and the file on disk is as it was;
##   * the replay toolbar (the transport controls and the tool buttons) is
##     drawn in Debug mode and not in Edit mode (§3);
##   * an empty project switches all the same, saying "— 0 file(s)", as the
##     terminal's first switch does;
##   * Reset keeps the tab's mode state: after a Reset the restarted session's
##     next `Ctrl+F5` shows the unsaved Edit-mode text the old one kept;
##   * two replay tabs in Edit mode over the same folder edit ONE buffer;
##     closing one keeps it, and the last one leaving releases it;
##   * Ctrl+PageDown shows the session it steps to, in its mode;
##   * a folder tab and a session in Edit mode over the same folder edit ONE
##     buffer, and whichever closes first, the other keeps it; the last one
##     releases it once, and the next switch opens the file afresh (no
##     released buffer is shown again);
##   * the same holds for a folder tab over a folder NESTED in the session's
##     root, and for one typed through a symbolic link to it: each file has
##     one buffer, which lives until the last root using it is gone;
##   * Stop over a session whose root holds the folder of a recording of the
##     user's own (`ct record` under the case's CODETRACER_HOME): the folder
##     tab Stop opens keeps the buffer edited under it, unsaved, and the one
##     outside it is released once; nothing is written. A recording not of
##     the user's own: Stop refuses the folder and releases the buffers;
##   * a project file that is a link (even to outside the project) is one
##     buffer, however it is reached;
##   * a problem's file named through `..` finds the buffer already open; a
##     `..` after a linked folder steps out of where the link led, as the
##     system reads it; a path through a link from outside into the project
##     finds the project's file;
##   * an empty project's Edit mode is not a dead end: a file created from
##     the Files pane opens in the editor and takes keys, and a CI log opens
##     there; a project whose first file cannot be read does not say it has
##     no source files;
##   * a CI log pressed in the replay tab says it opens in Edit mode's editor
##     and names the key that switches, from the keymap — and following that
##     advice, the same press opens the log.
##
## No mocks but the stand-in `ct` the CI case answers `ct ci` with (the
## shapes `test_native_ci_host` pins). A missing prerequisite fails by name.

import replay_prerequisite
import ../../../common/assertion_tally
import ../../tui/tests/fixtures/fixture_provider
import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ./gpui_child_env

import ../../test_support/ct_ci_declared_flags

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 153

const
  StateDirEnvVar = "CODETRACER_TUI_LAYOUT_DIR"
  W = 1600
  H = 1000
  ProjectFile = "main.py"
  ProjectText = "print('toggled into edit mode')\n"
    ## Text the `calc` recording's source does not hold, so its presence on
    ## screen is the project's file, not the recording's.
  AppFile = "app.py"
  AppText = "def double(n):\n    return n * 2\n\nprint(double(21))\n"
    ## The program recorded as the case's own (`recordOwn`).
  NotOwn = "This recording was not made by ct record on this machine"
    ## `recording_runs.EditFolderNotOwnMessage`'s opening words.
  NestedFile = "x.py"
  NestedText = "print('nested file')\n"
  ToggleKey = "key:f5:control"
  Unavailable = "`session.toggle-product-mode` (Toggle Debug / Edit Mode) " &
                "is not available in this window"
    ## `runWindowOperation`'s words for an operation the window does not
    ## perform: what `Ctrl+F5` said here before the window performed it.
  CiNote = "a CI log opens in Edit mode's editor; Ctrl+F5 switches to " &
           "Edit mode"
    ## `gpui/main.ciLogNeedsEditModeNote` under CUA, spelled again — the
    ## terminal's `CiLogNeedsEditModeReason` word for word.
  RunId = "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60"
  RunLogUri = "ct-ci://run/" & RunId & "/log"
  WhoamiJson = """{
  "authenticated": true, "source": "mcl-env", "profile": "default",
  "baseUrl": "http://127.0.0.1:8787", "userId": "u-1",
  "email": "dev@example.test", "displayName": "Dev Example",
  "authScheme": "bearer",
  "tenants": [{"tenantId": "0193a6f2-0000-7000-8000-000000000001",
               "slug": "orbit", "displayName": "Orbit", "role": "admin"}]
}"""
  RunsJson = """{
  "tenantId": "0193a6f2-0000-7000-8000-000000000001",
  "totalCount": 1, "page": 1, "pageSize": 50,
  "items": [{
    "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
    "tenantId": "0193a6f2-0000-7000-8000-000000000001",
    "projectId": "p-1", "sequenceNumber": 142, "status": "Failed",
    "repositoryUrl": "https://git.example.test/orbit/ledger",
    "headCommitSha": "9f2c1e7a4b", "baseCommitSha": "",
    "branchName": "fix/fee-rounding", "label": "pytest",
    "processMonitoring": true, "osInfo": "", "cpuModel": "",
    "queuedAt": "2026-12-19T00:10:00Z", "startedAt": "2026-12-19T00:10:01Z",
    "finishedAt": "2026-12-19T00:10:42Z", "durationSeconds": 41,
    "exitCode": 1}]
}"""
  ProcessesJson = """{"totalProcesses": 0, "roots": []}"""
  TracesJson = """{
  "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
  "traces": []
}"""
  LogsJson = """{
  "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
  "chunks": [{"sequence": 1, "lines": [
    {"ts": "t1", "stream": "stdout", "text": "collected 3 items", "pid": 4242}]}],
  "nextSequence": 1, "isFinal": true
}"""
  Loaded = "ci:show,ci:wait,ci:row:run:" & RunId & ",ci:wait"
    ## The CI pane on screen, its runs read, the run expanded and its
    ## details (its log among them) read.

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")
let calc = absolutePath(requireFixture(fixtureSpec("calc")))

proc heredoc(json: string): string =
  "cat <<'CT_FAKE_JSON'\n" & json & "\nCT_FAKE_JSON\n"

proc fakeCtScript(): string =
  ## `ct ci --json [--org=…] <sub> …`, answered from the shapes above. It
  ## refuses every subcommand and flag `ct`'s description does not declare.
  "#!/bin/sh\n" &
  shellCtCiCheck() &
  "shift\n" &
  "check_ct_ci \"$@\"\n" &
  "case \"$sub\" in\n" &
  "  whoami)\n" & heredoc(WhoamiJson) & "  ;;\n" &
  "  runs)\n" & heredoc(RunsJson) & "  ;;\n" &
  "  processes)\n" & heredoc(ProcessesJson) & "  ;;\n" &
  "  traces)\n" & heredoc(TracesJson) & "  ;;\n" &
  "  logs)\n" & heredoc(LogsJson) & "  ;;\n" &
  "  *) echo '{\"error\": \"unknown subcommand\"}'; exit 1 ;;\n" &
  "esac\n"

proc writeProject(empty = false; nested = false): string =
  ## A project folder with one file (none when `empty`; when `nested`, one in
  ## its `src` folder instead), the window's working directory, and the
  ## stand-in `ct` beside it (not in it: the folder's listing is asserted).
  result = createTempDir("ct-gpui-toggle-mode-", "")
  createDir(result / "project")
  if nested:
    createDir(result / "project" / "src")
    writeFile(result / "project" / "src" / NestedFile, NestedText)
  elif not empty:
    writeFile(result / "project" / ProjectFile, ProjectText)
  let ct = result / "fake-ct"
  writeFile(ct, fakeCtScript())
  setFilePermissions(ct, {fpUserRead, fpUserWrite, fpUserExec})

proc windowPlan(dir, ops: string; cwd = ""; trace = ""; home = "";
                ct = ""): tuple[plan: JsonNode, trace: string] =
  ## The replay window's root after `ops`, and its gesture and edit-key
  ## trace — the binary run on `calc` (or `trace`) from `dir`'s project (or
  ## from `cwd`), its own scratch homes: `home` as its CODETRACER_HOME when
  ## given (where an own recording was made), and `ct` as its `ct` (else the
  ## stand-in).
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let project = if cwd.len > 0: cwd else: dir / "project"
  let state = createTempDir("gpui-toggle-mode-plan-", "")
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env[StateDirEnvVar] = state
  env["XDG_STATE_HOME"] = state
  env["CODETRACER_HOME"] = if home.len > 0: home else: state / "ct-home"
  env["CT_BIN"] = if ct.len > 0: ct else: dir / "fake-ct"
  env["TEST_CERTIFICATES_DIR"] = state / "certs"
  env["TEST_CERTIFICATES_SYSTEM_DIR"] = state / "certs-system"
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  env["CODETRACER_GPUI_EDIT_TRACE"] = "1"
  createDir(state / "ct-home")
  writeFile(state / "ct-home" / ".codetracer-test-home", "")
  let errFile = genTempPath("gpui-toggle-mode-plan-", ".err")
  var args = @["--report-window-plan", "--width=" & $W, "--height=" & $H]
  if ops.len > 0:
    args.add "--window-ops=" & ops
  args.add(if trace.len > 0: trace else: calc)
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)), bin] & args,
    workingDir = project, env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  result.trace = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  removeDir(state)
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & result.trace)
    raise newException(IOError, "the window plan run failed (" & ops & ")")
  result.plan = parseJson(output)

proc recordOwn(dir, program: string): tuple[trace, home, ct: string] =
  ## `program` recorded with `ct record` under a CODETRACER_HOME of the
  ## case's own (`dir`/ct-home), into `dir`/trace: a recording of the user's
  ## own, which the trace index there marks so, as Stop asks
  ## (`native_host.ownRecordingAt`). Raises naming what is missing, or why
  ## the recorder failed.
  result.ct = findCtBinary()
  if result.ct.len == 0:
    raise newException(IOError, "prerequisite missing: ct ($CT_BIN, or " &
                       "src/build-debug-repro/bin/ct)")
  result.home = dir / "ct-home"
  createDir(result.home)
  writeFile(result.home / ".codetracer-test-home", "")
  result.trace = dir / "trace"
  let command = "env -u LD_PRELOAD CODETRACER_HOME=" &
                quoteShell(result.home) & " " & quoteShell(result.ct) &
                " record -o " & quoteShell(result.trace) & " " &
                quoteShell(program)
  let (output, code) = execCmdEx(command)
  if code != 0:
    raise newException(IOError, "`ct record` failed (exit " & $code &
                       "): " & command & "\n" & output)

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  proc walk(n: JsonNode; acc: var seq[JsonNode]) =
    if n.kind != JObject: return
    if n{"attributes"}.kind == JObject and n["attributes"].hasKey(attribute):
      acc.add n
    for c in n{"children"}.getElems: walk(c, acc)
  walk(plan, result)

proc tabPanes(plan: JsonNode): seq[string] =
  ## The panes whose tabs the arrangement draws (`data-ct-tab-pane`).
  for n in plan.nodesWith("data-ct-tab-pane"):
    result.add n["attributes"]["data-ct-tab-pane"].getStr

proc toolbarButtons(plan: JsonNode): int =
  ## The replay toolbar's buttons drawn: transport controls and tools.
  plan.nodesWith("data-ct-control").len + plan.nodesWith("data-ct-tool").len

proc px(n: JsonNode; style: string): int =
  let v = n{"styles"}{style}.getStr
  if v.endsWith("px"): parseInt(v[0 ..< v.len - 2]) else: -1

proc pressOnTool(plan: JsonNode; tool: string): string =
  ## A press and release at the centre of toolbar button `tool`, where the
  ## band drew it (absolutely placed on the root), or "" when it is not drawn.
  for n in plan.nodesWith("data-ct-tool"):
    if n["attributes"]["data-ct-tool"].getStr == tool:
      let x = n.px("left") + n.px("w") div 2
      let y = n.px("top") + n.px("h") div 2
      return "press:" & $x & ":" & $y & ",release:" & $x & ":" & $y
  ""

proc rowId(plan: JsonNode; name: string): string =
  ## The id of the Files pane's row named `name` ("" when there is none).
  proc textOf(n: JsonNode): string =
    if n{"kind"}.getStr == "TextNode": return n{"text"}.getStr
    for c in n{"children"}.getElems: result.add textOf(c)
  proc walk(n: JsonNode; found: var string) =
    if n.kind != JObject or found.len > 0: return
    let a = n{"attributes"}
    if a.kind == JObject and a{"data-view-kind"}.getStr == "Tree" and
       a{"data-view-id"}.getStr.startsWith("fileTree") and n.textOf == name:
      found = a{"data-view-id"}.getStr
      return
    for c in n{"children"}.getElems: walk(c, found)
  walk(plan, result)

proc changedKeys(trace: string): int =
  ## The keys the edit arm reported as having changed the document.
  for line in trace.splitLines:
    if line.startsWith("edit-key ") and " changed " in line:
      inc result

suite "Ctrl+F5 in a GPUI replay tab: Edit mode, and back":

  test "THE CONTROL: without Ctrl+F5 the replay tab is in Debug mode":
    let dir = writeProject()
    let (plan, tr) = windowPlan(dir, "")
    checkpoint(tr)
    let panes = plan.tabPanes
    ck "calltrace" in panes
    ck "buildOutput" notin panes
    ck not ($plan).contains("toggled into edit mode")
    ck not tr.contains("product mode: ")
    ck plan.toolbarButtons > 0
    removeDir(dir)

  test "Ctrl+F5: the same tab in Edit mode over the working directory, writable":
    let dir = writeProject()
    let (plan, tr) = windowPlan(dir, ToggleKey & ",type:z")
    checkpoint(tr)
    # The key reached the operation (CUA's row), and the window performed it.
    ck tr.contains("gesture operation session.toggle-product-mode")
    ck not tr.contains(Unavailable)
    ck tr.contains("gesture product mode: edit, session ")
    ck tr.contains("gesture status: editing ")
    ck tr.contains(" — 1 file(s)")
    # In the session's own tab: no Welcome or folder tab was opened for it.
    ck not tr.contains("new welcome tab")
    ck not tr.contains("gesture folder tab ")
    # Edit mode's arrangement, with the project's file in the editor …
    let panes = plan.tabPanes
    ck "buildOutput" in panes
    ck "calltrace" notin panes
    # No replay toolbar in Edit mode (§3: the toolbar follows the mode).
    ck plan.toolbarButtons == 0
    # … which a typed key changes (§5a): the keystroke reached the buffer.
    ck changedKeys(tr) == 1
    ck ($plan).contains("zprint('toggled into edit mode')")
    # The toggle saves nothing (§5).
    ck readFile(dir / "project" / ProjectFile) == ProjectText
    removeDir(dir)

  test "Ctrl+F5 again: the replay, the edit kept for the next switch":
    let dir = writeProject()
    let (back, tr) = windowPlan(dir, ToggleKey & ",type:z," & ToggleKey)
    checkpoint(tr)
    ck tr.contains("gesture product mode: debug, session ")
    ck tr.contains("gesture status: switched to Debug mode")
    let panes = back.tabPanes
    ck "calltrace" in panes
    ck "buildOutput" notin panes
    ck not ($back).contains("toggled into edit mode")
    ck back.toolbarButtons > 0
    ck readFile(dir / "project" / ProjectFile) == ProjectText
    # Three round trips (§6): the nth switch behaves as the first, and the
    # unsaved edit is on screen again, not re-read from the disk.
    let (again, tr2) = windowPlan(dir, ToggleKey & ",type:z," & ToggleKey &
                                       "," & ToggleKey & "," & ToggleKey &
                                       "," & ToggleKey & "," & ToggleKey &
                                       "," & ToggleKey)
    checkpoint(tr2)
    ck tr2.count("gesture product mode: edit, session ") == 4
    ck tr2.count("gesture product mode: debug, session ") == 3
    ck tr2.count("gesture status: editing ") == 1
    ck tr2.count("gesture status: switched to Edit mode") == 3
    let againPanes = again.tabPanes
    ck "buildOutput" in againPanes
    ck "calltrace" notin againPanes
    ck again.toolbarButtons == 0
    ck ($again).contains("zprint('toggled into edit mode')")
    ck readFile(dir / "project" / ProjectFile) == ProjectText
    removeDir(dir)

  test "an empty project switches all the same: editing it, 0 file(s)":
    let dir = writeProject(empty = true)
    let (plan, tr) = windowPlan(dir, ToggleKey)
    checkpoint(tr)
    ck tr.contains("gesture product mode: edit, session ")
    ck tr.contains(" — 0 file(s)")
    ck "buildOutput" in plan.tabPanes
    ck plan.toolbarButtons == 0
    let (back, tr2) = windowPlan(dir, ToggleKey & "," & ToggleKey)
    checkpoint(tr2)
    ck tr2.contains("gesture product mode: debug, session ")
    ck "calltrace" in back.tabPanes
    removeDir(dir)

  test "Reset keeps the tab's mode state for the restarted session":
    let dir = writeProject()
    let pre = ToggleKey & ",type:z," & ToggleKey
    let (debug, tr) = windowPlan(dir, pre)
    checkpoint(tr)
    let reset = debug.pressOnTool("reset-operation")
    ck reset.len > 0
    let (plan, tr2) = windowPlan(dir, pre & "," & reset & "," & ToggleKey)
    checkpoint(tr2)
    # The Reset ran: the replay restarted in the tab.
    ck tr2.contains("gesture reset: session ")
    # The restarted session's switch found the kept editing core: no second
    # "editing …" (a fresh one would say it), and the unsaved text is there.
    ck tr2.count("gesture product mode: edit, session ") == 2
    ck tr2.count("gesture status: editing ") == 1
    ck tr2.contains("gesture status: switched to Edit mode")
    ck ($plan).contains("zprint('toggled into edit mode')")
    ck plan.toolbarButtons == 0
    removeDir(dir)

suite "two GPUI replay tabs in Edit mode over one folder":
  # The calc recording opened again in a second tab (File > Open Trace in
  # New Tab…, its form answered): session 0 is tab 0, session 1 tab 1, shown.
  const SecondTab = "key:`:alt,key:right,key:down,key:enter,type:"

  test "they edit one buffer; closing one keeps it; the last one releases it":
    let dir = writeProject()
    let two = SecondTab & calc & ",key:enter"
    # Tab 1 into Edit mode, a key typed; tab 0 into Edit mode, a key typed.
    let both = two & "," & ToggleKey & ",type:z,tab:0," & ToggleKey &
               ",type:y"
    let (plan, tr) = windowPlan(dir, both)
    checkpoint(tr)
    ck tr.contains(" as tab 1")
    ck tr.count("gesture product mode: edit, session ") == 2
    # The second switch over the folder found its editing core: one
    # "editing …", and both keys in one buffer.
    ck tr.count("gesture status: editing ") == 1
    ck changedKeys(tr) == 2
    ck ($plan).contains("yzprint('toggled into edit mode')")
    # Tab 1 shown again: the same buffer.
    let (other, tr2) = windowPlan(dir, both & ",tab:1")
    checkpoint(tr2)
    ck tr2.contains("shown in Edit mode")
    ck ($other).contains("yzprint('toggled into edit mode')")
    # Tab 0 closed: tab 1 still edits the buffer, and nothing was released.
    let (kept, tr3) = windowPlan(dir, both & ",tab-close:0")
    checkpoint(tr3)
    ck tr3.contains("gesture closed tab ")
    ck not tr3.contains("gesture edit state released: ")
    ck ($kept).contains("yzprint('toggled into edit mode')")
    # The last one leaves (back to Debug, then Stop): the state is released.
    let (_, tr4) = windowPlan(dir, both & ",tab-close:0," & ToggleKey &
                                   ",key:f5:shift")
    checkpoint(tr4)
    ck tr4.contains("gesture stop: ")
    ck tr4.count("gesture edit state released: ") == 1
    # Nothing was saved on the way.
    ck readFile(dir / "project" / ProjectFile) == ProjectText
    removeDir(dir)

  test "Ctrl+PageDown shows the session it steps to, in its mode":
    let dir = writeProject()
    let two = SecondTab & calc & ",key:enter"
    let (_, before) = windowPlan(dir, two)
    let (_, stepped) = windowPlan(dir, two & ",key:pagedown:control")
    checkpoint(stepped)
    ck stepped.contains("gesture session tab 0")
    ck stepped.count("gesture session shown 0 ") ==
       before.count("gesture session shown 0 ") + 1
    # From tab 1's Edit mode, two steps: tab 0's replay, then tab 1 in Edit.
    let (plan, tr) = windowPlan(dir, two & "," & ToggleKey &
                                     ",key:pagedown:control,key:pagedown:control")
    checkpoint(tr)
    ck tr.contains("gesture session 1 shown in Edit mode")
    ck plan.toolbarButtons == 0
    removeDir(dir)

suite "a folder tab and a session in Edit mode over one folder":
  # Session 1 (tab 1) into Edit mode, a key typed; then a folder tab (tab
  # 2) over the same folder, opened from a new tab's Welcome screen, and a
  # key typed there.
  const SecondTab = "key:`:alt,key:right,key:down,key:enter,type:"

  proc shared(dir: string): string =
    SecondTab & calc & ",key:enter," & ToggleKey & ",type:z," &
      "tab-add,key:enter,type:" & dir / "project" & ",key:enter,type:y"

  test "they edit one buffer":
    let dir = writeProject()
    let (plan, tr) = windowPlan(dir, shared(dir))
    checkpoint(tr)
    ck tr.contains("gesture folder tab " & dir / "project")
    ck changedKeys(tr) == 2
    ck ($plan).contains("yzprint('toggled into edit mode')")
    # The session's tab again: the same buffer.
    let (back, tr2) = windowPlan(dir, shared(dir) & ",tab:1")
    checkpoint(tr2)
    ck tr2.contains("gesture session 1 shown in Edit mode")
    ck ($back).contains("yzprint('toggled into edit mode')")
    removeDir(dir)

  test "the folder tab closed first: the session keeps it, then releases it":
    let dir = writeProject()
    let (kept, tr) = windowPlan(dir, shared(dir) & ",tab-close:2")
    checkpoint(tr)
    ck not tr.contains("gesture edit state released: ")
    ck ($kept).contains("yzprint('toggled into edit mode')")
    # The session closed too: released once; session 0's switch then opens
    # the file afresh, not the released buffer.
    let (fresh, tr2) = windowPlan(dir, shared(dir) & ",tab-close:2," &
                                       "tab-close:1," & ToggleKey)
    checkpoint(tr2)
    ck tr2.count("gesture edit state released: ") == 1
    ck tr2.contains("gesture product mode: edit, session 0")
    ck tr2.count("gesture status: editing ") == 2
    ck ($fresh).contains("print('toggled into edit mode')")
    ck not ($fresh).contains("yzprint")
    ck readFile(dir / "project" / ProjectFile) == ProjectText
    removeDir(dir)

  test "the session closed first: the folder tab keeps it, then releases it":
    let dir = writeProject()
    let (kept, tr) = windowPlan(dir, shared(dir) & ",tab:1,tab-close:1,tab:1")
    checkpoint(tr)
    ck not tr.contains("gesture edit state released: ")
    ck ($kept).contains("yzprint('toggled into edit mode')")
    let (fresh, tr2) = windowPlan(dir, shared(dir) & ",tab:1,tab-close:1," &
                                       "tab-close:1," & ToggleKey)
    checkpoint(tr2)
    ck tr2.count("gesture edit state released: ") == 1
    ck tr2.count("gesture status: editing ") == 2
    ck ($fresh).contains("print('toggled into edit mode')")
    ck not ($fresh).contains("yzprint")
    removeDir(dir)

  test "a folder typed through a symbolic link shares the session's buffer":
    let dir = writeProject()
    createSymlink(dir / "project", dir / "link")
    let (plan, tr) = windowPlan(dir, ToggleKey & ",type:z,tab-add,key:enter," &
                                     "type:" & dir / "link" & ",key:enter,type:y")
    checkpoint(tr)
    ck tr.contains("gesture folder tab " & dir / "link")
    ck changedKeys(tr) == 2
    ck ($plan).contains("yzprint('toggled into edit mode')")
    removeDir(dir)

suite "a folder tab over a folder nested in a session's root":
  # Session 1 (tab 1) into Edit mode over the project, whose one file is
  # src/x.py, a key typed; then a folder tab (tab 2) over project/src, which
  # opens the same file, and a key typed there.
  const SecondTab = "key:`:alt,key:right,key:down,key:enter,type:"

  proc nestedOps(dir: string): string =
    SecondTab & calc & ",key:enter," & ToggleKey & ",type:z," &
      "tab-add,key:enter,type:" & dir / "project" / "src" &
      ",key:enter,type:y"

  test "one buffer; the folder tab closed first, the session's is intact":
    let dir = writeProject(nested = true)
    let root = expandFilename(dir / "project")
    let (plan, tr) = windowPlan(dir, nestedOps(dir))
    checkpoint(tr)
    ck changedKeys(tr) == 2
    ck ($plan).contains("yzprint('nested file')")
    let (kept, tr2) = windowPlan(dir, nestedOps(dir) & ",tab-close:2")
    checkpoint(tr2)
    ck tr2.contains("gesture edit state released: " & root / "src" &
                    ", 0 file(s) closed")
    ck ($kept).contains("yzprint('nested file')")
    # The session closed too: the file released now, once; session 0's
    # switch then opens it afresh.
    let (fresh, tr3) = windowPlan(dir, nestedOps(dir) & ",tab-close:2," &
                                       "tab-close:1," & ToggleKey)
    checkpoint(tr3)
    ck tr3.contains("gesture edit state released: " & root &
                    ", 1 file(s) closed")
    ck tr3.count("gesture edit state released: ") == 2
    ck ($fresh).contains("print('nested file')")
    ck not ($fresh).contains("yzprint")
    removeDir(dir)

  test "the session closed first: the folder tab's buffer is intact and shown":
    let dir = writeProject(nested = true)
    let root = expandFilename(dir / "project")
    let (kept, tr) = windowPlan(dir, nestedOps(dir) & ",tab-close:1,tab:1")
    checkpoint(tr)
    ck tr.contains("gesture edit state released: " & root &
                   ", 0 file(s) closed")
    ck ($kept).contains("yzprint('nested file')")
    let (fresh, tr2) = windowPlan(dir, nestedOps(dir) & ",tab-close:1," &
                                       "tab-close:1," & ToggleKey)
    checkpoint(tr2)
    ck tr2.contains("gesture edit state released: " & root / "src" &
                    ", 1 file(s) closed")
    ck tr2.count("gesture edit state released: ") == 2
    ck ($fresh).contains("print('nested file')")
    ck not ($fresh).contains("yzprint")
    ck readFile(dir / "project" / "src" / NestedFile) == NestedText
    removeDir(dir)

suite "Stop, and a problem's file, over a session's Edit mode":

  test "Stop, own recording: the folder tab it opens keeps its buffer":
    # A program of the case's own, recorded with `ct record` into the
    # project's `app` folder, so Stop opens that folder — nested in the
    # Edit root, the project — as a folder tab. The project's first file is
    # the program (Ctrl+F5 opens it); a build's diagnostic opens the other
    # file, outside `app`; a key is typed into each.
    let dir = writeProject()
    let app = dir / "project" / "app"
    createDir(app)
    writeFile(app / AppFile, AppText)
    let rec = recordOwn(dir, app / AppFile)
    let ops = ToggleKey & ",type:z,problems:build:echo " & ProjectFile &
              ":1:1: error: a; exit 1,problems:wait,problems:show," &
              "problems:row:0,type:y," & ToggleKey & ",key:f5:shift"
    let (plan, tr) = windowPlan(dir, ops, trace = rec.trace, home = rec.home,
                                ct = rec.ct)
    checkpoint(tr)
    let root = expandFilename(dir / "project")
    ck tr.contains("gesture editing " & ProjectFile)
    ck changedKeys(tr) == 2
    ck tr.contains("gesture stop: ")
    ck not tr.contains("gesture stop: " & NotOwn)
    # The recording is admitted as the user's own under the home it was made
    # in (the control for the refusal below), and Stop opens its folder.
    var stopFolder = ""
    for line in tr.splitLines:
      if line.startsWith("gesture folder tab "):
        stopFolder = line["gesture folder tab ".len .. ^1]
    ck stopFolder == expandFilename(app)
    # The session's root released once, closing the file outside `app`
    # only: the program's buffer is covered by the folder tab, and kept.
    ck tr.count("gesture edit state released: ") == 1
    ck tr.contains("gesture edit state released: " & root &
                   ", 1 file(s) closed")
    # The folder tab shows the program's buffer with its unsaved key.
    ck ($plan).contains("z" & AppText.splitLines[0])
    # Nothing was written.
    ck readFile(app / AppFile) == AppText
    ck readFile(dir / "project" / ProjectFile) == ProjectText
    removeDir(dir)

  test "Stop, a recording not of your own: refused, and its buffers released":
    # The same kind of recording, made by `ct record` but opened under a
    # FRESH home, whose trace index does not hold it: the real `ct` answers
    # that it is not the user's own (the case above is its control: under
    # its own home the same recording is admitted).
    let dir = writeProject()
    let app = dir / "project" / "app"
    createDir(app)
    writeFile(app / AppFile, AppText)
    let rec = recordOwn(dir, app / AppFile)
    let fresh = dir / "fresh-home"
    createDir(fresh)
    writeFile(fresh / ".codetracer-test-home", "")
    let (_, tr) = windowPlan(dir, ToggleKey & ",type:z," & ToggleKey &
                                  ",key:f5:shift", trace = rec.trace,
                             home = fresh, ct = rec.ct)
    checkpoint(tr)
    ck tr.contains("gesture stop: " & NotOwn)
    ck not tr.contains("gesture folder tab ")
    # Nothing covers the session's root any more: its one open file (the
    # program) is released, once, unsaved text and all; nothing is written.
    ck tr.count("gesture edit state released: ") == 1
    ck tr.contains("gesture edit state released: " &
                   expandFilename(dir / "project") & ", 1 file(s) closed")
    ck readFile(app / AppFile) == AppText
    removeDir(dir)

  test "a file that is a link: one buffer however reached, even to outside":
    # The project's one file is a link to a file outside it, which opens as
    # the project's file (as reading it allows) — the same buffer from the
    # first switch and from a problem naming it.
    let dir = writeProject(empty = true)
    writeFile(dir / "outside.py", ProjectText)
    createSymlink(dir / "outside.py", dir / "project" / "link.py")
    let ops = ToggleKey & ",type:z,problems:build:echo link.py:1:1: error:" &
              " a; exit 1,problems:wait,problems:show,problems:row:0,type:y"
    let (plan, tr) = windowPlan(dir, ops)
    checkpoint(tr)
    ck tr.contains(" — 1 file(s)")
    ck tr.contains("problems: opened link.py")
    ck not tr.contains("is outside the project folder")
    ck not tr.contains("gesture editing link.py")
    ck changedKeys(tr) == 2
    ck ($plan).contains("yzprint('toggled into edit mode')")
    ck readFile(dir / "outside.py") == ProjectText
    removeDir(dir)

  test "a `..` after a linked folder steps out of where the link led":
    # project/linkdir -> elsewhere/sub, so project/linkdir/../main.py is
    # elsewhere/main.py, as the system reads it — outside the project, and
    # not the project's main.py.
    let dir = writeProject()
    createDir(dir / "elsewhere" / "sub")
    writeFile(dir / "elsewhere" / "main.py", "print('elsewhere')\n")
    createSymlink(dir / "elsewhere" / "sub", dir / "project" / "linkdir")
    let ops = ToggleKey & ",type:z,problems:build:echo linkdir/../" &
              ProjectFile & ":1:1: error: a; exit 1,problems:wait," &
              "problems:show,problems:row:0"
    let (plan, tr) = windowPlan(dir, ops)
    checkpoint(tr)
    ck tr.contains("is outside the project folder")
    ck not tr.contains("gesture editing ")
    ck ($plan).contains("zprint('toggled into edit mode')")
    ck not ($plan).contains("print('elsewhere')")
    removeDir(dir)

  test "a path through an outside link into the project finds its file":
    # other/l -> project/sub: other/l/f.py is the project's sub/f.py, one
    # buffer with the one its own spelling names.
    let dir = writeProject()
    createDir(dir / "project" / "sub")
    writeFile(dir / "project" / "sub" / "f.py", "print('in sub')\n")
    createDir(dir / "other")
    createSymlink(dir / "project" / "sub", dir / "other" / "l")
    let ops = ToggleKey & ",problems:build:echo " & dir / "other" / "l" /
              "f.py:1:1: error: a; echo sub/f.py:1:1: error: b; exit 1," &
              "problems:wait,problems:show,problems:row:0,type:y," &
              "problems:row:1"
    let (plan, tr) = windowPlan(dir, ops)
    checkpoint(tr)
    ck not tr.contains("is outside the project folder")
    ck tr.count("gesture editing sub/f.py") == 1
    ck ($plan).contains("yprint('in sub')")
    ck readFile(dir / "project" / "sub" / "f.py") == "print('in sub')\n"
    removeDir(dir)

  test "a problem's file spelled through .. finds the open buffer":
    let dir = writeProject()
    let ops = ToggleKey & ",type:z,problems:build:echo ../project/" &
              ProjectFile & ":1:1: error: a; exit 1,problems:wait," &
              "problems:show,problems:row:0"
    let (plan, tr) = windowPlan(dir, ops)
    checkpoint(tr)
    ck tr.contains("problems: opened ../project/" & ProjectFile)
    ck not tr.contains("gesture editing " & ProjectFile)
    ck ($plan).contains("zprint('toggled into edit mode')")
    ck readFile(dir / "project" / ProjectFile) == ProjectText
    removeDir(dir)

suite "Edit mode over an empty GPUI project":

  test "a file created from the Files pane opens and takes keys":
    let dir = writeProject(empty = true)
    let (edit, tr0) = windowPlan(dir, ToggleKey)
    checkpoint(tr0)
    let root = edit.rowId("project")
    ck root.len > 0
    let (plan, tr) = windowPlan(dir, ToggleKey & ",click:file:" & root &
                                     ":right,ctx:Create,type:new.py," &
                                     "key:enter,type:q")
    checkpoint(tr)
    ck fileExists(dir / "project" / "new.py")
    ck tr.contains("gesture files: created new.py")
    ck tr.contains("gesture editing new.py")
    ck changedKeys(tr) == 1
    ck plan.rowId("new.py").len > 0
    # Typed, not saved.
    ck readFile(dir / "project" / "new.py") == ""
    removeDir(dir)

  test "a CI log opens there, and an unreadable first file is not 'none'":
    let dir = writeProject(empty = true)
    let (plan, tr) = windowPlan(dir, ToggleKey & "," & Loaded &
                                     ",ci:row:log:" & RunId & ",ci:wait")
    checkpoint(tr)
    ck tr.contains("ci: opened " & RunLogUri & " read-only in the editor")
    ck not tr.contains(CiNote)
    ck ($plan).contains("collected 3 items")
    removeDir(dir)
    let locked = writeProject()
    setFilePermissions(locked / "project" / ProjectFile, {})
    let (shown, tr2) = windowPlan(locked, ToggleKey)
    checkpoint(tr2)
    ck tr2.contains("gesture product mode: edit, session ")
    ck not ($shown).contains("no source files under")
    setFilePermissions(locked / "project" / ProjectFile,
                       {fpUserRead, fpUserWrite})
    removeDir(locked)

suite "a CI log in a GPUI replay tab names the key to Edit mode":

  test "the reason names Ctrl+F5, from the keymap":
    let dir = writeProject()
    let (_, tr) = windowPlan(dir, Loaded & ",ci:row:log:" & RunId & ",ci:wait")
    checkpoint(tr)
    ck tr.contains("gesture status: " & CiNote)
    ck not tr.contains("ci: opened " & RunLogUri)
    removeDir(dir)

  test "and the advice holds: after Ctrl+F5 the same press opens the log":
    let dir = writeProject()
    let (plan, tr) = windowPlan(dir, Loaded & "," & ToggleKey &
                                     ",ci:show,ci:wait,ci:row:log:" & RunId &
                                     ",ci:wait")
    checkpoint(tr)
    ck tr.contains("gesture product mode: edit, session ")
    ck tr.contains("ci: opened " & RunLogUri & " read-only in the editor")
    ck not tr.contains(CiNote)
    ck ($plan).contains("collected 3 items")
    removeDir(dir)

whenEveryTestRan "the assertion count":
  echo "CHECKS: " & $CHECKS
  check CHECKS == ExpectedAssertions
