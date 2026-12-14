## Pure realistic data fixtures for all four Omniscience / Flow display modes
## and the Focus-Driven Zoomable Loop-Iteration Timeline.
##
## Compiles cleanly on both C (headless tests) and JS (StoryBook & IsoNim Editor)
## with zero DOM dependencies.

import std/tables

import ../viewmodel/store/types
import ../viewmodel/viewmodels/flow_layout

const
  FlowModesSettlementPath* = "src/settlement_engine.nr"
  FlowModesBatchPath* = "src/batch_verifier.nr"

  FlowModesCommitmentFull* =
    "0x9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"

type
  FlowModeSourceLine* = object
    line*: int
    text*: string
    active*: bool
    dimmed*: bool
    values*: seq[FlowExprValueInput]

  FlowDisplayScenario* = object
    path*: string
    title*: string
    subtitle*: string
    stopLine*: int
    lines*: seq[FlowModeSourceLine]

  FlowTimelineScenario* = object
    path*: string
    title*: string
    subtitle*: string
    stopLine*: int
    sourceLines*: seq[string]
    loops*: seq[TimelineLoopSpec]
    defaultFocusedLoopId*: int
    defaultZoomScale*: float

proc settlementDisplayScenario*(): FlowDisplayScenario =
  ## Realistic Noir settlement computation exercising:
  ##   - Multi-variable alignment for Parallel Columns + Legends (all columns
  ##     visible side-by-side inside a 760px panel with zero clipping)
  ##   - Closely spaced variables (`amount + fee`, `vault - total_debit`)
  ##     proving Multiline collision avoidance + staggered connectors
  ##   - Mid-line token inlays + Before→After deltas (`total_debit: 470→730`)
  ##     + 64-hex BN254 `commitment` (>30ch truncation + eye-icon full popover)
  FlowDisplayScenario(
    path: FlowModesSettlementPath,
    title: "settle_batch",
    subtitle: "src/settlement_engine.nr · pass 2 / 4 · vault = 1000",
    stopLine: 11,
    lines: @[
      FlowModeSourceLine(
        line: 1,
        text: "pub fn settle_batch(vault: u64) -> bool {",
        values: @[]),
      FlowModeSourceLine(
        line: 2,
        text: "    let hash = commitment;",
        values: @[
          FlowExprValueInput(name: "commitment", beforeText: FlowModesCommitmentFull,
                             hasBefore: true,
                             tooltip: "BN254 Pedersen commitment (254-bit Field)"),
        ]),
      FlowModeSourceLine(
        line: 3,
        text: "    let mut total_debit: u64 = 0;",
        values: @[
          FlowExprValueInput(name: "total_debit", afterText: "0", hasAfter: true),
        ]),
      FlowModeSourceLine(
        line: 4,
        text: "    let fee: u64 = 10;",
        values: @[
          FlowExprValueInput(name: "fee", afterText: "10", hasAfter: true),
        ]),
      FlowModeSourceLine(
        line: 5,
        text: "    for i in 0..4 {",
        values: @[
          FlowExprValueInput(name: "i", beforeText: "1", afterText: "2",
                             hasBefore: true, hasAfter: true),
        ]),
      FlowModeSourceLine(
        line: 6,
        text: "        let amount = notes[i].amount;",
        values: @[
          FlowExprValueInput(name: "i", beforeText: "2", hasBefore: true),
          FlowExprValueInput(name: "amount", afterText: "250", hasAfter: true),
        ]),
      FlowModeSourceLine(
        line: 7,
        text: "        let debit = amount + fee;",
        values: @[
          FlowExprValueInput(name: "amount", beforeText: "250", hasBefore: true),
          FlowExprValueInput(name: "fee", beforeText: "10", hasBefore: true),
          FlowExprValueInput(name: "debit", afterText: "260", hasAfter: true),
        ]),
      FlowModeSourceLine(
        line: 8,
        text: "        if debit <= 300 {",
        values: @[
          FlowExprValueInput(name: "debit", beforeText: "260", hasBefore: true),
        ]),
      FlowModeSourceLine(
        line: 9,
        text: "            total_debit += debit;",
        values: @[
          FlowExprValueInput(name: "total_debit", beforeText: "470", afterText: "730",
                             hasBefore: true, hasAfter: true),
          FlowExprValueInput(name: "debit", beforeText: "260", hasBefore: true),
        ]),
      FlowModeSourceLine(
        line: 10,
        text: "        } else {",
        values: @[]),
      FlowModeSourceLine(
        line: 11,
        text: "            rejected += 1;",
        dimmed: true,
        values: @[]),
      FlowModeSourceLine(
        line: 12,
        text: "    let ok = (vault - total_debit) >= 50;",
        active: true,
        values: @[
          FlowExprValueInput(name: "total_debit", beforeText: "730", hasBefore: true),
          FlowExprValueInput(name: "ok", afterText: "true", hasAfter: true),
        ]),
      FlowModeSourceLine(
        line: 13,
        text: "    ok",
        values: @[
          FlowExprValueInput(name: "ok", beforeText: "true", hasBefore: true),
        ]),
      FlowModeSourceLine(
        line: 14,
        text: "}",
        values: @[]),
    ])

proc batchVerifierTimelineScenario*(focusedLoopId = 1;
                                    zoomScale = 1.0): FlowTimelineScenario =
  ## Realistic nested + sibling loop settlement & verification trace:
  ##   - Loop 1 (Outer):   `for batch in 0..4`   (4 settlement batches)
  ##   - Loop 2 (Inner):   `for idx in 0..16`    (16 notes per batch = 64 passes)
  ##   - Loop 3 (Sibling): `for step in 0..48`   (48-step checksum / Merkle filter)
  ##
  ## Outer focus makes Outer legible (`ttValues`), Inner compact/continuous,
  ## and Sibling a `~3.3px/iter` continuous pixel-hover strip.
  ## Inner focus expands Inner to legible `ttValues` columns and stretches Outer
  ## horizontally to frame each batch's 16 nested inner columns!
  let sourceLines = @[
    "pub fn verify_settlement_epoch(batches: [[Note; 16]; 4], seed: u64) -> u64 {",
    "    let mut epoch_debit: u64 = 0;",
    "    let mut accepted_count: u64 = 0;",
    "    let mut checksum: u64 = seed;",
    "",
    "    // Outer loop: 4 settlement batches",
    "    for batch in 0..4 {",
    "        let mut batch_debit: u64 = 0;",
    "        // Inner loop: 16 notes inside each batch (64 total passes)",
    "        for idx in 0..16 {",
    "            let amount = batches[batch][idx].amount;",
    "            let fee = 10 + (idx as u64) * 2;",
    "            if amount <= 210 {",
    "                batch_debit += amount + fee;",
    "                accepted_count += 1;",
    "            }",
    "        }",
    "        epoch_debit += batch_debit;",
    "    }",
    "",
    "    // Sibling loop: 48-step rolling integrity checksum sweep",
    "    for step in 0..48 {",
    "        let mix = (checksum * 31 + (step as u64) * 17 + epoch_debit) % 9973;",
    "        let flagged = (mix % 11) == 0;",
    "        checksum = if flagged { mix ^ 0x5a5 } else { mix };",
    "    }",
    "    checksum",
    "}",
  ]

  var innerVals: seq[seq[TimelineIterValue]] = @[]
  var innerBranches: seq[TimelineBranchState] = @[]
  var batchTotals = [0, 0, 0, 0]
  var batchAccepted = [0, 0, 0, 0]

  for k in 0 ..< 64:
    let batch = k div 16
    let idx = k mod 16
    let amount = 45 + ((batch * 53 + idx * 37) mod 215)
    let fee = 10 + idx * 2
    let accepted = amount <= 210
    let prevBatchDebit = batchTotals[batch]
    if accepted:
      batchTotals[batch] += amount + fee
      inc batchAccepted[batch]
    let nextBatchDebit = batchTotals[batch]
    innerVals.add(@[
      TimelineIterValue(name: "batch", value: $batch, line: 10),
      TimelineIterValue(name: "idx", value: $idx, line: 10),
      TimelineIterValue(name: "amount", value: $amount, line: 11),
      TimelineIterValue(name: "fee", value: $fee, line: 12),
      TimelineIterValue(name: "batch_debit",
                        beforeText: $prevBatchDebit,
                        afterText: $nextBatchDebit,
                        changed: accepted,
                        line: 14),
      TimelineIterValue(name: "accepted",
                        value: (if accepted: "true" else: "false"),
                        changed: not accepted,
                        line: 13),
    ])
    innerBranches.add(if accepted: tbsTaken else: tbsNotTaken)

  var outerVals: seq[seq[TimelineIterValue]] = @[]
  var outerBranches: seq[TimelineBranchState] = @[]
  var runningEpoch = 0
  for b in 0 ..< 4:
    let prevEpoch = runningEpoch
    runningEpoch += batchTotals[b]
    outerVals.add(@[
      TimelineIterValue(name: "batch", value: $b, line: 7),
      TimelineIterValue(name: "batch_debit", value: $batchTotals[b], line: 8),
      TimelineIterValue(name: "accepted", value: $batchAccepted[b] & "/16", line: 15),
      TimelineIterValue(name: "epoch_debit",
                        beforeText: $prevEpoch,
                        afterText: $runningEpoch,
                        changed: true,
                        line: 18),
    ])
    outerBranches.add(if batchAccepted[b] < 13: tbsWarning else: tbsTaken)

  var checksumVals: seq[seq[TimelineIterValue]] = @[]
  var checksumBranches: seq[TimelineBranchState] = @[]
  var csum = 4219
  for s in 0 ..< 48:
    let mix = (csum * 31 + s * 17 + runningEpoch) mod 9973
    let flagged = (mix mod 11) == 0
    let nextCsum = if flagged: (mix xor 0x5a5) else: mix
    checksumVals.add(@[
      TimelineIterValue(name: "step", value: $s, line: 22),
      TimelineIterValue(name: "mix", value: $mix, line: 23),
      TimelineIterValue(name: "flagged",
                        value: (if flagged: "true" else: "false"),
                        changed: flagged,
                        line: 24),
      TimelineIterValue(name: "checksum",
                        beforeText: $csum,
                        afterText: $nextCsum,
                        changed: true,
                        line: 25),
    ])
    checksumBranches.add(if flagged: tbsWarning else: tbsTaken)
    csum = nextCsum

  FlowTimelineScenario(
    path: FlowModesBatchPath,
    title: "verify_settlement_epoch",
    subtitle: "4 outer batches × 16 inner notes (64 passes) + 48-step checksum sweep",
    stopLine: 14,
    sourceLines: sourceLines,
    defaultFocusedLoopId: focusedLoopId,
    defaultZoomScale: zoomScale,
    loops: @[
      TimelineLoopSpec(
        loopId: 1,
        parentLoopId: -1,
        label: "for batch in 0..4",
        firstLine: 7,
        lastLine: 19,
        iterationCount: 4,
        perIterationValues: outerVals,
        perIterationBranchState: outerBranches),
      TimelineLoopSpec(
        loopId: 2,
        parentLoopId: 1,
        label: "for idx in 0..16",
        firstLine: 10,
        lastLine: 17,
        iterationCount: 64,
        perIterationValues: innerVals,
        perIterationBranchState: innerBranches),
      TimelineLoopSpec(
        loopId: 3,
        parentLoopId: -1,
        label: "for step in 0..48",
        firstLine: 22,
        lastLine: 26,
        iterationCount: 48,
        perIterationValues: checksumVals,
        perIterationBranchState: checksumBranches),
    ])

proc flowModesLocals*(): seq[Variable] =
  ## Populated Variables panel entries for the Flow Display Modes workbenches.
  @[
    Variable(name: "vault_u64", value: "1000", typeName: "u64"),
    Variable(name: "total_debit", value: "730", typeName: "u64"),
    Variable(name: "headroom", value: "220", typeName: "u64"),
    Variable(name: "min_reserve", value: "50", typeName: "u64"),
    Variable(name: "batch_debit", value: "2148", typeName: "u64"),
    Variable(name: "accepted_count", value: "53", typeName: "u64"),
    Variable(name: "checksum", value: "6841", typeName: "u64"),
    Variable(name: "reserve_ok", value: "true", typeName: "bool"),
  ]

proc flowModesCalltraceLines*(): seq[CallLine] =
  @[
    CallLine(index: 0, name: "main", depth: 0, rrTicks: 10'u64,
             location: Location(file: "src/main.nr", line: 4),
             hasChildren: true, isExpanded: true, callKey: "flow-main:0"),
    CallLine(index: 1, name: "verify_settlement_epoch", depth: 1, rrTicks: 24'u64,
             location: Location(file: FlowModesBatchPath, line: 7, callstackDepth: 1),
             hasChildren: true, isExpanded: true, callKey: "flow-epoch:0"),
    CallLine(index: 2, name: "settle_batch", depth: 2, rrTicks: 38'u64,
             location: Location(file: FlowModesSettlementPath, line: 11, callstackDepth: 2),
             hasChildren: true, isExpanded: true, callKey: "flow-batch:0"),
    CallLine(index: 3, name: "check_solvency", depth: 3, rrTicks: 112'u64,
             location: Location(file: FlowModesSettlementPath, line: 12, callstackDepth: 3),
             hasChildren: false, isExpanded: false, callKey: "flow-solvency:0"),
    CallLine(index: 4, name: "rolling_checksum", depth: 2, rrTicks: 264'u64,
             location: Location(file: FlowModesBatchPath, line: 22, callstackDepth: 2),
             hasChildren: false, isExpanded: false, callKey: "flow-checksum:0"),
  ]

proc flowModesCalltraceArgs*(): Table[string, seq[CallArg]] =
  result = initTable[string, seq[CallArg]]()
  result["flow-main:0"] = @[]
  result["flow-epoch:0"] = @[
    CallArg(name: "batches", text: "[4×16 Note]"),
    CallArg(name: "seed", text: "4219"),
  ]
  result["flow-batch:0"] = @[
    CallArg(name: "vault_u64", text: "1000"),
    CallArg(name: "min_reserve", text: "50"),
    CallArg(name: "__return", text: "true"),
  ]
  result["flow-solvency:0"] = @[
    CallArg(name: "total_debit", text: "730"),
    CallArg(name: "headroom", text: "220"),
    CallArg(name: "__return", text: "true"),
  ]
  result["flow-checksum:0"] = @[
    CallArg(name: "steps", text: "48"),
    CallArg(name: "epoch_debit", text: "7892"),
    CallArg(name: "__return", text: "6841"),
  ]

proc flowModesFilesystem*(): FilesystemEntryNode =
  FilesystemEntryNode(
    id: "flow_1",
    text: "zk_settlement",
    path: "/workspace/zk_settlement",
    isFolder: true,
    isExpanded: true,
    children: @[
      FilesystemEntryNode(id: "flow_2", text: "Nargo.toml",
                          path: "/workspace/zk_settlement/Nargo.toml",
                          icon: "devicon-rust-original"),
      FilesystemEntryNode(id: "flow_3", text: "Prover.toml",
                          path: "/workspace/zk_settlement/Prover.toml",
                          icon: "devicon-rust-original"),
      FilesystemEntryNode(
        id: "flow_4",
        text: "src",
        path: "/workspace/zk_settlement/src",
        isFolder: true,
        isExpanded: true,
        children: @[
          FilesystemEntryNode(id: "flow_5", text: "settlement_engine.nr",
                              path: "/workspace/zk_settlement/src/settlement_engine.nr",
                              icon: "custom-noir-icon"),
          FilesystemEntryNode(id: "flow_6", text: "batch_verifier.nr",
                              path: "/workspace/zk_settlement/src/batch_verifier.nr",
                              icon: "custom-noir-icon"),
          FilesystemEntryNode(id: "flow_7", text: "main.nr",
                              path: "/workspace/zk_settlement/src/main.nr",
                              icon: "custom-noir-icon"),
        ]),
    ])
