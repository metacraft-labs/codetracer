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
import ../../editor/[editor_state, selection, wrap]
import ../../keymap/context_keys

const DesktopDelivery = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                                    keyProtocol: kpKitty)

var clockMs = 1_000'i64
proc tick(ms: int64): int64 =
  clockMs += ms
  clockMs

suite "a motion's cost does not grow with the document":
  test "2,000 Down keys at 200,000 lines stay under 600 ms":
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
    check ms < 600.0
