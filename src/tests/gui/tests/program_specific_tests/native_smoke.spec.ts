/**
 * Native-language smoke tests (C, Nim, Rust, Go) — open an RR-backed trace
 * of each language's sudoku solver and verify the core debugging workflow.
 *
 * All four languages require the rr record-replay tool and the
 * ct-native-replay worker to be on PATH. Each describe block skips cleanly
 * when the toolchain is absent.
 *
 * Run with: npx playwright test tests/program_specific_tests/native_smoke.spec.ts
 */

import type { Page } from "@playwright/test";
import { test, expect, readyOnEntryTest as readyOnEntry } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import {
  rrToolchainUnavailableReason,
  rustRrSpecSkipReason,
  cRrSpecSkipReason,
  isCtBinaryAvailable,
} from "../../lib/value-origin-fixtures";

/** Skip reason for Nim and Go: ct binary + rr toolchain only. */
function nimOrGoSpecSkipReason(): string | null {
  if (!isCtBinaryAvailable()) {
    return "ct binary missing — run `just build-once`";
  }
  return rrToolchainUnavailableReason();
}

// ---------------------------------------------------------------------------
// Shared helper: basic debugging smoke verifications
// ---------------------------------------------------------------------------

async function runSmokeVerifications(ctPage: Page): Promise<void> {
  await readyOnEntry(ctPage);
  const layout = new LayoutPage(ctPage);

  // Entry point arrow present.
  await expect(
    ctPage.locator(".monaco-editor .line-numbers:has(.gutter-highlight-active)"),
  ).toBeVisible({ timeout: 5_000 });

  // Toolbar buttons visible.
  await expect(layout.runToEntryButton()).toBeVisible({ timeout: 5_000 });
  await expect(layout.continueButton()).toBeVisible({ timeout: 5_000 });
  await expect(layout.nextButton()).toBeVisible({ timeout: 5_000 });

  // Run to entry then step.
  await layout.clickRunToEntryButton();
  await ctPage.waitForTimeout(600);

  for (let i = 0; i < 4; i++) {
    await layout.clickNextButton();
    await ctPage.waitForTimeout(400);
  }

  // Variables pane should have at least one variable.
  const statePanes = await layout.programStateTabs(true);
  if (statePanes.length > 0) {
    const vars = await statePanes[0].programStateVariables();
    expect(vars.length, "at least one variable must be visible after stepping").toBeGreaterThan(0);
  }
}

// ---------------------------------------------------------------------------
// C
// ---------------------------------------------------------------------------

test.describe("c_smoke — basic debugging workflow", () => {
  test.use({ sourcePath: "c_sudoku_solver/main.c", launchMode: "trace", recordBackend: "rr" });
  test.setTimeout(240_000);

  test.beforeAll(() => {
    const reason = cRrSpecSkipReason();
    test.skip(reason !== null, reason ?? "");
  });

  test("c_sudoku_solver opens, steps, and shows variables", async ({ ctPage }) => {
    await runSmokeVerifications(ctPage);
  });
});

// ---------------------------------------------------------------------------
// Nim
// ---------------------------------------------------------------------------

test.describe("nim_smoke — basic debugging workflow", () => {
  test.use({ sourcePath: "nim_sudoku_solver/main.nim", launchMode: "trace", recordBackend: "rr" });
  test.setTimeout(240_000);

  test.beforeAll(() => {
    const reason = nimOrGoSpecSkipReason();
    test.skip(reason !== null, reason ?? "");
  });

  test("nim_sudoku_solver opens, steps, and shows variables", async ({ ctPage }) => {
    await runSmokeVerifications(ctPage);
  });
});

// ---------------------------------------------------------------------------
// Rust
// ---------------------------------------------------------------------------

test.describe("rust_smoke — basic debugging workflow", () => {
  test.use({ sourcePath: "rs_sudoku_solver/main.rs", launchMode: "trace", recordBackend: "rr" });
  test.setTimeout(300_000);

  test.beforeAll(() => {
    const reason = rustRrSpecSkipReason();
    test.skip(reason !== null, reason ?? "");
  });

  // Known bug: MCR-recorded Rust traces do not populate the variables pane
  // after stepping. Tracked in rust_comprehensive.spec.ts (same failure).
  test.fixme(
    "rs_sudoku_solver opens, steps, and shows variables",
    async ({ ctPage }) => {
      await runSmokeVerifications(ctPage);
    },
  );
});

// ---------------------------------------------------------------------------
// Go
// ---------------------------------------------------------------------------

test.describe("go_smoke — basic debugging workflow", () => {
  test.use({ sourcePath: "go_sudoku_solver/sudoku.go", launchMode: "trace", recordBackend: "rr" });
  test.setTimeout(240_000);

  test.beforeAll(() => {
    const reason = nimOrGoSpecSkipReason();
    test.skip(reason !== null, reason ?? "");
  });

  // Known bug: Go MCR traces load 0 rows into the pipeline store (rrTicks=0),
  // so no editor opens. Tracked in go_comprehensive.spec.ts (same failure).
  test.fixme(
    "go_sudoku_solver opens, steps, and shows variables",
    async ({ ctPage }) => {
      await runSmokeVerifications(ctPage);
    },
  );
});

// ---------------------------------------------------------------------------
// C++
// ---------------------------------------------------------------------------

test.describe("cpp_smoke — basic debugging workflow", () => {
  test.use({ sourcePath: "cpp_sudoku_solver/main.cpp", launchMode: "trace", recordBackend: "rr" });
  test.setTimeout(240_000);

  test.beforeAll(() => {
    const reason = cRrSpecSkipReason();
    test.skip(reason !== null, reason ?? "");
  });

  test("cpp_sudoku_solver opens, steps, and shows variables", async ({ ctPage }) => {
    await runSmokeVerifications(ctPage);
  });
});
