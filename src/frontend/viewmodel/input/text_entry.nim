## text_entry.nim — A ONE-LINE TEXT FIELD'S TEXT AND CARET, EDITED BY THE
## WINDOW'S SHARED INPUT OPERATIONS.
##
## A field of the terminal or the GPUI window types through the window's one
## key pipeline, as the find field and the command line do
## (Input-Routing-And-Keymaps.md): while it has the focus it is an input on the
## focus path (`ekInput`, so `textInputFocus` holds and the input table is
## active), printable keys arrive as text (`typeText`), a paste as the
## clipboard's text (`paste`), and the input table's keys as `input.*`
## operations (`applyInputOperation`). Enter (`input.commit`) and Escape
## (`input.cancel`) are the field's owner's to perform, not this model's.
##
## Every edit is handed to the field's viewmodel (`onChange`), which holds what
## is typed; `follow` takes the viewmodel's own changes back (an instruction
## sent empties it) without telling them back.
##
## One line (CTF-M13, Agent-Harbor-Front-End.md "Driving a session from its
## tab"): a line break or a control character is never typed, and a paste
## takes its first line. The caret is a byte offset into the UTF-8 text, always
## on a character's start. Selection, undo, overwrite, history and completion
## are not this model's: their operations are not taken (`false`), so the
## window's later layers still see them.
##
## Pure: native and JavaScript.

import std/unicode

const
  InputMoveLeft* = "input.move-left"
  InputMoveRight* = "input.move-right"
  InputMoveStart* = "input.move-start"
  InputMoveEnd* = "input.move-end"
  InputMoveWordLeft* = "input.move-word-left"
  InputMoveWordRight* = "input.move-word-right"
  InputDeleteBackward* = "input.delete-backward"
  InputDeleteForward* = "input.delete-forward"
  InputDeleteWordBackward* = "input.delete-word-backward"
  InputDeleteWordForward* = "input.delete-word-forward"
  InputCommit* = "input.commit"
  InputCancel* = "input.cancel"
  InputPaste* = "input.paste"
    ## The owner reads the clipboard and calls `paste`; the model does not.

type
  TextEntry* = ref object
    text*: string
    caret*: int
      ## A byte offset into `text`, on a character's start (0 .. text.len).
    onChange: proc(text: string)

proc newTextEntry*(text = ""; onChange: proc(text: string) = nil): TextEntry =
  ## A field holding `text`, its caret at the end; `onChange` is told every
  ## edit's new text.
  TextEntry(text: text, caret: text.len, onChange: onChange)

proc changed(e: TextEntry) =
  if not e.onChange.isNil: e.onChange(e.text)

proc follow*(e: TextEntry; text: string) =
  ## The viewmodel's text is `text`: taken as the field's, untold. Unchanged,
  ## the caret stays; changed, it goes to the end.
  if text == e.text: return
  e.text = text
  e.caret = text.len

proc oneLine(s: string): string =
  ## `s` without line breaks or control characters.
  for r in s.runes:
    if r.int32 >= 0x20 and r.int32 != 0x7f: result.add $r

proc insert(e: TextEntry; s: string) =
  if s.len == 0: return
  e.text = e.text[0 ..< e.caret] & s & e.text[e.caret .. ^1]
  e.caret += s.len
  e.changed()

proc typeText*(e: TextEntry; s: string) =
  ## Types `s` at the caret, without its line breaks and control characters.
  e.insert(oneLine(s))

proc paste*(e: TextEntry; clipboard: string) =
  ## Pastes the clipboard's first line at the caret.
  var first = clipboard
  for i, c in clipboard:
    if c in {'\n', '\r'}:
      first = clipboard[0 ..< i]
      break
  e.insert(oneLine(first))

proc previousStart(s: string; at: int): int =
  ## The start of the character before byte `at`.
  result = at - 1
  while result > 0 and (s[result].uint8 and 0xC0) == 0x80: dec result

proc nextStart(s: string; at: int): int =
  ## The start of the character after the one at byte `at`.
  at + max(1, runeLenAt(s, at))

proc isWordAt(s: string; at: int): bool =
  let r = runeAt(s, at)
  r.isAlpha or (r.int32 < 0x80 and char(r.int32) in {'0'..'9', '_'})

proc wordLeft(s: string; at: int): int =
  ## Back over what is not a word, then over the word before it.
  result = at
  while result > 0 and not isWordAt(s, previousStart(s, result)):
    result = previousStart(s, result)
  while result > 0 and isWordAt(s, previousStart(s, result)):
    result = previousStart(s, result)

proc wordRight(s: string; at: int): int =
  ## On over what is not a word, then to the end of the word after it.
  result = at
  while result < s.len and not isWordAt(s, result): result = nextStart(s, result)
  while result < s.len and isWordAt(s, result): result = nextStart(s, result)

proc remove(e: TextEntry; a, b: int) =
  ## Deletes bytes `a ..< b` (character starts) and puts the caret at `a`.
  if b <= a: return
  e.text = e.text[0 ..< a] & e.text[b .. ^1]
  e.caret = a
  e.changed()

proc applyInputOperation*(e: TextEntry; operation: string): bool =
  ## Performs the input operation `operation` on the field: true when it is
  ## one this field performs (even when, at an edge, it changes nothing),
  ## false for any other (Enter, Escape and paste are the owner's).
  let s = e.text
  case operation
  of InputMoveLeft:
    if e.caret > 0: e.caret = previousStart(s, e.caret)
  of InputMoveRight:
    if e.caret < s.len: e.caret = nextStart(s, e.caret)
  of InputMoveStart: e.caret = 0
  of InputMoveEnd: e.caret = s.len
  of InputMoveWordLeft: e.caret = wordLeft(s, e.caret)
  of InputMoveWordRight: e.caret = wordRight(s, e.caret)
  of InputDeleteBackward:
    if e.caret > 0: e.remove(previousStart(s, e.caret), e.caret)
  of InputDeleteForward:
    if e.caret < s.len: e.remove(e.caret, nextStart(s, e.caret))
  of InputDeleteWordBackward: e.remove(wordLeft(s, e.caret), e.caret)
  of InputDeleteWordForward: e.remove(e.caret, wordRight(s, e.caret))
  else: return false
  true
