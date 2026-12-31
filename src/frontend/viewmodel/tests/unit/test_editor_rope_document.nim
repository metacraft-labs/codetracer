## test_editor_rope_document.nim — a keystroke edits the document's rope and
## builds no flat copy of it (PLAT-94 deliverable 2,
## spec/GUI/Editor-Operation-Coverage.md §5).
##
## An edit's handle holds only the rope (`operations.editedText`); the flat
## string is built when something reads the whole text, and
## `text_store.flatMaterialisations` counts each time it is. Typing, Enter,
## Backspace, motions and undo read only the edit's edges, its lines and the
## caret's line, so a run of them builds the flat document zero times.
##
## On both backends: JavaScript holds the document as a rope too (PLAT-95,
## the desktop's JavaScript core), so the same counts hold there.

import std/[strutils, unittest]

import ../../editing_core
import ../../editor/[editor_state, operations, text_store, rope]
import ../../keymap/context_keys
import ../../../view_vocabulary/editor_dom_frame
import ../../editor/wrap

const DesktopDelivery = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                                    keyProtocol: kpKitty)

var clockMs = 1_000'i64
proc tick(ms: int64): int64 =
  clockMs += ms
  clockMs

template ropeOnly(t: SharedText): bool =
  ## The handle holds no flat bytes. A build without rope-backed handles has
  ## no such query, and reads as a handle that always has them.
  when compiles(hasFlatText(t)): not hasFlatText(t) else: false

when true:
  suite "a keystroke builds no flat document":
    test "100 keys at 200,000 lines build the flat text zero times":
      var lines = newSeqOfCap[string](200_000)
      for i in 1 .. 200_000:
        lines.add "    let value_" & $i & " = compute(" & $i & ", other)"
      let text = lines.join("\n")
      var d = initEditingDocument("rope.nim", text, bkCua,
                                  terminalWrapSettings(), 50, DesktopDelivery)
      d.moveCaretTo(100_000, 4)
      # The first edit builds the document's rope (once per file, like the
      # line index); every key after it is the edit's cost alone.
      discard d.applyKey(editScopeOf(d), "x", tick(1_000))
      let keys = ["x", "y", "Enter", "Backspace", "Down", "Up", "Right",
                  "Left", "z", "Ctrl+z"]
      var before = 0
      when declared(flatMaterialisations): before = flatMaterialisations
      for k in 0 ..< 100:
        discard d.applyKey(editScopeOf(d), keys[k mod keys.len], tick(40))
        check ropeOnly(d.state.docText)
      when declared(flatMaterialisations):
        check flatMaterialisations - before == 0
      # The document is still the right one when it IS read whole.
      check d.state.doc.len == d.timeline.text.len
      check d.state.doc == d.timeline.text
    test "a rope-only handle builds its flat text once, and keeps it":
      # The first read of a rope-only handle builds the flat bytes and
      # installs them on the handle; every later read is those bytes. On
      # JavaScript the install is the handle taking the built array itself.
      let fromRope = sharedRope(initRope("let a = 1\nlet b = 2"))
      let fromBase = sharedRope(initRope("let a = 1\nlet xb = 2"),
                                proc (): string = "let a = 1\nlet xb = 2")
      for (h, want) in [(fromRope, "let a = 1\nlet b = 2"),
                        (fromBase, "let a = 1\nlet xb = 2")]:
        check not h.hasFlatText
        let before = flatMaterialisations
        check h.text == want
        check h.hasFlatText
        check h.text == want
        check h.textLen == want.len
        check flatMaterialisations - before == 1
    test "a handle made over a text reads it as is, and is a new document":
      # `sharedText` takes the caller's bytes as the handle's flat text, so
      # reading it builds nothing; each handle it makes is a document of its
      # own until `continueLineage` says otherwise.
      let want = "let a = 1\nlet b = 2"
      let a = sharedText("let a = 1\nlet b = 2")
      let b = sharedText("let a = 1\nlet b = 2")
      let before = flatMaterialisations
      for h in [a, b]:
        check h.hasFlatText
        check not h.hasRopeText
        check h.text == want
        check h.textLen == want.len
      check flatMaterialisations - before == 0
      check sameDocument(a, a)
      check not sameDocument(a, b)
      let edited = sharedRope(initRope("let a = 1\nlet b = 3"))
      check not sameDocument(edited, a)
      check not sameDocument(edited, b)
      continueLineage(edited, a)
      check sameDocument(edited, a)
      check not sameDocument(edited, b)
      # A caller's binding of the text is its own copy on either backend.
      var t = a.text
      t.add "Z"
      check a.text == want
      when defined(js):
        # A missing handle reads as the empty document there.
        let missing: SharedText = nil
        check missing.text == ""
        # The handle takes the caller's array itself, not a copy: a write
        # to the caller's string shows through it. A copy in `sharedText`
        # (a `nimCopy` into the constructor) fails this.
        var s = "ab"
        let h = sharedText(s)
        s.add 'c'
        check h.text == "abc"

  suite "a view's line index is the document's rope":
    test "a keystroke moves the index without shifting every line after it":
      # PLAT-94 deliverable 4: a front end's line index over the core's
      # document handle is the handle's rope, moved by a keystroke in O(1)
      # and asked in O(log n); a flat index shifts every later line start.
      var lines = newSeqOfCap[string](200_000)
      for i in 1 .. 200_000:
        lines.add "    let value_" & $i & " = compute(" & $i & ", other)"
      var d = initEditingDocument("view.nim", lines.join("\n"), bkCua,
                                  terminalWrapSettings(), 50, DesktopDelivery)
      d.moveCaretTo(100_000, 4)
      discard d.applyKey(editScopeOf(d), "x", tick(1_000))
      when compiles(buildLineIndex(d.state.docText, d.timeline.version)):
        var ix = buildLineIndex(d.state.docText, d.timeline.version)
        for k in 0 ..< 20:
          let before = d.timeline.version
          discard d.applyKey(editScopeOf(d),
                             (if k mod 2 == 0: "Enter" else: "y"), tick(40))
          ix = updatedLineIndex(ix, d.timeline.delta(before),
                                d.state.docText, d.timeline.version)
          check ix.starts.len == 0          # no per-line list to shift
        let flat = buildLineIndex(d.state.doc, d.timeline.version)
        check ix.lineCount == flat.lineCount
        for l in [0, 99_999, 100_005, 100_010, flat.lineCount - 1]:
          check ix.lineStart(l) == flat.lineStart(l)
          check ix.lineEnd(l) == flat.lineEnd(l)
          check ix.lineText(d.state.docText, l) == flat.lineText(d.state.doc, l)
        check ix.lineOfOffset(flat.lineStart(100_007) + 3) == 100_007
      else:
        check false                         # no index over the handle

when true:
  suite "a keystroke builds no flat document":
    test "a small edit reads back as the right text":
      var d = initEditingDocument("rope.nim", "let a = 1\nlet b = 2", bkCua,
                                  terminalWrapSettings(), 50, DesktopDelivery)
      d.moveCaretTo(1, 4)
      discard d.applyKey(editScopeOf(d), "x", tick(40))
      check d.state.doc == "let a = 1\nlet xb = 2"
      check d.state.doc == d.timeline.text

when true:
  suite "opening a file measures the lines it shows":
    test "a 200,000-line file and a screen of motions measure a few chunks":
      # PLAT-94 deliverable 3: an unwrapped view's line metrics are measured
      # chunk by chunk as lines are asked about, not all at open.
      # Its own content: nothing the earlier cases left in the core's memo
      # can be spliced into it.
      var lines = newSeqOfCap[string](200_000)
      for i in 1 .. 200_000:
        lines.add "proc opened_" & $i & "(x: int): int = x * " & $i
      when declared(linesMeasured):
        let before = linesMeasured
        var d = initEditingDocument("open.nim", lines.join("\n"), bkCua,
                                    terminalWrapSettings(), 50, DesktopDelivery)
        d.moveCaretTo(100_000, 4)
        for k in ["Down", "Down", "x", "Right", "PageDown", "Up", "End"]:
          discard d.applyKey(editScopeOf(d), k, tick(40))
        let measured = linesMeasured - before
        echo "    lines measured: ", measured
        check measured < 5_000            # a few chunks of 256, not 200,000
        check d.caretLine > 100_000
      else:
        check false                         # every line measured at open

when true:
  suite "a document prepared in slices":
    proc sliceLines(tag: string; n: int): string =
      var lines = newSeqOfCap[string](n)
      for i in 1 .. n:
        lines.add "proc " & tag & "_" & $i & "(x: int): int = x - " & $i
      lines.join("\n")

    proc lineStarts(s: string): seq[int] =
      result = @[0]
      for i, c in s:
        if c == '\n': result.add i + 1

    const Slice = 64 * 1024

    test "each slice does its budget's work, and the slices prepare the document":
      # A host prepares a large file in idle time, a few milliseconds at a
      # time: each slice must stop near its budget, and the slices together
      # must leave the first key nothing but its edit to derive.
      var d = initEditingDocument("sliced.nim", sliceLines("sliced", 100_000),
                                  bkCua, terminalWrapSettings(), 50,
                                  DesktopDelivery)
      let total = d.state.docText.textLen
      var steps, largest = 0
      while true:
        let done = d.prepareDerivationStep(Slice)
        largest = max(largest, prepareStepBytes)
        inc steps
        if done or steps > 10_000: break
      echo "    ", steps, " slices for ", total, " bytes, the largest ", largest
      # Two passes over the text (the line index, then the view's line
      # lengths), each slice stopping at its budget's leaf or line end.
      check largest <= Slice + MaxLeafBytes
      check steps >= 2 * (total div (Slice + MaxLeafBytes))
      check steps <= 2 * (total div Slice + 2)
      check d.prepareDerivationStep(Slice)        # prepared: nothing left
      d.moveCaretTo(50_000, 4)
      derivationSpanBytes = 0
      discard d.applyKey(editScopeOf(d), "x", tick(40))
      check derivationSpanBytes <= 64

    test "a key typed between two slices edits the right text and resumes the work":
      var d = initEditingDocument("midway.nim", sliceLines("midway", 100_000),
                                  bkCua, terminalWrapSettings(), 50,
                                  DesktopDelivery)
      let total = d.state.docText.textLen
      for _ in 0 ..< 3:
        check not d.prepareDerivationStep(Slice)
      # Past what the slices reached, so the edit lands in text not yet cut.
      # (`moveCaretTo` is a test's helper and reads the text whole; the
      # count starts after it.)
      d.moveCaretTo(89_999, 4)
      let caret = lineStarts(d.state.doc)[89_999] + 4
      # Built new: on JavaScript `doc` is the document's own array, and an
      # `insert` into it would edit the document.
      let expected = d.state.doc[0 ..< caret] & "x" & d.state.doc[caret .. ^1]
      let built = leafedBytes
      discard d.applyKey(editScopeOf(d), "x", tick(40))
      # The key finished the line index from where the slices stopped: at
      # most the rest of the text, not all of it again.
      check leafedBytes - built <= total - 3 * Slice
      check d.state.doc == expected
      var st: RopeStats
      check checkInvariants(d.state.docText.ropeOf, st) == ""
      # The derivation the key left is the edited text's.
      let starts = lineStarts(expected)
      var n = 0
      check derivedLineCount(d.state.docText, n) and n == starts.len
      for line in [0, 1, 4_096, 89_998, 89_999, 90_000, starts.len - 1]:
        var off = -1
        check derivedLineStart(d.state.docText, line, off) and off == starts[line]
      check d.caretLine == 90_000       # 1-based
      # And the next slice finds the document prepared.
      let more = leafedBytes
      check d.prepareDerivationStep(Slice)
      check leafedBytes == more

when true:
  suite "a caller's copy of the text is its own":
    test "writing to the text a caller read leaves the document as it was":
      # On JavaScript the document's text is one array every reader is
      # handed; a caller's `var` of it must not be a way to edit the
      # document. Each write is tried on its own: on a read-only array one
      # may throw where another does nothing, and either is fine as long as
      # the document is unchanged.
      var d = initEditingDocument("own.nim", "abc\ndef", bkCua,
                                  terminalWrapSettings(), 50, DesktopDelivery)
      proc scribble(t: var string) =
        try: t.add "Z"
        except: discard
        try: t[0] = 'X'
        except: discard
        try: t.setLen(1)
        except: discard
        try: t.insert("Q", 0)
        except: discard
      var t = d.state.doc
      scribble(t)
      check d.state.doc == "abc\ndef"
      check d.text == "abc\ndef"
      # A text built after an edit (from the edit's base) is guarded too.
      discard d.applyKey(editScopeOf(d), "x", tick(40))
      let edited = d.state.doc[0 .. ^1]
      var u = d.state.doc
      scribble(u)
      check d.state.doc == edited
      check d.timeline.text == edited

when true:
  suite "a closed document is let go":
    test "releasing a document drops every derivation the core kept of it":
      # The core keeps the last few documents' derivations for a switch
      # back; a CLOSED document's would otherwise stay alive (its line index
      # and view metrics: ~80 MB at 100,000 lines on JavaScript) until other
      # documents pushed it out.
      var lines = newSeqOfCap[string](20_000)
      for i in 1 .. 20_000: lines.add "let closed_" & $i & " = " & $i
      var d = initEditingDocument("closed.nim", lines.join("\n"), bkCua,
                                  terminalWrapSettings(), 50, DesktopDelivery)
      d.moveCaretTo(10_000, 4)
      for k in ["x", "y", "Down", "z"]:
        discard d.applyKey(editScopeOf(d), k, tick(40))
      let handle = d.state.docText
      check memoHolds(handle)
      var other = initEditingDocument("open.nim", "kept open\n", bkCua,
                                      terminalWrapSettings(), 50, DesktopDelivery)
      discard other.applyKey(editScopeOf(other), "x", tick(40))
      d.releaseDocument()
      check not memoHolds(handle)
      check memoHolds(other.state.docText)     # another document's is kept
      # A released document still works: its next key derives it again.
      discard d.applyKey(editScopeOf(d), "w", tick(40))
      check d.state.doc.count('w') == 1

    test "a document edited after the memo last read it is released through every edit path":
      # The memo is keyed by the handle an operation last READ; each edit
      # installs a new handle. A document whose last edit came after that
      # read (another, already derived, document was worked on since) has
      # its derivation kept under an earlier handle of its own, and
      # releasing it must find that one too. Each edit path installs its handle its own way: the rope
      # (an edit up to 64 KB), the whole-text fallback (a larger one), and
      # undo's (here undoing the large one).
      proc doc(tag: string): EditingDocument =
        var lines = newSeqOfCap[string](4_000)
        for i in 1 .. 4_000: lines.add "let " & tag & "_" & $i & " = " & $i
        initEditingDocument(tag & ".nim", lines.join("\n"), bkCua,
                            terminalWrapSettings(), 50, DesktopDelivery)
      let big = repeat("q", 70_000)
      for path in ["rope", "whole-text", "undo"]:
        var d = doc("released_" & path)
        var other = doc("worked_" & path)
        other.moveCaretTo(10, 2)
        discard other.applyKey(editScopeOf(other), "Right", tick(40))  # memo: other
        d.moveCaretTo(2_000, 4)
        discard d.applyKey(editScopeOf(d), "Right", tick(40))   # the memo reads d
        let read = d.state.docText
        case path
        of "rope":
          discard d.applyKey(editScopeOf(d), "x", tick(40))
        of "whole-text":
          discard d.applyNamed("insert-text", OpArgs(text: big), tick(40))
        else:
          discard d.applyNamed("insert-text", OpArgs(text: big), tick(1_500))
          discard d.applyKey(editScopeOf(d), "Ctrl+z", tick(1_500))
        check d.state.docText != read                 # the edit made a new handle
        # Another document, already derived, is worked on: a motion finds
        # its derivation, and d's stays in the memo under `read`.
        discard other.applyKey(editScopeOf(other), "Left", tick(40))
        check memoHolds(read)
        d.releaseDocument()
        check not memoHolds(read)                     # the earlier handle's entry too
        check not memoHolds(d.state.docText)
        check memoHolds(other.state.docText)
