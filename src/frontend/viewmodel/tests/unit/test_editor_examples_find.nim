## test_editor_examples_find.nim — what the find widget's replace row MEANS:
## `find.replace-one`,
## `find.toggle-preserve-case`, `find.replace-all` and
## `find.select-all-matches`, against VS Code's find widget
## (`findModel.ts`: `replace()`, `replaceAll()`, `selectAllMatches()`;
## `replacePattern.ts`: `buildReplaceStringWithCasePreserved`).
##
## The keys travel the way a front end sends them. `Ctrl+H` is the editor's
## own row, so it goes through `editing_core.applyKey`, which hands the
## product operation back; the widget's rows (`Ctrl+Shift+1`, `Enter` in the
## replace field, `Alt+W`, `Alt+P`, `Ctrl+Alt+Enter`, `Alt+Enter`) sit on the
## find layer the router pushes while the widget is open, so they go through
## the shipped `KeymapRouter`; either way the answer is run by
## `find_dispatch.runFind`, the one switch every native front end uses.
##
## The walk VS Code's `FindModel.replace` makes: look up the match at or
## after the selection's start; when the selection IS that match, replace it
## and select the next match after the replacement (wrapping); otherwise only
## move to it. After the last replacement the caret sits after the inserted
## text. Until 2026-12-10 a selection off the current match stepped on from
## the current match instead of from the selection.
##
## Not pinned: VS Code keeps the widget open after `Alt+Enter` and only
## gives the editor the focus; CodeTracer's session closes.

import std/[strutils, unittest]

import ../../../../common/assertion_tally
import ../../viewmodels/find_dispatch
import ../../keymap/keymap_router
import ../../keymap/layer_stack
import ../../keymap/scope_path
import ./editing_examples_support

const ExpectedAssertions = 32

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Greetings = ["hello world, Hello!",
               "hello world again",
               "Hello world again",
               "helloworld again"]
  Owner = "editor:example.nim"

type Widget = object
  ## One editor with its find widget: the document, the session and the
  ## router the widget's layer is pushed on.
  d: EditingDocument
  f: FindVM
  r: KeymapRouter

var widgetClock = 500_000'i64

proc call(): FindCall =
  widgetClock += 1_000
  FindCall(base: bkCua, owner: Owner, top: 1, leftCol: 0, nowMs: widgetClock)

proc facts(): SessionFacts =
  SessionFacts(product: pmEdit, replayLoaded: true, findWidgetVisible: true,
               editor: EditorFacts(readOnly: false, mode: emInsert))

proc fieldPath(field: string): ScopePath =
  ## Where the keyboard is: the widget's find or replace field.
  @[element(ekWindow, "window"), element(ekTab, "tab:1"), pane("editor"),
    element(ekEditor, Owner), element(ekOverlay, "find"),
    element(ekInput, field)]

proc openReplace(line, column: int): Widget =
  ## `Ctrl+H` with the caret at (line, column), then the query typed.
  result.d = docOf(bkCua, Greetings)
  result.d.placeCaret(line, column)
  result.r = initKeymapRouter(bkCua, DesktopKeys)
  let a = result.d.press("Ctrl+H")
  doAssert a.productOperation == "find.open-replace", a.productOperation
  discard runFind(result.f, result.d, a.productOperation, call())
  discard result.r.pushLayer(FindTable, Owner, "FIND")

proc key(w: var Widget; chord: string; field = "replace-query"): string =
  ## A chord pressed in one of the widget's fields: routed, then run.
  ## Returns the operation it resolved to.
  let res = w.r.route(facts(), fieldPath(field), nmNormal,
                      canonicalKeys(chord)[0], 0)
  if res.kind != erOperation: return "<" & $res.kind & ">"
  discard runFind(w.f, w.d, res.operation, call())
  res.operation

suite "find — Replace walks the matches (findModel.ts replace())":
  test "Ctrl+H seeds the word at the caret; typing the query selects the next match":
    var w = openReplace(1, 7)                 # on `world`
    ck w.f.open and w.f.replaceShown
    ck w.f.field == "world"
    discard typeFind(w.f, w.d, "hello")       # replaces the selected seed
    ck w.d.sels == @[(1, 14, 1, 19)]          # `Hello`: Match Case is off
    ck w.key("Alt+W", "find-query") == "find.toggle-whole-word"
    ck w.f.matches.len == 4                   # not the `hello` of `helloworld`

  test "Ctrl+Shift+1 / Enter replace the selected match and select the next":
    var w = openReplace(1, 7)
    discard typeFind(w.f, w.d, "hello")
    discard w.key("Alt+W", "find-query")
    w.f.focusField(ffReplace)
    discard typeFind(w.f, w.d, "hi")
    ck w.key("Ctrl+Shift+1") == "find.replace-one"
    ck w.d.textLines[0] == "hello world, hi!"
    ck w.d.sels == @[(2, 1, 2, 6)]
    ck w.key("Enter") == "find.replace-one"
    ck w.d.textLines[1] == "hi world again"
    ck w.d.sels == @[(3, 1, 3, 6)]
    discard w.key("Ctrl+Shift+1")
    ck w.d.textLines[2] == "hi world again"
    ck w.d.sels == @[(1, 1, 1, 6)]            # wrapped to the top
    discard w.key("Ctrl+Shift+1")
    ck w.d.textLines == @["hi world, hi!", "hi world again", "hi world again",
                          "helloworld again"]
    ck w.d.sels == @[(1, 3, 1, 3)]            # no match left: after `hi`

  test "off the match it only moves — to the match at or after the selection":
    var w = openReplace(1, 7)
    discard typeFind(w.f, w.d, "hello")
    discard w.key("Alt+W", "find-query")
    w.f.focusField(ffReplace)
    discard typeFind(w.f, w.d, "hi")
    w.d.placeCaret(2, 3)                      # a click inside line 2's `hello`
    discard w.key("Ctrl+Shift+1")
    ck w.d.text == Greetings.join("\n")       # nothing replaced
    ck w.d.sels == @[(3, 1, 3, 6)]            # VS Code: from the click, not (2,1)
    discard w.key("Ctrl+Shift+1")
    ck w.d.textLines[2] == "hi world again"
    ck w.d.sels == @[(1, 1, 1, 6)]

suite "find — Preserve Case and Replace All":
  test "Alt+P, then Ctrl+Alt+Enter: every match, each in its own case, one undo":
    var w = openReplace(1, 7)
    discard typeFind(w.f, w.d, "hello")
    discard w.key("Alt+W", "find-query")
    w.f.focusField(ffReplace)
    discard typeFind(w.f, w.d, "goodbye")
    ck w.key("Alt+P") == "find.toggle-preserve-case"
    ck w.key("Ctrl+Alt+Enter") == "find.replace-all"
    ck w.d.textLines == @["goodbye world, Goodbye!", "goodbye world again",
                          "Goodbye world again", "helloworld again"]
    discard w.d.press("Ctrl+Z")
    ck w.d.text == Greetings.join("\n")

  test "without Preserve Case the replacement is written as typed":
    var w = openReplace(1, 7)
    discard typeFind(w.f, w.d, "hello")
    discard w.key("Alt+W", "find-query")
    w.f.focusField(ffReplace)
    discard typeFind(w.f, w.d, "goodbye")
    discard w.key("Ctrl+Alt+Enter")
    ck w.d.textLines[0] == "goodbye world, goodbye!"
    ck w.d.textLines[2] == "goodbye world again"

  test "Preserve Case reads an all-capitals match and hyphenated parts":
    ck preserveCaseOf("HELLO", "goodbye") == "GOODBYE"
    ck preserveCaseOf("Foo-bar", "baz-qux") == "Baz-qux"

suite "find — Alt+Enter selects every match (findModel.ts selectAllMatches())":
  test "every match, in document order, the selected one the primary":
    var w = openReplace(1, 7)
    discard typeFind(w.f, w.d, "hello")       # current: `Hello` on line 1
    ck w.key("Alt+Enter", "find-query") == "find.select-all-matches"
    ck w.d.sels == @[(1, 1, 1, 6), (1, 14, 1, 19), (2, 1, 2, 6),
                     (3, 1, 3, 6), (4, 1, 4, 6)]
    ck w.d.primarySel == (1, 14, 1, 19)

  test "typing then replaces every match at once":
    var w = openReplace(2, 1)
    discard typeFind(w.f, w.d, "hello")
    discard w.key("Alt+W", "find-query")
    discard w.key("Alt+Enter", "find-query")
    ck w.d.sels.len == 4
    discard w.d.press("x")
    ck w.d.textLines == @["x world, x!", "x world again", "x world again",
                          "helloworld again"]

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
