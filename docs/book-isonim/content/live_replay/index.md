---
title: Overview
description: Debug running interactive applications with Edit Mode and Hot Code Reloading, Terminal Output Replay, Visual Replay, Live HTTP Requests, and multi-process sessions.
order: 1
kind: explanation
persona: P2
---
# Live Replay & Hot Code Reloading

Debug interactive terminal UIs, graphical applications, web servers, and multi-process systems while they run — and edit code without losing your place.

## Workflows in this section

- **[Edit Mode & Hot Code Reloading](/live_replay/hot_code_reloading):** Configure standard project build tasks in `.codetracer/build.yaml` (Cargo, CMake, Make, npm, Nim, Go, Python, TypeScript) or connect Reprobuild HCR for live in-process patching with generation markers on the timeline.
- **[Terminal Output Replay](/live_replay/terminal_output_replay):** Switch between Line and Screen views, scrub recorded PTY frames with the 2-row 3-scrubber deck (Coarse, Fine, Precision), inspect the Raw ANSI byte-event track, and trace any rendered screen cell back to its source line via Cell History.
- **[Visual Replay for Graphical Apps](/live_replay/visual_replay):** Record OpenGL/Vulkan calls with `ct record --use-interpose`, watch the Live 1 FPS preview, zoom and pan with aspect-ratio letterboxing, pick pixels, and inspect Pixel History and GLSL shaders.
- **[Live HTTP Request Tracking](/live_replay/live_http_requests):** Stream incoming HTTP requests from Python, Ruby, PHP, Elixir, JavaScript, and native servers and jump directly into any request handler.
- **[Browser JS/TS Apps](/live_replay/browser_js_apps):** Instrument browser applications and map minified variable names with Variable Rename Lists.
- **[Multi-Process Sessions](/live_replay/multi_process):** Switch cleanly between client and server session tabs with preserved per-session replay state and cross-process Value Origin chains.
