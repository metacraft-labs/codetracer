## hcr_apply_on_save_test.nim
##
## Saving a file while a live-edit session is open runs the project's
## apply-edit command on it (`index/hcr_apply_edit.nim`).
##
## The real chain runs: `.vscode/launch.json`, the session launch
## (`onHcrLaunchTarget`), the save handler (`onSaveFile`), the panel's handler
## (`onHcrApplyEdit`) and real child processes. The project's three programs
## are small shell scripts: a coordinator that opens its session, a target that
## waits, and an apply-edit command that records how it was called. The Electron
## window is an object that records what it was sent.
##
## The cases:
##
## 1. No session: a save writes the file and runs nothing.
## 2. A session without `applyOnSave`: a save runs nothing, and the panel's
##    typed edit still arrives as `--edit`.
## 3. With `applyOnSave`: one save is one call, with `--edit-file`, the
##    absolute path and the session directory, and the saving tab gets the
##    answer.
## 4. A file outside the opened folder runs nothing: another folder, one whose
##    name starts like the opened folder's, one reached through `..`, and
##    two reached through symbolic links inside the opened folder.
## 5. Three quick saves of one file: the command runs twice, never at the same
##    time, and the second run sees the last content.
## 6. A refusal reaches the window, and the file stays saved. A command that
##    ignores the request to stop is killed, and later edits still run.
## 7. A typed edit during a save's run waits, and each has its own report file.
##    The folder is opened through a link here, and the command gets the path as
##    it was saved.
## 8. A save that waited until the session ended is dropped.
## 9. Without a session, a typed edit's report goes to a new directory (mode
##    700), a different one each time, removed afterwards.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node. Linux and Windows only launch sessions; the scripts need a POSIX shell.
## Writes only under one `mkdtemp` directory, which it removes.

import std/[asyncjs, jsffi, strutils]

import lib/src_relative_require
import ../lib/jslib
import ../index/[config, electron_vars, files, hcr_apply_edit, hcr_launch, ipc_utils]

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc hostPlatform(): cstring {.importjs: "(process.platform)@".}
proc makeTempDir(): cstring {.importjs: """(function () {
  var os = require('os'), path = require('path'), fs = require('fs');
  return fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'ct-apply-on-save-')));
})()""".}
proc removeDir(dir: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}
proc writeText(path, text: cstring) {.importjs: """(function (p, t) {
  var path = require('path'), fs = require('fs');
  fs.mkdirSync(path.dirname(p), {recursive: true});
  fs.writeFileSync(p, t);
  if (p.endsWith('.sh')) { fs.chmodSync(p, 0o755); }
})(#, #)""".}
proc readText(path: cstring): cstring {.importjs:
  "(function (p) { try { return require('fs').readFileSync(p, 'utf8'); } catch (e) { return ''; } })(#)".}
proc exists(path: cstring): bool {.importjs: "require('fs').existsSync(#)".}
proc link(target, path: cstring) {.importjs: "require('fs').symlinkSync(#, #)".}
proc parentPath(path: cstring): cstring {.importjs: "require('path').dirname(#)".}
proc setEnv(name, value: cstring) {.importjs: "(process.env[#] = #)".}
proc pause(ms: int): Future[void] {.importjs:
  "new Promise(function (done) { setTimeout(done, #); })".}
proc savedTab(window: JsObject): int {.importjs: """
  (#.sent.filter(function (m) { return m.channel === 'CODETRACER::saved-file'; }).pop().payload.tab)""".}
proc killTarget(record: cstring) {.importjs:
  "process.kill(JSON.parse(require('fs').readFileSync(#, 'utf8')).targetPid)".}
proc recordingWindow(): JsObject {.importjs: """(function () {
  var sent = [];
  return { sent: sent,
           webContents: { send: function (channel, payload) {
             sent.push({ channel: channel, payload: payload }); } } };
})()""".}
proc answers(window: JsObject): seq[cstring] {.importjs: """
  (#.sent.filter(function (m) { return m.channel === 'CODETRACER::hcr-apply-edit-result'; })
    .map(function (m) { return m.payload.status + '/' + m.payload.tab; }))""".}

# `onSaveFile`'s request type has no name outside its module.
let saveFile = cast[proc(sender, request: JsObject): Future[void] {.nimcall.}](onSaveFile)

const
  # Opens the session: its socket, then the file the launch waits for.
  Coordinator = """#!/bin/sh
while [ $# -gt 0 ]; do
  case $1 in --socket) socket=$2; shift;; --session-dir) dir=$2; shift;; esac
  shift
done
: > "$socket"; sleep 0.2; : > "$dir/ready"
while [ ! -e "$dir/stop" ]; do sleep 0.05; done
rm -f "$socket"
"""
  Target = "#!/bin/sh\nexec sleep 120\n"
  # Records `<flag>|<value>|<session>|<file content>|<report>`. It reads the
  # file when it starts and then takes a while, so that calls can overlap.
  Command = """#!/bin/sh
here=$(dirname "$0")
mkdir "$here/busy" 2>/dev/null || echo OVERLAP >> "$here/calls"
while [ $# -gt 0 ]; do
  case $1 in
    --edit|--edit-file) flag=$1; value=$2;;
    --session-dir) dir=$2;;
    --json-out) report=$2;;
    --driver|--socket|--platform) ;;
    *) echo "UNKNOWN $1" >> "$here/calls";;
  esac
  shift 2
done
text=
if [ "$flag" = --edit-file ]; then text=$(cat "$value"); fi
if [ "$text" = stuck ]; then
  rmdir "$here/busy"; trap '' TERM
  while :; do sleep 0.05; done
fi
sleep 0.4
status=applied
if [ "$text" = refuse ]; then status=edit-needs-constant; fi
echo "$flag|$value|$dir|$text|$report" >> "$here/calls"
stat -c '%a' "$(dirname "$report")" > "$here/mode"
printf '{"status":"%s","surfaceRow":"","message":"m","remedy":""}' "$status" > "$report"
rmdir "$here/busy"
"""

const ExpectedChecks = 26

proc runCases(dir: cstring) {.async.} =
  let
    ws = dir & cstring"/proj"
    bin = dir & cstring"/bin"
    session = dir & cstring"/session"
    source = ws & cstring"/fire.cpp"
    window = recordingWindow()
  mainWindow = window
  data.workspaceFolder = ws
  writeText(bin & cstring"/coordinator.sh", Coordinator)
  writeText(bin & cstring"/target.sh", Target)
  writeText(bin & cstring"/command.sh", Command)

  proc writeLaunchJson(extra: string) =
    writeText(ws & cstring"/.vscode/launch.json", cstring(
      """{"version": "0.2.0", "configurations": [{"name": "fire", "type": "x",
      "request": "launch", "program": "BIN/target.sh", "hcr": {
      "coordinator": "BIN/coordinator.sh", "targetSymbol": "f",
      "applyEditCommand": "BIN/command.sh", "sessionDir": "SESSION" EXTRA}}]}"""
      .multiReplace(("BIN", $bin), ("SESSION", $session), ("EXTRA", extra))))

  proc calls(): seq[string] =
    for line in ($readText(bin & cstring"/calls")).splitLines:
      if line.len > 0: result.add line

  proc waitUntil(what: proc(): bool): Future[bool] {.async.} =
    for _ in 0 ..< 400:
      if what(): return true
      await pause(25)
    return false

  proc settled(count: int): Future[seq[string]] {.async.} =
    ## The calls once `count` have arrived and no further one follows.
    discard await waitUntil(proc(): bool = calls().len >= count)
    await pause(700)
    return calls()

  proc save(path, text: cstring; tab = 7) {.async.} =
    await saveFile(jsUndefined, js{name: path, raw: text, saveAs: false, tab: tab})

  # 1. No session.
  writeLaunchJson(""", "applyOnSave": true""")
  await save(source, cstring"v0")
  ck $readText(source) == "v0" and (await settled(0)).len == 0,
    "without a session a save writes the file and runs nothing"

  # 2. A session that did not ask for it.
  writeLaunchJson("")
  await onHcrLaunchTarget(jsUndefined, js{})
  ck $activeHcrSessionDir() == $session, "the first session is ready"
  await save(source, cstring"v1")
  ck (await settled(0)).len == 0, "without applyOnSave a save runs nothing"
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"rise_speed=5.4", tab: 3})
  let typed = await settled(1)
  ck typed.len == 1 and typed[0].startsWith("--edit|rise_speed=5.4|" & $session & "||"),
    "a typed edit arrives as --edit: " & $typed
  ck window.answers == @[cstring"applied/3"],
    "the panel's tab gets the answer: " & $window.answers

  # 3. A session that asked for it.
  killTarget(session & cstring"/hcr-launch.json")
  ck await waitUntil(proc(): bool = activeHcrSessionDir().len == 0),
    "the first session ends with its target"
  writeLaunchJson(""", "applyOnSave": true""")
  await pause(300)
  await onHcrLaunchTarget(jsUndefined, js{})
  ck $activeHcrSessionDir() == $session, "the second session is ready"
  await save(source, cstring"v2")
  ck window.savedTab == 7, "the saving tab gets the saved message"
  let one = await settled(2)
  ck one.len == 2 and
      one[1].startsWith("--edit-file|" & $source & "|" & $session & "|v2|" & $session & "/"),
    "one save is one call with the file, the session and a report in it: " & $one
  ck window.answers == @[cstring"applied/3", cstring"applied/7"],
    "the saving tab gets the answer: " & $window.answers

  # 4. Outside the opened folder.
  writeText(dir & cstring"/proj-other/x", cstring"")
  await save(dir & cstring"/elsewhere.cpp", cstring"out")
  await save(dir & cstring"/proj-other/fire.cpp", cstring"out")
  await save(ws & cstring"/../elsewhere.cpp", cstring"out2")
  link(dir & cstring"/linked-file.cpp", ws & cstring"/linked-file.cpp")
  writeText(dir & cstring"/linked-file.cpp", cstring"")
  await save(ws & cstring"/linked-file.cpp", cstring"out3")
  link(dir & cstring"/proj-other", ws & cstring"/linked-folder")
  await save(ws & cstring"/linked-folder/fire.cpp", cstring"out4")
  ck (await settled(0)).len == 2, "a file outside the opened folder runs nothing"
  ck $readText(dir & cstring"/elsewhere.cpp") == "out2", "and is still saved"

  # 5. Quick saves.
  await save(source, cstring"q1")
  discard await waitUntil(proc(): bool = exists(bin & cstring"/busy"))
  await pause(100)  # the command has read q1
  await save(source, cstring"q2")
  await save(source, cstring"q3")
  let quick = await settled(4)
  ck quick.len == 4 and "|q1|" in quick[2] and "|q3|" in quick[3],
    "three quick saves are two runs, the last with the last content: " & $quick

  # 6. A refusal.
  await save(source, cstring"refuse")
  discard await settled(5)
  ck window.answers[^1] == cstring"edit-needs-constant/7",
    "a refusal reaches the window: " & $window.answers[^1]
  ck $readText(source) == "refuse", "and the file stays saved"

  let limits = (sessionRunTimeoutMs, hardKillDelayMs)
  (sessionRunTimeoutMs, hardKillDelayMs) = (300, 300)
  await save(source, cstring"stuck")
  discard await waitUntil(proc(): bool = window.answers.len == 6)
  ck window.answers.len == 6 and window.answers[^1] == cstring"command-failed/7",
    "a command that ignores the request to stop is ended: " & $window.answers[^1]
  (sessionRunTimeoutMs, hardKillDelayMs) = limits

  # 7. A typed edit during a save's run.
  let wsLink = dir & cstring"/proj-link"
  link(ws, wsLink)
  data.workspaceFolder = wsLink
  await save(wsLink & cstring"/fire.cpp", cstring"v3")
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"rise_speed=2", tab: 3})
  let mixed = await settled(7)
  ck mixed.len == 7 and "|v3|" in mixed[5] and mixed[6].startsWith("--edit|rise_speed=2|"),
    "a typed edit waits for the save before it: " & $mixed
  ck mixed.len == 7 and mixed[5].split('|')[4] != mixed[6].split('|')[4],
    "each run has its own report file"
  ck mixed.len == 7 and mixed[5].startsWith("--edit-file|" & $wsLink & "/fire.cpp|"),
    "a folder opened through a link applies too, with the path as saved"
  data.workspaceFolder = ws
  ck "OVERLAP" notin mixed, "no two runs overlapped"

  # 8. A save that outlived its session.
  await save(source, cstring"v4")
  discard await waitUntil(proc(): bool = exists(bin & cstring"/busy"))
  await save(source, cstring"v5")
  killTarget(session & cstring"/hcr-launch.json")
  discard await waitUntil(proc(): bool = activeHcrSessionDir().len == 0)
  let ended = await settled(8)
  ck ended.len == 8 and "|v4|" in ended[7],
    "a save still waiting when the session ends is dropped: " & $ended
  ck window.answers.len == 9 and window.answers[^1] == cstring"applied/7",
    "and is not reported as anything: " & $window.answers
  ck $readText(source) == "v5", "and the file is saved"

  # 9. Without a session.
  setEnv(cstring"CODETRACER_HCR_APPLY_EDIT_CMD", bin & cstring"/command.sh")
  setEnv(cstring"CODETRACER_HCR_DRIVER", bin & cstring"/coordinator.sh")
  setEnv(cstring"CODETRACER_HCR_SOCKET", dir & cstring"/socket")
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"a=1", tab: 3})
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"a=2", tab: 3})
  let oneShot = await settled(10)
  ck oneShot.len == 10 and window.answers.len == 11 and
      window.answers[^1] == cstring"applied/3",
    "typed edits without a session are answered: " & $window.answers
  if oneShot.len == 10:
    let reports = [oneShot[8].split('|')[4], oneShot[9].split('|')[4]]
    ck reports[0] != reports[1] and
        ($readText(bin & cstring"/mode")).strip() == "700",
      "each has its own report directory: " & $reports
    ck not exists(parentPath(cstring(reports[0]))) and
        not exists(parentPath(cstring(reports[1]))),
      "and it is removed afterwards"

proc main() {.async.} =
  if hostPlatform() != cstring"linux":
    echo "SKIP: the scripts of this suite need Linux"
    exitProcess(0)
  let dir = makeTempDir()
  try:
    await runCases(dir)
  except:
    inc failedChecks
    echo "  [FAILED] the suite raised: ", getCurrentExceptionMsg()
  removeDir(dir)
  if checks != ExpectedChecks:
    inc failedChecks
    echo "  [FAILED] the suite ran ", checks, " of ", ExpectedChecks, " cases"
  echo checks, " check(s): ", checks - failedChecks, " OK, ", failedChecks, " FAILED"
  exitProcess(if failedChecks == 0: 0 else: 1)

discard main()
