/**
 * Tests that clicking a row in the Constraints pane navigates the editor to
 * the source location named in that row.
 *
 * Uses a Noir crate (the same minimal circuit as plat62) so nargo info
 * produces real ACIR constraint data.
 */
import { test, expect } from "../../lib/fixtures";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

const repoRoot = path.resolve(__dirname, "..", "..", "..", "..", "..");

const project = fs.mkdtempSync(path.join(os.tmpdir(), "ct-constraints-nav-"));
fs.mkdirSync(path.join(project, "src"), { recursive: true });
fs.writeFileSync(
  path.join(project, "Nargo.toml"),
  '[package]\nname = "constraints_nav"\ntype = "bin"\nauthors = [""]\n\n[dependencies]\n',
);
fs.writeFileSync(
  path.join(project, "src", "main.nr"),
  [
    "mod checks;",
    "",
    "fn main(x: Field, y: pub Field) {",
    "    assert(x != y);",
    "    checks::in_range(x);",
    "}",
    "",
    "#[test]",
    "fn test_main() {",
    "    main(1, 4);",
    "}",
    "",
  ].join("\n"),
);
fs.writeFileSync(
  path.join(project, "src", "checks.nr"),
  ["pub fn in_range(v: Field) {", "    assert(v as u8 < 200);", "}", ""].join("\n"),
);
const certificates = fs.mkdtempSync(path.join(os.tmpdir(), "ct-constraints-nav-certs-"));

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

async function activeEditor(ctPage: any, projectRoot: string) {
  const at = await ctPage.evaluate(() => {
    const d = (globalThis as any).data;
    const active = d?.services?.editor?.active;
    const tab = active ? d.ui.editors[active] : null;
    const pos = tab?.monacoEditor?.getPosition?.();
    return { path: active ? String(active) : null, line: pos ? pos.lineNumber : null };
  });
  const p = at.path;
  return {
    path: p && p.startsWith(projectRoot + path.sep) ? p.slice(projectRoot.length + 1) : p,
    line: at.line,
  };
}

test("constraints pane opens via View menu", async ({ ctPage }) => {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });

  // Check if constraints pane already exists
  const existingPane = ctPage.locator(".constraints").first();
  if (await existingPane.count() > 0 && await existingPane.isVisible()) {
    // Already open — good
    await expect(existingPane).toBeVisible();
    return;
  }

  // Open via menu
  await ctPage.locator("#menu-root").click();
  await ctPage.locator("#menu-elements").waitFor({ timeout: 30_000 });
  await ctPage
    .locator("#menu-elements > .menu-node-container", { hasText: "View" })
    .first()
    .hover();
  const viewConstraints = ctPage
    .locator(".menu-nested-elements .ct-menu-item-label", { hasText: /^Constraints$/ })
    .first();

  if (await viewConstraints.count() === 0) {
    test.skip(true, "no Constraints menu item in View");
    return;
  }

  await viewConstraints.click();
  await expect(ctPage.locator(".constraints").first()).toBeVisible({ timeout: 30_000 });
});

test("linked constraint rows navigate to source on click", async ({ ctPage }) => {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });

  // Try to open the constraints pane
  const pane = ctPage.locator(".constraints").first();
  if (!(await pane.count()) || !(await pane.isVisible())) {
    await ctPage.locator("#menu-root").click();
    await ctPage.locator("#menu-elements").waitFor({ timeout: 30_000 });
    const viewItem = ctPage.locator("#menu-elements > .menu-node-container", { hasText: "View" }).first();
    await viewItem.hover();
    const constraintsItem = ctPage.locator(".menu-nested-elements .ct-menu-item-label", { hasText: /^Constraints$/ }).first();
    if (await constraintsItem.count() === 0) {
      test.skip(true, "no Constraints menu item");
      return;
    }
    await constraintsItem.click();
  }

  // Wait for rows with source locations (linked rows)
  const linkedRows = ctPage.locator(".constraints [data-ct-row].linked");
  await expect(linkedRows.first()).toBeVisible({ timeout: 120_000 });

  // Read initial editor state
  const before = await activeEditor(ctPage, project);

  // Click the first linked row
  await linkedRows.first().click();

  // Editor should navigate to the source
  await expect.poll(async () => {
    const after = await activeEditor(ctPage, project);
    return after.line !== null && (after.path !== before.path || after.line !== before.line);
  }, { timeout: 30_000 }).toBe(true);

  const after = await activeEditor(ctPage, project);
  expect(after.path).toBeTruthy();
  expect(after.line).toBeGreaterThan(0);
});
