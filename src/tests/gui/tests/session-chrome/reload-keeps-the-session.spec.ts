/**
 * reload-keeps-the-session.spec.ts — a desktop window whose page reloads
 * comes back showing its session: the location in the status bar, the
 * execution line in an editor, and the debugger controls.
 *
 * A page reloads through the disconnect notice's Reconnect
 * (`location.reload()`) or, on Windows, Electron's hidden-menu Ctrl+Shift+R;
 * `page.reload()` is the same navigation. Each page answers the main
 * process's `CODETRACER::started` once (`renderer.onStarted`), and the main
 * process sends the page its session after that answer
 * (`index/window_routing.answerStarted`).
 *
 * Two moments, because they take different paths:
 *
 *   - BEFORE the session is ready: the reload lands while the startup is still
 *     starting the replay and has sent the window nothing. The reloaded page's
 *     answer is the startup's, and the startup then sends it everything. This
 *     used to leave the window empty for good: the reload's own bootstrap took
 *     the page's only answer and the startup waited forever.
 *   - AFTER it is ready, and after a step: the window's recorded session and
 *     the replay's latest stop are sent to the new page
 *     (`bootstrapReloadedWindow`). The new page then sends `initialize`,
 *     `configurationDone` and `launch` to the same replay again
 *     (`ui_js.handleDapReplaySelected`); the replay server recognises the
 *     trace it already serves and does not set it up again ("skipping
 *     duplicate launch", `db-backend` `task_thread`), so no new stop follows
 *     and the stepped one is what the page shows. The test steps first, so a
 *     page that came back at the entry instead would fail it.
 *
 * The first test is the defect's arm only when the reload lands before the
 * startup's answer, which is what a cold start gives; on a fast, warm host the
 * startup can be answered first and the test then passes without the fix.
 */

import type { Page } from "@playwright/test";

import {
  test,
  expect,
  readyOnEntryTest as readyOnEntry,
  executionLine,
  executionLeavesLine,
} from "../../lib/fixtures";

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(180_000);

/** The window shows its session: a location in the status bar, the execution
 * line in an editor, and the debugger controls. Returns the execution line. */
async function showsTheSession(page: Page): Promise<number> {
  await readyOnEntry(page);
  const line = await executionLine(page);
  await expect(page.locator("#status-base .location-path").first()).not.toHaveText("", {
    timeout: 10_000,
  });
  await expect(page.locator(".isonim-debug-controls").first()).toBeVisible({ timeout: 10_000 });
  await expect(page.locator("#next-image")).toBeVisible({ timeout: 10_000 });
  return line;
}

test("a reload before the session is ready still brings the session", async ({ ctPage }) => {
  // `ctPage` is handed over as soon as the window has loaded, before the
  // startup has started the replay: reload at once.
  await ctPage.reload();
  await showsTheSession(ctPage);
});

test("a reload after a step brings back the stepped stop", async ({ ctPage }) => {
  const entry = await showsTheSession(ctPage);
  // One step, so the stop to come back is not the entry a fresh launch reaches.
  await ctPage.locator("#next-image").click();
  const stepped = await executionLeavesLine(ctPage, entry, "Next did not move the execution line");
  await ctPage.reload();
  expect(await showsTheSession(ctPage)).toBe(stepped);
  // And again: every page shakes hands for itself, not only the first reload.
  await ctPage.reload();
  expect(await showsTheSession(ctPage)).toBe(stepped);
});
