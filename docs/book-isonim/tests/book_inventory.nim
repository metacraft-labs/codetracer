## codetracer/docs/book-isonim -- what the book's sources say it publishes.
##
## The suites used to pin the number of pages and legacy-URL stubs as literals
## (67 and 46). Every page added since then had to edit three suites in the
## same change, and when one did not, the suites failed on the count while the
## real defect (two pages written only into the old mdBook, so the published
## book had no plugin documentation and one legacy URL redirected to a route
## that did not exist) sat behind it.
##
## The counts now follow the sources, read here independently of the
## generator and of the framework's content loader:
##
## * `contentPageFiles` walks `content/` itself, so a page the loader or the
##   build drops is a mismatch against the files on disk, not a smaller
##   expected number;
## * `summaryListedPages` counts the old book's `SUMMARY.md` list items line by
##   line, without the generator's link parser, so a link the parser misses is a
##   mismatch too.
##
## The floors are what keeps a derived count from passing vacuously: an empty
## or misplaced `content/` (or SUMMARY) would otherwise make "every page has an
## output" true of nothing. They only ever rise. Lower one only when a page is
## really removed, and then give its route an entry in `movedRoutes`
## (src/redirects.nim) so the published URL keeps resolving.

import std/[algorithm, os, strutils]

const
  MinContentPages* = 70
    ## Pages under `content/` when the counts stopped being literals.
  MinSummaryPages* = 48
    ## Pages the old mdBook's SUMMARY lists, each a legacy `*.html` URL.

proc bookDir*(): string =
  ## `docs/book-isonim`, from this file's own location.
  currentSourcePath().parentDir().parentDir()

proc bookContentDir*(): string = bookDir() / "content"
proc bookPublicDir*(): string = bookDir() / "public"
proc legacySummaryPath*(): string = bookDir() / "../book/src/SUMMARY.md"

proc contentPageFiles*(dir: string): seq[string] =
  ## Every `.md` file under `dir`, as a forward-slash path relative to `dir`,
  ## sorted. Each one is a page the book must render.
  for path in walkDirRec(dir, yieldFilter = {pcFile}):
    if path.endsWith(".md"):
      result.add path.relativePath(dir).replace('\\', '/')
  result.sort()

proc summaryListedPages*(summaryPath: string): int =
  ## The number of list items in an mdBook `SUMMARY.md` that link to a `.md`
  ## page. A line counts when, after its indentation, it is a `- [`, `* [` or
  ## `+ [` item and carries a `.md)` link target; headings and prose do not.
  for line in readFile(summaryPath).splitLines():
    let item = line.strip(trailing = false)
    if item.len >= 3 and item[0] in {'-', '*', '+'} and item[1] == ' ' and
       item[2] == '[' and ".md)" in item:
      inc result
