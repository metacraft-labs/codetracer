#!/usr/bin/env node
// capture-storybook-test.mjs — the capture tool, run for real, takes the FIRST
// capture of a run with a full Chromium and does not refuse it.
//
// THE DEFECT THIS KEEPS FIXED. A browser asks the page's origin for
// `/favicon.ico` when the page names no icon
// (https://html.spec.whatwg.org/multipage/links.html#rel-icon). A full
// Chromium does so on the first page it opens in a run -- the system browser
// `capture-storybook.mjs` prefers (`chromiumExecutable()`), or any Chromium
// that is not Playwright's headless shell. A static StoryBook ships
// `favicon.svg` and no `favicon.ico`; the capture's static server answered
// that request 404, Chromium logged "Failed to load resource: the server
// responded with a status of 404" as a console error, and the render check's
// judge, which fails a story on any console error, REFUSED the first capture
// of every run, whatever story it was. Chromium remembers the failure, so the
// later pages of the run did not ask again and every other capture passed.
// A capture must be refused only for a defect in the story it renders.
//
// WHAT IS REAL AND WHAT IS NOT. The capture tool, the render check's judge and
// the freshness guard are the repository's own files, copied into a throwaway
// tree with the layout the tool resolves its paths from, and run as a person
// runs them, with the browser named by `CODETRACER_CAPTURE_CHROMIUM`. Only the
// StoryBook build is synthetic: one story whose preview announces its render
// on StoryBook's channel (the one event the judge waits for) and wears the
// theme it is asked for, beside the `favicon.svg` a StoryBook build ships and
// no `favicon.ico`. A real build needs the whole frontend toolchain; the
// defect is in what serves the build, not in the build.
//
// THE CONTROL. A run proves nothing with a browser that never asks for
// `/favicon.ico` (Playwright's headless shell does not), so the first test
// opens the same story in the same browser against a server with no icon and
// fails unless the browser asks for it AND the judge's own watcher records the
// console error that refused the first capture. The browser is
// `CODETRACER_CAPTURE_CHROMIUM` when set, else Playwright's full Chromium
// (`chromium.executablePath()`, not the headless shell).
//
// Usage (from the repository root, with Playwright installed where the
// capture tool resolves it, `storybook/`):
//
//   node tools/visual-review/capture-storybook-test.mjs
//
// `CAPTURE_TEST_KEEP=1` keeps the throwaway tree and prints where it is.

import { after, before, test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createRequire } from "node:module";
import { createServer } from "node:http";
import {
  accessSync,
  constants as fsConstants,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, extname, join, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const realStorybook = join(repoRoot, "storybook");

// The one story of the synthetic build. Its view name is its id, which the
// capture tool discovers from the build's `index.json` (`loadStorybookViews`).
const STORY_ID = "codetracer-capture-test--first-capture";
const STORY_NAME = "First Capture";
const SIZE = "laptop";
// Dark first: the defect refused whichever capture came first, so both
// themes in one run show the first capture and a later one side by side.
const THEMES = ["dark", "light"];
// The image names the capture tool gives a view that declares no themes:
// `<view>-<size>` in dark, `<view>-<size>-<theme>` otherwise.
const IMAGES = THEMES.map((theme) => `${STORY_ID}-${SIZE}${theme === "dark" ? "" : `-${theme}`}.png`);

// The capture tool resolves Playwright from `storybook/` (createRequire of its
// package.json); the test uses the same installation and gives the copied
// tool the same one.
const requireFromStorybook = createRequire(join(realStorybook, "package.json"));
const playwrightDir = dirname(requireFromStorybook.resolve("playwright/package.json"));
const { chromium } = requireFromStorybook("playwright");

const browserPath = process.env.CODETRACER_CAPTURE_CHROMIUM || chromium.executablePath();

// --- The synthetic StoryBook build ---------------------------------------------

// The story's page: StoryBook's preview reduced to what the capture tool and
// the judge read. It wears the theme the URL asks for (`globals=theme:<name>`,
// `storyUrl` in story-render-judge.mjs) as the app does, through the `#theme`
// stylesheet, draws one line of data, and announces the render on the channel
// the judge listens to (`window.__STORYBOOK_ADDONS_CHANNEL__`,
// `watchStoryPage`). It names no icon, as StoryBook's `iframe.html` names none.
const IFRAME_HTML = `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>capture test</title>
<script>
  const globals = new URLSearchParams(location.search).get("globals") ?? "";
  const theme = /(?:^|;)theme:(\\w+)/.exec(globals)?.[1] ?? "dark";
  const sheet = document.createElement("link");
  sheet.id = "theme";
  sheet.rel = "stylesheet";
  sheet.href = "frontend/styles/default_" + (theme === "light" ? "white" : "dark") + "_theme_electron.css";
  document.head.appendChild(sheet);
</script>
<style>#storybook-root { font-family: sans-serif; font-size: 16px; padding: 16px; }</style>
</head>
<body>
<div id="storybook-root"><div class="ct-storybook-frame"><p>12 calls recorded across 40 frames</p></div></div>
<script>
  const handlers = new Map();
  window.__STORYBOOK_ADDONS_CHANNEL__ = {
    on(name, handler) { handlers.set(name, [...(handlers.get(name) ?? []), handler]); },
  };
  for (const handler of handlers.get("storyRendered") ?? []) handler("${STORY_ID}");
</script>
</body>
</html>
`;

// The icon a StoryBook build ships. There is no `favicon.ico` beside it.
const FAVICON_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16" fill="#ff4785"/></svg>\n';

// Stated, not raced for (as in ci/test/stale-artefact-guards-test.sh): every
// source the freshness guard compares is older than the build's `index.html`,
// whatever the filesystem's timestamp granularity.
const SOURCES_AT = new Date("2020-01-01T00:00:00Z");
const BUILT_AT = new Date("2020-01-02T00:00:00Z");

function write(path, text) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
}

// buildTree(root): the capture tool and the modules it imports, at the paths
// it resolves them from, beside the synthetic build.
function buildTree(root) {
  const tools = join(root, "tools", "visual-review");
  mkdirSync(tools, { recursive: true });
  // Every module of the directory, not a list of the capture tool's imports
  // at one revision: whatever it imports from beside itself is there.
  for (const name of readdirSync(join(repoRoot, "tools", "visual-review"))) {
    if (extname(name) === ".mjs") copyFileSync(join(repoRoot, "tools", "visual-review", name), join(tools, name));
  }
  const storybook = join(root, "storybook");
  const judge = join(storybook, "scripts", "story-render-judge.mjs");
  mkdirSync(dirname(judge), { recursive: true });
  copyFileSync(join(realStorybook, "scripts", "story-render-judge.mjs"), judge);
  const packageJson = join(storybook, "package.json");
  write(packageJson, '{ "name": "capture-test-storybook", "private": true }\n');
  mkdirSync(join(storybook, "node_modules"), { recursive: true });
  // `junction`: a directory link Windows makes without privileges; the type
  // is ignored elsewhere.
  symlinkSync(playwrightDir, join(storybook, "node_modules", "playwright"), "junction");
  const declarations = join(storybook, "stories", "generated", "stories.json");
  write(declarations, `${JSON.stringify({
    stories: [{ id: STORY_ID, name: STORY_NAME, kind: "component", state: "data" }],
  }, null, 2)}\n`);

  const built = join(storybook, "storybook-static");
  write(join(built, "iframe.html"), IFRAME_HTML);
  write(join(built, "favicon.svg"), FAVICON_SVG);
  write(join(built, "index.json"), `${JSON.stringify({
    v: 4,
    entries: {
      [STORY_ID]: { type: "story", id: STORY_ID, title: "CodeTracer/Capture Test", name: STORY_NAME, importPath: "./capture-test.stories.js" },
    },
  }, null, 2)}\n`);
  write(join(built, "frontend", "styles", "default_dark_theme_electron.css"), "body { background: #1e1e1e; color: #e0e0e0; }\n");
  write(join(built, "frontend", "styles", "default_white_theme_electron.css"), "body { background: #ffffff; color: #202020; }\n");
  const index = join(built, "index.html");
  write(index, "<!doctype html><title>capture test storybook</title>\n");

  for (const source of [judge, packageJson, declarations]) utimesSync(source, SOURCES_AT, SOURCES_AT);
  utimesSync(index, BUILT_AT, BUILT_AT);
  return { tool: join(tools, "capture-storybook.mjs"), judge, built, out: join(root, "captures") };
}

// --- Helpers ------------------------------------------------------------------------

// A port no one listens on now, for the capture tool's `--port` (its default,
// 6106, is the IsoNim editor instance's).
async function freePort() {
  const server = createServer();
  await new Promise((resolvePromise, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolvePromise);
  });
  const { port } = server.address();
  await new Promise((resolvePromise) => server.close(resolvePromise));
  return port;
}

// serveWithoutIcon(dir) -> { server, requests }: the build's files, a 404 for
// anything else (`/favicon.ico` among them), and every path asked for.
async function serveWithoutIcon(dir) {
  const requests = [];
  const types = { ".html": "text/html", ".css": "text/css", ".json": "application/json", ".svg": "image/svg+xml" };
  const server = createServer((req, res) => {
    const path = decodeURIComponent(new URL(req.url, "http://localhost").pathname);
    requests.push(path);
    const file = resolve(dir, `.${path}`);
    const inside = !relative(dir, file).startsWith(`..${sep}`) && relative(dir, file) !== "..";
    if (!inside || !existsSync(file) || !statSync(file).isFile()) {
      res.writeHead(404).end("not found");
      return;
    }
    res.writeHead(200, { "content-type": types[extname(file)] ?? "application/octet-stream" }).end(readFileSync(file));
  });
  await new Promise((resolvePromise) => server.listen(0, "127.0.0.1", resolvePromise));
  return { server, requests };
}

async function waitFor(condition, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (condition()) return true;
    await new Promise((resolvePromise) => setTimeout(resolvePromise, 100));
  }
  return condition();
}

// runNode(args, env, timeoutMs) -> { code, signal, stdout, stderr }.
function runNode(args, env, timeoutMs) {
  return new Promise((resolvePromise) => {
    const child = spawn(process.execPath, args, { env, stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => { stdout += chunk; });
    child.stderr.on("data", (chunk) => { stderr += chunk; });
    const timer = setTimeout(() => child.kill("SIGKILL"), timeoutMs);
    child.on("close", (code, signal) => {
      clearTimeout(timer);
      resolvePromise({ code, signal, stdout, stderr });
    });
  });
}

// --- The tests ------------------------------------------------------------------------

let root;
let tree;
// Set by the control: the browser asked for the icon and the judge failed the
// page over the 404, so a clean run below is evidence and not luck.
let controlSeen = false;

before(() => {
  try {
    accessSync(browserPath, fsConstants.X_OK);
  } catch {
    throw new Error(`no Chromium at ${browserPath}: point CODETRACER_CAPTURE_CHROMIUM at a full Chromium`);
  }
  root = mkdtempSync(join(tmpdir(), "capture-storybook-test-"));
  tree = buildTree(root);
});

after(() => {
  if (!root) return;
  if (process.env.CAPTURE_TEST_KEEP) console.log(`# kept the throwaway tree: ${root}`);
  else rmSync(root, { recursive: true, force: true });
});

test("control: the browser asks for /favicon.ico, and a 404 there is a console error the judge fails", async () => {
  const { storyUrl, watchStoryPage } = await import(tree.judge);
  const { server, requests } = await serveWithoutIcon(tree.built);
  const browser = await chromium.launch({ executablePath: browserPath, headless: true, args: ["--no-sandbox"] });
  try {
    const page = await browser.newPage();
    const observed = await watchStoryPage(page);
    const baseUrl = `http://127.0.0.1:${server.address().port}`;
    await page.goto(storyUrl(baseUrl, STORY_ID, THEMES[0]), { waitUntil: "load" });
    const asked = await waitFor(() => requests.includes("/favicon.ico"), 15000);
    assert.ok(asked, `${browserPath} (${browser.version()}) never asked for /favicon.ico (asked for: ${requests.join(", ")}), ` +
      "so a run with it cannot show the defect: point CODETRACER_CAPTURE_CHROMIUM at a full Chromium, not Playwright's headless shell");
    const failed = await waitFor(() => observed.errors.some((e) => e.startsWith("console error: Failed to load resource")), 5000);
    assert.ok(failed, `the browser asked for /favicon.ico but the judge's watcher recorded no console error for the 404 (recorded: ${JSON.stringify(observed.errors)})`);
    controlSeen = true;
  } finally {
    await browser.close();
    server.close();
  }
});

test("the first capture of a run is not refused for the browser's own /favicon.ico request", { timeout: 300000 }, async () => {
  assert.ok(controlSeen, "the control above did not see the browser fail a page over /favicon.ico, so this run would prove nothing");
  const port = await freePort();
  const args = [tree.tool, "--no-build", "--view", STORY_ID, "--size", SIZE,
    ...THEMES.flatMap((theme) => ["--theme", theme]), "--port", String(port), "--out", tree.out];
  const run = await runNode(args, { ...process.env, CODETRACER_CAPTURE_CHROMIUM: browserPath }, 240000);
  const transcript = `capture tool exited ${run.code ?? run.signal}\n--- stdout ---\n${run.stdout}\n--- stderr ---\n${run.stderr}`;
  assert.doesNotMatch(run.stderr, /REFUSED/, `a capture was refused:\n${transcript}`);
  assert.equal(run.code, 0, transcript);
  const verdictsPath = join(tree.out, "capture-verdicts.json");
  assert.ok(existsSync(verdictsPath), `no capture-verdicts.json in ${tree.out}:\n${transcript}`);
  const verdicts = JSON.parse(readFileSync(verdictsPath, "utf8")).captures ?? {};
  for (const image of IMAGES) {
    assert.ok(existsSync(join(tree.out, image)), `${image} was not written:\n${transcript}`);
    assert.equal(verdicts[image]?.verdict, "pass", `${image}: ${JSON.stringify(verdicts[image])}`);
  }
});
