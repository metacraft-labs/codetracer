## download_box_main_process_test.nim
##
## The Electron main process's half of the welcome screen's "Download URL or
## key" box (`index/online_sharing.onDownloadTraceFile`): what it starts.
##
## * A share link arrives as ONE value (`downloadUrl`), and `ct` is started
##   with exactly two arguments: `download` and `--url=<link>`.
## * Text that is not one link or key — a link with an option pasted after
##   it, a value that is not a string, the old `downloadKey` word list, no
##   payload at all — is refused with a message, and nothing is started.
## * When `ct download` fails, the reason on its `error:` line is what the
##   box is told.
##
## `ct` is a stand-in (`lib/stand_in_ct_prefix`): it records its arguments
## and fails, so no download and no trace load happen. The handler, its
## checks and the child process are real.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node. Writes only under one `mkdtemp` directory, which it removes.

import std/[asyncjs, jsffi, strutils]

import lib/stand_in_ct_prefix  # FIRST: before `common/paths` resolves `ct`
import lib/src_relative_require
import ../lib/jslib
import ../index/electron_vars
import ../index/online_sharing
import ../../common/paths

const
  Link = "https://ide.codetracer.com/acme/0194a000-1111-7abc-8def-000000000001/download"

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc readTextOrEmpty(path: cstring): cstring {.importjs:
  "(function (p) { try { return require('fs').readFileSync(p, 'utf8'); } catch (e) { return ''; } })(#)".}
proc removeFileIfAny(path: cstring) {.importjs:
  "(function (p) { try { require('fs').unlinkSync(p); } catch (e) {} })(#)".}
proc removeDir(dir: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}

type Sent = ref object
  messages: seq[(string, JsObject)]

proc recordingWindow(sent: Sent): JsObject =
  ## The window the main process sends to; it records every message.
  let webContents = newJsObject()
  webContents["send"] = proc(channel: cstring; payload: JsObject) =
    sent.messages.add(($channel, payload))
  result = newJsObject()
  result["webContents"] = webContents

proc failureMessage(sent: Sent): string =
  ## The `errorMessage` of the last `failed-download`, or "<none>".
  result = "<none>"
  for (channel, payload) in sent.messages:
    if channel == "CODETRACER::failed-download":
      result = $payload[cstring"errorMessage"].to(cstring)

proc startedArgs(): seq[string] =
  ## The arguments the stand-in `ct` was started with; empty when it was not.
  let text = $readTextOrEmpty(standInCtArgvFile())
  if text.len == 0:
    return @[]
  text.strip(leading = false, chars = {'\n'}).split('\n')

proc submit(payload: JsObject): Future[Sent] {.async.} =
  removeFileIfAny(standInCtArgvFile())
  let sent = Sent()
  mainWindow = recordingWindow(sent)
  await onDownloadTraceFile(nil, payload)
  return sent

proc run() {.async.} =
  ck $codetracerExe == $standInCtPath(),
    "the suite starts the stand-in ct (codetracerExe is " & $codetracerExe & ")"
  if $codetracerExe != $standInCtPath():
    return

  # 1. A share link: ONE argument after `download`.
  let linkSent = await submit(js{tab: 1, downloadUrl: cstring(Link)})
  let args = startedArgs()
  ck args == @["download", "--url=" & Link],
    "a link starts `ct download --url=<link>` and nothing else (got " &
      $args & ")"
  ck linkSent.failureMessage == "stand-in ct refused the download",
    "ct's own error line is what the box is told (got '" &
      linkSent.failureMessage & "')"

  # 2. A link with an option pasted after it.
  let pasted = await submit(js{tab: 1,
    downloadUrl: cstring(Link & " --base-url=https://x.example.test")})
  ck startedArgs().len == 0,
    "a link followed by an option starts nothing (got " & $startedArgs() & ")"
  ck "share link" in pasted.failureMessage,
    "it is refused with a message (got '" & pasted.failureMessage & "')"

  # 3. A value that is not a string.
  let words = newJsObject()
  words["tab"] = 1
  words["downloadUrl"] = @[cstring(Link), cstring"--base-url=https://x.example.test"]
  let wordsSent = await submit(words)
  ck startedArgs().len == 0, "a list of words starts nothing"
  ck wordsSent.failureMessage != "<none>", "a list of words is refused"

  # 4. The old payload: the box's text split into words.
  let legacy = newJsObject()
  legacy["downloadKey"] = @[cstring(Link), cstring"--tmp-env-file=/tmp/x"]
  let legacySent = await submit(legacy)
  ck startedArgs().len == 0, "the old downloadKey word list starts nothing"
  ck legacySent.failureMessage != "<none>", "the old word list is refused"

  # 5. No payload.
  let noneSent = await submit(jsUndefined)
  ck startedArgs().len == 0, "no payload starts nothing"
  ck noneSent.failureMessage != "<none>", "no payload is refused"

const ExpectedChecks = 11

proc main() {.async.} =
  try:
    await run()
  except CatchableError as e:
    inc failedChecks
    echo "  [FAILED] the suite raised: ", e.msg
  removeDir(standInCtDir)
  echo ""
  echo checks, " checks, ", failedChecks, " failed"
  if failedChecks > 0 or checks != ExpectedChecks:
    if checks != ExpectedChecks:
      echo "expected ", ExpectedChecks, " checks"
    exitProcess(1)
  exitProcess(0)

discard main()
