/**
 * Self-test for the names a capture lane gives each picture
 * (`lib/capture-identity.ts`).
 *
 * A tier-4 verdict is compared on two things that both name the Electron
 * build that drew a picture: the renderer fingerprint in the capture record,
 * and the bundle date (`provenance.uiBundleMtime`) in the answers record. They
 * used to be resolved two ways: the fingerprint from the `ct` the test
 * launched, the date from `CODETRACER_TEST_PREFIX` or `src/build-debug-repro`.
 * Under a `CODETRACER_BUILD_DIR` naming another build the two named different
 * builds, and a verdict was compared on both at once. These assertions pin
 * that both now come from the launched `ct`'s own build, that a rebuilt bundle
 * moves both, and that what a record says about a missing bundle names no
 * path of the capturing machine.
 *
 * Pure functions over scratch directories -- no Electron, no app.
 */

import { test, expect } from "@playwright/test";
import * as crypto from "crypto";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import {
  bundleProvenance,
  captureIdentity,
  electronRendererFiles,
  electronUiBundle,
  fingerprintFiles,
} from "../../lib/capture-identity";

const FIRST_BUILT = new Date("2026-11-20T21:20:42.000Z");
const REBUILT = new Date("2026-12-01T08:00:00.000Z");
const CAPTURED = new Date("2026-12-11T12:00:00.000Z");

/** One build output: `bin/ct`, `index.js` and `ui.js`, dated `built`. */
function makeBuild(dir: string, tag: string, built: Date): string {
  fs.mkdirSync(path.join(dir, "bin"), { recursive: true });
  const files: Record<string, string> = {
    "bin/ct": `ct of ${tag}\n`,
    "index.js": `// main process of ${tag}\n`,
    "ui.js": `// renderer of ${tag}\n`.repeat(tag.length),
  };
  for (const [rel, body] of Object.entries(files)) {
    const file = path.join(dir, rel);
    fs.writeFileSync(file, body);
    fs.utimesSync(file, built, built);
  }
  return path.join(dir, "bin", "ct");
}

/**
 * Two builds under one scratch root: the default `src/build-debug-repro`, and
 * the build a `CODETRACER_BUILD_DIR` names, from which the test "launched" its
 * `ct`. Removed after `body`, whatever it does.
 */
function withTwoBuilds(
  body: (b: {
    root: string;
    launchedCt: string;
    other: string;
    debug: string;
  }) => void,
): void {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "ct-capture-identity-"));
  try {
    const debug = path.join(root, "src", "build-debug-repro");
    const other = path.join(root, "build-dir");
    makeBuild(debug, "the default build", FIRST_BUILT);
    const launchedCt = makeBuild(
      other,
      "the CODETRACER_BUILD_DIR build",
      FIRST_BUILT,
    );
    // The default build is dated differently, so reading it would show.
    fs.utimesSync(path.join(debug, "ui.js"), REBUILT, REBUILT);
    body({ root, launchedCt, other, debug });
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
}

test.describe("harness: capture identity", () => {
  test("the bundle a capture dates is the ui.js its fingerprint hashes, in the launched ct's own build", () => {
    withTwoBuilds(({ launchedCt, other }) => {
      const uiBundle = electronUiBundle(launchedCt);
      expect(uiBundle).toBe(path.join(other, "ui.js"));
      expect(electronRendererFiles(launchedCt)).toEqual([
        launchedCt,
        path.join(other, "index.js"),
        uiBundle,
      ]);

      const provenance = bundleProvenance(uiBundle, CAPTURED);
      expect(provenance).toEqual({
        capturedAt: CAPTURED.toISOString(),
        uiBundleBytes: fs.statSync(path.join(other, "ui.js")).size,
        uiBundleMtime: FIRST_BUILT.toISOString(),
      });
    });
  });

  test("a rebuilt bundle moves both the bundle date and the fingerprint", () => {
    withTwoBuilds(({ launchedCt }) => {
      const files = electronRendererFiles(launchedCt);
      const uiBundle = electronUiBundle(launchedCt);
      const fingerprintBefore = fingerprintFiles(files);
      const dateBefore = bundleProvenance(uiBundle, CAPTURED).uiBundleMtime;

      fs.writeFileSync(uiBundle, "// the renderer, rebuilt\n");
      fs.utimesSync(uiBundle, REBUILT, REBUILT);

      expect(fingerprintFiles(files)).not.toBe(fingerprintBefore);
      expect(bundleProvenance(uiBundle, CAPTURED).uiBundleMtime).toBe(
        REBUILT.toISOString(),
      );
      expect(dateBefore).toBe(FIRST_BUILT.toISOString());
    });
  });

  test("a bundle that is not there is dated with nothing, and its fingerprint is refused by a path free of this machine's", () => {
    withTwoBuilds(({ root, launchedCt }) => {
      const uiBundle = electronUiBundle(launchedCt);
      fs.rmSync(uiBundle);
      expect(bundleProvenance(uiBundle, CAPTURED)).toEqual({
        capturedAt: CAPTURED.toISOString(),
        uiBundleBytes: 0,
        uiBundleMtime: "",
      });

      const png = path.join(root, "shot.png");
      fs.writeFileSync(png, "not really a PNG, and it does not need to be");
      const shown = (file: string) => path.relative(root, file);
      const identity = captureIdentity(
        png,
        electronRendererFiles(launchedCt),
        shown,
      );
      expect(identity.rendererFingerprint).toBeNull();
      expect(identity.rendererFingerprintRefusal).toBe(
        `${path.join("build-dir", "ui.js")} is not a file`,
      );
      expect(identity.rendererFingerprintRefusal).not.toContain(root);
    });
  });

  test("each capture gets a fresh id and the digest of its own PNG", () => {
    withTwoBuilds(({ root, launchedCt }) => {
      const png = path.join(root, "shot.png");
      const bytes = Buffer.from([
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3,
      ]);
      fs.writeFileSync(png, bytes);
      const files = electronRendererFiles(launchedCt);
      const first = captureIdentity(png, files);
      const second = captureIdentity(png, files);

      expect(first.captureId).toMatch(/^[0-9a-f]{32}$/);
      expect(second.captureId).toMatch(/^[0-9a-f]{32}$/);
      expect(second.captureId).not.toBe(first.captureId);
      const digest = crypto.createHash("sha256").update(bytes).digest("hex");
      expect(first.pngSha256).toBe(digest);
      expect(second.pngSha256).toBe(digest);
      expect(first.rendererFingerprint).toBe(fingerprintFiles(files));
      expect(first.rendererFingerprintRefusal).toBeUndefined();
    });
  });
});
