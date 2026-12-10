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
## ## A PRODUCT KEY IS HANDED TO THE WINDOW
##
## A base's editor table carries rows of the product beside the editing
## vocabulary's: `F9` is `editor.toggle-breakpoint`, `Ctrl+Up` is
## `editor.scroll-line-up`, `Ctrl+K T M` traces a macro. The core does not run
## them; it hands them back (`KeyApplication.productOperation`), and so does
## this arm (`GpuiKeyResult.productOperation`). The window runs them through
## its operation tables, the runner its router's answers go to
## (`main.runWindowOperation`). The two halves of such an operation that are
## the open document's own live here: the view scrolled with the caret left
## where it is (`scrollLines`) and the breakpoint at the caret
## (`toggleBreakpointAtCaret`).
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
      ## the project (Editor-Pane.md MC.5, both zones work in Edit mode).
    loadedText*: string
      ## The bytes last read from or written to disk; the buffer is dirty when
      ## it differs.
    status*: string
      ## The last thing the arm has to say — `wrote <path>`, a save failure,
      ## an unrecognised key. Drawn as the surface's notice.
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
    scrolledAtHead*: int
      ## Where the caret was (its primary head, a byte offset) when the view
      ## was last scrolled away from it (`scrollLines`), or -1 while the view
      ## follows the caret. As long as the caret stays there, so does the
      ## view: VS Code's `scrollLineUp` leaves the caret where it is, off the
      ## screen if need be, and its next move brings the view back to it.

  GpuiKeyResult* = object
    name*: string
      ## The canonical name, or "" when the keystroke has none.
    outcome*: EditingOutcome
    saved*: bool
    productOperation*: string
      ## The operation of the PRODUCT the document's keymap resolved the key
      ## to, with its argument when it has one (`name(argument)`): the core's
      ## `KeyApplication.productOperation` (`editor.toggle-breakpoint` on `F9`,
      ## `editor.scroll-line-up` on `Ctrl+Up`). The document is untouched and
      ## the window runs it (the module header). Empty for every other key.

const
  SaveOperation* = "save"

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
              viewportRows: DefaultViewportRows, scrolledAtHead: -1)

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

proc followCaret(arm: GpuiEditArm) =
  ## The view after the minimal scroll that keeps the caret on it
  ## (`editing_core.followedViewportTop`) — unless it was scrolled away from
  ## the caret (`scrollLines`) and the caret has not moved since.
  let head = arm.doc.state.primaryHead
  if arm.scrolledAtHead >= 0 and head == arm.scrolledAtHead:
    return
  arm.scrolledAtHead = -1
  arm.viewportTop = followedViewportTop(arm.viewportTop, caretLine(arm.doc),
                                        arm.viewportRows)

proc applyCanonicalKey*(arm: GpuiEditArm; name: string;
                        nowMs: int64): GpuiKeyResult =
  ## One canonical key into the core — THE route, whichever front-end the key
  ## came from. Exported so a headless run can drive the same path.
  ##
  ## A key the document's keymap resolves to an operation of the product
  ## comes back in `productOperation`, for the window to run; the document and
  ## its view are as they were.
  result.name = name
  if name.len == 0:
    result.outcome = eoIgnored
    return
  inc arm.keys
  let applied = arm.doc.applyKey(editScopeOf(arm.doc), name, nowMs)
  result.outcome = applied.outcome
  result.productOperation = applied.productOperation
  if applied.productOperation.len > 0:
    return
  if applied.outcome == eoChanged:
    inc arm.changes
    # An edit shows the caret again, wherever the view was scrolled to.
    arm.scrolledAtHead = -1
  arm.followCaret()
  if SaveOperation in applied.operations:
    result.saved = arm.save()

proc scrollLines*(arm: GpuiEditArm; lines: int): bool =
  ## The view `lines` lines down (negative: up), the caret left where it is:
  ## the Edit window's half of `editor.scroll-line-*`, `-half-page-*` and
  ## `-page-*` (CUA's `Ctrl+Down` / `Ctrl+Up`, `Alt+PageDown` /
  ## `Alt+PageUp`; VS Code's `scrollLineDown` / `scrollPageDown`). Clamped so
  ## the last page stays full, as the Debug-mode editor's file view is. The
  ## view stays there until the caret moves (`scrolledAtHead`). Answers
  ## whether it moved.
  let rows = max(1, arm.viewportRows)
  let last = max(1, arm.doc.lineCount - rows + 1)
  let top = clamp(arm.viewportTop + lines, 1, last)
  result = top != arm.viewportTop
  arm.viewportTop = top
  arm.scrolledAtHead = arm.doc.state.primaryHead

proc applyGpuiKey*(arm: GpuiEditArm; key: string; modifiers: openArray[string];
                   nowMs: int64): GpuiKeyResult =
  ## One GPUI keystroke: decoded, then `applyCanonicalKey`.
  let name = canonicalKeyOfGpui(key, modifiers)
  if name.len == 0:
    arm.status = "no key name for GPUI keystroke '" & key & "'"
    return GpuiKeyResult(name: "", outcome: eoIgnored)
  arm.applyCanonicalKey(name, nowMs)

proc togglePoint*(arm: GpuiEditArm; line: int) =
  ## The glyph column's press in Edit mode.
  for i, p in arm.points:
    if p.line == line and p.kind == epkBreakpoint:
      arm.points.delete(i)
      return
  arm.points.add EditorPoint(path: arm.doc.path, line: line, kind: epkBreakpoint,
                             enabled: true)

proc hasBreakpoint*(arm: GpuiEditArm; line: int): bool =
  ## Whether a breakpoint of this window is on `line`.
  for p in arm.points:
    if p.line == line and p.kind == epkBreakpoint:
      return true
  false

proc toggleBreakpointAtCaret*(arm: GpuiEditArm):
    tuple[line: int; placed: bool] =
  ## `editor.toggle-breakpoint` (`F9`) in Edit mode: a breakpoint on the
  ## caret's line, or none where there was one — the glyph column's press
  ## (`togglePoint`) at the caret, where the terminal's Edit mode places it
  ## too (`tui/app/runtime.nim`, `kaToggleBreakpoint`): setting a breakpoint
  ## while editing is a normal thing to do. Answers the line and whether a
  ## breakpoint is there now.
  let line = caretLine(arm.doc)
  arm.togglePoint(line)
  (line, arm.hasBreakpoint(line))

proc setPointEnabled*(arm: GpuiEditArm; line: int) =
  ## The glyph column's right press in Edit mode: enable / disable; nothing on a
  ## line with no breakpoint.
  for p in arm.points.mitems:
    if p.line == line and p.kind == epkBreakpoint:
      p.enabled = not p.enabled

proc surfaceOf*(arm: GpuiEditArm; viewportHeight: int;
                find: var FindVM): EditorSurface =
  ## The editor surface for the CURRENT document — writable, so no read-only
  ## notice — with the caret shown, scrolled to keep it visible. `status`,
  ## when set, is the notice. `find` is the window's find session: its
  ## highlights while it is open over this document (OQ-F7, the folder
  ## window's `/`), the closed session's otherwise.
  arm.viewportRows = viewportHeight
  arm.followCaret()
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
