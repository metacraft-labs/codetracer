---
title: Configuration & Environment Variables
description: Reference for .codetracer/build.yaml, .codetracer/test.toml, renames.toml, tui-preferences, and supported end-user environment variables.
order: 7
kind: reference
persona: P2
---
# Configuration Files & Environment Variables

Complete reference for CodeTracer's project configuration files and supported end-user environment variables.

## `.codetracer/build.yaml`

Defines project build and test tasks read by Edit Mode (`Ctrl+Shift+B`, `:build`, `:build: <task>`). CodeTracer reloads this file on every build invocation.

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
    cwd: crates/core
```

Each entry under `tasks:` is a mapping key naming the task shown in the picker. Reserved pane verbs (`stop`, `clear`, `history`, `tasks`) are reachable only from the picker, not by `:build: <word>`.

| Key | Type | Required | Accepted values |
| --- | --- | --- | --- |
| `command` | string | Yes | Shell command executed in the project directory (or `cwd`). |
| `problemMatcher` | string | No | `nim`, `gcc`, `clang`, `rust`, `go`, `python`, `typescript`, `noir`, `generic`, or `none` (disables diagnostic scanning). Defaults to automatic built-in matcher scanning. |
| `group` | string | No | `build`, `test`, or `none`. |
| `default` | boolean | No | `true` / `false` (`yes`/`no`, `on`/`off`). Selects the task invoked by bare `:build`. |
| `cwd` | string | No | Working directory relative to the project folder. |

## `.codetracer/test.toml`

Configures `ct test run` and `ct test verify` for a repository (data-only; nothing in the file is executed):

```toml
schema = "codetracer.test.v1"

[certificate]
targets = ["tests/parser_test.nim", "tests/eval_test.nim"]
untracked = "strict"
```

| Key | Required | Description |
| --- | --- | --- |
| `schema` | Yes | Must be `"codetracer.test.v1"`. |
| `[certificate] targets` | No | Workspace-relative test paths required by `ct test verify` by default (max 1024 entries). |
| `[certificate] untracked` | No | `"reads"` (default) or `"strict"`. Overridden by `--untracked`. |

## `renames.toml` (Variable Rename List)

Optional per-trace TOML file placed inside a trace directory (or passed to `replay-server dap-server` via `--rename-list <path>`) to map minified JavaScript identifiers back to readable names:

```toml
[meta]
version = "1"
comment = "Bundle variable renames"

[[rename]]
file = "app.min.js"
scope = "global"
from = "e"
to = "items"
```

See [Browser JS/TS Apps & Rename Lists](/live_replay/browser_js_apps#variable-rename-list) for scope precedence (`global`, `function:<name>`, `block:L<line>`).

## `tui-preferences`

Stored in CodeTracer's user state directory for `codetracer-tui` per-terminal overrides:

```ini
modern-unicode=off
[terminal "kitty*"]
modern-unicode=on
```

See [Setting up your terminal](/core_debugging/terminal_setup) for all accepted terminal keys and values.

## Supported end-user environment variables

### Interface & recording selection

| Variable | Values / Format | Effect |
| --- | --- | --- |
| `CODETRACER_UI` | `gui`, `electron`, `gpui`, `tui`, `webui` | Default front-end when `--ui` is omitted. |
| `CODETRACER_PORTABLE` | `on` / `off` | Enable portable `--portable` recording by default for MCR and `rr`. |
| `CODETRACER_PYTHON_INTERPRETER` | Absolute path to a Python executable, or its name on `PATH` | Override which Python interpreter `ct record` targets. |
| `CODETRACER_PYTHON_RECORDER_PATH` | Absolute path to `codetracer-python-recorder` | Record Python with this executable instead of the recorder installed for the interpreter. |
| `CODETRACER_NATIVE_REPLAY_PATH` | Path to `ct-native-replay` | Override lookup path for the native replay collector used by `ct review`. |
| `CT_RENAME_LIST` | `0` / `off` / `false` / `no` | Disable loading `renames.toml` variable rename lists. |

### Terminal UI (`codetracer-tui`)

| Variable | Values | Effect |
| --- | --- | --- |
| `CODETRACER_TUI_GLYPHS` | `auto`, `ascii`, `basic`, `extended` | Override box-drawing and glyph tier. |
| `CODETRACER_TUI_MODERN_UNICODE` | `off`, `on`, `auto` | Control Symbols for Legacy Computing glyphs. |
| `CODETRACER_TUI_AMBIGUOUS_WIDTH` | `auto`, `narrow`, `wide` | Override CJK/ambiguous character width handling. |
| `CODETRACER_TUI_COLORS` | `auto`, `truecolor`, `256`, `16`, `mono` | Override colour palette depth (`NO_COLOR` also honoured). |
| `CODETRACER_TUI_PROBE` | `on`, `off` | Disable terminal capability probing (`--no-probe`). |
| `CODETRACER_TUI_SCREEN_READER` | `auto`, `on`, `off` | Enable accessible single-pane ASCII screen-reader mode (`ACCESSIBLE=1` also enables it). |

### LiveDiff, Agent & Testing

| Variable | Default | Effect |
| --- | --- | --- |
| `CODETRACER_AGENT_SESSION_ID` | — | Session ID attached automatically by `ct review collect` and `ct agent evidence`. |
| `CODETRACER_AGENT_TASK_ID` | — | Task ID attached by `ct agent evidence`. |
| `CODETRACER_AGENT_WORKSPACE` | — | Workspace directory used by `ct agent evidence` and `ct agent end-of-turn`. |
| `CODETRACER_REVIEW_REPO` | Workspace | Default `--repo` for `ct agent end-of-turn`. |
| `CODETRACER_REVIEW_DIFF` | — | Default `--diff` for `ct agent end-of-turn`. |
| `CODETRACER_REVIEW_DIFF_FILE` | — | Default `--diff-file` for `ct agent end-of-turn`. |
| `CODETRACER_REVIEW_RECORDINGS` | `.ct/runs` | Default `--recordings` for `ct agent end-of-turn`. |
| `CODETRACER_REVIEW_OUTPUT` | `.ct/review` | Default `--output` for `ct agent end-of-turn`. |
| `CT_TEST_SCOPE` | `auto` | Default discovery scope for `ct test discover` (`auto`, `vcs`, `walk`, `unscoped`). |
| `TEST_CERTIFICATES_DIR` | Platform state dir | Absolute path override for the local user certificate store. |
| `TEST_CERTIFICATES_SYSTEM_DIR` | Platform system dir | Absolute path override for the read-only system certificate store root. |
| `CODETRACER_CI_BASE_URL` | — | Origin URL for remote browser boundary-session MCP tools. |
| `CODETRACER_GATEWAY_TOKEN` | — | Desktop `traces:read` token used by boundary-session MCP tools. |
