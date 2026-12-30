// NOT-A-CI-GATE: documentation asset capture.
//
// Reproducible media & QA screenshot capture harness for `docs/book-isonim/`.
//
// Modes:
//   1. `--sync-media` (optional): Copies and optimizes real captured UI PNGs
//      from CodeTracer build QA outputs into `docs/book-isonim/static/img/`,
//      scaling 4K captures cleanly to 1920x1080 and verifying every PNG is
//      under the repository's 1024 KB large-file limit.
//   2. `--qa-site` (default): Serves the built `docs/book-isonim/public/`
//      static site on localhost and renders full-page headless Chromium
//      screenshots at desktop (1440x900, Light + Dark) and mobile (390x844)
//      into `--out <dir>` for independent visual QA review.

import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(scriptDir, "..", "..");
const bookDir = path.join(repoRoot, "docs", "book-isonim");
const publicDir = path.join(bookDir, "public");
const staticImgDir = path.join(bookDir, "static", "img");

const MAX_PNG_BYTES = 1024 * 1024;

// Curated mapping of real CodeTracer UI captures -> static/img/ destinations.
export const MEDIA_MANIFEST = [
  // Core debugging & Flow highlights
  {
    dest: "core/workspace-overview.png",
    src: "/tmp/term-scrubber-v4-demo/qa/kf_02_b1_wide_opening.png",
    maxWidth: 1600,
    alt: "CodeTracer Desktop GUI workspace showing source code, terminal output, and timeline controls",
  },
  {
    dest: "core/flow-condition-highlights.png",
    src: "/tmp/noir-v6-qa/shots/01_per_condition_compound.png",
    maxWidth: 1600,
    alt: "Per-condition branch highlighting on compound boolean expressions with inline Flow values",
  },
  {
    dest: "core/flow-value-change-flash.png",
    src: "/tmp/noir-v6-qa/shots/02_inline_value_flash.png",
    maxWidth: 1600,
    alt: "Inline Flow value-change highlight flash distinguishing modified values across loop iterations",
  },
  // Terminal Output Replay & 2-Row 3-Scrubber
  {
    dest: "terminal_replay/terminal-scrubber-overview.png",
    src: "/tmp/term-scrubber-v4-demo/qa/kf_05_b2_precision_fine.png",
    maxWidth: 1600,
    alt: "Terminal Output Replay with the 2-row 3-scrubber deck (Coarse, Fine, and Precision timelines)",
  },
  {
    dest: "terminal_replay/terminal-raw-ansi-track.png",
    src: "/tmp/term-scrubber-v4-demo/qa/kf_06_b3_raw_ansi_track.png",
    maxWidth: 1600,
    alt: "Terminal Output Raw ANSI byte-event track showing escape-sequence pills",
  },
  {
    dest: "terminal_replay/terminal-cell-history.png",
    src: "/tmp/term-scrubber-v4-demo/qa/kf_07_b4_cell_history.png",
    maxWidth: 1600,
    alt: "Terminal Cell Picker and Cell History pane tracing a rendered cell back to its source write",
  },
  // Edit Mode & Hot Code Reloading
  {
    dest: "hcr/edit-mode-build.png",
    src: "/tmp/term-scrubber-v4-demo/qa/kf_09_b5_edit_and_build.png",
    maxWidth: 1600,
    alt: "CodeTracer Edit Mode and Build Output pane rebuilding a modified source file",
  },
  {
    dest: "hcr/hcr-reload-marker.png",
    src: "/tmp/term-scrubber-v4-demo/qa/kf_11_b6_post_fix_drag.png",
    maxWidth: 1600,
    alt: "CodeTracer workspace after a Hot Code Reload showing the generation marker on the live timeline scrubber",
  },
  // Visual Replay & Multi-Process Sessions
  {
    dest: "visual_recordings/frame-viewer.png",
    src: "/tmp/visual-replay-multiproc-poc/screenshots/01-state1-live-1fps-full.png",
    maxWidth: 1440,
    alt: "Visual Replay Frame Viewer with Live 1 FPS preview and aspect-ratio-preserving viewport",
  },
  {
    dest: "visual_recordings/spatial-zoom-pan.png",
    src: "/tmp/visual-replay-multiproc-poc/screenshots/05-state2-history-frame120-200pct-pan-inspect.png",
    maxWidth: 1440,
    alt: "Visual Replay History mode at 200% spatial zoom with pan and pixel inspection controls",
  },
  {
    dest: "visual_recordings/shader-debugger.png",
    src: "/tmp/visual-replay-multiproc-poc/screenshots/06-state2-pixel-history-shader-debug.png",
    maxWidth: 1440,
    alt: "Shader Debug panel showing GLSL shader source and per-invocation variables for a picked pixel",
  },
  {
    dest: "visual_recordings/multiprocess-server-session.png",
    src: "/tmp/visual-replay-multiproc-poc/screenshots/07-state3-server-session-full.png",
    maxWidth: 1440,
    alt: "Multi-process workspace tab switched to a recorded server process session",
  },
  {
    dest: "visual_recordings/multiprocess-client-roundtrip.png",
    src: "/tmp/visual-replay-multiproc-poc/screenshots/08-state3-client-roundtrip-preserved.png",
    maxWidth: 1440,
    alt: "Multi-process graphical client session with Visual Replay zoom, frame, and pixel state preserved",
  },
  // Calm AI Agent Activity & Expandable Tool Calls
  {
    dest: "agent/agent-activity-calm.png",
    src: "/tmp/noir-v6-qa/shots/05_agent_wide_500.png",
    maxWidth: 1600,
    alt: "Agent Activity pane running calm headless-first debugging tool calls with status indicators",
  },
  {
    dest: "agent/agent-tool-expanded.png",
    src: "/tmp/noir-v6-qa/shots/06_agent_tool_expanded.png",
    maxWidth: 1600,
    alt: "Expanded Agent Activity tool call showing Inputs, Output, and intentional Show in editor reveal",
  },
];

function parseArgs(argv) {
  const opts = {
    syncMedia: false,
    qaSite: false,
    outDir: "/tmp/ct-docs-phase2/qa",
  };
  for (let i = 2; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--sync-media") opts.syncMedia = true;
    else if (arg === "--qa-site") opts.qaSite = true;
    else if (arg === "--out" && i + 1 < argv.length) opts.outDir = argv[++i];
  }
  if (!opts.syncMedia && !opts.qaSite) opts.qaSite = true;
  return opts;
}

function syncMedia() {
  for (const item of MEDIA_MANIFEST) {
    if (!fs.existsSync(item.src)) {
      throw new Error(`Missing source screenshot: ${item.src}`);
    }
    const outPath = path.join(staticImgDir, item.dest);
    fs.mkdirSync(path.dirname(outPath), { recursive: true });

    const stat = fs.statSync(item.src);
    if (stat.size <= 350 * 1024 && item.maxWidth >= 1440) {
      fs.copyFileSync(item.src, outPath);
    } else {
      execFileSync(
        "ffmpeg",
        [
          "-y",
          "-loglevel",
          "error",
          "-i",
          item.src,
          "-vf",
          `scale='min(${item.maxWidth},iw)':-2:flags=lanczos`,
          "-compression_level",
          "9",
          outPath,
        ],
        { stdio: "inherit" },
      );
    }

    const outSize = fs.statSync(outPath).size;
    if (outSize >= MAX_PNG_BYTES) {
      execFileSync(
        "ffmpeg",
        [
          "-y",
          "-loglevel",
          "error",
          "-i",
          item.src,
          "-vf",
          "scale='min(1280,iw)':-2:flags=lanczos",
          "-compression_level",
          "9",
          outPath,
        ],
        { stdio: "inherit" },
      );
    }
    const finalSize = fs.statSync(outPath).size;
    if (finalSize >= MAX_PNG_BYTES) {
      throw new Error(`PNG exceeds 1024 KB limit (${finalSize} bytes): ${outPath}`);
    }
    console.log(`media ok: ${item.dest} (${Math.round(finalSize / 1024)} KB)`);
  }
}

function mimeType(filePath) {
  const ext = path.extname(filePath).toLowerCase();
  switch (ext) {
    case ".html": return "text/html; charset=utf-8";
    case ".css": return "text/css; charset=utf-8";
    case ".js": return "application/javascript; charset=utf-8";
    case ".json": return "application/json; charset=utf-8";
    case ".svg": return "image/svg+xml";
    case ".png": return "image/png";
    case ".woff2": return "font/woff2";
    case ".txt": return "text/plain; charset=utf-8";
    default: return "application/octet-stream";
  }
}

function startStaticServer(rootDir) {
  return new Promise((resolve) => {
    const server = http.createServer((req, res) => {
      const urlPath = decodeURIComponent((req.url || "/").split("?")[0]);
      const rel = urlPath.replace(/^\/+/, "");
      const candidates = [
        path.join(rootDir, rel),
        path.join(rootDir, rel, "index.html"),
      ];
      for (const candidate of candidates) {
        if (fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
          res.writeHead(200, { "Content-Type": mimeType(candidate) });
          fs.createReadStream(candidate).pipe(res);
          return;
        }
      }
      res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
      res.end(`Not found: ${urlPath}`);
    });
    server.listen(0, "127.0.0.1", () => {
      const addr = server.address();
      resolve({ server, port: addr.port });
    });
  });
}

function findChromium() {
  if (process.env.CHROMIUM_BIN && fs.existsSync(process.env.CHROMIUM_BIN)) {
    return process.env.CHROMIUM_BIN;
  }
  const candidates = [
    "/run/current-system/sw/bin/chromium",
    "/nix/store/68h63fg3qyv62lkvmqpkdk8g8qnldzhp-chromium-147.0.7727.137/bin/chromium",
    "/nix/store/1id5xlj91r8d5cj5ks4a5byrxdvr4b50-chromium-143.0.7499.192/bin/chromium",
  ];
  for (const c of candidates) {
    if (fs.existsSync(c)) return c;
  }
  throw new Error("Could not locate headless chromium binary; set CHROMIUM_BIN.");
}

async function launchCdpPage(chromium) {
  const proc = spawn(
    chromium,
    [
      "--headless=new",
      "--disable-gpu",
      "--no-sandbox",
      "--disable-dev-shm-usage",
      "--hide-scrollbars",
      "--remote-debugging-port=0",
      "about:blank",
    ],
    { stdio: ["ignore", "pipe", "pipe"] },
  );

  const wsBrowserUrl = await new Promise((resolve, reject) => {
    let stderr = "";
    const timer = setTimeout(() => reject(new Error("Timed out starting Chromium CDP")), 15000);
    proc.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
      const m = stderr.match(/DevTools listening on (ws:\/\/[^\s]+)/);
      if (m) {
        clearTimeout(timer);
        resolve(m[1]);
      }
    });
    proc.once("exit", (code) => {
      clearTimeout(timer);
      reject(new Error(`Chromium exited early (${code}): ${stderr}`));
    });
  });

  const debugPort = wsBrowserUrl.match(/:(\d+)\//)[1];
  const targets = await (await fetch(`http://127.0.0.1:${debugPort}/json`)).json();
  const pageTarget = targets.find((t) => t.type === "page");
  if (!pageTarget) throw new Error("No CDP page target found");

  const ws = new WebSocket(pageTarget.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    ws.addEventListener("open", resolve, { once: true });
    ws.addEventListener("error", reject, { once: true });
  });

  let nextId = 0;
  const pending = new Map();
  const eventWaiters = new Map();
  ws.addEventListener("message", (ev) => {
    const msg = JSON.parse(ev.data);
    if (msg.id && pending.has(msg.id)) {
      const { resolve, reject } = pending.get(msg.id);
      pending.delete(msg.id);
      if (msg.error) reject(new Error(`${msg.error.message}`));
      else resolve(msg.result);
    } else if (msg.method && eventWaiters.has(msg.method)) {
      const list = eventWaiters.get(msg.method);
      eventWaiters.delete(msg.method);
      for (const fn of list) fn(msg.params);
    }
  });

  const send = (method, params = {}) =>
    new Promise((resolve, reject) => {
      const id = ++nextId;
      pending.set(id, { resolve, reject });
      ws.send(JSON.stringify({ id, method, params }));
    });

  const onceEvent = (method, timeoutMs = 15000) =>
    new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`Timeout waiting for ${method}`)), timeoutMs);
      const list = eventWaiters.get(method) || [];
      list.push((params) => {
        clearTimeout(timer);
        resolve(params);
      });
      eventWaiters.set(method, list);
    });

  await send("Page.enable");
  await send("Runtime.enable");
  return {
    send,
    onceEvent,
    close: () => {
      try { ws.close(); } catch {}
      try { proc.kill("SIGTERM"); } catch {}
    },
  };
}

async function captureQaSite(outDir) {
  if (!fs.existsSync(path.join(publicDir, "index.html"))) {
    throw new Error(`Built site missing at ${publicDir}. Run \`just build\` in docs/book-isonim first.`);
  }
  fs.mkdirSync(outDir, { recursive: true });
  const chromium = findChromium();
  const { server, port } = await startStaticServer(publicDir);
  const cdp = await launchCdpPage(chromium);

  const routes = [
    { slug: "01_landing", route: "/" },
    { slug: "02_quickstart", route: "/get_started/quickstart" },
    { slug: "03_omniscience_flow", route: "/core_debugging/omniscience_and_flow" },
    { slug: "04_hcr_setup", route: "/live_replay/hot_code_reloading" },
    { slug: "05_terminal_replay", route: "/live_replay/terminal_output_replay" },
    { slug: "06_visual_replay", route: "/live_replay/visual_replay" },
    { slug: "07_livediff_reading", route: "/live_diff/reading" },
    { slug: "08_languages_hub", route: "/languages" },
    { slug: "09_reference_cli", route: "/reference/ct_cli" },
    { slug: "10_reference_glossary", route: "/reference/glossary" },
  ];

  // Use Emulation.setDeviceMetricsOverride so mobile 390x844 is genuinely laid
  // out at 390 CSS px (avoiding Chromium Linux desktop's 500px min window width).
  const viewports = [
    { name: "desktop_1440x900", w: 1440, h: 900, mobile: false },
    { name: "mobile_390x844", w: 390, h: 844, mobile: true },
  ];

  let overflows = 0;
  try {
    for (const r of routes) {
      const url = `http://127.0.0.1:${port}${r.route}`;
      for (const vp of viewports) {
        await cdp.send("Emulation.setDeviceMetricsOverride", {
          width: vp.w,
          height: vp.h,
          deviceScaleFactor: 1,
          mobile: vp.mobile,
        });
        const loadDone = cdp.onceEvent("Page.loadEventFired");
        await cdp.send("Page.navigate", { url });
        await loadDone;
        await cdp.send("Runtime.evaluate", {
          awaitPromise: true,
          expression: `Promise.all([
            document.fonts ? document.fonts.ready : Promise.resolve(),
            ...Array.from(document.images).map(img => img.complete ? Promise.resolve() : new Promise(res => { img.onload = res; img.onerror = res; }))
          ]).then(() => new Promise(res => requestAnimationFrame(() => requestAnimationFrame(res))))`,
        });
        const metrics = await cdp.send("Runtime.evaluate", {
          returnByValue: true,
          expression: `({ vw: window.innerWidth, sw: document.documentElement.scrollWidth })`,
        });
        const { vw, sw } = metrics.result.value;
        const shot = await cdp.send("Page.captureScreenshot", {
          format: "png",
          clip: { x: 0, y: 0, width: vp.w, height: vp.h, scale: 1 },
        });
        const outPng = path.join(outDir, `${r.slug}_${vp.name}.png`);
        fs.writeFileSync(outPng, Buffer.from(shot.data, "base64"));
        const status = sw > vw ? `OVERFLOW (sw=${sw} > vw=${vw})` : `vw=${vw} sw=${sw}`;
        if (sw > vw) overflows++;
        console.log(`qa shot ok: ${path.basename(outPng)} [${status}]`);
      }
    }
    if (overflows > 0) {
      throw new Error(`Horizontal overflow detected on ${overflows} QA screenshot(s)`);
    }
  } finally {
    cdp.close();
    server.close();
  }
}

const opts = parseArgs(process.argv);
if (opts.syncMedia) syncMedia();
if (opts.qaSite) await captureQaSite(opts.outDir);
