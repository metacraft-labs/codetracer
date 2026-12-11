## test_edit_window_user_keybindings.nim — the user's `keybindings.json` rows
## for EDITING operations reach GPUI's Edit window, read from the SHIPPED
## binary's run.
##
## Run (needs `just build-gpui`):
##   nim c -r --path:src/frontend/viewmodel src/frontend/gpui/tests/test_edit_window_user_keybindings.nim
##
## THE CLAIM. The router (`keymap_router.route`) is the only place the user's
## rows are layered over the base keymap, so the Edit window's keys must be
## resolved by it — not by the document's own copy of the base keymap
## (`EditingDocument.applyKey`), which knows nothing of the user's file. The
## terminal's edit view has always resolved its keys this way; this suite
## holds the GPUI window to the same answers:
##
##   * a user row binding `Ctrl+Alt+J` to `join-lines` (a chord the CUA base
##     leaves unbound) joins the caret's line with the next one;
##   * a user row binding a chord the base gives an editing operation
##     (`Ctrl+Shift+K`, delete line) runs the user's operation instead;
##   * a user row removing the base's binding (`-editor.delete-line`) leaves
##     the chord with nothing to do;
##   * with the rows loaded, a typed character and `Ctrl+S` still reach the
##     document — the rows add to the base, they do not replace it;
##   * the control: with no rows, `Ctrl+Alt+J` does nothing and
##     `Ctrl+Shift+K` deletes the line.
##
## The router answers every key, so the window decides which of ITS
## operations an answer may run (`main.editWindowPerforms`). It runs the ones
## it ran before — Find in Files among them — and keeps every other product
## operation inert, as it was:
##
##   * `Ctrl+Q` (`app.quit`) does not quit over unsaved edits: this window
##     has no question to ask first, and the typing around it is saved;
##   * `Ctrl+N` (`session-tabs.new`) opens no tab over the document, which
##     would hide it while the keys still typed into it;
##   * `F6`, `Ctrl+1` and `Ctrl+Shift+E` move no pane focus away from the
##     editor, which keeps the keys;
##   * every key, a window operation's included, writes its `edit-key` line;
##   * an open surface's own keys are still its own: `Escape` closes a
##     right-click menu open over the window, as it did.
##
## Each case is one run of `codetracer-gpui --edit <project> --report-plan
## --edit-keys=<keys>,control-s` with the run's own `keybindings.json`
## (`CODETRACER_KEYBINDINGS`). The keys go through the shim's own focus
## dispatch to the editor pane's listener — the path a window's keys take
## (`test_plat44_shipped_writes.nim`). Read back: the FILE ON DISK after
## `Ctrl+S`, and the window's key trace (`CODETRACER_GPUI_EDIT_TRACE=1`, one
## `edit-key <key> -> <name> <outcome> <ms>ms` line per key, the record
## `ci/test/plat68-cua-window.sh` reads; a window operation's line names the
## operation as its outcome) with the window's gesture trace
## (`CODETRACER_GPUI_GESTURE_TRACE=1`: `gesture operation <name>` for each
## window operation run, `gesture exit` for a quit).
##
## No mocks: the shipped binary, the real shim, a real directory.

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ../../../common/assertion_tally
import ./gpui_child_env

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 45

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  ProjectFile = "main.py"
  Source = "def main():\n    x = 1\n    return x\n"
  Joined = "def main(): x = 1\n    return x\n"
    ## `join-lines` on line 1: its newline and the next line's indent become
    ## one space (`editor/operations.cJoinLines`).
  LineDeleted = "    x = 1\n    return x\n"
    ## The CUA base's `Ctrl+Shift+K` (delete line) on line 1.
  JoinOnCtrlAltJ = """[{"key": "ctrl+alt+j", "command": "join-lines"}]"""
  JoinOnCtrlShiftK = """[{"key": "ctrl+shift+k", "command": "join-lines"}]"""
  NoDeleteOnCtrlShiftK =
    """[{"key": "ctrl+shift+k", "command": "-editor.delete-line"}]"""

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")

type EditRun = object
  rc: int
  onDisk: string
    ## The project file after the run (its keys end with `Ctrl+S`).
  trace: string
    ## The run's stderr: the Edit window's `edit-key` and `gesture` lines.

proc typeInto(keybindings: string; keys: seq[string]): EditRun =
  ## One run of the shipped Edit window over a fresh project holding
  ## `Source`, under the CUA base and the user's `keybindings` (no file when
  ## empty), with `keys` (GPUI spellings) and then `Ctrl+S` typed into the
  ## editor pane.
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let dir = createTempDir("edit-user-keys-", "")
  try:
    let project = dir / "project"
    let state = dir / "state"
    createDir(project)
    createDir(state)
    writeFile(project / ProjectFile, Source)
    # The base as a user chooses it: the stored preference.
    writeFile(state / "keymap", "cua\n")
    let env = gpuiChildEnv(shimDir, state)
    env["CODETRACER_KEYBINDINGS"] = state / "keybindings.json"
    if keybindings.len > 0:
      writeFile(state / "keybindings.json", keybindings)
    env["CODETRACER_GPUI_EDIT_TRACE"] = "1"
    env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
    let errFile = dir / "stderr.txt"
    let p = startProcess("/bin/sh",
      args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)), bin,
               "--edit", "--report-plan", "--width=1280", "--height=800",
               "--edit-keys=" & (keys & @["control-s"]).join(","),
               project / ProjectFile],
      env = env, options = {})
    discard p.outputStream.readAll()
    result.rc = p.waitForExit()
    p.close()
    result.trace = if fileExists(errFile): readFile(errFile) else: ""
    result.onDisk = readFile(project / ProjectFile)
    checkpoint("codetracer-gpui " & gpuiExitText(result.rc) & "; on disk: " &
               result.onDisk.escape & "; trace:\n" & result.trace)
  finally:
    removeDir(dir)

type WindowRun = object
  rc: int
  plan: JsonNode
    ## The window drawn after the run's ops (`--report-window-plan`).
  trace: string

proc windowPlan(dir, ops: string): WindowRun =
  ## One run of the shipped Edit window over the project folder in `dir`
  ## (its state beside it, kept between runs so the Files rows keep their
  ## ids), under the CUA base, with `ops` (`--window-ops`: a press, then
  ## keys through the editor's listener).
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let state = dir / "state"
  createDir(state)
  writeFile(state / "keymap", "cua\n")
  let env = gpuiChildEnv(shimDir, state)
  env["CODETRACER_KEYBINDINGS"] = state / "keybindings.json"
  env["CODETRACER_GPUI_EDIT_TRACE"] = "1"
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  let errFile = dir / "stderr.txt"
  var args = @["--edit", "--report-window-plan", "--width=1280",
               "--height=800"]
  if ops.len > 0:
    args.add "--window-ops=" & ops
  args.add dir / "project"
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)), bin] & args,
    env = env, options = {})
  let output = p.outputStream.readAll()
  result.rc = p.waitForExit()
  p.close()
  result.trace = if fileExists(errFile): readFile(errFile) else: ""
  result.plan = try: parseJson(output) except JsonParsingError: newJNull()
  checkpoint("codetracer-gpui " & gpuiExitText(result.rc) & " after `" &
             ops & "`; trace:\n" & result.trace)

proc attr(n: JsonNode; name: string): string =
  if n.kind == JObject and n{"attributes"}.kind == JObject:
    n["attributes"]{name}.getStr
  else: ""

proc textOf(n: JsonNode): string =
  if n.kind != JObject: return ""
  result = n{"text"}.getStr
  for c in n{"children"}.getElems: result.add c.textOf

proc fileRowId(plan: JsonNode; name: string): string =
  ## The id of the Files pane's row named `name` ("" when there is none).
  if plan.kind != JObject: return ""
  if plan.attr("data-view-kind") == "Tree" and
     plan.attr("data-view-id").startsWith("fileTree") and plan.textOf == name:
    return plan.attr("data-view-id")
  for c in plan{"children"}.getElems:
    result = c.fileRowId(name)
    if result.len > 0: return

proc contextEntries(plan: JsonNode): int =
  ## The open right-click menu's entries drawn (0: no menu is open).
  if plan.kind != JObject: return 0
  if plan.attr("data-ct-context-entry").len > 0: inc result
  for c in plan{"children"}.getElems: result += c.contextEntries

suite "GPUI's Edit window: the user's keybindings.json rows for editing operations":

  test "the binary exists":
    checkpoint(bin)
    ck fileExists(bin)

  test "the control: with no rows, Ctrl+Alt+J does nothing and Ctrl+Shift+K deletes the line":
    let run = typeInto("", @["control-alt-j", "control-shift-k"])
    ck run.rc == 0
    ck run.onDisk == LineDeleted
    ck run.trace.contains("edit-key j -> Ctrl+Alt+j ")
    ck not run.trace.contains("edit-key j -> Ctrl+Alt+j changed")

  test "a user row binding Ctrl+Alt+J to join-lines joins the lines":
    let run = typeInto(JoinOnCtrlAltJ, @["control-alt-j"])
    ck run.rc == 0
    ck run.onDisk == Joined
    ck run.trace.contains("edit-key j -> Ctrl+Alt+j changed")

  test "a user row rebinding the base's Ctrl+Shift+K runs the user's operation":
    let run = typeInto(JoinOnCtrlShiftK, @["control-shift-k"])
    ck run.rc == 0
    ck run.onDisk == Joined
    ck run.onDisk != LineDeleted
    ck run.trace.contains("edit-key k -> Ctrl+Shift+k changed")

  test "a user row removing the base's Ctrl+Shift+K leaves the line alone":
    let run = typeInto(NoDeleteOnCtrlShiftK, @["control-shift-k"])
    ck run.rc == 0
    ck run.onDisk == Source
    ck not run.trace.contains("edit-key k -> Ctrl+Shift+k changed")

  test "with the rows loaded, a typed character and Ctrl+S still reach the document":
    let run = typeInto(JoinOnCtrlAltJ, @["shift-q"])
    ck run.rc == 0
    ck run.onDisk == "Q" & Source
    ck run.trace.contains("edit-key q -> Q changed")
    # The key that saved is the document's, as every other: it is traced.
    ck run.trace.contains("edit-key s -> Ctrl+s ")
    ck run.trace.count("edit-key ") == 2

  test "Ctrl+Q does not quit the Edit window over unsaved edits":
    let run = typeInto("", @["x", "control-q", "y"])
    ck run.rc == 0
    ck run.onDisk == "xy" & Source
    ck run.trace.contains("edit-key q -> Ctrl+q ignored")
    ck not run.trace.contains("gesture operation app.quit")
    ck not run.trace.contains("gesture exit")

  test "Ctrl+N opens no session tab over the document":
    let run = typeInto("", @["control-n", "x"])
    ck run.rc == 0
    ck run.onDisk == "x" & Source
    ck run.trace.contains("edit-key n -> Ctrl+n ignored")
    ck not run.trace.contains("gesture operation session-tabs.new")
    ck not run.trace.contains("welcome tab")

  test "F6, Ctrl+1 and Ctrl+Shift+E leave the keys and the focus with the editor":
    let run = typeInto("", @["f6", "control-1", "control-shift-e", "x"])
    ck run.rc == 0
    ck run.onDisk == "x" & Source
    ck run.trace.contains("edit-key f6 -> F6 ignored")
    ck run.trace.contains("edit-key 1 -> Ctrl+1 ignored")
    ck run.trace.contains("edit-key e -> Ctrl+Shift+e ignored")
    ck not run.trace.contains("gesture operation layout.")

  test "Find in Files still runs from the editor, and its key is traced":
    let run = typeInto("", @["control-shift-f"])
    ck run.rc == 0
    ck run.trace.contains("gesture operation search.find-in-files")
    ck run.trace.contains("edit-key f -> Ctrl+Shift+f search.find-in-files ")
    # The omnibox took the `Ctrl+S` that followed: nothing was written.
    ck run.onDisk == Source

  test "Escape closes a right-click menu open over the Edit window, as it did":
    let dir = createTempDir("edit-user-keys-menu-", "")
    try:
      createDir(dir / "project")
      writeFile(dir / "project" / ProjectFile, Source)
      let row = windowPlan(dir, "").plan.fileRowId(ProjectFile)
      ck row.len > 0
      let opened = windowPlan(dir, "click:file:" & row & ":right")
      ck opened.plan.contextEntries == 4
      let closed = windowPlan(dir, "click:file:" & row & ":right,key:escape")
      ck closed.rc == 0
      ck closed.plan.contextEntries == 0
      ck closed.trace.contains("edit-key escape -> Esc context-menu.close ")
    finally:
      removeDir(dir)

whenEveryTestRan "every assertion ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
