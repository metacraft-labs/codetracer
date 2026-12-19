/**
 * Blockchain & ZK language trace smoke tests.
 *
 * Each describe block covers one language recorder. When the recorder binary
 * and its required toolchain are not present in the environment, every test in
 * the block is skipped cleanly via `test.skip()` in `beforeAll`.
 *
 * When the pipeline IS available the test:
 *   1. Opens the language's flow_test recording.
 *   2. Verifies the execution-pointer arrow appears at the entry point.
 *   3. Steps through 3–5 lines.
 *   4. Verifies the variables pane contains at least one variable.
 *   5. Verifies the event log tab is present.
 *
 * Languages covered:
 *   Cairo · Circom · Leo · Move · Miden · EVM (Solidity) · Solana
 *   Fuel/Sway · TON/Tolk · PolkaVM · Cardano/Aiken · Flow/Cadence · BEAM/Elixir
 *
 * Run with:
 *   npx playwright test tests/program_specific_tests/blockchain_trace_smoke.spec.ts
 */

import * as childProcess from "node:child_process";
import * as process from "node:process";

import type { Page } from "@playwright/test";
import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import {
  resolveRecorderTestProgram,
  hasToolOnPath,
} from "../../lib/sibling-test-programs";

// ---------------------------------------------------------------------------
// Shared smoke helper
// ---------------------------------------------------------------------------

async function runBlockchainSmoke(ctPage: Page): Promise<void> {
  await readyOnEntry(ctPage);
  const layout = new LayoutPage(ctPage);

  // Entry-point arrow must be visible.
  await expect(
    ctPage.locator(READY_ON_ENTRY_SELECTOR).first(),
  ).toBeVisible({ timeout: 15_000 });

  await layout.clickRunToEntryButton();
  await ctPage.waitForTimeout(600);

  // Step through a handful of lines.
  for (let i = 0; i < 4; i++) {
    await layout.clickNextButton();
    await ctPage.waitForTimeout(400);
  }

  // Variables pane should have at least one entry.
  const statePanes = await layout.programStateTabs(true);
  if (statePanes.length > 0) {
    const vars = await statePanes[0].programStateVariables();
    expect(vars.length, "at least one variable must be shown after stepping").toBeGreaterThan(0);
  }

  // Event log tab must be in the layout.
  const eventLogs = await layout.eventLogTabs();
  expect(eventLogs.length, "event log tab must be present").toBeGreaterThan(0);
}

// ---------------------------------------------------------------------------
// Generic availability probe for a recorder binary
// ---------------------------------------------------------------------------

function hasRecorderBinary(binaryName: string, envVar: string): boolean {
  const fromEnv = process.env[envVar] ?? "";
  const binary = fromEnv.length > 0 ? fromEnv : binaryName;
  try {
    const result = childProcess.spawnSync(binary, ["--version"], {
      encoding: "utf-8",
      timeout: 5_000,
      stdio: "pipe",
    });
    return result.status === 0;
  } catch {
    return false;
  }
}

// ---------------------------------------------------------------------------
// Cairo  (requires: codetracer-cairo-recorder binary + scarb)
// ---------------------------------------------------------------------------

const cairoProgram = resolveRecorderTestProgram("cairo", "cairo/flow_test.cairo");
const cairoPipelineAvailable =
  hasRecorderBinary("codetracer-cairo-recorder", "CODETRACER_CAIRO_RECORDER_PATH") &&
  cairoProgram !== null &&
  hasToolOnPath("scarb");

test.describe("cairo_trace_smoke", () => {
  test.use({ sourcePath: cairoProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!cairoPipelineAvailable, "Cairo recorder pipeline not available (need: codetracer-cairo-recorder, scarb, test program)");
  });

  test("cairo flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// Circom  (requires: codetracer-circom-recorder binary + circom compiler)
// ---------------------------------------------------------------------------

const circomProgram = resolveRecorderTestProgram("circom", "circom/flow_test.circom");
const circomPipelineAvailable =
  hasRecorderBinary("codetracer-circom-recorder", "CODETRACER_CIRCOM_RECORDER_PATH") &&
  circomProgram !== null &&
  hasToolOnPath("circom");

test.describe("circom_trace_smoke", () => {
  test.use({ sourcePath: circomProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!circomPipelineAvailable, "Circom recorder pipeline not available (need: codetracer-circom-recorder, circom, test program)");
  });

  test("circom flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// Leo  (requires: codetracer-leo-recorder binary + leo toolchain)
// ---------------------------------------------------------------------------

const leoProgram = resolveRecorderTestProgram("leo", "leo/flow_test/");
const leoPipelineAvailable =
  hasRecorderBinary("codetracer-leo-recorder", "CODETRACER_LEO_RECORDER_PATH") &&
  leoProgram !== null &&
  hasToolOnPath("leo");

test.describe("leo_trace_smoke", () => {
  test.use({ sourcePath: leoProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!leoPipelineAvailable, "Leo recorder pipeline not available (need: codetracer-leo-recorder, leo, test program)");
  });

  test("leo flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// Move  (requires: codetracer-move-recorder binary + move toolchain)
// ---------------------------------------------------------------------------

const moveProgram = resolveRecorderTestProgram("move", "move/flow_test/");
const movePipelineAvailable =
  hasRecorderBinary("codetracer-move-recorder", "CODETRACER_MOVE_RECORDER_PATH") &&
  moveProgram !== null;

test.describe("move_trace_smoke", () => {
  test.use({ sourcePath: moveProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!movePipelineAvailable, "Move recorder pipeline not available (need: codetracer-move-recorder, test program)");
  });

  test("move flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// Miden  (requires: codetracer-miden-recorder binary)
// ---------------------------------------------------------------------------

const midenProgram = resolveRecorderTestProgram("miden", "miden/flow_test.masm");
const midenPipelineAvailable =
  hasRecorderBinary("codetracer-miden-recorder", "CODETRACER_MIDEN_RECORDER_PATH") &&
  midenProgram !== null;

test.describe("miden_trace_smoke", () => {
  test.use({ sourcePath: midenProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!midenPipelineAvailable, "Miden recorder pipeline not available (need: codetracer-miden-recorder, test program)");
  });

  test("miden flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// EVM / Solidity  (requires: codetracer-evm-recorder binary)
// ---------------------------------------------------------------------------

const evmProgram = resolveRecorderTestProgram("evm", "evm/flow_test.sol");
const evmPipelineAvailable =
  hasRecorderBinary("codetracer-evm-recorder", "CODETRACER_EVM_RECORDER_PATH") &&
  evmProgram !== null;

test.describe("evm_trace_smoke", () => {
  test.use({ sourcePath: evmProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!evmPipelineAvailable, "EVM recorder pipeline not available (need: codetracer-evm-recorder, test program)");
  });

  test("evm flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// Solana  (requires: codetracer-solana-recorder binary)
// ---------------------------------------------------------------------------

const solanaProgram = resolveRecorderTestProgram("solana", "solana/flow_test/");
const solanaPipelineAvailable =
  hasRecorderBinary("codetracer-solana-recorder", "CODETRACER_SOLANA_RECORDER_PATH") &&
  solanaProgram !== null;

test.describe("solana_trace_smoke", () => {
  test.use({ sourcePath: solanaProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!solanaPipelineAvailable, "Solana recorder pipeline not available (need: codetracer-solana-recorder, test program)");
  });

  test("solana flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// Fuel / Sway  (requires: codetracer-fuel-recorder binary + forc)
// ---------------------------------------------------------------------------

const fuelProgram = resolveRecorderTestProgram("fuel", "fuel/flow_test/");
const fuelPipelineAvailable =
  hasRecorderBinary("codetracer-fuel-recorder", "CODETRACER_FUEL_RECORDER_PATH") &&
  fuelProgram !== null &&
  hasToolOnPath("forc");

test.describe("fuel_trace_smoke", () => {
  test.use({ sourcePath: fuelProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!fuelPipelineAvailable, "Fuel recorder pipeline not available (need: codetracer-fuel-recorder, forc, test program)");
  });

  test("fuel flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// TON / Tolk  (requires: codetracer-ton-recorder binary)
// ---------------------------------------------------------------------------

const tolkProgram = resolveRecorderTestProgram("tolk", "tolk/flow_test.tolk");
const tolkPipelineAvailable =
  hasRecorderBinary("codetracer-ton-recorder", "CODETRACER_TOLK_RECORDER_PATH") &&
  tolkProgram !== null;

test.describe("tolk_trace_smoke", () => {
  test.use({ sourcePath: tolkProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!tolkPipelineAvailable, "TON/Tolk recorder pipeline not available (need: codetracer-ton-recorder, test program)");
  });

  test("tolk flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// PolkaVM  (requires: codetracer-polkavm-recorder binary)
// ---------------------------------------------------------------------------

const polkavmProgram = resolveRecorderTestProgram("polkavm", "polkavm/flow_test/");
const polkavmPipelineAvailable =
  hasRecorderBinary("codetracer-polkavm-recorder", "CODETRACER_POLKAVM_RECORDER_PATH") &&
  polkavmProgram !== null;

test.describe("polkavm_trace_smoke", () => {
  test.use({ sourcePath: polkavmProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!polkavmPipelineAvailable, "PolkaVM recorder pipeline not available (need: codetracer-polkavm-recorder, test program)");
  });

  test("polkavm flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// Cardano / Aiken  (requires: codetracer-cardano-recorder binary)
// ---------------------------------------------------------------------------

const aikenProgram = resolveRecorderTestProgram("aiken", "aiken/flow_test.ak");
const aikenPipelineAvailable =
  hasRecorderBinary("codetracer-cardano-recorder", "CODETRACER_AIKEN_RECORDER_PATH") &&
  aikenProgram !== null;

test.describe("aiken_trace_smoke", () => {
  test.use({ sourcePath: aikenProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!aikenPipelineAvailable, "Aiken/Cardano recorder pipeline not available (need: codetracer-cardano-recorder, test program)");
  });

  test("aiken flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// Flow / Cadence  (requires: codetracer-flow-recorder binary + flow CLI)
// ---------------------------------------------------------------------------

const cadenceProgram = resolveRecorderTestProgram("cadence", "cadence/flow_test.cdc");
const cadencePipelineAvailable =
  hasRecorderBinary("codetracer-flow-recorder", "CODETRACER_CADENCE_RECORDER_PATH") &&
  cadenceProgram !== null &&
  hasToolOnPath("flow");

test.describe("cadence_trace_smoke", () => {
  test.use({ sourcePath: cadenceProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!cadencePipelineAvailable, "Flow/Cadence recorder pipeline not available (need: codetracer-flow-recorder, flow CLI, test program)");
  });

  test("cadence flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// BEAM / Elixir  (requires: codetracer-beam-recorder binary + elixir runtime)
// ---------------------------------------------------------------------------

const beamProgram = resolveRecorderTestProgram("beam", "elixir/flow_test.exs");
const beamPipelineAvailable =
  hasRecorderBinary("codetracer-beam-recorder", "CODETRACER_BEAM_RECORDER_BIN") &&
  beamProgram !== null &&
  hasToolOnPath("elixir");

test.describe("beam_trace_smoke", () => {
  test.use({ sourcePath: beamProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!beamPipelineAvailable, "BEAM/Elixir recorder pipeline not available (need: codetracer-beam-recorder, elixir, test program)");
  });

  test("beam/elixir flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});

// ---------------------------------------------------------------------------
// PHP  (requires: codetracer-php-recorder binary + php runtime)
// ---------------------------------------------------------------------------

const phpProgram = resolveRecorderTestProgram("php", "php/flow_test.php");
const phpPipelineAvailable =
  hasRecorderBinary("codetracer-php-recorder", "CODETRACER_PHP_RECORDER_PATH") &&
  phpProgram !== null &&
  hasToolOnPath("php");

test.describe("php_trace_smoke", () => {
  test.use({ sourcePath: phpProgram ?? "noir_space_ship/", launchMode: "trace" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    test.skip(!phpPipelineAvailable, "PHP recorder pipeline not available (need: codetracer-php-recorder, php, test program)");
  });

  test("php flow_test opens, steps, and shows variables", async ({ ctPage }) => {
    await runBlockchainSmoke(ctPage);
  });
});
