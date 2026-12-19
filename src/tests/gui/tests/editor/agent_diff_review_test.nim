import std/[json, sets, strutils, tables, unittest]
import ../../../../common/types
import ../../../../frontend/ui/agent_diff_review
import ../../../../frontend/ui/flow_condition_highlight
import ../../../../frontend/ui/flow_line_styles
import ../../../../frontend/ui/flow_value_change_tracker
import ../../../../frontend/ui/review_flow_adapter
import ../../../../frontend/ui/review_flow_selection
import ../../../../frontend/viewmodel/viewmodels/diff_document
import ../../../../frontend/viewmodel/viewmodels/flow_layout
import ../../../../frontend/viewmodel/viewmodels/review_flow_overlay
import ../../../../frontend/viewmodel/viewmodels/vcs_vm

suite "agent diff -> DeepReview dataset builder":
  test "minimal LCS diff keeps unchanged lines as context instead of all-green dump":
    let original = """pub struct Note { pub amount: u64, pub is_active: bool }
global RELAY_FEE: u64 = 10;
pub fn check_solvency(vault_balance: Field, total_debit: u64, min_reserve: u64) -> bool {
    let vault_u64 = vault_balance as u64;
    (vault_u64 - total_debit) >= min_reserve
}
"""
    let modified = """pub struct Note { pub amount: u64, pub is_active: bool }
global RELAY_FEE: u64 = 10;
pub fn check_solvency(vault_balance: Field, total_debit: u64, min_reserve: u64) -> bool {
    vault_balance.assert_max_bit_size::<64>();
    let vault_u64 = vault_balance as u64;
    if vault_u64 >= total_debit {
        (vault_u64 - total_debit) >= min_reserve
    } else {
        false
    }
}
"""
    let diff = computeDiffHunks(original, modified, contextLines = 3)
    check diff.hunks.len == 1
    check diff.linesRemoved == 1
    check diff.linesAdded == 6
    var contextCount = 0
    var addedCount = 0
    var removedCount = 0
    for ln in diff.hunks[0].lines:
      case ln.kind
      of dekContext: inc contextCount
      of dekAdded: inc addedCount
      of dekRemoved: inc removedCount
    check contextCount >= 4
    check removedCount == 1
    check addedCount == 6
    # Unchanged line 1 must be context, NOT added
    check diff.hunks[0].lines[0].kind == dekContext
    check diff.hunks[0].lines[0].oldLine == 1
    check diff.hunks[0].lines[0].newLine == 1

  test "adapts active recorded FlowLayoutWindow into DeepReview functions, loops, steps, values, and coverage":
    var win = FlowLayoutWindow(
      path: "/tmp/proj/src/settlement.nr",
      functionName: "check_solvency",
      location: FlowWindowSpan(
        functionFirst: 3,
        functionLast: 11,
      ),
      relevantStepCount: @[4, 5, 6, 7],
      loops: @[
        FlowLayoutLoop(base: -1),
        FlowLayoutLoop(base: -1, first: 20, last: 28, registeredLine: 20, iteration: 4),
      ],
      steps: @[
        FlowLayoutStep(
          stepCount: 0,
          line: 5,
          loopIndex: 0,
          iteration: 0,
          rrTicks: 100,
          exprOrder: @["vault_u64", "total_debit"],
          afterValues: @[
            FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
            FlowValueText(expression: "total_debit", text: "1250", value: %1250),
          ],
        ),
        FlowLayoutStep(
          stepCount: 1,
          line: 6,
          loopIndex: 0,
          iteration: 0,
          rrTicks: 105,
          exprOrder: @["is_solvent"],
          beforeValues: @[
            FlowValueText(expression: "is_solvent", text: "true", value: %true),
          ],
          afterValues: @[
            FlowValueText(expression: "is_solvent", text: "false", value: %false),
          ],
        ),
      ],
    )
    let adapted = adaptFlowWindowToDeepReview(win)
    check adapted.functionKey == "check_solvency"
    check adapted.functions.len == 1
    check adapted.functions[0].startLine == 3
    check adapted.functions[0].endLine == 11
    check adapted.loops.len == 1
    check adapted.loops[0].loopId == 1
    check adapted.loops[0].totalIterations == 4
    check adapted.steps.len == 2
    check adapted.steps[0].values.len == 2
    check adapted.steps[0].values[0].name == "vault_u64"
    check adapted.steps[0].values[0].value == "1000"
    check adapted.steps[0].values[0].kind == "int"
    check adapted.steps[1].values[0].value == "true => false"
    check adapted.coverage.len == 9
    # Line 5 executed, line 9 (untaken branch) not executed
    var sawLine5Hit = false
    var sawLine9Miss = false
    for c in adapted.coverage:
      if c.line == 5 and c.executed: sawLine5Hit = true
      if c.line == 9 and not c.executed: sawLine9Miss = true
    check sawLine5Hit
    check sawLine9Miss

  test "alignAdaptedFlowToModified remaps pre-edit trace lines cleanly and keeps post-edit lines 1:1":
    let original = """pub struct Note { pub amount: u64, pub is_active: bool }
global RELAY_FEE: u64 = 10;
pub fn check_solvency(remaining_vault: Field, min_reserve: u64) -> bool {
    (remaining_vault as u64) >= min_reserve
}
pub fn settle_batch(vault_balance: Field) -> Field {
    let mut acc = vault_balance;
    for i in 0..4 {
        acc -= 10;
    }
    acc
}
"""
    let modified = """pub struct Note { pub amount: u64, pub is_active: bool }
global RELAY_FEE: u64 = 10;
pub fn check_solvency(
    vault_balance: Field,
    total_debit: u64,
    min_reserve: u64,
) -> bool {
    vault_balance.assert_max_bit_size::<64>();
    let vault_u64 = vault_balance as u64;
    if vault_u64 >= total_debit {
        (vault_u64 - total_debit) >= min_reserve
    } else {
        false
    }
}
pub fn settle_batch(vault_balance: Field) -> Field {
    let mut acc = vault_balance;
    for i in 0..4 {
        acc -= 10;
    }
    acc
}
"""
    # Pre-edit trace recorded when `settle_batch` started at line 6 and `for i in 0..4` at line 8.
    var preEditWin = FlowLayoutWindow(
      path: "src/settlement.nr",
      functionName: "settle_batch",
      location: FlowWindowSpan(functionFirst: 6, functionLast: 12),
      loops: @[
        FlowLayoutLoop(base: -1),
        FlowLayoutLoop(base: -1, first: 8, last: 10, registeredLine: 8, iteration: 4,
          iterationSteps: @[@[(8, 1)], @[(8, 2)], @[(8, 3)], @[(8, 4)], @[(8, 5)]]),
      ],
      steps: @[
        FlowLayoutStep(stepCount: 0, line: 7, loopIndex: 0, iteration: 0,
          afterValues: @[FlowValueText(expression: "acc", text: "1000", value: %1000)]),
        FlowLayoutStep(stepCount: 1, line: 9, loopIndex: 1, iteration: 0,
          afterValues: @[FlowValueText(expression: "acc", text: "990", value: %990)]),
        FlowLayoutStep(stepCount: 2, line: 9, loopIndex: 1, iteration: 1,
          afterValues: @[FlowValueText(expression: "acc", text: "980", value: %980)]),
        FlowLayoutStep(stepCount: 3, line: 9, loopIndex: 1, iteration: 2,
          afterValues: @[FlowValueText(expression: "acc", text: "970", value: %970)]),
        FlowLayoutStep(stepCount: 4, line: 9, loopIndex: 1, iteration: 3,
          afterValues: @[FlowValueText(expression: "acc", text: "960", value: %960)]),
      ],
    )
    let adaptedPre = adaptFlowWindowToDeepReview(preEditWin)
    # Distinct loop body iterations = 4 (not 5 from trailing exit check!)
    check adaptedPre.loops[0].totalIterations == 4
    let alignedPre = alignAdaptedFlowToModified(adaptedPre, original, modified)
    # settle_batch shifted +10 lines: 6..12 -> 16..22; loop 8..10 -> 18..20
    check alignedPre.functions.len == 1
    check alignedPre.functions[0].startLine == 16
    check alignedPre.functions[0].endLine == 22
    check alignedPre.loops.len == 1
    check alignedPre.loops[0].headerLine == 18
    check alignedPre.steps[0].line == 17
    check alignedPre.steps[1].line == 19

    # Post-edit trace recorded after re-record (already at lines 16..22) stays 1:1.
    var postEditWin = preEditWin
    postEditWin.location = FlowWindowSpan(functionFirst: 16, functionLast: 22)
    postEditWin.loops[1].first = 18
    postEditWin.loops[1].last = 20
    postEditWin.loops[1].registeredLine = 18
    postEditWin.steps[0].line = 17
    for idx in 1 ..< postEditWin.steps.len:
      postEditWin.steps[idx].line = 19
    let alignedPost = alignAdaptedFlowToModified(adaptFlowWindowToDeepReview(postEditWin), original, modified)
    check alignedPost.functions[0].startLine == 16
    check alignedPost.steps[0].line == 17
    check alignedPost.steps[1].line == 19

  test "multi-invocation extraction preserves all calls, orders chronologically, and deduplicates copies":
    let original = """pub struct Note { pub amount: u64, pub is_active: bool }
global RELAY_FEE: u64 = 10;
pub fn check_solvency(remaining_vault: Field, min_reserve: u64) -> bool {
    (remaining_vault as u64) >= min_reserve
}
"""
    let modified = """pub struct Note { pub amount: u64, pub is_active: bool }
global RELAY_FEE: u64 = 10;
pub fn check_solvency(
    vault_balance: Field,
    total_debit: u64,
    min_reserve: u64,
) -> bool {
    vault_balance.assert_max_bit_size::<64>();
    let vault_u64 = vault_balance as u64;
    if vault_u64 >= total_debit {
        (vault_u64 - total_debit) >= min_reserve
    } else {
        false
    }
}
"""
    # Invocation 2 supplied first to verify chronological sorting by entry rrTicks.
    let call2 = FlowLayoutWindow(
      path: "/tmp/zk-settle-v5/src/settlement.nr",
      functionName: "check_solvency",
      rrTicks: 112,
      location: FlowWindowSpan(functionFirst: 3, functionLast: 15),
      relevantStepCount: @[8, 9, 10, 13],
      steps: @[
        FlowLayoutStep(stepCount: 0, line: 8, rrTicks: 110,
          afterValues: @[FlowValueText(expression: "vault_balance", text: "1000", value: %1000)]),
        FlowLayoutStep(stepCount: 1, line: 9, rrTicks: 111,
          afterValues: @[FlowValueText(expression: "vault_u64", text: "1000", value: %1000)]),
        FlowLayoutStep(stepCount: 2, line: 10, rrTicks: 112,
          exprOrder: @["vault_u64", "total_debit"],
          afterValues: @[
            FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
            FlowValueText(expression: "total_debit", text: "1250", value: %1250),
          ]),
        FlowLayoutStep(stepCount: 3, line: 13, rrTicks: 113,
          afterReturn: FlowValueText(expression: "return", text: "false", value: %false)),
      ],
    )
    let call1 = FlowLayoutWindow(
      path: "/tmp/zk-settle-v5/src/settlement.nr",
      functionName: "check_solvency",
      rrTicks: 42,
      location: FlowWindowSpan(functionFirst: 3, functionLast: 15),
      relevantStepCount: @[8, 9, 10, 11],
      steps: @[
        FlowLayoutStep(stepCount: 0, line: 8, rrTicks: 40,
          afterValues: @[FlowValueText(expression: "vault_balance", text: "1000", value: %1000)]),
        FlowLayoutStep(stepCount: 1, line: 9, rrTicks: 41,
          afterValues: @[FlowValueText(expression: "vault_u64", text: "1000", value: %1000)]),
        FlowLayoutStep(stepCount: 2, line: 10, rrTicks: 42,
          exprOrder: @["vault_u64", "total_debit"],
          afterValues: @[
            FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
            FlowValueText(expression: "total_debit", text: "730", value: %730),
          ]),
        FlowLayoutStep(stepCount: 3, line: 11, rrTicks: 43,
          exprOrder: @["min_reserve"],
          afterValues: @[FlowValueText(expression: "min_reserve", text: "50", value: %50)],
          afterReturn: FlowValueText(expression: "return", text: "true", value: %true)),
      ],
    )
    # Duplicate copy of call1 stopped at a different tick inside the same invocation.
    var call1Dup = call1
    call1Dup.rrTicks = 43

    let coll = adaptFlowWindowsToDeepReview([call2, call1, call1Dup], original, modified)
    check coll.functions.len == 1
    check coll.functions[0].name == "check_solvency"
    check coll.functions[0].callCount == 2
    check coll.invocations.len == 2
    check coll.invocations[0].executionIndex == 0
    check coll.invocations[1].executionIndex == 1
    check coll.invocations[0].firstStepRRTicks == 40
    check coll.invocations[1].firstStepRRTicks == 110
    # Call 1 has total_debit=730 on line 10; Call 2 has total_debit=1250 on line 10.
    check coll.invocations[0].steps[2].values[1].value == "730"
    check coll.invocations[1].steps[2].values[1].value == "1250"

  test "switching Call 1 / 2 <-> Call 2 / 2 flips condition highlights, branch dimming, and flashes only changed value chips":
    clearReviewFlowSelections()
    let original = """pub struct Note { pub amount: u64, pub is_active: bool }
global RELAY_FEE: u64 = 10;
pub fn check_solvency(remaining_vault: Field, min_reserve: u64) -> bool {
    (remaining_vault as u64) >= min_reserve
}
"""
    let modified = """pub struct Note { pub amount: u64, pub is_active: bool }
global RELAY_FEE: u64 = 10;
pub fn check_solvency(
    vault_balance: Field,
    total_debit: u64,
    min_reserve: u64,
) -> bool {
    vault_balance.assert_max_bit_size::<64>();
    let vault_u64 = vault_balance as u64;
    if vault_u64 >= total_debit {
        (vault_u64 - total_debit) >= min_reserve
    } else {
        false
    }
}
"""
    let call1 = FlowLayoutWindow(
      path: "src/settlement.nr",
      functionName: "check_solvency",
      rrTicks: 40,
      location: FlowWindowSpan(functionFirst: 3, functionLast: 15),
      relevantStepCount: @[8, 9, 10, 11],
      steps: @[
        FlowLayoutStep(stepCount: 0, line: 9, rrTicks: 41,
          afterValues: @[FlowValueText(expression: "vault_u64", text: "1000", value: %1000)]),
        FlowLayoutStep(stepCount: 1, line: 10, rrTicks: 42,
          exprOrder: @["vault_u64", "total_debit"],
          afterValues: @[
            FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
            FlowValueText(expression: "total_debit", text: "730", value: %730),
          ]),
        FlowLayoutStep(stepCount: 2, line: 11, rrTicks: 43,
          exprOrder: @["min_reserve"],
          afterValues: @[FlowValueText(expression: "min_reserve", text: "50", value: %50)],
          afterReturn: FlowValueText(expression: "return", text: "true", value: %true)),
      ],
    )
    let call2 = FlowLayoutWindow(
      path: "src/settlement.nr",
      functionName: "check_solvency",
      rrTicks: 110,
      location: FlowWindowSpan(functionFirst: 3, functionLast: 15),
      relevantStepCount: @[8, 9, 10, 13],
      steps: @[
        FlowLayoutStep(stepCount: 0, line: 9, rrTicks: 111,
          afterValues: @[FlowValueText(expression: "vault_u64", text: "1000", value: %1000)]),
        FlowLayoutStep(stepCount: 1, line: 10, rrTicks: 112,
          exprOrder: @["vault_u64", "total_debit"],
          afterValues: @[
            FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
            FlowValueText(expression: "total_debit", text: "1250", value: %1250),
          ]),
        FlowLayoutStep(stepCount: 2, line: 13, rrTicks: 113,
          afterReturn: FlowValueText(expression: "return", text: "false", value: %false)),
      ],
    )

    let coll = adaptFlowWindowsToDeepReview([call1, call2], original, modified)
    let computed = computeDiffHunks(original, modified, contextLines = 3)
    var hunks: seq[VCSHunkRow] = @[]
    for h in computed.hunks:
      var rows: seq[VCSDiffLineRow] = @[]
      for ln in h.lines:
        rows.add(VCSDiffLineRow(
          lineType: $ln.kind, content: ln.content,
          oldLine: ln.oldLine, newLine: ln.newLine))
      hunks.add(VCSHunkRow(
        oldStart: h.oldStart, oldCount: h.oldCount,
        newStart: h.newStart, newCount: h.newCount, lines: rows))
    let row = VCSDiffFileRow(
      fileIndex: 0, status: "M", path: "src/settlement.nr",
      additions: computed.linesAdded, deletions: computed.linesRemoved,
      hunks: hunks, sourceLines: modified.splitLines())
    let doc = buildDiffPair(@[row]).modified

    var drFile = DeepReviewFileData(path: "src/settlement.nr", sourceContent: modified)
    for fn in coll.functions:
      drFile.functions.add(DeepReviewFunctionCoverage(
        name: fn.name, startLine: fn.startLine, endLine: fn.endLine,
        callCount: fn.callCount, executionCount: fn.executionCount))
    for inv in coll.invocations:
      var drSteps: seq[DeepReviewFlowStep] = @[]
      for st in inv.steps:
        var drVals: seq[DeepReviewVariableValue] = @[]
        for v in st.values:
          drVals.add(DeepReviewVariableValue(
            name: v.name, value: v.value, kind: v.kind, truncated: v.truncated))
        drSteps.add(DeepReviewFlowStep(
          line: st.line, stepCount: st.stepCount, rrTicks: st.rrTicks,
          loopId: st.loopId, iteration: st.iteration, values: drVals))
      drFile.flow.add(DeepReviewFunctionFlow(
        functionKey: inv.functionKey, executionIndex: inv.executionIndex, steps: drSteps))

    proc hasDec(decs: seq[ReviewFlowDecoration]; srcLine: int; cls: string): bool =
      for d in decs:
        if d.sourceLine == srcLine and d.inlineClassName == cls:
          return true
      false

    proc findCondDec(decs: seq[ReviewFlowDecoration]; srcLine: int; cls: string): ReviewFlowDecoration =
      for d in decs:
        if d.sourceLine == srcLine and d.inlineClassName == cls:
          return d
      ReviewFlowDecoration()

    # --- Call 1 / 2 ---
    let zones1 = reviewInvocationZonesOf(drFile, 0, doc)
    check zones1.len == 1
    check zones1[0].total == 2
    check invocationSelectorLabel(zones1[0]) == "check_solvency: call 1 / 2"
    check zones1[0].canStepForward()
    check not zones1[0].canStepBack()

    let plans1 = reviewDisplayedPlansOf(drFile, 0, doc)
    check plans1.len == 1
    let decs1 = planLiveDiffFlowDecorations(doc, 0, plans1[0], @[], coll.invocations[0].branches)
    # Line 10 (`if vault_u64 >= total_debit {`) highlights ONLY condition expression green.
    let cond10c1 = findCondDec(decs1, 10, FlowConditionTrueClass)
    check cond10c1.startColumn > 0
    check doc.lines[cond10c1.modelLine - 1].text[cond10c1.startColumn - 1 ..< cond10c1.endColumn - 1] ==
      "vault_u64 >= total_debit"
    # Line 11 (`(vault_u64 - total_debit) >= min_reserve`) highlights green.
    let cond11c1 = findCondDec(decs1, 11, FlowConditionTrueClass)
    check cond11c1.startColumn > 0
    check doc.lines[cond11c1.modelLine - 1].text[cond11c1.startColumn - 1 ..< cond11c1.endColumn - 1] ==
      "(vault_u64 - total_debit) >= min_reserve"
    # Line 12 (`} else {`) gets NO red/green highlight; Line 13 (`false`) dims via line-flow-skip.
    check not hasDec(decs1, 12, FlowConditionTrueClass)
    check not hasDec(decs1, 12, FlowConditionFalseClass)
    check hasDec(decs1, 13, FlowLineSkipClass)

    # First render establishes value baselines without flashing anything.
    var tracker = initFlowValueChangeTracker("rec-1")
    let anns1 = reviewValueAnnotationsOf(drFile, 0, doc, high(int16).int)
    let changed1 = collectLiveDiffChangedChips(tracker, "src/settlement.nr", anns1, nowMs = 100.0)
    check changed1.len == 0

    # --- Switch to Call 2 / 2 ---
    setReviewInvocationOrdinal("src/settlement.nr", "check_solvency", zones1[0].nextOrdinal(1))
    let zones2 = reviewInvocationZonesOf(drFile, 0, doc)
    check invocationSelectorLabel(zones2[0]) == "check_solvency: call 2 / 2"
    check zones2[0].canStepBack()
    check not zones2[0].canStepForward()

    let plans2 = reviewDisplayedPlansOf(drFile, 0, doc)
    check plans2.len == 1
    let decs2 = planLiveDiffFlowDecorations(doc, 0, plans2[0], @[], coll.invocations[1].branches)
    # Line 10 flips RED strictly over `vault_u64 >= total_debit`.
    let cond10c2 = findCondDec(decs2, 10, FlowConditionFalseClass)
    check cond10c2.startColumn > 0
    check doc.lines[cond10c2.modelLine - 1].text[cond10c2.startColumn - 1 ..< cond10c2.endColumn - 1] ==
      "vault_u64 >= total_debit"
    check not hasDec(decs2, 10, FlowConditionTrueClass)
    # Line 11 dims out completely with NO green/red condition highlight.
    check hasDec(decs2, 11, FlowLineSkipClass)
    check not hasDec(decs2, 11, FlowConditionTrueClass)
    check not hasDec(decs2, 11, FlowConditionFalseClass)
    # Line 13 (`false`) lights up (hit, not skipped).
    check hasDec(decs2, 13, FlowLineHitClass)
    check not hasDec(decs2, 13, FlowLineSkipClass)

    # Switching 1/2 -> 2/2 flashes ONLY changed `total_debit` while `vault_u64` stays calm!
    let anns2 = reviewValueAnnotationsOf(drFile, 0, doc, high(int16).int)
    let changed2 = collectLiveDiffChangedChips(tracker, "src/settlement.nr", anns2, nowMs = 1000.0)
    check (sourceLine: 10, name: "total_debit") in changed2
    check (sourceLine: 10, name: "vault_u64") notin changed2
    check (sourceLine: 9, name: "vault_u64") notin changed2
    clearReviewFlowSelections()

  test "taken else branch with constant return literal (no debug step on else body) is NOT dimmed":
    let srcLines = {
      3: "pub fn check_solvency(",
      8: "    vault_balance.assert_max_bit_size::<64>();",
      9: "    let vault_u64 = vault_balance as u64;",
      10: "    if vault_u64 >= total_debit {",
      11: "        (vault_u64 - total_debit) >= min_reserve",
      12: "    } else {",
      13: "        false",
      14: "    }",
      15: "}",
    }.toTable
    # Noir emits no step on bare literal `false` (line 13) when `if` is NotTaken.
    let execCall2 = toHashSet([8, 9, 10])
    let branches = inferBranchInfoFromSourceAndSteps(
      srcLines, 3, 15, execCall2,
      @[AdaptedBranchInfo(headerLine: 10, taken: false, hasExtent: true, firstLine: 11, lastLine: 11)])
    var ifTaken = true
    var elseTaken = false
    for b in branches:
      if b.headerLine == 10: ifTaken = b.taken
      if b.headerLine == 12: elseTaken = b.taken
    check not ifTaken
    check elseTaken
