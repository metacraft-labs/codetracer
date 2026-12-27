/** The arguments `ct` receives when a GUI test starts the desktop app
 * (lib/electron-launch.ts).
 *
 * Playwright adds options of its own to every Electron launch, and which ones
 * changes between its versions. `ct` refuses an option it does not know and
 * exits, and then every Electron test fails without a window. This test names
 * the exact list, so a Playwright update that changes it fails here, with the
 * difference in the message.
 *
 * The started program is a stand-in, on purpose: a shell script that writes
 * down its arguments and exits. The real `ct` would replace itself with
 * Electron and leave no record of what it was given. Playwright, the helper
 * and the started process are real. That `ct` accepts these arguments is
 * covered by every spec that opens the app.
 *
 * The launch happens in a Playwright run of its own (electron-launch-probe/):
 * when the started program exits early, Playwright also rejects promises that
 * nobody awaits, and its worker counts those as a failure of the test. So the
 * probe always fails, and only the recorded arguments are judged.
 */
import { test, expect } from "@playwright/test";
import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

import { assertPinnedPlaywright } from "../../lib/electron-launch";

const guiRoot = path.resolve(__dirname, "../..");

test.describe("Electron launch arguments", () => {
  test("ct receives Playwright's two debugging options and the test's own arguments", () => {
    test.skip(
      process.platform === "win32",
      "on Windows the suite starts Electron itself, not ct",
    );
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ct-launch-args-"));
    try {
      fs.writeFileSync(
        path.join(dir, "ct"),
        '#!/bin/sh\nprintf \'%s\\n\' "$@" > "$RECORDED_ARGUMENTS"\nexit 1\n',
        { mode: 0o700 },
      );
      // An independent run, without this worker's Playwright identity.
      const env = { ...process.env };
      for (const key of Object.keys(env)) {
        if (key.startsWith("PW_") || key.startsWith("TEST_")) delete env[key];
      }
      delete env.CODETRACER_VISUAL_REPLAY_GATE_JSON;
      env.CT_ELECTRON_LAUNCH_PROBE_OUT = dir;
      env.FORCE_COLOR = "0";
      const child = spawnSync(process.execPath, [
        require.resolve("@playwright/test/cli"), "test", "--config",
        path.join(__dirname, "electron-launch-probe", "probe.config.ts"),
      ], { cwd: guiRoot, env, encoding: "utf8" });
      const output = `${child.stdout}\n${child.stderr}`;
      expect(child.error, output).toBeUndefined();

      const recorded = path.join(dir, "arguments");
      expect(fs.existsSync(recorded), `the stand-in was not started:\n${output}`).toBe(true);
      expect(fs.readFileSync(recorded, "utf8").trimEnd().split("\n")).toEqual([
        "--inspect=0",
        "--remote-debugging-port=0",
        "edit",
        "a folder",
      ]);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test("the installed Playwright is the pinned one, and another one is refused", () => {
    expect(() => assertPinnedPlaywright()).not.toThrow();
    expect(() => assertPinnedPlaywright("1.56.1", "1.61.1")).toThrow(
      "Playwright 1.56.1 is installed, but src/tests/gui/package.json pins 1.61.1",
    );
  });

  test("only the helper takes Playwright's Electron launcher", () => {
    const helper = path.join("lib", "electron-launch.ts");
    const sources = ["lib", "page-objects", "tests"].flatMap((dir) =>
      fs.readdirSync(path.join(guiRoot, dir), { recursive: true, encoding: "utf8" })
        .filter((file) => file.endsWith(".ts"))
        .map((file) => path.join(dir, file)));
    // The helper itself must be among the files read, or this finds nothing.
    expect(sources).toContain(helper);
    // Whatever name a file gives the launcher, it has to import it first.
    const direct = sources.filter((file) =>
      /\bimport\s*\{[^}]*\b_electron\b[^}]*\}/.test(
        fs.readFileSync(path.join(guiRoot, file), "utf8")));
    expect(direct).toEqual([helper]);
  });
});
