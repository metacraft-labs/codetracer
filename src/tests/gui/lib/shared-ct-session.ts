/**
 * Shared CodeTracer session helper for bundled Playwright tests.
 *
 * withSharedSession wraps a test.describe block and launches CodeTracer
 * ONCE for the whole group via test.beforeAll, then reloads the renderer
 * between tests to restore a clean initial UI state — without paying the
 * full Electron startup cost per test case.
 *
 * Usage:
 *
 *   import { withSharedSession } from "../../lib/shared-ct-session";
 *   import { test, expect, readyOnEntryTest as readyOnEntry } from "../../lib/fixtures";
 *
 *   withSharedSession(
 *     "event-log checks",
 *     { sourcePath: "noir_space_ship/", launchMode: "trace" },
 *     (getPage) => {
 *       test.beforeEach(async () => { await readyOnEntry(getPage()); });
 *
 *       test("[EVENT-LOG] pane is present", async () => {
 *         const page = getPage();
 *         await test.step("[EVENT-LOG] pane attached", async () => {
 *           await expect(page.locator("div[id^='eventLogComponent']").first())
 *             .toBeAttached({ timeout: 15_000 });
 *         });
 *       });
 *     },
 *   );
 *
 * Design notes:
 *
 * - CodeTracer launches once in beforeAll; a page.reload() between tests
 *   restarts the renderer while the Electron main process and backend
 *   services stay alive. The re-connection brings the UI back to tick 0.
 *
 * - `getPage()` is a getter, not a direct reference, because the page is
 *   populated asynchronously in beforeAll. Calling it before that completes
 *   throws with a clear message.
 *
 * - The session uses launchMode "trace" or "trace-folder" only. Other modes
 *   (welcome, edit, deepreview) are not supported here.
 *
 * - Use test.step("[COMPONENT] description", ...) inside test bodies to
 *   produce labelled steps in the Playwright HTML report. A failing step is
 *   shown with the label, satisfying the per-test failure annotation goal.
 */

import type { Page } from "@playwright/test";
import { test, readyOnEntryTest } from "./fixtures";
import {
  launchTraceElectron,
  launchTraceFolderElectron,
  codetracerInstallDir,
  type LaunchResult,
} from "./fixtures";
import {
  prepareUserLayout,
  ensureDefaultConfig,
  resetAutoHideState,
  resetEditLayout,
} from "./layout-reset";

/** Options for withSharedSession, mirroring the subset of ctPage options it covers. */
export interface SharedCtOpts {
  /** Path under test-programs/, or an absolute path to a trace folder. */
  sourcePath: string;
  /** How to launch: record on demand ("trace") or use a pre-built folder ("trace-folder"). */
  launchMode: "trace" | "trace-folder";
}

/**
 * Wrap a describe block so CodeTracer launches once for all tests inside it.
 *
 * @param label - The describe block label shown in test reports.
 * @param opts - Which trace to open.
 * @param defineTests - Callback that declares the tests. Receives `getPage`,
 *   a getter that returns the shared Playwright Page. The getter throws if
 *   called before beforeAll has completed (i.e. not inside a test body or
 *   beforeEach).
 */
export function withSharedSession(
  label: string,
  opts: SharedCtOpts,
  defineTests: (getPage: () => Page) => void,
): void {
  test.describe(label, () => {
    let launchResult: LaunchResult | null = null;

    test.beforeAll(async () => {
      // Reset the saved arrangement to the product's own first-run state,
      // matching what the per-test ctPage fixture does before every launch.
      prepareUserLayout({ bundledLayout: false, preserveUserLayout: false }, codetracerInstallDir);
      ensureDefaultConfig(codetracerInstallDir, "");
      resetAutoHideState();
      resetEditLayout();

      if (opts.launchMode === "trace") {
        launchResult = await launchTraceElectron(opts.sourcePath);
      } else {
        launchResult = await launchTraceFolderElectron(opts.sourcePath);
      }
      // Wait for the trace to fully load (ct/complete-move) before the first
      // beforeEach reload. Without this, the first reload fires before the
      // session data is complete, leaving the reconnect with nothing to replay.
      if (launchResult?.page !== undefined) {
        await readyOnEntryTest(launchResult.page);
      }
    });

    test.afterAll(async () => {
      if (launchResult !== null) {
        await launchResult.teardown();
        launchResult = null;
      }
    });

    // Reload the renderer between tests to restore a known initial UI state.
    // The Electron main process, backend services, and already-indexed trace
    // all remain alive; only the renderer JavaScript restarts.
    test.beforeEach(async () => {
      const page = launchResult?.page;
      if (page !== undefined && !page.isClosed()) {
        await page.reload({ timeout: 30_000 });
      }
    });

    defineTests((): Page => {
      if (launchResult === null || launchResult.page === undefined) {
        throw new Error(
          "withSharedSession: page not available — was beforeAll skipped or did launch fail?",
        );
      }
      return launchResult.page;
    });
  });
}
