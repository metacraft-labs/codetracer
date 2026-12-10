// The capture tool's web server for the static StoryBook
// (`storybook/storybook-static`, which `just storybook-build` writes):
// `serveStorybookStatic(dir, { port, host })`.
//
// Files are served as they are on disk. A file that is not there is a 404,
// which the render check's judge sees (`HTTP 404`, or the console error a
// failed load logs) and fails the story over: a story that loads something
// the build lacks is broken, and its capture is refused. With one exception,
// the icon the browser asks for on its own.
//
// `/favicon.ico`. A browser asks the page's origin for `/favicon.ico` when
// the page names no icon
// (https://html.spec.whatwg.org/multipage/links.html#rel-icon), and
// StoryBook's `iframe.html` names none. A full Chromium -- the system browser
// `capture-storybook.mjs` prefers (`chromiumExecutable()`), or any Chromium
// that is not Playwright's headless shell -- asks on the first page it opens
// in a run. A StoryBook build ships `favicon.svg` and no `favicon.ico`, so the
// `python3 -m http.server` this replaces answered 404 there, Chromium logged
// "Failed to load resource: the server responded with a status of 404" as a
// console error, and the judge refused the FIRST capture of every run,
// whatever story it showed. (Chromium remembers the failure and the later
// pages of the run did not ask again, so every other capture passed.) No
// story asks for that file, so this server answers it as a build with an icon
// would: with the build's own `favicon.ico` when it has one, else with its
// `favicon.svg` (`image/svg+xml`), else `204 No Content`. Only that path is
// answered so; every file a story loads is judged as strictly as before.
//
// A SEPARATE MODULE, not a function inside the capture script, so that it is
// testable without a browser (`storybook-static-server-test.mjs`): the capture
// script resolves Playwright when it is imported. It imports nothing but
// Node's own modules.

import { createServer } from "node:http";
import { createReadStream, statSync } from "node:fs";
import { extname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { pipeline } from "node:stream";

// The path a browser asks for an icon at when the page names none.
export const FAVICON_PATH = "/favicon.ico";

// The content type of each file a StoryBook build serves, by extension;
// anything else is `application/octet-stream`. The ones a browser holds to
// their type: a module script must be JavaScript, a stylesheet `text/css`, an
// SVG `image/svg+xml` and streamed WebAssembly `application/wasm`
// (https://html.spec.whatwg.org/multipage/scripting.html#scriptingLanguages).
export const CONTENT_TYPES = {
  ".html": "text/html",
  ".htm": "text/html",
  ".js": "text/javascript",
  ".mjs": "text/javascript",
  ".cjs": "text/javascript",
  ".css": "text/css",
  ".json": "application/json",
  ".map": "application/json",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".gif": "image/gif",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".webp": "image/webp",
  ".ico": "image/vnd.microsoft.icon",
  ".woff": "font/woff",
  ".woff2": "font/woff2",
  ".ttf": "font/ttf",
  ".otf": "font/otf",
  ".wasm": "application/wasm",
  ".txt": "text/plain",
  ".md": "text/markdown",
};

export function contentTypeOf(path) {
  return CONTENT_TYPES[extname(path).toLowerCase()] ?? "application/octet-stream";
}

// insideRoot(root, path) -> the file a URL path names inside `root`, or null
// when the path, once decoded and resolved, leaves it (`/..%2fsecret`: the URL
// parser removes `..` segments, but not one spelled with an encoded slash).
// Compared by `relative`, not by prefix: `<root>-other/x` starts with `<root>`
// and is not inside it.
export function insideRoot(root, path) {
  const file = resolve(root, `.${sep}${path}`);
  const rel = relative(root, file);
  if (rel === ".." || rel.startsWith(`..${sep}`) || isAbsolute(rel)) return null;
  return file;
}

// fileAt(path) -> { path, size } of the file to serve for `path` (a
// directory's `index.html`), or null when there is none: missing, not a
// regular file, or not readable as far as `stat` can tell.
function fileAt(path) {
  try {
    let stat = statSync(path);
    if (stat.isDirectory()) {
      path = join(path, "index.html");
      stat = statSync(path);
    }
    return stat.isFile() ? { path, size: stat.size } : null;
  } catch {
    return null;
  }
}

function send(req, res, file, type) {
  const headers = { "content-type": type, "content-length": file.size };
  if (req.method === "HEAD") {
    res.writeHead(200, headers).end();
    return;
  }
  const stream = createReadStream(file.path);
  // The headers go out once the file is open, so a file `stat` saw but that
  // cannot be read is still a 404 and not a 200 with no body.
  stream.once("error", (error) => {
    if (!res.headersSent) res.writeHead(404).end("not found");
    else res.destroy(error);
  });
  stream.once("open", () => {
    res.writeHead(200, headers);
    // `pipeline` closes the file when the browser goes away mid-response.
    pipeline(stream, res, () => {});
  });
}

// storybookStaticHandler(dir) -> the request listener that serves `dir`
// (see the header for what it answers, and why `/favicon.ico` differs).
export function storybookStaticHandler(dir) {
  const root = resolve(dir);
  return (req, res) => {
    if (req.method !== "GET" && req.method !== "HEAD") {
      res.writeHead(405, { allow: "GET, HEAD" }).end();
      return;
    }
    let path;
    try {
      // The query (`?id=<story>&globals=...`) names a story, not a file.
      path = decodeURIComponent(new URL(req.url, "http://localhost").pathname);
    } catch {
      res.writeHead(400).end("bad request: malformed path");
      return;
    }
    if (path.includes("\0")) {
      res.writeHead(400).end("bad request: NUL in path");
      return;
    }
    const target = insideRoot(root, path);
    if (target === null) {
      res.writeHead(403).end("forbidden: outside the StoryBook build");
      return;
    }
    const file = fileAt(target);
    if (file) {
      send(req, res, file, contentTypeOf(file.path));
      return;
    }
    if (path === FAVICON_PATH) {
      const svg = fileAt(join(root, "favicon.svg"));
      if (svg) send(req, res, svg, CONTENT_TYPES[".svg"]);
      else res.writeHead(204).end();
      return;
    }
    res.writeHead(404).end("not found");
  };
}

// serveStorybookStatic(dir, { port, host }) -> a listening `http.Server`.
// `port` 0 (the default) takes any free port (`server.address().port`); the
// host defaults to the loopback interface, as the capture's browser is local.
// Rejects when `dir` is not a directory or the port cannot be listened on
// (EADDRINUSE: another server, such as a running StoryBook, has it).
export function serveStorybookStatic(dir, { port = 0, host = "127.0.0.1" } = {}) {
  let isDirectory = false;
  try {
    isDirectory = statSync(dir).isDirectory();
  } catch {
    isDirectory = false;
  }
  if (!isDirectory) return Promise.reject(new Error(`${dir} is not a directory: nothing to serve`));
  const server = createServer(storybookStaticHandler(dir));
  return new Promise((resolvePromise, reject) => {
    server.once("error", reject);
    server.listen(port, host, () => {
      server.off("error", reject);
      resolvePromise(server);
    });
  });
}
