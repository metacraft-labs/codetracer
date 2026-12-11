## test_vim_import_mapping_edges.nim — edges of the `.vimrc` importer
## (`keymap/vim_import`) that its header and doc comments promise, each over a
## small inline file:
##
##   * `:map` and `:noremap` install in Operator-pending mode as well as in
##     Normal and the visual modes, as Vim's do
##     (https://vimhelp.org/map.txt.html#map-overview);
##   * a right-hand side that ends in the middle of a key sequence names no
##     complete operation: it is REPORTED, naming the unfinished key, and never
##     bound to the part before it (`translateRhsKeys`);
##   * a `<unique>` mapping is refused over the SAME chord in the SAME modes,
##     and only there;
##   * an `:unmap` that covers only some of a mapping's modes NARROWS the
##     mapping instead of deleting it (`removeBindings`);
##   * `mapleader` is read only from an assignment at column zero; a
##     TAB-indented one is indented (`readMapleader`);
##   * `countMappingLines`, the partition law's second count, reads an
##     ex-style leading `:` as the importer does;
##   * `isTextEntryMode`: Insert and Replace accept text, no other mode does;
##   * `describeReport` ends with the line as the user wrote it.
##
## No mocks: the importer's public functions.

import std/[strutils, unittest]
import ../../../../common/assertion_tally

import ../../keymap/vim_import

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's runtime assertion count.
const ExpectedAssertions = 24

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const NvoModes = {emNormal, emOperatorPending, emVisual, emVisualLine,
                  emVisualBlock}
  ## Where Vim's `:map` applies: Normal, Visual (and Select) and
  ## Operator-pending.

suite "the modes a map family installs in":

  test ":map and :noremap install in Operator-pending mode too":
    let imp = importVimConfig("map Q 0\nnoremap W $\n")
    ck boundLines(imp) == 2
    for o in imp.outcomes:
      if o.kind == lkMapping:
        ck o.outcome == okBinding and o.modes == NvoModes

  test "Insert and Replace accept text, no other mode does":
    var textEntry: set[EditingMode] = {}
    for m in EditingMode:
      if isTextEntryMode(m): textEntry.incl m
    ck textEntry == {emInsert, emReplace}

suite "a right-hand side that ends in the middle of a key sequence":

  test "is reported naming the unfinished key, not bound to what came before":
    # `0` is a whole motion and `g` only starts one (`gg`, `gj`, …).
    let imp = importVimConfig("nnoremap x 0g\n")
    ck translatedMappingLines(imp) == 0
    ck reportedMappingLines(imp) == 1
    ck imp.report.len == 1 and imp.report[0].reason == irNoOperation and
       imp.report[0].detail == "the right-hand side reaches 'g', which " &
         "this editor's Vim keymap binds to no operation"

  test "a lone prefix is reported by its name too":
    let imp = importVimConfig("nnoremap x g\n")
    ck imp.report.len == 1 and imp.report[0].detail.contains("'g'")

suite "<unique>":

  test "refused over the same chord in the same modes":
    let imp = importVimConfig("nnoremap Q 0\nnnoremap <unique> Q $\n")
    ck uniqueRefusedLines(imp) == 1

  test "a different chord in the same modes is not claimed":
    let imp = importVimConfig("nnoremap Q 0\nnnoremap <unique> W $\n")
    ck uniqueRefusedLines(imp) == 0
    ck boundLines(imp) == 2

  test "the same chord in other modes is not claimed":
    let imp = importVimConfig("nnoremap Q 0\nvnoremap <unique> Q $\n")
    ck uniqueRefusedLines(imp) == 0
    ck boundLines(imp) == 2

suite "an :unmap that covers some of a mapping's modes":

  test "narrows the mapping to the modes it does not cover":
    let imp = importVimConfig("map Q 0\nnunmap Q\n")
    ck unbindLines(imp) == 1
    ck imp.keymap.bindings.len == 1
    ck imp.keymap.bindings[0].chords == @["Q"] and
       imp.keymap.bindings[0].scope.modes == NvoModes - {emNormal}

suite "mapleader, read at column zero only":

  test "a TAB-indented assignment is not unconditional":
    let imp = importVimConfig("\tlet mapleader = \",\"\nnnoremap <leader>q 0\n")
    ck not imp.mapleaderResolved
    ck reportedMappingLines(imp) == 1
    ck imp.report.len == 1 and imp.report[0].reason == irVimscript

  test "the same assignment at column zero is read":
    ck importVimConfig("let mapleader = \",\"\n").mapleaderResolved

suite "the partition law over an ex-style line":

  test "a leading ':' is read as the importer reads it":
    let text = ":nnoremap Q 0\n"
    let imp = importVimConfig(text)
    ck countMappingLines(text) == 1
    ck translatedMappingLines(imp) + reportedMappingLines(imp) ==
       countMappingLines(text)

suite "the report":

  test "a report line ends with the line as written":
    let imp = importVimConfig("nnoremap Q :w<CR>\n")
    ck imp.report.len == 1
    ck describeReport(imp.report[0]) ==
       "line 1: invokes Vimscript — the right-hand side runs an Ex command " &
       "or a Vimscript expression\n    nnoremap Q :w<CR>"

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
