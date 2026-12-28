/**
 * M5 — fixture resolution helper for Value Origin Tracking Playwright
 * specs.
 *
 * Each canonical-flow spec under `src/tests/gui/tests/value-origin/`
 * targets one of the M0 fixture programs at
 * `src/db-backend/tests/fixtures/origin/<lang>/<scenario>/`. The
 * `launchMode: "trace"` harness path drives `ct record` on the source
 * program; if the recorder for that language isn't available in this
 * environment, `ct record` exits with a non-zero status and the spec
 * fails loudly. That's the wrong failure mode for environment gaps —
 * spec authors want an honest SKIPPED outcome that pinpoints the
 * missing infrastructure, exactly the way
 * `src/db-backend/tests/origin_python_dap_test.rs::require_python_recorder`
 * handles missing-recorder cases at the M3 layer.
 *
 * This module exposes:
 *
 * - `originFixturePath(lang, scenario)` — absolute path to the
 *   fixture's source program.
 * - `isPythonRecorderAvailable()` /
 *   `isRubyRecorderAvailable()` /
 *   `isJavaScriptRecorderAvailable()` — environment-check helpers the
 *   specs can pass into `test.skip(...)`.
 * - `isCtBinaryAvailable()` — confirms the `ct` binary exists and is
 *   executable at the same path `lib/fixtures.ts` will launch
 *   (`CODETRACER_E2E_CT_PATH`, else `$CODETRACER_BUILD_DIR/bin/ct`, else
 *   `src/build-debug-repro/bin/ct`); absent on machines that haven't run
 *   `just build-once` (e.g. the dev container where stylus is missing).
 */
import * as childProcess from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";

/**
 * Repository root, computed relative to this source file so callers
 * don't have to thread the path through `test.use()`.
 */
const repoRoot = path.resolve(__dirname, "..", "..", "..", "..");

/** Directory holding the M0 fixture catalogue. */
const fixtureRoot = path.join(
  repoRoot,
  "src",
  "db-backend",
  "tests",
  "fixtures",
  "origin",
);

/**
 * Absolute path to the fixture's source program, e.g.
 * `<repo>/src/db-backend/tests/fixtures/origin/python/simple_trivial_chain/main.py`.
 */
export function originFixturePath(
  language: "python" | "ruby" | "javascript" | "rust" | "c" | "cpp" | "nim" | "go" | "d",
  scenario: string,
): string {
  const fileName = (() => {
    switch (language) {
      case "python":
        return "main.py";
      case "ruby":
        return "main.rb";
      case "javascript":
        return "main.js";
      case "rust":
        return "main.rs";
      case "c":
        return "main.c";
      case "cpp":
        return "main.cpp";
      case "nim":
        return "main.nim";
      case "go":
        return "main.go";
      case "d":
        return "main.d";
    }
  })();
  return path.join(fixtureRoot, language, scenario, fileName);
}

/**
 * Path to the codetracer `ct` binary produced by `just build-once`.
 * The Playwright harness uses this binary via `launchTraceElectron`;
 * if it's missing the launch path will throw at module-load time and
 * the failure mode is opaque. Pre-checking lets the spec emit a
 * skip-with-reason.
 *
 * This MUST resolve the binary the same way `lib/fixtures.ts` does, or the
 * skip guard lies. `fixtures.ts` honours `CODETRACER_E2E_CT_PATH` and then
 * `CODETRACER_BUILD_DIR` (the dev shells export the latter as the
 * config-specific output tree — `src/build-debug-repro`, or
 * `src/build-release-repro`; see codetracer-specs
 * `Architecture/Build-Outputs-And-Path-Resolution.md`). This function used to
 * hard-code one output tree, so on any host whose output tree is named
 * anything else it reported "no `ct` binary" for a `ct` that was present and
 * executable, and every value-origin spec skipped itself with a plausible
 * reason while the harness around it was perfectly able to launch. That is a
 * silent self-pass of the kind catalogued in codetracer-specs
 * `Testing/Silent-Self-Pass-Audit-2026-08-23.md` — found 2026-08-27 during the
 * first Playwright run on macOS.
 */
export function ctBinaryPath(): string {
  const explicit = process.env.CODETRACER_E2E_CT_PATH ?? "";
  if (explicit.length > 0) {
    return explicit;
  }
  const buildDir = process.env.CODETRACER_BUILD_DIR ?? "";
  const prefix =
    buildDir.length > 0 ? buildDir : path.join(repoRoot, "src", "build-debug-repro");
  return path.join(prefix, "bin", process.platform === "win32" ? "ct.exe" : "ct");
}

export function isCtBinaryAvailable(): boolean {
  const p = ctBinaryPath();
  try {
    fs.accessSync(p, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

/**
 * Probe whether `ct record <source>` is likely to succeed for the
 * given language. Returns null when the prerequisites are met, or a
 * human-readable reason string when not.
 *
 * The probes intentionally mirror what
 * `src/db-backend/tests/test_harness/mod.rs::find_python_recorder` /
 * `find_ruby_recorder` / `find_js_recorder` already check on the
 * Rust side so the M3 and M5 layers SKIP for the same reasons in the
 * same environments.
 */
export function pythonRecorderUnavailableReason(): string | null {
  // Check CODETRACER_PYTHON_RECORDER_PATH first — set by playwright.config.ts
  // to the venv's codetracer-python-recorder entry-point script.
  const recorderPath = process.env.CODETRACER_PYTHON_RECORDER_PATH;
  if (recorderPath && fs.existsSync(recorderPath)) {
    return null;
  }
  // Fall back: try to import the module from the ambient or pinned interpreter.
  const candidates = [
    process.env.CODETRACER_PYTHON_INTERPRETER,
    "python3",
  ].filter((x): x is string => typeof x === "string" && x.length > 0);

  for (const interpreter of candidates) {
    const r = childProcess.spawnSync(interpreter, ["-c", "import codetracer_python_recorder"], {
      encoding: "utf-8",
      timeout: 5_000,
      windowsHide: true,
    });
    if (r.status === 0) {
      return null;
    }
  }
  return "codetracer_python_recorder not found: CODETRACER_PYTHON_RECORDER_PATH is unset/invalid and " +
    "the module is not importable from python3 (install codetracer-python-recorder or set " +
    "CODETRACER_PYTHON_RECORDER_PATH to the recorder's venv entry-point)";
}

/**
 * Mirror of `test_harness::find_on_path` — returns the resolved path
 * to `binary` if it's on PATH, else null.
 */
function findOnPath(binary: string): string | null {
  const r = childProcess.spawnSync("sh", ["-c", `command -v ${binary} 2>/dev/null`], {
    encoding: "utf-8",
    timeout: 5_000,
    windowsHide: true,
  });
  if (r.status !== 0) return null;
  const trimmed = (r.stdout ?? "").trim();
  return trimmed.length > 0 ? trimmed : null;
}

/**
 * Conservative recorder probes for Ruby + JavaScript.
 *
 * Why "on PATH only": the Rust-side `test_harness::find_*_recorder`
 * helpers also accept sibling-repo paths, but the production `ct
 * record` dispatcher in this repo only invokes the recorder when it's
 * properly registered on `PATH` (or via an env var that the user has
 * already configured). When the sibling repo exists but isn't wired
 * into `ct`'s search path, `ct record` hangs waiting for the recorder
 * to start — a confusing timeout failure mode that's clearly an
 * environment gap, not a feature bug. Detecting it precisely is hard;
 * we err on the side of SKIPPING the spec with an honest reason
 * rather than letting `ct record` time out at 30s.
 */
export function rubyRecorderUnavailableReason(): string | null {
  const ruby = childProcess.spawnSync("ruby", ["--version"], {
    encoding: "utf-8",
    timeout: 5_000,
    windowsHide: true,
  });
  if (ruby.status !== 0) {
    return "ruby is not available on PATH";
  }
  const env = process.env.CODETRACER_RUBY_RECORDER_PATH;
  if (env && fs.existsSync(env)) {
    return null;
  }
  if (findOnPath("codetracer-ruby-recorder") !== null) {
    return null;
  }
  return "codetracer-ruby-recorder not on PATH " +
    "(set CODETRACER_RUBY_RECORDER_PATH or install the recorder gem so `ct record` can dispatch to it)";
}

export function javascriptRecorderUnavailableReason(): string | null {
  const node = childProcess.spawnSync("node", ["--version"], {
    encoding: "utf-8",
    timeout: 5_000,
    windowsHide: true,
  });
  if (node.status !== 0) {
    return "node is not available on PATH";
  }
  const env = process.env.CODETRACER_JS_RECORDER_PATH;
  if (env && fs.statSync(env, { throwIfNoEntry: false })?.isFile()) {
    return null;
  }
  if (findOnPath("codetracer-js-recorder") !== null) {
    return null;
  }
  return "codetracer-js-recorder not on PATH " +
    "(set CODETRACER_JS_RECORDER_PATH or install the recorder so `ct record` can dispatch to it)";
}

/**
 * Aggregate availability check for a Python spec. Returns the skip
 * reason when any prerequisite is missing — pass the result into
 * `test.skip(!!reason, reason)` at the top of the spec.
 */
export function pythonSpecSkipReason(): string | null {
  if (!isCtBinaryAvailable()) {
    return "ct binary missing at " + ctBinaryPath() +
      " — run `just build-once` to produce the Electron build the M5 specs drive";
  }
  return pythonRecorderUnavailableReason();
}

export function rubySpecSkipReason(): string | null {
  if (!isCtBinaryAvailable()) {
    return "ct binary missing at " + ctBinaryPath() +
      " — run `just build-once` to produce the Electron build the M5 specs drive";
  }
  return rubyRecorderUnavailableReason();
}

export function javascriptSpecSkipReason(): string | null {
  if (!isCtBinaryAvailable()) {
    return "ct binary missing at " + ctBinaryPath() +
      " — run `just build-once` to produce the Electron build the M5 specs drive";
  }
  return javascriptRecorderUnavailableReason();
}

export function beamRecorderUnavailableReason(): string | null {
  const env = process.env.CODETRACER_BEAM_RECORDER_BIN;
  if (env && fs.existsSync(env)) {
    // Beam recorder binary is explicitly provided; also need `mix` for project setup.
    if (findOnPath("mix") === null) {
      return "mix not on PATH (Beam spec needs Elixir/mix to build the BEAM fixture project)";
    }
    return null;
  }
  const sibling = path.resolve(__dirname, "../../../../..", "codetracer-beam-recorder");
  const siblingBin = path.join(sibling, "scripts", "prepare-beam-fixtures.sh");
  if (fs.existsSync(siblingBin)) {
    // Sibling recorder is checked out but the BEAM fixture project needs `mix`.
    if (findOnPath("mix") === null) {
      return "mix not on PATH (Beam spec needs Elixir/mix to build the BEAM fixture project)";
    }
    return null;
  }
  return "codetracer-beam-recorder not found " +
    "(set CODETRACER_BEAM_RECORDER_BIN or check out the sibling repo beside codetracer)";
}

export function beamSpecSkipReason(): string | null {
  if (!isCtBinaryAvailable()) {
    return "ct binary missing at " + ctBinaryPath() +
      " — run `just build-once` to produce the Electron build the M5 specs drive";
  }
  return beamRecorderUnavailableReason();
}

export function phpRecorderUnavailableReason(): string | null {
  const env = process.env.CODETRACER_PHP_RECORDER_PATH;
  if (env && fs.existsSync(env)) {
    // PHP recorder binary is explicitly provided; also need `php` for the fixture.
    if (findOnPath("php") === null) {
      return "php not on PATH (PHP spec needs the php interpreter to run the fixture)";
    }
    return null;
  }
  const sibling = path.resolve(__dirname, "../../../../..", "codetracer-php-recorder");
  if (fs.existsSync(sibling)) {
    // Sibling recorder is checked out but we also need `php` itself.
    if (findOnPath("php") === null) {
      return "php not on PATH (PHP spec needs the php interpreter to run the fixture)";
    }
    return null;
  }
  return "codetracer-php-recorder not found " +
    "(set CODETRACER_PHP_RECORDER_PATH or check out the sibling repo beside codetracer)";
}

export function phpSpecSkipReason(): string | null {
  if (!isCtBinaryAvailable()) {
    return "ct binary missing at " + ctBinaryPath() +
      " — run `just build-once` to produce the Electron build the M5 specs drive";
  }
  return phpRecorderUnavailableReason();
}

/**
 * M11 — RR-backed origin specs (Rust + C + C++ + Nim + Go).
 *
 * The native-backend pipeline drives `rr` for record/replay and
 * `ct-native-replay` as the worker that
 * bridges to db-backend. The GUI launches a recorded RR trace via
 * `launchMode: "trace"`, so the spec needs the full toolchain present
 * when it asks the harness to record on demand.
 *
 * The probe checks:
 *
 *   - `ct` binary built (mirrors the other languages).
 *   - `rr` on PATH.
 *   - `ct-native-replay` on PATH.
 *   - Per-language compiler on PATH.
 *
 * Returns null when all probes pass; otherwise returns a human-readable
 * sentinel that the spec emits via `test.skip(!!reason, reason)`.
 */
export function rrToolchainUnavailableReason(): string | null {
  // Check CT_RR_EXE env var first (set by playwright.config.ts from the sibling
  // codetracer-native-backend/target/debug/rr when rr is not on PATH).
  const rrExe = process.env.CT_RR_EXE;
  if ((!rrExe || !fs.existsSync(rrExe)) && findOnPath("rr") === null) {
    return "rr binary not on PATH and CT_RR_EXE is not set/invalid (install rr to run RR-backed origin tests)";
  }
  // Check CODETRACER_CT_NATIVE_REPLAY_CMD env var first (set by playwright.config.ts
  // from the sibling codetracer-native-backend/target/debug/ct-native-replay).
  const ctNativeReplayCmd = process.env.CODETRACER_CT_NATIVE_REPLAY_CMD;
  if ((!ctNativeReplayCmd || !fs.existsSync(ctNativeReplayCmd)) && findOnPath("ct-native-replay") === null) {
    return "ct-native-replay not on PATH and CODETRACER_CT_NATIVE_REPLAY_CMD is not set/invalid (M11 RR specs need the native-backend replay worker)";
  }
  return null;
}

export function rustRrSpecSkipReason(): string | null {
  if (!isCtBinaryAvailable()) {
    return "ct binary missing at " + ctBinaryPath() +
      " — run `just build-once` to produce the Electron build the M11 specs drive";
  }
  const tc = rrToolchainUnavailableReason();
  if (tc !== null) return tc;
  if (findOnPath("rustc") === null) {
    return "rustc not on PATH (M11 Rust RR spec needs the Rust compiler)";
  }
  return null;
}

export function cRrSpecSkipReason(): string | null {
  if (!isCtBinaryAvailable()) {
    return "ct binary missing at " + ctBinaryPath() +
      " — run `just build-once` to produce the Electron build the M11 specs drive";
  }
  const tc = rrToolchainUnavailableReason();
  if (tc !== null) return tc;
  if (findOnPath("gcc") === null) {
    return "gcc not on PATH (M11 C RR spec needs a C compiler)";
  }
  return null;
}

/**
 * TCT-M5 — the cross-tracer three-recording demo.
 *
 * Two directories, deliberately distinct:
 *
 * - `threeTraceSourceRoot()` — the demo's *sources*, in the repository:
 *   `backend/server.js`, `frontend/app.js`, `wasm-src/lib.rs`. Specs
 *   open breakpoints against these, and the recordings name them at
 *   these paths because that is where the code ran.
 * - `threeTraceRecordingRoot()` — the *recordings*, produced from the
 *   current tree by `scripts/materialize-recording.sh` and cached under
 *   the gitignored `target/test-recordings/`. This is what the Electron
 *   launch is pointed at.
 *
 * They used to be one directory, because the recordings were committed
 * next to the sources. That made this spec — the campaign's headline
 * end-to-end result — a check that today's GUI agrees with a recorder
 * that might have been replaced since, and the agreement would have
 * survived the replacement. The recorders are cheap to re-run (~40 s,
 * once per build) and the key includes their binaries, so a recorder
 * change re-records rather than being papered over.
 */
export function threeTraceSourceRoot(): string {
  return path.join(
    repoRoot,
    "src",
    "db-backend",
    "tests",
    "fixtures",
    "cross_process",
    "account-balance-with-wasm",
  );
}

/**
 * Produce the three recordings and return where they landed.
 *
 * Throws — never returns a skip reason — when the pipeline cannot run.
 * The recordings are not committed, so there is nothing to fall back
 * to, and a spec that launched CodeTracer on an empty folder would
 * report a green run about nothing. The materialiser's stderr names
 * every missing prerequisite.
 *
 * Recording takes ~40 s on a cold cache and is serialised across
 * workers by a file lock, so the generous timeout below is a wait for a
 * peer, not for this call's own work.
 */
let memoizedThreeTraceRecordingRoot: string | null = null;

export function threeTraceRecordingRoot(): string {
  if (memoizedThreeTraceRecordingRoot !== null) {
    return memoizedThreeTraceRecordingRoot;
  }
  const script = path.join(repoRoot, "scripts", "materialize-recording.sh");
  const result = childProcess.spawnSync(script, ["cross-process-three-trace"], {
    cwd: repoRoot,
    encoding: "utf-8",
    timeout: 30 * 60_000,
    stdio: ["ignore", "pipe", "inherit"],
  });
  if (result.error) {
    throw new Error(`could not run ${script}: ${result.error.message}`);
  }
  if (result.status !== 0) {
    throw new Error(
      `could not record the cross-process demo from this tree ` +
        `(${script} exited ${result.status}). The diagnostic above names what is ` +
        `missing. These recordings are produced, not committed, so there is no ` +
        `stale copy to fall back to.`,
    );
  }
  const dir = (result.stdout ?? "").trim();
  if (!dir || !fs.existsSync(dir)) {
    throw new Error(`${script} reported "${dir}", which does not exist`);
  }
  memoizedThreeTraceRecordingRoot = dir;
  return dir;
}

/**
 * @deprecated Name kept only so a stray caller fails to compile rather
 * than silently pointing the Electron launch at the source directory.
 * Use `threeTraceSourceRoot()` or `threeTraceRecordingRoot()`.
 */
export function threeTraceFixtureRoot(): string {
  throw new Error(
    "threeTraceFixtureRoot() is gone: sources and recordings are now separate. " +
      "Use threeTraceSourceRoot() for backend/server.js and friends, and " +
      "threeTraceRecordingRoot() for the .ct containers and session.toml.",
  );
}

export function threeTraceFixtureSkipReason(): string | null {
  // The Electron build is a genuine environment prerequisite: it is not
  // committed and takes minutes to produce, so a machine without it
  // legitimately cannot run a GUI spec.
  if (!isCtBinaryAvailable()) {
    return "ct binary missing at " + ctBinaryPath() +
      " — run `just build-once` to produce the Electron build the GUI specs drive";
  }
  // The recordings are produced by `threeTraceRecordingRoot()`, which
  // throws rather than returning a reason. Nothing here can become a
  // skip: treating a missing recording as an environment gap is what
  // previously let this spec report success indefinitely without ever
  // opening a trace.
  return null;
}
