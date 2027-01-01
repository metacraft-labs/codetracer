---
title: Recording Programs & Containers
description: Record local binaries, test suites, arguments after --, portable traces, and remote Linux or Docker containers for local replay.
order: 2
kind: how-to
persona: P2
---
# Recording Programs, Test Suites & Containers

Capture local applications, test runners, and containerised Linux processes into replayable traces without changing your build system.

## Passing program arguments with `--`

Place all `ct record` options to the left of `--` and all target-program flags to the right of `--`. Everything after `--` is forwarded verbatim to your program so flags such as `--version`, `-e`, or `--port` never collide with `ct`'s own options:

```sh
ct record -o ./traces/api-run -- ./target/debug/server --port 8080 --workers 2
ct record -o ./traces/cli-run -- ./target/debug/my_cli --version -e staging
```

## Recording test suites

Record a failing test directly instead of trying to reproduce it manually:

```sh
# Python (pytest / unittest via the Python recorder module)
python -m codetracer_python_recorder -o ./py-test-trace --pytest tests/test_billing.py -k test_refund
python -m codetracer_python_recorder -o ./py-unit-trace --unittest tests.test_billing

# Rust (compile tests first, then record the test binary)
cargo test --no-run
ct record ./target/debug/deps/billing-<hash> -- --exact test_refund

# Go
go test -c -gcflags="all=-N -l" ./pkg/billing
ct record ./billing.test -- -test.run TestRefund
```

For workspace-wide test discovery, incremental reruns, and test verification, see [Incremental Testing & CI](/core_debugging/incremental_testing).

## Debug symbols and optimisation flags

Native recorders rely on DWARF (Linux) or PDB (Windows MSVC) debug symbols to map instructions back to source lines and local variables:

- **C / C++:** Compile with `-g -O0` or `-g -Og` (`cmake -DCMAKE_BUILD_TYPE=Debug`).
- **Rust:** Use default `cargo build` (`dev` profile), or enable `debug = true` in `[profile.release]` when reproducing release-only behaviour.
- **Go:** Disable inlining and optimisations with `-gcflags="all=-N -l"`.
- **Nim:** Compile with `nim c --debugger:native`.

## What a recording can hold

A recording holds your program's data, such as the values it computed. It can also hold the environment variables the program was started with, and those can hold secrets such as tokens and passwords. CodeTracer has no command that takes them out afterwards. So start the recording without a variable that shouldn't be in it:

```sh
env -u API_TOKEN ct record -o ./traces/api-run -- ./target/debug/server --port 8080
```

The program then runs without `API_TOKEN`. In PowerShell, run `Remove-Item Env:API_TOKEN` before `ct record`. That removes the variable for the rest of the PowerShell session.

Secrets that the program reads from a file, receives over the network or prints can be in the recording as well. Give a recording only to people who may see what is in it.

## Creating portable traces (`--portable`)

By default, native recordings reference the executables and shared libraries on disk by content hash, so they replay only on a machine where those exact files remain unchanged. Pass `--portable` to embed the mapped binaries, debug symbols, and recording machine metadata into the trace container:

```sh
# Record directly as a portable trace (writes ./repro-trace/trace.ct on MCR)
ct record --portable -o ./repro-trace -- ./target/debug/server

# Or export an existing .ct file into a portable bundle
ct trace export --portable -o ./repro-portable.ct ./repro-trace/trace.ct
```

You can also enable portable recording by default in a shell or CI job with `CODETRACER_PORTABLE=on`.

## Recording in Docker containers and remote Linux hosts

When developing on macOS or Windows while targeting Linux services, record on Linux and replay locally (or over SSH in the Terminal UI):

```sh
# Inside a Linux Docker container (runtime recorder, no hardware PMU required)
docker run --rm -it \
  -v "$PWD":/work -w /work \
  my-dev-image \
  ct record -o /work/out-trace app.py

# For native binaries on a PMU-capable Linux host, add --cap-add=SYS_PTRACE and --portable:
docker run --rm -it \
  --cap-add=SYS_PTRACE \
  --security-opt seccomp=unconfined \
  -v "$PWD":/work -w /work \
  my-dev-image \
  ct record --portable -o /work/out-native -- ./target/debug/server
```

Then open `out-native` locally on macOS, Windows, or Linux with `ct replay --trace-folder=./out-native`, or inspect directly on the remote Linux host without copying files:

```sh
ssh dev-linux "ct replay --ui=tui --trace-folder=/work/out-native"
```

:::note
Standard virtualised Linux VMs (including Docker Desktop on Apple Silicon and non-vPMU cloud VMs) do not expose hardware PMU counters required by `rr`. Runtime recorders (Python, Ruby, JavaScript/TypeScript, PHP, Elixir, WASM) run inside standard containers without hardware PMU counters; native `rr` recording requires a bare-metal or vPMU-enabled Linux `x86_64` host.
:::
