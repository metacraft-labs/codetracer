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
##    (`allowLoopbackPort`). On a `file:` page the policy's 'self' is
##    every file on the disk, and `frame-src 'none'` lets an `srcdoc` frame
##    through, so the policy alone would load what lies beside a recording.
##
## Neither replaces the other. Electron keeps ONE listener per `webRequest`
## event and session: another rule for these events belongs in this module.
## https://www.electronjs.org/docs/latest/api/web-request

import std/[jsffi, sequtils, strutils]
from ../lib/system_code_fonts import isSystemFontFile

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

proc resolvedFilePath(url: cstring): cstring {.importjs: """((address) => {
    try {
      const u = new URL(address);
      return u.host ? '' : require('fs').realpathSync.native(require('url').fileURLToPath(u));
    } catch (e) { return ''; }
  })(#)""".}
  ## The file behind a `file:` URL with every link followed; "" when there is
  ## none, or when the URL names another machine.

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
    if (!inCheckout) return roots;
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

proc pathSeparator(): cstring {.importjs: "require('path').sep@".}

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
""".}

proc onRequest(session: JsObject; mayLoad: proc(url, resourceType: cstring): bool)
  {.importjs: """#.webRequest.onBeforeRequest((details, answer) =>
    { let refused = true;
      try { refused = !(#)(details.url, details.resourceType); } catch (e) {}
      if (refused) noteRefused(details.resourceType + ' ' + details.url);
      answer({ cancel: refused }); })""".}

proc onDocumentAnswer(session: JsObject; policy: cstring) {.importjs: """
  ((session, policy) => session.webRequest.onHeadersReceived((details, answer) => {
    if (details.resourceType !== 'mainFrame' && details.resourceType !== 'subFrame') {
      answer({});
      return;
    }
    const headers = {};
    for (const [name, value] of Object.entries(details.responseHeaders || {})) {
      if (name.toLowerCase() !== 'content-security-policy') headers[name] = value;
    }
    headers['Content-Security-Policy'] = [policy];
    answer({ responseHeaders: headers });
  }))(#, #)""".}

proc urlPart(url, part: cstring): cstring {.importjs:
  "((u, p) => { try { return new URL(u)[p]; } catch (e) { return ''; } })(#, #)".}

func fileAllowed*(path: string; roots: openArray[string];
                  resourceType, platform: string; separator = '/'): bool =
  ## Rule 2 for a file, by its resolved path. The one exception to the app's
  ## own folder is four named files (`lib/system_code_fonts`).
  liesIn(path, roots, separator) or isSystemFontFile(path, resourceType, platform)

const MarketplaceHost = "marketplace.codetracer.com"

proc requestAllowed*(url: string; roots: openArray[string];
                     resourceType = ""; platform = ""): bool =
  ## Rule 2, for one request. A scheme it does not name (`data:`, `blob:`, the
  ## developer tools' own) is the policy's to judge.
  case $urlPart(cstring(url), "protocol")
  of "file:":
    fileAllowed($resolvedFilePath(cstring(url)), roots, resourceType, platform,
                ($pathSeparator())[0])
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
  let roots = appRoots(appFolder)
  let platform = $hostPlatform()
  onRequest(session, proc(url, resourceType: cstring): bool =
    requestAllowed($url, roots, $resourceType, platform))
  onDocumentAnswer(session, cstring(PagePolicy))
