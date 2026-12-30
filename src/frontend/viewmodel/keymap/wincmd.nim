## wincmd.nim — the Vim base's `:wincmd {key}` (Layout-Gestures §5.4).
##
## On the web front end `Ctrl+W` closes the browser tab and never reaches the
## page, so the Vim base's fallback is Vim's own spelling of the same
## commands: `:wincmd h` is `CTRL-W h`. This reads the operation off the Vim
## base's own `Ctrl+W` rows (`navigation_keymap.NavigationRows`), so the two
## spellings cannot drift apart.
##
## Owns: the `:wincmd {key}` line's reading — the key looked up among the
## Vim base's `Ctrl+W` rows, and the operation and argument it names.
##
## Refuses to own: the `Ctrl+W` rows themselves (`navigation_keymap`), what
## the operation does, and running it: the desktop's palette runs the answer
## (`ui/command.nim`). Pure.

import std/strutils

import ./base_rows
import ./editing_keymap
import ./navigation_keymap

const WincmdVerb* = "wincmd"

type
  WincmdAnswer* = object
    ok*: bool
    operation*: string
      ## The catalogued operation, without its argument.
    argument*: string
      ## Its literal argument (`edge`), or "".
    message*: string
      ## Why the line was refused.

func chordOfWincmdKey(key: string): string =
  ## Vim's `CTRL-W {key}` as the rows spell it: a lowercase letter is the
  ## key, an uppercase one is `Shift+` it, anything else is itself.
  if key.len == 1 and key[0] in {'a'..'z'}:
    "Ctrl+W " & key.toUpperAscii
  elif key.len == 1 and key[0] in {'A'..'Z'}:
    "Ctrl+W Shift+" & key
  else:
    "Ctrl+W " & key

func isWincmdLine*(line: string): bool =
  ## `wincmd …` (the palette's `:` already stripped).
  let words = line.strip.splitWhitespace
  words.len >= 1 and words[0] == WincmdVerb

func wincmdOperation*(line: string): WincmdAnswer =
  ## `wincmd {key}` -> the operation the Vim base's `Ctrl+W {key}` performs.
  let words = line.strip.splitWhitespace
  if words.len != 2 or words[0] != WincmdVerb:
    return WincmdAnswer(message: "usage: :" & WincmdVerb & " {key}")
  let chord = chordOfWincmdKey(words[1])
  for row in NavigationRows:
    if row.chords == chord and row.table == GlobalTable and
       nmNormal in row.navModes:
      let open = row.operation.find('(')
      if open >= 0 and row.operation.endsWith(")"):
        return WincmdAnswer(ok: true, operation: row.operation[0 ..< open],
                            argument: row.operation[open + 1 ..< ^1])
      return WincmdAnswer(ok: true, operation: row.operation)
  WincmdAnswer(message: "no window command `" & words[1] & "`")
