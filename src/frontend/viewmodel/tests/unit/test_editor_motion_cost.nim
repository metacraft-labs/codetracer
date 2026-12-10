## test_editor_motion_cost.nim — a motion costs the motion, not the document
## (PLAT-94, spec/GUI/Editor-Operation-Coverage.md §5).
##
## A key that only moves the caret leaves the document's handle where it
## was. Deciding that it did nothing to the text (`settle`'s state
## comparison, the last-change rule) must therefore be a handle comparison,
## not a comparison of the document's bytes: one byte comparison per key
## made every motion at 1,000,000 lines cost ~7 ms, nearly all of it in
## `memcmp`.
##
## 2,000 `Down` keys over a 200,000-line document cost ~0.1 s without the
## byte comparison and several seconds with it, on either backend, so the
## bound below separates the two at any host load the unit lane sees.

import std/[strutils, times, unittest]

import ../../editing_core
import ../../editor/[editor_state, operations, selection, wrap]
import ../../keymap/context_keys

const DesktopDelivery = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                                    keyProtocol: kpKitty)

var clockMs = 1_000'i64
proc tick(ms: int64): int64 =
  clockMs += ms
  clockMs

suite "a motion's cost does not grow with the document":
  test "2,000 Down keys at 200,000 lines stay within the motion budget":
    var lines = newSeqOfCap[string](200_000)
    for i in 1 .. 200_000:
      lines.add "    let value_" & $i & " = compute(" & $i & ", other)"
    var d = initEditingDocument("motion.nim", lines.join("\n"), bkCua,
                                terminalWrapSettings(), 50, DesktopDelivery)
    d.moveCaretTo(1_000, 4)
    # The first key derives the document's line index from scratch: that is
    # the cost of opening the file, not of a motion.
    discard d.applyKey(editScopeOf(d), "Down", tick(1_000))
    let before = d.state.docText
    let firstLine = d.caretLine
    let start = epochTime()
    for k in 0 ..< 2_000:
      let r = d.applyKey(editScopeOf(d), "Down", tick(40))
      check r.outcome == eoMoved
    let ms = (epochTime() - start) * 1000.0
    echo "    2,000 Down keys at 200,000 lines: ", ms, " ms"
    check d.state.docText == before         # the motion kept the handle
    check d.caretLine == firstLine + 2_000
    # A keystroke or a motion gets a quarter of a 60 Hz frame, 4.2 ms; the
    # front end needs the rest to lay out and paint. On JavaScript every
    # operation copies the editor state (~1.5-2 ms a motion at any document
    # size), so the bound there is that budget per key: 2,000 keys in under
    # 8,400 ms. Natively a motion costs ~0.1 ms, and the tighter 600 ms is
    # what tells the handle comparison from the byte comparison it replaced.
    when defined(js):
      check ms < 2_000 * 4.2
    else:
      check ms < 600.0

suite "a keystroke copies the document once":
  test "the timeline holds the model's document, not a copy of it":
    # The edit's `apply` builds the new document; the timeline used to copy
    # it again on every commit (`VersionedDocument.applyChanges`), a second
    # pass over the whole text per key. It now holds the model's handle.
    var lines = newSeqOfCap[string](20_000)
    for i in 1 .. 20_000:
      lines.add "    let value_" & $i & " = compute(" & $i & ", other)"
    var d = initEditingDocument("type.nim", lines.join("\n"), bkCua,
                                terminalWrapSettings(), 50, DesktopDelivery)
    d.moveCaretTo(10_000, 4)
    for k in 0 ..< 3:
      let r = d.applyKey(editScopeOf(d), "x", tick(40))
      check r.outcome == eoChanged
      check d.timeline.text == d.state.docText.text
      when not defined(js):
        # The same bytes, not equal bytes. A timeline that hands out a copy
        # has no address for its text at all (a temporary), and reads nil.
        template firstByte(s: string): pointer =
          when compiles(unsafeAddr s[0]): unsafeAddr s[0] else: nil
        check firstByte(d.timeline.text) == firstByte(d.state.docText.text)

suite "a sentence motion reads bytes, not clusters":
  test "( and ) across 200,000 lines with no sentence end":
    # No `.`, `!` or `?` and no blank line, so `)` from the middle reads to
    # the document's end and `(` to its start: the worst case either has
    # (8,977,789 bytes). Walking clusters, with a line lookup at every
    # boundary, cost ~25.6 s for the two together on the unit lane's native
    # build, ~73 s on node and ~4.6 s in a release build. The byte scan reads
    # each byte it passes a few times at most.
    var lines = newSeqOfCap[string](200_000)
    for i in 1 .. 200_000:
      lines.add "    let value_" & $i & " = compute(" & $i & ", other)"
    let text = lines.join("\n")
    var st = initEditorState(text)
    st.selection = caretSelection(text.len div 2)
    let settings = wrapSettings(80)
    # The first operation derives the document's line index: the cost of
    # opening it, not of a motion.
    discard applyOperation(st, "move-char-right", OpArgs(), settings)
    let start = epochTime()
    let forward = applyOperation(st, "move-sentence-forward", OpArgs(), settings)
    let backward = applyOperation(st, "move-sentence-backward", OpArgs(),
                                  settings)
    let ms = (epochTime() - start) * 1000.0
    echo "    ( and ) over 200,000 lines with no sentence end: ", ms, " ms"
    check forward.state.selection.mainRange.head == text.len
    check backward.state.selection.mainRange.head == 0
    # The two together cost ~53 ms natively on the unit lane's build, ~14 ms
    # in a release build and ~200-230 ms on node. The bounds leave more than
    # ten times that for a loaded host, and the cluster walk misses them by
    # more than twenty times on either backend.
    when defined(js):
      check ms < 3_000.0
    else:
      check ms < 1_000.0
