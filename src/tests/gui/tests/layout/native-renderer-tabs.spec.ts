/**
 * The native layout renderer's tabs (`layoutRenderer: native`) behave as
 * GoldenLayout's do, in Electron and in a browser served by `ct host`.
 *
 * Per deployment, two launches on the same recording, one per renderer
 * (`CODETRACER_LAYOUT_RENDERER` through the fixture's `launchEnv`). Each runs
 * the same steps with real input, and after each step the layout is reduced
 * to a snapshot (`lib/layout-renderer-parity`: the DOM with GoldenLayout's
 * focus classes, every stack and splitter box, every tab's text and title).
 * The GoldenLayout launch is the reference, measured in the same run; the
 * native launch must equal it after every step:
 *
 *   1. a click on an inactive tab activates it and focuses its pane;
 *   2. a click on another stack's tab moves the focus there;
 *   3. an inactive tab's close button closes it;
 *   4. closing a stack's only tab removes the stack, and its column, and the
 *      row's other regions take the room as GoldenLayout gives it;
 *   5. a tab's right-click menu lists the same entries;
 *   6. a pane's title set through its layout item (`setTitle`, how the editor
 *      retitles a renamed file's tab) shows on its tab;
 *   7. at a narrow window, the same tabs are in the overflow list (none: the
 *      desktop's tabs shrink to share their strip, so GoldenLayout never finds
 *      one that does not fit — measured down to a 420 px window — and the
 *      native renderer, running GoldenLayout's own overflow rule over the same
 *      stylesheet, moves none either).
 *
 * No mocks: the real `ct`, Electron or `ct host` with Chromium, the real
 * GoldenLayout and a real recording. Step 6 reaches the pane's layout item
 * through `window.data`, the one place the steps are not user input: no
 * user action retitles a generic pane's tab, and the editor's rename path
 * needs a file rename the recording cannot make.
 */

import { expect, type ElectronApplication, type Page } from "@playwright/test";
import { test } from "../../lib/fixtures";
import {
  expectNative, expectSame, resize, settled, snapshot, still, type Snapshot,
} from "../../lib/layout-renderer-parity";

type Step = { name: string; run: (page: Page, app: ElectronApplication | null | undefined) => Promise<unknown> };

function tab(page: Page, title: string) {
  return page.locator(".lm_goldenlayout .lm_tab").filter({
    has: page.locator(".lm_title", { hasText: new RegExp(`^${title}$`) }),
  });
}

const steps: Step[] = [
  { name: "activate VCS", run: (page) => tab(page, "VCS").click() },
  { name: "focus SCRATCHPAD", run: (page) => tab(page, "SCRATCHPAD").click() },
  {
    name: "close AGENT ACTIVITY with its close button",
    run: async (page) => {
      const t = tab(page, "AGENT ACTIVITY");
      await t.hover();
      await t.locator(".lm_close_tab").click();
    },
  },
  {
    name: "close TESTS, its stack's only tab",
    run: async (page) => {
      const t = tab(page, "TESTS");
      await t.hover();
      await t.locator(".lm_close_tab").click();
    },
  },
  {
    name: "the tab menu",
    run: async (page) => {
      await tab(page, "EVENT LOG").click({ button: "right" });
      const items = page.locator(".context-menu-item");
      await expect(items.first()).toBeVisible({ timeout: 15_000 });
      const names = (await items.allTextContents()).map((s) => s.trim());
      await page.keyboard.press("Escape");
      await expect(items.first()).toBeHidden({ timeout: 15_000 });
      return names;
    },
  },
  {
    name: "a title set on the pane",
    run: (page) => page.evaluate(() => {
      const data = (window as any).data;
      const mapping = data.ui.componentMapping;
      const seen: string[] = [];
      for (const content of Object.keys(mapping)) {
        for (const id of Object.keys(mapping[content] ?? {})) {
          const item = mapping[content][id]?.layoutItem;
          if (!item || typeof item.toConfig !== "function") continue;
          const label = item.toConfig()?.componentState?.label;
          seen.push(String(label));
          if (label === "scratchpadComponent-0") {
            item.setTitle("NOTES");
            return true;
          }
        }
      }
      return seen.join(",");
    }),
  },
  {
    name: "a narrow window",
    run: async (page, app) => {
      await resize(page, app, 820, 700);
      await still(page, true);
      return page.locator(".lm_goldenlayout .lm_tabdropdown_list .lm_tab").count();
    },
  },
];

for (const deploymentMode of ["electron", "web"] as const) {
  const reference: { shots: Snapshot[]; results: unknown[] } = { shots: [], results: [] };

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
      test("records what GoldenLayout's tabs do", async ({ ctPage, electronApp }) => {
        await settled(ctPage, true);
        for (const step of steps) {
          reference.results.push(await step.run(ctPage, electronApp));
          // Move to a corner so the tooltip system restores any title attribute
          // it temporarily removed: on pointerdown it only hides the tooltip box
          // (not the title), so a hover-and-click leaves title="" until the
          // pointer moves to another element and leave() fires.
          await ctPage.mouse.move(1, 1);
          await still(ctPage, true);
          reference.shots.push(await snapshot(ctPage, true));
        }
        expect(reference.results[5], "the Scratchpad pane has a layout item").toBe(true);
      });
    });

    test.describe(`${deploymentMode}: the native renderer`, () => {
      test.use(launch("native"));
      test("its tabs do what GoldenLayout's do", async ({ ctPage, electronApp }) => {
        test.skip(reference.shots.length !== steps.length, "the GoldenLayout reference did not run");
        await settled(ctPage, true);
        await expectNative(ctPage);
        for (let i = 0; i < steps.length; i++) {
          const result = await steps[i].run(ctPage, electronApp);
          expect(result, `${steps[i].name}: the step's own result`).toEqual(reference.results[i]);
          await ctPage.mouse.move(1, 1);
          await still(ctPage, true);
          expectSame(await snapshot(ctPage, true), reference.shots[i], steps[i].name);
        }
      });
    });
  });
}
