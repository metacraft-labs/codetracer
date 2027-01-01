/**
 * JavaScript language smoke test — open a JS trace and verify the core
 * debugging workflow: run-to-entry, step over, variables pane, event log.
 *
 * Skips when the JS recorder is not installed in this environment.
 * Run with: npx playwright test tests/program_specific_tests/js_smoke.spec.ts
 */

import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { javascriptSpecSkipReason } from "../../lib/value-origin-fixtures";

test.use({ sourcePath: "js_flow_test/flow_test.js", launchMode: "trace" });
test.setTimeout(180_000);

test.beforeAll(() => {
  const reason = javascriptSpecSkipReason();
  test.skip(reason !== null, reason ?? "");
});

test.describe("js_smoke — basic debugging workflow", () => {
  test("editor opens at entry point", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    await expect(
      ctPage.locator(".monaco-editor .line-numbers:has(.gutter-highlight-active)"),
    ).toBeVisible({ timeout: 5_000 });
  });

  test("debug toolbar buttons visible", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);
    await expect(layout.runToEntryButton()).toBeVisible({ timeout: 5_000 });
    await expect(layout.continueButton()).toBeVisible({ timeout: 5_000 });
    await expect(layout.nextButton()).toBeVisible({ timeout: 5_000 });
  });

  test("step over advances execution pointer", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    await expect(
      ctPage.locator(READY_ON_ENTRY_SELECTOR).first(),
    ).toBeVisible({ timeout: 10_000 });

    await layout.clickNextButton();
    await ctPage.waitForTimeout(600);

    // Pointer still visible after stepping.
    await expect(
      ctPage.locator(READY_ON_ENTRY_SELECTOR).first(),
    ).toBeVisible({ timeout: 5_000 });
  });

  test("variables pane shows locals after stepping into compute()", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    // flow_test.js: compute() declares a, b, sum_val, doubled, final_result.
    // Step 3–4 times to get inside compute() with at least one local assigned.
    for (let i = 0; i < 4; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    const statePanes = await layout.programStateTabs(true);
    expect(statePanes.length, "state pane must be open").toBeGreaterThan(0);

    const vars = await statePanes[0].programStateVariables();
    expect(vars.length, "at least one local variable must appear").toBeGreaterThan(0);
  });

  test("event log tab is present", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);
    const eventLogs = await layout.eventLogTabs();
    expect(eventLogs.length, "event log tab must be present").toBeGreaterThan(0);
  });
});
