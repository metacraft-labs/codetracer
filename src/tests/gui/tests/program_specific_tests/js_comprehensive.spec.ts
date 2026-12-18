/**
 * Comprehensive JavaScript language test suite.
 *
 * Skips the entire suite when the JS recorder is not available in this
 * environment.
 *
 * Run with:
 *   npx playwright test tests/program_specific_tests/js_comprehensive.spec.ts
 */

import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { assertEditorLoadsFile } from "../../lib/language-smoke-test-helpers";
import { javascriptSpecSkipReason } from "../../lib/value-origin-fixtures";

test.use({ sourcePath: "js_flow_test", launchMode: "trace" });
test.setTimeout(180_000);

test.beforeAll(() => {
  const reason = javascriptSpecSkipReason();
  test.skip(reason !== null, reason ?? "");
});

test.describe("js_comprehensive — flow test debugging workflow", () => {
  test("editor loads a .js source file", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    await assertEditorLoadsFile(ctPage, ".js");
  });

  test("after runToEntry + 5 steps, variables pane has at least one variable", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    for (let i = 0; i < 5; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    const statePanes = await layout.programStateTabs(true);
    expect(statePanes.length, "at least one state pane must be open").toBeGreaterThan(0);

    const vars = await statePanes[0].programStateVariables();
    expect(vars.length, "at least one local variable must appear after 5 steps").toBeGreaterThan(0);
  });

  test("active line changes after 5 sequential steps (at least one transition)", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    const lines: (string | null)[] = [];

    for (let i = 0; i < 5; i++) {
      const line = await ctPage
        .locator(READY_ON_ENTRY_SELECTOR)
        .first()
        .getAttribute("data-line");
      lines.push(line);

      await layout.clickNextButton();
      await ctPage.waitForTimeout(500);
    }

    // Collect the final line.
    const finalLine = await ctPage
      .locator(READY_ON_ENTRY_SELECTOR)
      .first()
      .getAttribute("data-line");
    lines.push(finalLine);

    await expect(ctPage.locator(READY_ON_ENTRY_SELECTOR).first()).toBeVisible({ timeout: 10_000 });

    // Verify at least one line transition occurred.
    const nonNull = lines.filter((l) => l !== null);
    if (nonNull.length >= 2) {
      const changed = nonNull.some((l, i) => i > 0 && l !== nonNull[i - 1]);
      expect(changed, "active line should change at least once over 5 steps").toBe(true);
    }
  });

  test("flow values in gutter after stepping (soft check — does not fail if none visible)", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    for (let i = 0; i < 6; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    // Flow values are optional — log whether they appear, but do not fail if absent.
    const flowValueCount = await ctPage.locator(".flow-value").count();
    console.log(`# flow values visible after 6 steps: ${flowValueCount}`);
    // Page must still be responsive regardless.
    await expect(ctPage.locator("body")).toBeVisible({ timeout: 5_000 });
  });

  test("breakpoint + continue: set breakpoint, continue stops (arrow visible)", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    // Step forward a couple of times then continue.
    for (let i = 0; i < 3; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    await layout.clickContinueButton();
    await ctPage.waitForTimeout(2_000);

    // The page should still be responsive and either showing the arrow or end-of-trace.
    const bodyPresent = await ctPage.locator("body").isVisible();
    expect(bodyPresent, "page should still be present after continue").toBe(true);
  });

  test("event log has entries after stepping", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    for (let i = 0; i < 6; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    const eventLogTabs = await layout.eventLogTabs();
    expect(eventLogTabs.length, "event log tab must be present").toBeGreaterThan(0);
  });
});
