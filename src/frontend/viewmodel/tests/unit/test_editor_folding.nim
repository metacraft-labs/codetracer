## test_editor_folding.nim — `editor/folding.nim`: the one indentation-scope
## rule the editing core, the desktop's shared editor and the GPUI window all
## fold, guide and pin sticky headers by.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_folding.nim
##
## Pure functions over literal documents; no stand-in. The parity cases pin
## the rule the desktop drew before it moved here (the next NON-BLANK line
## decides; blank lines inside a block are hidden with it, blank lines after
## it are not), and the tab cases pin the arithmetic that replaced three
## different spellings of "a tab is N columns".

import std/[strutils, unittest]

import ../../editor/folding
import ../../editor/selection
import ../../editor/editor_state
import ../../editor/operations
import ../../editor/wrap

const Py = @[
  "def f(x):",       # 0  opens 0..4
  "    if x:",       # 1  opens 1..2
  "        return 1",# 2
  "",                # 3  blank inside the block
  "    return 2",    # 4
  "",                # 5  blank after the block: not hidden
  "print(f(1))"]     # 6

suite "indentation scopes":

  test "indent columns: spaces, tabs to the next stop, blank lines":
    check indentColumns("    x") == 4
    check indentColumns("\tx") == 4
    check indentColumns("  \tx") == 4            # a tab finishes the stop it is in
    check indentColumns("\t\tx", ColumnPolicy(tabSize: 8)) == 16
    check indentColumns(" \t x", ColumnPolicy(tabSize: 0)) == 3
    check indentColumns("") == -1
    check indentColumns(" \t ") == -1
    check indentColumns("x") == 0

  test "which lines open a scope, and where each ends":
    let s = indentScopesOf(Py)
    check s.foldableLines == @[0, 1]
    check s.scopeEnd(0) == 4
    check s.scopeEnd(1) == 2
    check s.scopeEnd(6) == 6                      # opens nothing
    check not s.opensScope(3)                     # a blank line opens nothing

  test "the next NON-BLANK line decides (the desktop's rule)":
    let s = indentScopesOf(@["a:", "", "    b"])
    check s.opensScope(0)
    check s.scopeEnd(0) == 2

  test "a tab-indented block folds like a space-indented one":
    let tabbed = indentScopesOf(@["int f() {", "\treturn 1;", "}"])
    check tabbed.foldableLines == @[0]
    check tabbed.scopeEnd(0) == 1
    # "  \t" and "\t" are the same indent at tab stop 4: neither opens a scope
    # over the other. Counting a tab as +4 regardless made the first deeper.
    let mixed = indentScopesOf(@["  \tx", "\ty"])
    check not mixed.opensScope(0)

  test "hidden ranges merge nested folds and ignore heads that open nothing":
    let s = indentScopesOf(Py)
    check s.hiddenRanges(@[0]) == @[(first: 1, last: 4)]
    check s.hiddenRanges(@[1, 0]) == @[(first: 1, last: 4)]
    check s.hiddenRanges(@[6]).len == 0

  test "guide levels carry a block's guide through its blank lines":
    let s = indentScopesOf(Py)
    check s.guideLevels(4) == @[0, 1, 2, 1, 1, 0, 0]
    # A window knows nothing past its last row: line 3 has no neighbour below.
    check s.guideLevels(4, 1, 3) == @[1, 2, 0]

  test "enclosing scopes, innermost first, including the line's own":
    let s = indentScopesOf(Py)
    check s.enclosingScopes(2) == @[1, 0]
    check s.enclosingScopes(1) == @[1, 0]
    check s.enclosingScopes(3) == @[0]
    check s.enclosingScopes(6).len == 0

suite "the core's fold commands use the same rule":

  test "fold-all folds exactly the lines that open a scope":
    let st = initEditorState(Py.join("\n"))
    let r = applyOperation(st, "fold-all", OpArgs(),
                           WrapSettings(policy: DefaultColumnPolicy))
    check r.state.folded == indentScopesOf(Py).foldableLines
