## codetracer/docs/book-isonim -- thin SSR entry.
##
## Calls the framework's own `renderRoute` with this site's `content/`
## dir and its own `DocsConfig`, passing NO explicit manifest -- letting
## the framework's default (`buildManifestFromContent`) auto-discover the
## route table from the ported CodeTracer book content.
##
## This module is not named `ssr.nim` because the framework's render module
## is: Nim resolves an import from the importing file's own directory first,
## so `import ssr` from a file called `src/ssr.nim` would name itself. With
## the names distinct, the framework module resolves through the same
## `--path` entries as every other framework import of the book (the
## generated `nim.cfg`), so the book compiles one copy of the framework
## wherever its checkouts are.

when defined(js):
  {.error: "book_ssr.nim is a C-target (server-side) entry point".}

import ssr as frameworkSsr
import ./docs_config

proc renderRoute*(path: string; contentDir = "content"): tuple[status: int, html: string] =
  frameworkSsr.renderRoute(path, contentDir, cfg = bookDocsConfig())

when isMainModule:
  let (status, html) = renderRoute("/")
  echo "SSR smoke: GET / -> ", status, " (", html.len, " bytes)"
