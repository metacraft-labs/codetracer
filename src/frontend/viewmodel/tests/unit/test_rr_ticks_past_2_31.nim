## test_rr_ticks_past_2_31.nim
##
## A recording's ticks and step ids are read whole when they pass 2^31.
##
## An rr recording's ticks pass 2^31 in a long run: main's flow in the Pascal
## sudoku solver ends at 9,276,738,568. On the JS backend a Nim `int` is
## range-checked to 32 bits, so `getInt` (and `int(getBiggestInt)`) on such a
## tick raised RangeDefect, and the reader dropped what it was reading: the
## flow window (`test_flow_window_model`), the step list's rows and the value
## origin chain's hops (here). The values are JSON text because an integer
## literal past 2^31 does not compile on the JS backend.
##
## Pure decoders over JSON; no backend, so no mock.
##
## Run on BOTH backends:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_rr_ticks_past_2_31.nim
##   nim js -d:nodejs -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_rr_ticks_past_2_31.nim

import std/[json, unittest]

import json_ints
import viewmodels/[step_list_vm, origin_chain_types]

const BigTick = "9276738568"
const BigTickFloat = 9276738568.0

suite "a tick past 2^31 is read whole":

  test "jsonWholeInt":
    check float(jsonWholeInt(parseJson(BigTick))) == BigTickFloat
    check jsonWholeInt(nil, -1) == -1
    check jsonWholeInt(%"text", 7) == 7

  test "a step list row's tick":
    let body = parseJson("""{"results": [{"kind": 0, "delta": 1,
      "sourceLine": "x := 1;",
      "location": {"path": "/p.pas", "line": 3, "functionName": "main",
                   "rrTicks": """ & BigTick & """}}]}""")
    let rows = stepLinesOf(body)
    check rows.len == 1
    check float(rows[0].location.rrTicks) == BigTickFloat

  test "a value origin hop's tick and step id":
    let hop = parseOriginHop(parseJson("""{"kind": "Assignment",
      "targetExpr": "x", "sourceExpr": "y",
      "location": {"path": "/p.pas", "line": 3, "rrTicks": """ & BigTick & """},
      "stepId": """ & BigTick & """}"""))
    check $hop.location.rrTicks == BigTick
    check $hop.stepId == BigTick
