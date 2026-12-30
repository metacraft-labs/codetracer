/** Only electron-launch-arguments.spec.ts runs this probe; the ordinary suite does not collect it. */
import * as path from "node:path";
import { defineConfig } from "@playwright/test";
import base from "../../../playwright.config";

const out = process.env.CT_ELECTRON_LAUNCH_PROBE_OUT;
if (!out) throw new Error("CT_ELECTRON_LAUNCH_PROBE_OUT is required");

export default defineConfig(base, {
  testDir: __dirname,
  testMatch: /electron-launch\.probe\.ts$/,
  testIgnore: [],
  outputDir: path.join(out, "playwright-output"),
  reporter: [["line"]],
  retries: 0,
  workers: 1,
  globalTimeout: 0,
});
