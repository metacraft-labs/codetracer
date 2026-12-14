## test_wrap_continuation_indent.nim — `WrapSettings.wrapIndent`: continuation
## rows of a wrapped line start indented (VS Code's `wrappingIndent`, Vim's
## `breakindent`).
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_wrap_continuation_indent.nim
##
## The real wrap cache and display motions over literal documents; no
## stand-in. `wiNone` is asserted to give the rows `wrapLine` always gave, so
## the parameter's default moves nothing; the other modes are asserted on
## exact rows, on the logical<->display round trip at every byte, and on a
## `gj` that lands under the column it left as drawn.

import std/[options, unittest]

import ../../editor/selection
import ../../editor/wrap

const Line = "    alpha beta gamma delta"
  ## Four spaces of indent, then 22 cells of words: 26 cells.

proc settingsAt(cols: int; indent: WrapIndent): WrapSettings =
  WrapSettings(wrapColumn: cols, policy: DefaultColumnPolicy,
               breakAtWords: true, wrapIndent: indent)

suite "continuation indent":

  test "wiNone gives exactly the rows wrapLine always gave":
    let m = lineMetrics(Line, DefaultColumnPolicy)
    check wrapLineWith(m, 0, settingsAt(12, wiNone)) ==
          wrapLine(m, 0, 12, breakAtWords = true)
    for r in wrapLineWith(m, 0, settingsAt(12, wiNone)):
      check r.indent == 0

  test "the indent of each mode, and VS Code's no-room guard":
    let m = lineMetrics(Line, DefaultColumnPolicy)
    check continuationIndentOf(m, 20, wiNone, 4) == 0
    check continuationIndentOf(m, 20, wiSame, 4) == 4
    check continuationIndentOf(m, 20, wiIndent, 4) == 8
    check continuationIndentOf(m, 20, wiDeepIndent, 4) == 12
    # 12 + 2 > 13: no room for a full-width character after it, so none.
    check continuationIndentOf(m, 13, wiDeepIndent, 4) == 0
    check continuationIndentOf(m, 0, wiSame, 4) == 0       # not wrapping

  test "continuation rows start indented and hold fewer text cells":
    let rows = wrapLineWith(lineMetrics(Line, DefaultColumnPolicy), 0,
                        settingsAt(16, wiSame))
    check rows.len >= 2
    check rows[0].indent == 0
    for i in 1 ..< rows.len:
      check rows[i].indent == 4
      check rows[i].width <= 16
      check rows[i].width - rows[i].indent <= 12
    # Every byte of the line is on exactly one row.
    check rows[0].startByte == 0
    for i in 1 ..< rows.len:
      check rows[i].startByte == rows[i - 1].endByte
    check rows[^1].endByte == Line.len

  test "logical -> display -> logical is the identity at every byte boundary":
    for mode in [wiSame, wiIndent]:
      let c = initWrapCache(Line, settingsAt(16, mode))
      for b in 0 .. Line.len:
        let d = c.toDisplay(textPos(0, b))
        check c.isCanonicalDisplayPos(d)
        check c.toLogical(d) == textPos(0, b)
        let r = c.rowAt(d.row)
        check d.column >= r.indent

  test "a column inside the indent names the row's first text position":
    let c = initWrapCache(Line, settingsAt(16, wiSame))
    check c.rowCount >= 2
    let r1 = c.rowAt(1)
    for col in 0 ..< r1.indent:
      check not c.isCanonicalDisplayPos(DisplayPos(row: 1, column: col))
      check c.toLogical(DisplayPos(row: 1, column: col)) == textPos(0, r1.startByte)

  test "gj lands under the column it left, as drawn":
    let ctx = initDisplayCtx(Line, settingsAt(16, wiSame))
    # A caret at byte 6 ("al|pha") is drawn at column 6 of row 0.
    let start = caret(6)
    let down = ctx.applyDisplayOp(DisplayOp(motion: dispRowDown, form: formMove),
                                  start)
    let d = ctx.cache.toDisplay(textPos(0, down.head))
    check d.row == 1
    check d.column == 6
