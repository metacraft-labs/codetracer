## test_vim_import_ignored_options.nim — a vimrc's recognised `set` options
## that nothing applies are reported as IGNORED, not as handled.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_vim_import_ignored_options.nim
##
## The import parses ten Vim options (`tabstop`, `number`, `scrolloff`, ...)
## and applies none of them itself. `sourceVimConfig` applies the ones the
## editor has a setting for (`editor_settings.VimOptionsWithSetting`) and
## reports the rest as ignored. This suite drives the real importer and the
## real `sourceVimConfig` over literal vimrc text; there is no stand-in.

import std/[strutils, unittest]

import ../../editing_core
import ../../keymap/vim_import

suite "recognised vimrc options are counted as ignored":

  test "each recognised option is ignored, and says why":
    let imp = importVimConfig("set tabstop=8\nset number\nset scrolloff=5\n")
    check recognisedOptionLines(imp) == 3
    check ignoredOptionLines(imp) == 3
    check reportedOptionLines(imp) == 0
    let rows = ignoredOptions(imp)
    check rows.len == 3
    check rows[0].line == 1
    check "tabstop" in rows[0].detail
    check "ignored" in rows[0].detail
    check rows[2].line == 3
    # The value is still parsed, for the day a setting reads it.
    check imp.options[voTabstop].number == 8

  test "an unknown option is reported, not ignored":
    let imp = importVimConfig("set frobnitz=3\n")
    check ignoredOptionLines(imp) == 0
    check reportedOptionLines(imp) == 1

  test "the status line names the ignored options":
    let c = sourceVimConfig("~/.vimrc",
                            "nnoremap Q D\nset tabstop=4\nset relativenumber\n")
    check c.ignoredOptions.len == 2
    let line = sourcedSummary(c)
    check "1 of 1 mapping line(s) translated" in line
    check "2 option setting(s) ignored" in line
    check "first at line 2" in line

  test "an option the caller applies is not counted as ignored":
    let imp = importVimConfig("set tabstop=8\nset number\nset scrolloff=5\n")
    check ignoredOptionLines(imp, {voScrolloff}) == 2
    let rows = ignoredOptions(imp, {voScrolloff})
    check rows.len == 2
    check rows[0].line == 1
    check rows[1].line == 2
    let c = sourceVimConfig("~/.vimrc", "set scrolloff=5\nset tabstop=4\n")
    check c.appliedOptions == 1
    check c.ignoredOptions.len == 1
    check c.ignoredOptions[0].line == 2
    check c.options[voScrolloff].number == 5
    let line = sourcedSummary(c)
    check "1 option setting(s) applied" in line
    check "1 option setting(s) ignored" in line

  test "a vimrc with no options says nothing about options":
    let c = sourceVimConfig("~/.vimrc", "nnoremap Q D\n")
    check c.ignoredOptions.len == 0
    check c.appliedOptions == 0
    check "ignored" notin sourcedSummary(c)
    check "applied" notin sourcedSummary(c)
