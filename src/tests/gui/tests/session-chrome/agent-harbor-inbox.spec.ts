/**
 * CTF-M7 slice 4b in the desktop app: the caption bar's inbox group over
 * Agent Harbor's inbox, followed by the main process for the window (manager
 * decision D92, option B; CTF-P1d step 8, D32 and D34).
 *
 * The app is launched on a recording with `CODETRACER_AGENT_HARBOR_URL`
 * naming a server whose inbox holds three items, each on its own session,
 * and the suite checks what the window shows:
 *   - the bar's inbox group after the Agent Harbor item: the bell with the
 *     count, Previous and Next;
 *   - Previous with nothing visited wraps to the last item (operator
 *     direction, the FES-M0 cursor decisions), and its session opens as a
 *     tab and is shown;
 *   - Next and the window's Alt+] / Alt+[ step the server's cursor, each
 *     step showing the item's session at once;
 *   - the bell opens the popover: a header with where the reader is and the
 *     auto-switch toggle, then the Inbox panel with no Previous / Next group
 *     of its own; a row opens its session's tab and closes the popover;
 *     Escape closes it;
 *   - the strip is right-aligned (ACI-AREQ10): the tabs, the "+", the Agent
 *     Harbor item and the group end at the bar's right edge, by the window
 *     buttons, each docked to the next, and the free room is left of them,
 *     with at least the caption bar's gap kept clear after the omnibox.
 *
 * The server is a fake: no Agent Harbor build serves the inbox stream or
 * the cursor routes yet (`ah` 0.6.17 answers both 404), so nothing real can
 * answer a step. It is `src/frontend/test_support/fake_inbox_harbor_cli.nim`
 * (built by `scripts/test-agent-harbor-inbox-gui.sh`, named by
 * `FAKE_INBOX_HARBOR_CLI`), which walks the cursor by nim-agents' rules and
 * serves the session list and both streams. Without it the suite fails,
 * never skips. It moves to a real `ah server` when one serves the routes.
 */
import { expect, test as base } from "../../lib/fixtures";
import * as childProcess from "node:child_process";
import * as readline from "node:readline";

type FakeServer = { url: string; key: string; stop(): Promise<void> };

/** Starts the fake and waits for its address and key. */
async function startFake(): Promise<FakeServer> {
  const cli = process.env.FAKE_INBOX_HARBOR_CLI ?? "";
  if (cli.length === 0) {
    throw new Error(
      "FAKE_INBOX_HARBOR_CLI is unset: build src/frontend/test_support/" +
        "fake_inbox_harbor_cli.nim (scripts/test-agent-harbor-inbox-gui.sh)",
    );
  }
  const child = childProcess.spawn(cli, [], { stdio: ["pipe", "pipe", "inherit"] });
  const lines = readline.createInterface({ input: child.stdout! });
  const exited = new Promise<void>((resolve) => child.once("exit", () => resolve()));
  const seen: Record<string, string> = {};
  const named = new Promise<void>((resolve, reject) => {
    lines.on("line", (line) => {
      for (const word of ["URL", "KEY"]) {
        if (line.startsWith(word + " ")) seen[word] = line.slice(word.length + 1);
      }
      if (seen.URL !== undefined && seen.KEY !== undefined) resolve();
    });
    exited.then(() => reject(new Error("the fake exited before naming its server")));
  });
  await named;
  return {
    url: seen.URL,
    key: seen.KEY,
    async stop() {
      child.stdin!.end();
      await exited;
    },
  };
}

const test = base.extend<{ server: FakeServer }>({
  server: async ({}, use) => {
    const server = await startFake();
    await use(server);
    await server.stop();
  },
});

const group = ".session-tab-inbox-group";
const bell = ".session-tab-inbox-bell";
const badge = ".session-tab-inbox-badge";
const previous = ".session-tab-inbox-prev";
const next = ".session-tab-inbox-next";
const sessionTab = ".session-tab.agent-harbor-session";
const shownTitle = "#agent-harbor-session-view [data-ah-session-title]";
const popover = "#agent-harbor-inbox-popover";

test.describe("CTF-M7: the inbox group in the desktop caption bar", () => {
  test.use({ sourcePath: "py_console_logs/main.py", launchMode: "trace", deploymentMode: "electron" });
  test.use({
    launchEnv: async ({ server }, use) =>
      use({
        CODETRACER_AGENT_HARBOR_URL: server.url,
        CODETRACER_AGENT_HARBOR_API_KEY: server.key,
      }),
  });

  test("the group, Previous wrapping, Next and the window's keys", async ({ ctPage }, testInfo) => {
    await expect(ctPage.locator(group)).toBeVisible({ timeout: 60_000 });
    await expect(ctPage.locator(badge)).toHaveText("3");
    await expect(ctPage.locator(previous)).toBeEnabled();
    await expect(ctPage.locator(next)).toBeEnabled();
    await ctPage.screenshot({ path: testInfo.outputPath("1-group.png") });

    // Previous with nothing visited wraps to the last item.
    await ctPage.locator(previous).click();
    await expect(ctPage.locator(shownTitle)).toContainText("item-c");
    await expect(ctPage.locator(sessionTab)).toHaveCount(1);
    await ctPage.screenshot({ path: testInfo.outputPath("2-previous-wraps.png") });

    await ctPage.locator(next).click();
    await expect(ctPage.locator(shownTitle)).toContainText("item-a");
    await ctPage.keyboard.press("Alt+BracketRight");
    await expect(ctPage.locator(shownTitle)).toContainText("item-b");
    await ctPage.keyboard.press("Alt+BracketLeft");
    await expect(ctPage.locator(shownTitle)).toContainText("item-a");
    await ctPage.screenshot({ path: testInfo.outputPath("3-stepped.png") });
  });

  test("the bell's popover: the header, the Inbox panel without its own group, a row", async ({ ctPage }, testInfo) => {
    await expect(ctPage.locator(group)).toBeVisible({ timeout: 60_000 });
    await ctPage.locator(next).click();
    await expect(ctPage.locator(shownTitle)).toContainText("item-a");

    await ctPage.locator(bell).click();
    await expect(ctPage.locator(popover)).toBeVisible();
    await expect(ctPage.locator(`${popover} .ah-step-position[data-ah-position]`)).toHaveText("1 of 3");
    await expect(ctPage.locator(`${popover} [data-ah-auto-switch]`)).toHaveCount(1);
    await expect(ctPage.locator(`${popover} .ah-inbox-stepper`)).toHaveCount(0);
    await expect(ctPage.locator(`${popover} .ah-inbox-list > *`)).toHaveCount(3);
    await ctPage.screenshot({ path: testInfo.outputPath("4-popover.png") });

    await ctPage.keyboard.press("Escape");
    await expect(ctPage.locator(popover)).toHaveCount(0);

    await ctPage.locator(bell).click();
    await ctPage.locator(`${popover} .ah-inbox-list > *`).nth(2).click();
    await expect(ctPage.locator(popover)).toHaveCount(0);
    await expect(ctPage.locator(shownTitle)).toContainText("item-c");
    await ctPage.screenshot({ path: testInfo.outputPath("5-row-opened.png") });
  });

  test("the strip is right-aligned, docked to the window buttons, clear of the omnibox", async ({ ctPage }, testInfo) => {
    await expect(ctPage.locator(group)).toBeVisible({ timeout: 60_000 });
    // A session's tab, so the strip draws its tabs (a lone recording's tab
    // is hidden).
    await ctPage.locator(next).click();
    await expect(ctPage.locator(sessionTab)).toHaveCount(1);
    const box = async (selector: string) => {
      const b = await ctPage.locator(selector).first().boundingBox();
      expect(b, selector).not.toBeNull();
      return b!;
    };
    const bar = await box("#session-tab-bar");
    const omnibox = await box("#debug");
    const firstTab = await box("#session-tab-bar .session-tab:visible");
    const add = await box("#session-tab-bar .session-tab-add");
    const item = await box("#session-tab-bar .session-tab-agent-harbor");
    const grp = await box(group);
    const right = (b: { x: number; width: number }) => b.x + b.width;
    const em = 16;
    // The group ends at the bar's right edge, less its own 0.25em padding.
    expect(right(bar) - right(grp)).toBeLessThanOrEqual(0.25 * em + 1);
    // Docked: the "+", the item and the group follow each other with no
    // more than their own spacing between them.
    expect(item.x - right(add)).toBeLessThanOrEqual(0.5 * em);
    expect(grp.x - right(item)).toBeLessThanOrEqual(0.5 * em);
    expect(add.x).toBeGreaterThan(right(firstTab));
    // The free room is on the left: the strip never overlaps the omnibox and
    // keeps the caption bar's gap after it, less a pixel for rounding. The gap
    // is `CONTROL_GAP` (widget_constants.styl, `#menu`'s `gap` in
    // menu_bar.styl): 6px whatever font size the bar inherits. It is written
    // out here, not read from the page, so that this fails when it is gone.
    const controlGap = 6;
    expect(bar.x).toBeGreaterThanOrEqual(right(omnibox));
    expect(bar.x - right(omnibox)).toBeGreaterThanOrEqual(controlGap - 1);
    expect(firstTab.x - right(omnibox)).toBeGreaterThan(right(bar) - right(grp));
    await ctPage.screenshot({ path: testInfo.outputPath("6-right-aligned.png") });
  });
});
