---
title: Stylus
order: 7
description: Deploy, record, and replay Arbitrum Stylus contracts using ct arb commands.
kind: tutorial
persona: P1
---
# Stylus

Record and time-travel debug Arbitrum Stylus smart contracts in Rust by deploying to a local Arbitrum devnode and sending transactions through `ct arb`.

Stylus tracing runs on top of the [wazero](https://wazero.io/) WebAssembly runtime.

## Prerequisites

**Rust `wasm32` target:** Install the WebAssembly compilation target with `rustup`:

```bash
rustup target add wasm32-unknown-unknown
```
- **Foundry (`cast`):** Install Foundry from [getfoundry.sh](https://getfoundry.sh) so the `cast` command-line tool is on your `PATH`.

**Stylus CLI (`cargo-stylus`):** Install via Cargo from a `rustup` toolchain:

```bash
cargo install cargo-stylus
```

**Local Arbitrum devnode:** Clone and run `nitro-devnode`:

```bash
git clone https://github.com/OffchainLabs/nitro-devnode.git
cd nitro-devnode
./run-dev-node.sh
```
Keep the devnode running in its own terminal while you deploy and send transactions.

:::note
Make sure `cargo` comes from a `rustup` installation rather than Homebrew so `cargo-stylus` builds cleanly against the `wasm32-unknown-unknown` target.
:::

## Step 1: Deploy your Stylus contract

In a second terminal, navigate to your Stylus project directory and deploy it to the local devnode with `ct arb deploy`:

```bash
cd ./my-stylus-contract
ct arb deploy
```

Copy the deployed contract address printed by `ct arb deploy` for the next step.

## Step 2: Send transactions

In a third terminal, export the local devnet account key, RPC URL, and deployed contract address:

```bash
# Pre-funded local devnet account key
export PK=0xb6b15c8cb491557369f3c7d2c287b053eb229daa9c22138887752191c9520659

# Local devnode RPC URL
export RPC_URL=http://localhost:8547

# Address printed by ct arb deploy
export CONTRACT_ADDR="<paste-your-contract-address-here>"
```

Use `cast send` to call functions on your contract. CodeTracer records each transaction automatically:

```bash
cast send --private-key "$PK" --rpc-url "$RPC_URL" \
  "$CONTRACT_ADDR" "increment()"
```

## Step 3: Replay recorded transactions

List and open captured Stylus transaction recordings with `ct replay`:

```bash
ct replay
```

Select the recorded transaction from the list to step forward and backward through the Rust contract source, inspect variables, and examine storage updates.
