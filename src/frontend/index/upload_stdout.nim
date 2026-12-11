## upload_stdout — read `ct upload`'s standard output as the line-framed
## stream it is.
##
## `ct upload` writes two kinds of line to stdout, interleaved:
##
## * **progress**: one JSON object per line with a numeric `progress` (a
##   percent) and a `message`, e.g. `{"progress": 40, "message": "Zipping
##   files.."}` (`src/ct/utilities/progress_update.nim`);
## * **narration**: every other line — `MCR trace detected: …`,
##   `Upload session created: …`, `Encrypting on this computer before upload …`,
##   the sharing summary, and last the machine-readable result, which the
##   upload's done handler reads from the whole output.
##
## The Electron main process receives that stream from a pipe, in chunks whose
## boundaries have nothing to do with lines: one chunk can hold several lines,
## and one line can arrive in several chunks. So the reader keeps the start of
## a line until its newline arrives, looks only at complete lines, and reads a
## line that is not a progress line as narration — never as an error. Before
## this module `onUploadTraceFile` parsed the second-to-last piece of each
## chunk as JSON, and threw on every narration line and on both halves of a
## progress line cut across two chunks.
##
## Pure — no Electron, no Node — so it compiles on the C and the JavaScript
## backends. `src/frontend/tests/upload_stdout_test.nim` runs it on the
## JavaScript backend, the one `index.js` ships, where `parseJson` is the
## host's `JSON.parse` and fails differently from the C backend's parser.

import std/[json, math, options, strutils]

type
  LineFramer* = object
    ## Splits a stream delivered in chunks of any size into its lines. One
    ## framer reads one stream: two streams never share one, or a line cut in
    ## one would be completed by the other's bytes.
    partial: string
      ## The start of a line whose newline has not arrived yet.

  UploadProgressLine* = object
    ## One progress line of `ct upload`'s stdout.
    progress*: int
      ## Percent done, from 0 to 100.
    message*: string
      ## What is being done to the bytes ("Zipping files..",
      ## "Packing review dataset.."); empty when the line carries none.

proc completeLines(framer: var LineFramer; chunk: string): seq[string] =
  ## Appends `chunk` to the stream and returns every line it completed, oldest
  ## first, without its terminator (`\n`, or `\r\n`). A line still missing its
  ## newline stays in `framer` until a later chunk ends it.
  ##
  ## Splitting on the byte `\n` is safe in UTF-8 text: that byte never occurs
  ## inside a multi-byte character, so a chunk that ends mid-character only
  ## delays the line, and the line is decoded once it is whole.
  framer.partial.add chunk
  var lineStart = 0
  while true:
    let newline = framer.partial.find('\n', lineStart)
    if newline < 0:
      break
    var lineEnd = newline
    if lineEnd > lineStart and framer.partial[lineEnd - 1] == '\r':
      dec lineEnd
    result.add framer.partial[lineStart ..< lineEnd]
    lineStart = newline + 1
  if lineStart > 0:
    framer.partial = framer.partial[lineStart .. ^1]

proc percentOf(progress: JsonNode): Option[int] =
  ## A JSON number as a percent, clamped to 0..100 — the range the renderer
  ## paints a ring from and whose 100 it reads as "done". Clamping first also
  ## keeps the conversion to `int` defined for any number a parser hands back,
  ## infinities included. Anything that is not a number gives `none`.
  case progress.kind
  of JInt:
    some(int(clamp(progress.getBiggestInt(), 0'i64, 100'i64)))
  of JFloat:
    let value = progress.getFloat()
    if value.isNaN:
      none(int)
    else:
      some(int(clamp(value, 0.0, 100.0)))
  else:
    # Strings, booleans, null, arrays, objects — and an integer too large to
    # hold exactly (past 64 bits on C, past 2^53 on JavaScript), which
    # `std/json` keeps as an unquoted `JString`.
    none(int)

proc parseUploadProgress(line: string): Option[UploadProgressLine] =
  ## `some` for a progress line: a JSON object whose `progress` is a number.
  ## `none` for every other line — narration, a blank line, the result object,
  ## JSON of any other shape, or text that is not JSON at all. Never raises.
  let text = line.strip()
  if not text.startsWith('{'):
    # Only an object can be a progress line, and an object starts with `{`:
    # narration is told apart here, without asking a parser to fail on it.
    return none(UploadProgressLine)
  var parsed: JsonNode
  try:
    parsed = parseJson(text)
  except:
    # Bare, on purpose. On the C backend a malformed line raises
    # `JsonParsingError`; on the JavaScript backend `parseJson` is the host's
    # `JSON.parse`, whose `SyntaxError` is a foreign exception that an
    # `except CatchableError` arm does not catch. Either way the line is
    # narration that happens to start with `{`.
    return none(UploadProgressLine)
  if parsed.isNil or parsed.kind != JObject:
    return none(UploadProgressLine)
  let progress = parsed{"progress"}
  if progress.isNil:
    return none(UploadProgressLine)
  let percent = percentOf(progress)
  if percent.isNone:
    return none(UploadProgressLine)
  # `getStr` answers "" for an absent or non-string `message`; indexing with
  # `[]` raised `KeyError` for a progress line that carried none.
  some(UploadProgressLine(progress: percent.get,
                          message: parsed{"message"}.getStr("")))

proc uploadProgressEvents*(framer: var LineFramer;
                           chunk: string): seq[UploadProgressLine] =
  ## The progress lines `chunk` completed, oldest first: exactly one event per
  ## progress line however the stream is cut into chunks, and none for
  ## narration. What `onUploadTraceFile` sends to the renderer, chunk by chunk.
  for line in completeLines(framer, chunk):
    let progress = parseUploadProgress(line)
    if progress.isSome:
      result.add progress.get
