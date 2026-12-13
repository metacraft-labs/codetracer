## codetracer/docs/book-isonim -- thin SSR entry.

when defined(js):
  {.error: "book_ssr.nim is a C-target (server-side) entry point".}

import ssr as frameworkSsr
import ./docs_config

proc renderRoute*(path: string; contentDir = "content"): tuple[status: int, html: string] =
  let (status, html) = frameworkSsr.renderRoute(
    path, contentDir, manifest = bookManifest(contentDir), cfg = bookDocsConfig())
  (status, polishRenderedHtml(html, path))

when isMainModule:
  let (status, html) = renderRoute("/")
  echo "SSR smoke: GET / -> ", status, " (", html.len, " bytes)"
