---
title: Go
description: Record and time-travel debug Go executables and go test suites on Linux with CodeTracer.
order: 6
kind: tutorial
persona: P1
---
# Go

Record compiled Go binaries and `go test` suites with unoptimised debug symbols, then step forward and backward through execution in CodeTracer.

## Platform scope

- **Linux (`x86_64`):** Supported via native recording (`rr` and MCR).
- **Windows (`x86_64`):** Partial native support.
- **macOS:** Record on a Linux host or container with `--portable` and replay locally on macOS (or attach over SSH via `ct replay --ui=tui`).

## 1. Build without inlining or optimisations

Disable Go compiler optimisations and inlining so every local variable and source line stays intact during replay:

```sh
go build -gcflags="all=-N -l" -o ./my_service ./cmd/my_service
```

To record a failing `go test` package:

```sh
go test -c -gcflags="all=-N -l" ./pkg/orders
```

## 2. Record the binary

```sh
# Application binary
ct record -o ./go-trace -- ./my_service --addr :8080

# Compiled test binary
ct record -o ./go-test-trace -- ./orders.test -test.run TestCheckout
```

Add `--portable` to bundle the executable and symbols for replay on another workstation:

```sh
ct record --portable -o ./go-repro -- ./my_service
```

## 3. Replay and inspect

```sh
ct replay --trace-folder=./go-trace
```

Use the Call Trace (`Alt+C`), Variable State pane, and [Omniscience & Flow](/core_debugging/omniscience_and_flow) overlays to step backward from panics or failed test assertions. You can also configure a Go build task in `.codetracer/build.yaml` with `problemMatcher: go` ([Edit Mode & Hot Code Reloading](/live_replay/hot_code_reloading)).
