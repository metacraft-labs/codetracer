import * as fs from "node:fs";
import * as path from "node:path";

/**
 * Specs that take a recording from another lane, and throw while they load
 * when it is not there. One such file is enough for Playwright to run no test
 * at all, and no `--grep` leaves it out, so the DB-only and the rr-only CI job,
 * which make none of these recordings, leave out the ones named here, and the
 * specs that need something else these jobs don't have. Beside each stands what
 * it needs or what runs it; "by hand" means that no CI job does.
 */
export const recordedElsewhere: Record<string, string[]> = {
  "the terminal lanes' recordings (just test-tui, or the spec's scripts/plat*-electron.sh)": [
    "editor/plat70c-incremental-find.spec.ts",
    "keymaps/plat64-desktop-pointer-rows.spec.ts",
    "keymaps/plat64-input-routing.spec.ts",
    "keymaps/plat64-monaco-unbound-chords.spec.ts",
    "keymaps/plat68-diff13-desktop.spec.ts",
    "keymaps/plat68b-desktop-keys.spec.ts",
    "keymaps/plat68c-shared-keybindings.spec.ts",
    "layout/plat70b-table-overflow.spec.ts",
    "layout/plat70i-fit-or-scroll.spec.ts",
    "low-level-code/plat60-low-level-code-capture.spec.ts",
    "session-chrome/about-dialog.spec.ts",
    "visual/plat40-panes-capture.spec.ts",
    "visual/plat41-parity-capture.spec.ts",
    "visual/plat46-token-parity-capture.spec.ts",
    "visual/plat47-desktop-parity-capture.spec.ts",
    "visual/plat47-monaco-lexers-capture.spec.ts",
    "visual/plat48-menu-capture.spec.ts",
    "visual/plat49-chrome-capture.spec.ts",
    "visual/plat49-panes-capture.spec.ts",
    "visual/plat50-desktop-capture.spec.ts",
    "visual/plat51-desktop-capture.spec.ts",
    "visual/plat52-terminal-capture.spec.ts",
    "visual/visual-alignment-capture.spec.ts",
  ],
  "ci/test/plat37-macos-electron-capture.sh": [
    "visual/plat37-electron-window-capture.spec.ts",
  ],
  "a graphics recording (visual-replay-regression-gate runs the first)": [
    "frame-viewer/visual-replay-real-recording.spec.ts",
    "docs/visual-recording-book-screenshots.spec.ts",
  ],
  "an Agent Harbor server (by hand: just test-e2e-agentic-worktree)": [
    "agentic-coding/agentic-worktree.spec.ts",
  ],
  "a series of runs to compare (by hand: ci/perf/layout-renderer-pairs.sh)": [
    "benchmarks/layout-renderer/layout-renderer-perf.spec.ts",
  ],
  "the flame demo and its patched engine (the scenario lane covers the launch)": [
    "hcr-live-edit/flame_launch_under_hcr.spec.ts",
  ],
};

/** The globs of those specs. Says once per run that they do not run. */
export function ignoreRecordedElsewhere(testsDir: string): string[] {
  const specs = Object.values(recordedElsewhere).flat();
  for (const spec of specs) {
    if (!fs.existsSync(path.join(testsDir, spec))) {
      throw new Error(`lib/recorded-elsewhere.ts names ${spec}, which is not in ${testsDir}`);
    }
  }
  // Every worker loads the configuration again; only the main process speaks.
  if (process.env.TEST_WORKER_INDEX === undefined) {
    for (const [needs, names] of Object.entries(recordedElsewhere)) {
      console.log(`# NOT RUN in this job, needs ${needs}:\n#   ${names.join("\n#   ")}`);
    }
  }
  return specs.map((spec) => `**/${spec}`);
}
