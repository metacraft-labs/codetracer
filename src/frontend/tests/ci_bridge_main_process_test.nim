## ci_bridge_main_process_test.nim
##
## The desktop main process's side of the CI panel (`index/ci_bridge.nim`,
## CTFEAT-M4), run without Electron: `ct ci` commands for the panel, and Open
## Trace from the request to the imported recording.
##
## The cases:
##
## 1. A panel command runs `ct ci` and its answer carries the request's id; a
##    refused argument vector starts nothing.
## 2. Open Trace asks for the address, downloads, imports and hands the
##    recording on, leaving no scratch behind; so does a second Open Trace of
##    the same trace, and two at once never share a file.
## 3. Only https URLs are accepted.
## 4. The trace folder is this user's alone: a symbolic link or a folder
##    others can use is refused and nothing is started.
##    So is a cache whose parent others can write to, and one whose link
##    leads to a folder others can write to; a parent like `/tmp` and a link
##    to a folder of this user's are allowed.
## 5. A command that does not end is stopped and answered.
## 6. What `ct` or the CI service says is logged escaped, on one short line,
##    after the window was told.
##
## What stands in for the real thing: `ct` is a shell script, started as a real
## child process, which refuses every subcommand and flag `ct`'s own
## description does not declare (`test_support/ct_ci_declared_flags`); the
## window is an object that records what it was sent; and the last step,
## loading the recording as a replay, is a recorded call, since it needs a
## session manager and a real recording. Folders and files are real.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node. POSIX only (`sh`). Writes only under one `mkdtemp` directory, which it
## removes.

import std/[asyncjs, jsffi, strutils]

import lib/src_relative_require
import ../lib/jslib
import ../index/ci_bridge
import ../index/electron_vars
import ../test_support/ct_ci_declared_flags
import ../viewmodel/viewmodels/ci_bridge_contract
import ../../common/ct_home

const
  RunId = "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60"
  TraceId = "0193a6f2-77aa-7bbb-8ccc-0d1e2f3a4b5c"
  RecordingId = "0193a6f2-9999-7bbb-8ccc-0d1e2f3a4b5c"
  HttpsAnswer = """{"downloadUrl": "https://ci.example.test/t.zip"}"""

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc failUnlessFinished() {.importjs: "(process.exitCode = 1)".}
  ## Node ends quietly when nothing is left to wait for: a promise that never
  ## settles must not look like a pass.
proc setHome(dir: cstring) {.importjs: "(process.env.CODETRACER_HOME = #)".}
proc makeTempDir(): cstring {.importjs: """(function () {
  var os = require('os'), path = require('path'), fs = require('fs');
  return fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'ct-ci-bridge-')));
})()""".}
proc removeTree(path: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}
proc writeScript(path, text: cstring) {.importjs:
  "require('fs').writeFileSync(#, #, {mode: 0o700})".}
proc makeDir(path: cstring) {.importjs:
  "require('fs').mkdirSync(#, {recursive: true})".}
proc setMode(path: cstring; mode: int) {.importjs: "require('fs').chmodSync(#, #)".}
proc modeOf(path: cstring): int {.importjs:
  "(require('fs').lstatSync(#).mode & 0o777)".}
proc gidOf(path: cstring): int {.importjs: "(require('fs').lstatSync(#).gid)".}
proc loginGid(): int {.importjs:
  "(function () { try { return require('os').userInfo().gid; } catch (e) { return -1; } })()".}
proc withoutLoginEntry() {.importjs: """(function () {
  var os = require('os');
  os.userInfoBefore = os.userInfo;
  os.userInfo = function () { throw new Error('no such account'); };
})()""".}
  ## As on a system whose password database does not have this account.
proc withLoginEntry() {.importjs: """(function () {
  var os = require('os');
  os.userInfo = os.userInfoBefore;
  delete os.userInfoBefore;
})()""".}
proc myUid(): int {.importjs: "(process.geteuid())".}
proc makeSymlink(target, path: cstring) {.importjs: "require('fs').symlinkSync(#, #)".}
proc readText(path: cstring): cstring {.importjs:
  "(function (p) { try { return require('fs').readFileSync(p, 'utf8'); } catch (e) { return ''; } })(#)".}
proc entryCount(path: cstring): int {.importjs: "require('fs').readdirSync(#).length".}
proc captureLog(lines: JsObject) {.importjs: """(function (to) {
  var print = console.log;
  console.log = function () {
    to.push(Array.prototype.join.call(arguments, ' '));
    print.apply(console, arguments);
  };
})(#)""".}
  ## From here on, `to` also gets every line this process logs.
proc newLines(): JsObject {.importjs: "([])".}
proc breakLog() {.importjs: """(function () {
  var print = console.log;
  console.log = function () {
    if (Array.prototype.join.call(arguments, ' ').indexOf('Could not import') < 0) {
      return print.apply(console, arguments);
    }
    console.log = print;
    throw new Error('the log is broken');
  };
})()""".}
  ## The next failed import this process logs raises an error instead.
proc isMissing(value: JsObject): bool {.importjs: "(# == null)".}

type Stage = ref object
  dir: string
  sent: seq[(string, JsObject)]
  opened: seq[string]

proc fakeCt(log, address, downloaded, store, imported: string): string =
  ## `address` and `downloaded` are what the two `ct ci --json download` calls
  ## print; `store` is the shell text that puts the download at `$out`,
  ## and `imported` the shell text that answers `ct import`.
  "#!/bin/sh\n" &
  "echo \"$*\" >> '" & log & "'\n" &
  "if [ \"$1\" = import ]; then\n" &
  "  [ -f \"$2\" ] && mkdir \"$3\" || exit 1\n" &
  "  " & imported & "\n" &
  "  exit 0\n" &
  "fi\n" &
  shellCtCiCheck() &
  "shift\n" &
  "check_ct_ci \"$@\"\n" &
  "case \"$sub\" in\n" &
  "  whoami) echo '{\"displayName\": \"Dev\"}' ;;\n" &
  "  runs) exec sleep 30 ;;\n" &
  "  download)\n" &
  "    out=\"\"\n" &
  "    for a in \"$@\"; do\n" &
  "      case \"$a\" in --output=*) out=\"${a#--output=}\" ;; esac\n" &
  "    done\n" &
  "    if [ -z \"$out\" ]; then echo '" & address & "'; exit 0; fi\n" &
  "    " & store & "\n" &
  "    echo '" & downloaded & "' ;;\n" &
  "esac\n"

proc newStage(root: string; name: string; address = HttpsAnswer;
              downloaded = HttpsAnswer;
              store = "echo bundle > \"$out\"";
              imported = "echo 'recorded with id " & RecordingId & "'"): Stage =
  ## A fresh `CODETRACER_HOME`, a stand-in `ct` and a window.
  let stage = Stage(dir: root & "/" & name)
  makeDir(cstring(stage.dir & "/home"))
  setMode(cstring(stage.dir), 0o755)
  setMode(cstring(stage.dir & "/home"), 0o755)
  setHome(cstring(stage.dir & "/home"))
  let ct = stage.dir & "/fake-ct"
  writeScript(cstring(ct), cstring(fakeCt(stage.dir & "/argv.log", address, downloaded, store, imported)))
  ciCtBinary = proc(): string = ct
  ciOpenRecording = proc(recordingId: cstring): Future[void] {.async.} =
    stage.opened.add $recordingId
  let webContents = newJsObject()
  webContents["send"] = proc(channel: cstring; payload: JsObject) =
    stage.sent.add(($channel, payload))
  let window = newJsObject()
  window["webContents"] = webContents
  mainWindow = window
  stage

proc traceRoot(): string = ctCacheDir() & "/" & CiTraceCacheDirName

proc started(stage: Stage): seq[string] =
  ## The command lines `ct` was started with.
  for line in ($readText(cstring(stage.dir & "/argv.log"))).splitLines():
    if line.len > 0: result.add line

proc payloads(stage: Stage; channel: string): seq[JsObject] =
  for (c, payload) in stage.sent:
    if c == channel: result.add payload

proc textOf(payload: JsObject; field: string): string =
  let v = payload[cstring(field)]
  if isMissing(v): "" else: $v.to(cstring)

proc loadErrors(stage: Stage): seq[string] =
  for payload in stage.payloads("CODETRACER::trace-load-error"):
    result.add textOf(payload, "error")

proc openTrace(): Future[void] =
  onCiOpenTrace(jsUndefined, js{runId: cstring(RunId), traceId: cstring(TraceId)})

proc panelCommands(root: string) {.async.} =
  let stage = newStage(root, "panel")
  await onCiCommand(jsUndefined,
    js{requestId: 7, args: @[cstring"--json", cstring"whoami"]})
  var answers = stage.payloads(CiCommandResultMessage)
  ck answers.len == 1 and answers[0][cstring"requestId"].to(int) == 7,
    "a panel command is answered under its own id"
  ck answers.len == 1 and answers[0][cstring"exitCode"].to(int) == 0 and
      "\"Dev\"" in textOf(answers[0], "stdout"),
    "the answer is what ct printed"
  ck stage.started() == @["ci --json whoami"], "ct ran exactly that command"
  await onCiCommand(jsUndefined,
    js{requestId: 8, args: @[cstring"--json", cstring"token\ncreate"]})
  answers = stage.payloads(CiCommandResultMessage)
  ck answers.len == 2 and answers[1][cstring"exitCode"].to(int) == 2 and
      textOf(answers[1], "error").startsWith("refused: "),
    "a command the panel does not build is refused"
  ck answers.len == 2 and '\n' notin textOf(answers[1], "error"),
    "the refusal is one line, whatever was asked for"
  ck stage.started().len == 1, "and starts nothing"

proc opensTraces(root: string) {.async.} =
  let stage = newStage(root, "open")
  await openTrace()
  let first = stage.started()
  ck first.len == 3 and
      first[0] == "ci --json download " & RunId & " " & TraceId & " --url-only" and
      first[1].startsWith("ci --json download " & RunId & " " & TraceId & " --output=") and
      first[2].startsWith("import "),
    "Open Trace asks for the address, downloads, then imports (" & $first & ")"
  ck stage.opened == @[RecordingId], "the imported recording is opened"
  ck stage.loadErrors().len == 0, "with no error"
  ck modeOf(cstring(traceRoot())) == 0o700, "the trace folder is this user's alone"
  ck entryCount(cstring(traceRoot())) == 0, "no bundle or unpacked folder is left"
  await openTrace()
  ck stage.opened == @[RecordingId, RecordingId], "the same trace opens a second time"
  let one = openTrace()
  let two = openTrace()
  await one
  await two
  var outputs: seq[string] = @[]
  for line in stage.started():
    let at = line.find("--output=")
    if at >= 0: outputs.add line[at .. ^1]
  ck outputs.len == 4 and outputs[2] != outputs[3],
    "two openings at once write two files"
  ck stage.opened.len == 4, "and both open"

proc httpsOnly(root: string) {.async.} =
  var n = 0
  for answer in ["""{"downloadUrl": "http://ci.example.test/t.zip"}""",
                 """{"downloadUrl": "file:///t.zip"}""",
                 """{"downloadUrl": "ftp://ci.example.test/t.zip"}""",
                 """{"downloadUrl": " https://ci.example.test/t.zip"}""",
                 """{"downloadUrl": ""}""",
                 """{"runId": "x"}"""]:
    inc n
    let stage = newStage(root, "address-" & $n, address = answer)
    await openTrace()
    ck stage.loadErrors() == @[CiNotHttpsText] and stage.opened.len == 0 and
        stage.started() ==
          @["ci --json download " & RunId & " " & TraceId & " --url-only"],
      "only https URLs are accepted; no download ran for " & answer
  let upper = newStage(root, "upper",
    address = """{"downloadUrl": "HTTPS://ci.example.test/t.zip"}""")
  await openTrace()
  ck upper.opened.len == 1, "the scheme's letter case does not matter"
  let late = newStage(root, "late",
    downloaded = """{"downloadUrl": "http://ci.example.test/t.zip"}""")
  await openTrace()
  ck late.loadErrors() == @[CiNotHttpsText] and late.started().len == 2 and
      late.opened.len == 0,
    "only https URLs are accepted, in the second answer too: no import"
  ck entryCount(cstring(traceRoot())) == 0, "and the downloaded file is gone"
  # A folder in the file's place: deleting a file never removes one.
  let stuck = newStage(root, "stuck", store = "mkdir \"$out\"",
    downloaded = """{"downloadUrl": "http://ci.example.test/t.zip"}""")
  await openTrace()
  let runs = stuck.started()
  let path = if runs.len == 2: runs[1].split(" --output=")[^1] else: "?"
  ck stuck.loadErrors().len == 1 and
      stuck.loadErrors()[0].startsWith("could not delete " & path & ": "),
    "a downloaded file that cannot be deleted is named"
  ck runs.len == 2 and stuck.opened.len == 0, "and not imported"

proc privateFolder(root: string) {.async.} =
  let linked = newStage(root, "linked")
  let elsewhere = linked.dir & "/elsewhere"
  makeDir(cstring(elsewhere))
  setMode(cstring(elsewhere), 0o700)
  makeDir(cstring(ctCacheDir()))
  setMode(cstring(ctCacheDir()), 0o755)
  makeSymlink(cstring(elsewhere), cstring(traceRoot()))
  await openTrace()
  ck linked.loadErrors().len == 1 and "symbolic link" in linked.loadErrors()[0],
    "a trace folder that is a symbolic link is refused"
  ck linked.started().len == 0 and entryCount(cstring(elsewhere)) == 0,
    "and nothing is started or written"
  let shared = newStage(root, "shared")
  makeDir(cstring(traceRoot()))
  setMode(cstring(ctCacheDir()), 0o755)
  setMode(cstring(traceRoot()), 0o777)
  await openTrace()
  ck shared.loadErrors().len == 1 and "other users" in shared.loadErrors()[0],
    "a trace folder others can use is refused"
  ck shared.started().len == 0 and modeOf(cstring(traceRoot())) == 0o777,
    "and nothing is started, nor the folder changed"

proc foldersOnTheWay(root: string) {.async.} =
  let sticky = newStage(root, "sticky")
  setMode(cstring(sticky.dir), 0o1777)
  await openTrace()
  ck sticky.opened == @[RecordingId], "a home in a sticky shared folder is allowed"
  let open = newStage(root, "open-parent")
  setMode(cstring(open.dir), 0o777)
  await openTrace()
  ck open.loadErrors().len == 1 and
      open.loadErrors()[0].startsWith("The folder " & open.dir & " cannot be used for "),
    "a parent others can write to is refused by name"
  ck open.started().len == 0 and entryCount(cstring(open.dir & "/home")) == 0,
    "and nothing is started or made"
  # Whether the account that runs this has a private group decides.
  let group = newStage(root, "group-parent")
  setMode(cstring(group.dir), 0o775)
  await openTrace()
  if ciGroupIsOurs(gidOf(cstring(group.dir)), loginGid(), myUid()):
    ck group.opened == @[RecordingId] and group.loadErrors().len == 0,
      "a parent a group can write to is judged by that group"
  else:
    ck group.loadErrors().len == 1 and group.opened.len == 0 and
        group.loadErrors()[0].startsWith("The folder " & group.dir & " cannot be used for "),
      "a parent a group can write to is judged by that group"
  let nobody = newStage(root, "no-login-entry")
  withoutLoginEntry()
  await openTrace()
  ck nobody.opened == @[RecordingId], "an account without a login entry can open a trace"
  setMode(cstring(nobody.dir), 0o775)
  await openTrace()
  withLoginEntry()
  ck nobody.loadErrors().len == 1 and nobody.opened.len == 1 and
      nobody.loadErrors()[0].startsWith("The folder " & nobody.dir & " cannot be used for "),
    "and has no private group"
  let long = newStage(root, "long-name")
  let name = long.dir & "/" & 'n'.repeat(300)
  setHome(cstring(name))
  await openTrace()
  ck long.loadErrors().len == 1 and long.started().len == 0 and
      ("lstat '" & name & "'") in long.loadErrors()[0],
    "an error on the way names the folder it is about"

proc linksToTheCache(root: string) {.async.} =
  # In the cache's own place, and a folder above it.
  for (stageName, above) in [("linked-cache", false), ("linked-home", true)]:
    let linked = newStage(root, stageName)
    let elsewhere = linked.dir & "/elsewhere"
    makeDir(cstring(elsewhere))
    setMode(cstring(elsewhere), 0o755)
    if above:
      setHome(cstring(linked.dir & "/link"))
      makeSymlink(cstring"elsewhere", cstring(linked.dir & "/link"))
    else:
      makeSymlink(cstring(elsewhere), cstring(ctCacheDir()))
    await openTrace()
    ck linked.opened == @[RecordingId] and linked.loadErrors().len == 0,
      stageName & ": a link to a folder of this user's is allowed"
    let made = elsewhere & (if above: "/cache/" else: "/") & CiTraceCacheDirName
    ck modeOf(cstring(made)) == 0o700, "and the trace folder is made where it leads"
  for (stageName, mode) in [("linked-open", 0o777), ("linked-sticky", 0o1777)]:
    let linked = newStage(root, stageName)
    let elsewhere = linked.dir & "/elsewhere"
    makeDir(cstring(elsewhere))
    setMode(cstring(elsewhere), mode)
    makeSymlink(cstring(elsewhere), cstring(ctCacheDir()))
    await openTrace()
    ck linked.loadErrors().len == 1 and
        linked.loadErrors()[0].startsWith("The folder " & elsewhere & " cannot be used for "),
      stageName & ": a link to a folder others can write to is refused by name"
    ck linked.started().len == 0 and entryCount(cstring(elsewhere)) == 0,
      "and nothing is started, nor made where it leads"

proc loggedErrors(root: string) {.async.} =
  let stage = newStage(root, "log",
    imported = "printf 'first\\nsecond \\033[31mred'; exit 1")
  let lines = newLines()
  captureLog(lines)
  await openTrace()
  let shown = stage.loadErrors()
  ck shown.len == 1 and "first\nsecond" in shown[0],
    "the window is told what the import printed"
  var logged: seq[string] = @[]
  for i in 0 ..< lines[cstring"length"].to(int):
    let line = $lines[i].to(cstring)
    if "Could not import the CI trace" in line: logged.add line
  ck logged.len == 1 and '\n' notin logged[0] and '\e' notin logged[0] and
      "first\\x0Asecond \\x1B[31mred" in logged[0],
    "the log gets it escaped, on one line"
  let odd = newStage(root, "log-id", imported = "printf 'recorded with id a\\033[31mb\\n'")
  await openTrace()
  var named: seq[string] = @[]
  for i in 0 ..< lines[cstring"length"].to(int):
    let line = $lines[i].to(cstring)
    # Logged at the default level, INFO.
    if "imported as recording" in line: named.add line
  ck odd.opened.len == 1 and named.len == 1 and '\e' notin named[0] and
      "a\\x1B[31mb" in named[0],
    "so is the id of an imported recording"
  let broken = newStage(root, "log-broken", imported = "echo no; exit 1")
  breakLog()
  var raised = false
  try: await openTrace()
  except: raised = true
  ck raised and broken.loadErrors().len == 1,
    "the window is told before the log is written"

proc timeLimit(root: string) {.async.} =
  let stage = newStage(root, "slow")
  let limit = ciCommandLimitMs
  ciCommandLimitMs = 1000
  await onCiCommand(jsUndefined,
    js{requestId: 9, args: @[cstring"--json", cstring"runs"]})
  ciCommandLimitMs = limit
  let answers = stage.payloads(CiCommandResultMessage)
  ck answers.len == 1 and textOf(answers[0], "error") == ciTooSlowText(1000),
    "a command that does not end is stopped and answered"

proc main() {.async.} =
  failUnlessFinished()
  echo "[Suite] the desktop main process runs ct ci for the CI panel"
  let dir = makeTempDir()
  try:
    await panelCommands($dir)
    await opensTraces($dir)
    await httpsOnly($dir)
    await privateFolder($dir)
    await foldersOnTheWay($dir)
    await linksToTheCache($dir)
    await timeLimit($dir)
    await loggedErrors($dir)
  except:
    inc failedChecks
    echo "  [FAILED] the suite raised: ", getCurrentExceptionMsg()
  removeTree(dir)
  echo "CHECKS: ", checks
  exitProcess(if failedChecks > 0: 1 else: 0)

discard main()
