## test_nim_display.nim — Unit tests for FDR-3.1..FDR-3.6 Nim display fixes:
##   - FDR-3.1: Runtime Nim variable demangling (`_p0`, `_1`, `Result`) + origin lookup
##   - FDR-3.2: Hide Nim compiler temporaries when Nim source is focused (keep in `.nim.c`)
##   - FDR-3.3: Map C primitive/internal types -> Nim types in `VARIABLES`
##   - FDR-3.5: Suppress stack-garbage `before ->` on Nim `var`/`let` declaration lines
##   - FDR-3.6: Strip ANSI SGR in `EVENT LOG` & filter raw `kind=5` binary syscalls

import std/[unittest, json, options, strutils]

import isonim/core/[signals, computation, owner]
import ../../backend/[backend_service, mock_backend]
import ../../store/[replay_data_store, types as store_types]
import ../../viewmodels/[nim_display, state_vm, flow_layout, event_log_vm, origin_chain_types]

suite "FDR-3.1..3.3 Nim variable demangling, temp filtering & type mapping":
  test "demangleNimVarName strips Nim 2 C suffixes cleanly":
    check demangleNimVarName("wire_p0") == "wire"
    check demangleNimVarName("step_p1") == "step"
    check demangleNimVarName("frameIdx_1") == "frameIdx"
    check demangleNimVarName("op_1") == "op"
    check demangleNimVarName("decodedU16_1") == "decodedU16"
    check demangleNimVarName("peakDelta_1") == "peakDelta"
    check demangleNimVarName("Result") == "result"
    check demangleNimVarName("globalBuf__netpulse_u14") == "globalBuf"
    # Preserves plain names and snake_case
    check demangleNimVarName("my_var") == "my_var"
    check demangleNimVarName("crc32c") == "crc32c"
    check demangleNimVarName("my__1") == "my__1"

  test "isNimCompilerTemp identifies compiler temporaries without hiding user vars":
    for temp in [
      "colontmpD_", "colontmpD__2", "colontmp_1", "colonc1__1", "colonenv_1",
      "oldNimErrFin4_", "oldNimErrFin33_", "oldNimErrFin116_", "nimErrorFlag",
      "T1_", "T2_", "T14_", "T15_",
      "FR_", "nimErr_", "TM__AIlBo1dBhltchfpPmzzoSYA_4",
      "TM__ZFMqZsi9aU2EaKxl9bL9aStDw_8", "NTIv2__abc123",
      "framePtr__system_u2723", "wire_p0Len_0",
    ]:
      check isNimCompilerTemp(temp)
    for userVar in [
      "wire_p0", "step_p1", "frameIdx_1", "op_1", "Result",
      "T", "Temp_1", "total_1", "frames_p0",
    ]:
      check not isNimCompilerTemp(userVar)

  test "mapNimDisplayType maps C primitive and Nim internal types to Nim types":
    check mapNimDisplayType("NI") == "int"
    check mapNimDisplayType("long") == "int"
    check mapNimDisplayType("long long") == "int"
    check mapNimDisplayType("NI32") == "int32"
    check mapNimDisplayType("NI16") == "int16"
    check mapNimDisplayType("short") == "int16"
    check mapNimDisplayType("NU16") == "uint16"
    check mapNimDisplayType("unsigned short") == "uint16"
    check mapNimDisplayType("NU8") == "uint8"
    check mapNimDisplayType("unsigned char") == "uint8"
    check mapNimDisplayType("NIM_BOOL") == "bool"
    check mapNimDisplayType("NIM_CHAR") == "char"
    check mapNimDisplayType("NimStringV2") == "string"
    check mapNimDisplayType("NimStringV2 *") == "string"
    check mapNimDisplayType("tyObject_SensorPacket__3HhLPiGZ3c2yBFDS9aepNvQ") == "SensorPacket"
    check mapNimDisplayType("struct tyObject_BatchResult__RvC3fY7NzT26XMViWzHXwQ *") == "ref BatchResult"
    check mapNimDisplayType("tySequence__NU8__abc123") == "seq[uint8]"
    check mapNimDisplayType("tySequence__6H5Oh5UUvVCLiakt9aTwtUQ") == "seq[...]"
    check mapNimDisplayType("seq[NU8]") == "seq[uint8]"
    check mapNimDisplayType("openArray[tyObject_SensorPacket__3Hh]") == "openArray[SensorPacket]"

  test "StateVM filters temps, demangles names, and maps types when Nim source is focused":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let store = createReplayDataStore(newMockBackendService(autoRespond = true).toBackendService())
      store.sourceLanguageOf = proc(path: string): string =
        if path.endsWith(".nim"): "nim" else: "c"
      store.debugger.val = DebuggerState(
        location: store_types.Location(file: "/tmp/netpulse/src/codec_runtime.nim", line: 47))
      let rawLocals = @[
        store_types.Variable(name: "wire_p0", value: "[1, 100, 2]", typeName: "tySequence__6H5Oh5UUvVCLiakt9aTwtUQ"),
        store_types.Variable(name: "step_p1", value: "4", typeName: "long"),
        store_types.Variable(name: "op_1", value: "1", typeName: "unsigned char"),
        store_types.Variable(name: "pkt_1", value: "{seqNo: 1001}", typeName: "tyObject_SensorPacket__3HhLPiGZ3c2yBFDS9aepNvQ",
          hasChildren: true,
          children: @[
            store_types.Variable(name: "dx", value: "-4", typeName: "NI16"),
            store_types.Variable(name: "flags", value: "5", typeName: "NU8"),
          ]),
        store_types.Variable(name: "colontmpD_", value: "0", typeName: "NI"),
        store_types.Variable(name: "T14_", value: "0", typeName: "NIM_BOOL"),
        store_types.Variable(name: "FR_", value: "{...}", typeName: "TFrame"),
        store_types.Variable(name: "nimErr_", value: "0x0", typeName: "NIM_BOOL *"),
        store_types.Variable(name: "TM__ZFMqZsi9aU2EaKxl9bL9aStDw_8", value: "\"ok\"", typeName: "NimStringV2"),
        store_types.Variable(name: "framePtr__system_u2723", value: "0x1", typeName: "TFrame *"),
      ]
      discard store.applyLocalsResponse(rawLocals, store.stopStamp())
      let vm = createStateVM(store)
      vm.updateOriginSummaries(@[("op_1", OriginSummary(terminatorExpr: "wire[0]", hopCount: 1'u32))])

      let rows = vm.currentVariables.val
      check rows.len == 4
      check rows[0].name == "wire"
      check rows[0].typeName == "seq[...]"
      check rows[1].name == "step"
      check rows[1].typeName == "int"
      check rows[2].name == "op"
      check rows[2].typeName == "uint8"
      check rows[3].name == "pkt"
      check rows[3].typeName == "SensorPacket"
      check rows[3].children[0].typeName == "int16"
      check rows[3].children[1].typeName == "uint8"
      # Demangled row still finds its origin summary stored under raw mangled key.
      check vm.originSummaryFor("op").isSome

      # When Generated C (`.nim.c`) is focused, keep raw C names/temps intact.
      store.debugger.val = DebuggerState(
        location: store_types.Location(file: "/tmp/nc/@mcodec_runtime.nim.c", line: 461))
      check vm.currentVariables.val.len == rawLocals.len
      check vm.currentVariables.val[0].name == "wire_p0"

suite "FDR-3.5 Suppress stack-garbage before -> on Nim var/let declarations":
  test "isNimVarDeclLine and isNimVarDeclAt detect single- and multi-line var/let declarations":
    let lines = @[
      "proc run() =",
      "  var pings = 0",
      "  let u = (raw shr 1) xor (0'u16 - (raw and 1'u16))",
      "  pings = pings + 1",
      "  var",
      "    total: int = 0",
      "    a, b = 1",
      "  total += 5",
    ]
    check isNimVarDeclAt(lines, 2, "pings")
    check isNimVarDeclAt(lines, 2, "pings_1")
    check isNimVarDeclAt(lines, 3, "u")
    check not isNimVarDeclAt(lines, 4, "pings")
    check isNimVarDeclAt(lines, 6, "total")
    check isNimVarDeclAt(lines, 7, "b")
    check not isNimVarDeclAt(lines, 8, "total")

  test "resolveFlowValueMode suppresses before -> on declaration lines":
    check resolveFlowValueMode(hasBefore = true, hasAfter = true,
                               valuesEqual = false, suppressBefore = false) == fvmBeforeAndAfter
    check resolveFlowValueMode(hasBefore = true, hasAfter = true,
                               valuesEqual = false, suppressBefore = true) == fvmAfter

suite "FDR-3.6 Event Log ANSI SGR stripping and kind=5 binary syscall filtering":
  test "stripAnsiSgr and eventLogText clean std/unittest SGR escape codes":
    let raw = "\x1b[1m\x1b[32m  [OK] \x1b[0msingle packet pack/unpack roundtrip\n"
    check stripAnsiSgr(raw) == "  [OK] single packet pack/unpack roundtrip\n"
    let row = EventLogRow(kind: "stdout", kindId: 0, value: raw)
    check eventLogText(row) == "stdout:   [OK] single packet pack/unpack roundtrip"
    check "\x1b" notin eventLogText(row)

  test "applyEventLogResponse filters default kind=5 binary syscalls but keeps stdout/stderr":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let store = createReplayDataStore(newMockBackendService(autoRespond = true).toBackendService())
      let payload = %*{
        "total": 4,
        "events": [
          {"kind": 5, "stdout": false, "content": "<144 bytes of binary data>", "rrEventId": 1, "directLocationRRTicks": 10},
          {"kind": 5, "stdout": false, "content": "<36 bytes of binary data>", "rrEventId": 2, "directLocationRRTicks": 20},
          {"kind": 0, "stdout": true, "content": "\x1b[1m\x1b[32m  [OK] \x1b[0mpass\n", "rrEventId": 3, "directLocationRRTicks": 30},
          {"kind": 14, "stdout": false, "content": "Check failed: peakDelta == 4\n", "rrEventId": 4, "directLocationRRTicks": 40},
        ]
      }
      store.applyEventLogResponse(payload, start = 0, searched = false)
      check store.eventLog.rows.val.len == 2
      check store.eventLog.recordsTotal.val == 2
      check eventLogText(store.eventLog.rows.val[0]) == "stdout:   [OK] pass"
      check eventLogText(store.eventLog.rows.val[1]) == "Check failed: peakDelta == 4"

      # When explicitly filtered/searched, kind=5 rows are preserved.
      store.applyEventLogResponse(payload, start = 0, searched = true)
      check store.eventLog.rows.val.len == 4

  test "applyEventLogResponse keeps each kept row's recorded eventIndex":
    # PLAT-50 K26: a page of a log ordered by output carries each event's
    # place in the recorded log; hiding a binary row must not renumber it.
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let store = createReplayDataStore(newMockBackendService(autoRespond = true).toBackendService())
      let payload = %*{
        "total": 3,
        "events": [
          {"kind": 0, "stdout": true, "content": "1 + 2 * 3 - 4 / 2 = 2\n", "rrEventId": 5, "eventIndex": 4, "directLocationRRTicks": 168},
          {"kind": 5, "stdout": false, "content": "<36 bytes of binary data>", "rrEventId": 1, "eventIndex": 0, "directLocationRRTicks": 20},
          {"kind": 0, "stdout": true, "content": "10 - 4 + 1 = 7\n", "rrEventId": 3, "eventIndex": 2, "directLocationRRTicks": 68},
        ]
      }
      store.applyEventLogResponse(payload, start = 0, searched = false)
      check store.eventLog.rows.val.len == 2
      check store.eventLog.rows.val[0].eventIndex == 4
      check store.eventLog.rows.val[1].eventIndex == 2

  test "applyEventLogResponse filters raw MCR readlink(/proc/self/exe) kind=5 binary-path rows":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let store = createReplayDataStore(newMockBackendService(autoRespond = true).toBackendService())
      let payload = %*{
        "total": 6,
        "events": [
          {"kind": 5, "stdout": false, "content": "/tmp/ct-scenario-1/ct-home/data/rec/test_codec_runtime", "rrEventId": 2726, "directLocationRRTicks": 2726},
          {"kind": 5, "stdout": false, "content": "/tmp/ct-scenario-1/ct-home/data/rec/test_codec_runtime", "rrEventId": 2728, "directLocationRRTicks": 2728},
          {"kind": 5, "stdout": false, "content": "/tmp/ct-scenario-1/ct-home/data/rec/test_codec_runtime", "rrEventId": 2831, "directLocationRRTicks": 2831},
          {"kind": 5, "stdout": false, "content": "/tmp/ct-scenario-1/ct-home/data/rec/test_codec_runtime", "rrEventId": 2856, "directLocationRRTicks": 2856},
          {"kind": 0, "stdout": true, "content": "[Suite] netpulse codec runtime & C FFI\n", "rrEventId": 5545, "directLocationRRTicks": 5545},
          {"kind": 0, "stdout": true, "content": "[OK] single packet pack/unpack roundtrip\n", "rrEventId": 5561, "directLocationRRTicks": 5561},
        ]
      }
      store.applyEventLogResponse(payload, start = 0, searched = false)
      check store.eventLog.rows.val.len == 2
      check store.eventLog.recordsTotal.val == 2
      check eventLogText(store.eventLog.rows.val[0]) == "stdout: [Suite] netpulse codec runtime & C FFI"
      check eventLogText(store.eventLog.rows.val[1]) == "stdout: [OK] single packet pack/unpack roundtrip"
      # Explicit search/filter still retains them.
      store.applyEventLogResponse(payload, start = 0, searched = true)
      check store.eventLog.rows.val.len == 6
