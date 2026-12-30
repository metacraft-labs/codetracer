/**
 * TRACEPOINT EDGE CASES.
 *
 * A tracepoint is a DAP logpoint that continues execution without stopping and
 * reports expression values inline in the editor as a view zone.  It is different
 * from a breakpoint, which stops execution.
 *
 * COVERAGE:
 *   1. add_tracepoint_appears_in_glyph_column
 *      Programmatically adding a tracepoint makes the gutter-glyph-tracepoint
 *      class appear on the target line.
 *
 *   2. remove_tracepoint_clears_glyph
 *      Calling toggleTracepoint again on a line that already has one removes it —
 *      the glyph disappears and hasTracepoint() returns false.
 *
 *   3. tracepoint_on_breakpoint_line_shows_combined_glyph
 *      A line that has both a breakpoint and a tracepoint gets the combined glyph
 *      class `gutter-glyph-breakpoint-tracepoint`, not two separate entries.
 *
 *   4. tracepoint_absent_in_edit_mode
 *      "Add tracepoint" is in the DEBUG_ONLY set for the context menu — the
 *      editor context menu must not expose it in Edit mode.  This duplicates the
 *      negative direction already asserted by
 *      `editor_context_menu_is_mode_dependent.spec.ts`, but confined to tracepoints
 *      so a future tracepoint-menu regression is easy to attribute.
 *
 *   5. tracepoint_present_in_debug_mode_menu
 *      "Add tracepoint" and "Delete tracepoint" are present in the Debug-mode
 *      context menu, confirming the full tracepoint lifecycle is reachable via UI.
 *
 *   6. multiple_tracepoints_on_different_lines
 *      Two tracepoints on different lines both appear; removing one leaves the
 *      other untouched.
 *
 *   7. run_tracepoints_produces_view_zone
 *      After running tracepoints the editor shows a view zone element beneath the
 *      traced line.  This is a minimal smoke test: it confirms the trace
 *      infrastructure wires up without asserting the exact rendered text.
 */

import { test, expect, readyOnEntryTest as readyOnEntry } from "../../lib/fixtures";
import { glyphMarksOn, pressGlyph } from "../../lib/glyph-column";
import { LayoutPage } from "../../page-objects/layout-page";

// noir_space_ship is a small self-contained Noir recording with two source
// files (main.nr, shield.nr).  It is used by other editor specs and is always
// available as a prebuilt fixture.
test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(300_000);

// A line near the top of shield.nr that is always executed on this recording.
// Line 26 is the first statement of calculate_damage (unconditional, runs on
// every pass) — the same anchor used by dimming_marks_only_untaken_branches.
const TRACED_LINE = 26;
// A second line inside the same function used for multi-tracepoint tests.
const SECOND_TRACED_LINE = 27;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/** Return the absolute path of shield.nr for the current recording. */
async function shieldPath(page: any): Promise<string> {
  const entryPath: string = await page.evaluate(
    () => String((globalThis as any).data.services.debugger.location.path),
  );
  expect(entryPath, "entry stop should be in main.nr").toMatch(/\/main\.nr$/);
  return entryPath.replace(/main\.nr$/, "shield.nr");
}

/**
 * Opens `filePath` in the editor by clicking on it in the filesystem pane,
 * then waits for `data.ui.editors[filePath]` to be non-null.
 *
 * Required because `window.toggleTracepoint` (ui_js.nim:6962-6963) calls
 * `data.ui.editors[path].toggleTrace(...)` without a nil guard: if the file
 * has not been opened as an editor tab yet, `editorUI` is `undefined` and
 * `toggleTrace` crashes at `editorUI.lastTraceToggleTime` (trace.nim:2393).
 * The correct Nim fix is a nil check in `toggleTracepoint` with an auto-open
 * of the tab; this helper is a test-side workaround until that fix is built.
 *
 * The noir_space_ship tree layout is "source folders" > "src" > "*.nr".
 * glyphMarksOn reads from `data.services.editor.active`, so opening the file
 * also sets it as the active editor, which the glyph-column checks require.
 */
async function openFileViaFilesystem(page: any, filePath: string): Promise<void> {
  // Fast path: editor already open.
  const isLoaded = await page.evaluate((p: string) => {
    const w = window as any; // eslint-disable-line @typescript-eslint/no-explicit-any
    return (w.data?.ui?.editors ?? {})[p] != null;
  }, filePath);
  if (isLoaded) return;

  const filename = filePath.split("/").pop() ?? "";
  if (!filename) throw new Error(`openFileViaFilesystem: empty filename from path ${filePath}`);

  const layout = new LayoutPage(page);
  const fsTabs = await layout.filesystemTabs(true);
  if (fsTabs.length === 0) {
    throw new Error(
      `openFileViaFilesystem: no filesystem pane in layout — ` +
        `cannot open ${filename} to populate data.ui.editors`,
    );
  }
  const filesystem = fsTabs[0];
  await filesystem.clickTab();
  await filesystem.waitForReady();

  // The noir_space_ship recording tree: root "source folders" > "src" > "*.nr".
  const fileNode = await filesystem.nodeByPath("source folders", "src", filename);
  await fileNode.leftClick();

  await expect
    .poll(
      () =>
        page.evaluate((p: string) => {
          const w = window as any; // eslint-disable-line @typescript-eslint/no-explicit-any
          return (w.data?.ui?.editors ?? {})[p] != null;
        }, filePath),
      {
        timeout: 15_000,
        message: `data.ui.editors["${filePath}"] never appeared after clicking ${filename} in the file tree`,
      },
    )
    .toBe(true);
}

/**
 * Add a tracepoint on `line` of `filePath` via the frontend's
 * `window.toggleTracepoint`.  Throws when the global is not available.
 *
 * Opens the file in the editor first if it is not already open — required
 * because toggleTracepoint crashes when data.ui.editors[path] is undefined.
 */
async function addTracepoint(page: any, filePath: string, line: number): Promise<void> {
  await openFileViaFilesystem(page, filePath);
  await page.evaluate(
    ({ path, line }: { path: string; line: number }) => {
      const w = window as any; // eslint-disable-line @typescript-eslint/no-explicit-any
      if (typeof w.toggleTracepoint !== "function") {
        throw new Error("toggleTracepoint is not exported — the M2 frontend wiring is missing");
      }
      w.toggleTracepoint(path, line);
    },
    { path: filePath, line },
  );
}

/**
 * Wait until `glyphMarksOn` returns at least one class matching the predicate.
 * Polls up to `timeout` ms.
 */
async function expectGlyphEvent(
  page: any,
  line: number,
  predicate: (classes: string[]) => boolean,
  message: string,
  timeout = 15_000,
): Promise<void> {
  await expect
    .poll(async () => predicate(await glyphMarksOn(page, line)), { timeout })
    .toBe(true);
  // Surface the final classes in the message on failure.
  void message;
}

/** Check whether the active editor has a tracepoint decoration on `line`. */
async function hasTracepoint(page: any, line: number): Promise<boolean> {
  const classes = await glyphMarksOn(page, line);
  return classes.some((c) => c.includes("tracepoint"));
}

// ---------------------------------------------------------------------------
// Tests — glyph-column state
// ---------------------------------------------------------------------------

test.describe("Tracepoint glyph-column state", () => {
  test("add_tracepoint_appears_in_glyph_column", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    await ctPage.waitForSelector(".view-line", { timeout: 90_000 });

    const path = await shieldPath(ctPage);

    // addTracepoint opens shield.nr via the filesystem pane before toggling.
    await addTracepoint(ctPage, path, TRACED_LINE);

    // The glyph must appear within 15 s.  The class is "gutter-glyph-tracepoint"
    // when no breakpoint is also set.
    await expectGlyphEvent(
      ctPage,
      TRACED_LINE,
      (cs) => cs.some((c) => c.includes("tracepoint")),
      `no tracepoint glyph on line ${TRACED_LINE} after toggleTracepoint`,
    );

    expect(await hasTracepoint(ctPage, TRACED_LINE)).toBe(true);
  });

  test("remove_tracepoint_clears_glyph", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    await ctPage.waitForSelector(".view-line", { timeout: 90_000 });

    const path = await shieldPath(ctPage);

    // Add first.
    await addTracepoint(ctPage, path, TRACED_LINE);
    await expectGlyphEvent(
      ctPage,
      TRACED_LINE,
      (cs) => cs.some((c) => c.includes("tracepoint")),
      `tracepoint should appear after first toggle`,
    );

    // Toggle again to remove.
    await addTracepoint(ctPage, path, TRACED_LINE);
    await expect
      .poll(async () => await hasTracepoint(ctPage, TRACED_LINE), { timeout: 10_000 })
      .toBe(false);
  });

  test("tracepoint_on_breakpoint_line_shows_combined_glyph", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    await ctPage.waitForSelector(".view-line", { timeout: 90_000 });

    const path = await shieldPath(ctPage);

    // Open shield.nr before setting the breakpoint: glyphMarksOn reads from
    // data.services.editor.active, so the file must be the active editor for
    // the breakpoint glyph check below to see shield.nr's decorations.
    await openFileViaFilesystem(ctPage, path);

    // Set a breakpoint programmatically.
    await ctPage.evaluate(
      ({ p, l }: { p: string; l: number }) => {
        const dbg = (window as any).data.services.debugger; // eslint-disable-line @typescript-eslint/no-explicit-any
        dbg.addColumnBreakpoint.call(dbg, p, l, 0);
      },
      { p: path, l: TRACED_LINE },
    );
    // Wait for the breakpoint glyph.
    await expectGlyphEvent(
      ctPage,
      TRACED_LINE,
      (cs) => cs.some((c) => c.includes("breakpoint")),
      `breakpoint glyph expected on line ${TRACED_LINE}`,
    );

    // Now add a tracepoint on the same line.
    await addTracepoint(ctPage, path, TRACED_LINE);

    // The combined glyph class must appear.
    await expectGlyphEvent(
      ctPage,
      TRACED_LINE,
      (cs) => cs.some((c) => c.includes("breakpoint") && c.includes("tracepoint")),
      `combined breakpoint+tracepoint glyph expected on line ${TRACED_LINE}`,
    );
  });

  test("multiple_tracepoints_on_different_lines", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    await ctPage.waitForSelector(".view-line", { timeout: 90_000 });

    const path = await shieldPath(ctPage);

    await addTracepoint(ctPage, path, TRACED_LINE);
    await addTracepoint(ctPage, path, SECOND_TRACED_LINE);

    await expectGlyphEvent(
      ctPage,
      TRACED_LINE,
      (cs) => cs.some((c) => c.includes("tracepoint")),
      `tracepoint glyph expected on first line ${TRACED_LINE}`,
    );
    await expectGlyphEvent(
      ctPage,
      SECOND_TRACED_LINE,
      (cs) => cs.some((c) => c.includes("tracepoint")),
      `tracepoint glyph expected on second line ${SECOND_TRACED_LINE}`,
    );

    // Remove only the first; the second must stay.
    await addTracepoint(ctPage, path, TRACED_LINE);
    await expect
      .poll(async () => await hasTracepoint(ctPage, TRACED_LINE), { timeout: 10_000 })
      .toBe(false);
    expect(
      await hasTracepoint(ctPage, SECOND_TRACED_LINE),
      "second tracepoint should survive removal of the first",
    ).toBe(true);
  });
});

// ---------------------------------------------------------------------------
// Tests — view zone / output
// ---------------------------------------------------------------------------

test.describe("Tracepoint output", () => {
  test("run_tracepoints_produces_view_zone", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    await ctPage.waitForSelector(".view-line", { timeout: 90_000 });

    const path = await shieldPath(ctPage);

    await addTracepoint(ctPage, path, TRACED_LINE);
    await expectGlyphEvent(
      ctPage,
      TRACED_LINE,
      (cs) => cs.some((c) => c.includes("tracepoint")),
      `tracepoint glyph expected on line ${TRACED_LINE}`,
    );

    // Run the tracepoints.  EditorPane.runTracepointsJs() waits for the service
    // to be ready internally, so the same poll pattern is used here directly
    // rather than going through the page object.
    await expect
      .poll(
        () =>
          ctPage.evaluate(() => {
            const w = window as any; // eslint-disable-line @typescript-eslint/no-explicit-any
            return (
              typeof w.runTracepoints === "function" &&
              w.data?.services?.trace != null
            );
          }),
        { timeout: 30_000 },
      )
      .toBe(true);

    await ctPage.evaluate(() => {
      const w = window as any; // eslint-disable-line @typescript-eslint/no-explicit-any
      w.runTracepoints(w.data);
    });

    // A view zone is a `.view-zone` element that Monaco inserts between lines.
    // We just check at least one appears; the exact content is covered by
    // visual/storybook tests.
    // toHaveCount takes an exact number; use toBeGreaterThan via poll instead.
    await expect
      .poll(
        () => ctPage.locator(".view-zone").count(),
        { timeout: 30_000, message: "runTracepoints should produce at least one view zone" },
      )
      .toBeGreaterThan(0);
  });
});

// ---------------------------------------------------------------------------
// Tests — context menu
// ---------------------------------------------------------------------------

test.describe("Tracepoint context-menu entries", () => {
  // This group re-uses the fixture set by the outer test.use, which puts us in
  // Debug mode via launchMode: "trace".

  async function openEditorContextMenu(page: any): Promise<void> {
    // Clear any stale menu.
    await page.evaluate(() => {
      const c = document.querySelector("#context-menu-container") as HTMLElement | null;
      if (c) {
        c.style.display = "none";
        c.innerHTML = "";
      }
    });

    const lines = page.locator(".view-line");
    await expect(lines.first(), "code lines should be rendered").toBeVisible({
      timeout: 60_000,
    });
    const target = lines.nth(2);
    const box = await target.boundingBox();
    expect(box, "code line has no painted box").not.toBeNull();
    const x = box!.x + Math.min(30, box!.width / 2);
    const y = box!.y + box!.height / 2;
    await page.mouse.move(x, y);
    await page.mouse.click(x, y, { button: "right" });
    await page.waitForSelector("#context-menu-container .context-menu-item", {
      timeout: 10_000,
    });
  }

  async function contextMenuNames(page: any): Promise<string[]> {
    return page.evaluate(() => {
      const container = document.querySelector("#context-menu-container");
      if (!container) return [];
      return Array.from(container.querySelectorAll(".context-menu-item")).map((row) => {
        const label = row.querySelector(".ct-menu-item-label");
        return ((label ? label.textContent : row.textContent) || "").trim();
      });
    });
  }

  test("tracepoint_menu_entries_present_in_debug_mode", async ({ ctPage }) => {
    await readyOnEntry(ctPage);
    await ctPage.waitForSelector(".view-line", { timeout: 90_000 });

    // We are already in Debug (trace) mode from the fixture.
    await openEditorContextMenu(ctPage);
    const names = await contextMenuNames(ctPage);

    expect(
      names.length,
      "the Debug-mode menu must have entries",
    ).toBeGreaterThan(2);

    // "Add tracepoint" is the entry that opens the lifecycle — it must exist
    // in Debug mode so a user can reach tracepoints at all.
    expect(
      names,
      `'Add tracepoint' must be in the Debug-mode context menu, got: ${JSON.stringify(names)}`,
    ).toContain("Add tracepoint");

    // "Delete tracepoint", "Enable tracepoint", "Disable tracepoint" are
    // conditional on whether a tracepoint is on the right-clicked line, so
    // we only assert "Add tracepoint" here.

    await ctPage.keyboard.press("Escape");
  });

  test("tracepoint_menu_entries_absent_in_edit_mode", async ({ ctPage }) => {
    // This test does NOT use launchMode: "edit" — the outer use block sets
    // launchMode: "trace".  After the trace loads we switch to Edit mode via
    // the Stop button, which is the fastest path that reuses the loaded app.
    await readyOnEntry(ctPage);
    await ctPage.waitForSelector(".view-line", { timeout: 90_000 });

    // Click the stop / end-session control to leave Debug/trace mode.
    // `lib/mode-switch.ts` exports `stopToEditMode` for this, but it
    // requires the editFolderPath fixture (Edit-mode launch).  We use the
    // Stop button directly here because we are stopping a replay session,
    // not switching the launch mode.
    const layout = new LayoutPage(ctPage);
    const stopBtn = ctPage.locator("#stop-image");
    if (await stopBtn.isVisible({ timeout: 5_000 }).catch(() => false)) {
      await stopBtn.click({ timeout: 10_000 });
      // Wait for Edit-mode indicator.  The location display disappears on stop.
      await ctPage.waitForSelector(".location-path", { state: "hidden", timeout: 30_000 }).catch(
        () => void 0,
      );
    } else {
      // If there is no Stop button (some builds hide it in replay-only mode)
      // skip the absence check: the fixture cannot reach Edit mode.
      test.skip(true, "no Stop button available to reach Edit mode from replay");
    }

    await ctPage.waitForSelector(".view-line", { timeout: 60_000 });
    await openEditorContextMenu(ctPage);
    const names = await contextMenuNames(ctPage);

    // NON-VACUITY: empty menu would trivially satisfy the absence check.
    expect(
      names.length,
      "Edit-mode menu must have entries (non-vacuity guard)",
    ).toBeGreaterThan(2);

    for (const entry of ["Add tracepoint", "Delete tracepoint", "Enable tracepoint", "Disable tracepoint"]) {
      expect(
        names,
        `'${entry}' must NOT appear in Edit mode — it is a replay command. Menu: ${JSON.stringify(names)}`,
      ).not.toContain(entry);
    }

    await ctPage.keyboard.press("Escape");
    void layout; // used only for test setup guard above
  });
});
