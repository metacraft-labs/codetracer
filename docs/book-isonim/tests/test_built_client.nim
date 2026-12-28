## Drive the BUILT book client in a headless browser.
##
## `just test` builds the released (unprefixed) site first. This suite serves
## that `public/` tree and loads the hashed `assets/app.*.js` the pages name,
## then rebuilds the same tree under `/nightly` and repeats the checks. It
## fails when the shipped program writes a search link without the prefix,
## drops one of the four extra reference entries, mishandles a click, or
## leaves the reference-page copy button or search unwired.
##
## Needs Node.js and a Chrome/Chromium binary. The driver is
## `tests/built_client_dom.mjs`.

import std/[os, osproc, strutils, unittest]

proc bookDir(): string =
  currentSourcePath().parentDir.parentDir

proc findChrome(): string =
  for key in ["CHROME_PATH", "PLAYWRIGHT_CHROMIUM_EXECUTABLE", "CHROMIUM_PATH"]:
    let value = getEnv(key)
    if value.len > 0 and fileExists(value):
      return value
  for name in ["chromium", "chromium-browser", "google-chrome",
               "google-chrome-stable", "chrome"]:
    let found = findExe(name)
    if found.len > 0:
      return found
  ""

proc ensurePuppeteer(book: string) =
  let marker = book / "build" / "node-tools" / "node_modules" / "puppeteer-core"
  if dirExists(marker):
    return
  createDir(book / "build" / "node-tools")
  let cmd = "npm install --prefix " & quoteShell(book / "build" / "node-tools") &
    " puppeteer-core@24"
  let (output, code) = execCmdEx(cmd)
  if code != 0:
    checkpoint output
    raise newException(IOError, "npm install puppeteer-core failed")

proc rebuildBook(book, basePath: string) =
  let previous = getEnv("CT_DOCS_BASE_PATH")
  if basePath.len > 0:
    putEnv("CT_DOCS_BASE_PATH", basePath)
  else:
    delEnv("CT_DOCS_BASE_PATH")
  defer:
    if previous.len > 0:
      putEnv("CT_DOCS_BASE_PATH", previous)
    else:
      delEnv("CT_DOCS_BASE_PATH")
  let cmd = "nim c -r --hints:off -o:build/build src/build.nim"
  let (output, code) = execCmdEx(cmd, workingDir = book)
  if code != 0:
    checkpoint output
    raise newException(IOError, "book rebuild failed for base path '" & basePath & "'")

proc runDriver(book, publicDir, chrome, prefix: string): tuple[output: string, exitCode: int] =
  let driver = book / "tests" / "built_client_dom.mjs"
  var cmd = "node " & quoteShell(driver) & " " & quoteShell(publicDir) & " " &
    quoteShell(chrome)
  if prefix.len > 0:
    cmd.add " " & quoteShell(prefix)
  execCmdEx(cmd, workingDir = book)

suite "CodeTracer book built client, with and without a URL prefix":
  test "search, theme, sidebar, drawer and reference pages use the built program":
    let book = bookDir()
    let publicDir = book / "public"
    check fileExists(publicDir / "index.html")
    let chrome = findChrome()
    check chrome.len > 0
    check findExe("node").len > 0
    ensurePuppeteer(book)

    let unprefixed = runDriver(book, publicDir, chrome, "")
    checkpoint unprefixed.output
    check unprefixed.exitCode == 0

    rebuildBook(book, "/nightly")
    check fileExists(publicDir / "index.html")
    let prefixedHtml = readFile(publicDir / "index.html")
    check prefixedHtml.contains("data-docs-base-path=\"/nightly\"")
    let prefixed = runDriver(book, publicDir, chrome, "/nightly")
    checkpoint prefixed.output
    check prefixed.exitCode == 0

    rebuildBook(book, "")
