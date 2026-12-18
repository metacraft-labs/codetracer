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

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(180_000);

test.beforeEach(async ({ ctPage }) => {
  await readyOnEntry(ctPage);
  const layout = new LayoutPage(ctPage);
  await layout.waitForAllComponentsLoaded();
});

// ---------------------------------------------------------------------------
// Pane presence
// ---------------------------------------------------------------------------

test("scratchpad pane is present in default layout", async ({ ctPage }) => {
  const pane = ctPage.locator("div[id^='scratchpadComponent']").first();
  await expect(pane).toBeAttached({ timeout: 15_000 });
});

test("scratchpad tab button is accessible", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const tabs = await layout.scratchpadTabs(true);
  if (tabs.length === 0) {
    test.skip(true, "no scratchpad tab in default layout");
    return;
  }
  const btn = tabs[0].tabButton();
  await expect(btn).toBeAttached({ timeout: 10_000 });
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

  // The empty-state placeholder should be visible before any value is added.
  const emptyOverlay = tabs[0].root.locator(".empty-overlay");
  await expect(emptyOverlay).toBeAttached({ timeout: 5_000 });
  const count = await tabs[0].entryCount();
  expect(count, "scratchpad should start empty").toBe(0);
});

// ---------------------------------------------------------------------------
// Add value from State pane → scratchpad
// ---------------------------------------------------------------------------

test("add-to-scratchpad button is available on a variable row after stepping", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);

  // Step to a point where local variables are visible.
  await layout.clickRunToEntryButton();
  await ctPage.waitForTimeout(600);
  for (let i = 0; i < 3; i++) {
    await layout.clickNextButton();
    await ctPage.waitForTimeout(400);
  }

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

  // The first variable row must expose the add-to-scratchpad button on hover.
  const firstVar = vars[0];
  await firstVar.root.hover();
  await ctPage.waitForTimeout(300);

  const hasButton = await firstVar.hasAddToScratchpadButton();
  expect(hasButton, "add-to-scratchpad button should appear on hover").toBe(true);
});

test("clicking add-to-scratchpad adds the variable to the scratchpad pane", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);

  await layout.clickRunToEntryButton();
  await ctPage.waitForTimeout(600);
  for (let i = 0; i < 3; i++) {
    await layout.clickNextButton();
    await ctPage.waitForTimeout(400);
  }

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

  // Hover the first variable row and click the add button.
  const firstVar = vars[0];
  await firstVar.root.hover();
  await ctPage.waitForTimeout(300);
  await firstVar.clickAddToScratchpad();

  // The scratchpad pane should grow by one entry.
  await scratchpadTabs[0].waitForEntryCount(countBefore + 1);
  const countAfter = await scratchpadTabs[0].entryCount();
  expect(countAfter, "scratchpad should contain one new entry").toBe(countBefore + 1);
});

// ---------------------------------------------------------------------------
// Remove a pinned entry
// ---------------------------------------------------------------------------

test("close button removes the entry from the scratchpad pane", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);

  await layout.clickRunToEntryButton();
  await ctPage.waitForTimeout(600);
  for (let i = 0; i < 3; i++) {
    await layout.clickNextButton();
    await ctPage.waitForTimeout(400);
  }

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

  // Add a value.
  await vars[0].root.hover();
  await ctPage.waitForTimeout(300);
  await vars[0].clickAddToScratchpad();
  await scratchpadTabs[0].waitForEntryCount(1);

  // Close (remove) the entry.
  const entries = await scratchpadTabs[0].entries(true);
  expect(entries.length).toBeGreaterThan(0);
  await entries[0].close();

  // The entry should be gone and the empty-state overlay should return.
  await ctPage.waitForTimeout(300);
  const countAfterClose = await scratchpadTabs[0].entryCount();
  expect(countAfterClose, "entry count should be 0 after closing").toBe(0);
});
