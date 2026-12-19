## Pure data fixtures for the Noir design-iteration stories:
##   1. Per-condition `if`-expression Flow visualizations (`settlement.nr` and
##      `guards.nr`, exercising single/compound/short-circuit/`else if`/Noir `&`
##      and standalone boolean expressions through `flow_condition_highlight` and
##      `agent_diff_review.planLiveDiffFlowDecorations`).
##   2. Multi-invocation Noir `LiveDiff` (`src/settlement.nr`, `check_solvency`
##      Call 1 / 2 passing guard vs Call 2 / 2 failing guard) built through the
##      real `computeDiffHunks` and `adaptFlowWindowsToDeepReview` pipeline.
##   3. Agent Activity cards (collapsed, expanded, and narrow container-query
##      badge collapse) using real `AgentActivityMessageEntry` and
##      `AgentToolCallDetail` shapes over the same Noir settlement investigation.
##
## Plain Nim with no DOM/JS imports so it compiles on both C (for unit tests)
## and JS (for StoryBook and the IsoNim Editor).

import std/[json, strutils, tables]

from ../../common/types as ct import nil
import ../ui/agent_diff_review
import ../viewmodel/store/types
import ../viewmodel/viewmodels/[agent_activity_vm, diff_document, flow_layout, vcs_vm]

const
  NoirSettlementPath* = "src/settlement.nr"
  NoirGuardsPath* = "src/guards.nr"

  NoirSettlementOriginal* = """pub struct Note {
    pub amount: u64,
    pub is_active: bool,
}

global RELAY_FEE: u64 = 10;

pub fn check_solvency(remaining_vault: Field, min_reserve: u64) -> bool {
    (remaining_vault as u64) >= min_reserve
}

pub fn settle_batch(vault_balance: Field, notes: [Note; 4], min_reserve: u64) -> bool {
    let mut total_debit: u64 = 0;
    for i in 0..4 {
        let note = notes[i];
        let debit = note.amount + RELAY_FEE;
        if note.is_active & (debit <= 250) {
            total_debit += debit;
        }
    }
    check_solvency(vault_balance, total_debit, min_reserve)
}
"""

  NoirSettlementModified* = """pub struct Note {
    pub amount: u64,
    pub is_active: bool,
}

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

pub fn settle_batch(vault_balance: Field, notes: [Note; 4], min_reserve: u64) -> bool {
    let mut total_debit: u64 = 0;
    for i in 0..4 {
        let note = notes[i];
        let debit = note.amount + RELAY_FEE;
        if note.is_active & (debit <= 250) {
            total_debit += debit;
        }
    }
    check_solvency(vault_balance, total_debit, min_reserve)
}
"""

  NoirVideoSettlementOriginal* = """pub struct Note { pub amount: u64, pub is_active: bool }
global RELAY_FEE: u64 = 10;
pub fn check_solvency(remaining_vault: Field, min_reserve: u64) -> bool {
    (remaining_vault as u64) >= min_reserve
}
pub fn settle_batch(
    vault_balance: Field,
    notes: [Note; 4],
    min_reserve: u64,
) -> (Field, bool) {
    let mut remaining_vault = vault_balance;
    let mut total_debit: u64 = 0;
    let mut final_balance = vault_balance;
    let mut settled = false;
    for i in 0..4 {
        let note = notes[i];
        let mut debit: u64 = 0;
        if note.is_active {
            debit = note.amount;
        }
        debit += RELAY_FEE;
        remaining_vault -= debit as Field;
        total_debit += debit;
    }
    let is_solvent =
        check_solvency(remaining_vault, min_reserve);
    if is_solvent {
        final_balance = remaining_vault;
        settled = true;
    } else {
        final_balance = vault_balance;
        settled = false;
    }
    (final_balance, settled)
}
"""

  NoirVideoSettlementModified* = """pub struct Note { pub amount: u64, pub is_active: bool }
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
pub fn settle_batch(
    vault_balance: Field,
    notes: [Note; 4],
    min_reserve: u64,
) -> (Field, bool) {
    let mut remaining_vault = vault_balance;
    let mut total_debit: u64 = 0;
    let mut final_balance = vault_balance;
    let mut settled = false;
    for i in 0..4 {
        let note = notes[i];
        let mut debit: u64 = 0;
        if note.is_active {
            debit = note.amount;
        }
        debit += RELAY_FEE;
        remaining_vault -= debit as Field;
        total_debit += debit;
    }
    let is_solvent =
        check_solvency(vault_balance, total_debit, min_reserve);
    if is_solvent {
        final_balance = remaining_vault;
        settled = true;
    } else {
        final_balance = vault_balance;
        settled = false;
    }
    (final_balance, settled)
}
"""

  NoirFlowIfSettlementSource* = """pub struct Note { pub amount: u64, pub is_active: bool }
global RELAY_FEE: u64 = 10;
pub fn check_solvency(vault_balance: Field,
    total_debit: u64, min_reserve: u64) -> bool {
    vault_balance.assert_max_bit_size::<64>();
    let vault_u64 = vault_balance as u64;
    if vault_u64 >= total_debit {
        (vault_u64 - total_debit) >= min_reserve
    } else {
        false
    }
}
pub fn classify_note(note: Note, debit: u64,
    fee_override: u64, max_fee: u64) -> u64 {
    let mut applied: u64 = 0;
    if fee_override > max_fee {
        applied = max_fee;
    } else if note.is_active & (debit <= 250) {
        applied = debit;
    } else {
        applied = 0;
    }
    applied
}
pub fn settle_batch(vault_balance: Field,
    notes: [Note; 4], min_reserve: u64) -> bool {
    let mut total_debit: u64 = 0;
    for i in 0..4 {
        let note = notes[i];
        let debit = note.amount + RELAY_FEE;
        if note.is_active & (debit <= 250) {
            total_debit += debit;
        }
    }
    check_solvency(vault_balance, total_debit, min_reserve)
}
"""

  NoirFlowIfCompoundSource* = """fn evaluate_guards(
    vault_u64: u64, total_debit: u64, min_reserve: u64,
    note: Note, debit: u64, mut tier: u64,
    has_balance: bool, within_limit: bool,
    is_verified: bool, is_admin: bool, is_paused: bool,
) -> bool {
    if vault_u64 >= total_debit {
        tier += 1;
    } else {
        tier = 0;
    }
    if has_balance && within_limit {
        tier += 10;
    } else if note.is_active & (debit <= 250) {
        tier += 5;
    } else {
        tier += 2;
    }
    if is_verified && debit <= vault_u64 {
        tier += 20;
    }
    if is_admin || is_verified {
        tier += 1;
    }
    if is_paused || vault_u64 >= min_reserve {
        tier += 1;
    }
    (vault_u64 - total_debit) >= min_reserve
}
"""

type
  NoirLiveDiffDataset* = object
    file*: ct.DeepReviewFileData
    row*: VCSDiffFileRow
    branchesByKey*: Table[string, seq[AdaptedBranchInfo]]

  NoirFlowScene* = object
    path*: string
    title*: string
    source*: string
    file*: ct.DeepReviewFileData
    doc*: DiffDocument
    branchesByKey*: Table[string, seq[AdaptedBranchInfo]]
    stopLine*: int

proc lineNumberContaining(source, needle: string; fromLine = 1): int =
  let lines = source.splitLines()
  for i in max(0, fromLine - 1) ..< lines.len:
    if lines[i].contains(needle):
      return i + 1
  raiseAssert "source has no line containing: " & needle

proc lineNumberExact(source, expected: string; fromLine = 1): int =
  let lines = source.splitLines()
  for i in max(0, fromLine - 1) ..< lines.len:
    if lines[i] == expected:
      return i + 1
  raiseAssert "source has no exact line: " & expected

proc buildCheckSolvencyCallWindows(source: string): seq[FlowLayoutWindow] =
  let fnStart = lineNumberContaining(source, "pub fn check_solvency(")
  let assertLn = lineNumberContaining(source, "vault_balance.assert_max_bit_size")
  let castLn = lineNumberContaining(source, "let vault_u64 = vault_balance as u64;")
  let ifLn = lineNumberContaining(source, "if vault_u64 >= total_debit {")
  let thenLn = lineNumberContaining(source, "(vault_u64 - total_debit) >= min_reserve")
  let elseBodyLn = lineNumberContaining(source, "        false")
  let fnEnd = elseBodyLn + 2

  let call1 = FlowLayoutWindow(
    path: NoirSettlementPath,
    functionName: "check_solvency",
    rrTicks: 40,
    location: FlowWindowSpan(functionFirst: fnStart, functionLast: fnEnd),
    relevantStepCount: @[assertLn, castLn, ifLn, thenLn],
    steps: @[
      FlowLayoutStep(stepCount: 0, line: assertLn, rrTicks: 40,
        exprOrder: @["vault_balance"],
        afterValues: @[FlowValueText(expression: "vault_balance", text: "1000", value: %1000)]),
      FlowLayoutStep(stepCount: 1, line: castLn, rrTicks: 41,
        exprOrder: @["vault_u64"],
        afterValues: @[FlowValueText(expression: "vault_u64", text: "1000", value: %1000)]),
      FlowLayoutStep(stepCount: 2, line: ifLn, rrTicks: 42,
        exprOrder: @["vault_u64", "total_debit"],
        afterValues: @[
          FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
          FlowValueText(expression: "total_debit", text: "730", value: %730),
        ]),
      FlowLayoutStep(stepCount: 3, line: thenLn, rrTicks: 43,
        exprOrder: @["min_reserve"],
        afterValues: @[FlowValueText(expression: "min_reserve", text: "50", value: %50)],
        afterReturn: FlowValueText(expression: "return", text: "true", value: %true)),
    ],
  )

  let call2 = FlowLayoutWindow(
    path: NoirSettlementPath,
    functionName: "check_solvency",
    rrTicks: 110,
    location: FlowWindowSpan(functionFirst: fnStart, functionLast: fnEnd),
    relevantStepCount: @[assertLn, castLn, ifLn, elseBodyLn],
    steps: @[
      FlowLayoutStep(stepCount: 0, line: assertLn, rrTicks: 110,
        exprOrder: @["vault_balance"],
        afterValues: @[FlowValueText(expression: "vault_balance", text: "1000", value: %1000)]),
      FlowLayoutStep(stepCount: 1, line: castLn, rrTicks: 111,
        exprOrder: @["vault_u64"],
        afterValues: @[FlowValueText(expression: "vault_u64", text: "1000", value: %1000)]),
      FlowLayoutStep(stepCount: 2, line: ifLn, rrTicks: 112,
        exprOrder: @["vault_u64", "total_debit"],
        afterValues: @[
          FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
          FlowValueText(expression: "total_debit", text: "1250", value: %1250),
        ]),
      FlowLayoutStep(stepCount: 3, line: elseBodyLn, rrTicks: 113,
        afterReturn: FlowValueText(expression: "return", text: "false", value: %false)),
    ],
  )

  @[call1, call2]

proc buildSettleBatchWindow(source: string): FlowLayoutWindow =
  let fnStart = lineNumberContaining(source, "pub fn settle_batch(")
  let initLn = lineNumberContaining(source, "let mut total_debit: u64 = 0;", fnStart)
  let forLn = lineNumberContaining(source, "for i in 0..4 {", fnStart)
  let noteLn = lineNumberContaining(source, "let note = notes[i];", fnStart)
  let debitLn = lineNumberContaining(source, "let debit = note.amount + RELAY_FEE;", fnStart)
  let guardLn = lineNumberContaining(source, "if note.is_active & (debit <= 250) {", fnStart)
  let addLn = lineNumberContaining(source, "total_debit += debit;", fnStart)
  let callLn = lineNumberContaining(source, "check_solvency(vault_balance, total_debit, min_reserve)", fnStart)
  let fnEnd = callLn + 1

  type NotePass = tuple[i: int, amount: int, active: bool, debit: int, beforeTotal: int, afterTotal: int]
  let passes: seq[NotePass] = @[
    (0, 180, true,  190, 0,   190),  # active=true,  debit<=250 -> taken (green & green)
    (1, 260, true,  270, 190, 190),  # active=true,  debit>250  -> mixed (green & red)
    (2, 120, false, 130, 190, 190),  # active=false, debit<=250 -> short-circuit (red & skipped)
    (3, 220, true,  230, 190, 420),  # active=true,  debit<=250 -> taken (green & green)
  ]

  var steps: seq[FlowLayoutStep] = @[
    FlowLayoutStep(stepCount: 0, line: initLn, loopIndex: 0, iteration: 0, rrTicks: 20,
      exprOrder: @["total_debit"],
      afterValues: @[FlowValueText(expression: "total_debit", text: "0", value: %0)]),
  ]
  var stepIdx = 1
  var ticks = 21
  for p in passes:
    let noteStr = "{ amt: " & $p.amount & ", active: " & $p.active & " }"
    steps.add FlowLayoutStep(stepCount: stepIdx, line: forLn, loopIndex: 1, iteration: p.i, rrTicks: ticks,
      exprOrder: @["i"],
      afterValues: @[FlowValueText(expression: "i", text: $p.i, value: %p.i)])
    inc stepIdx; inc ticks
    steps.add FlowLayoutStep(stepCount: stepIdx, line: noteLn, loopIndex: 1, iteration: p.i, rrTicks: ticks,
      exprOrder: @["note"],
      afterValues: @[FlowValueText(expression: "note", text: noteStr, value: %noteStr)])
    inc stepIdx; inc ticks
    steps.add FlowLayoutStep(stepCount: stepIdx, line: debitLn, loopIndex: 1, iteration: p.i, rrTicks: ticks,
      exprOrder: @["debit"],
      afterValues: @[FlowValueText(expression: "debit", text: $p.debit, value: %p.debit)])
    inc stepIdx; inc ticks
    steps.add FlowLayoutStep(stepCount: stepIdx, line: guardLn, loopIndex: 1, iteration: p.i, rrTicks: ticks,
      exprOrder: @["note.is_active", "debit"],
      afterValues: @[
        FlowValueText(expression: "note.is_active", text: $p.active, value: %p.active),
        FlowValueText(expression: "debit", text: $p.debit, value: %p.debit),
      ])
    inc stepIdx; inc ticks
    if p.active and p.debit <= 250:
      steps.add FlowLayoutStep(stepCount: stepIdx, line: addLn, loopIndex: 1, iteration: p.i, rrTicks: ticks,
        exprOrder: @["total_debit"],
        beforeValues: @[FlowValueText(expression: "total_debit", text: $p.beforeTotal, value: %p.beforeTotal)],
        afterValues: @[FlowValueText(expression: "total_debit", text: $p.afterTotal, value: %p.afterTotal)])
      inc stepIdx; inc ticks

  steps.add FlowLayoutStep(stepCount: stepIdx, line: callLn, loopIndex: 0, iteration: 0, rrTicks: ticks,
    exprOrder: @["total_debit", "min_reserve"],
    afterValues: @[
      FlowValueText(expression: "total_debit", text: "420", value: %420),
      FlowValueText(expression: "min_reserve", text: "50", value: %50),
    ],
    afterReturn: FlowValueText(expression: "return", text: "true", value: %true))

  FlowLayoutWindow(
    path: NoirSettlementPath,
    functionName: "settle_batch",
    rrTicks: 20,
    location: FlowWindowSpan(functionFirst: fnStart, functionLast: fnEnd),
    relevantStepCount: @[initLn, forLn, noteLn, debitLn, guardLn, addLn, callLn],
    loops: @[
      FlowLayoutLoop(base: -1),
      FlowLayoutLoop(base: -1, first: forLn, last: addLn + 1, registeredLine: forLn, iteration: 4),
    ],
    steps: steps,
  )

proc buildClassifyNoteWindow(source: string): FlowLayoutWindow =
  let fnStart = lineNumberContaining(source, "pub fn classify_note(")
  let initLn = lineNumberContaining(source, "let mut applied: u64 = 0;", fnStart)
  let ifLn = lineNumberContaining(source, "if fee_override > max_fee {", fnStart)
  let elseIfLn = lineNumberContaining(source, "} else if note.is_active & (debit <= 250) {", fnStart)
  let elseBodyLn = lineNumberContaining(source, "applied = 0;", fnStart)
  let retLn = lineNumberExact(source, "    applied", fnStart)
  let fnEnd = retLn + 1

  FlowLayoutWindow(
    path: NoirSettlementPath,
    functionName: "classify_note",
    rrTicks: 70,
    location: FlowWindowSpan(functionFirst: fnStart, functionLast: fnEnd),
    relevantStepCount: @[initLn, ifLn, elseIfLn, elseBodyLn, retLn],
    steps: @[
      FlowLayoutStep(stepCount: 0, line: initLn, rrTicks: 70,
        exprOrder: @["applied"],
        afterValues: @[FlowValueText(expression: "applied", text: "0", value: %0)]),
      FlowLayoutStep(stepCount: 1, line: ifLn, rrTicks: 71,
        exprOrder: @["fee_override", "max_fee"],
        afterValues: @[
          FlowValueText(expression: "fee_override", text: "10", value: %10),
          FlowValueText(expression: "max_fee", text: "25", value: %25),
        ]),
      FlowLayoutStep(stepCount: 2, line: elseIfLn, rrTicks: 72,
        exprOrder: @["note.is_active", "debit"],
        afterValues: @[
          FlowValueText(expression: "note.is_active", text: "true", value: %true),
          FlowValueText(expression: "debit", text: "270", value: %270),
        ]),
      FlowLayoutStep(stepCount: 3, line: elseBodyLn, rrTicks: 73,
        exprOrder: @["applied"],
        afterValues: @[FlowValueText(expression: "applied", text: "0", value: %0)]),
      FlowLayoutStep(stepCount: 4, line: retLn, rrTicks: 74,
        afterReturn: FlowValueText(expression: "return", text: "0", value: %0)),
    ],
  )

proc buildGuardsWindow(source: string): FlowLayoutWindow =
  let fnStart = lineNumberContaining(source, "fn evaluate_guards(")
  let singleIfLn = lineNumberContaining(source, "if vault_u64 >= total_debit {", fnStart)
  let singleThenLn = lineNumberContaining(source, "tier += 1;", fnStart)
  let andMixLn = lineNumberContaining(source, "if has_balance && within_limit {", fnStart)
  let elseIfLn = lineNumberContaining(source, "} else if note.is_active & (debit <= 250) {", fnStart)
  let elseMixBodyLn = lineNumberContaining(source, "tier += 2;", fnStart)
  let andShortLn = lineNumberContaining(source, "if is_verified && debit <= vault_u64 {", fnStart)
  let orShortLn = lineNumberContaining(source, "if is_admin || is_verified {", fnStart)
  let orShortBodyLn = orShortLn + 1
  let orMixLn = lineNumberContaining(source, "if is_paused || vault_u64 >= min_reserve {", fnStart)
  let orMixBodyLn = orMixLn + 1
  let retLn = lineNumberContaining(source, "(vault_u64 - total_debit) >= min_reserve", fnStart)
  let fnEnd = retLn + 1

  FlowLayoutWindow(
    path: NoirGuardsPath,
    functionName: "evaluate_guards",
    rrTicks: 10,
    location: FlowWindowSpan(functionFirst: fnStart, functionLast: fnEnd),
    relevantStepCount: @[
      singleIfLn, singleThenLn,
      andMixLn, elseIfLn, elseMixBodyLn, andShortLn,
      orShortLn, orShortBodyLn, orMixLn, orMixBodyLn, retLn],
    steps: @[
      FlowLayoutStep(stepCount: 0, line: singleIfLn, rrTicks: 13,
        exprOrder: @["vault_u64", "total_debit"],
        afterValues: @[
          FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
          FlowValueText(expression: "total_debit", text: "730", value: %730),
        ]),
      FlowLayoutStep(stepCount: 1, line: singleThenLn, rrTicks: 14,
        exprOrder: @["tier"],
        beforeValues: @[FlowValueText(expression: "tier", text: "0", value: %0)],
        afterValues: @[FlowValueText(expression: "tier", text: "1", value: %1)]),
      FlowLayoutStep(stepCount: 2, line: andMixLn, rrTicks: 15,
        exprOrder: @["has_balance", "within_limit"],
        afterValues: @[
          FlowValueText(expression: "has_balance", text: "true", value: %true),
          FlowValueText(expression: "within_limit", text: "false", value: %false),
        ]),
      FlowLayoutStep(stepCount: 3, line: elseIfLn, rrTicks: 16,
        exprOrder: @["note.is_active", "debit"],
        afterValues: @[
          FlowValueText(expression: "note.is_active", text: "true", value: %true),
          FlowValueText(expression: "debit", text: "270", value: %270),
        ]),
      FlowLayoutStep(stepCount: 4, line: elseMixBodyLn, rrTicks: 17,
        exprOrder: @["tier"],
        beforeValues: @[FlowValueText(expression: "tier", text: "1", value: %1)],
        afterValues: @[FlowValueText(expression: "tier", text: "3", value: %3)]),
      FlowLayoutStep(stepCount: 5, line: andShortLn, rrTicks: 18,
        exprOrder: @["is_verified"],
        afterValues: @[FlowValueText(expression: "is_verified", text: "false", value: %false)]),
      FlowLayoutStep(stepCount: 6, line: orShortLn, rrTicks: 19,
        exprOrder: @["is_admin"],
        afterValues: @[FlowValueText(expression: "is_admin", text: "true", value: %true)]),
      FlowLayoutStep(stepCount: 7, line: orShortBodyLn, rrTicks: 20,
        exprOrder: @["tier"],
        beforeValues: @[FlowValueText(expression: "tier", text: "3", value: %3)],
        afterValues: @[FlowValueText(expression: "tier", text: "4", value: %4)]),
      FlowLayoutStep(stepCount: 8, line: orMixLn, rrTicks: 21,
        exprOrder: @["is_paused", "min_reserve"],
        afterValues: @[
          FlowValueText(expression: "is_paused", text: "false", value: %false),
          FlowValueText(expression: "min_reserve", text: "50", value: %50),
        ]),
      FlowLayoutStep(stepCount: 9, line: orMixBodyLn, rrTicks: 22,
        exprOrder: @["tier"],
        beforeValues: @[FlowValueText(expression: "tier", text: "4", value: %4)],
        afterValues: @[FlowValueText(expression: "tier", text: "5", value: %5)]),
      FlowLayoutStep(stepCount: 10, line: retLn, rrTicks: 23,
        exprOrder: @["min_reserve"],
        afterValues: @[FlowValueText(expression: "min_reserve", text: "50", value: %50)],
        afterReturn: FlowValueText(expression: "return", text: "true", value: %true)),
    ],
  )

proc collectionToDeepReviewFile(
    path, source: string;
    coll: AdaptedFileFlowCollection;
    diff: ct.DeepReviewFileDiff = nil):
    tuple[file: ct.DeepReviewFileData, branchesByKey: Table[string, seq[AdaptedBranchInfo]]] =
  var drFile = ct.DeepReviewFileData(
    path: path,
    sourceContent: source,
    flags: ct.DeepReviewFileFlags(hasCoverage: true, hasFlow: true),
    diff: diff,
  )
  for fn in coll.functions:
    drFile.functions.add ct.DeepReviewFunctionCoverage(
      name: fn.name, startLine: fn.startLine, endLine: fn.endLine,
      callCount: fn.callCount, executionCount: fn.executionCount)
  for lp in coll.loops:
    drFile.loops.add ct.DeepReviewLoop(
      loopId: lp.loopId, headerLine: lp.headerLine,
      startLine: lp.startLine, endLine: lp.endLine,
      totalIterations: lp.totalIterations)
  var branchesByKey = initTable[string, seq[AdaptedBranchInfo]]()
  for inv in coll.invocations:
    var drSteps: seq[ct.DeepReviewFlowStep] = @[]
    for st in inv.steps:
      var drVals: seq[ct.DeepReviewVariableValue] = @[]
      for v in st.values:
        drVals.add ct.DeepReviewVariableValue(
          name: v.name, value: v.value, kind: v.kind, truncated: v.truncated)
      drSteps.add ct.DeepReviewFlowStep(
        line: st.line, stepCount: st.stepCount, rrTicks: st.rrTicks,
        loopId: st.loopId, iteration: st.iteration, values: drVals)
    drFile.flow.add ct.DeepReviewFunctionFlow(
      functionKey: inv.functionKey, executionIndex: inv.executionIndex, steps: drSteps)
    branchesByKey[path & ":" & inv.functionKey & ":" & $inv.executionIndex] = inv.branches
  (drFile, branchesByKey)

proc noirLiveDiffDataset*(): NoirLiveDiffDataset =
  ## Builds the Noir `src/settlement.nr` LiveDiff dataset through the real
  ## `computeDiffHunks` and `adaptFlowWindowsToDeepReview` pipeline:
  ##   * `check_solvency` has 2 real invocations (Call 1 / 2 passing guard
  ##     `total_debit=730` and Call 2 / 2 failing guard `total_debit=1250`).
  ##   * `settle_batch` has its 4-iteration loop.
  let computed = computeDiffHunks(NoirSettlementOriginal, NoirSettlementModified,
                                  contextLines = 3)
  var drHunks: seq[ct.DeepReviewHunk] = @[]
  var vcsHunks: seq[VCSHunkRow] = @[]
  for h in computed.hunks:
    var drLines: seq[ct.DeepReviewHunkLine] = @[]
    var vcsLines: seq[VCSDiffLineRow] = @[]
    for ln in h.lines:
      let prefix = case ln.kind
        of dekContext: " "
        of dekRemoved: "-"
        of dekAdded: "+"
      drLines.add ct.DeepReviewHunkLine(
        `type`: $ln.kind, content: prefix & ln.content,
        oldLine: ln.oldLine, newLine: ln.newLine)
      vcsLines.add VCSDiffLineRow(
        lineType: $ln.kind, content: ln.content,
        oldLine: ln.oldLine, newLine: ln.newLine)
    drHunks.add ct.DeepReviewHunk(
      oldStart: h.oldStart, oldCount: h.oldCount,
      newStart: h.newStart, newCount: h.newCount, lines: drLines)
    vcsHunks.add VCSHunkRow(
      oldStart: h.oldStart, oldCount: h.oldCount,
      newStart: h.newStart, newCount: h.newCount, lines: vcsLines)

  let windows = buildCheckSolvencyCallWindows(NoirSettlementModified) &
    @[buildSettleBatchWindow(NoirSettlementModified)]
  let coll = adaptFlowWindowsToDeepReview(
    windows, NoirSettlementOriginal, NoirSettlementModified)
  let drDiff = ct.DeepReviewFileDiff(
    status: "M", linesAdded: computed.linesAdded,
    linesRemoved: computed.linesRemoved, hunks: drHunks)
  let (drFile, branchesByKey) = collectionToDeepReviewFile(
    NoirSettlementPath, NoirSettlementModified, coll, drDiff)

  var sourceLines = NoirSettlementModified.splitLines()
  if sourceLines.len > 0 and sourceLines[^1].len == 0:
    sourceLines.setLen(sourceLines.len - 1)
  let row = VCSDiffFileRow(
    fileIndex: 0, status: "M", path: NoirSettlementPath,
    additions: computed.linesAdded, deletions: computed.linesRemoved,
    hunks: vcsHunks, sourceLines: sourceLines)

  NoirLiveDiffDataset(file: drFile, row: row, branchesByKey: branchesByKey)

proc buildVideoCheckSolvencyCallWindows(source: string): seq[FlowLayoutWindow] =
  ## Exact Noir v6 video `check_solvency` trace windows:
  ##   * Call 1 / 2 (`total_debit = 730`): all 7 lines annotated
  ##     (params lines 4, 5, 6 + body lines 8, 9, 10, 11 with 3-chip line 11
  ##     `<vault_u64> 1000 <total_debit> 730 <min_reserve> 50`).
  ##   * Call 2 / 2 (`total_debit = 1250`): 6 lines annotated (lines 4, 5, 6, 8,
  ##     9, 10), line 11 untaken (no band), line 13 `false` taken.
  let fnStart = lineNumberContaining(source, "pub fn check_solvency(")
  let vaultParamLn = lineNumberContaining(source, "vault_balance: Field,", fnStart)
  let debitParamLn = lineNumberContaining(source, "total_debit: u64,", fnStart)
  let reserveParamLn = lineNumberContaining(source, "min_reserve: u64,", fnStart)
  let assertLn = lineNumberContaining(source, "vault_balance.assert_max_bit_size", fnStart)
  let castLn = lineNumberContaining(source, "let vault_u64 = vault_balance as u64;", fnStart)
  let ifLn = lineNumberContaining(source, "if vault_u64 >= total_debit {", fnStart)
  let thenLn = lineNumberContaining(source, "(vault_u64 - total_debit) >= min_reserve", fnStart)
  let elseBodyLn = lineNumberContaining(source, "        false", fnStart)
  let fnEnd = elseBodyLn + 2

  let call1 = FlowLayoutWindow(
    path: NoirSettlementPath,
    functionName: "check_solvency",
    rrTicks: 40,
    location: FlowWindowSpan(functionFirst: fnStart, functionLast: fnEnd),
    relevantStepCount: @[vaultParamLn, debitParamLn, reserveParamLn,
                         assertLn, castLn, ifLn, thenLn],
    steps: @[
      FlowLayoutStep(stepCount: 0, line: vaultParamLn, rrTicks: 40,
        exprOrder: @["vault_balance"],
        afterValues: @[FlowValueText(expression: "vault_balance", text: "1000", value: %1000)]),
      FlowLayoutStep(stepCount: 1, line: debitParamLn, rrTicks: 41,
        exprOrder: @["total_debit"],
        afterValues: @[FlowValueText(expression: "total_debit", text: "730", value: %730)]),
      FlowLayoutStep(stepCount: 2, line: reserveParamLn, rrTicks: 42,
        exprOrder: @["min_reserve"],
        afterValues: @[FlowValueText(expression: "min_reserve", text: "50", value: %50)]),
      FlowLayoutStep(stepCount: 3, line: assertLn, rrTicks: 43,
        exprOrder: @["vault_balance"],
        afterValues: @[FlowValueText(expression: "vault_balance", text: "1000", value: %1000)]),
      FlowLayoutStep(stepCount: 4, line: castLn, rrTicks: 44,
        exprOrder: @["vault_u64", "vault_balance"],
        afterValues: @[
          FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
          FlowValueText(expression: "vault_balance", text: "1000", value: %1000),
        ]),
      FlowLayoutStep(stepCount: 5, line: ifLn, rrTicks: 45,
        exprOrder: @["vault_u64", "total_debit"],
        afterValues: @[
          FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
          FlowValueText(expression: "total_debit", text: "730", value: %730),
        ]),
      FlowLayoutStep(stepCount: 6, line: thenLn, rrTicks: 46,
        exprOrder: @["vault_u64", "total_debit", "min_reserve"],
        afterValues: @[
          FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
          FlowValueText(expression: "total_debit", text: "730", value: %730),
          FlowValueText(expression: "min_reserve", text: "50", value: %50),
        ]),
    ],
  )

  let call2 = FlowLayoutWindow(
    path: NoirSettlementPath,
    functionName: "check_solvency",
    rrTicks: 110,
    location: FlowWindowSpan(functionFirst: fnStart, functionLast: fnEnd),
    relevantStepCount: @[vaultParamLn, debitParamLn, reserveParamLn,
                         assertLn, castLn, ifLn, elseBodyLn],
    steps: @[
      FlowLayoutStep(stepCount: 0, line: vaultParamLn, rrTicks: 110,
        exprOrder: @["vault_balance"],
        afterValues: @[FlowValueText(expression: "vault_balance", text: "1000", value: %1000)]),
      FlowLayoutStep(stepCount: 1, line: debitParamLn, rrTicks: 111,
        exprOrder: @["total_debit"],
        afterValues: @[FlowValueText(expression: "total_debit", text: "1250", value: %1250)]),
      FlowLayoutStep(stepCount: 2, line: reserveParamLn, rrTicks: 112,
        exprOrder: @["min_reserve"],
        afterValues: @[FlowValueText(expression: "min_reserve", text: "50", value: %50)]),
      FlowLayoutStep(stepCount: 3, line: assertLn, rrTicks: 113,
        exprOrder: @["vault_balance"],
        afterValues: @[FlowValueText(expression: "vault_balance", text: "1000", value: %1000)]),
      FlowLayoutStep(stepCount: 4, line: castLn, rrTicks: 114,
        exprOrder: @["vault_u64", "vault_balance"],
        afterValues: @[
          FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
          FlowValueText(expression: "vault_balance", text: "1000", value: %1000),
        ]),
      FlowLayoutStep(stepCount: 5, line: ifLn, rrTicks: 115,
        exprOrder: @["vault_u64", "total_debit"],
        afterValues: @[
          FlowValueText(expression: "vault_u64", text: "1000", value: %1000),
          FlowValueText(expression: "total_debit", text: "1250", value: %1250),
        ]),
      FlowLayoutStep(stepCount: 6, line: elseBodyLn, rrTicks: 116),
    ],
  )

  @[call1, call2]

proc buildVideoSettleBatchCallWindows(source: string): seq[FlowLayoutWindow] =
  ## Two `settle_batch` invocations matching `< settle_batch: call 1 / 2 >` in
  ## the Noir v6 video: line 17 (`vault_balance: Field,`) carries `<vault_balance> 1000`
  ## and hunk 2 line 36 (`check_solvency(...)`) carries the call arguments.
  let fnStart = lineNumberContaining(source, "pub fn settle_batch(")
  let vaultParamLn = lineNumberContaining(source, "vault_balance: Field,", fnStart)
  let callLn = lineNumberContaining(source, "check_solvency(vault_balance, total_debit, min_reserve);", fnStart)
  let ifSolventLn = lineNumberContaining(source, "if is_solvent {", fnStart)
  let settledTrueLn = lineNumberContaining(source, "settled = true;", fnStart)
  let settledFalseLn = lineNumberContaining(source, "settled = false;", fnStart)
  let fnEnd = settledFalseLn + 3

  let call1 = FlowLayoutWindow(
    path: NoirSettlementPath,
    functionName: "settle_batch",
    rrTicks: 20,
    location: FlowWindowSpan(functionFirst: fnStart, functionLast: fnEnd),
    relevantStepCount: @[vaultParamLn, callLn, ifSolventLn, settledTrueLn],
    steps: @[
      FlowLayoutStep(stepCount: 0, line: vaultParamLn, rrTicks: 20,
        exprOrder: @["vault_balance"],
        afterValues: @[FlowValueText(expression: "vault_balance", text: "1000", value: %1000)]),
      FlowLayoutStep(stepCount: 1, line: callLn, rrTicks: 39,
        exprOrder: @["vault_balance", "total_debit", "min_reserve"],
        afterValues: @[
          FlowValueText(expression: "vault_balance", text: "1000", value: %1000),
          FlowValueText(expression: "total_debit", text: "730", value: %730),
          FlowValueText(expression: "min_reserve", text: "50", value: %50),
        ]),
      FlowLayoutStep(stepCount: 2, line: ifSolventLn, rrTicks: 48,
        exprOrder: @["is_solvent"],
        afterValues: @[FlowValueText(expression: "is_solvent", text: "true", value: %true)]),
      FlowLayoutStep(stepCount: 3, line: settledTrueLn, rrTicks: 49,
        exprOrder: @["settled"],
        afterValues: @[FlowValueText(expression: "settled", text: "true", value: %true)]),
    ],
  )

  let call2 = FlowLayoutWindow(
    path: NoirSettlementPath,
    functionName: "settle_batch",
    rrTicks: 90,
    location: FlowWindowSpan(functionFirst: fnStart, functionLast: fnEnd),
    relevantStepCount: @[vaultParamLn, callLn, ifSolventLn, settledFalseLn],
    steps: @[
      FlowLayoutStep(stepCount: 0, line: vaultParamLn, rrTicks: 90,
        exprOrder: @["vault_balance"],
        afterValues: @[FlowValueText(expression: "vault_balance", text: "1000", value: %1000)]),
      FlowLayoutStep(stepCount: 1, line: callLn, rrTicks: 109,
        exprOrder: @["vault_balance", "total_debit", "min_reserve"],
        afterValues: @[
          FlowValueText(expression: "vault_balance", text: "1000", value: %1000),
          FlowValueText(expression: "total_debit", text: "1250", value: %1250),
          FlowValueText(expression: "min_reserve", text: "50", value: %50),
        ]),
      FlowLayoutStep(stepCount: 2, line: ifSolventLn, rrTicks: 118,
        exprOrder: @["is_solvent"],
        afterValues: @[FlowValueText(expression: "is_solvent", text: "false", value: %false)]),
      FlowLayoutStep(stepCount: 3, line: settledFalseLn, rrTicks: 119,
        exprOrder: @["settled"],
        afterValues: @[FlowValueText(expression: "settled", text: "false", value: %false)]),
    ],
  )

  @[call1, call2]

proc noirVideoLiveDiffDataset*(): NoirLiveDiffDataset =
  ## Exact Noir v6 video LiveDiff dataset (`M src/settlement.nr +13 -3`,
  ## `@@ -1,7 +1,17 @@`) with all 7 annotated lines in `check_solvency`
  ## (`4, 5, 6, 8, 9, 10, 11` on Call 1; `4, 5, 6, 8, 9, 10` on Call 2) and
  ## both `< check_solvency: call 1 / 2 >` and `< settle_batch: call 1 / 2 >`
  ## invocation selectors.
  let computed = computeDiffHunks(NoirVideoSettlementOriginal,
                                  NoirVideoSettlementModified,
                                  contextLines = 3)
  var drHunks: seq[ct.DeepReviewHunk] = @[]
  var vcsHunks: seq[VCSHunkRow] = @[]
  for h in computed.hunks:
    var drLines: seq[ct.DeepReviewHunkLine] = @[]
    var vcsLines: seq[VCSDiffLineRow] = @[]
    for ln in h.lines:
      let prefix = case ln.kind
        of dekContext: " "
        of dekRemoved: "-"
        of dekAdded: "+"
      drLines.add ct.DeepReviewHunkLine(
        `type`: $ln.kind, content: prefix & ln.content,
        oldLine: ln.oldLine, newLine: ln.newLine)
      vcsLines.add VCSDiffLineRow(
        lineType: $ln.kind, content: ln.content,
        oldLine: ln.oldLine, newLine: ln.newLine)
    drHunks.add ct.DeepReviewHunk(
      oldStart: h.oldStart, oldCount: h.oldCount,
      newStart: h.newStart, newCount: h.newCount, lines: drLines)
    vcsHunks.add VCSHunkRow(
      oldStart: h.oldStart, oldCount: h.oldCount,
      newStart: h.newStart, newCount: h.newCount, lines: vcsLines)

  let windows = buildVideoCheckSolvencyCallWindows(NoirVideoSettlementModified) &
    buildVideoSettleBatchCallWindows(NoirVideoSettlementModified)
  let coll = adaptFlowWindowsToDeepReview(
    windows, NoirVideoSettlementOriginal, NoirVideoSettlementModified)
  let drDiff = ct.DeepReviewFileDiff(
    status: "M", linesAdded: computed.linesAdded,
    linesRemoved: computed.linesRemoved, hunks: drHunks)
  let (drFile, branchesByKey) = collectionToDeepReviewFile(
    NoirSettlementPath, NoirVideoSettlementModified, coll, drDiff)

  var sourceLines = NoirVideoSettlementModified.splitLines()
  if sourceLines.len > 0 and sourceLines[^1].len == 0:
    sourceLines.setLen(sourceLines.len - 1)
  let row = VCSDiffFileRow(
    fileIndex: 0, status: "M", path: NoirSettlementPath,
    additions: computed.linesAdded, deletions: computed.linesRemoved,
    hunks: vcsHunks, sourceLines: sourceLines)

  NoirLiveDiffDataset(file: drFile, row: row, branchesByKey: branchesByKey)

proc plainFileDiffDocument(path, source: string): DiffDocument =
  var lines = source.splitLines()
  if lines.len > 0 and lines[^1].len == 0:
    lines.setLen(lines.len - 1)
  result = DiffDocument(lines: @[])
  for i, text in lines:
    result.lines.add DiffDocumentLine(
      kind: dlkContext, text: text, oldNumber: i + 1, newNumber: i + 1,
      fileIndex: 0, hunkIndex: -1)

proc noirFlowIfScene*(fixture: string): NoirFlowScene =
  ## Builds a Flow editor scene with per-condition inline highlights and inline
  ## Flow value chips for `settlement` or `compound`.
  if fixture == "compound":
    let windows = @[buildGuardsWindow(NoirFlowIfCompoundSource)]
    let coll = adaptFlowWindowsToDeepReview(
      windows, NoirFlowIfCompoundSource, NoirFlowIfCompoundSource)
    let (drFile, branchesByKey) = collectionToDeepReviewFile(
      NoirGuardsPath, NoirFlowIfCompoundSource, coll)
    return NoirFlowScene(
      path: NoirGuardsPath,
      title: "src/guards.nr",
      source: NoirFlowIfCompoundSource,
      file: drFile,
      doc: plainFileDiffDocument(NoirGuardsPath, NoirFlowIfCompoundSource),
      branchesByKey: branchesByKey,
      stopLine: lineNumberContaining(NoirFlowIfCompoundSource, "if has_balance && within_limit {"),
    )

  let windows = buildCheckSolvencyCallWindows(NoirFlowIfSettlementSource) &
    @[buildClassifyNoteWindow(NoirFlowIfSettlementSource),
      buildSettleBatchWindow(NoirFlowIfSettlementSource)]
  let coll = adaptFlowWindowsToDeepReview(
    windows, NoirFlowIfSettlementSource, NoirFlowIfSettlementSource)
  let (drFile, branchesByKey) = collectionToDeepReviewFile(
    NoirSettlementPath, NoirFlowIfSettlementSource, coll)
  NoirFlowScene(
    path: NoirSettlementPath,
    title: "src/settlement.nr",
    source: NoirFlowIfSettlementSource,
    file: drFile,
    doc: plainFileDiffDocument(NoirSettlementPath, NoirFlowIfSettlementSource),
    branchesByKey: branchesByKey,
    stopLine: lineNumberContaining(NoirFlowIfSettlementSource, "if vault_u64 >= total_debit {"),
  )

# ---------------------------------------------------------------------------
# Noir Agent Activity stories (collapsed, expanded, narrow)
# ---------------------------------------------------------------------------

const
  NoirAgentUserPrompt* =
    "Investigate why `reject_insolvent_withdrawal` returns `true` when withdrawing " &
    "1,250 from a 1,000-unit vault, and fix the soundness bug."

  NoirAgentRootCause* =
    "Root cause: `vault_balance - total_debit` wraps modulo `p` to `p - 250` (`0x3064...ff07`) in BN254 `Field` arithmetic.\n" &
    "Fix: range-check `assert_max_bit_size::<64>()` and guard `if vault_u64 >= total_debit` — call 1 `true` (`730`), call 2 `false` (`1250`)."

  NoirAgentDiffOriginal* = """pub fn check_solvency(remaining_vault: Field, min_reserve: u64) -> bool {
    (remaining_vault as u64) >= min_reserve
}"""

  NoirAgentDiffModified* = """pub fn check_solvency(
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
}"""

  NoirToolGetStateId* = "noir-tc-get-state"
  NoirToolValueOriginId* = "noir-tc-value-origin"
  NoirToolTracepointId* = "noir-tc-tracepoint"
  NoirToolRunCmdId* = "noir-tc-run-cmd"
  NoirToolRerecordId* = "noir-tc-rerecord"

proc noirAgentToolDetails*(): seq[AgentToolCallDetail] =
  @[
    AgentToolCallDetail(
      toolCallId: NoirToolGetStateId,
      rawInput: """{"path": "src/settlement.nr", "line": 9}""",
      rawOutput: "function: check_solvency\nremaining_vault: 0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593efffff07\nmin_reserve: 50",
      evidencePath: NoirSettlementPath,
      evidenceLine: 9,
      evidenceRow: -1,
      evidenceStep: 42,
    ),
    AgentToolCallDetail(
      toolCallId: NoirToolValueOriginId,
      rawInput: """{"variable": "remaining_vault", "path": "src/settlement.nr", "line": 9}""",
      rawOutput: "remaining_vault = p - 250 (0x3064...ff07)\norigin: src/settlement.nr:21 (remaining_vault = vault_balance - total_debit)\nvault_balance: 1000, total_debit: 1250 -> Field underflow modulo p",
      evidencePath: NoirSettlementPath,
      evidenceLine: 21,
      evidenceRow: -1,
      evidenceStep: 112,
    ),
    AgentToolCallDetail(
      toolCallId: NoirToolTracepointId,
      rawInput: """{"path": "src/settlement.nr", "line": 21, "expr": "i, note.amount, remaining_vault"}""",
      rawOutput: "#0  i=0  note.amount=180  remaining_vault=810\n" &
        "#1  i=1  note.amount=260  remaining_vault=540\n" &
        "#2  i=2  note.amount=220  remaining_vault=310\n" &
        "#3  i=3  note.amount=190  remaining_vault=110\n" &
        "#4  i=0  note.amount=320  remaining_vault=670\n" &
        "#5  i=1  note.amount=340  remaining_vault=320\n" &
        "#6  i=2  note.amount=310  remaining_vault=0\n" &
        "#7  i=3  note.amount=240  remaining_vault=p - 250 (0x3064...ff07)",
      evidencePath: NoirSettlementPath,
      evidenceLine: 21,
      evidenceRow: 7,
      evidenceStep: 112,
    ),
    AgentToolCallDetail(
      toolCallId: NoirToolRunCmdId,
      rawInput: """{"command": "nargo test"}""",
      rawOutput: "[zk_settlement] Running 2 test functions\n[zk_settlement] Testing settle_valid_batch... ok\n[zk_settlement] Testing reject_insolvent_withdrawal... ok\n[zk_settlement] 2 tests passed",
      evidencePath: "",
      evidenceLine: 0,
      evidenceRow: -1,
      evidenceStep: -1,
    ),
    AgentToolCallDetail(
      toolCallId: NoirToolRerecordId,
      rawInput: """{"entry": "nargo execute"}""",
      rawOutput: "Recorded fresh trace (2 invocations of check_solvency, 8 loop passes). Both assertions pass.",
      evidencePath: NoirSettlementPath,
      evidenceLine: 15,
      evidenceRow: -1,
      evidenceStep: 42,
    ),
  ]

proc noirAgentFiveToolSegments(prefix: string): seq[AgentActivitySegment] =
  let idPrefix = if prefix.len > 0: prefix & "-" else: ""
  @[
    AgentActivitySegment(
      isToolCall: true,
      toolCallId: idPrefix & NoirToolGetStateId,
      toolName: "codetracer_get_state(src/settlement.nr:9)",
      toolStatus: "completed"),
    AgentActivitySegment(
      isToolCall: true,
      toolCallId: idPrefix & NoirToolValueOriginId,
      toolName: "codetracer_jump_to_value_origin(\"remaining_vault\" -> p - 250)",
      toolStatus: "completed"),
    AgentActivitySegment(
      isToolCall: true,
      toolCallId: idPrefix & NoirToolTracepointId,
      toolName: "codetracer_add_tracepoint(settlement.nr:21, 8 passes #0..#7)",
      toolStatus: "completed"),
    AgentActivitySegment(
      isToolCall: true,
      toolCallId: idPrefix & NoirToolRunCmdId,
      toolName: "run_command(\"nargo test\")",
      toolStatus: "completed"),
    AgentActivitySegment(
      isToolCall: true,
      toolCallId: idPrefix & NoirToolRerecordId,
      toolName: "codetracer_re_record_trace()",
      toolStatus: "completed"),
  ]

proc noirAgentConversation*(fixture: string): seq[AgentActivityMessageEntry] =
  ## Returns the Noir Agent Activity messages for `collapsed`, `expanded`, or `narrow`.
  let mainTurn = AgentActivityMessageEntry(
    id: "noir-agent-1",
    role: aamrAgent,
    isLoading: false,
    duration: 14.0,
    content: NoirAgentRootCause,
    segments: @[
      AgentActivitySegment(
        isToolCall: false,
        content: "Checking the stopped state in `check_solvency` and tracing `remaining_vault` back to its origin."),
    ] & noirAgentFiveToolSegments("") & @[
      AgentActivitySegment(
        isToolCall: false,
        content: NoirAgentRootCause),
    ],
    diffs: @[
      AgentActivityDiffEntry(
        id: 1,
        path: NoirSettlementPath,
        original: NoirAgentDiffOriginal,
        modified: NoirAgentDiffModified,
      ),
    ],
  )

  if fixture == "collapsed":
    # Calm post-investigation state showing BOTH collapsed card forms at once:
    # 1) Turn 1: collapsed `Thought for 14s`, concise `Root cause:`, and pending
    #    `Unified diff` + `Accept Changes` + `Discard` card.
    # 2) Turn 2: compact collapsed `5 tools used` summary row + single collapsed
    #    tool pill so reviewers can inspect and refine both collapsed headers.
    let summaryTurn = AgentActivityMessageEntry(
      id: "noir-agent-2",
      role: aamrAgent,
      isLoading: false,
      duration: 6.0,
      content: "Verified both `settle_valid_batch` and `reject_insolvent_withdrawal` on the fresh recording.",
      segments: noirAgentFiveToolSegments("v2") & @[
        AgentActivitySegment(
          isToolCall: false,
          content: "Verified both `settle_valid_batch` and `reject_insolvent_withdrawal` on the fresh recording."),
      ],
    )
    return @[
      AgentActivityMessageEntry(
        id: "noir-user-1",
        role: aamrUser,
        isLoading: false,
        content: NoirAgentUserPrompt,
      ),
      mainTurn,
      AgentActivityMessageEntry(
        id: "noir-user-2",
        role: aamrUser,
        isLoading: false,
        content: "Re-run both tests and confirm the re-recorded trace matches.",
      ),
      summaryTurn,
    ]

  @[
    AgentActivityMessageEntry(
      id: "noir-user-1",
      role: aamrUser,
      isLoading: false,
      content: NoirAgentUserPrompt,
    ),
    mainTurn,
  ]

proc noirSettlementLocals*(): seq[Variable] =
  @[
    Variable(name: "vault_balance", value: "1000", typeName: "Field"),
    Variable(name: "vault_u64", value: "1000", typeName: "u64"),
    Variable(name: "total_debit", value: "730", typeName: "u64"),
    Variable(name: "min_reserve", value: "50", typeName: "u64"),
    Variable(name: "debit", value: "270", typeName: "u64"),
    Variable(
      name: "note",
      value: "Note { amount: 260, is_active: true }",
      typeName: "Note",
      hasChildren: true,
      children: @[
        Variable(name: "amount", value: "260", typeName: "u64"),
        Variable(name: "is_active", value: "true", typeName: "bool"),
      ],
    ),
  ]

proc noirSettlementCalltraceLines*(): seq[CallLine] =
  @[
    CallLine(index: 0, name: "main", depth: 0, rrTicks: 2'u64,
             location: Location(file: "src/main.nr", line: 4),
             hasChildren: true, isExpanded: true, callKey: "noir-main:0"),
    CallLine(index: 1, name: "settle_batch", depth: 1, rrTicks: 20'u64,
             location: Location(file: NoirSettlementPath, line: 28, callstackDepth: 1),
             hasChildren: true, isExpanded: true, callKey: "noir-batch:0"),
    CallLine(index: 2, name: "classify_note", depth: 2, rrTicks: 28'u64,
             location: Location(file: NoirSettlementPath, line: 22, callstackDepth: 2),
             hasChildren: false, isExpanded: false, callKey: "noir-classify:0"),
    CallLine(index: 3, name: "check_solvency", depth: 2, rrTicks: 40'u64,
             location: Location(file: NoirSettlementPath, line: 8, callstackDepth: 2),
             hasChildren: false, isExpanded: false, callKey: "noir-solvency:0"),
    CallLine(index: 4, name: "settle_batch", depth: 1, rrTicks: 90'u64,
             location: Location(file: NoirSettlementPath, line: 28, callstackDepth: 1),
             hasChildren: true, isExpanded: true, callKey: "noir-batch:1"),
    CallLine(index: 5, name: "check_solvency", depth: 2, rrTicks: 110'u64,
             location: Location(file: NoirSettlementPath, line: 8, callstackDepth: 2),
             hasChildren: false, isExpanded: false, callKey: "noir-solvency:1"),
  ]

proc noirSettlementCalltraceArgs*(): Table[string, seq[CallArg]] =
  result = initTable[string, seq[CallArg]]()
  result["noir-main:0"] = @[
    CallArg(name: "vault_balance", text: "1000"),
    CallArg(name: "min_reserve", text: "50"),
  ]
  result["noir-batch:0"] = @[
    CallArg(name: "vault_balance", text: "1000"),
    CallArg(name: "min_reserve", text: "50"),
    CallArg(name: "__return", text: "true"),
  ]
  result["noir-classify:0"] = @[
    CallArg(name: "debit", text: "270"),
    CallArg(name: "max_fee", text: "25"),
    CallArg(name: "__return", text: "0"),
  ]
  result["noir-solvency:0"] = @[
    CallArg(name: "vault_balance", text: "1000"),
    CallArg(name: "total_debit", text: "730"),
    CallArg(name: "min_reserve", text: "50"),
    CallArg(name: "__return", text: "true"),
  ]
  result["noir-batch:1"] = @[
    CallArg(name: "vault_balance", text: "1000"),
    CallArg(name: "min_reserve", text: "50"),
    CallArg(name: "__return", text: "false"),
  ]
  result["noir-solvency:1"] = @[
    CallArg(name: "vault_balance", text: "1000"),
    CallArg(name: "total_debit", text: "1250"),
    CallArg(name: "min_reserve", text: "50"),
    CallArg(name: "__return", text: "false"),
  ]

proc noirSettlementFilesystem*(): FilesystemEntryNode =
  FilesystemEntryNode(
    id: "noir_1",
    text: "zk_settlement",
    path: "/workspace/zk_settlement",
    isFolder: true,
    isExpanded: true,
    children: @[
      FilesystemEntryNode(id: "noir_2", text: "Nargo.toml",
                          path: "/workspace/zk_settlement/Nargo.toml",
                          icon: "devicon-rust-original"),
      FilesystemEntryNode(id: "noir_3", text: "Prover.toml",
                          path: "/workspace/zk_settlement/Prover.toml",
                          icon: "devicon-rust-original"),
      FilesystemEntryNode(id: "noir_4", text: "src",
                          path: "/workspace/zk_settlement/src",
                          isFolder: true, isExpanded: true, children: @[
        FilesystemEntryNode(id: "noir_5", text: "main.nr",
                            path: "/workspace/zk_settlement/src/main.nr",
                            icon: "custom-noir-icon"),
        FilesystemEntryNode(id: "noir_6", text: "settlement.nr",
                            path: "/workspace/zk_settlement/src/settlement.nr",
                            icon: "custom-noir-icon"),
        FilesystemEntryNode(id: "noir_7", text: "guards.nr",
                            path: "/workspace/zk_settlement/src/guards.nr",
                            icon: "custom-noir-icon"),
      ]),
    ],
  )
