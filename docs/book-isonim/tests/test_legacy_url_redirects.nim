## codetracer/docs/book-isonim -- legacy-URL & moved-route redirect test (C-target).

import std/[unittest, os, strutils, sets, tables]
import core/content
import ../src/redirects
import ./book_inventory

proc consumerDir(): string =
  currentSourcePath().parentDir().parentDir()

proc publicDir(): string = consumerDir() / "public"
proc summaryPath(): string = consumerDir() / "../book/src/SUMMARY.md"
proc contentDir(): string = consumerDir() / "content"

suite "legacy mdBook *.html URLs and moved clean routes redirect cleanly":
  let stubsWritten = generateRedirects(publicDir(), summaryPath())
  let redirects = legacyRedirects(summaryPath())

  test "the old book SUMMARY yields the expected legacy URL count":
    let listed = summaryListedPages(summaryPath())
    check listed >= MinSummaryPages
    check redirects.len == listed + 1
    var needStub = 0
    for r in redirects:
      if r.needsStub: inc needStub
    check needStub == listed
    check stubsWritten.legacy == listed
    check stubsWritten.moved == movedRoutes.len
    check stubsWritten.moved >= 50

  test "representative legacy URLs have a stub pointing at the right canonical URL":
    let expected = {
      "getting_started/python.html": "/languages/python",
      "getting_started/noir.html": "/languages/smart_contracts_and_zk/noir",
      "usage_guide/cli.html": "/core_debugging/desktop_and_terminal_ui",
      "usage_guide/visual_recordings.html": "/live_replay/visual_replay",
      "installation.html": "/get_started/installation",
      "reference/ct_cli.html": "/reference/ct_cli",
      "misc/troubleshooting.html": "/get_started/troubleshooting",
      "misc/environment_variables.html": "/reference/configuration",
    }.toTable
    for oldRel, cleanUrl in expected:
      let stubPath = publicDir() / oldRel
      check fileExists(stubPath)
      let html = readFile(stubPath)
      check metaRefreshTarget(html) == cleanUrl & "/"
      check html.contains("rel=\"canonical\" href=\"" & cleanUrl & "/\"")
      check html.contains("location.replace(\"" & cleanUrl & "/\" + location.hash)")
      check not html.contains("noindex")

  test "overview, introduction, fragment, and contributor remaps hold":
    var byOld = initTable[string, string]()
    for r in redirects:
      byOld[r.oldRelPath] = r.newRoute
    check byOld["getting_started/overview.html"] == "/languages"
    check byOld["usage_guide/overview.html"] == "/core_debugging"
    check byOld["introduction.html"] == "/get_started/what_is_codetracer"
    check byOld["usage_guide/variable-rename-list.html"] ==
      "/live_replay/browser_js_apps#variable-rename-list"
    check byOld["CONTRIBUTING.html"] ==
      "https://github.com/metacraft-labs/codetracer/blob/stable/CONTRIBUTING.md"
    check byOld["building_and_packaging/build_systems.html"] ==
      "https://github.com/metacraft-labs/codetracer/blob/stable/docs/contributors/build-systems.md"
    check byOld["misc/building_docs.html"] ==
      "https://github.com/metacraft-labs/codetracer/blob/stable/docs/contributors/building-docs.md"
    # Fragment-safe canonical on variable-rename-list stub
    let vrlHtml = readFile(publicDir() / "usage_guide/variable-rename-list.html")
    check metaRefreshTarget(vrlHtml) == "/live_replay/browser_js_apps/#variable-rename-list"
    check vrlHtml.contains("rel=\"canonical\" href=\"/live_replay/browser_js_apps/\"")

  test "the real generated site is present (build ran)":
    check dirExists(publicDir())
    check fileExists(publicDir() / "index.html")
    let files = contentPageFiles(contentDir())
    check files.len >= MinContentPages
    let entries = loadContentEntries(contentDir())
    check entries.len == files.len
    for e in entries:
      let page = publicDir() / e.routePath.strip(chars = {'/'}) / "index.html"
      checkpoint e.routePath
      check fileExists(page)
      if fileExists(page):
        check not isRedirectStub(readFile(page))

  test "every moved clean route redirects to a real destination (internal or approved external)":
    var realRoutes = initHashSet[string]()
    for e in loadContentEntries(contentDir()):
      realRoutes.incl e.routePath

    let moved = movedRouteRedirects()
    check moved.len == movedRoutes.len
    for r in moved:
      check r.needsStub
      if isExternalTarget(r.newRoute):
        check r.newRoute.startsWith("https://github.com/metacraft-labs/codetracer/blob/stable/")
      else:
        check stripFragment(r.newRoute) in realRoutes
      check r.oldUrl notin realRoutes
      let stubPath = publicDir() / r.oldRelPath
      check r.oldRelPath.endsWith("/index.html")
      check fileExists(stubPath)
      check metaRefreshTarget(readFile(stubPath)) == pageAddress(r.newRoute)

  test "no stub sends the reader to the address it is itself served at":
    # GitHub Pages serves `a/b.html` for `/a/b`, before `a/b/index.html`.
    var keptAddress = 0
    for r in redirects & movedRouteRedirects():
      if not r.needsStub: continue
      let target = metaRefreshTarget(readFile(publicDir() / r.oldRelPath))
      checkpoint r.oldUrl & " -> " & target
      check target != r.oldUrl
      check target != r.oldUrl.changeFileExt("")
      if r.oldUrl.changeFileExt("") == r.newRoute: inc keptAddress
    # Pages that kept their address are the ones that can loop.
    check keptAddress > 0

  test "no legacy URL is left without a redirect":
    var realRoutes = initHashSet[string]()
    for e in loadContentEntries(contentDir()):
      realRoutes.incl e.routePath

    for r in redirects:
      if isExternalTarget(r.newRoute):
        check r.newRoute.startsWith("https://github.com/metacraft-labs/codetracer/blob/stable/")
      else:
        check stripFragment(r.newRoute) in realRoutes
      if r.needsStub:
        let stubPath = publicDir() / r.oldRelPath
        check fileExists(stubPath)
        check metaRefreshTarget(readFile(stubPath)) == pageAddress(r.newRoute)
      else:
        check r.oldRelPath == "index.html"
        check r.newRoute == "/"
        check fileExists(publicDir() / "index.html")
        check metaRefreshTarget(readFile(publicDir() / "index.html")) == ""

  test "_redirects manifest lists every intended redirect as a 301":
    let manifest = readFile(publicDir() / "_redirects")
    for r in redirects:
      check manifest.contains(r.oldUrl & " " & r.newRoute & " 301")
    for r in movedRouteRedirects():
      check manifest.contains(r.oldUrl & " " & r.newRoute & " 301")
    check manifest.contains("/index.html / 301")

    var lineCount = 0
    for line in manifest.splitLines():
      if line.len == 0: continue
      inc lineCount
      let parts = line.split(' ')
      check parts.len == 3
      check parts[0].startsWith("/")
      check parts[1].startsWith("/") or parts[1].startsWith("https://")
      check parts[2] == "301"
    check lineCount == redirects.len + movedRouteRedirects().len
