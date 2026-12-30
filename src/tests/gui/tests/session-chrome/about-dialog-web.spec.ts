/**
 * about-dialog-web.spec.ts — Help > About CodeTracer in a browser
 * (codetracer-pm GUI/About-Dialog.md).
 *
 * `ct host` serves the desktop's own renderer bundle to a browser tab. A tab
 * has no install directory to read the license notices from, so the bundle
 * carries them (`viewmodels/about_vm.loadNotices`, a `staticRead` of
 * `resources/third-party-notices.json`) and `ui/about_dialog` hands them to
 * the model. The dialog must show the Build line of the web front end and
 * every shipped notice, the first one by its heading.
 *
 * The desktop's half is `about-dialog.spec.ts`.
 *
 * No mocks: the real `ct host`, Chromium, a real recording and the notices the
 * bundle carries.
 */

import * as fs from "fs";
import * as path from "path";

import { expect } from "@playwright/test";
import { test } from "../../lib/fixtures";

const repoRoot = path.resolve(__dirname, "..", "..", "..", "..", "..");

interface ShippedEntry {
  name: string;
  version: string;
  license: string;
}

function shippedEntries(): ShippedEntry[] {
  const file = path.join(repoRoot, "resources", "third-party-notices.json");
  return JSON.parse(fs.readFileSync(file, "utf8")).entries;
}

test.describe("About CodeTracer in a browser", () => {
  test.use({
    deploymentMode: "web",
    sourcePath: "py_console_logs/main.py",
    launchMode: "trace",
  });
  test.setTimeout(300_000);

  test("Help > About CodeTracer shows the licenses the bundle carries", async ({ ctPage }) => {
    await ctPage.waitForFunction(() => typeof (globalThis as any).__ctMenuVM !== "undefined", undefined, {
      timeout: 120_000,
    });
    await ctPage.locator("#menu-root").click();
    await ctPage.locator("#menu-elements").waitFor({ timeout: 30_000 });
    await ctPage.locator("#menu-elements > .menu-node-container", { hasText: "Help" }).first().hover();
    const nested = ctPage.locator(".menu-nested-elements").first();
    await nested.waitFor({ timeout: 30_000 });
    await nested.locator(".ct-menu-item-label", { hasText: "About CodeTracer" }).first().click();

    const dialog = ctPage.locator("#about-codetracer-dialog");
    await dialog.waitFor({ timeout: 30_000 });
    // The web front end: a browser tab has no Electron platform to name.
    const build = (await dialog.locator('[data-about-field="Build"] .about-value').innerText()).trim();
    expect(build).toMatch(/^Web · (release|debug)$/);

    const entries = shippedEntries();
    await expect(dialog.locator(".about-licenses-problem")).toHaveCount(0);
    expect(Number(await dialog.locator(".about-licenses").getAttribute("data-about-licenses"))).toBe(entries.length);
    expect(await dialog.locator("[data-about-license]").count()).toBe(entries.length);
    const first = entries[0];
    await expect(
      dialog.locator(`[data-about-license="${first.name}@${first.version}"] .about-license-heading`),
    ).toHaveText(`${first.name} ${first.version} — ${first.license}`);

    await dialog.locator("[data-about-close]").click();
    await expect(ctPage.locator("#about-codetracer-dialog")).toHaveCount(0);
  });
});
