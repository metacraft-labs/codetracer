---
title: 2-Minute Quickstart
description: Record your first program in Python, JavaScript/TypeScript, Rust, C/C++, Go, Ruby, or Nim, then step backward in the Desktop GUI or Terminal UI.
kind: tutorial
persona: P1
order: 4
---
# 2-Minute Quickstart

Record a short program in your language, open the trace, step backward to inspect a variable change, and trace a value back to its origin.

## 1. Record a program in your language

Pick the snippet for your stack. Use `--` to separate `ct record` options from arguments passed to your program.

:::note
Python, Ruby, Go, Node.js, and Linux `rr` native recording run on Linux (directly, inside a Linux container, or over SSH). Browser JavaScript/TypeScript and WebAssembly record cross-platform, and portable `.ct` traces replay locally on Linux, macOS, and Windows. See the [Supported Languages & Platform Matrix](/get_started/supported_languages). `ct record` from the Linux package cannot record JavaScript/TypeScript or native programs (C, C++, Rust, Go, Nim) yet.
:::

### Python (Linux)

With `codetracer_python_recorder` in your active virtual environment, record a script or `pytest` run. The recorder that is on PyPI today is too old for this version of CodeTracer. Python recording needs a newer one, which comes with the next release.

```sh
ct doctor python
ct record -o ./my-trace app.py
# Or record a pytest test directly:
python -m codetracer_python_recorder -o ./my-trace --pytest tests/test_checkout.py
```

### JavaScript / TypeScript

Record a Node.js script on Linux (or instrument a Vite browser app cross-platform — see [Browser JS/TS Apps](/live_replay/browser_js_apps)):

```sh
ct record --lang javascript -o ./my-trace index.js
```

### Rust

Build in debug mode (so DWARF or PDB symbols are present) and record the binary:

```sh
cargo build
ct record -o ./my-trace -- ./target/debug/my_app --port 8080
```

### C / C++

Compile with `-g` and minimal optimisation (`-O0` or `-Og`), then record the executable:

```sh
gcc -g -O0 main.c -o ./main
ct record -o ./my-trace -- ./main
```

### Go (Linux)

Build without optimisations or inlining and record the binary:

```sh
go build -gcflags="all=-N -l" -o ./main ./cmd/main
ct record -o ./my-trace -- ./main
```

### Ruby (Linux)

Record a Ruby script:

```sh
ct record -o ./my-trace main.rb
```

### Nim

Compile with native debug information and record:

```sh
nim c --debugger:native main.nim
ct record -o ./my-trace -- ./main
```

:::tip
To record and immediately open the Desktop GUI in one step, run `ct run <program>` (for example `ct run app.py` or `ct run ./main`).
:::

## 2. Open the recording in Desktop GUI or Terminal UI

Open the trace in the Desktop GUI (or run bare `ct replay` to choose from recent traces):

```sh
ct replay --trace-folder=./my-trace
```

Open the same trace in the Terminal UI (ideal over SSH or inside `tmux`):

```sh
ct replay --ui=tui --trace-folder=./my-trace
```

Serve the replay over HTTP to a local or remote browser tab:

```sh
ct replay --ui=webui --trace-folder=./my-trace
```

## 3. Step through time and inspect values

Once the recording opens:

1. **Read inline Flow values:** Executed lines show concrete variable values inline, and compound conditions highlight which clauses evaluated true or false.
2. **Step forward and backward:** Press `F10` (`n`) to step over forward, `Shift+F10` (`p`) to reverse step over, `F11` (`s`) to step into, and `Shift+F11` (`b`) to reverse step into.
3. **Scrub loops and calls:** Use the Call Trace pane (`Alt+C`) to jump directly to any function invocation, or step through loop iterations with the loop controls.
4. **Trace a value to its origin:** Place the cursor on a variable in the editor (or select it in the Variable State pane) and press `Ctrl+Shift+O` (`o` in read-only Debug mode) to walk backward to the assignment, parameter, or computation that produced it.
5. **Jump from output to code:** Click any line in the Terminal Output pane to jump straight to the tick where that text was written.

![Per-condition branch highlighting and inline Flow values in the CodeTracer Desktop GUI](/assets/img/core/flow-condition-highlights.png)

## 4. Query a recording headlessly (optional)

Inspect any recorded trace without opening a window using the installed `session-manager` binary:

```sh
session-manager trace origin ./my-trace --variable total --format text
```

## Next steps

- Follow a full language guide in [Languages](/languages).
- Explore [Omniscience & Flow](/core_debugging/omniscience_and_flow), [Value Origin Tracking](/core_debugging/value_origin_tracking), and [Tracepoints](/core_debugging/tracepoints).
- Working with live TUI/GUI apps or Hot Code Reloading? Jump to [Live Replay & HCR](/live_replay).
- Reviewing diffs with runtime overlays? Read the [LiveDiff overview](/live_diff).
