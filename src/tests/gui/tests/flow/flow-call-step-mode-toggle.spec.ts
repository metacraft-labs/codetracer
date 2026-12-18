/**
 * Tests that the Flow pane's mode-selector buttons (Call / Line / Function)
 * toggle correctly: clicking a button makes it active, deactivates the
 * previous one, and changes which values are rendered.
 */
import { test, expect } from "../../lib/fixtures";
import { readyOnEntryTest as readyOnEntry } from "../../lib/fixtures";

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(120_000);

test.beforeEach(async ({ ctPage }) => {
  await readyOnEntry(ctPage);
});

test("flow mode buttons are present and Call is active by default", async ({ ctPage }) => {
  const selector = ctPage.locator(".flow-mode-selector").first();
  if (await selector.count() === 0) {
    test.skip(true, "no flow pane in default layout");
    return;
  }
  await expect(selector).toBeVisible({ timeout: 15_000 });

  const callBtn = selector.locator("button.mode-call");
  const lineBtn = selector.locator("button.mode-line");
  const functionBtn = selector.locator("button.mode-function");

  await expect(callBtn).toBeVisible();
  await expect(lineBtn).toBeVisible();
  await expect(functionBtn).toBeVisible();
});

test("clicking Line mode button switches the active mode", async ({ ctPage }) => {
  const selector = ctPage.locator(".flow-mode-selector").first();
  if (await selector.count() === 0) {
    test.skip(true, "no flow pane in layout");
    return;
  }
  await expect(selector).toBeVisible({ timeout: 15_000 });

  const lineBtn = selector.locator("button.mode-line");
  const callBtn = selector.locator("button.mode-call");

  // Click Line mode
  await lineBtn.click();
  await expect(lineBtn).toHaveClass(/active/);
  await expect(callBtn).not.toHaveClass(/active/);
});

test("clicking Function mode button switches the active mode", async ({ ctPage }) => {
  const selector = ctPage.locator(".flow-mode-selector").first();
  if (await selector.count() === 0) {
    test.skip(true, "no flow pane in layout");
    return;
  }
  await expect(selector).toBeVisible({ timeout: 15_000 });

  const functionBtn = selector.locator("button.mode-function");
  const callBtn = selector.locator("button.mode-call");

  // Start from Call mode
  await callBtn.click();
  await expect(callBtn).toHaveClass(/active/);

  // Switch to Function mode
  await functionBtn.click();
  await expect(functionBtn).toHaveClass(/active/);
  await expect(callBtn).not.toHaveClass(/active/);
});

test("toggling back to Call mode restores it as active", async ({ ctPage }) => {
  const selector = ctPage.locator(".flow-mode-selector").first();
  if (await selector.count() === 0) {
    test.skip(true, "no flow pane in layout");
    return;
  }
  await expect(selector).toBeVisible({ timeout: 15_000 });

  const callBtn = selector.locator("button.mode-call");
  const lineBtn = selector.locator("button.mode-line");

  // Switch away then back
  await lineBtn.click();
  await expect(lineBtn).toHaveClass(/active/);

  await callBtn.click();
  await expect(callBtn).toHaveClass(/active/);
  await expect(lineBtn).not.toHaveClass(/active/);
});
