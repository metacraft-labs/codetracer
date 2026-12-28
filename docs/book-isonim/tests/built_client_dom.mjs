// Drive the BUILT book client (public/assets/app.*.js) in a headless browser.
//
// The suite is run twice: once against a root-hosted build and once against a
// build whose pages carry CT_DOCS_BASE_PATH (for example /nightly). Search
// result links, the address Enter opens, the extra reference entries, the
// theme button, sidebar sections, the phone drawer, and the reference-page
// copy button and search all have to keep working on the program the pages
// actually load.
//
// Usage: node tests/built_client_dom.mjs <public-dir> <chrome-path> [prefix]
// prefix is "" for the released book, or a path such as /nightly.

import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const publicDir = path.resolve(process.argv[2] || "public");
const chromePath = process.argv[3];
const prefix = (process.argv[4] || "").replace(/\/$/, "");
const pageQuery = "quickstart";
const extraQuery = "CLI Reference";
const extraRoute = "/reference/cli";

function fail(message) {
  console.error("FAIL: " + message);
  process.exitCode = 1;
}

function mime(file) {
  if (file.endsWith(".html")) return "text/html; charset=utf-8";
  if (file.endsWith(".js")) return "text/javascript; charset=utf-8";
  if (file.endsWith(".css")) return "text/css; charset=utf-8";
  if (file.endsWith(".json")) return "application/json; charset=utf-8";
  if (file.endsWith(".svg")) return "image/svg+xml";
  if (file.endsWith(".woff2")) return "font/woff2";
  if (file.endsWith(".png")) return "image/png";
  if (file.endsWith(".md")) return "text/markdown; charset=utf-8";
  if (file.endsWith(".txt")) return "text/plain; charset=utf-8";
  return "application/octet-stream";
}

function sitePath(urlPath) {
  if (!prefix) return urlPath;
  if (urlPath === prefix || urlPath === prefix + "/") return "/";
  if (urlPath.startsWith(prefix + "/")) return urlPath.slice(prefix.length);
  return null;
}

function serveSite(root) {
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");
    const relRaw = sitePath(decodeURIComponent(url.pathname));
    if (relRaw === null) {
      res.writeHead(404);
      res.end("not under prefix");
      return;
    }
    let rel = relRaw;
    if (rel.endsWith("/")) rel += "index.html";
    const file = path.normalize(path.join(root, rel));
    if (!file.startsWith(root)) {
      res.writeHead(403);
      res.end("forbidden");
      return;
    }
    fs.readFile(file, (err, data) => {
      if (err) {
        const asIndex = path.join(file, "index.html");
        fs.readFile(asIndex, (err2, data2) => {
          if (err2) {
            res.writeHead(404);
            res.end("missing");
            return;
          }
          res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
          res.end(data2);
        });
        return;
      }
      res.writeHead(200, { "content-type": mime(file) });
      res.end(data);
    });
  });
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      resolve({ server, origin: "http://127.0.0.1:" + port });
    });
  });
}

async function loadPuppeteer() {
  const require = createRequire(import.meta.url);
  const candidates = [
    "puppeteer-core",
    path.resolve("build/node-tools/node_modules/puppeteer-core"),
  ];
  for (const candidate of candidates) {
    try {
      return require(candidate);
    } catch {
      // try the next location
    }
  }
  throw new Error(
    "puppeteer-core is not installed; the test recipe installs it under build/node-tools",
  );
}

function pathnameOf(url) {
  try {
    return new URL(url, "http://127.0.0.1").pathname;
  } catch {
    return String(url || "");
  }
}

function underSite(url) {
  const pathname = pathnameOf(url);
  if (!prefix) {
    return pathname.startsWith("/") && !pathname.startsWith("/nightly/") && pathname !== "/nightly";
  }
  return pathname === prefix || pathname === prefix + "/" || pathname.startsWith(prefix + "/");
}

function namesRoute(url, route) {
  const pathname = pathnameOf(url).replace(/\/$/, "") || "/";
  const expected = ((prefix || "") + route).replace(/\/$/, "") || "/";
  return pathname === expected;
}

async function searchAndCollect(page, query) {
  await page.click("#docs-search-input", { clickCount: 3 });
  await page.keyboard.press("Backspace");
  await page.type("#docs-search-input", query);
  await page.waitForSelector("#docs-search-results-wrapper a", { timeout: 5000 });
  return page.$$eval("#docs-search-results-wrapper a", (as) =>
    as.map((a) => a.getAttribute("href") || ""),
  );
}

const puppeteer = await loadPuppeteer();
if (!chromePath) {
  throw new Error("chrome path is required");
}
if (!fs.existsSync(path.join(publicDir, "index.html"))) {
  throw new Error("built site is missing: " + publicDir);
}

const { server, origin } = await serveSite(publicDir);
const browser = await puppeteer.launch({
  executablePath: chromePath,
  headless: "new",
  args: ["--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage"],
});

const home = origin + (prefix || "") + "/";
const cliPage = origin + (prefix || "") + "/reference/cli/";

try {
  const context = browser.defaultBrowserContext();
  await context.overridePermissions(origin, [
    "clipboard-read",
    "clipboard-write",
    "clipboard-sanitized-write",
  ]);

  const page = await browser.newPage();
  await page.setViewport({ width: 1280, height: 800 });
  await page.goto(home, { waitUntil: "networkidle0" });

  const hrefs = await searchAndCollect(page, pageQuery);
  if (hrefs.length === 0) {
    fail("search for '" + pageQuery + "' produced no result links");
  }
  for (const href of hrefs) {
    if (!underSite(href)) {
      fail(
        "search result link is not under " +
          (prefix || "/") +
          ": " +
          href +
          " (all hrefs: " +
          hrefs.join(", ") +
          ")",
      );
    }
  }
  console.log("search result hrefs: " + hrefs.join(", "));

  await Promise.all([
    page.waitForNavigation({ waitUntil: "networkidle0", timeout: 5000 }).catch(() => null),
    page.keyboard.press("Enter"),
  ]);
  const opened = page.url();
  if (!underSite(opened)) {
    fail("Enter opened an address that is not under " + (prefix || "/") + ": " + opened);
  } else {
    console.log("Enter opened: " + opened);
  }

  await page.goto(home, { waitUntil: "networkidle0" });
  const extraHrefs = await searchAndCollect(page, extraQuery);
  const extraHit = extraHrefs.find((href) => namesRoute(href, extraRoute));
  if (!extraHit) {
    fail(
      "search for '" +
        extraQuery +
        "' did not link " +
        extraRoute +
        " under " +
        (prefix || "/") +
        ": " +
        extraHrefs.join(", "),
    );
  } else if (!underSite(extraHit)) {
    fail("extra search entry is not under " + (prefix || "/") + ": " + extraHit);
  } else {
    console.log("extra search entry: " + extraHit);
  }

  const themeBefore = await page.$eval("#docs-theme-toggle", (el) => ({
    theme: el.getAttribute("data-theme"),
    glyph: (el.textContent || "").trim(),
  }));
  await page.click("#docs-theme-toggle");
  const themeAfter = await page.evaluate(() => ({
    button: document.getElementById("docs-theme-toggle").getAttribute("data-theme"),
    page: document.documentElement.getAttribute("data-theme"),
    glyph: (document.getElementById("docs-theme-toggle").textContent || "").trim(),
  }));
  const glyphOk =
    (themeAfter.button === "dark" && themeAfter.glyph === "\u2600") ||
    (themeAfter.button === "light" && themeAfter.glyph === "\u263E");
  if (
    !themeAfter.button ||
    themeAfter.button === themeBefore.theme ||
    themeAfter.page !== themeAfter.button ||
    !glyphOk
  ) {
    fail(
      "theme toggle did not switch: before=" +
        JSON.stringify(themeBefore) +
        " after=" +
        JSON.stringify(themeAfter),
    );
  } else {
    console.log("theme toggle switched to " + themeAfter.button + " glyph " + themeAfter.glyph);
  }

  const sectionSel = '.docs-nav-section[data-nav-key="core_debugging"] > .docs-nav-section-title';
  const section = await page.$(sectionSel);
  if (!section) {
    fail("sidebar section title is missing");
  } else {
    const expandedBefore = await page.$eval(sectionSel, (el) => el.getAttribute("aria-expanded"));
    await page.$eval(sectionSel, (el) => el.click());
    const expandedOnce = await page.$eval(sectionSel, (el) => el.getAttribute("aria-expanded"));
    await page.$eval(sectionSel, (el) => el.click());
    const expandedTwice = await page.$eval(sectionSel, (el) => el.getAttribute("aria-expanded"));
    if (expandedOnce === expandedBefore) {
      fail("one click did not toggle the sidebar section: " + expandedBefore);
    } else if (expandedTwice !== expandedBefore) {
      fail(
        "a second click did not restore the sidebar section: before=" +
          expandedBefore +
          " once=" +
          expandedOnce +
          " twice=" +
          expandedTwice,
      );
    } else {
      console.log("sidebar section opened and closed with one click each");
    }
  }

  await page.setViewport({ width: 400, height: 800 });
  await page.goto(home, { waitUntil: "networkidle0" });
  const drawerState = async () =>
    page.evaluate(() => {
      const toggle = document.querySelector(".docs-nav-drawer-toggle");
      const body = document.querySelector(".docs-nav-drawer-body");
      return {
        expanded: toggle ? toggle.getAttribute("aria-expanded") : null,
        open: body ? body.getAttribute("data-open") : null,
      };
    });
  const before = await drawerState();
  if (before.expanded !== "false" || before.open !== "false") {
    fail("menu did not start closed: " + JSON.stringify(before));
  }
  await page.$eval(".docs-nav-drawer-toggle", (el) => el.click());
  const openedDrawer = await drawerState();
  if (openedDrawer.expanded !== "true" || openedDrawer.open !== "true") {
    fail("one click did not open the menu at 400 px: " + JSON.stringify(openedDrawer));
  } else {
    await page.$eval(".docs-nav-drawer-toggle", (el) => el.click());
    const closedDrawer = await drawerState();
    if (closedDrawer.expanded !== "false" || closedDrawer.open !== "false") {
      fail("one click did not close the menu at 400 px: " + JSON.stringify(closedDrawer));
    } else {
      console.log("menu opened and closed at 400 px");
    }
  }

  await page.setViewport({ width: 1280, height: 800 });
  await page.goto(cliPage, { waitUntil: "networkidle0" });
  const copy = await page.$(".docs-ref-btn-copy");
  if (!copy) {
    fail("CLI reference has no .docs-ref-btn-copy button");
  } else {
    await copy.click();
    const copied = await page.$eval(".docs-ref-btn-copy", (el) => ({
      text: (el.textContent || "").trim(),
      flag: el.getAttribute("data-copied"),
    }));
    if (copied.text !== "Copied!" || copied.flag !== "true") {
      fail("reference copy button did not mark itself copied: " + JSON.stringify(copied));
    } else {
      console.log("reference copy button marked Copied!");
    }
  }

  const visibleBefore = await page.$$eval(".docs-cli-command", (secs) =>
    secs.filter((sec) => !sec.hidden).length,
  );
  // Each command section repeats the full command tree, so a real command
  // name still matches every section. A query that matches none of them
  // is what shows the filter is wired: every section hides.
  await page.click(".docs-ref-search");
  await page.type(".docs-ref-search", "zzzz-no-such-flag");
  const visibleAfter = await page.$$eval(".docs-cli-command", (secs) =>
    secs.filter((sec) => !sec.hidden).length,
  );
  if (visibleBefore === 0) {
    fail("CLI reference rendered no command sections");
  } else if (visibleAfter !== 0) {
    fail(
      "reference search did not filter commands: before=" +
        visibleBefore +
        " after=" +
        visibleAfter,
    );
  } else {
    console.log("reference search hid every command for a query that matches none");
  }
} finally {
  await browser.close();
  server.close();
}

if (process.exitCode) {
  process.exit(process.exitCode);
}
