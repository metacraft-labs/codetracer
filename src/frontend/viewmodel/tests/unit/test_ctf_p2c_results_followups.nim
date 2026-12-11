## CTF-P2c step 2 follow-ups (manager note 132), the rules every host
## shares, and the web view's marks for them:
##
## * **The matched-line rule** (`cut_text_rules.cutAroundMatch`, study D62):
##   a matched line of the program's text on one line, the match always
##   whole; the start kept first, then the end, then both sides cut around
##   the match; the trim rule on each side of a "…"; a cut never splits a
##   rune; a match wider than the room keeps its start.
## * **The one-line input rule** (`cut_text_rules.cutInputValue`, study D35,
##   and `cutInputValueInFace` for a proportional face): whole when it fits,
##   else cut in its middle, the start a quarter of the room between its
##   floor and its cap, a path's file name kept whole, as much of the end as
##   fits, a combining mark never left without its base.
## * **The matches drawn bold** (`agent_harbor_results_words.spansIn`): every
##   match in a cut line, case ignored and non-overlapping, as the editor's
##   one matcher (`find_match.matchesOf`) finds them.
## * **Empty providers** (D60): the providers that answered with nothing
##   are named on one quiet line, in the providers' order, and are not
##   drawn as groups.
## * **A failed provider** (D61): the summary stays in the caption role;
##   only the failed group's state is in the error role.
## * **The web view's marks**: a matched line is `data-ah-cut="match"` with
##   its match's offsets and its whole text as the tooltip; the empty line
##   follows the groups.
##
## No mocks beyond IsoNim's mock renderer (the view's DOM): the viewmodels
## are the results stories' own (`createResultsStoryVM`), over the scripted
## providers those stories use. Widths are counted in characters (one unit
## a byte of ASCII, as a terminal counts cells).

import std/[strutils, tables, unittest]
from std/unicode import runes, validateUtf8
import isonim/core/owner
import isonim/testing/mock_dom
import ../../views/[cut_text_rules, isonim_agent_harbor_results_view, ah_cut_text,
                   agent_harbor_results_words]
import ../../../stories/agent_harbor_results_stories

proc cells(t: string): int =
  ## Characters, as a terminal counts cells (every glyph here is narrow).
  for _ in t.runes: inc result

proc cut(text, match: string; room: int): string =
  let at = text.find(match)
  doAssert at >= 0
  cutAroundMatch(text, at, at + match.len, room, cells, 1)

proc collect(n: MockNode; name: string; into: var seq[MockNode]) =
  if n.attributes.hasKey(name): into.add n
  for ch in n.children: collect(ch, name, into)

proc all(n: MockNode; name: string): seq[MockNode] = collect(n, name, result)
proc attr(n: MockNode; name: string): string = n.attributes.getOrDefault(name, "")

proc withResults(fixture: string; body: proc(vm: ResultCommandsVM)) =
  createRoot proc(disposeRoot: proc()) =
    let vm = createResultsStoryVM(fixture)
    body(vm)
    vm.dispose()
    disposeRoot()

const Line = "let damage = calculate_damage(initial_shield, remaining_shield, mass);"

suite "the matched-line rule (D62)":
  test "a line that fits is whole":
    check cut("remaining_shield -= damage;", "remaining", 40) == "remaining_shield -= damage;"

  test "the start is kept first, the end cut":
    let shown = cut(Line, "damage", 30)
    check shown.startsWith("let damage")
    check shown.endsWith(CutEllipsis)
    check cells(shown) <= 30

  test "then the end is kept, the start cut":
    let shown = cut(Line, "mass", 30)
    check shown.startsWith(CutEllipsis)
    check shown.endsWith("mass);")
    check cells(shown) <= 30

  test "then both sides are cut around the match, which stays whole":
    let shown = cut(Line, "initial_shield", 26)
    check shown.startsWith(CutEllipsis) and shown.endsWith(CutEllipsis)
    check "initial_shield" in shown
    check cells(shown) <= 26

  test "the match is always whole and the trim rule holds, at every room":
    for room in 8 .. Line.len:
      for match in ["damage", "calculate_damage", "remaining_shield", "mass", "let"]:
        let shown = cut(Line, match, room)
        check cells(shown) <= room
        check not danglesAroundEllipsis(shown)
        if cells(match) + 2 <= room: check match in shown

  test "the start is kept while the match and its one … exactly fill the room":
    # 29 characters to the match's end and the "…": 30, the room. The start
    # is kept whole up to the match, and nothing of the line after it.
    check cut(Line, "calculate_damage", 30) == "let damage = calculate_damage" & CutEllipsis
    # A match that opens the line has no "…" before it, so it needs no room
    # for one: still whole at its own width and the closing "…".
    check cut(Line, "let damage = calculate_damage", 30) ==
      "let damage = calculate_damage" & CutEllipsis

  test "cut on both sides, the room around the match is shared evenly":
    # 24 of room, 16 for the match and 2 for the "…"s: 3 before it, 3 after.
    check cut(Line, "remaining_shield", 24) ==
      CutEllipsis & "d, remaining_shield, m" & CutEllipsis

  test "a match wider than the room keeps its start":
    let shown = cut(Line, "calculate_damage(initial_shield", 12)
    check shown.startsWith(CutEllipsis & "calculate")
    check cells(shown) <= 12

  test "a cut never splits a rune":
    let text = "let señal = remaining_shield — ñandú, ñandú, ñandú"
    for room in 6 .. 40:
      let at = text.find("remaining_shield")
      let shown = cutAroundMatch(text, at, at + 16, room, cells, 1)
      check shown.validateUtf8 == -1

proc cellsSansMarks(t: string): int =
  ## Cells as a terminal counts them when a combining mark (U+0300 to
  ## U+036F) has none of its own: it is drawn on the character before it.
  for r in t.runes:
    if int(r) notin 0x300 .. 0x36F: inc result

proc inputCut(value: string; room: int): string =
  ## The terminal's one-line input (`ah_tui_canvas.elideMiddle`): a cell a
  ## character, a one-cell "…", at most 8 cells of the start, never under 1.
  cutInputValue(value, room, cells, 1, 8, 1)

const Title = "Asteroid fields generated from seeds, end to end"
  ## A one-line input's value, 48 characters, no path in it.

suite "the one-line input rule (D35)":
  test "a value that fits exactly is whole; no room draws nothing":
    check inputCut("abcdef", 6) == "abcdef"
    check inputCut("abcdef", 5) == "a" & CutEllipsis & "def"
    check inputCut("abcdef", 0) == ""
    check inputCut("abcdef", -3) == ""

  test "room for the … alone draws the … alone":
    check inputCut("abcdef", 1) == CutEllipsis
    check inputCut("abcdef", 2) == "a" & CutEllipsis

  test "the start is a quarter of the room, the end all that is left":
    # 20 cells: 19 beside the "…", a quarter of them (4) for the start, and
    # the other 15 all the end's.
    let shown = inputCut(Title, 20)
    check shown == "Aste" & CutEllipsis & "eds, end to end"
    check cells(shown) == 20

  test "the start is capped at 8 cells, however wide the room":
    # 60 cells: a quarter would be 14, the cap is 8; the end takes the 51
    # cells left, so the cut still fills the room.
    let value = Title & ", then replayed frame by frame"
    let shown = inputCut(value, 60)
    check shown == "Asteroid" & CutEllipsis & value[^51 .. ^1]
    check cells(shown) == 60

  test "a path keeps its file name whole: the start gives way to it":
    # 13 cells: a quarter of 12 is 3, but `/client.py` (10) fits beside 2.
    check inputCut("docs/milestones/plan/client.py", 13) ==
      "do" & CutEllipsis & "/client.py"
    check inputCut("docs/milestones/plan/client.py", 14) ==
      "doc" & CutEllipsis & "/client.py"

  test "a combining mark is not kept without the character it is drawn on":
    # `é` written as `e` and U+0301. The end has room for the mark but not
    # for its `e`, so it keeps neither: no mark on the "…".
    let value = "abcdefghijklmno" & "e\xCC\x81" & "xyz"
    check cutInputValue(value, 5, cellsSansMarks, 1, 8, 1) == "a" & CutEllipsis & "xyz"
    check cutInputValue(value, 6, cellsSansMarks, 1, 8, 1) ==
      "a" & CutEllipsis & "e\xCC\x81xyz"

  test "in a proportional face: at most the first 8 characters, at least the first":
    # `cutInputValueInFace` measures its cap and floor in the value's own
    # characters; here one unit a character, so the same cuts as cells.
    check cutInputValueInFace(Title, 40, cells) ==
      "Asteroid" & CutEllipsis & "enerated from seeds, end to end"
    check cutInputValueInFace(Title, 4, cells) == "A" & CutEllipsis & "nd"

suite "the matches a cut line draws bold (D62)":
  # `spansIn` asks the editor's one matcher (`find_match.matchesOf`, FS-1),
  # so a row bolds what a find for the same text would highlight.
  test "every match in view, case ignored":
    check spansIn("Damage = damage * DAMAGE_FACTOR;", "damage") ==
      @[(0, 6), (9, 6), (18, 6)]

  test "matches do not overlap, in the text's order":
    check spansIn("aaaa", "aa") == @[(0, 2), (2, 2)]

  test "no needle, no match":
    check spansIn("remaining_shield", "").len == 0
    check spansIn("remaining_shield", "absent").len == 0

suite "empty providers and a failed provider (D60, D61)":
  test "the empty providers are named on one line, and are no group":
    withResults("search-failed", proc(vm: ResultCommandsVM) =
      check emptyProvidersLine(vm) == "No matches in Files"
      for g in vm.groups: check g.group.id != "files"
      check vm.headerRole == "caption"
      check vm.headerText.contains("Agent Harbor sessions failed"))
    withResults("search-no-symbols", proc(vm: ResultCommandsVM) =
      check emptyProvidersLine(vm) == "No matches in Symbols")
    withResults("search-final", proc(vm: ResultCommandsVM) =
      check emptyProvidersLine(vm) == "")

suite "the web view's marks":
  test "a matched line is cut around its match, its whole text the tooltip":
    withResults("search-final", proc(vm: ResultCommandsVM) =
      let root = renderAgentHarborResults[MockRenderer, MockNode](MockRenderer(), vm)
      var codes: seq[MockNode]
      for n in root.all(CutTextAttribute):
        if n.attr(CutTextAttribute) == CutMatchValue: codes.add n
      check codes.len > 0
      for c in codes:
        let title = c.attr("data-ah-title")
        check c.attr("title") == title
        let s = parseInt(c.attr("data-ah-match-start"))
        let e = parseInt(c.attr("data-ah-match-end"))
        check e > s
        check title[s ..< e].toLowerAscii == "shield")

  test "the empty line follows the groups":
    withResults("search-failed", proc(vm: ResultCommandsVM) =
      let root = renderAgentHarborResults[MockRenderer, MockNode](MockRenderer(), vm)
      let lines = root.all("data-ah-empty-providers")
      check lines.len == 1
      check lines[0].attr("data-ah-empty-providers") == "No matches in Files")
