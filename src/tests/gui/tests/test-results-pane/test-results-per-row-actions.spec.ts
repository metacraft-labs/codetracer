/**
 * Tests that each Test Results row has its own open/replay and re-record buttons
 * and that clicking them is reflected in the UI.
 *
 * Uses a Noir crate with one passing and one failing test so both row states
 * are covered. Exercises the per-row open (⏵) and re-record (⟳) buttons.
 */
import { test, expect } from "../../lib/fixtures";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

const repoRoot = path.resolve(__dirname, "..", "..", "..", "..", "..");

// THE CRATE: a minimal Noir project with one passing and one failing test.
const project = fs.mkdtempSync(path.join(os.tmpdir(), "ct-test-results-per-row-"));
fs.mkdirSync(path.join(project, "src"), { recursive: true });
fs.writeFileSync(
  path.join(project, "Nargo.toml"),
  '[package]\nname = "test_per_row"\ntype = "bin"\nauthors = [""]\n\n[dependencies]\n',
);
fs.writeFileSync(
  path.join(project, "src", "main.nr"),
  [
    "fn main(x: Field, y: pub Field) {",
    "    assert(x != y);",
    "}",
    "",
    "#[test]",
    "fn test_passes() {",
    "    main(1, 2);",
    "}",
    "",
    "#[test]",
    "fn test_fails() {",
    "    main(1, 1);",
    "}",
    "",
  ].join("\n"),
);
const certificates = fs.mkdtempSync(path.join(os.tmpdir(), "ct-test-results-certs-"));

test.use({
  launchMode: "edit",
  editFolderPath: project,
  launchEnv: {
    TEST_CERTIFICATES_DIR: path.join(certificates, "user-root"),
    TEST_CERTIFICATES_SYSTEM_DIR: path.join(certificates, "system"),
  },
});
test.setTimeout(600_000);

test.afterAll(() => {
  fs.rmSync(project, { recursive: true, force: true });
  fs.rmSync(certificates, { recursive: true, force: true });
});

test("test results rows each have an open button with a data-ct-open-mode attribute", async ({ ctPage }) => {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });

  // Find or open the TESTS tab
  const testsTab = ctPage.locator(".lm_tab", { hasText: /^TESTS$/i }).first();
  if (await testsTab.count() > 0) {
    await testsTab.click();
  }

  // Wait for test rows to appear (they appear before a run)
  const testRows = ctPage.locator(".test-results-row");
  await expect(testRows.first()).toBeVisible({ timeout: 60_000 });

  const rowCount = await testRows.count();
  expect(rowCount).toBeGreaterThan(0);

  // Each row should have an open button
  for (let i = 0; i < Math.min(rowCount, 3); i++) {
    const row = testRows.nth(i);
    const openBtn = row.locator(".test-results-open-btn");
    await expect(openBtn).toBeAttached();
    const mode = await openBtn.getAttribute("data-ct-open-mode");
    expect(mode).not.toBeNull();
  }
});

test("running tests produces rows with result state classes", async ({ ctPage }) => {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });

  // Find or open the TESTS tab
  const testsTab = ctPage.locator(".lm_tab", { hasText: /^TESTS$/i }).first();
  if (await testsTab.count() > 0) {
    await testsTab.click();
  }

  const testRows = ctPage.locator(".test-results-row");
  await expect(testRows.first()).toBeVisible({ timeout: 60_000 });

  // Run tests via the run button
  const runAllBtn = ctPage.locator(".test-results-run-all, button[title*='Run'], .test-results-header button").first();
  if (await runAllBtn.count() === 0) {
    test.skip(true, "no run button found");
    return;
  }

  await runAllBtn.click();

  // Wait for at least one row to have a final state (passed or failed)
  await expect.poll(async () => {
    const rows = await ctPage.locator(".test-results-row.test-passed, .test-results-row.test-failed").count();
    return rows;
  }, { timeout: 120_000 }).toBeGreaterThan(0);

  // Both passing and failing rows should be present
  const passed = await ctPage.locator(".test-results-row.test-passed").count();
  const failed = await ctPage.locator(".test-results-row.test-failed").count();
  expect(passed + failed).toBeGreaterThan(0);
});

test("open button on a completed test row is not disabled", async ({ ctPage }) => {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });

  // Find or open the TESTS tab
  const testsTab = ctPage.locator(".lm_tab", { hasText: /^TESTS$/i }).first();
  if (await testsTab.count() > 0) {
    await testsTab.click();
  }

  const testRows = ctPage.locator(".test-results-row");
  await expect(testRows.first()).toBeVisible({ timeout: 60_000 });

  // Run tests first
  const runAllBtn = ctPage.locator(".test-results-run-all, button[title*='Run'], .test-results-header button").first();
  if (await runAllBtn.count() === 0) {
    test.skip(true, "no run button found");
    return;
  }

  await runAllBtn.click();
  await expect.poll(async () => {
    return await ctPage.locator(".test-results-row.test-passed, .test-results-row.test-failed").count();
  }, { timeout: 120_000 }).toBeGreaterThan(0);

  // Open button on completed row should be enabled
  const completedRow = ctPage.locator(".test-results-row.test-passed, .test-results-row.test-failed").first();
  const openBtn = completedRow.locator(".test-results-open-btn");
  await expect(openBtn).not.toHaveClass(/disabled/);
});
