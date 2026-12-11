## Behaviour tests for the view vocabulary's state: what each builder puts in
## a node, what a node reports about itself (`nodeFacts`, `stateFacts`,
## `walk`), and the keyboard machine (`keyContract`, `applyKey`,
## `applyKeys`, `reseatCursorAfterCollapse`, `keyPressOfCanonical`).
##
## Written against a mutation pass over `view_vocabulary/vocabulary.nim` and
## `view_vocabulary/behaviour.nim` (one small change at a time to their
## source, the existing suites run, the survivors read). Every case below
## fails on at least one change that kept the rest of the tree green, and
## asserts what the modules' documentation states: each entry's contract
## exactly, motion that skips unavailable members and does not wrap, a key
## that changes nothing given back to the host (`handled = false`), the
## host's cluster segmenter deciding what one caret step is, and `-1` meaning
## "none" for a position over an empty set.

import std/[unicode, unittest]
import assertion_tally

import view_vocabulary

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 295
  ## Written from a run; the whole-run check at the end of the file compares.

# ---------------------------------------------------------------------------
# Fixtures and helpers
# ---------------------------------------------------------------------------

func opt(id, label: string; disabled = false): ViewOption =
  ViewOption(id: id, label: label, disabled: disabled)

func threeOpts(): seq[ViewOption] =
  @[opt("a", "A"), opt("b", "B"), opt("c", "C")]

func middleDisabled(): seq[ViewOption] =
  @[opt("a", "A"), opt("b", "B", disabled = true), opt("c", "C")]

proc smallTree(): ViewNode =
  ## root (expanded) with children x, p (collapsed, holding y) and z: the
  ## visible rows are root, x, p, z.
  viewTreeNode("root", "Root", @[
    viewTreeNode("x", "X"),
    viewTreeNode("p", "P", @[viewTreeNode("y", "Y")]),
    viewTreeNode("z", "Z")], expanded = true)

proc table3x2(): ViewNode =
  viewTable("t", @["a", "b"], @[@["1", "2"], @["3", "4"], @["5", "6"]])

func combiningAware(s: string): seq[int] =
  ## A stand-in for a host's UAX #29 segmenter, enough for one case: a base
  ## rune and the combining marks (U+0300..U+036F) after it are one cluster.
  result = @[0]
  var i = 0
  while i < s.len:
    i += s.runeLenAt(i)
    while i < s.len and int(s.runeAt(i)) in 0x300 .. 0x36F:
      i += s.runeLenAt(i)
    result.add i

func pairsOf(contract: seq[KeyBinding]): seq[(Key, Transition)] =
  for b in contract: result.add (b.key, b.transition)

func idsOf(root: ViewNode): seq[string] =
  for n in walk(root): result.add n.id

template answers(v: ViewNode; kp: KeyPress; t: Transition) =
  ## The key is answered with exactly this transition.
  ck applyKey(v, kp) == KeyOutcome(handled: true, transition: t)

template givesBack(v: ViewNode; kp: KeyPress) =
  ## The key changes nothing, so the host gets it back.
  ck applyKey(v, kp) == ignored()

# ---------------------------------------------------------------------------
# Builders
# ---------------------------------------------------------------------------

suite "view vocabulary: builders keep the state they are given":

  test "each builder keeps its arguments":
    ck viewCheckbox("c", "C", checked = true).checked
    ck viewToggle("t", "T", checked = true).checked
    ck viewModal("m", "M", open = false).open == false
    ck viewModal("m", "M").open
    ck viewMenu("m", threeOpts(), open = false).open == false
    ck viewProgress("p", 40).progress == 40
    ck viewProgress("p", ProgressIndeterminate).progress == -1
    ck viewCollapsible("c", "C", expanded = true).expanded
    ck viewTabs("t", threeOpts(), selected = 2).selected == 2
    ck viewInput("i", "abc", disabled = true).disabled
    ck viewSelect("s", threeOpts(), disabled = true).disabled
    ck viewList("l", threeOpts(), highlight = 1).highlight == 1

  test "an Input's caret defaults to the end, and an explicit caret is kept":
    ck viewInput("i", "abc").cursor == 3
    ck viewInput("i", "abc", cursor = 0).cursor == 0
    ck viewInput("i", "abc", cursor = 1).cursor == 1
    ck viewInput("i", "").cursor == 0

  test "a Select's consideration starts at its committed choice":
    ck viewSelect("s", threeOpts(), selected = 2).highlight == 2
    ck viewSelect("s", threeOpts()).highlight == -1

  test "a position over an empty set is -1, meaning none":
    ck viewList("l", @[]).highlight == -1
    ck viewMenu("m", @[]).highlight == -1
    ck viewTabs("t", @[]).selected == -1
    ck viewTable("t", @["a"], @[]).cursor == -1
    ck viewTable("t", @["a"], @[@["1"]]).cursor == 0

  test "interactive entries are built for both means, readings for none":
    let both = {acKeyboard, acPointer}
    for n in [viewButton("b", "B"), viewCheckbox("c", "C"),
              viewToggle("t", "T"), viewInput("i", ""),
              viewSelect("s", threeOpts()), viewList("l", threeOpts()),
              viewTreeNode("r", "R"), viewTable("t", @["a"], @[]),
              viewTabs("t", threeOpts()), viewCollapsible("c", "C"),
              viewModal("m", "M"), viewMenu("m", threeOpts())]:
      ck n.kind in InteractiveKinds
      ck n.activation == both
    for n in [viewText("t", "x"), viewProgress("p", 1),
              viewImage("i", "image/png", "alt"), viewMarkdown("m", "# x")]:
      ck n.kind notin InteractiveKinds
      ck n.activation == {}

  test "a native escape is a Text marked with its medium and view":
    let n = nativeEscape("n", "web", "frame")
    ck n.kind == pkText
    ck n.nativeMedium == "web"
    ck n.nativeView == "frame"

  test "the container entries are the three whose children are their meaning":
    ck ContainerKinds == {pkTree, pkCollapsible, pkModal}

# ---------------------------------------------------------------------------
# Reading a view back
# ---------------------------------------------------------------------------

suite "view vocabulary: reading a view back":

  test "walk is root first, depth first, children in order":
    let root = viewCollapsible("root", "R", @[
      viewCollapsible("a", "A", @[viewText("a1", "1"), viewText("a2", "2")]),
      viewText("b", "B")])
    ck idsOf(root) == @["root", "a", "a1", "a2", "b"]

  test "a nil node reads as nothing":
    ck stateFacts(nil).len == 0
    let root = viewCollapsible("c", "C", @[ViewNode(nil), viewText("t", "x")])
    ck idsOf(root) == @["c", "t"]

  test "each entry reports its own observable state":
    let input = viewInput("in", "abc", cursor = 1)
    ck nodeFacts(input) == @[fact("in", "text", "abc"), fact("in", "cursor", "1")]

    let sel = viewSelect("se", threeOpts(), selected = 0)
    discard applyKey(sel, press(kEnter))
    discard applyKey(sel, press(kDown))
    ck nodeFacts(sel) == @[fact("se", "selected", "0"),
                           fact("se", "highlight", "1"),
                           fact("se", "open", "true")]

    let tree = smallTree()
    tree.cursor = 2
    ck nodeFacts(tree) == @[fact("root", "expanded", "true"),
                            fact("root", "cursor", "2")]

    let table = viewTable("ta", @["a", "b", "c"],
                          @[@["1", "2", "3"], @["4", "5", "6"]])
    discard applyKey(table, press(kDown))
    discard applyKey(table, press(kRight))
    discard applyKey(table, press(kRight))
    ck nodeFacts(table) == @[fact("ta", "row", "1"), fact("ta", "column", "2")]

    let menu = viewMenu("me", threeOpts(), highlight = 1)
    ck nodeFacts(menu) == @[fact("me", "highlight", "1"),
                            fact("me", "open", "true")]

    let image = viewImage("im", "image/png", "a chart")
    ck nodeFacts(image) == @[fact("im", "mediaType", "image/png"),
                             fact("im", "alt", "a chart")]

    ck nodeFacts(viewList("li", threeOpts(), highlight = 2)) ==
      @[fact("li", "highlight", "2")]
    ck nodeFacts(viewTabs("tb", threeOpts(), selected = 1)) ==
      @[fact("tb", "selected", "1")]
    ck nodeFacts(viewModal("mo", "M", open = false)) ==
      @[fact("mo", "open", "false")]
    ck nodeFacts(viewProgress("pr", 40)) == @[fact("pr", "progress", "40")]

  test "the facts of a view are every node's, in walk order":
    let root = viewCollapsible("c", "C", @[viewText("t1", "one"),
                                            viewText("t2", "two")],
                               expanded = true)
    ck stateFacts(root) == @[fact("c", "expanded", "true"),
                             fact("t1", "text", "one"),
                             fact("t2", "text", "two")]

  test "described facts are one per line":
    ck describeFacts(@[fact("a", "x", "1"), fact("b", "y", "2")]) ==
      "a.x = 1\nb.y = 2"
    ck describeFacts(@[]) == ""

# ---------------------------------------------------------------------------
# The keyboard contract
# ---------------------------------------------------------------------------

suite "view vocabulary: each entry's keyboard contract, exactly":

  test "the readings answer no key":
    for k in [pkText, pkImage, pkMarkdown, pkProgressIndicator]:
      ck keyContract(k).len == 0

  test "Button, Checkbox and Toggle answer Enter and Space":
    ck pairsOf(keyContract(pkButton)) ==
      @[(kEnter, trActivate), (kSpace, trActivate)]
    ck pairsOf(keyContract(pkCheckbox)) ==
      @[(kSpace, trCheck), (kEnter, trCheck)]
    ck pairsOf(keyContract(pkToggle)) == @[(kSpace, trOn), (kEnter, trOn)]
    ck pairsOf(keyContract(pkCollapsible)) ==
      @[(kSpace, trExpand), (kEnter, trExpand)]

  test "Input edits, moves the caret and submits":
    ck pairsOf(keyContract(pkInput)) == @[
      (kChar, trInsert), (kBackspace, trDeleteBack),
      (kDelete, trDeleteForward), (kLeft, trCaretLeft),
      (kRight, trCaretRight), (kHome, trCaretHome), (kEnd, trCaretEnd),
      (kEnter, trSubmit)]

  test "Select opens, considers and dismisses":
    ck pairsOf(keyContract(pkSelect)) == @[
      (kEnter, trOpen), (kSpace, trOpen), (kDown, trHighlightNext),
      (kUp, trHighlightPrev), (kEscape, trDismiss)]

  test "List, Menu and Tabs move attention":
    ck pairsOf(keyContract(pkList)) == @[
      (kDown, trHighlightNext), (kUp, trHighlightPrev),
      (kHome, trHighlightFirst), (kEnd, trHighlightLast),
      (kEnter, trActivate)]
    ck pairsOf(keyContract(pkMenu)) == @[
      (kDown, trHighlightNext), (kUp, trHighlightPrev),
      (kEnter, trActivate), (kEscape, trDismiss)]
    ck pairsOf(keyContract(pkTabs)) == @[
      (kRight, trHighlightNext), (kLeft, trHighlightPrev),
      (kHome, trHighlightFirst), (kEnd, trHighlightLast)]

  test "Tree and Table move a cursor":
    ck pairsOf(keyContract(pkTree)) == @[
      (kDown, trCursorNext), (kUp, trCursorPrev), (kRight, trExpand),
      (kLeft, trCollapse), (kHome, trCursorFirst), (kEnd, trCursorLast),
      (kEnter, trActivate)]
    ck pairsOf(keyContract(pkTable)) == @[
      (kDown, trCursorNext), (kUp, trCursorPrev), (kRight, trColumnNext),
      (kLeft, trColumnPrev), (kHome, trCursorFirst), (kEnd, trCursorLast),
      (kEnter, trActivate)]

  test "Modal answers Escape alone":
    ck pairsOf(keyContract(pkModal)) == @[(kEscape, trDismiss)]

# ---------------------------------------------------------------------------
# The machine, entry by entry
# ---------------------------------------------------------------------------

suite "view vocabulary: the two-state entries":

  test "Checkbox: Enter and Space both invert it, and say which way":
    let c = viewCheckbox("c", "C")
    answers(c, press(kEnter), trCheck)
    ck c.checked
    answers(c, press(kSpace), trUncheck)
    ck not c.checked
    givesBack(c, press(kDown))

  test "Toggle: Enter and Space both switch it, and say which way":
    let t = viewToggle("t", "T")
    answers(t, press(kEnter), trOn)
    ck t.checked
    answers(t, press(kSpace), trOff)
    ck not t.checked
    givesBack(t, press(kEscape))

  test "a node marked native answers no key, whatever its kind":
    let b = viewButton("b", "B")
    b.nativeMedium = "web"
    b.nativeView = "frame"
    givesBack(b, press(kEnter))
    givesBack(b, press(kSpace))
    let l = viewList("l", threeOpts())
    l.nativeMedium = "gpui"
    givesBack(l, press(kDown))
    ck l.highlight == 0
    givesBack(nativeEscape("n", "terminal", "screen"), press(kEnter))

suite "view vocabulary: Input":

  test "a caret past the end stands at the end":
    let i = viewInput("i", "ab", cursor = 7)
    answers(i, press(kLeft), trCaretLeft)
    ck i.cursor == 1

  test "a caret before the start stands at the start":
    let i = viewInput("i", "ab")
    i.cursor = -4
    answers(i, press(kRight), trCaretRight)
    ck i.cursor == 1

  test "at the start, Backspace, Left and Home give the key back":
    let i = viewInput("i", "ab", cursor = 0)
    givesBack(i, press(kBackspace))
    givesBack(i, press(kLeft))
    givesBack(i, press(kHome))
    ck i.text == "ab"
    ck i.cursor == 0

  test "at the end, Delete, Right and End give the key back":
    let i = viewInput("i", "ab")
    givesBack(i, press(kDelete))
    givesBack(i, press(kRight))
    givesBack(i, press(kEnd))
    ck i.text == "ab"
    ck i.cursor == 2

  test "Home and End move the caret to either end, and Enter submits":
    let i = viewInput("i", "abc", cursor = 1)
    answers(i, press(kEnd), trCaretEnd)
    ck i.cursor == 3
    answers(i, press(kHome), trCaretHome)
    ck i.cursor == 0
    answers(i, press(kEnter), trSubmit)
    ck i.text == "abc"

  test "the host's segmenter decides what one caret step is":
    # "e" + U+0301 is one character to a reader and two runes.
    let text = "éx"
    let i = viewInput("i", text, boundaries = combiningAware)
    ck i.cursor == 2
    ck applyKey(i, press(kLeft), combiningAware) ==
      KeyOutcome(handled: true, transition: trCaretLeft)
    ck i.cursor == 1
    ck applyKey(i, press(kBackspace), combiningAware) ==
      KeyOutcome(handled: true, transition: trDeleteBack)
    ck i.text == "x"
    ck i.cursor == 0

    let j = viewInput("j", text, cursor = 1, boundaries = combiningAware)
    ck applyKeys(j, [press(kBackspace)], combiningAware) ==
      @[KeyOutcome(handled: true, transition: trDeleteBack)]
    ck j.text == "x"

suite "view vocabulary: Select":

  test "Enter and Space both open it":
    let s = viewSelect("s", threeOpts(), selected = 1)
    answers(s, press(kSpace), trOpen)
    ck s.open
    let t = viewSelect("t", threeOpts(), selected = 1)
    answers(t, press(kEnter), trOpen)
    ck t.open

  test "opening considers the committed choice, so Enter at once keeps it":
    let s = viewSelect("s", threeOpts(), selected = 2)
    answers(s, press(kEnter), trOpen)
    ck s.highlight == 2
    answers(s, press(kEnter), trCommit)
    ck s.selected == 2
    ck not s.open

  test "opening with nothing chosen considers the first available choice":
    let s = viewSelect("s", @[opt("a", "A", disabled = true), opt("b", "B"),
                              opt("c", "C")])
    answers(s, press(kEnter), trOpen)
    ck s.highlight == 1

  test "Up and Down move the consideration over unavailable choices":
    let s = viewSelect("s", middleDisabled(), selected = 2)
    answers(s, press(kEnter), trOpen)
    answers(s, press(kUp), trHighlightPrev)
    ck s.highlight == 0
    givesBack(s, press(kUp))
    ck s.highlight == 0
    answers(s, press(kDown), trHighlightNext)
    ck s.highlight == 2
    givesBack(s, press(kDown))
    ck s.selected == 2

  test "Escape closes without choosing":
    let s = viewSelect("s", threeOpts(), selected = 0)
    answers(s, press(kEnter), trOpen)
    answers(s, press(kDown), trHighlightNext)
    answers(s, press(kEscape), trDismiss)
    ck not s.open
    ck s.selected == 0
    ck s.highlight == 0

suite "view vocabulary: List and Menu":

  test "Up and Down move attention by one over unavailable items":
    let l = viewList("l", middleDisabled(), highlight = 2)
    answers(l, press(kUp), trHighlightPrev)
    ck l.highlight == 0
    givesBack(l, press(kUp))
    answers(l, press(kDown), trHighlightNext)
    ck l.highlight == 2
    givesBack(l, press(kDown))
    ck l.highlight == 2

  test "Home and End go to either end, and at that end give the key back":
    let l = viewList("l", threeOpts())
    givesBack(l, press(kHome))
    answers(l, press(kEnd), trHighlightLast)
    ck l.highlight == 2
    givesBack(l, press(kEnd))
    answers(l, press(kHome), trHighlightFirst)
    ck l.highlight == 0

  test "an empty List has nothing to act on":
    let l = viewList("l", @[])
    givesBack(l, press(kEnter))
    givesBack(l, press(kDown))
    givesBack(l, press(kHome))
    ck l.highlight == -1

  test "a closed Menu answers nothing":
    let m = viewMenu("m", threeOpts(), open = false)
    givesBack(m, press(kDown))
    givesBack(m, press(kEnter))
    givesBack(m, press(kEscape))
    ck m.highlight == 0
    ck not m.open

  test "Enter runs the command under attention and closes the Menu":
    let m = viewMenu("m", threeOpts())
    answers(m, press(kDown), trHighlightNext)
    answers(m, press(kUp), trHighlightPrev)
    answers(m, press(kDown), trHighlightNext)
    answers(m, press(kEnter), trActivate)
    ck not m.open
    ck m.highlight == 1

  test "Escape closes the Menu and runs nothing":
    let m = viewMenu("m", threeOpts())
    answers(m, press(kEscape), trDismiss)
    ck not m.open
    givesBack(m, press(kEnter))

  test "a Menu with nothing under attention runs nothing":
    let m = viewMenu("m", @[])
    givesBack(m, press(kEnter))
    ck m.open
    let n = viewMenu("n", threeOpts(), highlight = -1)
    givesBack(n, press(kEnter))
    ck n.open

suite "view vocabulary: Tree":

  test "Down and Up walk the visible rows and stop at either end":
    let t = smallTree()
    givesBack(t, press(kUp))
    ck t.cursor == 0
    answers(t, press(kDown), trCursorNext)
    answers(t, press(kDown), trCursorNext)
    answers(t, press(kDown), trCursorNext)
    ck t.cursor == 3
    givesBack(t, press(kDown))
    ck t.cursor == 3
    answers(t, press(kUp), trCursorPrev)
    ck t.cursor == 2

  test "Home and End go to the first and last row, and there give the key back":
    let t = smallTree()
    givesBack(t, press(kHome))
    answers(t, press(kEnd), trCursorLast)
    ck t.cursor == 3
    givesBack(t, press(kEnd))
    answers(t, press(kHome), trCursorFirst)
    ck t.cursor == 0

  test "Right on a leaf gives the key back and changes nothing":
    let t = smallTree()
    t.cursor = 1
    givesBack(t, press(kRight))
    ck not t.children[0].expanded
    ck visibleRows(t).len == 4

  test "Enter activates the row under the cursor":
    let t = smallTree()
    t.cursor = 2
    answers(t, press(kEnter), trActivate)
    ck t.cursor == 2

  test "a cursor that names no row is reseated onto one":
    let t = smallTree()
    t.cursor = -5
    reseatCursorAfterCollapse(t)
    ck t.cursor == 0
    t.cursor = 99
    reseatCursorAfterCollapse(t)
    ck t.cursor == 3
    t.cursor = 2
    reseatCursorAfterCollapse(t)
    ck t.cursor == 2

suite "view vocabulary: Table":

  test "the row cursor stops at the first and last row":
    let t = table3x2()
    givesBack(t, press(kUp))
    givesBack(t, press(kHome))
    ck t.cursor == 0
    answers(t, press(kDown), trCursorNext)
    answers(t, press(kEnd), trCursorLast)
    ck t.cursor == 2
    givesBack(t, press(kDown))
    givesBack(t, press(kEnd))
    answers(t, press(kUp), trCursorPrev)
    answers(t, press(kHome), trCursorFirst)
    ck t.cursor == 0

  test "Left and Right move the column and stop at either edge":
    let t = table3x2()
    givesBack(t, press(kLeft))
    answers(t, press(kRight), trColumnNext)
    ck t.column == 1
    givesBack(t, press(kRight))
    answers(t, press(kLeft), trColumnPrev)
    ck t.column == 0

  test "Enter activates the cell":
    let t = table3x2()
    answers(t, press(kEnter), trActivate)

  test "an empty Table answers nothing":
    let t = viewTable("t", @["a", "b"], @[])
    givesBack(t, press(kEnter))
    givesBack(t, press(kRight))
    givesBack(t, press(kDown))
    ck t.column == 0
    ck t.cursor == -1

suite "view vocabulary: Tabs":

  test "Right and Left change the active tab over unavailable tabs":
    let t = viewTabs("t", middleDisabled(), selected = 2)
    answers(t, press(kLeft), trHighlightPrev)
    ck t.selected == 0
    givesBack(t, press(kLeft))
    answers(t, press(kRight), trHighlightNext)
    ck t.selected == 2
    givesBack(t, press(kRight))
    ck t.selected == 2

  test "Home and End select the first and last tab, and there give the key back":
    let t = viewTabs("t", threeOpts())
    givesBack(t, press(kHome))
    answers(t, press(kEnd), trHighlightLast)
    ck t.selected == 2
    givesBack(t, press(kEnd))
    answers(t, press(kHome), trHighlightFirst)
    ck t.selected == 0

# ---------------------------------------------------------------------------
# Canonical key names
# ---------------------------------------------------------------------------

suite "view vocabulary: canonical key names":

  test "each canonical spelling decodes to its key":
    for (name, key) in [("enter", kEnter), ("return", kEnter),
                        ("space", kSpace), (" ", kSpace),
                        ("esc", kEscape), ("escape", kEscape),
                        ("up", kUp), ("down", kDown), ("left", kLeft),
                        ("right", kRight), ("home", kHome), ("end", kEnd),
                        ("backspace", kBackspace), ("delete", kDelete)]:
      let (ok, kp) = keyPressOfCanonical(name)
      ck ok
      ck kp.key == key

  test "one character, of any byte length, is typed":
    let (ok, kp) = keyPressOfCanonical("a")
    ck ok
    ck kp == typeChar('a')
    let (wide, kw) = keyPressOfCanonical("é")
    ck wide
    ck kw == typeRune("é".runeAt(0))

  test "any other name is no key":
    for name in ["", "f13", "ab", "ctrl+a"]:
      let (ok, kp) = keyPressOfCanonical(name)
      ck not ok
      ck kp.key == kNone

whenEveryTestRan "every assertion above ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
