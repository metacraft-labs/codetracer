---
title: Cadence (Flow)
order: 11
description: Record Cadence contracts and replay Flow transactions with codetracer-flow-recorder.
kind: tutorial
persona: P1
---
# Cadence (Flow)

CodeTracer supports time-travel debugging for Cadence smart contracts on the Flow blockchain, capturing per-statement execution state, variables, and call stacks.

## Prerequisites

- **Flow CLI** (`flow`) for running the emulator and tests
- **Go toolchain** installed on your system
- **`codetracer-flow-recorder`** installed on your `PATH`

## Recording a trace

**Step 1:** Write a Cadence contract:

```cadence
access(all) contract FlowTest {
    access(all) fun compute(): Int {
        let a: Int = 10
        let b: Int = 32
        let sumVal: Int = a + b
        let doubled: Int = sumVal * 2
        let finalResult: Int = doubled + a
        return finalResult
    }
}
```

**Step 2:** Record the trace:

```bash
codetracer-flow-recorder record FlowTest.cdc -o ./ct-traces/
```

The recorder parses the Cadence contract, executes it while capturing source locations, variable values, and call frames at each statement, and writes the trace to `./ct-traces/`.

## Replaying an on-chain transaction

To debug a Flow transaction from mainnet or testnet:

```bash
codetracer-flow-recorder replay \
    --tx-hash abc123...def \
    --access-node access.mainnet.nodes.onflow.org:9000 \
    --source-dir ./cadence/contracts/ \
    -o ./ct-traces/
```

The replayer uses the Flow emulator's fork mode to recreate historical state and re-execute the transaction with tracing enabled. Cadence contracts are stored as source code on-chain, so source is available via the Access API.

## Viewing the trace

```bash
ct replay --trace-folder ./ct-traces/
```

## Key flags

| Flag                      | Description                                           |
| ------------------------- | ----------------------------------------------------- |
| `record <file>`           | Record a Cadence source file (`.cdc`)                 |
| `replay --tx-hash <HASH>` | Replay an on-chain Flow transaction                   |
| `--access-node <URL>`     | Flow Access Node gRPC endpoint                        |
| `--source-dir <PATH>`     | Directory with Cadence source files                   |
| `-o, --out-dir <DIR>`     | Output directory (default: `./ct-traces/`)            |

## Resource tracking

Cadence uses a resource-oriented programming model where resources cannot be copied, only moved (`<-`). Traces record resource lifecycle events (creation, moves, and destruction) in the Variable State pane alongside each resource's type and UUID.
