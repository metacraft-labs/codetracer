## test_json_from_js_growth.nim
##
## `jsonFromJs` SIZES EACH OBJECT'S TABLE FOR ITS KEYS, so filling it never
## grows it.
##
## Why: `newJObject` starts with room for two keys (eight slots), and the
## table grows, rehashing every key it already holds, once an object reaches
## five. A flow update is mostly objects of six to thirty keys (each value is
## one), so its conversion grew a table for nearly every object. In the Pascal
## sudoku scenario at codetracer `be80f5893` that was 0.31 s of `enlarge` in
## the flow load's 6.4 s main-thread task (codetracer-pm issue
## 2026-11-26-pascal-sudoku-flow-of-main-makes-the-renderer-unresponsive-on-both-renderers).
##
## What is counted: `jsonFromJsGrowths`, the times a table grew while
## `jsonFromJs` filled it. It exists only under `-d:ctJsonFromJsGrowth`, which
## this suite's `.nim.cfg` sets. It is a count, never a time. The body is a
## real flow update (`libs/ct-flow-wire`'s fixture), and the case checks that
## it holds objects big enough to have grown, so a pass is not one any body
## would give.
##
##   nim js -d:nodejs -d:ctJsonFromJsGrowth -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_json_from_js_growth.nim

import std/[json, jsffi, unittest]
import backend/real_backend

proc jsonParse(s: cstring): JsObject {.importjs: "JSON.parse(#)".}
proc jsonStringify(o: JsObject): cstring {.importjs: "JSON.stringify(#)".}
proc largestObject(o: JsObject): int {.importjs: """((root) => {
  let most = 0;
  const walk = (v) => {
    if (Array.isArray(v)) { v.forEach(walk); return; }
    if (v !== null && typeof v === 'object') {
      most = Math.max(most, Object.keys(v).length);
      Object.values(v).forEach(walk);
    }
  };
  walk(root);
  return most;
})(#)""".}

const flowUpdate = staticRead("../../../../../libs/ct-flow-wire/tests/fixtures/flow-update.full.json")

suite "jsonFromJs sizes an object's table for its keys":
  test "converting a flow update grows no table, and gives what the round trip gives":
    let body = jsonParse(cstring(flowUpdate))
    # Objects past the starting room (four keys): a table built at its
    # default size grows for every one of them.
    check largestObject(body) >= 18
    jsonFromJsGrowths = 0
    let node = jsonFromJs(body)
    checkpoint "tables grown: " & $jsonFromJsGrowths
    check jsonFromJsGrowths == 0
    check node == parseJson($jsonStringify(body))
