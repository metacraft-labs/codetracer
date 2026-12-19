/**
 * The command palette keeps what is typed as it opens.
 *
 * Opening the palette on its commands (`Ctrl+Shift+P`, CUA's
 * `palette.open-commands`) shows its input at once and, on a timer, writes
 * the mode's prefix (`:`) into it. (`Ctrl+P`, the file search, has no
 * prefix to write.) Until 2026-12-10 that write was
 * unconditional, so text typed before the timer fired was replaced by the
 * prefix: `:wincmd o` typed as the palette appeared ran as a bare `:`
 * (it made layout-gestures-desktop.spec.ts's `:wincmd o` case flaky).
 *
 * The typing here happens in the SAME task as the key that opens the
 * palette, so it is before the timer whatever the machine's load: the
 * check is deterministic, not a race won or lost.
 *
 * Unchanged and checked too: `Ctrl+Shift+P` on a palette that is already
 * open still resets its input to the prefix.
 */
import * as path from "node:path";

import { test, expect, codetracerInstallDir } from "../../lib/fixtures";
import { CommandPalette } from "../../page-objects/command-palette/command-palette";

const testFolder = path.join(codetracerInstallDir, "test-programs");

/** Longer than the palette's opening timer (200 ms) and its reopen timer. */
const PastTheTimers = 600;

test.describe("The command palette keeps early typing", () => {
  test.setTimeout(120_000);
  test.use({
    launchMode: "edit",
    editFolderPath: testFolder,
    deploymentMode: "web",
  });

  test("text typed in the task that opens the palette survives its prefix timer", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    const typedAtOnce = await ctPage.evaluate(() => {
      const target = document.activeElement ?? document.body;
      target.dispatchEvent(
        new KeyboardEvent("keydown", {
          key: "P",
          code: "KeyP",
          ctrlKey: true,
          shiftKey: true,
          bubbles: true,
          cancelable: true,
        }),
      );
      // The key opened the palette (else the check below is vacuous).
      const open = !!document
        .getElementById("command-view")
        ?.closest(".command-container:not(.hidden)");
      if (!open) return "not opened";
      const field = document.getElementById(
        "command-query-text",
      ) as HTMLInputElement | null;
      if (!field) return null;
      field.value = ":wincmd o";
      field.dispatchEvent(new Event("input", { bubbles: true }));
      return field.value;
    });
    expect(typedAtOnce).toBe(":wincmd o");
    await ctPage.waitForTimeout(PastTheTimers);
    await expect(ctPage.locator("#command-query-text")).toHaveValue(":wincmd o");
  });

  test("Ctrl+Shift+P on an open palette still resets its input to the prefix", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    const palette = new CommandPalette(ctPage);
    await ctPage.keyboard.press("Control+Shift+KeyP");
    await expect.poll(() => palette.isVisible()).toBe(true);
    const query = ctPage.locator("#command-query-text");
    await expect(query).toHaveValue(":", { timeout: 5_000 });
    await ctPage.waitForTimeout(PastTheTimers);
    await query.fill(":some earlier text");
    await expect(query).toHaveValue(":some earlier text");
    await ctPage.keyboard.press("Control+Shift+KeyP");
    await expect(query).toHaveValue(":", { timeout: 5_000 });
  });
});
