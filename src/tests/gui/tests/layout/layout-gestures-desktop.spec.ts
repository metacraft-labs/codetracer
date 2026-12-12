/**
 * The tiling gestures on the desktop's GoldenLayout path (Layout-Gestures
 * §7.1, the clean routes of §7.1a), driven by real key presses:
 *
 *  - `Ctrl+K A` opens the arrange mode; `z` maximises the focused stack
 *    (GoldenLayout's own `lm_maximised`), and `z` again restores it;
 *  - `n` steps the focused stack's tabs;
 *  - `r`, `Right`, `Escape` grows the focused stack and puts every size back;
 *    `r`, `Right`, `Enter` keeps the new size;
 *  - `=` equalizes the focused stack's container, and a double-click on a
 *    splitter equalizes its row or column;
 *  - `Enter` ends the mode;
 *  - the palette's **Resize step: 20** makes one step a fifth of the
 *    container, and the choice is remembered in the browser's storage;
 *  - in the Vim base, `:wincmd o` on the palette's command line is
 *    `Ctrl+W o` (the web's fallback, where the browser keeps `Ctrl+W`); in
 *    another base it is refused and does nothing;
 *  - the structural gestures re-parent the live panes to the docking core's
 *    answer, and no pane re-mounts: `t` unstacks the focused stack and `t`
 *    again stacks the container it is then in, `v` splits its tab out, `e`
 *    toggles its container's axis, `o` rotates the container's children,
 *    `x Right` swaps the focused pane with its right neighbour and
 *    `Shift+Right` moves it right.
 *
 * Every check reads GoldenLayout's DOM, not the code that drove it.
 */
import * as path from "node:path";

import { test, expect, codetracerInstallDir } from "../../lib/fixtures";
import { CommandPalette } from "../../page-objects/command-palette/command-palette";

const testFolder = path.join(codetracerInstallDir, "test-programs");

async function frames(page: any): Promise<void> {
  await page.evaluate(
    () =>
      new Promise<void>((resolve) =>
        requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
      ),
  );
}

/** The focused stack: its tab titles, the active one, its box, maximised. */
async function focusedStack(page: any) {
  await frames(page);
  return page.evaluate(() => {
    const header = document.querySelector(".lm_header.lm_focused");
    const stack = header ? header.closest(".lm_stack") : null;
    if (!stack) return null;
    const box = stack.getBoundingClientRect();
    const titles = [...stack.querySelectorAll(":scope > .lm_header .lm_tab")].map(
      (t) => (t.querySelector(".lm_title")?.textContent ?? "").trim(),
    );
    const active = (
      stack.querySelector(":scope > .lm_header .lm_tab.lm_active .lm_title")
        ?.textContent ?? ""
    ).trim();
    return {
      titles,
      active,
      width: box.width,
      height: box.height,
      maximised: stack.classList.contains("lm_maximised"),
    };
  });
}

async function focusFiles(page: any) {
  // The Files/VCS stack: a click on its active tab focuses it.
  const tab = page.locator(".lm_tab", { hasText: /files/i }).first();
  await tab.click();
  await frames(page);
}

/** Every stack's tab titles, in document order. */
async function stacks(page: any): Promise<string[][]> {
  await frames(page);
  return page.evaluate(() =>
    [...document.querySelectorAll(".lm_stack")].map((st) =>
      [...st.querySelectorAll(":scope > .lm_header .lm_tab")].map((t) =>
        (t.querySelector(".lm_title")?.textContent ?? "").trim(),
      ),
    ),
  );
}

/** Mark every pane's content element, to tell later whether it re-mounted. */
async function markPanes(page: any): Promise<number> {
  return page.evaluate(() => {
    const els = [...document.querySelectorAll(".lm_content")];
    (window as any).__ctMarked = els;
    return els.length;
  });
}

/** How many marked content elements are still in the document. */
async function stillMounted(page: any): Promise<number> {
  return page.evaluate(() =>
    ((window as any).__ctMarked as Element[]).filter((e) => e.isConnected).length,
  );
}

/** The focused stack's container: its kind and its children's first titles. */
async function focusedContainer(page: any) {
  await frames(page);
  return page.evaluate(() => {
    const header = document.querySelector(".lm_header.lm_focused");
    const stack = header ? header.closest(".lm_stack") : null;
    let p = stack ? stack.parentElement : null;
    const items = (el: Element) =>
      [...el.children].filter((c) => c.classList.contains("lm_item"));
    while (
      p &&
      !(
        (p.classList.contains("lm_row") || p.classList.contains("lm_column")) &&
        items(p).length >= 2
      )
    )
      p = p.parentElement;
    if (!p) return null;
    const first = (el: Element) =>
      (el.querySelector(".lm_tab .lm_title")?.textContent ?? "").trim();
    return {
      kind: p.classList.contains("lm_row") ? "row" : "column",
      firsts: items(p).map(first),
    };
  });
}

async function arrange(page: any, ...keys: string[]) {
  await page.keyboard.press("Control+K");
  await page.keyboard.press("a");
  for (const k of keys) await page.keyboard.press(k);
  await page.keyboard.press("Enter");
  await frames(page);
}

test.describe("Layout gestures on the desktop (GoldenLayout path)", () => {
  test.setTimeout(180_000);
  test.use({
    launchMode: "edit",
    editFolderPath: testFolder,
    deploymentMode: "web",
  });

  test("Ctrl+K A, z maximises the focused stack and z restores it", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    await ctPage.waitForSelector(".lm_tab", { timeout: 60_000 });
    await focusFiles(ctPage);
    const before = await focusedStack(ctPage);
    expect(before, "no stack is focused").not.toBeNull();
    expect(before!.maximised).toBe(false);

    await ctPage.keyboard.press("Control+K");
    await ctPage.keyboard.press("a");
    await ctPage.keyboard.press("z");
    const zoomed = await focusedStack(ctPage);
    expect(zoomed!.maximised).toBe(true);
    expect(zoomed!.width).toBeGreaterThan(before!.width);
    // The region keeps its strip: every tab is still there.
    expect(zoomed!.titles).toEqual(before!.titles);

    await ctPage.keyboard.press("z");
    const restored = await focusedStack(ctPage);
    expect(restored!.maximised).toBe(false);
    expect(Math.abs(restored!.width - before!.width)).toBeLessThan(1);
    await ctPage.keyboard.press("Enter");
  });

  test("zoom follows focus: focusing another stack while zoomed maximises it", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    await ctPage.waitForSelector(".lm_tab", { timeout: 60_000 });
    await focusFiles(ctPage);
    const files = await focusedStack(ctPage);
    await ctPage.keyboard.press("Control+K");
    await ctPage.keyboard.press("a");
    await ctPage.keyboard.press("z");
    await ctPage.keyboard.press("Enter");
    expect((await focusedStack(ctPage))!.maximised).toBe(true);
    // Focus another stack the way the desktop's own click-to-focus does: a
    // click on that stack's active tab (GoldenLayout's own focus path).
    const clicked = await ctPage.evaluate(() => {
      const other = [...document.querySelectorAll(".lm_stack")].find(
        (s) => !s.classList.contains("lm_maximised"),
      );
      const tab = other?.querySelector(":scope > .lm_header .lm_tab.lm_active");
      if (!tab) return false;
      (tab as HTMLElement).click();
      return true;
    });
    expect(clicked, "no other stack to focus").toBe(true);
    const moved = await focusedStack(ctPage);
    expect(moved, "no stack is focused after the click").not.toBeNull();
    expect(moved!.titles).not.toEqual(files!.titles);
    expect(moved!.maximised).toBe(true);
    const maximisedStacks = await ctPage.evaluate(
      () => document.querySelectorAll(".lm_stack.lm_maximised").length,
    );
    expect(maximisedStacks).toBe(1);
  });

  test("a double-click on a splitter equalizes its row or column", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    await ctPage.waitForSelector(".lm_splitter", { timeout: 60_000 });
    // The first splitter whose two neighbours differ in size.
    const pick = await ctPage.evaluate(() => {
      const splitters = [...document.querySelectorAll(".lm_splitter")];
      for (let i = 0; i < splitters.length; i++) {
        const sp = splitters[i] as HTMLElement;
        const parent = sp.parentElement!;
        const row = parent.classList.contains("lm_row");
        const kids = [...parent.children].filter((c) =>
          c.classList.contains("lm_item"),
        );
        const ext = kids.map((c) => {
          const b = c.getBoundingClientRect();
          return row ? b.width : b.height;
        });
        if (ext.length >= 2 && Math.max(...ext) - Math.min(...ext) > 4) {
          const b = sp.getBoundingClientRect();
          return { i, x: b.x + b.width / 2, y: b.y + b.height / 2 };
        }
      }
      return null;
    });
    expect(pick, "no splitter between unequal panes").not.toBeNull();
    await ctPage.mouse.dblclick(pick!.x, pick!.y);
    await frames(ctPage);
    const spread = await ctPage.evaluate((i: number) => {
      const sp = document.querySelectorAll(".lm_splitter")[i] as HTMLElement;
      const parent = sp.parentElement!;
      const row = parent.classList.contains("lm_row");
      const ext = [...parent.children]
        .filter((c) => c.classList.contains("lm_item"))
        .map((c) => {
          const b = c.getBoundingClientRect();
          return row ? b.width : b.height;
        });
      return Math.max(...ext) - Math.min(...ext);
    }, pick!.i);
    expect(spread).toBeLessThan(2);
  });

  test("n steps the tabs; Escape reverts a resize session, Enter keeps one", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    await ctPage.waitForSelector(".lm_tab", { timeout: 60_000 });
    await focusFiles(ctPage);
    const before = await focusedStack(ctPage);
    expect(before!.titles.length).toBeGreaterThanOrEqual(2);

    await ctPage.keyboard.press("Control+K");
    await ctPage.keyboard.press("a");
    await ctPage.keyboard.press("n");
    const stepped = await focusedStack(ctPage);
    expect(stepped!.active).not.toBe(before!.active);
    await ctPage.keyboard.press("p");
    expect((await focusedStack(ctPage))!.active).toBe(before!.active);

    await ctPage.keyboard.press("r");
    await ctPage.keyboard.press("ArrowRight");
    const grown = await focusedStack(ctPage);
    expect(grown!.width).toBeGreaterThan(before!.width + 1);
    await ctPage.keyboard.press("Escape");
    const reverted = await focusedStack(ctPage);
    expect(Math.abs(reverted!.width - before!.width)).toBeLessThan(1);

    await ctPage.keyboard.press("r");
    await ctPage.keyboard.press("ArrowRight");
    await ctPage.keyboard.press("Enter");
    const kept = await focusedStack(ctPage);
    expect(kept!.width).toBeGreaterThan(before!.width + 1);

    // `=` equalizes the row or column the stack is in: its children's
    // extents along that axis come out equal.
    await ctPage.keyboard.press("=");
    await frames(ctPage);
    const spread = await ctPage.evaluate(() => {
      const header = document.querySelector(".lm_header.lm_focused");
      const stack = header ? header.closest(".lm_stack") : null;
      // The nearest row or column with two items or more.
      let parent = stack ? stack.parentElement : null;
      const items = (el: Element) =>
        [...el.children].filter((c) => c.classList.contains("lm_item"));
      while (
        parent &&
        !(
          (parent.classList.contains("lm_row") ||
            parent.classList.contains("lm_column")) &&
          items(parent).length >= 2
        )
      )
        parent = parent.parentElement;
      if (!parent) return null;
      const row = parent.classList.contains("lm_row");
      const extents = [...parent.children]
        .filter((c) => c.classList.contains("lm_item"))
        .map((c) => {
          const b = c.getBoundingClientRect();
          return row ? b.width : b.height;
        });
      return extents.length >= 2
        ? Math.max(...extents) - Math.min(...extents)
        : null;
    });
    expect(spread, "the focused stack is not in a row or column").not.toBeNull();
    expect(spread!).toBeLessThan(2);
    await ctPage.keyboard.press("Enter");
  });

  test("Resize step: 20 from the palette makes one step a fifth of the container", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    await ctPage.waitForSelector(".lm_tab", { timeout: 60_000 });
    const palette = new CommandPalette(ctPage);
    await palette.executeCommand("Resize step: 20");
    const stored = await ctPage.evaluate(
      () => localStorage.getItem("codetracer.ui.layout") ?? "",
    );
    expect(stored).toContain("resize-step=20");

    await focusFiles(ctPage);
    const before = await focusedStack(ctPage);
    // The row the stack's width is a share of.
    const rowWidth = await ctPage.evaluate(() => {
      const header = document.querySelector(".lm_header.lm_focused");
      let el = header ? header.closest(".lm_stack")!.parentElement : null;
      while (el && !el.classList.contains("lm_row")) el = el.parentElement;
      return el ? el.getBoundingClientRect().width : null;
    });
    expect(rowWidth, "the focused stack is not in a row").not.toBeNull();

    await ctPage.keyboard.press("Control+K");
    await ctPage.keyboard.press("a");
    await ctPage.keyboard.press("r");
    await ctPage.keyboard.press("ArrowRight");
    const grown = await focusedStack(ctPage);
    await ctPage.keyboard.press("Escape");
    await ctPage.keyboard.press("Enter");
    // A 5% step would move it by a twentieth; 20% moves it by a fifth.
    expect(grown!.width - before!.width).toBeGreaterThan(rowWidth! * 0.15);

    await palette.executeCommand("Resize step: 5");
    expect(
      await ctPage.evaluate(() => localStorage.getItem("codetracer.ui.layout") ?? ""),
    ).toContain("resize-step=5");
  });

  test(":wincmd o is the Vim base's Ctrl+W o; another base refuses it", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    await ctPage.waitForSelector(".lm_tab", { timeout: 60_000 });
    const palette = new CommandPalette(ctPage);
    // The palette's command line, typed and run as a user does: `:wincmd o`
    // matches no palette entry, so there is no result to wait for.
    //
    // Each step waits on the state it needs rather than racing it: the
    // field holds the whole line once the palette has redrawn after the
    // input (a redraw that lands between `fill` and `Enter` could leave the
    // query empty), and the palette is closed before the zoom is read.
    const query = ctPage.locator("#command-query-text");
    const commandLine = async (line: string) => {
      await palette.open();
      await query.fill(`:${line}`);
      await frames(ctPage);
      await expect(query).toHaveValue(`:${line}`);
      await query.press("Enter");
      await expect
        .poll(() => palette.isVisible(), { timeout: 60_000 })
        .toBe(false);
      await frames(ctPage);
    };
    const maximised = async () => (await focusedStack(ctPage))?.maximised;

    // The base a palette pick selects is in force once the router answers
    // with its chords: the arrange mode's is `Ctrl+W A` in Vim, `Ctrl+K A`
    // in CUA.
    const arrangeChord = () =>
      ctPage.evaluate(
        () =>
          (window as any).__CODETRACER_TEST__.chordForOperation(
            "layout.arrange-mode",
          ) as string,
      );
    // A base switch is confirmed by the router's answer, not assumed: the
    // keymap is rebuilt off the palette's pick, which takes longer under load.
    await palette.executeCommand("Keymap: vim");
    await expect.poll(arrangeChord, { timeout: 30_000 }).toMatch(/^Ctrl\+W/);
    await focusFiles(ctPage);
    await expect.poll(maximised, { timeout: 30_000 }).toBe(false);
    await commandLine("wincmd o");
    await expect.poll(maximised, { timeout: 30_000 }).toBe(true);
    await commandLine("wincmd o");
    await expect.poll(maximised, { timeout: 30_000 }).toBe(false);

    await palette.executeCommand("Keymap: cua");
    await expect.poll(arrangeChord, { timeout: 30_000 }).toMatch(/^Ctrl\+K/);
    await focusFiles(ctPage);
    await commandLine("wincmd o");
    // Refused: nothing zooms. Read after the palette closed and the frames
    // after it, so a zoom that did happen would show.
    expect(await maximised()).toBe(false);
  });

  test("t unstacks and restacks, v splits a tab out; no pane re-mounts", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    await ctPage.waitForSelector(".lm_tab", { timeout: 60_000 });
    await focusFiles(ctPage);
    const files = (await focusedStack(ctPage))!.titles;
    expect(files.length).toBeGreaterThanOrEqual(2);
    const before = await stacks(ctPage);
    const marked = await markPanes(ctPage);

    // `t`: the stack's tabs become a split, one stack each.
    await arrange(ctPage, "t");
    const unstacked = await stacks(ctPage);
    expect(unstacked.length).toBe(before.length + files.length - 1);
    for (const title of files)
      expect(unstacked.some((st) => st.length === 1 && st[0] === title)).toBe(true);
    expect(await stillMounted(ctPage)).toBe(marked);

    // `t` again: the focused pane's container becomes one stack (the core's
    // `stackRegion`), which holds the tabs that were split apart. Where the
    // split joined the row around it, that container is the whole row.
    await arrange(ctPage, "t");
    const restacked = await stacks(ctPage);
    expect(restacked.length).toBeLessThan(unstacked.length);
    expect(
      restacked.some((st) => files.every((title: string) => st.includes(title))),
    ).toBe(true);
    expect(await stillMounted(ctPage)).toBe(marked);

    // `v`: the focused tab leaves its stack for a new one on its right.
    await focusFiles(ctPage);
    const focusedTitle = (await focusedStack(ctPage))!.active;
    await arrange(ctPage, "v");
    const split = await stacks(ctPage);
    expect(split.length).toBe(restacked.length + 1);
    expect(split.some((st) => st.length === 1 && st[0] === focusedTitle)).toBe(true);
    expect(await stillMounted(ctPage)).toBe(marked);
  });

  test("e toggles the container's axis and o rotates its children", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    await ctPage.waitForSelector(".lm_tab", { timeout: 60_000 });
    await focusFiles(ctPage);
    const before = await focusedContainer(ctPage);
    expect(before, "the focused stack is not in a row or column").not.toBeNull();
    const marked = await markPanes(ctPage);

    await arrange(ctPage, "e");
    const toggled = await focusedContainer(ctPage);
    expect(toggled!.kind).not.toBe(before!.kind);
    expect([...toggled!.firsts].sort()).toEqual([...before!.firsts].sort());
    expect(await stillMounted(ctPage)).toBe(marked);

    await arrange(ctPage, "e");
    const back = await focusedContainer(ctPage);
    expect(back!.kind).toBe(before!.kind);

    await arrange(ctPage, "o");
    const rotated = await focusedContainer(ctPage);
    const n = before!.firsts.length;
    // Rotated by one, one way or the other: the same cycle, shifted.
    const shifted = (xs: string[], by: number) =>
      xs.map((_, i) => xs[(i + by + n) % n]);
    expect(
      JSON.stringify(rotated!.firsts) === JSON.stringify(shifted(back!.firsts, 1)) ||
        JSON.stringify(rotated!.firsts) === JSON.stringify(shifted(back!.firsts, -1)),
    ).toBe(true);
    expect(await stillMounted(ctPage)).toBe(marked);
  });

  test("x Right swaps with the right neighbour; Shift+Right moves right", async ({
    ctPage,
  }) => {
    await ctPage.waitForSelector(".lm_goldenlayout", { timeout: 60_000 });
    await ctPage.waitForSelector(".lm_tab", { timeout: 60_000 });
    await focusFiles(ctPage);
    // The focused tab is the pane that swaps and moves.
    const title = (await focusedStack(ctPage))!.active;
    const left = async () =>
      ctPage.evaluate((t: string) => {
        const tab = [...document.querySelectorAll(".lm_tab .lm_title")].find(
          (e) => (e.textContent ?? "").trim() === t,
        );
        return tab ? tab.closest(".lm_stack")!.getBoundingClientRect().left : null;
      }, title);
    const x0 = await left();
    const marked = await markPanes(ctPage);

    await arrange(ctPage, "x", "ArrowRight");
    const x1 = await left();
    expect(x1!).toBeGreaterThan(x0! + 1);
    expect(await stillMounted(ctPage)).toBe(marked);

    await arrange(ctPage, "x", "ArrowLeft");
    expect(Math.abs((await left())! - x0!)).toBeLessThan(2);

    await arrange(ctPage, "Shift+ArrowRight");
    expect((await left())!).toBeGreaterThan(x0! + 1);
    expect(await stillMounted(ctPage)).toBe(marked);
  });
});
