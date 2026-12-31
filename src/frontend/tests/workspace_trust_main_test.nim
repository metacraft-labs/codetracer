## workspace_trust_main_test.nim — the desktop main process's side of
## workspace trust (`index/workspace_trust.nim`), run without Electron.
##
## The cases:
##
## 1. An answer of `ct trust answer --json` is read only when it is exactly
##    that: a missing or mistyped field, a problem or a folder without identity
##    is "restricted, unread".
## 2. `ct` fails, runs past its time, or prints no JSON: restricted, unread.
## 3. `ct` that is not given by an absolute path is not started.
## 4. The folder reaches `ct` as one word, whatever it is called, without a
##    shell, and `ct` runs from the user's home, not from the workspace.
## 5. The dialog's guard accepts one answer, from its own window's main frame,
##    for its question and folder, after a second of quiet that every show,
##    focus and move starts again, and a key pressed within it.
## 6. A choice names a folder from the levels `ct` gave, never one the page
##    sent; a refused level is not chosen.
## 7. What the dialog shows: control and direction characters and line
##    separators made visible, long paths shortened in the middle, never inside
##    a character made visible, and kept whole for selecting.
## 8. The dialog's session loads only the dialog's own files.
##
## What stands in for the real thing: `ct` is a shell script, started as a real
## child process. Folders and files are real.
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, under node).

import std/[asyncjs, jsffi, strutils]
from std/unicode import runeLen

import ../index/workspace_trust
import ../../common/workspace_trust_words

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
  ## A promise that never settles must not look like a pass.
proc makeTempDir(): cstring {.importjs: """(function () {
  var os = require('os'), path = require('path'), fs = require('fs');
  return fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'ct-trust-main-')));
})()""".}
proc removeTree(path: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}
proc writeScript(path, text: cstring) {.importjs:
  "require('fs').writeFileSync(#, #, {mode: 0o700})".}
proc makeDir(path: cstring) {.importjs:
  "require('fs').mkdirSync(#, {recursive: true})".}
proc exists(path: cstring): bool {.importjs: "require('fs').existsSync(#)".}
proc readText(path: cstring): cstring {.importjs:
  "require('fs').readFileSync(#, 'utf8')".}
proc homeDir(): cstring {.importjs: "require('fs').realpathSync(require('os').homedir())".}
proc nowMs(): float {.importjs: "Date.now()".}
proc prependPath(dir: cstring) {.importjs:
  "(process.env.PATH = # + require('path').delimiter + process.env.PATH)".}

const Good = """{"workspace":"/w/app","identity":"fs2:1:2:3","trusted":true,
"answered":false,"folder":"/w","since":"2026-12-31T00:00:00Z","unkept":false,
"unkeptWhy":"","problem":"","ledger":"/u/grants/v1/projects.tsv",
"levels":[{"folder":"/w/app","refusal":""},{"folder":"/w","refusal":""},
{"folder":"/","refusal":"is the file system's root"}]}"""

proc replaced(text, field, value: string): string =
  ## `Good` with one field's value written differently.
  let start = text.find("\"" & field & "\":")
  let valueStart = start + field.len + 3
  var stop = valueStart
  if text[valueStart] == '"':
    stop = text.find('"', valueStart + 1) + 1
  else:
    while text[stop] notin {',', '}'}: inc stop
  text[0 ..< valueStart] & value & text[stop .. ^1]

proc readsAnswers() =
  let good = readTrustAnswer(Good)
  ck good.state == tsTrusted and good.workspace == "/w/app" and
    good.identity == "fs2:1:2:3" and good.folder == "/w" and
    good.since == "2026-12-31T00:00:00Z" and good.levels.len == 3 and
    good.levels[2].refusal.len > 0 and
    good.ledger == "/u/grants/v1/projects.tsv",
    "a clean answer is read whole"
  ck readTrustAnswer(Good.replaced("trusted", "false")).state == tsRestricted,
    "an answer without trust is restricted"
  var bad: seq[(string, string)]
  bad.add ("not JSON", "not json")
  bad.add ("not an object", "[1]")
  bad.add ("empty", "")
  bad.add ("trusted as text", Good.replaced("trusted", "\"true\""))
  bad.add ("no trusted", Good.replace("\"trusted\":true,", ""))
  bad.add ("no identity", Good.replace("\"identity\":\"fs2:1:2:3\",", ""))
  bad.add ("empty identity", Good.replaced("identity", "\"\""))
  bad.add ("empty workspace", Good.replaced("workspace", "\"\""))
  bad.add ("a problem", Good.replaced("problem", "\"cannot read\""))
  bad.add ("levels not a list", Good.replace("\"levels\":[", "\"levels\":{\"a\":[").replace("]}", "]}}"))
  bad.add ("a level without refusal",
           Good.replace("{\"folder\":\"/w\",\"refusal\":\"\"}", "{\"folder\":\"/w\"}"))
  bad.add ("too long", Good & repeat(' ', MaxAnswerBytes))
  for (name, text) in bad:
    ck readTrustAnswer(text).state == tsUnread,
      "an answer that is " & name & " is restricted, unread"

const PrintsGood = "cat <<'JSON'\n" & Good & "\nJSON"
  ## Prints `Good` whatever quotes it holds.

proc fakeCt(dir, name, body: string): string =
  result = dir & "/" & name
  writeScript(cstring(result), cstring("#!/bin/sh\n" & body & "\n"))

proc failures(dir: string) {.async.} =
  let failing = fakeCt(dir, "ct-fails", PrintsGood & "\nexit 1")
  let a = await askTrustWith(failing, dir)
  ck a.state == tsUnread, "a ct that fails gives restricted, unread"

  let slow = fakeCt(dir, "ct-slow", "sleep 10\n" & PrintsGood)
  let started = nowMs()
  let b = await askTrustWith(slow, dir, timeoutMs = 300)
  ck b.state == tsUnread and nowMs() - started < 5000,
    "a ct that runs past its time is stopped: restricted, unread"

  let garbled = fakeCt(dir, "ct-garbled", "echo 'Trusted: yes'")
  let c = await askTrustWith(garbled, dir)
  ck c.state == tsUnread, "a ct that prints no JSON gives restricted, unread"

  let clean = fakeCt(dir, "ct-clean", PrintsGood)
  let d = await askTrustWith(clean, dir)
  ck d.state == tsTrusted, "control: a ct that answers cleanly is read"
  if d.state != tsTrusted: echo "    (", d.problem, ")"

proc notFromPath(dir: string) {.async.} =
  let bin = dir & "/bin"
  makeDir(cstring(bin))
  let marker = dir & "/started"
  discard fakeCt(bin, "ct", "touch '" & marker & "'\n" & PrintsGood)
  prependPath(cstring(bin))
  let a = await askTrustWith("ct", dir)
  ck a.state == tsUnread and not exists(cstring(marker)),
    "a ct found on PATH is not started"
  let b = await askTrustWith("bin/ct", dir)
  ck b.state == tsUnread and not exists(cstring(marker)),
    "a ct given by a relative path is not started"
  # node's `spawn` throws for a path holding a NUL: that is a failure to
  # start, answered as unread, not an exception.
  var unreadNotRaised = false
  try:
    let c = await askTrustWith(bin & "/c\x00t", dir)
    unreadNotRaised = c.state == tsUnread
  except: discard
  ck unreadNotRaised, "a ct that cannot even be spawned is restricted, unread"

proc oneWord(dir: string) {.async.} =
  let seen = dir & "/argv"
  let where = dir & "/cwd"
  let echoing = fakeCt(dir, "ct-echo",
    "for a in \"$@\"; do printf '%s\\0' \"$a\"; done > '" & seen & "'; " &
    "pwd -P > '" & where & "'\n" & PrintsGood)
  let pwned = dir & "/pwned"
  let folder = dir & "/-odd \"q\" 'x'\nline $(touch " & pwned & ")"
  makeDir(cstring(folder))
  discard await askTrustWith(echoing, folder)
  let words = ($readText(cstring(seen))).split('\0')
  ck words == @["trust", "answer", "--json", "--", folder, ""],
    "the folder reaches ct as one word, after --"
  ck not exists(cstring(pwned)), "no shell reads the folder's name"
  ck ($readText(cstring(where))).strip == $homeDir(),
    "ct runs from the user's home, not from the workspace"
  ck decisionArgs(tcThisFolder, folder) == @["trust", "add", "--", folder] and
    decisionArgs(tcNotNow, folder) == @["trust", "decline", "--", folder],
    "a decision is recorded with the folder after --"

proc guard() =
  let t = 1_000_000.0
  var g = startGuard(7, "fs2:1:2:3", 42, t)
  ck not g.mayAccept(t + QuietMs - 1, 42, true, 7, "fs2:1:2:3"),
    "no answer in the first second after the dialog is shown"
  ck g.mayAccept(t + QuietMs, 42, true, 7, "fs2:1:2:3"),
    "control: the answer counts after the quiet second"
  g.rearm(t + 1500)
  ck not g.mayAccept(t + 2000, 42, true, 7, "fs2:1:2:3") and
    g.mayAccept(t + 2500, 42, true, 7, "fs2:1:2:3"),
    "a focus, move or key starts the second again"
  g.rearm(t + 100)
  ck g.mayAccept(t + 2500, 42, true, 7, "fs2:1:2:3"),
    "an earlier event does not shorten the quiet time"
  var k = startGuard(8, "fs2:1:2:3", 42, t)
  k.keyPressed(t + 500)
  ck not k.mayAccept(t + 1200, 42, true, 8, "fs2:1:2:3") and
    k.mayAccept(t + 1500, 42, true, 8, "fs2:1:2:3"),
    "a key in the quiet second starts it again"
  k.keyPressed(t + 3000)
  ck k.mayAccept(t + 3000, 42, true, 8, "fs2:1:2:3"),
    "a key after the quiet second (Return on a chosen button) can answer"
  ck not g.mayAccept(t + 9000, 43, true, 7, "fs2:1:2:3"),
    "an answer from another window (the project's page) is refused"
  ck not g.mayAccept(t + 9000, 42, false, 7, "fs2:1:2:3"),
    "an answer from a frame inside the dialog is refused"
  ck not g.mayAccept(t + 9000, 42, true, 6, "fs2:1:2:3"),
    "an answer to an earlier question is refused"
  ck not g.mayAccept(t + 9000, 42, true, 7, "fs2:1:2:4"),
    "an answer about another folder at the same path is refused"
  g.answered = true
  ck not g.mayAccept(t + 9000, 42, true, 7, "fs2:1:2:3"),
    "a second answer is refused"

proc choices() =
  let v = readTrustAnswer(Good)
  ck v.chosenFolder(tcThisFolder, 0) == "/w/app" and
    v.chosenFolder(tcFolderAbove, 1) == "/w" and
    v.chosenFolder(tcNotNow, 0) == "/w/app",
    "a choice names a folder from ct's levels"
  ck v.chosenFolder(tcFolderAbove, 2) == "" and
    v.chosenFolder(tcFolderAbove, 0) == "" and
    v.chosenFolder(tcFolderAbove, 9) == "" and
    v.chosenFolder(tcFolderAbove, -1) == "",
    "a refused, missing or wrong level names no folder"
  var refused = v
  refused.levels[0].refusal = "is your home folder"
  ck refused.chosenFolder(tcThisFolder, 0) == "",
    "a workspace that cannot be trusted is not chosen"

proc shown() =
  let bidi = "/w/\u202Egnp.exe\u2066x\u200By\n\x1b[2J"
  let (short, whole) = shownPath(bidi)
  ck whole == "/w/\\u{202e}gnp.exe\\u{2066}x\\u{200b}y\\x0a\\x1b[2J" and
    short == whole,
    "control and direction characters are shown, not obeyed"
  let long = "/home/someone/" & repeat("a", 200) & "/project"
  let (s, w) = shownPath(long, most = 40)
  ck w == long and s.runeLen == 40 and s.startsWith("/home/some") and
    s.endsWith("a/project") and "…" in s,
    "a long path is shortened in the middle and kept whole"
  ck shownPath("/w/\xff\xfe").whole == "/w/\\xff\\xfe",
    "a name that is not UTF-8 shows its bytes"
  ck shownPath("/w/a\u2028b\u2029c").whole == "/w/a\\u{2028}b\\u{2029}c",
    "line and paragraph separators are shown, not obeyed"
  let marks = "/a" & repeat("\u202E", 30)
  ck shownPath(marks, most = 9).short ==
    "/a" & repeat("\\u{202e}", 2) & "…" & repeat("\\u{202e}", 4),
    "shortening never cuts a character that was made visible"

proc loads() =
  let pub = "/opt/ct/public"
  ck dialogMayLoad(pub, "file:///opt/ct/public/trust/dialog.html") and
    dialogMayLoad(pub, "file:///opt/ct/public/resources/fonts/SpaceGrotesk-Regular.woff2"),
    "control: the dialog's own files load"
  ck not dialogMayLoad(pub, "file:///opt/ct/public/trust/dialog.html?x=1") and
    not dialogMayLoad(pub, "file:///opt/ct/public/trust/preload.js") and
    not dialogMayLoad(pub, "file:///opt/ct/public/index.html") and
    not dialogMayLoad(pub, "file:///opt/ct/public/trust/../index.html") and
    not dialogMayLoad(pub, "https://example.org/trust/dialog.html") and
    not dialogMayLoad(pub, "file:///opt/ct/public2/trust/dialog.html"),
    "the dialog's session loads nothing else"

proc main() {.async.} =
  failUnlessFinished()
  echo "[Suite] the desktop main process asks ct about trust"
  let dir = $makeTempDir()
  try:
    readsAnswers()
    await failures(dir)
    await notFromPath(dir)
    await oneWord(dir)
    guard()
    choices()
    shown()
    loads()
  except:
    inc failedChecks
    echo "  [FAILED] the suite raised: ", getCurrentExceptionMsg()
  removeTree(cstring(dir))
  echo "CHECKS: ", checks
  exitProcess(if failedChecks > 0 or checks != 46: 1 else: 0)

discard main()
