/**
 * A recording opened through `ct host` draws its layout in a browser.
 *
 * `ct host` serves the desktop's own renderer bundle. The desktop window's
 * Agent Harbor session strip starts a feed over Electron's IPC to the main
 * process; it reached `require('electron')` on trace load even in a
 * browser, which has no `require`, and the exception left the page blank —
 * no layout, no panes (codetracer-pm issues/2026-12-06-ct-host-in-a-browser-
 * is-a-blank-page-because-the-agent-harbor-session-feed-requires-electron.md).
 *
 * The page must draw the layout with its panes mounted and the recording's
 * source open, and raise no `require is not defined`. (The session strip
 * stays empty there: a browser has no main process to follow a server for
 * it.)
 *
 * No mocks: the real `ct host`, Chromium and a real recording.
 */

import { expect } from "@playwright/test";
import { test } from "../lib/fixtures";

test.describe("ct host in a browser", () => {
  test.use({
    deploymentMode: "web",
    sourcePath: "py_console_logs/main.py",
    launchMode: "trace",
  });

  test("draws the layout, its panes and the source", async ({ ctPage }) => {
    const requireErrors: string[] = [];
    ctPage.on("pageerror", (e) => {
      if (/require is not defined/.test(String(e?.message ?? e))) requireErrors.push(String(e));
    });
    await expect.poll(async () => ctPage.locator(".lm_goldenlayout .lm_content .component-container").count(),
      { timeout: 60_000 }).toBeGreaterThan(3);
    await expect(ctPage.locator(".lm_goldenlayout .lm_tab .lm_title").filter({ hasText: "main.py" }))
      .not.toHaveCount(0, { timeout: 60_000 });
    expect(requireErrors).toEqual([]);
  });
});
