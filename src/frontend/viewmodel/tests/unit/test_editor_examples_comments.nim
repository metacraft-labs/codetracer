## test_editor_examples_comments.nim — what the line-comment commands MEAN,
## against VS Code's `lineCommentCommand.test.ts`.
##
## The examples use VS Code's own test token, `!@#` (installed as the
## document's line-comment token), so each expected value reads straight off
## the VS Code test it mirrors:
##
## - `Ctrl+/` (`toggle-comment`) decides once for the whole block: it removes
##   a level only when every non-blank line has one, and otherwise comments
##   every line, at ONE column — the smallest indentation among them — with
##   a space after the token.
## - The selection travels with the text: an edge at the insertion point
##   moves past the token, except the bottom edge of a non-empty selection.
##   Until 2026-12-10 every caret on a commented line went to its column 0,
##   because each line was replaced whole.
## - `Ctrl+K Ctrl+C` (`line-comment`) always adds a level; `Ctrl+K Ctrl+U`
##   (`line-uncomment`) takes one off.
## - A selection that ends at the start of a line does not take that line.
## - Emacs's `M-;` on an active region, and the legacy terminal's `Ctrl+K /`,
##   are the same toggle.

import std/[unittest]

import ../../../../common/assertion_tally
import ./editing_examples_support

const ExpectedAssertions = 32

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc vsCodeDoc(model: BaseKeymap; lines: openArray[string];
               delivery = DesktopKeys): EditingDocument =
  ## A document whose line comments are VS Code's test token.
  result = docOf(model, lines, delivery)
  result.state.comments = LanguageComments(lineToken: "!@#", blockOpen: "",
                                           blockClose: "")

const Five = ["first", "\tsecond line", "third line", "fourth line", "fifth"]

suite "comments — Ctrl+/ (toggle-comment), lineCommentCommand.test.ts":
  test "a caret at the line's start moves past the token (:56)":
    var d = vsCodeDoc(bkCua, ["some text", "\tsome more text"])
    d.placeCaret(1, 1)
    ck d.press("Ctrl+/").operations == @["toggle-comment"]
    ck d.textLines == @["!@# some text", "\tsome more text"]
    ck d.sels == @[(1, 5, 1, 5)]

  test "a caret inside the text stays on the same letter":
    var d = vsCodeDoc(bkCua, ["abc"])
    d.placeCaret(1, 2)
    discard d.press("Ctrl+/")
    ck d.textLines == @["!@# abc"]
    ck d.sels == @[(1, 6, 1, 6)]              # still before `b`
    discard d.press("Ctrl+/")
    ck d.textLines == @["abc"]
    ck d.sels == @[(1, 2, 1, 2)]

  test "the bottom edge of a selection at the insertion point stays (:294)":
    var d = vsCodeDoc(bkCua, ["\tsome text", "\tsome more text"])
    d.place([(2, 2, 1, 1)])
    discard d.press("Ctrl+/")
    ck d.textLines == @["\t!@# some text", "\t!@# some more text"]
    ck d.sels == @[(2, 2, 1, 1)]

  test "a selection ending at column 1 does not take that line (:422)":
    var d = vsCodeDoc(bkCua, Five)
    d.place([(2, 1, 1, 1)])
    discard d.press("Ctrl+/")
    ck d.textLines == @["!@# first", "\tsecond line", "third line",
                        "fourth line", "fifth"]
    ck d.sels == @[(2, 1, 1, 5)]

  test "one column for the block: the smallest indentation (:443)":
    var d = vsCodeDoc(bkCua, Five)
    d.place([(2, 4, 1, 1)])
    discard d.press("Ctrl+/")
    ck d.textLines == @["!@# first", "!@# \tsecond line", "third line",
                        "fourth line", "fifth"]
    ck d.sels == @[(2, 8, 1, 5)]

  test "every line commented: the toggle removes a level, each at its own indentation (:545)":
    var d = vsCodeDoc(bkCua, ["!@# first", "!@# \tsecond line", "third line",
                              "fourth line", "fifth"])
    d.place([(2, 7, 1, 4)])
    discard d.press("Ctrl+/")
    ck d.textLines == @Five
    ck d.sels == @[(2, 3, 1, 1)]

  test "indented lines line up at the shallowest one":
    var d = vsCodeDoc(bkCua, ["  a", "    b", "", "  c"])
    d.place([(1, 1, 4, 4)])
    discard d.press("Ctrl+/")
    ck d.textLines == @["  !@# a", "  !@#   b", "", "  !@# c"]
    discard d.press("Ctrl+/")
    ck d.textLines == @["  a", "    b", "", "  c"]

  test "a half-commented block is commented, not flipped line by line":
    var d = vsCodeDoc(bkCua, ["!@# a", "b"])
    d.place([(1, 1, 2, 2)])
    discard d.press("Ctrl+/")
    ck d.textLines == @["!@# !@# a", "!@# b"]

  test "only blank lines: the toggle comments them (:586)":
    var d = vsCodeDoc(bkCua, ["first", "", "third"])
    d.placeCaret(2, 1)
    discard d.press("Ctrl+/")
    ck d.textLines == @["first", "!@# ", "third"]
    ck d.sels == @[(2, 5, 2, 5)]

  test "the `//` token, seven lines indented 0 to 4 (:1189)":
    var d = docOf(bkCua, ["function f() {", " return 1;", "  if (x) {",
                          "   y();", "    z();", "  }", "}"])
    d.state.comments = LanguageComments(lineToken: "//", blockOpen: "/*",
                                        blockClose: "*/")
    d.place([(1, 1, 7, 2)])
    discard d.press("Ctrl+/")
    ck d.textLines == @["// function f() {", "//  return 1;", "//   if (x) {",
                        "//    y();", "//     z();", "//   }", "// }"]
    ck d.sels == @[(1, 4, 7, 5)]

suite "comments — Ctrl+K Ctrl+C and Ctrl+K Ctrl+U":
  test "line-comment always adds a level; line-uncomment takes one off":
    var d = vsCodeDoc(bkCua, ["!@# a", "b"])
    d.place([(1, 1, 2, 2)])
    ck d.press("Ctrl+K Ctrl+C").operations == @["line-comment"]
    ck d.textLines == @["!@# !@# a", "!@# b"]
    ck d.press("Ctrl+K Ctrl+U").operations == @["line-uncomment"]
    ck d.textLines == @["!@# a", "b"]
    discard d.press("Ctrl+K Ctrl+U")
    ck d.textLines == @["a", "b"]
    discard d.press("Ctrl+K Ctrl+U")          # nothing left to remove
    ck d.textLines == @["a", "b"]

suite "comments — the same toggle on other bases":
  test "Emacs M-; comments the active region's lines":
    var d = vsCodeDoc(bkEmacs, ["a", "b", "c"])
    d.placeCaret(1, 1)
    discard d.press("Ctrl+Space")
    discard d.press("Ctrl+N")                 # the region spans line 1
    ck d.press("Alt+;").operations == @["toggle-comment"]
    ck d.textLines == @["!@# a", "b", "c"]

  test "a legacy terminal's Ctrl+K / is Ctrl+/":
    var d = vsCodeDoc(bkCua, ["a"], LegacyTerminalKeys)
    d.placeCaret(1, 1)
    ck d.press("Ctrl+K /").operations == @["toggle-comment"]
    ck d.textLines == @["!@# a"]

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
