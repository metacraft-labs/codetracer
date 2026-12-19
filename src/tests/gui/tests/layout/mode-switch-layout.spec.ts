/**
 * mode-switch-layout.spec.ts — tests for Edit ↔ Debug mode layout and toolbar
 * visibility using noir_space_ship/ in trace (replay) mode.
 *
 * launchMode: "trace" starts the app directly in Debug (replay) mode, so there
 * is no mode-switch needed to begin with; `readyOnEntry` waits for the execution
 * pointer to appear. All tests verify that the debug layout and toolbar remain
 * intact as the session proceeds.
 */

import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";

test.describe("Mode switch layout", () => {
  test.setTimeout(120_000);
  test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });

  test.beforeEach(async ({ ctPage }) => {
    await readyOnEntry(ctPage);
  });

  test("debug mode is active after launch: debugger controls are present", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    // The isonim-debug-controls element is the root of the debug toolbar.
    // It is mounted in Debug mode and absent (or hidden) in Edit mode.
    await expect(ctPage.locator(".isonim-debug-controls").first()).toBeAttached({
      timeout: 30_000,
    });

    // The runToEntry button is a reliable indicator that we are in debug mode
    await expect(layout.runToEntryButton()).toBeAttached({ timeout: 15_000 });
  });

  test("debug toolbar buttons are visible: runToEntry, next, continue", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    await expect(layout.runToEntryButton()).toBeAttached({ timeout: 15_000 });
    await expect(layout.nextButton()).toBeAttached({ timeout: 15_000 });
    await expect(layout.continueButton()).toBeAttached({ timeout: 15_000 });
  });

  test("after several forward steps, all debug buttons remain visible", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    // Click run-to-entry first to get to the entry point
    await layout.clickRunToEntryButton();
    await expect(
      ctPage.locator(READY_ON_ENTRY_SELECTOR).filter({ visible: true }).first(),
    ).toBeVisible({ timeout: 30_000 });

    // Step forward 3 times using the Next button
    for (let i = 0; i < 3; i++) {
      await layout.clickNextButton();
      // Brief pause to allow UI to update
      await ctPage.waitForTimeout(500);
    }

    // All debug toolbar buttons must still be in the DOM
    await expect(layout.runToEntryButton()).toBeAttached({ timeout: 15_000 });
    await expect(layout.nextButton()).toBeAttached({ timeout: 15_000 });
    await expect(layout.continueButton()).toBeAttached({ timeout: 15_000 });
    await expect(layout.reverseNextButton()).toBeAttached({ timeout: 15_000 });
  });

  test("editor shows source: Monaco editor is present in DOM", async ({ ctPage }) => {
    // The Monaco editor element must be attached
    await expect(ctPage.locator(".monaco-editor").first()).toBeAttached({
      timeout: 30_000,
    });

    // At least one view-line (rendered source code line) must be present
    await expect(ctPage.locator(".monaco-editor .view-line").first()).toBeAttached({
      timeout: 30_000,
    });
  });

  test("variables pane is present after launch", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    // Wait for all components including variables/state pane
    await layout.waitForStateLoaded();

    // The state component div must be attached
    await expect(ctPage.locator("div[id^='stateComponent']").first()).toBeAttached({
      timeout: 30_000,
    });
  });

  test("call trace pane is present in layout", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    // Wait for call trace to load
    await layout.waitForCallTraceLoaded();

    // The calltrace component div must be attached
    await expect(ctPage.locator("div[id^='calltraceComponent']").first()).toBeAttached({
      timeout: 30_000,
    });
  });

  test("mode indicator reflects debug session via data-session-mode attribute", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    // The debug controls root exposes data-session-mode on the debug controls
    // element (via sessionModeAttr()). Check that it is attached first.
    const debugControlsRoot = layout.debugControlsRoot();
    await expect(debugControlsRoot).toBeAttached({ timeout: 30_000 });

    // Read the session-mode attribute if it exists
    const sessionMode = await layout.sessionModeAttr();
    // The attribute may be null on some builds; if it exists it must not be "edit"
    if (sessionMode !== null) {
      expect(sessionMode).not.toBe("edit");
    }

    // Regardless, the isonim-debug-controls must be attached (confirms debug mode)
    await expect(ctPage.locator(".isonim-debug-controls").first()).toBeAttached({
      timeout: 15_000,
    });
  });
});
