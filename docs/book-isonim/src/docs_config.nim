## codetracer/docs/book-isonim -- this site's own `DocsConfig` and HTML polish.
##
## The CodeTracer documentation site on `isonim-docs`, themed with the shared
## Metacraft docs theme (`theme_tokens.nim` + `codetracer-design-system`).
##
## Published on multiple channels off the same content (`ci/deploy/docs.sh`):
##   * `/`         released book (`stable`)
##   * `/nightly`  nightly book (`dev`)
##   * `/pr/<N>`   pull-request preview

import std/strutils
import core/config
import core/base_path
import core/routes

const docsSiteOrigin* = "https://docs.codetracer.com"
  ## The canonical origin all channels are served from; the channel's
  ## `basePath` is appended to it to form `baseUrl`.

const collapsedSubsections* = @["languages/smart_contracts_and_zk"]
  ## Depth-2 subsections that render collapsed by default on pages outside the
  ## subsection so mainstream onboarding remains scannable while specialist
  ## guides stay two clicks away.

proc structuredReferenceRoutes*(): seq[RouteEntry] =
  ## Non-Markdown structured reference routes backed by specs extracted from
  ## the CodeTracer codebase (CLI clispec, MCP JSON-RPC manifest, LiveDiff
  ## OpenAPI 3.1, and Python SDK griffe JSON).
  @[
    newRouteEntry(
      "/reference/cli", pkCliReference, lkReference,
      meta = RouteMeta(
        title: "CLI Reference",
        description: "Interactive command, flag, environment variable, and exit-code reference for the CodeTracer ct CLI.",
        contentPath: "reference/ct_cli.cli.json",
      ),
    ),
    newRouteEntry(
      "/reference/mcp", pkRpcReference, lkReference,
      meta = RouteMeta(
        title: "MCP & JSON-RPC Reference",
        description: "Interactive schema reference for the 15 stdio JSON-RPC 2.0 MCP tools, resource templates, and prompts in session-manager trace mcp.",
        contentPath: "reference/mcp_tools.mcp.json",
      ),
    ),
    newRouteEntry(
      "/reference/api", pkApiReference, lkReference,
      meta = RouteMeta(
        title: "REST API Reference",
        description: "OpenAPI 3.1 reference for the LiveDiff Cloud REST API endpoints, authentication, caching, and response schemas.",
        contentPath: "reference/livediff_api.openapi.yaml",
      ),
    ),
    newRouteEntry(
      "/reference/sdk", pkSymbolReference, lkReference,
      meta = RouteMeta(
        title: "Python SDK Reference",
        description: "Symbol, signature, and type reference for the codetracer Python Trace Query SDK.",
        contentPath: "reference/python_sdk.griffe.json",
      ),
    ),
  ]

proc bookManifest*(contentDir = "content"): RouteManifest =
  ## Full site manifest: auto-discovered Markdown content routes plus the
  ## four structured non-Markdown reference routes.
  result = buildManifestFromContent(contentDir)
  for r in structuredReferenceRoutes():
    result.entries.add r

proc bookDocsConfig*(basePath = ""): DocsConfig =
  ## This book's `DocsConfig`. `basePath` is the URL prefix the build is hosted
  ## under (`""` = the root channel, `"/nightly"` = the nightly channel); it is
  ## normalized by `normalizeBasePath`.
  let base = normalizeBasePath(basePath)
  DocsConfig(
    siteTitle: "CodeTracer",
    siteDescription: "Time-travel debugging, live replay, Hot Code Reloading, LiveDiff code review, and MCP trace querying for mainstream and specialist languages.",
    defaultRoute: "/",
    stylesheetHref: "/assets/style.css",
    baseUrl: docsSiteOrigin & base,
    basePath: base,
    # Mainstream-first 6-section information architecture:
    #   1. Get Started          (install, quickstart, interface choice, matrix)
    #   2. Core Debugging       (time-travel, Omniscience/Flow, variables, call trace, origin)
    #   3. Live Replay          (Edit Mode & HCR, Terminal Output Replay, Visual Replay, HTTP/Multi-Process)
    #   4. LiveDiff             (Unified diff, Browser Extension, calm AI Agent UX, MCP, CI)
    #   5. Languages            (mainstream Depth-1; collapsible Smart Contracts & ZK Depth-2)
    #   6. Reference            (CLI, recorders, MCP/JSON-RPC, LiveDiff API, trace format, config, shortcuts, glossary)
    sectionOrder: @[
      "get_started",
      "core_debugging",
      "live_replay",
      "live_diff",
      "languages",
      "reference",
    ],
    siteLogo: "/assets/img/logo-black-horizontal.svg",
    logoHref: "/",
    footerHtml: "Built by <a href=\"https://github.com/metacraft-labs\">metacraft-labs</a> · <a href=\"https://codetracer.com\">codetracer.com</a> — 2026",
    appScriptHref: defaultAppScriptUrl,
    expandAllNavSections: true,
    emitLlmsTxt: true,
    headerLinks: @[
      (label: "Install", href: "/get_started/installation"),
      (label: "Support", href: "/support"),
      (label: "FAQ", href: "/faq"),
      (label: "codetracer.com", href: "https://codetracer.com"),
    ],
    sidebarLinks: @[
      (label: "Github", href: "https://github.com/metacraft-labs/codetracer",
       icon: "/assets/img/icon__github.svg"),
      (label: "Twitter", href: "https://x.com/CodeTracerIDE",
       icon: "/assets/img/icon__twitter.svg"),
    ],
    sidebarThemeToggle: true,
    needHelp: (
      heading: "Need some help?",
      links: @[
        (label: "Contact our support", href: "/support",
         icon: "/assets/img/icon__support.svg"),
        (label: "Frequently asked questions", href: "/faq",
         icon: "/assets/img/icon__faq.svg"),
      ],
    ),
  )

proc collapseNavSection(html, key: string): string =
  let expandedMarker =
    "<div class=\"docs-nav-section docs-nav-section-expanded\" data-nav-key=\"" &
    key & "\"><button type=\"button\" class=\"docs-nav-section-title\" aria-expanded=\"true\">"
  let collapsedMarker =
    "<div class=\"docs-nav-section\" data-nav-key=\"" &
    key & "\"><button type=\"button\" class=\"docs-nav-section-title\" aria-expanded=\"false\">"
  html.replace(expandedMarker, collapsedMarker)

proc renderInlineBackticks(text: string): string =
  ## Converts literal `` `code` `` pairs inside heading/TOC text to `<code>`.
  if '`' notin text:
    return text
  result = newStringOfCap(text.len + 16)
  var i = 0
  while i < text.len:
    if text[i] == '`':
      let closeAt = text.find('`', i + 1)
      if closeAt > i + 1:
        result.add("<code>")
        result.add(text[i + 1 ..< closeAt])
        result.add("</code>")
        i = closeAt + 1
        continue
    result.add(text[i])
    inc i

proc formatHeadingBackticks(html: string): string =
  ## Replaces raw backtick spans inside rendered markdown headings and TOC items.
  result = html
  for openPrefix in ["<h2 class=\"docs-md-heading\"", "<h3 class=\"docs-md-heading\"",
                     "<h4 class=\"docs-md-heading\"", "<li class=\"docs-nav-toc-item\"><a "]:
    let closeTag =
      if openPrefix.startsWith("<h2"): "</h2>"
      elif openPrefix.startsWith("<h3"): "</h3>"
      elif openPrefix.startsWith("<h4"): "</h4>"
      else: "</a>"
    var pos = 0
    while true:
      let s = result.find(openPrefix, pos)
      if s < 0: break
      let gt = result.find('>', s + openPrefix.len)
      if gt < 0: break
      let e = result.find(closeTag, gt + 1)
      if e < 0: break
      let inner = result[gt + 1 ..< e]
      if '`' in inner:
        let replaced = renderInlineBackticks(inner)
        result = result[0 .. gt] & replaced & result[e .. ^1]
        pos = gt + 1 + replaced.len + closeTag.len
      else:
        pos = e + closeTag.len

proc fixLogoAlt(html: string): string =
  ## Keeps the header brand logo alt text consistently set to "CodeTracer".
  const marker = "<img class=\"docs-logo\""
  let start = html.find(marker)
  if start < 0: return html
  let altAt = html.find(" alt=\"", start)
  let tagEnd = html.find(">", start)
  if altAt < 0 or tagEnd < 0 or altAt > tagEnd: return html
  let valStart = altAt + 6
  let valEnd = html.find("\"", valStart)
  if valEnd < 0 or valEnd > tagEnd: return html
  html[0 ..< valStart] & "CodeTracer" & html[valEnd .. ^1]

proc promoteArticleTitle(html: string): string =
  ## Converts the header `<h1 class="docs-title">` into a `<span class="docs-title">`
  ## and injects a single semantic `<h1 class="ct-article-h1">` at the top of
  ## `.docs-md-body` on non-landing pages so both desktop and mobile render a
  ## clear page heading with proper single-H1 hierarchy.
  const openTag = "<h1 class=\"docs-title\">"
  const closeTag = "</h1>"
  let s = html.find(openTag)
  if s < 0: return html
  let e = html.find(closeTag, s + openTag.len)
  if e < 0: return html
  let titleHtml = html[s + openTag.len ..< e]
  result =
    html[0 ..< s] & "<span class=\"docs-title\">" & titleHtml & "</span>" &
    html[e + closeTag.len .. ^1]
  if not result.contains("class=\"docs-md-hero\"") and titleHtml.len > 0:
    const bodyMarker = "<div class=\"docs-md-body\">"
    let bAt = result.find(bodyMarker)
    if bAt >= 0 and not result.contains("class=\"ct-article-h1\""):
      let insertAt = bAt + bodyMarker.len
      result =
        result[0 ..< insertAt] &
        "<h1 class=\"ct-article-h1\">" & renderInlineBackticks(titleHtml) & "</h1>" &
        result[insertAt .. ^1]

proc polishRenderedHtml*(html, routePath: string): string =
  ## Applies deterministic presentation polish on SSR/SSG HTML:
  ##   1. Ensures `<meta name="viewport">` and late-cascade `bookCssOverrides`
  ##      are present in `<head>` so mobile and desktop responsive rules always win.
  ##   2. Keeps Depth-2 subsections in `collapsedSubsections` collapsed unless
  ##      the active page is inside that subsection.
  ##   3. Keeps top-level sidebar compact so all 6 section headers and footer
  ##      controls stay visible above the desktop 900px fold:
  ##      - On `/` (and `/faq`, `/support`), `get_started` starts expanded.
  ##      - On any inner page, the active top-level section starts expanded
  ##        while other top-level sections start collapsed (clickable to expand).
  ##   4. Promotes a single semantic article `<h1>` on non-landing pages, sets
  ##      header logo alt text to "CodeTracer", renders inline code in headings,
  ##      and enforces canonical "LiveDiff" / "Smart Contracts & ZK" labels.
  result = html
  if not result.contains("name=\"viewport\""):
    result = result.replace(
      "<meta charset=\"utf-8\" />",
      "<meta charset=\"utf-8\" /><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\" />",
    )

  result = fixLogoAlt(result)
  result = promoteArticleTitle(result)
  result = formatHeadingBackticks(result)

  let cleanRoute = routePath.strip(chars = {'/'})
  let activeTop =
    if cleanRoute.len == 0: ""
    elif '/' in cleanRoute: cleanRoute.split('/')[0]
    else: cleanRoute

  const topSections = [
    "get_started", "core_debugging", "live_replay",
    "live_diff", "languages", "reference",
  ]
  for sec in topSections:
    let keepOpen =
      if activeTop.len == 0 or activeTop in ["faq", "support"]:
        sec == "get_started"
      else:
        sec == activeTop
    if not keepOpen:
      result = collapseNavSection(result, sec)

  for subKey in collapsedSubsections:
    let isInside = cleanRoute == subKey or cleanRoute.startsWith(subKey & "/")
    if not isInside:
      result = collapseNavSection(result, subKey)

  result = result.replace(
    "class=\"docs-nav-section-title\" aria-expanded=\"true\">Live Diff</button>",
    "class=\"docs-nav-section-title\" aria-expanded=\"true\">LiveDiff</button>",
  )
  result = result.replace(
    "class=\"docs-nav-section-title\" aria-expanded=\"false\">Live Diff</button>",
    "class=\"docs-nav-section-title\" aria-expanded=\"false\">LiveDiff</button>",
  )
  result = result.replace(
    "class=\"docs-nav-section-title\" aria-expanded=\"true\">Smart Contracts And Zk</button>",
    "class=\"docs-nav-section-title\" aria-expanded=\"true\">Smart Contracts &amp; ZK</button>",
  )
  result = result.replace(
    "class=\"docs-nav-section-title\" aria-expanded=\"false\">Smart Contracts And Zk</button>",
    "class=\"docs-nav-section-title\" aria-expanded=\"false\">Smart Contracts &amp; ZK</button>",
  )
  result = result.replace(">Live Diff</a>", ">LiveDiff</a>")
  result = result.replace(
    ">Languages Smart Contracts And Zk</a>",
    ">Smart Contracts &amp; ZK</a>",
  )

  # Add a mobile collapsible Menu bar + desktop back-to-reference link inside reference nav sidebars
  if cleanRoute in ["reference/cli", "reference/mcp", "reference/api", "reference/sdk"]:
    const navHeaderMarker = "<div class=\"docs-ref-nav-header\">"
    if navHeaderMarker in result and "docs-ref-back-link" notin result:
      let mobileTitle =
        case cleanRoute
        of "reference/cli": "CLI Reference"
        of "reference/mcp": "MCP &amp; JSON-RPC"
        of "reference/api": "LiveDiff REST API"
        of "reference/sdk": "Python SDK"
        else: "Reference"
      result = result.replace(
        navHeaderMarker,
        "<div class=\"docs-ref-mobile-bar\">" &
          "<button type=\"button\" class=\"docs-ref-mobile-toggle\" aria-expanded=\"false\">Menu</button>" &
          "<span class=\"docs-ref-mobile-title\">" & mobileTitle & "</span>" &
          "<a class=\"docs-ref-mobile-back\" href=\"/reference/\">&#8592; Reference</a>" &
        "</div>" &
        "<a class=\"docs-ref-back-link\" href=\"/reference/\">&#8592; All Reference Docs</a>" &
        navHeaderMarker,
      )
