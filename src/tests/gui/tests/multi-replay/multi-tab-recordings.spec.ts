import { test, expect } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace", deploymentMode: "electron" });
test.setTimeout(0);

test("opens a second session tab from the + button", async ({ ctPage, electronApp }) => {
  expect(electronApp, "this test requires the real Electron main process").not.toBeNull();
  const layout = new LayoutPage(ctPage);
  await layout.waitForTraceLoaded();
  await layout.waitForAllComponentsLoaded();

  await expect(ctPage.locator(".session-tab")).toHaveCount(1);
  await ctPage.locator(".session-tab-add").click();
  await expect(ctPage.locator(".session-tab")).toHaveCount(2);
});

test("first tab retains its trace after opening a second tab", async ({ ctPage, electronApp }) => {
  expect(electronApp, "this test requires the real Electron main process").not.toBeNull();
  const layout = new LayoutPage(ctPage);
  await layout.waitForTraceLoaded();
  await layout.waitForAllComponentsLoaded();

  await ctPage.locator(".session-tab-add").click();
  await expect(ctPage.locator(".session-tab")).toHaveCount(2);

  await ctPage.locator(".session-tab").nth(0).click();

  const trace = await ctPage.evaluate(() => (window as any).data.sessions[0].trace);
  expect(trace, "first tab trace should still be loaded after opening a second tab").not.toBeNull();
});

test("new tab starts with welcome screen visible", async ({ ctPage, electronApp }) => {
  expect(electronApp, "this test requires the real Electron main process").not.toBeNull();
  const layout = new LayoutPage(ctPage);
  await layout.waitForTraceLoaded();
  await layout.waitForAllComponentsLoaded();

  await ctPage.locator(".session-tab-add").click();
  await expect(ctPage.locator(".session-tab")).toHaveCount(2);

  await ctPage.locator(".session-tab").nth(1).click();

  await expect(ctPage.locator("#welcomeScreen")).toBeVisible();
});

test("can switch back and forth between tabs without crash", async ({ ctPage, electronApp, consoleErrors }) => {
  expect(electronApp, "this test requires the real Electron main process").not.toBeNull();
  const layout = new LayoutPage(ctPage);
  await layout.waitForTraceLoaded();
  await layout.waitForAllComponentsLoaded();

  await ctPage.locator(".session-tab-add").click();
  await expect(ctPage.locator(".session-tab")).toHaveCount(2);
  await ctPage.locator(".session-tab-add").click();
  await expect(ctPage.locator(".session-tab")).toHaveCount(3);

  for (let i = 0; i < 5; i++) {
    await ctPage.locator(".session-tab").nth(i % 3).click();
  }

  // Filter out benign Electron-level errors (resource loading failures, wasm syscall warnings)
  // and only flag actual JavaScript runtime errors (TypeError, ReferenceError, Uncaught, etc.)
  const jsErrors = consoleErrors.filter((e) => {
    if (e.includes("ERR_FILE_NOT_FOUND") || e.includes("ERR_BLOCKED") || e.includes("unsupported syscall")) {
      return false;
    }
    return e.includes("Uncaught") || e.includes("TypeError") || e.includes("ReferenceError") || e.includes("SyntaxError");
  });
  expect(jsErrors, `unexpected JS runtime errors after tab switching: ${jsErrors.join(", ")}`).toHaveLength(0);
});

test("each tab has a session-tab-label", async ({ ctPage, electronApp }) => {
  expect(electronApp, "this test requires the real Electron main process").not.toBeNull();
  const layout = new LayoutPage(ctPage);
  await layout.waitForTraceLoaded();
  await layout.waitForAllComponentsLoaded();

  await ctPage.locator(".session-tab-add").click();
  await expect(ctPage.locator(".session-tab")).toHaveCount(2);
  await ctPage.locator(".session-tab-add").click();
  await expect(ctPage.locator(".session-tab")).toHaveCount(3);

  const tabs = ctPage.locator(".session-tab");
  const count = await tabs.count();
  for (let i = 0; i < count; i++) {
    await expect(tabs.nth(i).locator(".session-tab-label")).toHaveCount(1);
  }
});
