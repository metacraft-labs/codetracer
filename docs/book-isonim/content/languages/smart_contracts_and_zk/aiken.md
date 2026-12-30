---
title: Aiken (Cardano)
order: 10
description: Record a simulation of Aiken source code and check the budget of Cardano transactions with codetracer-cardano-recorder.
kind: tutorial
persona: P1
---
# Aiken (Cardano)

CodeTracer can record Aiken programs by simulating their source code, and can check the execution budget of a Cardano transaction.

## Prerequisites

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

The trace files are written to `./ct-traces/`.

The recorder reads the Aiken source and works through it with an interpreter of its own. It does not compile the program or run the compiled code, so the recording is a simulation of the source, not what the chain would execute. Its steps carry the lines and variables of your Aiken file, with these limits:

- Whole numbers are held in 64 bits.
- Hash functions such as `blake2b_256`, `sha2_256` and `sha3_256` return zeros.
- `verify_ed25519_signature` always returns true.
- The recording holds no execution budget (CPU and memory units).

## Checking an on-chain transaction

To check a transaction on the Cardano mainnet that invoked a validator script:

```bash
codetracer-cardano-recorder replay --live --tx-hash <HASH>
```

The replayer reads the transaction from the chain through Koios, which needs no API key, rebuilds the applied UPLC (Untyped Plutus Core) program and steps it through the chain's CEK machine. It prints the execution budget of each script beside the one the transaction declares. It does not write a recording yet, so there is nothing to open in CodeTracer.

## Viewing the trace

```bash
ct replay --trace-folder ./ct-traces/
```

## Key flags

| Flag                      | Description                                                                                                          |
| ------------------------- | -------------------------------------------------------------------------------------------------------------------- |
| `record <file>`           | Record an Aiken source file (`.ak`)                                                                                  |
| `replay --tx-hash <HASH>` | Compare the budget of a mainnet transaction; writes no recording                                                     |
| `--live`                  | With `replay`: read the transaction from the chain; without it, only the examples in the recorder's source are found |
| `-o, --out-dir <DIR>`     | With `record`: output directory (default: `./ct-traces/`)                                                            |
