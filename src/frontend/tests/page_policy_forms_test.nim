## Which files a window may load in each form CodeTracer is installed in
## (`index/page_policy`): every file of the app loads, however the form lays
## it out, and a link that leaves the app is refused.
##
## Each case builds the form's layout, links included, in a scratch folder:
## the real file system resolves them, as in the product. Run under node.

import std/[jsffi, strutils, unittest]
import ../index/page_policy

proc scratch(): cstring {.importjs: "(require('fs').realpathSync(require('fs').mkdtempSync(require('path').join(require('os').tmpdir(), 'ct-forms-')))@)".}
proc put(file: cstring) {.importjs: "((f) => { const fs = require('fs'); fs.mkdirSync(require('path').dirname(f), { recursive: true }); fs.writeFileSync(f, 'x'); })(#)".}
proc link(target, at: cstring) {.importjs: "((t, a) => { const fs = require('fs'); fs.mkdirSync(require('path').dirname(a), { recursive: true }); fs.symlinkSync(t, a); })(#, #)".}
proc drop(folder: cstring) {.importjs: "require('fs').rmSync(#, { recursive: true, force: true })".}
proc urlOf(file: cstring): cstring {.importjs: "require('url').pathToFileURL(#).href".}

const Pages = ["index.html", "ui.js", "frontend/styles/theme.css",
               "wasm-panes/core_wasm.js", "public/window/bootstrap.js",
               "public/dist/editor.worker.js"]
const Linked = [("xterm", "xterm/x.css", "../../"), ("vex-js", "vex-js/x.css", "../../"),
                ("@exuanbo", "@exuanbo/x.css", "../../"),
                ("golden-layout/dist", "golden-layout/dist/x.css", "../../../"),
                ("monaco-editor/min", "monaco-editor/min/x.css", "../../../")]
  ## The five links of `src/public/third_party`: the link, a file behind it,
  ## and the way from its folder up to the app's folder.

template form(name: string; body: untyped) =
  test name:
    let root {.inject.} = $scratch()
    try: body
    finally: drop(cstring(root))

proc loads(app, file: string; store = ""): bool =
  requestAllowed($urlOf(cstring(app & "/" & file)), appFiles(app, store), "script")

proc opens(app, page: string; store = ""): bool =
  requestAllowed($urlOf(cstring(app & "/" & page)), appFiles(app, store), "mainFrame")

proc putAll(folder: string; files: openArray[string]) =
  for f in files: put(cstring(folder & "/" & f))

template everyFileLoads(app: string; store = "") =
  check opens(app, "index.html", store)
  check not opens(app, "ui.js", store)
  for f in Pages: check loads(app, f, store)
  for (_, f, _) in Linked: check loads(app, "public/third_party/" & f, store)

suite "every file of the app loads, form by form":
  form "deb, rpm and AppImage: one folder of real files":
    let app = root & "/usr/lib/codetracer"
    app.putAll Pages
    for (_, f, _) in Linked: put(cstring(app & "/public/third_party/" & f))
    everyFileLoads app

  form "macOS app: the libraries are links into its own node_modules":
    let app = root & "/CodeTracer.app/Contents/MacOS"
    app.putAll Pages
    link("MacOS/node_modules", cstring(root & "/CodeTracer.app/Contents/node_modules"))
    for (at, f, up) in Linked:
      put(cstring(app & "/node_modules/" & f))
      link(cstring(up & "../node_modules/" & at), cstring(app & "/public/third_party/" & at))
    everyFileLoads app
    # The libraries are reached through the app's own `public` alone.
    check not loads(app, "../node_modules/xterm/x.css")

  form "Nix package: a folder of links to other store paths":
    let store = root & "/store"
    let app = store & "/aaaa-runtime-deps"
    let files = store & "/bbbb-codetracer-electron"
    app.putAll ["index.html", "ui.js", "frontend/styles/theme.css", "wasm-panes/core_wasm.js"]
    for f in ["public/window/bootstrap.js", "public/dist/editor.worker.js"]:
      put(cstring(files & "/" & f)); link(cstring(files & "/" & f), cstring(app & "/" & f))
    for (_, f, _) in Linked:
      let at = "public/third_party/" & f
      put(cstring(files & "/" & at)); link(cstring(files & "/" & at), cstring(app & "/" & at))
    put(cstring(store & "/cccc-node-modules/bin/node_modules/x.js"))
    link(cstring(store & "/cccc-node-modules/bin/node_modules"), cstring(app & "/node_modules"))
    app.everyFileLoads store
    check loads(app, "node_modules/x.js", store)
    # Named folders, not the whole store.
    put(cstring(files & "/src/secret.js")); put(cstring(store & "/dddd-other/x.js"))
    check not loads(app, "../bbbb-codetracer-electron/src/secret.js", store)
    check not loads(app, "../dddd-other/x.js", store)
    link(cstring(store & "/dddd-other/x.js"), cstring(app & "/public/other.js"))
    check not loads(app, "public/other.js", store)

  form "a build in a source checkout: the fonts beside it and the linked libraries":
    let app = root & "/src/build-debug-repro"
    root.putAll ["repro.nim", "src/frontend/index.nim", "libs/codetracer-design-system/f.woff2", "libs/other/x.js"]
    app.putAll Pages
    for (at, f, up) in Linked:
      put(cstring(root & "/node_modules/" & f))
      link(cstring(root & "/node_modules/" & at), cstring(app & "/public/third_party/" & at))
    everyFileLoads app
    check loads(app, "../../libs/codetracer-design-system/f.woff2")
    check not loads(app, "../../libs/other/x.js")
    check not loads(app, "../frontend/index.nim")

suite "an app reached through a link":
  form "its own files load by the address the page uses":
    let app = root & "/real/src/build-debug-repro"
    (root & "/real").putAll ["repro.nim", "src/frontend/index.nim", "libs/codetracer-design-system/f.woff2"]
    app.putAll Pages
    link(cstring(root & "/real"), cstring(root & "/link"))
    let named = root & "/link/src/build-debug-repro"
    for f in Pages: check loads(named, f)
    check loads(named, "../../libs/codetracer-design-system/f.woff2")
    # The fonts' folder may be a link of its own.
    drop(cstring(root & "/real/libs"))
    put(cstring(root & "/fonts-elsewhere/f.woff2"))
    link(cstring(root & "/fonts-elsewhere"), cstring(root & "/real/libs/codetracer-design-system"))
    check loads(named, "../../libs/codetracer-design-system/f.woff2")
    check not loads(named, "../../repro.nim")

suite "nothing outside the app loads":
  form "a link that leaves an installed app, and what lies beside it":
    let app = root & "/usr/lib/codetracer"
    app.putAll Pages
    root.putAll ["recording/x.js", "usr/lib/libs/codetracer-design-system/f.woff2", "usr/lib/codetracer-other/x.js"]
    link(cstring(root & "/recording/x.js"), cstring(app & "/public/out.js"))
    link(cstring(root & "/recording"), cstring(app & "/public/third_party/lib"))
    for f in ["public/out.js", "public/third_party/lib/x.js", "../../../recording/x.js",
              "../libs/codetracer-design-system/f.woff2", "../codetracer-other/x.js", "public/missing.js"]:
      check not loads(app, f)
