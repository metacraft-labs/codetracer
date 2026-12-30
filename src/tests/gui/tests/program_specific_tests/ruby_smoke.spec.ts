/**
 * Ruby language smoke test — open a Ruby trace and exercise the core
 * debugging workflow: run-to-entry, step over, variables pane, event log.
 *
 * Skips when the Ruby recorder is not installed in this environment.
 * Run with: npx playwright test tests/program_specific_tests/ruby_smoke.spec.ts
 */

import { test, expect, readyOnEntryTest as readyOnEntry, executionLine, executionLeavesLine } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { rubySpecSkipReason } from "../../lib/value-origin-fixtures";

test.use({ sourcePath: "rb_sudoku_solver/sudoku_solver.rb", launchMode: "trace" });
test.setTimeout(180_000);

test.beforeAll(() => {
  const reason = rubySpecSkipReason();
  test.skip(reason !== null, reason ?? "");
});

test.describe("ruby_smoke — basic debugging workflow", () => {
  test("editor opens at entry point with execution-pointer arrow", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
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

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    const arrowSelector = ".monaco-editor .gutter-highlight-active";
    await expect(ctPage.locator(arrowSelector)).toBeVisible({ timeout: 10_000 });

    const lineBefore = await executionLine(ctPage);
    await layout.clickNextButton();
    await executionLeavesLine(ctPage, lineBefore, "step over should move the arrow");
  });

  test("variables pane shows at least one variable once the boards are defined", async ({
    ctPage,
  }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    // The first steps define the class and its methods, where there is no variable.
    // Two steps more end inside a method of the class.
    for (let i = 0; i < 10; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    const statePanes = await layout.programStateTabs(true);
    expect(statePanes.length, "at least one state pane must be open").toBeGreaterThan(0);

    const vars = await statePanes[0].programStateVariables();
    expect(vars.length, "state pane must have variables after stepping").toBeGreaterThan(0);
  });

  test("event log tab is present", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    const eventLogs = await layout.eventLogTabs();
    expect(eventLogs.length, "at least one event log tab must be present").toBeGreaterThan(0);
  });
});
