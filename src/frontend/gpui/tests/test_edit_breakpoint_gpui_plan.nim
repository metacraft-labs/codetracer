## test_edit_breakpoint_gpui_plan.nim — `editor.toggle-breakpoint` in GPUI's
## Edit window, read off the SHIPPED binary's window plan
## (`codetracer-gpui --edit --report-window-plan --window-ops=…`): the key
## through the window's own `editKey`, the press through its glyph column,
## and what the editor's notice and gutter say afterwards.
##
## `test_gpui_edit_arm.nim` holds the arm; this holds the WINDOW around it —
## the order `editKey` asks its questions in. A replay-only key is inert and
## says so; a key whose answer is the toggle runs it, whether the document
## handed the operation back (CUA's `F9`) or ignored the key and the router
## answered (Vim's and Kakoune's `F9` and `Space`, which their navigation
## table binds); a key the document types stays typed. A change that let
## another step take `F9` first would turn the toggle back into a note or
## into silence, and these runs would see it.
##
## No mocks: the binary, the editing core and the folder on disk are the
## product's.

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles,
            unittest]
import ../../../common/assertion_tally

import ./gpui_child_env
import ../app/leaves   # the editor's row and mark attribute names

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 19

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  W = 1440
  H = 1000
  ProjectFile = "doc.txt"
  ProjectText = "alpha\nbeta\ngamma\n"
  NoticeAttribute = "data-ct-editor-notice"
    ## The editor's notice, as the editor leaf draws it (`leaves`).
  NoMark = "emNone"

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")

type Shown = object
  ## What the Edit window showed after its ops.
  notice: string
    ## The editor's notice ("" when it drew none).
  marks: seq[(string, string)]
    ## Each line whose glyph column carries a mark, with the mark.
  trace: string
    ## The window's stderr: one `edit-key` line per key the editor took.

proc attr(n: JsonNode; name: string): string =
  let a = n{"attributes"}
  if a != nil and a.kind == JObject: a{name}.getStr else: ""

proc has(n: JsonNode; name: string): bool =
  let a = n{"attributes"}
  a != nil and a.kind == JObject and a.hasKey(name)

proc read(plan: JsonNode; shown: var Shown) =
  ## The notice and the marks, from every node of the plan.
  if plan.kind != JObject: return
  if plan.has(NoticeAttribute):
    shown.notice = plan.attr(NoticeAttribute)
  if plan.has(EditorMarkAttribute) and plan.has(EditorRowAttribute):
    let mark = plan.attr(EditorMarkAttribute)
    if mark.len > 0 and mark != NoMark:
      shown.marks.add (plan.attr(EditorRowAttribute), mark)
  for c in plan{"children"}.getElems:
    read(c, shown)

proc editWindow(ops: string; keymap = "cua"): Shown =
  ## The Edit window over a one-file folder (`doc.txt`, the caret on line 1)
  ## after `ops`, under `keymap`. Raises when the run exits non-zero — the
  ## defect this suite began from was a run that did.
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let project = createTempDir("edit-breakpoint-folder-", "")
  writeFile(project / ProjectFile, ProjectText)
  let state = createTempDir("edit-breakpoint-gpui-", "")
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env["CODETRACER_TUI_LAYOUT_DIR"] = state
  env["XDG_STATE_HOME"] = state
  env["XDG_CONFIG_HOME"] = state / "config"
  env["CODETRACER_HOME"] = state / "ct-home"
  env["CODETRACER_KEYBINDINGS"] = state / "keybindings.json"
  env["CODETRACER_GPUI_EDIT_TRACE"] = "1"
  let args = @["--edit", "--report-window-plan", "--width=" & $W,
               "--height=" & $H, "--keymap=" & keymap,
               "--window-ops=" & ops, project]
  let errFile = genTempPath("edit-breakpoint-gpui-", ".err")
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)),
             bin] & args, env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  result.trace = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  removeDir(state)
  removeDir(project)
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & result.trace)
    raise newException(IOError, "the window plan run failed (" & keymap &
                       ", " & ops & ")")
  read(parseJson(output), result)

suite "a key toggles the caret's breakpoint in the Edit window":
  test "CUA: F9 places it and says so; F9 again takes it away":
    let once = editWindow("key:f9")
    ck once.notice == "breakpoint at " & ProjectFile & ":1"
    ck once.marks == @[("1", "emBreakpoint")]
    let twice = editWindow("key:f9,key:f9")
    ck twice.notice == "removed the breakpoint at " & ProjectFile & ":1"
    ck twice.marks.len == 0

  test "Vim and Kakoune: F9 is their navigation table's, and toggles alike":
    # Their documents ignore `F9` and hand nothing back; the router's answer
    # is what runs, with CUA's note.
    for keymap in ["vim", "kakoune"]:
      checkpoint keymap
      let shown = editWindow("key:f9", keymap)
      ck shown.notice == "breakpoint at " & ProjectFile & ":1"
      ck shown.marks == @[("1", "emBreakpoint")]

  test "Vim: Space toggles in Normal mode, and is typed in Insert mode":
    let normal = editWindow("key:space", "vim")
    ck normal.notice == "breakpoint at " & ProjectFile & ":1"
    ck normal.marks == @[("1", "emBreakpoint")]
    # The router is asked only AFTER the document, so a key the document
    # types is never taken from it.
    let insert = editWindow("key:i,key:space", "vim")
    ck insert.marks.len == 0
    ck "breakpoint" notin insert.notice
    ck insert.trace.contains("edit-key space -> Space changed")

  test "a replay-only key is still inert, and says why":
    # The router's FIRST answer for the key, before the document sees it:
    # unchanged by the toggle's route after the document.
    let shown = editWindow("key:f12")
    ck "needs a replay session" in shown.notice
    ck shown.marks.len == 0

suite "the glyph column's press in the Edit window":
  test "a press places the breakpoint and says so":
    let shown = editWindow("click:gutter:2")
    ck shown.notice == "breakpoint at " & ProjectFile & ":2"
    ck shown.marks == @[("2", "emBreakpoint")]

  test "the press and F9 toggle ONE set, and the notice follows the last":
    let shown = editWindow("click:gutter:1,key:f9")
    ck shown.notice == "removed the breakpoint at " & ProjectFile & ":1"
    ck shown.marks.len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
