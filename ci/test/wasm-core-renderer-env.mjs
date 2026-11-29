// wasm-core-renderer-env.mjs <wasm-panes-dir> — the WebAssembly ViewModel
// core boots in the two pages that load it: a browser page, and the desktop
// app's Electron renderer, which runs with Node integration.
//
// The core is linked for the web (`ci/lib/web-core-build.sh`,
// `-sENVIRONMENT=web`). Emscripten's runtime check refuses a web build that
// finds Node (`process.versions.node`): "not compiled for this environment".
// Electron's renderer has Node, so a core that runs that check left the
// desktop's Variables, Call Trace and Event Log panes empty. Emscripten
// 4.0.12 (the dev shell's) excluded Electron's renderer from the check
// (`process.type != 'renderer'`); 4.0.21 (the build's, from reprobuild's
// pinned nixpkgs) does not. The build therefore loads the core with `process`
// hidden from it (web-core-build.sh), and this checks the core it SHIPS.
//
// No mocks of the core: the real core_wasm.js and core_wasm.wasm, evaluated
// in a fresh V8 context with Node's real WebAssembly. The one stand-in is the
// page: each context carries the globals a page gives a classic script — a
// `window` and a `document` naming the script — and the renderer's context
// also Electron's `process` (`versions.node`, `versions.electron`,
// `type: 'renderer'`). That is the property under test, not a mock of
// behaviour: the check reads exactly those globals.
//
// Exit 0 when the core boots in both contexts, 1 when it does not, 2 when the
// files are missing.

import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const dir = process.argv[2];
if (!dir) {
  console.error("usage: wasm-core-renderer-env.mjs <wasm-panes-dir>");
  process.exit(2);
}
const gluePath = path.join(dir, "core_wasm.js");
const wasmPath = path.join(dir, "core_wasm.wasm");
for (const p of [gluePath, wasmPath]) {
  if (!fs.existsSync(p)) {
    console.error(`ERROR: ${p} is missing; build the core first (ci/lib/web-core-build.sh).`);
    process.exit(2);
  }
}
const glue = fs.readFileSync(gluePath, "utf8");
const wasm = fs.readFileSync(wasmPath);

function pageContext(electronRenderer) {
  const page = {
    console, setTimeout, clearTimeout, setInterval, clearInterval, queueMicrotask,
    TextDecoder, TextEncoder, WebAssembly, URL, Promise, performance,
    navigator: { userAgent: electronRenderer ? "Mozilla/5.0 Electron/41.3.0" : "Mozilla/5.0" },
    location: { href: `file://${dir}/index.html` },
    document: { currentScript: { src: `file://${gluePath}` } },
  };
  page.window = page;
  page.self = page;
  if (electronRenderer) {
    page.process = {
      versions: { node: process.versions.node, electron: "41.3.0" },
      type: "renderer",
      platform: process.platform,
      env: {},
    };
  }
  return vm.createContext(page);
}

async function boot(name, electronRenderer) {
  const context = pageContext(electronRenderer);
  try {
    vm.runInContext(glue, context, { filename: gluePath });
    if (typeof context.ctwModule !== "function") {
      throw new Error("core_wasm.js defined no ctwModule factory on the page");
    }
    const core = await context.ctwModule({
      wasmBinary: wasm,
      noInitialRun: true,
      locateFile: (f) => path.join(dir, f),
      print: () => {},
      printErr: () => {},
    });
    if (typeof core._ctwBoot !== "function") {
      throw new Error("the instantiated core exports no _ctwBoot");
    }
    console.log(`  [OK] ${name}: the core boots`);
    return true;
  } catch (e) {
    console.log(`  [FAILED] ${name}: ${e && e.message ? e.message : e}`);
    return false;
  }
}

console.log(`the WebAssembly core at ${dir}`);
// The check exists in this build: without it the renderer case passes
// vacuously, whatever the build does.
const checked = glue.includes("not compiled for this environment");
console.log(`  [${checked ? "OK" : "--"}] the core carries emscripten's environment check: ${checked}`);
const web = await boot("a browser page", false);
const electron = await boot("Electron's renderer (Node integration)", true);
process.exit(web && electron ? 0 : 1);
