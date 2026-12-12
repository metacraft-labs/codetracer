---
title: Elixir & Erlang
order: 10
description: Record Elixir applications and Phoenix servers on Linux with CodeTracer.
kind: tutorial
persona: P1
---
# Elixir & Erlang

CodeTracer supports Elixir 1.15 and newer, and Erlang/OTP 26 and newer.

The recorder is hosted in the
[codetracer-beam-recorder](https://github.com/metacraft-labs/codetracer-beam-recorder)
repo; `ct` finds it for you.

## How to record an Elixir program

```bash
ct run hello.exs
```

Arguments after the filename are passed through unchanged:

```bash
ct run script.exs --count 10
```

To save a recording to a specific output folder and replay it later:

```bash
ct record --lang elixir -o ./trace script.exs
ct replay -t ./trace
```

For a Mix project (`mix run` or `mix phx.server`), invoke `codetracer-beam-recorder` directly with `--source-dir` pointing at your project sources:

```bash
codetracer-beam-recorder record --out-dir ./trace --source-dir ./lib -- mix run -e 'MyApp.main()'
ct replay -t ./trace
```

## Recording a Phoenix or Plug application

Web applications are recorded as a running server. That has its own guide:
[Live requests — Elixir & Erlang](/live_replay/live_http_requests#elixir).

In short, pass a script entry point to `ct record --server`:

```bash
ct record --server --lang elixir -o ./trace server.exs
```

Or wrap `mix phx.server` directly through `codetracer-beam-recorder`:

```bash
codetracer-beam-recorder record --out-dir ./trace --source-dir ./lib -- mix phx.server
```

Then `ct replay -t ./trace` in another terminal shows requests as they
arrive.

## BEAM processes in a recording

Elixir code tends to spawn many lightweight processes. These are recorded as
*threads* within a single recording rather than as separate recordings, so
message passing between them stays visible in one place, and you can follow
work as it moves from one process to another.
