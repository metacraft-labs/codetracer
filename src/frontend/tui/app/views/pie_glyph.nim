## app/views/pie_glyph.nim — the progress pie as ONE terminal cell: its glyph
## in each glyph tier, and its words in the screen-reader mode.
##
## One rule for every pie a terminal draws: the Agent Harbor views' (through
## `agent_harbor/ah_tui_canvas`, which re-exports this module) and the shell's
## own session tab, the tab of CodeTracer's own agent (`views/top_bar`). It
## sits in `app/` so the shell can draw the pie without reaching outside the
## SDK-consuming half (`test_tui_facade_boundary`'s walk); the Agent Harbor
## canvas, which already reads `app/views`, takes it from here.

import std/math

from ./glyph_table import GlyphProfile, DefaultGlyphs, ChromeTier,
  tierAscii, tierBasic, tierExtended
import nim_agents_isonim_viewmodels/agent_harbor/progress_pie

export progress_pie

type
  PieCellKind* = enum
    ## What a one-cell pie must tell apart in every glyph tier, whatever the
    ## tier's glyphs: nothing done, some done, all done, and progress not
    ## known (`pieCellKind`).
    pckEmpty = "empty"
    pckPartial = "partial"
    pckFull = "full"
    pckUnknown = "unknown"

const
  PieGlyphs* = ["\xE2\x97\x8B", "\xE2\x97\x94", "\xE2\x97\x91",
                "\xE2\x97\x95", "\xE2\x97\x8F"]
    ## The progress pie in quarters (`pieGlyph`): ○ ◔ ◑ ◕ ●, the Geometric
    ## Shapes block's circles (U+25CB, U+25D4, U+25D1, U+25D5, U+25CF;
    ## https://www.unicode.org/charts/PDF/U25A0.pdf). Each is the shape the
    ## GUI hosts draw: a ring filled by a wedge from twelve o'clock, empty at
    ## 0 % and a full disc at 100 %. Unicode has no eighth-circle pies.
  PieUnknownGlyph* = "\xE2\x97\x8C"
    ## ◌ (U+25CC, dotted circle): no known progress on the extended screen,
    ## so it never reads as 0 % (○); the glyph table's extended set has it
    ## (`grShellWorking`).
  PieBasicGlyphs*: array[PieCellKind, string] = ["\xE2\x97\x8B", "\xC2\xBD",
                                                 "\xE2\x97\x8F", "?"]
    ## The `basic` tier's four, one per kind (`pieCellKind`): ○ none done,
    ## ½ (U+00BD) some done but not all, ● all done, `?` progress not known.
    ## The tier is WGL4 (its code points: https://en.wikipedia.org/wiki/WGL4),
    ## which carries ○, ●, ½ (all of Latin-1) and `?`, and none of ◔ ◑ ◕ ◌: so a
    ## session part done never reads as finished, and one whose progress is
    ## not known never reads as not started.
  PieAsciiGlyphs*: array[PieCellKind, string] = ["o", "+", "*", "?"]
    ## The `ascii` tier's four, and the ambiguous-wide screen's, where the
    ## circles (East Asian Width `A`) take two cells: `o` and `*` are the
    ## glyph table's spelling of ○ and ● there (`grBreakpointDisabled`,
    ## `grBreakpoint`), `+` some done, `?` not known.

proc pieCellKind*(pie: ProgressPie): PieCellKind =
  ## Which of the four a pie is: not known; nothing done (0 %); everything
  ## done (100 %); else some done, however little or however nearly all.
  if not pie.known: pckUnknown
  elif pie.done <= 0: pckEmpty
  elif pie.done >= pie.total: pckFull
  else: pckPartial

proc pieQuarter*(pie: ProgressPie): int =
  ## The quarters of a pie's disc its extended-tier glyph fills, 0 to 4: the
  ## share rounded to the nearest quarter, except that a pie part done
  ## fills at least one quarter and at most three, so 5 % does not read as
  ## not started (○) and 95 % does not read as done (●). A pie with no
  ## known progress fills none; its glyph is ◌, not a quarter.
  case pie.pieCellKind
  of pckUnknown, pckEmpty: 0
  of pckFull: 4
  of pckPartial: clamp(int(floor(pie.fraction * 4.0 + 0.5)), 1, 3)

proc pieGlyph*(pie: ProgressPie; glyphs: GlyphProfile = DefaultGlyphs): string =
  ## The pie as one cell, by the terminal's glyph tier: the extended
  ## screen's quarters (`PieGlyphs`, by `pieQuarter`), and ◌ for no known
  ## progress (`PieUnknownGlyph`); on the `basic` tier ○ ½ ● ?
  ## (`PieBasicGlyphs`), and on the `ascii` tier and where the circles are
  ## two cells wide (`ambiguousWide`) `o + * ?` (`PieAsciiGlyphs`). Every
  ## tier tells the four kinds apart (`pieCellKind`): none, some, all and
  ## not known.
  let kind = pie.pieCellKind
  if glyphs.tier == tierAscii or glyphs.ambiguousWide:
    PieAsciiGlyphs[kind]
  elif glyphs.tier == tierBasic:
    PieBasicGlyphs[kind]
  elif kind == pckUnknown:
    PieUnknownGlyph
  else:
    PieGlyphs[pie.pieQuarter]

proc pieText*(pie: ProgressPie; glyphs: GlyphProfile = DefaultGlyphs): string =
  ## What the terminal shows for a pie: its glyph, or in the screen-reader
  ## mode (`quiet`) its words in the glyph's place, so a reader speaks the
  ## state and the progress.
  if glyphs.quiet: pie.label else: pie.pieGlyph(glyphs)
