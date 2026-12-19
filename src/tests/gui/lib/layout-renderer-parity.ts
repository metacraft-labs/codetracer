/**
 * The two-renderer comparison the native layout renderer's parity specs share
 * (`tests/layout/native-renderer-*.spec.ts`): what the layout draws, reduced
 * to a value two launches can be compared by — GoldenLayout's run is the
 * reference, measured in the same Playwright run, and the native renderer's
 * must equal it.
 *
 * A snapshot is the layout's DOM from `lm_goldenlayout` down to each pane's
 * `lm_content` (depth, tag, `lm_*` classes, visibility, and where each tab
 * sits: on its strip or in the overflow list), every stack's and splitter's
 * box relative to the layout, every stack's tab titles and whether its shown
 * pane has content.
 */

import { expect, type ElectronApplication, type Page } from "@playwright/test";
import { LayoutPage } from "../page-objects/layout-page";

export type Box = { x: number; y: number; w: number; h: number };
export type StackShape = Box & { tabs: string[]; titles: string[]; shownHasContent: boolean };
export type Snapshot = { dom: string[]; stacks: StackShape[]; splitters: Box[] };

/**
 * Everything the comparison reads. `keepFocus`: compare GoldenLayout's
 * focus classes too (`lm_focused`), for a spec whose steps set the focus the
 * same way on both renderers; left out otherwise, since the pointer moves it.
 */
export async function snapshot(page: Page, keepFocus = false): Promise<Snapshot> {
  return page.evaluate((keepFocus: boolean) => {
    const root = document.querySelector(".lm_goldenlayout.lm_root") as HTMLElement | null;
    if (!root) return { dom: [], stacks: [], splitters: [] };
    const r = root.getBoundingClientRect();
    const box = (e: Element) => {
      const b = e.getBoundingClientRect();
      return { x: b.left - r.left, y: b.top - r.top, w: b.width, h: b.height };
    };
    const dom: string[] = [];
    const walk = (e: Element, depth: number) => {
      const cls = Array.from(e.classList)
        .filter((c) => c.startsWith("lm_") && c !== "lm_selected" && (keepFocus || c !== "lm_focused"))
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
      const tabEls = Array.from(s.querySelectorAll(":scope > .lm_header .lm_tab"));
      return {
        ...box(s),
        tabs: tabEls.map((t) => (t.querySelector(".lm_title")?.textContent ?? "").trim()),
        titles: tabEls.map((t) => (t as HTMLElement).title),
        shownHasContent: !!shown && shown.querySelectorAll("*").length > 0,
      };
    }).sort((a, b) => a.x - b.x || a.y - b.y);
    const splitters = Array.from(root.querySelectorAll(".lm_splitter")).map(box)
      .sort((a, b) => a.x - b.x || a.y - b.y);
    return { dom, stacks, splitters };
  }, keepFocus);
}

/** The trace is loaded, the source file has its tab, and the layout is still. */
export async function settled(page: Page, keepFocus = false): Promise<void> {
  await new LayoutPage(page).waitForTraceLoaded();
  await expect.poll(async () => page.locator(".lm_goldenlayout .lm_tab .lm_title")
    .filter({ hasText: "main.py" }).count(), { timeout: 60_000 }).toBeGreaterThan(0);
  await still(page, keepFocus);
}

/** The layout has stopped changing. */
export async function still(page: Page, keepFocus = false): Promise<void> {
  let last = "";
  await expect.poll(async () => {
    const now = JSON.stringify(await snapshot(page, keepFocus));
    const same = now === last;
    last = now;
    return same;
  }, { timeout: 30_000, intervals: [500] }).toBe(true);
}

/** The window (Electron) or the viewport (a browser) at `width` x `height`. */
export async function resize(page: Page, electronApp: ElectronApplication | null | undefined,
  width = 1400, height = 900): Promise<void> {
  if (electronApp) {
    await electronApp.evaluate(({ BrowserWindow }, [w, h]) =>
      BrowserWindow.getAllWindows()[0].setSize(w, h), [width, height]);
  } else {
    await page.setViewportSize({ width, height });
  }
}

/** The native renderer drew this window: GoldenLayout never ran in it. */
export async function expectNative(page: Page): Promise<void> {
  expect(await page.evaluate(() => !!(window as any).data?.ui?.nativeDock)).toBe(true);
}

/** `native` equals `reference`: the DOM, every box to 0.5 px, the tabs. */
export function expectSame(native: Snapshot, reference: Snapshot, when: string): void {
  expect(native.dom, `${when}: GoldenLayout's elements, classes and nesting`)
    .toEqual(reference.dom);
  expect(native.stacks.length, `${when}: stacks`).toBe(reference.stacks.length);
  for (let i = 0; i < reference.stacks.length; i++) {
    const a = reference.stacks[i]; const b = native.stacks[i];
    for (const k of ["x", "y", "w", "h"] as const) {
      expect(Math.abs(a[k] - b[k]), `${when}: stack ${i} ${k}`).toBeLessThanOrEqual(0.5);
    }
    expect(b.tabs, `${when}: stack ${i} tabs`).toEqual(a.tabs);
    expect(b.titles, `${when}: stack ${i} tab titles`).toEqual(a.titles);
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
