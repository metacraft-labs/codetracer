## Text a server sent, made safe to print on a terminal.

import std/unicode

const MaxDisplayRunes* = 200

func sequenceLen(text: string; at: int): int =
  ## The length of the valid UTF-8 sequence at `at`, or 0.
  let n = case text[at].ord
    of 0xC2 .. 0xDF: 2
    of 0xE0 .. 0xEF: 3
    of 0xF0 .. 0xF4: 4
    else: return 0
  if at + n > text.len or validateUtf8(text[at ..< at + n]) != -1: 0 else: n

func displayText*(text: string; maxRunes = MaxDisplayRunes): string =
  ## `text` without control characters (so no escape sequence, no extra line)
  ## and without the characters that reorder or hide what follows them, cut to
  ## `maxRunes`. Bytes that are not UTF-8 become `?`.
  var runes = 0
  var i = 0
  while i < text.len:
    var r: Rune
    if text[i].ord < 0x80:
      r = Rune(text[i].ord)
      inc i
    else:
      let n = sequenceLen(text, i)
      if n == 0:
        r = Rune('?')
        inc i
      else:
        r = text.runeAt(i)
        inc i, n
    let c = int32(r)
    if c < 0x20 or c in 0x7F'i32 .. 0x9F'i32 or
        c in 0x200B'i32 .. 0x200F'i32 or c in 0x2028'i32 .. 0x202E'i32 or
        c in 0x2060'i32 .. 0x206F'i32 or c == 0xFEFF:
      continue
    if runes == maxRunes:
      return result & "..."
    result.add r
    inc runes
