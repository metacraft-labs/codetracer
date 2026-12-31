## `--review-session` as the Electron main process reads it: the real
## `index/args.parseArgs` on real files, in a temporary folder of the test's own.
## The session is in the start options the window gets, and the file `ct` wrote for
## it is gone, whichever way the arguments end; any other file stays.
## Lane: `main-process`, run under node.

import std/jsffi

import lib/src_relative_require
import ../index/config
import ../index/args

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc setArgv(a, b, c, d: cstring)
  {.importjs: "process.argv = [process.argv[0], process.argv[1], #, #, #, #].filter(a => a !== '')".}
proc setEnv(name, value: cstring) {.importjs: "process.env[#] = #".}
proc unsetEnv(name: cstring) {.importjs: "delete process.env[#]".}
proc makePlace(): cstring {.importjs:
  "require('fs').mkdtempSync(require('path').join(require('os').tmpdir(), 'ct-review-argument-'))".}
proc makeFile(place, folder, name, text: cstring): cstring {.importjs: """(function (place, folder, name, text) {
  const fs = require('fs'), path = require('path');
  const file = path.join(place, folder, name);
  fs.mkdirSync(path.dirname(file), {recursive: true});
  fs.writeFileSync(file, text);
  return file;
})(#, #, #, #)""".}
proc there(path: cstring): bool {.importjs: "require('fs').existsSync(#)".}
proc parentOf(path: cstring): cstring {.importjs: "require('path').dirname(#)".}
proc removeAll(path: cstring) {.importjs: "require('fs').rmSync(#, {recursive: true})".}
proc text(value: JsObject): cstring {.importjs: "JSON.stringify(#)".}

const
  ExpectedChecks = 15
  Session = cstring"""{"state":"resolved","messages":["one"]}"""
  Prefix = "codetracer-review-session-"
var checks, failed = 0

proc ck(cond: bool; name: string) =
  inc checks
  if not cond: inc failed
  echo (if cond: "  [OK] " else: "  [FAILED] "), name

proc starts(file: cstring; before, value = cstring""): bool =
  ## Whether the arguments were read without an exception.
  if before == cstring"": setArgv(cstring"--review-session", file, cstring"", cstring"")
  else: setArgv(before, value, cstring"--review-session", file)
  try: parseArgs()
  except: return false
  true

let place = makePlace()
setEnv(cstring"TMPDIR", place)

let file = makeFile(place, cstring(Prefix & "AbCdEf"), cstring"session.json", Session)
ck(starts(file), "the arguments are read")
ck(text(data.startOptions.reviewSession.toJs) == Session, "the window's start options hold the session")
ck(not there(file), "the file is removed")
ck(not there(parentOf(file)), "its directory is removed")

for (folder, name, what) in [
    (Prefix & "GhIjKl", "notes.md", "a file of another name stays, though the session is read"),
    ("another", "session.json", "a file in a directory of another name stays"),
    ("deeper/" & Prefix & "MnOpQr", "session.json", "a file whose directory is not in the temporary folder itself stays")]:
  let other = makeFile(place, cstring(folder), cstring(name), Session)
  ck(starts(other) and there(other), what)

let words = makeFile(place, cstring"notes", cstring"notes.md", cstring"# notes")
ck(not starts(words) and there(words), "a file that is no session is an error, and stays")
ck(not starts(cstring($place & "/absent")), "a file that is not there is an error")

let broken = makeFile(place, cstring(Prefix & "StUvWx"), cstring"session.json", cstring"{")
ck(not starts(broken), "CONTROL: a session that is no JSON is an error")
ck(not there(parentOf(broken)), "a session that cannot be parsed is removed too")

let early = makeFile(place, cstring(Prefix & "YzAbCd"), cstring"session.json", Session)
ck(starts(early, cstring"--deepreview", cstring($place & "/absent")), "a dataset that cannot be read ends the arguments")
ck(not there(parentOf(early)), "the session behind it is removed all the same")

setEnv(cstring"CODETRACER_RECORDING_ID", cstring"0190a0a0-0000-7000-8000-000000000000")
setEnv(cstring"CODETRACER_CALLER_PID", cstring"1")
let named = makeFile(place, cstring(Prefix & "EfGhIj"), cstring"session.json", Session)
ck(starts(named), "a recording named by the environment ends the arguments")
ck(not there(parentOf(named)), "the session is removed there too")
unsetEnv(cstring"CODETRACER_RECORDING_ID")

removeAll(place)
echo "CHECKS: ", checks
if checks != ExpectedChecks:
  inc failed
  echo "  [FAILED] ran ", checks, " of ", ExpectedChecks, " checks"
exitProcess(if failed == 0: 0 else: 1)
