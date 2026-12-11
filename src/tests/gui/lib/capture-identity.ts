/**
 * capture-identity.ts — the names a capture lane gives each picture it takes,
 * so that a tier-4 verdict can say which picture it judged.
 *
 * A verdict in `src/tests/visual/tier4-review.json` is bound to the pair of
 * pictures it was given, and the PLAT-35 gate
 * (`src/frontend/gpui/tests/test_cross_renderer_visual_alignment.nim`, through
 * `tier4_capture_identity.nim`) compares the names the verdict copied with the
 * names the capture records hold now. The bundle's mtime alone cannot tell two
 * captures of one scenario from one build apart, so each capture record names:
 *
 *   `captureId`            128 random bits, minted once per picture taken;
 *   `pngSha256`            the SHA-256 of the PNG that reached the disk;
 *   `rendererFingerprint`  one SHA-256 over the resolved path and then the
 *                          bytes of each file that makes up the renderer, in
 *                          order. That is the definition the PLAT-37 parity
 *                          runner's `fingerprint`
 *                          (`ci/test/plat37_parity_capture.py`) uses, so two
 *                          lanes that ran one build on one machine name it
 *                          alike.
 *
 * A fingerprint that cannot be computed is `null`, with
 * `rendererFingerprintRefusal` saying why, and the capture is not failed for
 * it: the gate refuses that field by name and quotes the reason.
 *
 * The answers record beside it carries the bundle's date
 * (`provenance.uiBundleMtime`), which the gate compares too. Both are taken
 * from ONE build, the one whose `ct` the test launched: `electronUiBundle`
 * names its `ui.js` for `bundleProvenance` to date, and `electronRendererFiles`
 * hashes that same file. Resolved two ways, the date could name
 * `src/build-debug-repro` while the fingerprint named a `CODETRACER_BUILD_DIR`
 * build, and a verdict would be compared on two builds at once.
 *
 * Node built-ins only, so the module runs outside Playwright too.
 */

import * as crypto from "crypto";
import * as fs from "fs";
import * as path from "path";

/** What a capture record names about one picture. */
export interface CaptureIdentity {
  captureId: string;
  pngSha256: string;
  rendererFingerprint: string | null;
  rendererFingerprintRefusal?: string;
}

/** 128 random bits as 32 lowercase hex digits: a fresh name per picture. */
export function mintCaptureId(): string {
  return crypto.randomBytes(16).toString("hex");
}

/** The SHA-256 of a file's bytes, as lowercase hex. */
export function sha256OfFile(file: string): string {
  return crypto
    .createHash("sha256")
    .update(fs.readFileSync(file))
    .digest("hex");
}

/**
 * One SHA-256 over each file's resolved path and then its bytes, in order.
 * Throws naming the first file that is not there (by `shown(file)`), so the
 * caller records why there is no fingerprint rather than a digest of less.
 */
export function fingerprintFiles(
  files: readonly string[],
  shown: (file: string) => string = (file) => file,
): string {
  const digest = crypto.createHash("sha256");
  for (const file of files) {
    let isFile = false;
    try {
      isFile = fs.statSync(file).isFile();
    } catch {
      isFile = false;
    }
    if (!isFile) throw new Error(`${shown(file)} is not a file`);
    digest.update(fs.realpathSync(file));
    digest.update(fs.readFileSync(file));
  }
  return digest.digest("hex");
}

/**
 * The build a launched `ct` belongs to: the directory above its `bin/`, which
 * holds the bundles that `ct` starts (`<build>/index.js`, and `<build>/ui.js`,
 * `common/paths.nim`'s `userInterfacePath`). However the fixture resolved the
 * `ct` (a prepared prefix, `CODETRACER_E2E_CT_PATH`, `CODETRACER_BUILD_DIR`
 * or `src/build-debug-repro`), this is the build it ran.
 */
export function electronBuildDir(launchedCt: string): string {
  return path.dirname(path.dirname(launchedCt));
}

/** The renderer bundle the launched `ct` loads: its build's `ui.js`. */
export function electronUiBundle(launchedCt: string): string {
  return path.join(electronBuildDir(launchedCt), "ui.js");
}

/**
 * The files that make up the Electron renderer a `ct` launches: the binary,
 * then the main-process and renderer bundles of the build it belongs to,
 * `<build>/index.js` and `<build>/ui.js` beside its `bin/`. The parity runner
 * names the same three.
 */
export function electronRendererFiles(launchedCt: string): string[] {
  return [
    launchedCt,
    path.join(electronBuildDir(launchedCt), "index.js"),
    electronUiBundle(launchedCt),
  ];
}

/** What an answers record says about the bundle that drew its picture. */
export interface BundleProvenance {
  capturedAt: string;
  uiBundleBytes: number;
  uiBundleMtime: string;
}

/**
 * The provenance an answers record carries: when it was captured, and the
 * size and mtime of `uiBundle` (pass `electronUiBundle` of the launched `ct`).
 * A bundle that is not there is dated with nothing, `0` and `""`, which the
 * gate never matches. `now` is a parameter so that a test can pin it.
 */
export function bundleProvenance(
  uiBundle: string,
  now: Date = new Date(),
): BundleProvenance {
  let stat: fs.Stats | undefined;
  try {
    stat = fs.statSync(uiBundle);
  } catch {
    stat = undefined;
  }
  return {
    capturedAt: now.toISOString(),
    uiBundleBytes: stat ? stat.size : 0,
    uiBundleMtime: stat ? stat.mtime.toISOString() : "",
  };
}

/**
 * The identity of one capture: a fresh id, the PNG's digest, and the
 * fingerprint of `rendererFiles` or the reason there is none. `shown` spells
 * a path in a refusal, which lands in a committed record: pass one that
 * keeps the capturing machine's absolute paths out of it.
 */
export function captureIdentity(
  png: string,
  rendererFiles: readonly string[],
  shown: (file: string) => string = (file) => file,
): CaptureIdentity {
  const identity: CaptureIdentity = {
    captureId: mintCaptureId(),
    pngSha256: sha256OfFile(png),
    rendererFingerprint: null,
  };
  try {
    identity.rendererFingerprint = fingerprintFiles(rendererFiles, shown);
  } catch (e) {
    identity.rendererFingerprintRefusal =
      e instanceof Error ? e.message : String(e);
  }
  return identity;
}
