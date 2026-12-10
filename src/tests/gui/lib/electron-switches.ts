/**
 * The Chromium switches a GUI test's Electron launch gets.
 *
 * `fixtures.ts` puts them in `CODETRACER_ELECTRON_ARGS`, which `ct` splits on
 * whitespace and passes to Electron ahead of the app it starts
 * (`src/ct/launch/electron.nim`). They live here, apart from the fixtures,
 * so a harness spec can check them against a real Electron without importing
 * the fixtures (`tests/harness/electron-switches.spec.ts`).
 */

/**
 * The harness's own switches, for every Electron launch through `ct`.
 *
 * The GPU switches keep the GPU process from crashing fatally during
 * long-running tests (e.g. Python traces that take ~40 s to load): on some
 * systems (nVidia + Wayland) it crashes, and after a few retries Electron
 * terminates with "GPU process isn't usable. Goodbye." `--in-process-gpu`
 * runs the GPU code in the main process, avoiding the separate GPU process's
 * crash and restart cycle entirely.
 */
export const HARNESS_ELECTRON_SWITCHES: readonly string[] = [
  "--no-sandbox",
  "--no-zygote",
  "--disable-gpu",
  "--disable-gpu-compositing",
  "--disable-dev-shm-usage",
  "--in-process-gpu",
  // Force the X11 backend so Electron does not attempt Wayland first.
  "--ozone-platform-hint=x11",
];

/**
 * A test's own switches (the fixtures' `electronArgs` option), checked.
 *
 * Throws for an entry that would not reach Electron as the one switch it
 * names: `ct` splits `CODETRACER_ELECTRON_ARGS` on whitespace, so an entry
 * with whitespace in it would arrive as several arguments, and one without
 * the leading `--` is not a Chromium switch at all (Electron would take it
 * for the app to load).
 */
export function checkedElectronArgs(args: readonly string[]): string[] {
  for (const arg of args) {
    if (!/^--\S+$/.test(arg)) {
      throw new Error(
        `electronArgs: ${JSON.stringify(arg)} is not one whitespace-free ` +
          "'--switch' or '--switch=value' (ct splits CODETRACER_ELECTRON_ARGS on whitespace)",
      );
    }
  }
  return [...args];
}

/**
 * The `CODETRACER_ELECTRON_ARGS` of a launch through `ct`: the harness's
 * switches, then the test's own, which therefore win where the two name the
 * same switch (Chromium keeps the last value of a repeated switch).
 */
export function ctElectronArgsValue(testArgs: readonly string[]): string {
  return [...HARNESS_ELECTRON_SWITCHES, ...checkedElectronArgs(testArgs)].join(
    " ",
  );
}

/**
 * The switches `ct` hands Electron for a `CODETRACER_ELECTRON_ARGS` value:
 * Nim's `splitWhitespace`, as `src/ct/launch/electron.nim` applies it.
 */
export function ctElectronSwitches(value: string): string[] {
  return value.split(/\s+/).filter((s) => s.length > 0);
}

/**
 * Electron's command line when the harness starts `electron.exe` itself
 * (Windows, where `ct` would start Electron as a child Playwright cannot
 * attach to) and so nothing reads `CODETRACER_ELECTRON_ARGS`: the test's own
 * switches, then the app directory, then the app's arguments.
 */
export function directElectronArgv(
  testArgs: readonly string[],
  appDir: string,
  appArgs: readonly string[] = [],
): string[] {
  return [...checkedElectronArgs(testArgs), appDir, ...appArgs];
}
