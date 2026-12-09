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
## Native only: on JavaScript the flat string is the document's only form
## (the desktop's core moves to wasm, PLAT-95), and there is nothing to count.

import std/[strutils, unittest]

import ../../editing_core
import ../../editor/[editor_state, text_store]
import ../../keymap/context_keys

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

when not defined(js):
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
else:
  suite "a keystroke builds no flat document":
    test "on JavaScript the flat string stays the document's only form":
      var d = initEditingDocument("rope.nim", "let a = 1\nlet b = 2", bkCua,
                                  terminalWrapSettings(), 50, DesktopDelivery)
      d.moveCaretTo(1, 4)
      discard d.applyKey(editScopeOf(d), "x", tick(40))
      check d.state.doc == "let a = 1\nlet xb = 2"
      check d.state.doc == d.timeline.text
