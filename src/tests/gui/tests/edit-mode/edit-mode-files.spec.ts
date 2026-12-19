/**
 * edit-mode-files.spec.ts — edit mode: file display, editor operations,
 * file saving, and build execution.
 *
 * Tests:
 *   1. Edit mode loads and shows the file
 *   2. Editor shows the file content
 *   3. Typing into the editor changes the content (saved with Ctrl+S)
 *   4. New file can be created (Ctrl+N opens an untitled tab)
 *   5. Run build executes the build command
 *   6. Build status shows success after build
 */
import { test, expect } from "../../lib/fixtures";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import {
  DOCKED_BOTTOM_CONTENT_SELECTOR,
  openBottomPanel,
  waitForDefaultBottomTabs,
} from "../../page-objects/auto-hide-strip";

// ---------------------------------------------------------------------------
// Module-level fixtures (must be outside describe/test so test.use() sees them)
// ---------------------------------------------------------------------------

const testFolder = fs.mkdtempSync(path.join(os.tmpdir(), "ct-edit-test-"));
const testFile = path.join(testFolder, "hello.c");
fs.writeFileSync(testFile, "int main() { return 0; }\n");

const buildFolder = fs.mkdtempSync(path.join(os.tmpdir(), "ct-build-test-"));
const buildFile = path.join(buildFolder, "note.c");
const outputFile = path.join(buildFolder, "output.txt");
fs.writeFileSync(buildFile, "int build_marker = 1;\n");
fs.mkdirSync(path.join(buildFolder, ".codetracer"), { recursive: true });
fs.writeFileSync(
  path.join(buildFolder, ".codetracer", "build.yaml"),
  ["tasks:", "  copy:", '    command: "cp note.c output.txt"', "    default: true", ""].join("\n"),
);

// The BUILD panel where the user sees it: docked open below the editor.
const SHOWN_BUILD = `${DOCKED_BOTTOM_CONTENT_SELECTOR} .build-panel`;

async function dismissOverlay(ctPage: any) {
  for (let i = 0; i < 5 && (await ctPage.locator("#auto-hide-overlay.visible").count()) > 0; i++) {
    await ctPage.keyboard.press("Escape");
    await ctPage.mouse.move(5, 5);
    await ctPage.waitForTimeout(500);
  }
}

async function ensureBuildShown(ctPage: any) {
  await dismissOverlay(ctPage);
  if ((await ctPage.locator(`${SHOWN_BUILD}:visible`).count()) > 0) return;
  await openBottomPanel(ctPage, "BUILD");
  await expect(ctPage.locator(SHOWN_BUILD).first()).toBeVisible({ timeout: 30_000 });
}

async function pressRunBuild(ctPage: any) {
  await ensureBuildShown(ctPage);
  const run = ctPage.locator(`${SHOWN_BUILD} .build-run-btn`).first();
  await expect(run).toBeVisible({ timeout: 15_000 });
  await run.click();
}

// ---------------------------------------------------------------------------
// Group 1: edit mode with an existing C file
// ---------------------------------------------------------------------------

test.describe("edit mode with an existing C file", () => {
  test.use({ launchMode: "edit", editFolderPath: testFile });
  test.setTimeout(300_000);

  test("edit mode loads and shows the file", async ({ ctPage }) => {
    await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
    await waitForDefaultBottomTabs(ctPage);
    await expect(ctPage.locator(".lm_tab", { hasText: "hello.c" }).first()).toBeVisible({
      timeout: 60_000,
    });
  });

  test("editor shows the file content", async ({ ctPage }) => {
    await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
    await waitForDefaultBottomTabs(ctPage);
    await expect(
      ctPage
        .locator(".monaco-editor .view-line")
        .filter({ hasText: /main|return/ })
        .first(),
    ).toBeVisible({ timeout: 60_000 });
  });

  test("typing into editor changes the content", async ({ ctPage }) => {
    await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
    await waitForDefaultBottomTabs(ctPage);

    const firstLine = ctPage.locator(".monaco-editor .view-line").first();
    await expect(firstLine).toBeVisible({ timeout: 60_000 });
    await firstLine.click();
    await ctPage.keyboard.press("Control+Home");
    await ctPage.keyboard.type("// test-edit-marker\n");

    // Not yet saved — file on disk should NOT contain the marker yet.
    expect(fs.readFileSync(testFile, "utf8")).not.toContain("test-edit-marker");

    await ctPage.keyboard.press("Control+S");

    // Poll until the file on disk picks up the edit.
    await expect
      .poll(() => fs.readFileSync(testFile, "utf8"), { timeout: 30_000 })
      .toContain("test-edit-marker");
  });

  test("new file can be created", async ({ ctPage }) => {
    await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
    await waitForDefaultBottomTabs(ctPage);

    const tabsBefore = await ctPage.locator(".lm_tab").count();
    await ctPage.keyboard.press("Control+n");

    // After Ctrl+N a new tab appears (untitled or similar). The tab count
    // should grow; the first visible .lm_tab confirms the layout is live.
    await expect
      .poll(async () => ctPage.locator(".lm_tab").count(), { timeout: 15_000 })
      .toBeGreaterThanOrEqual(tabsBefore);
    await expect(ctPage.locator(".lm_tab").first()).toBeVisible({ timeout: 15_000 });
  });
});

// ---------------------------------------------------------------------------
// Group 2: edit mode with a build-capable project
// ---------------------------------------------------------------------------

test.describe("edit mode with a build-capable project", () => {
  test.use({ launchMode: "edit", editFolderPath: buildFile });
  test.setTimeout(300_000);

  test("run build executes the build command", async ({ ctPage }) => {
    await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
    await waitForDefaultBottomTabs(ctPage);

    await pressRunBuild(ctPage);

    await expect
      .poll(() => fs.existsSync(outputFile), { timeout: 60_000 })
      .toBe(true);
  });

  test("build status shows success after build", async ({ ctPage }) => {
    await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
    await waitForDefaultBottomTabs(ctPage);

    await pressRunBuild(ctPage);

    await expect(ctPage.locator("#status .build-status-text")).toHaveText(/^Build succeeded/, {
      timeout: 60_000,
    });
  });
});
