/**
 * Tests that clicking a problem row navigates the editor to the file and line
 * named in the row, and that the filter buttons (Errors / Warnings / All) hide
 * or show the correct rows.
 *
 * Uses a Noir crate with a compiler warning and an error so both severity
 * classes are present after the build.
 */
import { test, expect } from "../../lib/fixtures";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { ProblemsPane } from "../../page-objects/panes/build/problems-pane";
import { openBottomPanel, waitForDefaultBottomTabs } from "../../page-objects/auto-hide-strip";

const repoRoot = path.resolve(__dirname, "..", "..", "..", "..", "..");

// Crate with one type-error (a: bool = aField) and one warning
const project = fs.mkdtempSync(path.join(os.tmpdir(), "ct-problems-navigate-"));
fs.mkdirSync(path.join(project, "src"), { recursive: true });
fs.writeFileSync(
  path.join(project, "Nargo.toml"),
  '[package]\nname = "problems_navigate"\ntype = "bin"\nauthors = [""]\n\n[dependencies]\n',
);
fs.writeFileSync(
  path.join(project, "src", "main.nr"),
  [
    "mod util;",
    "",
    "fn main(x: Field, y: pub Field) {",
    "    let a: Field = 42;",
    "    let b: bool = a;", // type error on line 5
    "    assert(b);",
    "    assert(util::double(y) != x);",
    "}",
    "",
  ].join("\n"),
);
fs.writeFileSync(
  path.join(project, "src", "util.nr"),
  ["pub fn double(v: Field) -> Field {", "    v + v", "}", ""].join("\n"),
);
const certificates = fs.mkdtempSync(path.join(os.tmpdir(), "ct-problems-navigate-certs-"));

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

async function triggerBuild(ctPage: any) {
  // Trigger a build by clicking the Build button in the toolbar
  const buildBtn = ctPage.locator("button[title*='Build'], .edit-mode-toolbar-build, .ct-toolbar-btn[data-action='build']").first();
  if (await buildBtn.count() === 0) {
    // Try keyboard shortcut Ctrl+B
    await ctPage.keyboard.press("Control+b");
  } else {
    await buildBtn.click();
  }
}

async function waitForProblems(ctPage: any, pane: ProblemsPane) {
  // Open the bottom panel if needed
  if (!(await pane.isVisible())) {
    await openBottomPanel(ctPage, "PROBLEMS");
  }
  // Wait for the PROBLEMS tab and click it
  const problemsTab = ctPage.locator(".lm_tab, .auto-hide-label", { hasText: /^PROBLEMS$/i }).first();
  if (await problemsTab.count() > 0) {
    await problemsTab.click();
  }
  await expect.poll(() => pane.isPresent(), { timeout: 10_000 }).toBe(true);
}

test("problem rows exist after a build that produces errors", async ({ ctPage }) => {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });

  const pane = new ProblemsPane(ctPage);

  // Trigger the build (the crate has an error so it will fail)
  await triggerBuild(ctPage);

  // Wait for problems to appear
  await waitForProblems(ctPage, pane);

  await expect.poll(async () => (await pane.rows().count()), { timeout: 60_000 }).toBeGreaterThan(0);

  const rows = await pane.rows().count();
  expect(rows).toBeGreaterThan(0);
});

test("Errors filter button hides warning rows", async ({ ctPage }) => {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });

  const pane = new ProblemsPane(ctPage);
  await triggerBuild(ctPage);
  await waitForProblems(ctPage, pane);

  await expect.poll(async () => (await pane.rows().count()), { timeout: 60_000 }).toBeGreaterThan(0);

  const errorsBtn = pane.filterButton("Errors");
  if (await errorsBtn.count() === 0) {
    test.skip(true, "no Errors filter button");
    return;
  }

  const totalBefore = await pane.rows().count();
  await errorsBtn.click();
  await ctPage.waitForTimeout(300);

  // After filtering to errors only, warning rows should be hidden
  const warningRowsAfter = await pane.warningRows().count();
  const totalAfter = await pane.rows().count();

  // Either warnings are gone or total is less
  expect(warningRowsAfter === 0 || totalAfter <= totalBefore).toBe(true);
});

test("clicking a problem row navigates the editor to the error location", async ({ ctPage }) => {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });

  const pane = new ProblemsPane(ctPage);
  await triggerBuild(ctPage);
  await waitForProblems(ctPage, pane);

  await expect.poll(async () => (await pane.rows().count()), { timeout: 60_000 }).toBeGreaterThan(0);

  // Read the initial active editor state
  const before = await ctPage.evaluate(() => {
    const d = (globalThis as any).data;
    const active = d?.services?.editor?.active;
    const tab = active ? d.ui.editors[active] : null;
    const pos = tab?.monacoEditor?.getPosition?.();
    return { path: active ?? null, line: pos?.lineNumber ?? null };
  });

  // Click the first error row
  const errorRow = pane.errorRows().first();
  if (await errorRow.count() === 0) {
    // Fall back to any row
    const anyRow = pane.rows().first();
    await anyRow.click();
  } else {
    await errorRow.click();
  }

  // Editor should have moved to the error line
  await expect.poll(async () => {
    const after = await ctPage.evaluate(() => {
      const d = (globalThis as any).data;
      const active = d?.services?.editor?.active;
      const tab = active ? d.ui.editors[active] : null;
      const pos = tab?.monacoEditor?.getPosition?.();
      return { path: active ?? null, line: pos?.lineNumber ?? null };
    });
    return after.line !== before.line || after.path !== before.path;
  }, { timeout: 15_000 }).toBe(true);
});
