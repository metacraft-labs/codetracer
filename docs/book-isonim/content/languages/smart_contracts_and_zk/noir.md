---
title: Noir
order: 2
description: Record and time-travel debug Noir zero-knowledge circuits with CodeTracer.
kind: tutorial
persona: P1
---
# Noir

CodeTracer supports tracing Noir zero-knowledge circuits using the bundled [Blocksense Noir Compiler](https://github.com/blocksense-network/noir) included in the CodeTracer distribution.

:::note
Current Noir support covers standard control flow and primitive values; mutable references and full struct value serialisation are not yet supported.
:::

## Preparing a Noir project

Before tracing a Noir project, verify that it compiles and has a `Prover.toml` file containing your circuit inputs:

**Step 1:** Navigate to your Noir project directory (containing `Nargo.toml`).

**Step 2:** Generate `Prover.toml` if it does not exist yet:

```sh
nargo check
```

**Step 3:** Fill in the required inputs in `Prover.toml`.

## Running a program with ct run

`ct run` executes the Noir project and opens the resulting recording immediately in the CodeTracer UI:

```sh
ct run ./my-noir-project
```

## Recording a trace with ct record

`ct record` executes the circuit and saves the trace to disk without opening the UI:

```sh
ct record -o ./noir-trace ./my-noir-project
```

## Replaying a trace with ct replay

Open the saved trace directory in the Desktop GUI or Terminal UI:

```sh
ct replay --trace-folder=./noir-trace
```

Running bare `ct replay` opens an interactive list of recent recordings so you can pick one to inspect.
