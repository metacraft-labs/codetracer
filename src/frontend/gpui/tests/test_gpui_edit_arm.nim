## PLAT-44 — the GPUI edit arm WRITES the editing core.
##
## Run:
##   nim c -r --path:src/frontend/viewmodel src/frontend/gpui/tests/test_gpui_edit_arm.nim
##
## What this suite asserts, below the window (the window is
## `ci/test/plat44-edit-window.sh`, and the shipped binary's headless reading
## is the last suite here):
##
##   * GPUI's keystroke spelling decodes to the product's canonical key names —
##     every key PLAT-31's divergent tasks use, plus navigation and `Ctrl+s`;
##   * a keystroke CHANGES the buffer, through `editing_core.applyKey` under
##     `editScopeOf` — the terminal's call and scope — and `Ctrl+s` WRITES THE
##     FILE, on a real directory;
##   * a read-only buffer STILL REFUSES a keystroke from this arm (PLAT-34 once
##     took a route around the filters);
##   * the surface is writable and agrees with the edit-mode contract;
##   * a CI log's virtual arm (`newGpuiVirtualReadOnlyArm`) carries the
##     read-only filter: typing, a paste and an undo change nothing, and a
##     save writes nothing.
##
## The SHIPPED BINARY's half — `--edit-keys` through the shim's focus
## dispatch, the file on disk, the plan, the notice's absence with its
## positive control — is `test_plat44_shipped_writes.nim`, kept apart so this
## suite stays portable (no binary to build) and can be counted by the floor.
##
## NO MOCKS. A real directory and the real editing core.

import std/[os, strutils, tables, tempfiles, unittest]
import ../../../common/assertion_tally

import codetracer_embed
import ../app/edit_arm
import ../../view_vocabulary/editor_surface
import ../../viewmodel/tests/generators/keymap_task_set
import ../../test_support/editing_core_hooks

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  ProjectFile = "doc.txt"
  ProjectText = "alpha beta\ngamma\n"

proc gpuiSpellingOf(name: string): (string, seq[string]) =
  ## The inverse of `canonicalKeyOfGpui` for the names this suite needs — how
  ## GPUI's `keystroke.key` + modifiers spell a canonical key. Written out
  ## rather than derived from the decoder's table, so the law below compares
  ## two independent spellings.
  case name
  of "Esc": ("escape", @[])
  of "Enter": ("enter", @[])
  of "Tab": ("tab", @[])
  of "Backspace": ("backspace", @[])
  of "Space": ("space", @[])
  of "Up": ("up", @[])
  of "Down": ("down", @[])
  of "Left": ("left", @[])
  of "Right": ("right", @[])
  else:
    if name.startsWith("Ctrl+"):
      let rest = name[5 .. ^1]
      if rest.len == 1: (rest, @["control"])
      else: (rest.toLowerAscii, @["control"])
    elif name.len == 1 and name[0] in 'A'..'Z':
      ($name[0].toLowerAscii, @["shift"])
    else: (name, @[])

suite "PLAT-44: GPUI keystrokes decode to the product's key names":

  test "every key the divergent tasks use, plus navigation and save":
    var names = @["Esc", "Enter", "Up", "Down", "Left", "Right", "Ctrl+s",
                  "Backspace", "Space"]
    for t in TaskSet:
      for k in t.vimKeys & t.kakouneKeys:
        if k notin names: names.add k
    ck names.len > 40
    for n in names:
      let (key, mods) = gpuiSpellingOf(n)
      checkpoint(n & " <- " & key & " " & $mods)
      ck canonicalKeyOfGpui(key, mods) == n

  test "a shifted symbol decodes the same from either GPUI spelling":
    # Which of the two a platform sends is measured by the window lane; the
    # decoder must not depend on it.
    for (unshifted, shifted) in [("`", "~"), (".", ">"), (",", "<"),
                                 ("1", "!"), ("9", "("), ("/", "?")]:
      ck canonicalKeyOfGpui(unshifted, ["shift"]) == shifted
      ck canonicalKeyOfGpui(shifted, ["shift"]) == shifted
      ck canonicalKeyOfGpui(shifted, []) == shifted

  test "Shift+Tab keeps its prefix, and the platform key is Meta":
    ck canonicalKeyOfGpui("tab", ["shift"]) == "Shift+Tab"
    # GPUI's `platform` (Cmd / Super / Win) is the keymaps' `Meta`, in the
    # one modifier order every front end shares (Base-Keymaps §2).
    ck canonicalKeyOfGpui("a", ["platform"]) == "Meta+a"
    ck canonicalKeyOfGpui("a", ["platform", "shift", "control"]) ==
      "Ctrl+Shift+Meta+a"
    ck canonicalKeyOfGpui("mediaplay", []) == ""

suite "PLAT-44: the arm writes the core, and saves through the project writer":

  test "a keystroke changes the buffer, and Ctrl+s writes the file":
    let dir = createTempDir("plat44-", "-project")
    try:
      writeFile(dir / ProjectFile, ProjectText)
      let arm = newGpuiEditArm(dir, ProjectFile, ProjectText)
      let typed = arm.applyGpuiKey("z", [], 1)
      ck typed.name == "z"
      ck typed.outcome == eoChanged
      ck arm.text == "z" & ProjectText
      ck arm.isDirty
      # Not yet on disk: the model changing and the file changing are two
      # facts.
      ck readFile(dir / ProjectFile) == ProjectText
      let saved = arm.applyGpuiKey("s", ["control"], 2)
      ck saved.saved
      ck readFile(dir / ProjectFile) == "z" & ProjectText
      ck not arm.isDirty
      ck arm.status == "wrote " & ProjectFile
      # Undo from a real key, through the model.
      discard arm.applyGpuiKey("z", ["control"], 3)
      ck arm.text == ProjectText
    finally:
      removeDir(dir)

  test "under Vim the same keys mean Vim's commands, and Vim's own save writes":
    let dir = createTempDir("plat44-", "-vim")
    try:
      writeFile(dir / ProjectFile, ProjectText)
      let arm = newGpuiEditArm(dir, ProjectFile, ProjectText, bkVim)
      discard arm.applyGpuiKey("x", [], 1)       # delete-char-forward
      ck arm.text == ProjectText[1 .. ^1]
      let saved = arm.applyGpuiKey("s", ["control"], 2)
      ck saved.saved
      ck readFile(dir / ProjectFile) == ProjectText[1 .. ^1]
    finally:
      removeDir(dir)

  test "the surface is writable, and so is the contract — they no longer disagree":
    let arm = newGpuiEditArm("", ProjectFile, ProjectText)
    let surface = arm.surfaceOf(20)
    ck surface.mutable
    ck surface.mutable == sourceContractFor(pmEdit).mutable
    ck surface.notice.len == 0

  test "the pane FOLLOWS THE CARET down a long file, with the minimal scroll":
    # Until the arm carried a viewport, its surface always began at line 1:
    # a caret moved below the fold edited text nobody could see.
    var text = ""
    for i in 1 .. 100: text.add "line " & $i & "\n"
    let arm = newGpuiEditArm("", ProjectFile, text)
    let first = arm.surfaceOf(10)
    ck first.rows[0].line == 1
    for i in 1 .. 30:
      discard arm.applyGpuiKey("down", [], int64(i))
    let s = arm.surfaceOf(10)
    # Caret on line 31 in a 10-row pane: the window is 22 … 31, not centred.
    ck s.rows[0].line == 22
    ck s.rows[^1].line == 31
    ck "line 31" in s.rows[^1].text
    # …and back up: one line above the window moves it by exactly one.
    for i in 1 .. 10:
      discard arm.applyGpuiKey("up", [], int64(100 + i))
    ck arm.surfaceOf(10).rows[0].line == 21

  test "a READ-ONLY buffer still refuses a keystroke from this arm":
    let dir = createTempDir("plat44-", "-ro")
    try:
      writeFile(dir / ProjectFile, ProjectText)
      let arm = newGpuiEditArm(dir, ProjectFile, ProjectText)
      arm.doc.state.filters.add TransactionFilter(kind: tfReadOnly)
      let refused = arm.applyGpuiKey("z", [], 1)
      ck refused.outcome != eoChanged
      ck arm.text == ProjectText
      # THE CONTROL: the same key without the filter does change it, so the
      # refusal above is the filter's and not a key that does nothing.
      let open = newGpuiEditArm(dir, ProjectFile, ProjectText)
      ck open.applyGpuiKey("z", [], 1).outcome == eoChanged
    finally:
      removeDir(dir)

suite "a CI log's virtual arm is read-only, not only unsaveable":
  # `newGpuiVirtualReadOnlyArm` once set only the arm's flag, which `save`
  # reads and `applyKey` does not: every key below edited the log. The
  # window's route to it is `test_gpui_ci_log_editor.nim`.
  const
    LogUri = "ct-ci://run/0193a6f2/log"
    LogText = "collected 3 items\nAssertionError: 100.01 != 100.00"

  test "it opens with its URI and its text, the document read-only":
    let arm = newGpuiVirtualReadOnlyArm(LogUri, LogText)
    ck arm.path == LogUri
    ck arm.text == LogText
    ck arm.readOnly
    ck arm.doc.isReadOnly
    ck not arm.surfaceOf(20).mutable
    # Its notice is its own, not the medium's "no text buffer yet".
    ck arm.surfaceOf(20).notice == "Read-only virtual CI log"

  test "typing, a paste and an undo change nothing; the control changes":
    let arm = newGpuiVirtualReadOnlyArm(LogUri, LogText)
    ck arm.applyGpuiKey("z", [], 1).outcome != eoChanged
    arm.doc.offerClipboard("PASTED")
    ck arm.applyGpuiKey("v", ["control"], 2).outcome != eoChanged
    ck arm.applyGpuiKey("z", ["control"], 3).outcome != eoChanged
    ck arm.text == LogText
    ck arm.changes == 0
    ck not arm.isDirty
    # THE CONTROL: the same keys in a writable arm type and paste, so the
    # refusals above are the filter's and not keys that do nothing.
    let open = newGpuiEditArm("", ProjectFile, LogText)
    ck open.applyGpuiKey("z", [], 1).outcome == eoChanged
    open.doc.offerClipboard("PASTED")
    ck open.applyGpuiKey("v", ["control"], 2).outcome == eoChanged
    ck "PASTED" in open.text

  test "a save writes nothing, and says why":
    let dir = createTempDir("ci-log-", "-cwd")
    let before = getCurrentDir()
    try:
      # The arm has no project: a write would land relative to here.
      setCurrentDir(dir)
      let arm = newGpuiVirtualReadOnlyArm(LogUri, LogText)
      let saved = arm.applyGpuiKey("s", ["control"], 1)
      ck not saved.saved
      ck arm.saves == 0
      ck arm.status == "Read-only virtual buffer cannot be saved: " & LogUri
      var written: seq[string] = @[]
      for f in walkDirRec(dir, relative = true):
        written.add f
      ck written.len == 0
    finally:
      setCurrentDir(before)
      removeDir(dir)

suite "a closed folder lets its documents go":
  test "a buffer no root in use covers is released, once; a covered one is kept":
    # The core keeps the last documents' derivations for a switch back;
    # without the release a closed folder's files stayed alive in it. A
    # buffer lives while any root in use covers its file, whoever opened it:
    # /r/src/x.nim, edited under /r, outlives /r while /r/src is open.
    var editArms = initTable[string, GpuiEditArm]()
    let a = newGpuiEditArm("/r", "a.nim", "let a = 1\nlet b = 2\n")
    let x = newGpuiEditArm("/r", "src/x.nim", "let c = 3\n")
    let other = newGpuiEditArm("/open", "c.nim", "let d = 4\n")
    # `other` is derived first; then `a` and `x` are moved and edited; then
    # a motion in `other` finds its derivation, leaving theirs in the core.
    discard other.applyGpuiKey("right", [], 1)
    discard a.applyGpuiKey("right", [], 2)
    discard a.applyGpuiKey("x", [], 3)
    discard x.applyGpuiKey("z", [], 4)
    discard other.applyGpuiKey("left", [], 5)
    editArms["/r/a.nim"] = a
    editArms["/r/src/x.nim"] = x
    editArms["/open/c.nim"] = other
    ck "/r".covers("/r/src/x.nim") and "/r/src".covers("/r/src/x.nim")
    ck not "/r/s".covers("/r/src/x.nim") and not "/r".covers("/r")
    ck a.doc.derivationsHeld()
    # /r leaves while /r/src and /open are in use: a.nim is released.
    ck editArms.releaseUncovered(["/r/src", "/open"]) == 1
    ck not a.doc.derivationsHeld()
    ck not editArms.hasKey("/r/a.nim")
    ck editArms.getOrDefault("/r/src/x.nim") == x
    ck x.text.startsWith("z")
    # /r/src leaves too: x.nim released now, and only once.
    ck editArms.releaseUncovered(["/open"]) == 1
    ck not editArms.hasKey("/r/src/x.nim")
    ck editArms.releaseUncovered(["/open"]) == 0
    # Another folder's file is kept, with its derivation, and still edits.
    ck editArms.hasKey("/open/c.nim")
    ck other.doc.derivationsHeld()
    discard other.applyGpuiKey("y", [], 6)
    ck other.text.startsWith("y") or "y" in other.text

whenEveryTestRan "CHECKS":
  echo "CHECKS: ", CHECKS
  check CHECKS > 0
