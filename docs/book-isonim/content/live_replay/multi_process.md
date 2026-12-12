---
title: Multi-Process Sessions
description: Debug multi-process client/server topologies in separate workspace tabs with preserved per-session replay state and cross-process Value Origin chains.
order: 7
kind: how-to
persona: P2
---
# Multi-Process Session Debugging

Inspect client, server, and worker processes side by side in one CodeTracer workspace without losing your frame, zoom, or stepping position when switching tabs.

## Per-session workspace tabs

CodeTracer opens each recorded process or standalone replay in its own workspace tab with a distinct tab title and isolated per-session state.

When you switch from a graphical client session (with Visual Replay zoomed in at a picked pixel and shader) to a continuously recorded server session and switch back:

- Every session preserves its own current tick, Call Trace selection, Variable State, and Visual Replay viewport state (Live vs. History mode, preview frame rate, active frame, precision zoom window, spatial zoom, pan offset, and picked pixel).
- Switching tabs never bleeds state from one process into another.

![Multi-process workspace tab switched to a recorded server process session](/assets/img/visual_recordings/multiprocess-server-session.png)

![Multi-process graphical client session with Visual Replay zoom, frame, and pixel state preserved after switching tabs](/assets/img/visual_recordings/multiprocess-client-roundtrip.png)

## Linking processes with correlation markers

To connect an outbound request in one process to the handler that processed it in another process (for example a browser client or CLI calling a backend server), place matching correlation markers at the send and receive boundaries:

```ts
// Client side
__ct.markCorrelation("send", "outbound", requestId, { kind: "order-submit" });
```

CodeTracer pairs matching correlation IDs across recorded processes so you can inspect the sequence across services and follow [Value Origin Tracking](/core_debugging/value_origin_tracking) chains from a downstream failure back across the IPC or HTTP boundary.

## Multi-process debugging tips

- Combine `ct record --server` for the backend process ([Live HTTP Request Tracking](/live_replay/live_http_requests)) with `ct record --use-interpose` for a graphical client ([Visual Replay](/live_replay/visual_replay)).
- Use `--portable` on both recordings if you plan to hand the multi-process reproducer to another engineer.
