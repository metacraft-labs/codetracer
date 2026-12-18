## Recorded test runs: the rows of each recorded execution, sent to the host's
## RunQuota observation store (codetracer-specs
## ``spec/Planned-Features/CT-Test-Recorded-Runs.md`` §6).
##
## The extensions are the recorder-compatibility dataset's
## (``spec/Testing/Recorder-Compatibility-Sweep.md`` §3): ``ext_test_execution``
## (framework-neutral) and ``ext_codetracer_test`` (CodeTracer's own facts),
## declared as data ladders by one owner, so the sweep's rows and ``ct test``'s
## are one table and compare directly. Each recorded execution gets a lease of
## its own -- a sub-lease of the lease ``ct test`` runs under when
## ``RUNQUOTA_PARENT_LEASE`` names one, else a host lease -- which is its row in
## the execution spine, and the two extension rows are attached to it.
##
## Nothing here is fatal: with no daemon, or a refusal, the rows stay in the
## run's ``recordings.ndjson`` and the caller is told why they were not sent.

import std/[json, options, os, strutils]

import runquota_client, runquota_core, runquota_ladder, runquota_protocol

const
  TestExt* = "test_execution"
  CtExt* = "codetracer_test"
  ExtOwner* = "codetracer-recorder-sweep"
    ## The dataset's owner: the sweep declared it first, and a second owner
    ## for the same extension would be a second table.
  TestVersion* = 1'i64
  testCols* = ["test_id", "suite", "status", "error_message", "skip_reason",
               "stdout_len", "stderr_len"]
  ctText* = ["recording_path", "trace_id", "trace_format_version", "recorder",
             "sweep_id", "repo", "mainline", "repo_sha", "test_id", "runner",
             "backend", "recorder_build", "replay_stop", "verdict",
             "failure_class", "first_error"]
  ctInt* = ["replay_ok", "native_rc", "native_wall_ms", "record_rc",
            "record_wall_ms", "record_cpu_ms", "record_peak_rss", "replay_rc",
            "replay_exit", "replay_wall_ms", "replay_cpu_ms", "replay_peak_rss",
            "output_match", "trace_bytes", "contaminated"]
  ctReal* = ["load1", "load_end"]

proc ctVersion*(): int64 =
  ## 1 until the host daemon speaks the protocol minor that releases columns
  ## (32); ``CT_TEST_RQ_CT_VERSION=2`` writes v2, as the sweep's knob does.
  if getEnv("CT_TEST_RQ_CT_VERSION") == "2": 2'i64 else: 1'i64

proc ctColumns*(): seq[string] =
  for c in ctText: result.add c
  for c in ctInt: result.add c
  for c in ctReal: result.add c

proc cell*(j: JsonNode; name: string): ExtensionCellWire =
  ## A missing or null value is NULL: unknown is never zero.
  let v = j{name}
  if v.isNil or v.kind == JNull:
    return ExtensionCellWire(kind: extCellNull)
  if name in ctInt or name in ["stdout_len", "stderr_len"]:
    case v.kind
    of JInt: return wireInt(v.getBiggestInt())
    of JFloat: return wireInt(int64(v.getFloat()))
    of JBool: return wireInt(if v.getBool(): 1 else: 0)
    else: return ExtensionCellWire(kind: extCellNull)
  if name in ctReal:
    case v.kind
    of JInt: return wireReal(float(v.getBiggestInt()))
    of JFloat: return wireReal(v.getFloat())
    else: return ExtensionCellWire(kind: extCellNull)
  if v.kind == JString: wireText(v.getStr()[0 ..< min(v.getStr().len, 2000)])
  else: wireText($v)

proc rowOf*(j: JsonNode; cols: openArray[string]):
    (seq[string], seq[ExtensionCellWire]) =
  for c in cols:
    result[0].add c
    result[1].add cell(j, c)

proc testLadder*(): seq[LadderStep] =
  @[@[createTable([
    ladderColumn("test_id", lctText), ladderColumn("suite", lctText),
    ladderColumn("status", lctText).withAllowed([ladderText("pass"),
      ladderText("fail"), ladderText("skip"), ladderText("xfail"),
      ladderText("xpass"), ladderText("leak"), ladderText("timeout")]),
    ladderColumn("error_message", lctText), ladderColumn("skip_reason", lctText),
    ladderColumn("stdout_len", lctInteger),
    ladderColumn("stderr_len", lctInteger)])]]

proc ctLadder*(): seq[LadderStep] =
  var cols: seq[LadderColumn]
  for c in ctText: cols.add ladderColumn(c, lctText)
  for c in ctInt: cols.add ladderColumn(c, lctInteger)
  for c in ctReal: cols.add ladderColumn(c, lctReal)
  result = @[@[createTable(cols),
               createIndex("by_test", ["repo", "test_id", "backend"])]]
  var rel: LadderStep
  for c in ["repo", "mainline", "repo_sha", "recorder_build", "backend",
            "test_id", "runner", "verdict", "failure_class", "sweep_id"]:
    rel.add releaseColumn(c)
  result.add rel

proc testExecutionRow*(ct: JsonNode; suite, status: string): JsonNode =
  ## The framework-neutral row of one recorded execution: its test, and the
  ## recorded run's result as the runner judged it.
  %*{"test_id": ct{"test_id"}.getStr, "suite": suite, "status": status,
     "error_message": ct{"first_error"}}

type
  SendReport* = object
    sent*: int
    error*: string  ## why rows were not sent; "" when every row was

proc sendRecordingRows*(rows: seq[tuple[test, ct: JsonNode]];
                        label = "ct-test/record"): SendReport =
  ## Attach each pair of rows to a lease of its own. Stops at the first
  ## failure and reports it; the rows are never lost (the caller keeps the
  ## run's ``recordings.ndjson``).
  if rows.len == 0: return
  var client: RunQuotaClient
  var session: RunQuotaSession
  try:
    client = connectDefault()
    session = client.registerSession("ct-test", "1")
    for (id, ver, steps) in [(TestExt, TestVersion, testLadder()),
                             (CtExt, ctVersion(), ctLadder())]:
      let outcome = session.declareExtension(id, ExtOwner, ver, steps)
      if outcome.len > 0:
        return SendReport(error: "declaration of " & id & " refused: " & outcome)
    let parent = parentLeaseFromEnvironment()
    for (test, ct) in rows:
      var lease: RunQuotaLease
      if parent.isSome:
        lease = session.requestSubLeaseWaiting(parent.get, label, label,
          milliCpu(1), milliCpu(1), bytes(0))
      else:
        var req = resourceRequest(label, milliCpu(1), bytes(0))
        req.commandStatsId = label
        lease = session.requestLeaseWaiting(req)
      if not lease.active:
        return SendReport(sent: result.sent, error: "no lease granted")
      lease.markStarting()
      lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
      let rc = ct{"record_rc"}.getInt(0)
      lease.finish(outcome = (if rc == 0: succeeded() else: failed(uint32(max(rc, 1)))),
        peakMemoryBytes = uint64(max(ct{"record_peak_rss"}.getBiggestInt(0), 0)),
        processCount = 1'u32)
      let leaseNo = lease.id.value
      lease.release()
      let (tc, tv) = rowOf(test, testCols)
      session.recordExtensionRow(leaseNo, TestExt, TestVersion, tc, tv)
      let (cc, cv) = rowOf(ct, ctColumns())
      session.recordExtensionRow(leaseNo, CtExt, ctVersion(), cc, cv)
      inc result.sent
    try: session.closeSession() except CatchableError: discard
    client.close()
  except CatchableError as err:
    result.error = "RunQuota: " & err.msg
