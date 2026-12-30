## host/layout_store.nim — PLAT-6. **The file a terminal's rearranged layout
## lives in**, and the only thing in this front-end that opens it.
##
## ## Why this is in `host/` and not in `app/`
##
## `app/cli.nim`'s layer rule puts the DECISION in `app/` and the EFFECT in
## `host/`, and `host/capabilities.nim` is the worked example: it performs the
## seven `getEnv`s and hands a `TerminalEnv` VALUE to
## `app/theme/capabilities.resolveCapabilities`, which decides what a colour
## depth is without ever asking the environment anything.
##
## This module is that shape for the layout document. It owns the `getEnv`, the
## `readFile`, the `writeFile`, the `removeFile` and the `createDir`;
## `app/layout/persistence.nim` owns the file's NAME, what an unreadable
## document MEANS, and whether there is anything to write at all. Everything
## interesting is therefore assertable with no filesystem, and what is left
## here is small enough to read in one screen.
##
## ## THE STATE ROOT, AND THE ONE OVERRIDE
##
## `$CODETRACER_TUI_LAYOUT_DIR` if it is set, else `$CODETRACER_HOME/state`,
## else `$XDG_STATE_HOME/codetracer`, else `~/.local/state/codetracer`
## (`viewmodel/host/native_state.nativeStateRoot`). The XDG
## fallback is spelled the same way `src/ct_test/run_store.defaultRunStoreRoot`
## spells it, which is this repository's existing answer for "state a program
## writes for itself".
##
## The override exists for the same reason `CODETRACER_TEST_RUN_STORE` and
## `CODETRACER_TUI_HANDSHAKE_MS` do: a Tier-2 suite has to be able to point a
## real spawned binary at a directory of its own. A suite that wrote into the
## developer's own state directory would be a suite that changes the machine it
## runs on.
##
## ## WRITING IS JOURNALED, AND IN PLACE
##
## The document is written through `common/config_file_write`: the new text
## goes first to a journal beside it (`layoutDocumentTempPath`, fsynced and
## renamed to `.<name>.ct-journal`), and only then is `<path>` rewritten in
## place, so a process killed mid-write leaves either arrangement whole (the
## next read completes an interrupted write from the journal) rather than a
## half-written document that the next launch reports as `NotJson`. In place
## rather than a rename onto `<path>`, because the user may keep the document
## in dotfiles: a rename replaced a symlink with a private copy and split a
## hardlink. (Until 2026-12 this paragraph described `<path>.new` renamed onto
## `<path>`; what follows is that era's history, with `<path>.new` now the
## journal.) The
## failure this prevents is the one the user would blame the feature for: they
## rearranged the panes, the machine went down, and the arrangement came back
## corrupt.
##
## **AND THAT IS NOW ASSERTED, POSITIVELY, RATHER THAN PROMISED HERE.** For one
## milestone the paragraph above was the only thing saying it, and a paragraph
## costs a defect nothing: collapsing the two lines below to a single
## `writeFile(path, plan.text)` left all four of PLAT-6's suites at **0
## failed**, and no arm in the then 83-arm mutation harness touched `moveFile`.
## The only mentions of `.new` in either suite were NEGATIVE — *"a stray `.new`
## would mean the rename did not happen"* — and a lone negative assertion has
## nothing to fail (Verification-Harness-Traps §4a).
##
## `tests/test_layout_persistence_matrix.nim`'s case *"DURABILITY: the write is
## STAGED at `<path>.new` and renamed onto the document"* is the positive twin.
## It puts a DIRECTORY where the staging file must go and nothing else: the
## write below cannot open its file, the report names `<path>.new` — which is
## the assertion that the bytes are staged rather than written in place — and
## **the previous document is still there byte for byte**, which is the promise
## itself. Remove the obstruction and the same session's same plan writes and
## renames. Arm `M58` is the collapse; `S27` is its control.
##
## ## NOTHING IS WRITTEN AND NOTHING IS READ WITHOUT A BINDING
##
## Both entry points below refuse on `runtime.layoutPersistenceEnabled`, which
## is false whenever there is no layout binding — so a runtime a host built
## without one neither opens nor creates a file. Since PLAT-45 the shipped
## binary always enables the binding (the layout is the user's by default),
## so this guard is what keeps Tier-1 hosts and `--headless` off the disk.
##
## ## THE DECISION THIS MODULE CARRIES OUT IS ENUMERATED ELSEWHERE
##
## Nothing here decides anything, so nothing here is the place to reason about
## what a session should do with its document. `app/layout/persistence.nim`'s
## header holds that table — session wiring x what is on disk x what the user
## did — and `tests/test_layout_persistence_matrix.nim` asserts every cell of
## it at the FILE. Two facts from it are about THIS module and are worth having
## in front of a reader editing it:
##
##   * `lpoDisabled` and `lpoQuarantined` are different facts and the ternary
##     below is the only thing keeping them apart: "this feature is off" and
##     "this feature refused to save" are not the same report;
##   * **`lpoFailed` is reached by a table of its own, and both `except` arms
##     below are in it.** It is not a cell of the session cross, because no
##     session OBSTRUCTS the filesystem — reaching a failure arm is a fourth
##     thing to do to the world, not a fourth thing to do in a session — so
##     `FailureTable` enumerates the two arms beside the cross. Both are
##     reached on an ordinary `createTempDir()`, with a real obstruction and
##     never an injected failure: a DIRECTORY at `<path>.new` for the write,
##     and the state directory stripped of its write permission for the
##     remove. An earlier version of this comment claimed both arms needed a
##     filesystem a temporary directory cannot provide; that was false, and the
##     remove arm uses the very `setFilePermissions` technique the suite's own
##     `EACCES` lane already runs on this host.

import std/[os, strutils]

import ../app/runtime
import ../../viewmodel/host/native_state

export LayoutRestoreStatus, LayoutRestoreReport, LayoutPersistIntent

const
  LayoutDirEnvVar* = NativeStateDirEnvVar
    ## Overrides the whole state root. See the module header.

  LayoutDocumentTempSuffix* = ".new"
    ## The suffix the old rename-based write staged under. Nothing is written
    ## there any more; suites still assert no such file is left behind.

proc layoutDocumentTempPath*(path: string): string =
  ## Where a write of `path` stages its journal before writing `path` in
  ## place (`common/config_file_write`).
  journalTempPath(path)

type
  LayoutPersistOutcome* = enum
    ## What exiting actually did with the document.
    lpoDisabled = "disabled"
      ## Persistence was off for this session — no binding, or no document was
      ## ever named. **Nothing was opened, created or removed**, which is the
      ## claim the unbound arm of every suite here asserts.
    lpoQuarantined = "quarantined"
      ## The session started from a document it could not read, and it was left
      ## byte for byte as it was found.
    lpoWritten = "written"
    lpoRemoved = "removed"
      ## The arrangement was the shared default's own, so a stale document was deleted
      ## rather than left to be restored next launch. `:reset-layout` is what
      ## reaches this on purpose.
    lpoFailed = "failed"

  LayoutPersistReport* = object
    outcome*: LayoutPersistOutcome
    path*: string
    message*: string
      ## Empty except for `lpoFailed`, which names the path and the errno's own
      ## message: a save that could not be made is a fact about the user's disk
      ## and they are told, on the same rule the restore half follows.

proc layoutStateRoot*(): string =
  ## Where this front-end keeps the state it writes for itself — the NATIVE
  ## hosts' one state root (`viewmodel/host/native_state`), shared with the
  ## keymap preference (PLAT-43) so the two cannot drift apart.
  nativeStateRoot()

proc layoutDocumentPath*(mode = pmDebug): string =
  ## THE terminal product's document for `mode`, under this host's state
  ## root. One file per product mode — PLAT-45 deliverable 8 and
  ## Mode-Transitions.md §4b — not one per recording; see
  ## `app/layout/persistence.nim`'s header, decisions 3 and 4.
  layoutStateRoot() / layoutDocumentFileName(mode)

proc restoreLayoutForSession*(rt: TuiRuntime): LayoutRestoreReport =
  ## Bind this session to the terminal's document and adopt it if there is
  ## one.
  ##
  ## The three answers are `app/layout/persistence.LayoutRestoreStatus`'s, and
  ## the caller is expected to SHOW the message for two of them. Absent is not
  ## one of the two: a first run has nothing to say.
  if not rt.layoutBindingEnabled():
    # WITH NO BINDING NOTHING IS READ, and no path is even computed — so the
    # state directory is not touched, not even by a `stat`. The shipped binary
    # always has one since PLAT-45; a Tier-1 host that built a runtime without
    # one is a session with nothing to restore into.
    return LayoutRestoreReport(status: lrsNoDocument, path: "", message: "")
  # The document of the mode the session starts in: Debug for a replay,
  # Edit for `ct edit`. The other mode's is read on the first switch into it
  # (`stageLayoutForMode`, through `rt.modeDocumentWanted`).
  let path = layoutDocumentPath(rt.app.layoutBinding.product)
  rt.bindLayoutDocument(path)
  if not fileExists(path):
    return LayoutRestoreReport(status: lrsNoDocument, path: path, message: "")
  var text = ""
  try:
    text = readFile(path)
  except CatchableError as e:
    # THE ONE FAILURE THIS SIDE OF THE LINE MEETS AND `persistence.nim` cannot:
    # a file that would not open at all. It is worded by that module's own
    # composer rather than here, so there is one sentence to keep true and one
    # mutation arm (M44) covering both paths into it.
    rt.markLayoutDocumentUnreadable()
    return unreadableLayoutDocument(path, UnreadableFileKind,
                                    e.msg.splitLines()[0])
  if text.len == 0 and isLinked(path):
    # A reset of a LINKED document empties it rather than deleting the link
    # (`persistLayoutForMode`'s remove): none, not `EmptyDocument`.
    return LayoutRestoreReport(status: lrsNoDocument, path: path, message: "")
  rt.adoptLayoutDocument(path, text)

proc stageLayoutForMode*(rt: TuiRuntime; mode: ProductMode):
    LayoutRestoreReport =
  ## Bind `mode`'s document and stage it into the mode register, for a mode
  ## the session is about to enter for the first time
  ## (`runtime.modeDocumentWanted`). The same three answers as
  ## `restoreLayoutForSession`, and the same rule for a file that will not
  ## open: it is reported and left alone.
  if not rt.layoutBindingEnabled():
    return LayoutRestoreReport(status: lrsNoDocument, path: "", message: "")
  let path = layoutDocumentPath(mode)
  rt.bindLayoutDocument(mode, path)
  if not fileExists(path):
    return LayoutRestoreReport(status: lrsNoDocument, path: path, message: "")
  var text = ""
  try:
    text = readFile(path)
  except CatchableError as e:
    rt.markLayoutDocumentUnreadable(mode)
    return unreadableLayoutDocument(path, UnreadableFileKind,
                                    e.msg.splitLines()[0])
  if text.len == 0 and isLinked(path):   # a reset linked document; see above
    return LayoutRestoreReport(status: lrsNoDocument, path: path, message: "")
  rt.stageLayoutDocument(mode, path, text)

proc persistLayoutForMode*(rt: TuiRuntime; mode: ProductMode):
    LayoutPersistReport =
  ## Carry out the persist plan for one mode's document.
  ##
  ## Nothing here decides anything: the plan is
  ## `runtime.layoutPersistPlanOf`'s, so "write it", "delete the stale one" and
  ## "leave it alone" are one function of the session's own state rather than
  ## three conditions spread across the callers.
  let path = rt.layoutDocuments[mode]
  let plan = rt.layoutPersistPlanOf(mode)
  case plan.intent
  of lpiQuarantine:
    LayoutPersistReport(
      outcome: (if rt.layoutPersistenceEnabled(mode): lpoQuarantined
                else: lpoDisabled),
      path: path, message: "")
  of lpiRemove:
    # `removeConfigFile`: a plain document is deleted; one the user LINKED
    # (a symlink into dotfiles, a hardlink) is emptied in place instead, and
    # `restoreLayoutForSession` reads an empty linked document as none.
    if path.len == 0:
      return LayoutPersistReport(outcome: lpoRemoved, path: path, message: "")
    let removed = removeConfigFile(path)
    if removed.ok:
      LayoutPersistReport(outcome: lpoRemoved, path: path, message: "")
    else:
      LayoutPersistReport(
        outcome: lpoFailed, path: path,
        message: "the saved layout could not be removed: " & path & ": " &
                 removed.message)
  of lpiWrite:
    # `writeConfigFile`: journaled at `layoutDocumentTempPath(path)`, then
    # written IN PLACE, so a symlink or hardlink to the document survives and
    # a crash leaves either arrangement whole (see the header).
    let written = writeConfigFile(path, plan.text)
    if written.ok:
      LayoutPersistReport(outcome: lpoWritten, path: path, message: "")
    else:
      LayoutPersistReport(
        outcome: lpoFailed, path: path,
        message: "the layout could not be saved: " & path & ": " &
                 written.message)

proc persistLayoutForSession*(rt: TuiRuntime): LayoutPersistReport =
  ## Carry out this session's persist plans: the session's own mode's
  ## document, then each other mode's that this session bound. Called after
  ## every committed layout change (the write-through, PLAT-45) and once more
  ## on the way out.
  ##
  ## The answer is the session's own mode's report, unless another mode's
  ## save FAILED, which the user is told about the same way.
  result = rt.persistLayoutForMode(rt.layoutHome)
  for mode in ProductMode:
    if mode == rt.layoutHome or rt.layoutDocuments[mode].len == 0:
      continue
    let other = rt.persistLayoutForMode(mode)
    if other.outcome == lpoFailed and result.outcome != lpoFailed:
      result = other
