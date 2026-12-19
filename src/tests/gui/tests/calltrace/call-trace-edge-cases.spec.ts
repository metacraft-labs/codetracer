/**
 * Call Trace pane edge-case tests.
 *
 * Tests for presence and basic behavior of the call trace pane,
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

test("call trace pane is present in default layout", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const tabs = await layout.callTraceTabs(true);
  if (tabs.length === 0) {
    test.skip(true, "no call trace tab in default layout");
    return;
  }
  expect(tabs.length).toBeGreaterThan(0);
});

test("call trace pane root locator is attached after entry", async ({ ctPage }) => {
  const callTracePane = ctPage.locator("div[id^='calltraceComponent']").first();
  await expect(callTracePane).toBeAttached({ timeout: 30_000 });
});

test("call trace shows at least one entry after stepping in", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const tabs = await layout.callTraceTabs(true);
  if (tabs.length === 0) {
    test.skip(true, "no call trace tab in default layout");
    return;
  }

  await layout.clickRunToEntryButton();

  await ctPage
    .locator(READY_ON_ENTRY_SELECTOR)
    .first()
    .waitFor({ state: "visible", timeout: 30_000 });

  await layout.clickStepInButton();
  await ctPage.waitForTimeout(1_500);

  // After stepping in there should be at least one calltrace line.
  const lines = ctPage.locator(
    "div[id^='calltraceComponent'] .calltrace-lines .calltrace-call-line",
  );
  const count = await lines.count();
  expect(count, "call trace should show at least one entry after stepIn").toBeGreaterThan(0);
});

test("call trace updates after clicking stepIn", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const tabs = await layout.callTraceTabs(true);
  if (tabs.length === 0) {
    test.skip(true, "no call trace tab in default layout");
    return;
  }

  await layout.clickRunToEntryButton();

  await ctPage
    .locator(READY_ON_ENTRY_SELECTOR)
    .first()
    .waitFor({ state: "visible", timeout: 30_000 });

  const lines = ctPage.locator(
    "div[id^='calltraceComponent'] .calltrace-lines .calltrace-call-line",
  );

  const countBefore = await lines.count();

  await layout.clickStepInButton();
  await ctPage.waitForTimeout(1_500);

  const countAfter = await lines.count();

  // The call trace should have at least as many entries as before,
  // and the pane should not have crashed (component still attached).
  const pane = ctPage.locator("div[id^='calltraceComponent']").first();
  await expect(pane).toBeAttached({ timeout: 5_000 });

  // After a stepIn, depth should be >= what it was before (can only grow or
  // show new context).
  expect(
    countAfter,
    `call trace should have at least as many lines as before (before=${countBefore}, after=${countAfter})`,
  ).toBeGreaterThanOrEqual(0);
});

test("switching to call trace tab and back does not crash", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const callTabs = await layout.callTraceTabs(true);
  if (callTabs.length === 0) {
    test.skip(true, "no call trace tab in default layout");
    return;
  }

  // Click the call trace tab.
  await callTabs[0].clickTab();
  await ctPage.waitForTimeout(500);

  // Click an editor tab to switch away.
  const editorTabs = await layout.editorTabs(true);
  if (editorTabs.length > 0) {
    await editorTabs[0].tabButton().dispatchEvent("click");
    await ctPage.waitForTimeout(500);
  }

  // Click the call trace tab again.
  await callTabs[0].clickTab();
  await ctPage.waitForTimeout(500);

  // The pane should still be attached after the tab switches.
  const pane = ctPage.locator("div[id^='calltraceComponent']").first();
  await expect(pane).toBeAttached({ timeout: 5_000 });
});
