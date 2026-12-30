## test_editor_surface_display.nim — the window front ends' editor surface
## carries the editor's display options (`editor_surface.applyDisplay`):
## the line-number mode, the rendered whitespace of the rows shown, the
## matching brackets and the occurrences of the word at the caret.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_surface_display.nim
##
## GPUI and zgui draw exactly these fields, so asserting them here asserts
## what both draw. The real editing core and the real surface builder over
## literal documents; no stand-in, and nothing is timed.

import std/unittest

import ../../codetracer_embed
import ../../../view_vocabulary/editor_surface

proc surfaceOf(text: string; settings: EditorSettings;
               line = 0, column = 0): EditorSurface =
  var d = initEditingDocument("t.py", text)
  settings.configureDocument(d)
  d.moveCaretTo(line, column)
  editorSurfaceForDocument(d, "gpui", mutableHere = true, display = settings)

suite "the surface carries the display options":

  test "the line-number mode":
    var s = defaultEditorSettings()
    s.lineNumbers = lnRelative
    check surfaceOf("a\nb\n", s).lineNumbers == lnRelative

  test "rendered whitespace, by line, at view columns":
    var s = defaultEditorSettings()
    s.renderWhitespace = rwAll
    let surf = surfaceOf("a\n\tb c\n", s)
    var found = false
    for (line, marks) in surf.whitespace:
      if line == 2:
        found = true
        check marks.len == 2
        check marks[0].tab and marks[0].column == 0 and marks[0].cells == 4
        check not marks[1].tab and marks[1].column == 5
    check found
    s.renderWhitespace = rwNone
    check surfaceOf("a\n\tb c\n", s).whitespace.len == 0

  test "the matching brackets at the caret":
    let surf = surfaceOf("f(a)\n", defaultEditorSettings(), 0, 1)
    check surf.bracketCells == @[(line: 1, column: 2), (line: 1, column: 4)]
    var never = defaultEditorSettings()
    never.matchBrackets = mbNever
    check surfaceOf("f(a)\n", never, 0, 1).bracketCells.len == 0

  test "the occurrences of the word at the caret":
    let surf = surfaceOf("foo = foo\n", defaultEditorSettings(), 0, 1)
    check surf.occurrences == @[(line: 1, fromColumn: 1, toColumn: 4),
                                (line: 1, fromColumn: 7, toColumn: 10)]
    var off = defaultEditorSettings()
    off.occurrencesHighlight = ohOff
    check surfaceOf("foo = foo\n", off, 0, 1).occurrences.len == 0

  test "the occurrences on the document's last line, with no newline after it":
    # The window reaches the document's end: its last line is searched too
    # (the core's line index answers a line past the end with the LAST
    # line's start, which would cut that line out).
    let one = surfaceOf("foo = foo", defaultEditorSettings(), 0, 1)
    check one.occurrences == @[(line: 1, fromColumn: 1, toColumn: 4),
                               (line: 1, fromColumn: 7, toColumn: 10)]
    let two = surfaceOf("x\nfoo = foo", defaultEditorSettings(), 1, 1)
    check two.occurrences == @[(line: 2, fromColumn: 1, toColumn: 4),
                               (line: 2, fromColumn: 7, toColumn: 10)]

  test "a document's own indentation decides its tab stops":
    let d2 = surfaceOf("if x:\n  y\n\tz\n  w\n", defaultEditorSettings())
    # Two-space file: detection makes the tab two columns wide, as Monaco.
    for row in d2.rows:
      if row.line == 3: check row.text == "  z"
