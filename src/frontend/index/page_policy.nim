## What a desktop window's page may load, run and connect to.
##
## Two rules on the session every window uses, set once before the first
## window opens (`installPagePolicy`):
##
## 1. Every document, the page and its frames, is answered with the Content
##    Security Policy below as a response header. It also reaches the `file:`
##    pages the windows load. `index.html` and `subwindow.html` carry the same
##    text in a `<meta>`; `src/frontend/tests/pagePolicy.test.mjs` keeps them
##    equal.
## 2. A `file:` request, for any kind of resource, is answered only from the
##    app's own folder, and a network request only to the extension marketplace
##    or to 127.0.0.1 on a port where a server of this program runs now
##    (`allowLoopbackPort`). A window itself is one of the app's two pages. On a `file:` page the policy's 'self' is
##    every file on the disk, and `frame-src 'none'` lets an `srcdoc` frame
##    through, so the policy alone would load what lies beside a recording.
##
## Neither replaces the other. Electron keeps ONE listener per `webRequest`
## event and session: another rule for these events belongs in this module.
## https://www.electronjs.org/docs/latest/api/web-request

import std/[jsffi, sequtils, strutils]
from ../lib/system_code_fonts import isSystemFontFile, SystemFontMimeType
from ../lib/written_path import plainPath, writtenPath

const PagePolicy* =
  "default-src 'self'; script-src 'self'; " &
  "style-src 'self' 'unsafe-inline'; img-src 'self' data:; " &
  "connect-src 'self' http://127.0.0.1:* ws://127.0.0.1:* " &
  "https://marketplace.codetracer.com; " &
  "object-src 'none'; frame-src 'none'; base-uri 'none'; form-action 'none'"
  ## No inline script or handler, no eval, nothing remote but the extension
  ## marketplace's answers. A loopback port is known only once its server
  ## runs, after the page has loaded, so the policy names any port and rule 2
  ## judges each one.

func liesIn*(path: string; roots: openArray[string]; separator = '/'): bool =
  ## Whether the RESOLVED `path` is one of the resolved `roots` or below one.
  ## Windows paths compare without case: a drive is `c:` or `C:` depending on
  ## who wrote it, and the file system does not tell them apart.
  func folded(p: string): string = (if separator == '\\': p.toLowerAscii else: p)
  if path.len == 0: return false
  for root in roots:
    if root.len > 1 and (folded(path) == folded(root) or
        folded(path).startsWith(folded(root) & separator)):
      return true

type LoopbackServer = object
  port: string
  alive: proc(): bool

var loopbackServers: seq[LoopbackServer]
  ## The live list. Only main-process code adds to it: no message from a page
  ## reaches `allowLoopbackPort`.

proc allowLoopbackPort*(port: int; alive: proc(): bool) =
  ## `port` on 127.0.0.1 is a server this program started for its page and has
  ## seen listening. `alive` says whether that server still runs. It is asked
  ## at every request, so the port is refused from the moment the server ends,
  ## a crash included, whoever listens there next.
  if port notin 1 .. 65535 or alive.isNil: return
  loopbackServers.keepItIf(it.port != $port)
  loopbackServers.add LoopbackServer(port: $port, alive: alive)

proc loopbackPortAllowed(port: string): bool =
  # A server that has ended is dropped for good: `alive` answering "yes"
  # again would be about another server.
  loopbackServers.keepItIf(it.alive())
  loopbackServers.anyIt(it.port == port)

proc resolvedFilePath(path: cstring): cstring {.importjs: """((path) => {
    try { return require('fs').realpathSync.native(path); } catch (e) { return ''; }
  })(#)""".}
  ## `path` with every link followed; "" when there is no such file.

proc folderRoots(folder, store: cstring): seq[cstring] {.importjs: """((folder, store) => {
    const fs = require('fs'), path = require('path');
    const app = fs.realpathSync.native(folder), roots = [app];
    const add = (at) => { try { roots.push(fs.realpathSync.native(at)); } catch (e) {} };
    if (store !== '' && app.startsWith(store + path.sep)) {
      const kept = (at) => at !== '' && at.startsWith(store + path.sep);
      const real = (at) => { try { return fs.realpathSync.native(at); } catch (e) { return ''; } };
      const libraries = real(path.join(app, 'node_modules'));
      if (kept(libraries)) roots.push(libraries);
      const known = path.join('public', 'window', 'bootstrap.js');
      const page = real(path.join(app, known));
      if (kept(page) && page.endsWith(path.sep + known)) {
        roots.push(page.slice(0, -path.join('window', 'bootstrap.js').length - 1));
      }
      return roots;
    }
    const checkout = path.dirname(path.dirname(app));
    const inCheckout = path.basename(path.dirname(app)) === 'src' &&
      ['repro.nim', 'src/frontend/index.nim'].every((f) => fs.existsSync(path.join(checkout, f)));
    if (!inCheckout) {
      // Follow top-level symlinks so a test override prefix (prefixWithout)
      // also allows the real build directory its entries link into.
      try {
        for (const entry of fs.readdirSync(app, { withFileTypes: true })) {
          if (entry.isSymbolicLink()) {
            try {
              const real = fs.realpathSync.native(path.join(app, entry.name));
              if (real !== app) roots.push(real);
            } catch (e) {}
          }
        }
      } catch (e) {}
      return roots;
    }
    add(path.join(checkout, 'libs', 'codetracer-design-system'));
    const linksUnder = (dir, depth) => {
      for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
        const at = path.join(dir, entry.name);
        if (entry.isSymbolicLink()) add(at);
        else if (entry.isDirectory() && depth > 0) linksUnder(at, depth - 1);
      }
    };
    const libraries = path.join(app, 'public', 'third_party');
    if (fs.existsSync(libraries)) linksUnder(libraries, 2);
    return roots;
  })(#, #)""".}

proc appRoots*(folder: string; store = "/nix/store"): seq[string] =
  ## Where the app's own files lie, every link followed; read once, at start.
  ##
  ## A packaged app has ONE folder and nothing else; a link in it is followed
  ## as long as it ends inside that folder (the macOS app's libraries).
  ##
  ## The Nix package's folder joins several store paths by links, so two more
  ## count as its own, each found through the app's own link: the `public`
  ## folder its files come from, and its `node_modules`. The store is
  ## read-only, and a link there is the package's.
  ##
  ## An app started from its
  ## build folder in a source checkout (`<checkout>/src/<build>`) also reads
  ## two things beside it, by name: the design system's fonts
  ## (`<checkout>/libs/codetracer-design-system`), and what the links under
  ## its `public/third_party` lead to, its JavaScript libraries.
  for root in folderRoots(cstring(folder), cstring(store)): result.add $root

func writtenRoots*(folder: string; roots: seq[string]; windows = false): seq[string] =
  ## The folders an address may name before the file system is asked: `roots`,
  ## and the same ones as the page writes them, which is from the folder it was
  ## loaded from (`folder` may itself be reached through a link).
  result = roots
  let written = plainPath(folder, windows)
  if written.len == 0: return
  result.add written
  const Fonts = "libs/codetracer-design-system"
  # More than the app's own folder: a source checkout, or the Nix package,
  # beside which this names nothing.
  if roots.len > 1: result.add plainPath(folder & "/../../" & Fonts, windows)


proc hostPlatform(): cstring {.importjs: "(process.platform@)".}

# The first requests refused, from the very start of the window: what the
# window tests read (`page-policy.spec.ts`), since a page cannot say what
# was refused before anything in it listened.
{.emit: """
const refusedRequests = [];
function noteRefused(what) {
  if (refusedRequests.length < 200) refusedRequests.push(String(what).slice(0, 300));
}
globalThis.__ctRefusedRequests = refusedRequests;
// Whoever cannot be told is taken for a window, which may do less.
function askedByWindow(details) {
  try {
    if (typeof details.webContentsId !== 'number') return true;
    return require('electron').BrowserWindow.getAllWindows().some((w) => w.webContents.id === details.webContentsId);
  } catch (e) { return true; }
}
""".}

proc onRequest(session: JsObject; mayLoad: proc(url, resourceType: cstring; fromWindow: bool): bool)
  {.importjs: """#.webRequest.onBeforeRequest((details, answer) =>
    { let refused = true;
      try { refused = !(#)(details.url, details.resourceType, askedByWindow(details)); } catch (e) {}
      if (refused) noteRefused(details.resourceType + ' ' + details.url);
      answer({ cancel: refused }); })""".}

proc onAnswer(session: JsObject; policy, fontType: cstring;
              isSystemFont: proc(url, resourceType: cstring): bool) {.importjs: """
  ((session, policy, fontType, isSystemFont) => session.webRequest.onHeadersReceived((details, answer) => {
    const document = details.resourceType === 'mainFrame' || details.resourceType === 'subFrame';
    let font = false;
    try { font = !document && isSystemFont(details.url, details.resourceType); } catch (e) {}
    if (!document && !font) { answer({}); return; }
    const name = document ? 'Content-Security-Policy' : 'Content-Type';
    const headers = {};
    for (const [key, value] of Object.entries(details.responseHeaders || {})) {
      if (key.toLowerCase() !== name.toLowerCase()) headers[key] = value;
    }
    headers[name] = [document ? policy : fontType];
    answer({ responseHeaders: headers });
  }))(#, #, #, #)""".}
  ## The policy goes with every document; the system's font files are
  ## answered as fonts and as nothing else.

proc urlPart(url, part: cstring): cstring {.importjs:
  "((u, p) => { try { return new URL(u)[p]; } catch (e) { return ''; } })(#, #)".}

func fileAllowed*(path: string; roots: openArray[string];
                  resourceType, platform: string; separator = '/'): bool =
  ## Rule 2 for a file, by its resolved path. The one exception to the app's
  ## own folder is four named files (`lib/system_code_fonts`).
  liesIn(path, roots, separator) or isSystemFontFile(path, resourceType, platform)

const MarketplaceHost = "marketplace.codetracer.com"

func samePath(path, other: string; windows: bool): bool =
  path.len > 0 and
    (if windows: path.toLowerAscii == other.toLowerAscii else: path == other)

type AppFiles* = object
  ## Where the app's files lie: as addresses name them, and resolved.
  written*, resolved*: seq[string]
  pages*: seq[string]
    ## The files a window or a frame may BE, as addresses name them.

const WindowPages* = ["index.html", "subwindow.html"]
  ## What `index/window` and `index/install` load.

proc appFiles*(folder: string; store = "/nix/store"; platform = ""): AppFiles =
  let roots = appRoots(folder, store)
  result = AppFiles(written: writtenRoots(folder, roots, platform == "win32"), resolved: roots)
  for page in WindowPages:
    result.pages.add plainPath(folder & "/" & page, platform == "win32")

proc fileRequestAllowed(url: string; files: AppFiles; resourceType, platform: string): bool =
  ## Judged twice. First as written, by its text alone: an address outside the
  ## app is refused without a file-system call, since such a call can reach
  ## another machine (`lib/written_path`). Then with every link followed.
  let windows = platform == "win32"
  let separator = if windows: '\\' else: '/'
  let written = writtenPath(url, windows)
  written.len > 0 and
    fileAllowed(written, files.written, resourceType, platform, separator) and
    fileAllowed($resolvedFilePath(cstring(written)), files.resolved, resourceType, platform, separator)

proc requestAllowed*(url: string; files: AppFiles;
                     resourceType = ""; platform = ""; fromWindow = true): bool =
  ## Rule 2, for one request. `fromWindow`: one of the app's windows asks, and
  ## not the developer tools, which share the session with the window they
  ## belong to.
  let scheme = $urlPart(cstring(url), "protocol")
  # A whole document is one of the app's two pages, by whatever scheme: 'self'
  # in the policy means the document's own origin, so a window that went to a
  # permitted server would run that server's scripts, with Node. A frame only
  # shows what the page writes into it (`srcdoc`), which asks for nothing.
  if not fromWindow and scheme == "devtools:": return true
  if resourceType == "subFrame": return false
  if resourceType == "mainFrame":
    let windows = platform == "win32"
    return scheme == "file:" and
      files.pages.anyIt(samePath(writtenPath(url, windows), it, windows)) and
      fileRequestAllowed(url, files, resourceType, platform)
  # A scheme not named here (`data:`, `blob:`) is the policy's to judge.
  case scheme
  of "devtools:": false
  of "file:": fileRequestAllowed(url, files, resourceType, platform)
  of "http:", "https:", "ws:", "wss:":
    # Named hosts, not refused ones: this machine has too many names to list
    # (`localhost.`, `[::127.0.0.1]`, any DNS name that points here), and a
    # worker has no policy of its own that would refuse the rest.
    case $urlPart(cstring(url), "hostname")
    of "127.0.0.1": loopbackPortAllowed($urlPart(cstring(url), "port"))
    of MarketplaceHost: url.startsWith("https://" & MarketplaceHost & "/")
    else: false
  else: true

proc installPagePolicy*(session: JsObject; appFolder: string) =
  ## Set both rules on `session`; `appFolder` holds the windows' pages.
  ## The session's permission handlers are the window guard's, not set here:
  ## Electron keeps one of each.
  let platform = $hostPlatform()
  let files = appFiles(appFolder, platform = platform)
  onRequest(session, proc(url, resourceType: cstring; fromWindow: bool): bool =
    requestAllowed($url, files, $resourceType, platform, fromWindow))
  onAnswer(session, cstring(PagePolicy), cstring(SystemFontMimeType),
    proc(url, resourceType: cstring): bool =
      isSystemFontFile(writtenPath($url, platform == "win32"), $resourceType, platform))
