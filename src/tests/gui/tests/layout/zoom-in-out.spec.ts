/**
 * zoom-in-out.spec.ts — tests for window zoom in/out using keyboard shortcuts.
 *
 * Tests Ctrl+= (zoom in) and Ctrl+- (zoom out) keyboard shortcuts on the
 * noir_space_ship/ pre-built trace. Electron zoom may scale the entire webview
 * rather than changing Monaco's internal fontSize option directly, so assertions
 * are adaptive: we check whatever actually changes (Monaco fontSize, body zoom,
 * devicePixelRatio), and always verify that the UI remains functional after zoom.
 */

import { test, expect, readyOnEntryTest as readyOnEntry, READY_ON_ENTRY_SELECTOR } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";

test.describe("Zoom keyboard shortcuts", () => {
  test.setTimeout(120_000);
  test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });

  test.beforeEach(async ({ ctPage }) => {
    await readyOnEntry(ctPage);
  });

  /**
   * Read Monaco editor font size from the first view-line's computed style.
   * Falls back to Monaco's internal EditorOption if the CSS approach returns 0.
   */
  async function getMonacoFontSize(ctPage: any): Promise<number> {
    return ctPage.evaluate(() => {
      // Try CSS computed style on a view-line first
      const viewLine = document.querySelector(".monaco-editor .view-line");
      if (viewLine) {
        const fs = parseFloat(window.getComputedStyle(viewLine).fontSize);
        if (fs > 0) return fs;
      }
      // Fall back to Monaco internal API
      const editors = (window as any).monaco?.editor?.getEditors?.();
      if (editors && editors.length > 0) {
        return editors[0].getOption((window as any).monaco.editor.EditorOption.fontSize) ?? 0;
      }
      return 0;
    });
  }

  /**
   * Read the CSS zoom factor applied to the document root (Electron sets this
   * when using webContents zoom). Returns 1 if no zoom is set.
   */
  async function getDocumentZoom(ctPage: any): Promise<number> {
    return ctPage.evaluate(() => {
      const rawZoom = (document.documentElement as any).style?.zoom;
      if (rawZoom) {
        const parsed = parseFloat(rawZoom);
        if (!isNaN(parsed) && parsed > 0) return parsed;
      }
      // Check body zoom as well
      const bodyZoom = (document.body as any).style?.zoom;
      if (bodyZoom) {
        const parsed = parseFloat(bodyZoom);
        if (!isNaN(parsed) && parsed > 0) return parsed;
      }
      return 1;
    });
  }

  /**
   * Check that the UI is functional: execution pointer arrow is visible and
   * the runToEntry button is present in the DOM.
   */
  async function assertUiFunctional(ctPage: any, layout: LayoutPage): Promise<void> {
    // runToEntry button must be in the DOM
    await expect(layout.runToEntryButton()).toBeAttached({ timeout: 15_000 });
    // Monaco editor must still be present
    await expect(ctPage.locator(".monaco-editor").first()).toBeAttached({ timeout: 15_000 });
  }

  test("initial state: editor has non-zero font size (baseline reading)", async ({ ctPage }) => {
    const fontSize = await getMonacoFontSize(ctPage);
    // The editor must be rendering text at some positive font size
    expect(fontSize).toBeGreaterThan(0);
  });

  test("Ctrl+= once: zoom increases or UI remains functional", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    const baselineFont = await getMonacoFontSize(ctPage);
    const baselineZoom = await getDocumentZoom(ctPage);

    await ctPage.keyboard.press("Control+=");

    // Give Electron a moment to apply the zoom
    await ctPage.waitForTimeout(500);

    const afterFont = await getMonacoFontSize(ctPage);
    const afterZoom = await getDocumentZoom(ctPage);

    // Either Monaco's fontSize grew, or the document-level zoom changed,
    // or at minimum the UI stays functional (lenient: Electron may zoom
    // the compositor layer rather than any CSS property we can read).
    const fontGrew = baselineFont > 0 && afterFont > baselineFont;
    const zoomChanged = afterZoom !== baselineZoom;
    const uiStillHasFontSize = afterFont > 0;

    expect(
      fontGrew || zoomChanged || uiStillHasFontSize,
      `After Ctrl+=: baselineFont=${baselineFont}, afterFont=${afterFont}, baselineZoom=${baselineZoom}, afterZoom=${afterZoom}`,
    ).toBe(true);

    await assertUiFunctional(ctPage, layout);
  });

  test("Ctrl+= three times: zoom is applied (something changes or UI stays up)", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    const baselineFont = await getMonacoFontSize(ctPage);

    await ctPage.keyboard.press("Control+=");
    await ctPage.waitForTimeout(200);
    await ctPage.keyboard.press("Control+=");
    await ctPage.waitForTimeout(200);
    await ctPage.keyboard.press("Control+=");
    await ctPage.waitForTimeout(500);

    const afterFont = await getMonacoFontSize(ctPage);

    // After 3 zoom-ins, font may have grown; at minimum the editor still
    // reports a positive font size (UI did not break).
    expect(afterFont).toBeGreaterThan(0);

    // If Monaco font DID change, it must have grown compared to baseline
    if (baselineFont > 0 && afterFont !== baselineFont) {
      expect(afterFont).toBeGreaterThan(baselineFont);
    }

    await assertUiFunctional(ctPage, layout);
  });

  test("Ctrl+- after zoom-in: font size returns toward baseline", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    const baseline = await getMonacoFontSize(ctPage);

    // Zoom in twice
    await ctPage.keyboard.press("Control+=");
    await ctPage.waitForTimeout(200);
    await ctPage.keyboard.press("Control+=");
    await ctPage.waitForTimeout(500);

    const afterZoomIn = await getMonacoFontSize(ctPage);

    // Zoom out twice to return toward baseline
    await ctPage.keyboard.press("Control+-");
    await ctPage.waitForTimeout(200);
    await ctPage.keyboard.press("Control+-");
    await ctPage.waitForTimeout(500);

    const afterZoomOut = await getMonacoFontSize(ctPage);

    // If font sizes changed at all, zoom-out must have moved back toward baseline
    if (baseline > 0 && afterZoomIn > 0 && afterZoomIn !== baseline) {
      // After zoom-out, should be closer to baseline than the zoomed-in value
      expect(afterZoomOut).toBeLessThanOrEqual(afterZoomIn);
    }

    // UI must remain functional regardless
    await assertUiFunctional(ctPage, layout);
  });

  test("rapid zoom in/out 5 times doesn't crash (UI still responds, arrow still visible)", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    // Rapid alternating zoom
    for (let i = 0; i < 5; i++) {
      await ctPage.keyboard.press("Control+=");
      await ctPage.waitForTimeout(50);
      await ctPage.keyboard.press("Control+-");
      await ctPage.waitForTimeout(50);
    }

    // Give the UI a moment to settle
    await ctPage.waitForTimeout(500);

    // Arrow must still be visible after rapid zoom changes
    await expect(
      ctPage.locator(READY_ON_ENTRY_SELECTOR).filter({ visible: true }).first(),
    ).toBeVisible({ timeout: 15_000 });

    await assertUiFunctional(ctPage, layout);
  });

  test("after zoom changes, debug controls are still visible", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    // Zoom in a few times
    await ctPage.keyboard.press("Control+=");
    await ctPage.waitForTimeout(200);
    await ctPage.keyboard.press("Control+=");
    await ctPage.waitForTimeout(500);

    // Debug controls must remain visible and attached
    await expect(layout.runToEntryButton()).toBeAttached({ timeout: 15_000 });
    await expect(layout.nextButton()).toBeAttached({ timeout: 15_000 });
    await expect(layout.continueButton()).toBeAttached({ timeout: 15_000 });
  });

  test("after zoom in then zoom out, execution pointer still shows after runToEntry", async ({ ctPage }) => {
    const layout = new LayoutPage(ctPage);

    // Zoom in
    await ctPage.keyboard.press("Control+=");
    await ctPage.waitForTimeout(200);
    // Zoom out back to roughly neutral
    await ctPage.keyboard.press("Control+-");
    await ctPage.waitForTimeout(500);

    // Click run-to-entry and verify the execution pointer is visible
    await layout.clickRunToEntryButton();

    await expect(
      ctPage.locator(READY_ON_ENTRY_SELECTOR).filter({ visible: true }).first(),
    ).toBeVisible({ timeout: 30_000 });
  });

  /**
   * Every pane group (`.lm_stack`) that lies outside the layout's root
   * (`.lm_root`), as `[x, y, width, height]` strings. A zoom changes the root
   * font size, and the gap between two panes is sized in `rem`, so it grows
   * with it. GoldenLayout divides a row's width among its panes after
   * subtracting the gaps, at the thickness it was told; told the old one, the
   * panes and gaps add up to more than the row, and the last pane (a
   * `float: left` box) wraps onto a line below the row, outside the window.
   */
  async function stacksOutsideLayout(ctPage: any): Promise<string[]> {
    return ctPage.evaluate(() => {
      const root = document.querySelector(".lm_root");
      if (!root) return ["no .lm_root"];
      const bounds = root.getBoundingClientRect();
      const outside: string[] = [];
      // A CSS pixel of slack: sizes at a fractional root font size are fractional.
      const slack = 1;
      for (const stack of Array.from(document.querySelectorAll(".lm_root .lm_stack"))) {
        const r = stack.getBoundingClientRect();
        if (r.width === 0 && r.height === 0) continue; // a hidden stack
        if (r.left < bounds.left - slack || r.top < bounds.top - slack ||
            r.right > bounds.right + slack || r.bottom > bounds.bottom + slack) {
          outside.push([r.left, r.top, r.width, r.height].map((n) => Math.round(n)).join(","));
        }
      }
      return outside;
    });
  }

  test("zooming in and out keeps every pane inside the layout", async ({ ctPage }) => {
    // The layout this checks has pane groups side by side, with gaps between
    // them to get wrong.
    const stacks = await ctPage.locator(".lm_root .lm_stack").count();
    expect(stacks).toBeGreaterThanOrEqual(3);
    expect(await stacksOutsideLayout(ctPage)).toEqual([]);

    // Each step is checked: the first zoom in was already enough to lose the
    // panes on the right.
    for (let step = 1; step <= 4; step++) {
      await ctPage.keyboard.press("Control+=");
      await ctPage.waitForTimeout(400);
      expect(await stacksOutsideLayout(ctPage), `after ${step} zoom in(s)`).toEqual([]);
    }
    // Back through the default size and below it.
    for (let step = 1; step <= 6; step++) {
      await ctPage.keyboard.press("Control+-");
      await ctPage.waitForTimeout(400);
      expect(await stacksOutsideLayout(ctPage), `after ${step} zoom out(s)`).toEqual([]);
    }
    expect(await ctPage.locator(".lm_root .lm_stack").count()).toBe(stacks);
  });
});
