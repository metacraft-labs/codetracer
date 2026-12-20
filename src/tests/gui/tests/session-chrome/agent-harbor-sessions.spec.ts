/**
 * CTF-M3 slice 3b in the desktop app: Agent Harbor sessions in the caption
 * bar, followed by the main process for the window (manager decisions D88
 * and D92).
 *
 * The app is launched on a recording with `CODETRACER_AGENT_HARBOR_URL` and
 * `_API_KEY` naming a private, real `ah server`, and the suite checks what
 * the window shows:
 *   - the caption bar's item says how many sessions wait in the session
 *     list, after the "+";
 *   - the item opens the session list; choosing a session opens its tab,
 *     which shows the session (its title, its facts, a note) in place of
 *     the panes, and the item counts one fewer;
 *   - beneath the facts, the tab shows the session's activity, followed by
 *     the main process for that window: the Agent Activity view's lines,
 *     each with its facts (`data-ah-line`, `data-ah-text`);
 *   - the activity takes the keys while its tab is shown, its own table
 *     first and the window's after it (Down moves the focused line);
 *   - a session created on the server while the window is open joins the
 *     list from its lifecycle frame;
 *   - choosing the recording's tab shows the recording again, the session's
 *     tab kept; closing the session's tab sends it back to the list;
 *   - a server that refuses CodeTracer's key makes the item say Agent Harbor
 *     is unavailable, and the list say it must be configured for this
 *     client, never an empty list.
 *
 * No mocks: the server is nim-agent-harbor's real-server launcher
 * (`testing/real_server_cli`), a real `ah server start` with its own state
 * directory, loopback port and key, started per worker by the fixture
 * below and stopped with it; its sessions are probe tasks the launcher
 * creates. The launcher is named by `AGENT_HARBOR_REAL_SERVER_CLI` (built by
 * `scripts/test-agent-harbor-sessions-gui.sh`); without it the suite fails,
 * never skips.
 */
import { expect, test as base } from "../../lib/fixtures";
import type { Page } from "@playwright/test";
import * as childProcess from "node:child_process";
import * as readline from "node:readline";

type RealServer = {
  url: string;
  key: string;
  create(prompt: string): Promise<string>;
  stop(): Promise<void>;
};

const ApiKey = "codetracer-gui-agent-harbor-key";

/** Starts the launcher and waits for its address and key. */
async function startRealServer(apiKey: string): Promise<RealServer> {
  const cli = process.env.AGENT_HARBOR_REAL_SERVER_CLI ?? "";
  if (cli.length === 0) {
    throw new Error(
      "AGENT_HARBOR_REAL_SERVER_CLI is unset: build nim-agent-harbor's " +
        "testing/real_server_cli (scripts/test-agent-harbor-sessions-gui.sh)",
    );
  }
  const child = childProcess.spawn(cli, ["--api-key", apiKey], {
    stdio: ["pipe", "pipe", "inherit"],
  });
  const lines = readline.createInterface({ input: child.stdout! });
  // Only the protocol's lines; the server's own log shares the stream.
  // Each request takes the launcher's next protocol line; an ERROR line
  // fails the request it answers. A line that arrives before its request is
  // asked for (the KEY line comes with the URL line, before the caller
  // awaits it) is kept until it is: dropping it would leave that request,
  // and every one after it, waiting forever.
  const ProtocolWords = ["URL ", "KEY ", "SESSION ", "ERROR "];
  const arrived: string[] = [];
  const waiting: Array<{
    word: string;
    resolve: (rest: string) => void;
    reject: (error: Error) => void;
  }> = [];
  const answer = (
    line: string,
    request: { word: string; resolve: (rest: string) => void; reject: (error: Error) => void },
  ) => {
    if (line.startsWith(request.word)) request.resolve(line.slice(request.word.length));
    else request.reject(new Error(`real-server launcher: ${line}`));
  };
  lines.on("line", (line) => {
    if (!ProtocolWords.some((word) => line.startsWith(word))) return;
    const next = waiting.shift();
    if (next) answer(line, next);
    else arrived.push(line);
  });
  const expectLine = (word: string) =>
    new Promise<string>((resolve, reject) => {
      const request = { word, resolve, reject };
      const line = arrived.shift();
      if (line !== undefined) answer(line, request);
      else waiting.push(request);
    });
  const exited = new Promise<void>((resolve) => child.once("exit", () => resolve()));
  const url = await Promise.race([
    expectLine("URL "),
    exited.then(() => {
      throw new Error("the real-server launcher exited before naming its server");
    }),
  ]);
  const key = await expectLine("KEY ");
  return {
    url,
    key,
    async create(prompt: string) {
      const id = expectLine("SESSION ");
      child.stdin!.write(`create ${prompt}\n`);
      return await id;
    },
    async stop() {
      child.stdin!.end();
      await exited;
    },
  };
}

const test = base.extend<{ server: RealServer }>({
  server: async ({}, use) => {
    const server = await startRealServer(ApiKey);
    await server.create("Add jitter to the upload client's retries");
    await server.create("Cache the route table on the new storage layer");
    await use(server);
    await server.stop();
  },
});

const item = ".session-tab-agent-harbor";
const sessionTab = ".session-tab.agent-harbor-session";
const sessionView = "#agent-harbor-session-view";
const menuItem = "#context-menu-container .context-menu-item";
const activity = "#agent-harbor-session-activity";

test.describe("CTF-M3: Agent Harbor sessions in the desktop caption bar", () => {
  test.use({ sourcePath: "py_console_logs/main.py", launchMode: "trace", deploymentMode: "electron" });

  test.describe("a server that accepts CodeTracer", () => {
    test.use({
      launchEnv: async ({ server }, use) =>
        use({
          CODETRACER_AGENT_HARBOR_URL: server.url,
          CODETRACER_AGENT_HARBOR_API_KEY: server.key,
        }),
    });

    test("the item, the session list, a session's tab and its view", async ({ ctPage, server }, testInfo) => {
      await expect(ctPage.locator(item)).toHaveText("2 Agent Harbor sessions", { timeout: 60_000 });
      await ctPage.screenshot({ path: testInfo.outputPath("1-item.png") });

      await ctPage.locator(item).click();
      await expect(ctPage.locator(menuItem)).toHaveCount(2);
      await expect(ctPage.locator(menuItem).first()).toContainText("Add jitter");
      await ctPage.screenshot({ path: testInfo.outputPath("2-list.png") });

      await ctPage.locator(menuItem).first().click();
      await expect(ctPage.locator(sessionTab)).toHaveCount(1);
      await expect(ctPage.locator(sessionTab)).toContainText("Add jitter");
      await expect(ctPage.locator(sessionView)).toBeVisible();
      await expect(ctPage.locator(`${sessionView} [data-ah-session-title]`)).toContainText("Add jitter");
      await expect(ctPage.locator(`${sessionView} [data-ah-session-fact="Session"]`)).toHaveCount(1);
      // The note names the server once, with where CodeTracer found it (the
      // address comes from CodeTracer's own settings here).
      const note = ctPage.locator(`${sessionView} [data-ah-session-note]`);
      await expect(note).toContainText(`Server: ${server.url} (configuration).`);
      await expect(note).not.toContainText("live:");
      await expect(note).not.toContainText("not shown");
      await expect(ctPage.locator(item)).toHaveText("1 Agent Harbor session");

      // The session's activity, beneath its facts: the Agent Activity view
      // over the window's timeline of the session, loaded and drawn.
      const panel = ctPage.locator(`${activity} .agent-harbor-activity`);
      await expect(panel).toHaveAttribute("data-ah-state", "ready", { timeout: 60_000 });
      const lines = ctPage.locator(`${activity} [data-ah-line]`);
      await expect(lines.first()).toBeVisible();
      expect(await lines.count()).toBeGreaterThan(0);
      for (const text of await lines.evaluateAll((nodes) =>
        nodes.map((node) => node.getAttribute("data-ah-text") ?? ""))) {
        expect(text.trim().length).toBeGreaterThan(0);
      }
      const facts = await ctPage.locator(`${sessionView} [data-ah-session-fact="Session"]`).boundingBox();
      const firstLine = await lines.first().boundingBox();
      expect(facts).not.toBeNull();
      expect(firstLine).not.toBeNull();
      expect(firstLine!.y).toBeGreaterThan(facts!.y);
      await ctPage.screenshot({ path: testInfo.outputPath("3-tab.png") });

      // The keys, by the terminal's rule: the shown tab's activity has the
      // focus, so a key resolves in the activity's own table first and the
      // window's after it. Down moves the focused line; the window's palette
      // key still reaches the window from there (asked of the live router
      // where the focus is, user rows included).
      // Where the focus is, said if the keys miss.
      const focusIsIn = await ctPage.evaluate(() => {
        const e = document.activeElement;
        return e ? `${e.tagName}#${e.id}.${e.className}` : "none";
      });
      expect(focusIsIn, "the activity has the focus").toContain("agent-harbor-session-activity");
      const focused = ctPage.locator(`${activity} [data-ah-line][data-ah-focused="true"]`);
      const before = (await focused.count()) > 0 ? await focused.first().getAttribute("data-ah-line") : null;
      await ctPage.keyboard.press("ArrowDown");
      await expect(focused).toHaveCount(1);
      expect(await focused.getAttribute("data-ah-line")).not.toBe(before);
      const chordHere = (operation: string) =>
        ctPage.evaluate((op) => (window as any).__CODETRACER_TEST__.chordForOperation(op) as string, operation);
      expect(await chordHere("session-activity.focus-next")).toBe("Down");
      expect(await chordHere("palette.open-commands")).not.toBe("");

      // A press is not checked here: the server's probe sessions fail at
      // start and draw no line that opens, no Copy and no chip. The press is
      // covered by the desktop's unit test over invented events
      // (test_ctf_m3_agent_harbor_desktop_activity).

      await server.create("Migrate the CI runners to the ephemeral fleet");
      await expect(ctPage.locator(item)).toHaveText("2 Agent Harbor sessions", { timeout: 30_000 });

      // The recording's tab: the recording again, the session's tab kept.
      await ctPage.locator(".session-tab:not(.agent-harbor-session)").first().click();
      await expect(ctPage.locator(sessionView)).toBeHidden();
      await expect(ctPage.locator(sessionTab)).toHaveCount(1);
      await ctPage.screenshot({ path: testInfo.outputPath("4-recording.png") });

      // Closing the session's tab sends the session back to the list.
      await ctPage.locator(`${sessionTab} .session-tab-close`).click();
      await expect(ctPage.locator(sessionTab)).toHaveCount(0);
      await expect(ctPage.locator(`${activity} [data-ah-line]`)).toHaveCount(0);
      await expect(ctPage.locator(item)).toHaveText("3 Agent Harbor sessions");
      await ctPage.screenshot({ path: testInfo.outputPath("5-closed.png") });
    });
  });

  // The window that starts on the welcome screen (plain `ct`). The welcome
  // screen is a fixed layer above the panes, and a session's view used to be
  // drawn under it: the tab opened, `toBeVisible` held, and the user saw the
  // welcome screen and could press nothing in the view. So this asks what a
  // pointer reaches, not what is laid out.
  test.describe("a window on the welcome screen", () => {
    test.use({
      launchMode: "welcome",
      launchEnv: async ({ server }, use) =>
        use({
          CODETRACER_AGENT_HARBOR_URL: server.url,
          CODETRACER_AGENT_HARBOR_API_KEY: server.key,
        }),
    });

    /**
     * "on top" when the topmost element at the centre of `selector` is inside
     * it (what a pointer there reaches), else what covers it.
     */
    async function onTop(page: Page, selector: string): Promise<string> {
      return page.evaluate((sel) => {
        const view = document.querySelector(sel);
        if (!view) return `no ${sel}`;
        const b = view.getBoundingClientRect();
        const hit = document.elementFromPoint(b.x + b.width / 2, b.y + b.height / 2);
        if (hit && view.contains(hit)) return "on top";
        return hit ? `covered by ${hit.tagName}#${hit.id}.${String(hit.className)}` : "nothing at its centre";
      }, selector);
    }

    test("a session's tab shows its view over the welcome screen; the welcome tab and the + show theirs again", async ({ ctPage }, testInfo) => {
      await expect(ctPage.locator(".welcome-screen-wrapper")).toBeVisible({ timeout: 60_000 });
      await expect(ctPage.locator(item)).toHaveText("2 Agent Harbor sessions", { timeout: 60_000 });

      await ctPage.locator(item).click();
      await ctPage.locator(menuItem).first().click();
      await expect(ctPage.locator(sessionTab)).toHaveCount(1);
      await expect(ctPage.locator(`${sessionView} [data-ah-session-title]`)).toContainText("Add jitter");
      await expect.poll(() => onTop(ctPage, sessionView), { timeout: 10_000 }).toBe("on top");
      // The composer's field is reachable by the pointer, not only laid out
      // (its Send is disabled until there is text, and a disabled button
      // takes no pointer events, so the field is what a press reaches first).
      await expect.poll(() => onTop(ctPage, `${sessionView} [data-ah-input="instruction"]`)).toBe("on top");
      // With text in the field, Send is enabled, and it is what a press on it
      // reaches (a disabled button takes no pointer events).
      await ctPage.locator(`${sessionView} [data-ah-input="instruction"]`).fill("Keep the retry budget.");
      await expect(ctPage.locator(`${sessionView} [data-ah-action="Send"]`)).toBeEnabled();
      await expect.poll(() => onTop(ctPage, `${sessionView} [data-ah-action="Send"]`)).toBe("on top");
      await ctPage.screenshot({ path: testInfo.outputPath("welcome-1-session.png") });

      // The welcome screen's own tab: the welcome screen again, mounted as
      // it was, and the session's tab kept.
      await ctPage.locator(".session-tab:not(.agent-harbor-session)").first().click();
      await expect(ctPage.locator(sessionView)).toBeHidden();
      await expect.poll(() => onTop(ctPage, ".welcome-screen-wrapper")).toBe("on top");
      await expect(ctPage.locator(sessionTab)).toHaveCount(1);
      await ctPage.screenshot({ path: testInfo.outputPath("welcome-2-back.png") });

      // The session's tab again, then the "+": the new tab's welcome screen
      // is what the window shows, not the session's view left over it.
      await ctPage.locator(sessionTab).click();
      await expect.poll(() => onTop(ctPage, sessionView)).toBe("on top");
      const recordingTabs = await ctPage.locator(".session-tab:not(.agent-harbor-session)").count();
      await ctPage.locator(".session-tab-add").click();
      await expect(ctPage.locator(".session-tab:not(.agent-harbor-session)")).toHaveCount(recordingTabs + 1);
      await expect(ctPage.locator(sessionView)).toBeHidden();
      await expect.poll(() => onTop(ctPage, ".welcome-screen-wrapper")).toBe("on top");
      await expect(ctPage.locator(sessionTab)).toHaveCount(1);
      await ctPage.screenshot({ path: testInfo.outputPath("welcome-3-plus.png") });
    });
  });

  test.describe("a server that refuses CodeTracer's key", () => {
    test.use({
      launchEnv: async ({ server }, use) =>
        use({
          CODETRACER_AGENT_HARBOR_URL: server.url,
          CODETRACER_AGENT_HARBOR_API_KEY: "not-the-key",
        }),
    });

    test("the item says unavailable, and the list says Agent Harbor must be configured", async ({ ctPage }, testInfo) => {
      await expect(ctPage.locator(item)).toHaveText("Agent Harbor unavailable", { timeout: 60_000 });
      await ctPage.locator(item).click();
      await expect(ctPage.locator(menuItem)).toHaveCount(1);
      await expect(ctPage.locator(menuItem)).toContainText(
        "Agent Harbor must be configured for this client",
      );
      await ctPage.screenshot({ path: testInfo.outputPath("6-refused.png") });
    });
  });
});
