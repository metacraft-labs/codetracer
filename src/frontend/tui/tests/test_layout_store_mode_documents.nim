## test_layout_store_mode_documents.nim — Tier 1: the layout store's
## per-mode documents at the FILE — a linked document a reset emptied, a
## failed save of another mode's document, a runtime with no binding, and a
## mode's document that will not open.
##
## ## What this suite asserts, and which promises
##
## Every case drives the shipped `host/layout_store.nim` procedures over real
## files in a private `CODETRACER_TUI_LAYOUT_DIR`, and each asserts one
## promise its doc comments (or `app/layout/persistence.nim`'s, which they
## defer to) make:
##
##   1. **an emptied LINKED document is no document.** `restoreLayoutForSession`:
##      *"A reset of a LINKED document empties it rather than deleting the link
##      (`persistLayoutForMode`'s remove): none, not `EmptyDocument`."* — and
##      `stageLayoutForMode` carries the same line for a mode's document. The
##      reset itself is `common/config_file_write.removeConfigFile`'s: *"A
##      linked one (symlink or hardlink) is EMPTIED instead"*. The twin is a
##      PLAIN zero-byte document, which `persistence.adoptLayoutDocument`
##      refuses as `EmptyDocument` and the table in `persistence.nim`'s header
##      leaves alone ("unreadable, any of the five");
##   2. **another bound mode's failed save is the session's answer.**
##      `persistLayoutForSession`: *"The answer is the session's own mode's
##      report, unless another mode's save FAILED, which the user is told
##      about the same way."* — so a failed Edit save is reported although
##      the Debug save beside it succeeded;
##   3. **with no layout binding nothing is read and nothing is bound.** The
##      header's *"NOTHING IS WRITTEN AND NOTHING IS READ WITHOUT A BINDING …
##      a runtime a host built without one neither opens nor creates a
##      file"*, for `stageLayoutForMode` called directly;
##   4. **a mode's document that exists but will not OPEN is reported AND
##      quarantined.** `stageLayoutForMode`: *"the same rule for a file that
##      will not open: it is reported and left alone."* `persistence.nim`'s
##      header explains why the second half is not automatic: the decoder
##      never sees that failure, so the quarantine is a separate call
##      (`runtime.markLayoutDocumentUnreadable`), and without it a session that
##      merely VISITS the mode deletes the document on the way out.
##
## Every case asserts the FILE (still there, its bytes, its link) as well as
## the report, because in each of these defects the report alone can look
## right while the file is lost or the user is told nothing.
##
## ## The obstructions are real, and each works for root too
##
## No failure is injected; the filesystem is obstructed, and each technique
## was chosen because it holds for a privileged run as well:
##
##   * **a failed save**: a DIRECTORY at `layoutDocumentTempPath(<document>)`,
##     where `common/config_file_write` stages the new text before it touches
##     the document. Opening a directory for writing fails for everyone, and
##     the document itself is left as it was;
##   * **a document that will not open**: a REGULAR file with every
##     permission removed. Not a socket, FIFO or directory at the path: the
##     store asks `std/os.fileExists` first, which is true only for a regular
##     file, so any of those is "no document" and the read is never
##     attempted. Permission bits do not bind a privileged process, so when
##     this suite runs as root the ONE call that reads runs with the
##     effective uid of `nobody` (65534, `seteuid`, given back in a
##     `finally`); an unprivileged run needs nothing. The denial is MEASURED
##     inside that window and asserted, so a host where it cannot be produced
##     fails by name instead of passing over a property never reached.
##
## ## The expected values are the test's own
##
## The documents planted are literals; the file names (`tui-layout.json`,
## `tui-layout-edit.json`) are the ones `persistence.nim`'s header documents
## (one document per product mode); outcomes, kinds and message stems are the
## documented values, written here rather than read back from the store.
##
## ## No mocks
##
## The runtime, its layout binding, its mode register, the decoder and the
## store are the product's own. `Ctrl+F5` (`CSI 15 ; 5 ~`) through
## `handleToken` is the switch into Edit mode.
##
## ## Templates, not procs, for anything that calls `check`
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which the `test`
## template injects into its own scope; inside a `proc` that symbol is
## invisible and a failed check still prints `[OK]`. The sandboxes and the
## privilege window are templates; the helpers return values.

import std/[os, strutils, tempfiles, unittest]
from std/posix import Uid, geteuid, seteuid
import ../../../common/assertion_tally

import codetracer_embed
import ct_docking_layout/layout_model
import headless_app/codetracer_panes

import ../app/runtime
import ../app/theme/capabilities
import ../host/layout_store

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 94

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 200
  Rows = 50
  CtrlF5 = "\x1b[15;5~"
    ## `CSI <code> ; <modifier> ~`: F5 is 15 and Ctrl is modifier 5.
  DebugDocumentName = "tui-layout.json"
  EditDocumentName = "tui-layout-edit.json"
  DebugDocument = """{"version": 2,
  "layout": {"kind": "pane", "pane": "calltrace"},
  "docked": []}
"""
    ## A document this build reads (an older schema it migrates forward).
  EditDocument = """{"version": 2,
  "layout": {"kind": "pane", "pane": "editor"},
  "docked": []}
"""
  UnprivilegedUid = 65534
    ## `nobody`: the effective uid a privileged run reads as, so a removed
    ## permission binds it.

proc caps(): TerminalCapabilities =
  ## A FIXED environment, never `getEnv`.
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc unboundRuntime(): TuiRuntime =
  ## A runtime a host built WITHOUT a layout binding.
  newTuiRuntime(newTuiApp(), caps(), Cols, Rows)

proc replayRuntime(): TuiRuntime =
  ## A replay session's shape: Debug mode and a layout binding.
  result = unboundRuntime()
  discard result.enableLayoutBinding()

proc editRuntime(): TuiRuntime =
  ## `ct edit`'s shape: Edit mode set before the runtime, and a binding.
  let app = newTuiApp()
  app.modes = initModeRegister(pmEdit)
  result = newTuiRuntime(app, caps(), Cols, Rows)
  discard result.enableLayoutBinding()

type
  Box = object
    base: string
    state: string
      ## The layout state root this case points the store at.
    dotfiles: string
      ## Where a LINKED document's real file lives, as a dotfiles checkout.
    debugPath: string
    editPath: string

  LinkKind = enum
    lkSymlink = "symlink"
    lkHardlink = "hardlink"

proc newBox(tag: string): Box =
  let base = createTempDir("layout-store-" & tag & "-", "")
  result = Box(base: base, state: base / "state",
               dotfiles: base / "dotfiles",
               debugPath: base / "state" / DebugDocumentName,
               editPath: base / "state" / EditDocumentName)
  createDir(result.state)
  createDir(result.dotfiles)

template withBox(box: untyped; tag: string; body: untyped) =
  ## Run `body` with the store's state root in a fresh sandbox; put the
  ## variable back and remove the sandbox afterwards.
  let box = newBox(tag)
  let hadDir = existsEnv(LayoutDirEnvVar)
  let savedDir = getEnv(LayoutDirEnvVar)
  putEnv(LayoutDirEnvVar, box.state)
  try:
    body
  finally:
    if hadDir: putEnv(LayoutDirEnvVar, savedDir)
    else: delEnv(LayoutDirEnvVar)
    for f in [box.debugPath, box.editPath]:
      if fileExists(f):
        setFilePermissions(f, {fpUserRead, fpUserWrite})
    removeDir(box.base)

template asUnprivileged(body: untyped) =
  ## Run `body` as a process file permissions bind: under the effective uid
  ## `nobody` when this run is privileged, unchanged otherwise. The uid is
  ## given back however `body` ends.
  let dropped = geteuid() == Uid(0) and seteuid(Uid(UnprivilegedUid)) == 0
  try:
    body
  finally:
    if dropped:
      doAssert seteuid(Uid(0)) == 0, "could not take the effective uid back"

proc plantLinked(box: Box; name, text: string;
                 kind: LinkKind): tuple[link, target: string] =
  ## `text` in the dotfiles folder, and the store's document `name` LINKED
  ## to it — the way a user keeps it under version control.
  result.target = box.dotfiles / name
  result.link = box.state / name
  writeFile(result.target, text)
  case kind
  of lkSymlink: createSymlink(result.target, result.link)
  of lkHardlink: createHardlink(result.target, result.link)

proc linkKept(link, target: string; kind: LinkKind): bool =
  ## Whether the user's link is still the link it was.
  case kind
  of lkSymlink: symlinkExists(link) and expandSymlink(link) == target
  of lkHardlink: fileExists(link) and getFileInfo(link).linkCount == 2

suite "the layout store's per-mode documents, at the file":

  test "a reset empties a LINKED document in place, and the next session reads it as no document":
    # THE DEFECT CLASS: the emptiness test keyed on the wrong side of
    # `isLinked`. Then the file a reset deliberately emptied is refused as
    # `EmptyDocument` — a warning about the user's own reset — and is
    # quarantined for the rest of the session.
    for kind in LinkKind:
      withBox(box, $kind):
        let (link, target) = plantLinked(box, DebugDocumentName,
                                         DebugDocument, kind)
        let first = replayRuntime()
        # The link is followed: the arrangement behind it is restored.
        ck restoreLayoutForSession(first).status == lrsRestored
        # `:reset-layout` runs the binding's `resetToProfile`; the exit then
        # removes the document — which, for a link, empties it in place.
        discard first.app.layoutBinding.resetToProfile()
        ck first.layoutPersistPlanOf().intent == lpiRemove
        ck persistLayoutForSession(first).outcome == lpoRemoved
        ck linkKept(link, target, kind)
        ck readFile(target) == ""

        # THE NEXT SESSION: none — no message, no quarantine — and the
        # document is still the one this session is bound to.
        let next = replayRuntime()
        let report = restoreLayoutForSession(next)
        checkpoint($kind & ": " & $report.status & " " & report.kind & " " &
                   report.message)
        ck report.status == lrsNoDocument
        ck report.path == link
        ck report.message == ""
        ck report.kind == ""
        ck next.layoutDocument == link
        ck not next.layoutDocumentQuarantined

  test "a PLAIN empty document is not a reset: EmptyDocument, quarantined, left alone":
    # THE TWIN through the same restore: an empty file nobody linked is a
    # damaged document, so it is refused by kind and survives the exit
    # untouched. A store that read every empty file as "none" passes the case
    # above and fails this one.
    withBox(box, "plain-empty"):
      writeFile(box.debugPath, "")
      let rt = replayRuntime()
      let report = restoreLayoutForSession(rt)
      checkpoint($report.status & " " & report.kind)
      ck report.status == lrsUnreadable
      ck report.kind == "EmptyDocument"
      ck report.path == box.debugPath
      ck rt.layoutDocumentQuarantined
      ck persistLayoutForSession(rt).outcome == lpoQuarantined
      ck fileExists(box.debugPath)
      ck getFileSize(box.debugPath) == 0

  test "the first switch into Edit mode reads an emptied linked Edit document as none too":
    # `stageLayoutForMode` carries the same rule for a mode's document. The
    # Edit document is emptied by a real reset in `ct edit`, then a replay
    # session stages it on its way into Edit mode.
    withBox(box, "edit-link"):
      let (link, target) = plantLinked(box, EditDocumentName, EditDocument,
                                       lkSymlink)
      let editing = editRuntime()
      ck restoreLayoutForSession(editing).status == lrsRestored
      ck editing.layoutHome == pmEdit
      discard editing.app.layoutBinding.resetToProfile()
      ck persistLayoutForSession(editing).outcome == lpoRemoved
      ck linkKept(link, target, lkSymlink)
      ck readFile(target) == ""

      let replay = replayRuntime()
      ck restoreLayoutForSession(replay).status == lrsNoDocument
      let staged = stageLayoutForMode(replay, pmEdit)
      ck staged.status == lrsNoDocument
      ck staged.path == link
      ck staged.message == ""
      ck not replay.layoutQuarantined[pmEdit]
      ck not replay.app.modes.bound[pmEdit].stored

      # THE TWIN: the same name as a PLAIN empty file is refused by kind and
      # quarantined.
      removeFile(link)
      writeFile(box.editPath, "")
      let plain = replayRuntime()
      discard restoreLayoutForSession(plain)
      let refused = stageLayoutForMode(plain, pmEdit)
      ck refused.status == lrsUnreadable
      ck refused.kind == "EmptyDocument"
      ck plain.layoutQuarantined[pmEdit]

  test "another mode's failed save is the session's answer even when the home mode's save succeeded":
    # THE DEFECT CLASS: a session that reports only its OWN mode's save.
    # Debug is the home here and its save succeeds; the Edit document the
    # session also bound cannot be written, and that is what the user must
    # be told — the same way a failed home save would be.
    withBox(box, "edit-save-fails"):
      writeFile(box.debugPath, DebugDocument)
      writeFile(box.editPath, EditDocument)
      let rt = replayRuntime()
      ck restoreLayoutForSession(rt).status == lrsRestored
      ck rt.layoutHome == pmDebug
      # Edit's document staged into the register: a restore counts as the
      # user's arrangement, so both plans are writes.
      ck stageLayoutForMode(rt, pmEdit).status == lrsRestored
      ck rt.layoutPersistPlanOf(pmDebug).intent == lpiWrite
      ck rt.layoutPersistPlanOf(pmEdit).intent == lpiWrite

      # NOTHING OBSTRUCTED: both are written, and the answer is the home's.
      let clean = persistLayoutForSession(rt)
      ck clean.outcome == lpoWritten
      ck clean.path == box.debugPath
      ck clean.message == ""

      # EDIT'S STAGING PATH OBSTRUCTED: its save fails, Debug's does not.
      let editBefore = readFile(box.editPath)
      createDir(layoutDocumentTempPath(box.editPath))
      let failed = persistLayoutForSession(rt)
      checkpoint($failed.outcome & " " & failed.path & " " & failed.message)
      ck failed.outcome == lpoFailed
      ck failed.path == box.editPath
      ck failed.message.startsWith("the layout could not be saved: " &
                                   box.editPath & ": ")
      ck readFile(box.editPath) == editBefore
      # …in a state where the home mode's own save DOES succeed, so the
      # failure reported above is not the home's.
      ck rt.persistLayoutForMode(pmDebug).outcome == lpoWritten
      ck rt.persistLayoutForMode(pmEdit).outcome == lpoFailed

      # BOTH OBSTRUCTED: the home's own failure is the one reported.
      createDir(layoutDocumentTempPath(box.debugPath))
      let both = persistLayoutForSession(rt)
      ck both.outcome == lpoFailed
      ck both.path == box.debugPath

      # NOTHING OBSTRUCTED AGAIN: the same session writes, and says so.
      removeDir(layoutDocumentTempPath(box.debugPath))
      removeDir(layoutDocumentTempPath(box.editPath))
      let again = persistLayoutForSession(rt)
      ck again.outcome == lpoWritten
      ck again.path == box.debugPath

  test "with no layout binding, staging a mode reads nothing and binds nothing":
    # THE DEFECT CLASS: the binding guard dropped from `stageLayoutForMode`,
    # so a host that built its runtime without a binding — a Tier-1 host,
    # `--headless` — still binds the mode's path, opens the file and stages
    # it into the register.
    withBox(box, "unbound"):
      writeFile(box.editPath, EditDocument)
      let unbound = unboundRuntime()
      ck not unbound.layoutBindingEnabled()
      let report = stageLayoutForMode(unbound, pmEdit)
      checkpoint($report.status & " '" & report.path & "'")
      ck report.status == lrsNoDocument
      ck report.path == ""
      ck report.message == ""
      ck unbound.layoutDocuments[pmEdit] == ""
      ck not unbound.app.modes.bound[pmEdit].stored
      ck not unbound.layoutQuarantined[pmEdit]
      # …and the exit of such a session is "disabled", the file untouched.
      ck persistLayoutForSession(unbound).outcome == lpoDisabled
      ck readFile(box.editPath) == EditDocument

      # THE TWIN, same document and same call, with a binding: it is bound,
      # read and staged.
      let bound = replayRuntime()
      let staged = stageLayoutForMode(bound, pmEdit)
      ck staged.status == lrsRestored
      ck staged.path == box.editPath
      ck bound.layoutDocuments[pmEdit] == box.editPath
      ck bound.app.modes.bound[pmEdit].stored

  test "an Edit document that will not OPEN is reported AND quarantined, and outlives a visit and the exit":
    # THE DEFECT CLASS: the open failure reported but not quarantined. The
    # decoder never sees this failure, so nothing else marks the document;
    # visiting Edit mode without a gesture then plans a REMOVE, and the exit
    # deletes a document that was only unreadable for a moment.
    withBox(box, "unopenable"):
      # Every directory down to the document searchable by anyone, so the
      # unprivileged read below can see that the document EXISTS and is
      # refused only the open.
      for dir in [box.base, box.state]:
        setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec,
                                 fpGroupExec, fpOthersExec})
      writeFile(box.editPath, EditDocument)
      setFilePermissions(box.editPath, {})
      let rt = replayRuntime()
      ck restoreLayoutForSession(rt).status == lrsNoDocument

      var readAs = -1
      var existed = false
      var denied = false
      var staged: LayoutRestoreReport
      asUnprivileged:
        readAs = int(geteuid())
        existed = fileExists(box.editPath)
        try:
          discard readFile(box.editPath)
        except IOError:
          denied = true
        staged = stageLayoutForMode(rt, pmEdit)
      checkpoint("read as euid " & $readAs & ": exists=" & $existed &
                 " denied=" & $denied & " -> " & $staged.status & " " &
                 staged.message)
      # THE OBSTRUCTION, MEASURED: the document is there, and its open is
      # refused.
      ck existed
      ck denied

      # REPORTED…
      ck staged.status == lrsUnreadable
      ck staged.kind == "UnreadableFile"
      ck staged.path == box.editPath
      ck staged.message.startsWith("saved layout ignored (UnreadableFile): ")
      ck staged.message.endsWith(box.editPath)
      # …AND QUARANTINED: bound, marked, and nothing staged for the mode.
      ck rt.layoutDocuments[pmEdit] == box.editPath
      ck rt.layoutQuarantined[pmEdit]
      ck not rt.app.modes.bound[pmEdit].stored

      # THE VISIT: into Edit mode and its default, no gesture.
      discard rt.handleToken(CtrlF5, 0'i64)
      ck rt.app.modes.product == pmEdit
      ck rt.layoutPersistPlanOf(pmEdit).intent == lpiQuarantine
      # THE EXIT: the session's answer is Debug's (an untouched Debug with no
      # document), and the Edit document is still there, byte for byte.
      let exit = persistLayoutForSession(rt)
      ck exit.outcome == lpoRemoved
      ck exit.path == box.debugPath
      ck fileExists(box.editPath)
      if fileExists(box.editPath):
        setFilePermissions(box.editPath, {fpUserRead, fpUserWrite})
      ck (if fileExists(box.editPath): readFile(box.editPath) else: "") ==
         EditDocument

      # THE TWIN, same bytes with the permission back: the next session's
      # switch stages it, so the refusal above was the open's alone.
      let after = replayRuntime()
      discard restoreLayoutForSession(after)
      let good = stageLayoutForMode(after, pmEdit)
      ck good.status == lrsRestored
      ck not after.layoutQuarantined[pmEdit]
      ck after.app.modes.bound[pmEdit].stored

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
