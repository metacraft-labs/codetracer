## test_view_vocabulary_bindings_contracts.nim — what the PLAT-3 bindings
## promise beyond the cross-medium script, held one entry at a time: the
## terminal binding (`frontend/view_vocabulary/terminal_binding`), the web
## binding (`web_binding`) and the grapheme segmenter every binding hands the
## vocabulary (`graphemes`).
##
## The cross-medium suite (`test_view_vocabulary_cross_medium.nim`) renders
## ONE view, `cross_medium_script.settingsPanel()`, and that view seeds every
## entry at its builder's default: its Tabs on the first tab, its Tree cursor
## on the first row, its one Collapsible open, its one code block a single
## line, its only many-rune character at the END of a value — and it is never
## mounted in a host. A binding that ignored the view's seeded state, ran a
## code block's lines together, lost a boundary in the middle of a value or
## left a stale tree in its host agrees with that view by coincidence. The
## cases here seed the state the other way and read it back:
##
##   * every terminal widget starts in the state the VIEW gave it — the Tabs
##     the view selected, a Collapsible the view left closed (its body
##     unread), a Tree cursor the view placed — and the first key moves from
##     that state;
##   * `treeLabelOf` answers the label the view gave a row, the text a reader
##     sees, which is not the row's id;
##   * `markdownOutlineOf` spells a code block in `markdown_blocks`' outline
##     spelling, so a block of several lines keeps them as lines;
##   * `graphemeBoundaries` has a boundary after every cluster wherever the
##     cluster sits, and both media move a caret over a character in the
##     MIDDLE of a value as one — the terminal by isonim-tui's own segmenter,
##     the web by this one, so the agreement is a measurement;
##   * a web view mounted in a host (`mountWeb`) stays ONE tree there across
##     a re-render: the host holds the binding's current tree and nothing
##     else, so what a reader of the host sees is the current state.
##
## Every terminal fact is read back out of isonim-tui's own widget objects and
## every web fact off the rendered elements' `data-*` attributes, through the
## bindings' public readers; nothing is echoed from the `ViewNode`.
##
## `isonim.testing.mock_dom.MockRenderer` is not a mock: it is one of the
## renderer backends isonim ships, the one the product's own non-JS build of
## every web view compiles against, and the one the cross-medium suite runs
## the web binding on (its header gives the justification in full).
##
## ## COUNTED ASSERTIONS (Verification-Harness-Traps §4c)

import std/[tables, unittest]
import ../../../common/assertion_tally

import isonim/testing/mock_dom
import isonim_tui/testing/harness

import ../../../common/view_vocabulary
import ../../../common/view_vocabulary/markdown_blocks as md
import ../../view_vocabulary/fact_reader
import ../../view_vocabulary/graphemes
import ../../view_vocabulary/terminal_binding as tbind
import ../../view_vocabulary/web_binding as wbind

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 45
  ## Written from a run; see the whole-run check at the end of the file.

type Web = WebBinding[MockRenderer, MockNode]

proc opt(id, label: string; disabled = false): ViewOption =
  ViewOption(id: id, label: label, disabled: disabled)

proc bindTerminal(view: ViewNode): TerminalBinding =
  ## A fresh headless host per case, so no case depends on another's widgets.
  tbind.bindView(newTerminalTestHarness(120, 40), view)

proc renderOnWeb(view: ViewNode): Web =
  var mr = MockRenderer()
  wbind.renderWeb[MockRenderer, MockNode](mr, view)

proc factTable(fs: seq[StateFact]): Table[string, string] =
  ## `id.field` -> value.
  for f in fs:
    result[f.id & "." & f.field] = f.value

proc terminalSays(b: TerminalBinding): Table[string, string] =
  factTable(tbind.readTerminalFacts(b))

proc webSays(w: Web): Table[string, string] =
  factTable(wbind.readWebFacts(w))

proc says(t: Table[string, string]; key: string): string =
  if key in t: t[key] else: "<absent>"

proc spelled(fs: seq[StateFact]): seq[string] =
  ## Facts as comparable strings, in the order they were read.
  for f in fs:
    result.add f.id & "." & f.field & "=" & f.value

proc childrenOf(r: MockRenderer; n: MockNode): seq[MockNode] =
  var c = r.firstChild(n)
  while not c.isNil:
    result.add c
    c = r.nextSibling(c)

# Templates, not procs: `check` inside a proc sets unittest's GLOBAL status
# rather than the running test's (the cross-medium suite's header explains
# the trap), and these expand inside the test body.

template sendBoth(t: TerminalBinding; w: Web; id: string; k: Key) =
  ## The same vocabulary key, spelled each medium's own way by its binding.
  ck tbind.sendKey(t, id, k)
  discard wbind.sendKey[MockRenderer, MockNode](w, id, k)

template bothSay(t: TerminalBinding; w: Web; key, expected: string) =
  let onTerminal = terminalSays(t).says(key)
  let onWeb = webSays(w).says(key)
  if onTerminal != expected or onWeb != expected:
    checkpoint key & ": terminal=" & onTerminal & " web=" & onWeb &
      " expected=" & expected
  ck onTerminal == expected
  ck onWeb == expected

suite "the terminal binding starts each widget in the view's own state":

  test "Tabs open on the tab the view selected, and move from there":
    let b = bindTerminal(viewTabs("panes",
      @[opt("t1", "Source"), opt("t2", "State"), opt("t3", "Calls")],
      selected = 2))
    ck terminalSays(b).says("panes.selected") == "2"
    # Left from the THIRD tab reaches the second. From the first tab it
    # would stay put (the vocabulary's Tabs stop at the ends), so the answer
    # also says where motion started.
    ck tbind.sendKey(b, "panes", kLeft)
    ck terminalSays(b).says("panes.selected") == "1"

  test "a Collapsible the view leaves closed starts closed, its body unread":
    let b = bindTerminal(viewCollapsible("more", "More details",
      @[viewText("more.note", "shown only when open")]))
    let closed = terminalSays(b)
    ck closed.says("more.expanded") == "false"
    # A closed Collapsible's body is state no reader can observe.
    ck "more.note.text" notin closed
    ck tbind.sendKey(b, "more", kEnter)
    let opened = terminalSays(b)
    ck opened.says("more.expanded") == "true"
    ck opened.says("more.note.text") == "shown only when open"

  test "a Tree starts with its cursor on the row the view put it on":
    let tree = viewTreeNode("vars", "locals", @[
      viewTreeNode("vars.a", "a"), viewTreeNode("vars.b", "b"),
      viewTreeNode("vars.c", "c")], expanded = true)
    # `cursor` is the ROOT's, indexing visible rows: the root is row 0, so
    # row 2 is `vars.b`.
    tree.cursor = 2
    let b = bindTerminal(tree)
    ck terminalSays(b).says("vars.cursor") == "2"
    ck tbind.sendKey(b, "vars", kDown)
    ck terminalSays(b).says("vars.cursor") == "3"

suite "the terminal binding's readers answer what a reader sees":

  test "a Tree row's label is the label the view gave it, not its id":
    let b = bindTerminal(viewTreeNode("vars", "locals", @[
      viewTreeNode("vars.count", "count = 3")], expanded = true))
    ck tbind.treeLabelOf(b, "vars", "vars.count") == "count = 3"
    ck tbind.treeLabelOf(b, "vars", "vars") == "locals"
    ck tbind.treeLabelOf(b, "vars", "vars.nothing") == ""

  test "a code block of several lines keeps them as lines in the outline":
    # `markdownOutlineOf` is documented to answer in `markdown_blocks`'
    # outline spelling, whose code block is `code <info>|<lines joined by a
    # newline>`. The parsers are independent (isonim-tui's here,
    # `markdown_blocks`' there), so agreeing is a measurement.
    const source = "```nim\necho 1\necho 2\n```"
    let b = bindTerminal(viewMarkdown("doc", source))
    let outline = tbind.markdownOutlineOf(b, "doc")
    if outline != md.outline(md.parseMdBlocks(source)):
      checkpoint "terminal: " & $outline & "\n  shared: " &
        $md.outline(md.parseMdBlocks(source))
    ck outline == md.outline(md.parseMdBlocks(source))
    ck outline == @["code nim|echo 1\necho 2"]

suite "a character of several runes is one character, wherever it sits":

  test "there is a boundary after every cluster, first, middle or last":
    ck graphemeBoundaries("") == @[0]
    ck graphemeBoundaries("ab") == @[0, 1, 2]
    # `e` + U+0301 is three bytes and ONE cluster.
    ck graphemeBoundaries("e\u0301x") == @[0, 3, 4]       # first
    ck graphemeBoundaries("xe\u0301y") == @[0, 1, 4, 5]   # middle
    ck graphemeBoundaries("xe\u0301") == @[0, 1, 4]       # last
    # A precomposed e-acute (U+00E9) is two bytes and one cluster too.
    ck graphemeBoundaries("x\u00E9y") == @[0, 1, 3, 4]

  test "both media move a caret over a mid-value character as one":
    # `a`, `e` + U+0301, `b`: three characters, the middle one two runes;
    # the caret starts after the last.
    const value = "ae\u0301b"
    let t = bindTerminal(viewInput("f", value, cursor = 3))
    let w = renderOnWeb(viewInput("f", value, cursor = 3))
    bothSay(t, w, "f.text", value)
    bothSay(t, w, "f.cursor", "3")
    sendBoth(t, w, "f", kLeft)
    bothSay(t, w, "f.cursor", "2")
    sendBoth(t, w, "f", kLeft)
    bothSay(t, w, "f.cursor", "1")      # between `a` and the accented `e`
    sendBoth(t, w, "f", kRight)
    bothSay(t, w, "f.cursor", "2")      # over the whole character
    sendBoth(t, w, "f", kBackspace)
    bothSay(t, w, "f.text", "ab")       # both of its runes
    bothSay(t, w, "f.cursor", "1")

suite "a web view mounted in a host":

  test "a re-render replaces the tree in place: the host holds only the current one":
    var mr = MockRenderer()
    let host = mr.createElement("div")
    let w = wbind.renderWeb[MockRenderer, MockNode](mr, viewCollapsible(
      "form", "Form", @[viewCheckbox("wrap", "Wrap long values")],
      expanded = true))
    wbind.mountWeb(w, host)
    let first = w.root
    ck childrenOf(mr, host) == @[first]
    # A handled key re-renders the whole view into a new tree.
    discard wbind.sendKey[MockRenderer, MockNode](w, "wrap", kSpace)
    ck webSays(w).says("wrap.checked") == "true"
    ck w.root != first
    ck childrenOf(mr, host) == @[w.root]
    # What a reader of the HOST sees is exactly the binding's current
    # state — read with the shared reader from the host, not from the root.
    ck spelled(readAttributeFacts[MockRenderer, MockNode](mr, host)) ==
       spelled(wbind.readWebFacts(w))

whenEveryTestRan "every assertion above ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
