## screen_tick.nim — the stop's tick as a real terminal shows it.
##
## The terminal draws the tick where the desktop draws it: at the end of the
## status line's location, `<path>:<line>#<ticks>` (the desktop's
## `.location-path`). It used to be a session header on the top bar
## (`tick: N / M`), which the user removed on 2026-11-29 — no other front-end
## has one. Every pty suite that waits for a move reads the tick through this
## one parser, so the next change to where the tick is drawn is one edit.

import std/strutils

proc locationTick*(text: string): int =
  ## The tick of the LAST `:<line>#<ticks>` in `text` (a status row, or a
  ## whole screen whose last such run is the status line's); -1 for none.
  result = -1
  var at = text.rfind('#')
  while at > 0:
    # `#` must close a `:<digits>` run and open a `<digits>` one.
    var i = at + 1
    var digits = ""
    while i < text.len and text[i] in Digits:
      digits.add text[i]
      inc i
    var j = at - 1
    var lineDigits = 0
    while j >= 0 and text[j] in Digits:
      inc lineDigits
      dec j
    if digits.len > 0 and lineDigits > 0 and j >= 0 and text[j] == ':':
      return parseInt(digits)
    at = if at > 0: text.rfind('#', 0, at - 1) else: -1

proc withoutLocation*(row: string): string =
  ## A status row with its trailing location (`…:<line>#<ticks>`, the row's
  ## last word) and the two cells before it removed — what a check of the
  ## note, which used to end the row, reads.
  result = row.strip(leading = false)
  let sp = result.rfind(' ')
  let last = result[sp + 1 .. ^1]
  if sp >= 0 and locationTick(last) >= 0:
    result = result[0 ..< sp].strip(leading = false)

proc statusTick*(row: string): int =
  ## The tick a STATUS ROW says: its location's (`locationTick`), else a
  ## note's `tick <n>` (the opening note, a move's or a seek's). Since
  ## 2026-11-30 the location gives way to a note that needs its cells
  ## (`status_bar.locationCells`), so a row carrying a long note may show no
  ## location at all; the note that a move leaves names the tick it landed
  ## on. Only for one status row: on a whole screen a pane may show a `tick`
  ## of its own. -1 for none.
  result = locationTick(row)
  if result >= 0:
    return
  let at = row.rfind(" tick ")
  if at >= 0:
    var digits = ""
    var i = at + " tick ".len
    while i < row.len and row[i] in Digits:
      digits.add row[i]
      inc i
    if digits.len > 0:
      return parseInt(digits)
