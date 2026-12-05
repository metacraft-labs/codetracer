// The DOM arm of the story-parity harness: one declared story, drawn by
// CodeTracer's own Electron, written as a PNG.
//
//   node tools/story-parity/capture-dom.mjs --www <dir> --story <kind>/<surface>/<fixture>
//     --out <png> [--title T] [--width 1600] [--height 1000] [--scale 1] [--theme dark]
//     [--electron <binary>] [--regions <json>] [--assert app-chrome]
//     [--ready-timeout <ms>]
//
// The page is the IsoNim Editor's page preview document for the story
// (`isonim_editor_codetracer.codeTracerPreviewDocument`, `page = true`): the
// app's stylesheets in `index.html`'s order, the theme's swapped, the
// StoryBook components bundle and `surfaces.js`, whose `renderSurface` frames
// and mounts the story exactly as StoryBook does. `--www` is the static tree
// `scripts/story-parity.sh` assembles (the editor's tree's layout). It is
// served from this process on a loopback port.
//
// The window is Electron's (the same Chromium the desktop draws with), its
// content `width` x `height` CSS pixels, at `--scale` device pixels per CSS
// pixel (`--force-device-scale-factor`). The capture waits for the
// story's host to be populated, no `[data-story-pending]` left and the
// document's fonts loaded (one deadline that names what was missing), then
// two animation frames.
//
// `--assert app-chrome` fails the capture (exit 1) when the frame's caption
// bar and tabs are not the app's (`./app-chrome.mjs`); the harness passes it
// for the default debugging layout, the frame every arm is compared to.
//
// `--regions` writes the border boxes of the elements that carry a pane's
// identity (`[data-ct-pane]`, GoldenLayout's header and content), in CSS
// pixels, for the per-region diff.

import { createRequire } from "node:module";
import { createServer } from "node:http";
import { mkdirSync, readFileSync, writeFileSync, existsSync, statSync, mkdtempSync } from "node:fs";
import { dirname, extname, join, normalize, resolve } from "node:path";
import { tmpdir } from "node:os";
import { execFileSync } from "node:child_process";
import { appChromeFindings } from "./app-chrome.mjs";

const require = createRequire(import.meta.url);
// Playwright comes from the dev shell's NODE_PATH, as for the editor's checks.
const { _electron } = require("playwright");
// Playwright's screenshot first awaits `document.fonts.ready`, which Chromium
// keeps pending while the document is still loading: on a page whose `load`
// never fires (the default debugging layout) every screenshot timed out. The
// capture has already waited for the fonts itself (`document.fonts.status`).
process.env.PW_TEST_SCREENSHOT_NO_FONTS_READY = "1";

function arg(name, fallback = undefined) {
  const at = process.argv.indexOf(`--${name}`);
  if (at >= 0 && at + 1 < process.argv.length) return process.argv[at + 1];
  if (fallback === undefined) throw new Error(`missing --${name}`);
  return fallback;
}

const repo = resolve(dirname(new URL(import.meta.url).pathname), "..", "..");
const www = resolve(arg("www"));
const [kind, surface, fixture = "populated"] = arg("story").split("/");
const title = arg("title", "");
const out = resolve(arg("out"));
const width = Number(arg("width", "1600"));
const height = Number(arg("height", "1000"));
const scale = Number(arg("scale", "1"));
const theme = arg("theme", "dark");
const regionsOut = arg("regions", "");
const boxesOut = arg("boxes", "");
const assertion = arg("assert", "");
const readyTimeoutMs = Number(arg("ready-timeout", "60000"));
if (assertion && assertion !== "app-chrome") throw new Error(`unknown --assert ${assertion}`);
let electron = arg("electron", "");
if (!electron) electron = execFileSync("bash", ["-c", "command -v electron"]).toString().trim();

const THEME_FILES = { dark: "default_dark_theme_electron.css", light: "default_white_theme_electron.css" };

function attributeValue(tag, name) {
  const m = new RegExp(`\\s${name}=(["'])(.*?)\\1`, "i").exec(tag);
  return m ? m[2] : "";
}

// `<link rel="stylesheet">` of the app page, in order, as the editor reads
// them (`isonim_editor_codetracer.appStylesheets`).
function appStylesheets(html) {
  const links = [];
  for (const m of html.matchAll(/<link[^>]*>/gi)) {
    const tag = m[0];
    if (!attributeValue(tag, "rel").split(/\s+/).includes("stylesheet")) continue;
    let href = attributeValue(tag, "href");
    if (!href) continue;
    href = "/" + href.replace(/^(\.\/)+/, "").replace(/^\/+/, "");
    links.push({ id: attributeValue(tag, "id"), href });
  }
  return links;
}

function pageHtml() {
  const themeKey = THEME_FILES[theme] ? theme : "dark";
  let head = `<!doctype html><html data-codetracer-theme="${themeKey}"><head><meta charset="utf-8">`;
  for (const link of appStylesheets(readFileSync(join(repo, "src/frontend/index.html"), "utf8"))) {
    let href = link.href;
    if (link.id === "theme") href = href.slice(0, href.lastIndexOf("/") + 1) + THEME_FILES[themeKey];
    head += `<link rel="stylesheet" href="${href}"${link.id ? ` id="${link.id}"` : ""}>`;
  }
  head += "<style>html,body{margin:0;padding:0;height:100%;overflow:hidden}</style>";
  head += `<script src="/codetracer-storybook/components.js"></script>`;
  const story = JSON.stringify([kind, surface, fixture, title || null]);
  return head + `</head><body data-codetracer-story="${surface}/${fixture}"><script type="module">
import { renderSurface } from "/codetracer-storybook/lib/surfaces.js";
const [k, s, f, t] = ${story};
document.body.appendChild(renderSurface(k, s, f, t));
</script></body></html>`;
}

const TYPES = { ".html": "text/html", ".js": "text/javascript", ".mjs": "text/javascript",
  ".css": "text/css", ".svg": "image/svg+xml", ".png": "image/png", ".ttf": "font/ttf",
  ".woff2": "font/woff2", ".woff": "font/woff", ".json": "application/json", ".otf": "font/otf" };

const server = createServer((req, res) => {
  const path = decodeURIComponent(new URL(req.url, "http://x").pathname);
  if (path === "/story.html") {
    res.writeHead(200, { "content-type": "text/html" });
    res.end(pageHtml());
    return;
  }
  const file = normalize(join(www, path));
  if (!file.startsWith(www) || !existsSync(file) || !statSync(file).isFile()) {
    res.writeHead(404);
    res.end();
    return;
  }
  res.writeHead(200, { "content-type": TYPES[extname(file)] ?? "application/octet-stream" });
  res.end(readFileSync(file));
});
await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
const url = `http://127.0.0.1:${server.address().port}/story.html`;

// A main process of our own: one window, its content the story's size.
const appDir = mkdtempSync(join(tmpdir(), "story-parity-electron-"));
writeFileSync(join(appDir, "package.json"), JSON.stringify({ name: "story-parity", main: "main.js" }));
writeFileSync(join(appDir, "main.js"), `
const { app, BrowserWindow } = require("electron");
app.whenReady().then(() => {
  const win = new BrowserWindow({ x: 0, y: 0, width: ${width}, height: ${height}, useContentSize: true,
    frame: false, resizable: false, backgroundColor: "#000000", show: true });
  win.loadURL(${JSON.stringify(url)});
});
`);

function parkPointer() {
  if (!process.env.DISPLAY) return;
  try {
    const geometry = execFileSync("xdotool", ["getdisplaygeometry"]).toString().trim().split(/\s+/).map(Number);
    execFileSync("xdotool", ["mousemove", "--sync", String(geometry[0] - 1), String(geometry[1] - 1)]);
  } catch (e) {
    console.error(`could not park the pointer outside the window (${e.message}); :hover rules may show`);
  }
}

// Software raster, one tile at a time, the whole tile: consecutive captures of
// one story on one host differed by a few pixels of 1/255 with Chromium's
// default tiled raster, and are byte-identical with these
// (ci/test/story-parity-dom-determinism-test.sh). sRGB rather than the
// display's profile, so the colours do not depend on the X server either.
const args = [appDir, "--no-sandbox", "--disable-gpu", "--disable-gpu-compositing",
  "--disable-gpu-rasterization", "--disable-partial-raster", "--num-raster-threads=1",
  "--force-color-profile=srgb",
  "--disable-dev-shm-usage", `--force-device-scale-factor=${scale}`, "--hide-scrollbars=false"];
const app = await _electron.launch({ executablePath: electron, args });
let status = 0;
try {
  const page = await app.firstWindow();
  page.on("pageerror", (e) => console.error("page error:", e.message));
  // Ready is what the capture needs, not a load state: the story's host
  // populated, no `[data-story-pending]` left (a story still loading its page
  // resources and fonts, the editor's, marks itself so until its first frames
  // are drawn) and the document's fonts loaded. A page can be fully drawn and
  // never report a load state its waiter is listening for (the caption bar's
  // views leave it `interactive` with no request outstanding, so `load` never
  // fires), so there is one deadline, and it names what was still missing.
  const readyDeadline = Date.now() + readyTimeoutMs;
  let missing = "the page";
  for (;;) {
    missing = await page.evaluate(() => {
      const host = document.querySelector(".ct-storybook-panel-content, .ct-storybook-frame");
      if (!host || host.children.length === 0) return "the story's host to be populated";
      if (document.querySelector("[data-story-pending]")) return "no [data-story-pending] left";
      if (document.fonts && document.fonts.status !== "loaded") return "the document's fonts";
      return "";
    }).catch((e) => `the page to answer (${e.message})`);
    if (missing === "") break;
    if (Date.now() > readyDeadline) {
      const seen = await page.evaluate(() =>
        `readyState=${document.readyState} body=${(document.body ? document.body.innerHTML : "").slice(0, 300)} ` +
        `requests=${performance.getEntriesByType("resource").map((r) => `${r.name.replace(location.origin, "")}:${Math.round(r.duration)}ms`).join(" ")}`)
        .catch((e) => `no answer (${e.message})`);
      throw new Error(`the story was not ready in ${readyTimeoutMs / 1000} s: waited for ${missing} (${seen})`);
    }
    await new Promise((ok) => setTimeout(ok, 100));
  }
  // Not `document.fonts.ready`: Chromium keeps that promise pending while the
  // document is still loading, so on a page whose `load` never fires it never
  // settles. `document.fonts.status`, checked above, is the fonts' own state.
  // No hover in a capture: the window sits at the screen's origin and the
  // pointer is parked at the screen's far corner, outside it. Xvfb starts the
  // pointer at the screen's centre, which put it inside a centred window and
  // drew whatever lay under (800,500) in its :hover state (the default
  // layout's Event Log splitter, indigo). zgui's arm has no pointer.
  parkPointer();
  await page.evaluate(() => new Promise((ok) => requestAnimationFrame(() => requestAnimationFrame(ok))));
  const size = await page.evaluate(() => [innerWidth, innerHeight, devicePixelRatio]);
  if (size[0] !== width || size[1] !== height || size[2] !== scale) {
    throw new Error(`the window's content is ${size[0]}x${size[1]} @${size[2]}, not ${width}x${height} @${scale}`);
  }
  // What the page was drawn with, so a capture that differs between runners can
  // be traced to its environment: the display, the root and body font sizes,
  // and the face a monospace row actually rendered with.
  const env = await page.evaluate(() => {
    const cs = (el) => (el ? getComputedStyle(el) : null);
    const row = document.querySelector(".calltrace-call-line, .event-log, .ct-storybook-panel-content");
    const loaded = [...document.fonts].filter((f) => f.status === "loaded")
      .map((f) => `${f.family}:${f.weight}`);
    return { root: cs(document.documentElement).fontSize, body: cs(document.body).fontSize,
      rowFont: row ? `${cs(row).fontSize} ${cs(row).fontFamily}` : "", fonts: [...new Set(loaded)],
      readyState: document.readyState };
  });
  console.log(`environment: DISPLAY=${process.env.DISPLAY || ""} dpr=${size[2]} root=${env.root} ` +
    `body=${env.body} row=${env.rowFont} loaded=[${env.fonts.join(", ")}] readyState=${env.readyState}`);
  mkdirSync(dirname(out), { recursive: true });
  await page.screenshot({ path: out, scale: "device" });
  if (regionsOut) {
    const regions = await page.evaluate(() => {
      const found = [];
      const add = (name, el) => {
        const r = el.getBoundingClientRect();
        if (r.width > 0 && r.height > 0) found.push({ name, x: r.x, y: r.y, w: r.width, h: r.height });
      };
      document.querySelectorAll("[data-ct-pane]").forEach((el) => add(`pane:${el.getAttribute("data-ct-pane")}`, el));
      document.querySelectorAll(".lm_header").forEach((el, i) => add(`tabstrip:${i}`, el));
      document.querySelectorAll(".ct-storybook-panel-content").forEach((el, i) => add(`content:${i}`, el));
      return found;
    });
    writeFileSync(regionsOut, JSON.stringify({ width, height, scale, regions }, null, 2));
  }
  if (boxesOut) {
    // Every element under the surface, in document order, with its border
    // box: the walk `codetracer-zgui-story --boxes` takes, so the lists pair.
    const boxes = await page.evaluate(() => {
      const out = [];
      const walk = (el, d) => {
        const r = el.getBoundingClientRect();
        let label = el.id ? `#${el.id}` : "";
        if (el.classList.length) label += "." + [...el.classList].join(".");
        out.push({ d, t: el.tagName.toLowerCase(), e: label, x: r.x, y: r.y, w: r.width, h: r.height });
        for (const c of el.children) if (c.tagName !== "STYLE") walk(c, d + 1);
      };
      walk(document.querySelector(".ct-storybook-surface"), 0);
      return out;
    });
    writeFileSync(boxesOut, JSON.stringify(boxes, null, 0).replace(/},{/g, "},\n{"));
  }
  console.log(`wrote ${out} (${width * scale}x${height * scale})`);
  if (assertion === "app-chrome") {
    const failures = await page.evaluate(`(${appChromeFindings.toString()})()`);
    for (const failure of failures) console.error(`app-chrome: ${failure}`);
    if (failures.length) status = 1;
    else console.log("app-chrome: the caption bar and the tabs are the app's");
  }
} catch (e) {
  console.error(e.message);
  status = 1;
} finally {
  await app.close();
  server.close();
}
process.exit(status);
