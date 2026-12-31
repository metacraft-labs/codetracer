## test_vim_import_ignored_options.nim — a vimrc's recognised `set` options
## are reported as IGNORED, not as handled.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_vim_import_ignored_options.nim
##
## The import parses ten Vim options (`tabstop`, `number`, `scrolloff`, ...)
## and no CodeTracer setting applies any of them yet. This suite drives the
## real importer and the real `sourceVimConfig` over literal vimrc text; there
## is no stand-in.

import std/[strutils, unittest]

import ../../editing_core
import ../../keymap/vim_import
import ../../../test_support/vim_import_hooks

suite "recognised vimrc options are counted as ignored":

  test "a recognised option no setting applies is ignored, and says why":
    let imp = importVimConfig("set shiftwidth=8\nset ignorecase\nset wrap\n")
    check recognisedOptionLines(imp) == 3
    check ignoredOptionLines(imp) == 3
    check reportedOptionLines(imp) == 0
    let rows = ignoredOptions(imp)
    check rows.len == 3
    check rows[0].line == 1
    check "shiftwidth" in rows[0].detail
    check "ignored" in rows[0].detail
    check rows[2].line == 3
    # The value is still parsed, for the day a setting reads it.
    check imp.options[voShiftwidth].number == 8

  test "the approved options are applied, as :set items":
    let imp = importVimConfig("set tabstop=8\nset noexpandtab\nset rnu\nset so=3\nset ic\n")
    check ignoredOptionLines(imp) == 1
    check appliedOptions(imp) == @[(word: "tabstop", value: "8"),
                                   (word: "noexpandtab", value: ""),
                                   (word: "relativenumber", value: ""),
                                   (word: "scrolloff", value: "3")]

  test "an unknown option is reported, not ignored":
    let imp = importVimConfig("set frobnitz=3\n")
    check ignoredOptionLines(imp) == 0
    check reportedOptionLines(imp) == 1

  test "the status line names the ignored options":
    let c = sourceVimConfig("~/.vimrc",
                            "nnoremap Q D\nset tabstop=4\nset ignorecase\nset wrap\n")
    check c.ignoredOptions.len == 2
    check c.settingItems == @[(word: "tabstop", value: "4")]
    let line = sourcedSummary(c)
    check "1 of 1 mapping line(s) translated" in line
    check "1 option setting(s) applied" in line
    check "2 option setting(s) ignored" in line
    check "first at line 3" in line

  test "a vimrc with no options says nothing about options":
    let c = sourceVimConfig("~/.vimrc", "nnoremap Q D\n")
    check c.ignoredOptions.len == 0
    check "ignored" notin sourcedSummary(c)
