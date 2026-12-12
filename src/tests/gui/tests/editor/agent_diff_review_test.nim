import std/[json, unittest]
import ../../../../frontend/ui/agent_diff_review
import ../../../../frontend/viewmodel/viewmodels/flow_layout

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
