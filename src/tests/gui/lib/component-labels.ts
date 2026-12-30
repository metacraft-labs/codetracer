/**
 * Utilities for attaching component/feature labels to test failures.
 *
 * Usage:
 *   import { component } from "../lib/component-labels";
 *   import { test, expect } from "../lib/fixtures";
 *
 *   const calltrace = component("CALLTRACE");
 *
 *   // Prefixes failure message with "[CALLTRACE]":
 *   await expect(page.locator(".call-text"), calltrace.label("pane attached")).toBeAttached();
 *
 *   // Wraps a block in a named step (shows in HTML report on failure):
 *   await calltrace.step(test, "step into updates entries", async () => {
 *     await layout.clickStepInButton();
 *     ...
 *   });
 */

export interface ComponentHandle {
  /** Returns a failure message prefixed with "[NAME] description". */
  label(description: string): string;
  /** Wraps fn in a named step visible in the HTML report. */
  step(
    t: { step(title: string, body: () => Promise<unknown>): Promise<unknown> },
    description: string,
    fn: () => Promise<void>,
  ): Promise<void>;
}

/**
 * Creates a handle for a named UI component / feature area.
 * Use an upper-case identifier matching the pane name, e.g.
 * "CALLTRACE", "EVENT-LOG", "DEBUG-CONTROLS", "SCRATCHPAD".
 */
export function component(name: string): ComponentHandle {
  return {
    label(description: string): string {
      return `[${name}] ${description}`;
    },
    async step(
      t: { step(title: string, body: () => Promise<unknown>): Promise<unknown> },
      description: string,
      fn: () => Promise<void>,
    ): Promise<void> {
      await t.step(`[${name}] ${description}`, fn);
    },
  };
}
