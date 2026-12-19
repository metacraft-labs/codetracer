## codetracer/docs/book-isonim -- publish-output-shape test (C-target).

import std/[unittest, os, strutils]
import core/content
import ../src/docs_config
import ../src/redirects
import ./book_inventory

proc consumerDir(): string =
  currentSourcePath().parentDir().parentDir()

proc publicDir(): string = consumerDir() / "public"
proc contentDir(): string = consumerDir() / "content"

proc globOne(dir, pattern: string): seq[string] =
  result = @[]
  for path in walkFiles(dir / pattern):
    result.add path

proc isMetaRefresh(html: string): bool =
  isRedirectStub(html)

suite "the gh-pages publish output has the expected shape":
  let pub = publicDir()

  test "public/ exists (the build ran)":
    check dirExists(pub)

  test "the real home page is a rendered page, not a redirect stub":
    let home = pub / "index.html"
    check fileExists(home)
    let html = readFile(home)
    check not isMetaRefresh(html)
    check html.contains("<html")
    check html.toLowerAscii.contains("codetracer")

  test "every content page is present as a clean-route index.html file":
    var pageCount = 0
    var stubsAtPagePaths = 0
    for path in walkDirRec(pub, yieldFilter = {pcFile}):
      if path.lastPathPart == "index.html":
        if isRedirectStub(readFile(path)): inc stubsAtPagePaths
        else: inc pageCount
    let files = contentPageFiles(contentDir())
    let refRoutes = structuredReferenceRoutes()
    check files.len >= MinContentPages
    check pageCount == files.len + refRoutes.len
    let entries = loadContentEntries(contentDir())
    check entries.len == files.len
    for e in entries:
      let page = pub / e.routePath.strip(chars = {'/'}) / "index.html"
      checkpoint e.routePath
      check fileExists(page)
      if fileExists(page):
        check not isRedirectStub(readFile(page))
    for r in refRoutes:
      let page = pub / r.canonicalPath.strip(chars = {'/'}) / "index.html"
      checkpoint r.canonicalPath
      check fileExists(page)
      if fileExists(page):
        check not isRedirectStub(readFile(page))
    check stubsAtPagePaths == movedRoutes.len

  test "all four structured non-Markdown reference pages render production content with backlinks":
    let cliHtml = readFile(pub / "reference" / "cli" / "index.html")
    check cliHtml.contains("docs-frame--reference")
    check cliHtml.contains("data-ref-kind=\"cli\"")
    check cliHtml.contains("ct record")
    check cliHtml.contains("docs-theme-toggle")

    let mcpHtml = readFile(pub / "reference" / "mcp" / "index.html")
    check mcpHtml.contains("docs-frame--reference")
    check mcpHtml.contains("data-ref-kind=\"rpc\"")
    check mcpHtml.contains("get_recording_digest")
    check mcpHtml.contains("get_value_origin")

    let apiHtml = readFile(pub / "reference" / "api" / "index.html")
    check apiHtml.contains("docs-frame--reference")
    check apiHtml.contains("data-ref-kind=\"api\"")
    check apiHtml.contains("/annotations")
    check apiHtml.contains("/manifest/{owner}/{repo}/{commit_sha}")

    let sdkHtml = readFile(pub / "reference" / "sdk" / "index.html")
    check sdkHtml.contains("docs-frame--reference")
    check sdkHtml.contains("data-ref-kind=\"symbol\"")
    check sdkHtml.contains("open_trace")
    check sdkHtml.contains("OriginChain")
    check sdkHtml.contains("Mentioned in:")

  test "generated static site contains zero showcase or placeholder wording":
    const forbidden = [
      "showcase",
      "demo site",
      "sample page",
      "placeholder",
      "lorem ipsum",
      "isonim-docs reference view",
      "built to demonstrate",
      "example theme",
    ]
    var hits: seq[string] = @[]
    for path in walkDirRec(pub, yieldFilter = {pcFile}):
      if not path.endsWith(".html"): continue
      let rel = path.relativePath(pub).replace('\\', '/')
      let lowered = readFile(path).toLowerAscii
      for needle in forbidden:
        # Ignore HTML input attribute `placeholder="..."`
        let stripped = lowered.replace("placeholder=\"", "")
        if needle in stripped:
          hits.add rel & " (" & needle & ")"
      if rel != "reference/glossary/index.html" and "deepreview" in lowered:
        hits.add rel & " (deepreview)"
    for h in hits:
      checkpoint h
    check hits.len == 0

  test "a representative page from every top-level section is present":
    let pages = [
      "get_started/index.html",
      "get_started/installation/index.html",
      "get_started/quickstart/index.html",
      "core_debugging/index.html",
      "core_debugging/omniscience_and_flow/index.html",
      "live_replay/hot_code_reloading/index.html",
      "live_replay/terminal_output_replay/index.html",
      "live_replay/visual_replay/index.html",
      "live_diff/index.html",
      "languages/python/index.html",
      "languages/rust/index.html",
      "languages/smart_contracts_and_zk/noir/index.html",
      "reference/ct_cli/index.html",
      "reference/livediff_api/index.html",
      "reference/glossary/index.html",
    ]
    for rel in pages:
      check fileExists(pub / rel)

  test "utility pages (faq/support) ship as clean routes and retired sign-in redirects":
    for rel in ["faq/index.html", "support/index.html"]:
      check fileExists(pub / rel)
      check not isMetaRefresh(readFile(pub / rel))
    check fileExists(pub / "sign-in/index.html")
    check isMetaRefresh(readFile(pub / "sign-in/index.html"))

  test "the hashed theme stylesheet + its asset dirs ship under assets/":
    let styles = globOne(pub / "assets", "style.*.css")
    check styles.len == 1
    check styles[0].lastPathPart.len > "style..css".len
    check dirExists(pub / "assets" / "fonts")
    check dirExists(pub / "assets" / "img")
    check getFileSize(styles[0]) > 0

  test "the hashed client search index ships":
    let idx = globOne(pub, "search-index.*.json")
    check idx.len == 1
    check getFileSize(idx[0]) > 0
    let body = readFile(idx[0]).strip
    check (body.startsWith("[") or body.startsWith("{"))

  test "sitemap.xml, robots.txt, compact llms.txt (< 10000 chars), and llms-full.txt ship":
    check fileExists(pub / "sitemap.xml")
    check fileExists(pub / "robots.txt")
    check fileExists(pub / "llms.txt")
    check fileExists(pub / "llms-full.txt")
    let llms = readFile(pub / "llms.txt")
    check llms.len > 500 and llms.len < 10_000
    check llms.contains("session-manager trace mcp")
    check not llms.contains("## Live Diff")
    check readFile(pub / "sitemap.xml").contains("docs.codetracer.com")

  test "the legacy-URL redirect artifacts ship":
    let manifest = pub / "_redirects"
    check fileExists(manifest)
    check readFile(manifest).contains(" 301")
    let stubs = [
      "installation.html",
      "getting_started/python.html",
      "usage_guide/cli.html",
      "reference/ct_cli.html",
    ]
    for rel in stubs:
      let stub = pub / rel
      check fileExists(stub)
      check isMetaRefresh(readFile(stub))
    var stubCount = 0
    for path in walkDirRec(pub, yieldFilter = {pcFile}):
      if path.endsWith(".html") and path.lastPathPart != "index.html" and
         isMetaRefresh(readFile(path)):
        inc stubCount
    let listed = summaryListedPages(legacySummaryPath())
    check listed >= MinSummaryPages
    check stubCount == listed
