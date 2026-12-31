## test_ci_log_editor.nim — the terminal's CI pane opens a run's log, and one
## process's log, as a READ-ONLY document in Edit mode's editor, as the
## desktop's CI panel opens them in a read-only tab of its editor area
## (`ui/ci_panel.openCiLogEditorTab`, `Content.CiLog`).
##
## Driven through the product's runtime and host: the window's `CiSource`
## (`host/ci_host_source`) over the real `NativeCiHost`, which runs a
## stand-in `ct` as a child process (the shapes `test_native_ci_host` pins),
## and the pane's acts handed in through `TuiRuntime.actOnCi` — the one route
## a press on a row and Enter on the selected row both take.
##
##   * "Open run log" opens `ct-ci://run/<id>/log` in the editor, focused, with
##     the log's lines as plain text; a keystroke does not change it, and `:w`
##     writes nothing;
##   * a process row opens `ct-ci://run/<id>/process/<pid>/log`, that
##     process's lines only;
##   * a log opened before its lines arrived is re-filled when they do,
##     without being opened twice;
##   * `editor.toggle-read-only` (`Ctrl+E`) refuses a CI log, which stays
##     read-only; typing, Backspace and Delete on it say why they did
##     nothing; and Run's write-first writes nothing for it;
##   * no operation of the editor's vocabulary, run by name, changes a CI
##     log, and each one that would have edited it says why it did not;
##   * `:e!` refuses a CI log; a closed log is forgotten, and *Reopen File*
##     passes over it to the newest closed real file, as the desktop's Reopen
##     reopens editor tabs only;
##   * in Debug mode, whose editor draws the recording's source, nothing is
##     opened and the status line says where the log opens.
##
## Apart from these, one case drives `EditSession.refreshVirtualReadOnly`
## directly, the call the host's re-fill makes: a re-fill keeps the caret and
## the selection, clamped to the new text.
##
## Native and POSIX only: the host starts `ct` through `/bin/sh`.

when defined(posix) and not defined(js):
  import std/[os, strutils, tempfiles, times, unittest]
  from std/posix import nil

  import ../../../common/assertion_tally
  import ../../viewmodel/editing_core
  import ../../viewmodel/editor/operations

  import codetracer_embed

  import ../app/runtime
  import ../app/tui_app
  import ../app/edit_binding
  import ../app/theme/capabilities
  import ../app/views/shell
  import ../app/views/ci_panel_pane
  import ../host/ci_host_source
  import ../../test_support/ct_ci_declared_flags

  # One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
  # spelling as a RUNTIME assertion count.
  const ExpectedAssertions = 84

  var countedAssertions = 0

  template ck(condition: untyped) =
    inc countedAssertions
    check condition

  template rq(condition: untyped) =
    ## `ck` for a value the rest of the test reads: stop when it is missing.
    inc countedAssertions
    require condition

  const
    Cols = 160
    Rows = 40
    RunId = "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60"
    Pid = 4242
    RunLogUri = "ct-ci://run/" & RunId & "/log"
    ProcessLogUri = "ct-ci://run/" & RunId & "/process/" & $Pid & "/log"
    RealFile = "notes.txt"
    RealFileText = "a real file\n"
    ProcessLogText = "collected 3 items\nAssertionError: 100.01 != 100.00"
    RunLogText = "setup done\n" & ProcessLogText & "\nworker started"
    WhoamiJson = """{
  "authenticated": true, "source": "mcl-env", "profile": "default",
  "baseUrl": "http://127.0.0.1:8787", "userId": "u-1",
  "email": "dev@example.test", "displayName": "Dev Example",
  "authScheme": "bearer",
  "tenants": [{"tenantId": "0193a6f2-0000-7000-8000-000000000001",
               "slug": "orbit", "displayName": "Orbit", "role": "admin"}]
}"""
    RunsJson = """{
  "tenantId": "0193a6f2-0000-7000-8000-000000000001",
  "totalCount": 1, "page": 1, "pageSize": 50,
  "items": [{
    "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
    "tenantId": "0193a6f2-0000-7000-8000-000000000001",
    "projectId": "p-1", "sequenceNumber": 142, "status": "Failed",
    "repositoryUrl": "https://git.example.test/orbit/ledger",
    "headCommitSha": "9f2c1e7a4b", "baseCommitSha": "",
    "branchName": "fix/fee-rounding", "label": "pytest",
    "processMonitoring": true, "osInfo": "", "cpuModel": "",
    "queuedAt": "2026-12-19T00:10:00Z", "startedAt": "2026-12-19T00:10:01Z",
    "finishedAt": "2026-12-19T00:10:42Z", "durationSeconds": 41,
    "exitCode": 1}]
}"""
    ProcessesJson = """{
  "totalProcesses": 1,
  "roots": [{"process": {"pid": 4242, "parentPid": 1,
             "binaryPath": "/usr/bin/python3",
             "commandLine": "python3 -m pytest tests/test_fees.py",
             "exitCode": 1},
             "children": []}]
}"""
    TracesJson = """{
  "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
  "traces": []
}"""
    LogsJson = """{
  "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
  "chunks": [{"sequence": 1, "lines": [
    {"ts": "t0", "stream": "stdout", "text": "setup done"},
    {"ts": "t1", "stream": "stdout", "text": "collected 3 items", "pid": 4242},
    {"ts": "t2", "stream": "stderr", "text": "\u001b[31mAssertionError: 100.01 != 100.00\u001b[0m", "pid": 4242},
    {"ts": "t3", "stream": "stdout", "text": "worker started", "pid": 5151}]}],
  "nextSequence": 1, "isFinal": true
}"""

  proc heredoc(json: string): string =
    "cat <<'CT_FAKE_JSON'\n" & json & "\nCT_FAKE_JSON\n"

  proc fakeCtScript(): string =
    ## `ct ci --json [--org=…] <sub> …`, answered from the shapes above. It
    ## refuses every subcommand and flag `ct`'s description does not declare.
    "#!/bin/sh\n" &
    shellCtCiCheck() &
    "shift\n" &
    "check_ct_ci \"$@\"\n" &
    "case \"$sub\" in\n" &
    "  whoami)\n" & heredoc(WhoamiJson) & "  ;;\n" &
    "  runs)\n" & heredoc(RunsJson) & "  ;;\n" &
    "  processes)\n" & heredoc(ProcessesJson) & "  ;;\n" &
    "  traces)\n" & heredoc(TracesJson) & "  ;;\n" &
    "  logs)\n" & heredoc(LogsJson) & "  ;;\n" &
    "  *) echo '{\"error\": \"unknown subcommand\"}'; exit 1 ;;\n" &
    "esac\n"

  proc caps(): TerminalCapabilities =
    resolveCapabilities(
      initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                      lang = "en_US.UTF-8"),
      initCapabilityFlags())

  type
    Session = ref object
      rt: TuiRuntime
      src: CiSource
      dir: string
      homeBefore: string
      writes: int
      reads: int

  proc open(product = pmEdit): Session =
    ## A window wired as `main.nim` wires it: a project reader and writer
    ## (counted) and the CI source over the stand-in `ct`.
    let s = Session(homeBefore: getEnv("CODETRACER_HOME"))
    s.dir = expandFilename(createTempDir("ct-ci-log-editor-", ""))
    doAssert posix.chmod(s.dir.cstring, posix.Mode(0o700)) == 0
    putEnv("CODETRACER_HOME", s.dir / "home")
    let ct = s.dir / "fake-ct"
    writeFile(ct, fakeCtScript())
    setFilePermissions(ct, {fpUserRead, fpUserWrite, fpUserExec})
    let app = newTuiApp()
    app.projectRoot = s.dir / "project"
    createDir(app.projectRoot)
    app.modes = initModeRegister(product)
    s.rt = newTuiRuntime(app, caps(), Cols, Rows)
    discard s.rt.enableLayoutBinding()
    s.rt.editServices.readFile = proc(relative: string): EditReadResult =
      inc s.reads
      if relative == RealFile:
        EditReadResult(ok: true, text: RealFileText)
      else:
        EditReadResult(ok: false, message: relative & ": no such file")
    s.rt.editServices.writeFile = proc(relative, text: string): EditWriteResult =
      inc s.writes
      EditWriteResult(ok: true)
    let dir = s.dir
    s.src = newCiSource(s.rt,
      ctBinary = proc(): string = ct,
      resolveFolder = proc(id: string): string = dir / ("resolved-" & id),
      openFolder = proc(recordingId, folder: string): string = "")
    s

  proc close(s: Session) =
    s.src.close()
    if s.homeBefore.len > 0: putEnv("CODETRACER_HOME", s.homeBefore)
    else: delEnv("CODETRACER_HOME")
    try: removeDir(s.dir) except CatchableError: discard

  proc settle(s: Session) =
    ## The loop's ticks until every `ct ci` command in flight has answered.
    discard s.src.tick(s.rt)
    let deadline = epochTime() + 15.0
    while s.src.host.running and epochTime() < deadline:
      sleep(20)
      discard s.src.tick(s.rt)
    discard s.src.tick(s.rt)

  proc rowIndex(s: Session; id: string): int =
    for i, row in s.rt.app.ci.rows:
      if row.id == id:
        return i
    -1

  proc activate(s: Session; id: string): CiActResult =
    ## The row `id` acted on, as a press on it or Enter on it acts.
    let at = s.rowIndex(id)
    doAssert at >= 0, "no CI row " & id
    var outcome: RuntimeOutcome
    s.rt.actOnCi(CiAct(kind: ciaActivate, index: at, rowId: id), outcome)

  proc omnibox(s: Session; line: string) =
    ## `line` typed into the omnibox (`Ctrl+P`) and accepted.
    discard s.rt.handleToken("\x10", 0)
    for ch in line:
      discard s.rt.handleToken($ch, 0)
    discard s.rt.handleToken("\r", 0)

  proc menu(s: Session; action: string) =
    var outcome: RuntimeOutcome
    s.rt.runMenuAction(action, outcome)

  proc active(s: Session): EditBuffer =
    if s.rt.app.editSession.isNil: nil
    else: s.rt.app.editSession.activeBuffer()

  proc loaded(): Session =
    ## A window whose CI pane lists the run, expanded and its details read.
    result = open()
    result.src.refresh(result.rt)
    result.settle()
    discard result.activate("run:" & RunId)
    result.settle()

  proc focusCi(s: Session): bool =
    ## The CI pane's tab brought forward and focused, as a press on it does.
    ## Whether the CI pane now has the focus.
    s.rt.showVisualPane(paneCi)
    discard s.rt.focus.focusPaneKind(paneCi)
    s.rt.focus.focusedPane() == (true, paneCi)

  proc runLogOpened(): Session =
    ## `loaded`, with the run's log opened in the editor from the focused
    ## CI pane.
    result = loaded()
    doAssert result.focusCi(), "the CI pane could not be focused"
    discard result.activate("log:" & RunId)

  suite "the terminal's CI pane opens CI logs in the editor, read-only":

    test "Open run log: the run's log in the editor, read-only, never written":
      let s = loaded()
      rq s.rowIndex("log:" & RunId) >= 0
      rq s.focusCi()                         # the focus starts on the CI pane
      let res = s.activate("log:" & RunId)
      ck res.note == ""
      let buf = s.active()
      rq not buf.isNil
      ck buf.path == RunLogUri
      ck buf.text == RunLogText              # plain text: no ANSI codes
      ck buf.readOnly
      ck buf.doc.isReadOnly
      ck s.rt.focus.focusedPane() == (true, paneEditor)
      discard s.rt.handleToken("X", 0)       # typed into the focused editor
      ck s.active().text == RunLogText
      ck not s.active().isDirty
      s.omnibox(":w")
      ck s.writes == 0
      s.close()

    test "a process row: that process's lines only":
      let s = loaded()
      rq s.rowIndex("proc:" & RunId & ":" & $Pid) >= 0
      discard s.activate("proc:" & RunId & ":" & $Pid)
      let buf = s.active()
      rq not buf.isNil
      ck buf.path == ProcessLogUri
      ck buf.text == ProcessLogText          # no pid-less line, no pid 5151
      ck buf.doc.isReadOnly
      s.close()

    test "a log opened before its lines arrived is re-filled when they do":
      let s = open()
      s.src.refresh(s.rt)
      s.settle()
      discard s.activate("run:" & RunId)     # its details asked for ...
      discard s.activate("log:" & RunId)     # ... and the log opened at once
      rq not s.active().isNil
      ck s.active().path == RunLogUri
      ck s.active().text == ""               # nothing has arrived yet
      s.settle()                             # the lines arrive
      ck s.active().text == RunLogText
      ck s.active().doc.isReadOnly
      ck s.rt.app.editSession.buffers.len == 1
      s.close()

    test "Ctrl+E refuses a CI log; Run's write-first writes nothing for it":
      let s = runLogOpened()
      rq not s.active().isNil
      ck s.rt.focus.focusedPane() == (true, paneEditor)
      discard s.rt.handleToken("\x05", 0)    # Ctrl+E: editor.toggle-read-only
      ck s.active().doc.isReadOnly
      ck s.active().readOnly
      ck VirtualDocumentReadOnlyReason in s.rt.app.notification
      # A KEY: no editing row is bound on a read-only document (the bases'
      # editing rows want `!editorReadOnly`), and a read-only editor is no
      # text input, so a typed character, Backspace and Delete resolve to
      # nothing. Each still says why (`readOnlyKeyRefusal`). Down, which
      # would not have edited, says nothing of it.
      s.active().moveCaretTo(0, 3)
      for key in ["X", "\x7f", "\e[3~"]:
        s.rt.app.notification = ""
        discard s.rt.handleToken(key, 0)
        ck s.active().text == RunLogText
        ck s.rt.app.notification == VirtualDocumentReadOnlyReason
      s.rt.app.notification = ""
      discard s.rt.handleToken("\e[B", 0)
      ck s.rt.app.notification == ""
      # An editing operation run BY NAME is refused by the filter and says
      # why, and not "Ctrl+E makes it writable" (`runEditorOperation`'s note).
      s.active().moveCaretTo(0, 3)
      s.rt.app.notification = ""
      discard s.rt.runNamedOperation("delete-char-backward", "", 0)
      ck s.active().text == RunLogText
      ck s.rt.app.notification == VirtualDocumentReadOnlyReason
      # Even a document whose filter was taken off another way is no file:
      # Run writes every buffer with unsaved changes first, never this one.
      s.active().doc.setReadOnly(false)
      discard s.rt.handleToken("X", 0)
      ck s.active().isDirty
      ck s.rt.writeBuffersForRun() == ""
      ck s.writes == 0
      s.close()

    test "no editing operation run by name changes a CI log, and each says why":
      # The whole vocabulary, by name, on the read-only log. Whether a name
      # would have edited is asked of an independent oracle: a WRITABLE copy
      # of the log's document, before the run, through the core's other named
      # door (`applyNamed`, `applyOperation` directly; the runtime asks
      # `applyResolution`). A copy shares nothing it could write
      # (`SharedText` is never written).
      let s = runLogOpened()
      rq not s.active().isNil
      var changed, silent, noisy, raised: seq[string]
      var edits = 0
      for op in operations():
        s.active().moveCaretTo(1, 3)
        var probe = s.active().doc
        probe.setReadOnly(false)
        var wouldEdit = false
        try:
          discard probe.applyNamed(op.name, OpArgs(), 0)
          wouldEdit = probe.text != RunLogText
        except CatchableError:
          discard
        s.rt.app.notification = ""
        try:
          discard s.rt.runNamedOperation(op.name, "", 0)
        except CatchableError:
          raised.add op.name
        if s.active().text != RunLogText:
          changed.add op.name
        if wouldEdit:
          inc edits
          if s.rt.app.notification != VirtualDocumentReadOnlyReason:
            silent.add op.name
        elif s.rt.app.notification == VirtualDocumentReadOnlyReason and
             op.name notin ["save", "save-all"]:
          # A write is refused with the same sentence (`writeBuffers`: a CI
          # log has no file), and changes no text.
          noisy.add op.name
      checkpoint("changed: " & $changed)
      checkpoint("refused without the reason: " & $silent)
      checkpoint("raised: " & $raised)
      checkpoint("the reason without an edit: " & $noisy)
      ck changed.len == 0
      ck silent.len == 0
      ck noisy.len == 0
      ck raised.len == 0
      # Not vacuous: the sweep reached the editing operations.
      ck edits >= 20
      ck s.writes == 0
      s.close()

    test ":e! refuses a CI log; a closed log is forgotten, never reopened":
      let s = runLogOpened()
      rq not s.active().isNil
      s.omnibox(":e!")
      ck s.rt.app.notification == VirtualDocumentReadOnlyReason
      ck s.reads == 0
      ck s.src.openLogs.len == 1
      s.menu("closeTab")
      ck not s.rt.isDocumentOpen(RunLogUri)
      # Only the log was closed, and Reopen passes over a log.
      ck s.rt.menuRouteOf("reopenTab").reason == NoClosedFileReason
      s.menu("reopenTab")
      ck not s.rt.isDocumentOpen(RunLogUri)
      ck s.reads == 0
      s.src.refresh(s.rt)                    # a later answer re-fills ...
      s.settle()
      ck s.src.openLogs.len == 0             # ... nothing: the log is gone
      ck not s.rt.isDocumentOpen(RunLogUri)
      s.close()

    test "a real file made read-only by Ctrl+E: a key says how to undo it":
      # The other sentence of the same refusal: a document that is
      # read-only only until Ctrl+E (as the Debug-mode editor is), not a
      # CI log.
      let s = loaded()
      ck s.rt.openWorkingFileAt(s.rt.app.projectRoot / RealFile, 1, 0) == ""
      rq s.active().path == RealFile
      discard s.rt.handleToken("\x05", 0)    # Ctrl+E: read-only
      ck s.active().doc.isReadOnly
      ck not s.active().readOnly             # not a virtual document
      s.active().moveCaretTo(0, 3)
      s.rt.app.notification = ""
      discard s.rt.handleToken("\x7f", 0)    # Backspace
      ck s.active().text == RealFileText
      ck s.rt.app.notification ==
         "the editor is read-only — Ctrl+E makes it writable"
      ck s.writes == 0
      s.close()

    test "Reopen File reopens the newest closed real file, past a closed log":
      let s = loaded()
      ck s.rt.openWorkingFileAt(s.rt.app.projectRoot / RealFile, 1, 0) == ""
      ck s.active().path == RealFile
      s.menu("closeTab")                     # the real file closed ...
      ck not s.rt.isDocumentOpen(RealFile)
      discard s.activate("log:" & RunId)
      ck s.active().path == RunLogUri
      s.menu("closeTab")                     # ... then the log
      ck s.rt.menuRouteOf("reopenTab").reason == ""
      s.menu("reopenTab")
      rq not s.active().isNil
      ck s.active().path == RealFile
      ck s.active().text == RealFileText
      ck not s.rt.isDocumentOpen(RunLogUri)
      s.close()

    test "a re-fill keeps the caret and the selection, clamped":
      let s = newEditSession(bkCua, TerminalLegacyDelivery)
      discard s.openVirtualReadOnly(RunLogUri, "abc\ndefgh")
      let buf = s.activeBuffer()
      rq not buf.isNil
      buf.moveCaretTo(0, 1)
      buf.doc.extendSelectionTo(1, 3)
      let before = buf.selectedCells
      ck s.refreshVirtualReadOnly(RunLogUri, "abc\ndefgh\nmore")
      ck s.activeBuffer().selectedCells == before
      ck s.activeBuffer().caretLine == 2 and s.activeBuffer().caretColumn == 3
      ck s.activeBuffer().doc.isReadOnly
      ck s.refreshVirtualReadOnly(RunLogUri, "ab")
      ck s.activeBuffer().caretLine == 1 and s.activeBuffer().caretColumn == 2
      ck not s.refreshVirtualReadOnly(RunLogUri, "ab")   # unchanged: no-op

    test "Debug mode: nothing opened or remembered; the reason names the key":
      let s = open(pmDebug)
      s.src.refresh(s.rt)
      s.settle()
      discard s.activate("run:" & RunId)
      s.settle()
      let res = s.activate("log:" & RunId)
      ck res.note == CiLogNeedsEditModeReason
      ck s.rt.app.editSession.isNil or
         s.rt.app.editSession.indexOfPath(RunLogUri) < 0
      ck s.src.openLogs.len == 0
      s.close()

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
