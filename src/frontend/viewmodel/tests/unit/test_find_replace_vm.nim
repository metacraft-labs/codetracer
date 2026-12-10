## test_find_replace_vm.nim — the find session's replace row, Preserve Case,
## the remembered queries and the defaults (Find-And-Incremental-Search.md
## §3, VS Code's find widget; Editor-Configuration-Options.md §8.3), on the C
## and the JS backend (vm-unit and vm-unit-js).
##
## What is graded:
##
## * **Replace** (`replaceOne`): with the current match selected it is
##   replaced and the next match after the replacement made current; with the
##   selection elsewhere it only moves to the next match (VS Code's rule);
##   each replace is ONE undo step that merges with neither the typing before
##   it nor after it.
## * **Replace All** (`replaceAll`): every match — past the highlight cap and
##   within the Find in Selection scope — as ONE change: one undo restores the
##   document byte for byte.
## * **Regular-expression replacements**: `$&`, `$0`, `$1`, `$$`, `\n`, `\t`
##   (VS Code's `ReplacePattern`), over `find_match.groupsOf`.
## * **Preserve Case** (`preserveCaseOf`): VS Code's
##   `buildReplaceStringWithCasePreserved` cases, hyphen and underscore parts.
## * **History**: walked and accepted queries are remembered, a cancelled one
##   is not; Up / Down walk it and give the draft back; duplicates move to the
##   newest end; the cap holds; it survives `close` (`isClosedSession`).
## * **Defaults**: `findDefaultsFor` holds today's values per base, and a
##   caller's defaults (wrap-around off, whole word on, a smaller cap) are
##   obeyed.
## * the find layer's replace rows resolve through the shipped router.
##
## ## No mocks
## The shipped editing core, its history, the matcher and the router, over
## documents written as data. Nothing is stood in for.

import std/[strutils, unittest]
import ../../../../common/assertion_tally

import ../../editing_core
import ../../viewmodels/find_vm
import ../../keymap/keymap_router
import ../../keymap/layer_stack
import ../../keymap/scope_path

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 120

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Linux = KeyDelivery(frontEnd: feTerminal, platform: pkLinux,
                      keyProtocol: kpKitty)
  Source = "let foo = 1\n" &
           "echo foo, Foo\n" &
           "foo_bar(foo)\n"

proc docOf(model: BaseKeymap; text = Source): EditingDocument =
  initEditingDocument("main.nim", text, model)

proc selected(d: EditingDocument): tuple[a, b: int] =
  let m = d.state.selection.mainRange
  (m.rangeFrom, m.rangeTo)

proc opened(d: var EditingDocument; query: string; model = bkCua;
            defaults = findDefaultsFor(bkCua)): FindVM =
  d.moveCaretTo(0, 0)
  discard result.openFind(d, model, "e", false, fsNone, 1, 0,
                          replace = true, defaults = defaults)
  discard result.setQuery(d, query)

proc undo(d: var EditingDocument; at: int64) =
  discard d.applyNamed("undo", OpArgs(), at)

# ---------------------------------------------------------------------------

suite "defaults (Editor-Configuration-Options §8.3)":
  test "today's values, per base":
    for model in BaseKeymap:
      let x = findDefaultsFor(model)
      ck x.caseRule == caseRuleFor(model)
      ck x.wrap
      ck not x.regex and not x.wholeWord and not x.inSelection
      ck x.matchesLimit == MatchesLimit
      ck x.historyCap == DefaultFindHistoryCap
    ck DefaultFindHistoryCap == 50

  test "a caller's defaults are obeyed":
    var d = docOf(bkCua)
    var x = findDefaultsFor(bkCua)
    x.wholeWord = true
    x.matchesLimit = 2
    var f = d.opened("foo", defaults = x)
    ck d.state.search.options.wholeWord
    ck f.matches.len == 2 and f.capped
    ck f.countText(d) == "1 of 2+"
    discard f.cancel(d)

  test "wrap-around off stops at the last match":
    var d = docOf(bkCua)
    var x = findDefaultsFor(bkCua)
    x.wrap = false
    x.caseRule = fcrSensitive
    var f = d.opened("foo", defaults = x)
    let all = f.matches
    ck all.len == 4
    for i in 1 ..< all.len: discard f.step(d, true)
    ck f.current == all[^1]
    discard f.step(d, true)
    ck f.current == all[^1]                # stays: no wrap
    ck not f.wrapped
    ck d.selected == (all[^1].a, all[^1].b)
    var g = findDefaultsFor(bkCua)
    ck g.wrap
    discard f.cancel(d)

  test "in-selection on opens with the selection as the scope":
    var d = docOf(bkCua)
    var x = findDefaultsFor(bkCua)
    x.inSelection = true
    d.selectSpan(12, 26)                   # line 2
    var f: FindVM
    discard f.openFind(d, bkCua, "e", false, fsNone, 1, 0, defaults = x)
    discard f.setQuery(d, "foo")
    ck f.hasScope
    ck f.matches.len == 2                  # `foo`, `Foo`, not lines 1 / 3
    discard f.cancel(d)

suite "Replace (replaceOne)":
  test "on the current match it replaces and moves to the next":
    var d = docOf(bkCua)
    var f = d.opened("foo")
    ck f.countText(d) == "1 of 5"
    f.setReplace("bar")
    discard f.replaceOne(d, 1000)
    ck d.state.doc.startsWith("let bar = 1\n")
    ck f.countText(d) == "1 of 4"          # the next `foo`, now the first
    ck d.selected == (17, 20)
    discard f.replaceOne(d, 1001)
    ck d.state.doc == "let bar = 1\necho bar, Foo\nfoo_bar(foo)\n"
    discard f.cancel(d)

  test "off the current match it only moves (VS Code)":
    # VS Code's `FindModel.replace` looks the match up from the selection's
    # start (`_getNextMatch(selection.getStartPosition(), …)`), so after a
    # click at the top it moves to the first `foo`, not on from the current
    # one.
    var d = docOf(bkCua)
    var f = d.opened("foo")
    f.setReplace("bar")
    discard f.step(d, true)                # current: the `foo` on line 2
    d.selectSpan(0, 0)                     # the user clicked at the top
    let before = d.state.doc
    discard f.replaceOne(d, 1000)
    ck d.state.doc == before
    ck d.selected == (4, 7)                # the first `foo` at or after it
    discard f.cancel(d)

  test "each replace is one undo step, apart from typing around it":
    var d = docOf(bkCua)
    d.moveCaretTo(2, 12)
    discard d.applyNamed("insert-text", OpArgs(text: "x"), 1000)
    var f: FindVM
    discard f.openFind(d, bkCua, "e", false, fsNone, 1, 0, replace = true)
    discard f.setQuery(d, "foo")
    f.setReplace("bar")
    discard f.replaceOne(d, 1010)          # inside the grouping window
    discard f.replaceOne(d, 1020)
    discard f.accept(d)
    d.moveCaretTo(0, 0)
    discard d.applyNamed("insert-text", OpArgs(text: "y"), 1030)
    ck d.state.doc == "ylet bar = 1\necho bar, Foo\nfoo_bar(foo)x\n"
    d.undo(1040)
    ck d.state.doc == "let bar = 1\necho bar, Foo\nfoo_bar(foo)x\n"
    d.undo(1050)
    ck d.state.doc == "let bar = 1\necho foo, Foo\nfoo_bar(foo)x\n"
    d.undo(1060)
    ck d.state.doc == "let foo = 1\necho foo, Foo\nfoo_bar(foo)x\n"
    d.undo(1070)
    ck d.state.doc == Source

  test "the last match replaced leaves the caret after it":
    var d = docOf(bkCua, "a foo b")
    var f = d.opened("foo")
    f.setReplace("X")
    discard f.replaceOne(d, 1000)
    ck d.state.doc == "a X b"
    ck f.countText(d) == NoMatchesText
    ck d.selected == (3, 3)
    discard f.cancel(d)

  test "regular-expression replacements read groups ($1, $&, $$, \\n)":
    var d = docOf(bkCua, "key=val; k2=v2\n")
    var f: FindVM
    discard f.openFind(d, bkCua, "e", false, fsNone, 1, 0, replace = true)
    discard f.toggleRegex(d)
    discard f.setQuery(d, "(\\w+)=(\\w+)")
    ck f.matches.len == 2
    f.setReplace("$2:$1 [$&] $$\\t$9")
    discard f.replaceOne(d, 1000)
    ck d.state.doc == "val:key [key=val] $\t; k2=v2\n"
    f.setReplace("$0\\n")
    ck f.replaceAll(d, 1010) == 2           # `key=val` in the brackets too
    ck d.state.doc == "val:key [key=val\n] $\t; k2=v2\n\n"
    discard f.cancel(d)
    ck expandReplacement("$1$10$x\\q", "abc",
                         [MatchSpan(a: 0, b: 3), MatchSpan(a: 1, b: 2)]) ==
         "bb0$x\\q"

suite "Replace All (replaceAll)":
  test "every match, one undo":
    var d = docOf(bkCua)
    var f = d.opened("foo")
    f.setReplace("qux")
    ck f.replaceAll(d, 1000) == 5
    ck d.state.doc == "let qux = 1\necho qux, qux\nqux_bar(qux)\n"
    ck f.countText(d) == NoMatchesText
    discard f.accept(d)
    d.undo(1010)
    ck d.state.doc == Source

  test "past the highlight cap, and only in the scope":
    var big = ""
    for i in 0 ..< 20_500: big.add "ab\n"
    var d = docOf(bkCua, big)
    var f = d.opened("ab")
    ck f.capped
    f.setReplace("c")
    ck f.replaceAll(d, 1000) == 20_500
    ck d.state.doc.count("ab") == 0 and d.state.doc.count('c') == 20_500
    discard f.cancel(d)
    var e = docOf(bkCua)
    e.selectSpan(12, 26)
    var g: FindVM
    discard g.openFind(e, bkCua, "e", false, fsNone, 1, 0, replace = true)
    discard g.toggleInSelection(e)
    discard g.setQuery(e, "foo")
    g.setReplace("z")
    ck g.replaceAll(e, 1000) == 2
    ck e.state.doc == "let foo = 1\necho z, z\nfoo_bar(foo)\n"
    discard g.cancel(e)

  test "a read-only document refuses, and nothing changes":
    var d = docOf(bkCua)
    d.setReadOnly(true)
    var f = d.opened("foo")
    f.setReplace("x")
    ck f.replaceAll(d, 1000) == 0
    discard f.replaceOne(d, 1000)
    ck d.state.doc == Source
    discard f.cancel(d)

suite "Preserve Case":
  test "VS Code's cases":
    ck preserveCaseOf("abc", "Def") == "def"
    ck preserveCaseOf("ABC", "def") == "DEF"
    ck preserveCaseOf("Abc", "def") == "Def"
    ck preserveCaseOf("aBc", "Def") == "def"
    ck preserveCaseOf("aBc", "DeF") == "deF"
    ck preserveCaseOf("Foo-Bar", "newfoo-newbar") == "Newfoo-Newbar"
    ck preserveCaseOf("Foo-Bar-Abc", "newfoo-newbar") == "Newfoo-newbar"
    ck preserveCaseOf("Foo_Bar", "newfoo_newbar") == "Newfoo_Newbar"
    ck preserveCaseOf("FOO_bar", "newfoo_newbar") == "NEWFOO_newbar"
    ck preserveCaseOf("Foo-Bar_Abc", "newfoo-newbar_newabc") ==
         "Newfoo-newbar_newabc"
    ck preserveCaseOf("Éte", "été") == "Été"
    ck preserveCaseOf("", "x") == "x"
    ck preserveCaseOf("x", "") == ""

  test "the toggle shapes each replacement from its own match":
    var d = docOf(bkCua)
    var f = d.opened("foo")
    f.setReplace("qux")
    ck not f.memory.preserveCase
    f.togglePreserveCase()
    ck f.memory.preserveCase
    ck f.replaceAll(d, 1000) == 5
    ck d.state.doc == "let qux = 1\necho qux, Qux\nqux_bar(qux)\n"
    discard f.cancel(d)
    ck f.memory.preserveCase               # outlives the session

suite "the replace field":
  test "typing goes to the field that has the keyboard":
    var d = docOf(bkCua)
    var f = d.opened("fo")
    f.focusField(ffReplace)
    ck f.focus == ffReplace
    discard f.typeText(d, "ab")
    discard f.typeText(d, "c")
    f.moveFieldCursor(-1)
    discard f.deleteBackward(d)
    ck f.memory.replaceText == "ac"
    f.fieldHome()
    discard f.deleteForward(d)
    ck f.memory.replaceText == "c"
    ck f.field == "fo"                     # the query did not move
    f.focusField(ffFind)
    discard f.typeText(d, "o")
    ck f.field == "foo"
    discard f.cancel(d)
    ck f.memory.replaceText == "c"         # VS Code keeps it

  test "the replace field takes the keyboard only while shown":
    var d = docOf(bkCua)
    var f: FindVM
    discard f.openFind(d, bkCua, "e", false, fsNone, 1, 0)
    f.focusField(ffReplace)
    ck f.focus == ffFind
    discard f.cancel(d)

suite "history":
  test "walked and accepted queries are remembered; a cancel is not":
    var d = docOf(bkCua)
    var f = d.opened("foo")
    discard f.step(d, true)
    discard f.setQuery(d, "echo")
    discard f.accept(d)
    ck f.memory.history.entries == @["foo", "echo"]
    ck f.isClosedSession
    discard f.openFind(d, bkCua, "e", false, fsNone, 1, 0)
    discard f.setQuery(d, "bar")
    discard f.cancel(d)
    ck f.memory.history.entries == @["foo", "echo"]

  test "Up and Down walk it, and give the draft back":
    var d = docOf(bkCua)
    var f: FindVM
    for q in ["let", "foo", "echo"]:
      discard f.openFind(d, bkCua, "e", false, fsNone, 1, 0)
      discard f.setQuery(d, q)
      discard f.accept(d)
    discard f.openFind(d, bkCua, "e", false, fsNone, 1, 0)
    discard f.typeText(d, "ec")
    discard f.historyPrevious(d)
    ck f.field == "echo"
    ck d.state.search.pattern == "echo"    # searched as if typed
    ck f.countText(d) == "1 of 1"
    discard f.historyPrevious(d)
    ck f.field == "foo"
    discard f.historyPrevious(d)
    ck f.field == "let"
    discard f.historyPrevious(d)
    ck f.field == "let"                    # the oldest stays
    discard f.historyNext(d)
    discard f.historyNext(d)
    ck f.field == "echo"
    discard f.historyNext(d)
    ck f.field == "ec"                     # the draft
    discard f.historyNext(d)
    ck f.field == "ec"
    discard f.cancel(d)

  test "duplicates move to the newest end; the cap holds":
    var d = docOf(bkCua)
    var x = findDefaultsFor(bkCua)
    x.historyCap = 3
    var f: FindVM
    for q in ["a", "b", "c", "a", "d"]:
      discard f.openFind(d, bkCua, "e", false, fsNone, 1, 0, defaults = x)
      discard f.setQuery(d, q)
      discard f.accept(d)
    ck f.memory.history.entries == @["c", "a", "d"]
    var g: FindVM
    for i in 0 ..< 60:
      discard g.openFind(d, bkCua, "e", false, fsNone, 1, 0)
      discard g.setQuery(d, "q" & $i)
      discard g.accept(d)
    ck g.memory.history.entries.len == DefaultFindHistoryCap
    ck g.memory.history.entries[0] == "q10"

suite "select all matches":
  test "every match selected, the current one primary, the session closed":
    var d = docOf(bkCua)
    var f = d.opened("foo")
    discard f.step(d, true)
    discard f.step(d, true)
    let cur = f.current
    ck f.selectAllMatches(d) == 5
    ck d.state.selection.ranges.len == 5
    ck d.selected == (cur.a, cur.b)
    ck f.isClosedSession
    ck f.memory.history.entries == @["foo"]
    var g: FindVM
    discard g.openFind(d, bkCua, "e", false, fsNone, 1, 0)
    discard g.setQuery(d, "nothing")
    ck g.selectAllMatches(d) == 0
    ck g.open
    discard g.cancel(d)

suite "the replace rows, through the shipped router":
  proc facts(replaceFocus: bool): SessionFacts =
    SessionFacts(product: pmEdit, replayLoaded: true, findWidgetVisible: true,
                 editor: EditorFacts(readOnly: false, mode: emInsert))

  proc opOf(res: EditingResolution): string =
    if res.kind != erOperation: "<" & $res.kind & ">" else: res.operation

  test "CUA: Ctrl+Shift+1, Ctrl+Alt+Enter, Alt+Enter, Alt+P, Enter":
    let window = element(ekWindow, "window")
    let editorPath = @[window, element(ekTab, "tab:1"), pane("editor"),
                       element(ekEditor, "editor:main.nim")]
    let findPath = editorPath & @[element(ekOverlay, "find"),
                                  element(ekInput, "find-query")]
    let replacePath = editorPath & @[element(ekOverlay, "find"),
                                     element(ekInput, "replace-query")]
    var r = initKeymapRouter(bkCua, Linux)
    discard r.pushLayer(FindTable, "editor:main.nim", "FIND")
    ck r.route(facts(false), findPath, nmNormal, "Ctrl+Shift+1", 0).opOf ==
         "find.replace-one"
    ck r.route(facts(false), findPath, nmNormal, "Ctrl+Alt+Enter", 0).opOf ==
         "find.replace-all"
    ck r.route(facts(false), findPath, nmNormal, "Alt+Enter", 0).opOf ==
         "find.select-all-matches"
    ck r.route(facts(true), replacePath, nmNormal, "Alt+p", 0).opOf ==
         "find.toggle-preserve-case"
    ck r.route(facts(true), replacePath, nmNormal, "Enter", 0).opOf ==
         "find.replace-one"
    ck r.route(facts(false), findPath, nmNormal, "Enter", 0).opOf == "find.next"
    ck r.route(facts(false), findPath, nmNormal, "Up", 0).opOf ==
         "input.history-previous"
    ck r.route(facts(false), findPath, nmNormal, "Down", 0).opOf ==
         "input.history-next"
    var f: FindVM
    ck f.focusedInputId == "find-query"
    var d = docOf(bkCua)
    discard f.openFind(d, bkCua, "e", false, fsNone, 1, 0, replace = true)
    f.focusField(ffReplace)
    ck f.focusedInputId == "replace-query"
    discard f.cancel(d)

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
