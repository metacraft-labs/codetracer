## test_editor_examples_named.nim — every operation the example suites were
## written for is named by one of them, and every one of those names is real.
##
## `test_editor_vocabulary_laws` runs all 257 operations over a corpus, but a
## law can hold while an operation does the wrong thing, so the laws are not
## where an operation's MEANING is pinned. An audit on 2026-12-10 found 65 of
## the 257 named by no test at all — `git grep -F <name> -- 'src/**/tests/**'`
## finding nothing — mostly the `select-` forms of the motions and the
## inner / around text objects; a further set named only by the vocabulary
## generator (`toggle-comment`, `swap-line-up`, `kill-line`, …); and six
## product operations of the catalogue named by no example. The example
## suites (`test_editor_examples_*.nim`) pin what each one means — a chord of a
## shipped base pressed through `editing_core.applyKey`, the text and the
## selection compared with VS Code's (or Emacs's, or Vim's) answer.
##
## This suite keeps that true. It reads the example suites' sources at compile
## time and fails, naming each name, for any operation below that none of
## them names, and for any name below that is not an operation (a renamed
## operation would otherwise leave a stale name here that no suite needs to
## mention).
##
## The motion and text-object names are generated here from their families
## (`move-` / `extend-` / `select-` × the motion, `select-inner-` /
## `select-around-` × the object), so this file does not spell them and the
## literal search above finds them in the example suites alone.
##
## A new example suite is added to `ExampleSources`.

import std/[strutils, unittest]

import ../../../../common/assertion_tally
import ../../editor/operations
import ../../keymap/operation_catalogue

const ExpectedAssertions = 6

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  ExampleSources = [
    ("test_editor_examples_comments.nim",
     staticRead("test_editor_examples_comments.nim")),
    ("test_editor_examples_find.nim",
     staticRead("test_editor_examples_find.nim")),
    ("test_editor_examples_folding.nim",
     staticRead("test_editor_examples_folding.nim")),
    ("test_editor_examples_kill_yank.nim",
     staticRead("test_editor_examples_kill_yank.nim")),
    ("test_editor_examples_line_ops.nim",
     staticRead("test_editor_examples_line_ops.nim")),
    ("test_editor_examples_motion.nim",
     staticRead("test_editor_examples_motion.nim")),
    ("test_editor_examples_multi_cursor.nim",
     staticRead("test_editor_examples_multi_cursor.nim")),
    ("test_editor_examples_scrolling.nim",
     staticRead("test_editor_examples_scrolling.nim")),
    ("test_editor_examples_selection.nim",
     staticRead("test_editor_examples_selection.nim"))]

  PinnedMotions = [
    "char-left", "char-right", "char-forward", "char-backward",
    "group-left", "group-forward", "group-backward",
    "subword-forward", "subword-backward",
    "word-start-left", "word-end-right",
    "line-start", "line-end", "line-start-smart",
    "doc-start", "doc-end", "line-number", "matching-bracket",
    "paragraph-forward", "paragraph-backward",
    "search-next", "search-prev", "mark", "jump-back", "jump-forward"]
    ## Every form of each: `move-`, `extend-`, `select-`.

  PinnedObjects = [
    "word", "subword", "line", "paragraph", "parens", "brackets", "braces",
    "angle", "quote-single", "quote-double", "quote-back", "tag",
    "indent-block"]
    ## Both forms of each: `select-inner-`, `select-around-`.

  PinnedCommands = [
    "toggle-comment", "swap-line-up", "swap-line-down", "copy-line-up",
    "copy-line-down", "open-line-above", "delete-trailing-whitespace",
    "add-cursor-at-next-match", "move-last-cursor-to-next-match",
    "expand-line-selection", "fold-recursively", "kill-line", "yank-pop",
    "set-mark", "exchange-point-and-mark"]
    ## Named, before the example suites, only by the vocabulary generator.

  PinnedProductOperations = [
    "editor.scroll-page-up", "editor.scroll-page-down",
    "editor.scroll-line-up", "find.toggle-preserve-case",
    "find.replace-one", "find.select-all-matches"]
    ## Namespaced operations of the catalogue, which a key hands back to the
    ## product (`KeyApplication.productOperation`) or the find layer routes.

  NameChars = {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_', '.'}

let examples = @ExampleSources
  ## Copied once into a variable: a `for` loop over the const itself would
  ## have its literal substituted at every access under `nim js`
  ## (`ci/test/js-const-iteration-test.sh`).

func pinned(): seq[string] =
  for m in PinnedMotions:
    for form in ["move-", "extend-", "select-"]:
      result.add form & m
  for o in PinnedObjects:
    for form in ["select-inner-", "select-around-"]:
      result.add form & o
  for c in PinnedCommands: result.add c
  for p in PinnedProductOperations: result.add p

func namesAsToken(source, name: string): bool =
  ## `name` occurs in `source` as a whole name: not as part of a longer one
  ## (`set-mark` inside a longer `set-mark-…`).
  var i = source.find(name)
  while i >= 0:
    let j = i + name.len
    let before = if i == 0: ' ' else: source[i - 1]
    let after = if j >= source.len: ' ' else: source[j]
    if before notin NameChars and after notin NameChars: return true
    i = source.find(name, i + 1)
  false

suite "the example suites name every operation they exist for":
  test "the pinned list is the whole list":
    # Two empty set differences prove nothing on their own; the count is
    # what says no family was dropped.
    ck pinned().len == 3 * PinnedMotions.len + 2 * PinnedObjects.len +
                       PinnedCommands.len + PinnedProductOperations.len
    ck pinned().len == 122

  test "every pinned name is an operation":
    var vocabulary: seq[string] = @[]
    for o in operations(): vocabulary.add o.name
    var unknown: seq[string] = @[]
    for name in pinned():
      let known = if '.' in name: isCatalogued(name) else: name in vocabulary
      if not known: unknown.add name
    if unknown.len > 0: echo "not an operation: ", unknown.join(", ")
    ck unknown.len == 0

  test "every example suite was read":
    var empty: seq[string] = @[]
    for (file, source) in examples:
      if source.len == 0: empty.add file
    ck empty.len == 0
    ck examples.len == 9

  test "every pinned name is named by an example suite":
    var unnamed: seq[string] = @[]
    for name in pinned():
      var found = false
      for (file, source) in examples:
        if source.namesAsToken(name):
          found = true
          break
      if not found: unnamed.add name
    if unnamed.len > 0: echo "named by no example suite: ", unnamed.join(", ")
    ck unnamed.len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
