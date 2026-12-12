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
##   * a PRODUCT key the document hands back is neither an error nor nothing:
##     `F9` toggles the breakpoint on the caret's line, in the set the glyph
##     column toggles, and the notice says so, as it does after the column's
##     press; no row of the CUA editor table raises through the arm;
##   * under Vim and Kakoune, whose documents hand `F9` nothing back (the
##     product's navigation table binds it), the router's answer run through
##     `runProductOperation` is the same toggle with the same note.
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
import ../../viewmodel/keymap/cua_keymap
import ../../../common/key_names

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

suite "F9 in an Edit window toggles the caret's breakpoint, and says so":
  # The CUA base binds `F9` to `editor.toggle-breakpoint` with no product
  # mode in its `when` (`cua_keymap`), because breakpoints belong to the
  # project: an Edit window's glyph column toggles them
  # (`toggleBreakpointAt`), and the terminal's Edit mode answers `F9` at the
  # caret (`edit_binding.togglePointAt`). The key reaches this arm's
  # document, whose own keymap hands that PRODUCT operation back rather than
  # running it (`KeyApplication.productOperation`). Before the document
  # handed it back, the operation raised out of the arm ("no operation named
  # 'editor.toggle-breakpoint'"), which `--window-ops` reported as a malformed
  # event; after, the arm dropped it, and the key did nothing at all and said
  # nothing. Both are a key the user cannot tell from a broken one.

  test "F9 puts a breakpoint on the caret's line, and F9 again takes it away":
    let arm = newGpuiEditArm("", ProjectFile, ProjectText)
    discard arm.applyGpuiKey("down", [], 1)
    ck caretLine(arm.doc) == 2
    let placed = arm.applyGpuiKey("f9", [], 2)
    ck placed.name == "F9"
    # The document handed the operation back (spelled here independently of
    # the arm's constant), and did not count it as its own key.
    ck placed.productOperation == "editor.toggle-breakpoint"
    ck placed.outcome == eoIgnored
    # The key changes the project's breakpoints, never the document...
    ck arm.text == ProjectText
    ck not arm.isDirty
    ck arm.points.len == 1
    if arm.points.len == 1:
      ck arm.points[0].line == 2
      ck arm.points[0].kind == epkBreakpoint
      ck arm.points[0].enabled
      ck arm.points[0].path == ProjectFile
    # ...and the Edit window says what the key did on the editor's notice
    # (it has no status bar), in the terminal's words, with the mark drawn
    # in the glyph column of that line and no other.
    ck arm.status == "breakpoint at " & ProjectFile & ":2"
    let shown = arm.surfaceOf(20)
    ck shown.notice == arm.status
    ck shown.rows.len >= 2
    if shown.rows.len >= 2:
      ck shown.rows[0].mark == emNone
      ck shown.rows[1].line == 2
      ck shown.rows[1].mark == emBreakpoint
    # The same key takes it away, and says so.
    let removed = arm.applyGpuiKey("f9", [], 3)
    ck removed.name == "F9"
    ck arm.points.len == 0
    ck arm.status == "removed the breakpoint at " & ProjectFile & ":2"
    let cleared = arm.surfaceOf(20)
    ck cleared.notice == arm.status
    ck cleared.rows.len >= 2
    if cleared.rows.len >= 2:
      ck cleared.rows[1].mark == emNone
    ck arm.text == ProjectText

  test "F9 and the glyph column's press toggle ONE set of breakpoints":
    # A press in the glyph column places the breakpoint; F9 on that line
    # removes it, and F9 on another line adds a second one there, so the
    # key and the gutter beside it can never disagree about what is set.
    # The press is `toggleBreakpointAt`, the call the Edit window's press
    # makes (`main.nim`, `pfToggleBreakpoint`).
    let arm = newGpuiEditArm("", ProjectFile, ProjectText)
    arm.toggleBreakpointAt(1)
    ck arm.points.len == 1
    ck arm.status == "breakpoint at " & ProjectFile & ":1"
    discard arm.applyGpuiKey("f9", [], 1)
    ck arm.points.len == 0
    ck arm.status == "removed the breakpoint at " & ProjectFile & ":1"
    arm.toggleBreakpointAt(1)
    discard arm.applyGpuiKey("down", [], 2)
    discard arm.applyGpuiKey("f9", [], 3)
    ck arm.points.len == 2
    if arm.points.len == 2:
      ck arm.points[0].line == 1
      ck arm.points[1].line == 2
    ck arm.status == "breakpoint at " & ProjectFile & ":2"
    # The press on F9's line takes F9's breakpoint away, and the notice
    # follows it: a press that toggled silently left "breakpoint at …:2"
    # describing a breakpoint that was gone.
    arm.toggleBreakpointAt(2)
    ck arm.points.len == 1
    if arm.points.len == 1:
      ck arm.points[0].line == 1
    ck arm.status == "removed the breakpoint at " & ProjectFile & ":2"
    ck arm.surfaceOf(20).notice == arm.status

  test "THE CONTROL: a key the document runs leaves the breakpoints alone":
    # Without it, a test that F9 changed the breakpoints could be passed by
    # an arm that toggled one on every key.
    let arm = newGpuiEditArm("", ProjectFile, ProjectText)
    discard arm.applyGpuiKey("f9", [], 1)
    ck arm.points.len == 1
    let typed = arm.applyGpuiKey("z", [], 2)
    ck typed.outcome == eoChanged
    ck typed.productOperation == ""
    ck arm.text == "z" & ProjectText
    ck arm.points.len == 1
    discard arm.applyGpuiKey("down", [], 3)
    ck arm.points.len == 1
    if arm.points.len == 1:
      ck arm.points[0].line == 1

  test "a READ-ONLY document still takes F9: a breakpoint is not an edit":
    let arm = newGpuiEditArm("", ProjectFile, ProjectText)
    arm.doc.state.filters.add TransactionFilter(kind: tfReadOnly)
    # The filter is on: a typed key is refused...
    ck arm.applyGpuiKey("z", [], 1).outcome != eoChanged
    ck arm.text == ProjectText
    # ...and F9 still places the breakpoint and says so.
    discard arm.applyGpuiKey("f9", [], 2)
    ck arm.points.len == 1
    ck arm.status == "breakpoint at " & ProjectFile & ":1"
    ck arm.text == ProjectText

  test "under Vim and Kakoune the router's answer for F9 is the same toggle":
    # Vim and Kakoune bind `F9` (and `Space` in Normal mode) to the toggle
    # in the product's NAVIGATION table, which the document does not hold:
    # their document ignores the key and hands nothing back, so the arm alone
    # would drop it. The window's `editKey` then runs the shared router's
    # answer through `runProductOperation` — the operation, not the key, so
    # the toggle and its note are CUA's.
    for model in [bkVim, bkKakoune]:
      checkpoint $model
      let arm = newGpuiEditArm("", ProjectFile, ProjectText, model)
      let key = arm.applyGpuiKey("f9", [], 1)
      ck key.name == "F9"
      ck key.outcome == eoIgnored
      ck key.productOperation == ""
      ck arm.points.len == 0
      ck arm.status == ""
      ck arm.runProductOperation("editor.toggle-breakpoint")
      ck arm.points.len == 1
      if arm.points.len == 1:
        ck arm.points[0].line == 1
      ck arm.status == "breakpoint at " & ProjectFile & ":1"
      ck arm.text == ProjectText
      # Only that operation runs here: another product operation, and none,
      # are not run and change nothing.
      ck not arm.runProductOperation("editor.toggle-inline-breakpoint")
      ck not arm.runProductOperation("editor.scroll-line-down")
      ck not arm.runProductOperation("")
      ck arm.points.len == 1
      ck arm.status == "breakpoint at " & ProjectFile & ":1"
    # Vim's Normal-mode `Space` is the navigation table's too: the document
    # hands it nothing back either.
    let vim = newGpuiEditArm("", ProjectFile, ProjectText, bkVim)
    let space = vim.applyGpuiKey("space", [], 1)
    ck space.name == "Space"
    ck space.outcome == eoIgnored
    ck space.productOperation == ""
    ck vim.text == ProjectText

  test "no row of the CUA editor table raises through the arm":
    # The editor table's PRODUCT rows are the class F9 belongs to: each is
    # handed back by the document. Through the arm, every row of the shipped
    # table, as its canonical chords: none raises, a handed-back one leaves
    # the document as it was, and only the breakpoint toggle changes the
    # breakpoints. A row whose key a host performs (`Ctrl+S`) really writes,
    # so the project is a real directory.
    let dir = createTempDir("plat44-", "-cua-rows")
    try:
      writeFile(dir / ProjectFile, ProjectText)
      var handedBack, toggled = 0
      for row in CuaRows:
        if row.table.len != 0: continue
        if row.platforms.len > 0 and pkLinux notin row.platforms: continue
        let chords = normalizeChordSequence(row.chords).splitWhitespace()
        if chords.len == 0: continue
        let arm = newGpuiEditArm(dir, ProjectFile, ProjectText)
        var last: GpuiKeyResult
        for i, chord in chords:
          last = arm.applyCanonicalKey(chord, int64(1_000 + i))
        checkpoint row.chords & " -> " & row.operation & " handed back '" &
                   last.productOperation & "'"
        if last.productOperation.len == 0:
          continue
        inc handedBack
        ck last.outcome == eoIgnored
        ck arm.text == ProjectText
        if last.productOperation == "editor.toggle-breakpoint":
          inc toggled
          ck arm.points.len == 1
          ck arm.status.startsWith("breakpoint at ")
        else:
          ck arm.points.len == 0
      # F9, and the scrolls, word wrap and find rows the document hands back.
      ck toggled >= 1
      ck handedBack >= 12
    finally:
      removeDir(dir)

whenEveryTestRan "CHECKS":
  echo "CHECKS: ", CHECKS
  check CHECKS > 0
