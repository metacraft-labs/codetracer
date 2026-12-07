/**
 * Layout renderer performance: one run of the scripted scenarios on ONE layout
 * renderer (GoldenLayout or the native renderer) and ONE layout, measured in
 * the real desktop.
 *
 * This file is one sample of a paired comparison, not a pass/fail test. The
 * driver (`ci/perf/layout-renderer-pairs.sh`) runs it in fresh Electron
 * processes, alternating the renderer (A B, B A, ...), and
 * `ci/perf/layout-renderer-compare.py` turns the samples into paired ratios
 * with bootstrap confidence intervals and a verdict per scenario
 * (codetracer-pm PLAT-104, "Performance comparison").
 *
 * Environment:
 *   CT_LAYOUT_PERF_RENDERER  goldenlayout | native (default goldenlayout);
 *                            passed to the app as CODETRACER_LAYOUT_RENDERER.
 *   CT_LAYOUT_PERF_LAYOUT    default | stress (default default).
 *   CT_LAYOUT_PERF_OUT       where to write this run's JSON (required).
 *   CT_LAYOUT_PERF_LABEL     a label recorded with the sample (pair id, order).
 *
 * The layouts, both with a real recording (py_console_logs) open:
 *   default  the shared default layout with its real panes;
 *   stress   the real Files pane (a saved layout without it is reset) and
 *            60 fixed-content bench panes (`ui/layout_bench_pane`, drawn the
 *            same on both renderers, so layout cost is not hidden in pane
 *            cost) in four columns of nested rows and stacks of five, planted
 *            as the saved layout both renderers load. It is written as
 *            GoldenLayout configuration rather than generated from the core's
 *            tree because the core holds each pane kind once, and the stress
 *            layout needs sixty.
 *
 * The scenarios. One the renderer cannot perform yet is recorded as
 * `{ "skipped": "<reason>" }` (the comparison reports it as baseline only),
 * never silently left out:
 *
 *   M1  cold mount: navigation start to every pane's content element present
 *   T1  tab switch: click every tab of the stack with the most tabs, twice round
 *   R1  splitter drag: 200 pointer steps on the first row splitter, out and back
 *   D1  tab drag: 300 pointer moves of a tab across the layout, dropped back home
 *   W1  window resize sweep: 40 window sizes, every pane reflowed
 *   A1  auto-hide dock: a bottom-strip pane docked open and closed, five times
 *   P1  popout: a pane sent to a new window, until that window shows it
 *   M2  restore: View > Reset Layout restores the shared default in place
 *   C1  100 layout commands applied and undone
 *
 * Metrics per scenario, every one read from outside the app (the DevTools
 * protocol, and observers this harness installs in the page): neither
 * renderer carries measurement code. Gated (the operator's decision 2a:
 * counts of work only): how many layouts and style recalculations Blink ran
 * (`Performance.getMetrics` LayoutCount, RecalcStyleCount) and how many
 * paints a CDP trace saw. Reported only: the main thread's CPU time in
 * script, layout, style and paint from the trace's thread clock (`tdur`),
 * wall ms, event-timing durations (p50/p95/max), frame times from
 * requestAnimationFrame (p50/p95/max, dropped frames), the long-task count
 * and ms, and the wall time of script, layout, style and paint. Per run: the
 * DOM node count (`Performance.getMetrics` Nodes, gated) and the JS heap
 * after GC (reported).
 *
 * No mocks: the real `ct`, the real Electron renderer, a real recording. The
 * bench panes are the one stand-in, and they are not a mock: they replace no
 * collaborator of the layout, they are content of known, equal weight.
 */

import * as fs from "node:fs";
import * as path from "node:path";
import { expect, type CDPSession, type ElectronApplication, type Page } from "@playwright/test";
import { test, codetracerInstallDir } from "../../../lib/fixtures";
import { ctUserConfigDir } from "../../../lib/ct-home";
import { LayoutPage } from "../../../page-objects/layout-page";
import {
  bottomStripTab, closeDockedPanelFromTab, openBottomPanel,
} from "../../../page-objects/auto-hide-strip";

const renderer = process.env.CT_LAYOUT_PERF_RENDERER ?? "goldenlayout";
const layoutName = process.env.CT_LAYOUT_PERF_LAYOUT ?? "default";
const outPath = process.env.CT_LAYOUT_PERF_OUT ?? "";
const label = process.env.CT_LAYOUT_PERF_LABEL ?? "";

type Stats = { n: number; p50: number; p95: number; max: number };
type ScenarioResult = Record<string, number | string | Stats>;

function stats(xs: number[]): Stats {
  if (xs.length === 0) return { n: 0, p50: 0, p95: 0, max: 0 };
  const s = [...xs].sort((a, b) => a - b);
  const at = (q: number) => s[Math.min(s.length - 1, Math.floor(q * (s.length - 1) + 0.5))];
  return { n: s.length, p50: at(0.5), p95: at(0.95), max: s[s.length - 1] };
}

/** Observers installed in the page: event timing, long tasks, rAF frames. */
async function installProbes(page: Page): Promise<void> {
  await page.evaluate(() => {
    const w = window as any;
    if (w.__ctPerf) return;
    const st = { events: [] as number[], longTasks: [] as number[], frames: [] as number[], recording: false };
    w.__ctPerf = st;
    try {
      new PerformanceObserver((list) => {
        if (!st.recording) return;
        for (const e of list.getEntries()) st.events.push(e.duration);
      }).observe({ type: "event", buffered: false, durationThreshold: 16 } as any);
    } catch { /* event timing unavailable: recorded as n = 0 */ }
    try {
      new PerformanceObserver((list) => {
        if (!st.recording) return;
        for (const e of list.getEntries()) st.longTasks.push(e.duration);
      }).observe({ type: "longtask", buffered: false } as any);
    } catch { /* long tasks unavailable: recorded as n = 0 */ }
    let last = 0;
    const tick = (t: number) => {
      if (st.recording && last > 0) st.frames.push(t - last);
      last = t;
      requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  });
}

async function startProbe(page: Page): Promise<void> {
  await page.evaluate(() => {
    const st = (window as any).__ctPerf;
    st.events = []; st.longTasks = []; st.frames = []; st.recording = true;
  });
}

async function stopProbe(page: Page) {
  // Two frames so the last interaction's frame is counted.
  await page.evaluate(() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))));
  return page.evaluate(() => {
    const st = (window as any).__ctPerf;
    st.recording = false;
    return { events: st.events as number[], longTasks: st.longTasks as number[], frames: st.frames as number[] };
  });
}

/** Sum of trace event durations by category of work, in ms. */
async function traced<T>(cdp: CDPSession, body: () => Promise<T>): Promise<{
  value: T; work: Record<string, number>; cpu: Record<string, number>; count: Record<string, number>;
}> {
  const chunks: any[] = [];
  const onData = (e: any) => chunks.push(...e.value);
  cdp.on("Tracing.dataCollected", onData);
  await cdp.send("Tracing.start", {
    categories: "devtools.timeline,disabled-by-default-devtools.timeline",
    transferMode: "ReportEvents",
  });
  const value = await body();
  const done = new Promise<void>((r) => cdp.once("Tracing.tracingComplete", () => r()));
  await cdp.send("Tracing.end");
  await done;
  cdp.off("Tracing.dataCollected", onData);
  // Wall time of each kind of work (`dur`), and its CPU time on its thread
  // (`tdur`, the thread clock, which another process taking the core does
  // not advance), and how many times each ran.
  const work = { script: 0, layout: 0, style: 0, paint: 0 };
  const cpu = { script: 0, layout: 0, style: 0, paint: 0 };
  const count = { layout: 0, style: 0, paint: 0 };
  for (const ev of chunks) {
    if (ev.ph !== "X" || typeof ev.dur !== "number") continue;
    const ms = ev.dur / 1000;
    const cpuMs = typeof ev.tdur === "number" ? ev.tdur / 1000 : 0;
    switch (ev.name) {
      case "FunctionCall": case "EvaluateScript": case "TimerFire": case "EventDispatch":
      case "FireAnimationFrame": case "v8.compile":
        work.script += ms; cpu.script += cpuMs; break;
      case "Layout": work.layout += ms; cpu.layout += cpuMs; count.layout++; break;
      case "UpdateLayoutTree": case "RecalculateStyles":
        work.style += ms; cpu.style += cpuMs; count.style++; break;
      case "Paint": count.paint++; work.paint += ms; cpu.paint += cpuMs; break;
      case "PaintImage": case "RasterTask": case "CompositeLayers":
        work.paint += ms; cpu.paint += cpuMs; break;
    }
  }
  return { value, work, cpu, count };
}

/** Blink's own counters (`Performance.getMetrics`), by name. */
async function counters(cdp: CDPSession): Promise<Record<string, number>> {
  const m = await cdp.send("Performance.getMetrics");
  return Object.fromEntries(m.metrics.map((x) => [x.name, x.value]));
}

async function measure(page: Page, cdp: CDPSession, body: () => Promise<void>): Promise<ScenarioResult> {
  await startProbe(page);
  const before = await counters(cdp);
  const t0 = Date.now();
  const { work, cpu, count } = await traced(cdp, body);
  const wall = Date.now() - t0;
  const after = await counters(cdp);
  const p = await stopProbe(page);
  const frames = stats(p.frames);
  const dropped = p.frames.filter((f) => f > 1.5 * (frames.p50 || 16.7)).length;
  const delta = (k: string) => (after[k] ?? 0) - (before[k] ?? 0);
  return {
    // The gated measures (codetracer-pm PLAT-104 N-D2 (b)): CPU time and
    // counts, which a loaded host disturbs far less than wall time.
    scriptCpuMs: cpu.script,
    layoutCpuMs: cpu.layout,
    styleCpuMs: cpu.style,
    paintCpuMs: cpu.paint,
    layoutCount: delta("LayoutCount"),
    styleCount: delta("RecalcStyleCount"),
    paintCount: count.paint,
    longTaskCount: p.longTasks.length,
    // Reported only: wall-clock measures, which the host's load moves.
    wallMs: wall,
    interaction: stats(p.events),
    frame: frames,
    droppedFrames: dropped,
    longTaskMs: p.longTasks.reduce((a, b) => a + b, 0),
    scriptMs: work.script,
    layoutMs: work.layout,
    styleMs: work.style,
    paintMs: work.paint,
  };
}

/**
 * Resize the app's first window. Electron's main-process context is now and
 * then replaced while a window resizes ("Execution context was destroyed"),
 * which lost about one sample in six; the call is retried once on that.
 */
async function setWindowSize(app: ElectronApplication, w: number, h: number): Promise<void> {
  for (let attempt = 0; ; attempt++) {
    try {
      await app.evaluate(({ BrowserWindow }, [ww, hh]) =>
        BrowserWindow.getAllWindows()[0].setSize(ww, hh), [w, h]);
      return;
    } catch (e) {
      if (attempt > 0 || !/Execution context was destroyed/.test(String(e))) throw e;
    }
  }
}

async function box(page: Page, selector: string) {
  const b = await page.locator(selector).first().boundingBox();
  if (!b) throw new Error(`no visible ${selector}`);
  return b;
}

/**
 * The stress layout: the bundled default's settings and dimensions around a
 * root row of four columns, each a stack of five over a row of two stacks of
 * five — 60 bench panes. Every pane's `content` is the Scratchpad's (read
 * from the bundled default, not hard-coded), its label `benchPane-<n>`.
 */
function stressLayout(): Record<string, unknown> {
  const bundled = JSON.parse(fs.readFileSync(
    path.join(codetracerInstallDir, "src", "config", "default_layout.json"), "utf8"));
  let scratchpad = -1;
  let files: any = null;
  const find = (n: any) => {
    if (n?.componentState?.label?.startsWith("scratchpadComponent")) scratchpad = n.componentState.content;
    if (n?.componentState?.label?.startsWith("filesystemComponent")) files = n;
    for (const c of n?.content ?? []) find(c);
  };
  find(bundled.root);
  if (scratchpad < 0 || !files) throw new Error("the bundled default has no Scratchpad or Files pane");
  let next = 0;
  const benchStack = (size?: string) => ({
    type: "stack",
    ...(size ? { size } : {}),
    activeItemIndex: next % 5,
    content: Array.from({ length: 5 }, () => {
      const id = next++;
      return {
        type: "component", componentType: "genericUiComponent", title: `BENCH ${id}`,
        componentState: { id, label: `benchPane-${id}`, content: scratchpad },
      };
    }),
  });
  const sizes = ["20%", "30%", "25%", "25%"];
  const root = {
    type: "row",
    content: sizes.map((size) => ({
      type: "column", size,
      content: [benchStack("40%"), { type: "row", size: "60%", content: [benchStack(), benchStack()] }],
    })),
  };
  // The desktop resets a saved layout without the Files pane to its default
  // (`index/config.isValidLayoutConfig`), so the real Files pane leads the
  // first stack, on both renderers alike.
  (root.content[0].content[0] as any).content.unshift(files);
  return { ...bundled, root };
}

test.describe("layout renderer performance", () => {
  test.setTimeout(600_000);
  test.use({
    sourcePath: "py_console_logs/main.py",
    launchMode: "trace",
    launchEnv: {
      CODETRACER_LAYOUT_RENDERER: renderer,
      ...(layoutName === "stress" ? { CODETRACER_LAYOUT_BENCH_PANES: "1" } : {}),
    },
    preserveUserLayout: layoutName === "stress",
  });

  // Planted before the launch: a `beforeEach` that requests no fixture runs
  // before the app starts, and the app reads its saved layout once, at start.
  test.beforeEach(() => {
    if (layoutName === "default") return;
    if (layoutName !== "stress") throw new Error(`unknown CT_LAYOUT_PERF_LAYOUT ${layoutName}`);
    fs.mkdirSync(ctUserConfigDir(), { recursive: true });
    fs.writeFileSync(path.join(ctUserConfigDir(), "default_layout.json"),
      JSON.stringify(stressLayout(), null, 2));
  });

  test(`one sample on ${renderer}, ${layoutName} layout`, async ({ ctPage, electronApp }) => {
    if (!outPath) throw new Error("CT_LAYOUT_PERF_OUT is not set");
    const page = ctPage;
    const cdp = await page.context().newCDPSession(page);
    await cdp.send("Performance.enable");
    const scenarios: Record<string, ScenarioResult | { skipped: string }> = {};

    // M1: navigation start to the layout's panes all present. Read from the
    // page's own clock, so the fixture's launch overhead is not in it.
    await new LayoutPage(page).waitForTraceLoaded();
    const mount = await page.evaluate(async () => {
      const deadline = performance.now() + 60_000;
      let last = -1; let stableSince = 0;
      while (performance.now() < deadline) {
        const n = document.querySelectorAll(".lm_goldenlayout .lm_content").length;
        // Mounted means the editor's file is open too: it is the last pane
        // to arrive, after the trace loads, on both renderers.
        const editorOpen = Array.from(document.querySelectorAll(".lm_goldenlayout .lm_tab .lm_title"))
          .some((t) => (t.textContent ?? "").includes("main.py"));
        if (n > 0 && n === last && editorOpen) {
          if (performance.now() - stableSince > 500) return { ms: stableSince, panes: n };
        } else { last = n; stableSince = performance.now(); }
        await new Promise((r) => setTimeout(r, 16));
      }
      return { ms: -1, panes: last };
    });
    // Gated for M1: Blink's layout and style counts from the page's start to
    // the mount (CPU-side counters, as the user's N-D2 decision asks).
    const atMount = await counters(cdp);
    scenarios.M1 = {
      wallMs: mount.ms, panes: mount.panes,
      layoutCount: atMount.LayoutCount ?? 0, styleCount: atMount.RecalcStyleCount ?? 0,
    };

    await installProbes(page);

    // T1: every tab of the stack with the most tabs on its strip (a tab
    // GoldenLayout moved to the overflow list is not clickable), twice round.
    const tabCounts = await page.$$eval(".lm_goldenlayout .lm_stack", (stacks) =>
      stacks.map((s) => s.querySelectorAll(":scope > .lm_header > .lm_tabs > .lm_tab").length));
    const widest = tabCounts.indexOf(Math.max(...tabCounts));
    if (widest < 0 || tabCounts[widest] < 2) {
      scenarios.T1 = { skipped: "no stack with two or more tabs" };
    } else {
      const tabs = page.locator(".lm_goldenlayout .lm_stack").nth(widest).locator(":scope > .lm_header > .lm_tabs > .lm_tab");
      scenarios.T1 = await measure(page, cdp, async () => {
        for (let round = 0; round < 2; round++) {
          for (let i = 0; i < tabCounts[widest]; i++) {
            // Re-counted per click: activating a tab can move another into
            // GoldenLayout's overflow list.
            const shown = await tabs.count();
            await tabs.nth(i % shown).click();
          }
        }
      });
    }

    // R1: 200 pointer steps on the first row splitter, out and back.
    {
      const s = await box(page, ".lm_goldenlayout .lm_splitter.lm_horizontal");
      const x0 = s.x + s.width / 2; const y0 = s.y + s.height / 2;
      scenarios.R1 = await measure(page, cdp, async () => {
        await page.mouse.move(x0, y0);
        await page.mouse.down();
        for (let i = 1; i <= 200; i++) {
          const dx = i <= 100 ? i : 200 - i;
          await page.mouse.move(x0 + dx, y0);
        }
        await page.mouse.up();
      });
    }

    // D1: a tab dragged over 300 points across the layout and dropped back
    // on its own strip, so the arrangement is the same afterwards.
    {
      const root = await box(page, ".lm_goldenlayout");
      const tab = await box(page, ".lm_goldenlayout .lm_stack > .lm_header > .lm_tabs > .lm_tab");
      const hx = tab.x + tab.width / 2; const hy = tab.y + tab.height / 2;
      scenarios.D1 = await measure(page, cdp, async () => {
        await page.mouse.move(hx, hy);
        await page.mouse.down();
        for (let i = 1; i <= 300; i++) {
          const t = i / 300;
          // A loop over the layout: out to the far corner and back home.
          const u = t < 0.5 ? t * 2 : (1 - t) * 2;
          const x = hx + (root.x + root.width * 0.9 - hx) * u;
          const y = hy + (root.y + root.height * 0.9 - hy) * Math.sin(u * Math.PI / 2);
          await page.mouse.move(x, y);
        }
        await page.mouse.move(hx, hy);
        await page.mouse.up();
      });
    }

    // W1: 40 window sizes; every pane reflows on each.
    if (!electronApp) {
      scenarios.W1 = { skipped: "no Electron window to resize" };
    } else {
      const sizes = Array.from({ length: 40 }, (_, i) => [1920 - i * 16, 1080 - i * 9]);
      const original = await electronApp.evaluate(({ BrowserWindow }) => BrowserWindow.getAllWindows()[0].getSize());
      scenarios.W1 = await measure(page, cdp, async () => {
        for (const [w, h] of sizes) {
          await setWindowSize(electronApp, w, h);
          await page.evaluate(() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))));
        }
      });
      await setWindowSize(electronApp, ...(original as [number, number]));
    }

    // A1: a bottom-strip pane docked open and closed, five times.
    if (renderer === "native") {
      scenarios.A1 = { skipped: "the native renderer does not dock auto-hide panes yet" };
    } else {
      const tab = bottomStripTab(page, "BUILD");
      scenarios.A1 = await measure(page, cdp, async () => {
        for (let i = 0; i < 5; i++) {
          await openBottomPanel(page, "BUILD");
          await closeDockedPanelFromTab(page, tab);
        }
      });
      // The pointer is left on the strip tab, whose hover opens the overlay
      // and its backdrop; dismiss them, so the next scenario starts from the
      // layout as it was.
      await page.mouse.move(5, 5);
      await page.keyboard.press("Escape");
      await expect(page.locator("#auto-hide-backdrop")).toBeHidden({ timeout: 15_000 });
    }

    // C1: needs the layout command seam on the desktop, which neither
    // renderer has yet; reported, not left out.
    scenarios.C1 = { skipped: "layout commands do not reach the desktop's renderer yet" };

    // P1: a pane sent to a new window, until that window draws it.
    if (renderer === "native") {
      scenarios.P1 = { skipped: "the native renderer has no popouts yet" };
    } else if (!electronApp) {
      scenarios.P1 = { skipped: "no Electron app to open a window in" };
    } else {
      const tab = page.locator(".lm_goldenlayout .lm_stack > .lm_header > .lm_tabs > .lm_tab").last();
      scenarios.P1 = await measure(page, cdp, async () => {
        const opened = electronApp.waitForEvent("window", { timeout: 60_000 });
        await tab.click({ button: "right" });
        await page.locator(".context-menu-item", { hasText: "Send to New Window" }).first().click();
        const popout = await opened;
        await popout.waitForSelector(".lm_goldenlayout .lm_content", { timeout: 60_000 });
      });
    }

    // Per run, before M2 replaces the arrangement: the heap after a full
    // collection, and the DOM's size.
    await cdp.send("HeapProfiler.collectGarbage");
    const heap = await cdp.send("Runtime.getHeapUsage");
    const metrics = await cdp.send("Performance.getMetrics");
    const nodes = metrics.metrics.find((m) => m.name === "Nodes")?.value ?? -1;
    const layoutNodes = await page.evaluate(() => document.querySelectorAll(".lm_goldenlayout *").length);

    // M2 last: it replaces the arrangement the scenarios above ran on.
    if (renderer === "native") {
      scenarios.M2 = { skipped: "the native renderer cannot restore a layout into a running window yet" };
    } else {
      const resetAction = await page.evaluate(() => {
        const data = (window as any).data;
        const walk = (node: any): number => {
          if (!node) return -1;
          if (node.name === "Reset Layout") return Number(node.action);
          for (const c of node.elements ?? []) {
            const found = walk(c);
            if (found >= 0) return found;
          }
          return -1;
        };
        return walk(data.ui.menuNode);
      });
      if (resetAction < 0) {
        scenarios.M2 = { skipped: "no View > Reset Layout entry" };
      } else {
        scenarios.M2 = await measure(page, cdp, async () => {
          await page.evaluate((action: number) => (window as any).data.actions[action](null), resetAction);
          await page.waitForFunction(() => document.querySelectorAll(
            ".lm_goldenlayout .lm_content .component-container").length > 3, undefined, { timeout: 60_000 });
        });
      }
    }

    fs.mkdirSync(path.dirname(outPath), { recursive: true });
    fs.writeFileSync(outPath, JSON.stringify({
      renderer, layout: layoutName, label, at: new Date().toISOString(),
      heapUsedBytes: heap.usedSize, domNodes: nodes, layoutDomNodes: layoutNodes,
      scenarios,
    }, null, 2));
  });
});
