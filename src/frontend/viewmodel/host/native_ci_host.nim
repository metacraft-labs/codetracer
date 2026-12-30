## viewmodel/host/native_ci_host.nim — CTFEAT-M4: the CI panel's host on the
## terminal and the GPUI window.
##
## The desktop runs `ct ci --json …` in its main process (`index/ci_bridge`);
## this module does the same for the native front-ends, so all three feed the
## one `ci_panel_bridge` from the same CLI:
##
## | Desktop (`index/ci_bridge.nim`)       | Here                                |
## | ------------------------------------- | ----------------------------------- |
## | `CODETRACER::ci-command` → `ct ci …`  | `runner` → a background `ct ci …`    |
## | `CODETRACER::ci-open-trace`           | `opener`: `ct ci download` → `ct import` → `openFolder` |
##
## Only https URLs are accepted.
##
## ## Polled, not awaited
##
## Like `native_test_host`, every command is a child process whose output
## goes to files (a pipe nobody drains would stall it), and the front-end
## calls `poll` from the loop that reads its input. Each finished command
## answers its callback there, on the front-end's thread, so the ViewModel is
## only ever touched from that loop.
##
## The argv the bridge asks for is re-checked with `validateCiBridgeArgs`
## before anything is started. A command that runs too long or writes too much
## is killed and answered as failed. What the commands write goes to folders
## only this user can use (`privateDirProblem`), under `ctCacheDir`.

import ../../../common/tool_lookup
import std/[monotimes, os, osproc, strutils, times]
when defined(posix):
  from std/posix import Stat, Mode, lstat, mkdir, geteuid, getpwuid, S_ISLNK, S_ISDIR,
    errno, EEXIST, ENOENT, strerror

import ../viewmodels/ci_panel_vm
import ../viewmodels/ci_panel_bridge
import ../../../common/ct_home

export ci_panel_bridge

const
  CiJobsDirName* = "ci-panel-jobs"
  CiTraceCacheDirName* = "ci-traces"
  NoCtForCiText* = "no ct found to run ct ci with; set CT_BIN"

type
  NativeCiCtBinary* = proc(): string
  NativeCiResolveFolder* = proc(recordingId: string): string
    ## Where the trace store keeps a recording, or "".
  NativeCiOpenFolder* = proc(recordingId, folder: string): string
    ## The front-end opens the recording; "" when it did, else why not.

  NativeCiJob = ref object
    process: Process
    outPath: string
    onDone: CiCommandDone
    started: MonoTime
    limitMs: int

  CiTraceOpening = ref object
    ## A trace on its way from the CI service to the front-end.
    runId, traceId: string
    bundle, folder: string
      ## This opening's own scratch, removed when it ends.

  NativeCiHost* = ref object
    vm*: CiPanelVM
    bridge*: CiPanelBridge
    ctBinary*: NativeCiCtBinary
    resolveFolder*: NativeCiResolveFolder
    openFolder*: NativeCiOpenFolder
    jobs: seq[NativeCiJob]
    openings: seq[CiTraceOpening]
    commandLimitMs*: int
    transferLimitMs*: int
    outputLimitBytes*: int64
      ## The limits of `ci_bridge_contract`; the tests lower them.
    note*: string
      ## The last thing to say on a status line (a trace opened, or why not),
      ## consumed by the front-end (`takeNote`).
    serial: int

proc readQuietly(path: string): string =
  if path.len == 0 or not fileExists(path):
    return ""
  try: readFile(path) except CatchableError: ""

proc removeQuietly(path: string) =
  ## Removes a file or a folder, if there is one. A link is removed, not
  ## followed.
  try:
    if dirExists(path) and not symlinkExists(path): removeDir(path)
    else: removeFile(path)
  except CatchableError: discard

proc deleteFile(path: string): string =
  ## Deletes the one file at `path`, never a folder. "" once nothing is there,
  ## else why it could not be deleted.
  try:
    removeFile(path)
    ""
  except CatchableError as e:
    e.msg.replace("\n", " ")

when defined(posix):
  proc loginGid(): int =
    ## The group the password database gives this account, or -1 without an
    ## entry.
    let entry = getpwuid(geteuid())
    if entry.isNil: -1 else: int(entry.pw_gid)

  proc folderError(path: string): ref OSError =
    ## What the last call on `path` failed with.
    newException(OSError, path & ": " & $strerror(errno))

  proc folderFacts(path: string; uidMap: string; myGroup: int): CiFolderFacts =
    ## What is at `path` itself: a link is not followed.
    var st: Stat
    if lstat(path.cstring, st) != 0:
      if errno == ENOENT:
        return CiFolderFacts()
      raise folderError(path)
    result = CiFolderFacts(found: true, isLink: S_ISLNK(st.st_mode),
      isDir: S_ISDIR(st.st_mode),
      owner: ciFolderOwner(int(st.st_uid), int(geteuid()), uidMap),
      groupIsOurs: ciGroupIsOurs(int(st.st_gid), myGroup, int(geteuid())),
      mode: int(st.st_mode) and 0o7777)
    if result.isLink:
      result.target = expandSymlink(path)

proc privateDirProblem(root, name: string): string =
  ## Makes `root`/`name` a folder only this user can use. "" when it is one,
  ## else why not.
  let path = root / name
  try:
    when defined(posix):
      let uidMap = readQuietly("/proc/self/uid_map")
      let myGroup = loginGid()
      proc look(at: string): CiFolderFacts = folderFacts(at, uidMap, myGroup)
      proc make(at: string) =
        if mkdir(at.cstring, Mode(0o700)) != 0 and errno != EEXIST:
          raise folderError(at)
      result = ciPrivateDirProblem(root, name, look, make)
    else:
      # Windows has no owner or mode to read here.
      createDir(path)
      let kind = getFileInfo(path, followSymlink = false).kind
      result = ciPrivateDirRefusal(path, isLink = kind in {pcLinkToDir, pcLinkToFile},
        isDir = kind == pcDir, ours = true, mode = 0)
  except CatchableError as e:
    result = "Could not make the folder " & path & ": " & e.msg

proc startCt(h: NativeCiHost; argv: seq[string]; limitMs: int;
             onDone: CiCommandDone) =
  ## Starts `ct <argv>` with stdout in a file, answering `onDone` from `poll`
  ## (or at once when it cannot start).
  let ct = if h.ctBinary.isNil: "" else: h.ctBinary()
  if ct.len == 0:
    onDone(CiCommandResult(exitCode: -1, error: NoCtForCiText))
    return
  inc h.serial
  let dir = ctCacheDir() / CiJobsDirName
  let problem = privateDirProblem(ctCacheDir(), CiJobsDirName)   # the files hold CI logs
  if problem.len > 0:
    onDone(CiCommandResult(exitCode: -1, error: problem))
    return
  let outPath = dir / ($getCurrentProcessId() & "-" & $h.serial & "-" &
                      $int(epochTime() * 1000) & ".out")
  var job = NativeCiJob(outPath: outPath, onDone: onDone, limitMs: limitMs,
                        started: getMonoTime())
  try:
    when defined(posix):
      # The shell only redirects: the command is `$0 "$@"`, an argument
      # vector, never parsed as shell text.
      let script = "exec \"$0\" \"$@\" </dev/null >" & quoteShell(outPath) &
                   " 2>/dev/null"
      job.process = startProcess("/bin/sh", args = @["-c", script, resolvedTool(ct)] & argv,
                                 options = {poDaemon})
    else:
      job.process = startProcess(resolvedTool(ct), args = argv,
                                 options = {poStdErrToStdOut, poDaemon})
  except CatchableError as e:
    onDone(CiCommandResult(exitCode: -1, error: "could not start ct: " & e.msg))
    return
  h.jobs.add job

proc runner(h: NativeCiHost): CiCommandRunner =
  result = proc(args: seq[string]; onDone: CiCommandDone) =
    let verdict = validateCiBridgeArgs(args)
    if not verdict.ok:
      onDone(CiCommandResult(exitCode: 2, error: "refused: " & verdict.reason))
      return
    h.startCt(ciArgv(args), h.commandLimitMs, onDone)

proc finish(h: NativeCiHost; o: CiTraceOpening; note: string; keepFolder = false) =
  ## Ends an opening: its scratch goes, and the status line gets `note`.
  discard deleteFile(o.bundle)
  if not keepFolder:
    removeQuietly(o.folder)
  var others: seq[CiTraceOpening] = @[]
  for other in h.openings:
    if other != o: others.add other
  h.openings = others
  h.note = note

proc importTrace(h: NativeCiHost; o: CiTraceOpening) =
  h.startCt(ciImportArgv(o.bundle, o.folder), h.transferLimitMs,
    proc(imp: CiCommandResult) =
      let recordingId = recordingIdOfImport(imp.stdout)
      if imp.exitCode != 0 or recordingId.len == 0:
        h.finish(o, "could not import the CI trace: " &
                    (if imp.error.len > 0: imp.error else: imp.stdout.strip()))
        return
      # The trace store has its own copy; the unpacked folder is opened only
      # when the store cannot say where that is.
      let stored = if h.resolveFolder.isNil: "" else: h.resolveFolder(recordingId)
      let opened = if stored.len > 0: stored else: o.folder
      let keep = opened == o.folder
      if h.openFolder.isNil:
        h.finish(o, "the CI trace is at " & opened, keep)
        return
      let why = h.openFolder(recordingId, opened)
      let note =
        if why.len == 0: "opened the CI trace " & o.traceId[0 .. 7]
        else: why
      h.finish(o, note, keep))

proc downloadTrace(h: NativeCiHost; o: CiTraceOpening) =
  h.startCt(ciDownloadArgv(o.runId, o.traceId, o.bundle), h.transferLimitMs,
    proc(dl: CiCommandResult) =
      let answer = parseCiJson(dl.stdout)
      if dl.error.len > 0 or dl.exitCode != 0:
        h.finish(o, "could not download the CI trace: " &
                    failureMessage(dl, answer, "download"))
      elif not ciDownloadIsHttps(answer):
        let why = deleteFile(o.bundle)
        let refusal =
          if why.len > 0: ciNotDeletedText(o.bundle, why) else: CiNotHttpsText
        h.finish(o, refusal)
      else:
        h.importTrace(o))

proc openCiTrace*(h: NativeCiHost; runId, traceId: string) =
  ## `ct ci download` into this user's CI trace folder, `ct import`, then the
  ## front-end opens the recording.
  if not validateCiTraceRef(runId, traceId):
    h.note = "not a CodeTracer CI trace reference"
    return
  for o in h.openings:
    if cmpIgnoreCase(o.traceId, traceId) == 0:
      h.note = "CI trace " & traceId[0 .. 7] & " is already being opened"
      return
  let traceRoot = ctCacheDir() / CiTraceCacheDirName
  let problem = privateDirProblem(ctCacheDir(), CiTraceCacheDirName)
  if problem.len > 0:
    h.note = problem
    return
  inc h.serial
  let name = ciTraceScratchName(traceId, getCurrentProcessId(), h.serial)
  let o = CiTraceOpening(runId: runId, traceId: traceId,
                         bundle: traceRoot / (name & ".zip"),
                         folder: traceRoot / name)
  h.openings.add o
  h.note = "downloading CI trace " & traceId[0 .. 7] & "…"
  h.startCt(ciDownloadAddressArgv(runId, traceId), h.commandLimitMs,
    proc(lookup: CiCommandResult) =
      let answer = parseCiJson(lookup.stdout)
      if lookup.error.len > 0 or lookup.exitCode != 0:
        h.finish(o, "could not download the CI trace: " &
                    failureMessage(lookup, answer, "download"))
      elif not ciDownloadIsHttps(answer):
        h.finish(o, CiNotHttpsText)
      else:
        h.downloadTrace(o))

proc newNativeCiHost*(vm: CiPanelVM; ctBinary: NativeCiCtBinary;
                      resolveFolder: NativeCiResolveFolder;
                      openFolder: NativeCiOpenFolder): NativeCiHost =
  ## The host, installed on `vm`. Call `refresh` once the pane is shown and
  ## `poll` from the front-end's loop.
  let h = NativeCiHost(vm: vm, ctBinary: ctBinary,
                       resolveFolder: resolveFolder, openFolder: openFolder,
                       commandLimitMs: CiCommandLimitMs,
                       transferLimitMs: CiTransferLimitMs,
                       outputLimitBytes: CiOutputLimitBytes)
  h.bridge = installCiPanelBridge(vm, h.runner(),
    proc(runId, traceId: string) = h.openCiTrace(runId, traceId))
  h

proc refresh*(h: NativeCiHost) =
  if not h.isNil:
    h.bridge.refresh()

proc running*(h: NativeCiHost): bool =
  not h.isNil and h.jobs.len > 0

proc tooMuchOutput(h: NativeCiHost; job: NativeCiJob): string =
  let size = try: int64(getFileSize(job.outPath)) except CatchableError: 0'i64
  if size > h.outputLimitBytes:
    "ct wrote more than " & $h.outputLimitBytes & " bytes and was stopped"
  else: ""

proc killNow(job: NativeCiJob) =
  ## SIGKILL, then reaped: it is gone when this returns.
  try: job.process.kill() except CatchableError: discard
  try: discard job.process.waitForExit() except CatchableError: discard

proc poll*(h: NativeCiHost): bool =
  ## Answers every command that has ended, and ends one that is over a limit.
  ## Whether any did (the pane may have changed, and a callback may have
  ## started the next command).
  if h.isNil or h.jobs.len == 0:
    return false
  var still: seq[NativeCiJob] = @[]
  var ended: seq[(NativeCiJob, int, string)] = @[]
  for job in h.jobs:
    var code = -1
    try:
      code = job.process.peekExitCode()
    except CatchableError:
      code = 1
    var problem = h.tooMuchOutput(job)
    if code == -1:
      if problem.len == 0 and
          (getMonoTime() - job.started).inMilliseconds > job.limitMs:
        problem = ciTooSlowText(job.limitMs)
      if problem.len == 0:
        still.add job
        continue
      job.killNow()
    ended.add((job, code, problem))
  h.jobs = still
  for (job, code, problem) in ended:
    try: job.process.close() except CatchableError: discard
    let output = if problem.len > 0: "" else: readQuietly(job.outPath)
    try: removeFile(job.outPath) except CatchableError: discard
    job.onDone(CiCommandResult(exitCode: if problem.len > 0: -1 else: code,
                               stdout: output, error: problem))
  ended.len > 0

proc stop*(h: NativeCiHost) =
  ## Ends every command in flight as the front-end closes: asked first, then
  ## killed after a second.
  if h.isNil:
    return
  for job in h.jobs:
    try: job.process.terminate() except CatchableError: discard
  let deadline = getMonoTime() + initDuration(seconds = 1)
  for job in h.jobs:
    var code = -1
    while code == -1 and getMonoTime() < deadline:
      code = try: job.process.peekExitCode() except CatchableError: 1
      if code == -1:
        sleep(10)
    if code == -1:
      job.killNow()
    try: job.process.close() except CatchableError: discard
    try: removeFile(job.outPath) except CatchableError: discard
  h.jobs = @[]
  for o in h.openings:
    discard deleteFile(o.bundle)
    removeQuietly(o.folder)
  h.openings = @[]

proc takeNote*(h: NativeCiHost): string =
  if h.isNil:
    return ""
  result = h.note
  h.note = ""
