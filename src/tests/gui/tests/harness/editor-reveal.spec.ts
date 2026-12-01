/**
 * Self-test for `lib/editor-reveal.ts`: a helper that brings a row on screen
 * before acting must not move a view that already shows it.
 *
 * The defect it pins (`PLAT35-PD4`): the glyph and text-position helpers
 * revealed their target with `revealLineInCenterIfOutsideViewport`
 * unconditionally, and that reveal's five lines of context re-centred the
 * editor on a row that was already on screen near an edge. The
 * `breakpoint-editor` capture's glyph press moved the stop line under the
 * editor's bottom edge that way.
 *
 * WHY A STAND-IN EDITOR. What is under test is the helper's decision, whether
 * to touch the view at all. The stand-in has the four members the helper reads
 * and records every reveal; its geometry is the desktop's (22 px rows, an
 * editor 798 px tall, scrolled to 547 px, as `breakpoint-editor` was before the
 * press). The capture lane's real-app case ("the stop line is on screen") is
 * the end-to-end check.
 *
 * Pure functions only — no Electron, no app.
 */

import { test, expect } from "@playwright/test";
import {
  type RevealableEditor,
  revealRowIfHidden,
  revealRowIfHiddenSource,
} from "../../lib/editor-reveal";

const LineHeight = 22;

class StandIn implements RevealableEditor {
  scrollTop = 547;
  reveals: number[] = [];
  getTopForLineNumber(line: number): number { return (line - 1) * LineHeight; }
  getScrollTop(): number { return this.scrollTop; }
  getLayoutInfo(): { height: number } { return { height: 798 }; }
  revealLineInCenterIfOutsideViewport(line: number): void {
    this.reveals.push(line);
    // Monaco's centring, padding aside: the line's top at the view's middle.
    this.scrollTop = Math.max(0, this.getTopForLineNumber(line) - 399);
  }
}

// Rows 26 .. 61 are wholly on screen at scrollTop 547 (26's top is 550).
test("a fully visible row leaves the scroll position unchanged", () => {
  for (const line of [26, 27, 44, 61]) {
    const e = new StandIn();
    expect(revealRowIfHidden(e, line, LineHeight), `line ${line}`).toBe(false);
    expect(e.scrollTop, `line ${line}`).toBe(547);
    expect(e.reveals, `line ${line}`).toEqual([]);
  }
});

test("a row cut by the top or bottom edge, or off screen, is revealed", () => {
  for (const line of [1, 25, 62, 100]) {
    const e = new StandIn();
    expect(revealRowIfHidden(e, line, LineHeight), `line ${line}`).toBe(true);
    expect(e.reveals, `line ${line}`).toEqual([line]);
  }
});

test("the page-side copy is the same function", () => {
  // What `glyphCentre` and the differential helpers run inside the page.
  const fromSource = new Function(`return (${revealRowIfHiddenSource})`)();
  const visible = new StandIn();
  expect(fromSource(visible, 44, LineHeight)).toBe(false);
  expect(visible.scrollTop).toBe(547);
  const hidden = new StandIn();
  expect(fromSource(hidden, 100, LineHeight)).toBe(true);
  expect(hidden.reveals).toEqual([100]);
});
