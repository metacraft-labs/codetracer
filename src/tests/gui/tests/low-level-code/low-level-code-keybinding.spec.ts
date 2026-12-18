/**
 * Tests that:
 *  - Alt+1 opens the Low Level Code view
 *  - The LLC pane shows instruction rows for the current stop
 *  - Clicking an instruction row changes the debugger position
 *
 * Uses the noir_space_ship trace (always available as a pre-built trace).
 * Noir traces expose LLC as ACIR opcodes; native traces expose assembly.
 *
 * The beforeEach navigates to the entry-point stop so LLC has data to show.
 */
import { test, expect } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(120_000);

async function currentLocation(ctPage: any) {
  return ctPage.evaluate(() => {
    const loc = (window as any).data?.services?.debugger?.location;
    return loc ? { line: loc.line, step: Number(loc.rrTicks ?? loc.step ?? 0) } : null;
  });
}

/** Open the LLC pane via Alt+1 and wait until the root element is attached. */
async function openLlcPane(ctPage: any) {
  await ctPage.keyboard.press("Alt+1");
  // Wait for the GoldenLayout panel mount — panel_host renders the IsoNim LLC
  // view inside a tab; .low-level-code is the view's root class.
  await ctPage.waitForSelector(".low-level-code", { timeout: 15_000 });
}

test.beforeEach(async ({ ctPage }) => {
  // Wait for the layout shell, then navigate to the entry stop so the backend
  // has a valid stop position and can serve LLC data.
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
  const layout = new LayoutPage(ctPage);
  await layout.clickRunToEntryButton();
  // Allow the stop loader to populate the LLC VM.
  await ctPage.waitForTimeout(1_000);
});

// ---------------------------------------------------------------------------

test("Alt+1 opens the Low Level Code pane", async ({ ctPage }) => {
  await openLlcPane(ctPage);
  await expect(ctPage.locator(".low-level-code").first()).toBeVisible({ timeout: 10_000 });
});

test("LLC pane shows instruction rows after a stop", async ({ ctPage }) => {
  await openLlcPane(ctPage);

  // Wait for either actual instructions or the empty-state slot.
  const instructions = ctPage.locator(".low-level-code-instructions .low-level-code-instruction");
  const empty = ctPage.locator(".low-level-code-empty");
  await Promise.race([
    instructions.first().waitFor({ state: "attached", timeout: 15_000 }),
    empty.first().waitFor({ state: "attached", timeout: 15_000 }),
  ]);

  // The trace MUST supply instructions for a valid stop; empty is a failure.
  const instructionCount = await instructions.count();
  expect(instructionCount).toBeGreaterThan(0);
});

test("clicking a non-active instruction row seeks to that instruction", async ({ ctPage }) => {
  await openLlcPane(ctPage);

  const instructions = ctPage.locator(
    ".low-level-code-instructions .low-level-code-instruction:not(.active-instruction):not(.execution-pointer)",
  );
  await instructions.first().waitFor({ state: "visible", timeout: 15_000 });

  const before = await currentLocation(ctPage);

  const count = await instructions.count();
  // Click the last available non-active row to maximise the chance of a seek.
  await instructions.nth(count - 1).click();
  await ctPage.waitForTimeout(1_500);

  const after = await currentLocation(ctPage);
  // A click on an instruction must move the debug cursor.
  expect(after?.step !== before?.step || after?.line !== before?.line).toBe(true);
});
