/**
 * "Start agent worktree session" from the prompt, in the real window, against
 * a stand-in Agent Harbor server: the main process makes the calls
 * (`src/frontend/index/agent_harbor_calls.nim`), and the page never holds the
 * server's key.
 */

import * as childProcess from "child_process";
import * as fs from "fs";
import * as http from "http";
import type { AddressInfo } from "net";
import * as os from "os";
import * as path from "path";

import { test, expect } from "../../lib/fixtures";

const KEY = "stand-in-key";
const project = fs.mkdtempSync(path.join(os.tmpdir(), "ct-worktree-calls-"));
fs.writeFileSync(path.join(project, "main.nim"), "echo 1\n");
childProcess.execFileSync("git", ["init", "-q", project]);

const seen: { call: string; key: string; body: string }[] = [];
const server = http.createServer((q, r) => {
  let body = "";
  q.on("data", (piece) => { body += piece; });
  q.on("end", () => {
    seen.push({ call: `${q.method} ${q.url}`, key: String(q.headers.authorization ?? ""), body });
    r.setHeader("content-type", "application/json");
    const session = "/api/v1/sessions/session-1";
    if (q.method === "POST") {
      r.end(JSON.stringify({ task_id: "task-1", session_ids: ["session-1"], status: "queued",
        links: { self: session, events: `${session}/events`, logs: `${session}/logs` } }));
    } else if (q.url?.includes("/events/history")) {
      r.end(JSON.stringify({ events: [], has_more: false, total_count: 0 }));
    } else {
      r.end(JSON.stringify({ id: "session-1", status: "running", workspace: { mountPath: project }, fleet: {}, endpoints: {} }));
    }
  });
});

test.use({ launchMode: "edit", editFolderPath: project, deploymentMode: "electron" });
test.setTimeout(240_000);

test.beforeAll(async () => {
  await new Promise<void>((done) => server.listen(0, "127.0.0.1", done));
  process.env.CODETRACER_AGENT_HARBOR_URL = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  process.env.CODETRACER_AGENT_HARBOR_API_KEY = KEY;
  process.env.CODETRACER_AGENT_HARBOR_AGENT = "mock";
});
test.afterAll(() => {
  for (const name of ["URL", "API_KEY", "AGENT"]) delete process.env[`CODETRACER_AGENT_HARBOR_${name}`];
  server.close();
  fs.rmSync(project, { recursive: true, force: true });
});

test("the prompt starts a session and follows it, without the key in the page", async ({ ctPage }) => {
  // Edit mode starts without the agent's pane (`editModeHiddenContentIds`): open it as a person does.
  await ctPage.waitForSelector(".view-line, .ct-editor-line", { timeout: 90_000 });
  if (!(await ctPage.locator("#menu-main").isVisible())) await ctPage.locator("#menu-root").click();
  await ctPage.locator(".menu-folder-view").hover();
  await ctPage.locator(".menu-element-agent-activity").first().click();
  const prompt = ctPage.locator("textarea[name=agent-query]").first();
  await expect(prompt).toBeVisible({ timeout: 90_000 });
  const held = await ctPage.evaluate(() => JSON.stringify([
    (window as unknown as { data?: { config?: unknown } }).data?.config,
    (window as unknown as { process: { env: unknown } }).process.env,
  ]));
  expect(held, "the page has the configuration").toContain("127.0.0.1");
  expect(held, "and not the key").not.toContain(KEY);

  await prompt.fill("Say hello");
  await prompt.press("Enter");
  await expect.poll(() => seen.map((s) => s.call), { timeout: 30_000 }).toContain("POST /api/v1/tasks");
  await expect.poll(() => seen.map((s) => s.call), { timeout: 30_000 }).toContain("GET /api/v1/sessions/session-1/info");
  const started = seen.find((s) => s.call === "POST /api/v1/tasks")!;
  expect(started.body).toContain("Say hello");
  expect(new Set(seen.map((s) => s.key)), "every call carries the key, from the main process").toEqual(new Set([`ApiKey ${KEY}`]));
});
