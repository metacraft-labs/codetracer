## test_plat111_files_keys.nim — PLAT-111, Tier 1: in a replay, the keyboard
## moves the Files tree's selected row.
##
## `spec/GUI/Core-Panes/Filesystem-Pane.md` (keyboard paragraph): "while the
## Files pane has the focus: `Up` / `Down` (the modal bases' `j` / `k`),
## `PageUp` / `PageDown`, `Home` / `End` move the selected row". Edit mode met
## it; a replay's tree (`FileTreeModel.entries`) did not: `Down` left the row
## where it was, with the screen-reader mode on or off, which made the tree
## unreachable row by row for a keyboard-only or screen-reader user
## (codetracer-pm milestones/CodeTracer-Platform.milestones.org PLAT-111).
##
## The tree is a replay's, as `test_files_node_menu_tui.nim` builds one: a
## `FilesystemVM` rooted at a recording folder and the rows the terminal draws
## for it. Each key goes through `handleToken`, the bytes a terminal sends, in
## every base keymap, with the screen-reader mode off and on. The selected row
## is read from the model and from the frame.

import std/[options, strutils, unittest]

import codetracer_embed
import ct_docking_layout/layout_model

import ../app/runtime
import ../app/theme/capabilities
import ../app/views/file_tree

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 94

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 140
  Rows = 40
  Entries = 60
    ## More rows than the pane shows, so a page is less than the tree.
  Down = "\x1b[B"
  Up = "\x1b[A"
  PageDown = "\x1b[6~"
  PageUp = "\x1b[5~"
  Home = "\x1b[H"
  End = "\x1b[F"

proc caps(reader: bool): TerminalCapabilities =
  var flags = initCapabilityFlags()
  flags.choices.screenReader = some(reader)
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    flags, TerminalProbe(), TerminalPrefs(), TerminalChoices())

proc replayRuntime(reader: bool; base: BaseKeymap): TuiRuntime =
  ## A runtime holding a replay's Files tree (no Edit mode), the Files pane
  ## focused, `base` the active keymap.
  let app = newTuiApp()
  var nodes: seq[FilesystemEntryNode]
  var rows = @[FileTreeEntry(text: "app", depth: 0, isFolder: true,
                             path: "/rec/app", expanded: true)]
  for i in 1 ..< Entries:
    let name = "m" & align($i, 2, '0') & ".py"
    nodes.add FilesystemEntryNode(text: name, path: "/rec/app/" & name)
    rows.add FileTreeEntry(text: name, depth: 1, path: "/rec/app/" & name)
  let vm = createFilesystemVM(nil)
  vm.setRoot(FilesystemEntryNode(text: "app", path: "/rec/app",
                                 isFolder: true, children: nodes))
  app.filesVM = vm
  app.fileTree = initFileTreeModel(rows)
  result = newTuiRuntime(app, caps(reader), Cols, Rows)
  discard result.enableLayoutBinding()
  result.selectBase(base, ksFlag)
  doAssert result.focusHostedPane(paneFileTree)

proc selected(rt: TuiRuntime): int = rt.app.fileTree.selected

suite "PLAT-111: a replay's Files tree moves by the keyboard":

  for reader in [false, true]:
    for base in BaseKeymap:
      let label = "screen reader " & (if reader: "on" else: "off") &
                  ", " & $base & " base"
      test "the six keys move the selected row (" & label & ")":
        let rt = replayRuntime(reader, base)
        let (had, focused) = rt.focus.focusedPane()
        ck had and focused == paneFileTree
        ck rt.selected == -1
        discard rt.handleToken(Down, 0)
        checkpoint("after Down: " & $rt.selected)
        ck rt.selected == 0
        discard rt.handleToken(Down, 0)
        ck rt.selected == 1
        discard rt.handleToken(Up, 0)
        ck rt.selected == 0
        discard rt.handleToken(PageDown, 0)
        checkpoint("after PageDown: " & $rt.selected)
        ck rt.selected > 1 and rt.selected < Entries - 1
        let paged = rt.selected
        discard rt.handleToken(PageUp, 0)
        ck rt.selected < paged
        discard rt.handleToken(End, 0)
        checkpoint("after End: " & $rt.selected)
        ck rt.selected == Entries - 1
        discard rt.handleToken(Home, 0)
        ck rt.selected == 0
        # The frame shows the row the model selected: the selected entry's
        # name is drawn in the Files pane.
        discard rt.handleToken(Down, 0)
        ck rt.selected == 1
        ck rt.shellScreenOf().rows.join("\n").contains("m01.py")

  for base in [bkVim, bkKakoune]:
    test "the modal bases' j and k move it too (" & $base & ")":
      let rt = replayRuntime(false, base)
      discard rt.handleToken("j", 0)
      ck rt.selected == 0
      discard rt.handleToken("j", 0)
      ck rt.selected == 1
      discard rt.handleToken("k", 0)
      ck rt.selected == 0

  test "every assertion ran":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
