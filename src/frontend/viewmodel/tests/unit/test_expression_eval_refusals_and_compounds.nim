## One expression's answer at the current stop: a refused request is never
## read as a value, and a compound value stays expandable in the scratchpad
## (`sdk/expression_eval`).
##
## `expressionAnswerOf` reads a `ct/load-locals` response as any transport
## delivers it, including the whole DAP envelope. An envelope with
## `success: false` is a refusal of the request. Whatever its body carries is
## not an answer, so the expression must be reported as not evaluated rather
## than shown with a value the replay did not stand behind. The kinds also tell
## apart "the request failed" and "the replay answered without values", and
## their reasons say which one happened, because that reason is what the
## scratchpad row shows.
##
## `scratchpadEntryOf` turns a value into the scratchpad's row. A struct or a
## sequence arrives with its members already decoded, and the row must say it
## has children, or the scratchpad shows a leaf that cannot be opened.
##
## Each case guards a behaviour that a mutation of the module once got past.
## No backend: both procs are pure over the response, which uses the wire
## shapes the replay's watch evaluator writes (a value marked `isWatch`).

import std/[json, unittest]

import ../../sdk/expression_eval
import ../../store/types

proc localsAnswer(rows: JsonNode): JsonNode =
  ## A successful `ct/load-locals` body carrying `rows`.
  %*{"locals": rows}

suite "a refused request is a failure, whatever its body carries":
  test "a refusal whose body holds the expression's row is not its value":
    # The envelope says the request failed. A row in its body, even one marked
    # as this expression's watch answer, is not something the replay answered.
    let refused = %*{"type": "response", "command": "ct/load-locals",
      "success": false, "body": localsAnswer(%*[{"expression": "p.x",
        "value": {"kind": 7, "i": "43", "isWatch": true}}])}
    let a = expressionAnswerOf("p.x", refused)
    check a.kind == eaFailed
    check a.reason == "the replay could not evaluate it"
    let e = scratchpadEntryOf(a)
    check e.isError
    check e.valueText == "the replay could not evaluate it"

  test "a missing answer says the request failed, not that the replay answered":
    # A body-only transport reports a failed or timed-out request as `null`.
    # Nothing was answered, so the reason must not say the replay answered.
    let failed = expressionAnswerOf("x", newJNull())
    check failed.kind == eaFailed
    check failed.reason == "the replay could not evaluate it"
    # The control: an answer that arrived but carried no locals list is the
    # other failure, and it says so.
    let empty = expressionAnswerOf("x", %*{"success": true, "body": {}})
    check empty.kind == eaFailed
    check empty.reason == "the replay answered without values"

suite "a compound value enters the scratchpad expandable":
  test "a struct's row says it has children and carries its members":
    let a = expressionAnswerOf("p", localsAnswer(%*[{"expression": "p",
      "value": {"kind": 6, "typ": {"langType": "Point", "labels": ["x", "y"]},
                "elements": [{"kind": 7, "i": "1"}, {"kind": 7, "i": "2"}],
                "isWatch": true}}]))
    check a.kind == eaValue
    let e = scratchpadEntryOf(a)
    check not e.isError
    check e.typeName == "Point"
    # The flag is what makes the row expandable; the members alone are not.
    check e.hasChildren
    check e.children.len == 2
    check e.children.len == 2 and e.children[0].name == "x" and
      e.children[1].name == "y"

  test "a scalar's row stays a leaf":
    # The control: a value with no members must not claim children.
    let a = expressionAnswerOf("n", localsAnswer(%*[{"expression": "n",
      "value": {"kind": 7, "i": "5", "isWatch": true}}]))
    check a.kind == eaValue
    let e = scratchpadEntryOf(a)
    check not e.hasChildren
    check e.children.len == 0
