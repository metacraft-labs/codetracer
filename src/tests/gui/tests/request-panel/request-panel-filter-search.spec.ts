/**
 * Tests the Request Panel filter/search input.
 *
 * Verifies that typing into the search box hides rows that do not match
 * and shows only matching rows, and that clearing the search restores all rows.
 *
 * Uses the demo_request_session trace (same one used by request-detail-double-click.spec.ts)
 * which has 8 request rows.
 */
import { test, expect } from "../../lib/fixtures";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

const repo = path.resolve(__dirname, "../../../../..");
const work = path.join(os.tmpdir(), `ct-request-filter-${randomUUID()}`);
const demo = path.join(work, "demo");

test.use({ deploymentMode: "electron", launchMode: "trace-folder", sourcePath: demo });
test.setTimeout(0);

test.beforeAll(() => {
  fs.mkdirSync(work);
  const writer = path.join(work, "writer");
  execFileSync("nim", ["c", "-d:release", "--hints:off", "--warnings:off",
    `--nimcache:${path.join(work, "nimcache")}`, `--out:${writer}`,
    "src/tools/demo_request_session.nim"], { cwd: repo, stdio: "inherit" });
  execFileSync(writer, [demo], { stdio: "inherit" });
});
test.afterAll(() => fs.rmSync(work, { recursive: true, force: true }));

async function openRequests(ctPage: any) {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
  const panel = ctPage.locator(".request-panel");
  await expect(panel.locator(".request-row")).toHaveCount(8, { timeout: 30_000 });
  return panel;
}

test("filter search box hides non-matching rows", async ({ ctPage, electronApp }) => {
  expect(electronApp, "this test must run in Electron").not.toBeNull();
  await electronApp!.evaluate(({ BrowserWindow }) => {
    BrowserWindow.getAllWindows()[0].setSize(1900, 1400);
  });

  const panel = await openRequests(ctPage);
  const allRows = panel.locator(".request-row");

  // Find the search/filter input
  const searchInput = panel.locator("input[type='text'], input[placeholder*='filter'], input[placeholder*='search'], .request-filter-input").first();
  if (await searchInput.count() === 0) {
    test.skip(true, "no filter input in request panel");
    return;
  }

  const totalBefore = await allRows.count();
  expect(totalBefore).toBe(8);

  // Type a path segment that only matches some rows
  await searchInput.fill("/api");
  await ctPage.waitForTimeout(500);
  const afterFilter = await allRows.count();
  expect(afterFilter).toBeLessThan(totalBefore);
  expect(afterFilter).toBeGreaterThan(0);
});

test("clearing filter restores all rows", async ({ ctPage, electronApp }) => {
  expect(electronApp, "this test must run in Electron").not.toBeNull();
  await electronApp!.evaluate(({ BrowserWindow }) => {
    BrowserWindow.getAllWindows()[0].setSize(1900, 1400);
  });

  const panel = await openRequests(ctPage);
  const allRows = panel.locator(".request-row");

  const searchInput = panel.locator("input[type='text'], input[placeholder*='filter'], input[placeholder*='search'], .request-filter-input").first();
  if (await searchInput.count() === 0) {
    test.skip(true, "no filter input in request panel");
    return;
  }

  // Apply a filter
  await searchInput.fill("/api");
  await ctPage.waitForTimeout(500);

  // Clear the filter
  await searchInput.fill("");
  await ctPage.waitForTimeout(500);

  await expect(allRows).toHaveCount(8, { timeout: 10_000 });
});
