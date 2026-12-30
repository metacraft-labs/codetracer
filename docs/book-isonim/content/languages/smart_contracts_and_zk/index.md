---
title: Smart Contracts & ZK Overview
description: Time-travel debugging guides for smart-contract virtual machines and zero-knowledge circuit languages including Noir, Solidity, Cairo, Move, Solana, Stylus, Circom, and more.
order: 1
kind: explanation
persona: P1
---
# Smart Contracts & Zero-Knowledge

CodeTracer provides dedicated recorders for zero-knowledge circuit languages, EVM/Move/Solana virtual machines, and alt-L1 smart-contract runtimes. Each recorder outputs standard CodeTracer traces you can replay with Omniscience, Call Trace, Variable State, Tracepoints, Value Origin Tracking, and LiveDiff.

## Zero-Knowledge circuits and provable VMs

- **[Noir](/languages/smart_contracts_and_zk/noir)** — Built-in `ct record` support for `Nargo.toml` projects.
- **[Cairo (StarkNet)](/languages/smart_contracts_and_zk/cairo)** — `codetracer-cairo-recorder` for standalone Cairo, `snforge` traces, and StarkNet transaction replay.
- **[Circom](/languages/smart_contracts_and_zk/circom)** — `codetracer-circom-recorder` for witness-generation debugging.
- **[Leo (Aleo)](/languages/smart_contracts_and_zk/leo)** — `codetracer-leo-recorder` for Leo programs and Aleo transactions.
- **[Miden VM](/languages/smart_contracts_and_zk/miden)** — `codetracer-miden-recorder` for MASM programs and MockChain contracts.

## Smart-contract ecosystems

- **[Solidity (EVM)](/languages/smart_contracts_and_zk/solidity)** — `codetracer-evm-recorder` for EVM contract execution.
- **[Move (Sui & Aptos)](/languages/smart_contracts_and_zk/move)** — `codetracer-move-recorder` for Sui and Aptos transaction replay.
- **[Solana (SBF)](/languages/smart_contracts_and_zk/solana)** — `codetracer-solana-recorder` for SBF programs and Anchor IDL decoding.
- **[Arbitrum Stylus](/languages/smart_contracts_and_zk/stylus)** — `ct arb record` / `ct arb replay` / `ct arb explorer`.
- **[Sway (FuelVM)](/languages/smart_contracts_and_zk/sway)** — `codetracer-fuel-recorder` for Sway projects and Fuel transactions.
- **[Aiken (Cardano)](/languages/smart_contracts_and_zk/aiken)** — `codetracer-cardano-recorder` records a simulation of Aiken source code.
- **[Cadence (Flow)](/languages/smart_contracts_and_zk/cadence)** — `codetracer-flow-recorder` for Flow Cadence contracts.
- **[PolkaVM (ink!)](/languages/smart_contracts_and_zk/polkavm)** — `codetracer-polkavm-recorder` for PolkaVM and ink! contracts.
- **[Tolk (TON)](/languages/smart_contracts_and_zk/tolk)** — `codetracer-ton-recorder` for Tolk/FunC contracts and `@ton/sandbox`.

See the [Recorder CLI Reference](/reference/recorders) for complete command flags for every recorder binary.
