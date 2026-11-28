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
  // Each request waits for the launcher's next protocol line; an ERROR line
  // fails the request it answers.
  const waiting: Array<{
    word: string;
    resolve: (rest: string) => void;
    reject: (error: Error) => void;
  }> = [];
  lines.on("line", (line) => {
    for (const word of ["URL ", "KEY ", "SESSION ", "ERROR "]) {
      if (!line.startsWith(word)) continue;
      const next = waiting.shift();
      if (!next) return;
      if (word !== next.word) next.reject(new Error(`real-server launcher: ${line}`));
      else next.resolve(line.slice(word.length));
      return;
    }
  });
  const expectLine = (word: string) =>
    new Promise<string>((resolve, reject) => waiting.push({ word, resolve, reject }));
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
      await expect(ctPage.locator(`${sessionView} [data-ah-session-note]`)).toContainText(server.url);
      await expect(ctPage.locator(item)).toHaveText("1 Agent Harbor session");
      await ctPage.screenshot({ path: testInfo.outputPath("3-tab.png") });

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
      await expect(ctPage.locator(item)).toHaveText("3 Agent Harbor sessions");
      await ctPage.screenshot({ path: testInfo.outputPath("5-closed.png") });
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
