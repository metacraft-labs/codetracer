## test_editor_display_options_tui.nim — the approved editor display options
## in the terminal's Edit pane: line numbers (on, relative, off), rendered
## whitespace, the matching-bracket highlight and the occurrence highlight,
## each as the user sees it on the grid, and the menu item and `:set` line
## that change them.
##
## codetracer-pm `GUI/Editor-Configuration-Options.md` §8.1 and
## `Configuration/CodeTracer-Configuration.md` §5.3. The cases drive the
## shipped buffer and session (`edit_binding`), the shipped settings value
## and its menu items (`editor_settings`, `editor_menu`), and paint the
## shipped pane into a real grid; nothing is stood in for, and nothing here is
## timed.

import std/[strutils, unittest]

import codetracer_embed

import ../app/edit_binding
import ../app/views/[edit_pane, styled_row]

const
  Doc = "f(a, b)\n  x  y\nend\n"
  Area = CellArea(col: 0, row: 0, width: 50, height: 8)

proc paint(s: EditSession; buf: EditBuffer): tuple[screen: EditPaneScreen;
                                                     grid: StyledGrid;
                                                     text: seq[string]] =
  result.grid = newStyledGrid(Area.width, Area.height)
  result.screen = paintEditPane(result.grid, Area, s.editPaneModelFor(buf))
  for r in Area.row ..< Area.row + Area.height:
    result.text.add rowText(result.grid.rowSpansIn(r, Area.col, Area.width))

proc session(settings: EditorSettings): (EditSession, EditBuffer) =
  let s = newEditSession()
  s.editorSettings = settings
  discard s.openFile("t.py", Doc)
  (s, s.activeBuffer())

suite "the Edit pane draws the editor's display options":

  test "line numbers: on, relative to the caret's line, and off":
    var st = defaultEditorSettings()
    st.lineNumbers = lnRelative
    let (s, buf) = session(st)
    buf.moveCaretTo(1, 0)                 # line 2
    let p = paint(s, buf)
    check p.text[1].strip.startsWith("1")        # one line above the caret
    check p.text[2].strip.startsWith("2")        # the caret's own line
    check p.text[3].strip.startsWith("1")        # one line below
    s.editorSettings.lineNumbers = lnOff
    let off = paint(s, buf)
    check off.screen.gutterWidth < p.screen.gutterWidth
    check not off.text[1].contains("1")

  test "whitespace: all draws a glyph on every blank, none draws none":
    var st = defaultEditorSettings()
    st.renderWhitespace = rwAll
    let (s, buf) = session(st)
    let p = paint(s, buf)
    let gw = p.screen.gutterWidth
    check p.grid.runeAt(2, gw) in ["·", "."]
    check p.grid.runeAt(2, gw + 1) in ["·", "."]
    s.editorSettings.renderWhitespace = rwNone
    let none = paint(s, buf)
    check none.grid.runeAt(2, gw) == " "

  test "the matching brackets are bold and underlined":
    let (s, buf) = session(defaultEditorSettings())
    buf.moveCaretTo(0, 1)                 # on `(`
    let p = paint(s, buf)
    let gw = p.screen.gutterWidth
    let open = p.grid.styleAt(1, gw + 1)
    let close = p.grid.styleAt(1, gw + 6)
    check open.bold and open.underline
    check close.bold and close.underline
    s.editorSettings.matchBrackets = mbNever
    let never = paint(s, buf)
    check not never.grid.styleAt(1, gw + 6).bold

  test "the occurrences of the word at the caret are underlined":
    let (s, buf) = session(defaultEditorSettings())
    discard s.openFile("u.py", "foo = foo + 1\n")
    let b2 = s.activeBuffer()
    b2.moveCaretTo(0, 1)
    let p = paint(s, b2)
    let gw = p.screen.gutterWidth
    check p.grid.styleAt(1, gw + 6).underline   # the second `foo`
    check not p.grid.styleAt(1, gw + 4).underline
    discard buf

suite "the menu items and :set change them":

  test "View › Line Numbers › Relative, then :set nonumber norelativenumber":
    var st = defaultEditorSettings()
    let o = st.applyEditorMenuAction(emaLineNumbersRelative)
    check o.ok and o.key == LineNumbersKey and st.lineNumbers == lnRelative
    let r = st.runEditorSetLine(":set nonu nornu")
    check r.handled and st.lineNumbers == lnOff
