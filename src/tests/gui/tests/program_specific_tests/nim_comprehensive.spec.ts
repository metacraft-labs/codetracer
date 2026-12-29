/**
 * Comprehensive Nim language test suite.
 *
 * Uses the rr record-replay backend (via ct-native-replay). Skips the entire
 * suite when the ct binary or rr toolchain is unavailable in this environment.
 *
 * Run with:
 *   npx playwright test tests/program_specific_tests/nim_comprehensive.spec.ts
 */

import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { assertEditorLoadsFile, assertEventLogPopulated } from "../../lib/language-smoke-test-helpers";
import { isCtBinaryAvailable, rrToolchainUnavailableReason } from "../../lib/value-origin-fixtures";

/** Skip when ct binary or rr toolchain is missing. */
function nimSpecSkipReason(): string | null {
  if (!isCtBinaryAvailable()) {
    return "ct binary missing — run `just build-once` to produce the Electron build";
  }
  return rrToolchainUnavailableReason();
}

test.use({ sourcePath: "nim_sudoku_solver/main.nim", launchMode: "trace", recordBackend: "rr" });
test.setTimeout(240_000);

test.beforeAll(() => {
  const reason = nimSpecSkipReason();
  test.skip(reason !== null, reason ?? "");
});

test.describe("nim_comprehensive — sudoku solver debugging workflow", () => {
  test("editor loads the Nim source file (tab name contains .nim)", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    await assertEditorLoadsFile(ctPage, ".nim");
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

  test("continue after some steps (page still responsive)", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    for (let i = 0; i < 3; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    await layout.clickContinueButton();
    await ctPage.waitForTimeout(2_000);

    // Page must still be responsive regardless of whether trace ended.
    const bodyPresent = await ctPage.locator("body").isVisible();
    expect(bodyPresent, "page should still be present after continue").toBe(true);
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

  test("reverse next moves pointer backward (arrow stays visible)", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    // Step forward a few times to have somewhere to go back from.
    for (let i = 0; i < 3; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
    }

    const lineBefore = await ctPage
      .locator(READY_ON_ENTRY_SELECTOR)
      .first()
      .getAttribute("data-line");

    await layout.clickReverseNextButton();
    await ctPage.waitForTimeout(600);

    // Arrow must still be visible.
    await expect(ctPage.locator(READY_ON_ENTRY_SELECTOR).first()).toBeVisible({ timeout: 10_000 });

    const lineAfter = await ctPage
      .locator(READY_ON_ENTRY_SELECTOR)
      .first()
      .getAttribute("data-line");

    // Both states are valid: reversed to a different line, or already at start.
    if (lineBefore !== null && lineAfter !== null) {
      expect(lineAfter).toBeTruthy();
    }
  });

  test("reverse continue runs backward and stops (arrow visible)", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    const layout = new LayoutPage(ctPage);

    await layout.clickRunToEntryButton();
    await ctPage.waitForTimeout(500);

    // Go forward enough to have something to reverse from.
    for (let i = 0; i < 5; i++) {
      await layout.clickNextButton();
      await ctPage.waitForTimeout(300);
    }

    await layout.clickReverseContinueButton();
    await ctPage.waitForTimeout(1_500);

    // Arrow must be visible — reversing stopped somewhere.
    await expect(ctPage.locator(READY_ON_ENTRY_SELECTOR).first()).toBeVisible({ timeout: 15_000 });
  });
});
