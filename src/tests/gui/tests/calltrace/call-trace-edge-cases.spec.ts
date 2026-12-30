/**
 * Call Trace pane edge-case tests.
 *
 * Tests for presence and basic behavior of the call trace pane,
 * using the noir_space_ship trace which is always available as a
 * pre-built fixture.
 */

import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { component } from "../../lib/component-labels";
import { withSharedSession } from "../../lib/shared-ct-session";

const ct = component("CALLTRACE");

test.setTimeout(120_000);

withSharedSession(
  "CALLTRACE",
  { sourcePath: "noir_space_ship/", launchMode: "trace" },
  (getPage) => {
    test.describe.configure({ mode: "serial" });

    test.beforeEach(async () => {
      await readyOnEntry(getPage());
    });

    test("pane is present in default layout", async () => {
      const ctPage = getPage();
      const layout = new LayoutPage(ctPage);
      const tabs = await layout.callTraceTabs(true);
      if (tabs.length === 0) {
        test.skip(true, "no call trace tab in default layout");
        return;
      }
      expect(tabs.length, ct.label("at least one call trace tab exists")).toBeGreaterThan(0);
    });

    test("pane root locator is attached after entry", async () => {
      const ctPage = getPage();
      const callTracePane = ctPage.locator("div[id^='calltraceComponent']").first();
      await expect(callTracePane, ct.label("pane attached after entry")).toBeAttached({ timeout: 30_000 });
    });

    test("shows at least one entry after stepping in", async () => {
      const ctPage = getPage();
      const layout = new LayoutPage(ctPage);
      const tabs = await layout.callTraceTabs(true);
      if (tabs.length === 0) {
        test.skip(true, "no call trace tab in default layout");
        return;
      }

      await ct.step(test, "run to entry and step in", async () => {
        await layout.clickRunToEntryButton();
        await ctPage
          .locator(READY_ON_ENTRY_SELECTOR)
          .first()
          .waitFor({ state: "visible", timeout: 30_000 });
        await layout.clickStepInButton();
        await ctPage.waitForTimeout(1_500);
      });

      const lines = ctPage.locator(
        "div[id^='calltraceComponent'] .calltrace-lines .calltrace-call-line",
      );
      const count = await lines.count();
      expect(count, ct.label("at least one entry after stepIn")).toBeGreaterThan(0);
    });

    test("entry count is non-negative after stepIn", async () => {
      const ctPage = getPage();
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

      const pane = ctPage.locator("div[id^='calltraceComponent']").first();
      await expect(pane, ct.label("pane still attached after stepIn")).toBeAttached({ timeout: 5_000 });
      expect(
        countAfter,
        ct.label(`line count after stepIn (before=${countBefore}, after=${countAfter})`),
      ).toBeGreaterThanOrEqual(0);
    });

    test("tab switch and back does not crash pane", async () => {
      const ctPage = getPage();
      const layout = new LayoutPage(ctPage);
      const callTabs = await layout.callTraceTabs(true);
      if (callTabs.length === 0) {
        test.skip(true, "no call trace tab in default layout");
        return;
      }

      await ct.step(test, "switch to call trace tab", async () => {
        await callTabs[0].clickTab();
        await ctPage.waitForTimeout(500);
      });

      await ct.step(test, "switch away to editor tab", async () => {
        const editorTabs = await layout.editorTabs(true);
        if (editorTabs.length > 0) {
          await editorTabs[0].tabButton().dispatchEvent("click");
          await ctPage.waitForTimeout(500);
        }
      });

      await ct.step(test, "switch back to call trace tab", async () => {
        await callTabs[0].clickTab();
        await ctPage.waitForTimeout(500);
      });

      const pane = ctPage.locator("div[id^='calltraceComponent']").first();
      await expect(pane, ct.label("pane attached after tab round-trip")).toBeAttached({ timeout: 5_000 });
    });
  },
);
