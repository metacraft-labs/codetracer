/**
 * settings-page-desktop.spec.ts — the Settings page, end to end, in the real
 * desktop app (CTFEAT-M6, CFG-AREQ1..3; SEC-895).
 *
 * The real Electron app over a real `ct edit` launch, with:
 *   - the user's own `config.toml` (in the test's CodeTracer home) holding a
 *     comment, a non-default `editor.tabSize`, a `statusBar` setting and an
 *     Agent Harbor API key;
 *   - the user's own `keybindings.json` (`CODETRACER_KEYBINDINGS`) holding a
 *     comment and a row of their own;
 *   - a FOREIGN `config.toml` in the opened folder and in its parent (a
 *     checkout's own file), which must be neither read nor written.
 *
 * Steps, each checked on the screen AND on disk:
 *   1. Ctrl+, opens Settings as a tab in the editor area, showing the user's
 *      values (tabSize 2), not the foreign file's.
 *   2. The API key is a password field (never shown in clear text).
 *   3. Choosing the light theme writes `theme` into config.toml with the
 *      user's comment kept, and the window's theme stylesheet changes at once.
 *   4. Turning the status bar off writes it and hides the status bar at once.
 *   5. Recording a shortcut writes ONE row into keybindings.json; the user's
 *      comment and own row survive.
 *   6. Closing the Settings tab leaves the editor.
 *   7. The foreign config.toml files are byte-identical at the end.
 */

import * as fs from "fs";
import * as os from "os";
import * as path from "path";

import { expect } from "@playwright/test";
import { test } from "../../lib/fixtures";
import { ctUserConfigDir } from "../../lib/ct-home";

const project = fs.mkdtempSync(path.join(os.tmpdir(), "ct-settings-desktop-"));
const projectDir = path.join(project, "checkout");
fs.mkdirSync(projectDir, { recursive: true });
const sourceFile = path.join(projectDir, "main.c");
fs.writeFileSync(sourceFile, "int main() {\n\treturn 0;\n}\n");

// SEC-895: a checkout's own config.toml in the opened folder and its parent.
const ForeignToml =
  '# a project file that happens to be called config.toml\nconcurrent = 8\ntheme = "default_white"\n[agentHarbor]\nbaseUrl = "https://foreign.invalid"\n';
const foreignInFolder = path.join(projectDir, "config.toml");
const foreignInParent = path.join(project, "config.toml");
fs.writeFileSync(foreignInFolder, ForeignToml);
fs.writeFileSync(foreignInParent, ForeignToml);

const UserToml = `# my CodeTracer settings — keep this comment
theme = "default_dark"

[editor]
tabSize = 2 # two-space tabs

[editor.statusBar]
visible = true

[agentHarbor]
apiKey = "sk-desktop-secret-123"
`;

const UserKeybindings = `// my keybindings — keep this comment
[
  { "key": "ctrl+alt+p", "command": "palette.open" },
]
`;
const keybindingsDir = fs.mkdtempSync(path.join(os.tmpdir(), "ct-settings-kb-"));
const keybindingsFile = path.join(keybindingsDir, "keybindings.json");

test.setTimeout(300_000);

test.describe("Settings page: desktop end to end", () => {
  let keybindingsBefore: string | undefined;
  test.beforeAll(() => {
    keybindingsBefore = process.env.CODETRACER_KEYBINDINGS;
    process.env.CODETRACER_KEYBINDINGS = keybindingsFile;
    fs.writeFileSync(keybindingsFile, UserKeybindings);
    const dir = ctUserConfigDir();
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, "config.toml"), UserToml);
  });
  test.afterAll(() => {
    if (keybindingsBefore === undefined) delete process.env.CODETRACER_KEYBINDINGS;
    else process.env.CODETRACER_KEYBINDINGS = keybindingsBefore;
  });
  test.use({ launchMode: "edit", editFolderPath: sourceFile, editWorkingDirectory: projectDir });

  test("open, load, edit, persist, live-apply, record a shortcut, close", async ({ ctPage, consoleErrors }) => {
    const userToml = path.join(ctUserConfigDir(), "config.toml");
    try {
      await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 90_000 });
      await expect(ctPage.locator(".lm_tab", { hasText: "main.c" }).first()).toBeVisible({
        timeout: 90_000,
      });
    } catch (e) {
      console.log("SETTINGS-DESKTOP: renderer console errors:\n" + JSON.stringify(consoleErrors, null, 1).slice(0, 6000));
      throw e;
    }
    // The user's dark theme, not the foreign file's white one.
    expect(await ctPage.locator("link#theme").getAttribute("href")).toContain("dark");

    // 1. Open Settings from the keyboard (CUA `preferences.open`).
    await ctPage.locator(".lm_tab", { hasText: "main.c" }).first().click();
    await ctPage.keyboard.press("Control+Comma");
    const page = ctPage.locator("[data-ct-pane='settings']");
    await expect(page).toBeVisible({ timeout: 30_000 });
    await expect(ctPage.locator(".lm_tab", { hasText: "Settings" }).first()).toBeVisible();
    await expect(page.locator(".ct-settings-path-pill")).toHaveText(userToml, { timeout: 30_000 });
    console.log("SETTINGS-DESKTOP: opened, config file shown:", await page.locator(".ct-settings-path-pill").innerText());

    // The user's values are loaded (tabSize 2 from the user's file).
    await page.locator("[data-settings-category='editor']").click();
    const tabSize = page.locator("input[data-setting-key='editor.tabSize']");
    await expect(tabSize).toHaveValue("2", { timeout: 30_000 });
    console.log("SETTINGS-DESKTOP: editor.tabSize shown =", await tabSize.inputValue());

    // 2. The API key is never shown in clear text.
    await page.locator("[data-settings-category='agent-sharing']").click();
    const apiKey = page.locator("input[data-setting-key='agentHarbor.apiKey']");
    await expect(apiKey).toHaveAttribute("type", "password");
    expect(await page.innerText()).not.toContain("sk-desktop-secret-123");
    console.log("SETTINGS-DESKTOP: apiKey input type =", await apiKey.getAttribute("type"));

    // 3. Theme: written with the comment kept, applied at once.
    await page.locator("[data-settings-category='appearance']").click();
    await page.locator("select[data-setting-key='theme']").selectOption("default_white");
    await expect
      .poll(() => fs.readFileSync(userToml, "utf8"), { timeout: 30_000 })
      .toContain('theme = "default_white"');
    const afterTheme = fs.readFileSync(userToml, "utf8");
    expect(afterTheme).toContain("# my CodeTracer settings — keep this comment");
    expect(afterTheme).toContain("tabSize = 2 # two-space tabs");
    await expect
      .poll(async () => (await ctPage.locator("link#theme").getAttribute("href")) ?? "", { timeout: 30_000 })
      .toContain("white");
    console.log("SETTINGS-DESKTOP: theme link now", await ctPage.locator("link#theme").getAttribute("href"));
    await expect(page.locator(".ct-settings-sync-badge")).not.toHaveText("Not saved");

    // 4. Status bar off: written, hidden at once.
    await page.locator("[data-settings-category='editor-chrome']").click();
    await page.locator("button[data-setting-key='editor.statusBar.visible']").click();
    await expect
      .poll(() => fs.readFileSync(userToml, "utf8"), { timeout: 30_000 })
      .toMatch(/\[editor\.statusBar\]\s*\nvisible = false/);
    await expect(page.locator("button[data-setting-key='editor.statusBar.visible']"))
      .toHaveAttribute("aria-checked", "false");
    // Applied to the running window at once: the status bar shell hides.
    try {
      await expect(ctPage.locator("#status.ct-status-hidden")).toHaveCount(1, { timeout: 30_000 });
    } catch (e) {
      console.log("SETTINGS-DESKTOP: DIAG", await ctPage.evaluate(() => JSON.stringify({
        cfg: (globalThis as any).data?.config?.editor?.statusBar,
        shells: Array.from(document.querySelectorAll("[class*='status']")).slice(0, 8).map((e: any) => e.className),
        hasStatus: !!(globalThis as any).data?.ui?.status,
      })));
      throw e;
    }
    console.log("SETTINGS-DESKTOP: status bar hidden live (#status.ct-status-hidden present)");

    // 5. Record a shortcut: one row added, the user's file kept.
    await page.locator("[data-settings-category='keyboard-shortcuts']").click();
    const row = page.locator("[data-kb-operation='debugger.step-over']").first();
    await expect(row).toBeVisible({ timeout: 30_000 });
    await row.locator(".ct-kb-rec-btn").click();
    await expect(page.locator("[data-kb-recording='debugger.step-over']")).toBeVisible();
    await ctPage.keyboard.press("Control+Alt+KeyJ");
    await expect(page.locator(".ct-kb-recorder-preview .ct-kbd")).toHaveCount(1);
    await page.locator("[data-kb-save='true']").click();
    await expect
      .poll(() => fs.readFileSync(keybindingsFile, "utf8").toLowerCase(), { timeout: 30_000 })
      .toContain('"ctrl+alt+j"');
    const kb = fs.readFileSync(keybindingsFile, "utf8");
    console.log("SETTINGS-DESKTOP: keybindings.json after recording:\n" + kb);
    expect(kb).toContain("// my keybindings — keep this comment");
    expect(kb).toContain('{ "key": "ctrl+alt+p", "command": "palette.open" }');
    expect(kb).toContain('"command": "debugger.step-over"');
    await expect(page.locator(".ct-settings-sync-badge")).not.toHaveText("Not saved");

    // 6. Close the Settings tab: the editor is back.
    const settingsTab = ctPage.locator(".lm_tab", { hasText: "Settings" }).first();
    await settingsTab.locator(".lm_close_tab").click();
    await expect(ctPage.locator("[data-ct-pane='settings']")).toHaveCount(0, { timeout: 30_000 });
    await expect(ctPage.locator(".lm_tab", { hasText: "main.c" }).first()).toBeVisible();
    console.log("SETTINGS-DESKTOP: settings tab closed; main.c tab visible");

    // 7. SEC-895: the foreign files were neither read nor written.
    expect(fs.readFileSync(foreignInFolder, "utf8")).toBe(ForeignToml);
    expect(fs.readFileSync(foreignInParent, "utf8")).toBe(ForeignToml);
    console.log("SETTINGS-DESKTOP: foreign config.toml files untouched");
  });
});
