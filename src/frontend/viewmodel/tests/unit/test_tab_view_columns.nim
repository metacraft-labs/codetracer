## test_tab_view_columns.nim — one tab width for measuring and for drawing.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_tab_view_columns.nim
##
## codetracer-pm `GUI/Editor-Configuration-Options.md` G1: the editing core
## measured a tab to the next multiple of 4 while the native front ends drew
## it as one column. These cases pin the shared pieces every renderer now
## draws through — `wrap.expandTabs`, `editing_core.ViewColumnPolicy` and the
## row projection's text — against the core's own column arithmetic
## (`selection.columnAt`), so a renderer that counts the cells of what it is
## given counts the columns the caret and the selection are stated in. Pure
## values and the real editing core; no stand-in.

import std/unittest

import ../../editing_core
import ../../editor/[selection, wrap, decoration]
import ../../row_projection

suite "tabs are drawn as wide as they are measured":

  test "expandTabs: to the next stop, from the line's own column":
    let p = DefaultColumnPolicy
    check expandTabs("\tx", p) == "    x"
    check expandTabs("ab\tc", p) == "ab  c"
    check expandTabs("abcd\te", p) == "abcd    e"
    check expandTabs("\t", p, startColumn = 2) == "  "    # a row cut mid-line
    check expandTabs("no tabs", p) == "no tabs"
    check expandTabs("\tx", ColumnPolicy(tabSize: 0)) == "\tx"
    check expandTabs("漢\tx", p) == "漢  x"                # a wide glyph is two

  test "the cells of the drawn text are the core's columns, at every byte":
    for line in ["\tx = 1", "if (a)\t{\t}", "\t\tdeep", "a\tb\tc\td"]:
      let drawn = expandTabs(line, ViewColumnPolicy)
      for b in 0 .. line.len:
        let col = columnAt(line, b, ViewColumnPolicy)
        check expandTabs(line[0 ..< b], ViewColumnPolicy).len == col
      check drawn.len == lineViewWidth(line)

  test "the view's column policy is the core's":
    check ViewColumnPolicy == DefaultColumnPolicy

  test "the caret's view column after a tab is past the tab stop":
    var d = initEditingDocument("t.c", "\tx\nabcdefgh\n")
    d.moveCaretTo(0, 2)
    check d.caretViewColumn == 5
    d.moveCaretTo(1, 5)
    check d.caretViewColumn == 5

  test "projected rows carry the line as drawn":
    let doc = "\tx\nplain\n"
    let rows = editorRowsOf(RowProjection(doc: doc,
                                          decorations: decorationSet(@[]),
                                          policy: ViewColumnPolicy))
    check rows[0].text == "    x"
    check rows[1].text == "plain"
    # The zero value of the policy leaves the document's text as it is.
    let raw = editorRowsOf(RowProjection(doc: doc,
                                         decorations: decorationSet(@[])))
    check raw[0].text == "\tx"
