---
title: JavaScript & TypeScript
description: Record JavaScript and TypeScript programs in Node.js, browser apps (Vite, Webpack, Rollup, esbuild), and Express servers with CodeTracer.
kind: tutorial
persona: P1
order: 3
---
# JavaScript & TypeScript

Record browser JavaScript/TypeScript applications cross-platform or record Node.js scripts and HTTP servers on Linux, then replay executions in CodeTracer.

## Platform scope

- **Browser JavaScript / TypeScript (Vite, Webpack, Rollup, esbuild, AOT CLI):** Cross-platform recording and replay on Linux, macOS, and Windows.
- **Node.js CLI & servers:** Recording on Linux; replay on Linux, macOS, and Windows.

## 1. Recording a browser app (recommended for frontend projects)

Install the Vite plugin (or the matching Webpack, Rollup, or esbuild plugin):

```sh
npm install --save-dev @codetracer/vite-plugin
```

Add the plugin to `vite.config.ts` and stream browser events into a `.ct` trace. For complete Vite, Webpack, Rollup, esbuild, AOT CLI, and Variable Rename List configuration, see [Browser JS/TS Apps & Rename Lists](/live_replay/browser_js_apps).

## 2. Recording a Node.js script or TypeScript entry point

Record via `ct record` on Linux:

```sh
ct record --lang javascript -o ./js-trace index.js
```

Or invoke `codetracer-js-recorder` directly with include/exclude globs:

```sh
codetracer-js-recorder record ./src/index.ts \
  --out-dir ./js-trace \
  --include "src/**" \
  --exclude "**/*.test.ts"
```

## 3. Recording an Express or Node.js HTTP server

Stream incoming HTTP requests into the Request Panel while the server runs:

```sh
ct record --server --lang javascript -o ./js-server server.js
```

See [Live HTTP Request Tracking — JavaScript](/live_replay/live_http_requests#javascript).

## 4. Replay in Desktop GUI or Terminal UI

```sh
ct replay --trace-folder=./js-trace
# Or in the terminal:
ct replay --ui=tui --trace-folder=./js-trace
```

See the [Recorder CLI Reference](/reference/recorders#codetracer-js-recorder) for all `codetracer-js-recorder` options.
