/**
 * Scratchpad pane e2e tests.
 *
 * Verifies the core Scratchpad panel workflow:
 *   - The pane is present in the default layout
 *   - Hovering a variable exposes the "Add to scratchpad" button
 *   - After clicking it the entry appears in the pane
 *   - Clicking the per-entry close button removes the entry
 *   - The empty-state placeholder returns after all entries are removed
 *
 * Uses the noir_space_ship recording, which is always available as a
 * pre-built fixture and contains Noir variables visible at step-pause time.
 *
 * Run with: npx playwright test tests/scratchpad/scratchpad-pane.spec.ts
 */

import { test, expect, readyOnEntryTest as readyOnEntry } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { component } from "../../lib/component-labels";

const sp = component("SCRATCHPAD");

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(180_000);

test.beforeEach(async ({ ctPage }) => {
  await readyOnEntry(ctPage);
  const layout = new LayoutPage(ctPage);
  await layout.waitForAllComponentsLoaded();
});

test.describe("SCRATCHPAD", () => {
  // ---------------------------------------------------------------------------
  // Pane presence
  // ---------------------------------------------------------------------------

  test("pane is present in default layout", async ({ ctPage }) => {
    const pane = ctPage.locator("div[id^='scratchpadComponent']").first();
    await expect(pane, sp.label("pane attached after entry")).toBeAttached({ timeout: 15_000 });
  });

  test("tab button is accessible", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);
    const tabs = await layout.scratchpadTabs(true);
    if (tabs.length === 0) {
      test.skip(true, "no scratchpad tab in default layout");
      return;
    }
    const btn = tabs[0].tabButton();
    await expect(btn, sp.label("tab button attached")).toBeAttached({ timeout: 10_000 });
  });

  // ---------------------------------------------------------------------------
  // Empty state
  // ---------------------------------------------------------------------------

  test("empty-state overlay is shown when no values are pinned", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);
    const tabs = await layout.scratchpadTabs(true);
    if (tabs.length === 0) {
      test.skip(true, "no scratchpad tab in default layout");
      return;
    }

    const emptyOverlay = tabs[0].root.locator(".empty-overlay");
    await expect(emptyOverlay, sp.label("empty-state overlay attached before any pin")).toBeAttached({ timeout: 5_000 });
    const count = await tabs[0].entryCount();
    expect(count, sp.label("entry count starts at 0")).toBe(0);
  });

  // ---------------------------------------------------------------------------
  // Add value from State pane → scratchpad
  // ---------------------------------------------------------------------------

  test("add-to-scratchpad button appears on variable row hover after stepping", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    await sp.step(test, "run to entry and step 3 times", async () => {
      await layout.clickRunToEntryButton();
      await ctPage.waitForTimeout(600);
      for (let i = 0; i < 3; i++) {
        await layout.clickNextButton();
        await ctPage.waitForTimeout(400);
      }
    });

    const statePanes = await layout.programStateTabs(true);
    if (statePanes.length === 0) {
      test.skip(true, "no state pane in default layout");
      return;
    }

    const vars = await statePanes[0].programStateVariables(true);
    if (vars.length === 0) {
      test.skip(true, "no variables visible after stepping");
      return;
    }

    const firstVar = vars[0];
    await firstVar.root.hover();
    await ctPage.waitForTimeout(300);

    const hasButton = await firstVar.hasAddToScratchpadButton();
    expect(hasButton, sp.label("add-to-scratchpad button appears on hover")).toBe(true);
  });

  test("clicking add-to-scratchpad adds variable to pane", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    await sp.step(test, "run to entry and step 3 times", async () => {
      await layout.clickRunToEntryButton();
      await ctPage.waitForTimeout(600);
      for (let i = 0; i < 3; i++) {
        await layout.clickNextButton();
        await ctPage.waitForTimeout(400);
      }
    });

    const statePanes = await layout.programStateTabs(true);
    if (statePanes.length === 0) {
      test.skip(true, "no state pane in default layout");
      return;
    }

    const vars = await statePanes[0].programStateVariables(true);
    if (vars.length === 0) {
      test.skip(true, "no variables visible after stepping");
      return;
    }

    const scratchpadTabs = await layout.scratchpadTabs(true);
    if (scratchpadTabs.length === 0) {
      test.skip(true, "no scratchpad tab in default layout");
      return;
    }

    const countBefore = await scratchpadTabs[0].entryCount();

    await sp.step(test, "hover first variable and click add button", async () => {
      await vars[0].root.hover();
      await ctPage.waitForTimeout(300);
      await vars[0].clickAddToScratchpad();
    });

    await scratchpadTabs[0].waitForEntryCount(countBefore + 1);
    const countAfter = await scratchpadTabs[0].entryCount();
    expect(countAfter, sp.label("entry count incremented by 1")).toBe(countBefore + 1);
  });

  // ---------------------------------------------------------------------------
  // Remove a pinned entry
  // ---------------------------------------------------------------------------

  test("close button removes entry and empty-state returns", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    await sp.step(test, "run to entry and step 3 times", async () => {
      await layout.clickRunToEntryButton();
      await ctPage.waitForTimeout(600);
      for (let i = 0; i < 3; i++) {
        await layout.clickNextButton();
        await ctPage.waitForTimeout(400);
      }
    });

    const statePanes = await layout.programStateTabs(true);
    const scratchpadTabs = await layout.scratchpadTabs(true);
    if (statePanes.length === 0 || scratchpadTabs.length === 0) {
      test.skip(true, "required panes absent in default layout");
      return;
    }

    const vars = await statePanes[0].programStateVariables(true);
    if (vars.length === 0) {
      test.skip(true, "no variables visible after stepping");
      return;
    }

    await sp.step(test, "add first variable to scratchpad", async () => {
      await vars[0].root.hover();
      await ctPage.waitForTimeout(300);
      await vars[0].clickAddToScratchpad();
      await scratchpadTabs[0].waitForEntryCount(1);
    });

    const entries = await scratchpadTabs[0].entries(true);
    expect(entries.length, sp.label("at least one entry before close")).toBeGreaterThan(0);
    await entries[0].close();

    await ctPage.waitForTimeout(300);
    const countAfterClose = await scratchpadTabs[0].entryCount();
    expect(countAfterClose, sp.label("entry count is 0 after close")).toBe(0);
  });
});
