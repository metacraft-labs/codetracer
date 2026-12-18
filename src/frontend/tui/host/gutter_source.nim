## tui/host/gutter_source.nim — CTFEAT-M5 (GS-AREQ3): **the terminal's editor
## gutter is live.** The host half of the Edit and source panes' gutter: it
## owns a `NativeGutterHost` (one `GutterServicesVM` per open file, git on a
## worker thread, the language servers on theirs) and hands the app layer the
## snapshot each pane draws (`TuiApp.gutterSnapshotFor`).
##
## WHAT IT FEEDS THE SERVICES, AND FROM WHERE
## - The text: every open Edit buffer (the active one marked visible), synced
##   by its document version, so a keystroke shifts the marks in the frame it
##   is drawn in; the replayed source pane's file, read from the disk once per
##   path (the recording's source as checked out).
## - The build's diagnostics: the Problems pane's rows (`TuiApp
##   .buildDiagnostics`), per file, merged with the language server's.
## - The execution line of the replay, in the source pane's file.
## - The gutter settings from the user's config file, re-read when it changes.
## - HEAD moved: `invalidateBaselines` on focus regained and on save.
##
## THE INPUT LOOP NEVER WAITS. `gutterSnapshotFor` (called while a frame's
## model is built) compares one version number and, when it moved, shifts the
## marks in O(hunks); `tick` (the loop's idle turn) collects what the worker
## and servers finished and dispatches what is due; `capWait` shortens the
## loop's idle wait to the next deadline, so a debounce is served on time.

import std/[os, tables, times]

import codetracer_embed

import ../../../common/[ct_home, window_policy]
import ../../viewmodel/host/native_gutter_host
import ../../viewmodel/viewmodels/editor_diagnostics
import ../app/runtime
import ../app/tui_app
import ../app/edit_binding

const ChromeRefreshMs = 1000'i64
  ## How often the config file is stat'ed for a gutter settings change.

type
  GutterSource* = ref object
    host*: NativeGutterHost
    sourceTexts: Table[string, tuple[text: string; mtime: Time]]
      ## Replayed files read off the disk, by path.
    lastBuildRows: seq[BuildProblemLine]
    lastBuildDir: string
    lastChromeCheckMs: int64
    configFile: string

proc nowMsOf(): int64 =
  int64(epochTime() * 1000.0)

proc readSourceText(s: GutterSource; path: string): tuple[ok: bool; text: string;
                                                          version: int64] =
  ## The file the source pane shows, as on disk (re-read when it changes).
  if not fileExists(path): return (false, "", 0'i64)
  let mtime = try: getLastModificationTime(path) except OSError: Time()
  let held = s.sourceTexts.getOrDefault(path, ("", Time()))
  if held.mtime == mtime and held.text.len > 0:
    return (true, held.text, mtime.toUnix * 1000 + int64(mtime.nanosecond div 1_000_000))
  let text = try: readFile(path) except IOError, OSError: return (false, "", 0'i64)
  s.sourceTexts[path] = (text, mtime)
  (true, text, mtime.toUnix * 1000 + int64(mtime.nanosecond div 1_000_000))

proc bufferOf(rt: TuiRuntime; path: string): EditBuffer =
  if rt.app.editSession.isNil: return nil
  let at = rt.app.editSession.indexOfPath(path)
  if at < 0: nil else: rt.app.editSession.buffers[at]

proc syncPath(s: GutterSource; rt: TuiRuntime; path: string;
              firstLine1, lastLine1: int; nowMs: int64) =
  ## Bring the host's copy of `path` up to date: an Edit buffer by its
  ## document version, else the replayed file from the disk.
  let buf = rt.bufferOf(path)
  if not buf.isNil:
    s.host.syncDocument(path, buf.text, int64(int(buf.doc.version)), nowMs,
                        visible = true, firstLine1, lastLine1)
    return
  let (ok, text, version) = s.readSourceText(path)
  if ok:
    s.host.syncDocument(path, text, version, nowMs, visible = true,
                        firstLine1, lastLine1)

proc projectDirOf(rt: TuiRuntime): string =
  if rt.app.projectRoot.len > 0: rt.app.projectRoot
  else: rt.app.buildDiagnosticsDir

proc syncBuildDiagnostics(s: GutterSource; rt: TuiRuntime; force: bool) =
  ## The Problems pane's rows, per open file, when they changed (or a file
  ## was opened since).
  if not force and rt.app.buildDiagnostics == s.lastBuildRows and
     rt.app.buildDiagnosticsDir == s.lastBuildDir:
    return
  s.lastBuildRows = rt.app.buildDiagnostics
  s.lastBuildDir = rt.app.buildDiagnosticsDir
  for path in s.host.documentPaths():
    let vm = s.host.vmOf(path)
    let text = if vm.isNil: "" else: vm.currentText
    let diags = diagnosticsForFile(rt.app.buildDiagnostics,
                                   rt.app.buildDiagnosticsDir, path,
                                   rt.projectDirOf(),
                                   proc(line: int): string =
                                     var n = 1
                                     var start = 0
                                     for i, ch in text:
                                       if ch == '\n':
                                         if n == line: return text[start ..< i]
                                         inc n
                                         start = i + 1
                                     if n == line: text[start .. ^1] else: "")
    s.host.setBuildDiagnostics(path, diags)

proc newGutterSource*(rt: TuiRuntime): GutterSource =
  ## A source whose host serves `rt`'s panes from now on.
  result = GutterSource(host: newNativeGutterHost(),
                        lastChromeCheckMs: -ChromeRefreshMs,
                        configFile: findUserConfigFile(getCurrentDir(),
                                                       ctConfigDir()))
  discard result.host.refreshChromeFromConfig(result.configFile)
  let src = result
  let runtime = rt
  rt.app.gutterSnapshotFor = proc(path: string;
                                  firstLine1, lastLine1: int): GutterSnapshot =
    let now = nowMsOf()
    let known = src.host.hasDocument(path)
    src.syncPath(runtime, path, firstLine1, lastLine1, now)
    if not known and src.host.hasDocument(path):
      src.syncBuildDiagnostics(runtime, force = true)
    src.host.snapshot(path, firstLine1, lastLine1)

proc tick*(s: GutterSource; rt: TuiRuntime): bool =
  ## The loop's idle turn: the open buffers' versions, the build's
  ## diagnostics, the execution line and the settings brought over, then the
  ## host pumped. Answers whether a pane's gutter changed (paint again).
  if s.isNil: return false
  let now = nowMsOf()
  if now - s.lastChromeCheckMs >= ChromeRefreshMs:
    s.lastChromeCheckMs = now
    s.configFile = findUserConfigFile(getCurrentDir(), ctConfigDir())
    discard s.host.refreshChromeFromConfig(s.configFile)
  # Edit buffers: the active one is on screen; the others keep their marks
  # moving with their edits (a buffer edited by a plugin or a replace-all).
  var open: seq[string] = @[]
  if not rt.app.editSession.isNil:
    let active = rt.app.editSession.activeBuffer()
    for buf in rt.app.editSession.buffers:
      open.add buf.path
      if s.host.hasDocument(buf.path):
        s.host.syncDocument(buf.path, buf.text, int64(int(buf.doc.version)),
                            now, visible = buf == active)
  let sourcePath = rt.app.source.path
  if sourcePath.len > 0:
    open.add sourcePath
    s.host.setExecutionLine(sourcePath, rt.app.source.executionLine,
                            rt.app.source.inspectionLine)
  s.host.retainOnly(open)
  s.syncBuildDiagnostics(rt, force = false)
  s.host.tick(now)

proc capWait*(s: GutterSource; waitMs: int): int =
  ## The loop's idle wait, shortened to the gutter's next deadline (or its
  ## poll period while git or a language server is working).
  if s.isNil: return waitMs
  let now = nowMsOf()
  let due = s.host.nextWakeMs(now)
  if due < 0: return waitMs
  clamp(int(due - now), 1, max(1, waitMs))

proc invalidateBaselines*(s: GutterSource) =
  ## HEAD may have moved (focus regained, a save): re-read it.
  if s.isNil: return
  s.host.invalidateBaselines(nowMsOf())

proc close*(s: GutterSource; rt: TuiRuntime) =
  ## Stop the git worker and the language servers; the panes draw no live
  ## gutter afterwards.
  if s.isNil: return
  rt.app.gutterSnapshotFor = nil
  s.host.close()
