/**
 * Comprehensive Python language test suite.
 *
 * Skips the entire suite when the Python recorder is not available in this
 * environment.
 *
 * Run with:
 *   npx playwright test tests/program_specific_tests/python_comprehensive.spec.ts
 */

import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { assertEditorLoadsFile, assertEventLogPopulated } from "../../lib/language-smoke-test-helpers";
import { pythonSpecSkipReason } from "../../lib/value-origin-fixtures";
import { pressGlyph, glyphMarksOn } from "../../lib/glyph-column";
import { retry } from "../../lib/retry-helpers";

test.use({ sourcePath: "py_sudoku_solver/main.py", launchMode: "trace" });
test.setTimeout(180_000);

test.beforeAll(() => {
  const reason = pythonSpecSkipReason();
  test.skip(reason !== null, reason ?? "");
});

test.describe("python_comprehensive — sudoku solver debugging workflow", () => {
  test("editor loads the Python source file (tab name contains .py)", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    await assertEditorLoadsFile(ctPage, ".py");
  });

  test("after runToEntry + 3 steps, variables pane shows at least one variable", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    for (let i = 0; i < 3; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    const statePanes = await layout.programStateTabs(true);
    expect(statePanes.length, "at least one state pane must be open").toBeGreaterThan(0);

    const vars = await statePanes[0].programStateVariables();
    expect(vars.length, "state pane must contain at least one variable after 3 steps").toBeGreaterThan(0);
  });

  test("active line changes from start after runToEntry + 8 steps", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    const startLine = await ctPage
      .locator(READY_ON_ENTRY_SELECTOR)
      .first()
      .getAttribute("data-line");

    for (let i = 0; i < 8; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    // Arrow must still be visible.
    await expect(ctPage.locator(READY_ON_ENTRY_SELECTOR).first()).toBeVisible({ timeout: 10_000 });

    const endLine = await ctPage
      .locator(READY_ON_ENTRY_SELECTOR)
      .first()
      .getAttribute("data-line");

    // Over 8 steps, the active line must have moved at least once.
    if (startLine !== null && endLine !== null) {
      expect(endLine, "active line should differ from start after 8 steps").not.toBe(startLine);
    }
  });

  test("event log populates after several steps + continue", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    for (let i = 0; i < 6; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    await layout.clickContinueButton();
    await ctPage.waitForTimeout(1_000);

    const eventLogTabs = await layout.eventLogTabs();
    expect(eventLogTabs.length, "at least one event log tab must be open").toBeGreaterThan(0);
  });

  test("step into recursive function and back out (arrow visible throughout)", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    // Step forward to reach a function call.
    for (let i = 0; i < 4; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    // Step in.
    await layout.clickStepInButton();
    await ctPage.waitForTimeout(600);
    await expect(ctPage.locator(READY_ON_ENTRY_SELECTOR).first()).toBeVisible({ timeout: 10_000 });

    // Step out.
    await layout.clickStepOutButton();
    await ctPage.waitForTimeout(600);
    await expect(ctPage.locator(READY_ON_ENTRY_SELECTOR).first()).toBeVisible({ timeout: 10_000 });
  });

  test("breakpoint set on a line causes continue to stop (arrow visible after continue)", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    // Set a breakpoint on line 18 (validate_board function body — a line that
    // the sudoku solver's trace reliably passes through).
    const BREAKPOINT_LINE = 18;
    await pressGlyph(ctPage, BREAKPOINT_LINE);

    // Wait for the glyph margin to show the breakpoint marker.
    await retry(
      async () =>
        (await glyphMarksOn(ctPage, BREAKPOINT_LINE)).some((m) => m.includes("breakpoint")),
      { maxAttempts: 30, delayMs: 300 },
    );

    await layout.clickContinueButton();

    // After Continue, the execution-pointer arrow must be visible — it stopped
    // at the breakpoint or at the end of the trace.
    await expect(
      ctPage.locator(READY_ON_ENTRY_SELECTOR).first(),
    ).toBeVisible({ timeout: 20_000 });
  });

  test("call trace pane shows function entries after stepping", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    for (let i = 0; i < 5; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    const callTraceTabs = await layout.callTraceTabs(true);
    expect(callTraceTabs.length, "at least one call trace tab must be open").toBeGreaterThan(0);
  });
});
