/**
 * Bringing an editor row on screen before a test acts on it, without moving a
 * view that already shows it.
 *
 * THE DEFECT. The helpers that press a glyph or a text position revealed the
 * target with `revealLineInCenterIfOutsideViewport` unconditionally. That
 * reveal keeps five lines of context around the line (sticky scroll's
 * padding), so a row that is on screen but within five rows of an edge counts
 * as "outside" and the editor is re-centred on it. The `breakpoint-editor`
 * capture pressed the glyph of the second drawn row, and that re-centring put
 * the stop line under the editor's bottom edge. The frame was then read as a
 * product defect (`PLAT35-PD4`), when the test had moved the view itself.
 *
 * THE RULE. The view is touched only when the row is not wholly inside the
 * editor's layout box. A row that is fully visible leaves the scroll position
 * exactly as it was.
 *
 * `revealRowIfHidden` runs in the page (inside `page.evaluate`), so it is
 * written to be self-contained: `revealRowIfHiddenSource` is its source, which
 * a page-side callback turns back into the function with `new Function`.
 */

/** The members of a Monaco editor (or the shared editor's facade) it reads. */
export interface RevealableEditor {
  getTopForLineNumber(line: number): number;
  getScrollTop(): number;
  getLayoutInfo(): { height: number };
  revealLineInCenterIfOutsideViewport(line: number): void;
}

/**
 * Reveal `line` only if its row (of `lineHeight` pixels) is not wholly inside
 * the editor's layout box. Returns whether it scrolled.
 */
export function revealRowIfHidden(
  editor: RevealableEditor,
  line: number,
  lineHeight: number,
): boolean {
  const top = editor.getTopForLineNumber(line) - editor.getScrollTop();
  if (top >= 0 && top + lineHeight <= editor.getLayoutInfo().height) {
    return false;
  }
  editor.revealLineInCenterIfOutsideViewport(line);
  return true;
}

/** `revealRowIfHidden`'s source, for `new Function("return (" + src + ")")()`
 * inside `page.evaluate`. */
export const revealRowIfHiddenSource: string = revealRowIfHidden.toString();
