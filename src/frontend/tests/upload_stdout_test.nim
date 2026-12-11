## upload_stdout_test.nim
##
## The Electron main process reads `ct upload`'s standard output as the
## line-framed stream it is (`index/upload_stdout.nim`, which
## `index/online_sharing.onUploadTraceFile`'s `onData` hands every chunk to).
## A pipe delivers that stream in chunks cut anywhere: a chunk can hold several
## lines, and a line can arrive in several chunks. A complete line that is a
## JSON object with a numeric `progress` is a progress event; every other line
## is narration, and no line is an error of the reader's.
##
## The defect this guards: `onData` parsed `data.split("\n")[^2]` of each chunk
## as JSON, with no guard. A narration line (`MCR trace detected: …`) threw,
## and so did either half of a progress line split across two chunks. On the
## JavaScript backend the index runs on, `std/json`'s `parseJson` is the
## host's `JSON.parse`, whose `SyntaxError` is a foreign exception that an
## `except CatchableError` arm does not catch — so the guard has to be
## exercised on that backend, not only on C.
##
## Every case feeds chunks to `uploadProgressEvents` exactly as `onData` does,
## one framer per upload, and asserts what comes out: one progress event per
## complete progress line, in order, and no exception for any chunking.
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, run under
## node), the backend `index.js` ships. The module under test is pure, so the
## suite also runs with `nim c -r`.

import std/[strutils, unittest]

import ../index/upload_stdout

var checks = 0

template ck(cond: untyped) =
  ## `check`, counted: the suite ends by printing `CHECKS: <n>`, so its lane
  ## reports how many assertions ran and not only how many cases.
  inc checks
  check cond

type
  Outcome = object
    ## What feeding one upload's chunks produced.
    events: seq[UploadProgressLine]
    raised: string
      ## Empty when nothing was raised; otherwise the exception's type and
      ## message, so a failure names what the handler would have thrown.

proc feedAll(chunks: openArray[string]): Outcome =
  ## Feed `chunks`, in order, to ONE framer — as `onData` is fed one upload's
  ## stdout — and collect every progress event, or what was raised instead.
  var framer = LineFramer()
  try:
    for chunk in chunks:
      result.events.add uploadProgressEvents(framer, chunk)
  except Exception:
    # Every Nim exception, Defects included: indexing past the end of a chunk
    # raises `IndexDefect`, which a bare `except` re-raises (Nim 2).
    let e = getCurrentException()
    result.raised = $e.name & ": " & e.msg
  except:
    # What is left is a host error on the JavaScript backend — `JSON.parse`'s
    # `SyntaxError` — which is not a Nim exception and has no Nim type.
    result.raised = "JavaScript error: " & getCurrentExceptionMsg()

proc progress(percent: int; message: string): UploadProgressLine =
  UploadProgressLine(progress: percent, message: message)

proc progressJson(percent: int; message: string): string =
  ## A progress line exactly as `ct upload` prints one
  ## (`src/ct/utilities/progress_update.nim`), without its newline.
  "{\"progress\": " & $percent & ", \"message\": \"" & message & "\"}"

proc wrongCuts(stream: string; expected: seq[UploadProgressLine]): seq[string] =
  ## Every way of cutting `stream` into two chunks — at each byte offset,
  ## both ends included — that does NOT yield exactly `expected` with nothing
  ## raised, one description per cut. Empty when every cut is read correctly.
  let want = Outcome(events: expected)
  for cut in 0 .. stream.len:
    let got = feedAll([stream[0 ..< cut], stream[cut .. ^1]])
    if got != want:
      result.add "cut at byte " & $cut & ": " & $got

template checkEveryCut(stream: string; expected: seq[UploadProgressLine]) =
  let wrong = wrongCuts(stream, expected)
  # The first few wrong cuts are shown when the check fails; all of them
  # failing usually means one cause, and the count says how widespread it is.
  for described in wrong[0 ..< min(wrong.len, 3)]:
    checkpoint described
  ck wrong.len == 0

const
  zipping = "{\"progress\": 40, \"message\": \"Zipping files..\"}"
    ## A recording's progress line. Alone in one chunk, it is the one case
    ## the per-chunk parse always read correctly.

  narration = [
    # Every line `ct upload` narrates on stdout, as `src/ct/online_sharing/`
    # prints it (`upload.nim`, and `artifact_store.nim` through its
    # `onProgress`), with sample values where the real line carries one.
    "MCR trace detected: added portable payload (binaries + symbols)",
    "WARNING: MCR trace detected but ct-mcr binary not found.",
    "The trace will be uploaded without portable binaries/symbols.",
    "Install ct-mcr or set CODETRACER_CT_MCR_CMD to enable enrichment.",
    "MCR trace with pre-split slices detected",
    "Uploading 2 pre-split slices from: /tmp/ct-trace/_slices",
    "Upload session created: 0193b2c4-5d6e-7f80-9a1b-2c3d4e5f6a7b",
    "  Uploading part 1/2: slice-0000.ct (1048576 bytes)",
    "Upload finalized: 2 slices",
    "Encrypting on this computer before upload (the password is never sent).",
    "WARNING: upload-session API not available (404 Not Found)",
    "Falling back to zip-based single-file upload.",
    "",
    "  Open the CodeTracer web app to get its sharing link.",
    # The machine-readable result is the last line. It is JSON, and it is
    # not progress: the upload's done handler reads it, `onData` does not.
    "{\"artifactId\":\"0193b2c4-5d6e-7f80-9a1b-2c3d4e5f6a7b\"," &
      "\"kind\":\"recording\",\"protection\":\"none\"," &
      "\"visibility\":\"private\",\"shareUrl\":\"\"}",
  ]

  notProgress = [
    # JSON, and lines that look like JSON, that are not a progress line: not a
    # JSON object, no numeric `progress`, or not JSON at all.
    "42",
    "\"Zipping files..\"",
    "[40, \"Zipping files..\"]",
    "null",
    "true",
    "{}",
    "{\"progress\": \"40\", \"message\": \"Zipping files..\"}",
    "{\"progress\": null}",
    "{\"progress\": true}",
    "{\"progress\": [40]}",
    "{\"progress\": {\"percent\": 40}}",
    "{\"Progress\": 40}",
    "{\"progress\": 40",
    "{\"progress\": 40}}",
    "{'progress': 40}",
    "{progress: 40}",
    "{",
    "}",
    "   ",
  ]

suite "ct upload's stdout, read by the Electron upload handler":

  test "a whole progress line in one chunk is one progress event":
    ck feedAll([zipping & "\n"]) ==
      Outcome(events: @[progress(40, "Zipping files..")])

  test "narration, then a progress line cut across two chunks":
    # The chunks that exposed the per-chunk parse: a whole progress line, a
    # narration line, and the same progress line cut after `"mess`.
    let cut = zipping.find("\"mess") + "\"mess".len
    ck zipping[0 ..< cut] == "{\"progress\": 40, \"mess"
    ck feedAll([
      zipping & "\n",
      "MCR trace detected: added portable payload x\n",
      zipping[0 ..< cut],
      zipping[cut .. ^1] & "\n",
    ]) == Outcome(events: @[progress(40, "Zipping files.."),
                           progress(40, "Zipping files..")])

  test "each line ct upload narrates is narration, not an error":
    for line in narration:
      checkpoint "line: " & line
      ck feedAll([line & "\n"]) == Outcome()

  test "JSON that is not a progress object is narration, not an error":
    for line in notProgress:
      checkpoint "line: " & line
      ck feedAll([line & "\n"]) == Outcome()

  test "a progress line cut at every byte offset is one progress event":
    checkEveryCut(zipping & "\n", @[progress(40, "Zipping files..")])

  test "a message cut inside a multi-byte character is reassembled intact":
    # The C backend can be handed a chunk that ends inside a UTF-8 sequence;
    # the line is decoded only once it is whole.
    let line = progressJson(75, "Packing review dataset… ✓")
    checkEveryCut(line & "\n", @[progress(75, "Packing review dataset… ✓")])

  test "a stream of every kind of line, cut anywhere, keeps its progress":
    var stream = ""
    stream.add narration[0] & "\n"
    stream.add progressJson(0, "Zipping files..") & "\n"
    for line in narration[1 .. ^2]:
      stream.add line & "\n"
    stream.add progressJson(40, "Zipping files..") & "\n"
    stream.add progressJson(100, "Zipping files..") & "\n"
    stream.add narration[^1] & "\n"
    let expected = @[progress(0, "Zipping files.."),
                     progress(40, "Zipping files.."),
                     progress(100, "Zipping files..")]
    checkEveryCut(stream, expected)
    # ...and one byte per chunk, the finest chunking a pipe can deliver.
    var bytes: seq[string]
    for c in stream:
      bytes.add $c
    ck feedAll(bytes) == Outcome(events: expected)

  test "several progress lines in one chunk are several events, in order":
    ck feedAll([progressJson(10, "Zipping files..") & "\n" &
                progressJson(20, "Zipping files..") & "\n" &
                progressJson(30, "Zipping files..") & "\n"]) ==
      Outcome(events: @[progress(10, "Zipping files.."),
                        progress(20, "Zipping files.."),
                        progress(30, "Zipping files..")])

  test "a line is read only once its newline arrives":
    var framer = LineFramer()
    ck uploadProgressEvents(framer, zipping).len == 0
    ck uploadProgressEvents(framer, "").len == 0
    ck uploadProgressEvents(framer, "\n") ==
      @[progress(40, "Zipping files..")]

  test "a CRLF ending, or blanks around the object, hide no progress":
    # A JSON object may be surrounded by blanks and still parse as one.
    ck feedAll(["  " & zipping & " \t\n"]) ==
      Outcome(events: @[progress(40, "Zipping files..")])
    # Cut between the `\r` and the `\n` too.
    checkEveryCut(zipping & "\r\n", @[progress(40, "Zipping files..")])

  test "a progress line without a message is progress with an empty message":
    ck feedAll(["{\"progress\": 5}\n"]) == Outcome(events: @[progress(5, "")])
    ck feedAll(["{\"progress\": 5, \"message\": 7}\n"]) ==
      Outcome(events: @[progress(5, "")])

  test "a numeric progress is read as a percent from 0 to 100":
    # `40.0` is a float on the C backend and an integer on the JavaScript one
    # (`JSON.parse` keeps no distinction); both read as 40.
    for (number, percent) in [("40.0", 40), ("99.9", 99), ("-3", 0),
                              ("250", 100), ("1e400", 100), ("-1e400", 0)]:
      checkpoint "progress: " & number
      ck feedAll(["{\"progress\": " & number & "}\n"]) ==
        Outcome(events: @[progress(percent, "")])

  test "two uploads' streams do not share a partial line":
    # One framer per upload: a line cut in one upload's stream is not
    # completed by the other's chunks.
    var first, second = LineFramer()
    ck uploadProgressEvents(first, zipping[0 ..< 10]).len == 0
    let packing = progressJson(70, "Packing review dataset..") & "\n"
    ck uploadProgressEvents(second, packing) ==
      @[progress(70, "Packing review dataset..")]
    ck uploadProgressEvents(first, zipping[10 .. ^1] & "\n") ==
      @[progress(40, "Zipping files..")]

  test "a framer captured by the handler's closure keeps a cut line":
    # The shape of `onUploadTraceFile`: the framer is a local of the call that
    # starts the upload, and the `onData` closure it hands the process owns it
    # from then on. A copy per call would drop the first half of every line.
    var sent: seq[UploadProgressLine]
    proc startUpload(): proc(data: string) =
      var stdoutLines = LineFramer()
      result = proc(data: string) =
        for line in uploadProgressEvents(stdoutLines, data):
          sent.add line
    let onData = startUpload()
    onData(zipping[0 ..< 10])
    onData(zipping[10 .. ^1] & "\n")
    ck sent == @[progress(40, "Zipping files..")]

echo "CHECKS: ", checks
