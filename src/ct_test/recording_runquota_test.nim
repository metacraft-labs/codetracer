## The RunQuota rows of a recorded execution (CT-Test-Recorded-Runs.md §6;
## Recorder-Compatibility-Sweep.md §3): cells, the framework-neutral row, and
## sending with no daemon, which never loses a row.

import std/[json, os, unittest]

import recording_runquota
import runquota_protocol

suite "recording rows for RunQuota":
  test "unknown is NULL, never zero; integers and reals keep their type":
    let row = %*{"trace_bytes": 4096, "replay_exit": nil, "verdict": "pass",
                 "load1": 3, "output_match": true}
    check cell(row, "trace_bytes").kind == extCellInt
    check cell(row, "replay_exit").kind == extCellNull
    check cell(row, "missing").kind == extCellNull
    check cell(row, "verdict").kind == extCellText
    check cell(row, "load1").kind == extCellReal
    check cell(row, "output_match").kind == extCellInt

  test "every ext_codetracer_test column has a cell":
    let (cols, cells) = rowOf(%*{"backend": "mcr"}, ctColumns())
    check cols.len == cells.len
    check "trace_bytes" in cols
    check "backend" in cols

  test "the framework-neutral row names the test and the recorded result":
    let t = testExecutionRow(%*{"test_id": "p::t", "first_error": nil},
      "ct-test", "pass")
    check t["test_id"].getStr == "p::t"
    check t["suite"].getStr == "ct-test"
    check t["status"].getStr == "pass"

  test "with no daemon nothing is sent and the reason is given":
    putEnv("RUNQUOTA_SOCKET", getTempDir() / "no-such-runquota.sock")
    putEnv("RUNQUOTA_ENDPOINT", getTempDir() / "no-such-runquota.sock")
    let r = sendRecordingRows(@[(test: %*{"test_id": "x"},
      ct: %*{"test_id": "x", "record_rc": 0})])
    check r.sent == 0
    check r.error.len > 0
