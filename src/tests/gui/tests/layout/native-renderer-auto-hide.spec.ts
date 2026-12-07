/**
 * Pinning panes to the window's edges on the native layout renderer
 * (`layoutRenderer: native`) does what it does on GoldenLayout, in Electron
 * and in a browser served by `ct host`.
 *
 * Per deployment, two launches on the same recording, one per renderer. Each
 * runs the same real pointer steps; after each, the layout is reduced to a
 * snapshot (`lib/layout-renderer-parity`) together with the tabs on each edge
 * strip. The GoldenLayout launch is the reference, measured in the same run;
 * the native launch must equal it after every step:
 *
 *   1. VARIABLES pinned with its tab's pin button (to the left strip);
 *   2. SCRATCHPAD pinned through its tab menu's "Pin to Right";
 *   3. CALLTRACE dragged to the window's left edge and let go there: the
 *      drop the layout makes of it first, then the pin (`layout
 *      .setupDragToPinListeners`), with what that leaves of the layout;
 *   4. BUILD opened docked from the bottom strip (the layout makes room);
 *   5. BUILD closed again from its strip tab;
 *   6. VARIABLES unpinned from its strip tab's menu (back at the start of
 *      the top row);
 *   7. SCRATCHPAD unpinned the same way (back at the end).
 *
 * No mocks: the real `ct`, Electron or `ct host` with Chromium, the real
 * GoldenLayout and a real recording; every step is pointer input.
 */

import { expect, type Page } from "@playwright/test";
import { test } from "../../lib/fixtures";
import {
  expectNative, expectSame, settled, snapshot, still, type Snapshot,
} from "../../lib/layout-renderer-parity";
import {
  bottomStripTab, closeDockedPanelFromTab, openBottomPanel, stripTab,
  unpinFromStripTabContextMenu, waitForDefaultBottomTabs,
} from "../../page-objects/auto-hide-strip";

type Strips = { left: string[]; right: string[]; bottom: string[] };
type Shot = { layout: Snapshot; strips: Strips };

function tab(page: Page, title: string) {
  return page.locator(".lm_goldenlayout .lm_tab").filter({
    has: page.locator(".lm_title", { hasText: new RegExp(`^${title}$`) }),
  });
}

async function strips(page: Page): Promise<Strips> {
  return page.evaluate(() => {
    const titles = (sel: string) => Array.from(document.querySelectorAll(`${sel} .auto-hide-strip-tab`))
      .map((t) => (t.textContent ?? "").trim());
    return {
      left: titles("#auto-hide-strip-left"),
      right: titles("#auto-hide-strip-right"),
      bottom: titles("#auto-hide-bottom-strip"),
    };
  });
}

async function shot(page: Page): Promise<Shot> {
  // Both renderers size the layout only when told (`updateSize`: a window
  // resize, the docks' two ticks), as GoldenLayout on the desktop does; a
  // strip whose footprint changes after the last tick can leave either one a
  // pixel stale, at a moment that differs run to run. A window `resize`
  // event settles both the same way before they are compared.
  await page.evaluate(() => window.dispatchEvent(new Event("resize")));
  await still(page);
  return { layout: await snapshot(page), strips: await strips(page) };
}

/** A real drag of `title`'s tab to (x, y), let go there. */
async function dragTo(page: Page, title: string, x: number, y: number) {
  const from = await tab(page, title).boundingBox();
  if (!from) throw new Error(`no tab ${title}`);
  const sx = from.x + from.width / 2;
  const sy = from.y + from.height / 2;
  await page.mouse.move(sx, sy);
  await page.mouse.down();
  await page.mouse.move(sx + 20, sy + 20, { steps: 4 });
  await page.mouse.move(x, y, { steps: 12 });
  await page.mouse.move(x + 1, y, { steps: 1 });
  await page.mouse.up();
}

/**
 * Steps 4 and 5 need the docked panel's host (`#auto-hide-docked-bottom`). A
 * page without it docks nothing on either renderer (`auto_hide` logs "docked
 * elements not found"), as `ct host`'s page did on the build this spec was
 * written against; the steps are then skipped on both renderers and the
 * test says so.
 */
async function hasDockedHost(page: Page): Promise<boolean> {
  return (await page.locator("#auto-hide-docked-bottom").count()) > 0;
}

const steps: { name: string; docked?: boolean; run: (page: Page) => Promise<void> }[] = [
  {
    name: "VARIABLES pinned with its tab's pin button",
    run: async (page) => {
      await tab(page, "VARIABLES").hover();
      await tab(page, "VARIABLES").locator(".lm_pin_tab").click();
      await expect(stripTab(page, "VARIABLES")).toBeVisible({ timeout: 15_000 });
    },
  },
  {
    name: "SCRATCHPAD pinned through its tab menu's Pin to Right",
    run: async (page) => {
      await tab(page, "SCRATCHPAD").click({ button: "right" });
      const item = page.locator("#context-menu-container .context-menu-item", { hasText: /^Pin to Right$/ });
      await expect(item).toBeVisible({ timeout: 15_000 });
      await item.click();
      await expect(stripTab(page, "SCRATCHPAD")).toBeVisible({ timeout: 15_000 });
    },
  },
  {
    name: "CALLTRACE dragged to the window's left edge",
    run: async (page) => {
      const h = await page.evaluate(() => window.innerHeight);
      await dragTo(page, "CALLTRACE", 20, Math.round(h / 2));
      await expect(stripTab(page, "CALLTRACE")).toBeVisible({ timeout: 15_000 });
    },
  },
  {
    name: "BUILD opened docked from the bottom strip",
    docked: true,
    run: async (page) => { await openBottomPanel(page, "BUILD"); },
  },
  {
    name: "BUILD closed from its strip tab",
    docked: true,
    run: async (page) => {
      await closeDockedPanelFromTab(page, bottomStripTab(page, "BUILD"));
      // The pointer rests on the strip tab, whose hover opens the overlay.
      await page.mouse.move(400, 300);
      await page.keyboard.press("Escape");
      await expect(page.locator("#auto-hide-backdrop")).toBeHidden({ timeout: 15_000 });
    },
  },
  {
    name: "VARIABLES unpinned from its strip tab's menu",
    run: async (page) => {
      await unpinFromStripTabContextMenu(page, stripTab(page, "VARIABLES"));
      await expect(tab(page, "VARIABLES")).toBeVisible({ timeout: 15_000 });
    },
  },
  {
    name: "SCRATCHPAD unpinned from its strip tab's menu",
    run: async (page) => {
      await unpinFromStripTabContextMenu(page, stripTab(page, "SCRATCHPAD"));
      await expect(tab(page, "SCRATCHPAD")).toBeVisible({ timeout: 15_000 });
    },
  },
];

for (const deploymentMode of ["electron", "web"] as const) {
  const reference: (Shot | null)[] = [];

  test.describe(deploymentMode, () => {
    test.describe.configure({ mode: "serial" });

    const launch = (renderer: string) => ({
      deploymentMode,
      sourcePath: "py_console_logs/main.py",
      launchMode: "trace" as const,
      launchEnv: { CODETRACER_LAYOUT_RENDERER: renderer },
    });

    test.describe(`${deploymentMode}: GoldenLayout (the reference)`, () => {
      test.use(launch("goldenlayout"));
      test("records what pinning does on GoldenLayout", async ({ ctPage }) => {
        await settled(ctPage);
        await waitForDefaultBottomTabs(ctPage);
        const docked = await hasDockedHost(ctPage);
        if (!docked) {
          test.info().annotations.push({ type: "skipped steps",
            description: "no #auto-hide-docked-bottom on this page: steps 4 and 5 not run" });
        }
        for (const step of steps) {
          if (step.docked && !docked) { reference.push(null); continue; }
          await step.run(ctPage);
          reference.push(await shot(ctPage));
        }
        expect(reference[0]?.strips.left, steps[0].name).toContain("VARIABLES");
        expect(reference[1]?.strips.right, steps[1].name).toContain("SCRATCHPAD");
        expect(reference[2]?.strips.left, steps[2].name).toContain("CALLTRACE");
      });
    });

    test.describe(`${deploymentMode}: the native renderer`, () => {
      test.use(launch("native"));
      test("pinning does what it does on GoldenLayout", async ({ ctPage }) => {
        test.skip(reference.length !== steps.length, "the GoldenLayout reference did not run");
        await settled(ctPage);
        await expectNative(ctPage);
        await waitForDefaultBottomTabs(ctPage);
        for (let i = 0; i < steps.length; i++) {
          const ref = reference[i];
          if (ref === null) {
            // Skipped on GoldenLayout; the page must lack the host here too.
            expect(await hasDockedHost(ctPage), `${steps[i].name}: the docked host`).toBe(false);
            continue;
          }
          await steps[i].run(ctPage);
          const now = await shot(ctPage);
          expect(now.strips, `${steps[i].name}: the edge strips`).toEqual(ref.strips);
          expectSame(now.layout, ref.layout, steps[i].name);
        }
      });
    });
  });
}
