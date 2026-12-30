---
title: Edit Mode & Hot Code Reloading
description: Configure standard project builds in .codetracer/build.yaml and set up Reprobuild Hot Code Reloading (HCR) to patch code without restarting your debugging session.
order: 2
kind: how-to
persona: P2
---
# Edit Mode & Hot Code Reloading

Edit source code, run project builds, and apply Hot Code Reloading (HCR) patches inside CodeTracer without losing your debugging context.

## Toggling Edit Mode and Debug Mode

Press `Ctrl+F5` to switch between **Debug Mode** (read-only replay of the current recording) and **Edit Mode** (writable editor with build tasks and diagnostics).

When you save an edit to a file that belongs to an open recording, CodeTracer marks the trace notice as stale until you rebuild or re-record (`Ctrl+R`), and clears outdated Flow highlights before reloading modified buffers so line annotations never drift onto shifted lines.

![CodeTracer Edit Mode and Build Output pane rebuilding a modified source file](/assets/img/hcr/edit-mode-build.png)

## Configuring build tasks with `.codetracer/build.yaml`

Any project (Cargo, CMake, Make, npm, Nim, Go, Python, TypeScript, Noir) can declare build and test tasks in `.codetracer/build.yaml` at the project root. CodeTracer re-reads this file every time you invoke a build, so changes take effect immediately without restarting.

```yaml
tasks:
  build:
    command: cargo build
    problemMatcher: rust
    group: build
    default: true

  test:
    command: cargo test
    problemMatcher: rust
    group: test

  web-client:
    command: npm run build
    cwd: web
    problemMatcher: typescript
    group: build
```

### Supported `.codetracer/build.yaml` fields

Each entry under `tasks:` is a mapping key naming the task shown in the task picker (`Ctrl+Shift+B`). Avoid the reserved pane verbs `stop`, `clear`, `history`, and `tasks` as task names.

| Field | Required | Description |
| --- | --- | --- |
| `command` | Yes | Shell command executed inside the project folder (or `cwd`). |
| `problemMatcher` | No | Built-in diagnostic parser: `nim`, `gcc`, `clang`, `rust`, `go`, `python`, `typescript`, `noir`, `generic`, or `none` (disables diagnostics). Omit to let CodeTracer apply built-in matchers automatically. |
| `group` | No | `build`, `test`, or `none`. |
| `default` | No | `true` marks the task run by `:build` with no arguments. |
| `cwd` | No | Subdirectory relative to the project folder. |

If a project has no `.codetracer/build.yaml` file and the active session recorded its compile command, CodeTracer offers that inferred command as a single `default` task.

### Running and controlling builds

- **`Ctrl+Shift+B`** or **`:build:`** — opens the build task picker in the Command Palette with the default task highlighted.
- **`:build`** — runs the default task immediately.
- **`:build: <name>`** — runs the named task from `.codetracer/build.yaml`.
- **`:build <command>`** — runs a one-off shell command in the project folder.
- **`:build: stop`**, **`:build: clear`**, **`:build: history`** — stops a running build, clears the Build Output pane, or views earlier build runs.
- **`Ctrl+Shift+M`** — focuses the Problems pane; press `F8` / `Shift+F8` in Edit Mode (or `Ctrl+Alt+N` / `Ctrl+Alt+P`) to step through compiler diagnostics.

:::note
A standalone unsaved New File buffer has no project folder, so build commands are refused until you open a project folder or a saved file on disk.
:::

## Setting up Hot Code Reloading (HCR) with Reprobuild

While `.codetracer/build.yaml` drives standard edit-rebuild-re-record workflows for any build system, **live Hot Code Reloading** patches changed functions into a running, MCR-recorded native process without restarting it.

CodeTracer's production native HCR path integrates with **Reprobuild**:

1. **Build with Reprobuild HCR metadata:** Configure your project's `repro.nim` recipe so Reprobuild compiles patchable translation units with HCR-required compiler flags and tracks the build graph.
2. **Launch under MCR recording:** Start the target process under CodeTracer's Multi-Core Recorder (MCR) from process start so both pre-patch and post-patch executions share one continuous `.ct` timeline.
3. **Edit and save normally:** Modify a patchable source file on disk (from CodeTracer Edit Mode or an external editor).
4. **Automatic unit rebuild and in-process patch:** The Reprobuild HCR coordinator detects the changed translation unit, rebuilds only the affected unit, and delivers a direct patch to the in-process HCR agent.
5. **Inspect across generations:** CodeTracer records a new source generation in the trace and places a synchronised **HCR reload marker** directly on the timeline scrubber so you can compare behaviour before and after the reload inside the same session.

![Hot Code Reloading generation marker placed directly on the live timeline scrubber](/assets/img/hcr/hcr-reload-marker.png)

## Commands that a launch configuration runs

A configuration in the project's `.vscode/launch.json` can carry an `hcr` block. Its commands belong to the project, like its build tasks, and run on your computer with your rights:

| Setting | When its command runs |
| --- | --- |
| `coordinator` | When you start the configuration. CodeTracer then also starts the program that the configuration names. |
| `applyEditCommand` (with `applyEditInterpreter`, if set) | Each time you apply an edit to the running program. |
| `applyOnSave: true` | Runs `applyEditCommand` at each save of a file in the project folder too, for as long as the session is open. |

Opening a project doesn't start any of them. Read the `hcr` block of a project that you didn't write before you start its configuration.

## Language and state-migration notes

- **Native (C, C++, Nim) via Reprobuild + MCR:** Supports function-level hot patching across code generations while keeping live heap state intact. Structural layout changes to existing live structs or global memory require a full restart (`Ctrl+R`).
- **Dynamic runtimes (Python, JavaScript, Ruby):** Reloaded module generations are tracked in the trace's source views so Flow and stepping stay aligned with the version that executed at each tick.
- **Standard build systems without Reprobuild:** Use `.codetracer/build.yaml` for fast rebuilds in the Build Output pane, then press `Ctrl+R` to re-record cleanly.

See the [Configuration Reference](/reference/configuration) for full `.codetracer/build.yaml` validation rules.
