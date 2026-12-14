## test_layout_persistence.nim — PLAT-6, Tier 1: **the layout document**.
##
## ## The row this closes
##
## PLAT-6's Goal reads *"move tabs, resize splits, dock panes, save and
## restore"*, and its own verification pass recorded that the fourth clause was
## the one a user did not get: `binding.saveDocument` and
## `binding.restoreDocument` existed, were asserted, and had **no caller outside
## the two Tier-1 suites**. Nothing in `runtime.nim`, `main.nim` or `host/` wrote
## a rearranged terminal layout anywhere or read one back, so an arrangement did
## not survive a restart.
##
## `app/layout/persistence.nim` and `host/layout_store.nim` are the two halves
## that close it — the decisions and the file — and `main.nim` is the caller.
## This suite owns everything about them that a terminal cannot answer:
##
##   * **the key**: which recording a document belongs to, and that two
##     recordings never share one;
##   * **the round trip**, driven through the product's own `:` prompt rather
##     than through `saveDocument`, because calling the two routines directly is
##     precisely the gap being closed;
##   * **the failure arms** — corrupt bytes, an empty file, a schema version
##     from a newer build, a pane this build does not have — each of which must
##     be REPORTED BY KIND and must leave the document untouched;
##   * **the file that will not OPEN** — the fifth arm, and the only one whose
##     quarantine depends on `runtime.markLayoutDocumentUnreadable`. It is
##     reproduced with a REAL permission removal rather than by injecting a
##     return value, because the failure being defended against is a transient
##     `EACCES` on a document that is perfectly good;
##   * **the flag-off arm**, where nothing is read, nothing is written and the
##     state directory is not touched at all.
##
## `tests/real_terminal/test_real_layout_persistence.nim` is the Tier-2 half: it
## docks a pane on a REAL pty, exits, relaunches a second process on the same
## recording, and finds the pane still docked.
##
## ## AND `test_layout_persistence_matrix.nim` IS THE EXHAUSTIVE HALF
##
## **This suite samples the decision; it does not enumerate it**, and that
## distinction cost three findings. Each of the cases below is a behaviour
## somebody named, and a defect that needs two of those behaviours AT ONCE —
## an unreadable document AND a gesture, say — is invisible to every one of
## them. `test_layout_persistence_matrix.nim` is the cross: 96 session cells
## over three dimensions, plus `layoutPersistPlan`'s own six and the thirteen
## failure kinds, each asserted at the FILE. Add a behavioural case here; add a
## DIMENSION there.
##
## ## Why this is not under `app/tests/`
##
## `test_tui_facade_boundary.nim` walks `app/`'s import graph and forbids a host
## import there, so a suite that reaches `host/layout_store` belongs on this
## side of the line — which is the same reason `test_headless_mode.nim` and
## `test_ssh_tuning.nim` live here.
##
## ## No mocks
##
## There is no mock here and none is justified. The filesystem is a REAL
## temporary directory under `getTempDir()`, written and read by the product's
## own `host/layout_store.nim`; the arrangement is produced by typing `:dock
## bottom` into the product's own `handleToken`; the document is
## `layout_model`'s own JSON. The `Dispatcher` carries no ViewModels, which is
## not a stand-in for one: `app/commands/interpreter.nim` documents nil as "not
## wired" and answers `drUnavailable` BY NAME, and a layout verb needs no
## debugger at all.
##
## ## Templates, not procs, for anything that calls `check`
##
## Verification-Harness-Traps §13: `unittest.check` inside a plain `proc`
## resolves to a module-level global and the test still reports `[OK]` with its
## failed comparison printed above it. Every helper here that calls `check` is a
## `template`; the ones that are `proc`s return values and call `check` nowhere.

import std/[algorithm, json, os, strutils, tempfiles, unittest]
import ../../../common/assertion_tally

import ct_docking_layout/layout_model
import headless_app/codetracer_panes

import ../app/runtime
import ../app/theme/capabilities
import ../host/layout_store

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
const ExpectedAssertions = 168

const UnreadableFileArmAssertions = 15
  ## What the `UnreadableFile` case contributes to the count above.
  ##
  ## Subtracted from the total — and only from it — on a host where the case
  ## cannot run at all, so the count stays EXACT in both worlds rather than
  ## being relaxed into a range. See `UnreadablePreconditionBanner`.

const UnreadablePreconditionBanner =
  "PRECONDITION NOT MET: removing every permission from a file this process " &
  "OWNS did not deny reading it — this run is privileged (root), or the " &
  "state directory is on a filesystem that does not enforce permissions. " &
  "THE `UnreadableFile` QUARANTINE WAS NOT MEASURED by this run. Re-run the " &
  "suite as an unprivileged user on a permission-enforcing filesystem."
  ## The loud half of a loud skip.
  ##
  ## `Silent-Self-Pass-Audit-2026-08-23.md`'s rule is that a missing
  ## prerequisite is made LOUD and the assertion is never weakened. So the case
  ## below neither weakens to "unreadable OR restored" nor returns quietly: it
  ## prints this line on stdout, where the lane transcript carries it, and calls
  ## `unittest.skip()` so the case reports `[SKIPPED]` rather than `[OK]` —
  ## which moves the lane's own SKIPPED tally and is therefore visible in the
  ## summary as well as in the transcript.

var countedAssertions = 0

var unreadableFileArmRan = true
  ## Whether the permission removal actually denied reading. Read by the
  ## assertion-count case, which is the only thing that may treat the two worlds
  ## differently.

template ck(condition: untyped) =
  inc countedAssertions
  check condition

# ---------------------------------------------------------------------------
# Fixtures. Values only; nothing here calls `check`.
# ---------------------------------------------------------------------------

proc caps(): TerminalCapabilities =
  ## A resolved capability set from a CONSTRUCTED environment rather than the
  ## process's own — `test_capability_resolution.nim`'s rule, for the same
  ## reason: a suite that read `getEnv` would assert something different on
  ## every host.
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc newRuntime(cols, rows: int): TuiRuntime =
  newTuiRuntime(newTuiApp(), caps(), cols, rows)

proc newBoundRuntime(cols, rows: int): TuiRuntime =
  ## The cases below run at 120x40, where the shared default is unfolded and
  ## the call stack — the pane they dock — is a region of its own. At 80x24
  ## the source pane's minimum folds it into a tab (PLAT-45), and a case about
  ## persistence would then be measuring the fold instead.
  result = newRuntime(cols, rows)
  discard result.enableLayoutBinding()

proc typeLine(rt: TuiRuntime; line: string): RuntimeOutcome =
  ## `:`, then every character, then `Enter` — through `handleToken`, ONE TOKEN
  ## AT A TIME, which is the path a terminal's bytes take.
  result = rt.handleToken(":", 0'i64)
  for ch in line:
    result = rt.handleToken($ch, 0'i64)
  result = rt.handleToken("\r", 0'i64)

proc focusedPaneOf(rt: TuiRuntime): PaneKind =
  let (had, pane) = rt.focus.focusedPane()
  if had: pane else: PaneKind.low

proc offersPane(rt: TuiRuntime; pane: PaneKind): int =
  ## How many times `Tab` would offer `pane`. A COUNT rather than a boolean,
  ## because "the ring holds it twice" and "the ring holds it once" are
  ## different defects and only one of them is the one under test.
  for offered in rt.focus.focusOrder():
    if offered == pane:
      inc result

proc filesUnder(root: string): seq[string] =
  ## Every file below `root`, as paths relative to it, sorted.
  ##
  ## THE WHOLE STATE ROOT, not the one document, because "nothing was written"
  ## has to exclude a stray `.new` a failed rename left behind as well as the
  ## document itself.
  result = @[]
  if not dirExists(root):
    return
  for path in walkDirRec(root):
    result.add path.relativePath(root)
  result.sort()

const FooterStrips = 1
  ## PLAT-48: the shared default docks the desktop's footer panels
  ## (`layout_model.sharedDefaultDocked`), so a session on the profile's own
  ## arrangement draws ONE strip — the footer — where it drew none before.

proc stripsOnScreen(rt: TuiRuntime): int =
  for d in rt.shellScreenOf().decorations:
    if d.kind == ldDockStrip:
      inc result

proc overlaysOnScreen(rt: TuiRuntime): int =
  for d in rt.shellScreenOf().decorations:
    if d.kind == ldRevealOverlay:
      inc result

proc onScreen(rt: TuiRuntime; pane: PaneKind): int =
  ## How many regions of the frame the runtime would paint show `pane`.
  ## PLAT-45: read from the frame's own projection rather than from a title
  ## row at column 0 — the shared default puts no pane's title at the left
  ## edge but the Files stack's, and a stacked pane paints a tab strip, not
  ## its title.
  for r in rt.shellScreenOf().projection.regions:
    if r.pane == pane:
      inc result

proc mentionsKey(node: JsonNode; key: string): bool =
  ## Whether `key` appears anywhere in the document, at any depth.
  case node.kind
  of JObject:
    for name, value in node:
      if name == key or value.mentionsKey(key):
        return true
    false
  of JArray:
    for value in node:
      if value.mentionsKey(key):
        return true
    false
  else:
    false

type
  Sandbox = object
    ## One test's private state root and recording, plus the environment
    ## variable that points the product at them.
    root: string
    trace: string

proc newSandbox(tag: string): Sandbox =
  ## A private state root and a private "recording" folder.
  ##
  ## The folder does not have to contain a recording: nothing in the layout
  ## store reads it, and everything that does — `traceFolderProblem`,
  ## `openTuiSession` — is `main.nim`'s and runs before this. What the store
  ## needs of it is a stable, canonicalisable path, which is exactly what the
  ## key is derived from.
  let base = createTempDir("plat6-layout-" & tag & "-", "")
  result = Sandbox(root: base / "state", trace: base / "recording.ct")
  createDir(result.trace)
  putEnv(LayoutDirEnvVar, result.root)

proc allowReading(path: string) =
  ## Put a document's ordinary permissions back.
  ##
  ## **It does nothing when the file is gone, and that is the point.** The case
  ## below removes every permission from a real file, and the defect it grades
  ## DELETES that file — so a restore written as a bare `setFilePermissions`
  ## would raise an `OSError` on the mutated tree, abort the case before its
  ## remaining assertions ran, and take the suite's assertion count down with
  ## it. The mutation would still be killed, but by two cases instead of one,
  ## and "which case saw it" is the whole verdict a mutation arm reports.
  ##
  ## Called from a `finally` as well as from the body, so a case that fails
  ## part way through does not leave an unreadable file for the next run.
  if fileExists(path):
    setFilePermissions(path, {fpUserRead, fpUserWrite})

proc dispose(box: Sandbox) =
  delEnv(LayoutDirEnvVar)
  removeDir(box.root.parentDir)

# ---------------------------------------------------------------------------

suite "PLAT-6: a terminal's arrangement is saved, restored, and never guessed":

  test "ONE document for the terminal product, never keyed by the recording":
    # PLAT-45 DELIVERABLE 8 REPLACED PLAT-6'S KEY RULE. The terminal remembers
    # ITS OWN last layout — one document for the product — because every
    # product now opens with the same panes (the shared default), so an
    # arrangement is a preference about the terminal rather than about one
    # recording's pane set. `app/layout/persistence.nim`'s header, decision 3.
    let box = newSandbox("key")
    try:
      let path = layoutDocumentPath()
      checkpoint("the terminal's document is " & path)
      # DIRECTLY UNDER THE STATE ROOT THE HOST RESOLVES, with its one name.
      ck path.parentDir == box.root
      ck path.extractFilename == LayoutDocumentFileName
      # TWO RECORDINGS, ONE DOCUMENT: a session bound on either names it.
      let a = newBoundRuntime(120, 40)
      discard restoreLayoutForSession(a)
      let b = newBoundRuntime(120, 40)
      discard restoreLayoutForSession(b)
      ck a.layoutDocument == path
      ck b.layoutDocument == path
      # AND NEVER ANOTHER PRODUCT'S FILE: the GPUI window keeps
      # `gpui-layout.json` beside it, and the two names differ.
      ck LayoutDocumentFileName != "gpui-layout.json"
    finally:
      box.dispose()

  test "a docked pane survives a restart, through the product's own `:` prompt":
    # **THE ROW ITSELF.** The arrangement is produced by typing `:dock bottom`
    # into `handleToken` and saved by the same call `main.nim` makes on the way
    # out; a SECOND runtime — a fresh `TuiApp`, a fresh binding, nothing shared
    # — restores it by the same call `main.nim` makes on the way in.
    let box = newSandbox("roundtrip")
    try:
      ck filesUnder(box.root).len == 0

      let first = newBoundRuntime(120, 40)
      let restoredNothing = restoreLayoutForSession(first)
      # A FIRST RUN HAS NOTHING TO SAY, and says nothing.
      ck restoredNothing.status == lrsNoDocument
      ck restoredNothing.message.len == 0
      ck first.layoutDocument == layoutDocumentPath()
      # THE CALL STACK IS THE PANE THIS CASE DOCKS, focused explicitly: since
      # PLAT-45 the ring starts at the shared default's leftmost region (the
      # Files stack), not at the call stack.
      ck first.focus.focusPaneKind(paneCalltrace)
      let docked = first.focusedPaneOf()
      ck docked == paneCalltrace
      ck first.app.layoutBinding.layout.tree.contains(docked)

      discard first.typeLine("dock bottom")
      checkpoint(":dock bottom -> " & first.app.notification)
      ck first.app.layoutBinding.layout.dockedIndex(docked) >= 0
      ck first.app.layoutBinding.userModified
      let saved = persistLayoutForSession(first)
      checkpoint("persist -> " & $saved.outcome & " " & saved.path)
      ck saved.outcome == lpoWritten
      ck saved.message.len == 0
      ck fileExists(layoutDocumentPath())
      # EXACTLY ONE FILE. A `.new` left behind would mean the rename did not
      # happen and the next launch would read a half-written document.
      #
      # **THIS IS THE NEGATIVE HALF AND IT HAS A TWIN ELSEWHERE.** On its own
      # it is trap §4a: an implementation that never staged anything satisfies
      # it completely, and one did — collapsing `layout_store`'s
      # `writeFile(temp, …); moveFile(temp, path)` to a direct write left this
      # case, and the other three PLAT-6 suites, entirely green. The positive
      # twin is `test_layout_persistence_matrix.nim`'s *"DURABILITY: the write
      # is STAGED at `<path>.new` and renamed onto the document"*, which
      # obstructs the staging path and requires the write to FAIL. Arm `M58`.
      ck filesUnder(box.root) ==
        @[LayoutDocumentFileName]

      # THE DOCUMENT ITSELF, before anything reads it back: versioned, with the
      # docked pane in it, and WITHOUT `revealed` (Layout-ViewModel §3.2).
      let doc = parseJson(readFile(layoutDocumentPath()))
      ck doc["version"].getInt == LayoutSchemaVersion
      # The footer's panes, and the docked one after them on the same edge.
      ck doc["docked"].len == sharedDefaultDocked().len + 1
      ck doc["docked"][^1]["pane"].getStr == $docked
      ck doc["docked"][^1]["edge"].getStr == $leBottom
      ck not doc.mentionsKey("revealed")
      # …and the positive twin for that scan, through the same predicate: a key
      # the document DOES carry is found, so `not mentionsKey` is a measurement
      # rather than a walk that reaches nothing.
      ck doc.mentionsKey("docked")
      ck doc.mentionsKey("pane")

      # ---- THE SECOND SESSION -------------------------------------------
      let second = newBoundRuntime(120, 40)
      ck second.app.layoutBinding.layout.tree.contains(docked)
      ck second.stripsOnScreen() == FooterStrips
      ck second.onScreen(paneCalltrace) == 1
      let report = restoreLayoutForSession(second)
      checkpoint("restore -> " & $report.status & " | " & report.message)
      ck report.status == lrsRestored
      ck report.kind.len == 0
      ck report.message.contains(layoutDocumentPath())
      # THE MODEL: the pane is docked, exactly as the first session left it.
      ck second.app.layoutBinding.layout.dockedIndex(docked) >= 0
      ck not second.app.layoutBinding.layout.tree.contains(docked)
      ck second.app.layoutBinding.layout.dockedAt(leBottom).len ==
         sharedDefaultDocked().len + 1
      # THE SCREEN: the strip is there — the footer's, the docked pane now
      # one of its labels — and the pane's own title row is gone.
      ck second.stripsOnScreen() == 1
      var labelled = false
      for strip in second.shellScreenOf().geometry.strips:
        for slot in strip.slots:
          if slot.pane == docked: labelled = true
      ck labelled
      ck second.onScreen(paneCalltrace) == 0
      # `revealed` IS NOT PERSISTED: no overlay is open and no gesture is in
      # flight, whatever the previous session was doing when it exited.
      ck second.overlaysOnScreen() == 0
      ck second.app.layoutBinding.interaction.kind == ikNone
      # THE FOCUS RING WAS REBUILT from the restored arrangement, so `Tab`
      # cannot offer the pane that is no longer on screen.
      ck second.offersPane(docked) == 0
      ck second.focusedPaneOf() != docked
      ck second.app.layoutBinding.focus == second.focusedPaneOf()
      # THE TWO SESSIONS AGREE, compared as the document rather than as prose.
      ck $second.app.layoutBinding.saveDocument() ==
        $first.app.layoutBinding.saveDocument()
    finally:
      box.dispose()

  test "a restored arrangement freezes the responsive profile":
    # PLAT-6 decided a user modification freezes the profile. **A RESTORED
    # DOCUMENT IS A USER MODIFICATION**, made in a previous session, and that is
    # a decision rather than an accident of `restoreDocument`'s implementation —
    # see `app/layout/persistence.nim`'s header.
    let box = newSandbox("freeze")
    try:
      let first = newBoundRuntime(120, 40)
      discard restoreLayoutForSession(first)
      discard first.typeLine("dock bottom")
      ck persistLayoutForSession(first).outcome == lpoWritten

      let second = newBoundRuntime(120, 40)
      ck restoreLayoutForSession(second).status == lrsRestored
      ck second.app.layoutBinding.userModified
      ck second.app.layoutBinding.profile == lpStandard
      let mine = $second.app.layoutBinding.saveDocument()
      second.resize(200, 60)
      checkpoint("after a resize the profile is " &
                 $second.app.layoutBinding.profile)
      # The profile TRACKS the size — the status bar names it — and the TREE is
      # the user's.
      ck second.app.layoutBinding.profile == selectProfile(200, 60)
      ck $second.app.layoutBinding.saveDocument() == mine
      ck second.app.layoutBinding.layout.dockedAt(leBottom).len ==
         sharedDefaultDocked().len + 1

      # THE NEGATIVE TWIN, through the same code path: a session that restored
      # NOTHING re-flows, so the assertion above is about the freeze rather than
      # about a `resize` that never rebuilds anything.
      # One document for the product (PLAT-45), so "restored nothing" means
      # the document is gone — removed here, as `:reset-layout` would.
      removeFile(layoutDocumentPath())
      let untouched = newBoundRuntime(120, 40)
      discard restoreLayoutForSession(untouched)
      ck not untouched.app.layoutBinding.userModified
      let before = $untouched.app.layoutBinding.saveDocument()
      untouched.resize(200, 60)
      ck untouched.app.layoutBinding.profile == selectProfile(200, 60)
      ck $untouched.app.layoutBinding.saveDocument() != before
    finally:
      box.dispose()

  test "an unreadable document is reported BY KIND and is never overwritten":
    # **THE ARM THAT MATTERS MOST.** `layout_model.PaneKind`'s design note says
    # an unrepresentable state must be a typed, reportable error and never a
    # silently blank region; a restore that quietly fell back to the profile
    # default after failing to read a document is that failure wearing different
    # clothes. Four ways a document can be unreadable, each named, each leaving
    # the file exactly as it was found.
    var armsChecked = 0
    for arm in [
        ("corrupt bytes", "{not json at all", NotJsonKind),
        ("an empty file", "   \n  ", EmptyDocumentKind),
        ("a schema version from a NEWER build",
         """{"version": 99, "layout": {"kind": "pane", "pane": "editor"},
             "docked": []}""", $ldeUnknownVersion),
        ("a pane this build does not have",
         """{"version": 2, "layout": {"kind": "pane", "pane": "holodeck"},
             "docked": []}""", $ldeUnknownPane)]:
      inc armsChecked
      let box = newSandbox("bad")
      try:
        createDir(layoutDocumentPath().parentDir)
        writeFile(layoutDocumentPath(), arm[1])
        let planted = readFile(layoutDocumentPath())

        let rt = newBoundRuntime(120, 40)
        let report = restoreLayoutForSession(rt)
        checkpoint(arm[0] & " -> " & $report.status & " [" & report.kind &
                   "] " & report.message)
        ck report.status == lrsUnreadable
        # THE KIND IS A VALUE, not a substring of prose.
        ck report.kind == arm[2]
        # …and the message LEADS with it, because `status_bar.statusBarText`
        # fits the notification to the columns that are left and truncates the
        # tail: a diagnosis behind a 90-character path is a warning the user
        # cannot see.
        ck report.message.startsWith("saved layout ignored (" & arm[2] & ")")
        ck report.message.contains(layoutDocumentPath())
        # THE SESSION IS USABLE, on the profile's own arrangement.
        ck rt.app.layoutBinding.layout.tree.contains(paneCalltrace)
        ck rt.stripsOnScreen() == FooterStrips
        ck rt.onScreen(paneCalltrace) == 1
        # AND THE DOCUMENT IS QUARANTINED. Overwriting a document written by a
        # NEWER build would destroy a user's arrangement because they opened an
        # older binary once, which is the whole reason the schema chain refuses
        # forward rather than guessing.
        ck rt.layoutDocumentQuarantined
        let persisted = persistLayoutForSession(rt)
        ck persisted.outcome == lpoQuarantined
        ck readFile(layoutDocumentPath()) == planted
        ck filesUnder(box.root) ==
          @[LayoutDocumentFileName]
      finally:
        box.dispose()
    checkpoint("unreadable-document arms: " & $armsChecked)
    ck armsChecked == 4

    # THE POSITIVE TWIN, through the SAME two calls: a document this build CAN
    # read is adopted and IS rewritten on the way out. Without it, every
    # assertion above is satisfied by a store that refuses everything.
    let box = newSandbox("good")
    try:
      let first = newBoundRuntime(120, 40)
      discard restoreLayoutForSession(first)
      discard first.typeLine("dock right")
      ck persistLayoutForSession(first).outcome == lpoWritten
      let written = readFile(layoutDocumentPath())

      let second = newBoundRuntime(120, 40)
      let report = restoreLayoutForSession(second)
      ck report.status == lrsRestored
      ck not second.layoutDocumentQuarantined
      discard second.typeLine("dock top")
      let rewritten = persistLayoutForSession(second)
      ck rewritten.outcome == lpoWritten
      ck readFile(layoutDocumentPath()) != written
      # The restored pane is still docked right AND the second session's own
      # gesture is in the document too, so what was rewritten is the union
      # rather than a fresh default.
      var edges: seq[string] = @[]
      for entry in parseJson(readFile(layoutDocumentPath()))["docked"]:
        edges.add entry["edge"].getStr
      edges.sort()
      checkpoint("after a second session's gesture the edges are " & $edges)
      # The footer's four bottom docks (PLAT-48's shared default) are in
      # both documents, beside the two sessions' gestures.
      var want: seq[string] = @[]
      for d in sharedDefaultDocked(): want.add $d.edge
      want.add $leRight
      want.add $leTop
      want.sort()
      ck edges == want
    finally:
      box.dispose()

  test "a document that will not OPEN is quarantined and survives byte-identical":
    # **THE ARM ONLY `runtime.markLayoutDocumentUnreadable` DEFENDS.** Every
    # other way a document can be unreadable goes through
    # `adoptLayoutDocument`, which sets the quarantine flag itself; a file that
    # will not open never reaches the decoder, so `host/layout_store.nim` has to
    # set the flag by hand — and that one call is the only thing standing
    # between a transient `EACCES` and a DELETED arrangement.
    #
    # Measured, with the call neutered: the user is still TOLD
    # (`kind='UnreadableFile'`), the session is still usable — and
    # `quarantined` is false, so the persist plan is `remove` and the exit
    # DELETES a document that was never even opened. The user loses an
    # arrangement they spent a session building because the file was busy for a
    # moment. That is why this case asserts the FILE rather than the report.
    #
    # THE CONDITION IS REPRODUCED, NOT INJECTED. A stub that made `readFile`
    # raise would grade this module against a fake; a real file with its
    # permissions removed is the failure as it actually arrives, and it is the
    # only way the `except CatchableError` arm in `restoreLayoutForSession` is
    # entered by the thing it was written for.
    let box = newSandbox("eacces")
    let doc = layoutDocumentPath()
    createDir(doc.parentDir)
    # A document THIS BUILD CAN READ. The permission is the only thing wrong
    # with it, which is what makes the failure transient and the deletion
    # expensive — and it is what lets the positive twin at the bottom of this
    # case run against the very same bytes.
    let planted = """{"version": 2,
  "layout": {"kind": "pane", "pane": "calltrace"},
  "docked": []}
"""
    writeFile(doc, planted)
    try:
      setFilePermissions(doc, {})
      try:
        # THE PRECONDITION, MEASURED RATHER THAN ASSUMED. `chmod 000` does not
        # deny root anything, and some filesystems do not enforce permissions
        # at all. On such a host this case would read the file, restore it
        # happily, and report `[OK]` over a property it never reached — the
        # silent self-pass shape exactly.
        var denied = false
        try:
          discard readFile(doc)
        except CatchableError:
          denied = true
        if not denied:
          echo UnreadablePreconditionBanner
          checkpoint(UnreadablePreconditionBanner)
          unreadableFileArmRan = false
          skip()
        else:
          let rt = newBoundRuntime(120, 40)
          let report = restoreLayoutForSession(rt)
          checkpoint("restore -> " & $report.status & " [" & report.kind &
                     "] " & report.message)
          # THE USER IS TOLD, in the same vocabulary the four decoder arms use
          # — `UnreadableFile` is a kind beside `NotJson` and `UnknownVersion`
          # rather than a second, differently-worded failure.
          ck report.status == lrsUnreadable
          ck report.kind == UnreadableFileKind
          ck report.message.startsWith(
            "saved layout ignored (" & UnreadableFileKind & ")")
          ck report.message.contains(doc)
          # THE SESSION IS USABLE, on the profile's own arrangement.
          ck rt.app.layoutBinding.layout.tree.contains(paneCalltrace)
          ck rt.stripsOnScreen() == FooterStrips
          ck rt.onScreen(paneCalltrace) == 1
          # THE FLAG NOTHING ELSE ON THIS PATH SETS, and the plan that follows
          # from it. Asserted as two facts because `markLayoutDocumentUnreadable`
          # sets the first and `layoutPersistPlan` reads it: a defect in either
          # half reaches the file below, and only one of them is this call.
          ck rt.layoutDocumentQuarantined
          ck rt.layoutPersistPlanOf().intent == lpiQuarantine
          let persisted = persistLayoutForSession(rt)
          checkpoint("persist -> " & $persisted.outcome)
          ck persisted.outcome == lpoQuarantined

          # **THE PROPERTY THAT MATTERS: THE DOCUMENT IS STILL THERE, BYTE FOR
          # BYTE.** The header's promise is "AND THE DOCUMENT IS LEFT ALONE",
          # and this is that sentence as a measurement rather than as prose.
          ck fileExists(doc)
          ck filesUnder(box.root) ==
            @[doc.extractFilename]
          allowReading(doc)
          let survived = if fileExists(doc): readFile(doc) else: ""
          ck survived == planted

          # THE POSITIVE TWIN, THROUGH THE SAME TWO CALLS AND THE SAME FILE.
          # Without it, every assertion above is also satisfied by a store that
          # refuses this particular document for some reason of its own: the
          # permission is now back and NOTHING else changed, so the same path
          # RESTORES and does NOT quarantine. That is what says the arm above is
          # about the open failing.
          let after = newBoundRuntime(120, 40)
          let good = restoreLayoutForSession(after)
          checkpoint("with the permission back, restore -> " & $good.status)
          ck good.status == lrsRestored
          ck not after.layoutDocumentQuarantined
      finally:
        allowReading(doc)
    finally:
      box.dispose()

  test "no gesture, no document — and `:reset-layout` deletes a stale one":
    # THE OTHER HALF OF THE FREEZE DECISION. Persisting a profile DEFAULT would
    # freeze the profile on the next launch, so opening a recording once in an
    # 80x24 terminal would pin the Compact tree on a 200x60 one for ever without
    # the user having touched anything.
    let box = newSandbox("reset")
    try:
      # One document for the product (PLAT-45), so "restored nothing" means
      # the document is gone — removed here, as `:reset-layout` would.
      removeFile(layoutDocumentPath())
      let untouched = newBoundRuntime(120, 40)
      discard restoreLayoutForSession(untouched)
      ck not untouched.app.layoutBinding.userModified
      let nothing = persistLayoutForSession(untouched)
      checkpoint("an untouched session persists as " & $nothing.outcome)
      ck nothing.outcome == lpoRemoved
      ck not fileExists(layoutDocumentPath())
      ck filesUnder(box.root).len == 0

      # Now rearrange, save, and reset: the explicit way back reaches the DISK,
      # so the next launch cannot restore an arrangement the user abandoned.
      let rt = newBoundRuntime(120, 40)
      discard restoreLayoutForSession(rt)
      discard rt.typeLine("dock bottom")
      ck persistLayoutForSession(rt).outcome == lpoWritten
      ck fileExists(layoutDocumentPath())

      let after = newBoundRuntime(120, 40)
      ck restoreLayoutForSession(after).status == lrsRestored
      discard after.typeLine("reset-layout")
      checkpoint(":reset-layout -> " & after.app.notification)
      ck not after.app.layoutBinding.userModified
      let removed = persistLayoutForSession(after)
      ck removed.outcome == lpoRemoved
      ck not fileExists(layoutDocumentPath())
      ck filesUnder(box.root).len == 0

      # …and a THIRD launch is on the profile's own arrangement again.
      let fresh = newBoundRuntime(120, 40)
      ck restoreLayoutForSession(fresh).status == lrsNoDocument
      ck fresh.app.layoutBinding.layout.tree.contains(paneCalltrace)
      ck fresh.stripsOnScreen() == FooterStrips
    finally:
      box.dispose()

  test "WITH NO BINDING nothing is read and nothing is written":
    # Since PLAT-45 the shipped binary always enables the binding, so this is
    # no longer the flag-off arm; it is the guard that keeps a runtime a host
    # built WITHOUT one (a Tier-1 host, `--headless`) off the disk. A document
    # is planted at exactly the path a bound session would use, and an unbound
    # runtime neither reads it nor writes it — and never computes the path, so
    # the state directory is not touched even by a `stat`.
    let box = newSandbox("off")
    try:
      let source = newBoundRuntime(120, 40)
      discard restoreLayoutForSession(source)
      discard source.typeLine("dock bottom")
      ck persistLayoutForSession(source).outcome == lpoWritten
      let planted = readFile(layoutDocumentPath())
      let plantedFiles = filesUnder(box.root)
      ck plantedFiles.len == 1

      var sessionsChecked = 0
      for size in [(80, 24), (120, 40), (200, 60)]:
        inc sessionsChecked
        let rt = newRuntime(size[0], size[1])
        ck not rt.layoutBindingEnabled()
        ck not rt.layoutPersistenceEnabled()
        let report = restoreLayoutForSession(rt)
        checkpoint("with no binding, restore -> " & $report.status &
                   " path '" & report.path & "'")
        ck report.status == lrsNoDocument
        ck report.message.len == 0
        # NO PATH IS EVEN COMPUTED, which is the stronger statement.
        ck report.path.len == 0
        ck rt.layoutDocument.len == 0
        let persisted = persistLayoutForSession(rt)
        ck persisted.outcome == lpoDisabled
        ck persisted.path.len == 0
        # The screen is the one a session with no binding has always painted:
        # the shared default, where the call stack is a region of its own —
        # except at 80x24, where the source pane's minimum folds it into a tab
        # of the Variables stack (PLAT-45's fold), and it paints no region;
        # and (PLAT-48) the shared default's footer strip, which an unbound
        # session paints as the bound one does.
        ck rt.stripsOnScreen() == FooterStrips
        ck rt.onScreen(paneCalltrace) == (if size[0] >= 120: 1 else: 0)
      ck sessionsChecked == 3
      # NOT ONE BYTE MOVED, and nothing was created beside it.
      ck readFile(layoutDocumentPath()) == planted
      ck filesUnder(box.root) == plantedFiles
    finally:
      box.dispose()

  whenEveryTestRan "assertion count":
    checkpoint("CHECKS: " & $countedAssertions)
    echo "CHECKS: ", countedAssertions
    # ONE BRANCH, AND IT IS NOT A RELAXATION. The expected number is still
    # exact; what moves is which of two exact numbers applies, and the only
    # thing that may move it is the permission probe above, which announces
    # itself twice on the way past.
    if unreadableFileArmRan:
      check countedAssertions == ExpectedAssertions
    else:
      echo UnreadablePreconditionBanner
      checkpoint(UnreadablePreconditionBanner)
      check countedAssertions ==
        ExpectedAssertions - UnreadableFileArmAssertions
