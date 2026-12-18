## ``ct test run --request`` / ``list --request`` (NPTF §2.4; the request and
## results are reprobuild-pm Clispec-Library.md "The ``TestRunner`` adapter
## for ``ct test``"; the protocol is reprobuild-pm Executable-Protocols/
## test-2.md).
##
## The programs are small shell scripts: a ``whole`` program that exits 0 or
## 1, and a ``test/2`` program that lists three tests and answers for the one
## ``--run-exact`` names, writing its documents where ``--out`` says.

import std/[json, os, strutils, unittest]

import request_run
import ct_test

let root = getTempDir() / ("ct-test-request-" & $getCurrentProcessId())
# The stand-in recorders' rows must never reach the host's RunQuota store.
putEnv("CT_TEST_RUNQUOTA", "off")

proc script(path, body: string) =
  createDir(path.parentDir)
  writeFile(path, "#!/bin/sh\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

const test2Program = """
out=""; op=""; name=""
for a in "$@"; do
  case "$a" in
    --exec-protocol=test/2) ;;
    --out=*) out="${a#--out=}" ;;
    --list) op=list ;;
    --run-exact=*) op=run; name="${a#--run-exact=}" ;;
    *) exit 64 ;;
  esac
done
[ -n "$out" ] || exit 64
if [ "$op" = list ]; then
  printf '%s' '{"schema":"test-list/2","tests":[{"name":"add","qualified":"calc::arith::add","id":"#1"},{"name":"mul","qualified":"calc::arith::mul","id":"#2"},{"name":"gpu","qualified":"calc::gpu::gpu","id":"#3"}]}' > "$out"
  exit 0
fi
echo "running $name"
echo "diagnostic for $name" >&2
case "$name" in
  calc::arith::add) printf '%s' '{"schema":"test-result/2","tests":[{"name":"add","qualified":"calc::arith::add","id":"#1","status":"pass","durationMs":3}]}' > "$out"; exit 0 ;;
  calc::arith::mul) printf '%s' '{"schema":"test-result/2","tests":[{"name":"mul","qualified":"calc::arith::mul","id":"#2","status":"fail","durationMs":5,"message":"Check failed: mul(2, 3) == 7"}]}' > "$out"; exit 1 ;;
  calc::gpu::gpu) printf '%s' '{"schema":"test-result/2","tests":[{"name":"gpu","qualified":"calc::gpu::gpu","id":"#3","status":"skip","durationMs":0,"message":"no GPU"}]}' > "$out"; exit 0 ;;
esac
exit 64
"""

proc setupPrograms() =
  script(root / "bin" / "whole_pass", "echo whole output\nexit 0\n")
  script(root / "bin" / "whole_fail", "echo boom >&2\nexit 1\n")
  script(root / "bin" / "calc", test2Program)
  script(root / "bin" / "liar", "for a in \"$@\"; do case \"$a\" in --out=*) o=\"${a#--out=}\";; --list) l=1;; esac; done\n" &
    "if [ -n \"$l\" ]; then printf '%s' '{\"schema\":\"test-list/2\",\"tests\":[{\"name\":\"t\",\"qualified\":\"liar::t\",\"id\":\"#1\"}]}' > \"$o\"; exit 0; fi\n" &
    "printf '%s' '{\"schema\":\"test-result/2\",\"tests\":[{\"name\":\"t\",\"qualified\":\"liar::t\",\"id\":\"#1\",\"status\":\"pass\",\"durationMs\":1}]}' > \"$o\"; exit 1\n")
  script(root / "bin" / "silent", "for a in \"$@\"; do case \"$a\" in --out=*) o=\"${a#--out=}\";; --list) l=1;; esac; done\n" &
    "if [ -n \"$l\" ]; then printf '%s' '{\"schema\":\"test-list/2\",\"tests\":[{\"name\":\"t\",\"qualified\":\"silent::t\",\"id\":\"#1\"}]}' > \"$o\"; fi\nexit 0\n")

proc request(programs: JsonNode; names: seq[string] = @[]): TestRequest =
  parseRequest(%*{"schema": "ct-test-request/1", "outRoot": root / "out",
    "results": root / "out/test-runs/r/results.json",
    "evidence": root / "out/test-runs/r/evidence",
    "programs": programs, "selection": {"names": names}})

proc prog(name, kind: string): JsonNode =
  %*{"name": name, "binary": root / "bin" / name, "kind": kind, "backend": "c"}

proc byName(run: RequestRun; qualified: string): TestRow =
  for r in run.rows:
    if r.qualified == qualified: return r
  raise newException(KeyError, qualified)

suite "ct test run --request":
  setup:
    createDir(root)
    setupPrograms()
  teardown:
    removeDir(root)

  test "a request of another schema, kind or backend is refused":
    expect ValueError:
      discard parseRequest(%*{"schema": "ct-test-request/9", "results": "r",
        "evidence": "e", "programs": [prog("whole_pass", "whole")]})
    expect ValueError:
      discard request(%*[prog("whole_pass", "test/9")])
    expect ValueError:
      discard request(%*[{"name": "w", "binary": "b", "kind": "whole",
        "backend": "wasm"}])
    expect ValueError:
      discard request(%*[])

  test "a whole program is one test judged by its exit status":
    let run = runRequestTests(request(%*[prog("whole_pass", "whole"),
      prog("whole_fail", "whole")]))
    check run.rows.len == 2
    check byName(run, "whole_pass").status == "pass"
    check byName(run, "whole_fail").status == "fail"
    check requestExitCode(run) == 1
    let req = request(%*[prog("whole_pass", "whole")])
    let ok = runRequestTests(req)
    check requestExitCode(ok) == 0
    let outFile = req.results.parentDir / ok.rows[0].stdout
    check readFile(outFile).strip == "whole output"

  test "a test/2 program runs each test alone, judged by its answer":
    let req = request(%*[prog("calc", "test/2")])
    let run = runRequestTests(req)
    check run.rows.len == 3
    check byName(run, "calc::arith::add").status == "pass"
    check byName(run, "calc::arith::add").durationMs == 3
    let mul = byName(run, "calc::arith::mul")
    check mul.status == "fail"
    check "mul(2, 3)" in mul.message
    check byName(run, "calc::gpu::gpu").status == "skip"
    # each test's output and answer are evidence beside the results document
    check readFile(req.results.parentDir / mul.stdout).strip ==
      "running calc::arith::mul"
    check readFile(req.results.parentDir / mul.stderr).strip ==
      "diagnostic for calc::arith::mul"
    check fileExists(req.results.parentDir / mul.answer)
    check requestExitCode(run) == 1

  test "an answer that disagrees with the exit code, or none, is a failure":
    let liar = runRequestTests(request(%*[prog("liar", "test/2")]))
    check liar.rows[0].status == "fail"
    check "disagrees" in liar.rows[0].message
    let silent = runRequestTests(request(%*[prog("silent", "test/2")]))
    check silent.rows[0].status == "fail"
    check "no answer" in silent.rows[0].message

  test "a selection names a program, a test or a group":
    let ps = %*[prog("calc", "test/2"), prog("whole_pass", "whole")]
    check runRequestTests(request(ps, @["calc::mul"])).rows.len == 1
    check runRequestTests(request(ps, @["calc::#3"])).rows[0].name == "gpu"
    check runRequestTests(request(ps, @["calc::calc::arith::*"])).rows.len == 2
    check runRequestTests(request(ps, @["whole_pass"])).rows.len == 1
    let none = runRequestTests(request(ps, @["calc::nothing"]))
    check none.rows.len == 0
    check requestExitCode(none) == 2

  test "a missing binary is an error of the run, not a pass":
    let run = runRequestTests(request(%*[{"name": "gone",
      "binary": root / "bin/gone", "kind": "whole", "backend": "c"}]))
    check run.errors.len == 1
    check requestExitCode(run) == 1

  test "the results document is ct-test-results/1":
    let req = request(%*[prog("calc", "test/2")])
    let run = runRequestTests(req)
    writeResults(req, run)
    let doc = parseJson(readFile(req.results))
    check doc["schema"].getStr == "ct-test-results/1"
    check doc["tests"].len == 3
    let row = doc["tests"][1]
    for member in ["program", "name", "qualified", "id", "status",
                   "durationMs", "processMs", "stdout", "stderr", "answer"]:
      check row.hasKey(member)

  test "ct test run --request writes the results and exits by them":
    let reqFile = root / "req.json"
    writeFile(reqFile, $(%*{"schema": "ct-test-request/1",
      "outRoot": root / "out", "results": root / "out/res.json",
      "evidence": root / "out/ev", "programs": [prog("whole_pass", "whole")],
      "selection": {"names": []}}))
    check runCtTestCli(@["test", "run", "--request=" & reqFile]) == 0
    check parseJson(readFile(root / "out/res.json"))["tests"][0]["status"].getStr == "pass"
    writeFile(reqFile, $(%*{"schema": "ct-test-request/1",
      "outRoot": root / "out", "results": root / "out/res.json",
      "evidence": root / "out/ev", "programs": [prog("whole_fail", "whole")],
      "selection": {"names": []}}))
    check runCtTestCli(@["test", "run", "--request=" & reqFile]) == 1
    check runCtTestCli(@["test", "run", "--request=" & root / "nope.json"]) == 64

  test "ct test list --request names each selected test":
    var errors: seq[string]
    let names = listRequestTests(request(%*[prog("calc", "test/2"),
      prog("whole_pass", "whole")]), errors)
    check errors.len == 0
    check names == @["calc::calc::arith::add", "calc::calc::arith::mul",
      "calc::calc::gpu::gpu", "whole_pass"]

# ---------------------------------------------------------------------------
# Recorded runs (CT-Test-Recorded-Runs.md): the request's ``record`` member.
# The recorder is a stand-in that answers as ``ct-mcr`` does.
# ---------------------------------------------------------------------------

proc fakeMcr(name: string; replayStop = "rsrExit"): string =
  result = root / "rec" / name / "ct-mcr"
  script(result, """
case "$1" in
record)
  trace="$3"; shift 4
  "$@" > /dev/null; rc=$?
  head -c 4096 /dev/zero > "$trace"
  echo "recording complete: $trace"
  echo "exit_code: $rc"
  exit 0 ;;
replay-worker)
  echo "M-RTI-3: stop=""" & replayStop & """ steps=12"
  echo "replay completed (""" & replayStop & """, exit=0)"
  exit 0 ;;
esac
exit 2
""")

proc recordedRequest(programs: JsonNode; recorder: string;
                     gate = "none"): TestRequest =
  parseRequest(%*{"schema": "ct-test-request/1", "outRoot": root / "out",
    "results": root / "out/test-runs/r/results.json",
    "evidence": root / "out/test-runs/r/evidence",
    "programs": programs, "selection": {"names": []},
    "record": {"recorders": [{"name": "mcr", "program": recorder,
                              "build": "fake1"},
                             {"name": "lang"}],
               "keep": "failed", "gate": gate}})

suite "ct test run --request with a record member":
  setup:
    createDir(root)
    setupPrograms()
  teardown:
    removeDir(root)

  test "each test is recorded per recorder, with its outcome and size":
    let req = recordedRequest(%*[prog("whole_pass", "whole"),
      prog("calc", "test/2")], fakeMcr("ok"))
    let run = runRequestTests(req)
    let whole = byName(run, "whole_pass")
    let recs = whole.extra["recordings"]
    check recs.len == 2
    check recs[0]["recorder"].getStr == "mcr"
    check recs[0]["verdict"].getStr == "pass"
    check recs[0]["traceBytes"].getInt == 4096
    check recs[0]["recorderBuild"].getStr == "fake1"
    check recs[1]["recorder"].getStr == "lang"
    check recs[1]["verdict"].getStr == "not_run"
    # a test/2 test is recorded with an answer file of its own
    let add = byName(run, "calc::arith::add")
    check add.extra["recordings"][0]["verdict"].getStr == "pass"
    check fileExists(req.results.parentDir / add.answer)
    check requestExitCode(run) == 1   # mul fails natively

  test "a test that fails natively is excluded, not blamed on the recorder":
    let run = runRequestTests(recordedRequest(%*[prog("calc", "test/2")],
      fakeMcr("ok2")))
    let mul = byName(run, "calc::arith::mul")
    check mul.extra["recordings"][0]["verdict"].getStr == "excluded"

  test "the rows are written for RunQuota beside the evidence":
    let req = recordedRequest(%*[prog("whole_pass", "whole")], fakeMcr("rows"))
    let run = runRequestTests(req)
    check run.recordRows.len == 2
    check run.recordRows[0]["backend"].getStr == "mcr"
    check run.recordRows[0]["trace_bytes"].getInt == 4096
    check run.recordRows[0]["test_id"].getStr == "whole_pass::whole_pass"
    let lines = readFile(req.evidence / "recordings.ndjson").strip.splitLines
    check lines.len == 2

  test "ungated, a recorder failure changes no result; gated, it fails the test":
    let free = runRequestTests(recordedRequest(%*[prog("whole_pass", "whole")],
      fakeMcr("div1", replayStop = "rsrDivergence")))
    check free.rows[0].status == "pass"
    check free.rows[0].extra["recordings"][0]["verdict"].getStr == "replay_fail"
    check requestExitCode(free) == 0
    let gated = runRequestTests(recordedRequest(%*[prog("whole_pass", "whole")],
      fakeMcr("div2", replayStop = "rsrDivergence"), gate = "pass"))
    check gated.rows[0].status == "fail"
    check requestExitCode(gated) == 1

  test "a bad record member is refused before anything runs":
    expect ValueError:
      discard parseRequest(%*{"schema": "ct-test-request/1",
        "results": root / "r.json", "evidence": root / "ev",
        "programs": [prog("whole_pass", "whole")],
        "record": {"recorders": [{"name": "gdb", "program": "/x"}]}})

  test "with RunQuota off the rows stay local, and the results say so":
    let req = recordedRequest(%*[prog("whole_pass", "whole")], fakeMcr("rq"))
    let run = runRequestTests(req)
    writeResults(req, run)
    let doc = parseJson(readFile(req.results))
    check doc["runquota"]["rows"].getInt == 2
    check doc["runquota"]["sent"].getInt == 0
