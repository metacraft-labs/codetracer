---
title: Aiken (Cardano)
order: 10
description: Record Aiken validators and replay Cardano transactions with codetracer-cardano-recorder.
kind: tutorial
persona: P1
---
# Aiken (Cardano)

CodeTracer supports time-travel debugging for Aiken smart contracts on Cardano, recording evaluation steps and mapping execution back to your Aiken source code.

## Prerequisites

- **Aiken CLI** (`aiken`) for compiling validators
- **`codetracer-cardano-recorder`** installed on your `PATH`

## Recording a trace

**Step 1:** Create an Aiken project with a test function:

```aiken
// validators/example.ak

test test_flow() {
  let a = 10
  let b = 32
  let sum_val = a + b
  expect sum_val == 42
  let doubled = sum_val * 2
  let final_result = doubled + a
  final_result == 94
}
```

**Step 2:** Record the trace:

```bash
codetracer-cardano-recorder record validators/example.ak -o ./ct-traces/
```

The recorder compiles the Aiken source via `aiken build`, executes the test function while capturing state and execution budget at each step, maps execution back to Aiken source locations, and writes the trace files to `./ct-traces/`.

## Replaying an on-chain transaction

To debug a Cardano transaction that invoked a validator script:

```bash
codetracer-cardano-recorder replay \
    --tx-hash abc123...def456 \
    --blockfrost-key your-api-key \
    -o ./ct-traces/
```

The replayer fetches the transaction via Blockfrost, extracts the validator script and its datum, redeemer, and context arguments, and records the re-executed validator.

:::note
On-chain scripts are compiled bytecode. For source-level mapping, keep your original Aiken project source available alongside the replay.
:::

## Viewing the trace

```bash
ct replay --trace-folder ./ct-traces/
```

## Key flags

| Flag                      | Description                                           |
| ------------------------- | ----------------------------------------------------- |
| `record <file>`           | Record an Aiken source file (`.ak`)                   |
| `replay --tx-hash <HASH>` | Replay an on-chain Cardano transaction                |
| `--blockfrost-key <KEY>`  | Blockfrost API key (or `BLOCKFROST_API_KEY` env var)  |
| `-o, --out-dir <DIR>`     | Output directory (default: `./ct-traces/`)            |

## Execution budget

The trace records Cardano CPU and memory budget usage at every step in the CodeTracer Variable State pane so you can spot which parts of a validator consume the most resources.
