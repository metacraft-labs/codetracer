// Under `ct host` a link of the page opens as links do in that browser.
//
// The desktop app asks its user before a link leaves its window
// (`src/frontend/index/navigation_guard.nim`,
// `tests/session-chrome/navigation-guard.spec.ts`). The same page served to a
// browser leaves that to the browser: a link that opens on purpose opens, in a
// new tab, with the application's page left where it was.
//
// No stand-ins: the real `ct host`, a real replay, a real browser. The address
// is a server this file starts on 127.0.0.1.

import * as http from "node:http";
import type { AddressInfo } from "node:net";

import { test, expect } from "../../lib/fixtures";
import { LayoutPage } from "../../page-objects/layout-page";

test.use({ sourcePath: "py_console_logs/main.py", launchMode: "trace", deploymentMode: "web" });
// Starting a ct host and its replay takes minutes on a loaded host.
test.setTimeout(360_000);

test("a link of the page opens in a new tab, and the page stays", async ({ ctPage }) => {
  const server = http.createServer((_request, response) => {
    response.setHeader("content-type", "text/html");
    response.end("<!doctype html><title>a site</title>a site\n");
  });
  await new Promise<void>((done) => server.listen(0, "127.0.0.1", done));
  const site = `http://127.0.0.1:${(server.address() as AddressInfo).port}/page`;
  try {
    await new LayoutPage(ctPage).waitForTraceLoaded();
    const home = ctPage.url();
    await ctPage.evaluate((site) => {
      const button = document.createElement("button");
      button.id = "opens-a-window";
      button.textContent = "opens a window";
      button.style.cssText = "position:fixed;left:0;top:0;z-index:99999";
      // What the browser's `openExternalUrl` calls (`host/browser_tab.nim`).
      button.onclick = () => void window.open(site, "_blank", "noopener,noreferrer");
      const link = document.createElement("a");
      link.id = "opens-a-tab";
      link.textContent = "opens a tab";
      link.href = site;
      link.target = "_blank";
      link.style.cssText = "position:fixed;left:0;top:40px;z-index:99999";
      document.body.append(button, link);
    }, site);
    for (const id of ["opens-a-window", "opens-a-tab"]) {
      const [tab] = await Promise.all([
        ctPage.context().waitForEvent("page"),
        ctPage.locator(`#${id}`).click(),
      ]);
      await tab.waitForLoadState();
      expect(tab.url(), id).toBe(site);
      await tab.close();
      expect(ctPage.url(), id).toBe(home);
    }
  } finally {
    await new Promise((done) => server.close(done));
  }
});
