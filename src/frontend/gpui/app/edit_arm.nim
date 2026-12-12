## edit_arm.nim — PLAT-44: the GPUI editor WRITES the editing core.
##
## PLAT-34 left GPUI reading the one editing core and unable to write it,
## because the renderer delivered no key (`PLAT21-VG1`) and had no element
## focus (`PLAT21-VG3`). PLAT-38 closed both. This module is what consumes
## them: one open `EditingDocument` — the same value the terminal's
## `EditBuffer` holds — and ONE route from a GPUI keystroke into it:
##
##   GPUI `keystroke.key` + modifiers
##     → `gpui_keys.canonicalKeyOfGpui`           (the product's key names)
##     → `editing_core.applyKey(editScopeOf(doc))` (the call the terminal makes)
##
## There is no second dispatch. The scope is `editing_core.editScopeOf`, the
## rule the terminal's `edit_binding.editingScope` also calls, so the two
## front-ends cannot disagree about whether a printable key is text.
##
## ## SAVING IS A HOST INTENT
##
## The core names `save` as an intent the host performs
## (`operations.HostIntentKind.hiSave`); every base binds it (`Ctrl+S` under
## CUA, `C-x C-s` under Emacs, `Ctrl+s` under Vim and Kakoune). The WRITE is
## this module's, through the same project writer the terminal's `:w` uses
## (`host/edit_host.writeProjectFile` — a filesystem helper with no
## terminal in it).
##
## ## READ-ONLY IS STILL REFUSED
##
## Nothing here reaches `commitChange` or edits `doc.state.doc`: every change
## goes through `applyKey`, which is where the transaction filters run. A
## document whose filters refuse a change stays unchanged, and
## `test_gpui_edit_arm.nim` asserts that from this arm (PLAT-34 took the other
## route once, and a read-only buffer accepted a keystroke).
##
## ## A PRODUCT KEY THE DOCUMENT HANDS BACK, OR THE ROUTER ANSWERS
##
## A base's editor table carries the product's editor rows beside the editing
## ones (`F9` toggles a breakpoint under CUA), and `applyKey` hands such an
## operation back in `KeyApplication.productOperation` instead of running it:
## the document is untouched and the key is not its own. Vim and Kakoune bind
## the same operation in the product's navigation table instead (`F9`, and
## `Space` in Normal mode), which the document does not hold: it ignores those
## keys and hands nothing back, and the window's `editKey` (`main.nim`) then
## runs the shared router's answer for the key. Dropping either answer is a key
## that does nothing and says nothing, which a user cannot tell from a broken
## key, so `runProductOperation` runs the one operation this window owns the
## state for — `editor.toggle-breakpoint` on the caret's line, into `points`,
## the set the glyph column's press toggles — and says what it did on the
## notice, in the terminal's words (`toggleBreakpointAt`, which the press calls
## too). Breakpoints belong to the project, not to a replay, which is why the
## CUA base binds `F9` with no product mode in its `when` and the terminal's
## Edit mode answers it the same way (`edit_binding.togglePointAt`). A
## replay-only key never gets this far: the window asks the shared router
## first (`editKeyInert` in `main.nim`), which says why it is inert.
##
## Every handed-back operation is reported in `GpuiKeyResult.productOperation`,
## and no caller runs the ones `runProductOperation` does not: `editKey` reads
## the field only to leave such a key alone. Under CUA those keys (`Ctrl+Up`,
## `Shift+F9` and the rest of the product's editor rows) still do nothing and
## say nothing in an Edit window.

import codetracer_embed

import ../../view_vocabulary/editor_surface
import ./leaves   # `GpuiMedium`
import ../../host/edit_host
import ./gpui_keys

export gpui_keys

type
  GpuiEditArm* = ref object
    root*: string
      ## The project directory.
    path*: string
      ## The open file, relative to `root`.
    doc*: EditingDocument
    points*: seq[EditorPoint]
      ## The breakpoints set in this window, which has no engine: they belong to
      ## the project (Editor-Pane.md MC.5, both zones work in Edit mode). The
      ## glyph column's press and `editor.toggle-breakpoint` from a key (`F9`)
      ## toggle the same set and leave the same note (`toggleBreakpointAt`).
    loadedText*: string
      ## The bytes last read from or written to disk; the buffer is dirty when
      ## it differs.
    status*: string
      ## The last thing the arm has to say — `wrote <path>`, a save failure,
      ## an unrecognised key, a breakpoint a key or a press placed or removed.
      ## Drawn as the surface's notice.
    keys*: int
      ## Keystrokes that decoded to a canonical name and reached the core.
    changes*: int
      ## Of those, how many changed the document.
    saves*: int
    viewportTop*: int
      ## The first line the pane shows. Follows the caret with the minimal
      ## scroll every front-end uses (`editing_core.followedViewportTop`);
      ## until this field existed the GPUI pane always showed line 1, so a
      ## caret moved below the fold edited text nobody could see.
    viewportRows*: int
      ## The pane's height in rows, set by the host from its window size.

  GpuiKeyResult* = object
    name*: string
      ## The canonical name, or "" when the keystroke has none.
    outcome*: EditingOutcome
      ## The DOCUMENT's answer: `eoIgnored` for a key it handed back, even
      ## when the arm then ran the operation (a breakpoint is not an edit).
    saved*: bool
    productOperation*: string
      ## The product operation the key resolved to through the document's own
      ## keymap, which the document handed back instead of running
      ## (`KeyApplication.productOperation`) — `editor.toggle-breakpoint` on
      ## `F9` under CUA. "" when the document handed nothing back: it ran the
      ## key, or ignored it.

const
  SaveOperation* = "save"
  ToggleBreakpointOperation = $poToggleBreakpoint
    ## `editor.toggle-breakpoint`: the operation the glyph column's press
    ## resolves to (`editor_pointer`), the one `F9` hands back under CUA, and
    ## the router's answer for Vim's and Kakoune's `F9` and `Space`. Named
    ## from the pointer model so the keys and the press stay ONE operation.

  GpuiDelivery* = KeyDelivery(frontEnd: feGpui, platform: hostPlatform(),
                              keyProtocol: kpNative)
    ## Base-Keymaps §4.2's three keys this front-end supplies: GPUI receives
    ## KEYS, not bytes, so every chord can be typed (`native`).

proc newGpuiEditArm*(root, path, text: string;
                     model = bkCua): GpuiEditArm =
  GpuiEditArm(root: root, path: path,
              doc: initEditingDocument(path, text, model,
                                       delivery = GpuiDelivery),
              loadedText: text, status: "", viewportTop: 1,
              viewportRows: DefaultViewportRows)

proc text*(arm: GpuiEditArm): string = arm.doc.state.doc

proc isDirty*(arm: GpuiEditArm): bool = arm.text != arm.loadedText

proc save*(arm: GpuiEditArm): bool =
  ## Write the buffer through the project writer. `status` says what happened.
  try:
    writeProjectFile(arm.root, arm.path, arm.text)
    arm.loadedText = arm.text
    inc arm.saves
    arm.status = "wrote " & arm.path
    true
  except CatchableError as e:
    arm.status = "could not write " & arm.path & ": " & e.msg
    false

proc togglePoint(arm: GpuiEditArm; line: int): bool =
  ## The line breakpoint on `line` removed when there is one, placed
  ## otherwise. Returns whether one is there afterwards, as the terminal's
  ## `edit_binding.togglePointAt` does. Silent: `toggleBreakpointAt` is the
  ## toggle that says what it did.
  for i, p in arm.points:
    if p.line == line and p.kind == epkBreakpoint:
      arm.points.delete(i)
      return false
  arm.points.add EditorPoint(path: arm.doc.path, line: line,
                             kind: epkBreakpoint, enabled: true)
  true

proc setPointEnabled*(arm: GpuiEditArm; line: int) =
  ## The glyph column's right press in Edit mode: enable / disable; nothing on a
  ## line with no breakpoint.
  for p in arm.points.mitems:
    if p.line == line and p.kind == epkBreakpoint:
      p.enabled = not p.enabled

func breakpointNote(path: string; line: int; placed: bool): string =
  ## What the notice says after a breakpoint toggle: the words the terminal's
  ## Edit mode uses for the same key, so the two front-ends report one action
  ## one way.
  (if placed: "breakpoint at " else: "removed the breakpoint at ") &
    path & ":" & $line

proc toggleBreakpointAt*(arm: GpuiEditArm; line: int): bool {.discardable.} =
  ## `editor.toggle-breakpoint` on `line`: the glyph column's press there, or
  ## a key on the caret's line (`runProductOperation`). The breakpoint is
  ## removed when there is one and placed otherwise, and the notice says which
  ## (an Edit window has no status bar), as the terminal's press and key both
  ## do — so a press after a key cannot leave the key's note describing a
  ## breakpoint the press took away. Returns whether a breakpoint is on that
  ## line afterwards.
  result = arm.togglePoint(line)
  arm.status = breakpointNote(arm.path, line, result)

proc runProductOperation*(arm: GpuiEditArm; operation: string): bool =
  ## Runs `operation` when it is a product operation whose state this arm
  ## holds — `editor.toggle-breakpoint`, on the caret's line — and says
  ## whether it ran. The ONE place a product operation becomes the arm's
  ## action, whichever way it arrived: handed back by the document
  ## (`applyCanonicalKey`), or the shared router's answer for a key the
  ## document ignored (`editKey` in `main.nim`). Any other operation, and "",
  ## is not run here and returns false.
  if operation == ToggleBreakpointOperation:
    arm.toggleBreakpointAt(caretLine(arm.doc))
    return true
  false

proc applyCanonicalKey*(arm: GpuiEditArm; name: string;
                        nowMs: int64): GpuiKeyResult =
  ## One canonical key into the core — THE route, whichever front-end the key
  ## came from. Exported so a headless run can drive the same path.
  result.name = name
  if name.len == 0:
    result.outcome = eoIgnored
    return
  inc arm.keys
  let applied = arm.doc.applyKey(editScopeOf(arm.doc), name, nowMs)
  result.outcome = applied.outcome
  result.productOperation = applied.productOperation
  if applied.outcome == eoChanged:
    inc arm.changes
  # A product operation the document handed back (the module header): the
  # arm runs the one whose state it holds. Nothing runs any other; it is
  # only reported, in `productOperation`.
  discard arm.runProductOperation(applied.productOperation)
  arm.viewportTop = followedViewportTop(arm.viewportTop, caretLine(arm.doc),
                                        arm.viewportRows)
  if SaveOperation in applied.operations:
    result.saved = arm.save()

proc applyGpuiKey*(arm: GpuiEditArm; key: string; modifiers: openArray[string];
                   nowMs: int64): GpuiKeyResult =
  ## One GPUI keystroke: decoded, then `applyCanonicalKey`.
  let name = canonicalKeyOfGpui(key, modifiers)
  if name.len == 0:
    arm.status = "no key name for GPUI keystroke '" & key & "'"
    return GpuiKeyResult(name: "", outcome: eoIgnored)
  arm.applyCanonicalKey(name, nowMs)

proc surfaceOf*(arm: GpuiEditArm; viewportHeight: int;
                find: var FindVM): EditorSurface =
  ## The editor surface for the CURRENT document — writable, so no read-only
  ## notice — with the caret shown, scrolled to keep it visible. `status`,
  ## when set, is the notice. `find` is the window's find session: its
  ## highlights while it is open over this document (OQ-F7, the folder
  ## window's `/`), the closed session's otherwise.
  arm.viewportRows = viewportHeight
  arm.viewportTop = followedViewportTop(arm.viewportTop, caretLine(arm.doc),
                                        viewportHeight)
  result = editorSurfaceForDocument(
    d = arm.doc, medium = GpuiMedium, mutableHere = true,
    viewportTop = arm.viewportTop, viewportHeight = viewportHeight,
    points = arm.points, showCaret = true)
  if arm.status.len > 0 and result.notice.len == 0:
    result.notice = arm.status
  # PLAT-70 Part C (Find-And-Incremental-Search.md §4.3): after Vim's `*` /
  # `#` (macro rows of this document's own keymap) or CUA's `Ctrl+F3`, the
  # matches stay highlighted while the caret is on one — the closed
  # session's highlights, from the shared session.
  result.selection = arm.doc.selectionCells
  result.extraCarets = arm.doc.secondaryCarets
  for m in find.marksInWindow(arm.doc, arm.viewportTop, viewportHeight):
    result.findMarks.add (m.line, m.fromColumn, m.toColumn, m.current)

proc surfaceOf*(arm: GpuiEditArm; viewportHeight: int): EditorSurface =
  ## `surfaceOf` with no session open: the closed session's highlights.
  var closed: FindVM
  arm.surfaceOf(viewportHeight, closed)
