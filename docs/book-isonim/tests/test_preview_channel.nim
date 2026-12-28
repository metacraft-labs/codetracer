## codetracer/docs/book-isonim -- preview-channel (per-PR base path) test (C-target).

import std/[unittest, os, strutils, sets]
import ../src/docs_config
import ../src/redirects

proc consumerDir(): string =
  currentSourcePath().parentDir().parentDir()

proc summaryPath(): string = consumerDir() / "../book/src/SUMMARY.md"

proc redirectsInto(dir, basePath: string): RedirectCounts =
  removeDir(dir)
  createDir(dir)
  generateRedirects(dir, summaryPath(), basePath)

proc manifestLines(dir: string): seq[string] =
  for line in readFile(dir / "_redirects").splitLines():
    if line.len > 0:
      result.add line

suite "a pull request's docs preview is built under its own URL prefix":
  test "a preview base path is a two-segment prefix on both the framework prefix and the origin":
    let cfg = bookDocsConfig("/pr/123")
    check cfg.basePath == "/pr/123"
    check cfg.baseUrl == "https://docs.codetracer.com/pr/123"

  test "the preview base path is normalized, so a stray slash cannot break the site":
    let outDir = getTempDir() / "ct-book-preview-normalized"
    for spelling in ["pr/7", "/pr/7", "/pr/7/", " /pr/7 "]:
      check bookDocsConfig(spelling).basePath == "/pr/7"
      check bookDocsConfig(spelling).baseUrl == "https://docs.codetracer.com/pr/7"

      discard redirectsInto(outDir, spelling)
      check metaRefreshTarget(readFile(outDir / "getting_started" / "python.html")) ==
        "/pr/7/languages/python/"
      check readFile(outDir / "_redirects").contains(
        "/pr/7/installation.html /pr/7/get_started/installation 301")
    removeDir(outDir)

  test "every internal redirect stub and manifest entry stays inside the preview":
    let outDir = getTempDir() / "ct-book-preview-redirects"
    let written = redirectsInto(outDir, "/pr/4242")
    defer: removeDir(outDir)
    check written.legacy > 0
    check written.moved > 0
    for moved in movedRoutesFor("/pr/4242"):
      let movedStub = outDir / moved.oldRoute[1 .. ^1] / "index.html"
      check fileExists(movedStub)
      check metaRefreshTarget(readFile(movedStub)) ==
        pageAddress(resolveRedirectTarget(moved.newRoute, "/pr/4242"))

    let stub = outDir / "getting_started" / "python.html"
    check fileExists(stub)
    check metaRefreshTarget(readFile(stub)) == "/pr/4242/languages/python/"

    for line in manifestLines(outDir):
      let parts = line.split(' ')
      check parts.len == 3
      check parts[0].startsWith("/pr/4242/")
      check parts[1].startsWith("/pr/4242/") or parts[1].startsWith("https://")
      check parts[2] == "301"

  test "two previews of the same content share no internal URL":
    let dirSeven = getTempDir() / "ct-book-preview-7"
    let dirEight = getTempDir() / "ct-book-preview-8"
    discard redirectsInto(dirSeven, "/pr/7")
    discard redirectsInto(dirEight, "/pr/8")
    defer:
      removeDir(dirSeven)
      removeDir(dirEight)

    var sevenUrls = initHashSet[string]()
    for line in manifestLines(dirSeven):
      for field in line.split(' ')[0 .. 1]:
        if not field.startsWith("https://"):
          sevenUrls.incl field
    check sevenUrls.len > 0
    for line in manifestLines(dirEight):
      for field in line.split(' ')[0 .. 1]:
        if not field.startsWith("https://"):
          check field notin sevenUrls

    let stubRel = "getting_started" / "python.html"
    check metaRefreshTarget(readFile(dirSeven / stubRel)) == "/pr/7/languages/python/"
    check metaRefreshTarget(readFile(dirEight / stubRel)) == "/pr/8/languages/python/"

  test "a preview differs from the released channel only in where it is hosted":
    let released = bookDocsConfig()
    let preview = bookDocsConfig("/pr/4242")
    check preview.siteTitle == released.siteTitle
    check preview.siteDescription == released.siteDescription
    check preview.sectionOrder == released.sectionOrder
    check preview.headerLinks == released.headerLinks
    check preview.sidebarLinks == released.sidebarLinks
    check preview.footerHtml == released.footerHtml
    check preview.stylesheetHref == released.stylesheetHref
    check preview.siteLogo == released.siteLogo
    check preview.logoHref == released.logoHref
    check preview.basePath != released.basePath
    check preview.baseUrl != released.baseUrl

  test "a preview never collides with the released or nightly channels":
    let released = bookDocsConfig()
    let nightly = bookDocsConfig("/nightly")
    let preview = bookDocsConfig("/pr/4242")
    check preview.basePath != nightly.basePath
    check preview.baseUrl != nightly.baseUrl
    check not preview.basePath.startsWith(nightly.basePath)
    check not nightly.basePath.startsWith(preview.basePath)
    check released.basePath == ""
