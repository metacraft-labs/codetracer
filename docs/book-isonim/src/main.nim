## codetracer/docs/book-isonim -- client JS mount entry.
##
## Search, theme switch, sidebar collapse, the phone drawer, tabs and copy
## buttons are wired by isonim-docs' shared `docs_client.mountStaticDocsClient`.
## That client reads the site prefix from the page (`data-docs-base-path`) so
## every link it builds stays under the channel the book was built with
## (`/nightly`, `/pr/<N>`). A root-hosted build carries no prefix and the
## addresses stay at `/`.
##
## This book still owns what the shared client does not:
##   * four extra search entries for the structured reference pages,
##   * scrolling the active sidebar item into view,
##   * the reference pages' mobile nav toggle (`.docs-ref-mobile-toggle`),
##   * the sun or moon sign on `#docs-theme-toggle`.
## Reference-page search, copy buttons and tabs (`.docs-ref-*`) are wired by
## the shared client; this file does not bind them a second time.

when not defined(js):
  {.error: "main.nim requires the JS backend: nim js -o:app.js src/main.nim".}

import std/[os, tables]
import core/content
import core/content_embed
import core/routes
import core/search_vm
import docs_client

const embeddedContent = embedContentDir(currentSourcePath().parentDir() / "../content")

proc loadEmbeddedContentEntry(contentPath: string): ContentEntry =
  parseContentEntry(embeddedContent[contentPath], contentPath)

proc siteSearchIndex(): SearchIndex =
  var entries: seq[ContentEntry] = @[]
  for contentPath, raw in embeddedContent:
    let entry = parseContentEntry(raw, contentPath)
    if not entry.front.draft:
      entries.add entry
  sortContentEntries(entries)
  result = buildSearchIndex(buildManifestFromEntries(entries), loadEmbeddedContentEntry)
  result.entries.add @[
    SearchEntry(
      routePath: "/reference/cli",
      title: "CLI Reference",
      section: "reference",
      summary: "Interactive command, flag, environment variable, and exit-code reference for the CodeTracer ct CLI.",
      headings: @["ct record", "ct replay", "ct run", "ct review", "ct test", "ct trace", "ct upload"],
      aliases: @["/reference/ct_cli"],
    ),
    SearchEntry(
      routePath: "/reference/mcp",
      title: "MCP & JSON-RPC Reference",
      section: "reference",
      summary: "Interactive schema reference for the 15 stdio JSON-RPC 2.0 MCP tools in session-manager trace mcp.",
      headings: @["get_recording_digest", "get_failure_path", "get_value_origin", "exec_script", "materialize_session"],
      aliases: @["/reference/mcp_tools"],
    ),
    SearchEntry(
      routePath: "/reference/api",
      title: "REST API Reference",
      section: "reference",
      summary: "OpenAPI 3.1 reference for the LiveDiff Cloud REST API endpoints, authentication, caching, and response schemas.",
      headings: @["/annotations", "/trace-query", "/manifest", "/symbols", "/coverage", "/flow", "/calltrace"],
      aliases: @["/reference/livediff_api"],
    ),
    SearchEntry(
      routePath: "/reference/sdk",
      title: "Python SDK Reference",
      section: "reference",
      summary: "Symbol, signature, and type reference for the codetracer Python Trace Query SDK.",
      headings: @["open_trace", "Trace", "OriginChain", "ValueTrace", "Location", "Variable"],
      aliases: @["/reference/trace_format"],
    ),
  ]

proc wireBookChrome() {.importcpp: """
(function(){
  try {
    var activeItem = document.querySelector('.docs-nav-item-active');
    if (activeItem && typeof activeItem.scrollIntoView === 'function') {
      activeItem.scrollIntoView({ block: 'nearest' });
    }
    var refMobileToggle = document.querySelector('.docs-ref-mobile-toggle');
    if (refMobileToggle) {
      var refNav = refMobileToggle.closest('.docs-ref-nav');
      if (refNav) {
        refMobileToggle.addEventListener('click', function(){
          var open = refNav.getAttribute('data-open') === 'true';
          refNav.setAttribute('data-open', open ? 'false' : 'true');
          refMobileToggle.setAttribute('aria-expanded', open ? 'false' : 'true');
        });
        refNav.querySelectorAll('a.docs-cli-tree-link, a.docs-rpc-nav-link, a.docs-api-nav-link, a.docs-sym-nav-link').forEach(function(link){
          link.addEventListener('click', function(){
            refNav.setAttribute('data-open', 'false');
            refMobileToggle.setAttribute('aria-expanded', 'false');
          });
        });
      }
    }
    var btn = document.getElementById('docs-theme-toggle');
    if (btn) {
      var applyGlyph = function(){
        var theme = btn.getAttribute('data-theme') ||
          document.documentElement.getAttribute('data-theme') || 'light';
        btn.textContent = theme === 'dark' ? '\u2600' : '\u263E';
      };
      applyGlyph();
      btn.addEventListener('click', function(){
        applyGlyph();
      });
    }
  } catch (e) {}
})()
""".}

when isMainModule:
  mountStaticDocsClient(siteSearchIndex())
  wireBookChrome()
