## print_trace_counts_test.nim
##
## What `ct print` counts, and that every count it reports is the count of
## what it says it counted.
##
## * **The request total under `--limit`.** `printRequestRows` advanced its
##   counter before it tested the limit, so the row that hit the limit was
##   counted and then dropped: `ct print --limit 2` over four requests
##   printed two rows and then `Total: 3 requests`. The total is the number
##   of rows printed. `--limit`'s help is "Maximum number of events to
##   print", and nothing else (`ct print --help`, `tests/test_ct_print.sh`,
##   the docs) says what the total is under a limit; the only total that
##   script pins is a filter's (`--filter errors` over the span-stream
##   fixture: `Total: 3 requests`), which is the rows that matched and were
##   printed. So under a limit the total is what was printed, never the row
##   that was refused.
## * **The recordings in a directory.** `ct print --verify <dir>` reaches
##   `verifyTraceDirectory` for a directory that holds no container, sidecar
##   or oracle output of its own, which is exactly a directory of recordings
##   (`<dir>/<run>/trace.ct`). It counted a `.ct` only at the top level and a
##   subfolder only when it was a legacy materialised bundle, so a subfolder
##   holding a container was never counted, and the directory failed with
##   "No traces or requests found in directory" while `ct print <dir>`
##   listed every recording in it. A subfolder holding a container now counts
##   as `ct print --verify <subfolder>` reports it: its events, its
##   span-stream requests and its errors.
## * **The errors of a legacy subfolder.** A legacy materialised bundle
##   (`<dir>/<run>/trace.bin`) in a directory was counted as a trace, but the
##   migration error `verifyMaterializedTrace` reports for it was dropped. A
##   directory holding only such a bundle failed with no error listed, and
##   one that also held a real recording PASSED, the legacy bundle unseen.
##   The bundle's errors are now the directory's errors.
##
## No mocks: real manifests and a real container in real temporary
## directories (each removed when its test ends), through the production
## entry points. A print runs in a child process (this binary, re-executed
## with `ChildFlag`) because `runPrint` writes to standard output and may
## end the process, and the suite has to read what it wrote.
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import
  std / [ os, osproc, sequtils, streams, strutils, tempfiles, unittest ],
  ./print_trace

const
  ChildFlag = "--print-trace-counts-child"
    ## argv[1] of a child that prints one trace (see `runChildPrint`).
  ChildVerifyFlag = "--print-trace-counts-verify-child"
    ## argv[1] of a child that verifies one trace (see `runChildVerify`).
  NoValue = "-"
    ## Stands for an empty option on the child's command line, where an empty
    ## argument would be easy to lose.
  SpanFixture = currentSourcePath().parentDir() / ".." / ".." / "db-backend" /
    "tests" / "fixtures" / "span_stream" / "web_session.ct"
    ## Written by the canonical span-stream writer (its `regenerate.sh` sits
    ## beside it): nine web requests, three of them errors.
  NoSpansFixture = SpanFixture.parentDir() / "no_spans.ct"
    ## A real container from the same writer, with no span stream.

# ---------------------------------------------------------------------------
# The child: one `ct print` of one trace
# ---------------------------------------------------------------------------

proc orEmpty(arg: string): string =
  if arg == NoValue: "" else: arg

proc runChildPrint() =
  ## `<this binary> ChildFlag <path> <limit> <filter> <format>`: print the
  ## trace through the production entry point, as `ct print` does, and exit.
  let opts = PrintOptions(
    path: paramStr(2),
    limit: parseInt(paramStr(3)),
    filter: orEmpty(paramStr(4)),
    format: orEmpty(paramStr(5)))
  runPrint(opts)
  quit(0)

proc runChildVerify() =
  ## `<this binary> ChildVerifyFlag <path>`: `ct print --verify <path>`
  ## through the production entry point, which ends the process with the
  ## verdict's exit code.
  runPrint(PrintOptions(path: paramStr(2), verify: true))
  quit(0)

# Must come before any `suite`: the child prints, it does not run tests.
if paramCount() == 5 and paramStr(1) == ChildFlag:
  runChildPrint()
if paramCount() == 2 and paramStr(1) == ChildVerifyFlag:
  runChildVerify()

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc printed(path: string; limit = 0; filter = ""; format = "text"): string =
  ## Everything `ct print` writes for `path` with these options (standard
  ## output and standard error together). A child that fails is a test
  ## failure, reported with what it wrote.
  let child = startProcess(getAppFilename(),
    args = [ChildFlag, path, $limit,
            (if filter.len == 0: NoValue else: filter),
            (if format.len == 0: NoValue else: format)],
    options = {poStdErrToStdOut})
  result = child.outputStream.readAll()
  let code = child.waitForExit()
  child.close()
  check code == 0
  if code != 0:
    checkpoint "the child printing " & path & " exited " & $code & ":\n" &
      result

proc verified(path: string): tuple[output: string, exitCode: int] =
  ## What `ct print --verify <path>` writes, and the exit code it ends with.
  let child = startProcess(getAppFilename(), args = [ChildVerifyFlag, path],
    options = {poStdErrToStdOut})
  result.output = child.outputStream.readAll()
  result.exitCode = child.waitForExit()
  child.close()

proc linesWith(output, needle: string): int =
  ## How many lines of `output` contain `needle`.
  output.splitLines().countIt(needle in it)

proc totalLine(output: string): string =
  ## The `Total: ...` line of a text listing, or "" when there is none.
  for line in output.splitLines():
    if line.startsWith("Total: "):
      return line
  ""

var scratchDirs: seq[string]
  ## The directories `scratchDir` made for the test that is running; each
  ## suite's `teardown` removes them (`removeScratchDirs`).

proc scratchDir(name: string): string =
  ## A fresh, empty directory for one test, removed when the test ends.
  result = createTempDir("ct-print-counts-", "-" & name)
  scratchDirs.add result

proc removeScratchDirs() =
  ## Remove the directories the test that just ended made, so a run leaves
  ## nothing in the temporary directory (fifteen directories, 650 KiB, were
  ## left behind on every run). A test's children have exited by now:
  ## `printed` and `verified` wait for them. A removal that fails raises,
  ## and fails the test, rather than leave a directory behind unreported.
  for dir in scratchDirs:
    removeDir(dir)
  scratchDirs.setLen(0)

const ItemUrl = "/api/item/"
  ## Every request URL of `writeManifest` starts with this, and no other
  ## line of a listing contains it, so it counts the request rows.

proc writeManifest(dir: string; statuses: openArray[string]): string =
  ## A legacy span manifest (`session_manifest.jsonl`) in `dir`, one web
  ## request per entry of `statuses` ("ok" or "error"), at
  ## `/api/item/<n>`. Returns the manifest's path.
  result = dir / "session_manifest.jsonl"
  var text = ""
  for i, status in statuses:
    let code = if status == "error": "500" else: "200"
    text.add """{"span_type":"web-request","metadata":{"http.method":"GET",""" &
      """"http.url":"""" & ItemUrl & $(i + 1) & """","http.status_code":"""" &
      code & """","http.duration_ms":"5"},"status":"""" & status & """"}""" &
      "\n"
  writeFile(result, text)

# ---------------------------------------------------------------------------
# The request total under --limit
# ---------------------------------------------------------------------------

suite "ct print: the request total is the rows printed":
  teardown: removeScratchDirs()

  test "--limit 2 over four requests prints two rows and a total of 2":
    let manifest = writeManifest(scratchDir("limit-2"), ["ok", "ok", "ok", "ok"])
    let output = printed(manifest, limit = 2)
    checkpoint output
    check linesWith(output, ItemUrl) == 2
    check totalLine(output) == "Total: 2 requests"

  test "--limit 1 prints one row and a total of 1":
    let manifest = writeManifest(scratchDir("limit-1"), ["ok", "ok", "ok"])
    let output = printed(manifest, limit = 1)
    checkpoint output
    check linesWith(output, ItemUrl) == 1
    check totalLine(output) == "Total: 1 requests"

  test "a limit equal to the request count prints them all":
    let manifest = writeManifest(scratchDir("limit-exact"), ["ok", "ok", "ok"])
    let output = printed(manifest, limit = 3)
    checkpoint output
    check linesWith(output, ItemUrl) == 3
    check totalLine(output) == "Total: 3 requests"

  test "a limit above the request count, and no limit, print them all":
    let manifest = writeManifest(scratchDir("limit-above"),
      ["ok", "error", "ok", "ok"])
    for limit in [0, 4, 10]:
      let output = printed(manifest, limit = limit)
      checkpoint "limit " & $limit & ":\n" & output
      check linesWith(output, ItemUrl) == 4
      check totalLine(output) == "Total: 4 requests"

  test "the limit applies to the rows a filter keeps, and so does the total":
    # Three errors among five requests: `--filter errors --limit 2` prints
    # the first two errors, and its total is those two.
    let manifest = writeManifest(scratchDir("limit-filter"),
      ["ok", "error", "error", "ok", "error"])
    let output = printed(manifest, limit = 2, filter = "errors")
    checkpoint output
    check linesWith(output, ItemUrl) == 2
    check linesWith(output, ItemUrl & "2") == 1
    check linesWith(output, ItemUrl & "3") == 1
    check totalLine(output) == "Total: 2 requests"
    # Without the limit the filter's total is every error: the total the
    # shell contract pins for the span stream, here for the sidecar.
    check totalLine(printed(manifest, filter = "errors")) == "Total: 3 requests"

  test "--format csv and json print no more rows than the limit":
    let manifest = writeManifest(scratchDir("limit-formats"),
      ["ok", "ok", "ok", "ok"])
    for format in ["csv", "json"]:
      let output = printed(manifest, limit = 2, format = format)
      checkpoint format & ":\n" & output
      check linesWith(output, ItemUrl) == 2
      check totalLine(output) == ""

  test "the span stream's listing has the same total under --limit":
    # The container path renders through the same `printRequestRows`, so it
    # must report the same total for the same limit.
    check fileExists(SpanFixture)
    let output = printed(SpanFixture, limit = 2)
    checkpoint output
    check totalLine(output) == "Total: 2 requests"
    check totalLine(printed(SpanFixture)) == "Total: 9 requests"

# ---------------------------------------------------------------------------
# Directory verification: a subfolder holding a `.ct` container
# ---------------------------------------------------------------------------

proc addRecording(dir, name, fixture: string): string =
  ## A subfolder `name` of `dir` holding a copy of `fixture` as its
  ## `trace.ct`: one recording of a directory of recordings. Returns it.
  result = dir / name
  createDir(result)
  copyFile(fixture, result / "trace.ct")

suite "ct print --verify: every recording in a directory is counted":
  teardown: removeScratchDirs()

  test "the fixtures are real containers":
    check fileExists(SpanFixture)
    check fileExists(NoSpansFixture)

  test "subfolders holding a .ct container are counted":
    let dir = scratchDir("ct-subfolders")
    discard addRecording(dir, "run-1", NoSpansFixture)
    discard addRecording(dir, "run-2", NoSpansFixture)
    # A directory of recordings holds no trace of its own, so `--verify`
    # reaches `verifyTraceDirectory` for it.
    check detectTraceType(dir) == ttTraceDirectory
    let verdict = verifyTraceDirectory(dir)
    checkpoint $verdict
    check verdict.errors.len == 0
    check verdict.eventCount == 2
    check verdict.valid

  test "a subfolder's span-stream requests are counted":
    let dir = scratchDir("ct-subfolder-spans")
    discard addRecording(dir, "web", SpanFixture)
    discard addRecording(dir, "batch", NoSpansFixture)
    let verdict = verifyTraceDirectory(dir)
    checkpoint $verdict
    check verdict.errors.len == 0
    check verdict.eventCount == 2
    check verdict.httpRequestCount == 9
    check verdict.valid

  test "a subfolder holding a damaged container fails the directory, saying why":
    # What `ct print --verify <subfolder>` says about it, the directory says.
    let dir = scratchDir("ct-subfolder-small")
    discard addRecording(dir, "good", NoSpansFixture)
    let bad = dir / "truncated"
    createDir(bad)
    writeFile(bad / "trace.ct", "\xC0\xDE\x72\xAC\xE2truncated")
    let verdict = verifyTraceDirectory(dir)
    checkpoint $verdict
    check not verdict.valid
    check verdict.errors.anyIt("suspiciously small" in it)
    check not verdict.errors.anyIt("No traces or requests found" in it)

  test "a directory with no recording in it still fails":
    let dir = scratchDir("ct-subfolders-none")
    createDir(dir / "empty")
    writeFile(dir / "notes.txt", "not a trace")
    let verdict = verifyTraceDirectory(dir)
    check not verdict.valid
    check verdict.errors.anyIt("No traces or requests found" in it)

  test "ct print --verify <dir> passes where ct print <dir> lists recordings":
    let dir = scratchDir("ct-subfolders-cli")
    discard addRecording(dir, "run-1", NoSpansFixture)
    discard addRecording(dir, "run-2", SpanFixture)
    # The listing has always shown them ...
    check totalLine(printed(dir)) == "Total: 2 traces"
    # ... and the verification counts the same two.
    let (output, exitCode) = verified(dir)
    checkpoint output
    check exitCode == 0
    check output.splitLines().anyIt(it.strip() == "Events:         2")
    check output.splitLines().anyIt(it.strip() == "HTTP requests:  9")
    check output.splitLines().anyIt(it.strip() == "Status:         PASS")

# ---------------------------------------------------------------------------
# Directory verification: the errors of a legacy materialised subfolder
# ---------------------------------------------------------------------------

const LegacyError = "is no longer supported (CTFS-only)"
  ## What `verifyMaterializedTrace` says about a legacy bundle.

proc addLegacyBundle(dir, name: string): string =
  ## A subfolder `name` of `dir` shaped like a legacy materialised bundle
  ## (`trace.bin` beside its JSON files), which `ct print` no longer reads
  ## and refuses with a migration message. Returns it.
  result = dir / name
  createDir(result)
  writeFile(result / "trace.bin", "legacy materialised trace")
  writeFile(result / "trace_metadata.json", """{"program":"main.nim"}""")

suite "ct print --verify: a legacy subfolder's errors are the directory's":
  teardown: removeScratchDirs()

  test "the bundle is detected as a legacy materialised trace":
    let dir = scratchDir("legacy-detect")
    let bundle = addLegacyBundle(dir, "old-run")
    check detectTraceType(bundle) == ttMaterialized
    check detectTraceType(dir) == ttTraceDirectory

  test "a directory holding only a legacy bundle fails, saying why":
    let dir = scratchDir("legacy-only")
    let bundle = addLegacyBundle(dir, "old-run")
    let verdict = verifyTraceDirectory(dir)
    checkpoint $verdict
    check not verdict.valid
    check verdict.errors.anyIt(LegacyError in it and bundle in it)

  test "a legacy bundle beside a real recording fails the directory":
    # The recording alone would pass; the bundle beside it must not be
    # waved through.
    let dir = scratchDir("legacy-beside-recording")
    discard addRecording(dir, "new-run", NoSpansFixture)
    let bundle = addLegacyBundle(dir, "old-run")
    let verdict = verifyTraceDirectory(dir)
    checkpoint $verdict
    check not verdict.valid
    check verdict.errors.anyIt(LegacyError in it and bundle in it)

  test "ct print --verify <dir> lists the legacy bundle's error and fails":
    let dir = scratchDir("legacy-cli")
    let bundle = addLegacyBundle(dir, "old-run")
    let (output, exitCode) = verified(dir)
    checkpoint output
    check exitCode == 1
    check output.splitLines().anyIt(it.strip() == "Errors:")
    check output.splitLines().anyIt(LegacyError in it and bundle in it)
    check output.splitLines().anyIt(it.strip() == "Status:         FAIL")
