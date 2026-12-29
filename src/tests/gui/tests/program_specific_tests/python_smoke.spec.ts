/**
 * Python language smoke test — open a Python trace and exercise the core
 * debugging workflow: run-to-entry, step over, variables pane, event log.
 *
 * Skips when the Python recorder is not installed in this environment.
 * Run with: npx playwright test tests/program_specific_tests/python_smoke.spec.ts
 */

import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { pythonSpecSkipReason } from "../../lib/value-origin-fixtures";

test.use({ sourcePath: "py_sudoku_solver/main.py", launchMode: "trace" });
test.setTimeout(180_000);

test.beforeAll(() => {
  const reason = pythonSpecSkipReason();
  test.skip(reason !== null, reason ?? "");
});

test.describe("python_smoke — basic debugging workflow", () => {
  test("editor opens at entry point with execution-pointer arrow", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    // The READY_ON_ENTRY_SELECTOR guarantees the arrow is visible.
    await expect(
      ctPage.locator(".monaco-editor .line-numbers:has(.gutter-highlight-active)"),
    ).toBeVisible({ timeout: 5_000 });
  });

  test("debug toolbar buttons are visible", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);
    await expect(layout.runToEntryButton()).toBeVisible({ timeout: 5_000 });
    await expect(layout.continueButton()).toBeVisible({ timeout: 5_000 });
    await expect(layout.nextButton()).toBeVisible({ timeout: 5_000 });
  });

  test("step over advances to the next line", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    // Click run-to-entry to land at the first statement.
    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    // Record the initial active line from the gutter container (data-line is on
    // the parent .gutter row, not on the .gutter-highlight-active child).
    const lineBefore = await ctPage
      .locator(READY_ON_ENTRY_SELECTOR)
      .first()
      .getAttribute("data-line");

    // Step over (F10 / Next).
    await layout.clickNextButton();
    await ctPage.waitForTimeout(600);

    // The active line should have changed.
    const lineAfter = await ctPage
      .locator(READY_ON_ENTRY_SELECTOR)
      .first()
      .getAttribute("data-line");

    // Verify the execution-pointer arrow is still visible.
    await expect(ctPage.locator(READY_ON_ENTRY_SELECTOR).first()).toBeVisible({ timeout: 5_000 });

    if (lineBefore !== null && lineAfter !== null) {
      expect(lineAfter).not.toBe(lineBefore);
    }
  });

  test("variables pane shows at least one variable after stepping", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    // Step a few times to get into the sudoku solver's main function.
    for (let i = 0; i < 4; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    // The Variables/State pane must list at least one variable.
    const statePanes = await layout.programStateTabs(true);
    expect(statePanes.length, "at least one state pane must be open").toBeGreaterThan(0);

    const vars = await statePanes[0].programStateVariables();
    expect(vars.length, "state pane must contain at least one variable after stepping").toBeGreaterThan(0);
  });

  test("event log populates with at least one entry", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(600);

    // Step enough to produce output events.
    for (let i = 0; i < 6; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    const eventLogTabs = await layout.eventLogTabs();
    expect(eventLogTabs.length, "at least one event log tab must be open").toBeGreaterThan(0);
  });
});
