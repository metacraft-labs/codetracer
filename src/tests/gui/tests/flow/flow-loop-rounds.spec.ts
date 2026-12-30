/**
 * THE VALUES BESIDE A LOOP'S LINES, IN THE REAL WINDOW: a loop stopped after
 * its end shows its last round, a nested loop that did not run in this round
 * shows nothing, and a Ruby block's lines show the round the user stands in.
 *
 * `flow_loop_rounds_test.rs` holds every line of these programs to the
 * recording through the same functions; this is the same rule where the user
 * reads it, on four of its cases. The expected values are what the programs
 * compute, worked out by hand.
 *
 * NO MOCKS: the fixture records with the real recorder, and the values are
 * read off the real Electron renderer.
 */
import type { Page } from "@playwright/test";
import * as fs from "node:fs";
import * as path from "node:path";
import { test, expect } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { glyphMarksOn, pressGlyph } from "../../lib/glyph-column";
import { retry } from "../../lib/retry-helpers";

const PROGRAMS = path.resolve(__dirname, "../../../../db-backend/test-programs");

interface Case {
  name: string;
  program: string;
  /** The value of the marker `# stop: <marker>` whose line is stopped on. */
  marker: string;
  /** Which arrival at that line the test looks at, from 1. */
  arrival: number;
  /** Lines after the stop line (negative: before it) -> variable -> its value there. */
  shows: Record<number, Record<string, string>>;
  /** The same, for what the line read, before it ran. */
  reads?: Record<number, Record<string, string>>;
  /** Lines that must show nothing. */
  empty: number[];
}

const CASES: Case[] = [
  {
    // for x in [1, 2, 3]: a = x * 10; total += a -- the last round is x = 3.
    name: "after a Python for loop its body shows the last round",
    program: "python/nested_loops.py",
    marker: "after_for",
    arrival: 1,
    shows: { [-2]: { a: "30", x: "3" }, [-1]: { total: "60", a: "30" } },
    empty: [],
  },
  {
    // The second round, x = 2, does not enter `if x % 2 == 1:`.
    name: "a nested Python loop that skipped this round shows nothing",
    program: "python/nested_loops.py",
    marker: "cond_while",
    arrival: 2,
    shows: { 0: { seen: "20", x: "2" }, 6: { total: "31", seen: "20" } },
    empty: [2, 3, 4, 5],
  },
  {
    // 4.times: in the third round i = 2, so 20, 0 + 10 + 20 and twice that.
    name: "a Ruby block's lines show the round the user stands in",
    program: "ruby/block_loops.rb",
    marker: "rb_times",
    arrival: 3,
    shows: { 0: { base: "20", i: "2" }, 1: { total: "30" } },
    empty: [],
  },
  {
    name: "a nested Ruby block that skipped this round shows nothing",
    program: "ruby/nested_loops.rb",
    marker: "cond_block",
    arrival: 2,
    // x = 1 left total at 1 * 100 + 1 * 10.
    shows: { 0: { seen: "20", x: "2" }, 7: { total: "130" } },
    // `seen` belongs to the round, so only what the block's last line read counts.
    reads: { 7: { seen: "20" } },
    empty: [2, 3, 5],
  },
];

interface Position {
  line: number;
  ticks: number;
}

const position = (page: Page): Promise<Position> =>
  page.evaluate(() => {
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    const loc = (window as any).data?.services?.debugger?.location;
    return { line: Number(loc?.line ?? -1), ticks: Number(loc?.rrTicks ?? -1) };
  });

/** Line number -> the texts of the values drawn beside it. */
const values = (page: Page): Promise<Record<number, string[]>> =>
  page.evaluate(() => {
    const out: Record<number, string[]> = {};
    const steps = document.querySelectorAll(
      "[id^='flow-parallel-value-'], [id^='flow-inline-value-'], [id^='flow-multiline-value-']",
    );
    for (const step of Array.from(steps)) {
      const m = /^flow-(?:parallel|inline|multiline)-value-(\d+)/.exec(step.id);
      if (!m) continue;
      const boxes = step.querySelectorAll(
        ".ct-omni-value, .flow-inline-value, .flow-multiline-value",
      );
      for (const box of Array.from(boxes) as HTMLElement[]) {
        const r = box.getBoundingClientRect();
        if (r.width === 0 && r.height === 0) continue;
        (out[Number(m[1])] ??= []).push((box.textContent ?? "").replace(/\s+/g, " ").trim());
      }
    }
    return out;
  });

/** What `name` is beside a line once the line ran: `base0=>20`, `basenil=>20` and `base20` are all 20. */
const valueOf = (shown: string[] | undefined, name: string): string | undefined => {
  const found = (shown ?? []).filter((t) => new RegExp(`^${name}\\W*(-?\\d|nil)`).test(t));
  const last = found.at(-1)?.slice(name.length);
  return last?.split("=>").at(-1)?.replace(/^\W*?(-?\d|nil)/, "$1").trim();
};

for (const c of CASES) {
  test.describe(c.name, () => {
    const source = path.join(PROGRAMS, c.program);
    test.use({ sourcePath: source, launchMode: "trace" });
    test.setTimeout(300_000);

    test("each line shows its own round, or nothing", async ({ ctPage }, info) => {
      const lines = fs.readFileSync(source, "utf8").split("\n");
      const stop = lines.findIndex((l) => new RegExp(`# stop: ${c.marker}(\\s|$)`).test(l)) + 1;
      expect(stop, `the line marked "stop: ${c.marker}"`).toBeGreaterThan(0);

      const layout = new LayoutPage(ctPage);
      await layout.waitForBaseComponentsLoaded();
      await pressGlyph(ctPage, stop);
      await retry(
        async () => (await glyphMarksOn(ctPage, stop)).some((m) => m.includes("breakpoint")),
        { maxAttempts: 60, delayMs: 250 },
      );
      for (let k = 0; k < c.arrival; k++) {
        const from = await position(ctPage);
        await layout.clickContinueButton();
        await expect
          .poll(async () => {
            const p = await position(ctPage);
            return p.line === stop && p.ticks !== from.ticks;
          }, { timeout: 60_000 })
          .toBe(true);
      }

      // Drawn values first, so that "shows nothing" is read off a finished window.
      await expect
        .poll(async () => Object.keys(await values(ctPage)).length, { timeout: 60_000 })
        .toBeGreaterThan(0);
      let shown = await values(ctPage);
      await expect
        .poll(async () => {
          const before = JSON.stringify(shown);
          shown = await values(ctPage);
          return JSON.stringify(shown) === before;
        }, { timeout: 30_000, intervals: [1000] })
        .toBe(true);
      console.log(`${c.marker}, stopped on ${stop}: ${JSON.stringify(shown)}`);
      const folder = process.env.CT_LOOP_TRIAL_DIR;
      // The test's window is narrow: bring the values into the picture.
      const box = await ctPage.locator(".monaco-editor .view-lines").first().boundingBox();
      if (box !== null) {
        await ctPage.mouse.move(box.x + 60, box.y + 200);
        await ctPage.mouse.wheel(420, 0);
        await ctPage.waitForTimeout(500);
      }
      await ctPage.screenshot({
        path: folder
          ? path.join(folder, `${path.extname(source).slice(1)}-${c.marker}.png`)
          : info.outputPath("values.png"),
      });

      for (const [offset, wanted] of Object.entries(c.shows)) {
        const line = stop + Number(offset);
        for (const [name, value] of Object.entries(wanted)) {
          expect(valueOf(shown[line], name), `line ${line}: ${name} in ${shown[line]}`).toBe(value);
        }
      }
      for (const [offset, wanted] of Object.entries(c.reads ?? {})) {
        const line = stop + Number(offset);
        for (const [name, value] of Object.entries(wanted)) {
          const read = (shown[line] ?? []).map((t) => t.split("=>")[0].trim());
          expect(read, `line ${line}: what it read of ${name}`).toContain(`${name}${value}`);
        }
      }
      for (const offset of c.empty) {
        expect(shown[stop + offset] ?? [], `line ${stop + offset} ran in another round`).toEqual([]);
      }
    });
  });
}
