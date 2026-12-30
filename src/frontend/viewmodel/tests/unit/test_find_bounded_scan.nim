## test_find_bounded_scan.nim — the find session's bounded, incremental scan
## (find_vm's "The bounded scan" section), on the C and the JS backend
## (vm-unit and vm-unit-js), driven frame by frame on a FAKE CLOCK: each
## frame is one `continueScan` call with a fixed budget, so what happens at
## frame N is the same on every run and every host.
##
## What is graded:
##
## * **The chunks' matches are the document's**: for every pattern class
##   the matcher has (literal, case-folded, whole word, regular expressions
##   with empty matches, `^` / `$`, non-ASCII text), with and without Find in
##   Selection, a document that does and does not end in a line break, and
##   the empty document, the match set the scan builds over many frames
##   equals `matchesOf` over the whole document.
## * **A keystroke stays within its budget**: on a 200,000-line document a
##   typed character returns with the scan unfinished, and the current
##   match near the origin — 150,000 lines down — already selected by the
##   probe.
## * **The count while counting**: `? of ?`, then `i of n+` / `? of n+`,
##   then the exact `i of N`; `scanning` holds until the last frame.
## * **A pending match is decided by the scan**: when the probe finds none,
##   the frame the scan passes the origin selects it and returns its reveal;
##   when it wraps, the last frame decides the wrapped one; backward too.
## * **Typing or an edit restarts the scan** (CTUI-10's rule: a match set is
##   never narrowed incrementally).
## * the window's highlights are right while the scan is still running.
##
## ## No mocks
## The shipped editing core and matcher over documents written as data. The
## fake clock is the frame count itself: nothing in the scan reads time.

import std/[strutils, unittest]
import ../../../../common/assertion_tally

import ../../editing_core
import ../../viewmodels/find_vm

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 216

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc tiny(model = bkCua; units = 64): FindDefaults =
  ## Today's defaults with a keystroke budget small enough that a document
  ## of a few hundred bytes is scanned across frames.
  result = findDefaultsFor(model)
  result.keystrokeScanUnits = units

proc open(d: var EditingDocument; x: FindDefaults; backward = false;
          caretLine = 0): FindVM =
  d.moveCaretTo(caretLine, 0)
  discard result.openFind(d, d.model, "e", backward, fsNone, 1, 0,
                          defaults = x)

proc drain(f: var FindVM; d: var EditingDocument; units: int): int =
  ## Run frames until the scan is done; how many it took.
  while f.scanning:
    discard f.continueScan(d, units)
    inc result
    doAssert result < 1_000_000

proc corpus(lines: int; trailing: bool): string =
  for i in 0 ..< lines:
    result.add "line " & $i & ": foo Foo foo_bar café FOO\t[x]"
    if i < lines - 1 or trailing: result.add '\n'

suite "the chunks' matches are the document's":
  test "every pattern class, scope or not, either ending":
    var cases = 0
    for trailing in [false, true]:
      let text = corpus(40, trailing)
      for (pattern, opts) in [
          ("foo", MatchOptions()),
          ("foo", MatchOptions(caseSensitive: true)),
          ("foo", MatchOptions(wholeWord: true)),
          ("café", MatchOptions()),
          ("CAFÉ", MatchOptions()),
          ("o", MatchOptions(caseSensitive: true)),
          ("^", MatchOptions(regex: true)),
          ("$", MatchOptions(regex: true)),
          ("x*", MatchOptions(regex: true)),
          ("f[a-z]+", MatchOptions(regex: true)),
          ("\\d+:", MatchOptions(regex: true, wholeWord: true)),
          ("^line 3", MatchOptions(regex: true, caseSensitive: true)),
          ("\\[x\\]$", MatchOptions(regex: true))]:
        for scoped in [false, true]:
          for units in [1, 17, 200]:
            var d = initEditingDocument("t.txt", text, bkCua)
            var f = d.open(tiny(units = units))
            if scoped:
              d.selectSpan(300, 1400)
              discard f.toggleInSelection(d)
            if opts.regex: discard f.toggleRegex(d)
            if opts.caseSensitive: discard f.toggleCase(d)
            if opts.wholeWord: discard f.toggleWholeWord(d)
            discard f.setQuery(d, pattern)
            discard f.drain(d, units)
            let want = matchesOf(d.state.doc, pattern, d.state.search.options,
                                 scope = f.scope)
            ck f.matches == want
            inc cases
            discard f.cancel(d)
    ck cases == 2 * 13 * 2 * 3

  test "the empty document, and one line with no break":
    for text in ["", "foo", "\n", "\n\n"]:
      for pattern in ["foo", "^"]:
        var d = initEditingDocument("t.txt", text, bkCua)
        var f = d.open(tiny(units = 1))
        if pattern == "^": discard f.toggleRegex(d)
        discard f.setQuery(d, pattern)
        discard f.drain(d, 1)
        ck f.matches == matchesOf(text, pattern, d.state.search.options)
        discard f.cancel(d)

  test "a pattern that can match a line break is searched whole":
    var d = initEditingDocument("t.txt", corpus(40, true), bkCua)
    var f = d.open(tiny(units = 8))
    discard f.toggleRegex(d)
    discard f.setQuery(d, "\\]\\nline")
    ck not f.scanning                       # within the keystroke
    ck f.matches.len == 39
    discard f.cancel(d)

suite "a keystroke stays within its budget":
  test "200,000 lines: the scan unfinished, the match near the origin found":
    var text = newStringOfCap(200_000 * 12)
    for i in 0 ..< 200_000:
      text.add(if i == 150_007: "needle here\n" else: "plain text\n")
    var d = initEditingDocument("big.txt", text, bkCua)
    var f = d.open(findDefaultsFor(bkCua), caretLine = 150_000)
    discard f.typeText(d, "needl")
    ck f.scanning                           # the keystroke did not read it all
    ck f.hasCurrent                          # the probe found it
    let m = d.state.selection.mainRange
    ck d.state.doc[m.rangeFrom ..< m.rangeTo] == "needl"
    ck f.countText(d) == "? of ?"
    var frames = 0
    while f.scanning:
      discard f.continueScan(d)
      inc frames
    ck frames >= 1
    ck f.countText(d) == "1 of 1"
    let marks = f.marksInWindow(d, 150_000, 20)
    ck marks.len == 1 and marks[0].line == 150_008 and marks[0].current
    discard f.cancel(d)

suite "the count while counting":
  test "? of ?, then i of n+, then the exact count":
    let text = corpus(60, true)
    var d = initEditingDocument("t.txt", text, bkCua)
    var f = d.open(tiny(units = 40), caretLine = 30)
    discard f.setQuery(d, "foo_bar")
    ck f.hasCurrent                         # line 31's, by the probe
    ck f.countText(d).startsWith("? of ")
    var seen: seq[string] = @[]
    while f.scanning:
      discard f.continueScan(d, 400)
      seen.add f.countText(d)
    ck seen[^1] == "31 of 60"
    var plusSeen = false
    var knownSeen = false
    for t in seen[0 ..< ^1]:
      ck t.endsWith("+")
      if t.startsWith("? of "): plusSeen = true
      if t.startsWith("31 of "): knownSeen = true
    ck plusSeen and knownSeen
    ck not f.scanning
    discard f.cancel(d)

suite "a pending match is decided by the scan":
  test "forward: the frame that passes the origin selects it":
    var text = ""
    for i in 0 ..< 100: text.add(if i == 80: "target\n" else: "filler\n")
    var d = initEditingDocument("t.txt", text, bkCua)
    var f = d.open(tiny(units = 20), caretLine = 10)
    discard f.setQuery(d, "target")
    ck not f.hasCurrent                     # beyond the probe
    ck d.state.selection.mainRange.head == 70   # the origin kept
    var reveal = FindReveal()
    var frames = 0
    while f.scanning and reveal.line == 0:
      reveal = f.continueScan(d, 50).reveal
      inc frames
    ck reveal.line == 81
    ck f.hasCurrent and not f.wrapped
    let m = d.state.selection.mainRange
    ck (m.rangeFrom, m.rangeTo) == (560, 566)
    ck frames > 1
    discard f.drain(d, 50)
    ck f.countText(d) == "1 of 1"
    discard f.cancel(d)
    ck d.state.selection.mainRange.head == 70

  test "wrapped: the last frame decides the first match":
    var text = ""
    for i in 0 ..< 100: text.add(if i == 5: "target\n" else: "filler\n")
    var d = initEditingDocument("t.txt", text, bkCua)
    var f = d.open(tiny(units = 20), caretLine = 50)
    discard f.setQuery(d, "target")
    ck not f.hasCurrent
    var decided = FindReveal()
    while f.scanning:
      let step = f.continueScan(d, 30)
      if step.reveal.line > 0: decided = step.reveal
    ck decided.line == 6
    ck f.wrapped
    ck f.wrapText == WrappedForwardText
    discard f.cancel(d)

  test "backward: the last before the origin":
    var text = ""
    for i in 0 ..< 100:
      text.add(if i in [5, 20]: "target\n" else: "filler\n")
    var d = initEditingDocument("t.txt", text, bkVim)
    var f = d.open(tiny(bkVim, units = 20), backward = true, caretLine = 90)
    discard f.setQuery(d, "target")
    ck not f.hasCurrent
    discard f.drain(d, 25)
    ck f.current == MatchSpan(a: 140, b: 146)   # line 21's
    ck not f.wrapped
    discard f.cancel(d)

  test "no match anywhere: decided as none, the origin kept":
    var d = initEditingDocument("t.txt", corpus(50, true), bkCua)
    var f = d.open(tiny(units = 10), caretLine = 20)
    discard f.setQuery(d, "absent")
    discard f.drain(d, 10)
    ck not f.hasCurrent
    ck f.countText(d) == NoMatchesText
    ck d.state.selection.mainRange.head == d.state.doc.find("line 20")
    discard f.cancel(d)

  test "stepping first leaves the user's match alone":
    var text = ""
    for i in 0 ..< 100: text.add(if i in [3, 80]: "target\n" else: "filler\n")
    var d = initEditingDocument("t.txt", text, bkCua)
    var f = d.open(tiny(units = 20), caretLine = 10)
    discard f.setQuery(d, "target")
    discard f.step(d, true)                 # the walk finds line 81's
    ck f.current == MatchSpan(a: 560, b: 566)
    discard f.drain(d, 30)
    ck f.current == MatchSpan(a: 560, b: 566)
    ck f.countText(d) == "2 of 2"
    discard f.cancel(d)

suite "typing or an edit restarts the scan":
  test "a typed character starts over; an edit does too":
    var d = initEditingDocument("t.txt", corpus(80, true), bkCua)
    var f = d.open(tiny(units = 30))
    discard f.setQuery(d, "fo")
    discard f.continueScan(d, 200)
    ck f.scanning
    discard f.typeText(d, "o_")
    ck f.matches.len <= 1                  # started over
    discard f.drain(d, 200)
    ck f.matches.len == 80
    d.moveCaretTo(0, 0)
    discard d.applyNamed("insert-text", OpArgs(text: "foo_ "), 0)
    let step = f.continueScan(d, 200)
    ck step.more
    discard f.drain(d, 200)
    ck f.matches.len == 81
    ck f.matches == matchesOf(d.state.doc, "foo_", d.state.search.options)
    discard f.cancel(d)

  test "a closed session scans nothing":
    var d = initEditingDocument("t.txt", corpus(10, true), bkCua)
    var f: FindVM
    ck not f.scanning
    let step = f.continueScan(d, 100)
    ck not step.more and not step.changed

suite "the highlights while scanning":
  test "the window's marks equal the finished set's":
    var d = initEditingDocument("t.txt", corpus(300, true), bkCua)
    var f = d.open(tiny(units = 50), caretLine = 200)
    discard f.setQuery(d, "foo")
    ck f.scanning
    let during = f.marksInWindow(d, 190, 30)
    discard f.drain(d, 500)
    let after = f.marksInWindow(d, 190, 30)
    ck during.len == 30 * 4
    ck during == after
    discard f.cancel(d)

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
