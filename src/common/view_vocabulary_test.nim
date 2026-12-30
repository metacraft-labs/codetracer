## view_vocabulary_test.nim — PLAT-3's contract suite for the vocabulary
## itself: the closed set, the keyboard contract, the state machine, the
## portability check, the admission test and the three mapping tables.
##
## ## NO MOCKS
##
## There is no mock in this file and none is justified, because there is
## nothing to mock. `common/view_vocabulary/` imports `std/strutils`,
## `std/tables`, `std/unicode` and `common/value_presentation/vocabulary`, and
## nothing else. Every `ViewNode` below is DATA — the same object a binding
## renders — not a stand-in for a collaborator.
##
## The RENDERED half of PLAT-3's tests is
## `src/frontend/tui/tests/test_view_vocabulary_cross_medium.nim`, which
## renders one view onto isonim-tui's real widgets and onto DOM elements and
## drives both with keys. Both are required: this one can reach states no
## binding produces (a pointer-only node, a ragged table), and that one can
## prove a real widget honours the contract, which no constructed node can.
##
## ## COUNTED ASSERTIONS (Verification-Harness-Traps §4c)
##
## Every assertion goes through `ck`, and a whole-run check after the last test asserts the tally
## against a number written from a run. A branch that returned early, a loop
## that skipped an entry, or a `continue` that dropped a case cannot reach the
## end of this file with the right count.
##
## ## THE ONE ARM THAT MAY NOT RUN, AND HOW IT SAYS SO
##
## "the GPUI tag map is a faithful copy" reads `isonim-gpui`'s own source.
## `isonim-gpui` is an ADVISORY sibling of this repository
## (`scripts/require-siblings.sh`) and — measured, in
## `.github/actions/provision-repro-lock-siblings/action.yml` — is provisioned
## by NO CI job. So the arm is two-armed rather than skipped: it says NOT RUN
## by name, and the assertion tally has a declared value for each arm, so a
## silently smaller run is still caught. That is the same shape
## `value-presentation-boundary-test.sh` uses for its `nim check` arm.

import std/[algorithm, os, strutils, unittest]
import assertion_tally

import view_vocabulary
import view_vocabulary/markdown_blocks

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  ExpectedAssertionsWithGpui = 836
  ExpectedAssertionsWithoutGpui = 765
    ## Both written from a run. See the whole-run check at the end of the file.
    ##
    ## **RE-TAKEN ON 2026-09-26** (762 -> 790, 691 -> 719): the new
    ## `markdown_blocks` suite, the terminal and web mapping cases rewritten
    ## when the terminal column became complete and the web column was
    ## regraded by a browser, and nine more "a partial row says why" checks
    ## in the first mapping case. None of it is in the GPUI arm, so the arm's
    ## contribution (71) is unchanged and the second value is the first minus
    ## it — DERIVED, not measured by moving the sibling aside, because that
    ## sibling checkout is shared with concurrent work.
    ##
    ## **BOTH RE-TAKEN ON 2026-09-15 by PLAT-21** (707 -> 741, 636 -> 670),
    ## and the second one was MEASURED rather than derived from the delta: the
    ## binary was run once with `isonim-gpui/src/isonim_gpui/renderer.nim` in
    ## place and once with it moved aside, which is the only way to reach the
    ## arm on a host where the sibling IS checked out.
    ##
    ## The difference is 71: the GPUI arm contributes 72 assertions when it
    ## runs (a length check, an equality against the copy, and 35 in each
    ## direction over the tag set) and 1 when it does not.
    ##
    ## **BOTH RE-TAKEN AGAIN ON 2026-09-22 by PLAT-38** (741 -> 762, 670 ->
    ## 691), and the second was MEASURED the same way rather than derived from
    ## the delta: `isonim-gpui/src/isonim_gpui/renderer.nim` was moved aside,
    ## the binary was run, and the file was put back. The delta held at 71,
    ## which is a statement about the arm and not an input to either number.
    ## What moved: the GPUI mapping's absent set is now EMPTY (`Modal` went to
    ## `msPartial` when the renderer gained element focus) and the retired-gap
    ## register gained a case.

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

proc opt(id, label: string; disabled = false): ViewOption =
  ViewOption(id: id, label: label, disabled: disabled)

proc smallTree(): ViewNode =
  viewTreeNode("root", "locals", @[
    viewTreeNode("x", "x"),
    viewTreeNode("p", "p", @[viewTreeNode("p.y", "y")]),
    viewTreeNode("z", "z")], expanded = true)

# ---------------------------------------------------------------------------

suite "PLAT-3: the vocabulary is closed, and it is PLAT-2's enum extended":

  test "sixteen entries, spelled the way PLAT-3 spells them":
    const Plat3Vocabulary = ["Text", "Button", "Checkbox", "Toggle", "Input",
      "Select", "List", "Tree", "Table", "Tabs", "Collapsible", "Modal",
      "Menu", "ProgressIndicator", "Image", "Markdown"]
    var seen = 0
    for k in ViewKind:
      ck vocabularyName(k) in Plat3Vocabulary
      inc seen
    # THE COUNT, not "at least one" — Verification-Harness-Traps §4b. PLAT-2's
    # own version of this case asserted `== 5`; this is the same assertion
    # after the extension, which is what makes the extension visible here
    # rather than silent.
    ck seen == 16
    ck seen == Plat3Vocabulary.len

  test "PLAT-2's five are still the same five, at the same names":
    # The extension contract PLAT-2's header wrote down: "PLAT-3 adds the
    # eleven entries this module does not name, and renames nothing". If any
    # of the five had been renamed, this file would still compile — the enum
    # is one type — and this is the case that would not.
    ck vocabularyName(pkText) == "Text"
    ck vocabularyName(pkList) == "List"
    ck vocabularyName(pkTree) == "Tree"
    ck vocabularyName(pkTable) == "Table"
    ck vocabularyName(pkImage) == "Image"

  test "twelve entries are interactive and four are readings":
    ck InteractiveKinds.card == 12
    for k in ViewKind:
      ck (k in InteractiveKinds) == (keyContract(k).len > 0)
    ck pkText notin InteractiveKinds
    ck pkImage notin InteractiveKinds
    ck pkMarkdown notin InteractiveKinds
    ck pkProgressIndicator notin InteractiveKinds

  test "the vocabulary's own invariants hold":
    let problems = vocabularyInvariants()
    if problems.len > 0:
      checkpoint problems.join("\n")
    ck problems.len == 0

suite "PLAT-3: the keyboard contract":

  test "every interactive entry answers keys, and none claims Tab":
    var bindings = 0
    for k in ViewKind:
      for b in keyContract(k):
        inc bindings
        ck b.key notin {kTab, kBackTab, kNone}
        ck b.description.len > 0
        ck b.transition != trNone
    # The fingerprint. A contract that lost a binding to an editing accident
    # would otherwise pass every assertion above it.
    ck bindings == 49

  test "answersKey agrees with the contract":
    ck answersKey(pkList, kDown)
    ck answersKey(pkList, kEnter)
    ck not answersKey(pkList, kEscape)
    ck answersKey(pkModal, kEscape)
    ck not answersKey(pkText, kEnter)

  test "PageUp and PageDown are not in the vocabulary at all":
    # A page is a viewport height, which is a layout fact and a
    # medium-dependent one. Asserted as an absence from the KEY ENUM rather
    # than from the contracts, because an entry could otherwise grow one.
    var names: seq[string] = @[]
    for k in Key: names.add $k
    ck "kPageUp" notin names
    ck "kPageDown" notin names
    ck names.len == 15

suite "PLAT-3: state transitions, per entry":

  test "Button raises activate once and a disabled one raises nothing":
    let b = viewButton("b", "Apply")
    ck applyKey(b, press(kEnter)).transition == trActivate
    ck applyKey(b, press(kSpace)).transition == trActivate
    ck applyKey(b, press(kDown)).handled == false
    let d = viewButton("d", "Apply", disabled = true)
    ck applyKey(d, press(kEnter)).handled == false

  test "Checkbox and Toggle flip, and report different transitions":
    let c = viewCheckbox("c", "wrap")
    ck applyKey(c, press(kSpace)).transition == trCheck
    ck c.checked
    ck applyKey(c, press(kSpace)).transition == trUncheck
    ck not c.checked
    let t = viewToggle("t", "live")
    # THE STATE CHANGE IS THE SAME AND THE TRANSITION IS NOT, which is the
    # whole reason they are two entries: a reader has to be able to tell "I
    # have asked for this" from "this is now so".
    ck applyKey(t, press(kSpace)).transition == trOn
    ck t.checked
    ck applyKey(t, press(kSpace)).transition == trOff

  test "Input edits at a RUNE caret, not a byte one":
    let i = viewInput("i", "naïve")
    ck i.cursor == 5
    ck applyKey(i, press(kHome)).transition == trCaretHome
    ck i.cursor == 0
    ck applyKey(i, press(kRight)).transition == trCaretRight
    ck applyKey(i, press(kRight)).transition == trCaretRight
    ck i.cursor == 2
    ck applyKey(i, typeChar('X')).transition == trInsert
    ck i.text == "naXïve"
    ck i.cursor == 3
    # Backspace over the inserted X, then over `a`, then delete forward over
    # the MULTI-BYTE `ï`. A byte-indexed implementation cuts it in half here
    # and produces invalid UTF-8; this is the case that would say so.
    ck applyKey(i, press(kBackspace)).transition == trDeleteBack
    ck i.text == "naïve"
    ck applyKey(i, press(kDelete)).transition == trDeleteForward
    ck i.text == "nave"
    ck applyKey(i, press(kEnd)).transition == trCaretEnd
    ck i.cursor == 4
    ck applyKey(i, press(kRight)).handled == false
    ck applyKey(i, press(kEnter)).transition == trSubmit

  test "Select keeps the committed choice when it is dismissed":
    let s = viewSelect("s", @[opt("a", "A"), opt("b", "B"), opt("c", "C")],
                       selected = 0)
    ck applyKey(s, press(kEnter)).transition == trOpen
    ck s.open
    ck applyKey(s, press(kDown)).transition == trHighlightNext
    ck applyKey(s, press(kDown)).transition == trHighlightNext
    ck s.highlight == 2
    ck s.selected == 0
    ck applyKey(s, press(kEscape)).transition == trDismiss
    ck not s.open
    # THE ASSERTION THIS CASE EXISTS FOR. A reader who arrowed past two
    # options and pressed Escape has not chosen either, and a Select that
    # reopened on the last one they passed over would be remembering a
    # decision they declined to make.
    ck s.selected == 0
    ck s.highlight == 0
    ck applyKey(s, press(kEnter)).transition == trOpen
    ck applyKey(s, press(kDown)).transition == trHighlightNext
    ck applyKey(s, press(kEnter)).transition == trCommit
    ck s.selected == 1
    ck not s.open

  test "List motion skips disabled members and does not wrap":
    let l = viewList("l", @[opt("a", "A"), opt("b", "B", disabled = true),
                            opt("c", "C")])
    ck l.highlight == 0
    ck applyKey(l, press(kDown)).transition == trHighlightNext
    # Landed on C, not on the disabled B — a reader holding Down through a
    # list of mostly-unavailable commands would otherwise stop at the first.
    ck l.highlight == 2
    ck applyKey(l, press(kDown)).handled == false
    ck l.highlight == 2
    ck applyKey(l, press(kHome)).transition == trHighlightFirst
    ck l.highlight == 0
    ck applyKey(l, press(kEnd)).transition == trHighlightLast
    ck l.highlight == 2
    ck applyKey(l, press(kEnter)).transition == trActivate

  test "Tree cursor indexes the visible rows, and Right descends when open":
    let t = smallTree()
    ck visibleRows(t).len == 4
    ck applyKey(t, press(kDown)).transition == trCursorNext
    ck applyKey(t, press(kDown)).transition == trCursorNext
    ck t.cursor == 2
    ck applyKey(t, press(kRight)).transition == trExpand
    ck visibleRows(t).len == 5
    ck applyKey(t, press(kRight)).transition == trCursorNext
    ck t.cursor == 3
    ck applyKey(t, press(kLeft)).transition == trCursorPrev
    ck t.cursor == 2
    ck applyKey(t, press(kLeft)).transition == trCollapse
    ck visibleRows(t).len == 4
    ck applyKey(t, press(kEnd)).transition == trCursorLast
    ck t.cursor == 3
    ck applyKey(t, press(kHome)).transition == trCursorFirst
    ck t.cursor == 0

  test "a collapse that strands the cursor is reseated":
    let t = smallTree()
    t.children[1].expanded = true
    t.cursor = 4
    ck visibleRows(t).len == 5
    t.children[1].expanded = false
    # WITHOUT `reseatCursorAfterCollapse` the cursor names row 4 of a
    # four-row tree, which no medium can draw. A "collapse all" command has
    # exactly this problem and does not go through the Left key.
    reseatCursorAfterCollapse(t)
    ck t.cursor == 3
    ck visibleRows(t).len == 4

  test "Table moves in two dimensions":
    let tb = viewTable("t", @["name", "value"],
                       @[@["a", "1"], @["b", "2"], @["c", "3"]])
    ck tb.cursor == 0
    ck tb.column == 0
    ck applyKey(tb, press(kLeft)).handled == false
    ck applyKey(tb, press(kRight)).transition == trColumnNext
    ck tb.column == 1
    ck applyKey(tb, press(kRight)).handled == false
    ck applyKey(tb, press(kEnd)).transition == trCursorLast
    ck tb.cursor == 2
    ck applyKey(tb, press(kDown)).handled == false

  test "Tabs commits by moving — there is no uncommitted highlight":
    let t = viewTabs("t", @[opt("1", "Source"), opt("2", "State"),
                            opt("3", "Flow")])
    ck t.selected == 0
    ck applyKey(t, press(kRight)).transition == trHighlightNext
    ck t.selected == 1
    ck t.highlight == -1
    ck applyKey(t, press(kEnd)).transition == trHighlightLast
    ck t.selected == 2
    ck applyKey(t, press(kRight)).handled == false
    ck applyKey(t, press(kEscape)).handled == false

  test "Collapsible, Modal and Menu":
    let c = viewCollapsible("c", "Settings")
    ck applyKey(c, press(kSpace)).transition == trExpand
    ck c.expanded
    ck applyKey(c, press(kEnter)).transition == trCollapse
    let mo = viewModal("m", "Confirm")
    ck mo.open
    ck applyKey(mo, press(kEnter)).handled == false
    ck applyKey(mo, press(kEscape)).transition == trDismiss
    ck not mo.open
    # A CLOSED MODAL ANSWERS NOTHING, including Escape. A dismissed dialog
    # that kept swallowing Escape is how a front-end stops responding to its
    # own command line.
    ck applyKey(mo, press(kEscape)).handled == false
    let me = viewMenu("me", @[opt("1", "Copy"), opt("2", "Paste")])
    ck applyKey(me, press(kDown)).transition == trHighlightNext
    ck me.highlight == 1
    ck applyKey(me, press(kEnter)).transition == trActivate
    ck not me.open

  test "the four readings answer nothing at all":
    for v in [viewText("a", "hello"),
              viewImage("b", "image/png", "a chart"),
              viewMarkdown("c", "# hi"),
              viewProgress("d", 40)]:
      for k in Key:
        if k == kNone: continue
        ck applyKey(v, press(k)).handled == false

suite "PLAT-3: the vocabulary's own check rejects medium-specific escapes":

  test "a well-formed view passes, and the scan says how much it read":
    let v = viewCollapsible("panel", "Settings", @[
      viewText("t", "Hello"),
      viewCheckbox("c", "wrap"),
      viewImage("i", "image/png", "a screenshot")], expanded = true)
    let r = checkPortable(v)
    # THE POSITIVE CONTROL, first. An empty scan satisfies every "no
    # violations" assertion below it — Verification-Harness-Traps §4.
    ck r.nodesVisited == 4
    ck r.violations.len == 0
    ck isPortable(v)
    ck describeReport(r).contains("portable: 4 nodes")

  test "a scan that read nothing is NOT a pass":
    let empty = checkPortable(nil)
    ck empty.nodesVisited == 0
    ck empty.violations.len == 0
    ck not isPortable(nil)
    ck describeReport(empty).contains("read NO nodes")

  test "PLAT-9's native view is refused, and named":
    let v = viewCollapsible("panel", "Settings", @[
      viewText("t", "Hello"),
      nativeEscape("frame", "gpui", "codetracer.frameViewer")], expanded = true)
    let r = checkPortable(v)
    ck r.nodesVisited == 3
    ck r.violations.len == 1
    ck r.violations[0].kind == pvNativeEscape
    ck r.violations[0].nodeId == "frame"
    ck r.violations[0].detail.contains("gpui")
    ck r.violations[0].detail.contains("codetracer.frameViewer")
    ck not isPortable(v)
    # AND THE SAME TREE PASSES WITH THE ESCAPE REMOVED. Without this half the
    # case proves the checker says no, not that it says no TO THIS.
    let cleaned = viewCollapsible("panel", "Settings", @[
      viewText("t", "Hello")], expanded = true)
    ck isPortable(cleaned)

  test "a pointer-only control is refused — the terminal-first rule":
    let b = viewButton("b", "Apply")
    ck isPortable(b)
    b.activation = {acPointer}
    let r = checkPortable(b)
    ck r.violations.len == 1
    ck r.violations[0].kind == pvPointerOnly
    ck r.violations[0].detail.contains("no pointer")
    b.activation = {acKeyboard}
    ck isPortable(b)

  test "an actuatable reading is refused":
    let t = viewText("t", "Click here")
    ck isPortable(t)
    t.activation = {acKeyboard, acPointer}
    let r = checkPortable(t)
    ck r.violations.len == 1
    ck r.violations[0].kind == pvActuationOnReading
    ck r.violations[0].detail.contains("use a Button")

  test "an Image with no text equivalent is refused":
    let i = viewImage("i", "image/png", "")
    let r = checkPortable(i)
    ck r.nodesVisited == 1
    ck r.violations.len == 1
    ck r.violations[0].kind == pvNoTextEquivalent
    i.alt = "a flame graph"
    ck isPortable(i)

  test "an Image's picture is PNG bytes, and anything else is refused":
    # The vocabulary's picture is PNG on every medium, so a medium that
    # draws decodes one format. A JPEG's bytes under the PNG field would be
    # drawn by nobody, and the check says so by name rather than leaving it
    # to a renderer's decoder.
    let png = viewImage("p", "image/jpeg", "a screenshot",
                        picture = PngSignature & "rest")
    ck isPortable(png)
    ck png.mediaBytes == PngSignature.len + 4
    let jpeg = viewImage("j", "image/jpeg", "a screenshot",
                         picture = "\xFF\xD8\xFF\xE0rest")
    let r = checkPortable(jpeg)
    ck r.violations.len == 1
    ck r.violations[0].kind == pvStructural
    ck r.violations[0].detail.contains("not PNG")
    # No picture is a node carrying none, not a wrong one.
    ck isPortable(viewImage("n", "image/png", "nothing yet", 2048))

  test "terminal control bytes and HTML in text are both refused":
    let ansi = viewText("t", "\e[31mred\e[0m")
    let ra = checkPortable(ansi)
    ck ra.violations.len == 1
    ck ra.violations[0].kind == pvMediumMarkup
    let html = viewText("t", "<span class=\"err\">boom</span>")
    let rh = checkPortable(html)
    ck rh.violations.len == 1
    ck rh.violations[0].kind == pvMediumMarkup
    # THE BOUND, ASSERTED RATHER THAN DESCRIBED. A generic type name is not
    # markup, and a rule that rejected it would be a rule nobody could keep.
    ck isPortable(viewText("t", "Vec<T>"))
    ck isPortable(viewText("t", "HashMap<String, i32>"))
    ck isPortable(viewText("t", "a < b && b > c"))
    # And Markdown may contain inline HTML by specification, so the HTML arm
    # does not apply to it — while the ANSI arm still does.
    ck isPortable(viewMarkdown("m", "line one<br>line two"))
    ck not isPortable(viewMarkdown("m", "\e[1mbold\e[0m"))

  test "structural refusals: duplicate ids, no id, a ragged table":
    let dup = viewCollapsible("panel", "S", @[
      viewText("t", "a"), viewText("t", "b")], expanded = true)
    let rd = checkPortable(dup)
    ck rd.violations.len == 1
    ck rd.violations[0].kind == pvStructural
    ck rd.violations[0].detail.contains("more than one node")
    let noId = viewText("", "a")
    ck checkPortable(noId).violations[0].kind == pvStructural
    let ragged = viewTable("t", @["a", "b"], @[@["1", "2"], @["3"]])
    let rr = checkPortable(ragged)
    ck rr.violations.len == 1
    ck rr.violations[0].detail.contains("1 cells against 2 columns")

  test "describeViolation names the rule, the entry and the node":
    let v = nativeEscape("frame", "terminal", "ct.sourceEditor")
    let line = describeViolation(checkPortable(v).violations[0])
    ck line.startsWith("pvNativeEscape")
    ck line.contains("frame")
    ck line.contains("terminal")

suite "PLAT-3: the admission test, applied to every entry":

  test "all sixteen are admitted, and each names the front-ends that have it":
    var admitted = 0
    for k in ViewKind:
      let a = admission(k)
      ck a.admitted
      ck a.frontEnds.card > 0
      ck a.semantics.len > 40
      inc admitted
    ck admitted == 16

  test "no entry's semantics are stated in one medium's words":
    for k in ViewKind:
      let found = mediumWordsIn(semanticsOf(k))
      if found.len > 0:
        checkpoint vocabularyName(k) & ": " & found.join(", ")
      ck found.len == 0
    # THE SCAN'S OWN POSITIVE CONTROL. Sixteen sentences that contain no
    # medium word is indistinguishable from a word list that matches nothing,
    # so the list is proved live against a sentence written to trip it.
    let planted = mediumWordsIn(
      "A control the reader clicks with the mouse to redraw the terminal.")
    # TWO, not four: the scan matches WHOLE WORDS, so `clicks` is not
    # `click` and `redraw` is not `draw`. That is the cost of the fix for the
    # `transient`/`ansi` collision below, it is stated here rather than
    # discovered later, and it is the bound on this arm.
    ck planted.len == 2
    ck "click" notin planted
    ck "mouse" in planted
    ck "terminal" in planted
    ck "draw" notin planted
    # AND THE TRAP THAT WAS ACTUALLY WALKED INTO. `ansi` is a substring of
    # `transient`, which is the word `Menu`'s semantics open with; a
    # `contains` scan reported the vocabulary's own sentence as
    # medium-specific. Verification-Harness-Traps §4d, from the other side.
    ck mediumWordsIn("A transient ordered set of named actions.").len == 0

  test "half two is derived from the mappings, not restated beside them":
    for k in ViewKind:
      for fe in FrontEnd:
        ck (fe in frontEndsHaving(k)) ==
           (mappingFor(fe, k).status != msAbsent)

  test "the rejections are recorded, and each fails a stated half":
    ck Rejections.len == 8
    for r in Rejections:
      ck r.name.len > 0
      ck r.reason.len > 60
    # Two of the eight fail NEITHER half and are refused on other grounds,
    # which is the pair that says the admission test is necessary and not
    # sufficient. Asserted rather than described.
    var passBoth = 0
    for r in Rejections:
      if not r.failsMediumIndependence and not r.failsExistingFrontEnd:
        inc passBoth
    ck passBoth == 2

suite "PLAT-3: the three front-end mappings":

  test "every entry has a mapping on every front-end, with a target":
    var cells = 0
    for k in ViewKind:
      for fe in FrontEnd:
        let mp = mappingFor(fe, k)
        ck mp.target.len > 0
        # AN ABSENT OR PARTIAL MAPPING MUST SAY WHY. A status with no note is
        # a gap papered over.
        if mp.status != msComplete:
          ck mp.note.len > 40
        inc cells
    ck cells == 48

  test "the terminal is complete on all sixteen, and names what closed the two":
    var complete = 0
    var partial: seq[string] = @[]
    for k in ViewKind:
      case terminalMapping(k).status
      of msComplete: inc complete
      of msPartial: partial.add vocabularyName(k)
      of msAbsent: partial.add "ABSENT:" & vocabularyName(k)
    # **FOURTEEN UNTIL 2026-09-26**, with `Tabs` and `Menu` partial for
    # different reasons: Menu had no widget at all, and Tabs had one that
    # behaved differently (found by the cross-medium suite rather than by
    # reading the library). isonim-tui gained `MenuWidget` and
    # `TabsWidget(wraps = false)`. The notes keep the history, so a reader
    # who meets the old status elsewhere can find out what moved it.
    ck complete == 16
    ck partial.len == 0
    ck terminalMapping(pkMenu).target.contains("MenuWidget")
    ck terminalMapping(pkMenu).note.contains("NO MENU")
    ck terminalMapping(pkTabs).target.contains("wraps = false")
    ck terminalMapping(pkTabs).note.contains("WRAPS BY DEFAULT")

  test "the web is graded by what the browser does: seven complete, nine partial":
    var complete: seq[string] = @[]
    var partial: seq[string] = @[]
    for k in ViewKind:
      case webMapping(k).status
      of msComplete: complete.add vocabularyName(k)
      of msPartial: partial.add vocabularyName(k)
      of msAbsent: partial.add "ABSENT:" & vocabularyName(k)
    # **FIFTEEN COMPLETE UNTIL 2026-09-26**, graded on whether the TAG existed.
    # A real browser (`view_vocabulary_chromium_test`, native-semantics case)
    # says which of those elements ANSWER the entry's keys themselves, which
    # is what `msComplete` means. A `<ul>` answers none; a checkbox answers
    # Space and not Enter; a closed `<select>` commits on Down.
    ck complete == @["Text", "Button", "Input", "Collapsible", "Modal",
                     "ProgressIndicator", "Image"]
    ck partial == @["Checkbox", "Toggle", "Select", "List", "Tree", "Table",
                    "Tabs", "Menu", "Markdown"]
    ck webMapping(pkCheckbox).note.contains("Enter does NOT")
    ck webMapping(pkSelect).note.contains("COMMITS")
    ck webMapping(pkMarkdown).note.contains("markdown_blocks")

  test "GPUI is absent on NO entry, and every row is accounted for":
    var absent: seq[string] = @[]
    var complete: seq[string] = @[]
    var partial: seq[string] = @[]
    for k in ViewKind:
      case gpuiMapping(k).status
      of msAbsent: absent.add vocabularyName(k)
      of msComplete: complete.add vocabularyName(k)
      of msPartial: partial.add vocabularyName(k)
    # **THREE UNTIL 2026-09-15.** PLAT-3 read `Table`, `Modal` and
    # `ProgressIndicator` as absent from `tagMap` MEMBERSHIP, on the reasoning
    # that a tag outside the map "reaches a Rust classifier with no case for
    # it". PLAT-21 rendered every one of them through the real shim and read
    # the plan the Rust side builds: an unknown tag keeps its spelling and
    # classifies as `Div` — which is what `button`, `input`, `select`, `ul`
    # and `li` get, and those five are `msPartial`. Two rows moved; `Modal`
    # stayed, because what it was missing was ELEMENT FOCUS rather than a tag.
    #
    # **AND `Modal` MOVED TOO ON 2026-09-22, SO THE SET IS EMPTY.** PLAT-38
    # gave isonim-gpui element focus, a declared order and a focus TRAP, so
    # the exclusivity that entry IS is something the medium offers.
    # `vaVocabularyAbsentHere` is now a refusal no shipped manifest can
    # provoke; the consequence is stated in `Architecture/
    # Extensibility-Model.md` §3.4 rather than left to be discovered.
    #
    # An empty set is exactly what a case like this fails at (§4), so the
    # weight is on `complete` and on the count below: the `absent` list being
    # empty is asserted as a CARDINALITY, and every entry is accounted for on
    # one of the three lists.
    ck absent.len == 0
    ck complete == @["Text", "Image"]
    ck partial.len == 14
    ck absent.len + complete.len + partial.len == 16

  test "the GPUI mapping is NO LONGER derived from tag-map membership":
    # This case used to assert the implication PLAT-21 falsified — *"`Table`,
    # `Modal` and `ProgressIndicator` are absent BECAUSE their tags are not in
    # the map"*. The tag facts below are unchanged and still true; what is
    # asserted about them now is that they DO NOT decide the status, which is
    # the shape a reader of `gpuiMapping` has to carry.
    ck not gpuiKnowsTag("table")
    ck not gpuiKnowsTag("dialog")
    ck not gpuiKnowsTag("progress")
    ck not gpuiKnowsTag("a")
    ck gpuiKnowsTag("button")
    ck gpuiKnowsTag("input")
    ck gpuiKnowsTag("img")
    ck gpuiPassesThrough("span")
    ck gpuiPassesThrough("img")
    ck not gpuiPassesThrough("button")
    ck not gpuiPassesThrough("li")
    ck gpuiPassesThrough("a")
    ck not gpuiPassesThrough("small")
    ck GpuiTagMap.len == 35
    ck GpuiPassThroughTags.len == 16
    # THE IMPLICATION, DENIED: three tags outside the map, three different
    # statuses. Membership cannot be what decides it.
    ck gpuiMapping(pkTable).status == msPartial
    ck gpuiMapping(pkProgressIndicator).status == msPartial
    ck gpuiMapping(pkModal).status == msPartial

  test "the summary reports all sixteen rows":
    let s = mappingSummary()
    ck s.splitLines.len == 17     # a header plus sixteen entries
    ck s.contains("ProgressIndicator   complete   complete   partial")
    ck s.contains("Modal               complete   complete   partial")
    # THE WORD `ABSENT` IS NOT IN THE SUMMARY AT ALL any more, asserted as an
    # absence with the three positive controls above it: the summary was READ,
    # it has seventeen lines, and three rows in it are quoted by name.
    ck not s.contains("ABSENT")
    # `Menu` and `Tabs` read `partial` on the terminal until 2026-09-26; the
    # web column was regraded by a real browser the same day.
    ck s.contains("Menu                complete   partial    partial")
    ck s.contains("Tabs                complete   partial    partial")
    ck s.contains("Markdown            complete   partial    partial")
    ck s.contains("Collapsible         complete   complete   partial")
    let a = admissionSummary()
    ck a.splitLines.len == 16
    ck a.contains("Menu: ADMITTED (front-ends having it: terminal, web, gpui)")

# ---------------------------------------------------------------------------
# The cross-repository arm
# ---------------------------------------------------------------------------

proc isonimGpuiRenderer(): string =
  ## `../isonim-gpui/src/isonim_gpui/renderer.nim`, resolved from THIS source
  ## file rather than from the working directory, so the answer does not
  ## depend on where the test binary was launched from.
  currentSourcePath().parentDir.parentDir.parentDir.parentDir /
    "isonim-gpui" / "src" / "isonim_gpui" / "renderer.nim"

proc parseGpuiTagKeys(source: string): seq[string] =
  ## The keys of `const tagMap = { ... }.toTable`, read out of the source.
  var inMap = false
  for raw in source.splitLines:
    let line = raw.strip
    if not inMap:
      if line.startsWith("const tagMap"):
        inMap = true
      continue
    if line.startsWith("}.toTable"):
      break
    if not line.startsWith("\""):
      continue
    let closing = line.find('"', 1)
    if closing > 1:
      result.add line[1 ..< closing]

var gpuiArmRan = false

suite "PLAT-21: the register of GPUI gaps is well formed":

  test "every filed gap names entries and carries its measurement":
    # PLAT-21's gate is *"the count of vocabulary entries needing a
    # GPUI-specific escape is zero, or each is a named, filed vocabulary
    # defect"*. The CENSUS — which entries a real rendering actually needed an
    # escape for — is taken in
    # `src/frontend/gpui/tests/test_gpui_vocabulary_binding.nim`, because it
    # needs the renderer. What is checkable HERE, in a lane that links no
    # renderer, is that the register a gate reads cannot be satisfied by empty
    # rows (Verification-Harness-Traps §4).
    ck FiledGpuiGaps.len == 0
    var ids: seq[string] = @[]
    for g in FiledGpuiGaps:
      ck g.id.startsWith("PLAT21-VG")
      ck g.id notin ids
      ids.add g.id
      ck g.entries.len > 0
      ck g.what.len > 40
      ck g.measured.len > 40
      ck g.remedy.len > 40
    # **THIRTEEN ENTRIES UNTIL 2026-09-22, ONE UNTIL 2026-11-21, NONE NOW.**
    # PLAT-38 repaired the three gaps filed against the RENDERER, and
    # `Image`'s `picture` the one filed against the VOCABULARY; all four are
    # in `RetiredGpuiGaps`. An entry list nobody asserts is one that can
    # shrink silently, so both halves are asserted: no entry still needs an
    # escape, and every one of the sixteen is clean.
    ck entriesWithFiledGap().len == 0
    var clean: seq[ViewKind] = @[]
    for k in ViewKind:
      if gapsFor(k).len == 0: clean.add k
    ck clean.len == 16
    ck pkImage in clean
    ck pkModal in clean
    ck gapById("PLAT21-VG4").id == ""
    ck gapById("no-such-gap").id == ""

  test "the retired gaps are a register too, and the shrink is an identity":
    # **A RETIREMENT THAT DELETED THE ROW WOULD LEAVE NO RECORD THAT THE CLAIM
    # WAS EVER TRUE**, and the next reader would have to rediscover why the
    # binding is shaped the way it is. PLAT-35's rule — *"a filed gap is
    # retired when its divergence is repaired"* — is asserted here as an
    # identity over the union, so neither a gap that vanished from both
    # registers nor an id that appears in both can pass.
    #
    # The POSITIVE evidence each retirement is conditioned on is a field on
    # the row and is asserted non-empty here; that it ARRIVED is asserted by
    # the suite that can render, because `PLAT35-VG7` was retired against a
    # run in which nothing happened and two empty answers compared equal.
    ck RetiredGpuiGaps.len == 4
    var rids: seq[string] = @[]
    for g in RetiredGpuiGaps:
      ck g.id.startsWith("PLAT21-VG")
      ck g.id notin rids
      rids.add g.id
      # The three PLAT-38 closed were against the renderer; the fourth, the
      # one against the vocabulary, keeps its subject when it is retired.
      ck g.subject == (if g.id == "PLAT21-VG4": gsVocabulary else: gsRenderer)
      ck g.entries.len > 0
      ck g.what.len > 40
      ck g.repairedIn.len > 40
      ck g.evidence.len > 40
      ck isRetired(g.id)
      ck g.id notin filedGapIds()
    ck not isRetired("PLAT21-VG5")   # the negative twin on the one predicate
    ck retiredGapById("no-such-gap").id == ""
    var ever = everFiledGapIds()
    ever.sort()
    ck ever == @["PLAT21-VG1", "PLAT21-VG2", "PLAT21-VG3", "PLAT21-VG4"]
    ck retiredGapById("PLAT21-VG1").entries.len == 12
    ck retiredGapById("PLAT21-VG2").entries.len == 12
    ck retiredGapById("PLAT21-VG3").entries == @[pkModal]
    ck retiredGapById("PLAT21-VG4").entries == @[pkImage]

suite "PLAT-3: the GPUI tag table this repository copied":

  test "the copy matches isonim-gpui's own source":
    let path = isonimGpuiRenderer()
    if not fileExists(path):
      # NOT RUN, BY NAME. `isonim-gpui` is an advisory sibling and is
      # provisioned by no CI job; see this file's header. The tally in the
      # final case has a declared value for this arm not running, so a
      # silently smaller run is still caught.
      checkpoint "NOT RUN: isonim-gpui is not checked out at " & path &
        " — `repro ws enable isonim` provides it"
      ck true
    else:
      gpuiArmRan = true
      let keys = parseGpuiTagKeys(readFile(path))
      # THE POSITIVE CONTROL. A parser that matched nothing would satisfy
      # every "every tag we name is in there" assertion below.
      ck keys.len == 35
      ck keys.len == GpuiTagMap.len
      for tag in GpuiTagMap:
        ck tag in keys
      for tag in keys:
        ck tag in GpuiTagMap

suite "PLAT-3: the web's Markdown renderer (markdown_blocks)":
  # The parser the web binding renders `Markdown` with. Its agreement with
  # isonim-tui's parser is measured by the cross-medium suite, through the
  # outline each medium's RENDERING reads back as; these cases pin the
  # outline this module produces on its own, construct by construct, so a
  # disagreement there can be located.

  proc ol(src: string): seq[string] = outline(parseMdBlocks(src))

  test "headings, ATX and setext, and paragraphs":
    ck ol("# Title\n\nbody") == @["h1 Title", "p body"]
    ck ol("### Three ###") == @["h3 Three"]
    ck ol("Head\n===") == @["h1 Head"]
    ck ol("Sub\n---") == @["h2 Sub"]
    # A paragraph continues over a newline as ONE space.
    ck ol("one\ntwo") == @["p one two"]
    # `#x` is not a heading: the hashes need a space after them.
    ck ol("#x") == @["p #x"]

  test "inline structure is spelled, not flattened away":
    ck ol("a **b** *c* `d` [e](http://f)") ==
      @["p a [b:b] [i:c] [c:d] [a:http://f:e]"]
    ck ol("\\*not em\\*") == @["p *not em*"]
    ck ol("x  \ny") == @["p x\ny"]
    # An unclosed marker is text.
    ck ol("a * b") == @["p a * b"]

  test "lists nest by indentation, and an ordered list keeps its start":
    ck ol("- a\n- b\n  - c\n3. x") == @[
      "ul{", "li{", "p a", "}", "li{", "p b", "ul{", "li{", "p c", "}", "}",
      "}", "}", "ol3{", "li{", "p x", "}", "}"]

  test "code, quotes and rules":
    ck ol("```nim\necho 1\n```") == @["code nim|echo 1"]
    ck ol("para\n\n    indented") == @["p para", "code |indented"]
    ck ol("> q\n> r") == @["quote{", "p q r", "}"]
    ck ol("***") == @["hr"]

  test "only an http, https or mailto address becomes a link; any other is text":
    # Only an http, https or mailto address becomes a link; any other address
    # stays its source, as text. An address is read the way a browser reads
    # it: blanks and control characters before it dropped, a tab or line
    # break anywhere removed, the scheme in any case.
    ck ol("[e](https://f/g)") == @["p [a:https://f/g:e]"]
    ck ol("[e](http://f)") == @["p [a:http://f:e]"]
    ck ol("[e](mailto:a@b.c)") == @["p [a:mailto:a@b.c:e]"]
    ck ol("[e](HTTPS://f)") == @["p [a:HTTPS://f:e]"]
    ck ol("[e](MAILTO:a@b.c)") == @["p [a:MAILTO:a@b.c:e]"]
    ck ol("[e](http:host)") == @["p [a:http:host:e]"]
    ck ol("[e](http:\\\\host)") == @["p [a:http:\\\\host:e]"]
    for refused in ["javascript:alert(1)", "JaVaScRiPt:alert(1)",
                    "\tjavascript:alert(1)", "java\tscript:alert(1)",
                    "\x01javascript:alert(1)", "data:text/html,x",
                    "DATA:text/html,x", "file:///etc/passwd", "vbscript:x",
                    "ftp://f", "//f/g", "/a", "#top", "rel/a", "",
                    "\x00javascript:x", "\x7fjavascript:x",
                    "&#106;avascript:x", "%6aavascript:x",
                    "\\\\host\\x", "javascript\\:x", "command:x.y"]:
      let o = ol("[e](" & refused & ")")
      ck o.len == 1 and "[a:" notin o[0]
    # Blanks before the address: the parser stops at the blank, the link is
    # refused, and the source shows as text.
    ck ol("[e]( javascript:alert(1))") == @["p [e]( javascript:alert(1))"]
    ck ol("[e](javascript:x) and [f](https://g)") ==
      @["p [e](javascript:x) and [a:https://g:f]"]
    # A refused link around an allowed one, and an allowed one around a
    # refused one: each address is judged on its own.
    ck ol("[x [y](https://a) z](javascript:b)") ==
      @["p [x [a:https://a:y] z](javascript:b)"]
    ck ol("[a [b](javascript:c) d](https://e)") ==
      @["p [a:https://e:a [b](javascript:c) d]"]
    # The one rule, on its own.
    ck linkTargetAllowed("https://x") and linkTargetAllowed("http://x") and
      linkTargetAllowed("mailto:a@b") and linkTargetAllowed(" \tHtTpS://x") and
      linkTargetAllowed("\x00https://x") and linkTargetAllowed("MAILTO:a@b")
    ck not linkTargetAllowed("javascript:x") and
      not linkTargetAllowed("  JAVASCRIPT:x") and
      not linkTargetAllowed("ja\nvascript:x") and
      not linkTargetAllowed("data:x") and not linkTargetAllowed("file:x") and
      not linkTargetAllowed("httpx://x") and not linkTargetAllowed("") and
      not linkTargetAllowed("\x7fhttps://x") and
      not linkTargetAllowed("command:x") and not linkTargetAllowed("%68ttps://x")

whenEveryTestRan "every assertion above ran":
  let expected =
    if gpuiArmRan: ExpectedAssertionsWithGpui
    else: ExpectedAssertionsWithoutGpui
  # DECLARE THE TALLY TO THE LANE. `run-nim-test-lane.sh` reads `CHECKS: <n>`
  # and otherwise falls back to a `const ExpectedAssertions = <n>` it can
  # grep — this file has neither name, because its expected count is
  # two-armed, so without this line the lane counts the file as declaring
  # nothing and its own report says the case count is then the only
  # evidence. `CHECKS:` is also the better of the two: it is the RUNTIME
  # count, so it reports the arm that actually ran.
  echo "CHECKS: " & $countedAssertions
  checkpoint "gpui arm ran: " & $gpuiArmRan
  if countedAssertions != expected:
    checkpoint "assertion count is " & $countedAssertions &
      ", expected " & $expected
  check countedAssertions == expected
