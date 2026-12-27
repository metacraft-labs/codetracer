/**
 * How the GUI suite starts the desktop app through Playwright.
 */
import * as fs from "node:fs";
import * as path from "node:path";
import { _electron, type ElectronApplication } from "playwright";

export type ElectronLaunchOptions = NonNullable<
  Parameters<typeof _electron.launch>[0]
>;

function readJson(file: string): any {
  return JSON.parse(fs.readFileSync(file, "utf8"));
}

/** The Playwright version this suite's package.json asks for. */
export function pinnedPlaywrightVersion(): string {
  return readJson(path.resolve(__dirname, "..", "package.json"))
    .devDependencies["@playwright/test"];
}

/** The version of the `playwright` package that `_electron` comes from. */
export function installedPlaywrightVersion(): string {
  return readJson(require.resolve("playwright/package.json")).version;
}

/**
 * Refuses a Playwright other than the pinned one. What Playwright passes to
 * the started program differs between versions, so a result from another
 * version, for example out of an old `node_modules`, may not hold for the
 * pinned one. Checked at every Electron launch; browser mode is not covered.
 */
export function assertPinnedPlaywright(
  installed: string = installedPlaywrightVersion(),
  pinned: string = pinnedPlaywrightVersion(),
): void {
  if (installed === pinned) return;
  throw new Error(
    `Playwright ${installed} is installed, but src/tests/gui/package.json pins ` +
      `${pinned}. Install the pinned one: ` +
      "bash ci/lib/npm-install.sh src/tests/gui",
  );
}

/**
 * `_electron.launch` for an executable that is `ct` rather than Electron.
 *
 * On Linux, Playwright puts `--no-sandbox` in front of the program's own
 * arguments unless `chromiumSandbox` is true (1.61.1 always does; 1.56.1 did
 * so only for root). `ct` accepts the two debugging options Playwright adds,
 * but not that one: it prints "Unrecognized option 'no-sandbox'" and exits
 * before Electron starts, so no test gets a window.
 *
 * `chromiumSandbox: true` only stops Playwright from adding the option. It
 * does not turn Electron's sandbox on: `ct` hands Electron the options in
 * `CODETRACER_ELECTRON_ARGS`. The suite's defaults for it (playwright.config.ts
 * and the fixtures) contain `--no-sandbox`; a value the caller sets is kept.
 *
 * `tests/harness/electron-launch-arguments.spec.ts` checks the arguments the
 * started program receives.
 */
export async function launchElectronApp(
  options: Omit<ElectronLaunchOptions, "chromiumSandbox">,
): Promise<ElectronApplication> {
  assertPinnedPlaywright();
  return _electron.launch({ ...options, chromiumSandbox: true });
}
