/**
 * A test's `electronArgs` reach Electron through `ct` as the switches they
 * name, after the harness's own, and a `--force-device-scale-factor` among
 * them is the window's `devicePixelRatio`, exactly.
 *
 * The PLAT-51 desktop capture measures the Event Log's ends at the
 * fractional device-pixel ratios 67/64 and 1.25 in launches given that
 * switch (`tests/visual/plat51-desktop-capture.spec.ts`). It used to change
 * the ratio of a running desktop over CDP (`Emulation.setDeviceMetricsOverride`)
 * and wait for `devicePixelRatio` to follow, and on the desktop that wait
 * stopped being met. Those cases need a built desktop and recorded traces;
 * this spec holds what they now stand on, in seconds: the value the fixtures
 * put in `CODETRACER_ELECTRON_ARGS` (`lib/electron-switches.ts`), split as
 * `ct` splits it, starts the Electron `ct` starts (the first `electron` on
 * `PATH`: `src/common/paths.nim`, `electronExe`) with a window whose device
 * scale is the requested one. Positive control: a scale of 1 through the
 * same switch, so neither fractional case passes just because the host's own
 * scale happened to be that fraction.
 *
 * Real Electron, no mocks. The window is CodeTracer's kind on Linux
 * (frameless, transparent, Node integration: `src/frontend/index/window.nim`)
 * showing a blank document, because the display's scale, not the app, is
 * what is checked.
 */
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

import { _electron } from "playwright";
import { expect, test } from "@playwright/test";

import {
  HARNESS_ELECTRON_SWITCHES,
  checkedElectronArgs,
  ctElectronArgsValue,
  ctElectronSwitches,
} from "../../lib/electron-switches";

/** The Electron `ct` starts: the first `electron` on `PATH`. */
function electronOnPath(): string {
  for (const dir of (process.env.PATH ?? "").split(path.delimiter)) {
    if (dir.length === 0) continue;
    const candidate = path.join(dir, "electron");
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      return candidate;
    } catch {
      // not in this directory
    }
  }
  throw new Error(
    "no `electron` on PATH, so this host's `ct` could not start the desktop either; " +
      "run inside the dev shell (`repro exec . -- ...`), which provides it",
  );
}

/** A main script that opens one window of CodeTracer's kind on a blank document. */
const MAIN_JS = `
const { app, BrowserWindow } = require("electron");
app.whenReady().then(() => {
  const win = new BrowserWindow({
    width: 1280, height: 800, frame: false, transparent: true,
    webPreferences: { nodeIntegration: true, contextIsolation: false, spellcheck: false },
  });
  win.loadURL("data:text/html,<!doctype html><title>scale</title>");
});
app.on("window-all-closed", () => app.quit());
`;

test.describe("electronArgs reach Electron through ct", () => {
  test("the CODETRACER_ELECTRON_ARGS value is the harness's switches, then the test's, one argument each", () => {
    const value = ctElectronArgsValue(["--force-device-scale-factor=1.046875"]);
    expect(ctElectronSwitches(value)).toEqual([
      ...HARNESS_ELECTRON_SWITCHES,
      "--force-device-scale-factor=1.046875",
    ]);
    expect(ctElectronSwitches(ctElectronArgsValue([]))).toEqual([
      ...HARNESS_ELECTRON_SWITCHES,
    ]);
  });

  test("an entry ct would split, or one that is not a switch, is refused", () => {
    expect(() =>
      checkedElectronArgs(["--force-device-scale-factor= 1.25"]),
    ).toThrow(/not one whitespace-free/);
    expect(() => checkedElectronArgs(["--lang=en", "1.25"])).toThrow(
      /"1\.25" is not one whitespace-free/,
    );
    expect(() => checkedElectronArgs(["-v"])).toThrow(
      /not one whitespace-free/,
    );
    expect(checkedElectronArgs(["--force-device-scale-factor=1.25"])).toEqual([
      "--force-device-scale-factor=1.25",
    ]);
  });

  for (const [label, scale] of [
    ["1 (control)", 1],
    ["67/64", 67 / 64],
    ["1.25", 1.25],
  ] as const) {
    test(`--force-device-scale-factor=${scale} makes the window's devicePixelRatio ${label}`, async () => {
      test.skip(
        process.platform === "win32",
        "on Windows the harness starts electron.exe itself, with the switches on its command line (directElectronArgv); this spec holds the ct path",
      );
      test.setTimeout(60_000);
      const appDir = fs.mkdtempSync(
        path.join(os.tmpdir(), "ct-electron-switches-"),
      );
      try {
        fs.writeFileSync(path.join(appDir, "main.js"), MAIN_JS);
        const env: Record<string, string> = {};
        for (const [k, v] of Object.entries(process.env)) {
          if (v !== undefined) env[k] = v;
        }
        // As `makeCleanEnv` does: no Wayland attempt under an X display.
        delete env.WAYLAND_DISPLAY;
        delete env.XDG_SESSION_TYPE;
        delete env.ELECTRON_RUN_AS_NODE;
        const switches = ctElectronSwitches(
          ctElectronArgsValue([`--force-device-scale-factor=${scale}`]),
        );
        const app = await _electron.launch({
          executablePath: electronOnPath(),
          args: [...switches, path.join(appDir, "main.js")],
          env,
        });
        try {
          const page = await app.firstWindow();
          await page.waitForLoadState("domcontentloaded");
          const seen = await page.evaluate(
            (s: number) => ({
              ratio: devicePixelRatio,
              resolution: matchMedia(`(resolution: ${s}dppx)`).matches,
            }),
            scale,
          );
          expect(
            seen,
            `Electron ${await app.evaluate(() => process.versions.electron)}`,
          ).toEqual({
            ratio: scale,
            resolution: true,
          });
        } finally {
          await app.close();
        }
      } finally {
        fs.rmSync(appDir, { recursive: true, force: true });
      }
    });
  }
});
