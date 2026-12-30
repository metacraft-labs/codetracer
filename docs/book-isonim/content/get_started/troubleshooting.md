---
title: Troubleshooting
description: Resolve common installation, Linux perf/ptrace, virtualised VM PMU, Docker, Windows TTD, Python venv, and headless graphics issues.
order: 6
kind: how-to
persona: P1
---
# Troubleshooting

Diagnose and resolve common setup, recording, and replay issues by symptom.

## Linux native recording: `perf_event_paranoid` or PMU error

**Symptom:** `ct record` fails with a permission error referencing `perf_event_paranoid`, `ptrace`, or missing hardware performance counters.

**Cause:** Linux restricts unprivileged `perf_event_open` and `ptrace` calls by default, or the host is a virtualised VM without vPMU pass-through.

**Fix:**

Lower `perf_event_paranoid` to `1` (or `<= 1`) and confirm `yama.ptrace_scope`:

```sh
sudo sysctl kernel.perf_event_paranoid=1
sysctl kernel.yama.ptrace_scope
```

To persist across reboots, add `kernel.perf_event_paranoid = 1` to `/etc/sysctl.d/99-codetracer.conf`.

- **Inside Docker:** Pass `--cap-add=SYS_PTRACE --security-opt seccomp=unconfined` to `docker run`.
- **Inside cloud VMs (EC2, GCP, Azure, Codespaces, Parallels, UTM, WSL2):** Check whether hardware PMU counters are exposed (`perf stat true`). If the hypervisor hides PMU counters, `rr` cannot record on that VM; record on a bare-metal or vPMU-enabled Linux host, use MCR where supported, or use the language's runtime recorder.

## Windows native recording: TTD elevation or missing symbols

**Symptom:** `ct record --backend ttd` fails to start recording on Windows, or local variables are missing during replay.

**Cause:** Native recording on Windows defaults to the Multi-Core Recorder (`--backend mcr`). Opt-in Windows Time Travel Debugging (`--backend ttd`) requires Administrator privileges to record, and typed symbol extraction requires MSVC binaries with `.pdb` files (MinGW/GNU non-PDB toolchains are not supported by TTD symbol loading).

**Fix:**

1. Use the default MCR backend (`ct record -- ./app.exe`), or launch your terminal as **Administrator** when explicitly requesting `--backend ttd`.
2. Build with the MSVC toolchain and debug symbols enabled (`.pdb` next to the `.exe`).
3. Replaying an existing `.ct` trace requires no Administrator privileges.

## Missing or optimised-out variables in C, C++, Rust, Go, or Nim

**Symptom:** Source lines step unevenly or local variables display as optimised out.

**Cause:** The binary was compiled without debug symbols or with aggressive optimisations (`-O2`, `--release`).

**Fix:** Rebuild with debug information and minimal optimisation:

- **C / C++:** `gcc -g -O0` or `g++ -g -Og` (CMake: `-DCMAKE_BUILD_TYPE=Debug`)
- **Rust:** `cargo build` (or set `debug = true` in `[profile.release]`)
- **Go:** `go build -gcflags="all=-N -l"`
- **Nim:** `nim c --debugger:native`

## Python recorder import error or wrong interpreter

**Symptom:** `ct record script.py` reports that `codetracer_python_recorder` cannot be imported even though you installed it.

**Cause:** `ct` resolved a different `python` executable than that of the virtual environment that has `codetracer_python_recorder`.

**Fix:**

Run the readiness probe to see which interpreter `ct` targets:

```sh
ct doctor python
```

Then activate the target virtual environment or point `ct` at it explicitly via `CODETRACER_PYTHON_INTERPRETER`:

```sh
CODETRACER_PYTHON_INTERPRETER=/path/to/venv/bin/python ct record script.py
```

## Visual Replay in headless or CI environments

**Symptom:** Opening or replaying a visual `.ct` trace fails to initialise a hardware OpenGL/Vulkan context.

**Fix:** Force software rendering during recording and replay:

```sh
LIBGL_ALWAYS_SOFTWARE=1 ct record --use-interpose -o /tmp/demo-trace -- ./my_app
ct trace extract-gfx -o /tmp/demo-gfx /tmp/demo-trace/trace.ct
ct gfx-replay --backend software --gfx-stream /tmp/demo-gfx --http --port 9000
```

## Terminal UI glyphs, mouse, or colours look wrong

**Symptom:** Borders appear broken, mouse clicks do not register inside `tmux`, or `Ctrl+Shift` chords are swallowed.

**Fix:** Run `ct doctor terminal` to inspect detected terminal capabilities and copy the printed `tmux` or locale remedies. See [Setting up your terminal](/core_debugging/terminal_setup) for complete per-terminal guidance.

## Collecting diagnostics for a bug report

If the issue persists, collect your version, probe output, and logs using [Logs & Diagnostics](/get_started/logs_and_diagnostics) and attach them to a [GitHub Issue](https://github.com/metacraft-labs/codetracer/issues).
