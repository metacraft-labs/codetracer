## index/ci_bridge.nim — CTFEAT-M4: the main process's side of the CI panel.
##
## The renderer's CI panel (`ui/ci_panel.nim`, `viewmodels/ci_panel_bridge`)
## never makes network calls. It sends:
##
##   * `CODETRACER::ci-command` `{requestId, args}` — run `ct ci <args>` and
##     answer `CODETRACER::ci-command-result` `{requestId, exitCode, stdout,
##     error}`. `args` must pass `validateCiBridgeArgs`: the renderer cannot
##     make this process run any other `ct` command, flag or path.
##   * `CODETRACER::ci-open-trace` `{runId, traceId}` — ask `ct ci download`
##     for the trace's address, download it into this user's private CI trace
##     folder, import it with `ct import`, and load it as the window's replay.
##     Only https URLs are accepted. Failures answer `CODETRACER::trace-load-error`.
##
## Credentials and the CI server are whatever `ct ci` resolves for this user
## (`mcl auth login`, `MCL_TOKEN`, `CODETRACER_CI_URL`): the app holds none.
##
## Tested over a stand-in `ct` in `tests/ci_bridge_main_process_test.nim`.

import
  std / [ async, jsffi, strutils ],
  electron_vars,
  tab_answers,
  traces,
  ../lib / [ jslib, electron_lib ],
  ../viewmodel/viewmodels/ci_bridge_contract,
  ../../common / [ paths, ct_home, ct_logging ]

const
  CiCommandResultMessage* = "CODETRACER::ci-command-result"
  CiTraceCacheDirName* = "ci-traces"

type
  CtRun = object
    exitCode: int
    stdout: string
    error: string

var
  # What the tests replace, and nothing else does.
  ciCtBinary*: proc(): string = proc(): string = codetracerExe
  ciCommandLimitMs*: int = CiCommandLimitMs
  ciTransferLimitMs*: int = CiTransferLimitMs

proc execFileCapture(command: cstring; args: seq[cstring];
                     maxBuffer, timeoutMs: int;
                     callback: proc(err: JsObject; stdout, stderr: cstring)) {.
  importjs: "require('child_process').execFile(#, #, {maxBuffer: #, timeout: #, killSignal: 'SIGKILL', windowsHide: true}, #)".}

proc jsIsNullish(value: JsObject): bool {.importjs: "(# == null)".}
proc jsTypeOf(value: JsObject): cstring {.importjs: "(typeof #)".}
proc jsIsTrue(value: JsObject): bool {.importjs: "(# === true)".}
proc pathJoin(a, b: cstring): cstring {.importjs: "require('path').join(#, #)".}

proc hasFolderOwners(): bool {.importjs: "(typeof process.geteuid === 'function')".}
  ## Windows has no owner or mode to read.

proc makeFolders(path: cstring) {.importjs:
  "require('fs').mkdirSync(#, {recursive: true})".}

proc mkdirPrivate(path: cstring) {.importjs: """(function (p) {
  try { require('fs').mkdirSync(p, 0o700); }
  catch (e) { if (e.code !== 'EEXIST') { throw e; } }
})(#)""".}
  ## Makes `path`, for this user only, unless something is there already.

proc entryFacts(path: cstring): JsObject {.importjs: """(function (p) {
  var fs = require('fs'), st;
  try { st = fs.lstatSync(p); }
  catch (e) { if (e.code === 'ENOENT') { return {found: false}; } throw e; }
  return {found: true, link: st.isSymbolicLink(), dir: st.isDirectory(),
          uid: st.uid, gid: st.gid, mode: st.mode & 0o7777,
          target: st.isSymbolicLink() ? fs.readlinkSync(p) : ''};
})(#)""".}
  ## What is at `path` itself: a link is not followed.

proc effectiveUid(): int {.importjs: "process.geteuid()".}

proc loginGid(): int {.importjs: """(function () {
  try { return require('os').userInfo().gid; }
  catch (e) { return -1; }
})()""".}
  ## The group the password database gives this account, or -1 without an entry.

proc uidMap(): cstring {.importjs: """(function () {
  try { return require('fs').readFileSync('/proc/self/uid_map', 'utf8'); }
  catch (e) { return ''; }
})()""".}

proc removeQuietly(path: cstring) {.importjs: """(function (p) {
  try { require('fs').rmSync(p, {recursive: true, force: true}); }
  catch (e) { }
})(#)""".}

proc deleteFile(path: cstring): cstring {.importjs: """(function (p) {
  try { require('fs').unlinkSync(p); return ''; }
  catch (e) { return e && e.code === 'ENOENT' ? '' : String((e && e.message) || e); }
})(#)""".}
  ## Deletes the one file at `path`, never a folder. "" once nothing is there,
  ## else why it could not be deleted.

proc privateDirProblem(root, name: string): string =
  ## Makes `root`/`name` a folder only this user can use. "" when it is one,
  ## else why not.
  let path = $pathJoin(cstring(root), cstring(name))
  try:
    if hasFolderOwners():
      let me = effectiveUid()
      let myGroup = loginGid()
      let map = $uidMap()
      proc look(at: string): CiFolderFacts =
        let facts = entryFacts(cstring(at))
        if not facts[cstring"found"].to(bool):
          return CiFolderFacts()
        CiFolderFacts(found: true,
          isLink: facts[cstring"link"].to(bool),
          isDir: facts[cstring"dir"].to(bool),
          owner: ciFolderOwner(facts[cstring"uid"].to(int), me, map),
          groupIsOurs: ciGroupIsOurs(facts[cstring"gid"].to(int), myGroup, me),
          mode: facts[cstring"mode"].to(int),
          target: $facts[cstring"target"].to(cstring))
      proc make(at: string) = mkdirPrivate(cstring(at))
      ciPrivateDirProblem(root, name, look, make)
    else:
      makeFolders(cstring(root))
      mkdirPrivate(cstring(path))
      let facts = entryFacts(cstring(path))
      ciPrivateDirRefusal(path,
        isLink = facts[cstring"link"].to(bool),
        isDir = facts[cstring"dir"].to(bool), ours = true, mode = 0)
  except:
    # Bare `except:`: Node throws its own `Error` here, which no Nim exception
    # type matches.
    "Could not make the folder " & path & ": " & getCurrentExceptionMsg()

proc runCt(args: seq[string]; limitMs: int): Future[CtRun] =
  ## Runs the `ct` this app ships with, for `limitMs` at most. Resolves with
  ## stdout and the exit status whatever the status (a `ct ci --json` failure
  ## prints JSON too); `error` is set only when `ct` could not be started or
  ## was stopped.
  setupLdLibraryPath()
  var jsArgs: seq[cstring] = @[]
  for a in args:
    jsArgs.add cstring(a)
  newPromise(proc(resolve: proc(r: CtRun)) =
    execFileCapture(cstring(ciCtBinary()), jsArgs, CiOutputLimitBytes, limitMs,
      proc(err: JsObject; stdout, stderr: cstring) =
        var r = CtRun(exitCode: 0, stdout: $stdout, error: "")
        if not jsIsNullish(err):
          let code = err[cstring"code"]
          if jsTypeOf(code) == cstring"number":
            r.exitCode = code.to(int)
          else:
            r.exitCode = -1
            r.error =
              if jsIsTrue(err[cstring"killed"]) and jsIsNullish(code):
                ciTooSlowText(limitMs)
              else: $cast[cstring](err[cstring"message"])
        resolve(r)))

proc jsStringSeq(value: JsObject): seq[string] =
  ## A JS array of strings from untrusted IPC; anything else yields @[].
  if jsIsNullish(value):
    return @[]
  let n = value[cstring"length"]
  if jsTypeOf(n) != cstring"number":
    return @[]
  for i in 0 ..< n.to(int):
    let item = value[i]
    if jsTypeOf(item) != cstring"string":
      return @[]
    result.add $item.to(cstring)

proc jsString(request: JsObject; field: string): string =
  let v = request[cstring(field)]
  if jsIsNullish(v) or jsTypeOf(v) != cstring"string": "" else: $v.to(cstring)

proc onCiCommand*(sender: js, request: js) {.async.} =
  let requestId = request[cstring"requestId"]
  let args = jsStringSeq(request[cstring"args"])
  let verdict = validateCiBridgeArgs(args)
  var answer = CtRun(exitCode: 2)
  if not verdict.ok:
    warnPrint "ci panel: refusing ct ci ", ciLoggableArgv(args), ": ", verdict.reason
    answer.error = "refused: " & verdict.reason
  else:
    answer = await runCt(ciArgv(args), ciCommandLimitMs)
  if mainWindow.isNil:
    return
  mainWindow.webContents.send(cstring(CiCommandResultMessage),
    answerFor(request, js{
      requestId: requestId,
      exitCode: answer.exitCode,
      stdout: cstring(answer.stdout),
      error: cstring(answer.error)}))

proc ciTraceLoadError(message: string) =
  # The window is told first, whatever becomes of the log.
  if not mainWindow.isNil:
    mainWindow.webContents.send "CODETRACER::trace-load-error",
      forLoadTab(js{error: cstring(message)})
  # The message may quote `ct` or the CI service.
  errorPrint "ci panel: ", ciLoggableText(message)

proc failureText(r: CtRun): string =
  ## Why `ct ci download` gave no answer, or "" when it did.
  if r.error.len == 0 and r.exitCode == 0:
    return ""
  "Could not download the CI trace: " &
    failureMessage(CiCommandResult(exitCode: r.exitCode, stdout: r.stdout,
      error: r.error), parseCiJson(r.stdout), "download")

proc openRecording(recordingId: cstring): Future[void] {.async.} =
  if await prepareForLoadingTrace(recordingId, nodeProcess.pid.to(int)):
    await loadExistingRecord(recordingId)

var
  ciOpenRecording*: proc(recordingId: cstring): Future[void] = openRecording
    ## Loads the imported recording as the window's replay. The tests replace
    ## it: a replay needs a session manager and a real recording.
  ciOpenSerial = 0

proc fetchCiTrace(runId, traceId, bundle, folder: string): Future[string] {.async.} =
  ## Downloads and imports the trace. Its recording id, or "" after the
  ## window was told why there is none.
  let lookup = await runCt(ciDownloadAddressArgv(runId, traceId), ciCommandLimitMs)
  if failureText(lookup).len > 0:
    ciTraceLoadError(failureText(lookup))
    return ""
  if not ciDownloadIsHttps(parseCiJson(lookup.stdout)):
    ciTraceLoadError(CiNotHttpsText)
    return ""
  infoPrint "ci panel: downloading CI trace ", traceId, " of run ", runId
  let download = await runCt(ciDownloadArgv(runId, traceId, bundle), ciTransferLimitMs)
  if failureText(download).len > 0:
    ciTraceLoadError(failureText(download))
    return ""
  if not ciDownloadIsHttps(parseCiJson(download.stdout)):
    let why = $deleteFile(cstring(bundle))
    let refusal = if why.len > 0: ciNotDeletedText(bundle, why) else: CiNotHttpsText
    ciTraceLoadError(refusal)
    return ""
  let imported = await runCt(ciImportArgv(bundle, folder), ciTransferLimitMs)
  let recordingId = recordingIdOfImport(imported.stdout)
  if imported.exitCode != 0 or recordingId.len == 0:
    ciTraceLoadError("Could not import the CI trace " & traceId & ": " &
      (if imported.error.len > 0: imported.error else: imported.stdout.strip()))
    return ""
  return recordingId

proc onCiOpenTrace*(sender: js, request: js) {.async.} =
  # Every message of the load this starts answers the tab that asked.
  startLoadFor(request)
  let runId = jsString(request, "runId")
  let traceId = jsString(request, "traceId")
  if not validateCiTraceRef(runId, traceId):
    ciTraceLoadError("Not a CodeTracer CI trace reference.")
    return
  let problem = privateDirProblem(ctCacheDir(), CiTraceCacheDirName)
  if problem.len > 0:
    ciTraceLoadError(problem)
    return
  let traceRoot = $pathJoin(cstring(ctCacheDir()), cstring(CiTraceCacheDirName))
  inc ciOpenSerial
  let name = ciTraceScratchName(traceId, nodeProcess.pid.to(int), ciOpenSerial)
  let bundle = $pathJoin(cstring(traceRoot), cstring(name & ".zip"))
  let folder = $pathJoin(cstring(traceRoot), cstring(name))
  let recordingId = await fetchCiTrace(runId, traceId, bundle, folder)
  # The recording has its own copy in the trace store (`ct import`).
  discard deleteFile(cstring(bundle))
  removeQuietly(cstring(folder))
  if recordingId.len == 0:
    return
  infoPrint "ci panel: CI trace ", traceId, " imported as recording ",
    ciLoggableText(recordingId)
  await ciOpenRecording(cstring(recordingId))
