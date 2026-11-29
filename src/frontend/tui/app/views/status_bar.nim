## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/views/status_bar.nim — CTUI-3. The command line and status bar of
## CodeTracer-TUI.md §3.3.6.
##
## The mode indicator (input mode, then product mode), the notification
## area and the location — plus the open prompt's text while one is open.
##
## ## The desktop's busy state and location (2026-11-29)
##
## Two of the desktop status bar's items (`isonim_status_view`), drawn as it
## draws them, since the session header that used to carry the same facts on
## the top bar was removed (the user, 2026-11-29; `views/header`'s note):
##
## * `#operation-status` — `stable: <operation>` while a move is in flight
##   (`ui/status.statusBaseModel`'s `processText` while `stableBusy`), and
##   nothing otherwise. Drawn after the mode indicators, never dropped.
## * `#location-status` — `<path>:<line>#<ticks>`, at the row's right end.
##   Its directories give way to the note (`fitNoteCells`); its file name,
##   line and tick stay (`locationCells`).
##
## ## No key-hint strip (PLAT-49)
##
## §3.3.6 once asked for a "dynamic hint strip showing context-sensitive key
## combinations" (`'n':step-over 'p':rev-step …`), and this row drew one for
## every mode and profile. The user removed it on 2026-10-01: no other
## front-end has one, and the keys are reachable from the menu (which shows
## each item's chord, from the active keymap) and from the debugger controls'
## tooltips (label and key). `app/tests/test_layout_profiles.nim` asserts the
## status line carries no hint text in any mode.

import std/[sequtils, strutils, unicode]

import ../layout/profile

# PLAT-16. `ProductMode` — Edit and Debug — comes from the CORE
# (`viewmodel/viewmodels/product_mode.nim`) through the sanctioned facade, and
# NOT from a second enum declared here.
#
# THAT IS THE WHOLE POINT OF THE IMPORT. CodeTracer-TUI-Edit-Mode.md §1.2:
# "`UiMode` … must not gain `EDIT`. It enumerates input modes and its
# cardinality is asserted by `test_layout_profiles.nim`. The product mode is a
# separate indicator in a separate position on the status line." A terminal
# copy of the product vocabulary would be a front-end with its own opinion about
# what mode the product is in, which is exactly the collapse this milestone's
# risk names. `app/tests/test_product_mode_dimensions.nim` asserts that neither
# enum can name a member of the other and that the state space is the PRODUCT of
# the two cardinalities rather than their sum.
import codetracer_embed

# `textCells` / `fitCells` live in `header.nim` rather than in a fourth module
# nobody's deliverable list names. They are the one width-measurement rule the
# whole shell shares, and a second copy of it is exactly how a padding bug
# becomes profile-specific.
import ./header
import ./styled_row

type
  UiMode* = enum
    ## §3.3.6's mode indicator. Spelled as it appears on screen.
    umNormal = "NORMAL"
    umCommand = "COMMAND"
    umSearch = "SEARCH"
    umInspect = "INSPECT"
      ## CTUI-9. §4.1's fourth mode, which CTUI-3 had no indicator for because
      ## nothing could enter it yet. `app/input/modal_state.statusMode` is the
      ## only mapping onto this enum, so the four §4.1 modes and the five
      ## indicators below cannot drift apart silently.
    umVisual = "VISUAL"
    umSeek = "SEEK"

  StatusBarModel* = object
    ## Everything the bottom row shows, as a value.
    mode*: UiMode
      ## The INPUT mode. Six values; see `UiMode`. It chooses the indicator's
      ## colour; `label` is its text.
    label*: string
      ## PLAT-68: THE INDICATOR'S TEXT — the router's `statusLabel`: a
      ## pending prefix (`Ctrl+K…`), the newest pushed mode (`FIND`,
      ## `PALETTE`, `COMMAND`), the modal machine's mode under the Vim and
      ## Kakoune bases, and under CUA and Emacs — which have no NORMAL mode
      ## (CodeTracer-TUI.md §4 as amended) — the base's own name. Empty is
      ## `$mode`, for a model built without a router.
    product*: ProductMode
      ## The PRODUCT mode. Two values, and a SEPARATE FIELD rather than a
      ## seventh `UiMode` member — §1.2's requirement, and the field that makes
      ## "a user is in Edit mode *and* in NORMAL input mode, and both
      ## indicators are true at once" representable at all.
      ##
      ## `pmDebug` is the zero value, so every `StatusBarModel` constructed
      ## before this milestone means what it meant.
    profile*: LayoutProfile
    fold*: string
      ## PLAT-45. `profile.foldNote`'s answer: empty when the screen shows the
      ## shared default as every product opens it, else how many of its
      ## regions this terminal folded into tabs. Drawn right after the two
      ## mode indicators and, like them, never dropped: a user looking at
      ## fewer regions than the desktop shows must be able to see why.
    notification*: string
      ## A transient message. Empty means "nothing to say", and nothing is then
      ## drawn — an empty notification area that always reserves its columns
      ## would make a lost message and a quiet one look the same.
    prompt*: string
      ## What the user has typed after `:` or `/`, shown after the mode
      ## indicators in `umCommand` / `umSearch`.
    build*: string
      ## PLAT-56 (Build-Output-Pane.md §3.10): the build indicator — the
      ## current build in the shared words (`BuildVM.statusText`), its icon
      ## first. Drawn after the mode indicators, in its verdict's colour;
      ## empty draws nothing.
    buildState*: BuildStatus
    busy*: string
      ## The operation in flight — the desktop's `currentOperation`
      ## (`next`, `reverse-next`, …) — drawn as `stable: <operation>`; empty
      ## when the replay is idle, and then nothing is drawn, as the desktop
      ## draws nothing in `#operation-status` while it is not busy.
    location*: string
      ## The desktop's `.location-path`, `<path>:<line>#<ticks>`; empty with
      ## no replay position (no session, Edit mode).

const BusyPrefix* = "stable: "
  ## The desktop's words before the operation (`ui/status.nim`).

proc busyText*(operation: string): string =
  ## What the status line says while `operation` is in flight.
  if operation.len == 0: "" else: BusyPrefix & operation

proc initStatusBarModel*(mode = umNormal;
                         profile = selectProfile(80, 24);
                         notification = ""; prompt = "";
                         product = pmDebug; fold = "";
                         build = "";
                         buildState = low(BuildStatus)): StatusBarModel =
  StatusBarModel(mode: mode, product: product, profile: profile,
                 notification: notification, prompt: prompt, fold: fold,
                 build: build, buildState: buildState)

proc productIndicator*(product: ProductMode): string =
  ## §1.2's separate indicator, in its separate position.
  ##
  ## BRACKETED, so the two indicators read as two facts rather than as one
  ## two-word mode name — `NORMAL [EDIT]` is a user in NORMAL input mode and
  ## Edit product mode, and `NORMAL EDIT` would read as a fifth input mode,
  ## which is the sentence §1.2 forbids rendered instead of typed.
  "[" & $product & "]"

proc productStyle*(product: ProductMode): CellStyle =
  ## The colour the product indicator is painted in.
  ##
  ## DISJOINT FROM EVERY `modeStyle` COLOUR, and that is the property rather
  ## than the palette: a Tier-2 case reads a cell's colour to say which
  ## indicator it is looking at, and a product indicator sharing a colour with
  ## an input mode would make the two indistinguishable to exactly the
  ## assertion that has to tell them apart. `modeStyle` uses green, yellow,
  ## magenta, cyan, blue and bright_blue; these two use neither.
  ##
  ## `bold` is deliberately OFF: the input mode is the primary indicator and
  ## the product mode qualifies it, so they must not compete.
  case product
  of pmDebug: CellStyle(role: srModeDebug)
  of pmEdit: CellStyle(role: srModeEdit)

proc modeStyle*(mode: UiMode): CellStyle =
  ## CTUI-9. The colour §3.3.6's mode indicator is painted in.
  ##
  ## ONE COLOUR PER MODE, and no two the same, because
  ## `tests/real_terminal/test_real_keybindings.nim` asks a real terminal which
  ## mode the app is in and `docs/tui-testing.md`'s rule for a Tier-2 case is
  ## that the colours it relies on for MEANING are asserted absolutely —
  ## `fg.idx == 2`, not "the same as Tier 1". A shared colour would make two
  ## modes indistinguishable to that assertion.
  ##
  ## The six names map onto indexed colours 2, 3, 5, 6, 4 and 12, which is what
  ## both tiers report. `bold` on all of them, so the indicator reads as a
  ## label rather than as coloured prose.
  case mode
  of umNormal: CellStyle(role: srModeNormal)
  of umCommand: CellStyle(role: srModeCommand)
  of umSearch: CellStyle(role: srModeSearch)
  of umInspect: CellStyle(role: srModeInspect)
  of umVisual: CellStyle(role: srModeVisual)
  of umSeek: CellStyle(role: srModeSeek)

proc promptSigil*(mode: UiMode): string =
  ## The character §3.3.6 says each interactive prompt opens with.
  case mode
  of umCommand: ":"
  of umSearch: "/"
  else: ""

proc notePathParts(note: string): tuple[found: bool;
                                        before, path, name, after: string] =
  ## The note's first ABSOLUTE path — a `/` that starts the note or follows a
  ## space, up to the next space — split as the note around it (`before`,
  ## `after`) and the path's last component (`name`). `found` is false when
  ## the note carries none (a relative path is a name the note means, and is
  ## never shortened).
  var start = -1
  var i = 0
  while i < note.len:
    if note[i] == '/' and (i == 0 or note[i - 1] == ' '):
      start = i
      break
    inc i
  if start < 0:
    return (false, "", "", "", "")
  var stop = note.find(' ', start)
  if stop < 0: stop = note.len
  let path = note[start ..< stop]
  (true, note[0 ..< start], path, path[path.rfind('/') + 1 .. ^1],
   note[stop .. ^1])

proc noteMinCells*(note: string): int =
  ## The fewest cells `note` can be shown in WHOLE by `fitNoteCells`: an
  ## absolute path's directories given way to `…` (`<before>…/<name><after>`),
  ## everything else as it is. What a row must leave for the note so the user
  ## can still read every fact it states — the status row's file info yields
  ## only to a note that cannot fit even so (`tui_app.shellModel`).
  let (found, before, path, name, after) = notePathParts(note)
  if not found or path.rfind('/') <= 0:
    return textCells(note)
  min(textCells(note),
      textCells(before) + textCells(canonical(grTruncation) & "/") +
        textCells(name) + textCells(after))

const ModeNoteGap* = 4
  ## The blank cells `statusBarText` always keeps after the mode indicators,
  ## ahead of the note's own two separating spaces: the note is given at most
  ## `width - <indicators> - ModeNoteGap` cells, those two spaces included.

proc noteRowCells*(note: string): int =
  ## What the status text needs BEYOND the mode indicators to show `note` with
  ## every fact it states: the gap after the indicators (`ModeNoteGap`), the
  ## note's two separating spaces, and the note at its fewest cells
  ## (`noteMinCells`). Nothing when there is no note. `tui_app.shellModel`
  ## keeps the file info only when the row has this much left beside it, so
  ## the file info never costs the note a fact.
  if note.len == 0: 0
  else: ModeNoteGap + 2 + noteMinCells(note)

proc fitNoteCells*(note: string; width: int; glyphs = DefaultGlyphs): string =
  ## The notification in `width` cells: whole when it fits. When it does not
  ## and it carries an ABSOLUTE PATH (`tui_session.describe`'s `<file>:<line>
  ## tick <n>  extent <a>..<b>`, the Edit toggle's `editing <root> — N
  ## file(s)`), that path's directories give way first — `…` and as much of
  ## the path's end as the room allows, its last component always — so what
  ## follows the path survives; since PLAT-49 part B the footer's auto-hide
  ## labels share this row and the room is narrower. Whatever is still too
  ## long is cut at its end, as every note is (its start is the fact —
  ## `test_edit_mode_source` reads it there). A relative path (`src/a.nim`)
  ## is a name the note means and is never shortened.
  if width <= 0:
    return ""
  if textCells(note) <= width:
    return fitCells(note, width)
  let (found, before, path, name, after) = notePathParts(note)
  if not found:
    return fitCells(note, width)
  let slash = path.rfind('/')
  # Keep as much of the directory's END as fits beside the rest.
  let spare = width - textCells(before) - textCells(name) - textCells(after) - 2
  var dir = ""
  if spare > 0 and slash > 0:
    let runesOf = toSeq(runes(path[0 ..< slash]))
    var tail: seq[string] = @[]
    var used = 0
    for k in countdown(runesOf.high, 0):
      let w = textCells($runesOf[k])
      if used + w > spare: break
      tail.insert($runesOf[k], 0)
      used += w
    dir = tail.join("")
  fitCells(before & glyphs.glyph(grTruncation) &
           (if dir.len > 0: dir & "/" else: "/") & name & after, width)

func modeText*(m: StatusBarModel): string =
  ## The mode indicator as drawn: the router's label, else the input mode.
  if m.label.len > 0: m.label else: $m.mode

proc modeGroup*(m: StatusBarModel): string =
  ## The never-dropped lead of the row: the two mode indicators, the fold
  ## note, the build indicator and the busy state.
  m.modeText & " " & productIndicator(m.product) &
    (if m.fold.len > 0: " " & m.fold else: "") &
    (if m.build.len > 0: "  " & m.build else: "") &
    (if m.busy.len > 0: "  " & busyText(m.busy) else: "")

proc busyColumn*(m: StatusBarModel): int =
  ## Where the busy state starts, in cells from the row's start, or -1.
  if m.busy.len == 0:
    return -1
  textCells(m.modeGroup) - textCells(busyText(m.busy))

proc buildColumn*(m: StatusBarModel): int =
  ## PLAT-56: where the build indicator starts, in cells from the row's
  ## start, or -1 when there is none.
  if m.build.len == 0:
    return -1
  textCells(m.modeText & " " & productIndicator(m.product) &
            (if m.fold.len > 0: " " & m.fold else: "") & "  ")

proc statusBarLead(m: StatusBarModel; width: int;
                   glyphs = DefaultGlyphs): string =
  ## The row without the location, exactly `width` cells wide.
  ##
  ## The mode indicator is never dropped, and the notification is
  ## right-aligned. On a terminal too narrow for both, the prompt text is cut
  ## before the notification is: a warning the user cannot see is the failure
  ## this whole row exists to prevent.
  if width <= 0:
    return ""
  # THE TWO INDICATORS, IN TWO POSITIONS, ALWAYS BOTH DRAWN.
  #
  # They are concatenated into one `mode` local so the narrow-terminal rule
  # below — "the mode indicator is never dropped" — covers the pair rather than
  # just the input half. A product mode that vanished at 14 columns would leave
  # a user editing a file on a screen that says NORMAL and nothing else.
  let mode = m.modeGroup
  # PLAT-49: the prompt's text when one is open, and nothing otherwise — no
  # key-hint strip.
  let middle =
    if m.prompt.len > 0 or promptSigil(m.mode).len > 0:
      promptSigil(m.mode) & m.prompt
    else:
      ""
  if textCells(mode) >= width:
    return fitCells(mode, width)

  var line = mode
  # The status line's notes are CodeTracer's own sentences (chrome), and on
  # the ASCII tier their punctuation is drawn as ASCII (`asciiProse`); a path
  # inside one keeps every character that is not that punctuation.
  let note = if glyphs.tier == tierAscii: asciiProse(m.notification)
             else: m.notification
  # `noteRoom` is the two separating spaces PLUS the message, so anything below
  # three cells cannot carry a message at all and must be zero rather than one
  # or two. At `noteRoom == 1` the tail below would be `(width - 1) + 2` cells
  # — one column too wide — and every downstream claim that a row is exactly
  # `width` cells would fail at one terminal size in a hundred, which is
  # exactly the kind of arithmetic a sweep finds and three geometries do not.
  var noteRoom = 0
  if note.len > 0:
    noteRoom = min(textCells(note) + 2, width - textCells(mode) - ModeNoteGap)
    if noteRoom < 3:
      noteRoom = 0
  let middleRoom = width - textCells(mode) - 3 - noteRoom
  if middleRoom > 0 and middle.len > 0:
    line.add " | " & fitCells(middle, min(middleRoom, textCells(middle)))
  if noteRoom > 0:
    return fitCells(line, width - noteRoom) & "  " &
           fitNoteCells(note, noteRoom - 2, glyphs)
  fitCells(line, width)

proc locationCells*(m: StatusBarModel; width: int;
                    glyphs = DefaultGlyphs): int =
  ## The cells the location gets on a row `width` cells wide: whole when the
  ## row has room after the mode group, an open prompt and the whole note;
  ## else its directories give way (`fitNoteCells`) down to its FLOOR — the
  ## file name, line and tick (`noteMinCells`), which the desktop's and GPUI's
  ## footers keep too. The floor is kept even over the note's last words, as
  ## where the replay is is the row's one standing fact; only a row too narrow
  ## for the mode group and the floor draws no location.
  if m.location.len == 0:
    return 0
  let note = if glyphs.tier == tierAscii: asciiProse(m.notification)
             else: m.notification
  # An open prompt's text is what the user is typing: it keeps its cells too.
  let middle = promptSigil(m.mode) & m.prompt
  let lead = textCells(m.modeGroup) +
             (if middle.len > 0: 3 + textCells(middle) else: 0)
  let floor = noteMinCells(m.location)
  let room = width - lead - ModeNoteGap -
             (if note.len > 0: 2 + textCells(note) else: 0) - 2
  if room >= floor:
    return min(room, textCells(m.location))
  if width - lead - ModeNoteGap - 2 >= floor:
    return floor
  0

proc statusBarText*(m: StatusBarModel; width: int;
                    glyphs = DefaultGlyphs): string =
  ## The bottom row, exactly `width` cells wide: `statusBarLead`'s row, and
  ## the location at its right end where the row has room for it.
  if width <= 0:
    return ""
  let locW = locationCells(m, width, glyphs)
  if locW == 0:
    return statusBarLead(m, width, glyphs)
  statusBarLead(m, width - locW - 2, glyphs) & "  " &
    fitNoteCells(m.location, locW, glyphs)
