## test_gpui_ci_log_editor.nim — the GPUI window's CI pane opens a run's log,
## and one process's log, as a READ-ONLY document in the Edit window's editor,
## as the desktop's CI panel opens them in a read-only tab of its editor area
## (`ui/ci_panel.openCiLogEditorTab`, `Content.CiLog`), and as the terminal
## opens them in Edit mode's editor (`tui/tests/test_ci_log_editor.nim`).
##
## The shipped `codetracer-gpui` (`just build-gpui`) with `--edit` and
## `--report-window-plan`: `--window-ops` events dispatched through the
## window's own pointer handler (`ci:row:<key>` presses the row where the pane
## drew it, the route a press on a row takes), its `ct ci` commands run by the
## real `NativeCiHost` against a stand-in `ct` (the shapes
## `test_native_ci_host` pins, refusing every flag the real `ct` does not
## declare), then the window as a plan. Asserted:
##
##   * "Open run log" opens `ct-ci://run/<id>/log` in the editor, its tab
##     named by the URI (as the terminal names its buffer), focused, with the
##     log's lines as plain text;
##   * a process row opens `ct-ci://run/<id>/process/<pid>/log`;
##   * typing, a paste and an undo change nothing (no key reports `changed`),
##     and `Ctrl+S` writes nothing into the project — with the control that
##     the same keys do change a project file;
##   * `Ctrl+E` (`editor.toggle-read-only`) is refused with its reason, and the
##     log stays read-only;
##   * File > Reopen File is refused and runs nothing;
##   * a log opened before its lines arrived is re-filled when they do, in the
##     same arm: it is opened once and refilled.
##
## And the log's TOOLBAR over its lines, the desktop's log tab toolbar
## (`isonim_ci_log_tab_view.renderCiLogTab`), read off the plan and pressed
## through the window's own click wiring (`click:cilog:<control>`):
##
##   * Read-only always; Live only while the log is not final; Follow output,
##     its state in words, on by default only for a log that is not final;
##     Next error with the count of error lines, only when there is one; Open
##     trace only when the log names a trace — with the control that a
##     project file has no toolbar;
##   * Next error puts the caret on the error line and turns Follow output
##     off; with no error line there is no Next error;
##   * Follow output turns on (the caret to the last line) and off;
##   * a re-fill follows to the last line while Follow output is on, and not
##     while it is off;
##   * Open trace starts the desktop's trace opener (`ct ci download`);
##   * the toolbar row takes one of the pane's rows: over a log longer than
##     the pane, the last row drawn is one line before the last row a file
##     of as many lines draws at the same window height.
##
## Below the window, over the arm itself: a refill keeps the caret, the
## selection and the first line shown (clamped to the new text) and releases
## the replaced document; Run's write-first writes nothing for a CI log. The
## arm's read-only filter is `test_gpui_edit_arm.nim`'s. Native and POSIX
## only: the host starts `ct` through `/bin/sh`.

import ../../../common/assertion_tally
import std/[json, options, os, osproc, streams, strtabs, strutils, tables,
            tempfiles, unittest]
import ./gpui_child_env

import codetracer_embed
import backend/mock_backend
import ../app/edit_arm
import ../app/leaves        # `EditorGutterPx`
import ../chrome            # `EditorPadSidePx`
import ../window_geometry   # `EditorPadTopPx`, `GpuiEditorRowPx`
import ../../test_support/ct_ci_declared_flags
import ../../test_support/editing_core_hooks

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  ExpectedAssertions = 94
  StateDirEnvVar = "CODETRACER_TUI_LAYOUT_DIR"
  W = 1600
  H = 1000
  RunId = "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60"
  Pid = 4242
  RunLogUri = "ct-ci://run/" & RunId & "/log"
  ProcessLogUri = "ct-ci://run/" & RunId & "/process/" & $Pid & "/log"
  FirstLine = "collected 3 items"
  SecondLine = "AssertionError: 100.01 != 100.00"
  ProjectFile = "main.py"
  ProjectText = "print('hello')\n"
  ReadOnlyNotice = "Read-only virtual buffer cannot be saved: " & RunLogUri
    ## `edit_arm.save`'s refusal, spelled again: the suite asserts the
    ## window's words, not the constant's.
  ReadOnlyReason =
    "a CI log is read-only: it has no file to edit, write or reload"
    ## `gpui/main.VirtualDocumentReadOnlyReason`, spelled again.
  FileListReason =
    "the window's editor holds one file per tab; there is no list of open " &
    "files to step through"
    ## `gpui/main.GpuiFileListReason`, spelled again.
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
  ProcessesJson = """{
  "totalProcesses": 1,
  "roots": [{"process": {"pid": 4242, "parentPid": 1,
             "binaryPath": "/usr/bin/python3",
             "commandLine": "python3 -m pytest tests/test_fees.py",
             "exitCode": 1},
             "children": []}]
}"""
  TracesJson = """{
  "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
  "traces": []
}"""
  LogsJson = """{
  "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
  "chunks": [{"sequence": 1, "lines": [
    {"ts": "t1", "stream": "stdout", "text": "collected 3 items", "pid": 4242},
    {"ts": "t2", "stream": "stderr", "text": "\u001b[31mAssertionError: 100.01 != 100.00\u001b[0m", "pid": 4242},
    {"ts": "t3", "stream": "stdout", "text": "worker started", "pid": 5151}]}],
  "nextSequence": 1, "isFinal": true
}"""
  TraceId = "0193a6f2-7a7a-7b7b-8c8c-000000000042"
  OneTraceJson = """{
  "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
  "traces": [{"id": "0193a6f2-7a7a-7b7b-8c8c-000000000042",
              "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
              "fileName": "pytest.ct", "sizeBytes": 2048}]
}"""
  LiveLogsJson = LogsJson.replace("\"isFinal\": true", "\"isFinal\": false")
    ## The same lines, from a log the runner says is not final.
  CleanLogsJson = """{
  "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
  "chunks": [{"sequence": 1, "lines": [
    {"ts": "t0", "stream": "stdout", "text": "setup done"},
    {"ts": "t1", "stream": "stdout", "text": "3 passed"}]}],
  "nextSequence": 1, "isFinal": true
}"""
    ## A log with no error line.
  RunningRunsJson = RunsJson.replace("\"Failed\"", "\"Running\"")
    ## The run still running: a log opened before its lines arrive is not
    ## final yet, so Follow output starts on (`openRunLog`).
  RunLogLines = 3
  ErrorLine = 2
    ## `LogsJson`'s run log: three lines, the second the error.
  CiLogControlAttr = "data-ct-ci-log-control"
  CiLogBadgeAttr = "data-ct-ci-log-badge"
  CiLogToolbarAttr = "data-ct-ci-log-toolbar"
    ## `main.drawCiLogToolbar`'s and `window_clicks`' attributes, spelled
    ## again.

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")

proc heredoc(json: string): string =
  "cat <<'CT_FAKE_JSON'\n" & json & "\nCT_FAKE_JSON\n"

proc fakeCtScript(runs = RunsJson; traces = TracesJson;
                  logs = LogsJson): string =
  ## `ct ci --json [--org=…] <sub> …`, answered from the shapes above. It
  ## refuses every subcommand and flag `ct`'s description does not declare.
  "#!/bin/sh\n" &
  shellCtCiCheck() &
  "shift\n" &
  "check_ct_ci \"$@\"\n" &
  "case \"$sub\" in\n" &
  "  whoami)\n" & heredoc(WhoamiJson) & "  ;;\n" &
  "  runs)\n" & heredoc(runs) & "  ;;\n" &
  "  processes)\n" & heredoc(ProcessesJson) & "  ;;\n" &
  "  traces)\n" & heredoc(traces) & "  ;;\n" &
  "  logs)\n" & heredoc(logs) & "  ;;\n" &
  "  *) echo '{\"error\": \"unknown subcommand\"}'; exit 1 ;;\n" &
  "esac\n"

proc writeProject(runs = RunsJson; traces = TracesJson;
                  logs = LogsJson; projectText = ProjectText): string =
  ## A project folder with one file, and the stand-in `ct` beside it (not in
  ## it: the save check reads the project's files).
  result = createTempDir("ct-gpui-ci-log-", "")
  createDir(result / "project")
  writeFile(result / "project" / ProjectFile, projectText)
  let ct = result / "fake-ct"
  writeFile(ct, fakeCtScript(runs, traces, logs))
  setFilePermissions(ct, {fpUserRead, fpUserWrite, fpUserExec})

proc projectFiles(dir: string): seq[string] =
  for f in walkDirRec(dir / "project", relative = true):
    result.add f

var lastGeometry: JsonNode
  ## The geometry the window drew last, in the last `windowPlan` run
  ## (`CODETRACER_GPUI_GEOMETRY_OUT`).

proc windowPlan(dir, ops: string): tuple[plan: JsonNode, trace: string] =
  ## The Edit window's root after `ops`, and its gesture and edit-key trace —
  ## the binary run on `dir`'s project with the stand-in `ct`, its own
  ## scratch homes.
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let project = dir / "project"
  let state = createTempDir("gpui-ci-log-plan-", "")
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env[StateDirEnvVar] = state
  env["XDG_STATE_HOME"] = state
  env["CODETRACER_HOME"] = state / "ct-home"
  env["CT_BIN"] = dir / "fake-ct"
  env["TEST_CERTIFICATES_DIR"] = state / "certs"
  env["TEST_CERTIFICATES_SYSTEM_DIR"] = state / "certs-system"
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  env["CODETRACER_GPUI_EDIT_TRACE"] = "1"
  env["CODETRACER_GPUI_GEOMETRY_OUT"] = state / "geometry.json"
  createDir(state / "ct-home")
  writeFile(state / "ct-home" / ".codetracer-test-home", "")
  let errFile = genTempPath("gpui-ci-log-plan-", ".err")
  let args = @["--report-window-plan", "--width=" & $W, "--height=" & $H,
               "--window-ops=" & ops, "--edit", project]
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)), bin] & args,
    workingDir = project, env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  result.trace = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  lastGeometry = if fileExists(state / "geometry.json"):
                   parseFile(state / "geometry.json")
                 else: newJNull()
  removeDir(state)
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & result.trace)
    raise newException(IOError, "the window plan run failed (" & ops & ")")
  result.plan = parseJson(output)

proc attr(n: JsonNode; name: string): string =
  if n{"attributes"}.kind == JObject: n["attributes"]{name}.getStr else: ""

proc has(n: JsonNode; name: string): bool =
  n{"attributes"}.kind == JObject and n["attributes"].hasKey(name)

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  proc walk(n: JsonNode; acc: var seq[JsonNode]) =
    if n.kind != JObject: return
    if n.has(attribute): acc.add n
    if n{"children"}.kind == JArray:
      for c in n["children"]: walk(c, acc)
  walk(plan, result)

proc textOf(n: JsonNode): string =
  if n{"kind"}.getStr == "TextNode": return n{"text"}.getStr
  if n{"children"}.kind == JArray:
    for c in n["children"]: result.add textOf(c)

proc editorTabText(plan: JsonNode): string =
  ## What the editor's tab says (`data-ct-tab-pane="editor"`).
  for n in plan.nodesWith("data-ct-tab-pane"):
    if n.attr("data-ct-tab-pane") == "editor":
      return n.textOf.strip()
  ""

proc focusedOn(plan: JsonNode): seq[string] =
  ## The panes the focus outline is drawn around.
  for n in plan.nodesWith("data-ct-focus-outline"):
    result.add n.attr("data-ct-focus-outline")

proc changedKeys(trace: string): int =
  ## The keys the edit arm reported as having changed the document.
  for line in trace.splitLines:
    if line.startsWith("edit-key ") and " changed " in line:
      inc result

const
  Loaded = "ci:show,ci:wait,ci:row:run:" & RunId & ",ci:wait"
    ## The pane on screen, its runs read, the run expanded and its details
    ## (processes, traces, log) read.
  Tampering = ",key:e:control,type:q,key:a:control,key:c:control,key:end," &
              "key:v:control,key:z:control,key:s:control"
    ## The read-only toggle (CUA's `Ctrl+E`); a character typed; everything
    ## selected and copied, the caret moved to the end and the copy pasted
    ## there; an undo; a save.

suite "the GPUI window's CI pane opens CI logs in the editor, read-only":

  test "Open run log: the run's log in the editor, named, focused, never written":
    let dir = writeProject()
    let before = projectFiles(dir)
    let (plan, tr) = windowPlan(dir, Loaded & ",ci:row:log:" & RunId &
                                     ",ci:wait" & Tampering)
    checkpoint(tr)
    ck tr.contains("ci: opened " & RunLogUri &
                   " read-only in the editor, focus editor")
    # The focus once the press is over, its pointer-up included.
    ck tr.contains("ci: pressed log:" & RunId & ", focus editor")
    let text = $plan
    ck text.contains(FirstLine)
    ck text.contains(SecondLine)
    ck not text.contains("[31m")             # plain text: no ANSI codes
    ck plan.editorTabText.startsWith("ct-ci://run/" & RunId[0 .. 7])
    ck "editor" in plan.focusedOn
    # The toggle was refused with its reason, and no key changed the log …
    ck tr.contains("disabled: " & ReadOnlyReason)
    ck tr.contains("edit-key q -> ")
    ck tr.contains("edit-key v -> ")
    ck tr.contains("edit-key z -> ")
    ck changedKeys(tr) == 0
    # … and the save wrote nothing into the project: it said why instead.
    ck text.contains(ReadOnlyNotice)
    ck projectFiles(dir) == before
    ck readFile(dir / "project" / ProjectFile) == ProjectText
    removeDir(dir)

  test "THE CONTROL: the same keys do change a project file, and save it":
    let dir = writeProject()
    let (_, tr) = windowPlan(dir, Loaded & Tampering)
    checkpoint(tr)
    ck not tr.contains("ci: opened ")
    ck not tr.contains("disabled: " & ReadOnlyReason)
    ck changedKeys(tr) > 0
    ck readFile(dir / "project" / ProjectFile) != ProjectText
    removeDir(dir)

  test "a process row: that process's log":
    let dir = writeProject()
    let (plan, tr) = windowPlan(dir, Loaded & ",ci:row:proc:" & RunId & ":" &
                                     $Pid & ",ci:wait")
    checkpoint(tr)
    ck tr.contains("ci: opened " & ProcessLogUri &
                   " read-only in the editor, focus editor")
    ck plan.editorTabText.startsWith("ct-ci://run/" & RunId[0 .. 7])
    ck ($plan).contains(SecondLine)
    removeDir(dir)

  test "Reopen File is refused over a CI log, and runs nothing":
    let dir = writeProject()
    let (plan, tr) = windowPlan(dir, Loaded & ",ci:row:log:" & RunId &
                                     ",ci:wait,menu:File,menuitem:Reopen File")
    checkpoint(tr)
    ck tr.contains("menu refused: Reopen File: " & FileListReason)
    ck not tr.contains("menu action reopenTab")
    ck plan.editorTabText.startsWith("ct-ci://run/" & RunId[0 .. 7])
    removeDir(dir)

  test "a log opened before its lines arrived is re-filled when they do":
    let dir = writeProject()
    # The run expanded and its log opened at once, before its details (the
    # log's lines among them) are read.
    let (plan, tr) = windowPlan(dir, "ci:show,ci:wait,ci:row:run:" & RunId &
                                     ",ci:row:log:" & RunId & ",ci:wait")
    checkpoint(tr)
    ck tr.count("ci: opened " & RunLogUri) == 1
    ck tr.contains("ci: refilled " & RunLogUri)
    let text = $plan
    ck text.contains(FirstLine)
    ck text.contains(SecondLine)
    removeDir(dir)

const Opened = Loaded & ",ci:row:log:" & RunId & ",ci:wait"
  ## `Loaded`, with the run's log opened in the editor.

proc controlsOf(plan: JsonNode): seq[string] =
  ## The CI log toolbar's controls, in the order drawn.
  for n in plan.nodesWith(CiLogControlAttr):
    result.add n.attr(CiLogControlAttr)

proc controlText(plan: JsonNode; id: string): string =
  ## What the control `id` says, or "".
  for n in plan.nodesWith(CiLogControlAttr):
    if n.attr(CiLogControlAttr) == id:
      return n.textOf.strip()
  ""

proc badgesOf(plan: JsonNode): seq[string] =
  ## The CI log toolbar's badges, in the order drawn.
  for n in plan.nodesWith(CiLogBadgeAttr):
    result.add n.attr(CiLogBadgeAttr)

const LongLineCount = 400
  ## More lines than the editor shows at `H`.

proc longLogsJson(): string =
  ## A final run log of `LongLineCount` lines, none an error.
  var lines = newJArray()
  for i in 1 .. LongLineCount:
    lines.add %*{"ts": "t" & $i, "stream": "stdout", "text": "line " & $i}
  $(%*{"runId": RunId, "chunks": [{"sequence": 1, "lines": lines}],
       "nextSequence": 1, "isFinal": true})

proc longProjectText(): string =
  for i in 1 .. LongLineCount:
    result.add "line " & $i & "\n"

proc wideLogsJson(): string =
  ## A final run log of 40 lines, each wider than a drag across it.
  var lines = newJArray()
  for i in 1 .. 40:
    lines.add %*{"ts": "t" & $i, "stream": "stdout",
                 "text": "line " & $i & " " & repeat('x', 120)}
  $(%*{"runId": RunId, "chunks": [{"sequence": 1, "lines": lines}],
       "nextSequence": 1, "isFinal": true})

proc editorBody(g: JsonNode): tuple[x, y, w, h: int] =
  ## The editor pane's body, as the window drew it.
  for n in g{"nodes"}.getElems:
    if n{"kind"}.getStr == "tabs" and "editor" in n["panes"].to(seq[string]):
      let b = n["body"]
      return (b[0].getInt, b[1].getInt, b[2].getInt, b[3].getInt)
  (-1, -1, 0, 0)

proc lastLineWith(trace, prefix: string): string =
  for line in trace.splitLines:
    if line.startsWith(prefix): result = line

proc lastDrawnRow(plan: JsonNode): int =
  ## The highest line the editor drew a row for (`leaves.EditorRowAttribute`).
  for n in plan.nodesWith("data-ct-row"):
    try: result = max(result, parseInt(n.attr("data-ct-row")))
    except ValueError: discard

suite "a CI log's toolbar, as the desktop's log tab draws it":

  test "a press and a drag on a log's line stay on it; the gutter hover too":
    const L = 5
    let dir = writeProject(logs = wideLogsJson())
    discard windowPlan(dir, Opened)
    let body = editorBody(lastGeometry)
    ck body.y >= 0
    # Where line L's row is DRAWN: under the pane's top padding (at the top
    # of the file) and the toolbar's row, one row pitch per line above it —
    # the layout, not the window's own reading of it.
    let y = body.y + EditorPadTopPx + GpuiEditorRowPx +
            (L - 1) * GpuiEditorRowPx + GpuiEditorRowPx div 2
    let x0 = body.x + EditorPadSidePx + EditorGutterPx + 40
    let x1 = x0 + 80                            # within the same row
    let (_, tr) = windowPlan(dir, Opened & ",press:" & $x0 & ":" & $y &
                             ",move:" & $x1 & ":" & $y &
                             ",release:" & $x1 & ":" & $y)
    checkpoint(tr)
    let sel = tr.lastLineWith("selection ")
    ck sel.startsWith("selection " & $L & ":")
    ck ("-" & $L & ":") in sel                  # it ends on L too
    # The glyph column's left edge on the same row: L's gutter hint.
    let gx = body.x + EditorPadSidePx + 2
    let (_, hoverTr) = windowPlan(dir, Opened & ",move:" & $gx & ":" & $y)
    checkpoint(hoverTr)
    ck hoverTr.lastLineWith("gutter hint ") == "gutter hint " & $L
    removeDir(dir)

  test "the toolbar takes one editor row: the last row drawn is one fewer":
    let dir = writeProject(logs = longLogsJson(),
                           projectText = longProjectText())
    # THE CONTROL: the project's file of as many lines, no toolbar over it.
    let (filePlan, fileTr) = windowPlan(dir, Loaded)
    checkpoint(fileTr)
    let fileLast = filePlan.lastDrawnRow
    ck filePlan.nodesWith(CiLogToolbarAttr).len == 0
    ck fileLast > 1 and fileLast < LongLineCount   # the pane is the limit
    let (logPlan, logTr) = windowPlan(dir, Opened)
    checkpoint(logTr)
    ck logPlan.nodesWith(CiLogToolbarAttr).len == 1
    ck logPlan.lastDrawnRow == fileLast - 1
    removeDir(dir)

  test "the badges and controls under the desktop's conditions; a file has none":
    let dir = writeProject()                    # a final log naming no trace
    let (plan, tr) = windowPlan(dir, Opened)
    checkpoint(tr)
    ck plan.nodesWith(CiLogToolbarAttr).len == 1
    ck plan.badgesOf == @["Read-only"]          # no Live: the log is final
    ck plan.controlsOf == @["follow-output", "next-error"]   # no Open trace
    ck plan.controlText("follow-output") == "Follow output: off"
    ck plan.controlText("next-error") == "Next error (1)"
    ck not tr.contains("ci log: followed ")
    # THE CONTROL: the project's file, shown before any log, has no toolbar.
    let (filePlan, _) = windowPlan(dir, Loaded)
    ck filePlan.nodesWith(CiLogToolbarAttr).len == 0
    removeDir(dir)

  test "a log not final yet: Live, and Follow output on, followed to its end":
    let dir = writeProject(logs = LiveLogsJson)
    let (plan, tr) = windowPlan(dir, Opened)
    checkpoint(tr)
    ck plan.badgesOf == @["Read-only", "Live"]
    ck plan.controlText("follow-output") == "Follow output: on"
    ck tr.contains("ci log: followed " & RunLogUri & " to line " &
                   $RunLogLines)
    removeDir(dir)

  test "Next error: the caret on the error line, Follow output turned off":
    let dir = writeProject(logs = LiveLogsJson)
    let (plan, tr) = windowPlan(dir, Opened & ",click:cilog:next-error")
    checkpoint(tr)
    ck tr.contains("ci log: pressed next-error on " & RunLogUri &
                   ", caret line " & $ErrorLine)
    ck plan.controlText("follow-output") == "Follow output: off"
    ck changedKeys(tr) == 0
    removeDir(dir)

  test "THE CONTROL: a log with no error line has no Next error":
    let dir = writeProject(logs = CleanLogsJson)
    let (plan, tr) = windowPlan(dir, Opened)
    checkpoint(tr)
    ck plan.controlsOf == @["follow-output"]
    ck plan.badgesOf == @["Read-only"]
    removeDir(dir)

  test "Follow output: on puts the caret on the last line; off leaves it":
    let dir = writeProject()                    # final: Follow output off
    let (onPlan, onTr) = windowPlan(dir, Opened & ",click:cilog:follow-output")
    checkpoint(onTr)
    ck onTr.contains("ci log: pressed follow-output on " & RunLogUri &
                     ", caret line " & $RunLogLines)
    ck onPlan.controlText("follow-output") == "Follow output: on"
    let (offPlan, offTr) = windowPlan(dir, Opened &
      ",click:cilog:follow-output,click:cilog:follow-output")
    checkpoint(offTr)
    ck offPlan.controlText("follow-output") == "Follow output: off"
    # Turned off, the caret stays on the last line it was put on.
    ck offTr.count("ci log: pressed follow-output on " & RunLogUri &
                   ", caret line " & $RunLogLines) == 2
    removeDir(dir)

  test "a re-fill follows to the last line while Follow output is on":
    let dir = writeProject(runs = RunningRunsJson, logs = LiveLogsJson)
    let (_, tr) = windowPlan(dir, "ci:show,ci:wait,ci:row:run:" & RunId &
                                  ",ci:row:log:" & RunId & ",ci:wait")
    checkpoint(tr)
    ck tr.contains("ci: refilled " & RunLogUri)
    ck tr.contains("ci log: followed " & RunLogUri & " to line " &
                   $RunLogLines)
    removeDir(dir)

  test "THE CONTROL: a re-fill does not follow while Follow output is off":
    let dir = writeProject(logs = LiveLogsJson)  # the run has ended: off
    let (plan, tr) = windowPlan(dir, "ci:show,ci:wait,ci:row:run:" & RunId &
                                     ",ci:row:log:" & RunId & ",ci:wait")
    checkpoint(tr)
    ck tr.contains("ci: refilled " & RunLogUri)
    ck not tr.contains("ci log: followed ")
    ck plan.controlText("follow-output") == "Follow output: off"
    removeDir(dir)

  test "Open trace: the desktop's trace opener, for a log naming a trace":
    let dir = writeProject(traces = OneTraceJson)
    let (plan, tr) = windowPlan(dir, Opened & ",click:cilog:open-trace")
    checkpoint(tr)
    ck "open-trace" in plan.controlsOf
    ck plan.controlText("open-trace") == "Open trace"
    ck tr.contains("ci log: pressed open-trace on " & RunLogUri)
    ck tr.contains("downloading CI trace " & TraceId[0 .. 7])
    removeDir(dir)

suite "a CI log's arm, below the window":
  const
    Uri = "ct-ci://run/0193a6f2/log"
    Short = "one\ntwo\nthree"
    Long = "one\ntwo\nthree\nfour\nfive"

  test "a refill keeps the caret and the selection, clamped to the new text":
    let arm = newGpuiVirtualReadOnlyArm(Uri, Short)
    arm.doc.selectSpan(4, 7)                    # "two", selected rightwards
    ck arm.refreshVirtualReadOnly(Long)
    ck arm.text == Long
    ck arm.doc.state.selection.mainRange.anchor == 4
    ck arm.doc.state.selection.mainRange.head == 7
    ck arm.doc.isReadOnly
    ck not arm.refreshVirtualReadOnly(Long)     # the same text: nothing to do
    arm.doc.moveCaretTo(4, 2)                   # "five", its third byte
    arm.viewportTop = 5
    ck arm.refreshVirtualReadOnly("one")        # shorter than the caret
    ck caretLine(arm.doc) == 1
    ck arm.doc.state.selection.mainRange.head == 3   # clamped to its end
    ck arm.viewportTop == 1
    ck arm.doc.isReadOnly

  test "a log goes with its root's last use, not with another root's":
    # The window's CI EditorVM, as `main.installCiHost` makes it.
    let editor = createEditorVM(createReplayDataStore(
      newMockBackendService(autoRespond = false).toBackendService()))
    let tab = initCiVirtualLogTab(RunId, "Run log", "",
                                  @[parseAnsiLogLine(1, "one")],
                                  isLiveStreaming = true, autoTail = true)
    editor.openVirtualFile(tab)
    var arms = initTable[string, GpuiEditArm]()
    # `main.openCiLog`'s buffer: keyed under the root the CI pane's editor
    # shows (`editBufferKey`, the URI kept as it is), so that root covers it.
    let key = "/project/" & tab.uri
    arms[key] = newGpuiVirtualReadOnlyArm(tab.uri, "one", root = "/project")
    ck "/project".covers(key)
    ck "/".covers(key)                          # and a root around it
    ck not "/other".covers(key)
    # CONTROL: another root goes (`main.releaseRoot` over the roots still in
    # use); the log's root is still in use, so the log stays open.
    ck releaseUncovered(arms, ["/project"]) == 0
    ck ciLogsClosed(@[tab.uri], arms).len == 0
    # Its own root goes: nothing in use covers it, and it is released.
    ck releaseUncovered(arms, ["/other"]) == 1
    let closed = ciLogsClosed(@[tab.uri], arms)
    ck closed == @[tab.uri]
    # What `main.forgetClosedCiLogs` does with them: their files closed, so
    # the panel's refill (`refreshOpenLogTabs`) has nothing to re-fill.
    for uri in closed:
      editor.closeVirtualFile(uri)
    ck not editor.replaceVirtualLogContent(tab.uri,
      @[parseAnsiLogLine(1, "one"), parseAnsiLogLine(2, "two")],
      none(string), "", 2, isFinal = false)
    ck editor.virtualFiles.val.len == 0

  test "a refill releases the replaced document":
    let arm = newGpuiVirtualReadOnlyArm(Uri, Short)
    discard arm.applyGpuiKey("right", [], 1)    # a motion derives it
    let before = arm.doc
    ck before.derivationsHeld()
    ck arm.refreshVirtualReadOnly(Long)
    ck not before.derivationsHeld()

  test "Run's write-first writes nothing for a CI log; the control writes":
    let dir = createTempDir("ci-log-write-first-", "")
    let cwd = getCurrentDir()
    try:
      setCurrentDir(dir)                        # the arm has no project
      let arm = newGpuiVirtualReadOnlyArm(Uri, Short)
      ck arm.writeFirst() == ""
      ck arm.saves == 0
      var written = 0
      for _ in walkDirRec(dir): inc written
      ck written == 0
      # THE CONTROL: a project file with unsaved changes is written first.
      writeFile(dir / ProjectFile, ProjectText)
      let file = newGpuiEditArm(dir, ProjectFile, ProjectText)
      discard file.applyGpuiKey("z", [], 1)
      ck file.isDirty
      ck file.writeFirst() == ""
      ck readFile(dir / ProjectFile) == "z" & ProjectText
    finally:
      setCurrentDir(cwd)
      removeDir(dir)

whenEveryTestRan "the assertion count":
  echo "CHECKS: " & $CHECKS
  check CHECKS == ExpectedAssertions
