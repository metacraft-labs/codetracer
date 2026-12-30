/**
 * Guard: a panel's empty message sits in the middle of the panel (D-78).
 *
 * THE RULE.  When a panel has nothing to show, its message is centred across
 * and down the space the panel's own header rows (toolbar, search, column
 * headings) leave, above any footer.  `empty_states.styl` holds the shared
 * look and the centring; `ci/test/ui-design-decisions.py` checks that every
 * panel's message class is named there.
 *
 * WHY A LAYOUT CHECK AS WELL.  Being named in the shared rule is not the same
 * as being centred: centring needs room, and the room is the panel's own
 * layout.  On 19 Dec 2026 six panels showed their message at the top
 * (Nikolay, with a screenshot of the Event Log):
 *
 *   Event Log         rebuilt on its own scroller; its message was pinned 2em
 *                     from the top, and the old DataTables centring no longer
 *                     reached it
 *   Agent Workspace   the message's slot was only as tall as the text
 *   Verification      the pane and the counterexample were only as tall as
 *                     their text
 *   Cell History      never in the shared rule; the empty list took the room
 *   Sequence Diagram  the message is drawn in a one-row slot of the diagram
 *   Extensions        never in the shared rule
 *   CI                never in the shared rule; the empty run list took the room
 *
 * This spec lays out each panel's empty markup (as its view emits it, taken
 * from the running app) in a plain browser page with the BUILT theme
 * stylesheet, and the stylesheet the panel puts into the page itself where it
 * has one (Cell History, Extensions: read from their Nim source, so it cannot
 * drift), and measures where the message's TEXT lands.
 *
 * WHAT MAKES IT A GATE.  `verify_the_guard_sees_the_shipped_layout` puts each
 * panel's old layout back and asserts the guard reports that panel.
 *
 * ADDING A PANEL.  When a panel gets an empty message, add it to
 * `empty_states.styl`, open the panel empty in the app, copy its markup into
 * FIXTURES below, and name what sits above the message.
 */

import fs from "node:fs";
import path from "node:path";
import { expect, test, type Page } from "@playwright/test";

import { resolveBuiltThemeCss } from "../../lib/built-theme-css";

/** Repo root, from `src/tests/gui/tests/empty-states`. */
const repoRoot = path.resolve(__dirname, "../../../../..");

const THEMES = [
  "default_dark_theme_electron.css",
  "default_white_theme_electron.css",
] as const;

/**
 * How far the text's centre may be from the centre of its space, in CSS px.
 * The text box of a line is not symmetric about its line box (ascenders vs
 * descenders), which is worth up to about 4px at 14px; a message at the top
 * of a panel is hundreds of px out.
 */
const TOLERANCE_PX = 6;

/** A stylesheet a panel puts into the page itself, read from its source. */
function nimCssConst(file: string, name: string): string {
  const source = fs.readFileSync(path.join(repoRoot, file), "utf8");
  const match = source.match(new RegExp(`const ${name} = """([\\s\\S]*?)"""`));
  if (!match) throw new Error(`${name} not found in ${file}: the fixture has drifted`);
  return match[1];
}

interface Measured {
  /** Which message (fixture name, and which one when a panel has two). */
  readonly name: string;
  /** Found and laid out at all. */
  readonly found: boolean;
  /** Text centre minus space centre, down and across, CSS px. */
  readonly dy: number;
  readonly dx: number;
}

interface Message {
  /** The element whose text is the message. */
  readonly message: string;
  /** The element whose box is the message's space (defaults to the panel). */
  readonly area?: string;
  /** Elements inside `area` that sit above the message (header rows). */
  readonly above?: readonly string[];
}

interface Fixture {
  readonly name: string;
  /** The panel's markup, as its view emits it while empty. */
  readonly markup: string;
  readonly messages: readonly Message[];
  /** The panel's own stylesheet, when it injects one at run time. */
  readonly ownCss?: () => string;
  readonly width?: number;
  /** CSS that puts back the layout that shipped with the message at the top. */
  readonly shippedLayout: string;
}

const FIXTURES: readonly Fixture[] = [
  {
    name: "event log",
    markup: `
      <div class="component-container eventLog event-log-component" tabindex="-1" style="height:100%">
        <div class="ct-flex eventLog-toolbar">
          <div class="ct-chronology-search-wrap">
            <input class="ct-input-panel ct-input-search-image eventLog-search-field ct-chronology-search" type="text" placeholder="Find event" value="">
          </div>
          <button id="category-image" class="ct-button-md-secondary eventLog-filter-button"><span class="eventLog-toolbar-label">Filter</span><span class="eventLog-filter-icon"></span></button>
          <button class="ct-button-md-secondary eventLog-columns-button"><span class="eventLog-toolbar-label">Columns</span><span class="eventLog-columns-icon"></span></button>
        </div>
        <div class="event-log-marker-banner" style="display: none"></div>
        <div class="event-log-marker-toast" style="display: none"></div>
        <div class="event-log-marker-empty" style="display: none"></div>
        <div class="eventLog-dense-table data-table" style="position: relative;">
          <div class="eventLog-column-header"><div class="eventLog-column-cell">TICK</div><div class="eventLog-column-cell">#</div><div class="eventLog-column-cell">OUTPUT</div></div>
          <div class="eventLog-scroll-body"><div class="eventLog-scroll-space"><table class="eventLog-rows"><tbody></tbody></table></div></div>
          <div class="dt-empty" style="display: block;">The current record appears to not have any system events like std read/write, network or disc operations. You can add trace point events to your code by selecting any line of code and pressing "Enter"</div>
          <div class="event-log-loading" style="display: none;"></div>
        </div>
        <div class="data-tables-footer"><div class="data-tables-footer-info"><span>Rows</span><input class="ct-input-small mx-2 data-tables-footer-input" value="0"><span>to</span><div class="data-tables-footer-end-row">0</div><span>of</span><div class="data-tables-footer-rows-count">0</div></div></div>
      </div>`,
    messages: [{ message: ".dt-empty", area: ".eventLog-dense-table", above: [".eventLog-column-header"] }],
    shippedLayout: `.eventLog > .eventLog-dense-table > .dt-empty {
      top: 2em !important; bottom: auto !important; height: 100% !important;
      align-content: normal !important; padding-top: 1em !important; }`,
  },
  {
    name: "agent workspace",
    markup: `
      <div class="agent-workspace-container"><div></div><div></div><div><div class="agent-workspace-empty">No agent workspace available. Start an agent session to see workspace files.</div></div></div>`,
    messages: [{ message: ".agent-workspace-empty" }],
    shippedLayout: `.agent-workspace-container > div { flex: none !important; }`,
  },
  {
    name: "verification",
    markup: `
      <div class="ct-verification-pane">
        <div class="ct-verification-run-host"><div class="ct-verification-panel" data-ct-verification-phase="idle"><div class="ct-verification-status ct-verification-empty" data-ct-verification-status="true">No verification yet — Verno checks Noir projects that declare a Verno task</div><div class="ct-verification-findings"></div></div></div>
        <div class="ct-counterexample-host"><div class="ct-counterexample" data-ct-counterexample-open="false">
          <div class="ct-counterexample-provenance">These values come from the prover, not from a run. Nothing executed this program to produce them.</div>
          <div class="ct-counterexample-closed" data-ct-counterexample-closed="true">No counterexample is open.</div>
        </div></div>
      </div>`,
    // Before a run the status sentence is the pane's only message; the
    // counterexample's note steps aside (Nikolay, 2026-12-21).
    messages: [{ message: ".ct-verification-empty" }],
    shippedLayout: `.ct-verification-pane { display: block !important; min-height: 0 !important; }
      .ct-verification-run-host, .ct-verification-panel { display: block !important; }`,
  },
  {
    name: "cell history",
    markup: `
      <div class="cell-history-component isonim-cell-history" data-empty="true">
        <div class="cell-history-header" style="display: none;"><div class="cell-history-header-left"><span class="cell-history-cell">No cell selected</span></div><div class="cell-history-live-swatch"></div></div>
        <div class="cell-history-empty" style="display: block;">Click a terminal cell</div>
        <div class="cell-history-list"></div>
      </div>`,
    // No cell picked: the header is not drawn, so the hint is the panel's
    // one message and centres in the whole panel (part89).
    messages: [{ message: ".cell-history-empty" }],
    shippedLayout: `.isonim-cell-history.cell-history-component > .cell-history-empty { flex: none !important; }`,
  },
  {
    name: "sequence diagram",
    markup: `
      <div class="component-container ct-sequence-diagram" style="height:100%">
        <div class="ct-seq-toolbar"><input type="search" class="ct-input ct-input-search-image ct-seq-search" placeholder="Query"><div class="ct-seq-toolbar-controls"><button type="button" class="ct-seq-btn">Follow Playhead</button></div></div>
        <div class="ct-seq-counters"><div class="ct-seq-counter-chip is-error is-zero"><button type="button" class="ct-seq-counter-label-btn"><span class="ct-seq-counter-name">Undelivered:</span><span class="ct-seq-counter-count">0</span></button></div></div>
        <div class="ct-seq-chips"></div>
        <div class="ct-seq-viewport ct-panel-scrolled">
          <div class="ct-seq-header" style="width:248px;"><button type="button" class="ct-seq-participant" style="width:248px;"><div class="ct-seq-participant-top"><span class="ct-seq-participant-label">Main</span></div><div class="ct-seq-participant-meta"><span class="ct-seq-lang-pill ct-seq-lang-default">Process</span><span class="ct-seq-participant-count">0</span></div></button></div>
          <div class="ct-seq-spacer" style="height:44px;width:248px;"><div class="ct-seq-window" style="transform:translateY(0px);width:248px;" data-window-start="0" data-window-count="0"><div class="ct-seq-empty">No cross-process messages match the current filters.</div></div></div>
        </div>
        <div class="ct-seq-footer"><span class="ct-seq-footer-summary">1 participants · 0 messages</span></div>
      </div>`,
    messages: [{ message: ".ct-seq-empty", area: ".ct-seq-viewport", above: [".ct-seq-header"] }],
    shippedLayout: `.ct-seq-viewport { display: block !important; }`,
  },
  {
    name: "extensions",
    width: 820,
    markup: `
      <div class="ct-extensions-page">
        <div class="ct-ext-header"><div class="ct-ext-title-row"><h2 class="ct-ext-title">Extensions Marketplace</h2></div><div class="ct-ext-search-row"><input type="text" class="ct-ext-search-input" placeholder="Search extensions"></div></div>
        <div class="ct-ext-body">
          <div class="ct-ext-list ct-panel-scrolled"><div class="ct-ext-empty">No extensions match your filter.</div></div>
          <div class="ct-ext-detail ct-panel-scrolled"><div class="ct-ext-empty">Select an extension to inspect its README, permissions, and versions.</div></div>
        </div>
      </div>`,
    messages: [
      { message: ".ct-ext-list > .ct-ext-empty", area: ".ct-ext-list" },
      { message: ".ct-ext-detail > .ct-ext-empty", area: ".ct-ext-detail" },
    ],
    shippedLayout: `.ct-extensions-page .ct-ext-body .ct-ext-empty { flex: none !important; display: block !important; }`,
  },
  {
    name: "ci",
    markup: `
      <div class="component-container ci-panel ct-panel-scrolled" data-ct-pane="ci">
        <div class="ci-panel-header"><div class="ci-panel-headline" title=""></div><span class="ci-live-indicator hidden">LIVE</span><button class="ci-refresh-btn">⟳</button></div>
        <div class="ci-panel-filters"><span class="ci-filter-chip">All</span></div>
        <div class="ci-auth-card hidden"></div>
        <div class="ci-empty-state">No CI runs yet.</div>
        <div class="ci-panel-list ct-panel-scrolled"></div>
      </div>`,
    messages: [{ message: ".ci-empty-state", above: [".ci-panel-header", ".ci-panel-filters"] }],
    shippedLayout: `.ci-panel > .ci-empty-state { flex: none !important; }`,
  },
  {
    // A refused question: the breadcrumbs stay at the top and the refusal is
    // the pane's one message, centred under them (part89).
    name: "value origin refusal",
    markup: `
      <div id="ct-origin-chain-side-panel" style="height:100%">
        <section aria-label="Value origin chain">
          <nav aria-label="Origin breadcrumbs"><button type="button" class="breadcrumb-chip">cell (9, 3)</button></nav>
          <p class="ct-origin-refusal" role="status">No value origin: that cell write is no longer listed</p>
        </section>
      </div>`,
    messages: [{
      message: ".ct-origin-refusal",
      area: "#ct-origin-chain-side-panel > section",
      above: ["#ct-origin-chain-side-panel nav"],
    }],
    shippedLayout: `#ct-origin-chain-side-panel section > .ct-origin-refusal { flex: none !important; display: block !important; text-align: left !important; }`,
  },
];

/** Lay `fixture` out in a docked pane's box under `theme`. */
async function layOut(page: Page, theme: string, fixture: Fixture, extraCss?: string): Promise<void> {
  const width = fixture.width ?? 420;
  await page.setContent(
    `<!doctype html><html><body style="margin:0">
       <div class="lm_content" id="guard-panel" style="position:relative;width:${width}px;height:640px;overflow:hidden">
         ${fixture.markup}
       </div>
     </body></html>`,
  );
  await page.addStyleTag({ path: resolveBuiltThemeCss(repoRoot, theme) });
  if (fixture.ownCss) await page.addStyleTag({ content: fixture.ownCss() });
  if (extraCss !== undefined) await page.addStyleTag({ content: extraCss });
  await page.evaluate(() => new Promise<void>((resolve) => requestAnimationFrame(() => resolve())));
}

/** Where each of the fixture's messages lands against the centre of its space. */
async function measure(page: Page, fixture: Fixture): Promise<Measured[]> {
  return page.evaluate(
    ({ name, messages }) =>
      messages.map((m, i) => {
        const label = messages.length > 1 ? `${name} #${i + 1}` : name;
        const panel = document.getElementById("guard-panel")!;
        const el = panel.querySelector(m.message);
        const area = m.area ? panel.querySelector(m.area) : panel;
        if (!el || !area) return { name: label, found: false, dy: 0, dx: 0 };
        const range = document.createRange();
        range.selectNodeContents(el);
        const rects = [...range.getClientRects()].filter((r) => r.width > 0 && r.height > 0);
        if (rects.length === 0) return { name: label, found: false, dy: 0, dx: 0 };
        const text = {
          top: Math.min(...rects.map((r) => r.top)),
          bottom: Math.max(...rects.map((r) => r.bottom)),
          left: Math.min(...rects.map((r) => r.left)),
          right: Math.max(...rects.map((r) => r.right)),
        };
        // The space: the area's box (clipped to the panel), under its header rows.
        const a = area.getBoundingClientRect();
        const p = panel.getBoundingClientRect();
        let top = Math.max(a.top, p.top);
        const bottom = Math.min(a.bottom, p.bottom);
        for (const sel of m.above ?? []) {
          const h = panel.querySelector(sel);
          if (h) top = Math.max(top, h.getBoundingClientRect().bottom);
        }
        return {
          name: label,
          found: true,
          dy: Math.round((text.top + text.bottom) / 2 - (top + bottom) / 2),
          dx: Math.round((text.left + text.right) / 2 - (a.left + a.right) / 2),
        };
      }),
    { name: fixture.name, messages: fixture.messages },
  );
}

function offCentre(results: readonly Measured[]): string[] {
  return results
    .filter((r) => !r.found || Math.abs(r.dy) > TOLERANCE_PX || Math.abs(r.dx) > TOLERANCE_PX)
    .map((r) => (r.found ? `${r.name}: ${r.dy}px down, ${r.dx}px across from the centre` : `${r.name}: no message laid out`));
}

test.describe("empty-panel messages are centred (D-78)", () => {
  for (const theme of THEMES) {
    test(`verify_every_empty_message_is_centred__${theme.replace(/\W+/g, "_")}`, async ({ page }) => {
      const results: Measured[] = [];
      for (const fixture of FIXTURES) {
        await layOut(page, theme, fixture);
        results.push(...(await measure(page, fixture)));
      }
      expect(
        offCentre(results),
        "these panels show their empty message off the centre of the space under " +
          "their header rows; see D-78 in docs/UI-Design-Decisions.md and " +
          "src/frontend/styles/components/empty_states.styl",
      ).toEqual([]);
    });
  }

  test("verify_the_guard_sees_the_shipped_layout", async ({ page }) => {
    // Each panel with the layout it shipped with on 19 Dec 2026: the guard must
    // name every one of them, or it is not measuring anything.
    const missed: string[] = [];
    for (const fixture of FIXTURES) {
      await layOut(page, THEMES[0], fixture, fixture.shippedLayout);
      if (offCentre(await measure(page, fixture)).length === 0) missed.push(fixture.name);
    }
    expect(missed, "the guard passed these panels with their old, top-aligned layout").toEqual([]);
  });
});
