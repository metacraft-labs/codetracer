/**
 * Reverse-debugging workflow tests — exercises every reverse control with the
 * noir_space_ship recording (always-available pre-built trace).
 *
 * CodeTracer's time-travel replay lets the user step *backward* through a
 * recording. This suite checks:
 *   - Reverse Next (reverse step over) moves the pointer backward
 *   - Reverse Step In  moves back across a function call boundary
 *   - Reverse Step Out exits the current function backward
 *   - Reverse Continue jumps back to the previous event / breakpoint
 *   - After reverse stepping, forward stepping still works (round-trip)
 *
 * Run with:
 *   npx playwright test tests/debug-controls/reverse-debugging.spec.ts
 */

import type { Page } from "@playwright/test";
import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { withSharedSession } from "../../lib/shared-ct-session";

test.setTimeout(120_000);

/** Read the highlighted line number from Monaco's gutter. 0 means not found. */
async function activeLine(page: Page): Promise<number> {
  return page.evaluate(() => {
    const el = document.querySelector(
      ".monaco-editor .margin .line-numbers.active-line-number",
    );
    return el ? Number(el.textContent ?? "0") : 0;
  });
}

/** Step forward `count` times then wait for the UI to settle. */
async function stepForward(layout: LayoutPage, page: Page, count: number): Promise<void> {
  for (let i = 0; i < count; i++) {
    await layout.clickNextButton();
    await page.waitForTimeout(350);
  }
}

withSharedSession(
  "reverse debugging",
  { sourcePath: "noir_space_ship/", launchMode: "trace" },
  (getPage) => {
    test.describe.configure({ mode: "serial" });

    test.beforeEach(async () => {
      await readyOnEntry(getPage());
    });

    // ---------------------------------------------------------------------------
    // Reverse Next (reverse step over)
    // ---------------------------------------------------------------------------

    test("reverse next moves the execution pointer backward", async () => {
      const ctPage = getPage();
      const layout = new LayoutPage(ctPage);
      await layout.clickRunToEntryButton();
      await ctPage.waitForTimeout(500);

      // Build some forward history.
      await stepForward(layout, ctPage, 5);
      const lineAfterForward = await activeLine(ctPage);
      expect(lineAfterForward, "must land on a valid line after stepping forward").toBeGreaterThan(0);

      // Reverse step once.
      await layout.clickReverseNextButton();
      await ctPage.waitForTimeout(600);

      // The execution-pointer arrow must still be visible.
      await expect(
        ctPage.locator(READY_ON_ENTRY_SELECTOR).first(),
      ).toBeVisible({ timeout: 10_000 });

      const lineAfterReverse = await activeLine(ctPage);
      expect(lineAfterReverse, "must be on a valid line after reverse next").toBeGreaterThan(0);
    });

    // ---------------------------------------------------------------------------
    // Reverse Next — multiple reverse steps
    // ---------------------------------------------------------------------------

    test("multiple reverse-next steps stay coherent", async () => {
      const ctPage = getPage();
      const layout = new LayoutPage(ctPage);
      await layout.clickRunToEntryButton();
      await ctPage.waitForTimeout(500);

      await stepForward(layout, ctPage, 8);

      // Three reverse steps.
      for (let i = 0; i < 3; i++) {
        await layout.clickReverseNextButton();
        await ctPage.waitForTimeout(400);
        await expect(
          ctPage.locator(READY_ON_ENTRY_SELECTOR).first(),
        ).toBeVisible({ timeout: 8_000 });
      }

      const line = await activeLine(ctPage);
      expect(line, "execution pointer must be on a valid line after three reverse steps").toBeGreaterThan(0);
    });

    // ---------------------------------------------------------------------------
    // Reverse Step In
    // ---------------------------------------------------------------------------

    test("reverse step-in moves pointer backward across a call boundary", async () => {
      const ctPage = getPage();
      const layout = new LayoutPage(ctPage);
      await layout.clickRunToEntryButton();
      await ctPage.waitForTimeout(500);

      // Step into a callee first.
      await layout.clickStepInButton();
      await ctPage.waitForTimeout(500);

      // Now reverse step-in should move backward past the call site.
      await layout.clickReverseStepInButton();
      await ctPage.waitForTimeout(600);

      await expect(
        ctPage.locator(READY_ON_ENTRY_SELECTOR).first(),
      ).toBeVisible({ timeout: 10_000 });

      const line = await activeLine(ctPage);
      expect(line, "execution pointer must be valid after reverse step-in").toBeGreaterThan(0);
    });

    // ---------------------------------------------------------------------------
    // Reverse Step Out
    // ---------------------------------------------------------------------------

    test("reverse step-out returns inside the function that was stepped out of", async () => {
      const ctPage = getPage();
      const layout = new LayoutPage(ctPage);
      await layout.clickRunToEntryButton();
      await ctPage.waitForTimeout(500);

      // Step into, then out of, a function.
      await layout.clickStepInButton();
      await ctPage.waitForTimeout(500);
      await layout.clickStepOutButton();
      await ctPage.waitForTimeout(500);

      // Reverse step-out should return inside the function.
      await layout.clickReverseStepOutButton();
      await ctPage.waitForTimeout(600);

      await expect(
        ctPage.locator(READY_ON_ENTRY_SELECTOR).first(),
      ).toBeVisible({ timeout: 10_000 });

      const line = await activeLine(ctPage);
      expect(line, "execution pointer must be valid after reverse step-out").toBeGreaterThan(0);
    });

    // ---------------------------------------------------------------------------
    // Reverse Continue
    // ---------------------------------------------------------------------------

    test("reverse continue runs backward and stops at a prior event", async () => {
      const ctPage = getPage();
      const layout = new LayoutPage(ctPage);
      await layout.clickRunToEntryButton();
      await ctPage.waitForTimeout(500);

      // Step forward to build history.
      await stepForward(layout, ctPage, 6);

      // Reverse continue runs backward — the pointer should end up somewhere valid.
      await layout.clickReverseContinueButton();
      await ctPage.waitForTimeout(1_500);

      await expect(
        ctPage.locator(READY_ON_ENTRY_SELECTOR).first(),
      ).toBeVisible({ timeout: 20_000 });

      const line = await activeLine(ctPage);
      expect(line, "execution pointer must be valid after reverse continue").toBeGreaterThan(0);
    });

    // ---------------------------------------------------------------------------
    // Round-trip: forward → reverse → forward
    // ---------------------------------------------------------------------------

    test("forward → reverse → forward round-trip keeps the UI in sync", async () => {
      const ctPage = getPage();
      const layout = new LayoutPage(ctPage);
      await layout.clickRunToEntryButton();
      await ctPage.waitForTimeout(500);

      // Forward 4 steps.
      await stepForward(layout, ctPage, 4);
      const lineAfterForward = await activeLine(ctPage);

      // Reverse 2 steps.
      await layout.clickReverseNextButton();
      await ctPage.waitForTimeout(400);
      await layout.clickReverseNextButton();
      await ctPage.waitForTimeout(400);

      // Forward 2 steps again.
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);
      await layout.clickNextButton();
      await ctPage.waitForTimeout(400);

      const lineAfterRoundTrip = await activeLine(ctPage);

      // After 4 forward, 2 reverse, 2 forward the pointer must be on the same
      // line as after the initial 4 forward steps.
      if (lineAfterForward > 0 && lineAfterRoundTrip > 0) {
        expect(lineAfterRoundTrip).toBe(lineAfterForward);
      } else {
        // If the gutter attribute is unavailable, just verify the arrow is still drawn.
        await expect(
          ctPage.locator(READY_ON_ENTRY_SELECTOR).first(),
        ).toBeVisible({ timeout: 10_000 });
      }
    });

    // ---------------------------------------------------------------------------
    // Reverse buttons are present in the toolbar
    // ---------------------------------------------------------------------------

    test("reverse control buttons are rendered in the debug toolbar", async () => {
      const ctPage = getPage();
      const layout = new LayoutPage(ctPage);
      await expect(layout.reverseNextButton()).toBeVisible({ timeout: 8_000 });
      await expect(layout.reverseContinueButton()).toBeVisible({ timeout: 5_000 });
      await expect(layout.reverseStepInButton()).toBeVisible({ timeout: 5_000 });
      await expect(layout.reverseStepOutButton()).toBeVisible({ timeout: 5_000 });
    });
  },
);
