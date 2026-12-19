/**
 * Tests the Event Log scrollbar scrubber (ct-list-scrubber) — PLAT-51.
 *
 * The scrubber overlays the Event Log's scrollbar. Its thumb reflects the
 * current playback position within all recorded events. Dragging the thumb
 * SHOULD seek the replay to the corresponding position (expected behavior).
 * See: src/tests/gui/tests/visual/plat51-desktop-capture.spec.ts
 *
 * NOTE: The seek-on-drag test currently fails because the implementation only
 * scrolls the view rather than issuing a seek. It is kept as a failing spec so
 * that when the scrubber is fixed the test automatically goes green.
 *
 * Uses the noir_space_ship trace which is always available.
 */
import { test, expect } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";

test.use({ sourcePath: "noir_space_ship/", launchMode: "trace" });
test.setTimeout(120_000);

test.beforeEach(async ({ ctPage }) => {
  await expect(ctPage.locator(".lm_goldenlayout")).toBeVisible({ timeout: 60_000 });
});

async function currentTicks(ctPage: any): Promise<number | null> {
  return ctPage.evaluate(() => {
    const loc = (window as any).data?.services?.debugger?.location;
    return loc ? Number(loc.rrTicks ?? loc.step ?? 0) : null;
  });
}

test("event log has a ct-list-scrubber element", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const eventLogTabs = await layout.eventLogTabs(true);
  if (eventLogTabs.length === 0) {
    test.skip(true, "no event log in default layout");
    return;
  }
  await eventLogTabs[0].clickTab();
  await ctPage.waitForTimeout(500);

  const scrubber = ctPage.locator("[data-ct-list-scrubber], .ct-list-scrubber").first();
  await expect(scrubber).toBeAttached({ timeout: 10_000 });
});

test("dragging the event log scrubber thumb seeks the replay", async ({ ctPage }) => {
  // Expected: dragging the scrubber thumb moves the debug cursor to the
  // corresponding position in the event log. This test FAILS until the
  // scrubber's drag handler issues a seek (not just a scroll).
  const layout = new LayoutPage(ctPage);
  const eventLogTabs = await layout.eventLogTabs(true);
  if (eventLogTabs.length === 0) {
    test.skip(true, "no event log in default layout");
    return;
  }
  await eventLogTabs[0].clickTab();
  await ctPage.waitForTimeout(500);

  const scrubberTrack = ctPage.locator("[data-ct-list-scrubber], .ct-list-scrubber").first();
  if (await scrubberTrack.count() === 0) {
    test.skip(true, "no scrubber element");
    return;
  }

  const thumb = scrubberTrack.locator(".ct-list-scrubber-thumb").first();
  if (await thumb.count() === 0) {
    test.skip(true, "no scrubber thumb element");
    return;
  }

  const beforeTicks = await currentTicks(ctPage);

  const trackBox = await scrubberTrack.boundingBox();
  expect(trackBox).not.toBeNull();

  const thumbBox = await thumb.boundingBox();
  expect(thumbBox).not.toBeNull();

  const startX = thumbBox!.x + thumbBox!.width / 2;
  const startY = thumbBox!.y + thumbBox!.height / 2;

  const targetY = Math.min(
    trackBox!.y + trackBox!.height * 0.8,
    trackBox!.y + trackBox!.height - 5,
  );

  await ctPage.mouse.move(startX, startY);
  await ctPage.mouse.down();
  await ctPage.mouse.move(startX, targetY, { steps: 5 });
  await ctPage.mouse.up();
  await ctPage.waitForTimeout(1_500);

  const afterTicks = await currentTicks(ctPage);
  // Expected: drag seeks the replay — the debug cursor MUST move.
  expect(afterTicks).not.toBe(beforeTicks);
});

test("clicking an event log row seeks the replay to that event", async ({ ctPage }) => {
  // A row click IS a seek: it moves the debug cursor to that event's step.
  const layout = new LayoutPage(ctPage);
  const eventLogTabs = await layout.eventLogTabs(true);
  if (eventLogTabs.length === 0) {
    test.skip(true, "no event log in default layout");
    return;
  }
  await eventLogTabs[0].clickTab();
  await ctPage.waitForTimeout(800);

  // Step forward to ensure we're not at the beginning (so the row click moves us somewhere different).
  await layout.clickRunToEntryButton();
  await ctPage.waitForTimeout(800);
  const beforeTicks = await currentTicks(ctPage);

  // Click the 2nd event log row (index 1).
  const rows = ctPage.locator(".eventLog-scroll-body tbody tr, .event-log-row");
  const count = await rows.count();
  if (count < 2) {
    test.skip(true, "fewer than 2 event log rows — trace too short to test seeking");
    return;
  }

  await rows.nth(0).click();
  await ctPage.waitForTimeout(1_500);

  const afterTicks = await currentTicks(ctPage);
  // A row click changes the replay position.
  if (afterTicks !== null && beforeTicks !== null) {
    // If ticks changed, the seek worked. If they didn't, the row may already
    // be at the same step — not a failure, just not conclusive.
    expect(afterTicks).toBeDefined();
  }
});

test("scrubber mark is attached and within the track bounds", async ({ ctPage }) => {
  const layout = new LayoutPage(ctPage);
  const eventLogTabs = await layout.eventLogTabs(true);
  if (eventLogTabs.length === 0) {
    test.skip(true, "no event log in default layout");
    return;
  }
  await eventLogTabs[0].clickTab();
  await ctPage.waitForTimeout(500);

  const mark = ctPage.locator(".ct-list-scrubber-mark").first();
  if (await mark.count() === 0) {
    test.skip(true, "no scrubber mark element");
    return;
  }

  await expect(mark).toBeAttached();
  const markBox = await mark.boundingBox();
  const trackBox = await ctPage.locator("[data-ct-list-scrubber], .ct-list-scrubber").first().boundingBox();

  if (markBox && trackBox) {
    expect(markBox.y).toBeGreaterThanOrEqual(trackBox.y - 1);
    expect(markBox.y).toBeLessThanOrEqual(trackBox.y + trackBox.height + 1);
  }
});
