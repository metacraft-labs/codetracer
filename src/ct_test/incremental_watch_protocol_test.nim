## The `ct test --incremental --watch-record` / `--watch-decide` protocol, end to
## end through `runIncremental` — the entry point `ct` dispatches to.
##
## These two modes are a machine interface: a build watcher records a test edge
## with `--watch-record`, later asks `--watch-decide` whether the edge can be
## skipped, and reads ONE line of JSON from stdout plus the exit status. The
## suite drives both modes against a real recording (the `m0_three_funcs` CTFS
## `.ct` of a small Ruby program) and pins what that consumer relies on:
##
##   * `--watch-record` persists the edge and prints `{"ok":true,"error":""}`;
##   * `--watch-decide` prints `{"status":"skip","reason":"unchanged",...}` only
##     while every executed function is unchanged, and `"status":"run"` with the
##     changed functions named after an edit;
##   * `--non-deterministic` on the record makes every later decision a run;
##   * an argument error exits 2 with nothing on stdout and no cache written —
##     a bad invocation must never produce a skip or poison the cache;
##   * an unreadable cache is a fail-safe RUN decision (exit 0), not an error.
##
## stdout is captured by pointing file descriptor 1 at a temp file for the
## duration of one `runIncremental` call, which is exactly what a consumer that
## execs `ct` reads.

import std/[os, json, posix, strutils, times, unittest]
import results

import incremental_cli
import incremental/m0_three_funcs_trace

const
  fixtureSource = currentSourcePath().parentDir / "incremental" / "fixtures" /
    "m0_three_funcs" / "src" / "three_funcs.rb"
  relSourcePath = "fixtures/m0_three_funcs/src/three_funcs.rb"
  testId = "watch::three_funcs"

var counter = 0

proc freshDir(prefix: string): string =
  inc counter
  let stamp = (epochTime() * 1_000_000.0).int64
  result = getTempDir() / (prefix & $stamp & "_" & $counter)
  createDir(result)

proc makeSourceRoot(): string =
  ## A temp source tree holding the fixture program at the path its recording
  ## names (recorded absolute paths are resolved under the source root).
  result = freshDir("ct_watch_src_")
  let dst = result / relSourcePath
  createDir(dst.parentDir)
  copyFile(fixtureSource, dst)

proc runCapturing(args: seq[string]): tuple[code: int, output: string] =
  ## Run `runIncremental(args)` with stdout redirected into a temp file and
  ## return its exit code and everything it printed to stdout.
  let path = getTempDir() / ("ct_watch_protocol_stdout_" &
    $getCurrentProcessId() & "_" & $counter & ".txt")
  inc counter
  flushFile(stdout)
  let saved = dup(STDOUT_FILENO)
  doAssert saved >= 0, "dup(stdout) failed"
  var sink: File
  doAssert open(sink, path, fmWrite), "cannot open " & path
  doAssert dup2(getOsFileHandle(sink), STDOUT_FILENO) >= 0, "dup2 failed"
  var code = -1
  try:
    code = runIncremental(args)
  finally:
    flushFile(stdout)
    doAssert dup2(saved, STDOUT_FILENO) >= 0, "restoring stdout failed"
    discard posix.close(saved)
    sink.close()
  (code, readFile(path))

proc edgeArgs(mode, root, cache: string): seq[string] =
  @[mode, "--test-id=" & testId, "--trace-dir=" & threeFuncsTraceDir(),
    "--source-root=" & root, "--cache-path=" & cache]

proc jsonLine(output: string): JsonNode =
  ## The protocol prints exactly one line of JSON.
  let lines = output.strip().splitLines()
  doAssert lines.len == 1, "expected one line of JSON, got: " & output
  parseJson(lines[0])

suite "ct test --incremental --watch-record / --watch-decide protocol":

  test "a recorded edge is reported as an unchanged skip":
    let root = makeSourceRoot()
    let cache = root / "state" / "cache.json"
    let recorded = runCapturing(edgeArgs("--watch-record", root, cache))
    check recorded.code == 0
    let rec = jsonLine(recorded.output)
    check rec["ok"].getBool()
    check rec["error"].getStr() == ""
    check fileExists(cache)

    let decided = runCapturing(edgeArgs("--watch-decide", root, cache))
    check decided.code == 0
    let d = jsonLine(decided.output)
    check d["status"].getStr() == "skip"
    check d["reason"].getStr() == "unchanged"
    check d["changedFuncs"].len == 0

  test "an edge never recorded is a fresh run":
    let root = makeSourceRoot()
    let decided = runCapturing(edgeArgs("--watch-decide", root,
      root / "never-written.json"))
    check decided.code == 0
    let d = jsonLine(decided.output)
    check d["status"].getStr() == "run"
    check d["reason"].getStr() == "fresh"

  test "an edit to an executed function is a run that names the function":
    let root = makeSourceRoot()
    let cache = root / "cache.json"
    require runCapturing(edgeArgs("--watch-record", root, cache)).code == 0
    let path = root / relSourcePath
    writeFile(path, readFile(path).replace("  1 + 1", "  1 + 2"))
    let decided = runCapturing(edgeArgs("--watch-decide", root, cache))
    check decided.code == 0
    let d = jsonLine(decided.output)
    check d["status"].getStr() == "run"
    check d["changedFuncs"] == %*["used_a"]
    check "used_a" in d["reason"].getStr()

  test "an edge recorded as non-deterministic is always a run":
    let root = makeSourceRoot()
    let cache = root / "cache.json"
    let recorded = runCapturing(edgeArgs("--watch-record", root, cache) &
      @["--non-deterministic"])
    check recorded.code == 0
    check jsonLine(recorded.output)["ok"].getBool()
    # Nothing changed, so only the recorded marking can make this a run.
    let d = jsonLine(runCapturing(edgeArgs("--watch-decide", root, cache)).output)
    check d["status"].getStr() == "run"
    check d["reason"].getStr() == "non-deterministic"

  test "an argument error exits 2, prints no decision and writes no cache":
    let root = makeSourceRoot()
    let cache = root / "cache.json"
    for mode in ["--watch-decide", "--watch-record"]:
      checkpoint mode
      let noTestId = runCapturing(@[mode, "--trace-dir=" & threeFuncsTraceDir(),
        "--source-root=" & root, "--cache-path=" & cache])
      check noTestId.code == 2
      check noTestId.output.strip() == ""
      let unknown = runCapturing(edgeArgs(mode, root, cache) & @["--bogus"])
      check unknown.code == 2
      check unknown.output.strip() == ""
    check not fileExists(cache)

  test "an unreadable cache is a fail-safe run, not an error":
    let root = makeSourceRoot()
    let cache = root / "cache.json"
    writeFile(cache, "{ this is not a cache")
    let decided = runCapturing(edgeArgs("--watch-decide", root, cache))
    check decided.code == 0
    let d = jsonLine(decided.output)
    check d["status"].getStr() == "run"
    check d["reason"].getStr().startsWith("error:")
