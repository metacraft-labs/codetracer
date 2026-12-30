## How narrow a value row's name and value may be cut on a narrow panel
## (D-118 Scratchpad, D-120 Variables): the rule of the code's value chips
## (D-59).  The value shortens with "…" first, down to its floor, then the
## name, down to its own.  Pure, so both the Mock and the Web renderer (and
## the headless tests) use it.

import std/unicode

const
  NameWholeUpTo* = 4
    ## A name of this many characters or fewer is never cut.
  ValueWholeUpTo* = 8
    ## A value of this many characters or fewer is never cut.

proc floorCells*(text: string; wholeUpTo: int): int =
  ## The floor in characters: the whole text when it has `wholeUpTo`
  ## characters or fewer, else 4 (about three characters and "…").
  let n = text.runeLen
  if n <= wholeUpTo: n else: 4

proc cutFloor*(prop, text: string; wholeUpTo: int): string =
  ## The floor of `text` as the CSS variable `prop`: the whole text when it
  ## has `wholeUpTo` characters or fewer, else about three characters and
  ## "…" (4ch; names and values are drawn in the code font, which is
  ## monospace, so a `ch` is one character).  Read by scratchpad.styl and
  ## state.styl.  A cut floor is a fifth of a character more: a box exactly
  ## 4ch wide held only two characters and the "…" ("@[…", D-120).  A whole
  ## floor is exact, so a short name or value takes no more room than before.
  let cells = floorCells(text, wholeUpTo)
  prop & ": " & (if cells < text.runeLen: $cells & ".2ch" else: $cells & "ch")
