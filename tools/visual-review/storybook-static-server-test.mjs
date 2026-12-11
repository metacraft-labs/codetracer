#!/usr/bin/env node
// storybook-static-server-test.mjs — what the capture tool's static StoryBook
// server answers (tools/visual-review/storybook-static-server.mjs), over real
// HTTP against a throwaway build directory. Node alone: no browser, no
// Playwright, no StoryBook build.
//
// The server answers `/favicon.ico` although a StoryBook build has no such
// file: a full Chromium asks for it on a run's first page, and the 404 it got
// was a console error the render check's judge refused that capture over.
// These tests hold the other half too: that exception is that one path only,
// so every file a story loads and the build lacks is still a 404 the judge
// sees, and nothing outside the build is served.
// tools/visual-review/capture-storybook-test.mjs runs the capture tool itself.
//
// Usage: node tools/visual-review/storybook-static-server-test.mjs

import { after, before, describe, test } from "node:test";
import assert from "node:assert/strict";
import { request } from "node:http";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

import { FAVICON_PATH, contentTypeOf, insideRoot, serveStorybookStatic } from "./storybook-static-server.mjs";

// A browser asks this server for exactly these bytes, so the tests send
// requests with Node's `http.request`, which sends the path as written (a
// `fetch` would resolve `..` segments before they reach the server).
function ask(port, path, method = "GET") {
  return new Promise((resolvePromise, reject) => {
    const req = request({ host: "127.0.0.1", port, path, method }, (res) => {
      const chunks = [];
      res.on("data", (chunk) => chunks.push(chunk));
      res.on("end", () => resolvePromise({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }));
      res.on("error", reject);
    });
    req.on("error", reject);
    req.end();
  });
}

function write(path, content) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
}

const SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1"/>\n';
// An ICO header (reserved 0, type 1, one image), enough to tell the bytes apart.
const ICO = Buffer.from([0, 0, 1, 0, 1, 0, 16, 16, 0, 0, 1, 0, 32, 0]);
const SECRET = "not part of the StoryBook build\n";

let scratch;
// Three builds: StoryBook's own file set (favicon.svg, no favicon.ico), one
// that does ship a favicon.ico, and one with no icon at all.
const builds = {};
const servers = [];

async function serve(dir) {
  const server = await serveStorybookStatic(dir);
  servers.push(server);
  return server.address().port;
}

before(async () => {
  scratch = mkdtempSync(join(tmpdir(), "storybook-static-server-test-"));
  // `static` and, beside it, `static-other`: a name that STARTS with the
  // build's, which a prefix comparison would take for a path inside it.
  const svgOnly = join(scratch, "static");
  write(join(svgOnly, "iframe.html"), "<!doctype html><p>story</p>\n");
  write(join(svgOnly, "index.html"), "<!doctype html><p>manager</p>\n");
  write(join(svgOnly, "favicon.svg"), SVG);
  write(join(svgOnly, "sb-manager", "runtime.mjs"), "export {};\n");
  write(join(svgOnly, "frontend", "styles", "default_dark_theme_electron.css"), "body {}\n");
  write(join(svgOnly, "panel", "index.html"), "<!doctype html><p>panel</p>\n");
  write(join(scratch, "static-other", "secret.txt"), SECRET);
  write(join(scratch, "secret.txt"), SECRET);
  builds.svgOnly = await serve(svgOnly);

  const withIco = join(scratch, "with-ico");
  write(join(withIco, "favicon.ico"), ICO);
  write(join(withIco, "favicon.svg"), SVG);
  builds.withIco = await serve(withIco);

  const noIcon = join(scratch, "no-icon");
  write(join(noIcon, "iframe.html"), "<!doctype html><p>story</p>\n");
  builds.noIcon = await serve(noIcon);
});

after(() => {
  for (const server of servers) {
    server.close();
    server.closeAllConnections();
  }
  if (scratch) rmSync(scratch, { recursive: true, force: true });
});

describe("the build's files", () => {
  test("are served as they are, the story's query ignored", async () => {
    const res = await ask(builds.svgOnly, "/iframe.html?id=codetracer-panels--build&viewMode=story&globals=theme:dark");
    assert.equal(res.status, 200);
    assert.equal(res.headers["content-type"], "text/html");
    assert.equal(res.body.toString(), "<!doctype html><p>story</p>\n");
    assert.equal(Number(res.headers["content-length"]), res.body.length);
  });

  test("carry the type the browser holds them to", async () => {
    assert.equal((await ask(builds.svgOnly, "/sb-manager/runtime.mjs")).headers["content-type"], "text/javascript");
    assert.equal((await ask(builds.svgOnly, "/frontend/styles/default_dark_theme_electron.css")).headers["content-type"], "text/css");
    assert.equal(contentTypeOf("/x/FONT.WOFF2"), "font/woff2");
    assert.equal(contentTypeOf("/x/no-extension"), "application/octet-stream");
  });

  test("a directory serves its index.html", async () => {
    assert.equal((await ask(builds.svgOnly, "/")).body.toString(), "<!doctype html><p>manager</p>\n");
    assert.equal((await ask(builds.svgOnly, "/panel/")).body.toString(), "<!doctype html><p>panel</p>\n");
    assert.equal((await ask(builds.svgOnly, "/panel")).body.toString(), "<!doctype html><p>panel</p>\n");
  });

  test("HEAD answers the headers and no body", async () => {
    const res = await ask(builds.svgOnly, "/iframe.html", "HEAD");
    assert.equal(res.status, 200);
    assert.equal(Number(res.headers["content-length"]), "<!doctype html><p>story</p>\n".length);
    assert.equal(res.body.length, 0);
  });

  test("a method that is not GET or HEAD is refused", async () => {
    const res = await ask(builds.svgOnly, "/iframe.html", "POST");
    assert.equal(res.status, 405);
    assert.equal(res.headers.allow, "GET, HEAD");
  });
});

describe("a file the build does not have", () => {
  test("is a 404, which the judge sees and fails the story over", async () => {
    assert.equal((await ask(builds.svgOnly, "/dist/components.js")).status, 404);
    assert.equal((await ask(builds.svgOnly, "/favicon.png")).status, 404);
  });

  test("is a 404 at /favicon.ico anywhere but the root: only the browser's own request is answered", async () => {
    assert.equal((await ask(builds.svgOnly, "/panel/favicon.ico")).status, 404);
    assert.equal((await ask(builds.svgOnly, "/favicon.ico/")).status, 404);
  });
});

describe(`${FAVICON_PATH}, which a full Chromium asks for on its own`, () => {
  test("is the build's favicon.svg when, like a StoryBook build, it has no favicon.ico", async () => {
    const res = await ask(builds.svgOnly, FAVICON_PATH);
    assert.equal(res.status, 200);
    assert.equal(res.headers["content-type"], "image/svg+xml");
    assert.equal(res.body.toString(), SVG);
  });

  test("ignores a query, as the files do", async () => {
    assert.equal((await ask(builds.svgOnly, `${FAVICON_PATH}?v=2`)).status, 200);
  });

  test("is the build's own favicon.ico when it has one", async () => {
    const res = await ask(builds.withIco, FAVICON_PATH);
    assert.equal(res.status, 200);
    assert.equal(res.headers["content-type"], "image/vnd.microsoft.icon");
    assert.deepEqual(res.body, ICO);
  });

  test("is 204 No Content when the build has no icon at all", async () => {
    const res = await ask(builds.noIcon, FAVICON_PATH);
    assert.equal(res.status, 204);
    assert.equal(res.body.length, 0);
    const head = await ask(builds.noIcon, FAVICON_PATH, "HEAD");
    assert.equal(head.status, 204);
  });
});

describe("nothing outside the build", () => {
  for (const path of [
    "/..%2fsecret.txt",
    "/..%2Fstatic-other%2Fsecret.txt",
    "/%2e%2e%2fsecret.txt",
    "/panel/..%2f..%2fsecret.txt",
    "/..%5csecret.txt",
  ]) {
    test(`is served for ${path}`, async () => {
      const res = await ask(builds.svgOnly, path);
      assert.ok(res.status === 403 || res.status === 404, `${path}: ${res.status}`);
      assert.ok(!res.body.toString().includes(SECRET.trim()), `${path} served a file outside the build`);
    });
  }

  test("is served for a raw ../ path (the URL parser resolves it inside the build)", async () => {
    const res = await ask(builds.svgOnly, "/../secret.txt");
    assert.equal(res.status, 404);
    assert.ok(!res.body.toString().includes(SECRET.trim()));
  });

  test("insideRoot compares by path, not by prefix", () => {
    const root = join(scratch, "static");
    assert.equal(insideRoot(root, "/../static-other/secret.txt"), null);
    assert.equal(insideRoot(root, "/../secret.txt"), null);
    assert.equal(insideRoot(root, "/a/../../secret.txt"), null);
    assert.equal(insideRoot(root, "/"), root);
    assert.equal(insideRoot(root, "/a/../iframe.html"), join(root, "iframe.html"));
    assert.equal(insideRoot(root, "/..hidden/file"), join(root, "..hidden", "file"));
  });
});

describe("a request that names no file", () => {
  test("with a malformed escape is a 400", async () => {
    assert.equal((await ask(builds.svgOnly, "/%E0%A4%A")).status, 400);
  });

  test("with a NUL is a 400", async () => {
    assert.equal((await ask(builds.svgOnly, "/iframe.html%00.txt")).status, 400);
  });
});

describe("serveStorybookStatic", () => {
  test("refuses a port another server has (the capture's --port)", async () => {
    await assert.rejects(serveStorybookStatic(join(scratch, "static"), { port: builds.svgOnly }), { code: "EADDRINUSE" });
  });

  test("refuses a directory that is not there", async () => {
    await assert.rejects(serveStorybookStatic(join(scratch, "no-such-build")), /is not a directory/);
  });

  test("listens on the loopback interface", async () => {
    const server = servers[0];
    assert.equal(server.address().address, "127.0.0.1");
  });
});
