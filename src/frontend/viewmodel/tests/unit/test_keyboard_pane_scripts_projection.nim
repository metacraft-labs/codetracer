## test_keyboard_pane_scripts_projection.nim — the structural projection in
## which a keyboard pane's view crosses from the suite that can open a
## recording to the suite that can open a browser
## (`view_vocabulary/keyboard_pane_scripts`: `encodeView`, `decodeView`,
## `factLines`).
##
## The module's header says what the projection KEEPS — everything a key can
## move or a fact can report: kinds, ids, the tree's shape and expansion, the
## cursor, the highlight, the selection, the options' availability, the
## table's dimensions, a `Text` node's text and a `Button`'s label — and what
## it DROPS: labels and cell contents (spelled back as the node's id and the
## cell's coordinates) and option ids.
##
## `test_cross_renderer_panes.nim` holds the encoder to the committed fixture
## and `keyboard_panes_chromium_test.nim` holds the decoder to a browser; the
## first needs a recording and the second a browser. This suite holds the
## round trip itself, `decodeView(encodeView(v))`, over views built here, so
## both halves are checked on every backend the ViewModel units run on.

import std/[json, unittest]
import ../../../../common/assertion_tally

import ../../../../common/view_vocabulary
import ../../../view_vocabulary/keyboard_pane_scripts

var countedAssertions = 0
const ExpectedAssertions = 30

template ck(condition: untyped) =
  inc countedAssertions
  check condition

func opt(id, label: string; disabled = false): ViewOption =
  ViewOption(id: id, label: label, disabled: disabled)

proc roundTrip(v: ViewNode): ViewNode = decodeView(encodeView(v))

suite "what the projection keeps":
  test "the options' availability, and a node's, cross unchanged":
    # A tracepoint that could not be located is the one unavailable option of
    # the pane it sits in; the others must stay reachable on the other side.
    let list = viewList("points", @[opt("a", "main.py:3"),
                                    opt("b", "<unknown>", disabled = true),
                                    opt("c", "main.py:9")])
    let back = roundTrip(list)
    ck back.options.len == 3
    ck not back.options[0].disabled
    ck back.options[1].disabled
    ck not back.options[2].disabled
    ck not back.disabled
    ck roundTrip(viewButton("stop", "Stop", disabled = true)).disabled
    ck not roundTrip(viewButton("go", "Go")).disabled

  test "a selection crosses, the first one and none included":
    let tabs = @[opt("t0", "Locals"), opt("t1", "Globals"), opt("t2", "Watch")]
    ck roundTrip(viewTabs("tabs", tabs, selected = 0)).selected == 0
    ck roundTrip(viewTabs("tabs", tabs, selected = 2)).selected == 2
    # `-1` means none: a Select nothing was chosen in stays without a choice.
    ck roundTrip(viewSelect("pick", tabs)).selected == -1
    ck roundTrip(viewSelect("pick", tabs, selected = 1)).selected == 1

  test "the highlight and the tree's shape, expansion and cursor cross":
    ck roundTrip(viewList("calls", @[opt("c0", "main"), opt("c1", "add")],
                          highlight = 1)).highlight == 1
    var tree = viewTreeNode("state.root", "state", @[
      viewTreeNode("state.a", "a", @[viewTreeNode("state.a.x", "x")],
                   expanded = true),
      viewTreeNode("state.b", "b")], expanded = true)
    tree.cursor = 2
    let back = roundTrip(tree)
    ck back.kind == pkTree and back.id == "state.root"
    ck back.expanded and back.cursor == 2
    ck back.children.len == 2
    ck back.children[0].expanded and back.children[0].children.len == 1
    ck back.children[0].children[0].id == "state.a.x"
    ck not back.children[1].expanded and back.children[1].children.len == 0

  test "a table crosses as its dimensions, its cells as their coordinates":
    var table = viewTable("eventLog", @["#", "kind", "text"],
                          @[@["1", "write", "<object at 0x10666c2c0>"],
                            @["2", "write", "x"], @["3", "read", "y"],
                            @["4", "write", "z"]])
    table.cursor = 3
    table.column = 1
    let back = roundTrip(table)
    ck back.columns.len == 3
    ck back.rows.len == 4
    ck back.rows[3][2] == "3,2"
    ck back.cursor == 3 and back.column == 1

  test "a Text's and a Markdown node's text cross, and a Button's label":
    ck roundTrip(viewText("note", "no events")).text == "no events"
    ck roundTrip(viewMarkdown("help", "# Keys\n\n- Down")).text ==
      "# Keys\n\n- Down"
    ck roundTrip(viewButton("go", "Continue")).label == "Continue"

suite "what the projection drops":
  test "labels, cell contents and option ids, spelled back from the id":
    # Recorded values differ between two recordings of the same program, and
    # option ids carry the recording's absolute source path.
    let list = viewList("calltrace", @[opt("/home/u/calc/main.py:3",
                                           "<function add at 0x10666c2c0>")])
    let encoded = encodeView(list)
    ck $encoded == $encodeView(viewList("calltrace", @[opt("x", "y")]))
    let back = decodeView(encoded)
    ck back.label == "calltrace"
    ck back.options[0].id == "calltrace.o0"
    ck back.options[0].label == "calltrace 0"

suite "the facts both suites compare":
  test "factLines are id.field=value lines in sorted order":
    let lines = factLines([fact("state.root", "cursor", "2"),
                           fact("calltrace", "highlight", "4"),
                           fact("eventLog", "row", "3")])
    ck lines == @["calltrace.highlight=4", "eventLog.row=3",
                  "state.root.cursor=2"]

whenEveryTestRan "the suite ran every assertion":
  check countedAssertions == ExpectedAssertions
