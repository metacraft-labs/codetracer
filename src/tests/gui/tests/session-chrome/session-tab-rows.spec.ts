/**
 * CTF-M3 slice 4e in the desktop app: the caption strip's tabs spill onto
 * rows above the caption bar when the line has no room for them
 * (ACI-AREQ9 and ACI-AREQ10, through the shared fit
 * `sessions_bar_fit.captionStripFitInput`, as GPUI and the terminal place
 * them).
 *
 * The app is launched on a recording with a real Agent Harbor server, and
 * the suite opens twenty of its sessions as tabs, so the strip holds
 * twenty-one. Then, at window widths the suite sets through the main process,
 * it checks what the window shows:
 *   - the tabs are on the line or on the rows, never both;
 *   - on the rows every tab is 10em, every row is the sessions bar's 28px,
 *     and every full row ends 4px from the window's right edge;
 *   - each tab on a row, and the chip, starts where the shared fit puts it
 *     (the row's `data-row-start`, then 10em and the 6px gap per tab), as
 *     GPUI draws it: the chip is the fit's 48px, with its 12px after it;
 *   - the rows band is `rowsBandPx(rows)` tall (the `--session-tab-rows-height`
 *     the caption bar's height takes in), and the bar sits under it;
 *   - at most three rows, the last ending in the `+N` chip; a press on the
 *     chip opens the strip's tab menu, and choosing a tab there shows it.
 *
 * No mocks: the server is nim-agent-harbor's real-server launcher
 * (`../../lib/agent-harbor-real-server`), started per worker and stopped with
 * it; its sessions are probe tasks the launcher creates. Without the
 * launcher the suite fails, never skips.
 */
import { expect, test as base } from "../../lib/fixtures";
import { startRealServer, type RealServer } from "../../lib/agent-harbor-real-server";
import type { ElectronApplication, Page } from "playwright";

const ApiKey = "codetracer-gui-session-tab-rows-key";
const Sessions = 20;

const test = base.extend<{ server: RealServer }>({
  server: async ({}, use) => {
    const server = await startRealServer(ApiKey);
    for (let i = 0; i < Sessions; i++) {
      await server.create(`Caption strip rows probe ${i + 1}`);
    }
    await use(server);
    await server.stop();
  },
});

const item = ".session-tab-agent-harbor";
const menuItem = "#context-menu-container .context-menu-item";
const rowsHost = "#session-tab-rows";
const row = "#session-tab-rows .session-tab-row";
const bar = "#session-tab-bar";

// The shared geometry (`sessions_bar_fit.nim`): a row is 28px, the band is
// padded by 4px above and below, and a row ends 4px from the window's edge.
const RowPx = 28;
const RowsPadPx = 4;
const RowInsetPx = 4;
// The caption strip's tab on a row and the gap after it, and the chip and the
// room after it, as the fit counts them (`CaptionStripPx`, `SessionsBarChipPx`,
// `SessionsBarChipGapPx`).
const RowTabPx = 160;
const TabGapPx = 6;
const ChipPx = 48;
const ChipGapPx = 12;
const rowsBandPx = (rows: number) => (rows <= 0 ? 0 : rows * RowPx + 2 * RowsPadPx);

/** Sets the window's content width through the main process. */
async function resize(app: ElectronApplication | null, page: Page, width: number) {
  expect(app, "the window must be sized through the main process").not.toBeNull();
  const win = await app!.browserWindow(page);
  const height = await page.evaluate(() => window.innerHeight);
  await win.evaluate((w, s) => {
    const bw = w as unknown as {
      setResizable: (b: boolean) => void;
      unmaximize: () => void;
      setFullScreen: (b: boolean) => void;
      setContentSize: (a: number, b: number) => void;
    };
    bw.setResizable(true);
    bw.setFullScreen(false);
    bw.unmaximize();
    bw.setContentSize(s.width, s.height);
  }, { width, height });
  // Within 2px: the content size and `innerWidth` round apart (2401 for
  // 2400 measured); every check below reads the width the window has.
  await expect
    .poll(async () => Math.abs((await page.evaluate(() => window.innerWidth)) - width), { timeout: 20_000 })
    .toBeLessThanOrEqual(2);
}

type StripState = {
  width: number;
  lineTabs: number;
  rows: {
    right: number;
    height: number;
    tabs: number[];
    chip: boolean;
    left: number;
    start: number | null;
    tabLefts: number[];
    chipBox: { left: number; width: number } | null;
  }[];
  bandVar: string;
  hostHeight: number;
  barTop: number;
  add: { left: number; right: number; barLeft: number; barRight: number } | null;
};

/** What the strip shows: the tabs on the line, and each row's geometry. */
async function stripState(page: Page): Promise<StripState> {
  return await page.evaluate(([rowSel, barSel, hostSel]) => {
    const rows = [...document.querySelectorAll(rowSel)].map((r) => {
      const box = r.getBoundingClientRect();
      const tabBoxes = [...r.querySelectorAll(".session-tab")].map((t) => t.getBoundingClientRect());
      const kids = [...r.children];
      const last = kids[kids.length - 1];
      const chip = last !== undefined && last.classList.contains("session-tab-overflow");
      const startAttr = r.getAttribute("data-row-start");
      // The row's box spans the window; its last child is where it ends.
      return {
        right: last !== undefined ? last.getBoundingClientRect().right : box.left,
        height: box.height,
        tabs: tabBoxes.map((t) => t.width),
        chip,
        left: box.left,
        start: startAttr === null ? null : Number(startAttr),
        tabLefts: tabBoxes.map((t) => t.left),
        chipBox: chip ? { left: last.getBoundingClientRect().left, width: last.getBoundingClientRect().width } : null,
      };
    });
    const host = document.querySelector(hostSel) as HTMLElement | null;
    const barEl = document.querySelector(barSel) as HTMLElement | null;
    return {
      width: window.innerWidth,
      lineTabs: barEl ? barEl.querySelectorAll(":scope > .session-tab").length : -1,
      rows,
      bandVar: getComputedStyle(document.documentElement).getPropertyValue("--session-tab-rows-height").trim(),
      hostHeight: host ? host.getBoundingClientRect().height : -1,
      barTop: barEl ? barEl.getBoundingClientRect().top : -1,
      add: (() => {
        const add = barEl?.querySelector(":scope > .session-tab-add") as HTMLElement | null;
        if (!barEl || !add) return null;
        const a = add.getBoundingClientRect(), bb = barEl.getBoundingClientRect();
        return { left: a.left, right: a.right, barLeft: bb.left, barRight: bb.right };
      })(),
    };
  }, [row, bar, rowsHost] as const);
}

/**
 * Whether the rows drawn are the fit's for the window's present width: each
 * row's fit start (`data-row-start`) plus what the fit puts on it (its tabs,
 * the gaps between them, and on the chip's row the gap, the chip and the
 * room after it) spans this width's row. After a resize the strip redraws
 * on the next frame, so a check that reads the DOM first would read the rows
 * of the width before. With no rows there is nothing to wait for.
 */
function drawnForWidth(s: StripState): boolean {
  const rowWidth = s.width - 2 * RowInsetPx;
  return s.rows.every((r) => {
    if (r.start === null) return false;
    const n = r.tabs.length;
    const used = n * RowTabPx + Math.max(0, n - 1) * TabGapPx + (r.chip ? TabGapPx + ChipPx + ChipGapPx : 0);
    return Math.abs(r.start + used - rowWidth) <= 2;
  });
}

/** Waits for the strip to be drawn for the window's present width. */
async function settled(page: Page, label: string): Promise<StripState> {
  await expect
    .poll(async () => drawnForWidth(await stripState(page)), { message: `${label}: the rows drawn for this width`, timeout: 20_000 })
    .toBe(true);
  return await stripState(page);
}

/** Every rule the strip keeps at any width. */
function checkStrip(s: StripState, label: string) {
  const onRows = s.rows.reduce((n, r) => n + r.tabs.length, 0);
  // On the line or on the rows, never both.
  expect(s.lineTabs === 0 || onRows === 0, `${label}: tabs on the line and on rows`).toBe(true);
  expect(s.rows.length, `${label}: at most three rows`).toBeLessThanOrEqual(3);
  expect(s.bandVar, `${label}: the rows band's height`).toBe(`${rowsBandPx(s.rows.length)}px`);
  // The "+" stays on the line, whole, at every width (ACI-AREQ10): the bar
  // clips what does not fit after it, never the "+" itself.
  expect(s.add, `${label}: the "+" is on the line`).not.toBeNull();
  expect(s.add!.left, `${label}: the "+" is not cut at the bar's start`).toBeGreaterThanOrEqual(s.add!.barLeft - 0.5);
  expect(s.add!.right, `${label}: the "+" is not cut at the bar's end`).toBeLessThanOrEqual(s.add!.barRight + 0.5);
  if (s.rows.length === 0) return;
  expect(Math.round(s.hostHeight), `${label}: the band is drawn at its height`).toBe(rowsBandPx(s.rows.length));
  expect(s.barTop, `${label}: the bar sits under the band`).toBeGreaterThanOrEqual(rowsBandPx(s.rows.length) - 1);
  const em = 16;
  s.rows.forEach((r, k) => {
    expect(Math.round(r.height), `${label}: row ${k} is the sessions bar's row`).toBe(RowPx);
    for (const w of r.tabs) expect(Math.round(w), `${label}: a tab on row ${k} is 10em`).toBe(10 * em);
    // Where the fit starts the row (GPUI draws its tabs there): each tab
    // within 2px of it, 10em and the gap apart, and the chip after the last.
    expect(r.start, `${label}: row ${k} carries the fit's start`).not.toBeNull();
    const at = (j: number) => r.left + r.start! + j * (RowTabPx + TabGapPx);
    r.tabLefts.forEach((x, j) =>
      expect(Math.abs(x - at(j)), `${label}: row ${k} tab ${j} at the fit's x (${x} vs ${at(j)})`).toBeLessThanOrEqual(2));
    if (r.chipBox) {
      expect(Math.abs(r.chipBox.left - at(r.tabs.length)),
        `${label}: row ${k}'s chip at the fit's x (${r.chipBox.left} vs ${at(r.tabs.length)})`).toBeLessThanOrEqual(2);
      expect(Math.round(r.chipBox.width), `${label}: row ${k}'s chip is the fit's ${ChipPx}px`).toBe(ChipPx);
      expect(Math.round(r.right), `${label}: row ${k}'s chip keeps the fit's ${ChipGapPx}px after it`)
        .toBe(s.width - RowInsetPx - ChipGapPx);
    }
    // Every row is right-aligned within the window's insets: its last tab
    // ends at the inset; the chip keeps its own margin before it.
    if (r.chip) expect(Math.round(r.right), `${label}: row ${k}'s chip within the inset`).toBeLessThanOrEqual(s.width - RowInsetPx);
    else expect(Math.round(r.right), `${label}: row ${k} ends ${RowInsetPx}px from the edge`).toBe(s.width - RowInsetPx);
  });
  s.rows.slice(0, -1).forEach((r, k) => expect(r.chip, `${label}: only the last row has the chip (row ${k})`).toBe(false));
}

test.describe("CTF-M3 4e: the caption strip's tabs spill onto rows above the bar", () => {
  test.use({ sourcePath: "py_console_logs/main.py", launchMode: "trace", deploymentMode: "electron" });
  test.use({
    launchEnv: async ({ server }, use) =>
      use({
        CODETRACER_AGENT_HARBOR_URL: server.url,
        CODETRACER_AGENT_HARBOR_API_KEY: server.key,
      }),
  });

  test("the line or the rows, rows of 10em tabs, the chip and its menu", async ({ ctPage, electronApp }, testInfo) => {
    test.setTimeout(420_000);
    await expect(ctPage.locator(item)).toHaveText(`${Sessions} Agent Harbor sessions`, { timeout: 60_000 });
    // Each session opened as its tab: the list's first entry, twenty times.
    for (let i = 0; i < Sessions; i++) {
      await ctPage.locator(item).click();
      await expect(ctPage.locator(menuItem).first()).toBeVisible();
      await ctPage.locator(menuItem).first().click();
      await expect(ctPage.locator(".session-tab.agent-harbor-session")).toHaveCount(i + 1, { timeout: 30_000 });
    }

    // Wide: whatever the fit chose, the strip keeps its rules.
    await resize(electronApp, ctPage, 2400);
    checkStrip(await settled(ctPage, "2400px"), "2400px");
    await ctPage.screenshot({ path: testInfo.outputPath("1-wide.png") });

    // Narrower: the tabs leave the line for rows, under three of them.
    await resize(electronApp, ctPage, 1200);
    await expect.poll(async () => (await stripState(ctPage)).rows.length).toBeGreaterThan(0);
    const rows = await settled(ctPage, "1200px");
    checkStrip(rows, "1200px");
    expect(rows.lineTabs).toBe(0);
    await ctPage.screenshot({ path: testInfo.outputPath("2-rows.png") });

    // Narrowest: three rows, the last ending in the +N chip. The desktop
    // window is never narrower than 1050px (`MinWindowWidth`); at 1060px a
    // row holds six 10em tabs, so twenty-one tabs overflow three rows.
    await resize(electronApp, ctPage, 1060);
    // At 1200px the strip already has three rows (of seven), so wait for this
    // width's own layout: three rows of six, the last ending in the chip.
    await expect
      .poll(async () => {
        const s = await stripState(ctPage);
        return s.rows.length === 3 && s.rows[2].chip;
      }, { timeout: 20_000 })
      .toBe(true);
    const full = await settled(ctPage, "1060px");
    checkStrip(full, "1060px");
    expect(full.rows[2].chip, "the last row ends in the chip").toBe(true);
    await ctPage.screenshot({ path: testInfo.outputPath("3-chip.png") });

    // The chip opens the strip's tab menu; choosing a tab there shows it.
    await ctPage.locator(`${row} .session-tab-overflow`).click();
    await expect(ctPage.locator(`${bar}.overflow-open .session-tab-overflow-menu`)).toBeVisible();
    const entries = ctPage.locator(`${bar} .session-tab-overflow-item`);
    await expect(entries).toHaveCount(Sessions + 1);
    await ctPage.screenshot({ path: testInfo.outputPath("4-menu.png") });
    const chosen = Sessions; // the last tab, which the chip hides at this width
    await entries.nth(chosen).click();
    await expect(entries.nth(chosen)).toHaveClass(/\bactive\b/);
    await expect.poll(async () => ctPage.evaluate(() =>
      [...document.querySelectorAll("#session-tab-rows .session-tab.active")].length)).toBe(1);
  });
});
