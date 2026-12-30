## What `index/page_policy` puts on a session, asked the way Electron asks it:
## a stand-in session keeps the two listeners, and each case calls them with a
## request's details. Files and servers are real ones. Run under node.

import std/[jsffi, unittest]
import ../index/page_policy
import ../lib/system_code_fonts

proc newSession(): JsObject {.importjs: """(() => { const s = { webRequest: {
    onBeforeRequest: (f) => { s.before = f; }, onHeadersReceived: (f) => { s.headers = f; } } };
    return s; })(@)""".}
proc verdict(s: JsObject; url, kind: cstring): cstring {.importjs: """((s, url, kind) => {
    let said = 'no answer';
    s.before({ url: url, resourceType: kind }, (a) => { said = a.cancel ? 'refused' : 'loads'; });
    return said; })(#, #, #)""".}
proc policyOf(s: JsObject; kind: cstring): cstring {.importjs: """((s, kind) => {
    let got = 'no answer';
    s.headers({ resourceType: kind, responseHeaders: { 'content-security-policy': ['weaker'], 'X-Kept': ['1'] } }, (a) => {
      const h = a.responseHeaders; got = h ? Object.keys(h).sort().join() + '=' + h['Content-Security-Policy'].join() : 'as it was'; });
    return got; })(#, #)""".}
proc scratch(): cstring {.importjs: """(() => { const fs = require('fs'), path = require('path');
    const d = fs.realpathSync(fs.mkdtempSync(path.join(require('os').tmpdir(), 'ct-rule-')));
    fs.mkdirSync(path.join(d, 'app')); fs.writeFileSync(path.join(d, 'app', 'ui.js'), 'x'); fs.writeFileSync(path.join(d, 'x.js'), 'x');
    return d; })(@)""".}
proc drop(folder: cstring) {.importjs: "require('fs').rmSync(#, { recursive: true, force: true })".}

const Kinds = ["mainFrame", "subFrame", "script", "stylesheet", "image", "font", "object", "xhr", "ping", "media", "webSocket", "other"]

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
      check ask("file://host/share/x.js", kind) == "refused"

  test "the policy goes with every document, in place of any other, and with nothing else":
    for kind in ["mainFrame", "subFrame"]:
      check $session.policyOf(cstring(kind)) == "Content-Security-Policy,X-Kept=" & PagePolicy
    check $session.policyOf("script") == "as it was"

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
