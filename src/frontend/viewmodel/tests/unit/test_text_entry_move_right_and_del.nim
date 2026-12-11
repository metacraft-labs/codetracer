## test_text_entry_move_right_and_del.nim -- two promises of the one-line
## text field (`viewmodel/input/text_entry`) that no other suite exercised.
##
## The terminal's and the GPUI window's fields edit this model: printable keys
## arrive as text, the input table's keys as `input.*` operations.
##
##   * The field never types a control character, and DEL (0x7f) is one: a key
##     or a paste that carries it must not put it in the text, where it would
##     be sent on as part of an instruction.
##   * `input.move-right` moves the caret over one whole character (every byte
##     of a multi-byte one), and stays at the end of the text.
##
## Each case guards a behaviour that a mutation of the module once got past
## (DEL typed into the text; move-right answering true without moving).
##
## No mocks: the model is pure.

import std/unittest
import ../../input/text_entry

proc entry(text = ""; caretAt = -1): (TextEntry, ref seq[string]) =
  ## A field holding `text`, its caret at `caretAt` (the end by default), and
  ## the texts its viewmodel was told.
  let seen = new(seq[string])
  let e = newTextEntry(text, proc(t: string) = seen[].add t)
  if caretAt >= 0: e.caret = caretAt
  (e, seen)

suite "DEL is a control character, so it is never typed":
  test "typing drops DEL and keeps the printable characters around it":
    let (e, seen) = entry("ab", caretAt = 1)
    # `~` (0x7e) is the last printable ASCII character; DEL follows it.
    e.typeText("x~\x7fy")
    check e.text == "ax~yb"
    check e.caret == 4
    check seen[] == @["ax~yb"]

  test "typing DEL alone changes nothing and tells the viewmodel nothing":
    let (e, seen) = entry("ab")
    e.typeText("\x7f")
    check e.text == "ab"
    check e.caret == 2
    check seen[].len == 0

  test "a paste drops DEL from the line it pastes":
    let (e, seen) = entry()
    e.paste("run\x7f the tests\nsecond line")
    check e.text == "run the tests"
    check seen[] == @["run the tests"]

suite "input.move-right":
  test "moves the caret over one whole character at a time":
    let (e, seen) = entry("añb", caretAt = 0)
    check e.applyInputOperation(InputMoveRight)
    check e.caret == 1
    # Over both bytes of `ñ`: the caret is always on a character's start.
    check e.applyInputOperation(InputMoveRight)
    check e.caret == len("añ")
    check e.applyInputOperation(InputMoveRight)
    check e.caret == len("añb")
    # A move is not an edit: the viewmodel is told nothing.
    check seen[].len == 0

  test "at the end of the text it is taken and the caret stays":
    let (e, _) = entry("ab")
    check e.applyInputOperation(InputMoveRight)
    check e.caret == 2

  test "typing after it inserts behind the character moved over":
    let (e, _) = entry("ac", caretAt = 0)
    check e.applyInputOperation(InputMoveRight)
    e.typeText("b")
    check e.text == "abc"
    check e.caret == 2
