## Pure realistic data fixtures for all four Omniscience / Flow display modes
## and the Focus-Driven Zoomable Loop-Iteration Timeline.
##
## Compiles cleanly on both C (headless tests) and JS (StoryBook & IsoNim Editor)
## with zero DOM dependencies.

import std/tables

import ../viewmodel/store/types
import ../viewmodel/viewmodels/[flow_layout, shader_trace_adapter]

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
    loopHeaderLine*: int
    loopBodyFirstLine*: int
    loopTotalIters*: int
    loopPassValues*: seq[Table[int, seq[FlowExprValueInput]]]

  FlowTimelineScenario* = object
    path*: string
    title*: string
    subtitle*: string
    stopLine*: int
    sourceLines*: seq[string]
    nonLoopLines*: seq[FlowModeSourceLine]
    loops*: seq[TimelineLoopSpec]
    defaultFocusedLoopId*: int
    defaultZoomScale*: float

proc settlementDisplayScenario*(): FlowDisplayScenario =
  ## Realistic Noir settlement computation exercising:
  ##   - Multi-variable right-rail alignment for Parallel Columns + Legends
  ##     (all 7 columns legible & unclipped even in a 736x640 panel!)
  ##   - Multi-variable lines (`let debit = amt + fee;`, `sum += debit;`,
  ##     `let ok = vault > sum;`) proving Multiline renders ONE variable per
  ##     separate sub-line with its initial cell directly below the variable
  ##   - Mid-line token inlays + Before→After deltas (`sum: 470→730`)
  ##     + 64-hex BN254 `hash` (>30ch truncation + clickable full-value popover)
  FlowDisplayScenario(
    path: FlowModesSettlementPath,
    title: "settle",
    subtitle: "src/settlement_engine.nr · pass 2 / 4 · vault = 1000",
    stopLine: 11,
    lines: @[
      FlowModeSourceLine(
        line: 1,
        text: "pub fn settle(vault: u64) -> bool {",
        values: @[]),
      FlowModeSourceLine(
        line: 2,
        text: "  let h = hash;",
        values: @[
          FlowExprValueInput(name: "hash", beforeText: FlowModesCommitmentFull,
                             hasBefore: true,
                             tooltip: "BN254 Pedersen commitment (254-bit Field)"),
        ]),
      FlowModeSourceLine(
        line: 3,
        text: "  let (mut sum, fee) = (0, 10);",
        values: @[
          FlowExprValueInput(name: "sum", afterText: "0", hasAfter: true),
          FlowExprValueInput(name: "fee", afterText: "10", hasAfter: true),
        ]),
      FlowModeSourceLine(
        line: 4,
        text: "  for i in 0..4 {",
        values: @[
          FlowExprValueInput(name: "i", beforeText: "1", afterText: "2",
                             hasBefore: true, hasAfter: true),
        ]),
      FlowModeSourceLine(
        line: 5,
        text: "    let amt = notes[i];",
        values: @[
          FlowExprValueInput(name: "amt", afterText: "250", hasAfter: true),
          FlowExprValueInput(name: "i", beforeText: "2", hasBefore: true),
        ]),
      FlowModeSourceLine(
        line: 6,
        text: "    let debit = amt + fee;",
        values: @[
          FlowExprValueInput(name: "debit", afterText: "260", hasAfter: true),
          FlowExprValueInput(name: "amt", beforeText: "250", hasBefore: true),
          FlowExprValueInput(name: "fee", beforeText: "10", hasBefore: true),
        ]),
      FlowModeSourceLine(
        line: 7,
        text: "    if debit <= 300 {",
        values: @[
          FlowExprValueInput(name: "debit", beforeText: "260", hasBefore: true),
        ]),
      FlowModeSourceLine(
        line: 8,
        text: "      sum += debit;",
        values: @[
          FlowExprValueInput(name: "sum", beforeText: "470", afterText: "730",
                             hasBefore: true, hasAfter: true),
          FlowExprValueInput(name: "debit", beforeText: "260", hasBefore: true),
        ]),
      FlowModeSourceLine(
        line: 9,
        text: "    } else { rejected += 1; }",
        dimmed: true,
        values: @[]),
      FlowModeSourceLine(
        line: 10,
        text: "  }",
        values: @[]),
      FlowModeSourceLine(
        line: 11,
        text: "  let ok = vault > sum;",
        active: true,
        values: @[
          FlowExprValueInput(name: "ok", afterText: "true", hasAfter: true),
          FlowExprValueInput(name: "sum", beforeText: "730", hasBefore: true),
        ]),
      FlowModeSourceLine(
        line: 12,
        text: "  ok",
        values: @[
          FlowExprValueInput(name: "ok", beforeText: "true", hasBefore: true),
        ]),
      FlowModeSourceLine(
        line: 13,
        text: "}",
        values: @[]),
    ])

proc batchVerifierTimelineScenario*(focusedLoopId = 1;
                                    zoomScale = 1.0): FlowTimelineScenario =
  ## Realistic nested + sibling loop settlement & verification trace built for
  ## Monaco's in-editor Zoomable Loop-Iteration Table (Multiline variation):
  ##   - Loop 1 (Outer):   `for batch in 0..4`   (4 settlement batches)
  ##   - Loop 2 (Inner):   `for idx in 0..16`    (16 notes per batch = 64 passes)
  ##   - Loop 3 (Sibling): `for step in 0..48`   (48-step checksum sweep)
  ##
  ## Concise lines (<= 33 chars, 16 lines total) keep ALL 4 outer batches AND
  ## all 3 loops (Outer + Inner + Sibling 48-iter strips) 100% visible above
  ## the fold even inside a 736x640 panel!
  let sourceLines = @[
    "pub fn verify(seed: u64) -> u64 {",
    "  let hash = keccak256(seed);",
    "  let (mut ep, mut h) = (0, seed);",
    "  for b in 0..4 {",
    "    let cap = caps[b];",
    "    for i in 0..16 {",
    "      let amt = notes[b][i];",
    "      let deb = amt + fee;",
    "      if deb <= 52 { s += deb; }",
    "    }",
    "    ep += s;",
    "  }",
    "  for step in 0..48 {",
    "    let mix = (h * 31) ^ step;",
    "    if (mix % 3) == 0 { h = mix % 9973; }",
    "  }",
    "  h",
    "}",
  ]

  let caps = [500, 420, 380, 460]
  var innerVals: seq[seq[TimelineIterValue]] = @[]
  var innerBranches: seq[TimelineBranchState] = @[]
  var batchTotals = [0, 0, 0, 0]
  var batchAccepted = [0, 0, 0, 0]

  for k in 0 ..< 64:
    let batch = k div 16
    let idx = k mod 16
    let amount = 12 + ((batch * 19 + idx * 13) mod 44)
    let fee = 4 + (idx mod 4) * 2
    let debit = amount + fee
    let accepted = debit <= 52
    let prevBatchDebit = batchTotals[batch]
    if accepted:
      batchTotals[batch] += debit
      inc batchAccepted[batch]
    let nextBatchDebit = batchTotals[batch]
    var rowVals = @[
      TimelineIterValue(name: "i", value: $idx, line: 6),
      TimelineIterValue(name: "deb", value: $debit, line: 8),
      TimelineIterValue(name: "amt", value: $amount, line: 8),
      TimelineIterValue(name: "fee", value: $fee, line: 8),
    ]
    # Only record `s` when the `if deb <= 52` branch was actually taken!
    # Unexecuted iterations leave `s` missing/inactive so both expanded and
    # condensed Timeline strips communicate exact taken vs skipped passes.
    if accepted:
      rowVals.add(TimelineIterValue(
        name: "s",
        beforeText: $prevBatchDebit,
        afterText: $nextBatchDebit,
        changed: true,
        line: 9))
    innerVals.add(rowVals)
    innerBranches.add(if accepted: tbsTaken else: tbsNotTaken)

  var outerVals: seq[seq[TimelineIterValue]] = @[]
  var outerBranches: seq[TimelineBranchState] = @[]
  var runningEpoch = 0
  for b in 0 ..< 4:
    let prevEpoch = runningEpoch
    runningEpoch += batchTotals[b]
    outerVals.add(@[
      TimelineIterValue(name: "b", value: $b, line: 4),
      TimelineIterValue(name: "cap", value: $caps[b], line: 5),
      TimelineIterValue(name: "ep",
                        beforeText: $prevEpoch,
                        afterText: $runningEpoch,
                        changed: true,
                        line: 11),
      TimelineIterValue(name: "s", value: $batchTotals[b], line: 11),
    ])
    outerBranches.add(if batchAccepted[b] < 13: tbsWarning else: tbsTaken)

  var checksumVals: seq[seq[TimelineIterValue]] = @[]
  var checksumBranches: seq[TimelineBranchState] = @[]
  var csum = 4219
  for s in 0 ..< 48:
    let mix = (csum * 31 + s * 17 + runningEpoch) mod 9973
    let taken = (mix mod 3) == 0
    let nextCsum = if taken: mix else: csum
    var stepVals = @[
      TimelineIterValue(name: "step", value: $s, line: 13),
      TimelineIterValue(name: "mix", value: $mix, line: 14),
      TimelineIterValue(name: "step", value: $s, line: 14),
    ]
    if taken:
      stepVals.add(TimelineIterValue(
        name: "h",
        beforeText: $csum,
        afterText: $nextCsum,
        changed: true,
        line: 15))
    checksumVals.add(stepVals)
    checksumBranches.add(if taken: tbsTaken else: tbsNotTaken)
    csum = nextCsum

  let nonLoopLines = @[
    FlowModeSourceLine(
      line: 1,
      text: sourceLines[0],
      values: @[
        FlowExprValueInput(name: "seed", beforeText: "4219", hasBefore: true),
      ]),
    FlowModeSourceLine(
      line: 2,
      text: sourceLines[1],
      values: @[
        FlowExprValueInput(name: "hash", afterText: FlowModesCommitmentFull,
                           hasAfter: true,
                           tooltip: "BN254 Pedersen commitment (254-bit Field)"),
      ]),
    FlowModeSourceLine(
      line: 3,
      text: sourceLines[2],
      values: @[
        FlowExprValueInput(name: "ep", afterText: "0", hasAfter: true),
        FlowExprValueInput(name: "h", afterText: "4219", hasAfter: true),
      ]),
    FlowModeSourceLine(
      line: 17,
      text: sourceLines[16],
      values: @[
        FlowExprValueInput(name: "h", beforeText: $csum, hasBefore: true),
      ]),
  ]

  FlowTimelineScenario(
    path: FlowModesBatchPath,
    title: "verify",
    subtitle: "4 outer batches × 16 inner notes (64 passes) + 48-step checksum sweep",
    stopLine: 9,
    sourceLines: sourceLines,
    nonLoopLines: nonLoopLines,
    defaultFocusedLoopId: focusedLoopId,
    defaultZoomScale: zoomScale,
    loops: @[
      TimelineLoopSpec(
        loopId: 1,
        parentLoopId: -1,
        label: "for b in 0..4",
        firstLine: 4,
        lastLine: 12,
        iterationCount: 4,
        perIterationValues: outerVals,
        perIterationBranchState: outerBranches),
      TimelineLoopSpec(
        loopId: 2,
        parentLoopId: 1,
        label: "for i in 0..16",
        firstLine: 6,
        lastLine: 10,
        iterationCount: 64,
        perIterationValues: innerVals,
        perIterationBranchState: innerBranches),
      TimelineLoopSpec(
        loopId: 3,
        parentLoopId: -1,
        label: "for step in 0..48",
        firstLine: 13,
        lastLine: 16,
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

proc pbrShaderDisplayScenario*(): FlowDisplayScenario =
  ## Realistic GLSL PBR fragment shader (`shaders/pbr_lighting.frag`) driving
  ## the standard CodeTracer editor + 3-mode Omniscience (`Default`, `Inline`,
  ## `Timeline`), including a 3-light `for` loop slider, taken specular `if`
  ## branch, dimmed untaken `else` branch, and `vec3`/`vec4` before->after deltas.
  var passTables: seq[Table[int, seq[FlowExprValueInput]]] = @[]
  let
    contribs = ["vec3(0.60, 0.40, 0.29)", "vec3(0.28, 0.19, 0.14)", "vec3(0.15, 0.11, 0.07)"]
    prevLos = ["vec3(0.03, 0.02, 0.01)", "vec3(0.63, 0.42, 0.30)", "vec3(0.91, 0.61, 0.44)"]
    nextLos = ["vec3(0.63, 0.42, 0.30)", "vec3(0.91, 0.61, 0.44)", "vec3(1.06, 0.72, 0.51)"]
    ndls = ["0.84", "0.52", "0.29"]
    specs = ["0.31", "0.14", "0.04"]
  for p in 0 .. 2:
    var t = initTable[int, seq[FlowExprValueInput]]()
    t[14] = @[FlowExprValueInput(name: "ndl", afterText: ndls[p], hasAfter: true)]
    t[15] = @[FlowExprValueInput(name: "ndl", beforeText: ndls[p], hasBefore: true)]
    t[16] = @[FlowExprValueInput(name: "spec", afterText: specs[p], hasAfter: true)]
    t[31] = @[
      FlowExprValueInput(name: "i", beforeText: $(max(0, p - 1)), afterText: $p,
                         hasBefore: p > 0, hasAfter: true),
      FlowExprValueInput(name: "u_light_count", beforeText: "3", hasBefore: true),
    ]
    t[32] = @[
      FlowExprValueInput(name: "contrib", afterText: contribs[p], hasAfter: true),
      FlowExprValueInput(name: "i", beforeText: $p, hasBefore: true),
    ]
    t[33] = @[
      FlowExprValueInput(name: "lo", beforeText: prevLos[p], afterText: nextLos[p],
                         hasBefore: true, hasAfter: true),
      FlowExprValueInput(name: "contrib", beforeText: contribs[p], hasBefore: true),
    ]
    passTables.add(t)

  var flowLines: seq[FlowModeSourceLine] = @[]
  for idx, text in PbrShaderSourceLines:
    let ln = idx + 1
    var vals: seq[FlowExprValueInput] = @[]
    var dimmed = false
    case ln
    of 9:
      vals = @[FlowExprValueInput(name: "base", afterText: "vec3(0.78, 0.42, 0.24)", hasAfter: true)]
    of 10:
      vals = @[FlowExprValueInput(name: "uv", beforeText: "vec2(0.50, 0.50)", hasBefore: true)]
    of 14:
      vals = @[FlowExprValueInput(name: "ndl", afterText: "0.52", hasAfter: true)]
    of 15:
      vals = @[FlowExprValueInput(name: "ndl", beforeText: "0.52", hasBefore: true)]
    of 16:
      vals = @[FlowExprValueInput(name: "spec", afterText: "0.14", hasAfter: true)]
    of 18, 19, 20:
      dimmed = true
    of 28:
      vals = @[
        FlowExprValueInput(name: "n", afterText: "vec3(0.00, 0.60, 0.80)", hasAfter: true),
        FlowExprValueInput(name: "v_normal", beforeText: "vec3(0.00, 0.60, 0.80)", hasBefore: true),
      ]
    of 29:
      vals = @[
        FlowExprValueInput(name: "albedo", afterText: "vec3(0.72, 0.39, 0.22)", hasAfter: true),
        FlowExprValueInput(name: "v_uv", beforeText: "vec2(0.50, 0.50)", hasBefore: true),
      ]
    of 30:
      vals = @[
        FlowExprValueInput(name: "lo", afterText: "vec3(0.03, 0.02, 0.01)", hasAfter: true),
      ]
    of 31:
      vals = passTables[1][31]
    of 32:
      vals = passTables[1][32]
    of 33:
      vals = passTables[1][33]
    of 35:
      vals = @[
        FlowExprValueInput(name: "mapped", afterText: "vec3(0.80, 0.61, 0.45)", hasAfter: true),
        FlowExprValueInput(name: "lo", beforeText: "vec3(1.06, 0.72, 0.51)", hasBefore: true),
      ]
    of 36:
      vals = @[
        FlowExprValueInput(name: "out_color", afterText: "vec4(0.80, 0.61, 0.45, 1.00)", hasAfter: true),
      ]
    else:
      discard
    flowLines.add(FlowModeSourceLine(
      line: ln, text: text, active: ln == 33, dimmed: dimmed, values: vals))

  FlowDisplayScenario(
    path: PbrShaderPath,
    title: "main [fragment]",
    subtitle: "shaders/pbr_lighting.frag · px (160, 90) · draw 5 · light 2 / 3",
    stopLine: 33,
    lines: flowLines,
    loopHeaderLine: 31,
    loopBodyFirstLine: 32,
    loopTotalIters: 3,
    loopPassValues: passTables)

proc pbrShaderTimelineScenario*(zoomScale: float = 1.0): FlowTimelineScenario =
  ## Zoomable Timeline Omniscience over `shaders/pbr_lighting.frag`:
  ## non-loop `vec3`/`vec4` variables outside the loop + 3-column light loop.
  let lightLoop = TimelineLoopSpec(
    loopId: 1,
    parentLoopId: -1,
    label: "Light Loop (u_light_count = 3)",
    firstLine: 31,
    lastLine: 34,
    iterationCount: 3,
    perIterationValues: @[
      @[
        TimelineIterValue(line: 31, name: "i", value: "0", afterText: "0", changed: true),
        TimelineIterValue(line: 32, name: "contrib", value: "vec3(0.60,0.40,0.29)",
                          afterText: "vec3(0.60,0.40,0.29)", changed: true),
        TimelineIterValue(line: 33, name: "lo", value: "vec3(0.63,0.42,0.30)",
                          beforeText: "vec3(0.03,0.02,0.01)", afterText: "vec3(0.63,0.42,0.30)", changed: true),
      ],
      @[
        TimelineIterValue(line: 31, name: "i", value: "1", beforeText: "0", afterText: "1", changed: true),
        TimelineIterValue(line: 32, name: "contrib", value: "vec3(0.28,0.19,0.14)",
                          afterText: "vec3(0.28,0.19,0.14)", changed: true),
        TimelineIterValue(line: 33, name: "lo", value: "vec3(0.91,0.61,0.44)",
                          beforeText: "vec3(0.63,0.42,0.30)", afterText: "vec3(0.91,0.61,0.44)", changed: true),
      ],
      @[
        TimelineIterValue(line: 31, name: "i", value: "2", beforeText: "1", afterText: "2", changed: true),
        TimelineIterValue(line: 32, name: "contrib", value: "vec3(0.15,0.11,0.07)",
                          afterText: "vec3(0.15,0.11,0.07)", changed: true),
        TimelineIterValue(line: 33, name: "lo", value: "vec3(1.06,0.72,0.51)",
                          beforeText: "vec3(0.91,0.61,0.44)", afterText: "vec3(1.06,0.72,0.51)", changed: true),
      ],
    ],
    perIterationBranchState: @[tbsTaken, tbsTaken, tbsTaken],
    perIterationSummary: @["i=0 · +0.60", "i=1 · +0.28", "i=2 · +0.15"])
  let disp = pbrShaderDisplayScenario()
  var nonLoops: seq[FlowModeSourceLine] = @[]
  for ln in disp.lines:
    if ln.line notin [31, 32, 33] and ln.values.len > 0:
      nonLoops.add(ln)
  FlowTimelineScenario(
    path: PbrShaderPath,
    title: "main [fragment]",
    subtitle: "shaders/pbr_lighting.frag · px (160, 90) · 3 point lights",
    stopLine: 33,
    sourceLines: PbrShaderSourceLines,
    nonLoopLines: nonLoops,
    loops: @[lightLoop],
    defaultFocusedLoopId: 1,
    defaultZoomScale: zoomScale)
