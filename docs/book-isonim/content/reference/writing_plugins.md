---
title: Writing Plugins
description: Reference for authoring external CodeTracer plugin packages, declaring plugin.json capabilities, and speaking the length-prefixed host protocol.
kind: reference
persona: P3
order: 11
---
# Writing Plugins

CodeTracer plugins execute out of process in a plugin host executable rather than inside CodeTracer itself. This page documents the plugin package layout, `plugin.json` manifest schema, and length-prefixed host protocol.

## Process isolation and consent model

1. A plugin package installs an external executable (or WebAssembly module) beside its `plugin.json` manifest (`ct install <name>`).
2. CodeTracer does not launch a newly installed plugin automatically. The first session that sees it prompts you to inspect its declared capabilities and trace-egress statement with `:plugins review <id>`.
3. Once granted (`:plugins grant <id>`), CodeTracer spawns the plugin host lazily when an activation event fires and terminates it when the debugging session closes.
4. Revoking consent (`:plugins disable <id>`) stops the plugin from starting in future sessions.

## Plugin package layout

A distributable plugin package contains a `plugin.json` manifest and its host executable (or WASM module):

```text
<plugin-package>/
├── plugin.json          # Package metadata, host entry, and plugin declarations
└── bin/
    └── <host-binary>    # Native executable (or WASM module for host.kind = "wasm")
```

### Manifest fields (`plugin.json`)

Top-level keys in `plugin.json`:

| Field | Required | Description |
| --- | --- | --- |
| `package` | Yes | Package identifier grouping one or more plugins that share a host binary (for example `"ct-lens"`). |
| `host` | Yes | Host descriptor containing `kind` (`"native"` or `"wasm"`) and `executable` (relative path to native binary) or `module` (relative path to `.wasm` module). |
| `plugins` | Yes | Non-empty array of plugin definitions hosted by this package. |

Each entry in `plugins[]` declares:

| Field | Required | Description |
| --- | --- | --- |
| `id` | Yes | Globally unique reverse-dotted or namespaced identifier (for example `"ct-lens.history"`). |
| `displayName` | No | Human-readable name displayed in the UI and `:plugins review` prompt (defaults from `id` if omitted). |
| `version` | Yes | Semantic version string (`MAJOR.MINOR.PATCH`). |
| `requires` | No | Compatibility constraint object (for example `{ "core": ">=1.0.0 <2.0.0" }`). |
| `capabilities` | Conditional | Declared capability list shown verbatim during `:plugins review <id>`. Native-hosted plugins (`host.kind = "native"`) must declare `"process"`; WASM plugins may omit it. |
| `activation` | No | Array of activation triggers (for example `[{ "event": "trace-opened" }]`). |
| `contributes` | No | Declared UI contributions (`pane`, `command`, `statusItem`, and their supported view kinds such as `"Tree"`, `"Table"`, `"Text"`). |
| `traceEgress` | Conditional | Consent statement (`acknowledged` + `statement`) explaining what the plugin does with recording data. **Required** whenever the plugin declares `"process"` (including all native-hosted plugins) or any other trace-egress capability. |
| `executables` | No | External binaries the plugin invokes when `process` capability is granted (for example `["git"]`). |
| `settings` | No | JSON Schema object defining configurable per-plugin settings. |

Example `plugin.json` excerpt:

```json
{
  "package": "acme-tools",
  "host": {
    "kind": "native",
    "executable": "bin/acme-plugins"
  },
  "plugins": [
    {
      "id": "acme-tools.metrics",
      "displayName": "Execution metrics",
      "version": "0.1.0",
      "requires": { "core": ">=1.0.0 <2.0.0" },
      "capabilities": ["process"],
      "traceEgress": {
        "acknowledged": true,
        "statement": "reads trace events locally on this machine; nothing leaves this workstation"
      },
      "activation": [{ "event": "trace-opened" }],
      "contributes": {
        "pane": [{ "id": "metrics", "title": "Metrics", "views": ["Table", "Text"] }]
      }
    }
  ]
}
```

## Host wire protocol

CodeTracer does **not** use stdin or stdout for plugin IPC: `stdin` is bound to `/dev/null`, and `stdout`/`stderr` are routed to the plugin's log so diagnostic output never corrupts protocol frames.

Instead, the host sets `CODETRACER_PLUGIN_CHANNEL=fds:3,4,5,6` and exchanges **4-byte big-endian unsigned length-prefixed UTF-8 JSON frames** (capped at 4 MiB per frame) across dedicated file descriptors:

| File descriptor | Direction | Traffic |
| --- | --- | --- |
| `3` (`ProtocolInFd`) | Host → Plugin | All protocol messages except `ping`. |
| `4` (`ProtocolOutFd`) | Plugin → Host | All protocol messages except `pong`. |
| `5` (`LivenessInFd`) | Host → Plugin | `ping` keepalive frames (read by a watchdog thread). |
| `6` (`LivenessOutFd`) | Plugin → Host | `pong` replies (written by the watchdog thread so liveness replies do not queue behind work frames). |

### Core message types

| Direction | Message types | Purpose |
| --- | --- | --- |
| Host → Plugin | `hello`, `activate`, `deactivate`, `settings-changed`, `shutdown` | Handshake (protocol major `1`), lifecycle control, configuration updates, and graceful exit. |
| Host → Plugin | `signal-snapshot`, `signal-batch`, `view-event`, `invoke`, `query`, `cancel`, `layer-popped`, `ping` | State delivery, UI interaction events, command invocation, cancellation, and liveness checks. |
| Plugin → Host | `hello`, `activated`, `activation-failed`, `pong` | Handshake response, activation acknowledgement, and watchdog liveness replies. |
| Plugin → Host | `view`, `view-patch`, `decorations`, `status`, `action`, `publish-batch`, `enablement`, `context`, `push-layer`, `pop-layer`, `ack`, `answer`, `rows`, `done`, `error`, `log`, `progress` | Rendering contributed panes, editor decorations, status items, modal key layers, query answers, and structured logs. Every plugin-to-host message except `hello` and `pong` includes its `plugin` ID. |

## Verifying an installed plugin

Check that CodeTracer detects your package and reports zero manifest or binary faults:

```sh
ct plugins status
```

Inside a Desktop or Terminal UI session, inspect and toggle consent with:

```text
:plugins review <plugin-id>
:plugins grant <plugin-id>
:plugins disable <plugin-id>
```

## See also

- [Managing Plugins](/core_debugging/plugins) — End-user installation and consent guide.
- [ct CLI Reference](/reference/ct_cli) — `ct plugins` and `ct install` commands.
