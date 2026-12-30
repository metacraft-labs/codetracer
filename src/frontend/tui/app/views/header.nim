## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/views/header.nim — the width rule every view of the shell measures
## with: `textCells` and `fitCells`.
##
## ## There is no session header (2026-11-29)
##
## This module was CTUI-3's session header: a strip at the right of the top
## bar reading `[ct] | trace: … | tick: … [PAUSED]`. No other front-end has
## it, and the user removed it on 2026-11-29 — it had never been approved.
## What the desktop does show is drawn where the desktop draws it: the trace
## in the session tabs, the busy state (`stable: <operation>`) and the
## location (`path:line#tick`) on the status line (`views/status_bar`). The
## module keeps its name because forty-odd views import their width rule
## from here.
##
## ## WIDTH IS COUNTED IN CELLS, NOT IN BYTES OR RUNES
##
## A trace file name can hold a CJK character, which is one rune and TWO cells.
## `fitCells` measures with `isonim_tui`'s `displayWidth` — the same table the
## compositor and the terminal agree on, which CTUI-2 established by finding
## the place they did not. Padding computed from `len` would be one byte per
## multi-byte character short and a right-aligned field would drift off the right
## edge of the screen; padding computed from `runeLen` would be one cell short
## per wide glyph, which is the subtler half of the same bug.

import std/[strutils, unicode]

import isonim_tui

proc textCells*(s: string): int =
  ## How many terminal cells `s` occupies. One call site for the width table,
  ## so a view cannot accidentally use `len`.
  displayWidth(s)

proc fitCells*(s: string; width: int): string =
  ## `s` truncated or space-padded to exactly `width` cells.
  ##
  ## Truncation is by RUNE with a cell budget, so a wide glyph that would
  ## straddle the last column is dropped rather than half-drawn — a half-drawn
  ## wide glyph is the one thing a compositor and a terminal reliably disagree
  ## about, which is the defect CTUI-2's first run found in isonim-tui.
  if width <= 0:
    return ""
  var fitted = ""
  var used = 0
  for r in runes(s):
    let w = displayWidth($r)
    if used + w > width:
      break
    fitted.add $r
    used += w
  if used < width:
    fitted.add spaces(width - used)
  fitted
