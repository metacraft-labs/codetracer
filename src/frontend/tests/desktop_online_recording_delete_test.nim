## The desktop app offers no way to delete an uploaded recording.
##
## LANE: `frontend-native-units` (found by `ci/lib/test-lane-files.sh`'s
## discovery over `src/frontend/tests/*_test.nim`; no list names it).
##
## Compile and run:
##   nim c -r src/frontend/tests/desktop_online_recording_delete_test.nim
##
## ## Why
##
## An uploaded recording is deleted through the sharing service's delete
## route, and that route does not accept the token the desktop app holds. A
## recording is therefore deleted from the web app, by a person signed in
## there who is allowed to delete it. The desktop app has no part in it, and
## any delete action it offers can only fail.
##
## That is what the one it had did. The renderer's `delete-online-trace-file`
## message reached `onDeleteOnlineTraceFile` in the main process
## (`index/online_sharing.nim`), and that handler ran
## `ct cmdDelete --id=… --control-id=…`. `cmdDelete` had been commented out of
## `StartupCommand` (`src/ct/codetracerconf.nim`), so `ct` refused the command
## line, and every delete was answered as a failure, whoever asked and
## whatever their rights. The welcome screen's button that sent the message
## had already gone with the Karax welcome screen, which left a message, two
## handlers and a spawn that nothing could make succeed.
##
## ## What it reads
##
## Source text with the comments taken out, so that a sentence ABOUT the old
## action, such as the paragraph above, is not mistaken for the action. The
## reader is `lib/front_end_source_scan.nim`, and this suite's first half
## checks it on text whose answer is known:
##
## * every string literal shaped like an IPC message name in the front end's
##   own modules: the main process's (`src/frontend/index/`) and the
##   renderer's (`ui_js.nim`, `renderer.nim`, …). None may name the deletion
##   of something uploaded, online or shared;
## * every argument vector a module writes for `codetracerExe`. None may start
##   a `ct` command that deletes an uploaded recording: the removed
##   `cmdDelete`, a `delete`, or an `artifact delete`.
##
## Each half must also find the desktop's real sharing wiring: the
## `upload-trace-file` message and its answer, and the `ct upload` and
## `ct download` command lines. A scan that cannot see those could not see a
## delete action either, and would pass over nothing.
##
## ## What it cannot see
##
## It reads text. A message name built at run time, or an argument vector
## assembled from variables (`install.nim`'s `args`, `shell_sessions.nim`'s),
## is not a literal and is not checked. It matches the word `delete` only, as
## this code base names the action; a synonym would pass it.

import std/[sequtils, strutils, unittest]
import ../../common/assertion_tally
import lib/front_end_source_scan

var countedAssertions = 0
const ExpectedAssertions = 22

template ck(condition: untyped) =
  inc countedAssertions
  check condition

# ---------------------------------------------------------------------------
# What counts as deleting something uploaded.
# ---------------------------------------------------------------------------

const UploadedWords = ["online", "upload", "uploaded", "remote", "share",
                       "shared", "sharing", "artifact", "cloud"]

proc deletesSomethingUploaded(literal: string): bool =
  ## Whether the literal names an IPC message that deletes something
  ## uploaded, online or shared.
  let words = messageWords(literal)
  "delete" in words and words.anyIt(it in UploadedWords)

proc startsCtDelete(words: seq[string]): bool =
  ## Whether a `ct` argument vector starts a command that deletes an uploaded
  ## recording: the removed `cmdDelete`, `delete`, or `artifact delete`.
  if words.len == 0:
    return false
  let first = words[0].normalize
  first in ["cmddelete", "delete"] or
    (first == "artifact" and words.len > 1 and words[1].normalize == "delete")

# ---------------------------------------------------------------------------
# The scanner, on text whose answer is known.
# ---------------------------------------------------------------------------

suite "the scanner reads Nim as the compiler does":
  test "a comment is not code":
    let scanned = scanNim("""
# mainWindow.send("CODETRACER::delete-online-trace-file-received")
## The old "delete-online-trace-file" message.
##[ "delete-online-trace-file" ]##
#[ outer #[ "delete-online-trace-file" ]# still a comment ]#
let kept = "upload-trace-file" # "delete-online-trace-file"
""")
    ck scanned.literals.mapIt(it.value) == @["upload-trace-file"]
    ck scanned.literals[0].line == 5
    ck "delete" notin scanned.code

  test "a quote or a hash inside a literal opens nothing":
    let scanned = scanNim("""
if c == '"': x = "#bug-report-container"
let n = 1'u8; let q = '\''; let s = cstring"say ""hi"" now"
let t = "a \"quoted\" word"
""")
    ck scanned.literals.mapIt(it.value) ==
      @["#bug-report-container", "say \"hi\" now", "a \"quoted\" word"]
    ck scanned.literals.mapIt(it.line) == @[1, 2, 3]

  test "an argument vector is read up to its first computed element":
    let scanned = scanNim("""
let res = await readProcessOutput(
  codetracerExe.cstring,
  @[
    cstring"cmdDelete",
    cstring"--id=" & $response.recordingId,
  ])
discard startProcess(codetracerExe, @[cstring"record"].concat(args), options)
let child = nodeSpawn(cstring(codetracerExe), args, cwd)
let url = "file://" & $codetracerExeDir & "/index.html"
discard runProcess(codetracerExe.cstring, @[cstring"artifact", cstring"delete", id])
discard runProcess(codetracerExe.cstring, @[cstring"trace-metadata", cstring"--recent"])
""")
    let vectors = ctVectors(scanned.code)
    ck vectors.mapIt(it.words) == @[@["cmdDelete"], @["record"],
                                     @["artifact", "delete"],
                                     @["trace-metadata", "--recent"]]
    ck vectors.mapIt(it.line) == @[2, 7, 10, 11]
    ck vectors.mapIt(startsCtDelete(it.words)) == @[true, false, true, false]

  test "a message name is told from other literals":
    ck messageWords("CODETRACER::upload-trace-file-received") ==
      @["upload", "trace", "file", "received"]
    ck messageWords("upload").len == 0
    ck messageWords("--trace-folder=").len == 0
    ck deletesSomethingUploaded("delete-online-trace-file")
    ck deletesSomethingUploaded("CODETRACER::delete-online-trace-file-received")
    ck not deletesSomethingUploaded("file-tree-delete")
    ck not deletesSomethingUploaded("delete-tracepoint")

# ---------------------------------------------------------------------------
# The front end itself.
# ---------------------------------------------------------------------------

suite "the desktop app has no delete action for an uploaded recording":
  let root = repoRootPath()
  let scan = scanFrontend(root)

  test "no IPC message asks to delete something uploaded":
    # The scan reached the main process and the renderer and reads their
    # sharing messages: the main process's handler table registers the
    # upload, and the renderer's registers the upload's answer.
    ck scan.modules.len > 1000
    ck scan.messages.anyIt(it.path == "src/frontend/index/ipc_utils.nim" and
                           it.words == @["upload", "trace", "file"])
    ck scan.messages.anyIt(it.path == "src/frontend/ui_js.nim" and
                           it.words == @["upload", "trace", "file", "received"])
    let offenders = scan.messages.filterIt(it.words.join("-").
                                           deletesSomethingUploaded)
    if offenders.len > 0:
      echo "A front-end module names a message that deletes an uploaded ",
        "recording. The desktop's token cannot delete one, so the action can ",
        "only fail; recordings are deleted in the web app:"
      for f in offenders:
        echo "  ", f.where, ": \"", f.words.join("-"), "\""
    ck offenders.len == 0

  test "no ct command line deletes an uploaded recording":
    # The scan reads the main process's `ct` command lines: the upload and the
    # download it really runs.
    ck scan.vectors.anyIt(it.path == "src/frontend/index/online_sharing.nim" and
                          it.words == @["upload"])
    ck scan.vectors.anyIt(it.path == "src/frontend/index/online_sharing.nim" and
                          it.words == @["download"])
    let offenders = scan.vectors.filterIt(startsCtDelete(it.words))
    if offenders.len > 0:
      echo "A front-end module runs a `ct` command that deletes an uploaded ",
        "recording. `ct` offers the desktop no such command, and the ",
        "desktop's token could not use one:"
      for f in offenders:
        echo "  ", f.where, ": ct ", f.words.join(" ")
    ck offenders.len == 0

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
