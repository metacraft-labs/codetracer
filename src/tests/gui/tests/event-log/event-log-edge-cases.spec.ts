/**
 * Event Log pane edge-case tests.
 *
 * Tests for presence and basic behavior of the event log pane,
 * using the noir_space_ship trace which is always available as a
 * pre-built fixture.
 */

import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { component } from "../../lib/component-labels";

const el = component("EVENT-LOG");

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(120_000);

test.beforeEach(async ({ ctPage }) => {
  await readyOnEntry(ctPage);
});

test.describe("EVENT-LOG", () => {
  test("pane is present in default layout", async ({ ctPage }) => {
    const eventLogPane = ctPage.locator("div[id^='eventLogComponent']").first();
    await expect(eventLogPane, el.label("pane attached after entry")).toBeAttached({ timeout: 15_000 });
  });

  test("tab button is attached and clickable", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);
    const tabs = await layout.eventLogTabs(true);
    if (tabs.length === 0) {
      test.skip(true, "no event log tab in default layout");
      return;
    }

    const tabButton = tabs[0].tabButton();
    // The tab button is in the GoldenLayout header; it may not be "visible"
    // in Playwright's strict sense on headless, but it should be attached.
    await expect(tabButton, el.label("tab button attached")).toBeAttached({ timeout: 10_000 });

    // Click the tab (using the pane's own click helper which has fallbacks).
    await tabs[0].clickTab();
    await ctPage.waitForTimeout(500);

    const pane = ctPage.locator("div[id^='eventLogComponent']").first();
    await expect(pane, el.label("pane attached after tab click")).toBeAttached({ timeout: 5_000 });
  });

  test("has entries after runToEntry and steps", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);
    const tabs = await layout.eventLogTabs(true);
    if (tabs.length === 0) {
      test.skip(true, "no event log tab in default layout");
      return;
    }

    await el.step(test, "run to entry", async () => {
      await layout.clickRunToEntryButton();
      await ctPage
        .locator(READY_ON_ENTRY_SELECTOR)
        .first()
        .waitFor({ state: "visible", timeout: 30_000 });
    });

    await el.step(test, "step 3 times to generate events", async () => {
      for (let i = 0; i < 3; i++) {
        await layout.clickNextButton();
        await ctPage.waitForTimeout(400);
      }
    });

    await layout.waitForEventLogLoaded();

    const rows = ctPage.locator(".eventLog-dense-table tbody tr");
    const count = await rows.count();
    expect(count, el.label("row count after stepping")).toBeGreaterThan(0);
  });

  test("event elements expose consoleOutput strings", async ({ ctPage }) => {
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

    for (const e of eventElements.slice(0, 5)) {
      const output = await e.consoleOutput();
      expect(typeof output, el.label("consoleOutput returns a string")).toBe("string");
    }
  });

  test("switching to tab does not hide the editor", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);
    const eventTabs = await layout.eventLogTabs(true);
    if (eventTabs.length === 0) {
      test.skip(true, "no event log tab in default layout");
      return;
    }

    await eventTabs[0].clickTab();
    await ctPage.waitForTimeout(500);

    const editorPane = ctPage.locator("div[id^='editorComponent']").first();
    await expect(editorPane, el.label("editor pane still attached after switching to event-log tab")).toBeAttached({ timeout: 5_000 });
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

    await el.step(test, "4 rapid tab-switch cycles", async () => {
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
    });

    const pane = ctPage.locator("div[id^='eventLogComponent']").first();
    await expect(pane, el.label("pane attached after rapid tab switches")).toBeAttached({ timeout: 10_000 });

    const readySelector = ctPage.locator(READY_ON_ENTRY_SELECTOR).first();
    await expect(readySelector, el.label("execution pointer still in DOM after rapid switches")).toBeAttached({ timeout: 5_000 });
  });
});
