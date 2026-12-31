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
## 2. A session without `"applyOnSave": true`: a save runs nothing, and the panel's
##    typed edit still arrives as `--edit`.
## 3. With `applyOnSave`: one save is one call, with `--edit-file`, the
##    absolute path and the session directory, and the saving tab gets the
##    answer.
## 4. A file outside the project folder runs nothing: another folder, one whose
##    name starts like the project folder's, one reached through `..`, two
##    reached through symbolic links inside the project folder, and one beside
##    it whose name has a backslash after the project folder's.
## 5. Three quick saves of one file: the command runs twice, never at the same
##    time, and the second run sees the last content. A file that became a link
##    out of the project folder while it waited is dropped. A page that loads
##    again during a run is told which edit is running, and another window is not.
## 6. A refusal reaches the window, and the file stays saved. A command that
##    ignores the request to stop is killed, with every process that a command
##    started, and later edits still run.
## 7. A typed edit during a save's run waits, and each has its own report file.
##    The session was launched from a link to the project folder, and the
##    command gets the path as it was saved. Another project is open by now: its
##    saves run nothing, and the command still runs in the session's folder.
## 8. A save that waited until the session ended is dropped.
## 9. Without a session, a typed edit's report goes to a new directory (mode
##    700), a different one each time, removed afterwards. Neither a lot of
##    output nor a process that the command leaves behind holds it up.
## 10. A command that still runs when CodeTracer quits is ended, with the
##    process it started, whichever shell `/bin/sh` is. A process that a finished
##    command left behind is not.
## 11. A report that is kept is not taken for the answer to a later run. Relative
##    paths in the environment are seen from where CodeTracer was started.
## 12. A typed edit that waits while another project is opened runs in neither,
##    and says so. So does one whose session has ended, although the new project
##    has a command of the same relative name.
## 13. A save that waits while its session ends and the next one starts is not
##    applied to the next one. A save made in the next one is.
## 14. A new buffer that is saved into the project is applied like any file.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node. Linux and Windows only launch sessions; the scripts need a POSIX shell.
## Writes only under one `mkdtemp` directory, which it removes, except for the
## session's socket, which the launch puts into the temporary directory.
##
## The suite sends no signal itself: every stand-in program ends by itself, at
## the latest when that directory is removed. A process is known by its number
## and its start time, which it left in a file.

import std/[asyncjs, jsffi, strutils]

import lib/src_relative_require
import ../lib/jslib
import ../index/[config, electron_vars, files, hcr_apply_edit, hcr_launch, ipc_utils,
  launch_config, served_client]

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
proc processState(pidFile: cstring): cstring {.importjs: """(function (p) {
  // 'not started' until the file holds a number above 1 and a start time.
  var fs = require('fs'), text = '';
  try { text = fs.readFileSync(p, 'utf8'); } catch (e) {}
  var known = /^([1-9][0-9]*) ([0-9]+)\n$$/.exec(text);
  if (!known || Number(known[1]) <= 1) { return 'not started'; }
  try {
    var stat = fs.readFileSync('/proc/' + known[1] + '/stat', 'utf8');
    var fields = stat.slice(stat.lastIndexOf(')') + 2).split(' ');  // from field 3 on
    return fields[19] === known[2] && fields[0] !== 'Z' ? 'alive' : 'ended';
  } catch (e) { return 'ended'; }
})(#)""".}
proc started(pidFile: cstring): bool = processState(pidFile) != cstring"not started"
proc alive(pidFile: cstring): bool = processState(pidFile) == cstring"alive"
proc ownProcess(): cstring {.importjs: """(function () {
  var stat = require('fs').readFileSync('/proc/self/stat', 'utf8');
  return process.pid + ' ' + stat.slice(stat.lastIndexOf(')') + 2).split(' ')[19] + '\n';
})()""".}
proc runSelf(dir, edit, shell: cstring): Future[void] {.importjs: """
  (function (dir, edit, shell) { return new Promise(function (done) {
    require('child_process').spawn(process.execPath, [process.argv[1]], {stdio: 'ignore',
      env: Object.assign({}, process.env, {CT_TEST_QUIT_DURING_RUN: dir,
        TMPDIR: dir + '/tmp', CT_TEST_QUIT_EDIT: edit, CT_TEST_QUIT_SHELL: shell})}).on('exit', done);
  }); })(#, #, #)""".}
proc findProgram(name: cstring): cstring {.importjs: """(function (name) {
  var fs = require('fs'), path = require('path');
  return (process.env.PATH || '').split(':').concat(['/bin', '/usr/bin'])
    .filter(function (dir) { return dir; })
    .map(function (dir) { return path.join(dir, name); })
    .find(function (file) { try { fs.accessSync(file, fs.constants.X_OK); return true; }
                            catch (e) { return false; } }) || '';
})(#)""".}
proc countIn(dir: cstring): int {.importjs: "require('fs').readdirSync(#).length".}
proc protect(dir: cstring; mode: int) {.importjs: "require('fs').chmodSync(#, #)".}
proc isLink(path: cstring): bool {.importjs:
  "require('fs').lstatSync(#).isSymbolicLink()".}
proc changeDir(dir: cstring) {.importjs: "process.chdir(#)".}
proc currentDir(): cstring {.importjs: "(process.cwd())@".}
proc unsetEnv(name: cstring) {.importjs: "(delete process.env[#])".}
proc lastAnswer(window: JsObject): cstring {.importjs: """
  (#.sent.filter(function (m) { return m.channel === 'CODETRACER::hcr-apply-edit-result'; })
    .pop().payload.message)""".}
proc saveDialogThatChooses(path: cstring): JsObject {.importjs: """
  ({showSaveDialog: function () {
    return Promise.resolve({canceled: false, filePath: #}); }})""".}
proc recordingWindow(): JsObject {.importjs: """(function () {
  var sent = [];
  return { sent: sent,
           webContents: { send: function (channel, payload) {
             sent.push({ channel: channel, payload: payload }); } } };
})()""".}
proc announced(window: JsObject): seq[cstring] {.importjs: """
  (#.sent.filter(function (m) { return m.channel === 'CODETRACER::hcr-apply-edit-started'; })
    .map(function (m) { return m.payload.edit + ('tab' in m.payload ? ' names a tab' : ''); }))""".}
proc isLastStarted(window: JsObject): bool {.importjs: """
  (#.sent.filter(function (m) { return m.channel.startsWith('CODETRACER::hcr-apply-edit-'); })
    .pop().channel.endsWith('-started'))""".}
  ## Whether the latest news of an edit is that its command started.
proc panelMistakes(window: JsObject): seq[cstring] {.importjs: """
  (function (sent) {
    // What the panel shows: an edit from its start until its own answer.
    var running = null, wrong = [], ended = 0, results = 0;
    sent.forEach(function (m) {
      switch (m.channel) {
      case 'CODETRACER::hcr-apply-edit-started':
        if (running !== null) { wrong.push(running + ' was not answered'); }
        running = m.payload.edit; break;
      case 'CODETRACER::hcr-apply-edit-ended':
        if ('tab' in m.payload) { wrong.push('the panel is told for a tab'); }
        ended++;
        if (m.payload.ran) {
          if (running === null) { wrong.push('an edit ended that was not running'); }
          running = null;
        } else if (m.payload.status === 'applied') { wrong.push('applied without running'); }
        break;
      case 'CODETRACER::hcr-apply-edit-result': results++; break;
      }
    });
    if (running !== null) { wrong.push(running + ' never ended'); }
    if (ended !== results) { wrong.push(ended + ' ended, ' + results + ' answered'); }
    return wrong;
  })(#.sent)""".}
proc refusedMeanwhile(window: JsObject): bool {.importjs: """
  (#.sent.some(function (m, i, sent) {
    var news = sent.slice(0, i).filter(function (n) {
      return n.channel === 'CODETRACER::hcr-apply-edit-started' || n.payload.ran; });
    return m.payload.status === 'no-edit-given' && m.payload.ran === false &&
           news.length > 0 && news[news.length - 1].channel.endsWith('-started');
  }))""".}
  ## Whether an edit without a text was refused while a command was running.
proc answers(window: JsObject): seq[cstring] {.importjs: """
  (#.sent.filter(function (m) { return m.channel === 'CODETRACER::hcr-apply-edit-result'; })
    .map(function (m) { return m.payload.status + '/' + m.payload.tab; }))""".}

# The request types of these have no name outside their module.
let saveFile = cast[proc(sender, request: JsObject): Future[void] {.nimcall.}](onSaveFile)
let saveUntitled =
  cast[proc(sender, request: JsObject): Future[void] {.nimcall.}](onSaveUntitled)

const
  # Opens the session: its socket, then the file the launch waits for.
  Coordinator = """#!/bin/sh
while [ $# -gt 0 ]; do
  case $1 in --socket) socket=$2; shift;; --session-dir) dir=$2; shift;; esac
  shift
done
: > "$socket"; sleep 0.2; : > "$dir/ready"
n=0
while [ -d "$dir" ] && [ ! -e "$dir/stop" ] && [ $n -lt 2400 ]; do
  sleep 0.05; n=$((n + 1))
done
rm -f "$socket"
"""
  Target = """#!/bin/sh
end=$(dirname "$0")/end-target; n=0
while [ ! -e "$end" ] && [ -e "$0" ] && [ $n -lt 2400 ]; do sleep 0.05; n=$((n + 1)); done
rm -f "$end"
"""
  # Records `<flag>|<value>|<session>|<file content>|<report>`. It reads the
  # file when it starts and then takes a while, so that calls can overlap.
  Command = """#!/bin/sh
here=$(dirname "$0")
linger() {
  n=0; while [ -e "$0" ] && [ $n -lt 2400 ]; do sleep 0.05; n=$((n + 1)); done
}
chatter() {  # the same, printing
  n=0
  while [ -e "$0" ] && [ $n -lt 2400 ]; do echo tick; sleep 0.05; n=$((n + 1)); done
}
record() {  # <pid> <name>: the file appears with its content
  stat=$(cat "/proc/$1/stat"); set -- "$1" "$2" ${stat##*) }
  echo "$1 ${22}" > "$here/$2.new"; mv "$here/$2.new" "$here/$2"
}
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
case $text in
  stuck) trap '' TERM; linger;;
  family)  # obeys, but its child does not
    (trap '' TERM; linger) & record $! child; wait;;
esac
mkdir "$here/busy" 2>/dev/null || echo OVERLAP >> "$here/calls"
echo "$text" > "$here/started"
pwd -P > "$here/cwd"
case $value in
  chatty) yes | head -c 9000000;;
  quit) trap 'echo > "$here/quit-asked"' TERM; record $$ quit-command
    linger & record $! quit-child; linger;;
  background) chatter & record $! left;;  # it holds the output open
  quit-late) linger & record $! late-child; record $$ late-command;;
  crash) exit 3;;
esac
sleep 0.1
while [ -e "$here/hold" ]; do sleep 0.02; done
status=applied
if [ "$text" = refuse ]; then status=edit-needs-constant; fi
echo "$flag|$value|$dir|$text|$report" >> "$here/calls"
stat -c '%a' "$(dirname "$report")" > "$here/mode"
printf '{"status":"%s","surfaceRow":"","message":"m","remedy":""}' "$status" > "$report"
rmdir "$here/busy"
"""

const ExpectedChecks = 68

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

  proc writeLaunchJson(extra: string; command = "BIN/command.sh") =
    writeText(ws & cstring"/.vscode/launch.json", cstring(
      """{"version": "0.2.0", "configurations": [{"name": "fire", "type": "x",
      "request": "launch", "program": "BIN/target.sh", "hcr": {
      "coordinator": "BIN/coordinator.sh", "targetSymbol": "f",
      "applyEditCommand": "COMMAND", "sessionDir": "SESSION" EXTRA}}]}"""
      .replace("COMMAND", command).multiReplace(("BIN", $bin), ("SESSION", $session), ("EXTRA", extra))))

  proc calls(): seq[string] =
    for line in ($readText(bin & cstring"/calls")).splitLines:
      if line.len > 0: result.add line

  proc waitUntil(what: proc(): bool; tries = 1200): Future[bool] {.async.} =
    for _ in 0 ..< tries:
      if what(): return true
      await pause(25)
    return false

  proc settled(count: int): Future[seq[string]] {.async.} =
    ## The calls once `count` have arrived and no further one follows.
    discard await waitUntil(proc(): bool = calls().len >= count)
    await pause(700)
    return calls()

  proc answered(count: int): Future[cstring] {.async.} =
    ## The last answer once `count` have reached the window.
    discard await waitUntil(proc(): bool = window.answers.len >= count)
    return if window.answers.len == count: window.answers[^1]
           else: cstring("not " & $count & " answers: " & $window.answers)

  proc reading(text: string) {.async.} =
    ## Wait until the command has read `text`. It goes on after `release`.
    discard await waitUntil(proc(): bool =
      ($readText(bin & cstring"/started")).strip() == text)

  proc release() = removeDir(bin & cstring"/hold")

  proc save(path, text: cstring; tab = 7) {.async.} =
    await saveFile(jsUndefined, js{name: path, raw: text, saveAs: false, tab: tab})

  proc endTarget() = writeText(bin & cstring"/end-target", cstring"")

  # The suite's own look at a process.
  block:
    let file = dir & cstring"/pid"
    var wrong: seq[string]
    for text in ["", "\n", "0 5\n", "1 5\n", "-1 5\n", "text\n", "42\n", "42 5"]:
      writeText(file, cstring(text))
      if processState(file) != cstring"not started": wrong.add escape(text)
    ck wrong.len == 0 and not started(dir & cstring"/none"),
      "a file without a whole record names no process: " & $wrong
    writeText(file, ownProcess())
    let own = processState(file)
    writeText(file, cstring(($ownProcess()).split(' ')[0] & " 5\n"))
    ck own == cstring"alive" and processState(file) == cstring"ended",
      "a number that another process has by now is not taken for it: " & $own

  # 1. No session.
  writeLaunchJson(""", "applyOnSave": true""")
  await save(source, cstring"v0")
  ck $readText(source) == "v0" and (await settled(0)).len == 0,
    "without a session a save writes the file and runs nothing"

  # 2. A session that did not ask for it.
  proc asksFor(value: string): bool =
    writeLaunchJson(""", "applyOnSave": """ & value)
    let configs = getLaunchConfigsForWorkspace(ws)
    return configs.len == 1 and configs[0].hcr.applyOnSave
  ck asksFor("true") and not asksFor("\"true\"") and not asksFor("1"),
    "only `true` asks for it, not \"true\" or 1"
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
  ck window.announced == @[cstring"rise_speed=5.4"],
    "and is told that the edit is being applied: " & $window.announced

  # 3. A session that asked for it.
  endTarget()
  ck await waitUntil(proc(): bool = activeHcrSessionDir().len == 0),
    "the first session ends with its target"
  writeLaunchJson(""", "applyOnSave": true""")
  await pause(300)
  let wsLink = dir & cstring"/proj-link"
  link(ws, wsLink)
  data.workspaceFolder = wsLink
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
  ck window.announced == @[cstring"rise_speed=5.4", source] and not window.isLastStarted,
    "and it was told first that the command had started: " & $window.announced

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
  await save(ws & cstring"\fire.cpp", cstring"out5")
  ck (await settled(0)).len == 2, "a file outside the project folder runs nothing"
  ck $readText(dir & cstring"/elsewhere.cpp") == "out2", "and is still saved"

  # 5. Quick saves.
  writeText(bin & cstring"/hold", cstring"")
  await save(source, cstring"q1")
  await reading("q1")
  ck window.isLastStarted, "while the command runs, the last answer is out of date"
  let reloaded = recordingWindow()
  mainWindow = reloaded
  runAsClient(js{}, tellRunningEdit)
  ck reloaded.announced.len == 0,
    "another window is not told about the running edit: " & $reloaded.announced
  tellRunningEdit()
  ck reloaded.announced == @[source],
    "a page that loaded again is told about it: " & $reloaded.announced
  mainWindow = window
  await save(source, cstring"q2")
  await save(source, cstring"q3")
  let moving = ws & cstring"/moving.cpp"
  await save(moving, cstring"q4")
  removeDir(moving)
  link(dir & cstring"/linked-file.cpp", moving)
  release()
  let quick = await settled(4)
  ck quick.len == 4 and "|q1|" in quick[2] and "|q3|" in quick[3],
    "three quick saves are two runs, the last with the last content: " & $quick
  ck "moving.cpp" notin $quick, "a file that is a link out by its turn is dropped"

  # 6. A refusal.
  await save(source, cstring"refuse")
  let refusal = await answered(5)
  ck refusal == cstring"edit-needs-constant/7",
    "a refusal reaches the window: " & $refusal
  ck $readText(source) == "refuse", "and the file stays saved"

  let limits = (sessionRunTimeoutMs, hardKillDelayMs)
  (sessionRunTimeoutMs, hardKillDelayMs) = (300, 300)
  await save(source, cstring"stuck")
  let stuck = await answered(6)
  ck stuck == cstring"command-failed/7",
    "a command that ignores the request to stop is ended: " & $stuck
  sessionRunTimeoutMs = 4000  # time enough to start its child
  await save(source, cstring"family")
  let family = await answered(7)
  ck family == cstring"command-failed/7" and started(bin & cstring"/child"),
    "a command that is told to stop is reported: " & $family
  await pause(300)
  ck not alive(bin & cstring"/child"), "and nothing that it started is still running"
  (sessionRunTimeoutMs, hardKillDelayMs) = limits

  # 7. A typed edit during a save's run, with another project opened.
  let other = dir & cstring"/other"
  data.workspaceFolder = other
  writeText(other & cstring"/x", cstring"")
  await save(other & cstring"/fire.cpp", cstring"v3")
  await save(wsLink & cstring"/fire.cpp", cstring"v3")
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"rise_speed=2", tab: 3})
  let mixed = await settled(7)
  ck mixed.len == 7 and "|v3|" in mixed[5] and mixed[6].startsWith("--edit|rise_speed=2|"),
    "a typed edit waits for the save before it: " & $mixed
  ck mixed.len == 7 and mixed[5].split('|')[4] != mixed[6].split('|')[4],
    "each run has its own report file"
  ck mixed.len == 7 and mixed[5].startsWith("--edit-file|" & $wsLink & "/fire.cpp|"),
    "a project folder that is a link applies too, with the path as saved"
  ck $readText(other & cstring"/fire.cpp") == "v3" and $other notin $mixed,
    "a save in the other project is only a save"
  ck ($readText(bin & cstring"/cwd")).strip() == $ws,
    "the command runs in the session's project folder"
  data.workspaceFolder = ws
  ck "OVERLAP" notin mixed, "no two runs overlapped"

  # 8. A save that outlived its session.
  writeText(bin & cstring"/hold", cstring"")
  await save(source, cstring"v4")
  await reading("v4")
  await save(source, cstring"v5")
  endTarget()
  discard await waitUntil(proc(): bool = activeHcrSessionDir().len == 0)
  release()
  let ended = await settled(8)
  ck ended.len == 8 and "|v4|" in ended[7],
    "a save still waiting when the session ends is dropped: " & $ended
  ck window.answers.len == 10 and window.answers[^1] == cstring"applied/7",
    "and is not reported as anything: " & $window.answers
  ck $readText(source) == "v5", "and the file is saved"

  # 9. Without a session.
  setEnv(cstring"CODETRACER_HCR_APPLY_EDIT_CMD", bin & cstring"/command.sh")
  setEnv(cstring"CODETRACER_HCR_DRIVER", bin & cstring"/coordinator.sh")
  setEnv(cstring"CODETRACER_HCR_SOCKET", dir & cstring"/socket")
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"a=1", tab: 3})
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"a=2", tab: 3})
  let oneShot = await settled(10)
  ck oneShot.len == 10 and window.answers.len == 12 and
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
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"chatty", tab: 4})
  let chatty = await answered(13)
  ck chatty == cstring"applied/4",
    "a command may print more than CodeTracer keeps: " & $chatty
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"background", tab: 5})
  let left = await answered(14)
  ck left == cstring"applied/5" and alive(bin & cstring"/left"),
    "a process that the command leaves behind holds nothing up: " & $left
  await pause(700)
  ck alive(bin & cstring"/left"), "and it may go on printing"

  # 10. CodeTracer quits during a run.
  var shells: seq[string]
  let quitTmp = dir & cstring"/tmp/quit"
  writeText(quitTmp, cstring"")
  removeDir(quitTmp)
  for name in ["sh", "dash", "bash", "busybox"]:
    let program = findProgram(cstring(name))
    if program.len == 0:
      echo "  (no ", name, " on this machine)"
      continue
    # busybox is a shell only when it is called `sh`.
    let shell = dir & cstring("/shell-" & name & "/sh")
    writeText(dir & cstring("/shell-" & name & "/x"), cstring"")
    link(program, shell)
    for file in ["/quit-child", "/quit-command", "/quit-asked"]:
      removeDir(bin & cstring(file))
    await runSelf(dir, cstring"quit", shell)
    let gone = started(bin & cstring"/quit-child") and
      started(bin & cstring"/quit-command") and
      await waitUntil(proc(): bool = not alive(bin & cstring"/quit-child") and
        not alive(bin & cstring"/quit-command"), tries = 200)
    if not gone: shells.add name & " leaves it running"
    if not exists(bin & cstring"/quit-asked"): shells.add name & " did not ask first"
  ck shells.len == 0,
    "a command that still runs when CodeTracer quits is asked to stop, then " &
    "killed with its child, under every shell: " & $shells
  removeDir(bin & cstring"/quit-child")  # else the quit comes at once
  await runSelf(dir, cstring"quit-late", cstring"/bin/sh")
  await pause(700)
  ck started(bin & cstring"/late-command") and not alive(bin & cstring"/late-command") and
      alive(bin & cstring"/late-child"),
    "a process that a finished command left behind survives a quit right after it"
  ck countIn(dir & cstring"/tmp") == 0, "a quit leaves no report directory behind"

  # 11. A kept report, and relative paths.
  let startedIn = currentDir()
  changeDir(dir)
  setEnv(cstring"CODETRACER_HCR_REPORT", cstring"kept.json")
  proc typed2(edit: string): Future[cstring] {.async.} =
    let before = window.answers.len
    await onHcrApplyEdit(jsUndefined, js{edit: cstring(edit), tab: 6})
    return await answered(before + 1)
  # The programs are the exception: named by a relative path they are refused.
  proc refusedFor(variable, value, edit: string): Future[bool] {.async.} =
    let was = nodeEnv(cstring(variable))
    setEnv(cstring(variable), cstring(value))
    let answer = await typed2(edit)
    setEnv(cstring(variable), was)
    return answer == cstring"not-configured/6" and variable in $window.lastAnswer and
      value in $window.lastAnswer and ("|" & edit & "|") notin $calls()
  ck await refusedFor("CODETRACER_HCR_APPLY_EDIT_CMD", "bin/command.sh", "r=1"),
    "a command named by a relative path is refused: " & $window.lastAnswer
  ck await refusedFor("CODETRACER_HCR_APPLY_EDIT_INTERPRETER", "bin/sh", "r=2"),
    "and its interpreter: " & $window.lastAnswer
  ck await refusedFor("CODETRACER_HCR_DRIVER", "bin/coordinator.sh", "r=3"),
    "and the driver: " & $window.lastAnswer
  ck await refusedFor("CODETRACER_HCR_DRIVER", "no-such-driver", "r=4"),
    "and a bare name that is not there: " & $window.lastAnswer
  let kept = await typed2("a=3")
  ck kept == cstring"applied/6" and exists(dir & cstring"/kept.json"),
    "the report's relative path is seen from where CodeTracer was started: " & $kept
  let crashed = await typed2("crash")
  ck crashed == cstring"command-failed/6",
    "a command that crashes does not get the answer of the run before: " & $crashed
  writeText(dir & cstring"/reports/real.json", cstring"")
  link(dir & cstring"/reports/real.json", dir & cstring"/reports/link.json")
  setEnv(cstring"CODETRACER_HCR_REPORT", cstring"reports/link.json")
  let linked = await typed2("a=4")
  protect(dir & cstring"/reports", 0o555)
  let crashedAgain = await typed2("crash")
  protect(dir & cstring"/reports", 0o755)
  ck linked == cstring"applied/6" and crashedAgain == cstring"command-failed/6" and
      isLink(dir & cstring"/reports/link.json"),
    "nor when its directory is read-only, and a link to the report stays: " &
    $linked & " " & $crashedAgain
  # A directory cannot be emptied or removed like a file, not even by root.
  writeText(bin & cstring"/hold", cstring"")
  let asked = window.answers.len
  setEnv(cstring"CODETRACER_HCR_REPORT", cstring"kept.json")
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"e=1", tab: 6})
  setEnv(cstring"CODETRACER_HCR_REPORT", cstring"reports")
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"e=2", tab: 6})
  unsetEnv(cstring"CODETRACER_HCR_REPORT")
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"e=3", tab: 6})
  release()
  discard await answered(asked + 3)
  let refused = window.answers[asked .. ^1]
  ck refused == @[cstring"applied/6", cstring"command-failed/6", cstring"applied/6"] and
      "|e=2|" notin $calls() and "|e=3|" in $calls(),
    "when it cannot be emptied the edit does not run, and the next one does: " &
    $refused
  changeDir(bin)
  setEnv(cstring"CODETRACER_HCR_APPLY_EDIT_INTERPRETER", cstring"sh")
  ck await refusedFor("CODETRACER_HCR_APPLY_EDIT_CMD", "command.sh", "r=5"),
    "an interpreter's script is named in full: " & $window.lastAnswer
  let interpreted = await typed2("a=5")
  ck interpreted == cstring"applied/6",
    "and an interpreter named by a bare name is looked up: " & $interpreted
  unsetEnv(cstring"CODETRACER_HCR_APPLY_EDIT_INTERPRETER")
  setEnv(cstring"CODETRACER_HCR_APPLY_EDIT_CMD", bin & cstring"/command.sh")
  changeDir(startedIn)

  # 12. A typed edit that waits while another project is opened.
  proc ranFor(edit: string): bool = ("|" & edit & "|") in $calls()
  writeText(bin & cstring"/hold", cstring"")
  var before = window.answers.len
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"b=1", tab: 6})
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"b=2", tab: 6})
  data.workspaceFolder = other
  release()
  let moved = await answered(before + 2)
  ck moved == cstring"edit-dropped/6" and "another project" in $window.lastAnswer,
    "an edit whose project is no longer open is reported as dropped: " & $moved
  ck ranFor("b=1") and not ranFor("b=2"), "and does not run"
  data.workspaceFolder = ws

  # The same with a session, whose command has a relative name.
  writeText(ws & cstring"/scripts/apply.sh", Command)
  writeText(other & cstring"/scripts/apply.sh",
    cstring("#!/bin/sh\n: > \"$(dirname \"$0\")/ran\"\n"))
  writeLaunchJson(""", "applyOnSave": true""", command = "scripts/apply.sh")
  await onHcrLaunchTarget(jsUndefined, js{})
  # In a session that goes on, too, unless its own project is open again.
  writeText(ws & cstring"/scripts/hold", cstring"")
  before = window.answers.len
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"d=1", tab: 6})
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"d=2", tab: 6})
  data.workspaceFolder = other
  removeDir(ws & cstring"/scripts/hold")
  let left2 = await answered(before + 2)
  ck left2 == cstring"edit-dropped/6" and "another project" in $window.lastAnswer and
      "|d=2|" notin $readText(ws & cstring"/scripts/calls"),
    "nor does it run when its session goes on: " & $left2
  writeText(ws & cstring"/scripts/hold", cstring"")
  data.workspaceFolder = ws
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"d=3", tab: 6})
  data.workspaceFolder = other
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"d=4", tab: 6})
  data.workspaceFolder = ws
  removeDir(ws & cstring"/scripts/hold")
  let returned = await answered(before + 4)
  ck returned == cstring"applied/6" and
      "|d=4|" in $readText(ws & cstring"/scripts/calls"),
    "one typed for the session runs once its project is open again: " & $returned

  writeText(ws & cstring"/scripts/hold", cstring"")
  before = window.answers.len
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"c=1", tab: 6})
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"c=2", tab: 6})
  endTarget()
  discard await waitUntil(proc(): bool = activeHcrSessionDir().len == 0)
  data.workspaceFolder = other
  removeDir(ws & cstring"/scripts/hold")
  let orphaned = await answered(before + 2)
  ck orphaned == cstring"edit-dropped/6" and "session" in $window.lastAnswer,
    "an edit whose session has ended is reported as dropped: " & $orphaned
  await pause(300)
  ck "|c=1|" in $readText(ws & cstring"/scripts/calls") and
      "|c=2|" notin $readText(ws & cstring"/scripts/calls"),
    "a relative command is the project's own, and the dropped edit does not run"
  ck not exists(other & cstring"/scripts/ran"),
    "the other project's command of the same name is not run"
  data.workspaceFolder = ws

  # 13. The next session of the same project.
  writeLaunchJson(""", "applyOnSave": true""")
  await onHcrLaunchTarget(jsUndefined, js{})
  writeText(bin & cstring"/hold", cstring"")
  let second = ws & cstring"/second.cpp"
  await save(source, cstring"n1")
  await reading("n1")
  await save(source, cstring"n2")
  await save(second, cstring"n3")
  endTarget()
  discard await waitUntil(proc(): bool = activeHcrSessionDir().len == 0)
  await onHcrLaunchTarget(jsUndefined, js{})
  let reopened = activeHcrSessionDir().len > 0
  await save(source, cstring"n4")
  release()
  discard await waitUntil(proc(): bool = "|n4|" in $calls())
  await pause(700)
  let next = $calls()
  ck reopened and "|n1|" in next and "|n3|" notin next and next.count("|n4|") == 1,
    "only what was saved in the next session is applied to it: " & next

  # 14. A new buffer.
  electron.dialog = saveDialogThatChooses(ws & cstring"/new.cpp")
  before = window.answers.len
  await saveUntitled(jsUndefined, js{name: cstring"#untitled0", raw: cstring"u1",
    saveAs: true, tab: 9})
  let untitled = await answered(before + 1)
  ck untitled == cstring"applied/9" and
      ("--edit-file|" & $ws & "/new.cpp|") in $calls(),
    "a new buffer that is saved into the project is applied: " & $untitled

  # 15. An edit without a text, while another one's command runs.
  writeText(bin & cstring"/hold", cstring"")
  before = window.answers.len
  await save(source, cstring"v15")
  await reading("v15")
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"", tab: 3})
  ck window.answers[^1] == cstring"no-edit-given/3" and window.refusedMeanwhile,
    "it is refused at once, and the panel is told that it never ran: " &
      $window.answers[^1]
  release()
  discard await answered(before + 2)
  setEnv(cstring"CODETRACER_HCR_EDIT", cstring"env=1")
  await onHcrApplyEdit(jsUndefined, js{edit: cstring"", tab: 3})
  discard await answered(before + 3)
  unsetEnv(cstring"CODETRACER_HCR_EDIT")
  ck window.announced[^1] == cstring"env=1",
    "an edit from the environment is shown with its text: " & $window.announced[^1]
  endTarget()
  discard await waitUntil(proc(): bool = activeHcrSessionDir().len == 0)

  let idle = recordingWindow()
  mainWindow = idle
  tellRunningEdit()
  ck idle.announced.len == 0, "when no command runs, there is nothing to tell"
  mainWindow = window

  let mistakes = window.panelMistakes
  ck mistakes.len == 0,
    "through all of this the panel shows each edit until its own answer: " & $mistakes

proc quitDuringRun(dir: cstring) =
  ## The other half of case 10, in a process of its own: it quits while the
  ## command, its child and their refusal to stop are still there, or right
  ## after the command has ended.
  setEnv(cstring"CODETRACER_HCR_APPLY_EDIT_CMD", dir & cstring"/bin/command.sh")
  setEnv(cstring"CODETRACER_HCR_DRIVER", dir & cstring"/bin/coordinator.sh")
  setEnv(cstring"CODETRACER_HCR_SOCKET", dir & cstring"/socket")
  hardKillDelayMs = 1000
  posixShell = nodeEnv(cstring"CT_TEST_QUIT_SHELL")
  discard onHcrApplyEdit(jsUndefined, js{edit: nodeEnv(cstring"CT_TEST_QUIT_EDIT"), tab: 1})

proc main() {.async.} =
  if nodeEnv(cstring"CT_TEST_QUIT_DURING_RUN").len > 0:
    let dir = nodeEnv(cstring"CT_TEST_QUIT_DURING_RUN")
    quitDuringRun(dir)
    for _ in 0 ..< 1200:
      if started(dir & cstring"/bin/quit-child"): break
      if started(dir & cstring"/bin/late-command") and
          not alive(dir & cstring"/bin/late-command"):
        await pause(100)  # until node knows it too, still well before 500 ms
        break
      await pause(25)
    exitProcess(0)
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
