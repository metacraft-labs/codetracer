## What the terminal front-end's binding reads off the terminal's screen
## (`ct_tui_screen`), over screens of the terminal front-end kept under
## `fixtures/`, read and resolved as a run reads them: `readSurface` builds
## the page objects, `surface.locate` resolves a step's `at:` and
## `surface.readNode` reads its properties.
##
## No mocks: the reader is a pure function of a screen. A fixture is a
## screen's text, as the runner saves a still (`<step>.txt`), without the
## trailing blanks of its rows. It is read on one ground, with no cursor; a
## test that needs a caret on the screen draws it into the cells as the
## front-end draws it.
##
## `unfocused-editor-after-click.txt` is the screen the click on line 26 of
## tracing/trace-macro-at-caret.yaml left on a loaded machine, before the TUI
## drew the click's answer: Debug mode at 200 × 50 cells, the Nim project's
## `tracing.nim` stopped on line 18, the editor without the focus and no
## caret. It is drawn after the front-end's layout (the top bar, the default
## panes, the source pane's gutter, the status line), with the run's
## temporary directory written as `/tmp/scenario`; the panes no test here
## reads (Files, Variables, Call Trace) are approximate or blank.

import std/[json, os, sequtils, strutils, unittest]
from std/unicode import runes, `$`
import demo_video_script/[backend, surface]
import ./ct_tui_screen

const
  Fixtures = currentSourcePath().parentDir / "fixtures"
  TerminalWidth = 200
    ## The width of the terminal a scenario runs the front-end in when its
    ## stage names none (`ct_term_binding.launchTui`). A fixture's rows keep
    ## no trailing blanks, and are padded back to it.

proc savedScreen(name: string): ScreenGrid =
  ## The still `fixtures/<name>`, as cells: one per character on one ground,
  ## each row padded with blanks to the terminal's width, no cursor.
  var lines = readFile(Fixtures / name).splitLines()
  if lines.len > 0 and lines[^1].len == 0: lines.setLen(lines.len - 1)
  result = ScreenGrid(width: TerminalWidth, height: lines.len)
  for line in lines:
    var row: seq[GridCell]
    for ch in line.runes: row.add GridCell(text: $ch, bg: "d", fg: "d")
    doAssert row.len <= TerminalWidth, name & ": a row is wider than the terminal"
    while row.len < TerminalWidth: row.add GridCell(text: " ", bg: "d", fg: "d")
    result.rows.add row

proc locateOne(t: Tree; segments: JsonNode): SurfaceNode =
  ## The one instance `segments` names on `t`, resolved as a step's `at:` is.
  var idx: SurfaceIndex
  let found = idx.locate(t, %*{"segments": segments})
  doAssert found.outcome == loOne,
    $segments & " names " & $found.outcome & " instance: " & found.candidates.join(", ")
  idx.lookup(t, found.instance)

proc linesOf(t: Tree; editor: SurfaceNode): seq[SurfaceNode] =
  for n in t.kids(editor):
    if n.role == "line": result.add n

proc columnOf(g: ScreenGrid; row: int; text: string): int =
  ## The cell `text` starts at on `row`, or -1.
  var wanted: seq[string]
  for ch in text.runes: wanted.add $ch
  for c in 0 .. g.width - wanted.len:
    var hit = true
    for k, ch in wanted:
      if g.rows[row][c + k].text != ch:
        hit = false
        break
    if hit: return c
  -1

let
  Tracing = %*[{"role": "editor", "keys": {"file": "tracing.nim"}}]
  TwiceLine = %*[{"role": "editor", "keys": {"file": "tracing.nim"}},
                 {"role": "line", "keys": {"number": "26"}}]

suite "the terminal front-end's editor, read off a saved screen":
  test "an editor without the focus reads no caret: caret-line 0, no line with the caret":
    # The click was sent and the TUI had not yet drawn its answer, so the
    # editor holds no focus and no caret is drawn. That is a reading
    # (`caret-line` is 0 when the editor shows no caret, as the desktop's
    # binding reads it), not a property the terminal cannot read: read as
    # unreadable, `expect caret-at(26)` failed as `unsupported`, and a `wait`
    # on the caret could never be met.
    let t = readSurface(savedScreen("unfocused-editor-after-click.txt"))
    let editor = t.locateOne(Tracing)
    let props = readNode(editor, @["focused", "caret-line", "current-line"])
    check not props["focused"].getBool
    check props["caret-line"].getInt == 0
    # the recording's stop, in the static block, is read as before
    check props["current-line"].getInt in 18 .. 21
    # the clicked line is on the screen, without the caret …
    check readNode(t.locateOne(TwiceLine), @["text", "caret"]) == %*{"text": "twice:", "caret": false}
    # … and so is every other line of the file, all of it on the screen
    let lines = t.linesOf(editor)
    check lines.mapIt(it.props["number"].getInt) == toSeq(1 .. 27)
    for line in lines:
      check not readNode(line, @["caret"])["caret"].getBool

  test "the caret, once drawn, is on the clicked line and no other":
    # The same screen once the TUI has drawn the click's answer (the passing
    # run's): the read-only editor's caret is one reversed cell in the code,
    # here at the start of line 26's text; a writable editor's is the
    # terminal's cursor.
    let saved = savedScreen("unfocused-editor-after-click.txt")
    let row = int(readSurface(saved).locateOne(TwiceLine).y)
    let col = saved.columnOf(row, "twice:")
    check col > 0
    var reversed = saved
    reversed.rows[row][col].inverse = true
    var cursor = saved
    cursor.cursorVisible = true
    cursor.cursorRow = row
    cursor.cursorCol = col
    for (how, g) in [("a reversed cell", reversed), ("the cursor", cursor)]:
      checkpoint how
      let t = readSurface(g)
      let editor = t.locateOne(Tracing)
      check readNode(editor, @["focused", "caret-line"]) == %*{"focused": true, "caret-line": 26}
      for line in t.linesOf(editor):
        let n = line.props["number"].getInt
        check readNode(line, @["caret"])["caret"].getBool == (n == 26)
