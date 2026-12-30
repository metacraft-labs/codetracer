## What `index/page_policy` puts on a session, asked the way Electron asks it:
## a stand-in session keeps the two listeners, and each case calls them with a
## request's details. Files and servers are real ones. Run under node.

import std/[jsffi, unittest]
import ../index/page_policy
import ../lib/[system_code_fonts, written_path]

proc newSession(): JsObject {.importjs: """(() => { const s = { webRequest: {
    onBeforeRequest: (f) => { s.before = f; }, onHeadersReceived: (f) => { s.headers = f; } } };
    return s; })(@)""".}
proc verdict(s: JsObject; url, kind: cstring): cstring {.importjs: """((s, url, kind) => {
    let said = 'no answer';
    s.before({ url: url, resourceType: kind }, (a) => { said = a.cancel ? 'refused' : 'loads'; });
    return said; })(#, #, #)""".}
proc onPlatform(name: cstring) {.importjs: "Object.defineProperty(process, 'platform', { value: # })".}
proc platformNow(): cstring {.importjs: "(process.platform@)".}
proc typeOf(s: JsObject; url, kind: cstring): cstring {.importjs: """((s, url, kind) => {
    let got = 'no answer';
    s.headers({ url: url, resourceType: kind, responseHeaders: { 'content-type': ['text/html'] } }, (a) => {
      got = a.responseHeaders ? JSON.stringify(a.responseHeaders) : 'as it was'; });
    return got; })(#, #, #)""".}
proc policyOf(s: JsObject; kind: cstring): cstring {.importjs: """((s, kind) => {
    let got = 'no answer';
    s.headers({ resourceType: kind, responseHeaders: { 'content-security-policy': ['weaker'], 'X-Kept': ['1'] } }, (a) => {
      const h = a.responseHeaders; got = h ? Object.keys(h).sort().join() + '=' + h['Content-Security-Policy'].join() : 'as it was'; });
    return got; })(#, #)""".}
proc scratch(): cstring {.importjs: """(() => { const fs = require('fs'), path = require('path');
    const d = fs.realpathSync(fs.mkdtempSync(path.join(require('os').tmpdir(), 'ct-rule-')));
    fs.mkdirSync(path.join(d, 'app')); for (const f of ['ui.js', 'index.html', 'subwindow.html', 'other.html']) fs.writeFileSync(path.join(d, 'app', f), 'x'); fs.mkdirSync(path.join(d, 'app', 'index.html.d')); fs.writeFileSync(path.join(d, 'app', 'index.html.d', 'x.html'), 'x'); fs.writeFileSync(path.join(d, 'x.js'), 'x');
    return d; })(@)""".}
proc drop(folder: cstring) {.importjs: "require('fs').rmSync(#, { recursive: true, force: true })".}

proc countCalls() {.importjs: """(() => { const fs = require('fs'); globalThis.fsCalls = [];
    for (const n of ['existsSync', 'statSync', 'lstatSync', 'openSync', 'readFileSync', 'readdirSync', 'accessSync', 'opendirSync', 'readlinkSync']) {
      const was = fs[n]; fs[n] = function (p) { fsCalls.push(n + ' ' + p); return was.apply(this, arguments); }; }
    const real = fs.realpathSync, native = real.native;
    fs.realpathSync = function (p) { fsCalls.push('realpath ' + p); return real.apply(this, arguments); };
    fs.realpathSync.native = function (p) { fsCalls.push('realpath ' + p); return native.apply(this, arguments); }; })(@)""".}
proc callsSoFar(): int {.importjs: "(fsCalls.length@)".}

const Documents = ["mainFrame", "subFrame"]
const Kinds = ["script", "stylesheet", "image", "font", "object", "xhr", "ping", "media", "webSocket", "other"]

suite "the page rules on a session":
  let root = $scratch()
  let session = newSession()
  installPagePolicy(session, root & "/app")
  proc ask(url: string; kind = "script"): string = $session.verdict(cstring(url), cstring(kind))

  test "a file loads from the app's folder and from nowhere else, whatever asks":
    for kind in Kinds:
      check ask("file://" & root & "/app/ui.js", kind) == "loads"
      for outside in ["/x.js", "/app/../x.js", "/app/%2e%2e/x.js", "/app/..%2fx.js", "/app/none.js"]:
        check ask("file://" & root & outside, kind) == "refused"
        for document in Documents: check ask("file://" & root & outside, document) == "refused"
      check ask("file://host/share/x.js", kind) == "refused"

  test "a window is one of the app's two pages, and nothing else":
    let app = "file://" & root & "/app/"
    for page in ["index.html", "subwindow.html", "index.html?a=1", "index.html#x", "public/../index.html"]:
      check ask(app & page, "mainFrame") == "loads"
    var alive = true
    allowLoopbackPort(4010, proc(): bool = alive)
    for url in [app & "other.html", app & "ui.js", app, app & "index.html/x", app & "index.html.d/x.html", app & "INDEX.html",
                "http://127.0.0.1:4010/", "http://127.0.0.1:4010/index.html", "https://marketplace.codetracer.com/", "https://example.com/",
                "devtools://devtools/bundled/devtools_app.html", "blob:file:///0c1d", "blob:null/0c1d", "data:text/html,x", "about:blank", "javascript:0", "filesystem:file:///temporary/x.html", "ftp://example.com/"]:
      check ask(url, "mainFrame") == "refused"
    for url in [app & "index.html", app & "other.html", "http://127.0.0.1:4010/", "https://marketplace.codetracer.com/", "blob:null/0c1d", "data:text/html,x"]:
      check ask(url, "subFrame") == "refused"
    check ask("http://127.0.0.1:4010/", "xhr") == "loads"
    alive = false

  test "the developer tools' addresses are for the developer tools alone":
    let files = appFiles(root & "/app")
    for kind in @Documents & @Kinds:
      check requestAllowed("devtools://devtools/bundled/x", files, kind, fromWindow = false)
      check not requestAllowed("devtools://devtools/bundled/x", files, kind, fromWindow = true)
      check ask("devtools://devtools/bundled/x", kind) == "refused"
    # Being the developer tools opens nothing else.
    for url in ["file://" & root & "/x.js", "http://127.0.0.1:4999/", "https://example.com/"]:
      check not requestAllowed(url, files, "script", fromWindow = false)
    check not requestAllowed("file://" & root & "/app/other.html", files, "mainFrame", fromWindow = false)

  test "an address outside the app is refused without asking the file system":
    countCalls()
    for url in ["file://server/share/x.js", "file:////server/share/x.js", "file://///server/share/x.js", "file:///%5C%5Cserver%5Cshare%5Cx.js",
                "file:///\\\\server\\share\\x.js", "file:///net/host/x.js", "file:///Network/Servers/host/x.js", "file:///home/other/x.js",
                "file://" & root & "/x.js", "file://" & root & "/app/../x.js", "file://" & root & "/app/%2e%2e/x.js", "file://" & root & "/app/..%2fx.js",
                "file://" & root & "/app-other/x.js", "file://" & root & "/app/a%00.js", "file://" & root & "/app/%zz.js", "file:///"]:
      for kind in ["script", "font", "image", "mainFrame"]: check ask(url, kind) == "refused"
    check callsSoFar() == 0
    check ask("file://" & root & "/app/ui.js") == "loads"
    check callsSoFar() == 1

  test "the policy goes with every document, in place of any other, and with nothing else":
    for kind in Documents:
      check $session.policyOf(cstring(kind)) == "Content-Security-Policy,X-Kept=" & PagePolicy
    check $session.policyOf("script") == "as it was"

  test "on macOS the system's font files are answered as fonts, and only they":
    let was = platformNow()
    let mac = newSession()
    onPlatform("darwin")
    installPagePolicy(mac, root & "/app")
    onPlatform(was)
    for face in SystemFontFaces:
      check $mac.typeOf(cstring("file://" & face.path), "font") == """{"Content-Type":["font/otf"]}"""
      check $mac.typeOf(cstring("file://" & face.path), "xhr") == "as it was"
      check $session.typeOf(cstring("file://" & face.path), "font") == "as it was"
    check $mac.typeOf(cstring("file://" & SystemFontFolder & "/other.otf"), "font") == "as it was"

  test "a local server is reached on 127.0.0.1 from when it is listed until it ends":
    var runs = true
    for kind in Kinds: check ask("http://127.0.0.1:4001/", kind) == "refused"
    allowLoopbackPort(4001, proc(): bool = runs)
    for kind in Kinds: check ask("http://127.0.0.1:4001/", kind) == "loads"
    check ask("ws://127.0.0.1:4001/", "webSocket") == "loads"
    check ask("http://127.0.0.1:4002/") == "refused"
    check ask("http://127.0.0.1/") == "refused"
    for name in ["localhost", "localhost.", "LOCALHOST.", "localhost%2e", "a.localhost", "ip6-localhost", "127.0.0.2", "0.0.0.0",
                 "[::1]", "[::]", "[::127.0.0.1]", "[::ffff:127.0.0.1]", "[::ffff:0.0.0.0]", "localtest.me"]:
      check ask("http://" & name & ":4001/") == "refused"
      check ask("ws://" & name & ":4001/", "webSocket") == "refused"
    runs = false
    check ask("http://127.0.0.1:4001/") == "refused"
    runs = true
    check ask("http://127.0.0.1:4001/") == "refused"

  test "of the network, only the marketplace, and only by https":
    check ask("https://marketplace.codetracer.com/v1", "xhr") == "loads"
    for url in ["http://marketplace.codetracer.com/", "wss://marketplace.codetracer.com/", "https://marketplace.codetracer.com:8443/",
                "https://marketplace.codetracer.com.example.com/", "https://marketplace.codetracer.com@example.com/", "https://example.com/"]:
      check ask(url, "xhr") == "refused"

  test "a question that fails is answered with a refusal":
    allowLoopbackPort(4003, proc(): bool = raise newException(ValueError, "gone"))
    check ask("http://127.0.0.1:4003/") == "refused"
    allowLoopbackPort(4003, proc(): bool = false)
    check ask("http://127.0.0.1:4003/") == "refused"
    check ask("file://" & root & "/app/ui.js") == "loads"
  drop(cstring(root))

suite "files on other systems":
  test "Windows: what an address names is read from its text":
    check writtenPath("file:///c:/Tools/ct/public/../ui.js", true) == "C:\\Tools\\ct\\ui.js"
    check writtenPath("file:///C:\\Tools\\ct/a%20b.css?v=1#x", true) == "C:\\Tools\\ct\\a b.css"
    for url in ["file://server/share/x", "file:////server/share/x", "file:///\\\\server\\share\\x", "file:///%5c%5cserver/x", "file:///\\\\?\\C:\\x",
                "file:////?/C:/x", "file:///\\\\.\\pipe\\x", "file:////./pipe/x", "file:///Tools/x", "file:///C:x", "file:///C:/../../x",
                "file:///C:/a/ui.js::$DATA", "file:///C:/a/ui.js.", "file:///C:/a/ui.js%20", "file:///C:/a/%2e%2e%5cx", "http://a/x",
                "file:///C:/a/NUL", "file:///C:/a/com1.js", "file:///C:/aux/x.js", "file:///C:/a/Lpt9.tar.gz",
                "file:///C:/a/COM%C2%B9", "file:///C:/a/com%c2%b2.js", "file:///C:/a/LPT\u00B3.txt"]:
      check writtenPath(url, true) == ""
    for url in ["file:///C:/a/null.js", "file:///C:/a/com.js", "file:///C:/console/x.js", "file:///C:/a/com10.js", "file:///C:/a/com%C2%B9%C2%B9.js", "file:///C:/a/com%C3%A9.js"]:
      check writtenPath(url, true) != ""
    let roots = writtenRoots("c:\\Tools\\ct", @["C:\\Tools\\ct"], true)
    check fileAllowed(writtenPath("file:///C:/tools/CT/ui.js", true), roots, "script", "win32", '\\')
    check not fileAllowed(writtenPath("file:///C:/tools/ct/../x.js", true), roots, "script", "win32", '\\')
  test "Windows: a drive letter and names compare without case, and folders whole":
    for path in ["C:\\Tools\\ct\\index.html", "c:\\tools\\ct\\public\\x.css", "C:\\TOOLS\\CT"]:
      check fileAllowed(path, ["c:\\tools\\ct"], "script", "win32", '\\')
    for path in ["C:\\tools\\ct-other\\x.js", "C:\\tools\\x.js", "D:\\tools\\ct\\x.js", ""]:
      check not fileAllowed(path, ["c:\\tools\\ct"], "script", "win32", '\\')
  test "elsewhere case counts":
    check not fileAllowed("/App/x.js", ["/app"], "script", "linux")
  test "SF Mono's files pass the rule on macOS, as fonts":
    for face in SystemFontFaces:
      check fileAllowed(face.path, ["/app"], "font", "darwin")
      check not fileAllowed(face.path, ["/app"], "script", "darwin")
      check not fileAllowed(face.path, ["/app"], "font", "linux")
