## test_find_dispatch.nim — the in-document find's shared dispatch
## (`viewmodels/find_dispatch.nim`, Find-And-Incremental-Search.md §3, §4):
## the operation switch GPUI's window and zgui's editor both run, driven here
## the way they drive it — a key routed through the shipped router, the find
## layer synced before every key, the answer applied — with no window.
##
## What is graded:
##
## * **opening**: CUA's `Ctrl+F` seeds from the word at the caret, Vim's `/`
##   opens empty; the outcome asks for the find layer, and `syncFindLayer`
##   pushes it, owned by the editor;
## * **typing**: every character selects the first match at or after the
##   origin, as `nextMatchOf` from the origin says (FS-3);
## * **the walk**: `Enter` / `F3` step and wrap; with the session closed,
##   `F3` walks the last pattern, Vim's `n` reports `E35` with none;
## * **the toggles**: `Alt+c`, `Alt+w`, `Alt+r`, `Alt+l` through the router,
##   and Find in Selection with nothing selected says so;
## * **leaving**: a cancel restores every range of the selection and answers
##   the origin's top and left column for the view; an accept keeps the
##   match, and under a modal base starts browsing, whose `n` walks on;
## * **the field**: its `input.*` operations, the paste of the first line
##   only, and CUA's `Escape` keeping the match where Vim's cancels;
## * **the replace row**: CUA's `Ctrl+H` and Emacs's `Alt+%`; Replace,
##   Replace All, Preserve Case; and the replace field's own `Enter` under
##   Emacs replacing one, where the find field's commit still accepts;
## * **CUA `Ctrl+F3`**: the selection-match launcher;
## * **the bounded scan**: `findScanFrame` finishes a count the keystroke
##   left partial, and is a no-op with the session closed.
##
## ## No mocks
## The shipped editing core, find session, bases and router, over documents
## written as data. The clock is a counter (`Host.now`), advanced by each key:
## fake time, so no chord timeout can depend on the machine's speed. The
## clipboard is a string the test passes, as a front-end passes its own.

import std/[strutils, unittest]
import ../../../../common/assertion_tally

import ../../editing_core
import ../../viewmodels/find_dispatch
import ../../keymap/keymap_router
import ../../keymap/layer_stack
import ../../keymap/scope_path
import ../../keymap/operation_catalogue

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 159

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Linux = KeyDelivery(frontEnd: feTerminal, platform: pkLinux,
                      keyProtocol: kpKitty)
  Source = "def foo():\n" &
           "    foo_bar = foo + 1\n" &
           "    return Foo\n" &
           "foo\n" &
           "café foo, foobar; foo\n"
  Owner = "editor:main.py"
  AltPercent = "Shift+Alt+5"
    ## Emacs's `Alt+%` as a front-end delivers it: `chordName`'s one
    ## spelling folds the shifted `%` back to its key plus Shift.

let
  Window = element(ekWindow, "window")
  Tab = element(ekTab, "tab:1")
  EditorPath = @[Window, Tab, pane("editor"), element(ekEditor, Owner)]

type
  Host = object
    ## What a front-end holds: the session, the document, the router, the
    ## browsing flag and its view — and what the last key's outcome asked.
    base: BaseKeymap
    f: FindVM
    d: EditingDocument
    router: KeymapRouter
    browsing: bool
    top, left: int
    now: int64
    last: FindOutcome
    unrouted: seq[string]

proc hostOf(base: BaseKeymap; text = Source): Host =
  Host(base: base, d: initEditingDocument("main.py", text, base),
       router: initKeymapRouter(base, Linux), top: 1, left: 0, now: 1_000)

proc facts(h: Host): SessionFacts =
  SessionFacts(product: pmEdit, replayLoaded: true,
               findWidgetVisible: h.f.open,
               editor: editorFactsOf(h.d.state, false))

proc apply(h: var Host; o: FindOutcome) =
  ## The front-end's half: the browsing flag, the view moved to a reveal or
  ## back to the origin.
  h.last = o
  applyBrowsing(h.browsing, o.browsing)
  if o.restoreOrigin:
    h.top = o.originTop
    h.left = o.originLeft
  elif o.reveal.line > 0:
    h.top = revealTop(h.top, 10, o.reveal.line)

proc key(h: var Host; name: string; clipboard = "") =
  ## One key, as GPUI's window routes it: the layer synced, the key resolved
  ## at the focused path, the operation handed to the shared dispatch.
  discard h.router.syncFindLayer(h.f)
  h.now += 40
  let path = if h.f.open: EditorPath & @[element(ekOverlay, "find"),
                                        element(ekInput, h.f.focusedInputId)]
             else: EditorPath
  let mode = if h.browsing and not h.f.open: nmSearch else: nmNormal
  let res = h.router.route(h.facts, path, mode, name, h.now)
  case res.kind
  of erOperation:
    if res.operation.startsWith("find."):
      h.apply(h.f.runFind(h.d, res.operation,
                          FindCall(base: h.base, owner: Owner, top: h.top,
                                   leftCol: h.left, nowMs: h.now)))
    elif res.operation.startsWith("input.") and h.f.open:
      h.apply(h.f.runFindField(h.d, res.operation, h.base, clipboard, h.now))
    else:
      if res.operation != "modal.return-to-normal": h.browsing = false
      h.unrouted.add res.operation
  of erCharacter:
    if h.f.open: h.apply(h.f.typeFind(h.d, res.character))
    else: h.unrouted.add "char:" & res.character
  else:
    h.unrouted.add "<" & $res.kind & ">"
  if h.unrouted.len > 0: checkpoint name & " left unrouted: " & $h.unrouted
  discard h.router.syncFindLayer(h.f)

proc typeKeys(h: var Host; text: string) =
  for ch in text: h.key($ch)

proc selected(d: EditingDocument): tuple[a, b: int] =
  let m = d.state.selection.mainRange
  (m.rangeFrom, m.rangeTo)

proc findLayers(h: Host): int =
  for l in h.router.stack.layers:
    if l.table == FindTable:
      inc result
      check l.owner == Owner

# ---------------------------------------------------------------------------

suite "opening":
  test "CUA Ctrl+f seeds from the word at the caret and asks for the layer":
    var h = hostOf(bkCua)
    h.d.moveCaretTo(3, 1)                           # inside the lone `foo`
    h.key("Ctrl+f")
    ck h.f.open
    ck h.last.handled
    ck h.last.layer == flcPush
    ck h.findLayers == 1
    ck h.f.field == "foo"
    ck h.f.fieldSelected
    ck h.d.state.search.pattern == "foo"
    ck not h.browsing
    ck h.f.countText(h.d).endsWith(" of 8")
    # Opening does not move the caret.
    ck h.d.selected == (h.d.state.doc.find("\nfoo\n") + 2,
                        h.d.state.doc.find("\nfoo\n") + 2)

  test "Vim `/` opens empty":
    var h = hostOf(bkVim)
    h.d.moveCaretTo(1, 4)
    h.key("/")
    ck h.f.open
    ck h.f.field == ""
    ck h.last.layer == flcPush
    ck h.findLayers == 1
    ck seedFor(bkVim) == fsNone and seedFor(bkCua) == fsSelectionOrWord

  test "with the session already open, a second open asks for no new layer":
    var h = hostOf(bkCua)
    h.key("Ctrl+f")
    h.key("Ctrl+f")
    ck h.last.layer == flcNone
    ck h.findLayers == 1

suite "typing and the walk":
  test "each character selects the first match at or after the origin":
    for base in [bkCua, bkVim]:
      var h = hostOf(base)
      h.d.moveCaretTo(2, 4)                         # `return`
      let origin = h.d.state.selection.mainRange.head
      h.key(if base == bkCua: "Ctrl+f" else: "/")
      var typed = ""
      for ch in "foo":
        typed.add ch
        h.key($ch)
        ck h.last.handled
        ck h.d.state.search.pattern == typed
        let w = nextMatchOf(Source, typed, h.d.state.search.options, origin,
                            forward = true)
        if base == bkCua: ck h.d.selected == (w.span.a, w.span.b)
        else: ck h.d.selected == (w.span.a, w.span.a)   # Vim's caret
      ck h.unrouted.len == 0

  test "CUA Enter steps and wraps; the reveal moves the view":
    var h = hostOf(bkCua)
    h.d.moveCaretTo(4, 0)
    h.key("Ctrl+f")
    h.typeKeys("foo")
    ck h.f.countText(h.d) == "6 of 8"
    for _ in 0 ..< 2: h.key("Enter")
    ck h.f.countText(h.d) == "8 of 8"
    ck not h.f.wrapped
    h.key("Enter")
    ck h.f.wrapped
    ck h.f.countText(h.d) == "1 of 8"
    ck h.last.reveal.line == 1
    h.key("Shift+Enter")
    ck h.f.countText(h.d) == "8 of 8"
    ck h.last.reveal.line == 5

  test "the toggles through the router":
    var h = hostOf(bkCua)
    h.key("Ctrl+f")
    h.typeKeys("foo")
    ck h.f.countText(h.d).endsWith(" of 8")
    h.key("Alt+c")
    ck h.d.state.search.options.caseSensitive
    ck h.f.countText(h.d).endsWith(" of 7")
    h.key("Alt+w")
    ck h.d.state.search.options.wholeWord
    ck h.f.countText(h.d).endsWith(" of 5")
    h.key("Alt+w")
    h.key("Alt+r")
    ck h.d.state.search.options.regex
    h.key("Backspace")
    h.typeKeys("o+")
    ck h.d.state.search.pattern == "foo+"
    ck h.f.countText(h.d).endsWith(" of 7")

  test "Find in Selection with nothing selected stays off and says so":
    var h = hostOf(bkVim)
    h.d.moveCaretTo(1, 2)
    h.key("/")
    let o = h.f.runFind(h.d, "find.toggle-in-selection",
                        FindCall(base: bkVim, owner: Owner))
    ck o.handled and o.open
    ck not h.f.hasScope
    ck o.message == NoSelectionScopeText

  test "Find in Selection confines the walk to the selection":
    var h = hostOf(bkCua)
    h.d.selectSpan(11, 31)                          # line 2
    h.key("Ctrl+f")
    h.key("Alt+l")
    ck h.f.hasScope
    ck h.last.message == ""
    h.key("Backspace")
    h.typeKeys("foo")
    ck h.f.countText(h.d) == "1 of 2"
    h.key("Enter")
    ck h.f.countText(h.d) == "2 of 2"
    h.key("Enter")
    ck h.f.countText(h.d) == "1 of 2" and h.f.wrapped

suite "leaving":
  test "a cancel restores every range and answers the origin's view":
    var h = hostOf(bkVim)
    h.d.state.selection = editorSelection([spanRange(0, 3), caret(20)], 1)
    let before = h.d.state.selection
    h.top = 7
    h.left = 5
    h.key("/")
    h.typeKeys("foo")
    for _ in 0 ..< 3:
      discard h.f.runFind(h.d, "find.next", FindCall(base: bkVim, owner: Owner))
    h.top = 40                                      # the view followed
    h.left = 0
    h.key("Esc")
    ck not h.f.open
    ck h.last.restoreOrigin
    ck h.last.layer == flcPop
    ck h.findLayers == 0
    ck h.d.state.selection == before
    ck (h.top, h.left) == (7, 5)
    ck not h.browsing
    ck h.d.state.search.pattern == "foo"

  test "Vim Enter accepts and browses; the closed walk goes on from the match":
    var h = hostOf(bkVim)
    h.d.moveCaretTo(0, 0)
    h.key("/")
    h.typeKeys("foo")
    let first = h.d.selected
    h.key("Enter")
    ck not h.f.open
    ck h.last.browsing == fbcStart
    ck h.browsing
    ck h.findLayers == 0
    ck h.d.selected == first
    # Browsing's `n` is the editor's own walk over the same pattern store;
    # the dispatch's closed `find.next` walks it the same way.
    let o = h.f.runFind(h.d, "find.next", FindCall(base: bkVim, owner: Owner))
    ck o.handled and not o.open and o.layer == flcNone
    ck o.message == ""
    ck h.d.selected.a > first.a
    ck o.browsing == fbcKeep

  test "CUA Escape closes and keeps the match; browsing never starts":
    var h = hostOf(bkCua)
    h.d.moveCaretTo(0, 0)
    h.key("Ctrl+f")
    h.key("Backspace")
    h.typeKeys("return")
    let kept = h.d.selected
    h.key("Esc")
    ck not h.f.open
    ck h.d.selected == kept
    ck not h.browsing
    ck h.last.layer == flcPop
    ck h.findLayers == 0

suite "CUA follows VS Code (OQ-F8)":
  # VS Code at microsoft/vscode 856141378e: `Escape` is
  # `closeFindWidget` (findController.ts:246, bound at :1071), which hides
  # the widget and leaves the selection where it is; `Enter` in the field is
  # `NextMatchFindAction` (:777); a query with no match moves nothing
  # (findModel.ts `_moveToNextMatch`, :384, returns on no match).

  test "Escape keeps the current match, and Enter walks on first":
    var h = hostOf(bkCua)
    h.d.moveCaretTo(0, 0)
    h.key("Ctrl+f")
    h.key("Backspace")
    h.typeKeys("foo")
    let first = h.d.selected
    h.key("Enter")
    let second = h.d.selected
    ck second.a > first.a
    ck h.f.open                                     # Enter walks, stays open
    h.key("Esc")
    ck not h.f.open
    ck h.d.selected == second

  test "a query with no match leaves the selection on the last match":
    var h = hostOf(bkCua)
    h.d.moveCaretTo(0, 0)
    h.key("Ctrl+f")
    h.key("Backspace")
    h.typeKeys("foo")
    let onMatch = h.d.selected
    ck onMatch.b > onMatch.a
    h.typeKeys("zz")
    ck h.f.countText(h.d) == NoMatchesText
    ck h.d.selected == onMatch
    h.key("Esc")
    ck h.d.selected == onMatch
    # Vim's incsearch puts the origin back instead.
    var v = hostOf(bkVim)
    v.d.moveCaretTo(0, 0)
    let origin = v.d.state.selection
    v.key("/")
    v.typeKeys("foo")
    ck v.d.state.selection != origin
    v.typeKeys("zz")
    ck v.d.state.selection == origin

  test "Escape on an empty field only closes; Vim's empty Enter reuses the pattern":
    var h = hostOf(bkCua)
    h.d.moveCaretTo(0, 0)
    h.key("Ctrl+f")
    h.key("Backspace")
    h.typeKeys("return")
    h.key("Esc")
    let kept = h.d.selected
    h.d.moveCaretTo(0, 0)
    let at = h.d.selected
    h.key("Ctrl+f")
    h.key("Backspace")
    ck h.f.field == ""
    h.key("Esc")
    ck not h.f.open
    ck h.d.selected == at                           # not walked to `return`
    ck kept != at
    var v = hostOf(bkVim)
    v.d.moveCaretTo(0, 0)
    v.key("/")
    v.typeKeys("return")
    v.key("Enter")
    v.d.moveCaretTo(0, 0)
    v.key("/")
    v.key("Enter")                                  # `/<CR>`: the last pattern
    ck v.d.state.selection.mainRange.head == Source.find("return")

suite "the closed walk and the launchers":
  test "Vim's closed `n` with no pattern says E35":
    var h = hostOf(bkVim)
    let o = h.f.runFind(h.d, "find.next", FindCall(base: bkVim, owner: Owner))
    ck o.handled
    ck o.message == NoPreviousPatternText
    ck o.reveal.line == 0

  test "CUA F3 after the widget closed walks the last pattern":
    var h = hostOf(bkCua)
    h.d.moveCaretTo(0, 0)
    h.key("Ctrl+f")
    h.key("Backspace")
    h.typeKeys("foo")
    h.key("Esc")
    h.d.moveCaretTo(3, 0)
    h.key("F3")
    ck not h.f.open
    let lone = Source.find("\nfoo\n") + 1
    ck h.d.selected.a > lone
    ck h.last.message == ""

  test "CUA F3 with no pattern seeds from the word at the caret":
    var h = hostOf(bkCua, "abc x abc\n")
    h.key("F3")
    ck h.d.state.search.pattern == "abc"
    ck h.d.selected == (6, 9)

  test "CUA Ctrl+F3 launches on the word, whole word":
    var h = hostOf(bkCua, "foo foobar x foo\n")
    h.d.moveCaretTo(0, 1)
    h.key("Ctrl+F3")
    ck h.last.handled
    ck h.d.selected == (13, 16)
    ck h.d.state.search.options.wholeWord
    # With a selection, literally: `foo` of `foobar`, going back.
    h.key("Ctrl+Shift+F3")
    ck h.d.selected == (4, 7)
    ck not h.d.state.search.options.wholeWord

suite "the field":
  test "editing operations, and a paste of the first line only":
    var h = hostOf(bkCua)
    h.d.moveCaretTo(0, 0)
    h.key("Ctrl+f")                                 # seeded `def`, selected
    h.key("Backspace")
    ck h.f.field == ""
    let o = h.f.runFindField(h.d, "input.paste", bkCua, "foo\nbar")
    ck o.handled
    ck h.f.field == "foo"
    discard h.f.runFindField(h.d, "input.move-start", bkCua)
    ck h.f.cursor == 0
    discard h.f.runFindField(h.d, "input.delete-forward", bkCua)
    ck h.f.field == "oo"
    discard h.f.runFindField(h.d, "input.move-end", bkCua)
    ck h.f.cursor == 2
    discard h.f.runFindField(h.d, "input.move-left", bkCua)
    ck h.f.cursor == 1
    discard h.f.runFindField(h.d, "input.move-right", bkCua)
    ck h.f.cursor == 2
    ck not h.f.runFindField(h.d, "input.select-all-of-nothing", bkCua).handled

  test "the field's commit and cancel by base":
    var h = hostOf(bkVim)
    h.d.moveCaretTo(0, 0)
    let origin = h.d.state.selection
    h.key("/")
    h.typeKeys("foo")
    let c = h.f.runFindField(h.d, "input.cancel", bkVim)
    ck not h.f.open and c.layer == flcPop and c.browsing == fbcEnd
    ck h.d.state.selection == origin
    var u = hostOf(bkCua)
    u.d.moveCaretTo(0, 0)
    u.key("Ctrl+f")
    u.key("Backspace")
    u.typeKeys("return")
    let kept = u.d.selected
    let k = u.f.runFindField(u.d, "input.cancel", bkCua)
    ck not u.f.open and k.browsing == fbcKeep
    ck u.d.selected == kept
    var m = hostOf(bkKakoune)
    m.key("/")
    m.typeKeys("foo")
    ck m.f.runFindField(m.d, "input.commit", bkKakoune).browsing == fbcStart

  test "typing with the session closed is not the field's":
    var h = hostOf(bkCua)
    let o = h.f.typeFind(h.d, "x")
    ck not o.handled
    ck h.d.state.search.pattern == ""
    ck not h.f.runFind(h.d, "find.no-such-operation",
                       FindCall(base: bkCua, owner: Owner)).handled

suite "the replace row":
  test "Ctrl+H opens it; on an open widget it takes the keys, Ctrl+F gives them back":
    var h = hostOf(bkCua)
    h.d.moveCaretTo(0, 0)
    h.key("Ctrl+h")
    ck h.f.open and h.f.replaceShown
    ck h.f.focus == ffFind
    h.key("Backspace")
    h.typeKeys("foo")
    h.key("Ctrl+h")
    ck h.f.focus == ffReplace
    h.typeKeys("bar")
    ck h.f.memory.replaceText == "bar"
    ck h.f.field == "foo"                           # the query kept
    h.key("Ctrl+f")
    ck h.f.focus == ffFind

  test "Replace, Replace All, Preserve Case, and the history":
    var h = hostOf(bkCua)
    h.d.moveCaretTo(0, 0)
    h.key("Ctrl+h")
    h.key("Backspace")
    h.typeKeys("foo")
    let before = h.f.countText(h.d)
    h.key("Ctrl+h")
    h.typeKeys("qux")
    h.key("Alt+p")
    ck h.f.memory.preserveCase
    h.key("Enter")                                  # replace one, move on
    ck h.d.state.doc.count("qux") == 1
    ck h.f.countText(h.d) != before
    let all = h.f.runFind(h.d, "find.replace-all",
                          FindCall(base: bkCua, owner: Owner, nowMs: h.now))
    ck all.handled and all.message.startsWith("replaced ")
    ck h.d.state.doc.toLowerAscii.count("foo") == 0
    h.key("Esc")
    h.key("Ctrl+f")
    h.key("Backspace")
    let back = h.f.runFindField(h.d, "input.history-previous", bkCua)
    ck back.handled and h.f.field == "foo"

  test "Emacs: Enter in the replace field replaces one, as under CUA":
    # Emacs's find layer binds `Enter` in the find field only (isearch's
    # exit), so in the replace field the key reaches the field as its own
    # commit. That commit is Replace there, as the desktop widget's own
    # `Enter` is — not an accept that closes the session and replaces
    # nothing.
    var h = hostOf(bkEmacs)
    h.d.moveCaretTo(0, 0)
    h.key(AltPercent)                               # `query-replace`
    ck h.f.open and h.f.replaceShown
    ck h.f.focus == ffFind
    h.typeKeys("foo")
    let first = Source.find("foo")
    ck h.d.selected == (first, first + 3)
    h.key(AltPercent)                               # the replace field
    ck h.f.focus == ffReplace
    h.typeKeys("qux")
    ck h.f.memory.replaceText == "qux"
    h.key("Enter")
    ck h.unrouted.len == 0                          # the field's, not a newline
    ck h.last.handled and h.f.open and h.last.layer == flcNone
    ck h.f.focus == ffReplace                       # still the replace field's
    ck h.d.state.doc.count("qux") == 1
    ck h.d.state.doc.find("qux") == first
    # The next match is current (`qux` is as long as `foo`: nothing moved).
    let next = Source.find("foo", first + 1)
    ck h.d.selected == (next, next + 3)

  test "Emacs: the find field's commit still accepts with the row shown":
    var h = hostOf(bkEmacs)
    h.d.moveCaretTo(0, 0)
    h.key(AltPercent)
    h.typeKeys("foo")
    let o = h.f.runFindField(h.d, "input.commit", bkEmacs, nowMs = h.now)
    ck not h.f.open and o.layer == flcPop and o.browsing == fbcEnd
    ck h.d.state.doc == Source                      # nothing replaced
    ck h.d.selected == (Source.find("foo"), Source.find("foo") + 3)

suite "the bounded scan":
  test "frames finish a count the keystroke left partial":
    var text = ""
    for i in 0 ..< 200_000:
      text.add(if i mod 1000 == 999: "abc foo\n" else: "abc xyz\n")
    var h = hostOf(bkCua, text)
    var closed: FindVM
    ck not closed.findScanFrame(h.d).more
    h.key("Ctrl+f")
    h.key("Backspace")
    h.typeKeys("foo")
    ck h.f.scanning
    var frames = 0
    while h.f.scanning and frames < 100:
      let step = h.f.findScanFrame(h.d)
      inc frames
      if not step.more: break
    ck not h.f.scanning
    ck frames > 0
    ck h.f.matches.len == 200

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
