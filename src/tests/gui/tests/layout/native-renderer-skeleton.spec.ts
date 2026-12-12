/**
 * The desktop's native layout renderer (`layoutRenderer: native`), its first
 * slice: the layout drawn from the shared docking core, beside GoldenLayout,
 * in Electron and in a browser served by `ct host`.
 *
 * Per deployment, two launches on the same recording, one per renderer
 * (`CODETRACER_LAYOUT_RENDERER` through the fixture's `launchEnv`, which
 * reaches the Electron app and `ct host` alike). The GoldenLayout launch is the
 * reference, measured in the same run; nothing is compared with a stored
 * number. At the window's first size and after a resize, the native launch
 * must draw:
 *
 *   1. GoldenLayout's DOM: the same elements with the same `lm_*` classes in
 *      the same nesting and the same visibility, from `lm_goldenlayout` down
 *      to each pane's `lm_content` (the pane's own DOM is the pane's, and is
 *      the same code on both paths);
 *   2. GoldenLayout's geometry: every stack and every splitter in the same
 *      place at the same size, to the pixel, and every stack with the same tab
 *      titles in the same order — the editor's stack with its file included;
 *   3. the panes: each stack's shown pane has content in its `lm_content`, as
 *      under GoldenLayout (the same mount runs on both paths);
 *   4. the window's size followed: after the resize, 1 and 2 hold again.
 *
 * No mocks: the real `ct`, Electron or `ct host` with Chromium, the real
 * GoldenLayout and a real recording.
 */

import { expect } from "@playwright/test";
import { test } from "../../lib/fixtures";
import {
  expectNative, expectSame, resize, settled, snapshot, type Snapshot,
} from "../../lib/layout-renderer-parity";

for (const deploymentMode of ["electron", "web"] as const) {
  const reference: { first?: Snapshot; resized?: Snapshot } = {};

  test.describe(deploymentMode, () => {
    // In order, per deployment: the native test compares against the reference
    // the GoldenLayout test of the same deployment recorded in this run. The
    // two deployments are independent of each other.
    test.describe.configure({ mode: "serial" });

    test.describe(`${deploymentMode}: GoldenLayout (the reference)`, () => {
      test.use({
        deploymentMode,
        sourcePath: "py_console_logs/main.py",
        launchMode: "trace",
        launchEnv: { CODETRACER_LAYOUT_RENDERER: "goldenlayout" },
      });
      test("records what GoldenLayout draws", async ({ ctPage, electronApp }) => {
        await settled(ctPage);
        reference.first = await snapshot(ctPage);
        expect(reference.first.stacks.length).toBeGreaterThan(2);
        expect(reference.first.dom[0]).toContain("lm_goldenlayout");
        await resize(ctPage, electronApp);
        await settled(ctPage);
        reference.resized = await snapshot(ctPage);
      });
    });

    test.describe(`${deploymentMode}: the native renderer`, () => {
      test.use({
        deploymentMode,
        sourcePath: "py_console_logs/main.py",
        launchMode: "trace",
        launchEnv: { CODETRACER_LAYOUT_RENDERER: "native" },
      });
      test("draws what GoldenLayout draws, mounts the panes and follows the window",
        async ({ ctPage, electronApp }) => {
          test.skip(!reference.first || !reference.resized,
            "the GoldenLayout reference did not run");
          await settled(ctPage);
          await expectNative(ctPage);
          expectSame(await snapshot(ctPage), reference.first!, "first size");
          await resize(ctPage, electronApp);
          await settled(ctPage);
          expectSame(await snapshot(ctPage), reference.resized!, "after the resize");
        });
    });
  });
}
