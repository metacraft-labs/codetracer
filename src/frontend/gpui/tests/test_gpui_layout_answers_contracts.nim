## test_gpui_layout_answers_contracts.nim — two promises of
## `view_vocabulary/gpui_layout_answers`, driven through its public procs:
##
##   * `gutterMarkName` reports a row's provenance only when it is not the
##     ordinary case: the recording's own copy adds nothing, a working-tree
##     read adds `unverified` and a path with no source of any kind adds
##     `absent`;
##   * `unknownQuestionKeys` reports exactly the question ids of an answer
##     set that name no `LayoutQuestion`, which are the ids
##     `answerSetFromJson` drops, so a question renamed on one side fails by
##     name instead of making the answer set quietly shorter.
##
## Pure functions over their own inputs: no window, no recording, no file.

import std/[json, unittest]
import ../../../common/assertion_tally

import ../../../common/view_vocabulary
import ../../view_vocabulary/gpui_layout_answers

var countedAssertions = 0
const ExpectedAssertions = 7

template ck(condition: untyped) =
  inc countedAssertions
  check condition

suite "a gutter row's name carries its provenance only when it is not the recording's own":

  test "the provenance is named for a working-tree read and for a path with no source":
    ck gutterMarkName($emTracepoint, "", $epVerified) == "tracepoint"
    ck gutterMarkName($emTracepoint, "", $epUnverified) ==
      "tracepoint+unverified"
    ck gutterMarkName("", "", $epAbsent) == "absent"
    ck gutterMarkName($emBreakpoint, $eptExecution, $epAbsent) ==
      "execution+breakpoint+absent"

suite "an answer set's unknown question ids are reported, not silently dropped":

  test "only the ids that name no layout question are reported":
    let doc = %*{"frontEnd": "electron", "scenario": "calc", "answers": [
      {"question": $lqGutterMarks, "value": "3:breakpoint",
       "tier": $ctCaptured},
      {"question": "gutter-marks", "value": "3:breakpoint"},
      {"question": $lqEditorRowCount, "value": "12"}]}
    ck unknownQuestionKeys(doc) == @["gutter-marks"]
    ck answerSetFromJson(doc).answers.len == 2

  test "a set whose every id is a layout question reports nothing":
    var answers = newJArray()
    for q in LayoutQuestion:
      answers.add %*{"question": $q, "value": Unanswered}
    ck unknownQuestionKeys(%*{"answers": answers}).len == 0

whenEveryTestRan "the suite ran every assertion":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
