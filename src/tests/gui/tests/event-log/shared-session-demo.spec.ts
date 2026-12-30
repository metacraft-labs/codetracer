/**
 * Demonstration of withSharedSession for event-log tests.
 *
 * These tests re-implement three cases from event-log-edge-cases.spec.ts
 * using a single shared CodeTracer session. CodeTracer launches once for
 * the whole describe block; the renderer reloads between tests to restore
 * the initial UI state without restarting Electron.
 *
 * The intent is to show the usage pattern and validate the approach.
 * Production test suites that have many tests over the same trace should
 * adopt this pattern to reduce total runtime.
 */

import { test, expect, readyOnEntryTest as readyOnEntry } from "../../lib/fixtures";
import { withSharedSession } from "../../lib/shared-ct-session";
import { LayoutPage } from "../../page-objects/layout-page";

test.setTimeout(180_000);

withSharedSession(
  "event-log shared session demo",
  { sourcePath: "noir_space_ship/", launchMode: "trace" },
  (getPage) => {
    // Wait for the execution-pointer arrow to appear after each reload.
    test.beforeEach(async () => {
      await readyOnEntry(getPage());
    });

    test("[EVENT-LOG] pane is present in default layout", async () => {
      await test.step("[EVENT-LOG] event log component attached", async () => {
        const pane = getPage().locator("div[id^='eventLogComponent']").first();
        await expect(pane).toBeAttached({ timeout: 15_000 });
      });
    });

    test("[EVENT-LOG] tab button is visible and clickable", async () => {
      const layout = new LayoutPage(getPage());

      await test.step("[EVENT-LOG] locate tab buttons", async () => {
        const tabs = await layout.eventLogTabs(true);
        if (tabs.length === 0) {
          test.skip(true, "no event log tab in default layout");
          return;
        }
        const tabButton = tabs[0].tabButton();
        await expect(tabButton).toBeAttached({ timeout: 10_000 });
      });

      await test.step("[EVENT-LOG] click tab and verify pane stays attached", async () => {
        const tabs = await layout.eventLogTabs(true);
        if (tabs.length === 0) return;
        await tabs[0].clickTab();
        await getPage().waitForTimeout(500);
        const pane = getPage().locator("div[id^='eventLogComponent']").first();
        await expect(pane).toBeAttached({ timeout: 5_000 });
      });
    });

    test("[EVENT-LOG] switching to tab does not hide the editor", async () => {
      const layout = new LayoutPage(getPage());

      await test.step("[EVENT-LOG] click event log tab", async () => {
        const eventTabs = await layout.eventLogTabs(true);
        if (eventTabs.length === 0) {
          test.skip(true, "no event log tab in default layout");
          return;
        }
        await eventTabs[0].clickTab();
        await getPage().waitForTimeout(500);
      });

      await test.step("[EVENT-LOG] editor component still attached", async () => {
        const editorPane = getPage().locator("div[id^='editorComponent']").first();
        await expect(editorPane).toBeAttached({ timeout: 5_000 });
      });
    });
  },
);
