/**
 * The desktop's native layout renderer (`layoutRenderer: native`), its first
 * slice: the layout drawn from the shared docking core, beside GoldenLayout,
 * in Electron and in a browser served by `ct host`.
 *
 * Per deployment, two launches on the same recording, one per renderer
 * (`CODETRACER_LAYOUT_RENDERER` through the fixture's `launchEnv`, which
 * reaches the Electron app and `ct host` alike). The GoldenLayout launch is the
 * reference, measured in the same run; nothing is compared with a stored
 * number. At the window's first size and after a resize, the native launch
 * must draw:
 *
 *   1. GoldenLayout's DOM: the same elements with the same `lm_*` classes in
 *      the same nesting and the same visibility, from `lm_goldenlayout` down
 *      to each pane's `lm_content` (the pane's own DOM is the pane's, and is
 *      the same code on both paths);
 *   2. GoldenLayout's geometry: every stack and every splitter in the same
 *      place at the same size, to the pixel, and every stack with the same tab
 *      titles in the same order — the editor's stack with its file included;
 *   3. the panes: each stack's shown pane has content in its `lm_content`, as
 *      under GoldenLayout (the same mount runs on both paths);
 *   4. the window's size followed: after the resize, 1 and 2 hold again.
 *
 * No mocks: the real `ct`, Electron or `ct host` with Chromium, the real
 * GoldenLayout and a real recording.
 */

import { expect, type ElectronApplication, type Page } from "@playwright/test";
import { test } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";

type Box = { x: number; y: number; w: number; h: number };
type StackShape = Box & { tabs: string[]; shownHasContent: boolean };
type Snapshot = { dom: string[]; stacks: StackShape[]; splitters: Box[] };

/** Everything the comparison reads, relative to the layout's root. */
async function snapshot(page: Page): Promise<Snapshot> {
  return page.evaluate(() => {
    const root = document.querySelector(".lm_goldenlayout.lm_root") as HTMLElement | null;
    if (!root) return { dom: [], stacks: [], splitters: [] };
    const r = root.getBoundingClientRect();
    const box = (e: Element) => {
      const b = e.getBoundingClientRect();
      return { x: b.left - r.left, y: b.top - r.top, w: b.width, h: b.height };
    };
    // The DOM, as lines of depth, tag, `lm_*` classes and visibility. State
    // that follows focus (`lm_focused`, `lm_selected`) is left out: it follows
    // the pointer and the keyboard, not the renderer.
    const dom: string[] = [];
    const walk = (e: Element, depth: number) => {
      const cls = Array.from(e.classList)
        .filter((c) => c.startsWith("lm_") && c !== "lm_focused" && c !== "lm_selected")
        .sort().join(".");
      const hidden = getComputedStyle(e).display === "none" ? " hidden" : "";
      dom.push(`${depth} ${e.tagName.toLowerCase()}${cls ? "." + cls : ""}${hidden}`);
      if (e.classList.contains("lm_content")) return;
      for (const c of Array.from(e.children)) walk(c, depth + 1);
    };
    walk(root, 0);
    const stacks = Array.from(root.querySelectorAll(".lm_stack")).map((s) => {
      const shown = Array.from(s.querySelectorAll(":scope > .lm_items > * > .lm_content"))
        .find((c) => getComputedStyle(c.parentElement as Element).display !== "none");
      return {
        ...box(s),
        tabs: Array.from(s.querySelectorAll(":scope > .lm_header .lm_tab .lm_title"))
          .map((t) => (t.textContent ?? "").trim()),
        shownHasContent: !!shown && shown.querySelectorAll("*").length > 0,
      };
    }).sort((a, b) => a.x - b.x || a.y - b.y);
    const splitters = Array.from(root.querySelectorAll(".lm_splitter")).map(box)
      .sort((a, b) => a.x - b.x || a.y - b.y);
    return { dom, stacks, splitters };
  });
}

/** The trace is loaded, the source file has its tab, and the layout is still. */
async function settled(page: Page): Promise<void> {
  await new LayoutPage(page).waitForTraceLoaded();
  await expect.poll(async () => page.locator(".lm_goldenlayout .lm_tab .lm_title")
    .filter({ hasText: "main.py" }).count(), { timeout: 60_000 }).toBeGreaterThan(0);
  let last = "";
  await expect.poll(async () => {
    const now = JSON.stringify(await snapshot(page));
    const still = now === last;
    last = now;
    return still;
  }, { timeout: 30_000, intervals: [500] }).toBe(true);
}

async function resize(page: Page, electronApp: ElectronApplication | null | undefined): Promise<void> {
  if (electronApp) {
    await electronApp.evaluate(({ BrowserWindow }) =>
      BrowserWindow.getAllWindows()[0].setSize(1400, 900));
  } else {
    await page.setViewportSize({ width: 1400, height: 900 });
  }
  await settled(page);
}

function expectSame(native: Snapshot, reference: Snapshot, when: string): void {
  // 1. The DOM.
  expect(native.dom, `${when}: GoldenLayout's elements, classes and nesting`)
    .toEqual(reference.dom);
  // 2. The geometry and the tabs.
  expect(native.stacks.length, `${when}: stacks`).toBe(reference.stacks.length);
  for (let i = 0; i < reference.stacks.length; i++) {
    const a = reference.stacks[i]; const b = native.stacks[i];
    for (const k of ["x", "y", "w", "h"] as const) {
      expect(Math.abs(a[k] - b[k]), `${when}: stack ${i} ${k}`).toBeLessThanOrEqual(0.5);
    }
    expect(b.tabs, `${when}: stack ${i} tabs`).toEqual(a.tabs);
    // 3. The shown pane is mounted wherever GoldenLayout's is.
    expect(b.shownHasContent, `${when}: stack ${i} (${a.tabs.join(",")}) pane content`)
      .toBe(a.shownHasContent);
  }
  expect(native.splitters.length, `${when}: splitters`).toBe(reference.splitters.length);
  for (let i = 0; i < reference.splitters.length; i++) {
    for (const k of ["x", "y", "w", "h"] as const) {
      expect(Math.abs(reference.splitters[i][k] - native.splitters[i][k]),
        `${when}: splitter ${i} ${k}`).toBeLessThanOrEqual(0.5);
    }
  }
}

for (const deploymentMode of ["electron", "web"] as const) {
  const reference: { first?: Snapshot; resized?: Snapshot } = {};

  test.describe(deploymentMode, () => {
    // In order, per deployment: the native test compares against the reference
    // the GoldenLayout test of the same deployment recorded in this run. The
    // two deployments are independent of each other.
    test.describe.configure({ mode: "serial" });

    test.describe(`${deploymentMode}: GoldenLayout (the reference)`, () => {
      test.use({
        deploymentMode,
        sourcePath: "py_console_logs/main.py",
        launchMode: "trace",
        launchEnv: { CODETRACER_LAYOUT_RENDERER: "goldenlayout" },
      });
      test("records what GoldenLayout draws", async ({ ctPage, electronApp }) => {
        await settled(ctPage);
        reference.first = await snapshot(ctPage);
        expect(reference.first.stacks.length).toBeGreaterThan(2);
        expect(reference.first.dom[0]).toContain("lm_goldenlayout");
        await resize(ctPage, electronApp);
        reference.resized = await snapshot(ctPage);
      });
    });

    test.describe(`${deploymentMode}: the native renderer`, () => {
      test.use({
        deploymentMode,
        sourcePath: "py_console_logs/main.py",
        launchMode: "trace",
        launchEnv: { CODETRACER_LAYOUT_RENDERER: "native" },
      });
      test("draws what GoldenLayout draws, mounts the panes and follows the window",
        async ({ ctPage, electronApp }) => {
          test.skip(!reference.first || !reference.resized,
            "the GoldenLayout reference did not run");
          await settled(ctPage);
          // The native renderer drew this window: GoldenLayout never ran in it.
          expect(await ctPage.evaluate(() =>
            !!(window as any).data?.ui?.nativeDock)).toBe(true);
          expectSame(await snapshot(ctPage), reference.first!, "first size");
          await resize(ctPage, electronApp);
          expectSame(await snapshot(ctPage), reference.resized!, "after the resize");
        });
    });
  });
}
