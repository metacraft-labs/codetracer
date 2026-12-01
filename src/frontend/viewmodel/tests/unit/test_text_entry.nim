## test_text_entry.nim -- a one-line text field's text and caret, edited by
## the window's shared input operations (`viewmodel/input/text_entry`).
##
## The terminal's and the GPUI window's Agent Harbor fields (an opened
## session's composer, the held card's answer) type through the window's one
## key pipeline: printable keys arrive as text, the input table's keys as
## `input.*` operations. This model is what they edit, and every edit is
## handed to the field's viewmodel (`onChange`), so the viewmodel holds what
## is typed.
##
## No mocks: the model is pure.

import std/unittest
import ../../input/text_entry

proc entry(text = ""; caretAt = -1): (TextEntry, ref seq[string]) =
  let seen = new(seq[string])
  let e = newTextEntry(text, proc(t: string) = seen[].add t)
  if caretAt >= 0: e.caret = caretAt
  (e, seen)

suite "typing":
  test "text is inserted at the caret, and the viewmodel told":
    let (e, seen) = entry()
    e.typeText("helo")
    check e.text == "helo" and e.caret == 4
    check e.applyInputOperation(InputMoveLeft)
    e.typeText("l")
    check e.text == "hello" and e.caret == 4
    check seen[] == @["helo", "hello"]

  test "a line break or a control character is not typed":
    let (e, seen) = entry("ab", caretAt = 1)
    e.typeText("x\ny\tz\x01")
    check e.text == "axyzb"
    check seen[] == @["axyzb"]
    e.typeText("\n")
    check seen[].len == 1      # nothing typed, nothing told

  test "a paste takes its first line":
    let (e, _) = entry("[]", caretAt = 1)
    e.paste("first line\nsecond line")
    check e.text == "[first line]"
    check e.caret == 11
    e.paste("\r\nonly after")
    check e.text == "[first line]"   # an empty first line pastes nothing

  test "the caret moves by whole characters":
    let (e, _) = entry("añb")
    check e.caret == len("añb")
    check e.applyInputOperation(InputMoveLeft)
    check e.caret == len("añ")
    check e.applyInputOperation(InputMoveLeft)
    check e.caret == 1
    check e.applyInputOperation(InputDeleteForward)
    check e.text == "ab"

suite "the input operations":
  test "start, end, and word moves":
    let (e, _) = entry("send the tests", caretAt = 0)
    check e.applyInputOperation(InputMoveEnd)
    check e.caret == 14
    check e.applyInputOperation(InputMoveWordLeft)
    check e.caret == 9
    check e.applyInputOperation(InputMoveWordLeft)
    check e.caret == 5
    check e.applyInputOperation(InputMoveWordRight)
    check e.caret == 8
    check e.applyInputOperation(InputMoveStart)
    check e.caret == 0

  test "deleting backward, forward and by word":
    let (e, seen) = entry("run the old tests", caretAt = 11)
    check e.applyInputOperation(InputDeleteWordBackward)
    check e.text == "run the  tests" and e.caret == 8
    check e.applyInputOperation(InputDeleteBackward)
    check e.text == "run the tests" and e.caret == 7
    check e.applyInputOperation(InputDeleteWordForward)
    check e.text == "run the" and e.caret == 7
    check e.applyInputOperation(InputDeleteForward)   # at the end: nothing
    check e.text == "run the"
    check seen[] == @["run the  tests", "run the tests", "run the"]

  test "at the edges an edit changes nothing and tells nothing":
    let (e, seen) = entry("x", caretAt = 0)
    check e.applyInputOperation(InputDeleteBackward)
    check e.applyInputOperation(InputMoveLeft)
    check e.caret == 0 and e.text == "x"
    check seen[].len == 0

  test "an operation the field does not perform is not taken":
    let (e, _) = entry("x")
    for op in [InputCommit, InputCancel, "input.history-previous",
               "input.complete", "input.undo", "session-activity.open"]:
      check not e.applyInputOperation(op)
    check e.text == "x"

suite "the viewmodel's text":
  test "the viewmodel emptying the field (sent) puts the caret at the start":
    let (e, seen) = entry("sent this")
    e.follow("")
    check e.text == "" and e.caret == 0
    check seen[].len == 0      # the viewmodel's own change is not told back
    e.follow("restored")
    check e.text == "restored" and e.caret == len("restored")
    e.follow("restored")      # unchanged: the caret stays where it is
    check e.applyInputOperation(InputMoveStart)
    e.follow("restored")
    check e.caret == 0
