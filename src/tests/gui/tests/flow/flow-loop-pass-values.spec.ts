/**
 * EVERY VALUE BESIDE A LOOP'S LINE BELONGS TO THE PASS THE USER STANDS IN.
 *
 * `loop_pass_split.py`'s `call_later` holds a statement over several lines
 * inside a `for`. Its passes used to be split there, and the lines after the
 * statement showed the values of an earlier pass. Stopped in the pass with
 * i = 1, the lines must show base = 10, total = 10 and last = 11, never the
 * first pass's last = 1; while stepping through that pass and into the next
 * one, a line shows the current pass's value or nothing.
 *
 * NO MOCKS: the recording is made by the fixture with the real recorder, and
 * the values are read off the real Electron renderer.
 */
import type { Page } from "@playwright/test";
import { test, expect } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";
import { glyphMarksOn, pressGlyph } from "../../lib/glyph-column";
import { retry } from "../../lib/retry-helpers";
import * as path from "node:path";

const SOURCE = path.resolve(
  __dirname,
  "../../../../db-backend/test-programs/python/loop_pass_split.py",
);
const STOP_LINE = 13; // base = i * 10
const LAST_LINE = 18; // last = total + i

test.use({ sourcePath: SOURCE, launchMode: "trace" });
test.setTimeout(300_000);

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

/** Line number -> the texts of the value chips drawn beside it. */
// The test's window is narrow: bring the values into the picture.
const showValues = async (page: Page): Promise<void> => {
  const box = await page.locator(".monaco-editor .view-lines").first().boundingBox();
  if (box === null) throw new Error("no editor");
  await page.mouse.move(box.x + 60, box.y + 200);
  await page.mouse.wheel(520, 0);
  await page.waitForTimeout(500);
};
const chips = (page: Page): Promise<Record<number, string[]>> =>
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

async function continueTo(page: Page, layout: LayoutPage, line: number): Promise<Position> {
  const from = await position(page);
  await layout.clickContinueButton();
  await expect
    .poll(async () => {
      const p = await position(page);
      return p.line === line && p.ticks !== from.ticks;
    }, { timeout: 60_000 })
    .toBe(true);
  return await position(page);
}

test("a multi-line statement in a loop leaves every value in its own pass", async ({ ctPage }, info) => {
  const layout = new LayoutPage(ctPage);
  await layout.waitForBaseComponentsLoaded();
  await pressGlyph(ctPage, STOP_LINE);
  await retry(
    async () => (await glyphMarksOn(ctPage, STOP_LINE)).some((m) => m.includes("breakpoint")),
    { maxAttempts: 60, delayMs: 250 },
  );
  await continueTo(ctPage, layout, STOP_LINE);
  await continueTo(ctPage, layout, STOP_LINE); // the pass with i = 1

  const lastChip = async (): Promise<string> => ((await chips(ctPage))[LAST_LINE] ?? []).join(" | ");
  await expect.poll(lastChip, { timeout: 60_000 }).not.toBe("");
  await ctPage.waitForTimeout(1500);
  const second = await chips(ctPage);
  const loopText = await ctPage.evaluate(() =>
    Array.from(document.querySelectorAll("[class*='flow-loop']"))
      .map((e) => (e.textContent ?? "").replace(/\s+/g, " ").trim())
      .filter((t) => t !== ""),
  );
  console.log(`PASS i=1: ${JSON.stringify(second)}`);
  console.log(`LOOP WIDGETS: ${JSON.stringify([...new Set(loopText)].slice(0, 12))}`);
  await showValues(ctPage);
  await ctPage.screenshot({ path: info.outputPath("pass-1.png") });
  if (process.env.CT_LOOP_TRIAL_DIR) {
    await ctPage.screenshot({ path: path.join(process.env.CT_LOOP_TRIAL_DIR, "pass-1.png") });
  }

  // Step on to the third pass; every reading of `last` names its own pass.
  const readings: string[] = [];
  const shown: Record<string, string[]>[] = [];
  for (let i = 0; i < 14; i++) {
    const before = await position(ctPage);
    await layout.clickNextButton();
    await expect
      .poll(async () => (await position(ctPage)).ticks !== before.ticks, { timeout: 30_000 })
      .toBe(true);
    await ctPage.waitForTimeout(700);
    const p = await position(ctPage);
    const now = (await chips(ctPage)) as Record<string, string[]>;
    shown.push(now);
    readings.push(`line ${p.line} ticks ${p.ticks}: ${JSON.stringify(now)}`);
  }
  console.log(`STEPS:\n${readings.join("\n")}`);
  if (process.env.CT_LOOP_TRIAL_DIR) {
    await showValues(ctPage);
    await ctPage.screenshot({ path: path.join(process.env.CT_LOOP_TRIAL_DIR, "after-steps.png") });
  }

  // What a plain Python run of call_later(4) computes, per round: [base, total, last].
  const after = [[0, 1, 1], [10, 10, 11], [20, 20, 22], [30, 30, 33]];
  const round = (k: number): Record<string, string[]> => {
    const [b0, t0, l0] = after[k - 1], [b1, t1, l1] = after[k];
    return {
      "11": ["total0"],
      "12": [`i${k - 1}=>${k}`, "n4"],
      "13": [`base${b0}=>${b1}`, `i${k}`],
      "14": [`total${t0}`, `total${t0}=>${t1}`],
      "15": [`base${b1}`],
      "16": [`total${t0}`],
      "18": [`last${l0}=>${l1}`, `total${t1}`, `i${k}`],
      "19": ["last33"],
    };
  };
  expect(second, "the round with i = 1").toEqual(round(1));
  const rounds = [1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 3, 3];
  rounds.forEach((k, n) => expect(shown[n], `step ${n + 1}, in the round with i = ${k}`).toEqual(round(k)));
});
