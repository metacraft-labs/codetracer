/**
 * The desktop window under its page policy (`src/frontend/index/page_policy.nim`),
 * in the real program on a real recording.
 *
 *  1. Every pane the View menu offers opens and draws, and none of them asks
 *     for anything the policy refuses. The panes are read from the menu, so a
 *     pane added later is covered without a change here.
 *  2. Markup and scripts put into the page do not run, and a file from outside
 *     the app's folder does not load, by any kind of request.
 *
 * `CT_PAGE_POLICY=off` runs the same steps on a build without the policy: the
 * control (part 2 must then find everything running) and the pictures "before".
 * The pictures and what each pane asked for go to `CT_PAGE_POLICY_OUT`.
 */

import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { pathToFileURL } from "url";

import * as http from "http";
import type { AddressInfo } from "net";

import type { ElectronApplication, Page } from "@playwright/test";
import { test, expect, readyOnEntryTest as readyOnEntry } from "../../lib/fixtures";

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(300_000);

const policyOn = process.env.CT_PAGE_POLICY !== "off";
const outDir = process.env.CT_PAGE_POLICY_OUT ?? "";

/** View menu entries that change how the window looks and open no pane. */
const NOT_A_PANE = /theme|font|zoom|full-?screen|layout|word-wrap|scroll|preview|multiline|single-line|toggle|sidebar/;

const picture = async (page: Page, name: string): Promise<void> => {
  if (outDir === "") return;
  fs.mkdirSync(outDir, { recursive: true });
  await page.mouse.move(2, 2);
  await page.waitForTimeout(400);
  await page.screenshot({ path: path.join(outDir, `${name}.png`) });
};

/** What the browser refused, as it says so in the console. */
function watchRefusals(page: Page): () => string[] {
  const seen: string[] = [];
  page.on("console", (m) => {
    if (/Content Security Policy|ERR_BLOCKED_BY_CLIENT/.test(m.text())) {
      seen.push(`${m.text().slice(0, 220)} @ ${m.location().url.slice(-80)}`);
    }
  });
  return () => seen.splice(0);
}

async function openViewMenu(page: Page): Promise<void> {
  if (!(await page.locator("#menu-main").isVisible())) await page.locator("#menu-root").click();
  // After a key, the menu follows the pointer again only once it moves.
  await page.mouse.move(0, 0);
  await page.locator(".menu-folder-view").hover();
}

const menuEntries = (page: Page): Promise<string[]> =>
  page.evaluate(() => {
    const names = new Set<string>();
    for (const e of Array.from(document.querySelectorAll<HTMLElement>("[class*='menu-element-']"))) {
      if (e.getClientRects().length === 0) continue;
      for (const c of Array.from(e.classList)) if (c.startsWith("menu-element-")) names.add(c);
    }
    return Array.from(names);
  });

/** The parts of Electron's main process these tests use; its own types are not installed here. */
interface MainWindow {
  webContents: { getURL(): string; on(kind: "console-message", heard: (e: { message: string }) => void): unknown };
  destroy(): void;
}
interface MainProcess {
  app: { on(kind: "browser-window-created", made: (e: unknown, w: MainWindow) => void): unknown };
  BrowserWindow: { getAllWindows(): MainWindow[] };
}

/** What the main process refused since the program started (`page_policy.nim`). */
const refusedSoFar = (app: ElectronApplication): Promise<string[]> =>
  app.evaluate(() => (globalThis as { __ctRefusedRequests?: string[] }).__ctRefusedRequests ?? []);

test("every pane of the View menu opens and draws under the policy", async ({ ctPage, electronApp }) => {
  const refusals = watchRefusals(ctPage);
  await readyOnEntry(ctPage);
  await ctPage.waitForSelector(".view-line, .ct-editor-line", { timeout: 90_000 });
  await picture(ctPage, "00-window");
  // Start-up is over before this test can listen to the page, so the start is
  // judged by what the main process noted and by what the page ended up with.
  const start = await ctPage.evaluate(async () => {
    await document.fonts.ready;
    const sheets = Array.from(document.querySelectorAll<HTMLLinkElement>("link[rel=stylesheet]"));
    // `loader.css` has no rules on purpose (`styles/loader.styl`); it still has to load.
    const mayBeEmpty = (l: HTMLLinkElement): boolean => l.href.endsWith("/frontend/styles/loader.css");
    return {
      emptyStyles: sheets.filter((l) => l.sheet === null || (l.sheet.cssRules.length === 0 && !mayBeEmpty(l))).map((l) => l.href),
      failedFonts: Array.from(document.fonts).filter((f) => f.status === "error").map((f) => `${f.family} ${f.weight}`),
    };
  });
  const report: Record<string, unknown> = { window: refusals(), start, refusedAtStart: await refusedSoFar(electronApp!) };

  const main = new Set(await (async () => {
    if (!(await ctPage.locator("#menu-main").isVisible())) await ctPage.locator("#menu-root").click();
    return menuEntries(ctPage);
  })());
  await openViewMenu(ctPage);
  await expect.poll(async () => (await menuEntries(ctPage)).length).toBeGreaterThan(main.size);
  const entries = (await menuEntries(ctPage)).filter((e) => !main.has(e));
  await ctPage.keyboard.press("Escape");
  const panes = entries.filter((e) => !NOT_A_PANE.test(e));
  report["entries left out"] = entries.filter((e) => NOT_A_PANE.test(e));
  expect(panes.length, "the View menu offers panes").toBeGreaterThan(5);

  // The Extensions pane opens with a synchronous XHR to the marketplace. In a
  // test environment the marketplace is unreachable and the XHR blocks the
  // renderer thread until the connection times out, causing Playwright's click()
  // to exceed its 30-second action timeout.  Route-intercept all marketplace
  // requests so they respond immediately with an empty catalog; the pane then
  // draws its "no extensions" state without blocking.
  await ctPage.route("https://marketplace.codetracer.com/**", (route) =>
    route.fulfill({ status: 200, contentType: "application/json", body: '{"items":[]}' }),
  );

  const drewNothing: string[] = [];
  const refused: string[] = [];
  for (const [i, entry] of panes.entries()) {
    const name = entry.replace("menu-element-", "");
    await openViewMenu(ctPage);
    await ctPage.locator(`.${entry}`).first().click();
    await ctPage.waitForTimeout(700);
    // The shown tab of the stack that has the focus is the pane just opened.
    const drawn = await ctPage.evaluate(() => {
      const shown = Array.from(document.querySelectorAll<HTMLElement>(".lm_item_container"))
        .filter((e) => e.getClientRects().length > 0);
      return shown.filter((e) => e.querySelectorAll("*").length < 2).length;
    });
    const asked = refusals();
    report[name] = { emptyPanes: drawn, refused: asked };
    if (drawn > 0) drewNothing.push(name);
    if (asked.length > 0) refused.push(`${name}: ${asked.join(" | ")}`);
    await picture(ctPage, `${String(i + 1).padStart(2, "0")}-${name}`);
  }
  if (outDir !== "") fs.writeFileSync(path.join(outDir, "panes.json"), JSON.stringify(report, null, 1));
  expect(drewNothing, "every pane draws something").toEqual([]);
  if (policyOn) {
    expect(start, "the start-up's styles and fonts are all there").toEqual({ emptyStyles: [], failedFonts: [] });
    expect(await refusedSoFar(electronApp!), "the main process refused nothing, from the start on").toEqual([]);
    expect(report.window, "the window asks for nothing the policy refuses").toEqual([]);
    expect(refused, "no pane asks for anything the policy refuses").toEqual([]);
  }
});

test("what is put into the page does not run, and nothing loads from outside the app", async ({ ctPage }) => {
  await readyOnEntry(ctPage);
  const outside = fs.mkdtempSync(path.join(os.tmpdir(), "ct-outside-"));
  try {
    fs.writeFileSync(path.join(outside, "x.js"), "(top.__ran = top.__ran || {}).outsideFile = typeof top.require;");
    fs.writeFileSync(path.join(outside, "x.css"), "#ct-probe{color:rgb(1,2,3)}");
    fs.writeFileSync(path.join(outside, "x.json"), "{}");
    fs.writeFileSync(path.join(outside, "x.svg"), "<svg xmlns='http://www.w3.org/2000/svg' width='9' height='9'/>");
    const got = await ctPage.evaluate(async (base) => {
      const w = window as unknown as { __ran: Record<string, unknown> };
      w.__ran = {};
      const mark = (n: string): string => `(top.__ran = top.__ran || {}).${n} = 1`;
      const host = document.createElement("div");
      document.body.append(host);
      const add = (html: string): void => { host.insertAdjacentElement("beforeend", document.createElement("div"))!.innerHTML = html; };
      add(`<img src="data:x" onerror="${mark("handler")}"><p id="ct-probe">x</p>`);
      add(`<a id="ct-probe-link" href="javascript:${mark("javascriptLink")};void 0">x</a>`);
      document.getElementById("ct-probe-link")!.click();
      const inline = document.createElement("script");
      inline.textContent = mark("inlineScript");
      host.append(inline);
      add(`<iframe srcdoc="<script src='${base}/x.js'></${"script"}>"></iframe>`);
      const settles = (e: HTMLElement): Promise<string> => new Promise((done) => {
        e.addEventListener("load", () => done("loads"));
        e.addEventListener("error", () => done("refused"));
      });
      const link = Object.assign(document.createElement("link"), { rel: "stylesheet", href: `${base}/x.css` });
      const image = Object.assign(document.createElement("img"), { src: `${base}/x.svg` });
      const style = settles(link), pic = settles(image);
      host.append(link, image);
      const outsideFiles = {
        style: await style, picture: await pic,
        fetch: await fetch(`${base}/x.json`).then(() => "loads", () => "refused"),
      };
      await new Promise((done) => setTimeout(done, 1_000));
      host.remove();
      return { ran: Object.keys(w.__ran).sort(), outsideFiles };
    }, pathToFileURL(outside).href);
    expect(got).toEqual(policyOn
      ? { ran: [], outsideFiles: { style: "refused", picture: "refused", fetch: "refused" } }
      : { ran: ["handler", "inlineScript", "javascriptLink", "outsideFile"],
          outsideFiles: { style: "loads", picture: "loads", fetch: "loads" } });
  } finally {
    fs.rmSync(outside, { recursive: true, force: true });
  }
});

test("the page does not reach a local server the program did not start", async ({ ctPage }) => {
  await readyOnEntry(ctPage);
  let requests = 0;
  const server = http.createServer((_q, r) => { requests++; r.end("ok"); });
  server.on("upgrade", (_q, socket) => { requests++; socket.destroy(); });
  await new Promise<void>((done) => server.listen(0, "127.0.0.1", done));
  try {
    await ctPage.evaluate(async (port) => {
      await fetch(`http://127.0.0.1:${port}/`, { mode: "no-cors" }).catch(() => undefined);
      await new Promise<void>((done) => {
        const socket = new WebSocket(`ws://127.0.0.1:${port}/`);
        socket.onerror = socket.onclose = (): void => done();
      });
    }, (server.address() as AddressInfo).port);
    expect(requests).toBe(policyOn ? 0 : 2);
  } finally {
    server.close();
  }
});

test("Monaco's worker files of the app start in the window", async ({ ctPage }) => {
  await readyOnEntry(ctPage);
  const answers = await ctPage.evaluate(async () => {
    const start = (file: string, options?: WorkerOptions): Promise<string> => new Promise((done) => {
      try {
        const worker = new Worker(new URL(file, window.location.href), options);
        worker.onerror = (e): void => done(`failed: ${e.message || "could not load"}`);
        worker.onmessage = (): void => done("answered");
        worker.postMessage({});
        setTimeout(() => { worker.terminate(); done("started"); }, 2_000);
      } catch (e) { done(`failed: ${String(e)}`); }
    });
    return {
      editor: await start("public/dist/editor.worker.js"),
      json: await start("public/dist/json.worker.js"),
      // The two addresses `frontend_imports.js` gives Monaco, as written there.
      namedEditor: await start("../node_modules/monaco-editor/esm/vs/editor/editor.worker.js", { type: "module" }),
      namedJson: await start("../node_modules/monaco-editor/esm/vs/language/json/json.worker.js", { type: "module" }),
    };
  });
  console.log(`# workers: ${JSON.stringify(answers)}`);
  if (outDir !== "") {
    fs.mkdirSync(outDir, { recursive: true });
    fs.writeFileSync(path.join(outDir, "workers.json"), JSON.stringify(answers, null, 1));
  }
  expect(answers.editor).not.toContain("failed");
  expect(answers.json).not.toContain("failed");
});

test.describe("a language server the program starts", () => {
  // The real bridge (`index/lsp_bridge.nim`) and the real rule; behind the
  // bridge a small server that answers `initialize` with its own name.
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), "ct-ls-"));
  const server = path.join(folder, "answering-server");
  test.beforeAll(() => {
    fs.writeFileSync(server, `#!${process.execPath}
let text = Buffer.alloc(0);
process.stdin.on("data", (piece) => {
  text = Buffer.concat([text, piece]);
  for (;;) {
    const at = text.indexOf("\\r\\n\\r\\n");
    if (at < 0) return;
    const size = Number(/Content-Length: (\\d+)/i.exec(text.subarray(0, at).toString())[1]);
    if (text.length < at + 4 + size) return;
    const ask = JSON.parse(text.subarray(at + 4, at + 4 + size).toString());
    text = text.subarray(at + 4 + size);
    if (ask.id === undefined) continue;
    const reply = JSON.stringify({ jsonrpc: "2.0", id: ask.id, result: { capabilities: {}, serverInfo: { name: "answering-server" } } });
    process.stdout.write("Content-Length: " + Buffer.byteLength(reply) + "\\r\\n\\r\\n" + reply);
  }
});
`, { mode: 0o755 });
    process.env.CODETRACER_NIM_LS_COMMAND = server;
  });
  test.afterAll(() => {
    delete process.env.CODETRACER_NIM_LS_COMMAND;
    fs.rmSync(folder, { recursive: true, force: true });
  });

  test("answers the page, on the port it got after the window had loaded", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const got = await ctPage.evaluate(async () => {
      const { ipcRenderer } = (window as unknown as { require: (n: string) => { ipcRenderer: {
        on: (c: string, f: (e: unknown, p: { kind: string; running: boolean; url: string }) => void) => void;
        send: (c: string, p: unknown) => void } } }).require("electron");
      const url = await new Promise<string>((done) => {
        ipcRenderer.on("CODETRACER::lsp-url", (_e, p) => { if (p.kind === "nim" && p.running) done(p.url); });
        ipcRenderer.send("CODETRACER::start-lsp", {});
        const again = setInterval(() => ipcRenderer.send("CODETRACER::lsp-get-url", { kind: "nim" }), 500);
        setTimeout(() => { clearInterval(again); done(""); }, 15_000);
      });
      if (url === "") return { url, name: "no address" };
      const name = await new Promise<string>((done) => {
        const socket = new WebSocket(url);
        socket.onerror = (): void => done("refused");
        socket.onopen = (): void => socket.send(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { processId: null, rootUri: null, capabilities: {} } }));
        socket.onmessage = (m): void => done((JSON.parse(String(m.data)) as { result?: { serverInfo?: { name?: string } } }).result?.serverInfo?.name ?? String(m.data));
        setTimeout(() => done("no answer"), 10_000);
      });
      return { url, name };
    });
    expect(got.url).toMatch(/^ws:\/\/127\.0\.0\.1:\d+\//);
    expect(got.name).toBe("answering-server");
  });
});

test("a click on an outside link does not take the window away from the app", async ({ ctPage, electronApp }) => {
  test.skip(!policyOn, "without the policy this would leave for the network");
  await readyOnEntry(ctPage);
  await ctPage.evaluate(() => {
    const link = Object.assign(document.createElement("a"), { href: "https://example.com/", textContent: "outside" });
    document.body.append(link);
    link.click();
  });
  await ctPage.waitForTimeout(1_500);
  const shown = await electronApp!.evaluate((main) => (main as unknown as MainProcess).BrowserWindow.getAllWindows().map((w) => w.webContents.getURL()));
  console.log(`# windows after the click: ${JSON.stringify(shown)}`);
  if (outDir !== "") fs.writeFileSync(path.join(outDir, "outside-link.json"), JSON.stringify(shown));
  for (const url of shown) expect(url).not.toContain("example.com");
});

test("no press on a javascript: link in a pane runs it", async ({ ctPage, electronApp }) => {
  await readyOnEntry(ctPage);
  // Heard in the main process, from every window, one the press opens included.
  await electronApp!.evaluate((main) => {
    const { app, BrowserWindow } = main as unknown as MainProcess;
    const heard = { ran: [] as string[], opened: 0 };
    (globalThis as unknown as { __ctPresses: typeof heard }).__ctPresses = heard;
    const listen = (w: MainWindow): void => {
      w.webContents.on("console-message", (e) => { if (e.message.startsWith("CT-RAN ")) heard.ran.push(e.message); });
    };
    BrowserWindow.getAllWindows().forEach(listen);
    app.on("browser-window-created", (_e, w) => { heard.opened++; listen(w); });
  });
  const pane = ctPage.locator("div[id^='eventLogComponent']").first();
  await expect(pane).toBeVisible({ timeout: 60_000 });
  const presses = [
    { name: "plain", button: "left", target: "", rel: "" },
    { name: "Enter", button: "none", target: "", rel: "" },
    { name: "middle", button: "middle", target: "", rel: "" },
    { name: "_blank", button: "left", target: "_blank", rel: "" },
    { name: "_blank with its opener", button: "left", target: "_blank", rel: "opener" },
  ] as const;
  const got: Record<string, { reached: string[]; ran: string[]; opened: number }> = {};
  for (const { name, button, target, rel } of presses) {
    await pane.evaluate((host, link) => {
      const a = Object.assign(document.createElement("a"), {
        id: "ct-press", textContent: "press", ...link,
        href: "javascript:void console.log('CT-RAN ' + typeof (window.opener || window).require)",
      });
      a.style.cssText = "position:absolute;left:8px;top:8px;z-index:9999;font-size:24px;background:#fff";
      const w = window as unknown as { __ctReached: string[] };
      w.__ctReached = [];
      for (const kind of ["click", "auxclick"]) a.addEventListener(kind, (e) => w.__ctReached.push(e.type));
      host.append(a);
    }, { target, rel });
    if (button === "none") {
      await ctPage.locator("#ct-press").focus();
      await ctPage.keyboard.press("Enter");
    } else {
      await ctPage.locator("#ct-press").click({ button, noWaitAfter: true });
    }
    await ctPage.waitForTimeout(1_000);
    const reached = await ctPage.evaluate(() => {
      document.getElementById("ct-press")?.remove();
      return (window as unknown as { __ctReached: string[] }).__ctReached;
    });
    got[name] = { reached, ...await electronApp!.evaluate((main, own) => {
      const { BrowserWindow } = main as unknown as MainProcess;
      const heard = (globalThis as unknown as { __ctPresses: { ran: string[]; opened: number } }).__ctPresses;
      const now = { ran: heard.ran.splice(0), opened: heard.opened };
      heard.opened = 0;
      for (const w of BrowserWindow.getAllWindows()) if (w.webContents.getURL() !== own) w.destroy();
      return now;
    }, ctPage.url()) };
  }
  console.log(`# presses: ${JSON.stringify(got)}`);
  if (outDir !== "") {
    fs.mkdirSync(outDir, { recursive: true });
    fs.writeFileSync(path.join(outDir, "presses.json"), JSON.stringify(got, null, 1));
  }
  for (const [name, seen] of Object.entries(got)) {
    expect(seen.reached, `${name}: the press reached the link`).toEqual([name === "middle" ? "auxclick" : "click"]);
    if (policyOn) expect(seen, name).toMatchObject({ ran: [], opened: 0 });
  }
  if (!policyOn) {
    expect(got["plain"].ran, "without the policy a plain press runs it, with Node").toEqual(["CT-RAN function"]);
    expect(got["Enter"].ran, "and Enter on the focused link").toEqual(["CT-RAN function"]);
    expect(got["_blank with its opener"].ran, "and in a new window").toEqual(["CT-RAN function"]);
  }
});

// The program has no pane yet that mounts the results list of Agent Harbor;
// this is the list's rich box (`isonim_agent_harbor_results_view.nim`): the
// same sandbox, the same policy in its text.
test("a box as Agent Harbor's results use draws in the window, and runs nothing", async ({ ctPage, electronApp }) => {
  const refusals = watchRefusals(ctPage);
  await readyOnEntry(ctPage);
  const before = (await refusedSoFar(electronApp!)).length;
  await ctPage.evaluate(() => {
    const w = window as unknown as { __boxRan: number };
    w.__boxRan = 0;
    // Only the box's word counts: Monaco posts messages to its own window to schedule work.
    window.addEventListener("message", (event) => { if (event.data === "ran") w.__boxRan++; });
    const dot = "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='30' height='30'%3E%3Crect width='30' height='30' fill='%2300f'/%3E%3C/svg%3E";
    const box = document.createElement("iframe");
    box.id = "ct-box";
    box.style.cssText = "position:fixed;left:0;top:0;width:200px;height:120px;z-index:9999;border:0;background:#fff";
    box.setAttribute("sandbox", "");
    box.setAttribute("srcdoc", `<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:">
      <style>body{margin:0}#sheet{width:200px;height:40px;background:rgb(255,0,0)}</style><div id="sheet"></div>
      <div style="width:200px;height:40px;background:rgb(0,255,0)"></div><img src="${dot}" style="display:block">
      <script>parent.postMessage("ran", "*")</${"script"}>`);
    document.body.append(box);
  });
  await ctPage.waitForTimeout(1_500);
  // The page cannot look into the box, so the picture is asked.
  const shot = await ctPage.locator("#ct-box").screenshot();
  if (outDir !== "") {
    fs.mkdirSync(outDir, { recursive: true });
    fs.writeFileSync(path.join(outDir, "results-box.png"), shot);
  }
  const drawn = await electronApp!.evaluate(({ nativeImage }, png) => {
    const image = nativeImage.createFromBuffer(Buffer.from(png, "base64"));
    const { width, height } = image.getSize();
    const at = (x: number, y: number): number[] => {
      const i = (Math.round(y * height / 120) * width + Math.round(x * width / 200)) * 4;
      const [b, g, r] = image.toBitmap().subarray(i, i + 3);
      return [r, g, b];
    };
    return { sheet: at(100, 20), attribute: at(100, 60), picture: at(15, 95) };
  }, shot.toString("base64"));
  const [ran, counted] = await ctPage.evaluate(async () => {
    const w = window as unknown as { __boxRan: number };
    const fromBox = w.__boxRan;
    document.getElementById("ct-box")?.remove();
    window.postMessage("ran", "*");
    await new Promise((done) => setTimeout(done, 200));
    return [fromBox, w.__boxRan - fromBox];
  });
  expect(counted, "the count hears the word the box's script would post").toBe(1);
  expect({ ...drawn, ran }).toEqual({ sheet: [255, 0, 0], attribute: [0, 255, 0], picture: [0, 0, 255], ran: 0 });
  expect((await refusedSoFar(electronApp!)).length, "it asked the main process for nothing").toBe(before);
  console.log(`# results box: ${JSON.stringify({ drawn, ran, refused: refusals() })}`);
});
