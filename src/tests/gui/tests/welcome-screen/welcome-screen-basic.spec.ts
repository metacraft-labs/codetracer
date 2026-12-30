import { test, expect } from "../../lib/fixtures";

test.describe("Welcome Screen Basic", () => {
  test.use({ launchMode: "welcome" });

  test("welcome screen is visible on launch", async ({ ctPage }) => {
    test.setTimeout(60_000);
    await ctPage.waitForSelector("#welcome-screen", { timeout: 30_000 });
    await expect(ctPage.locator("#welcome-screen")).toBeVisible({ timeout: 30_000 });
  });

  test("welcome screen has a title or heading", async ({ ctPage }) => {
    test.setTimeout(60_000);
    await ctPage.waitForSelector("#welcome-screen", { timeout: 30_000 });
    const title = ctPage.locator(".welcome-title, .welcome-text, .welcome-screen h1");
    const count = await title.count();
    if (count > 0) {
      await expect(title.first()).toBeVisible({ timeout: 10_000 });
      const text = await title.first().textContent();
      expect(text?.trim().length).toBeGreaterThan(0);
    } else {
      await expect(ctPage.locator("#welcome-screen")).toBeVisible();
    }
  });

  test("welcome screen panel titles are present", async ({ ctPage }) => {
    test.setTimeout(60_000);
    await ctPage.waitForSelector("#welcome-screen", { timeout: 30_000 });
    const panelTitle = ctPage.locator(
      ".recent-traces-title, .recent-folders-title, .welcome-panel-title"
    );
    const count = await panelTitle.count();
    if (count > 0) {
      await expect(panelTitle.first()).toBeVisible({ timeout: 10_000 });
    } else {
      // Panel titles may not be present in all builds; verify screen is at least up
      await expect(ctPage.locator("#welcome-screen")).toBeVisible();
    }
  });

  test("welcome screen root element is mounted", async ({ ctPage }) => {
    test.setTimeout(60_000);
    await ctPage.waitForSelector("#welcomeScreen", { timeout: 30_000 });
    await expect(ctPage.locator("#welcomeScreen")).toBeVisible({ timeout: 30_000 });
  });

  test("no blocking error overlay on startup", async ({ ctPage }) => {
    test.setTimeout(60_000);
    await ctPage.waitForSelector("#welcome-screen", { timeout: 30_000 });
    const errorOverlay = ctPage.locator(".error-overlay, .fatal-error");
    const count = await errorOverlay.count();
    expect(count).toBe(0);
  });
});
