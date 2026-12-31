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

import std/[strutils, tables]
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
    readOnly*: bool
      ## True for virtual read-only buffers such as `ct-ci://` CI log tabs.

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
                     model = bkCua;
                     settings = defaultEditorSettings()): GpuiEditArm =
  ## `settings`: the window's editor settings, which the document is
  ## configured from (`configureDocument`: its tab size and indentation).
  result = GpuiEditArm(root: root, path: path,
                       doc: initEditingDocument(path, text, model,
                                                delivery = GpuiDelivery),
                       loadedText: text, status: "", viewportTop: 1,
                       viewportRows: DefaultViewportRows)
  settings.configureDocument(result.doc)

proc newGpuiVirtualReadOnlyArm*(uri, text: string;
                                model = bkCua; root = "";
                                settings = defaultEditorSettings()):
                                GpuiEditArm =
  ## Open a read-only virtual file (e.g. `ct-ci://run/<id>/log`) in the main
  ## GPUI editor area. Edits and disk saves are refused while search, line
  ## numbers, selection, and scrolling stay active. `root`: the window's
  ## project, which the document is opened in (and closed with) but never
  ## written to.
  ##
  ## READ-ONLY IS THE DOCUMENT'S FILTER (`setReadOnly`), not only the flag:
  ## the flag stops `save`, and every keystroke goes through `applyKey`,
  ## which reads the document's filters and not this arm's fields.
  result = GpuiEditArm(
    root: root,
    path: uri,
    doc: initEditingDocument(uri, text, model, delivery = GpuiDelivery),
    loadedText: text,
    status: "Read-only virtual CI log",
    viewportTop: 1,
    viewportRows: DefaultViewportRows,
    readOnly: true,
  )
  settings.configureDocument(result.doc)
  result.doc.setReadOnly(true)

proc text*(arm: GpuiEditArm): string = arm.doc.state.doc

proc release*(arm: GpuiEditArm) =
  ## The arm's file is closed: the core forgets what it derived from its
  ## document (`editing_core.releaseDocument`).
  arm.doc.releaseDocument()

proc covers*(root, key: string): bool =
  ## Whether the open file `key` lies in the folder `root`, both spelled the
  ## same way (absolute, resolved).
  key.len > root.len and key.startsWith(root) and
    (root[^1] in {'/', '\\'} or key[root.len] in {'/', '\\'})

proc releaseUncovered*(editArms: var Table[string, GpuiEditArm];
                       roots: openArray[string]): int =
  ## A root's last user is gone: every open buffer (`editArms`, keyed by its
  ## file) that none of `roots` — the roots still in use — covers is
  ## released and dropped, once; one a root still in use covers keeps its
  ## buffer, unsaved text and all, whoever opened it. How many were released.
  var gone: seq[string] = @[]
  for key, arm in editArms:
    var covered = false
    for root in roots:
      if root.len > 0 and root.covers(key):
        covered = true
        break
    if not covered:
      gone.add key
  for key in gone:
    editArms[key].release()
    editArms.del key
    inc result

proc ciLogsClosed*(uris: seq[string];
                   editArms: Table[string, GpuiEditArm]): seq[string] =
  ## The read-only virtual files among `uris` (the CI logs the window opened)
  ## that no buffer holds any more: no root in use covered them
  ## (`releaseUncovered`). The window forgets them and closes their files, as
  ## the terminal does for a closed buffer (`ci_host_source.refillOpenLogs`).
  for uri in uris:
    var held = false
    for arm in editArms.values:
      if arm.readOnly and arm.path == uri:
        held = true
        break
    if not held:
      result.add uri

proc isDirty*(arm: GpuiEditArm): bool =
  not arm.readOnly and arm.text != arm.loadedText

proc refreshVirtualReadOnly*(arm: GpuiEditArm; text: string;
                             settings = defaultEditorSettings()): bool =
  ## Re-fill a read-only virtual arm with `text`, in place: a CI log's lines
  ## arrive after it was opened, as the desktop's tab is re-filled
  ## (`CiPanelVM.refreshOpenLogTabs`). The arm stays the one the window
  ## holds; its document is replaced by one made as `newGpuiVirtualReadOnlyArm`
  ## makes it (configured, read-only), under the old one's model, wrap
  ## settings and height, and the old one's derivations are released. The
  ## caret, the selection and the first line shown stay where they were,
  ## clamped to the new text. False when the arm is not a read-only one or
  ## already holds `text`.
  if arm.isNil or not arm.readOnly or arm.loadedText == text:
    return false
  let sel = arm.doc.state.selection.mainRange
  let model = arm.doc.model
  let wrap = arm.doc.settings
  let rows = arm.doc.viewportRows
  arm.doc.releaseDocument()
  arm.doc = initEditingDocument(arm.path, text, model, settings = wrap,
                                viewportRows = rows, delivery = GpuiDelivery)
  settings.configureDocument(arm.doc)
  arm.doc.setReadOnly(true)
  arm.doc.selectSpan(sel.anchor, sel.head)
  arm.loadedText = text
  arm.viewportTop = clamp(arm.viewportTop, 1, max(1, arm.doc.lineCount))
  true

proc save*(arm: GpuiEditArm): bool =
  ## Write the buffer through the project writer. `status` says what happened.
  if arm.readOnly or isCiVirtualUri(arm.path):
    arm.status = "Read-only virtual buffer cannot be saved: " & arm.path
    return false
  try:
    writeProjectFile(arm.root, arm.path, arm.text)
    arm.loadedText = arm.text
    inc arm.saves
    arm.status = "wrote " & arm.path
    true
  except CatchableError as e:
    arm.status = "could not write " & arm.path & ": " & e.msg
    false

proc writeFirst*(arm: GpuiEditArm): string =
  ## Run's write-first (Edit-Mode-Toolbar EMT-D17): the open file written
  ## before the project runs, when it has unsaved changes. A read-only
  ## virtual arm (a CI log) has no file and is skipped. "" when nothing
  ## needed writing or it was written, else why not.
  if arm.isNil or arm.readOnly or not arm.isDirty:
    return ""
  if arm.save(): "" else: "could not write " & arm.path & " before the run"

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
  if applied.outcome == eoChanged:
    inc arm.changes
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
                find: var FindVM;
                display = defaultEditorSettings()): EditorSurface =
  ## The editor surface for the CURRENT document — writable, so no read-only
  ## notice — with the caret shown, scrolled to keep it visible. `status`,
  ## when set, is the notice. A read-only virtual arm (a CI log) is not
  ## writable, and its notice is its own `status`. `find` is the window's
  ## find session: its highlights while it is open over this document
  ## (OQ-F7, the folder window's `/`), the closed session's otherwise.
  arm.viewportRows = viewportHeight
  arm.viewportTop = followedViewportTop(arm.viewportTop, caretLine(arm.doc),
                                        viewportHeight, display.scrollMarginOf)
  result = editorSurfaceForDocument(
    d = arm.doc, medium = GpuiMedium, mutableHere = not arm.readOnly,
    viewportTop = arm.viewportTop, viewportHeight = viewportHeight,
    points = arm.points, showCaret = true, display = display)
  if arm.readOnly:
    # Read-only by its document, not by the medium: the medium's notice (a
    # front-end with no text buffer) is not true of it. Its own is said.
    result.notice = arm.status
  elif arm.status.len > 0 and result.notice.len == 0:
    result.notice = arm.status
  # PLAT-70 Part C (Find-And-Incremental-Search.md §4.3): after Vim's `*` /
  # `#` (macro rows of this document's own keymap) or CUA's `Ctrl+F3`, the
  # matches stay highlighted while the caret is on one — the closed
  # session's highlights, from the shared session.
  result.selection = arm.doc.selectionCells
  result.extraCarets = arm.doc.secondaryCarets
  for m in find.marksInWindow(arm.doc, arm.viewportTop, viewportHeight):
    result.findMarks.add (m.line, m.fromColumn, m.toColumn, m.current)

proc surfaceOf*(arm: GpuiEditArm; viewportHeight: int;
                display = defaultEditorSettings()): EditorSurface =
  ## `surfaceOf` with no session open: the closed session's highlights.
  var closed: FindVM
  arm.surfaceOf(viewportHeight, closed, display)
