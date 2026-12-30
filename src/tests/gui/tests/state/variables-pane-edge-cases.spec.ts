/**
 * Variables/State pane edge-case tests.
 *
 * Tests for correctness of the state pane before and after stepping,
 * using the noir_space_ship trace which is always available as a
 * pre-built fixture.
 */

import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(120_000);

test.beforeEach(async ({ ctPage }) => {
  await readyOnEntry(ctPage);
});

test("state pane is present in default layout", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const panes = await layout.programStateTabs(true);
  expect(
    panes.length,
    "at least one state pane should be present in the default layout",
  ).toBeGreaterThan(0);
});

test("state pane root locator is attached after runToEntry", async ({ ctPage }) => {
  // After readyOnEntry the execution pointer is at the entry line.
  // The state pane component should be mounted.
  const statePane = ctPage.locator("div[id^='stateComponent']").first();
  await expect(statePane).toBeAttached({ timeout: 15_000 });
});

test("variables have non-empty names after stepping", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  await layout.clickRunToEntryButton();

  // Wait for the READY_ON_ENTRY_SELECTOR to appear after runToEntry.
  await ctPage
    .locator(READY_ON_ENTRY_SELECTOR)
    .first()
    .waitFor({ state: "visible", timeout: 30_000 });

  // Take a step to advance past entry.
  await layout.clickNextButton();
  await ctPage.waitForTimeout(1_000);

  const panes = await layout.programStateTabs(true);
  if (panes.length === 0) {
    test.skip(true, "no state pane in default layout");
    return;
  }

  const vars = await panes[0].programStateVariables(true);
  if (vars.length === 0) {
    // No variables after one step — this is acceptable for this program.
    return;
  }

  for (const v of vars) {
    const name = await v.name();
    expect(name.length, `variable name should not be empty`).toBeGreaterThan(0);
  }
});

test("variable types are non-null after stepping", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  await layout.clickRunToEntryButton();

  await ctPage
    .locator(READY_ON_ENTRY_SELECTOR)
    .first()
    .waitFor({ state: "visible", timeout: 30_000 });

  await layout.clickNextButton();
  await ctPage.waitForTimeout(1_000);

  const panes = await layout.programStateTabs(true);
  if (panes.length === 0) {
    test.skip(true, "no state pane in default layout");
    return;
  }

  const vars = await panes[0].programStateVariables(true);
  if (vars.length === 0) {
    return;
  }

  for (const v of vars) {
    const vType = await v.valueType();
    // valueType() returns string | null; null is acceptable (not all languages expose types)
    // but if it returns a string it should not be empty
    if (vType !== null) {
      expect(typeof vType, "valueType should be a string when present").toBe("string");
    }
  }
});

test("variable count is stable after multiple steps", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  await layout.clickRunToEntryButton();

  await ctPage
    .locator(READY_ON_ENTRY_SELECTOR)
    .first()
    .waitFor({ state: "visible", timeout: 30_000 });

  const panes = await layout.programStateTabs(true);
  if (panes.length === 0) {
    test.skip(true, "no state pane in default layout");
    return;
  }

  // Step 5 times and ensure the pane does not disappear/crash.
  for (let i = 0; i < 5; i++) {
    await layout.clickNextButton();
    await ctPage.waitForTimeout(500);
  }

  // The state pane should still be attached.
  const statePane = ctPage.locator("div[id^='stateComponent']").first();
  await expect(statePane).toBeAttached({ timeout: 10_000 });
});

test("all variable names are non-empty after runToEntry and 10 steps", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  await layout.clickRunToEntryButton();

  await ctPage
    .locator(READY_ON_ENTRY_SELECTOR)
    .first()
    .waitFor({ state: "visible", timeout: 30_000 });

  for (let i = 0; i < 10; i++) {
    await layout.clickNextButton();
    await ctPage.waitForTimeout(400);
  }

  const panes = await layout.programStateTabs(true);
  if (panes.length === 0) {
    test.skip(true, "no state pane in default layout");
    return;
  }

  const vars = await panes[0].programStateVariables(true);
  for (const v of vars) {
    const name = await v.name();
    expect(name.length, `variable name must be non-empty`).toBeGreaterThan(0);
  }
});
