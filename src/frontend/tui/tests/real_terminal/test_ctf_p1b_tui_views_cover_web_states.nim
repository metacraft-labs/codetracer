## test_ctf_p1b_tui_views_cover_web_states.nim — CTF-P1b, Tier 2: **every
## web story of CodeTracer as an Agent Harbor front-end has a terminal
## rendering of the same viewmodel state, and a real terminal shows it.**
##
## The stories are not listed here. They are read from their one
## declaration, `stories/codetracer_stories.nim` (`codeTracerStorySections`),
## and their StoryBook ids are computed by the generator's own `storybookId`,
## as the GPUI suite (`gpui/tests/test_ctf_p1b_gpui_views_cover_web_states.nim`)
## does. A story whose surface has no terminal view fails BY ITS ID.
##
## For every story of the `CodeTracer/Agent Harbor` section, at the brief's
## laptop and sidebar sizes (180×56 and 45×56 cells: 1440×900 and 360×900 at
## 8×16 px a cell, `ah_tui_stories.TuiSizes`) and in both colour modes:
##
##   1. THE DRAWING AGAINST THE VIEWMODEL. `mountStory` builds the viewmodel
##      with the SAME constructor the web mount uses and draws it; the drawn
##      facts (`AhNode`, the terminal's `data-ah-*`) are compared with that
##      viewmodel value by value — which tabs a strip draws and in what
##      order, their labels, attention and the active one, `+N` and its menu;
##      the list's tree nodes and rows, each with its progress pie in the
##      ink of the cell under it (CTF-P1d); the initiative bar's tabs, recording
##      buttons, popup, sessions started elsewhere and inbox; the
##      initiatives' rows, selection, each initiative's own pie (its row's,
##      in the ink of its cell, no `n/m · p%` on its line, its milestones in
##      its tooltip) and session lines; the progress panel's
##      milestones by group; the fleet's filters, counts, rows, selection and
##      unfolded activity; and the error a failing source reported. Each
##      text fact is held to the cells under it (the full text, or its
##      elision ending in "…" where the cells are fewer; a wrapped text's
##      lines read in order). A text the web shows whole — a head band's
##      source, summary and caveat, a panel's error, the initiative bar's
##      right-hand group, a milestone's meta — must be drawn whole, wrapped
##      where a line cannot hold it, and a tree node's title is cut only
##      once its counts have given up their room, down to `CountsLeast`
##      cells, and its counts are never cut below their floor, the first
##      count's number and its "…" (`countsFloor`, `1…`; CTF-P1c D7)
##      (`cutTextProblems`). A text that lists its parts with " · "
##      wraps only after a separator (`separatorWrapProblems`), and the
##      separator a wrap leaves at a line's end is dropped, the line break
##      separating the parts (`11 sessions`, never `11 sessions ·`): both
##      checks read such a break as the separator it stands for, and only
##      there (`wrappedReading`); a tree
##      node's counts are always drawn, end flush with the rows' ages, and
##      are cut only where the line cannot hold them whole
##      (`sessionHeaderProblems`); the popup's heading shows a title whole
##      wherever the bar can hold it (`popupHeadingProblems`); an overflow
##      menu keeps two cells before its origin (`menuGapProblems`), and a
##      `+N` menu (the session strip's and the initiative bar's) hangs from
##      its chip: its last cell under the chip's, shifted only as far as the
##      terminal requires on either side (`menuHangProblems`). A cut
##      text never leaves a space or a dangling separator before its "…"
##      (`cutEdgeProblems`); a title keeps two cells before the status word
##      right-aligned on its line (`statusGapProblems`), and a text cut
##      before whatever follows it on its line (an age, a fleet column, the
##      elsewhere menu's initiative and state, a tab's origin or `n/m`)
##      keeps two cells before it too (`cutGapProblems`).
##   2. THE CELL STYLES AGAINST THE VIEWMODEL. The ground and ink of the
##      parts whose state the viewmodel decides — the active tab and row, the
##      selected initiative and fleet row, the current milestone, the active
##      filter and recording, each status mark's colour, an error's colour,
##      the section head's band, the focused initiative's underline in the
##      action colour (its own colour, SGR 58), a tab bar's notice ground at
##      least `NoticeGroundMinContrast` off the bar's, the inbox's steps at
##      the label's half opacity while nothing waits (as the browser draws
##      them), the auto-switch dot in the action border colour, a panel's
##      Retry on the controls' ground and the selected fleet row's `+N` chip
##      on a ground of its own (each at least `ControlGroundMinContrast` off
##      what it lies on), the fleet's activity lines
##      (red only on a row with no failure line) and filter counts — are
##      derived here from the
##      viewmodel and the design-system palette
##      (`styles/agent_harbor_palette.nim`, the roles GPUI resolves)
##      and compared with the cells.
##   3. A REAL TERMINAL. `tests/apps/app_agent_harbor_story.nim` (the
##      terminal story host) is spawned in a pty by TermAssert and its frame
##      parsed by libvterm; every cell's glyph, foreground and background must
##      equal the in-process drawing's, so steps 1 and 2 are statements about
##      what a terminal shows, not about a buffer.
##   4. THE COMMITTED SNAPSHOT. The terminal's screen is compared with its
##      TermAssert styled snapshot (`plaintext.txt` + `styles.txt`, every
##      cell's colours), committed under `tests/snapshots/ctf-p1b/<capture
##      id>/` (`SNAP_RECORD=1` re-records). Only over the synthetic fixture
##      set, the one they are recorded from; another set is reported and not
##      compared.
##
## With `CTF_P1B_TUI_OUT=<dir>` it also writes each screen as
## `<capture id>.svg` in its colours (TermAssert `renderColourSvg`), the
## input of `ci/test/ctf-p1b-tui-capture.sh`.
##
## No mocks: the viewmodels read the committed fixture set through the
## production data-source seam, the views are the product's, and the
## terminal is a real pty and libvterm.

import std/[math, options, os, sequtils, sets, strutils, times, unittest]
import ../../../../common/assertion_tally
from std/unicode import runes, runeAt, `$`, `==`

import term_assert

import ../../testing/dual_snap
import ../../agent_harbor/ah_tui_stories
import ../../../test_support/agent_harbor_pending_views
import ../../agent_harbor/ah_tui_session_views
import ../../agent_harbor/ah_tui_initiative_tab_bar
import ../../agent_harbor/ah_tui_fleet_panel
import ../../agent_harbor/ah_tui_composer
import ../../agent_harbor/ah_tui_results
import ../../agent_harbor/ah_tui_pie
from ../../app/views/glyph_table import GlyphProfile
import ../../agent_harbor/ah_tui_session_activity
import ../../agent_harbor/ah_tui_suggested_actions
import ../../agent_harbor/[ah_tui_control_center, ah_tui_gaze_mark, ah_tui_process_switcher]
import ../ctf_p3_tui_cover
import ../../../viewmodel/agent_harbor_activity_cards
import nim_agents/agent_harbor/fleet_records
import nim_agents_isonim_viewmodels/agent_harbor/[fleet_vm, session_tabs_vm,
  initiative_tabs_vm, initiatives_vm, initiative_progress_vm, fixture_source, data_source]
from ../../../viewmodel/views/agent_harbor_words import tabLabelOf, filterCount,
  countsText, activityLineIsError, countsFloor, danglesBeforeEllipsis, HiddenSummary,
  HiddenSeverity, hiddenSessions, hiddenBarTabs, chipTitle, chipPie, groupTooltip, initiativeTooltip

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling.
const ExpectedAssertions = 200
  ## 194, then 6 for the pending views (CTF-P4 step 3c).

const CountsLeast = 8
  ## The least room a tree node's counts give up to before its title is
  ## cut: a part cut inside, `1 needs…` (the brief's session-list node rule:
  ## the counts are cut with an ellipsis before the title is, and never
  ## disappear).

const TitleLeast = 4
  ## The least a cut tree-node title keeps (three glyphs and its "…"): only
  ## below this may its counts give up more than `CountsLeast`.

const
  Stem = "app_agent_harbor_story"
  Modes = [dmDark, dmLight]
  MinimumStories = 59 + 21
    ## The section's stories at CTF-P2a's landing (9 fleet, 11 session tabs,
    ## 10 session list, 12 initiative tabs, 8 initiatives, 9 progress), and
    ## CTF-P2b's 21 of the session activity timeline.
  MinimumChangesInboxStories = 62
    ## CTF-P3's stories (25 Changes, 13 Inbox, 24 item pages, the three
    ## keyboard stories among them), counted
    ## apart: a floor on the three surfaces' own, so P3's stories cannot
    ## stand in for another surface's or another's for P3's (as the GPUI
    ## suite counts them).

var countedAssertions = 0
template ck(cond: untyped) =
  inc countedAssertions
  check cond

proc themeOf(mode: DesignMode): string = (if mode == dmDark: "dark" else: "light")

# ---------------------------------------------------------------------------
# 1. The drawing against the viewmodel (the GPUI suite's comparisons, over
#    the terminal's facts)
# ---------------------------------------------------------------------------

const DrawnTextFacts = [
  "label", "title", "summary", "headline", "status", "meta", "progress", "source",
  "counts", "detail", "age", "activity", "origin", "inbox-position", "elsewhere-label",
  "frame-title", "caveat", "failure", "error", "error-title", "waiting-count"]
  ## The facts that name a text the node draws on its one row.

proc elidedMatch*(drawn, value: string): bool =
  ## The cells show `value`, or its start cut to the cells and ended "…",
  ## or a cut of it with "…" in place of what was left out at its start,
  ## its end or both (a matched line of the program's text, P2c D62): the
  ## kept pieces in order, the first its start unless it begins with "…",
  ## the last its end unless it ends with one.
  if drawn == value: return true
  if drawn.endsWith(Ellipsis) and drawn.count(Ellipsis) == 1:
    let kept = drawn[0 ..< drawn.len - Ellipsis.len]
    return value.startsWith(kept) and widthOf(drawn) < widthOf(value)
  if Ellipsis notin drawn or widthOf(drawn) >= widthOf(value): return false
  let pieces = drawn.split(Ellipsis)
  var at = 0
  for i, piece in pieces:
    if piece.len == 0: continue
    let found = value.find(piece, at)
    if found < 0: return false
    if i == 0 and found != 0: return false
    at = found + piece.len
  if pieces[^1].len > 0 and not value.endsWith(pieces[^1]): return false
  true

proc drawnLines(m: AhTuiMount; n: AhNode): seq[string] =
  ## The rows of a wrapped text, each line's ends trimmed.
  for r in n.row ..< min(m.rows, n.row + n.height):
    result.add m.canvas.grid.cellsText(r, n.col, n.width).strip

proc drawnText(m: AhTuiMount; n: AhNode): string =
  ## The text a node's cells hold: its one row, or the rows of a wrapped
  ## text joined by a space, as the words were.
  if n.height <= 1: return m.canvas.grid.cellsText(n.row, n.col, n.width)
  m.drawnLines(n).join(" ")

proc sameWords(drawn, value: string): bool =
  ## A wrapped text against its value: the same words, a word cut across
  ## two lines (a word longer than a line) included.
  drawn == value or drawn.replace(" ", "") == value.replace(" ", "")

const MiddotGlyph = "\xC2\xB7"
  ## The separator's own glyph, as a trimmed line ends with it.

proc wrappedReading(lines: seq[string]; value: string): tuple[text: string, atSeparator: seq[bool]] =
  ## A wrapped text's lines read as one text, and for each break between
  ## two lines whether it falls between two of the text's ` · ` parts. The
  ## terminal drops the separator a wrap leaves at a line's end (the line
  ## break separates the parts, so a line reads `11 sessions`, never
  ## `11 sessions ·`), where the web's CSS wrap keeps it: a break is read
  ## as that separator, and it is put back, only where `value` holds
  ## ` · ` at that very place, the next line's text following it. Any
  ## other break joins the lines by a space, as the words were, so a cut
  ## (`11 sessi…`) or a lost word still reads as a text that differs from
  ## `value`. Spaces are ignored in the comparison, as in `sameWords`, so a
  ## word cut across two lines earlier does not hide a later separator.
  if lines.len == 0: return
  let wanted = value.replace(" ", "")
  result.text = lines[0]
  for line in lines[1 .. ^1]:
    if result.text.endsWith(MiddotGlyph):
      result.atSeparator.add true
      result.text.add " " & line
    elif line.len > 0 and
        wanted.startsWith((result.text & Middot & line).replace(" ", "")):
      result.atSeparator.add true
      result.text.add Middot & line
    else:
      result.atSeparator.add false
      result.text.add " " & line

proc drawnTextProblems(m: AhTuiMount): seq[string] =
  ## Each text fact against the cells under its node. A node below the
  ## screen's foot is in the tree and clipped off it, like a list the web
  ## clips: it is not read, and it must be wholly below the foot.
  for fact in DrawnTextFacts:
    for n in m.canvas.root.all(fact):
      if n.row >= m.rows: continue
      if n.width == 0:
        if n.attr(fact).len > 0:
          result.add "a " & fact & " says '" & n.attr(fact) & "' but draws no cell"
        continue
      let drawn = m.drawnText(n)
      # A text of parts joined by ` · ` (a row's "what it is") breaks only
      # between them and drops the separator at the break (P2c D51).
      if not (elidedMatch(drawn, n.attr(fact)) or
              n.height > 1 and (sameWords(drawn, n.attr(fact)) or
                                m.drawnLines(n).join(" \xC2\xB7 ") == n.attr(fact))):
        result.add "a " & fact & " says '" & n.attr(fact) & "' but draws '" & drawn & "'"

const NeverCutFacts = [
  "summary", "source", "caveat", "error", "error-title", "executive-summary",
  "inbox-position", "elsewhere-label"]
  ## The texts the web shows whole at every size — wrapping them where a
  ## line cannot hold them (a head band's source and summary, the withheld
  ## note, an error's reason) or giving them the room they need (the bar's
  ## right-hand group never shrinks). The terminal wraps them too: none may
  ## end in "…".

proc cutTextProblems(m: AhTuiMount): seq[string] =
  ## Every text the web never cuts is drawn whole, and so is each
  ## milestone's meta line on the progress panel (it wraps under its title,
  ## or its column grows). A tree node's title is cut only once its counts
  ## are down to `CountsLeast` cells (or their whole width, when shorter):
  ## the counts give up their room first, and while the title keeps more
  ## than `TitleLeast` cells they give up no more than that (they are drawn
  ## at least as `elide` cuts them to `CountsLeast`). The bar's right-hand group
  ## (badge, label, position, auto-switch) shows no "…".
  proc whole(m: AhTuiMount; n: AhNode; fact: string; into: var seq[string]) =
    if n.row >= m.rows or n.attr(fact).len == 0: return
    # A wrapped text is read with the separators its wraps dropped put
    # back (`wrappedReading`): a dropped ` · ` is not a cut.
    let drawn = if n.height <= 1: m.drawnText(n)
                else: wrappedReading(m.drawnLines(n), n.attr(fact)).text
    if not sameWords(drawn, n.attr(fact)):
      into.add "the " & fact & " '" & n.attr(fact) & "' is cut to '" & drawn &
               "' where the web shows it whole"
  # A tab strip's one-line notice is cut as the web cuts it (the brief's
  # `… connection refused …`); a panel's error block wraps its reason.
  var stripNotices: seq[AhNode]
  for n in m.canvas.root.all("notice"):
    if n.height <= 1: stripNotices.add n.all("error")
  for fact in NeverCutFacts:
    for n in m.canvas.root.all(fact):
      if n notin stripNotices: m.whole(n, fact, result)
  for ms in m.canvas.root.all("milestone"):
    for n in ms.all("meta"): m.whole(n, "meta", result)
  for g in m.canvas.root.all("group"):
    let t = g.first("title")
    let counts = g.first("counts")
    if t.isNil or counts.isNil or counts.width == 0 or t.row >= m.rows: continue
    let least = min(CountsLeast, widthOf(counts.attr("counts")))
    if m.drawnText(t) != t.attr("title") and widthOf(m.drawnText(counts)) > least:
      result.add "the group title '" & t.attr("title") & "' is cut to '" & m.drawnText(t) &
                 "' while its counts '" & m.drawnText(counts) & "' have room to give (" &
                 $widthOf(m.drawnText(counts)) & " cells, " & $least & " at least)"
    let floor = widthOf(elide(counts.attr("counts"), least))
    # The cells the title keeps past its least, handed back to the counts,
    # would show more of them: the counts gave up room the title should
    # have. (A cell the counts' trim frees, `1 …` drawn `1…`, the title
    # may keep.)
    let drawnCountsW = widthOf(m.drawnText(counts).strip)
    let spare = widthOf(m.drawnText(t).strip) - TitleLeast
    if m.drawnText(t) != t.attr("title") and spare > 0 and drawnCountsW < floor and
        widthOf(elide(counts.attr("counts"), drawnCountsW + spare)) > drawnCountsW:
      result.add "the counts '" & counts.attr("counts") & "' of '" & t.attr("title") &
                 "' are cut to '" & m.drawnText(counts).strip & "', below their least (" &
                 $floor & " cells), while the title keeps '" & m.drawnText(t).strip & "'"
    # The counts' floor (CTF-P1c D7): never less than the first count's
    # number and its "…" (`1…`), whatever the title keeps.
    let countsFloorText = countsFloor(counts.attr("counts"))
    if widthOf(m.drawnText(counts).strip) < widthOf(countsFloorText):
      result.add "the counts '" & counts.attr("counts") & "' of '" & t.attr("title") &
                 "' are cut to '" & m.drawnText(counts).strip & "', below their floor '" &
                 countsFloorText & "'"
  for n in m.canvas.root.all("controls"):
    let drawn = m.canvas.grid.cellsText(n.row, n.col, n.width)
    if Ellipsis in drawn:
      result.add "the bar's right-hand group is cut: '" & drawn.strip & "'"

proc nodeLines(m: AhTuiMount; n: AhNode): seq[string] =
  ## A wrapped node's lines, each trimmed.
  for r in n.row ..< min(m.rows, n.row + max(1, n.height)):
    result.add m.canvas.grid.cellsText(r, n.col, n.width).strip

const SeparatorWrappedFacts = ["summary", "source", "caveat", "meta", "executive-summary",
                               "error", "error-title"]
  ## Texts that may list their parts with " · " and wrap.

proc separatorWrapProblems(m: AhTuiMount): seq[string] =
  ## A text that lists its parts with " · " and wraps breaks only after a
  ## separator, so no part (`Tests: 1 failing, 2 pending`) is split across
  ## lines: every break falls between two parts, the line ending with
  ## "·" or the "·" dropped at the break
  ## (`wrappedReading`) — wherever every part (with its " ·") fits on a
  ## line of the text's width.
  for fact in SeparatorWrappedFacts:
    for n in m.canvas.root.all(fact):
      if n.height <= 1 or n.row >= m.rows: continue
      let value = n.attr(fact)
      if Middot notin value: continue
      var fits = true
      for part in value.split(Middot):
        if widthOf(part) + 2 > n.width: fits = false
      if not fits: continue
      let lines = m.nodeLines(n)
      let reading = wrappedReading(lines, value)
      for i, atSeparator in reading.atSeparator:
        if not atSeparator:
          result.add "the " & fact & " '" & value & "' wraps inside a part: '" &
                     lines[i] & "' / '" & lines[i + 1] & "'"
          break

proc sessionHeaderProblems(m: AhTuiMount): seq[string] =
  ## The session tree's group headers, as the web lays them out: every
  ## header's counts are drawn (never left out), right-aligned to end flush
  ## with the rows' ages, and are cut only where the line cannot hold the
  ## title whole, `n/m` and the counts whole, each a cell apart.
  if m.surface != "agent-harbor-session-list": return
  let view = m.view
  var ageEnds: seq[int]
  for a in view.all("age"):
    if a.row < m.rows and a.width > 0: ageEnds.add a.col + a.width
  for g in view.all("group"):
    if g.row >= m.rows: continue
    let t = g.first("title")
    let counts = g.first("counts")
    if t.isNil or counts.isNil: continue   # the viewmodel comparison holds the counts' text
    let value = counts.attr("counts")
    let drawn = m.drawnText(counts)
    if value.len > 0 and (counts.width == 0 or drawn.len == 0):
      result.add "the counts '" & value & "' of '" & t.attr("title") & "' are not drawn"
      continue
    for e in ageEnds:
      if counts.col + counts.width != e:
        result.add "the counts '" & value & "' of '" & t.attr("title") &
                   "' end at column " & $(counts.col + counts.width) & ", the ages at " & $e
        break
    if drawn != value:
      let lineEnd = g.col + g.width - 1
      if t.col + widthOf(t.attr("title")) + 1 + widthOf(value) <= lineEnd:
        result.add "the counts '" & value & "' of '" & t.attr("title") & "' are cut to '" &
                   drawn & "', though the line holds the header whole"

proc popupHeadingProblems(m: AhTuiMount): seq[string] =
  ## The popup's heading never cuts a title the web shows whole: wherever
  ## the bar can hold the heading (an inset, the mark, the title, two cells,
  ## the state word, an inset), the title is drawn whole.
  for p in m.canvas.root.all("popup"):
    let t = p.first("title")
    let word = p.first("state")
    if t.isNil or word.isNil or t.row >= m.rows: continue
    let need = 1 + 2 + widthOf(t.attr("title")) + 2 + widthOf(word.attr("state")) + 1
    if need <= m.cols and m.drawnText(t) != t.attr("title"):
      result.add "the popup's title '" & t.attr("title") & "' is cut to '" & m.drawnText(t) &
                 "' though the bar holds its heading (" & $need & " of " & $m.cols & " cells)"

proc menuGapProblems(m: AhTuiMount): seq[string] =
  ## An overflow menu's item keeps at least two cells between its title
  ## (cut or whole) and its right-hand column (the origin, `n/m`), and one
  ## cell between that column and the menu's edge.
  for menu in m.canvas.root.all("menu"):
    if menu.attr("menu") != "overflow": continue
    for item in menu.all("menu-item"):
      if item.row >= m.rows: continue
      let t = item.first("title")
      let trail = item.first("menu-trailing")
      if t.isNil or trail.isNil: continue
      let titleEnd = t.col + widthOf(m.canvas.grid.cellsText(t.row, t.col, t.width).strip(leading = false))
      if trail.col - titleEnd < 2:
        result.add "the menu item '" & t.attr("title") & "' leaves " & $(trail.col - titleEnd) &
                   " cell(s) before its origin"
      if menu.col + menu.width - (trail.col + trail.width) < 1:
        result.add "the menu item '" & t.attr("title") & "' puts its origin against the menu's edge"

proc hangColOf(chip, menu: AhNode; cols: int): int =
  ## Where hanging `menu` from `chip` puts its first cell: its last cell
  ## under the chip's last, shifted only as far as `cols` cells require.
  max(0, min(chip.col + chip.width - menu.width, cols - menu.width))

proc menuHangProblems(m: AhTuiMount): seq[string] =
  ## A strip's `+N` menu, the session strip's or the initiative bar's, hangs
  ## from its chip, as the web's.
  if m.surface notin ["agent-harbor-session-tabs", "agent-harbor-initiative-tabs"] or
      m.view.isNil:
    return
  let chip = m.view.first("overflow")
  for menu in m.view.all("menu"):
    if menu.attr("menu") != "overflow": continue
    if chip.isNil: return @["the +N menu is drawn with no +N chip"]
    let want = hangColOf(chip, menu, m.cols)
    if menu.col != want:
      result.add "the +N menu spans columns " & $menu.col & ".." & $(menu.col + menu.width - 1) &
        ", not hanging from its chip (" & $chip.col & ".." & $(chip.col + chip.width - 1) &
        "): from column " & $want & " of " & $m.cols

proc cutEdgeProblems(m: AhTuiMount): seq[string] =
  ## A text cut to its cells never leaves a space, or a separator (" · ",
  ## " — ") the cut made last, before its "…": the cell is spent on nothing
  ## and the "…" stands apart like a word.
  for fact in DrawnTextFacts:
    for n in m.canvas.root.all(fact):
      if n.row >= m.rows or n.width == 0 or n.height > 1: continue
      let drawn = m.drawnText(n)
      if not drawn.endsWith(Ellipsis): continue
      if danglesBeforeEllipsis(drawn):
        result.add "the " & fact & " '" & n.attr(fact) & "' is cut to '" & drawn &
                   "', a space or a separator before its \"…\""

const CutGapFacts = @DrawnTextFacts & @["initiative-title", "col"]
  ## The texts that may be cut before a next column: every one-row text
  ## fact, the elsewhere menu's initiative, and a fleet grid cell.

proc cutGapProblems(m: AhTuiMount): seq[string] =
  ## A text cut to its cells keeps `StatusWordGap` cells before the next
  ## thing on its line: past its "…", the cells up to the next drawn glyph
  ## on the same ground must be at least that many blanks. A change of
  ## ground ends the search (a chip, the next area, a menu laid over the
  ## row are set apart by their ground), and so does the screen's edge.
  let g = m.canvas.grid
  for fact in CutGapFacts:
    for n in m.canvas.root.all(fact):
      if n.row >= m.rows or n.width == 0 or n.height > 1: continue
      let drawn = g.cellsText(n.row, n.col, n.width).strip(leading = false)
      if not drawn.endsWith(Ellipsis): continue
      let stop = n.col + widthOf(drawn)
      let ground = g.styleAt(n.row, stop - 1).bg
      var blanks = 0
      var at = stop
      while at < m.cols and g.styleAt(n.row, at).bg == ground and
            g.runeAt(n.row, at) == " ":
        inc blanks
        inc at
      if at >= m.cols or g.styleAt(n.row, at).bg != ground: continue
      if blanks < StatusWordGap:
        let label = if fact == "col": n.attr("col") & " column" else: fact
        result.add "the " & label & " '" & drawn & "' is cut " & $blanks &
                   " cell(s) before '" & g.cellsText(n.row, at, min(8, m.cols - at)).strip & "'"

proc statusGapProblems(m: AhTuiMount): seq[string] =
  ## A title, whole or cut, keeps `StatusWordGap` cells before the status
  ## word right-aligned on its line: an initiative's session lines (the
  ## Initiatives panel's and the popup's) and the popup's heading.
  proc gap(m: AhTuiMount; owner: AhNode; word: string; into: var seq[string]) =
    let t = owner.first("title")
    let w = owner.first(word)
    if t.isNil or w.isNil or t.row >= m.rows or t.row != w.row or w.width == 0: return
    let titleEnd = t.col + widthOf(m.canvas.grid.cellsText(t.row, t.col, t.width).strip(leading = false))
    if w.col - titleEnd < StatusWordGap:
      into.add "the title '" & t.attr("title") & "' leaves " & $(w.col - titleEnd) &
               " cell(s) before its " & word & " word '" & w.attr(word) & "'"
  for s in m.canvas.root.all("session"): m.gap(s, "status", result)
  for p in m.canvas.root.all("popup"): m.gap(p, "state", result)

proc expect(problems: var seq[string]; what: string; drawn, wanted: auto) =
  if drawn != wanted:
    problems.add what & ": drawn " & $drawn & ", the viewmodel says " & $wanted

proc commonState(view: AhNode; state: AsyncState; error: string;
                 problems: var seq[string]) =
  if state == asError:
    var shown = false
    for e in view.all("error"):
      if error in e.attr("error"): shown = true
    if not shown: problems.add "the error the source reported (" & error & ") is not drawn"
  if state in {asIdle, asLoading}:
    problems.expect("loading notice", view.values("notice").contains("loading"), true)

proc severityOf(failed, waiting: bool): string =
  ## What a `+N` chip says of what it hides, by the brief's rule written out
  ## here: a failure over a wait over nothing.
  if failed: "failed" elif waiting: "needs-input" else: "none"

proc contrastRatio(a, b: string): float

proc saysShare(words: string): bool =
  ## Whether `words` print a count or a share the pie now shows: a `%`, or
  ## a number, `/` and a number (`3/19`).
  if '%' in words: return true
  for i in 1 ..< words.high:
    if words[i] == '/' and words[i - 1] in Digits and words[i + 1] in Digits: return true

proc pieProblems(m: AhTuiMount; e: AhNode; pie: ProgressPie; at: string;
                 onGround = ""): seq[string] =
  ## One site's drawn pie against the viewmodel's `pie` (CTF-P1d): one
  ## pie, with the same role, share (or unknown) and words; its cell holds
  ## the tier's glyph for that pie in the ink the palette resolves for the
  ## cell's own ground, at 3:1 or more -- so a view that recomputes a pie, or
  ## draws another item's, differs. With `onGround`, that ground is this
  ## one: the pie sits on its site's own surface, with nothing between.
  let pies = e.all("pie")
  if pies.len != 1:
    return @[at & " draws " & $pies.len & " pies, not one"]
  let d = pies[0]
  result.expect("pie role at " & at, d.attr("pie"), $pie.role)
  result.expect("pie share at " & at, d.attr("pie-fraction"),
                if pie.known: pie.pieStopPercent else: "unknown")
  result.expect("pie words at " & at, d.attr("pie-label"), pie.label)
  let ground = d.attr("pie-ground")
  let p = ahPalette(m.mode)
  result.expect("pie ink at " & at, d.attr("pie-ink"), p.pieInks(pie.role, ground).wedge)
  if onGround.len > 0:
    result.expect("pie ground at " & at, ground, onGround)
  # A row the screen shows: its cell holds the glyph, in that ink, on that
  # ground (a row scrolled past the screen's last line has no cell).
  if d.row < m.canvas.rows:
    result.expect("pie glyph at " & at, cellsText(m.canvas.grid, d.row, d.col, 1),
                  pie.pieGlyph(m.canvas.glyphs))
    let look = styleAt(m.canvas.grid, d.row, d.col)
    result.expect("pie cell at " & at, (look.fg, look.bg), (d.attr("pie-ink"), ground))
    if contrastRatio(look.fg, look.bg) < 3.0:
      result.add "the pie at " & at & " is under 3:1 on its ground"

proc tabPieProblems(m: AhTuiMount; e: AhNode; pie: ProgressPie; at: string): seq[string] =
  ## A tab's pie, on the tab's own cell ground, and no count or share
  ## printed on the tab: an initiative's `n/m` is in its tooltip now.
  result = pieProblems(m, e, pie, at)
  if e.all("progress").len > 0:
    result.add at & " still prints its progress"
  let label = e.first("label")
  if not label.isNil and saysShare(label.attr("label")):
    result.add at & "'s label says a share: " & label.attr("label")

var chipPies, chipsBare = 0
  ## The `+N` chips compared, with a pie and with none: the suite's floor.

proc chipPieProblems(m: AhTuiMount; view: AhNode; h: HiddenSummary; at: string): seq[string] =
  ## A strip's `+N` chip (CTF-P1d): one pie when a hidden tab failed or
  ## waits -- the most severe one's role (a failure the error role, a wait
  ## the warning role, written out here), the unknown glyph with no share (a
  ## chip has no progress), named by the chip's words (`chipTitle`), in the
  ## ink resolved for its cell -- and none when nothing hidden waits or
  ## failed; never the old status mark; and the count `+N` still drawn.
  let chips = view.all("overflow")
  if chips.len != 1:
    return @[at & ": " & $chips.len & " +N chips, not one"]
  let chip = chips[0]
  if chip.all("mark").len > 0:
    result.add at & " still draws a status mark"
  if chip.row < m.canvas.rows and
     ("+" & $h.hidden) notin cellsText(m.canvas.grid, chip.row, chip.col, chip.width):
    result.add at & " does not show +" & $h.hidden
  let pies = chip.all("pie")
  let want = chipPie(h, "tab", "tabs")
  if h.severity == hsNone:
    inc chipsBare
    if want.isSome: result.add at & ": chipPie draws a pie for a chip hiding nothing that asks"
    if pies.len > 0: result.add at & " draws " & $pies.len & " pies hiding nothing that asks"
    return
  inc chipPies
  if want.isNone:
    return result & @[at & ": chipPie draws nothing for " & $h.severity]
  let role = if h.severity == hsFailed: prError else: prWarning
  result.expect("chip pie role at " & at, $want.get.role, $role)
  result.add pieProblems(m, chip, want.get, at)
  if pies.len == 1:
    result.expect("chip pie share at " & at, pies[0].attr("pie-fraction"), "unknown")
    result.expect("chip pie words at " & at, pies[0].attr("pie-label"),
                  chipTitle(h, "tab", "tabs"))
    # Against the ground the screen shows under the pie, not the one the
    # view meant: the cell's background must be one of the pie's grounds,
    # the glyph's ink that ground's ink for the role (`pieInks`), at the
    # 3.3:1 ink floor (`PieInkFloor`) or more.
    let d = pies[0]
    if d.row < m.canvas.rows:
      let look = styleAt(m.canvas.grid, d.row, d.col)
      let p = ahPalette(m.mode)
      var ground = -1
      for g in PieGround:
        if p.pieGroundColour(g) == look.bg:
          ground = ord(g)
          break
      let ratio = contrastRatio(look.fg, look.bg)
      if ground < 0:
        result.add at & "'s pie sits on " & look.bg & ", none of the pie's grounds (its ink " &
                   look.fg & " is " & formatFloat(ratio, ffDecimal, 2) & ":1 there)"
      else:
        result.expect("chip pie ink on its cell's ground at " & at, look.fg,
                      p.pieInks(role, PieGround(ground)).wedge)
      if ratio < PieInkFloor:
        result.add at & "'s pie ink " & look.fg & " is " & formatFloat(ratio, ffDecimal, 2) &
                   ":1 on its cell's ground " & look.bg & ", under the " & $PieInkFloor & ":1 floor"

type MenuPieCount = object
  ## The dropdown items that drew their one pie, per menu, how many were the
  ## active item, and the fills measured under them: the suite's floor, so a
  ## run whose items lost their pies fails it as well as each item's own
  ## check.
  strip, bar, elsewhere, active: int
  fills: seq[string]

var menuPies: MenuPieCount

proc menuPieProblems(m: AhTuiMount; item: AhNode; pie: ProgressPie; at: string): seq[string] =
  ## A dropdown item (CTF-P1d: the strips' `+N` menus, the sessions-elsewhere
  ## menu): one pie, its role, share and words the viewmodel's (`pie`); no
  ## `n/m` or `%` among the item's cells; never the old status mark; and the
  ## pie's glyph, against the ground the screen shows under it rather than
  ## the one the view meant: where that cell's background is one of the
  ## pie's grounds, the glyph's ink is that ground's ink for the role
  ## (`pieInks`); on any other dropped ground (`dropGround`'s fallbacks), the
  ## ink `pieInks` resolves for that colour; at the 3.3:1 ink floor
  ## (`PieInkFloor`) or more either way.
  if item.all("mark").len > 0:
    result.add at & " still draws a status mark"
  for r in item.row ..< min(m.canvas.rows, item.row + max(1, item.height)):
    let words = cellsText(m.canvas.grid, r, item.col, item.width)
    if saysShare(words): result.add at & " prints a count or a share: " & words.strip
  result.add pieProblems(m, item, pie, at)
  let pies = item.all("pie")
  if pies.len == 1 and pies[0].row < m.canvas.rows:
    let d = pies[0]
    let look = styleAt(m.canvas.grid, d.row, d.col)
    let p = ahPalette(m.mode)
    var want = p.pieInks(pie.role, look.bg).wedge
    var fill = look.bg
    for g in PieGround:
      if p.pieGroundColour(g) == look.bg:
        want = p.pieInks(pie.role, g).wedge
        fill = $g & " " & look.bg
        break
    if fill notin menuPies.fills: menuPies.fills.add fill
    result.expect("menu pie ink on its cell's ground at " & at, look.fg, want)
    let ratio = contrastRatio(look.fg, look.bg)
    if ratio < PieInkFloor:
      result.add at & "'s pie ink " & look.fg & " is " & formatFloat(ratio, ffDecimal, 2) &
                 ":1 on its cell's ground " & look.bg & ", under the " & $PieInkFloor & ":1 floor"
  if item.attr("active") == "true": inc menuPies.active

type LinePieCount = object
  ## The session lines that drew their one pie (under an initiative, alone
  ## and in the control center; in a popup), the popup headers compared,
  ## and the fills measured under them: the suite's floor.
  panel, popup, headers: int
  fills: seq[string]

var linePies: LinePieCount

proc cellPieProblems(m: AhTuiMount; e: AhNode; pie: ProgressPie; at: string): seq[string] =
  ## `e`'s one pie against `pie`, and its glyph against the ground the
  ## screen shows under it rather than the one the view meant: where that
  ## cell's background is one of the pie's grounds, the glyph's ink is that
  ## ground's ink for the role (`pieInks`); on any other ground (a popup's
  ## dropped one), the ink `pieInks` resolves for that colour; at the 3.3:1
  ## ink floor (`PieInkFloor`) or more either way.
  result.add pieProblems(m, e, pie, at)
  let pies = e.all("pie")
  if pies.len == 1 and pies[0].row < m.canvas.rows:
    let d = pies[0]
    let look = styleAt(m.canvas.grid, d.row, d.col)
    let p = ahPalette(m.mode)
    var want = p.pieInks(pie.role, look.bg).wedge
    var fill = look.bg
    for g in PieGround:
      if p.pieGroundColour(g) == look.bg:
        want = p.pieInks(pie.role, g).wedge
        fill = $g & " " & look.bg
        break
    if fill notin linePies.fills: linePies.fills.add fill
    result.expect("pie ink on its cell's ground at " & at, look.fg, want)
    let ratio = contrastRatio(look.fg, look.bg)
    if ratio < PieInkFloor:
      result.add at & "'s pie ink " & look.fg & " is " & formatFloat(ratio, ffDecimal, 2) &
                 ":1 on its cell's ground " & look.bg & ", under the " & $PieInkFloor & ":1 floor"

proc sessionLineProblems(m: AhTuiMount; line: AhNode; item: SessionItem;
                         at: string): seq[string] =
  ## One session line (CTF-P1d: under an initiative, or in its popup): one
  ## pie, the session's (`SessionItem.pie`), in the ink of its cell's
  ## ground; its title and status word still drawn (they change in a later
  ## step); never the old status mark.
  if line.all("mark").len > 0:
    result.add at & " still draws a status mark"
  result.expect("status word at " & at, line.values("status"), @[item.statusLabel])
  result.add cellPieProblems(m, line, item.pie, at)

proc checkSessionTabs(view: AhNode; vm: SessionTabStripVM; m: AhTuiMount): seq[string] =
  result.expect("state", view.attr("state"), stateName(vm.state.val))
  commonState(view, vm.state.val, vm.error.val, result)
  if vm.state.val != asReady: return
  let tabs = vm.tabs
  if tabs.len == 0:
    result.expect("empty notice", view.values("notice"), @["empty"])
    return
  var wanted: seq[string]
  var overflow: seq[int]
  if vm.mode.val == tsmMultiLine:
    for t in tabs: wanted.add t.id
  else:
    let layout = vm.singleLine
    for i in layout.visible: wanted.add tabs[i].id
    overflow = layout.overflow
  var ids, labels, attention, wantedLabels, wantedAttention: seq[string]
  var active = ""
  for e in view.all("tab"):
    ids.add e.attr("tab")
    labels.add e.first("label").attr("label")
    attention.add e.attr("attention")
    if e.attr("active") == "true": active = e.attr("tab")
  for id in wanted:
    for t in tabs:
      if t.id == id:
        wantedLabels.add tabLabelOf(t)
        wantedAttention.add $t.attention
  result.expect("tabs", ids, wanted)
  result.expect("tab labels", labels, wantedLabels)
  result.expect("tab attention", attention, wantedAttention)
  result.expect("active tab", active, vm.activeId.val)
  # Each drawn tab's pie, read from its session.
  for e in view.all("tab"):
    for t in tabs:
      if t.id == e.attr("tab"):
        result.add tabPieProblems(m, e, t.pie, "tab " & t.shortId)
  result.expect("+N chip", view.values("overflow"),
                if overflow.len > 0: @[$overflow.len] else: @[])
  var failed, waiting = false
  for i in overflow:
    failed = failed or tabs[i].attention == saFailed
    waiting = waiting or tabs[i].attention == saNeedsInput
  result.expect("+N chip's status", view.values("overflow-severity"),
                if overflow.len > 0: @[severityOf(failed, waiting)] else: @[])
  if overflow.len > 0:
    var attentions: seq[SessionAttention]
    for i in overflow: attentions.add tabs[i].attention
    result.add chipPieProblems(m, view, hiddenSessions(attentions), "the strip's +N")
  var menuItems: seq[string]
  let menu = view.first("menu")
  if menu != nil: menuItems = menu.values("menu-item")
  var wantedMenu: seq[string]
  if vm.overflowOpen.val:
    for i in overflow: wantedMenu.add tabs[i].id
  result.expect("overflow menu", menuItems, wantedMenu)
  # Each menu item's pie, read from its session.
  if menu != nil:
    for item in menu.all("menu-item"):
      for t in tabs:
        if t.id == item.attr("menu-item"):
          if item.all("pie").len == 1: inc menuPies.strip
          result.add menuPieProblems(m, item, t.pie, "menu item " & t.shortId)

var listPieFills: seq[string]
  ## Every session list pie compared, as `<site> <mode> <the fill under
  ## it>` (`row`, `rail` or `node`): the suite's floor is one of each site on
  ## each ground it is drawn on, in each mode.

var initiativePieFills: seq[string]
  ## The fills measured under the initiatives' own pies, `line <theme>
  ## <fill>`: the suite's floor, per mode and row ground.

proc listPieFill(m: AhTuiMount; e: AhNode; site: string) =
  ## Records the fill under `e`'s pie, as the screen shows it.
  let pies = e.all("pie")
  if pies.len != 1 or pies[0].row >= m.canvas.rows: return
  let fill = site & " " & themeOf(m.mode) & " " &
             styleAt(m.canvas.grid, pies[0].row, pies[0].col).bg
  if fill notin listPieFills: listPieFills.add fill

proc checkSessionList(view: AhNode; vm: SessionTabStripVM; m: AhTuiMount): seq[string] =
  result.expect("state", view.attr("state"), stateName(vm.state.val))
  result.expect("layout", view.attr("mode"), $vm.mode.val)
  let collapsed = vm.mode.val == tsmSidebar and vm.collapsed.val
  result.expect("collapsed", view.attr("collapsed"), $collapsed)
  commonState(view, vm.state.val, vm.error.val, result)
  if vm.state.val != asReady: return
  if vm.tabs.len == 0:
    result.expect("empty notice", view.values("notice"), @["empty"])
    return
  let headers = vm.grouped.val and not collapsed
  var groups, folded, rows: seq[string]
  var shownTabs: seq[SessionItem]
  var shownGroups: seq[SessionTabGroup]
  for g in vm.groups:
    if headers:
      groups.add g.planId
      folded.add $g.collapsed
      shownGroups.add g
    if not (g.collapsed and headers):
      for t in g.tabs:
        rows.add t.id
        shownTabs.add t
  var drawnFolded: seq[string]
  for e in view.all("folded"): drawnFolded.add e.attr("folded")
  result.expect("tree nodes", drawnFolded, folded)
  var namedGroups: seq[string]
  for g in groups:
    if g.len > 0: namedGroups.add g
  var drawnGroups: seq[string]
  for g in view.values("group"):
    if g.len > 0: drawnGroups.add g
  result.expect("initiative nodes", drawnGroups, namedGroups)
  # Every node's counts, none left out (the node of a group with no session
  # in a counted state draws none).
  var counts: seq[string]
  if headers:
    for g in vm.groups:
      if countsText(g.counts).len > 0: counts.add countsText(g.counts)
  result.expect("node counts", view.values("counts"), counts)
  result.expect("rows", view.values("row"), rows)
  if not collapsed:
    result.expect("summary", view.values("summary"), @[vm.summaryText])
    result.expect("source", view.values("source"),
                  if vm.sourceLabel.len > 0: @[vm.sourceLabel] else: @[])
  for e in view.all("row"):
    if e.attr("active") == "true":
      result.expect("active row", e.attr("row"), vm.activeId.val)
  # CTF-P1d: each row's pie, its session's, in the ink of the cell it is
  # drawn on (the list's ground, or the active row's); never the old mark; a
  # row off the rail keeps its status word.
  let drawnRows = view.all("row")
  for i in 0 ..< min(drawnRows.len, shownTabs.len):
    let tab = shownTabs[i]
    let at = "row " & tab.shortId
    var found: seq[string]
    if drawnRows[i].all("mark").len > 0: found.add at & " still draws a status mark"
    if not collapsed:
      found.expect("status word at " & at, drawnRows[i].values("status"), @[tab.statusLabel])
    found.add cellPieProblems(m, drawnRows[i], tab.pie, at)
    if found.len == 0: m.listPieFill(drawnRows[i], if collapsed: "rail" else: "row")
    result.add found
  # Each initiative's node: one pie, its group's, in the ink of its group
  # band; no `n/m` on its line; its milestones in its tooltip. The node of
  # no initiative draws none.
  let nodes = view.all("folded")
  for i in 0 ..< min(nodes.len, shownGroups.len):
    let g = shownGroups[i]
    let at = "node " & g.title
    var found: seq[string]
    if nodes[i].all("mark").len > 0: found.add at & " still draws a status mark"
    if nodes[i].all("progress").len > 0: found.add at & " still prints its progress"
    for t in nodes[i].values("title"):
      if saysShare(t): found.add at & "'s title says a share: " & t
    if g.planId.len == 0:
      if nodes[i].all("pie").len > 0: found.add at & " (no initiative) draws a pie"
      result.add found
      continue
    found.expect("tooltip at " & at, nodes[i].attr("tooltip"),
                 g.title & " \xC2\xB7 " & g.pie.label)
    if nodes[i].all("group-pie").len != 1:
      found.add at & " draws " & $nodes[i].all("group-pie").len & " node pies"
    found.add cellPieProblems(m, nodes[i], g.pie, at)
    if found.len == 0: m.listPieFill(nodes[i], "node")
    result.add found

proc checkInitiativeTabs(view: AhNode; vm: InitiativeTabStripVM; m: AhTuiMount): seq[string] =
  let tabs = vm.tabs
  let ready = vm.state.val == asReady
  result.expect("state", view.attr("state"),
                if ready and tabs.len == 0: "empty" else: stateName(vm.state.val))
  commonState(view, vm.state.val, vm.error.val, result)
  if not ready: return
  let layout = vm.singleLine
  var wanted: seq[string]
  for i in layout.visible:
    wanted.add(if tabs[i].kind == stkInitiative: initiativeKey(tabs[i].id)
               else: sessionKey(tabs[i].id))
  result.expect("tabs", view.values("tab"), wanted)
  var active = ""
  for e in view.all("tab"):
    if e.attr("active") == "true": active = e.attr("tab")
  result.expect("active tab", active, vm.activeTab.val)
  # Each drawn tab's pie, read from its initiative or session.
  for e in view.all("tab"):
    for t in tabs:
      let key = if t.kind == stkInitiative: initiativeKey(t.id) else: sessionKey(t.id)
      if key == e.attr("tab"):
        result.add tabPieProblems(m, e, t.pie, "bar tab " & t.title)
  result.expect("+N chip", view.values("overflow"),
                if layout.overflow.len > 0: @[$layout.overflow.len] else: @[])
  var barFailed, barWaiting = false
  for i in layout.overflow:
    let t = tabs[i]
    if t.kind == stkInitiative:
      barFailed = barFailed or t.state == isBlocked
      barWaiting = barWaiting or t.state == isNeedsInput
    else:
      barFailed = barFailed or t.session.attention == saFailed
      barWaiting = barWaiting or t.session.attention == saNeedsInput
  result.expect("+N chip's status", view.values("overflow-severity"),
                if layout.overflow.len > 0: @[severityOf(barFailed, barWaiting)] else: @[])
  if layout.overflow.len > 0:
    result.add chipPieProblems(m, view, hiddenBarTabs(tabs, layout.overflow), "the bar's +N")
  # The `+N` menu: the hidden tabs, each with its pie, read from its
  # initiative or session, and its `n/m` only in its tooltip.
  var barMenu, wantedBarMenu: seq[string]
  if vm.overflowOpen.val:
    for i in layout.overflow:
      wantedBarMenu.add(if tabs[i].kind == stkInitiative: initiativeKey(tabs[i].id)
                        else: sessionKey(tabs[i].id))
  for menu in view.all("menu"):
    if menu.attr("menu") != "overflow": continue
    for item in menu.all("menu-item"):
      barMenu.add item.attr("menu-item")
      for t in tabs:
        let key = if t.kind == stkInitiative: initiativeKey(t.id) else: sessionKey(t.id)
        if key == item.attr("menu-item"):
          if item.all("pie").len == 1: inc menuPies.bar
          result.add menuPieProblems(m, item, t.pie, "bar menu item " & t.title)
          result.expect("bar menu item's tooltip at " & t.title, item.attr("tooltip"),
                        t.tooltip)
  result.expect("+N menu", barMenu, wantedBarMenu)
  var wantedNumbers, wantedHidden, wantedHiddenStatus: seq[string]
  for t in tabs:
    if t.active and t.kind == stkInitiative:
      let buttons = vm.recordingButtonsOf(t.id)
      for b in buttons.buttons: wantedNumbers.add $b.number
      if buttons.hidden > 0:
        wantedHidden.add $buttons.hidden
        # The hidden recordings are those after the shown ones' numbers.
        var shown: seq[int]
        for b in buttons.buttons: shown.add b.number
        var failed, missing = false
        for e in vm.recordingButtonsOf(t.id, maxShown = high(int)).buttons:
          if e.number notin shown:
            failed = failed or e.state == rsFailed
            missing = missing or e.state == rsMissing
        wantedHiddenStatus.add severityOf(failed, missing)
  result.expect("recording buttons", view.values("recording"), wantedNumbers)
  result.expect("recordings behind +N", view.values("recordings-hidden"), wantedHidden)
  result.expect("recordings' +N status", view.values("recordings-hidden-severity"),
                wantedHiddenStatus)
  let popupId = vm.popupId.val
  result.expect("popup", view.values("popup"), if popupId.len > 0: @[popupId] else: @[])
  if popupId.len > 0:
    let popup = vm.popupOf(popupId)
    let drawn = view.first("popup")
    if drawn != nil:
      result.expect("popup title", drawn.first("title").attr("title"), popup.title)
      result.expect("popup headline", drawn.values("headline"), @[popup.headline])
      var sessions: seq[string]
      for s in popup.sessions: sessions.add s.id
      result.expect("popup sessions", drawn.values("session"), sessions)
      # Its header's pie is the pie of the tab it hangs from (the popup
      # carries none of its own); its lines', their sessions'; each in the
      # ink of the dropped ground under it.
      # Its only marks are its milestone legend's (the header's is its pie).
      var legendMarks = 0
      for legend in drawn.all("ms-legend"): legendMarks += legend.all("mark").len
      if drawn.all("mark").len > legendMarks:
        result.add "the popup still draws a status mark outside its milestone legend"
      var tabPie: seq[ProgressPie]
      for t in tabs:
        if t.kind == stkInitiative and t.id == popupId: tabPie.add t.pie
      let heads = drawn.all("popup-pie")
      if tabPie.len != 1 or heads.len != 1:
        result.add "the popup's header draws " & $heads.len & " pies for " & $tabPie.len &
                   " initiative tabs " & popupId
      else:
        let found = cellPieProblems(m, heads[0], tabPie[0], "the popup's header")
        if found.len == 0: inc linePies.headers
        result.add found
      for line in drawn.all("session"):
        for s in popup.sessions:
          if s.id == line.attr("session"):
            let found = sessionLineProblems(m, line, s, "popup line " & s.shortId)
            if found.len == 0 and line.all("pie").len == 1: inc linePies.popup
            result.add found
  result.expect("elsewhere badge", view.values("elsewhere"),
                if vm.elsewhereCount > 0: @[$vm.elsewhereCount] else: @[])
  var elsewhereMenu: seq[string]
  for menu in view.all("menu"):
    if menu.attr("menu") == "elsewhere":
      elsewhereMenu = menu.values("menu-item")
      # Each item's pie, read from its session.
      for item in menu.all("menu-item"):
        for e in vm.elsewhere:
          if e.item.id == item.attr("menu-item"):
            if item.all("pie").len == 1: inc menuPies.elsewhere
            result.add menuPieProblems(m, item, e.item.pie, "elsewhere item " & e.item.shortId)
  var wantedElsewhere: seq[string]
  if vm.elsewhereOpen.val:
    for e in vm.elsewhere: wantedElsewhere.add e.item.id
  result.expect("elsewhere menu", elsewhereMenu, wantedElsewhere)
  let position = if vm.inboxPosition.len == 0: "inbox empty" else: vm.inboxPosition
  result.expect("inbox", view.values("inbox"), @[position])
  result.expect("auto-switch", view.values("auto-switch"), @[$vm.autoSwitch.val])

proc checkInitiatives(view: AhNode; vm: InitiativesVM; m: AhTuiMount): seq[string] =
  result.expect("state", view.attr("state"), stateName(vm.state.val))
  commonState(view, vm.state.val, vm.error.val, result)
  if vm.state.val != asReady: return
  let rows = vm.rows
  if rows.len == 0:
    result.expect("empty notice", view.values("notice"), @["empty"])
    return
  var ids, selected, folded: seq[string]
  for row in rows:
    ids.add row.id
    selected.add $row.selected
    folded.add $row.folded
  result.expect("initiatives", view.values("initiative"), ids)
  result.expect("selection", view.values("selected"), selected)
  result.expect("folded", view.values("folded"), folded)
  result.expect("summary", view.values("summary"), @[vm.summaryText])
  result.expect("source", view.values("source"),
                if vm.sourceLabel.len > 0: @[vm.sourceLabel] else: @[])
  for row in rows:
    for e in view.all("initiative"):
      if e.attr("initiative") == row.id:
        var wantedSessions: seq[string]
        if not row.folded:
          let shown = if row.expanded: row.sessions.len else: min(row.sessions.len, 4)
          for i in 0 ..< shown: wantedSessions.add row.sessions[i].id
        result.expect("sessions of " & row.id, e.values("session"), wantedSessions)
        # The initiative's own line: one pie, its row's (`InitiativeRow.pie`),
        # in the ink of its cell's ground; no `n/m · p%` and no state mark on
        # it (its marks are its legend's, on the line below); its milestones
        # in the row's tooltip.
        block:
          let at = "initiative " & row.id
          var found: seq[string]
          if e.all("progress").len > 0: found.add at & " still prints its progress"
          for t in e.values("title"):
            if saysShare(t): found.add at & "'s title says a share: " & t
          for mk in e.all("mark"):
            if mk.row == e.row: found.add at & " still draws a status mark on its line"
          found.expect("tooltip at " & at, e.attr("tooltip"), initiativeTooltip(row))
          if row.pie.known and ($row.pie.done & " of " & $row.pie.total) notin e.attr("tooltip"):
            found.add at & "'s tooltip does not say its milestones"
          let own = e.all("initiative-pie")
          if own.len != 1:
            found.add at & " draws " & $own.len & " initiative pies, not one"
          else:
            if own[0].row != e.row: found.add at & "'s pie is not on its line"
            found.add cellPieProblems(m, own[0], row.pie, at)
            if found.len == 0 and own[0].row < m.canvas.rows:
              let fill = "line " & themeOf(m.mode) & " " &
                         styleAt(m.canvas.grid, own[0].row, own[0].col).bg
              if fill notin initiativePieFills: initiativePieFills.add fill
          result.add found
        # Each session line's pie, in the ink of the cell it is drawn on (the
        # row's ground: the panel, the band or the selected row).
        for line in e.all("session"):
          for s in row.sessions:
            if s.id == line.attr("session"):
              let found = sessionLineProblems(m, line, s, "line " & s.shortId & " of " & row.id)
              if found.len == 0 and line.all("pie").len == 1: inc linePies.panel
              result.add found

proc checkProgress(view: AhNode; vm: InitiativeProgressVM): seq[string] =
  let found = vm.state.val == asReady and vm.found
  result.expect("state", view.attr("state"),
                if vm.state.val == asReady and not vm.found: "empty"
                else: stateName(vm.state.val))
  commonState(view, vm.state.val, vm.error.val, result)
  if not found: return
  var groups, milestones, current: seq[string]
  for g in vm.groups:
    groups.add g.name
    for m in g.milestones:
      milestones.add m.id
      current.add $m.current
  result.expect("status groups", view.values("group"), groups)
  result.expect("milestones", view.values("milestone"), milestones)
  var drawnCurrent: seq[string]
  for e in view.all("milestone"): drawnCurrent.add e.attr("current")
  result.expect("current milestone", drawnCurrent, current)
  result.expect("headline", view.values("summary"), @[vm.headline])
  result.expect("initiative title", view.values("source"), @[vm.current.title])
  let summary = vm.current.executiveSummary
  result.expect("executive summary", view.values("executive-summary"),
                @[if summary.len > 0: summary else: "The plan states no executive summary."])

proc checkFleet(view: AhNode; vm: FleetSnapshotVM; m: AhTuiMount): seq[string] =
  result.expect("state", view.attr("state"), stateName(vm.state.val))
  commonState(view, vm.state.val, vm.error.val, result)
  if vm.state.val != asReady: return
  let counts = vm.counts
  var filters, filterCounts: seq[string]
  for f in FleetFilter:
    filters.add $f
    filterCounts.add $counts.filterCount(f)
  result.expect("source", view.values("source"),
                if vm.sourceLabel.len > 0: @[vm.sourceLabel] else: @[])
  result.expect("filters", view.values("filter"), filters)
  result.expect("filter counts", view.values("filter-count"), filterCounts)
  for e in view.all("filter"):
    if e.attr("active") == "true":
      result.expect("active filter", e.attr("filter"), $vm.filter.val)
  let rows = vm.rows
  if rows.len == 0:
    result.expect("empty notice", view.values("notice"), @["empty"])
    return
  var ids, selected, expanded: seq[string]
  for row in rows:
    ids.add row.id
    selected.add $row.selected
    expanded.add $row.expanded
  result.expect("rows", view.values("row"), ids)
  result.expect("selection", view.values("selected"), selected)
  result.expect("unfolded", view.values("expanded"), expanded)
  for row in rows:
    for e in view.all("row"):
      if e.attr("row") == row.id:
        let shown = if row.expanded: row.activity.len else: min(1, row.activity.len)
        result.expect("activity of " & row.shortId, e.values("activity"),
                      row.activity[0 ..< shown])
        result.expect("title of " & row.shortId, e.first("title").attr("title"), row.title)
        # The fleet's rows: the row's pie, on the selected-row ground when
        # selected; its status word stays and says no count or share.
        result.add pieProblems(m, e, row.pie, "row " & row.shortId,
                               onGround = if row.selected: ahPalette(m.mode).activeRow
                                          else: "")
        let status = e.first("status")
        if not status.isNil and saysShare(status.attr("status")):
          result.add "the status of " & row.shortId & " says a share: " & status.attr("status")

proc checkComposer(view: AhNode; vm: OmniboxComposerVM): seq[string] =
  ## The composer's drawing against its viewmodel (CTF-P2c): the phase and
  ## the route, the field, the header, the chips and their states, the
  ## destinations in their fixed order with the marked row, each state word,
  ## label and reason, the actions each offers, `Recent`, the form, and the
  ## send line.
  result.expect("phase", view.attr("phase"), $vm.phase)
  result.expect("route", view.attr("route"), $vm.route)
  result.expect("field", view.values("field"), @[ComposerPrefix & vm.fieldText])
  result.expect("header", view.values("header"), @[vm.headerText])
  if vm.isEmptyField:
    var recent: seq[string]
    for rec in vm.recent: recent.add rec.text
    result.expect("recent", view.values("recent-text"), recent)
    result.expect("destinations", view.values("dest").len, 0)
    # Nothing typed: no send line (the web draws none).
    result.expect("send", view.values("send").len, 0)
    return
  # A body that holds more than the sheet shows is scrolled (the web's
  # scrollport): the sections it scrolled past are not drawn, and the sheet
  # says how many it hid. Only then may a section be missing; what is
  # drawn is compared.
  let sheet = view.first("sheet")
  let scrolled = not sheet.isNil and
                 (sheet.attr("hidden-above") != "0" or sheet.attr("hidden-below") != "0")
  let drawnDests = view.values("dest")
  template section(what: string; drawn, wanted: untyped) =
    if not (scrolled and drawn.len == 0): result.expect(what, drawn, wanted)
  var chips, states: seq[string]
  for ch in vm.chips:
    chips.add ch.item.id
    states.add chipState(ch)
  section("chips", view.values("chip"), chips)
  section("chip states", view.values("chip-state"), states)
  let cites = vm.citesShown
  section("cites", view.values("cites"), if cites.len > 0: @[cites] else: @[])
  var dests, marked, words, labels: seq[string]
  for row in vm.rows:
    dests.add $row.target
    marked.add $vm.rowMarked(row)
    words.add stateWord(row)
    labels.add vm.rowLabel(row)
  # Scrolled, a row may be missing; the ones drawn keep their order.
  if scrolled:
    var kept, keptMarked: seq[string]
    for i, d in dests:
      if d in drawnDests:
        kept.add d
        keptMarked.add marked[i]
    dests = kept
    marked = keptMarked
  result.expect("destinations", view.values("dest"), dests)
  result.expect("marked rows", view.values("marked"), marked)
  for i, row in vm.rows:
    for e in view.all("dest"):
      if e.attr("dest") != $row.target: continue
      result.expect("label of " & $row.target, e.values("label"), @[labels[i]])
      result.expect("state of " & $row.target, e.values("state"),
                    if words[i].len > 0: @[words[i]] else: @[])
      let reason = vm.rowReason(row)
      result.expect("reason of " & $row.target, e.values("detail"),
                    if reason.len > 0: @[reason] else: @[])
      var actions: seq[string]
      if row.canStop: actions.add "stop"
      if row.canSendAgain: actions.add "send-again"
      if row.delivered and row.delivery == dsFailed: actions.add "retry"
      var drawn: seq[string]
      for a in e.all("action"): drawn.add a.attr("action")
      result.expect("actions of " & $row.target, drawn, actions)
  section("form", view.values("form"), if vm.showsForm: @[$vm.intent] else: @[])
  if vm.showsSendLine and not vm.isEmptyField:
    result.expect("send", view.values("send"), @[vm.sendLabel])
    result.expect("send enabled", view.values("send-enabled"),
                  @[$(vm.canSend and vm.phase != cpSending)])
  else:
    result.expect("send", view.values("send").len, 0)

proc checkResults(view: AhNode; vm: ResultCommandsVM): seq[string] =
  ## The result commands' drawing against their viewmodel (CTF-P2c step 2):
  ## the query's kind, the field, the header, the line in place of the
  ## rows, every group in order with its state word, its rows in order with
  ## the one selected, and `+N more`. A body that holds more than the
  ## screen leaves it ends early (the sheet says how many lines it hid): the
  ## groups and rows drawn are then a prefix of the viewmodel's.
  result.expect("kind", view.attr("kind"), $vm.kind)
  result.expect("field", view.values("field"), @[vm.input])
  result.expect("header", view.values("header"), @[vm.headerText])
  let n = vm.notice
  result.expect("notice", view.values("notice-line"), if n.text.len > 0: @[n.text] else: @[])
  result.expect("back", view.values("back").len, if vm.alone.val.len > 0: 1 else: 0)
  let sheet = view.first("sheet")
  let scrolled = not sheet.isNil and sheet.attr("hidden-below") != "0"
  var groups, states, rows, selected, more: seq[string]
  for g in vm.groups:
    groups.add g.group.id
    states.add stateWord(g.group)
    for i, r in g.rows:
      rows.add r.title
      selected.add $vm.isSelected(g, i)
    let m = moreLabel(g)
    if m.len > 0: more.add m
  template prefix(what: string; drawn, wanted: seq[string]) =
    if scrolled and drawn.len <= wanted.len: result.expect(what, drawn, wanted[0 ..< drawn.len])
    else: result.expect(what, drawn, wanted)
  prefix("groups", view.values("group"), groups)
  prefix("group states", view.values("state"), states)
  prefix("rows", view.values("row"), rows)
  prefix("selected rows", view.values("selected"), selected)
  prefix("more", view.values("more"), more)
  if not scrolled:
    result.expect("more below", view.values("more-below").len, 0)

const TimelineFacts = ["line-kind", "level", "indent", "text", "role", "item-kind", "state",
                       "expanded", "focused", "count", "failed", "running", "path", "copy"]
  ## The facts a drawn timeline line carries (`lineFacts`), each compared
  ## with the viewmodel's line of the same id.

proc factsOf(line: TimelineLine): seq[(string, string)] =
  ## The viewmodel's line as the facts it should be drawn with, written out
  ## here rather than through `lineFacts`, so the check does not share the
  ## views' function.
  result = @[("line-kind", $line.kind), ("level", $line.level), ("indent", $line.indent),
             ("text", line.text), ("role", line.textRole)]
  if line.itemKind.len > 0: result.add ("item-kind", line.itemKind)
  if line.state != tisNone: result.add ("state", $line.state)
  if line.expandable: result.add ("expanded", $line.expanded)
  if line.focused: result.add ("focused", "true")
  if line.kind == tlkGroup:
    result.add ("count", $line.count)
    result.add ("failed", $line.failed)
    result.add ("running", $line.running)
  if line.path.len > 0: result.add ("path", line.path)
  if line.copyText.len > 0: result.add ("copy", line.copyText)

proc checkTimeline(view: AhNode; vm: SessionTimelineVM;
                   tail: SuggestedActionsVM = nil): seq[string] =
  ## The timeline's drawn lines against the viewmodel's: a run of its lines
  ## with no gap (the window the view shows), each with the viewmodel's
  ## facts; the chrome (status, badge, filter, the unseen chip, the running
  ## strip) as the viewmodel says. A group holding a running command names
  ## it in its cells (`drawnTextProblems` holds the text to them; here, the
  ## running mark `●` must be drawn in the line).
  result.expect("load state", view.attr("state"),
                (case vm.state.val
                 of asIdle, asLoading: "loading"
                 of asError: "error"
                 of asReady: "ready"))
  result.expect("status", view.attr("session-status"), vm.statusLabel)
  result.expect("connection", view.attr("connection"), vm.connection.val)
  case vm.state.val
  of asIdle, asLoading:
    result.expect("loading notice", view.values("notice"), @["loading"])
    return
  of asError:
    if vm.unresolvable.val.len > 0:
      result.expect("cannot-be-loaded notice", view.values("notice"), @["unresolvable"])
    else:
      commonState(view, vm.state.val, vm.error.val, result)
    return
  of asReady: discard
  if vm.isEmpty:
    result.expect("empty notice", view.values("notice"), @["empty"])
    return
  # A suggested-actions block's record lines follow the timeline's own.
  let lines = timelineLinesWith(vm.lines, tail)
  let drawn = view.all("line")
  if drawn.len == 0:
    result.add "no line is drawn of the " & $lines.len & " the viewmodel has"
    return
  var start = -1
  for i, line in lines:
    if line.id == drawn[0].attr("line"): start = i
  if start < 0:
    result.add "the first drawn line " & drawn[0].attr("line") & " is not the viewmodel's"
    return
  for k, e in drawn:
    if start + k >= lines.len:
      result.add "a line drawn past the viewmodel's last: " & e.attr("line")
      break
    let line = lines[start + k]
    if e.attr("line") != line.id:
      result.add "drawn line " & $k & " is " & e.attr("line") & ", the viewmodel's is " & line.id
      continue
    let wanted = factsOf(line)
    for fact in TimelineFacts:
      var want = ""
      for (k2, v) in wanted:
        if k2 == fact: want = v
      if e.attr(fact) != want:
        result.add line.id & "'s " & fact & ": drawn '" & e.attr(fact) &
                   "', the viewmodel says '" & want & "'"
  let ids = drawn.mapIt(it.attr("line"))
  let runningId = runningLineId(lines, vm.runningLine)
  let strip = runningStripText(vm)
  let wantStrip = if strip.len > 0 and runningId notin ids: @[strip] else: @[]
  result.expect("running strip", view.values("running-strip"), wantStrip)
  result.expect("unseen chip", view.values("unseen"),
                if showsUnseenChip(vm): @[$vm.unseen.val] else: @[])

proc checkSuggestion(view: AhNode; vm: SuggestedActionsVM): seq[string] =
  ## The suggested-actions block against its viewmodel (CTF-P2c step 3):
  ## drawn while the suggestion waits, with its phase, its label, its rows in
  ## order (checked and disabled as the viewmodel says), and both buttons;
  ## none once decided.
  let blocks = view.all("suggestion-phase")
  if not vm.shown:
    result.expect("block", blocks.len, 0)
    return
  if blocks.len != 1:
    result.add "the block is drawn " & $blocks.len & " times"
    return
  let b = blocks[0]
  result.expect("phase", b.attr("suggestion-phase"), $vm.phase)
  result.expect("approve label", b.attr("approve-label"), vm.approveLabel)
  result.expect("rows", b.values("suggested-action"), vm.rows.mapIt(it.id))
  result.expect("checked", b.values("action-checked"), vm.rows.mapIt($it.checked))
  result.expect("disabled", b.values("action-disabled"), vm.rows.mapIt($it.disabled))
  result.expect("buttons", b.values("suggested-button"), @["approve", "dismiss"])

proc checkControlCenter(view: AhNode; panels: seq[AhNode]; vm: ControlCenterVM;
                        m: AhTuiMount): seq[string] =
  ## The control center against its viewmodel (CTF-P2c step 4): its state,
  ## mode and the initiative a launch is for; the Initiatives panel it draws
  ## (the panel's own comparison, `checkInitiatives`, over the control
  ## center's `InitiativesVM`), or `No initiatives yet.` with an empty fleet;
  ## the waiting sessions in inbox order; the recent launches; the notice.
  result.expect("state", view.attr("cc-state"), $vm.state)
  result.expect("mode", view.attr("cc-mode"), $vm.mode)
  result.expect("launch for", view.attr("cc-launch-for"), vm.launchForTitle)
  result.expect("notice", view.attr("cc-notice"), vm.launchNotice.line)
  result.expect("recent", view.values("recent-launch"), vm.recent.mapIt(it.text))
  if vm.isEmptyFleet:
    result.expect("empty line", view.values("cc-empty-line"), @[NoInitiativesWords])
    result.expect("panel", panels.len, 0)
  else:
    if panels.len != 1:
      result.add "the Initiatives panel is drawn " & $panels.len & " times"
    else:
      result.add checkInitiatives(panels[0], vm.initiatives, m)
  if vm.state != asReady:
    result.expect("waiting", view.values("waiting-session").len, 0)
    return
  result.expect("waiting", view.values("waiting-session"), vm.waiting.mapIt(it.item.id))
  result.expect("waiting words", view.values("waiting-words"), vm.waiting.mapIt(it.words))

proc checkGazeMark(view: AhNode; vm: GazeStatusVM): seq[string] =
  ## The status line's gaze mark against its viewmodel (CTF-P2c step 4):
  ## none when off; while tracking or paused, one mark with the state's words
  ## and the tooltip naming the pause key.
  result.expect("gaze", view.attr("gaze"), $vm.state.val)
  let marks = view.all("gaze-mark")
  if not vm.shown:
    result.expect("mark", marks.len, 0)
    return
  if marks.len != 1:
    result.add "the mark is drawn " & $marks.len & " times"
    return
  result.expect("mark state", marks[0].attr("gaze-mark"), $vm.state.val)
  result.expect("mark words", marks[0].attr("accessible-name"), vm.text)
  result.expect("tooltip", marks[0].attr("tooltip"), vm.tooltip)

proc checkPieStory(m: AhTuiMount): seq[string] =
  ## The progress pie's story against its data (`agent_harbor_pie_stories`):
  ## a band per ground in order, a row per role, a pie per column, each with
  ## its role, share and words; its cell holds the pie's glyph
  ## (`pieGlyph`, by quarters) in the wedge's ink for its ground
  ## (`pieInks`), which holds 3:1 against the cell's own ground, measured
  ## here with this suite's contrast measure rather than the palette's.
  let view = m.view
  let p = ahPalette(m.mode)
  let bands = pieStoryBands(m.fixture, m.mode)
  let drawn = view.all("pie-ground").filterIt(it.attr("pie").len == 0)
  # A short screen holds fewer bands; those it holds come in order.
  var wantedBands: seq[string]
  for i, band in bands:
    if i < drawn.len: wantedBands.add $band.ground
  result.expect("pie bands", drawn.mapIt(it.attr("pie-ground")), wantedBands)
  for i, b in drawn:
    let band = bands[i]
    let rows = b.all("pie-row")
    result.expect("rows of " & $band.ground, rows.mapIt(it.attr("pie-row")),
                  band.rows.mapIt($it.role))
    for j, row in band.rows:
      if j >= rows.len: break
      let pies = rows[j].all("pie")
      result.expect("pies of " & $band.ground & "/" & $row.role, pies.len, row.pies.len)
      for k, pie in row.pies:
        if k >= pies.len: break
        let e = pies[k]
        let at = $band.ground & "/" & $row.role & "/" & PieStoryColumns[k]
        result.expect("role at " & at, e.attr("pie"), $pie.role)
        result.expect("share at " & at, e.attr("pie-fraction"),
                      if pie.known: pie.pieStopPercent else: "unknown")
        result.expect("words at " & at, e.attr("pie-label"), pie.label)
        result.expect("glyph at " & at, cellsText(m.canvas.grid, e.row, e.col, 1),
                      pie.pieGlyph)
        let ground = p.pieGroundColour(band.ground)
        let look = styleAt(m.canvas.grid, e.row, e.col)
        result.expect("ink at " & at, look.fg, p.pieInks(pie.role, ground).wedge)
        result.expect("ground at " & at, look.bg, ground)
        if contrastRatio(look.fg, ground) < 3.0:
          result.add "the pie at " & at & " is under 3:1 on its ground"
  # The glyph tiers: the running row in each tier, each pie the tier's glyph
  # for it, and the four kinds (none, some, all, not known) four glyphs, so
  # a part-done session never reads as done nor an unknown one as not
  # started, whatever the terminal's glyphs.
  let running = pieStoryRows()[1]
  for t in view.all("pie-tier"):
    let name = t.attr("pie-tier")
    var profile: GlyphProfile
    var found = false
    for (n, pr) in PieStoryTiers:
      if n == name: (profile, found) = (pr, true)
    if not found:
      result.add "the story draws an unknown glyph tier " & name
      continue
    let pies = t.all("pie")
    result.expect("pies of tier " & name, pies.len, running.pies.len)
    var byKind: array[PieCellKind, seq[string]]
    for k, pie in running.pies:
      if k >= pies.len: break
      let g = cellsText(m.canvas.grid, pies[k].row, pies[k].col, 1)
      result.expect("glyph of tier " & name & " at " & PieStoryColumns[k], g,
                    pie.pieGlyph(profile))
      if g notin byKind[pie.pieCellKind]: byKind[pie.pieCellKind].add g
    for a in PieCellKind:
      for b in PieCellKind:
        if a < b:
          for g in byKind[a]:
            if g in byKind[b]:
              result.add "tier " & name & " draws " & $a & " and " & $b & " alike: " & g

proc checkProcessSwitcher(view: AhNode; vm: ProcessSwitcherVM): seq[string] =
  ## The multi-process recording's tab against its viewmodel (CTF-P2c step
  ## 5): one active tab with the recording's name, its facts, and the
  ## recording switcher's buttons for the processes at the tab's slots --
  ## their numbers, tooltips and rings -- and `+N`.
  let tabs = view.all("tab").filterIt(it.attr("active") == "true")
  if tabs.len != 1:
    result.add "the recording's tab is drawn " & $tabs.len & " times"
    return
  let t = tabs[0]
  result.expect("title", t.attr("tab"), vm.title)
  result.expect("processes", t.attr("processes"), $vm.entries.val.len)
  result.expect("active", t.attr("process-active"), $vm.activeNumber)
  result.expect("ringed", t.attr("process-ringed"), $vm.ringedNumber)
  var slots = 0
  try: slots = parseInt(t.attr("process-slots"))
  except ValueError: result.add "no process-slots fact"
  let b = vm.buttons(slots)
  let drawn = t.all("recording")
  result.expect("buttons", drawn.mapIt(it.attr("recording")), b.buttons.mapIt($it.number))
  result.expect("tooltips", drawn.mapIt(it.attr("tooltip")), b.buttons.mapIt(it.tooltip))
  result.expect("rings", drawn.mapIt(it.attr("recording-ringed") == "true"),
                b.buttons.mapIt(it.ringed))
  result.expect("hidden", t.all("recordings-hidden").mapIt(it.attr("recordings-hidden")),
                (if b.hidden > 0: @[$b.hidden] else: newSeq[string]()))
  # The chip carries the ring when it hides the ringed process (study D80).
  result.expect("hidden ring",
                t.all("recordings-hidden").mapIt(it.attr("recordings-hidden-ringed") == "true"),
                (if b.hidden > 0: @[b.hiddenRinged] else: newSeq[bool]()))
  # The status line's hint is the focused button's tooltip while the
  # switcher has the focus, and nothing without it: a terminal draws no
  # tooltip, so its status line shows the focused button's.
  let lines = view.all("status-line")
  result.expect("status lines", lines.len, 1)
  result.expect("hint", view.all("hint").mapIt(it.attr("hint")),
                (if vm.focusHint.len > 0: @[vm.focusHint] else: newSeq[string]()))

proc checkSessionsBar(m: AhTuiMount): seq[string] =
  ## A sessions bar frame against its story and viewmodel: the setting and
  ## the shared fit (`frameFitOf`, for the room the frame gives its line and
  ## a row) on the root; the bands in their order, each extra row beyond its
  ## bar; the tabs the line and each row draw, in order, with their labels,
  ## attention and the active one, exactly the fit's; the `+N` chip where
  ## the fit puts it, after the tabs, holding the rest; and under `panel`,
  ## no tab in either bar and the docked list against the same viewmodel.
  let view = m.view
  let story = m.sessionsBar
  let setting = story.setting
  let vm = m.sessions
  result.expect("fixture", view.attr("sb-fixture"), story.fixture)
  result.expect("placement", view.attr("sb-placement"), $setting.placement)
  result.expect("overflow", view.attr("sb-overflow"), $setting.overflow)
  var bands: seq[string]
  for b in view.all("sb-band"): bands.add b.attr("sb-band")
  if setting.placement == sbpPanel:
    result.expect("bands", bands, @["body", "top-bar", "status-line"])
    result.expect("bar lines", view.all("sb-line").len, 0)
    result.expect("tabs", m.canvas.root.all("tab").len, 0)
    result.expect("docked lists", view.all("sb-dock").len, 1)
    let lists = m.canvas.root.all("surface").filterIt(
      it.attr("surface") == "agent-harbor-session-list")
    if lists.len != 1:
      result.add "the docked list is drawn " & $lists.len & " times"
    else:
      result.add checkSessionList(lists[0], vm, m)
    return
  if vm.state.val != asReady:
    result.expect("mode", view.attr("sb-mode"), "none")
    return
  let span = lineSpan(setting, m.cols)
  let fit = frameFitOf(vm, setting.overflow, span.width,
                       m.cols - 2 * SessionsBarRowInsetCells, m.rows)
  let g = sessionsBarFrameGeometry(setting, fit.rows.len, m.cols, m.rows)
  result.expect("mode", view.attr("sb-mode"), $fit.mode)
  result.expect("rows", view.attr("sb-rows"), $fit.rows.len)
  result.expect("hidden", view.attr("sb-popup"), $fit.popup.len)
  result.expect("tab count", view.attr("sb-tabs"), $vm.tabs.len)
  if fit.rows.len > SessionsBarRowCapTerminal:
    result.add "the bar takes " & $fit.rows.len & " rows, over the terminal's " &
               $SessionsBarRowCapTerminal
  # The bands, in the order they are drawn, and the rows beyond their bar.
  var wantedBands = @["body", "top-bar", "status-line"]
  let rowsName = if setting.placement == sbpTop: "top-rows" else: "bottom-rows"
  if fit.rows.len > 0: wantedBands.add rowsName
  result.expect("bands", bands, wantedBands)
  var top, status, rowsBand: AhNode
  for b in view.all("sb-band"):
    case b.attr("sb-band")
    of "top-bar": top = b
    of "status-line": status = b
    of "top-rows", "bottom-rows": rowsBand = b
    else: discard
  if top.isNil or status.isNil: return
  result.expect("top bar row", top.row, g.topBar.row)
  result.expect("status line row", status.row, g.statusLine.row)
  if not rowsBand.isNil:
    if setting.placement == sbpTop:
      result.expect("top rows' start", rowsBand.row, 0)
      result.expect("top rows' end", rowsBand.row + rowsBand.height, top.row)
    else:
      result.expect("bottom rows' start", rowsBand.row, status.row + 1)
      result.expect("bottom rows' end", rowsBand.row + rowsBand.height, m.rows)
  # The line, in its bar.
  let lines = view.all("sb-line")
  if lines.len != 1:
    result.add "the bar's line is drawn " & $lines.len & " times"
    return
  let line = lines[0]
  result.expect("line row", line.row,
                if setting.placement == sbpTop: top.row else: status.row)
  result.expect("line start", line.col, g.line.col)
  # What each strip draws: its tabs, in order, with their words.
  let tabs = vm.tabs
  proc stripProblems(strip: AhNode; wanted: seq[int]; at: string): seq[string] =
    var indexes, labels, attention, wantedLabels, wantedAttention: seq[string]
    for e in strip.all("tab"):
      indexes.add e.attr("sb-index")
      labels.add e.first("label").attr("label")
      attention.add e.attr("attention")
    for i in wanted:
      wantedLabels.add tabLabelOf(tabs[i])
      wantedAttention.add $tabs[i].attention
    result.expect("tabs " & at, indexes, wanted.mapIt($it))
    result.expect("tab labels " & at, labels, wantedLabels)
    result.expect("tab attention " & at, attention, wantedAttention)
  result.add stripProblems(line, fit.inline, "on the line")
  var rowNodes: seq[AhNode]
  if not rowsBand.isNil: rowNodes = rowsBand.all("sb-row")
  result.expect("row count", rowNodes.len, fit.rows.len)
  for k, r in rowNodes:
    if k < fit.rows.len: result.add stripProblems(r, fit.rows[k], "on row " & $k)
  var active = ""
  for e in view.all("tab"):
    if e.attr("active") == "true": active = e.attr("tab")
  result.expect("active tab", active, vm.activeId.val)
  # The chip: on the line or the last row, after its tabs, holding the rest.
  var wantedChip: seq[string]
  if fit.chip: wantedChip.add $fit.popup.len
  result.expect("+N chip", view.values("overflow"), wantedChip)
  if fit.chip:
    let strip = if fit.chipRow < 0: line
                elif fit.chipRow < rowNodes.len: rowNodes[fit.chipRow]
                else: nil
    let chip = if strip.isNil: nil else: strip.first("overflow")
    if chip.isNil:
      result.add "the +N chip is not on " &
                 (if fit.chipRow < 0: "the line" else: "row " & $fit.chipRow)
    else:
      var tabsEnd = 0
      for t in strip.all("tab"): tabsEnd = max(tabsEnd, t.col + t.width)
      if chip.col < tabsEnd:
        result.add "the +N chip starts at " & $chip.col & ", inside the tabs ending at " &
                   $tabsEnd
      let stripEnd = if fit.chipRow < 0: line.col + line.width
                     else: m.cols - SessionsBarRowInsetCells
      if chip.col + chip.width > stripEnd:
        result.add "the +N chip ends at " & $(chip.col + chip.width) &
                   ", past its strip's end " & $stripEnd

proc checkStory(m: AhTuiMount): seq[string] =
  let view = m.view
  if view.isNil: return @["no node says which surface was drawn"]
  if view.attr("surface") != m.surface:
    return @["the view's root says surface '" & view.attr("surface") & "'"]
  case m.surface
  of "agent-harbor-session-tabs": checkSessionTabs(view, m.sessions, m)
  of "agent-harbor-session-list": checkSessionList(view, m.sessions, m)
  of "agent-harbor-initiative-tabs": checkInitiativeTabs(view, m.initiativeTabs, m)
  of "agent-harbor-initiatives": checkInitiatives(view, m.initiatives, m)
  of "agent-harbor-initiative-progress": checkProgress(view, m.progress)
  of "agent-harbor-fleet": checkFleet(view, m.fleet, m)
  of "agent-harbor-composer": checkComposer(view, m.composer)
  of "agent-harbor-results": checkResults(view, m.results)
  of "agent-harbor-suggested-actions":
    checkTimeline(view, m.timeline, m.suggestion) & checkSuggestion(view, m.suggestion)
  of "agent-harbor-control-center":
    # The Initiatives panel is drawn beside the control center's own nodes,
    # under the screen's root, inside its overview.
    checkControlCenter(view, m.canvas.root.all("surface").filterIt(
      it.attr("surface") == "agent-harbor-initiatives"), m.center, m)
  of "agent-harbor-status-gaze": checkGazeMark(view, m.gaze)
  of ProcessSwitcherSurface: checkProcessSwitcher(view, m.processes)
  of PieStorySurface: checkPieStory(m)
  of SessionsBarFrameSurface: checkSessionsBar(m)
  of "agent-harbor-session-activity":
    var problems = checkTimeline(view, m.timeline)
    if not m.cards.cards.isNil:
      # The comparison story's cards half: today's pane, drawn from the
      # cards' viewmodel over the same events.
      let feed = m.canvas.root.first("card-feed")
      if feed.isNil: problems.add "the cards half is not drawn"
      problems.add m.cards.againstCardsProblems(m.timeline, m.cards.timelineSource)
    problems
  of "agent-harbor-changes", "agent-harbor-inbox", "agent-harbor-inbox-item":
    # CTF-P3: the comparisons of `ctf_p3_tui_cover` (the viewmodel, the
    # texts against their cells, the Code tab's rows against the VCS pane's).
    checkChangesInbox(m)
  else: @["this suite has no comparison for surface " & m.surface]

# ---------------------------------------------------------------------------
# 2. Cell styles against the viewmodel and the palette
# ---------------------------------------------------------------------------

type CellLook = object
  ## What a cell shows: its glyph and colours as `#rrggbb` ("" for the
  ## terminal's default), and its underline's own colour ("" for none or
  ## the foreground's).
  rune, fg, bg, ul: string
  underline: bool

type LookOf = proc(row, col: int): CellLook {.closure.}

proc gridLook(m: AhTuiMount): LookOf =
  let g = m.canvas.grid
  result = proc(row, col: int): CellLook =
    let s = g.styleAt(row, col)
    CellLook(rune: g.runeAt(row, col), fg: s.fg, bg: s.bg,
             ul: (if s.underline: s.underlineColor else: ""), underline: s.underline)

proc hexOf(c: Color): string =
  case c.kind
  of ckRgb: "#" & toHex(int(c.r), 2).toLowerAscii & toHex(int(c.g), 2).toLowerAscii &
            toHex(int(c.b), 2).toLowerAscii
  of ckIndexed: "indexed:" & $int(c.idx)
  of ckDefault: ""

proc expectGround(problems: var seq[string]; look: LookOf; n: AhNode; rows: int;
                  what, wanted: string) =
  ## Every visible cell of `n` on `wanted`.
  if n.isNil: return
  for r in n.row ..< min(rows, n.row + max(1, n.height)):
    for c in n.col ..< n.col + n.width:
      let got = look(r, c).bg
      if got != wanted:
        problems.add what & " at (" & $r & "," & $c & ") is on " & got & ", not " & wanted
        return

proc expectInk(problems: var seq[string]; look: LookOf; n: AhNode; rows: int;
               what, wanted: string) =
  ## The ink of the node's first glyph (a wrapped, centred text's first line
  ## may start right of the node's left edge).
  if n.isNil or n.row >= rows: return
  var col = n.col
  while col < n.col + n.width - 1 and look(n.row, col).rune == " ": inc col
  let got = look(n.row, col).fg
  if got != wanted:
    problems.add what & " at (" & $n.row & "," & $col & ") is drawn in " & got &
                 ", not " & wanted

proc markInk(m: MarkStyle): string = m.colour

const
  TextMinContrast = 4.5
    ## A timeline line's words in the body, label, monospace and ended roles
    ## against the panel's ground (WCAG 2.2 SC 1.4.3,
    ## https://www.w3.org/TR/WCAG22/#contrast-minimum).
  StatusMinContrast = 3.0
    ## A status role's text (quiet, error, removed, warning, added, running):
    ## the design system's status colours, whose Light steps reach 3:1 and
    ## not 4.5:1 on the panel (WCAG 2.2 SC 1.4.11's floor for what tells a
    ## state apart, https://www.w3.org/TR/WCAG22/#non-text-contrast).

proc minContrastOf(role: string): float =
  if role in ["quiet", "error", "removed", "warning", "added", "running"]: StatusMinContrast
  else: TextMinContrast

const NoticeGroundMinContrast = 1.3
  ## The least contrast ratio between a tab bar's notice ground and the bar
  ## (WCAG 2 contrast ratio, https://www.w3.org/TR/WCAG21/#dfn-contrast-ratio):
  ## below it the notice reads as loose text, not as a tab.

const ControlGroundMinContrast = 1.3
  ## The least contrast ratio between a control's own ground (a panel's
  ## Retry, the selected fleet row's `+N` chip) and the ground it lies on:
  ## below it the control reads as text (the web outlines both).

proc relativeLuminance(hex: string): float =
  ## WCAG 2 relative luminance (https://www.w3.org/TR/WCAG21/#dfn-relative-luminance).
  var channel: array[3, float]
  for i in 0 .. 2:
    let v = float(parseHexInt(hex[1 + 2 * i .. 2 + 2 * i])) / 255.0
    channel[i] = if v <= 0.03928: v / 12.92 else: pow((v + 0.055) / 1.055, 2.4)
  0.2126 * channel[0] + 0.7152 * channel[1] + 0.0722 * channel[2]

proc contrastRatio(a, b: string): float =
  ## WCAG 2 contrast ratio (https://www.w3.org/TR/WCAG21/#dfn-contrast-ratio).
  let la = relativeLuminance(a)
  let lb = relativeLuminance(b)
  (max(la, lb) + 0.05) / (min(la, lb) + 0.05)

const DroppedGroundMinContrast = 1.3
  ## The least contrast ratio between the ground of a surface dropped from
  ## the caption bar -- the initiative popup, an overflow menu, the
  ## sessions-elsewhere menu -- and the ground it covers: the terminal draws
  ## no outline around it (the web and GPUI do), so below this step it has no
  ## visible edge.

proc droppedGroundProblems(m: AhTuiMount; look: LookOf; rows: int; p: AhPalette;
                           t: AhTone): seq[string] =
  ## Every dropped surface on one ground: the card, the web's dropdown
  ## surface, where the card is at least `DroppedGroundMinContrast` off what
  ## it covers (the window under the caption bar, or the panel the story
  ## draws there), else the first of the next surface roles
  ## (`surface/primary/secondary-hover`, `-tertiary-hover`) that is. A menu
  ## is held to it over every cell -- a stripe under some items is reported
  ## -- apart from an active item's row, which is on the active tab's fill;
  ## the popup over its first row (its milestone bar and marks lie below).
  let view = m.view
  let covered = if hasPanelUnderCaption(m.surface, m.fixture): t.body else: t.frame
  var wanted = ""
  for role in [t.menu, p.hover, tokenHexOf(dtColorsUiSurfacePrimaryTertiaryHover, m.mode)]:
    if contrastRatio(role, covered) >= DroppedGroundMinContrast:
      wanted = role
      break
  var dropped: seq[(string, AhNode)]
  for e in view.all("popup"):
    dropped.add ("the popup", AhNode(row: e.row, col: e.col, width: e.width, height: 1))
  for e in view.all("menu"): dropped.add ("the " & e.attr("menu") & " menu", e)
  for (what, e) in dropped:
    var activeRows: seq[int]
    for item in e.all("menu-item"):
      if item.attr("active") == "true":
        for r in item.row ..< item.row + max(1, item.height): activeRows.add r
    block cells:
      for r in e.row ..< min(rows, e.row + max(1, e.height)):
        if r in activeRows: continue
        for c in e.col ..< e.col + e.width:
          let got = look(r, c).bg
          if got == wanted and wanted != "": continue
          result.add what & " at (" & $r & "," & $c & ") is on " & got & ", " &
                     (if got == "": "no ground"
                      else: formatFloat(contrastRatio(got, covered), ffDecimal, 2) & ":1") &
                     " off what it covers (" & covered & "), not " &
                     (if wanted == "": "a surface role at least " &
                                       formatFloat(DroppedGroundMinContrast, ffDecimal, 2) &
                                       ":1 off it (none is)"
                      else: wanted & " (" &
                            formatFloat(contrastRatio(wanted, covered), ffDecimal, 2) & ":1)")
          break cells

proc fleetInkProblems(view: AhNode; look: LookOf; rows: int; p: AhPalette;
                      vm: FleetSnapshotVM): seq[string] =
  ## The fleet's inks the shared rules decide: an activity line red only on
  ## a row with no failure line (`activityLineIsError`), else the caption
  ## role, on the selected row as on any other; the selected row's title in
  ## the active row's title colour and its meta in its quiet role; the
  ## active filter's count in the body role even at 0, another 0 in the
  ## disabled role.
  for row in vm.rows:
    for e in view.all("row"):
      if e.attr("row") != row.id or e.row >= rows: continue
      let lines = e.all("activity")
      for i, a in lines:
        let wanted = if activityLineIsError(row, i): p.textError
                     else: p.rowDetail
        result.expectInk(look, a, rows, "activity line " & $i & " of " & row.shortId &
                         (if row.failureText.len > 0: " (under a failure line)" else: ""),
                         wanted)
      if row.selected:
        result.expectInk(look, e.first("title"), rows,
                         "the title of the selected row " & row.shortId, p.activeTabText)
        result.expectInk(look, e.first("meta"), rows,
                         "the meta of the selected row " & row.shortId, p.activeRowQuiet)
  for e in view.all("filter"):
    let active = e.attr("active") == "true"
    let count = e.first("count-of")
    if count.isNil: continue
    let n = parseInt(e.attr("filter-count"))
    result.expectInk(look, count, rows, "the count of filter " & e.attr("filter"),
                     if active: p.textBody elif n == 0: p.textDisabled else: p.textCaption)

proc styleProblems(m: AhTuiMount; look: LookOf): seq[string] =
  ## The grounds and inks the viewmodel's state decides, from the palette.
  let p = ahPalette(m.mode)
  let t = tone(p)
  let view = m.view
  if view.isNil: return
  let rows = m.rows
  # A recording switcher's `+N` is a button like the numbered ones (the
  # web's `.ah-rec-more`): on their ground, never on the tab's.
  for e in view.all("recordings-hidden"):
    result.expectGround(look, e, rows, "the recordings' +N", p.panel)
  # Every section head is on the head band.
  for h in view.all("head"):
    if h.attr("head") == "section header":
      result.expectGround(look, h, rows, "the section head", t.head)
  # A failure says what failed in the error role: a strip's one-line notice
  # all of it, readable on the notice's own ground (`statusTextInk`: Light's
  # error role is 3.34:1 on its card), a panel's error block its title,
  # readable on the ground under it by the same rule (Light's role is
  # 3.74:1 on the panel; terminal review round 3), its reason a caption.
  for n in view.all("notice"):
    if n.attr("notice") != "error": continue
    if n.height == 1:
      result.expectInk(look, n.first("error"), rows, "the error",
                       p.statusTextInk(prError, noticeGround(p)))
    else:
      let title = n.first("error-title")
      let under = if title.isNil or title.row >= rows: p.panel
                  else: look(title.row, title.col).bg
      result.expectInk(look, title, rows, "the error's title", p.statusTextInk(prError, under))
      result.expectInk(look, n.first("error"), rows, "the error's reason", p.textCaption)
  # A panel's Retry is a control on its own ground, a visible step off the
  # panel's (`ControlGroundMinContrast`), as the web's outlined button is.
  for n in view.all("notice"):
    if n.attr("notice") != "error" or n.height <= 1: continue
    let b = n.first("button")
    if b.isNil or b.row >= rows: continue
    let ground = look(b.row, b.col).bg
    let panel = look(b.row, b.col - 2).bg
    if ground != t.chip:
      result.add "Retry is on " & ground & ", not the controls' ground " & t.chip
    elif ground == "" or panel == "" or contrastRatio(ground, panel) < ControlGroundMinContrast:
      result.add "Retry is on " & ground & ", " &
                 formatFloat(contrastRatio(ground, panel), ffDecimal, 2) &
                 ":1 against the panel's " & panel & ", under " &
                 formatFloat(ControlGroundMinContrast, ffDecimal, 2) & ":1"
  # A tab bar's notice is tab-shaped: its ground a visible step off the
  # bar's (`NoticeGroundMinContrast`).
  for n in view.all("notice"):
    if n.height != 1 or n.row >= rows: continue
    let ground = look(n.row, n.col).bg
    let bar = t.frame
    if ground == "" or contrastRatio(ground, bar) < NoticeGroundMinContrast:
      result.add "the notice '" & n.attr("notice") & "' is on " & ground & ", " &
                 (if ground == "": "no ground"
                  else: formatFloat(contrastRatio(ground, bar), ffDecimal, 2) & ":1") &
                 " against the bar's " & bar & ", under " &
                 formatFloat(NoticeGroundMinContrast, ffDecimal, 2) & ":1"
  # The popup and every menu: a ground clear of what it covers.
  result.add droppedGroundProblems(m, look, rows, p, t)
  case m.surface
  of "agent-harbor-session-tabs":
    let vm = m.sessions
    for e in view.all("tab"):
      let active = e.attr("tab") == vm.activeId.val
      result.expectGround(look, e, rows, "tab " & e.attr("tab"),
                          if active: p.activeTab else: t.frame)
      result.expectInk(look, e.first("label"), rows, "the label of " & e.attr("tab"),
                       if active: p.activeTabText else: p.textCaption)
      for tab in vm.tabs:
        if tab.id == e.attr("tab"):
          # The tab's pie, as the terminal shows it: its role's ink on the
          # tab's ground.
          result.expectInk(look, e.first("pie"), rows, "the pie of " & tab.id,
                           p.pieInks(tab.pie.role, if active: p.activeTab else: t.frame).wedge)
      # The focused initiative's tabs: underlined in the action role
      # (`colors-ui-border-action`, the web's 2px line), the underline's own
      # colour, under the tab's inner cells.
      if e.attr("in-focus") == "true" and e.row < rows:
        for col in e.col + 1 ..< e.col + e.width - 1:
          let cell = look(e.row, col)
          if not cell.underline or cell.ul != p.borderAction:
            result.add "the focused tab " & e.attr("tab") & " at (" & $e.row & "," & $col &
                       ") is underlined " & (if cell.underline: "in '" & cell.ul & "'"
                                             else: "not at all") &
                       ", not in the action colour " & p.borderAction
            break
  of "agent-harbor-session-list":
    let vm = m.sessions
    for e in view.all("row"):
      if e.height == 0 or e.row >= rows: continue
      let active = e.attr("row") == vm.activeId.val
      result.expectGround(look, e, rows, "row " & e.attr("row"),
                          if active: p.activeRow else: t.body)
      # A row draws no status mark: its progress pie stands in its place,
      # and `checkSessionList` holds that pie to the ink of the cell under
      # it (`cellPieProblems`) and refuses a mark on the row.
  of "agent-harbor-initiative-tabs":
    let vm = m.initiativeTabs
    for e in view.all("tab"):
      let active = e.attr("tab") == vm.activeTab.val
      if active:
        # The tab's ground, outside its recording buttons.
        let label = e.first("label")
        result.expectGround(look, label, rows, "the active tab's title", p.activeTab)
      else:
        result.expectGround(look, e, rows, "tab " & e.attr("tab"), t.frame)
      # The tab's pie, as the terminal shows it: its role's ink on the
      # tab's ground.
      for tab in vm.tabs:
        let key = if tab.kind == stkInitiative: initiativeKey(tab.id) else: sessionKey(tab.id)
        if key == e.attr("tab"):
          result.expectInk(look, e.first("pie"), rows, "the pie of " & key,
                           p.pieInks(tab.pie.role, if active: p.activeTab else: t.frame).wedge)
    for e in view.all("recording"):
      if e.attr("recording-active") == "true":
        result.expectGround(look, e, rows, "the active recording",
                            if m.mode == dmDark: p.action else: p.borderAction)
    # Auto-switch on: its dot in the action border role in both modes
    # (`.ah-inbox-auto-on::before`), the mark two cells before the label.
    for e in view.all("auto-switch"):
      if e.attr("auto-switch") != "true" or e.row >= rows: continue
      var dot: AhNode
      for mk in view.all("mark"):
        if mk.row == e.row and mk.col == e.col - 2: dot = mk
      if dot.isNil:
        result.add "auto-switch is on and draws no dot"
      else:
        result.expectInk(look, dot, rows, "the auto-switch dot", p.borderAction)
    # Previous / Next: in the disabled role while nothing waits, as the
    # browser draws them; in the label role while something does.
    for e in view.all("step"):
      result.expectInk(look, e, rows, "the inbox step " & e.attr("button") &
                       " (" & e.attr("step") & ")",
                       if vm.inboxPosition.len == 0: p.textDisabled
                       else: p.textLabel)
  of "agent-harbor-initiatives":
    let vm = m.initiatives
    for i, row in vm.rows:
      for e in view.all("initiative"):
        if e.attr("initiative") != row.id or e.row >= rows: continue
        let wanted = if row.selected: p.activeRow
                     elif i mod 2 == 1: t.band else: t.body
        # The row's first cells after its left edge (the bar is drawn there).
        let probe = AhNode(row: e.row, col: e.col + 1, width: 1, height: 1)
        result.expectGround(look, probe, rows, "initiative " & row.id, wanted)
        # Its line draws no state mark: its pie stands in its place, and
        # `checkInitiatives` holds that pie to the ink of the cell under it
        # and refuses a mark on the line.
  of "agent-harbor-initiative-progress":
    let vm = m.progress
    if vm.state.val == asReady and vm.found:
      for g in vm.groups:
        for ml in g.milestones:
          for e in view.all("milestone"):
            if e.attr("milestone") != ml.id or e.row >= rows: continue
            result.expectInk(look, e.first("mark"), rows, "the mark of " & ml.id,
                             markInk(p.markOf(ml.statusClass)))
            if ml.current:
              let probe = AhNode(row: e.row, col: e.col, width: 1, height: 1)
              result.expectGround(look, probe, rows, "the current milestone",
                if m.mode == dmDark: p.activeTab
                elif m.cols * CellPx >= 960: p.hover else: p.menu)
  of "agent-harbor-fleet":
    let vm = m.fleet
    for e in view.all("filter"):
      if e.attr("filter") == $vm.filter.val:
        result.expectGround(look, e, rows, "the active filter", t.chosen)
    for i, row in vm.rows:
      for e in view.all("row"):
        if e.attr("row") != row.id or e.row >= rows: continue
        let probe = AhNode(row: e.row, col: e.col, width: 1, height: 1)
        result.expectGround(look, probe, rows, "fleet row " & row.shortId,
          if row.selected: p.activeRow elif i mod 2 == 1: t.band else: t.body)
        # The `+N` / `less` chip on its own ground; on the selected row a
        # visible step off the selection (`ControlGroundMinContrast`).
        let more = e.first("activity-more")
        if not more.isNil and more.row < rows:
          let wanted = if row.selected: t.chipOnSelected else: t.chip
          result.expectGround(look, more, rows, "the chip " & more.attr("activity-more") &
                              " of " & row.shortId, wanted)
          if row.selected:
            let chipBg = look(more.row, more.col).bg
            let rowBg = look(e.row, e.col).bg
            if chipBg.len == 0 or rowBg.len == 0 or
               contrastRatio(chipBg, rowBg) < ControlGroundMinContrast:
              result.add "the chip of the selected row " & row.shortId & " is on " & chipBg &
                         " against the row's " & rowBg & ", under " &
                         formatFloat(ControlGroundMinContrast, ffDecimal, 2) & ":1"
    result.add fleetInkProblems(view, look, rows, p, vm)
  of "agent-harbor-session-activity", "agent-harbor-suggested-actions":
    # Cardless: every cell of a drawn line on the panel's ground (only the
    # focus bar `▎` differs, and in its ink, not its ground); each line's
    # text in its role's ink (`timelineInk`), at least `TextMinContrast`
    # against that ground.
    for e in view.all("line"):
      if e.row >= rows: continue
      result.expectGround(look, e, rows, "the timeline line " & e.attr("line"), t.body)
      let role = e.attr("role")
      let col = e.col + 1 + parseInt(e.attr("indent")) * IndentCells + GlyphCells
      let probe = AhNode(row: e.row, col: col, width: max(1, e.col + e.width - col), height: 1)
      # The line's first glyph is in its main text's role's ink.
      result.expectInk(look, probe, rows, "the timeline line " & e.attr("line") & "'s text",
                       timelineInk(p, role))
      let ink = look(probe.row, probe.col).fg
      if ink.len > 0 and contrastRatio(ink, t.body) < minContrastOf(role):
        result.add "the timeline line " & e.attr("line") & " is drawn in " & ink & ", " &
                   formatFloat(contrastRatio(ink, t.body), ffDecimal, 2) & ":1 on " & t.body &
                   ", under " & $minContrastOf(role) & ":1"
      if e.attr("focused") == "true":
        let bar = look(e.row, e.col)
        if bar.rune != FocusBar or bar.fg != p.action:
          result.add "the focused line " & e.attr("line") & " has no " & FocusBar &
                     " in the action ink at its first cell"
  of "agent-harbor-changes", "agent-harbor-inbox", "agent-harbor-inbox-item":
    # CTF-P3 (`ctf_p3_tui_cover.changesInboxStyleProblems`): the state words'
    # role colours, the active tab's and the item on screen's grounds, the
    # inset bars, Previous / Next's ink, and the Code tab's rows in the VCS
    # pane's inks, read through the same look.
    result.add changesInboxStyleProblems(m, proc(row, col: int): P3Cell =
      let l = look(row, col)
      P3Cell(rune: l.rune, fg: l.fg, bg: l.bg))
  else: discard

# ---------------------------------------------------------------------------
# 3 and 4. A real terminal, and the committed snapshot
# ---------------------------------------------------------------------------

let section = agentHarborSection()
let root = dual_snap.repoRoot()
let snapshotRoot = root / "src" / "frontend" / "tui"
  ## `<root>/tests/snapshots/<name>`, TermAssert's layout.
let captureOut = getEnv("CTF_P1B_TUI_OUT")
let synthetic = AgentHarborFixtureSet == "synthetic"

proc screenProblems(sess: var TuiTestSession; m: AhTuiMount): seq[string] =
  ## Every cell the terminal shows against the in-process drawing.
  var shown = 0
  let look = m.gridLook()   # once: the closure holds a copy of the grid
  for r in 0 ..< m.rows:
    for c in 0 ..< m.cols:
      let cell = sess.cellAt(r, c)
      if cell.width == 0: continue
      let want = look(r, c)
      let rune = if cell.rune.int32 == 0: " " else: $cell.rune
      let fg = hexOf(cell.fg)
      let bg = hexOf(cell.bg)
      if rune != want.rune or fg != want.fg or bg != want.bg:
        if shown < 5:
          result.add "the terminal shows '" & rune & "' " & fg & " on " & bg & " at (" &
                     $r & "," & $c & "), the drawing '" & want.rune & "' " & want.fg &
                     " on " & want.bg
        inc shown
  if shown > 5: result.add "... and " & $(shown - 5) & " more cells"

proc terminalLook(sess: ptr TuiTestSession): LookOf =
  result = proc(row, col: int): CellLook =
    let cell = sess[].cellAt(row, col)
    CellLook(rune: if cell.rune.int32 == 0: " " else: $cell.rune,
             fg: hexOf(cell.fg), bg: hexOf(cell.bg),
             ul: (if cell.underline != usNone: hexOf(cell.underlineColor) else: ""),
             underline: cell.underline != usNone)

proc spawnStory(id: string; cols, rows: int; mode: DesignMode): TuiTestSession =
  result = newTuiTest(appBinaryPath(Stem),
                      @["--story=" & id, "--theme=" & themeOf(mode),
                        "--cols=" & $cols, "--rows=" & $rows])
    .width(cols).height(rows)
    .envSet("TERM", "xterm-256color")
    .envSet("COLORTERM", "truecolor")
    .envSet("LANG", "en_US.UTF-8")
    .spawn()
  waitForCompleteFrame(result, cols, rows)

proc renderOnTerminal(story: CodeTracerStory; sizeName: string; cols, rows: int;
                      mode: DesignMode): seq[string] =
  ## Steps 1 to 4 for one story, size and mode; the problems found.
  let id = storybookId(section, story)
  let m = try: mountStory(story, cols, rows, mode)
          except ValueError as e: return @["no terminal rendering: " & e.msg]
  defer: m.dispose()
  result = checkStory(m) & drawnTextProblems(m) & cutTextProblems(m) &
           separatorWrapProblems(m) & sessionHeaderProblems(m) & popupHeadingProblems(m) &
           menuGapProblems(m) & menuHangProblems(m) & cutEdgeProblems(m) &
           statusGapProblems(m) &
           cutGapProblems(m) &
           styleProblems(m, m.gridLook())
  var sess = spawnStory(id, cols, rows, mode)
  defer: sess.close()
  result.add screenProblems(sess, m)
  result.add styleProblems(m, terminalLook(addr sess))
  let capture = captureIdOf(id, sizeName, themeOf(mode))
  # An interim drawing (`TuiPendingViews`' interim entries) is not the
  # story's view, so its snapshot is neither compared nor recorded: the
  # step that draws the view takes it.
  if synthetic and not TuiPendingViews.isInterim(story):
    for d in styledSnapshotDiffs(sess.screen, snapshotDir("ctf-p1b" / capture, snapshotRoot)):
      result.add "snapshot " & capture & ": " & d
  if captureOut.len > 0:
    let p = ahPalette(mode)
    createDir(captureOut)
    writeFile(captureOut / (capture & ".svg"),
              renderColourSvg(sess.screen, defaultFg = p.textBody, defaultBg = p.ground))
    writeFile(captureOut / (capture & ".txt"), renderPlain(sess.screen))
  sess.send("q")

# The child embeds the fixture set this suite embedded, whatever chose it.
putEnv("AGENT_HARBOR_FIXTURES", AgentHarborFixtureRoot)
compileChildApp(Stem)

suite "CTF-P1b: the stories come from their one declaration":
  test "the Agent Harbor section is declared and holds the P2a stories":
    ck section.title == AgentHarborSectionTitle
    ck section.stories.len >= MinimumStories
    var ids: HashSet[string]
    for story in section.stories: ids.incl storybookId(section, story)
    ck ids.len == section.stories.len
    ck "codetracer-agent-harbor--initiative-tabs-popup" in ids
    var changesInbox = 0
    for story in section.stories:
      if story.surface in TuiChangesInboxSurfaces: inc changesInbox
    ck changesInbox >= MinimumChangesInboxStories

proc coverProblems(pendingViews: openArray[PendingView]; surface = ""):
    tuple[missing, failures, stale: seq[string]; rendered, wanted, pending: int] =
  ## Every story of the section on a terminal at its sizes and modes: the
  ## stories with no terminal rendering, the renderings that differ, and
  ## the pending stories (`pendingViews`) that pass. A pending story is
  ## rendered too; only its failures are not counted against the views,
  ## and its passing everywhere is a failure of its own. `surface`, when
  ## given, renders that surface's stories only.
  for story in section.stories:
    if surface.len > 0 and story.surface != surface: continue
    let id = storybookId(section, story)
    let pending = pendingViews.isPending(story)
    if not pending and not hasTuiRendering(story.surface):
      result.missing.add id & " (surface " & story.surface & ")"
    var passed = 0
    for (sizeName, cols, rows) in sizesOf(story.surface):
      for mode in Modes:
        let problems = renderOnTerminal(story, sizeName, cols, rows, mode)
        if problems.len == 0: inc passed
        elif not pending:
          result.failures.add id & " @ " & sizeName & "/" & themeOf(mode) & ": " &
                              problems.join("; ")
    if pending:
      inc result.pending
      if passed == sizesOf(story.surface).len * Modes.len:
        result.stale.add stalePending(id, pendingViews.pendingStep(story))
    else:
      result.rendered += passed
      result.wanted += sizesOf(story.surface).len * Modes.len

suite "CTF-P1b: every Agent Harbor story has a terminal rendering":
  test "test_ctf_p1b_tui_views_cover_web_states":
    # The stories whose terminal view a later step adds (`TuiPendingViews`)
    # are rendered and reported, not counted; every other story as ever.
    ck unmatchedPending(TuiPendingViews, section).len == 0
    if not synthetic:
      echo "  the committed snapshots were not compared: this build embeds the '",
        AgentHarborFixtureSet, "' fixture set, and they are recorded from 'synthetic'"
    let found = coverProblems(TuiPendingViews)
    if found.missing.len > 0:
      echo "Stories with no terminal rendering:\n  " & found.missing.join("\n  ")
    ck found.missing.len == 0
    if found.failures.len > 0:
      echo "Terminal renderings that differ (" & $found.failures.len & "):\n  " &
        found.failures.join("\n  ")
    ck found.failures.len == 0
    if found.stale.len > 0: echo "  STALE ", found.stale.join("\n  STALE ")
    ck found.stale.len == 0
    ck found.rendered == found.wanted
    # An interim story's snapshot waits for its view: a committed one would
    # be a snapshot of the interim drawing, kept as if it were the view's.
    var interim: seq[string]
    var interimSnapshots: seq[string]
    for story in section.stories:
      if not TuiPendingViews.isInterim(story): continue
      let id = storybookId(section, story)
      interim.add id
      for (sizeName, cols, rows) in sizesOf(story.surface):
        for mode in Modes:
          let dir = snapshotDir("ctf-p1b" / captureIdOf(id, sizeName, themeOf(mode)),
                                snapshotRoot)
          if dirExists(dir): interimSnapshots.add dir
    if interimSnapshots.len > 0:
      echo "Snapshots committed for an interim drawing (remove them; the step ",
        "that draws the view takes them):\n  " & interimSnapshots.join("\n  ")
    ck interimSnapshots.len == 0
    # `+N` chips were compared with a pie and without one.
    echo "  +N chips compared: ", chipPies, " with a pie, ", chipsBare, " without"
    ck chipPies > 0 and chipsBare > 0
    # Every dropdown drew pies: a story set whose menus closed, or whose items
    # lost their pies, cannot pass by comparing none.
    echo "  menu item pies compared: ", menuPies.strip, " in the strip's +N menu, ",
         menuPies.bar, " in the bar's, ", menuPies.elsewhere, " in the elsewhere menu (",
         menuPies.active, " active); fills under them: ", menuPies.fills.join(", ")
    ck menuPies.strip > 0 and menuPies.bar > 0 and menuPies.elsewhere > 0
    # Session lines drew pies under the initiatives and in the popups, and
    # the popups' headers drew their tab's: a story set whose lines lost
    # their pies cannot pass by comparing none.
    echo "  session line pies compared: ", linePies.panel, " under an initiative, ",
         linePies.popup, " in a popup (", linePies.headers, " popup headers); fills under them: ",
         linePies.fills.join(", ")
    ck linePies.panel > 0 and linePies.popup > 0 and linePies.headers > 0
    # The initiatives' own pies on each row ground, in each mode: the panel,
    # the stripe and the selected row.
    echo "  initiative line pies compared on each fill; fills under them: ",
         initiativePieFills.join(", ")
    var missingLineFills: seq[string]
    for mode in Modes:
      let p = ahPalette(mode)
      let t = tone(p)
      for fill in [t.body, t.band, p.activeRow]:
        let want = "line " & themeOf(mode) & " " & fill
        if want notin initiativePieFills: missingLineFills.add want
    if missingLineFills.len > 0:
      echo "  no initiative line pie measured on: ", missingLineFills.join(", ")
    ck missingLineFills.len == 0
    # The session list's pies on every ground they are drawn on, in each
    # mode: its rows and rail rows on the list's ground and on the active
    # row's, its initiative nodes on both group bands.
    echo "  session list pies compared on each fill; fills under them: ", listPieFills.join(", ")
    var missingFills: seq[string]
    for mode in Modes:
      let p = ahPalette(mode)
      let bands = tone(p).group
      for want in ["row " & themeOf(mode) & " " & p.panel, "row " & themeOf(mode) & " " & p.activeRow,
                   "rail " & themeOf(mode) & " " & p.panel, "rail " & themeOf(mode) & " " & p.activeRow,
                   "node " & themeOf(mode) & " " & bands[0], "node " & themeOf(mode) & " " & bands[1]]:
        if want notin listPieFills: missingFills.add want
    if missingFills.len > 0: echo "  no session list pie measured on: ", missingFills.join(", ")
    ck missingFills.len == 0
    echo "  rendered ", found.rendered, " story renderings on a terminal (",
      section.stories.len - found.pending, " stories at their sizes × ", Modes.len,
      " modes); ", found.pending, " stories pending their terminal view (",
      TuiPendingViews.len, " entries); ", interim.len,
      " drawn in an interim form, their snapshots not taken: ", interim.join(", ")

  test "a pending story that passes is reported as stale":
    # The list cannot outlive its view: a covered surface planted in it (the
    # multi-process recording's tab, which the terminal draws) passes, and
    # each of its stories is reported, saying to remove it from the list.
    # The tab is a caption bar with no panel head band, so its stories do
    # not depend on how a wrapped head band's summary is drawn.
    let planted = @TuiPendingViews & @[PendingView(surface: ProcessSwitcherSurface,
                                                    step: "a planted control")]
    let found = coverProblems(planted, ProcessSwitcherSurface)
    ck found.pending > 0
    ck found.stale.len == found.pending
    ck found.stale.allIt("remove it from the pending list" in it)

proc storyOf(surface, fixture: string): CodeTracerStory =
  for s in section.stories:
    if s.surface == surface and s.fixture == fixture: return s

suite "CTF-P1b: the comparisons can fail":
  # Positive controls: a drawing that disagrees with its viewmodel, a fact
  # that names a word the cells do not show, and a cell on the wrong ground
  # must each be reported, or the green run above would mean nothing.

  test "a tab activated after drawing is a mismatch until the view redraws":
    let m = mountStory(storyOf("agent-harbor-session-tabs", "multi-line"), 180, 56, dmDark)
    ck checkStory(m).len == 0
    let tabs = m.sessions.tabs
    ck m.sessions.activate(tabs[^1].id)
    let stale = checkStory(m)
    ck stale.join(" ").contains("active tab")
    m.draw()
    ck checkStory(m).len == 0
    m.dispose()

  test "a timeline line opened after drawing is a mismatch until the view redraws":
    # The session activity timeline: a group opened in the viewmodel with no
    # redraw is drawn closed and reported; a redraw agrees again; a group
    # line whose drawn count is not the viewmodel's is reported.
    let m = mountStory(storyOf("agent-harbor-session-activity", "populated"), 95, 40, dmDark)
    ck checkStory(m).len == 0
    var group = ""
    for line in m.timeline.lines:
      if line.kind == tlkGroup and group.len == 0: group = line.id
    m.timeline.toggle(group)
    ck checkStory(m).join(" ").contains(group & "'s expanded")
    m.draw()
    ck checkStory(m).len == 0
    for e in m.view.all("line"):
      if e.attr("line") == group: e.tag("count", "99")
    ck checkStory(m).join(" ").contains(group & "'s count")
    m.dispose()

  test "a sessions bar frame that is not the fit's is reported":
    # Another tab activated with no redraw: the fit now keeps that tab, so
    # the line drawn holds other tabs than the fit's and another active one.
    # A line drawn a cell off its start, and a band out of its order, are
    # reported too.
    let m = mountStory(storyOf(SessionsBarFrameSurface, "bottom-popup"), 180, 56, dmDark)
    ck checkStory(m).len == 0
    ck m.sessions.activate(m.sessions.tabs[0].id)
    let stale = checkStory(m).join(" ")
    ck stale.contains("active tab") and stale.contains("tabs on the line")
    m.draw()
    ck checkStory(m).len == 0
    m.view.first("sb-line").col += 1
    ck checkStory(m).join(" ").contains("line start")
    m.draw()
    m.view.first("sb-band").tag("sb-band", "status-line")
    ck checkStory(m).join(" ").contains("bands")
    m.dispose()

  test "a click on a fold redraws the tree from the viewmodel":
    let m = mountStory(storyOf("agent-harbor-initiatives", "populated"), 180, 56, dmDark)
    let fold = m.view.first("fold")
    let id = fold.attr("fold")
    ck m.handleInput("\x1b[<0;" & $(fold.col + 1) & ";" & $(fold.row + 1) & "M")
    ck m.initiatives.rows[0].folded
    ck checkStory(m).len == 0
    for e in m.view.all("initiative"):
      if e.attr("initiative") == id: ck e.all("session").len == 0
    m.dispose()

  test "a session list row under the pointer draws no other fill, and its pie holds the floor on it":
    # The web fills a hovered row with the hover surface and gives its pie
    # that fill's inks (`hoveredSessionRowPieGround`). The terminal draws no
    # hover state on a row: motion over a row's pie (SGR 1006 with the
    # motion bit of 1003, as a terminal reports it) moves the hover, the row
    # answers nothing, and the list drawn again shows the same cells. So the
    # cell under a hovered row's pie keeps the ground the row rests on, and
    # its glyph's ink, read off the screen after the motion, is that
    # ground's ink at the 3.3:1 ink floor (`PieInkFloor`) or more
    # (`cellPieProblems`). A host that gains a hover fill fails here until
    # its pie takes that fill's inks.
    var hovered = 0
    for mode in [dmDark, dmLight]:
      var least = Inf
      var held = true
      for fixture in ["sidebar", "sidebar-collapsed", "docked"]:
        let m = mountStory(storyOf("agent-harbor-session-list", fixture), 180, 56, mode)
        for row in m.view.all("row"):
          let pies = row.all("pie")
          if pies.len != 1 or pies[0].row >= m.canvas.rows: continue
          let d = pies[0]
          let before = styleAt(m.canvas.grid, d.row, d.col)
          discard m.handleInput("\x1b[<35;" & $(d.col + 1) & ";" & $(d.row + 1) & "M")
          m.draw()
          var tab: SessionItem
          for t in m.sessions.tabs:
            if t.id == row.attr("row"): tab = t
          let after = styleAt(m.canvas.grid, d.row, d.col)
          let ratio = contrastRatio(after.fg, after.bg)
          least = min(least, ratio)
          let found = cellPieProblems(m, row, tab.pie, "hovered row " & tab.shortId)
          if after.bg != before.bg or after.fg != before.fg or found.len > 0:
            held = false
            echo "  ", mode, " ", fixture, " row ", tab.shortId, ": ", before.fg, " on ",
                 before.bg, " -> ", after.fg, " on ", after.bg, " ", found.join("; ")
          inc hovered
        m.dispose()
      echo "  ", themeOf(mode), ": hovered rows' pies on the cell drawn under them, least ",
           formatFloat(least, ffDecimal, 2), ":1"
      ck held
    ck hovered > 0

  test "an initiative row under the pointer draws no other fill, and its pies hold the floor on it":
    # The web fills a hovered initiative row with the hover surface and
    # gives its pies that fill's inks (`hoveredInitiativeRowPieGround`). The
    # terminal draws no hover state on a row: motion over a row's own pie
    # (SGR 1006 with the motion bit of 1003) moves the hover, the row answers
    # nothing, and the panel drawn again shows the same cells. So the cell
    # under the pie keeps the ground the row rests on, and its glyph's ink,
    # read off the screen after the motion, is that ground's ink at the
    # 3.3:1 ink floor (`PieInkFloor`) or more (`cellPieProblems`). A host
    # that gains a hover fill fails here until its pies take that fill's
    # inks.
    var hovered = 0
    for mode in [dmDark, dmLight]:
      var least = Inf
      var held = true
      for fixture in ["populated", "selected"]:
        let m = mountStory(storyOf("agent-harbor-initiatives", fixture), 180, 56, mode)
        for row in m.view.all("initiative"):
          let pies = row.all("initiative-pie")
          if pies.len != 1 or pies[0].row >= m.canvas.rows: continue
          let d = pies[0]
          let before = styleAt(m.canvas.grid, d.row, d.col)
          discard m.handleInput("\x1b[<35;" & $(d.col + 1) & ";" & $(d.row + 1) & "M")
          m.draw()
          var want: InitiativeRow
          for r in m.initiatives.rows:
            if r.id == row.attr("initiative"): want = r
          let after = styleAt(m.canvas.grid, d.row, d.col)
          let ratio = contrastRatio(after.fg, after.bg)
          least = min(least, ratio)
          let found = cellPieProblems(m, d, want.pie, "hovered initiative " & want.id)
          if after.bg != before.bg or after.fg != before.fg or found.len > 0:
            held = false
            echo "  ", mode, " ", fixture, " initiative ", want.id, ": ", before.fg, " on ",
                 before.bg, " -> ", after.fg, " on ", after.bg, " ", found.join("; ")
          inc hovered
        m.dispose()
      echo "  ", themeOf(mode), ": hovered initiative rows' pies on the cell drawn under them, least ",
           formatFloat(least, ffDecimal, 2), ":1"
      ck held
    ck hovered > 0

  test "a fact that names a word the cells do not show is a mismatch":
    let m = mountStory(storyOf("agent-harbor-session-tabs", "single-line"), 180, 56, dmDark)
    ck drawnTextProblems(m).len == 0
    m.view.first("label").tag("label", "not the viewmodel's title")
    let problems = drawnTextProblems(m)
    ck problems.len == 1
    ck problems.join(" ").contains("says 'not the viewmodel's title'")
    m.dispose()

  test "a cell on the wrong ground is a style mismatch":
    let m = mountStory(storyOf("agent-harbor-session-tabs", "single-line"), 180, 56, dmLight)
    ck styleProblems(m, m.gridLook()).len == 0
    let tab = m.view.first("tab")
    m.canvas.grid.paint(tab.row, tab.col + 2, " ",
                        CellStyle(fg: "#000000", bg: ahPalette(dmLight).panel))
    let problems = styleProblems(m, m.gridLook())
    ck problems.len == 1
    ck problems[0].contains("tab " & tab.attr("tab"))
    m.dispose()

  test "a text the web shows whole, drawn cut, is reported":
    let m = mountStory(storyOf("agent-harbor-initiatives", "populated"), 45, 56, dmDark)
    ck cutTextProblems(m).len == 0
    let summary = m.view.first("summary")
    summary.tag("summary", summary.attr("summary") & " and more words")
    let problems = cutTextProblems(m)
    ck problems.len == 1
    ck problems.join(" ").contains("where the web shows it whole")
    m.dispose()

  test "a separator dropped where a summary wraps is not a cut; a cut there is":
    # The head band's summary wraps at the sidebar's width, and the
    # terminal drops the ` · ` its wrap leaves at a line's end. That reads
    # whole. A real cut planted at the same line's end (its last word ended
    # in "…", or the word blanked) must still be reported, by both checks.
    let m = mountStory(storyOf("agent-harbor-initiatives", "populated"), 45, 56, dmDark)
    let summary = m.view.first("summary")
    ck summary.height > 1
    let lines = m.drawnLines(summary)
    var at = -1
    for i in 0 ..< lines.len - 1:
      if at < 0 and not lines[i].endsWith(MiddotGlyph): at = i
    ck at >= 0
    ck cutTextProblems(m).len == 0
    ck separatorWrapProblems(m).len == 0
    let row = summary.row + at
    let drawnRow = m.canvas.grid.cellsText(row, summary.col, summary.width)
    let lineEnd = summary.col + widthOf(drawnRow.strip(leading = false))
    let style = m.canvas.grid.styleAt(row, lineEnd - 1)
    # A cut: the line's last word ended in "…".
    m.canvas.grid.paint(row, lineEnd - 3, Ellipsis & "  ", style)
    ck m.drawnLines(summary)[at].endsWith(Ellipsis)
    ck cutTextProblems(m).join(" ").contains("where the web shows it whole")
    ck separatorWrapProblems(m).join(" ").contains("wraps inside a part")
    m.draw()
    ck cutTextProblems(m).len == 0
    # A lost word: the line's last word blanked.
    let word = lines[at].rsplit(' ', 1)[^1]
    m.canvas.grid.paint(row, lineEnd - widthOf(word), repeat(" ", widthOf(word)), style)
    ck m.drawnLines(summary)[at] != lines[at]
    ck cutTextProblems(m).join(" ").contains("where the web shows it whole")
    m.dispose()

  test "a group title cut while its counts have room to give is reported":
    # A header whose counts are drawn wider than their least: its title,
    # read as longer than drawn, is cut while the counts kept room.
    let m = mountStory(storyOf("agent-harbor-session-list", "sidebar"), 45, 56, dmDark)
    ck cutTextProblems(m).len == 0
    var tagged = false
    for g in m.view.all("group"):
      let counts = g.first("counts")
      if not tagged and not counts.isNil and counts.width > CountsLeast:
        g.first("title").tag("title", g.first("title").attr("title") & " that runs on")
        tagged = true
    ck tagged
    ck cutTextProblems(m).join(" ").contains("have room to give")
    m.dispose()

  test "counts cut below their least while the title keeps more than its own is reported":
    # A header whose title is cut: its counts, drawn narrower than their
    # least, gave up room the title should have given.
    let m = mountStory(storyOf("agent-harbor-session-list", "sidebar"), 45, 56, dmDark)
    ck cutTextProblems(m).len == 0
    var spoiled = false
    for g in m.view.all("group"):
      let t = g.first("title")
      let counts = g.first("counts")
      if not spoiled and not t.isNil and not counts.isNil and counts.width > 2 and
          m.drawnText(t) != t.attr("title"):
        counts.width = 2
        spoiled = true
    ck spoiled
    ck cutTextProblems(m).join(" ").contains("below their least")
    m.dispose()

  test "a focused tab underlined in the text's colour is a style mismatch":
    let m = mountStory(storyOf("agent-harbor-session-tabs", "focused-initiative"), 180, 56,
                       dmDark)
    ck styleProblems(m, m.gridLook()).len == 0
    let focused = m.view.all("in-focus")
    ck focused.len > 0
    let tab = focused[0]
    m.canvas.grid.restyle(tab.row, tab.col + 1, tab.width - 2, proc(s: CellStyle): CellStyle =
      result = s
      result.underlineColor = "")
    ck styleProblems(m, m.gridLook()).join(" ").contains("not in the action colour")
    m.dispose()

proc canvasLook(c: AhCanvas): LookOf =
  let g = c.grid
  result = proc(row, col: int): CellLook =
    let s = g.styleAt(row, col)
    CellLook(rune: g.runeAt(row, col), fg: s.fg, bg: s.bg,
             ul: (if s.underline: s.underlineColor else: ""), underline: s.underline)

proc repaint(m: AhTuiMount; n: AhNode; fg: string) =
  ## The node's first row's cells in `fg`, their glyphs and grounds kept.
  m.canvas.grid.restyle(n.row, n.col, max(1, n.width), proc(s: CellStyle): CellStyle =
    result = s
    result.fg = fg)

proc fixtureSnapshot(): FleetSnapshot =
  var got: ref FleetSnapshot
  newFixtureDataSource().loadFleet proc(answer: DataResult[FleetSnapshot]) =
    doAssert answer.ok, answer.error
    got = new FleetSnapshot
    got[] = answer.value
  doAssert not got.isNil, "the fixture source answers synchronously"
  got[]

suite "CTF-P1b: the round-2 layout checks can fail":
  # Positive controls for the checks added after the second visual review:
  # each drawing is spoiled the way the check guards against and must be
  # reported.

  test "a separated text wrapped inside a part is reported":
    let m = mountStory(storyOf("agent-harbor-initiative-progress", "blocked"), 45, 56, dmLight)
    ck separatorWrapProblems(m).len == 0
    var spoiled = false
    for n in m.view.all("meta"):
      if not spoiled and n.height > 1:
        m.canvas.grid.paint(n.row, n.col, repeat("x", n.width), CellStyle(fg: "#000000",
                            bg: m.canvas.grid.styleAt(n.row, n.col).bg))
        spoiled = true
    ck spoiled
    ck separatorWrapProblems(m).join(" ").contains("wraps inside a part")
    m.dispose()

  test "counts that do not end at the ages are reported":
    for (fixture, cols) in [("docked", 180), ("sidebar", 45)]:
      let m = mountStory(storyOf("agent-harbor-session-list", fixture), cols, 56, dmDark)
      ck sessionHeaderProblems(m).len == 0
      let counts = m.view.first("counts")
      counts.col -= 1
      ck sessionHeaderProblems(m).join(" ").contains("the ages at")
      m.dispose()

  test "counts left out of a tree node are reported":
    let m = mountStory(storyOf("agent-harbor-session-list", "sidebar"), 45, 56, dmDark)
    ck sessionHeaderProblems(m).len == 0
    let counts = m.view.first("counts")
    counts.width = 0
    ck sessionHeaderProblems(m).join(" ").contains("are not drawn")
    m.dispose()

  test "counts cut although the line holds the header whole are reported":
    # A header drawn whole, read as if its counts were shorter than drawn:
    # its counts are then cut where the line holds them.
    let m = mountStory(storyOf("agent-harbor-session-list", "docked"), 180, 56, dmDark)
    ck sessionHeaderProblems(m).len == 0
    var spoiled = false
    for g in m.view.all("group"):
      let counts = g.first("counts")
      if not spoiled and not counts.isNil and Middot in counts.attr("counts") and
          m.drawnText(counts) == counts.attr("counts"):
        counts.tag("counts", counts.attr("counts") & Middot & "1 queued")
        spoiled = true
    ck spoiled
    ck sessionHeaderProblems(m).join(" ").contains("though the line holds the header whole")
    m.dispose()

  test "a popup title cut where the bar holds its heading is reported":
    let m = mountStory(storyOf("agent-harbor-initiative-tabs", "popup"), 45, 56, dmDark)
    ck popupHeadingProblems(m).len == 0
    let t = m.view.first("popup").first("title")
    m.canvas.grid.paint(t.row, t.col + t.width - 1, Ellipsis,
                        m.canvas.grid.styleAt(t.row, t.col + t.width - 1))
    ck popupHeadingProblems(m).join(" ").contains("though the bar holds its heading")
    m.dispose()

  test "a menu title against its origin is reported":
    let m = mountStory(storyOf("agent-harbor-session-tabs", "single-line-active-late"), 45, 56, dmDark)
    ck menuGapProblems(m).len == 0
    let trail = m.view.first("menu").first("menu-item").first("menu-trailing")
    ck not trail.isNil
    trail.col -= 2
    ck menuGapProblems(m).join(" ").contains("before its origin")
    m.dispose()

  test "a notice on a ground too close to the bar's is reported":
    let m = mountStory(storyOf("agent-harbor-session-tabs", "empty"), 45, 56, dmLight)
    ck styleProblems(m, m.gridLook()).len == 0
    let n = m.view.first("notice")
    m.canvas.grid.restyle(n.row, n.col, n.width, proc(s: CellStyle): CellStyle =
      result = s
      result.bg = tokenHexOf(dtColorsUiSurfaceBaseRaised, dmLight))
    ck styleProblems(m, m.gridLook()).join(" ").contains("against the bar's")
    m.dispose()

  test "an arrow drawn pressable with nothing waiting is reported":
    let m = mountStory(storyOf("agent-harbor-initiative-tabs", "empty"), 180, 56, dmLight)
    ck styleProblems(m, m.gridLook()).len == 0
    let step = m.view.first("step")
    ck step.attr("step") == "disabled"
    m.repaint(step, ahPalette(dmLight).textLabel)
    ck styleProblems(m, m.gridLook()).join(" ").contains("the inbox step")
    m.dispose()

  test "an arrow drawn disabled while a session waits is reported":
    let m = mountStory(storyOf("agent-harbor-initiative-tabs", "next"), 180, 56, dmLight)
    ck styleProblems(m, m.gridLook()).len == 0
    let step = m.view.first("step")
    ck step.attr("step") == "enabled"
    m.repaint(step, ahPalette(dmLight).textDisabled)
    ck styleProblems(m, m.gridLook()).join(" ").contains("the inbox step")
    m.dispose()

  test "the active filter's 0 in the disabled role is reported":
    let m = mountStory(storyOf("agent-harbor-fleet", "empty"), 180, 56, dmLight)
    ck styleProblems(m, m.gridLook()).len == 0
    for f in m.view.all("filter"):
      if f.attr("active") == "true": m.repaint(f.first("count-of"), ahPalette(dmLight).textDisabled)
    ck styleProblems(m, m.gridLook()).join(" ").contains("the count of filter")
    m.dispose()

  test "an error-level activity line: red without a failure line, caption under one":
    # The story data holds error-level activity only under failure lines, so
    # the other case is made from it: one failed session of the embedded
    # synthetic fleet given the running status, served through the
    # production `SnapshotDataSource` seam. Its error-level line is then on
    # a row with no failure line.
    # A failed row shows its reason once, as its failure line, so the line
    # the reason was read from is no activity line under it (the fleet
    # viewmodel leaves it out); an error-level line under a failure line is
    # an OLDER, different error. Every other failed session is given one,
    # oldest in its history, so that case is on screen too.
    var snapshot = fixtureSnapshot()
    var id = ""
    for s in snapshot.sessions.mitems:
      if id.len == 0 and s.status == fsFailed:
        for a in s.recent:
          if a.level == "error": id = s.id
        if id.len > 0:
          s.status = fsRunning
          s.rawStatus = "running"
      elif s.status == fsFailed:
        s.recent.insert(FleetActivity(kind: fakLog, level: "error",
                                      text: "error: an earlier attempt failed"), 0)
    ck id.len > 0
    # Tall enough for every row of the fleet, so both cases are on screen.
    const Tall = 240
    for mode in Modes:
      let p = ahPalette(mode)
      let vm = newFleetSnapshotVM(newSnapshotDataSource(snapshot))
      vm.load()
      var c = newAhCanvas(180, Tall, p)
      c.drawFleetPanel(vm, 0, 0, 180, Tall)
      let view = c.root.first("surface")
      ck fleetInkProblems(view, canvasLook(c), Tall, p, vm).len == 0
      var red, quiet: AhNode
      for row in vm.rows:
        for e in view.all("row"):
          if e.attr("row") != row.id or e.row >= Tall: continue
          for i, a in e.all("activity"):
            if a.row < Tall and row.activityLevels[i] == "error":
              if row.failureText.len == 0 and red.isNil: red = a
              elif row.failureText.len > 0 and quiet.isNil: quiet = a
      ck not red.isNil and not quiet.isNil
      ck c.grid.styleAt(red.row, red.col).fg == p.textError
      ck c.grid.styleAt(quiet.row, quiet.col).fg == p.rowDetail
      for (n, ink) in [(red, p.rowDetail), (quiet, p.textError)]:
        c.grid.restyle(n.row, n.col, n.width, proc(s: CellStyle): CellStyle =
          result = s
          result.fg = ink)
      let problems = fleetInkProblems(view, canvasLook(c), Tall, p, vm).join(" ")
      ck problems.contains("of " & id[0 ..< 8] & " at (") and
         problems.contains("is drawn in " & p.rowDetail & ", not " & p.textError)
      ck problems.contains("(under a failure line) at")
      vm.dispose()

suite "CTF-P1b: the round-3 checks can fail":
  # Positive controls for the checks added after the third visual review:
  # each drawing is spoiled the way the check guards against and must be
  # reported.

  test "a space before a cut text's \"…\" is reported":
    let m = mountStory(storyOf("agent-harbor-session-list", "sidebar"), 45, 56, dmDark)
    ck cutEdgeProblems(m).len == 0
    var t: AhNode
    for n in m.view.all("title"):
      if t.isNil and n.width >= 4 and n.row < m.rows: t = n
    ck not t.isNil
    let st = m.canvas.grid.styleAt(t.row, t.col)
    m.canvas.grid.paint(t.row, t.col + t.width - 2, " " & Ellipsis, st)
    ck cutEdgeProblems(m).join(" ").contains("a space or a separator before")
    m.dispose()

  test "a title against its status word is reported":
    let m = mountStory(storyOf("agent-harbor-initiative-tabs", "popup"), 180, 56, dmDark)
    ck statusGapProblems(m).len == 0
    var spoiled = false
    for sline in m.view.all("session"):
      let t = sline.first("title")
      let w = sline.first("status")
      if not spoiled and not t.isNil and not w.isNil:
        let titleEnd = t.col + widthOf(m.canvas.grid.cellsText(t.row, t.col, t.width).strip(leading = false))
        w.col = titleEnd + 1
        spoiled = true
    ck spoiled
    ck statusGapProblems(m).join(" ").contains("cell(s) before its status word")
    m.dispose()

  test "a cut text one cell before its next column is reported":
    # The final visual review's T1: a cut title one cell from its age, the
    # next fleet column, the elsewhere menu's initiative. Each spoiled by
    # drawing a glyph one cell past the "…", on the same ground.
    for (family, story, cols) in [("agent-harbor-fleet", "snapshot", 180),
                                  ("agent-harbor-fleet", "snapshot", 45),
                                  ("agent-harbor-session-list", "sidebar", 45),
                                  ("agent-harbor-initiative-tabs", "elsewhere", 180)]:
      let m = mountStory(storyOf(family, story), cols, 56, dmDark)
      ck cutGapProblems(m).len == 0
      var spoiled = false
      for fact in CutGapFacts:
        for n in m.view.all(fact):
          let drawn = m.canvas.grid.cellsText(n.row, n.col, n.width).strip(leading = false)
          if spoiled or n.row >= m.rows or n.height > 1 or not drawn.endsWith(Ellipsis): continue
          let stop = n.col + widthOf(drawn)
          if stop + 1 >= m.cols: continue
          m.canvas.grid.paint(n.row, stop + 1, "x", m.canvas.grid.styleAt(n.row, stop - 1))
          spoiled = true
      ck spoiled
      ck cutGapProblems(m).join(" ").contains("is cut 1 cell(s) before 'x")
      m.dispose()

  # Every surface dropped from the caption bar, over the window and over a
  # panel: the popup, the session strip's and the initiative bar's overflow
  # menus, and the sessions-elsewhere menu (two lines an item on a stacked
  # bar). `overflow-40` has no story with its menu open over the window; it
  # is opened here.
  const DroppedCases = [
    ("agent-harbor-initiative-tabs", "popup", false),
    ("agent-harbor-initiative-tabs", PopupOverPanelFixture, false),
    ("agent-harbor-session-tabs", "single-line-active-late", false),
    ("agent-harbor-session-tabs", SessionMenuOverPanelFixture, false),
    ("agent-harbor-initiative-tabs", "elsewhere", false),
    ("agent-harbor-initiative-tabs", ElsewhereOverPanelFixture, false),
    ("agent-harbor-initiative-tabs", "overflow-40", true),
    ("agent-harbor-initiative-tabs", OverflowMenuOverPanelFixture, false)]

  proc mountDropped(family, fixture: string; openOverflow: bool; cols: int;
                    mode: DesignMode): AhTuiMount =
    result = mountStory(storyOf(family, fixture), cols, 56, mode)
    if openOverflow:
      result.initiativeTabs.overflowOpen.val = true
      result.draw()

  proc droppedOf(m: AhTuiMount): seq[AhNode] =
    m.view.all("popup") & m.view.all("menu")

  test "the popup and every menu are on a ground clear of what they cover":
    # The final visual review's caveat, then its open question: on the card
    # the popup and the menus were 1.12:1 off Light's panel and 1.03:1 off
    # Dark's (1.14:1 off Dark's window); the elsewhere menu's Light stripe
    # was the panel's own ground.
    var missing, problems: seq[string]
    for (family, fixture, openOverflow) in DroppedCases:
      for (_, cols, _) in TuiSizes:
        for mode in Modes:
          let m = mountDropped(family, fixture, openOverflow, cols, mode)
          let at = family & "/" & fixture & " " & $cols & " " & themeOf(mode)
          if m.droppedOf.len == 0: missing.add at
          for problem in droppedGroundProblems(m, m.gridLook(), m.rows, ahPalette(mode),
                                               tone(ahPalette(mode))):
            problems.add at & ": " & problem
          m.dispose()
    if missing.len > 0: echo "  nothing dropped in:\n    " & missing.join("\n    ")
    if problems.len > 0: echo "  " & problems.join("\n  ")
    ck missing.len == 0
    ck problems.len == 0

  test "a popup or menu on what it covers, or striped, is reported":
    # Two controls on every case: the whole surface repainted with the
    # ground it covers (1.00:1), and one cell of its last checked row with
    # another surface role (a stripe, or the card where it is too near).
    var unreported: seq[string]
    for (family, fixture, openOverflow) in DroppedCases:
      for (_, cols, _) in TuiSizes:
        for mode in Modes:
          let p = ahPalette(mode)
          let t = tone(p)
          let covered = if hasPanelUnderCaption(family, fixture): t.body else: t.frame
          let at = family & "/" & fixture & " " & $cols & " " & themeOf(mode)
          for spoil in ["covered", "stripe"]:
            let m = mountDropped(family, fixture, openOverflow, cols, mode)
            for e in m.droppedOf:
              let last = if e.attr("popup").len > 0: e.row
                         else: min(m.rows, e.row + max(1, e.height)) - 1
              let first = if spoil == "covered": e.row else: last
              let ground = m.canvas.bgAt(last, e.col)
              let other = if spoil == "covered": covered
                          elif ground == t.menu: p.hover else: t.menu
              for r in first .. last:
                let (from0, width) = if spoil == "covered": (e.col, e.width)
                                     else: (e.col + e.width - 1, 1)
                m.canvas.grid.restyle(r, from0, width, proc(s: CellStyle): CellStyle =
                  result = s
                  result.bg = other)
            let found = droppedGroundProblems(m, m.gridLook(), m.rows, p, t)
            if not found.join(" ").contains("off what it covers"):
              unreported.add at & " (" & spoil & ")"
            m.dispose()
    if unreported.len > 0: echo "  not reported:\n    " & unreported.join("\n    ")
    ck unreported.len == 0

  test "Retry on the panel's secondary surface is reported":
    let m = mountStory(storyOf("agent-harbor-fleet", "error"), 180, 56, dmDark)
    ck styleProblems(m, m.gridLook()).len == 0
    let b = m.view.first("notice").first("button")
    ck not b.isNil
    m.canvas.grid.restyle(b.row, b.col - 1, b.width + 2, proc(s: CellStyle): CellStyle =
      result = s
      result.bg = ahPalette(dmDark).secondary)
    ck styleProblems(m, m.gridLook()).join(" ").contains("Retry is on")
    m.dispose()

  test "the selected row's chip on the selection's own ground is reported":
    let m = mountStory(storyOf("agent-harbor-fleet", "selected"), 180, 56, dmLight)
    ck styleProblems(m, m.gridLook()).len == 0
    var spoiled = false
    for e in m.view.all("row"):
      let more = e.first("activity-more")
      if not spoiled and e.attr("selected") == "true" and not more.isNil:
        m.canvas.grid.restyle(more.row, more.col - 1, more.width + 2, proc(s: CellStyle): CellStyle =
          result = s
          result.bg = ahPalette(dmLight).action)
        spoiled = true
    ck spoiled
    ck styleProblems(m, m.gridLook()).join(" ").contains("of the selected row")
    m.dispose()

  test "the auto-switch dot in the action surface's colour is reported":
    let m = mountStory(storyOf("agent-harbor-initiative-tabs", "auto-switch"), 180, 56, dmLight)
    ck styleProblems(m, m.gridLook()).len == 0
    let e = m.view.first("auto-switch")
    ck e.attr("auto-switch") == "true"
    m.repaint(AhNode(row: e.row, col: e.col - 2, width: 1, height: 1), ahPalette(dmLight).action)
    ck styleProblems(m, m.gridLook()).join(" ").contains("the auto-switch dot")
    m.dispose()

suite "CTF-P1b: the +N menu hangs from its chip":
  # A strip's overflow menu, the initiative bar's and the session strip's:
  # under its chip on a wide bar, and on a narrow one stopped by the
  # terminal's left edge. Each is then moved where a view that did not hang
  # it would draw it -- right-aligned under the bar, or hung from the chip
  # past the left edge -- and must be reported.

  test "a +N menu hangs from its chip, and the left edge stops it":
    let wide = mountStory(storyOf("agent-harbor-initiative-tabs", OverflowMenuOverPanelFixture),
                          180, 56, dmDark)
    let wideMenu = wide.view.first("menu")
    let wideChip = wide.view.first("overflow")
    ck not wideMenu.isNil and not wideChip.isNil
    ck menuHangProblems(wide).len == 0
    # Not stopped by an edge: its last cell is the chip's.
    ck wideMenu.col + wideMenu.width == wideChip.col + wideChip.width
    wideMenu.col = wide.cols - 1 - wideMenu.width
    ck menuHangProblems(wide).join(" ").contains("not hanging from its chip")
    wide.dispose()
    let narrow = mountStory(storyOf("agent-harbor-initiative-tabs", OverflowMenuNearLeftFixture),
                            45, 56, dmDark)
    let menu = narrow.view.first("menu")
    let chip = narrow.view.first("overflow")
    ck not menu.isNil and not chip.isNil
    ck menuHangProblems(narrow).len == 0
    # The story exercises the edge: hung from the chip alone, the menu would
    # start left of the terminal.
    ck chip.col + chip.width - menu.width < 0 and menu.col == 0
    menu.col = chip.col + chip.width - menu.width
    ck menuHangProblems(narrow).join(" ").contains("not hanging from its chip")
    narrow.dispose()

  test "the session strip's +N menu hangs from its chip, and the left edge stops it":
    let wide = mountStory(storyOf("agent-harbor-session-tabs", SessionMenuOverPanelFixture),
                          180, 56, dmDark)
    let wideMenu = wide.view.first("menu")
    let wideChip = wide.view.first("overflow")
    ck not wideMenu.isNil and not wideChip.isNil
    ck menuHangProblems(wide).len == 0
    # Not stopped by an edge: its last cell is the chip's.
    ck wideMenu.col + wideMenu.width == wideChip.col + wideChip.width
    wideMenu.col = wide.cols - 1 - wideMenu.width
    ck menuHangProblems(wide).join(" ").contains("not hanging from its chip")
    wide.dispose()
    # On the sidebar the menu is wider than the strip before the chip's end,
    # so hung from the chip alone it would start left of the terminal.
    let narrow = mountStory(storyOf("agent-harbor-session-tabs", SessionMenuOverPanelFixture),
                            45, 56, dmDark)
    let menu = narrow.view.first("menu")
    let chip = narrow.view.first("overflow")
    ck not menu.isNil and not chip.isNil
    ck menuHangProblems(narrow).len == 0
    ck chip.col + chip.width - menu.width < 0 and menu.col == 0
    menu.col = chip.col + chip.width - menu.width
    ck menuHangProblems(narrow).join(" ").contains("not hanging from its chip")
    narrow.dispose()

suite "CTF-P1b: the story host answers the pointer on a real terminal":
  # The initiative popup opens on hover (DEC 1003 motion,
  # SGR 1006) and a press acts on what is under it. Driven through the pty as
  # a terminal would report the pointer, read back off the screen.
  test "hovering an initiative tab opens its popup; a press on a fold folds it":
    let story = storyOf("agent-harbor-initiative-tabs", "tabs")
    let id = storybookId(section, story)
    let m = mountStory(story, 180, 56, dmDark)
    let tab = m.view.first("tab")
    let initiative = m.initiativeTabs.tabs[0]
    let headline = m.initiativeTabs.popupOf(initiative.id).headline
    m.dispose()
    var sess = spawnStory(id, 180, 56, dmDark)
    ck not sess.screenContents().contains(headline)
    sess.sendMouseMove(tab.row, tab.col + 4)
    sess.waitForText(headline, initDuration(seconds = 10))
    ck sess.screenContents().contains(headline)
    sess.send("q")
    sess.close()
    let panel = storyOf("agent-harbor-initiatives", "populated")
    let pm = mountStory(panel, 180, 56, dmDark)
    let fold = pm.view.first("fold")
    let firstSession = pm.view.first("initiative").first("session").first("title").attr("title")
    pm.dispose()
    var ps = spawnStory(storybookId(section, panel), 180, 56, dmDark)
    ck ps.screenContents().contains(elide(firstSession, 20)[0 ..< 10])
    ps.sendMouseClick(fold.row, fold.col)
    ps.waitForText(FoldedGlyph, initDuration(seconds = 10))
    ck ps.cellAt(fold.row, fold.col).rune == "\xE2\x96\xB8".runeAt(0)
    ps.send("q")
    ps.close()

suite "CTF-P2b: the story host routes the timeline's presses and keys on a real terminal":
  # A press on a line that opens (SGR 1006, as the initiatives' fold above)
  # acts on it through the viewmodel, level by level: it opens a group and
  # one of its commands, and closes a command's open trace; a press on Copy
  # hands the terminal its text through OSC 52; and the keys (Down, Up,
  # Right, Left, Enter, `+`, `-`) are routed in the timeline's scope.
  test "a press opens a group and a command, and closes a trace; Copy writes OSC 52":
    let story = storyOf("agent-harbor-session-activity", "populated")
    let m = mountStory(story, 95, 40, dmDark)
    var group: AhNode
    for e in m.view.all("line"):
      if group.isNil and e.attr("line-kind") == "group" and e.attr("item-kind") == "shell": group = e
    ck group != nil
    if group.isNil:
      m.dispose()
      return
    discard m.canvas.press(group.row, group.col + 4)
    m.draw()
    var item: AhNode
    for e in m.view.all("line"):
      if item.isNil and e.attr("line-kind") == "item" and e.attr("expanded") == "false" and
          e.attr("state") == "failed": item = e
    ck item != nil
    if item.isNil:
      # The press did not open the group (no command line under it): the
      # failure is the check above; nothing below can be measured.
      m.dispose()
      return
    let itemRow = item.row
    m.dispose()
    var sess = spawnStory(storybookId(section, story), 95, 40, dmDark)
    sess.sendMouseClick(group.row, group.col + 4)
    sess.waitForText("\xE2\x96\xBE", initDuration(seconds = 10))
    ck sess.cellAt(group.row, group.col + 1 + IndentCells * 0).rune == "\xE2\x96\xBE".runeAt(0)
    sess.sendMouseClick(itemRow, item.col + 6)
    sess.waitForText("Exit code", initDuration(seconds = 10))
    ck sess.screenContents().contains("Exit code")
    sess.send("q")
    sess.close()
    # The third level: `populated`'s commands carry no trace, so a trace is
    # pressed in `command-trace`, whose traces are open. The press closes it
    # in-process, and the line the terminal then shows is the one drawn
    # in-process after the press (its closed mark `▸`).
    let traced = storyOf("agent-harbor-session-activity", "command-trace")
    let tm = mountStory(traced, 95, 40, dmDark)
    var trace: AhNode
    for e in tm.view.all("line"):
      if trace.isNil and e.attr("line-kind") == "trace" and e.attr("expanded") == "true": trace = e
    ck trace != nil
    if trace.isNil:
      tm.dispose()
      return
    let traceId = trace.attr("line")
    let (traceRow, traceCol) = (trace.row, trace.col)
    discard tm.canvas.press(traceRow, traceCol + 8)
    tm.draw()
    var closedLine = ""
    for e in tm.view.all("line"):
      if e.attr("line") == traceId and e.attr("expanded") == "false":
        closedLine = tm.canvas.grid.cellsText(e.row, e.col, e.width).strip
    tm.dispose()
    ck closedLine.contains("\xE2\x96\xB8")
    var ts = spawnStory(storybookId(section, traced), 95, 40, dmDark)
    ts.sendMouseClick(traceRow, traceCol + 8)
    if closedLine.len > 0: ts.waitForText(closedLine, initDuration(seconds = 10))
    ck closedLine.len > 0 and ts.screenContents().contains(closedLine)
    ts.send("q")
    ts.close()
    # Copy: the host's clipboard is the terminal's, through OSC 52.
    let details = storyOf("agent-harbor-session-activity", "details")
    let dm = mountStory(details, 95, 40, dmDark)
    let copy = dm.view.first("copy-action")
    ck copy != nil
    if copy.isNil:
      dm.dispose()
      return
    discard dm.canvas.press(copy.row, copy.col)
    ck dm.copied.len > 0
    ck dm.output.startsWith("\e]52;c;")
    dm.dispose()

  test "the keys move the focus, open, step in, close, open all and close all":
    let story = storyOf("agent-harbor-session-activity", "focused")
    let m = mountStory(story, 95, 40, dmDark)
    let focused = m.timeline.focus.val
    ck focused.len > 0
    ck m.activityKey("\e[B")              # Down
    ck m.timeline.focus.val != focused
    ck m.activityKey("\e[A")              # Up
    ck m.timeline.focus.val == focused
    ck m.activityKey("\e[C")              # Right
    ck m.timeline.isExpanded(focused)
    ck m.activityKey("\e[D")              # Left
    ck not m.timeline.isExpanded(focused)
    ck m.activityKey("\r")                # Enter
    ck m.timeline.isExpanded(focused) and m.timeline.focus.val != focused
    ck m.activityKey("+")
    ck m.timeline.expandedIds.len >= 3
    ck m.activityKey("-")
    ck m.timeline.expandedIds.len == 0
    ck m.lastOperation == "session-activity.collapse-all"
    m.dispose()
    # The same keys through a real terminal: Right opens the focused group.
    var sess = spawnStory(storybookId(section, story), 95, 40, dmDark)
    let before = sess.screenContents()
    sess.send("\e[C")
    sess.waitForText("\xE2\x96\xBE", initDuration(seconds = 10))
    ck sess.screenContents() != before
    sess.send("q")
    sess.close()

suite "CTF-P3: keys and scrolling on a real terminal":
  # The Changes panel's and the Inbox's keys (the catalogue's `changes.*`
  # and `inbox.*`, `overlay_rows`) sent to the story host in a real pty, one
  # at a time: after each, the terminal shows what the in-process drawing
  # shows after the same keys, cell for cell. Each scenario's last screen is
  # a scrolled state (with `CTF_P1B_TUI_OUT`, written as
  # `<capture id>-scrolled`, beside the first-frame captures).
  test "the keys scroll and open, and what is past the foot comes to the screen":
    let scenarios = @[
      ("agent-harbor-changes", "code-long", "sidebar", 45, 56,
       @["\e[6~", "\e[6~", "\e[6~"]),
      ("agent-harbor-changes", "spec-changes", "panel", 95, 40,
       @["\e[6~", "\e[B", "\e[B", "\r"]),
      ("agent-harbor-changes", "implementation", "sidebar", 45, 56, @["\e[6~"]),
      ("agent-harbor-inbox", "long", "sidebar", 45, 56, @["\e[6~", "\e[6~"]),
      ("agent-harbor-inbox-item", "unfamiliar", "sidebar", 45, 56, @["\e[6~"])]
    var failures: seq[string]
    var shown = 0
    for (surface, fixture, size, cols, rows, keys) in scenarios:
      let story = storyOf(surface, fixture)
      let id = storybookId(section, story)
      for mode in Modes:
        let m = mountStory(story, cols, rows, mode)
        var sess = spawnStory(id, cols, rows, mode)
        var first = true
        for key in keys:
          var before: seq[string]
          for r in 0 ..< m.rows: before.add m.canvas.grid.rowText(r)
          let moved = m.handleInput(key)
          sess.send(key)
          if moved:
            # The terminal has drawn the key's frame once it shows every row
            # the key changed in the drawing (the last non-blank row alone
            # can read the same before and after a scroll).
            var needles: seq[string]
            for r in 0 ..< m.rows:
              let t = m.canvas.grid.rowText(r)
              if t != before[r] and t.strip.len > 0: needles.add t.strip
            if needles.len == 0:
              for r in countdown(m.rows - 1, 0):
                let t = m.canvas.grid.rowText(r).strip
                if t.len > 0 and needles.len == 0: needles.add t
            for needle in needles:
              try: sess.waitForText(needle, initDuration(seconds = 10))
              except CatchableError: discard
          if first:
            # Each scenario opens with `PageDown`: where a region holds more
            # than it shows, it must have moved that region's window, or
            # nothing past the foot was reached (a terminal that agrees with
            # a drawing that never scrolled proves nothing). A story that
            # fits at its size has nothing to scroll.
            first = false
            var overflows, scrolled = false
            for region in m.p3.regions:
              if region.content > region.height: overflows = true
              if region.top > 0: scrolled = true
            if overflows and not scrolled:
              failures.add id & " @ " & size & "/" & themeOf(mode) &
                           ": the first page key scrolled no region"
        let problems = checkStory(m) & screenProblems(sess, m) &
                       changesInboxStyleProblems(m, proc(row, col: int): P3Cell =
                         let l = terminalLook(addr sess)(row, col)
                         P3Cell(rune: l.rune, fg: l.fg, bg: l.bg))
        if problems.len > 0:
          failures.add id & " @ " & size & "/" & themeOf(mode) & " after " & $keys.len &
                       " keys: " & problems.join("; ")
        else: inc shown
        if captureOut.len > 0:
          let p = ahPalette(mode)
          let capture = captureIdOf(id, size, themeOf(mode)) & "-scrolled"
          createDir(captureOut)
          writeFile(captureOut / (capture & ".svg"),
                    renderColourSvg(sess.screen, defaultFg = p.textBody, defaultBg = p.ground))
          writeFile(captureOut / (capture & ".txt"), renderPlain(sess.screen))
        sess.send("q")
        sess.close()
        m.dispose()
    if failures.len > 0: echo "  " & failures.join("\n  ")
    ck failures.len == 0
    ck shown == scenarios.len * Modes.len

suite "CTF-P1b: the terminal views share the viewmodels, not the web views":
  test "no terminal Agent Harbor view imports a web view or the web renderer":
    # The words and the palette the three front-ends share live in
    # `viewmodel/views/agent_harbor_words` and `agent_harbor_palette`, which
    # render nothing. A terminal view that imported an `isonim_*_view`
    # module, the IsoNim DSL or the web renderer would put the web's
    # rendering code in the terminal front-end's closure.
    let viewDir = root / "src" / "frontend" / "tui" / "agent_harbor"
    var scanned = 0
    var offenders: seq[string]
    for path in @[root / "src" / "frontend" / "tui" / "tests" / "apps" / (Stem & ".nim")] &
                toSeq(walkFiles(viewDir / "*.nim")):
      inc scanned
      for line in readFile(path).splitLines:
        let code = line.strip
        if not (code.startsWith("import ") or code.startsWith("from ")): continue
        for forbidden in ["views/isonim_", "isonim/dsl", "isonim/web", "isonim_gpui"]:
          if forbidden in code: offenders.add path.extractFilename & ": " & code
    ck scanned >= 7
    if offenders.len > 0: echo "  web imports:\n    " & offenders.join("\n    ")
    ck offenders.len == 0

suite "CTF-P1c D7: a tree node's counts keep their floor":
  # On a line too short for the title and the counts, the counts
  # give way down to their floor, the first count's number and its "…"
  # (`1…`), and the title gives way after that: the counts never shrink to
  # a bare "…".

  test "a tree node about 14 cells wide keeps its counts' floor":
    # The pure layout, at every width from 14 to 30 cells: the counts drawn
    # are never narrower than their floor, and at 14 cells with a long title
    # they are at it while the title is cut. (The node's `n/m` is its pie's
    # words now, so the floor is reached on a line 14 cells wide, where it
    # was reached at 20 beside `n/m`.)
    const
      title = "Route cache warmup for the importer"
      counts = "1 needs input \xC2\xB7 2 running"
    var belowFloor: seq[string]
    for width in 14 .. 30:
      let place = groupHeaderPlace(0, width, title, counts)
      if widthOf(place.countsShown) < widthOf(countsFloor(counts)):
        belowFloor.add $width & " cells: '" & place.countsShown & "'"
    ck belowFloor.len == 0
    let at14 = groupHeaderPlace(0, 14, title, counts)
    ck at14.countsShown == countsFloor(counts)
    ck at14.titleW < widthOf(title)
    # The stories, drawn 14 cells wide: every node's counts at least at
    # their floor, and some node there.
    let m = mountStory(storyOf("agent-harbor-session-list", "sidebar"), 14, 56, dmDark)
    let problems = cutTextProblems(m)
    if problems.len > 0: echo "  14 cells: ", problems.join("\n  14 cells: ")
    ck problems.len == 0
    var atFloor = 0
    for g in m.view.all("group"):
      let counts = g.first("counts")
      if counts.isNil or counts.row >= m.rows: continue
      if m.drawnText(counts).strip == countsFloor(counts.attr("counts")): inc atFloor
    ck atFloor > 0
    m.dispose()

  test "counts cut to a bare \"…\" are reported":
    let m = mountStory(storyOf("agent-harbor-session-list", "sidebar"), 20, 56, dmDark)
    ck cutTextProblems(m).len == 0
    var spoiled = false
    for g in m.view.all("group"):
      let counts = g.first("counts")
      if spoiled or counts.isNil or counts.row >= m.rows or counts.width < 2: continue
      let st = m.canvas.grid.styleAt(counts.row, counts.col)
      m.canvas.grid.paint(counts.row, counts.col, " ".repeat(counts.width - 1) & Ellipsis, st)
      spoiled = true
    ck spoiled
    ck cutTextProblems(m).join(" ").contains("below their floor")
    m.dispose()

whenEveryTestRan "every assertion ran":
  check countedAssertions == ExpectedAssertions
