## test_editor_dom_frame_contracts.nim — promises of the shared editor's DOM
## frame (`view_vocabulary/editor_dom_frame`) that its main suite
## (`test_editor_dom_frame.nim`) does not reach, each held through the
## module's exported procs:
##
##   * the line index moved through an edit that REMOVES line breaks (joining
##     two lines, deleting a selection across lines) equals a rebuilt one —
##     the flat index is what the desktop's shared editor moves on every
##     keystroke;
##   * Monaco's UTF-16 columns over three-byte characters (CJK text, `€`),
##     one unit each;
##   * decorations whose version the timeline has forgotten are clamped to
##     the document;
##   * Monaco's whole-line rule for a range that ends at column 1 of a line,
##     and `after` content injected where its range ends, mid-line;
##   * the vertical layout's view zones: a zone shown in hidden areas (the
##     unified diff's collapsed-region band) keeps its height, and zones
##     after one line are stacked by their `order`;
##   * the word at a position when the word starts the line;
##   * the line diff of a pair too large for its table.
##
## No mocks: every value is the shipped type, built by the shipped code over
## a real `EditingDocument` where a document is involved.

import std/[strutils, tables, unittest]
import ../../../../common/assertion_tally

import ../../editing_core
import ../../editor/[document_version, change_set]
from ../../editor/operations import OpArgs
import ../../../view_vocabulary/editor_dom_frame
import ../../../tui/app/syntax/[lexical, token_class]

var countedAssertions = 0
const ExpectedAssertions = 36

template ck(condition: untyped) =
  inc countedAssertions
  check condition

suite "the line index follows an edit that removes line breaks":
  test "joining two lines moves the index as a rebuild does":
    # Backspace at column 1 of the second line and Delete at the end of the
    # first each remove the line break between "ab" and "cd".
    for (op, line, column) in [("delete-char-backward", 1, 0),
                               ("delete-char-forward", 0, 2)]:
      var d = initEditingDocument("/src/main.py", "ab\ncd\nef\n")
      let before = d.timeline.version
      let ix = buildLineIndex(d.state.doc, before)
      d.moveCaretTo(line, column)
      discard d.applyNamed(op, OpArgs(), 1000)
      ck d.state.doc == "abcd\nef\n"
      let moved = updatedLineIndex(ix, d.timeline.delta(before), d.state.doc,
                                   d.timeline.version)
      ck moved.starts == buildLineIndex(d.state.doc, d.timeline.version).starts
      ck moved.lineCount == 3 and moved.lineText(d.state.doc, 0) == "abcd"

  test "deleting a selection across lines moves the index as a rebuild does":
    var d = initEditingDocument("/src/main.py", "ab\ncd\nef\n")
    let before = d.timeline.version
    let ix = buildLineIndex(d.state.doc, before)
    # "b\ncd\n": two line breaks, the deletion ending at a line's start
    discard d.applyChangeSet(changeSet(d.state.doc.len, 1, 6, ""), 1000)
    ck d.state.doc == "aef\n"
    let moved = updatedLineIndex(ix, d.timeline.delta(before), d.state.doc,
                                 d.timeline.version)
    ck moved.starts == buildLineIndex(d.state.doc, d.timeline.version).starts

suite "Monaco's columns over three-byte characters":
  test "a three-byte character is one UTF-16 unit (CJK text, the euro sign)":
    const line = "x\xE6\x97\xA5\xE6\x9C\xACy\xE2\x82\xAC"   # x 日 本 y €
    ck monacoColumnOf(line, 4) == 3          # after 日
    ck monacoColumnOf(line, 7) == 4          # after 本
    ck monacoColumnOf(line, line.len) == 6   # after €
    var roundTrip = true
    for b in [0, 1, 4, 7, 8, 11]:
      if byteColumnOf(line, monacoColumnOf(line, b)) != b: roundTrip = false
    ck roundTrip
    # `s = "日本"` then `t`: the end of the first line is Monaco's column 9.
    const text = "s = \"\xE6\x97\xA5\xE6\x9C\xAC\"\nt\n"
    let ix = buildLineIndex(text, DocumentVersion(0))
    ck ix.positionOfOffset(text, 12) == (1, 9)
    ck ix.offsetOfPosition(text, 1, 7) == 8  # column 7: just after 日

suite "decorations the timeline has forgotten":
  test "ranges past a shortened document are clamped to it":
    var d = initEditingDocument("/src/main.py", repeat("0123456789", 40))
    let v0 = d.timeline.version
    var t = initDecorationTable(v0)
    let ids = t.deltaDecorations([], [
      DecoRequest(fromOffset: 390, toOffset: 400,
                  options: DecoOptions(inlineClassName: "tail")),
      DecoRequest(fromOffset: 10, toOffset: 20,
                  options: DecoOptions(inlineClassName: "head"))])
    # 300 one-byte deletions at the end: more change sets than the editing
    # core's timeline keeps (`TimelineDepth`), so the ranges' version is gone.
    for k in 0 ..< 300:
      let n = d.state.doc.len
      discard d.applyChangeSet(changeSet(n, n - 1, n, ""), int64(1000 + k))
    ck d.state.doc.len == 100
    ck not d.timeline.knows(v0)
    t.followDocument(d)
    ck t.version == d.timeline.version
    let tail = t.rangeOf(ids[0])
    ck tail.found and tail.fromOffset <= tail.toOffset and
       tail.toOffset <= d.state.doc.len
    ck t.rangeOf(ids[1]) == (true, 10, 20)

suite "decorations on lines":
  test "a range that ends at column 1 of a line does not decorate that line":
    const text = "a = 1\nb = 2\nc = 3\n"
    let ix = buildLineIndex(text, DocumentVersion(0))
    var t = initDecorationTable(DocumentVersion(0))
    # the first two lines, written as [start of line 1, start of line 3)
    discard t.deltaDecorations([], [DecoRequest(fromOffset: ix.lineStart(0),
      toOffset: ix.lineStart(2),
      options: DecoOptions(className: "line-diff-added", isWholeLine: true))])
    let byLine = t.decorationsByLine(ix, 0, ix.lineCount - 1)
    ck "line-diff-added" in byLine[0].lineClasses and
       "line-diff-added" in byLine[1].lineClasses
    ck not byLine.hasKey(2)

  test "after content goes where its range ends, mid-line":
    const text = "let total = add(x, y)\n"
    let ix = buildLineIndex(text, DocumentVersion(0))
    var t = initDecorationTable(DocumentVersion(0))
    # a flow value drawn after `total`
    let e = text.find("total") + "total".len
    discard t.deltaDecorations([], [DecoRequest(fromOffset: e, toOffset: e,
      options: DecoOptions(afterContent: "7", afterClass: "flow-value",
                           showIfCollapsed: true))])
    let deco = t.decorationsByLine(ix, 0, 0)[0]
    ck deco.after.len == 1 and deco.after[0].col == e
    let line = ix.lineText(text, 0)
    let spans = lineSpans(line, [TokenRun(text: line, class: tcPlain)], deco)
    var drawnBefore = ""
    for s in spans:
      if s.kind == skInjected: break
      drawnBefore.add s.text
    ck drawnBefore == "let total"
    ck textOfSpans(spans) == line

suite "view zones in the vertical layout":
  test "a zone shown in hidden areas keeps its height above the hidden run":
    # The unified diff's collapsed-region band: drawn after line 2, right
    # above the hidden lines 3 .. 5.
    let hidden = @[(first: 2, last: 4)]
    let band = ZoneSpec(id: 1, afterLine: 2, heightPx: 24, showInHidden: true)
    let lay = verticalLayout(8, 10, hidden, [band])
    ck lay.zoneTop(band) == 20
    ck lay.topOfLine(6) == 2 * 10 + 24       # the next shown line, below it
    ck lay.contentHeight == 5 * 10 + 24
    # A zone without the flag, in the same place, goes with the hidden lines.
    let plain = verticalLayout(8, 10, hidden,
                               [ZoneSpec(id: 2, afterLine: 2, heightPx: 24)])
    ck plain.contentHeight == 5 * 10

  test "zones after one line are stacked by their order, the lower first":
    # The unified diff orders its own blocks (the removed lines) after the
    # view's zones; the ids would put them the other way round.
    let view = ZoneSpec(id: 7, afterLine: 1, heightPx: 30, order: 0)
    let removed = ZoneSpec(id: 3, afterLine: 1, heightPx: 50, order: 10)
    let lay = verticalLayout(4, 10, @[], [removed, view])
    ck lay.zoneTop(view) == 10
    ck lay.zoneTop(removed) == 10 + 30
    ck lay.topOfLine(2) == 10 + 30 + 50

suite "the word at a position":
  test "a word that starts the line is whole (Monaco's getWordAtPosition)":
    ck wordAt("foo bar", 2) == (true, 0, 3)
    ck wordAt("foo", 3) == (true, 0, 3)
    ck wordAt("x = 1", 1) == (true, 0, 1)

suite "the unified diff's line diff":
  test "a pair too large for the table is one hunk, and equal texts none":
    # 2001 x 2001 lines: just over the table's 4M cells.
    var a = newSeq[string](2001)
    for i in 0 ..< a.len: a[i] = "line " & $i
    var b = a
    b[1000] = "changed"
    ck lineDiff(a, b) == @[DiffHunk(oldFrom: 0, oldTo: 2001, newFrom: 0, newTo: 2001)]
    ck lineDiff(a, a).len == 0

whenEveryTestRan "the file's assertions all ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
