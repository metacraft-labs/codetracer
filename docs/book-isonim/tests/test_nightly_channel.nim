## codetracer/docs/book-isonim -- nightly-channel (base path) test (C-target).

import std/[unittest, os, strutils]
import ../src/docs_config
import ../src/redirects

proc consumerDir(): string =
  currentSourcePath().parentDir().parentDir()

proc summaryPath(): string = consumerDir() / "../book/src/SUMMARY.md"

suite "the nightly channel is built under its URL prefix":
  test "the released channel is the unprefixed default":
    let cfg = bookDocsConfig()
    check cfg.basePath == ""
    check cfg.baseUrl == "https://docs.codetracer.com"

  test "a base path sets both the framework prefix and the absolute origin":
    let cfg = bookDocsConfig("/nightly")
    check cfg.basePath == "/nightly"
    check cfg.baseUrl == "https://docs.codetracer.com/nightly"

  test "the base path is normalized, so a stray slash cannot break the site":
    let outDir = getTempDir() / "ct-book-normalized-redirects"
    for spelling in ["nightly", "/nightly", "/nightly/", " /nightly "]:
      check bookDocsConfig(spelling).basePath == "/nightly"
      check bookDocsConfig(spelling).baseUrl == "https://docs.codetracer.com/nightly"

      removeDir(outDir)
      createDir(outDir)
      discard generateRedirects(outDir, summaryPath(), spelling)
      check metaRefreshTarget(readFile(outDir / "getting_started" / "python.html")) ==
        "/nightly/languages/python/"
      check readFile(outDir / "_redirects").contains(
        "/nightly/installation.html /nightly/get_started/installation 301")
    removeDir(outDir)

  test "nothing else about the config changes with the channel":
    let released = bookDocsConfig()
    let nightly = bookDocsConfig("/nightly")
    check nightly.siteTitle == released.siteTitle
    check nightly.sectionOrder == released.sectionOrder
    check nightly.headerLinks == released.headerLinks
    check nightly.stylesheetHref == released.stylesheetHref
    check nightly.siteLogo == released.siteLogo

  test "legacy redirect stubs and _redirects carry the channel prefix (and external targets stay absolute on dev branch)":
    let outDir = getTempDir() / "ct-book-nightly-redirects"
    removeDir(outDir)
    createDir(outDir)
    defer: removeDir(outDir)

    let written = generateRedirects(outDir, summaryPath(), "/nightly")
    check written.legacy > 0
    check written.moved > 0

    let stub = outDir / "getting_started" / "python.html"
    check fileExists(stub)
    check metaRefreshTarget(readFile(stub)) == "/nightly/languages/python/"

    let contribStub = outDir / "CONTRIBUTING.html"
    check fileExists(contribStub)
    check metaRefreshTarget(readFile(contribStub)) ==
      "https://github.com/metacraft-labs/codetracer/blob/dev/CONTRIBUTING.md"

    for moved in movedRoutesFor("/nightly"):
      let movedStub = outDir / moved.oldRoute[1 .. ^1] / "index.html"
      check fileExists(movedStub)
      let expected = pageAddress(resolveRedirectTarget(moved.newRoute, "/nightly"))
      check metaRefreshTarget(readFile(movedStub)) == expected

    let manifest = readFile(outDir / "_redirects")
    check manifest.contains(
      "/nightly/installation.html /nightly/get_started/installation 301")
    for line in manifest.splitLines():
      if line.len > 0:
        check line.startsWith("/nightly/")

  test "the released channel's redirect artifacts are unprefixed and point contributor links at stable":
    let outDir = getTempDir() / "ct-book-released-redirects"
    removeDir(outDir)
    createDir(outDir)
    defer: removeDir(outDir)

    discard generateRedirects(outDir, summaryPath())
    check metaRefreshTarget(readFile(outDir / "getting_started" / "python.html")) ==
      "/languages/python/"
    check metaRefreshTarget(readFile(outDir / "CONTRIBUTING.html")) ==
      "https://github.com/metacraft-labs/codetracer/blob/stable/CONTRIBUTING.md"
    check readFile(outDir / "_redirects").contains(
      "/installation.html /get_started/installation 301")
