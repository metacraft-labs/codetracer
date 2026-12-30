/**
 * The Event Log's scrollbar scrubber (ct-list-scrubber) moves the view, not the
 * debugger; a press on a row moves the debugger (Scrollbar-Scrubbers.md §3).
 *
 * Uses the noir_space_ship trace which is always available.
 */
import type { Page } from "@playwright/test";
import { test, expect, readyOnEntryTest as readyOnEntry } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(120_000);

const TRACK = '[data-ct-list-scrubber="eventLog"]';
const ROWS = ".eventLog-scroll-body tbody tr.eventLog-row";

test.beforeEach(async ({ ctPage }) => {
  await readyOnEntry(ctPage);
  const eventLogTabs = await new LayoutPage(ctPage).eventLogTabs(true);
  expect(eventLogTabs.length, "the default layout has an event log").toBeGreaterThan(0);
  await eventLogTabs[0].clickTab();
  await expect(ctPage.locator(ROWS).first()).toBeVisible();
  await expect(ctPage.locator(`${TRACK} .ct-list-scrubber-thumb`)).toBeVisible();
});

async function currentTicks(ctPage: Page): Promise<number> {
  const ticks = await ctPage.evaluate(() => {
    const location = (window as any).data?.services?.debugger?.location;
    return location ? Number(location.rrTicks) : null;
  });
  expect(ticks, "the debugger has a position").not.toBeNull();
  expect(Number.isFinite(ticks), "the position is a tick").toBe(true);
  return ticks!;
}

async function box(ctPage: Page, selector: string) {
  const found = await ctPage.locator(selector).boundingBox();
  expect(found, `${selector} is laid out`).not.toBeNull();
  return found!;
}

const viewTop = (ctPage: Page) =>
  ctPage.locator(".eventLog-scroll-body").evaluate((body) => body.scrollTop);

test("dragging the thumb moves the view and leaves the debugger where it is", async ({ ctPage }) => {
  const ticks = await currentTicks(ctPage);
  const top = await viewTop(ctPage);
  const track = await box(ctPage, TRACK);
  const thumb = await box(ctPage, `${TRACK} .ct-list-scrubber-thumb`);
  const x = thumb.x + thumb.width / 2;

  await ctPage.mouse.move(x, thumb.y + thumb.height / 2);
  await ctPage.mouse.down();
  await ctPage.mouse.move(x, track.y + track.height - 5, { steps: 20 });
  await ctPage.mouse.up();

  await expect.poll(() => viewTop(ctPage), { message: "the view moves" }).toBeGreaterThan(top);
  await ctPage.waitForTimeout(1_500);
  expect(await currentTicks(ctPage), "the debugger stays").toBe(ticks);
});

test("a press on the track moves the view and leaves the debugger where it is", async ({ ctPage }) => {
  const ticks = await currentTicks(ctPage);
  const top = await viewTop(ctPage);
  const thumb = await box(ctPage, `${TRACK} .ct-list-scrubber-thumb`);

  // Just below the thumb: the rows there are loaded, so a press could reach one.
  await ctPage.mouse.click(thumb.x + thumb.width / 2, thumb.y + thumb.height + 4);

  await expect.poll(() => viewTop(ctPage), { message: "the view moves" }).toBeGreaterThan(top);
  await ctPage.waitForTimeout(1_500);
  expect(await currentTicks(ctPage), "the debugger stays").toBe(ticks);
});

test("a press on a row moves the debugger to its event", async ({ ctPage }) => {
  const ticks = await currentTicks(ctPage);

  await ctPage.locator(ROWS).nth(2).click();

  await expect.poll(() => currentTicks(ctPage), { message: "the debugger moves" }).not.toBe(ticks);
});

test("the mark of the recording position lies on the track", async ({ ctPage }) => {
  // Before the first event there is no current row, and so no mark.
  await ctPage.locator(ROWS).nth(2).click();
  await expect(ctPage.locator(`${TRACK} .ct-list-scrubber-mark`)).toBeVisible();
  const mark = await box(ctPage, `${TRACK} .ct-list-scrubber-mark`);
  const track = await box(ctPage, TRACK);
  expect(mark.y).toBeGreaterThanOrEqual(track.y - 1);
  expect(mark.y).toBeLessThanOrEqual(track.y + track.height + 1);
});
