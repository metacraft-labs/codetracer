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

else:
  suite "a keystroke builds no flat document":
    test "on JavaScript the flat string stays the document's only form":
      var d = initEditingDocument("rope.nim", "let a = 1\nlet b = 2", bkCua,
                                  terminalWrapSettings(), 50, DesktopDelivery)
      d.moveCaretTo(1, 4)
      discard d.applyKey(editScopeOf(d), "x", tick(40))
      check d.state.doc == "let a = 1\nlet xb = 2"
      check d.state.doc == d.timeline.text

when not defined(js):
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
