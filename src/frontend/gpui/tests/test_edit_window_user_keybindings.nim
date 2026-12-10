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
## Each case is one run of `codetracer-gpui --edit <project> --report-plan
## --edit-keys=<keys>,control-s` with the run's own `keybindings.json`
## (`CODETRACER_KEYBINDINGS`). The keys go through the shim's own focus
## dispatch to the editor pane's listener — the path a window's keys take
## (`test_plat44_shipped_writes.nim`). Read back: the FILE ON DISK after
## `Ctrl+S`, and the window's key trace (`CODETRACER_GPUI_EDIT_TRACE=1`, one
## `edit-key <key> -> <name> <outcome> <ms>ms` line per key, the record
## `ci/test/plat68-cua-window.sh` reads).
##
## No mocks: the shipped binary, the real shim, a real directory.

import std/[os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ../../../common/assertion_tally
import ./gpui_child_env

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 20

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
    ## The run's stderr: the Edit window's `edit-key` lines.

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

whenEveryTestRan "every assertion ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
