## view_vocabulary_layout_questions_test.nim — PLAT-35's shared
## layout-assertion vocabulary, `view_vocabulary/layout_questions.nim`, tested
## as a value: the closed set of eight questions and its key grammar, the
## `Unanswered` sentinel and the emitted/answered distinction, every canonical
## answer spelling, the one comparator, the residual each filed gap still
## promises, and the two registers.
##
## ## WHY A FILE OF ITS OWN
##
## The cross-renderer suite (`gpui/tests/test_cross_renderer_visual_alignment.nim`)
## calls this module over CAPTURED answers, so it needs a built GPUI arm and
## recorded Electron captures before it can say anything about the module at
## all. This file needs neither: every answer below is a literal, or is built
## by the module's own formatters.
##
## ## WRITTEN AGAINST A MUTATION PASS
##
## The module had no test until this file, which was written against a
## hand-made mutation pass over it (one textual change at a time, each
## compiled and run against this file). That is why most cases are built to
## tell one decision of the module from its nearest wrong neighbour: a value
## exactly at the tolerance and one point past it, ONE field moved rather than
## three, a combined `+` cell on the side whose split is in question, a pair of
## answers whose kinds agree but arrive in different orders.
##
## ## WHAT IS ASSERTED, AND WHAT IS DELIBERATELY NOT
##
## Only what the module's doc comments, its public constants and its registers
## promise. Where a doc comment names a spelling (`pane=x,y,w,h`,
## `pane@activeIndex/tabCount`, `line:count:name=value|…`) the case pins it,
## using the module's own measured examples where it quotes one. Where a
## spelling is NOT written in a doc comment, the case either composes the
## formatter with the residual that reads its output, or expects the spelling
## the Electron extractor (`src/tests/gui/tools/layout-answers.ts`) writes from
## TypeScript: the module's header names "the canonical spelling of an answer"
## as the vocabulary the two producers share, so that file is the other half
## of the same promise rather than a second implementation of it.
##
## Not pinned, because no doc comment settles them: how the two readers recover
## from a malformed part (skip it or stop), whether a leading run of
## punctuation in a table cell yields a leading `-` (the grammar's words do not
## say), the ORDER of `answeredQuestions` and of `allGaps`, the focus-order
## residual's two-shared-panes clause, which is in the code and its failure
## message but not in the comment listing what must still hold, and the
## wording of any residual's reason: only its verdict is asserted.
##
## ## NO MOCKS, NO I/O
##
## Nothing here reads a file, the clock or the environment, and every `test`
## builds its own fixtures through the plain procs below, so each runs alone.
##
## ## COUNTED ASSERTIONS
##
## Every assertion goes through `ck`, and the whole-run check after the last
## test compares the tally with `ExpectedAssertions`, written from a run. A
## case that returned early or a loop that skipped an entry cannot reach the
## end of this file with the right count.

import std/[strutils, tables, unittest]
import assertion_tally
import view_vocabulary/layout_questions

var countedAssertions = 0
template ck(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 316

# ---------------------------------------------------------------------------
# Fixtures: plain values, built fresh by each case that uses them
# ---------------------------------------------------------------------------

proc stillHolds(q: LayoutQuestion; gpui, electron: string): bool =
  ## The residual's verdict alone. Its reason string is for a reader; a case
  ## that asserted on its wording would pin prose rather than behaviour.
  residualHolds(q, gpui, electron)[0]

proc answerSet(rows: openArray[(LayoutQuestion, string)]): LayoutAnswerSet =
  result = LayoutAnswerSet(frontEnd: "gpui", scenario: "entry-shell")
  for (q, v) in rows:
    result.answers.add LayoutAnswer(question: q, value: v, tier: ctCaptured)

proc twoPanes(dx = 0; dy = 0; dw = 0; dh = 0): string =
  ## Two panes, with the editor's rectangle moved by the given points. Each
  ## tolerance case moves ONE field, so a comparison of that field is the only
  ## thing that can grade it.
  formatPaneRectangles(@[
    PaneRect(pane: "editor", x: 20 + dx, y: 9 + dy, w: 25 + dw, h: 91 + dh),
    PaneRect(pane: "state", x: 45, y: 9, w: 55, h: 91)])

proc sharedDefaultGpui(): string =
  ## The published shared default as the module's own comment gives it at
  ## 1920x1080: columns at 20 / 25 / 55, the editor a full-height quarter
  ## (25 x 91 = 2275), the event log the full width of the 55% region at about
  ## half its height (55 x 43 = 2365) — LARGER than the editor, by design —
  ## and a file tree exactly as tall as the editor.
  formatPaneRectangles(@[
    PaneRect(pane: "fileTree", x: 0, y: 9, w: 20, h: 91),
    PaneRect(pane: "editor", x: 20, y: 9, w: 25, h: 91),
    PaneRect(pane: "eventLog", x: 45, y: 9, w: 55, h: 43),
    PaneRect(pane: "state", x: 45, y: 52, w: 55, h: 48)])

proc sharedDefaultElectron(): string =
  ## The same arrangement as the Electron arm reports it: its own pane names,
  ## the omnibox across the top, and state and calltrace stacked.
  formatPaneRectangles(@[
    PaneRect(pane: "commandPalette", x: 0, y: 0, w: 100, h: 9),
    PaneRect(pane: "filesystem", x: 0, y: 9, w: 20, h: 91),
    PaneRect(pane: "editor", x: 20, y: 9, w: 25, h: 91),
    PaneRect(pane: "eventLog", x: 45, y: 9, w: 55, h: 43),
    PaneRect(pane: "state", x: 45, y: 52, w: 55, h: 24),
    PaneRect(pane: "calltrace", x: 45, y: 76, w: 55, h: 24)])

proc isIsoDate(s: string): bool =
  ## `YYYY-MM-DD` with a month and a day that exist as numbers. A plain
  ## predicate: the case asserts its result through `ck`.
  if s.len != 10 or s[4] != '-' or s[7] != '-': return false
  for i in [0, 1, 2, 3, 5, 6, 8, 9]:
    if s[i] notin Digits: return false
  let month = parseInt(s[5 .. 6])
  let day = parseInt(s[8 .. 9])
  month in 1 .. 12 and day in 1 .. 31

const Layers = ["renderer", "front-end", "harness"]
  ## The three layers the registers' `subject` doc comments allow.

# ---------------------------------------------------------------------------
# The closed set and its key grammar
# ---------------------------------------------------------------------------

suite "PLAT-35 vocabulary: the eight questions and their keys":

  test "there are eight questions, and LayoutQuestionCount is that cardinality":
    ck LayoutQuestionCount == 8
    ck ord(high(LayoutQuestion)) + 1 == LayoutQuestionCount

  test "a key is the subject before the first comma or spaced dash, lower-cased, each run of other characters one dash":
    # The grammar applied to the enum's own display strings changes nothing:
    # they ARE canonical keys.
    for q in LayoutQuestion:
      ck canonicalQuestionKey($q) == $q
    ck canonicalQuestionKey("Pane rectangles") == "pane-rectangles"
    # Upper case is lowered, not treated as a separator.
    ck canonicalQuestionKey("Editor ROW count") == "editor-row-count"
    # A run of several non-alphanumerics is ONE dash.
    ck canonicalQuestionKey("Inline value runs / by line") ==
       "inline-value-runs-by-line"
    # Digits are alphanumerics.
    ck canonicalQuestionKey("Tier 3 answers, compared") == "tier-3-answers"
    # The explanatory tail after a comma is not part of the subject.
    ck canonicalQuestionKey(
      "Which panes are present, and their stacking/tab order") ==
      "which-panes-are-present"
    # ...nor after a spaced dash.
    ck canonicalQuestionKey("Token colour per role — as a token id") ==
       "token-colour-per-role"
    # Whichever of the two comes FIRST ends the subject: a comma before a
    # dash, and a dash before a comma.
    ck canonicalQuestionKey("Gutter marks by line, per mark — kinds only") ==
       "gutter-marks-by-line"
    ck canonicalQuestionKey("Focus order — which pane, then which") ==
       "focus-order"

  test "every question round-trips through its key, and any other text is no question":
    for q in LayoutQuestion:
      let (found, back) = questionFromKey($q)
      ck found
      ck back == q
    # A published row title goes through the grammar first.
    ck questionFromKey(canonicalQuestionKey("Text metrics per role, by bucket")) ==
       (true, lqTextMetrics)
    ck not questionFromKey("Pane rectangles")[0]
    ck not questionFromKey("")[0]
    ck not questionFromKey(Unanswered)[0]

# ---------------------------------------------------------------------------
# Unanswered, emitted and answered
# ---------------------------------------------------------------------------

suite "PLAT-35 vocabulary: a front-end that cannot answer says so":

  test "Unanswered is a non-empty ASCII sentinel in angle brackets, not the empty answer":
    ck Unanswered.len > 0
    ck Unanswered != ""
    ck '<' in Unanswered
    ck '>' in Unanswered
    var ascii = true
    for c in Unanswered:
      if ord(c) > 127: ascii = false
    ck ascii

  test "a row carrying Unanswered is emitted but not answered, and the emitted questions come back sorted":
    # Emitted out of question order, one row silent and one legitimately
    # empty (a pane with no gutter marks).
    let s = answerSet([(lqFocusOrder, "editor,state"),
                       (lqPaneRectangles, Unanswered),
                       (lqGutterMarks, "")])
    ck s.emittedQuestions == @[lqPaneRectangles, lqGutterMarks, lqFocusOrder]
    let answered = s.answeredQuestions
    ck answered.len == 2
    ck lqGutterMarks in answered
    ck lqFocusOrder in answered
    ck lqPaneRectangles notin answered

  test "answerFor finds an emitted row, and reports a question with no row as not found and Unanswered":
    let s = answerSet([(lqFocusOrder, "editor,state"),
                       (lqGutterMarks, Unanswered)])
    let (found, row) = s.answerFor(lqFocusOrder)
    ck found
    ck row.question == lqFocusOrder
    ck row.value == "editor,state"
    ck row.tier == ctCaptured
    # A silent row is still a row.
    let (silentFound, silentRow) = s.answerFor(lqGutterMarks)
    ck silentFound
    ck silentRow.value == Unanswered
    # No row at all: never confusable with a legitimate empty answer.
    let (missingFound, missing) = s.answerFor(lqTextMetrics)
    ck not missingFound
    ck missing.question == lqTextMetrics
    ck missing.value == Unanswered
    ck missing.value != ""

# ---------------------------------------------------------------------------
# The canonical answer spellings
# ---------------------------------------------------------------------------

suite "PLAT-35 vocabulary: the canonical answer spellings":

  test "pane rectangles spell pane=x,y,w,h joined by semicolons, sorted by pane id":
    let state = PaneRect(pane: "state", x: 45, y: 52, w: 55, h: 48)
    let editor = PaneRect(pane: "editor", x: 20, y: 9, w: 25, h: 91)
    ck formatPaneRectangles(@[state, editor]) ==
       "editor=20,9,25,91;state=45,52,55,48"
    # Not dependent on either renderer's traversal order.
    ck formatPaneRectangles(@[editor, state]) ==
       formatPaneRectangles(@[state, editor])
    ck formatPaneRectangles(@[]) == ""

  test "a rectangle answer reads back as the rectangles it spells, and a part that is not four numbers is no rectangle":
    let back = parsePaneRectangles(formatPaneRectangles(@[
      PaneRect(pane: "state", x: 45, y: 52, w: 55, h: 48),
      PaneRect(pane: "editor", x: 20, y: 9, w: 25, h: 91)]))
    ck back.len == 2
    if back.len == 2:
      ck back[0].pane == "editor"
      ck back[0].x == 20
      ck back[0].y == 9
      ck back[0].w == 25
      ck back[0].h == 91
      ck back[1].pane == "state"
      ck back[1].x == 45
      ck back[1].y == 52
      ck back[1].w == 55
      ck back[1].h == 48
    ck parsePaneRectangles("editor=1,2,3,4,5").len == 0
    ck parsePaneRectangles("editor=1,2,3").len == 0
    ck parsePaneRectangles("").len == 0
    ck parsePaneRectangles(Unanswered).len == 0

  test "panes present spell pane@activeIndex/tabCount in the front-end's own order":
    # The GPUI answer `PLAT35-VG5` quotes, measured 2026-09-20. Its order is
    # the stacking/tab order half of the question, so it is NOT sorted.
    ck formatPanesPresent(@[("debugControls", 0, 1), ("editor", 0, 1),
                            ("calltrace", 0, 1), ("state", 0, 2)]) ==
       "debugControls@0/1,editor@0/1,calltrace@0/1,state@0/2"
    ck formatPanesPresent(@[("state", 1, 2)]) == "state@1/2"

  test "gutter marks spell line=mark sorted by line":
    # `PLAT35-VG6`'s GPUI answer on `breakpoint-editor`.
    ck formatGutterMarks(@[(44, "execution"), (2, "breakpoint")]) ==
       "2=breakpoint;44=execution"
    ck formatGutterMarks(@[]) == ""

  test "the execution line is read out of the gutter marks, inside a combined cell too, and is -1 when no row carries it":
    ck executionLineIn(formatGutterMarks(@[(44, "execution"),
                                           (2, "breakpoint")])) == 44
    ck executionLineIn("26=breakpoint;44=execution") == 44
    # A line carrying both a stop and a breakpoint is ONE cell.
    ck executionLineIn("44=execution+breakpoint") == 44
    ck executionLineIn("44=breakpoint+execution") == 44
    ck executionLineIn("26=breakpoint") == -1
    ck executionLineIn("") == -1
    ck executionLineIn(Unanswered) == -1

  test "inline value runs spell line:count:name=value|..., sorted by line, values in drawn order":
    # The GPUI runs `PLAT35-VG9` quotes on `returned-calltrace` and
    # `continued-event-log`.
    ck formatInlineValueRuns(@[
      (113, @[("results", "05 07 2a 11 02 (5 bytes)")]),
      (110, @[("results", "@[]"), ("value", "5")])]) ==
      "110:2:results=@[]|value=5;113:1:results=05 07 2a 11 02 (5 bytes)"
    ck formatInlineValueRuns(@[(56, @[("mul", "<function mul at 0x...>")])]) ==
       "56:1:mul=<function mul at 0x...>"
    ck formatInlineValueRuns(@[]) == ""

  test "text metrics and token colours spell role=... in role order, as the Electron extractor writes them":
    # `layout-answers.ts` writes `${role}=${family}/${size}/${weight}` and
    # `${role}=${token}`, roles in this enum's order, joined by `;`.
    let paneTitle = TextMetric(role: trPaneTitle, family: fcProportional,
                               size: sbSmall, weight: wbMedium)
    let code = TextMetric(role: trEditorCode, family: fcMono, size: sbBody,
                          weight: wbRegular)
    ck formatTextMetrics(@[paneTitle, code]) ==
       "editor-code=mono/md/regular;pane-title=proportional/sm/medium"
    ck formatTextMetrics(@[code, paneTitle]) ==
       formatTextMetrics(@[paneTitle, code])
    ck formatTokenColours(@[(trValueText, "value.text.foreground"),
                            (trEditorCode, "editor.code.foreground")]) ==
       "editor-code=editor.code.foreground;value-text=value.text.foreground"
    ck formatTokenColours(@[(trEditorCode, "editor.code.foreground"),
                            (trValueText, "value.text.foreground")]) ==
       "editor-code=editor.code.foreground;value-text=value.text.foreground"

  test "focus order is the panes joined by commas in the order given":
    ck formatFocusOrder(@["editor", "state", "calltrace"]) ==
       "editor,state,calltrace"
    ck formatFocusOrder(@["calltrace", "editor"]) == "calltrace,editor"

  test "a token is published only when it is spelled exactly as in the alphabet":
    for t in DesignTokenAlphabet:
      ck tokenIsPublished(t)
    ck not tokenIsPublished("")
    ck not tokenIsPublished("editor")
    ck not tokenIsPublished("editor.code")
    ck not tokenIsPublished("editor.code.foreground.hover")
    ck not tokenIsPublished("Editor.Code.Foreground")
    ck not tokenIsPublished("#1e1e1e")

# ---------------------------------------------------------------------------
# The comparator
# ---------------------------------------------------------------------------

suite "PLAT-35 vocabulary: the one comparator":

  test "identical answers are equal, on the tolerant question too":
    for q in LayoutQuestion:
      ck compareAnswer(q, twoPanes(), twoPanes()).verdict == cvEqual

  test "one silent side is one-side-silent, two are both-silent, and an empty answer is an answer":
    for q in LayoutQuestion:
      ck compareAnswer(q, Unanswered, "").verdict == cvOneSideSilent
      ck compareAnswer(q, "", Unanswered).verdict == cvOneSideSilent
      ck compareAnswer(q, Unanswered, Unanswered).verdict == cvBothSilent
    ck compareAnswer(lqGutterMarks, "", "").verdict == cvEqual

  test "pane rectangles two points apart in any one field are within tolerance, three points apart differ":
    # Introduced at two points and never raised.
    ck PaneRectangleTolerancePp == 2
    let base = twoPanes()
    for d in [2, -2]:
      ck compareAnswer(lqPaneRectangles, base, twoPanes(dx = d)).verdict ==
         cvWithinTolerance
      ck compareAnswer(lqPaneRectangles, base, twoPanes(dy = d)).verdict ==
         cvWithinTolerance
      ck compareAnswer(lqPaneRectangles, base, twoPanes(dw = d)).verdict ==
         cvWithinTolerance
      ck compareAnswer(lqPaneRectangles, base, twoPanes(dh = d)).verdict ==
         cvWithinTolerance
    for d in [3, -3]:
      ck compareAnswer(lqPaneRectangles, base, twoPanes(dx = d)).verdict ==
         cvDiffers
      ck compareAnswer(lqPaneRectangles, base, twoPanes(dy = d)).verdict ==
         cvDiffers
      ck compareAnswer(lqPaneRectangles, base, twoPanes(dw = d)).verdict ==
         cvDiffers
      ck compareAnswer(lqPaneRectangles, base, twoPanes(dh = d)).verdict ==
         cvDiffers

  test "the tolerance compares the same panes only, and two answers with no readable rectangle are never within it":
    ck compareAnswer(lqPaneRectangles, "editor=0,0,50,100",
                     "state=0,0,50,100").verdict == cvDiffers
    ck compareAnswer(lqPaneRectangles, "editor=0,0,50,100",
                     "editor=0,0,50,100;state=50,0,50,100").verdict == cvDiffers
    # Nothing to be within two points of: two sides agreeing about nothing.
    ck compareAnswer(lqPaneRectangles, "", "editor=0,0,50").verdict == cvDiffers
    ck compareAnswer(lqPaneRectangles, "editor=0,0,50,100,1",
                     "editor=0,0,50,100,9").verdict == cvDiffers

  test "every other question is compared exactly, even over values that read as rectangles":
    let a = "editor=0,0,50,100"
    let b = "editor=0,0,51,100"
    ck compareAnswer(lqPaneRectangles, a, b).verdict == cvWithinTolerance
    for q in LayoutQuestion:
      if q != lqPaneRectangles:
        ck compareAnswer(q, a, b).verdict == cvDiffers

# ---------------------------------------------------------------------------
# What a filed gap still promises
# ---------------------------------------------------------------------------

suite "PLAT-35 vocabulary: the residual a filed gap still promises":

  test "no residual holds over a silent side":
    # The partner is the legitimate EMPTY answer, which for gutter marks would
    # otherwise agree (no marks on either side): the silence alone decides.
    ck stillHolds(lqGutterMarks, "", "")
    for q in LayoutQuestion:
      ck not stillHolds(q, Unanswered, "")
      ck not stillHolds(q, "", Unanswered)
      ck not stillHolds(q, Unanswered, Unanswered)

  test "pane rectangles: the editor is the tallest pane and the largest full-height column on the published default":
    let g = sharedDefaultGpui()
    let e = sharedDefaultElectron()
    ck stillHolds(lqPaneRectangles, g, e)
    ck stillHolds(lqPaneRectangles, e, g)
    ck stillHolds(lqPaneRectangles, g, g)

  test "pane rectangles: a taller pane, a full-height column with more area, or no editor fails":
    let e = sharedDefaultElectron()
    ck not stillHolds(lqPaneRectangles,
                      "editor=20,9,25,80;fileTree=0,9,20,91", e)
    # Two points short of the editor's height still spans the body (the
    # tolerance), so a wider column there out-areas the editor and fails...
    ck not stillHolds(lqPaneRectangles,
                      "editor=30,9,25,91;fileTree=0,9,30,89", e)
    # ...and three points short does not span it, so the same width passes.
    ck stillHolds(lqPaneRectangles,
                  "editor=30,9,25,91;fileTree=0,9,30,88", e)
    ck not stillHolds(lqPaneRectangles, "main=0,0,100,100", e)
    ck not stillHolds(lqPaneRectangles, e, "main=0,0,100,100")
    ck not stillHolds(lqPaneRectangles, "", e)

  test "panes present: editor, state and calltrace must each be on both sides":
    # `PLAT35-VG5`'s two measured answers: four GPUI panes, six Electron ones.
    let g = formatPanesPresent(@[("debugControls", 0, 1), ("editor", 0, 1),
                                 ("calltrace", 0, 1), ("state", 0, 2)])
    let e = formatPanesPresent(@[("commandPalette", 0, 1),
                                 ("filesystem", 0, 3), ("editor", 0, 1),
                                 ("state", 0, 2), ("calltrace", 0, 2),
                                 ("eventLog", 0, 2)])
    ck stillHolds(lqPanesPresent, g, e)
    let noCalltrace = formatPanesPresent(@[("editor", 0, 1), ("state", 0, 2)])
    ck not stillHolds(lqPanesPresent, g, noCalltrace)
    ck not stillHolds(lqPanesPresent, noCalltrace, e)
    ck not stillHolds(lqPanesPresent, noCalltrace, noCalltrace)
    ck not stillHolds(lqPanesPresent, "", e)

  test "editor row count: both sides drew rows, numbered ascending from line 1, one row included":
    let gpuiWindow = formatEditorRowCount(45, 1, 45)
    ck stillHolds(lqEditorRowCount, gpuiWindow, formatEditorRowCount(31, 25, 55))
    ck stillHolds(lqEditorRowCount, formatEditorRowCount(1, 7, 7), gpuiWindow)
    ck not stillHolds(lqEditorRowCount, formatEditorRowCount(0, 1, 1), gpuiWindow)
    ck not stillHolds(lqEditorRowCount, formatEditorRowCount(45, 0, 44),
                      gpuiWindow)
    ck not stillHolds(lqEditorRowCount, gpuiWindow,
                      formatEditorRowCount(10, 20, 11))
    ck not stillHolds(lqEditorRowCount, "rows=3;first=1", gpuiWindow)
    ck not stillHolds(lqEditorRowCount, "rows=x;first=1;last=2", gpuiWindow)

  test "gutter marks: the same mark kinds as a sorted multiset of atoms, whatever the lines":
    # `PLAT35-VG6`'s measured pair: different lines, the same marks.
    ck stillHolds(lqGutterMarks, "2=breakpoint;44=execution",
                  "26=breakpoint;44=execution")
    # The same kinds met in a different order along the file.
    ck stillHolds(lqGutterMarks, "2=breakpoint;44=execution",
                  "29=execution;40=breakpoint")
    # A stop and a breakpoint co-located on the GPUI side are one cell.
    ck stillHolds(lqGutterMarks, "44=execution+breakpoint",
                  "26=breakpoint;44=execution")
    ck not stillHolds(lqGutterMarks, "2=breakpoint;44=execution",
                      "44=execution")
    ck not stillHolds(lqGutterMarks, "2=breakpoint;44=execution", "")

  test "inline value runs: only the GPUI arm draws, on one line, each run naming a line, a count and a named value":
    ck stillHolds(lqInlineValueRuns, "", "")
    ck stillHolds(lqInlineValueRuns, "56:1:mul=<function mul at 0x...>", "")
    ck stillHolds(lqInlineValueRuns, "110:2:results=@[]|value=5", "")
    ck not stillHolds(lqInlineValueRuns, "", "56:1:mul=x")
    ck not stillHolds(lqInlineValueRuns, "56:1:mul=x", "57:1:mul=x")
    ck not stillHolds(lqInlineValueRuns, "56:1", "")
    ck not stillHolds(lqInlineValueRuns, "0:1:mul=x", "")
    ck not stillHolds(lqInlineValueRuns, "56:0:mul=x", "")
    ck not stillHolds(lqInlineValueRuns, "56:1:mul", "")
    ck not stillHolds(lqInlineValueRuns, "56:1:a=1;57:1:b=2", "")

  test "text metrics: the roles both answer for agree exactly, and there is at least one":
    let code = TextMetric(role: trEditorCode, family: fcMono, size: sbBody,
                          weight: wbRegular)
    let gutter = TextMetric(role: trGutterLineNumber, family: fcMono,
                            size: sbSmall, weight: wbRegular)
    let title = TextMetric(role: trPaneTitle, family: fcProportional,
                           size: sbSmall, weight: wbMedium)
    let name = TextMetric(role: trValueName, family: fcMono, size: sbBody,
                          weight: wbRegular)
    let text = TextMetric(role: trValueText, family: fcMono, size: sbBody,
                          weight: wbRegular)
    # The GPUI side declares fewer roles; the three it shares agree.
    let g = formatTextMetrics(@[code, gutter, title])
    let e = formatTextMetrics(@[code, gutter, title, name, text])
    ck stillHolds(lqTextMetrics, g, e)
    var largerCode = code
    largerCode.size = sbLarge
    ck not stillHolds(lqTextMetrics, g,
                      formatTextMetrics(@[largerCode, gutter, title, name,
                                          text]))
    ck not stillHolds(lqTextMetrics, formatTextMetrics(@[code]),
                      formatTextMetrics(@[text]))

  test "token colours: every token published, the shared roles agree, and there are at least two":
    let g = "editor-code=editor.code.foreground;" &
            "gutter-line-number=editor.lineNumber.foreground"
    let e = g & ";pane-title=pane.title.foreground"
    ck stillHolds(lqTokenColour, g, e)
    # Neither set need contain the other: GPUI answers value-text here and
    # Electron answers pane-title.
    ck stillHolds(lqTokenColour, g & ";value-text=value.text.foreground", e)
    # An unpublished token on a role only ONE side answers, so no
    # disagreement can be what fails it.
    ck not stillHolds(lqTokenColour, g & ";value-text=#c0c0c0", e)
    ck not stillHolds(lqTokenColour, g, g & ";pane-title=#ffffff")
    ck not stillHolds(lqTokenColour, g & ";value-text=value.text", e)
    # Exactly one shared role is not enough.
    ck not stillHolds(lqTokenColour, "editor-code=editor.code.foreground",
                      "editor-code=editor.code.foreground;" &
                      "pane-title=pane.title.foreground")
    # A shared role resolved to a different (published) token.
    ck not stillHolds(lqTokenColour, g,
                      "editor-code=editor.executionLine.background;" &
                      "gutter-line-number=editor.lineNumber.foreground")
    ck not stillHolds(lqTokenColour, "", e)

  test "focus order: both reach the editor and the GPUI order repeats nothing, whatever order each walks":
    # Different pane sets AND a different relative order of state and
    # calltrace, which `PLAT35-VG5` explains and this residual must accept.
    let g = formatFocusOrder(@["fileTree", "editor", "state", "calltrace"])
    let e = formatFocusOrder(@["filesystem", "editor", "calltrace", "state",
                               "eventLog"])
    ck stillHolds(lqFocusOrder, g, e)
    ck stillHolds(lqFocusOrder, e, g)
    # The residual's comment says NEITHER order may repeat a pane, but its
    # code checks only the GPUI order. Only that half is asserted here; the
    # Electron half is pinned neither way.
    ck not stillHolds(lqFocusOrder, "editor,state,editor", "editor,state")
    ck not stillHolds(lqFocusOrder, "editor,state,calltrace", "state,calltrace")
    ck not stillHolds(lqFocusOrder, "state,calltrace", "editor,state,calltrace")

# ---------------------------------------------------------------------------
# The registers
# ---------------------------------------------------------------------------

suite "PLAT-35 vocabulary: the filed gaps and product defects":

  test "every product defect is filed under its own id, with a layer, an owner that is not a layer, and an ISO review date":
    let register = productDefectRegister()
    for id in ProductDefectId:
      let d = register[id]
      ck d.id == id
      ck d.subject in Layers
      ck d.owner.len > 0
      ck d.owner notin Layers
      ck isIsoDate(d.reviewBy)
      ck d.measurement.len > 0
      ck "investigate" notin d.remedy.toLowerAscii()

  test "every gap id is filed exactly once, under the question it names":
    var filed: set[VisualGapId] = {}
    var entries = 0
    for q, gaps in gapRegister():
      for g in gaps:
        inc entries
        ck g.question == q
        ck g.id notin filed
        filed.incl g.id
        ck g.subject in Layers
        ck "investigate" notin g.remedy.toLowerAscii()
    ck entries == ord(high(VisualGapId)) + 1
    ck filed == {low(VisualGapId) .. high(VisualGapId)}
    let all = allGaps()
    ck all.len == entries
    var listed: set[VisualGapId] = {}
    for g in all: listed.incl g.id
    ck listed == filed

whenEveryTestRan "every assertion above ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
