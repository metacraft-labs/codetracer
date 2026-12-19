/**
 * The native layout renderer sends a pane to another window and takes one in
 * as GoldenLayout's path does (PLAT-104 S7; `GUI/Multi-Window-Tab-Management.md`
 * §"Panel Transfer"). Electron only: the web has no second window
 * (`capMultiWindow` is absent there).
 *
 * Two launches on the same recording, one per renderer
 * (`CODETRACER_LAYOUT_RENDERER` through the fixture's `launchEnv`), run the
 * same steps with real input. After each step both windows' layouts are
 * reduced to snapshots (`lib/layout-renderer-parity`). The GoldenLayout launch
 * is the reference, measured in the same run, and the native launch must equal
 * it after every step:
 *
 *   1. "Send to New Window" on EVENT LOG's tab menu: the pane leaves the first
 *      window, whose layout folds as after a close, and a second window opens
 *      with only that pane (`index/window.panelOnlyLayout`);
 *   2. "Send to: <the second window>" on CALLTRACE's tab menu: the pane leaves
 *      the first window and arrives in the second, placed by GoldenLayout's
 *      `addItem` on the top item at index 0 (a top row: a new stack at its
 *      start);
 *   3. closing the second window leaves the first as it was.
 *
 * No mocks: the real `ct`, Electron, the real GoldenLayout, the main process's
 * real routing, and a real recording.
 */

import { expect, type ElectronApplication, type Page } from "@playwright/test";
import { test } from "../../lib/fixtures";
import {
  expectNative, expectSame, settled, snapshot, still, type Snapshot,
} from "../../lib/layout-renderer-parity";

function tab(page: Page, title: string) {
  return page.locator(".lm_goldenlayout .lm_tab").filter({
    has: page.locator(".lm_title", { hasText: new RegExp(`^${title}$`) }),
  });
}

async function chooseFromTabMenu(page: Page, title: string, entry: RegExp) {
  await tab(page, title).click({ button: "right" });
  const item = page.locator(".context-menu-item").filter({ hasText: entry });
  await expect(item.first()).toBeVisible({ timeout: 15_000 });
  await item.first().click();
}

type Shots = { first: Snapshot; second: Snapshot | null };

async function shots(first: Page, second: Page | null): Promise<Shots> {
  await still(first, false);
  if (second) await still(second, false);
  return {
    first: await snapshot(first, false),
    second: second ? await snapshot(second, false) : null,
  };
}

/** The steps, run on one launch; returns each step's snapshots of both windows. */
async function run(page: Page, app: ElectronApplication,
  onSecond: (second: Page) => Promise<void> = async () => {}): Promise<Shots[]> {
  const out: Shots[] = [];

  // 1. Send to New Window.
  const second = await test.step("Send to New Window opens a second window", async () => {
    const opened = app.waitForEvent("window", { timeout: 60_000 });
    await chooseFromTabMenu(page, "EVENT LOG", /^Send to New Window$/);
    return opened;
  });
  await test.step("EVENT LOG left the first window and shows in the second", async () => {
    await expect(tab(page, "EVENT LOG")).toHaveCount(0, { timeout: 30_000 });
    await expect(tab(second, "EVENT LOG")).toHaveCount(1, { timeout: 120_000 });
    await onSecond(second);
  });
  out.push(await test.step("both windows settle (1)", () => shots(page, second)));

  // 2. Send to: the second window. The main process lists it once it opened
  // (`CODETRACER::windows-changed`).
  await test.step("Send to: the second window", () =>
    chooseFromTabMenu(page, "CALLTRACE", /^Send to: /));
  await test.step("CALLTRACE moved to the second window", async () => {
    await expect(tab(page, "CALLTRACE")).toHaveCount(0, { timeout: 30_000 });
    await expect(tab(second, "CALLTRACE")).toHaveCount(1, { timeout: 60_000 });
  });
  out.push(await test.step("both windows settle (2)", () => shots(page, second)));

  // 3. Close the second window; the first keeps its layout.
  await test.step("the second window closes", async () => {
    // Closed from its own page: `BrowserWindow.getAllWindows()` is not in the
    // order the windows opened, so its last entry can be the first window.
    await second.evaluate(() => window.close());
    await expect.poll(() => app.windows().length, { timeout: 30_000 }).toBe(1);
    expect(page.isClosed(), "the first window is still open").toBe(false);
  });
  out.push(await test.step("the first window settles (3)", () => shots(page, null)));
  return out;
}

const names = [
  "Send to New Window", "Send to: the second window", "closing the second window",
];
const reference: Shots[] = [];

test.describe("electron", () => {
  test.describe.configure({ mode: "serial" });
  test.setTimeout(300_000);

  const launch = (renderer: string) => ({
    deploymentMode: "electron" as const,
    sourcePath: "py_console_logs/main.py",
    launchMode: "trace" as const,
    launchEnv: { CODETRACER_LAYOUT_RENDERER: renderer },
  });

  test.describe("electron: GoldenLayout (the reference)", () => {
    test.use(launch("goldenlayout"));
    test("records what sending panes between windows does on GoldenLayout", async ({ ctPage, electronApp }) => {
      await settled(ctPage, false);
      reference.push(...await run(ctPage, electronApp!));
      expect(reference.length).toBe(names.length);
      // The arrived pane gets a stack of its own (`addItem` on the top row): one more than the second
      // window had before, whatever else that window opened with (it also opens its session's editor).
      expect(reference[1].second?.stacks.length, "the arrived pane has its own stack")
        .toBe((reference[0].second?.stacks.length ?? 0) + 1);
    });
  });

  test.describe("electron: the native renderer", () => {
    test.use(launch("native"));
    test("sends and takes panes between windows as GoldenLayout does", async ({ ctPage, electronApp }) => {
      test.skip(reference.length !== names.length, "the GoldenLayout reference did not run");
      await settled(ctPage, false);
      await expectNative(ctPage);
      // The window opened for the sent pane is the native renderer's too.
      const native = await run(ctPage, electronApp!, (second) => expectNative(second));
      for (let i = 0; i < names.length; i++) {
        expectSame(native[i].first, reference[i].first, `${names[i]}: the first window`);
        if (reference[i].second) {
          expect(native[i].second, `${names[i]}: a second window`).not.toBeNull();
          expectSame(native[i].second!, reference[i].second!, `${names[i]}: the second window`);
        }
      }
    });
  });
});
