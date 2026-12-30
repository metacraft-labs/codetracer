---
title: Browser JS/TS Apps & Rename Lists
description: Instrument browser JavaScript and TypeScript applications with Vite, Webpack, esbuild, Rollup, or AOT CLI, and recover minified variable names with Variable Rename Lists.
order: 6
kind: how-to
persona: P2
---
# Browser JS/TS Apps & Variable Rename Lists

Record execution flow inside browser JavaScript and TypeScript applications, stream events into a standard `.ct` trace, and map minified identifiers back to readable names.

## 1. Vite dev server

Install the Vite plugin in your project:

```sh
npm install --save-dev @codetracer/vite-plugin
```

Register it in `vite.config.ts`:

```ts
import { defineConfig } from "vite";
import codetracer from "@codetracer/vite-plugin";

export default defineConfig({
  plugins: [
    codetracer({
      // Optional; defaults to ws://localhost:9230/ct-stream
      endpoint: "ws://localhost:9230/ct-stream",
    }),
  ],
});
```

Start your local CodeTracer stream receiver and run `vite`. Hot Module Replacement continues to work normally, re-instrumenting only edited modules.

## 2. Ahead-of-time (AOT) CLI instrumentation

For static builds or CI smoke tests, generate an instrumented output directory alongside the browser runtime bootstrap:

```sh
codetracer-js-recorder instrument ./src \
  --out ./dist-instrumented \
  --browser \
  --endpoint "ws://localhost:9230/ct-stream"
```

Include the generated bootstrap script in `index.html` before any instrumented bundle loads:

```html
<script src="./codetracer-runtime.js"></script>
```

## 3. Webpack, Rollup, and esbuild

All three bundlers wrap the same `@codetracer/instrumenter-core` visitor:

```ts
// webpack.config.js
const { CodetracerWebpackPlugin } = require("@codetracer/webpack-plugin");

// rollup.config.mjs
import codetracerRollup from "@codetracer/rollup-plugin";
export default { plugins: [codetracerRollup()] };

// build.mjs (esbuild)
import { build } from "esbuild";
import codetracerEsbuild from "@codetracer/esbuild-plugin";
await build({ plugins: [codetracerEsbuild()] });
```

## Cross-process correlation markers

The browser recorder does not monkey-patch `fetch`, `XMLHttpRequest`, or `WebSocket`. To link a browser call to a backend trace, place an explicit correlation marker at the request boundary:

```ts
__ct.markCorrelation("send", "outbound", requestId, { kind: "balance-fetch" });
```

See [Multi-Process Sessions](/live_replay/multi_process) for following correlation markers across processes.

## Variable Rename List

When a bundle ships a Source Map V3 with a populated `names` table, CodeTracer recovers original variable names automatically. When a bundle lacks a source map (or omits specific bindings), place a `renames.toml` file beside the trace folder to map minified names back to readable identifiers:

```toml
[meta]
version = "1"
comment = "Production bundle renames"

[[rename]]
file = "app.min.js"
scope = "global"
from = "e"
to = "items"

[[rename]]
file = "app.min.js"
scope = "function:chunk"
from = "t"
to = "result"

[[rename]]
file = "app.min.js"
scope = "block:L42"
from = "f"
to = "iteration_index"
```

### Lookup precedence

1. `--rename-list <path>` CLI flag on the replay server, or the DAP launch argument `renameList`.
2. A sibling `renames.toml` file inside the recording directory.
3. Source Map V3 `names[]` metadata.

Set `CT_RENAME_LIST=off` to disable rename-list loading for a session.
