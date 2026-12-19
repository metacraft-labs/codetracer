/**
 * Event Log pane edge-case tests.
 *
 * Tests for presence and basic behavior of the event log pane,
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

test("event log pane is present in default layout", async ({ ctPage }) => {
  const eventLogPane = ctPage.locator("div[id^='eventLogComponent']").first();
  await expect(eventLogPane).toBeAttached({ timeout: 15_000 });
});

test("event log tab button is visible and clickable", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const tabs = await layout.eventLogTabs(true);
  if (tabs.length === 0) {
    test.skip(true, "no event log tab in default layout");
    return;
  }

  const tabButton = tabs[0].tabButton();
  // The tab button is in the GoldenLayout header; it may not be "visible"
  // in Playwright's strict sense on headless, but it should be attached.
  await expect(tabButton).toBeAttached({ timeout: 10_000 });

  // Click the tab (using the pane's own click helper which has fallbacks).
  await tabs[0].clickTab();
  await ctPage.waitForTimeout(500);

  // The pane should still be attached after the click.
  const pane = ctPage.locator("div[id^='eventLogComponent']").first();
  await expect(pane).toBeAttached({ timeout: 5_000 });
});

test("event log has entries after runToEntry and steps", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const tabs = await layout.eventLogTabs(true);
  if (tabs.length === 0) {
    test.skip(true, "no event log tab in default layout");
    return;
  }

  await layout.clickRunToEntryButton();

  await ctPage
    .locator(READY_ON_ENTRY_SELECTOR)
    .first()
    .waitFor({ state: "visible", timeout: 30_000 });

  // A few steps to generate events.
  for (let i = 0; i < 3; i++) {
    await layout.clickNextButton();
    await ctPage.waitForTimeout(400);
  }

  // Wait for the event log to load entries.
  await layout.waitForEventLogLoaded();

  const rows = ctPage.locator(".eventLog-dense-table tbody tr");
  const count = await rows.count();
  // The event log should have at least one entry for a Noir trace.
  expect(count, "event log should have entries after stepping").toBeGreaterThan(0);
});

test("event elements have accessible consoleOutput values", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const tabs = await layout.eventLogTabs(true);
  if (tabs.length === 0) {
    test.skip(true, "no event log tab in default layout");
    return;
  }

  await layout.clickRunToEntryButton();

  await ctPage
    .locator(READY_ON_ENTRY_SELECTOR)
    .first()
    .waitFor({ state: "visible", timeout: 30_000 });

  for (let i = 0; i < 3; i++) {
    await layout.clickNextButton();
    await ctPage.waitForTimeout(400);
  }

  await layout.waitForEventLogLoaded();

  const eventElements = await tabs[0].eventElements(true);
  if (eventElements.length === 0) {
    // No events shown — acceptable if the pane loaded cleanly.
    return;
  }

  // For each visible event, consoleOutput() should return a string (possibly empty).
  for (const e of eventElements.slice(0, 5)) {
    const output = await e.consoleOutput();
    expect(typeof output, "consoleOutput should return a string").toBe("string");
  }
});

test("switching to event log tab does not hide the editor", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const eventTabs = await layout.eventLogTabs(true);
  if (eventTabs.length === 0) {
    test.skip(true, "no event log tab in default layout");
    return;
  }

  // Click the event log tab.
  await eventTabs[0].clickTab();
  await ctPage.waitForTimeout(500);

  // The editor component should still be attached (not destroyed by switching tabs).
  const editorPane = ctPage.locator("div[id^='editorComponent']").first();
  await expect(editorPane).toBeAttached({ timeout: 5_000 });
});

test("multiple rapid tab switches do not crash the UI", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const eventTabs = await layout.eventLogTabs(true);
  if (eventTabs.length === 0) {
    test.skip(true, "no event log tab in default layout");
    return;
  }

  const callTraceTabs = await layout.callTraceTabs(true);
  const editorTabs = await layout.editorTabs(true);

  // Rapid tab switches between available panes.
  for (let i = 0; i < 4; i++) {
    await eventTabs[0].clickTab();
    await ctPage.waitForTimeout(100);

    if (callTraceTabs.length > 0) {
      await callTraceTabs[0].clickTab();
      await ctPage.waitForTimeout(100);
    }

    if (editorTabs.length > 0) {
      await editorTabs[0].tabButton().dispatchEvent("click");
      await ctPage.waitForTimeout(100);
    }
  }

  // After rapid switching the event log pane should still be attached.
  const pane = ctPage.locator("div[id^='eventLogComponent']").first();
  await expect(pane).toBeAttached({ timeout: 10_000 });

  // The execution pointer should still be present (no crash).
  const readySelector = ctPage.locator(READY_ON_ENTRY_SELECTOR).first();
  // We don't require it to be visible (it may be in a hidden tab now),
  // but it should still exist in the DOM.
  await expect(readySelector).toBeAttached({ timeout: 5_000 });
});
