/**
 * about-dialog.spec.ts — Help > About CodeTracer on the desktop
 * (codetracer-pm GUI/About-Dialog.md).
 *
 * The real Electron front-end on the terminal lanes' own `calc` recording:
 * the menu's Help folder ends with About CodeTracer; choosing it opens the
 * About dialog over the window with the Version and Build fields (the build
 * line names the Desktop front end) and the Licenses section — one entry per
 * shipped third-party component — and its Close button closes it.
 *
 * No mocks: a real `.ct` recording, the real `ct`, a real `replay-server`,
 * the real Electron app and the notices its bundle carries.
 */

import * as fs from "fs";
import * as path from "path";

import { expect } from "@playwright/test";
import { test } from "../../lib/fixtures";

const repoRoot = path.resolve(__dirname, "..", "..", "..", "..", "..");

function recording(): string {
  const cache = path.join(repoRoot, "test-logs", "tui-fixtures");
  const hits = fs.existsSync(cache)
    ? fs.readdirSync(cache).filter((e) => e.startsWith("calc-")).sort()
    : [];
  if (hits.length === 0) {
    throw new Error(
      "about-dialog: the 'calc' recording is not in test-logs/tui-fixtures/; run 'just test-tui' once to record it.",
    );
  }
  return path.join(cache, hits[hits.length - 1]);
}

interface ShippedEntry {
  name: string;
  version: string;
  license: string;
}

function shippedEntries(): ShippedEntry[] {
  const file = path.join(repoRoot, "resources", "third-party-notices.json");
  return JSON.parse(fs.readFileSync(file, "utf8")).entries;
}

function shippedNoticeCount(): number {
  return shippedEntries().length;
}

/** The first shipped component's notice, as the dialog heads it (`about_vm.disclosureHeading`). */
function firstShippedNotice(): { key: string; heading: string } {
  const first = shippedEntries()[0];
  return { key: `${first.name}@${first.version}`, heading: `${first.name} ${first.version} — ${first.license}` };
}

test.use({ sourcePath: recording(), launchMode: "trace-folder" });
test.setTimeout(300_000);

test("Help > About CodeTracer shows the version, the build and the licenses", async ({ ctPage }) => {
  await ctPage.waitForFunction(() => typeof (globalThis as any).__ctMenuVM !== "undefined", undefined, {
    timeout: 120_000,
  });
  await ctPage.locator("#menu-root").click();
  await ctPage.locator("#menu-elements").waitFor({ timeout: 30_000 });
  await ctPage.locator("#menu-elements > .menu-node-container", { hasText: "Help" }).first().hover();
  const nested = ctPage.locator(".menu-nested-elements").first();
  await nested.waitFor({ timeout: 30_000 });
  const items = (await nested.locator(".ct-menu-item-label").allInnerTexts()).map((s) => s.trim());
  expect(items[items.length - 1]).toBe("About CodeTracer");
  await nested.locator(".ct-menu-item-label", { hasText: "About CodeTracer" }).first().click();

  const dialog = ctPage.locator("#about-codetracer-dialog");
  await dialog.waitFor({ timeout: 30_000 });
  await expect(dialog.locator(".about-title")).toHaveText("About CodeTracer");
  const version = (await dialog.locator('[data-about-field="Version"] .about-value').innerText()).trim();
  expect(version).toMatch(/^\d+\.\d+\.\d+/);
  const build = (await dialog.locator('[data-about-field="Build"] .about-value').innerText()).trim();
  expect(build).toMatch(/^Desktop · (release|debug) · [a-z0-9]+-[a-z0-9_]+$/);
  await expect(dialog.locator(".about-licenses-title")).toHaveText("Licenses");
  const count = await dialog.locator(".about-licenses").getAttribute("data-about-licenses");
  expect(Number(count)).toBe(shippedNoticeCount());
  expect(await dialog.locator("[data-about-license]").count()).toBe(shippedNoticeCount());
  // A notice is shown, not only counted: the first shipped component's, by
  // its heading (the renderer is handed the bundle's notices, about_dialog.nim).
  const first = firstShippedNotice();
  await expect(dialog.locator(`[data-about-license="${first.key}"] .about-license-heading`)).toHaveText(first.heading);

  await dialog.locator("[data-about-close]").click();
  await expect(ctPage.locator("#about-codetracer-dialog")).toHaveCount(0);
});
