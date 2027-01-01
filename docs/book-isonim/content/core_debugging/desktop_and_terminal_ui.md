---
title: Desktop GUI, Terminal UI & CLI
description: Use CodeTracer across the Desktop GUI, Terminal UI (--ui=tui), Served Web UI (--ui=webui / ct host), and command-line workflows.
order: 9
kind: how-to
persona: P2
---
# Desktop GUI, Terminal UI & CLI Workflows

Work with the same trace containers across the Desktop GUI, Terminal UI, browser-served Web UI, and command-line tools.

## Launching from the CLI

`ct` is the single entry point for recording and opening traces:

```sh
# Open the Desktop GUI startup screen (recent traces + Open local trace)
ct

# Record and immediately open the trace in the Desktop GUI
ct run app.py

# Record without opening a UI
ct record -o ./my-trace -- ./my_binary --flag

# Open the interactive recent-traces picker in the Desktop GUI
ct replay

# Open a specific trace folder or UUIDv7 recording ID (8+ char prefix accepted)
ct replay --trace-folder=./my-trace
ct replay --id=01a016ab
```

## Switching front-ends with `--ui`

Select which interface opens a trace via `--ui=<value>`, the `CODETRACER_UI` environment variable, or the `ui` setting in your CodeTracer configuration:

| Flag value | Front-end | Notes |
| --- | --- | --- |
| `--ui=gui` | Default desktop UI (currently Electron) | Standard desktop workspace with dockable panes. |
| `--ui=electron` | Electron desktop application | Explicit Electron desktop host. |
| `--ui=gpui` | GPUI native desktop front-end | Native desktop component (hands off to the installed GPUI binary). |
| `--ui=tui` | Terminal UI (`codetracer-tui`) | Full keyboard/mouse replay inside your terminal, over SSH, or inside `tmux`. |
| `--ui=webui` | Served Web UI (equivalent to `ct host`) | Serves the replay workspace over HTTP to a browser tab. |

## Desktop GUI workspace

The Desktop GUI arranges your debugging session into dockable, resizable panes:

- **Source Code Editor:** Displays source files with Omniscience inline values, per-condition branch highlights, and tracepoint/breakpoint gutters.
- **Filesystem:** Tree view of recorded project files.
- **Call Trace (`Alt+C`):** Hierarchical call tree with Smart Collapse.
- **Variable State:** Scoped locals, value history, hex/dec toggle (`x`), and Value Origin (`Ctrl+Shift+O`).
- **Scratchpad:** Side-by-side pinned snapshots for comparing state across ticks.
- **Event Log (`Alt+E`):** Chronological stream of I/O, errors, network calls, and tracepoint messages.
- **Terminal Output:** Line and Screen views with the 2-row 3-scrubber precision timeline ([Terminal Output Replay](/live_replay/terminal_output_replay)).
- **Visual Replay panes:** Frame Viewer, Pixel History, and Shader Debug open automatically for visual `.ct` traces ([Visual Replay](/live_replay/visual_replay)).
- **VCS, Build Output, and Agent Activity:** Used for Edit Mode builds, [Hot Code Reloading](/live_replay/hot_code_reloading), and [LiveDiff](/live_diff) reviews.

Switch between **Light** and **Dark** themes or choose a **CUA**, **Vim**, **Emacs**, or **Kakoune** base keymap in Preferences (`Ctrl+,`). See [Keyboard Shortcuts](/reference/keyboard_shortcuts).

## Terminal UI (`ct replay --ui=tui`)

Launch the Terminal UI over SSH, inside `tmux`, or on any terminal:

```sh
ct replay --ui=tui --trace-folder=./my-trace
```

The Terminal UI adapts automatically to your terminal's Unicode width tables, 24-bit colour, mouse reporting, clipboard (OSC 52), Kitty/Sixel/Unicode graphics tiers, and screen-reader mode (`--screen-reader=on` or `ACCESSIBLE=1`). Run `ct doctor terminal` or read [Setting up your terminal](/core_debugging/terminal_setup) to check or tune capabilities.

## Agent Harbor sessions

The terminal UI and the GPUI window show the coding-agent sessions of the Agent Harbor server CodeTracer follows: an item in the top bar opens the session list, and a session you choose opens as a tab. CodeTracer follows the server named by `CODETRACER_AGENT_HARBOR_URL` (with `CODETRACER_AGENT_HARBOR_API_KEY`), else the `agentHarbor.baseUrl` of your CodeTracer configuration, else the Agent Harbor server running on this machine. When none is found, nothing of Agent Harbor is shown.

A window opened on a project folder (`ct edit <folder>`) contacts that server too, so you can manage sessions without opening a recording. The folder opens first, and the editor works while the server is being reached; closing a session's tab returns to the editor with your unsaved changes as they were.

## Served Web UI (`ct host` / `--ui=webui`)

Serve a recording on a remote machine or local port and inspect it from any browser:

```sh
ct host --trace-path=/path/to/demo.ct
# Equivalent via --ui:
ct replay --ui=webui --trace-folder=/path/to/demo.ct
```

## Sharing recordings (`ct upload` / `ct download`)

Upload a portable recording to share a link with teammates, or download a shared recording by ID:

```sh
ct login
ct upload -t ./my-trace
ct download https://ide.codetracer.com/<org-slug>/<artifact-id>
```

A recording holds your program's data, and it can hold environment variables, tokens and passwords included. Everyone who can open the recording can read them. See [What a recording can hold](/core_debugging/recording_programs#what-a-recording-can-hold) before you share one. `ct upload --encrypt` encrypts the recording on your computer with a password that is never sent to the service.

For offline sharing with no cloud service involved, export a self-contained `.ct` file using `ct trace export --portable` ([Recording Backends & Overhead](/core_debugging/backends_and_overhead)).
