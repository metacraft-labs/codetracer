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
##   * PageUp / PageDown PAGE THE VIEW WITH THE CARET: a page is the pane's
##     height, and the caret keeps its row on the screen — the sequence the
##     terminal's editor pane runs, shared through `editing_core`
##     (`beginKeyViewport` / `viewportTopAfterKey`).
##
## The SHIPPED BINARY's half — `--edit-keys` through the shim's focus
## dispatch, the file on disk, the plan, the notice's absence with its
## positive control — is `test_plat44_shipped_writes.nim`, kept apart so this
## suite stays portable (no binary to build) and can be counted by the floor.
##
## NO MOCKS. A real directory and the real editing core.

import std/[os, strutils, tempfiles, unittest]
import ../../../common/assertion_tally

import codetracer_embed
import ../app/edit_arm
import ../../view_vocabulary/editor_surface
import ../../viewmodel/tests/generators/keymap_task_set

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

proc numberedText(lines: int): string =
  ## `lines` lines, each naming its own number, so a drawn row says which
  ## line it is. The last terminator leaves one more, empty, line after them.
  for i in 1 .. lines: result.add "line " & $i & "\n"

suite "PageUp / PageDown page the view with the caret, as the terminal does":
  # A page is the pane's height at the moment of the key, and the view
  # scrolls by the lines the page took the caret, so the caret keeps its row
  # on the screen: Monaco's PageUp / PageDown, and what the terminal's
  # `tui/tests/test_editor_navigation_keys.nim` asserts of its pane.
  #
  # These cases drive the window's own key route without a window: an Edit
  # window's `key:` op (`--window-ops`) and its keydown listener both call
  # `editKey`, which calls `applyGpuiKey`; the plan report's
  # `finalViewportTop` is the arm's `viewportTop`. So
  # `codetracer-gpui --edit --window-ops=key:pagedown,key:pagedown <a long
  # file>` reports what the first case reads. Before GPUI ran the shared
  # sequence, a page was the document's default 20 rows whatever the pane
  # showed, and the view only followed the caret minimally: the caret ended
  # on the pane's last row and the next page jumped.

  const Rows = 10
    ## The pane's height: what the window's frame hands `surfaceOf`.

  test "a page is the pane's height, and the view moves with the caret, which keeps its row":
    let arm = newGpuiEditArm("", ProjectFile, numberedText(100))
    ck arm.surfaceOf(Rows).rows[0].line == 1
    # The caret on the pane's fourth row.
    for i in 1 .. 3:
      discard arm.applyGpuiKey("down", [], int64(i))
    ck caretLine(arm.doc) == 4
    ck arm.viewportTop == 1
    discard arm.applyGpuiKey("pagedown", [], 10)
    ck caretLine(arm.doc) == 4 + Rows
    ck arm.viewportTop == 1 + Rows
    discard arm.applyGpuiKey("pagedown", [], 11)
    ck caretLine(arm.doc) == 4 + 2 * Rows
    ck arm.viewportTop == 1 + 2 * Rows
    # The window the pane draws agrees: the caret is still on its fourth row.
    let s = arm.surfaceOf(Rows)
    ck s.rows[0].line == 1 + 2 * Rows
    ck s.rows[3].line == caretLine(arm.doc)
    ck "line " & $(4 + 2 * Rows) in s.rows[3].text
    discard arm.applyGpuiKey("pageup", [], 12)
    ck caretLine(arm.doc) == 4 + Rows
    ck arm.viewportTop == 1 + Rows
    discard arm.applyGpuiKey("pageup", [], 13)
    ck caretLine(arm.doc) == 4
    ck arm.viewportTop == 1

  test "the page follows a resized pane":
    let arm = newGpuiEditArm("", ProjectFile, numberedText(100))
    discard arm.surfaceOf(Rows)
    # The window grew; its next frame drew fifteen rows.
    discard arm.surfaceOf(15)
    discard arm.applyGpuiKey("pagedown", [], 1)
    ck caretLine(arm.doc) == 1 + 15
    ck arm.viewportTop == 1 + 15

  test "Shift+PageDown extends the selection by a page and pages the view too":
    let arm = newGpuiEditArm("", ProjectFile, numberedText(100))
    discard arm.surfaceOf(Rows)
    discard arm.applyGpuiKey("pagedown", ["shift"], 1)
    ck arm.doc.hasSelection
    ck caretLine(arm.doc) == 1 + Rows
    ck arm.viewportTop == 1 + Rows

  test "Emacs's C-v pages the view as PageDown does: the operation decides, not the key":
    let arm = newGpuiEditArm("", ProjectFile, numberedText(100), bkEmacs)
    discard arm.surfaceOf(Rows)
    discard arm.applyGpuiKey("v", ["control"], 1)
    ck caretLine(arm.doc) == 1 + Rows
    ck arm.viewportTop == 1 + Rows

  test "near the end the view stops and the caret goes on, to the last line":
    # One hundred numbered lines and the empty one after them: the last full
    # window starts at line 101 - 10 + 1 = 92.
    let arm = newGpuiEditArm("", ProjectFile, numberedText(100))
    discard arm.surfaceOf(Rows)
    ck arm.doc.lineCount == 101
    for i in 1 .. 89:
      discard arm.applyGpuiKey("down", [], int64(i))
    # Walked down with the minimal follow: line 90 on the pane's last row.
    ck caretLine(arm.doc) == 90
    ck arm.viewportTop == 81
    discard arm.applyGpuiKey("pagedown", [], 100)
    ck caretLine(arm.doc) == 100
    ck arm.viewportTop == 91
    discard arm.applyGpuiKey("pagedown", [], 101)
    ck caretLine(arm.doc) == 101
    ck arm.viewportTop == 92
    # Nothing is left to page to: neither the caret nor the view moves.
    discard arm.applyGpuiKey("pagedown", [], 102)
    ck caretLine(arm.doc) == 101
    ck arm.viewportTop == 92
    discard arm.applyGpuiKey("pageup", [], 103)
    ck caretLine(arm.doc) == 101 - Rows
    ck arm.viewportTop == 92 - Rows

  test "a key that is not a page keeps the minimal follow":
    # The control for the cases above: an arrow past the pane's last row
    # moves the view by one line, not by a page.
    let arm = newGpuiEditArm("", ProjectFile, numberedText(100))
    discard arm.surfaceOf(Rows)
    for i in 1 .. Rows:
      discard arm.applyGpuiKey("down", [], int64(i))
    ck caretLine(arm.doc) == 1 + Rows
    ck arm.viewportTop == 2

whenEveryTestRan "CHECKS":
  echo "CHECKS: ", CHECKS
  check CHECKS > 0
