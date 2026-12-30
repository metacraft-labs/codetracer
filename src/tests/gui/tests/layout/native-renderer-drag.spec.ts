/**
 * Dragging tabs on the native layout renderer (`layoutRenderer: native`)
 * does what dragging them on GoldenLayout does, in Electron and in a browser
 * served by `ct host`.
 *
 * Per deployment, two launches on the same recording, one per renderer. Each
 * runs the same real mouse drags — press on a tab, move in steps, hold over
 * the target, release — and, while the pointer is held over the target,
 * records what the drag draws (the drag proxy's title and size, the drop
 * indicator's box, where the tab-drop placeholder sits); after each release
 * the layout is reduced to a snapshot (`lib/layout-renderer-parity`). The
 * GoldenLayout launch is the reference, measured in the same run; the native
 * launch must equal it after every step:
 *
 *   1. a tab dragged to the front of its own strip (reordering);
 *   2. a tab dropped at the end of another stack's strip;
 *   3. a tab dropped on another stack's right edge (beside it in its row);
 *   4. a tab dropped on another stack's bottom half (a new column);
 *   5. a tab dropped near the layout's top edge (GoldenLayout decides between the top side band and the stack header there).
 *
 * GoldenLayout's own drop zones are the reference, with no centre "join"
 * box: the native desktop path mirrors GoldenLayout exactly.
 *
 * No mocks: the real `ct`, Electron or `ct host` with Chromium, the real
 * GoldenLayout and a real recording; every step is pointer input.
 */

import { expect, type ElectronApplication, type Page } from "@playwright/test";
import { test } from "../../lib/fixtures";
import {
  expectNative, expectSame, settled, snapshot, still, type Snapshot,
} from "../../lib/layout-renderer-parity";

type Target = (page: Page) => Promise<{ x: number; y: number }>;
type Step = { name: string; tab: string; target: Target };

function tab(page: Page, title: string) {
  return page.locator(".lm_goldenlayout .lm_tab").filter({
    has: page.locator(".lm_title", { hasText: new RegExp(`^${title}$`) }),
  });
}

async function boxOf(page: Page, selector: string) {
  const b = await page.locator(selector).first().boundingBox();
  if (!b) throw new Error(`no box for ${selector}`);
  return b;
}

/** The content box of the stack whose tab strip holds `title`. */
async function stackContent(page: Page, title: string) {
  const b = await page.evaluate((title: string) => {
    for (const stack of Array.from(document.querySelectorAll(".lm_goldenlayout .lm_stack"))) {
      const titles = Array.from(stack.querySelectorAll(":scope > .lm_header .lm_title"))
        .map((t) => (t.textContent ?? "").trim());
      if (titles.includes(title)) {
        const items = stack.querySelector(":scope > .lm_items");
        if (!items) return null;
        const r = items.getBoundingClientRect();
        return { x: r.left, y: r.top, width: r.width, height: r.height };
      }
    }
    return null;
  }, title);
  if (!b) throw new Error(`no stack for ${title}`);
  return b;
}

const steps: Step[] = [
  {
    name: "VCS to the front of its own strip",
    tab: "VCS",
    target: async (page) => {
      const b = await tab(page, "FILES").boundingBox();
      if (!b) throw new Error("no FILES tab");
      return { x: b.x + b.width * 0.25, y: b.y + b.height / 2 };
    },
  },
  {
    name: "EVENT LOG to the end of the VARIABLES strip",
    tab: "EVENT LOG",
    target: async (page) => {
      const b = await tab(page, "SCRATCHPAD").boundingBox();
      if (!b) throw new Error("no SCRATCHPAD tab");
      return { x: b.x + b.width * 0.75, y: b.y + b.height / 2 };
    },
  },
  {
    name: "SCRATCHPAD to the right edge of the CALLTRACE stack",
    tab: "SCRATCHPAD",
    target: async (page) => {
      const c = await stackContent(page, "CALLTRACE");
      return { x: c.x + c.width * 0.9, y: c.y + c.height / 2 };
    },
  },
  {
    name: "TERMINAL OUTPUT to the bottom of the FILES stack",
    tab: "TERMINAL OUTPUT",
    target: async (page) => {
      const c = await stackContent(page, "FILES");
      return { x: c.x + c.width / 2, y: c.y + c.height * 0.8 };
    },
  },
  {
    // The top band, not a left or right one: on GoldenLayout the desktop
    // pins a tab dropped within 40 px of the window's left, right or bottom
    // edge (`setupDragToPinListeners`), which is the auto-hide slice's.
    name: "AGENT ACTIVITY near the layout's top edge",
    tab: "AGENT ACTIVITY",
    target: async (page) => {
      const g = await boxOf(page, ".lm_goldenlayout.lm_root");
      return { x: g.x + g.width / 2, y: g.y + 20 };
    },
  },
];

/** A real drag of `title` to `target`; what it drew while held there. */
async function drag(page: Page, title: string, target: Target) {
  const from = await tab(page, title).boundingBox();
  if (!from) throw new Error(`no tab ${title}`);
  const sx = from.x + from.width / 2;
  const sy = from.y + from.height / 2;
  await page.mouse.move(sx, sy);
  await page.mouse.down();
  // Past GoldenLayout's 10 px threshold first, then to the target.
  await page.mouse.move(sx + 20, sy + 20, { steps: 4 });
  const to = await target(page);
  await page.mouse.move(to.x, to.y, { steps: 12 });
  await page.mouse.move(to.x + 1, to.y, { steps: 1 });
  const held = await page.evaluate(() => {
    const proxy = document.querySelector(".lm_dragProxy") as HTMLElement | null;
    const indicator = document.querySelector(".lm_dropTargetIndicator") as HTMLElement | null;
    const placeholder = document.querySelector(".lm_drop_tab_placeholder") as HTMLElement | null;
    const visible = indicator !== null && getComputedStyle(indicator).display !== "none";
    return {
      proxy: proxy === null ? null : {
        title: proxy.querySelector(".lm_title")?.textContent ?? "",
        box: [Math.round(proxy.offsetWidth), Math.round(proxy.offsetHeight)],
      },
      // The box the indicator is told to cover (its inline style), not where
      // it is drawn at this instant: GoldenLayout's stylesheet animates the
      // indicator between boxes (`transition`), so a read mid-move would
      // catch it part way.
      indicator: visible
        ? ["left", "top", "width", "height"].map((k) =>
          Math.round(parseFloat((indicator as HTMLElement).style.getPropertyValue(k)) || 0))
        : null,
      placeholder: placeholder !== null && placeholder.isConnected
        ? Array.from(placeholder.parentElement?.children ?? []).indexOf(placeholder) : -1,
    };
  });
  await page.mouse.up();
  return held;
}

for (const deploymentMode of ["electron", "web"] as const) {
  const reference: { shots: Snapshot[]; held: unknown[] } = { shots: [], held: [] };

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
      test("records what GoldenLayout's tab drags do", async ({ ctPage }) => {
        await settled(ctPage);
        for (const step of steps) {
          reference.held.push(await drag(ctPage, step.tab, step.target));
          await still(ctPage);
          reference.shots.push(await snapshot(ctPage));
        }
        // Every drag drew GoldenLayout's proxy. (Its title is the component
        // item's, which the desktop never sets: GoldenLayout shows the
        // component type there, and the native renderer must too.)
        for (let i = 0; i < steps.length; i++) {
          expect((reference.held[i] as any).proxy, steps[i].name).not.toBeNull();
        }
      });
    });

    test.describe(`${deploymentMode}: the native renderer`, () => {
      test.use(launch("native"));
      test("its tab drags do what GoldenLayout's do", async ({ ctPage }) => {
        test.skip(reference.shots.length !== steps.length, "the GoldenLayout reference did not run");
        await settled(ctPage);
        await expectNative(ctPage);
        for (let i = 0; i < steps.length; i++) {
          const held = await drag(ctPage, steps[i].tab, steps[i].target);
          expect(held, `${steps[i].name}: what the drag drew`).toEqual(reference.held[i]);
          await still(ctPage);
          expectSame(await snapshot(ctPage), reference.shots[i], steps[i].name);
        }
      });
    });
  });
}
