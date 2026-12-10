## edit_arm.nim — PLAT-44: the GPUI editor WRITES the editing core.
##
## PLAT-34 left GPUI reading the one editing core and unable to write it,
## because the renderer delivered no key (`PLAT21-VG1`) and had no element
## focus (`PLAT21-VG3`). PLAT-38 closed both. This module is what consumes
## them: one open `EditingDocument` — the same value the terminal's
## `EditBuffer` holds — and ONE route from a GPUI keystroke into it:
##
##   GPUI `keystroke.key` + modifiers
##     → `gpui_keys.canonicalKeyOfGpui`   (the product's key names)
##     → `keymap_router.route`            (the window's router: the base, the
##                                          user's `keybindings.json` rows,
##                                          the pushed layers; `gpui/main`)
##     → `applyResolved`                  (`editing_core.applyResolved`, the
##                                          call the terminal's edit view
##                                          makes)
##
## There is no second dispatch: a character or an operation of the editing
## vocabulary is the document's, every other operation is the window's. The
## document's own keymap (`applyCanonicalKey`, `editScopeOf`) is the model
## API a headless suite drives the arm with, as the terminal keeps
## `applyEditKey`; it knows nothing of the user's rows, so no window key goes
## through it.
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
## goes through the core's `applyResolved` or `applyKey`, which is where the
## transaction filters run. A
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

  GpuiKeyResult* = object
    name*: string
      ## The canonical name, or "" when the keystroke has none.
    outcome*: EditingOutcome
    saved*: bool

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

proc settle(arm: GpuiEditArm; name: string;
            applied: KeyApplication): GpuiKeyResult =
  ## The arm's bookkeeping after one key reached the core, however it was
  ## resolved: the change count, the view following the caret, and the save
  ## the key asked for (`SaveOperation`, a host intent).
  result.name = name
  result.outcome = applied.outcome
  if applied.outcome == eoChanged:
    inc arm.changes
  arm.viewportTop = followedViewportTop(arm.viewportTop, caretLine(arm.doc),
                                        arm.viewportRows)
  if SaveOperation in applied.operations:
    result.saved = arm.save()

template counted(arm: GpuiEditArm; name: string;
                 core: KeyApplication): GpuiKeyResult =
  ## One key through the core, by either route: counted FIRST, then `core`
  ## (the core's call, evaluated after the count), then `settle`d.
  inc arm.keys
  settle(arm, name, core)

proc applyResolved*(arm: GpuiEditArm; name: string; res: EditingResolution;
                    nowMs: int64): GpuiKeyResult =
  ## **THE WINDOW'S ROUTE.** The key `name`, already resolved by the window's
  ## router (`keymap_router.route`: the base, the user's `keybindings.json`
  ## rows, the pushed layers), run on the document: a character or an
  ## operation of the editing vocabulary (`editing_core.applyResolved`), as
  ## the terminal's edit view runs its keys. The caller dispatches every
  ## other operation (a namespaced one is the window's, not the document's).
  arm.counted(name, arm.doc.applyResolved(res, nowMs))

proc unnamedKey*(arm: GpuiEditArm; key: string): GpuiKeyResult =
  ## A GPUI keystroke `canonicalKeyOfGpui` has no name for: nothing is done,
  ## and the editor's notice says so.
  arm.status = "no key name for GPUI keystroke '" & key & "'"
  GpuiKeyResult(name: "", outcome: eoIgnored)

proc applyCanonicalKey*(arm: GpuiEditArm; name: string;
                        nowMs: int64): GpuiKeyResult =
  ## One canonical key through the DOCUMENT'S OWN KEYMAP (`editScopeOf`), with
  ## no router: no user rows and no pushed layers. The model API a headless
  ## suite drives the arm with, as the terminal keeps `applyEditKey`; the
  ## window's keys go through `applyResolved`.
  if name.len == 0:
    return GpuiKeyResult(name: name, outcome: eoIgnored)
  arm.counted(name, arm.doc.applyKey(editScopeOf(arm.doc), name, nowMs))

proc applyGpuiKey*(arm: GpuiEditArm; key: string; modifiers: openArray[string];
                   nowMs: int64): GpuiKeyResult =
  ## One GPUI keystroke: decoded, then `applyCanonicalKey` (the model API;
  ## the window resolves its keys with the router first).
  let name = canonicalKeyOfGpui(key, modifiers)
  if name.len == 0:
    return arm.unnamedKey(key)
  arm.applyCanonicalKey(name, nowMs)

proc togglePoint*(arm: GpuiEditArm; line: int) =
  ## The glyph column's press in Edit mode.
  for i, p in arm.points:
    if p.line == line and p.kind == epkBreakpoint:
      arm.points.delete(i)
      return
  arm.points.add EditorPoint(path: arm.doc.path, line: line, kind: epkBreakpoint,
                             enabled: true)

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
