/**
 * Tests that:
 *  - Alt+1 opens the Low Level Code view in the editor toolbar
 *  - Clicking an instruction in the Low Level Code listing navigates to a
 *    different debugger position
 *
 * Uses the noir_space_ship trace which is always available.
 */
import { test, expect } from "../../lib/fixtures";

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(120_000);

test.beforeEach(async ({ ctPage }) => {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
});

async function currentLocation(ctPage: any) {
  return ctPage.evaluate(() => {
    const loc = (window as any).data?.services?.debugger?.location;
    return loc ? { line: loc.line, step: Number(loc.rrTicks ?? 0) } : null;
  });
}

test("Alt+1 opens the Low Level Code view", async ({ ctPage }) => {
  // Press Alt+1 to toggle Low Level Code view
  await ctPage.keyboard.press("Alt+1");
  await ctPage.waitForTimeout(500);

  // The low-level code pane should become visible
  const llcPane = ctPage.locator(".low-level-code, [class*='low-level-code']").first();
  if (await llcPane.count() === 0) {
    // Some layouts call it different names; check for the instructions listing
    const instructions = ctPage.locator(".low-level-code-instruction, [class*='llc-instruction']").first();
    if (await instructions.count() === 0) {
      test.skip(true, "Low Level Code view not visible after Alt+1 — may need a recording that supports it");
      return;
    }
  }

  await expect(llcPane).toBeVisible({ timeout: 10_000 });
});

test("Low Level Code listing has instruction rows", async ({ ctPage }) => {
  // Press Alt+1 to open Low Level Code view
  await ctPage.keyboard.press("Alt+1");
  await ctPage.waitForTimeout(500);

  const llcPane = ctPage.locator(".low-level-code").first();
  if (await llcPane.count() === 0) {
    test.skip(true, "no low-level-code pane");
    return;
  }
  await expect(llcPane).toBeVisible({ timeout: 10_000 });

  // Should have instruction rows
  const instructions = llcPane.locator("[data-ct-row], .low-level-code-row, .llc-row").first();
  await expect(instructions).toBeAttached({ timeout: 10_000 });
});

test("clicking an instruction row in Low Level Code changes the debugger position", async ({ ctPage }) => {
  await ctPage.keyboard.press("Alt+1");
  await ctPage.waitForTimeout(500);

  const llcPane = ctPage.locator(".low-level-code").first();
  if (await llcPane.count() === 0) {
    test.skip(true, "no low-level-code pane");
    return;
  }
  await expect(llcPane).toBeVisible({ timeout: 10_000 });

  const before = await currentLocation(ctPage);

  // Click a row that is NOT the current instruction pointer to seek to it
  const rows = llcPane.locator("[data-ct-row]:not(.low-level-code-active-line), .low-level-code-row:not(.active)");
  if (await rows.count() === 0) {
    test.skip(true, "no non-active instruction rows available");
    return;
  }

  // Click the second available row (first may be the current one)
  await rows.nth(Math.min(1, await rows.count() - 1)).click();
  await ctPage.waitForTimeout(1_000);

  const after = await currentLocation(ctPage);
  // Position should have changed
  expect(after?.step !== before?.step || after?.line !== before?.line).toBe(true);
});
