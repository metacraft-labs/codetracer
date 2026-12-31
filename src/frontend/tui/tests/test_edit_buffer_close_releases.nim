## test_edit_buffer_close_releases.nim — closing a buffer lets the editing
## core forget its document.
##
## The core keeps the last few documents' derivations (their line index and
## view metrics) for a switch back. A closed buffer's derivation would stay
## alive until other documents pushed it out: ~80 MB for a 100,000-line file
## on JavaScript. `EditSession.closeActiveBuffer` releases it
## (`editing_core.releaseDocument`); the buffer left open keeps its own.

import std/[strutils, unittest]

import codetracer_embed

import ../app/edit_binding
import ../../test_support/editing_core_hooks

proc document(tag: string): string =
  var lines: seq[string] = @[]
  for i in 1 .. 2_000: lines.add "let " & tag & $i & " = " & $i
  lines.join("\n")

suite "a closed buffer's document is released":
  test "closing the active buffer drops its derivations and keeps the other's":
    let s = newEditSession()
    discard s.openFile("kept.nim", document("kept"))
    let kept = s.activeBuffer()
    discard kept.applyEditKey("x", 1_000)
    discard s.openFile("closed.nim", document("closed"))
    let closing = s.activeBuffer()
    discard closing.applyEditKey("y", 2_000)
    check closing.doc.derivationsHeld()
    check s.closeActiveBuffer() == "closed.nim"
    check not closing.doc.derivationsHeld()
    # The buffer that took its place is untouched, and still edits.
    check s.activeBuffer().path == "kept.nim"
    discard s.activeBuffer().applyEditKey("z", 3_000)
    check s.activeBuffer().doc.derivationsHeld()
