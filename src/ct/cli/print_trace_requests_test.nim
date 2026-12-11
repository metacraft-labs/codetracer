## print_trace_requests_test.nim
##
## `ct print` on the shapes it sorts a path into, on the HTTP requests a
## recording carries, and `ct print --verify`'s verdict.
##
## The rules under test are the ones `print_trace.nim` states:
##
## * `detectTraceType` sorts a path into a `.ct` recording, a JSONL span
##   manifest, a legacy materialized fragment, test-oracle output, a directory
##   of traces, or nothing it knows.
## * `findContainer` finds the `.ct` for a path: the file itself, else the
##   directory's `trace.ct`, else the first `.ct` in sorted order.
## * A recording's HTTP requests come from the container's span stream when it
##   has one, and from a legacy sidecar (`session_manifest.jsonl`,
##   `codetracer_spans.jsonl`) otherwise; only `web-request` spans are rows,
##   and the stream and the sidecar render through the same table, which
##   `--filter errors`, `--function`, `--limit` and `--format` shape.
## * `--verify` is the CI smoke test: exit 0 only for a trace that carries
##   something, 1 otherwise, with the reason on the report.
##
## No mocks: real files in a real temporary directory, containers written by
## the canonical trace writer (`codetracer_trace_writer`), and the printing
## cases run the production `runPrint` in a child process of this binary, as
## `ct print` does, so their output and exit status are what a user sees.
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import
  std/[json, options, os, osproc, sequtils, strutils, unittest],
  results,
  codetracer_ctfs,
  codetracer_trace_writer/[multi_stream_writer, span_stream],
  ./print_trace,
  ../trace/trace_kind

const ChildFlag = "--print-trace-requests-child"
  ## argv[1] of a child that runs `ct print` once (see `runChildPrint`).

proc runChildPrint() =
  ## `<this binary> ChildFlag <format> <filter> <function> <limit> <verify>
  ## <path>`: print `path` with the production entry point, as `ct print`
  ## does, and exit 0 if `runPrint` returns (it quits on its own refusals).
  proc orEmpty(s: string): string = (if s == "-": "" else: s)
  let opts = PrintOptions(
    format: paramStr(2),
    filter: orEmpty(paramStr(3)),
    function: orEmpty(paramStr(4)),
    limit: parseInt(paramStr(5)),
    verify: paramStr(6) == "verify",
    path: paramStr(7))
  runPrint(opts)
  quit(0)

# Must come before any `suite`: the child prints, it does not run tests.
if paramCount() == 7 and paramStr(1) == ChildFlag:
  runChildPrint()

type Printed = tuple[output: string, exitCode: int]

proc ctPrint(path: string, format = "text", filter = "", function = "",
    limit = 0, verify = false): Printed =
  ## `ct print [--verify] [--format F] [--filter X] [--function S]
  ## [--limit N] <path>`, run as a child; stdout and stderr together.
  proc orDash(s: string): string = (if s.len == 0: "-" else: s)
  execCmdEx(quoteShellCommand([getAppFilename(), ChildFlag, format,
    orDash(filter), orDash(function), $limit,
    (if verify: "verify" else: "print"), path]))

proc scratchDir(name: string): string =
  result = getTempDir() / "ct-print-requests-test" / name
  removeDir(result)
  createDir(result)

proc webRequest(id: uint64, httpMethod, url, code: string,
    status = spanStatusOk): SpanRecord =
  ## A completed web-request span carrying the well-known HTTP metadata.
  SpanRecord(
    spanId: id,
    status: status,
    startWallNs: 1_764_000_000_000_000_000'u64 + id * 1_000_000,
    endWallNs: 1_764_000_000_000_000_000'u64 + id * 1_000_000 + 7_000_000,
    threadId: 1,
    startStep: id * 10,
    endStep: id * 10 + 5,
    spanType: "web-request",
    label: httpMethod & " " & url,
    contiguousOnOneThread: true,
    sharesTimeline: true,
    metadata: @[
      ("http.method", httpMethod),
      ("http.url", url),
      ("http.status_code", code),
      ("http.duration_ms", $(id + 4))])

proc processSpan(id: uint64): SpanRecord =
  ## A process span: it shares the stream with the requests but is not one.
  SpanRecord(spanId: id, status: spanStatusOk, threadId: 1, startStep: 0,
    endStep: 100, spanType: "process", label: "/usr/bin/server",
    sharesTimeline: true,
    metadata: @[("process.pid", "4242"), ("process.exe", "/usr/bin/server")])

proc writeRecording(path: string, spans: seq[SpanRecord]) =
  ## A real recording at `path`: one source path, a few steps, and `spans` in
  ## the container's span stream (none at all when `spans` is empty).
  var w = initMultiStreamWriter(path, "server").get()
  let p = w.registerPath("/srv/app.py").get()
  for line in 1'u64 .. 4'u64:
    doAssert w.registerStep(p, line, []).isOk
  for s in spans:
    doAssert w.registerSpan(s).isOk
  doAssert w.close().isOk
  doAssert w.closeCtfs().isOk

proc sessionSpans(): seq[SpanRecord] =
  ## A server session: the process, four requests, one of them an error.
  @[processSpan(1),
    webRequest(2, "GET", "/api/users", "200"),
    webRequest(3, "POST", "/api/users", "201"),
    webRequest(4, "GET", "/api/orders/7", "500", spanStatusError),
    webRequest(5, "DELETE", "/api/users/42", "204")]

proc sidecarLine(httpMethod, url, code, status: string): string =
  ## One line of a legacy `session_manifest.jsonl`, as the PHP recorder and
  ## the Ruby/Python middlewares write it.
  $(%*{"span_type": "web-request", "status": status, "metadata": {
    "http.method": httpMethod, "http.url": url, "http.status_code": code,
    "http.duration_ms": "9"}})

proc writeSidecar(path: string, lines: openArray[string]) =
  writeFile(path, lines.join("\n") & "\n")

proc rowLines(output: string): seq[string] =
  ## The numbered request rows of the text table.
  for line in output.splitLines():
    let t = line.strip()
    if t.len > 0 and t[0].isDigit and "ms" in t:
      result.add(t)

# ---------------------------------------------------------------------------

suite "ct print: what a path is":
  test "a path that does not exist is not a trace":
    check detectTraceType(getTempDir() / "ct-print-requests-test" /
      "no-such-trace") == ttUnknown

  test "a .jsonl file is a span manifest":
    let dir = scratchDir("jsonl-file")
    writeSidecar(dir / "requests.jsonl", [sidecarLine("GET", "/", "200", "ok")])
    check detectTraceType(dir / "requests.jsonl") == ttSpanManifest

  test "a file of JSON lines is a span manifest whatever its name":
    let dir = scratchDir("json-lines")
    writeFile(dir / "spans.log", sidecarLine("GET", "/", "200", "ok") & "\n")
    check detectTraceType(dir / "spans.log") == ttSpanManifest

  test "a file that is not JSON lines is not a trace":
    let dir = scratchDir("not-json-lines")
    writeFile(dir / "notes.txt", "[1, 2, 3]\n")
    check detectTraceType(dir / "notes.txt") == ttUnknown

  test "legacy .bin and .json fragments are recognised as materialized":
    let dir = scratchDir("legacy-fragments")
    writeFile(dir / "trace.bin", "\x00\x01")
    writeFile(dir / "trace_metadata.json", "{}")
    check detectTraceType(dir / "trace.bin") == ttMaterialized
    check detectTraceType(dir / "trace_metadata.json") == ttMaterialized

  test "a directory with a sidecar is a span manifest":
    for name in ["session_manifest.jsonl", "codetracer_spans.jsonl"]:
      let dir = scratchDir("sidecar-dir-" & name)
      writeSidecar(dir / name, [sidecarLine("GET", "/", "200", "ok")])
      check detectTraceType(dir) == ttSpanManifest

  test "a directory with a legacy trace.bin is materialized":
    let dir = scratchDir("legacy-dir")
    writeFile(dir / "trace.bin", "\x00")
    check detectTraceType(dir) == ttMaterialized

  test "any other directory is a directory of traces":
    let dir = scratchDir("plain-dir")
    check detectTraceType(dir) == ttTraceDirectory

suite "ct print: which container a path names":
  test "a .ct file is its own container, any other file has none":
    let dir = scratchDir("container-file")
    writeFile(dir / "run.ct", "x")
    writeFile(dir / "run.txt", "x")
    check findContainer(dir / "run.ct") == dir / "run.ct"
    check findContainer(dir / "run.txt") == ""
    check findContainer(dir / "missing.ct") == ""

  test "a directory's trace.ct wins over any other container":
    let dir = scratchDir("container-canonical")
    writeFile(dir / "a.ct", "x")
    writeFile(dir / "trace.ct", "x")
    check findContainer(dir) == dir / "trace.ct"

  test "a directory with one container names it":
    let dir = scratchDir("container-single")
    writeFile(dir / "only.ct", "x")
    check findContainer(dir) == dir / "only.ct"

  test "several containers: the first in sorted order, whatever walkDir says":
    let dir = scratchDir("container-sorted")
    for name in ["m.ct", "b.ct", "z.ct"]:
      writeFile(dir / name, "x")
    check findContainer(dir) == dir / "b.ct"

  test "a directory without a container has none":
    let dir = scratchDir("container-none")
    writeFile(dir / "notes.txt", "x")
    check findContainer(dir) == ""

suite "ct print: the requests a recording carries":
  test "only web-request spans of the stream are request rows":
    let dir = scratchDir("stream-rows")
    writeRecording(dir / "trace.ct", sessionSpans())
    let rows = containerRequestRows(dir / "trace.ct")
    check rows.isSome
    let got = rows.get()
    check got.mapIt(it.httpMethod & " " & it.url) == @[
      "GET /api/users", "POST /api/users", "GET /api/orders/7",
      "DELETE /api/users/42"]
    check got.mapIt(it.statusCode) == @["200", "201", "500", "204"]
    check got.mapIt(it.status) == @["ok", "ok", "error", "ok"]
    check got[0].durationMs == "6"

  test "a container without a span stream has no rows to offer":
    let dir = scratchDir("stream-none")
    writeRecording(dir / "trace.ct", @[])
    check containerRequestRows(dir / "trace.ct").isNone

  test "a damaged span stream is reported, not replaced by the sidecar":
    # `spans.dat` without its index: the stream exists but cannot be read.
    let dir = scratchDir("stream-damaged")
    var ctfs = createCtfs()
    check ctfs.addFile(SpansDataFileName).isOk
    let bytes = ctfs.toBytes()
    var raw = newString(bytes.len)
    for i, b in bytes:
      raw[i] = char(b)
    writeFile(dir / "trace.ct", raw)
    let rows = containerRequestRows(dir / "trace.ct")
    check rows.isSome
    check rows.get().len == 0

  test "sidecar rows skip blank, malformed and metadata-less lines":
    let dir = scratchDir("sidecar-rows")
    writeFile(dir / "session_manifest.jsonl",
      sidecarLine("GET", "/a", "200", "ok") & "\n" &
      "\n" &
      """{"span_type":"web-request","status":"ok"}""" & "\n" &
      """{"span_type":"web-req""" & "\n" &
      """{"status":"error","metadata":{"http.url":"/b"}}""" & "\n")
    let rows = sidecarRequestRows(dir / "session_manifest.jsonl")
    check rows.len == 2
    check rows[0].httpMethod == "GET"
    check rows[0].url == "/a"
    check rows[1].httpMethod == "-"
    check rows[1].statusCode == "-"
    check rows[1].status == "error"

suite "ct print: the request table":
  test "the container's requests are printed, numbered, with a total":
    let dir = scratchDir("print-stream")
    writeRecording(dir / "trace.ct", sessionSpans())
    let (output, code) = ctPrint(dir / "trace.ct")
    check code == 0
    check rowLines(output).len == 4
    check "DELETE" in output
    check "/usr/bin/server" notin output
    check "Total: 4 requests" in output

  test "--filter errors keeps only the failed requests":
    let dir = scratchDir("print-errors")
    writeRecording(dir / "trace.ct", sessionSpans())
    let (output, code) = ctPrint(dir / "trace.ct", filter = "errors")
    check code == 0
    let rows = rowLines(output)
    check rows.len == 1
    check rows.allIt("/api/orders/7" in it)

  test "--function keeps only the requests whose URL contains it":
    let dir = scratchDir("print-function")
    writeRecording(dir / "trace.ct", sessionSpans())
    let rows = rowLines(ctPrint(dir / "trace.ct", function = "users").output)
    check rows.len == 3
    check rows.allIt("/api/users" in it)

  test "--limit prints at most that many requests":
    let dir = scratchDir("print-limit")
    writeRecording(dir / "trace.ct", sessionSpans())
    let rows = rowLines(ctPrint(dir / "trace.ct", limit = 2).output)
    check rows.len == 2
    check "/api/orders/7" notin rows.join("\n")

  test "--format csv is a header and one line per request, no total":
    let dir = scratchDir("print-csv")
    writeRecording(dir / "trace.ct", sessionSpans())
    let output = ctPrint(dir / "trace.ct", format = "csv").output
    check "method,url,status_code,duration_ms,status" in output
    check "GET,/api/orders/7,500,8,error" in output
    check "Total:" notin output

  test "--format json prints each request as its JSON line, no total":
    let dir = scratchDir("print-json-rows")
    writeFile(dir / "session_manifest.jsonl",
      sidecarLine("GET", "/a", "200", "ok") & "\n" &
      sidecarLine("PUT", "/b", "409", "error") & "\n")
    let output = ctPrint(dir, format = "json").output
    check sidecarLine("GET", "/a", "200", "ok") in output
    check sidecarLine("PUT", "/b", "409", "error") in output
    check "Total:" notin output

  test "the stream wins: a sidecar beside the container is not printed":
    let dir = scratchDir("print-stream-wins")
    writeRecording(dir / "trace.ct", sessionSpans())
    writeSidecar(dir / "session_manifest.jsonl",
      [sidecarLine("PATCH", "/stale", "200", "ok")])
    let output = ctPrint(dir / "trace.ct").output
    check "/api/users" in output
    check "/stale" notin output
    check "Span manifest:" notin output

  test "a container without a stream prints the sidecar beside it":
    let dir = scratchDir("print-sidecar-fallback")
    writeRecording(dir / "trace.ct", @[])
    writeSidecar(dir / "session_manifest.jsonl",
      [sidecarLine("PATCH", "/legacy", "200", "ok")])
    let output = ctPrint(dir / "trace.ct").output
    check ("Span manifest: " & dir / "session_manifest.jsonl") in output
    check rowLines(output).len == 1
    check "/legacy" in output

  test "test-oracle output is refused with a failing exit status":
    let dir = scratchDir("print-oracle")
    writeFile(dir / "trace.json", "[]")
    let (output, code) = ctPrint(dir / "trace.json")
    check code == 1
    check TestOracleOutputError in output

suite "ct print --verify":
  test "a span manifest with requests passes":
    let dir = scratchDir("verify-manifest")
    writeSidecar(dir / "requests.jsonl", [
      sidecarLine("GET", "/a", "200", "ok"),
      sidecarLine("POST", "/b", "201", "ok")])
    check runVerify(PrintOptions(path: dir / "requests.jsonl", verify: true)) == 0

  test "a span manifest without a single request fails":
    let dir = scratchDir("verify-manifest-empty")
    writeFile(dir / "requests.jsonl", "\n\n")
    check runVerify(PrintOptions(path: dir / "requests.jsonl", verify: true)) == 1

  test "a container of a plausible size passes, a truncated one fails":
    let dir = scratchDir("verify-container")
    writeRecording(dir / "trace.ct", @[])
    check getFileSize(dir / "trace.ct") >= 100
    check runVerify(PrintOptions(path: dir / "trace.ct", verify: true)) == 0
    writeFile(dir / "stub.ct", "\xC0\xDE\x72\xAC\xE2")
    check runVerify(PrintOptions(path: dir / "stub.ct", verify: true)) == 1

  test "a container's requests are counted on the report":
    let dir = scratchDir("verify-container-requests")
    writeRecording(dir / "trace.ct", sessionSpans())
    let (output, code) = ctPrint(dir / "trace.ct", verify = true)
    check code == 0
    check "HTTP requests:  4" in output
    check "Status:         PASS" in output

  test "a directory's sidecar requests are counted":
    let dir = scratchDir("verify-dir-sidecar")
    writeSidecar(dir / "session_manifest.jsonl", [
      sidecarLine("GET", "/a", "200", "ok"),
      sidecarLine("GET", "/b", "200", "ok"),
      sidecarLine("GET", "/c", "500", "error")])
    let verdict = verifyTraceDirectory(dir)
    check verdict.httpRequestCount == 3
    check verdict.valid

  test "an empty directory fails with the reason":
    let dir = scratchDir("verify-dir-empty")
    let verdict = verifyTraceDirectory(dir)
    check not verdict.valid
    check verdict.errors == @["No traces or requests found in directory"]

  test "a failed verification exits 1 and prints nothing else":
    let dir = scratchDir("verify-exit")
    writeFile(dir / "requests.jsonl", "\n")
    let (output, code) = ctPrint(dir / "requests.jsonl", verify = true)
    check code == 1
    check "Status:         FAIL" in output
    check "Span manifest:" notin output
