## codetracer/docs/book-isonim -- published-URL redirect generation.
##
## Preserves 100% backward compatibility for:
##   1. Legacy mdBook `*.html` deep links enumerated from `docs/book/src/SUMMARY.md`.
##   2. Clean routes previously published by `book-isonim` that moved during the
##      Phase 2 mainstream-first IA reorganization (`movedRoutes`).
##
## Emits both:
##   * HTML meta-refresh stubs (required for GitHub Pages hosting, which ignores
##     `_redirects`), and
##   * a root `_redirects` manifest (`<old> <new> 301`) for Cloudflare Pages.
##
## Supports internal site-relative targets (prefixed with `basePath` on `/nightly`
## and `/pr/<N>` channels), `#fragment` anchors (kept in refresh/JS/link, stripped
## from `<link rel="canonical">`), and external `https://` targets (never prefixed
## with `basePath`, channel-branch parameterised for contributor docs on GitHub).

import std/[os, strutils]
import core/base_path

type
  LegacyRedirect* = object
    oldUrl*: string      ## legacy URL, e.g. "/getting_started/python.html"
    oldRelPath*: string  ## public-relative stub path, e.g. "getting_started/python.html"
    newRoute*: string    ## new canonical destination (site-relative or https://)
    needsStub*: bool     ## false only for the root /index.html (real home page lives there)

  RedirectCounts* = tuple[legacy, moved: int]

proc channelBranch*(basePath = ""): string =
  ## GitHub branch used for external contributor-doc redirects: `stable` on the
  ## released root channel, `dev` on `/nightly` and `/pr/<N>` channels.
  if normalizeBasePath(basePath).len == 0: "stable" else: "dev"

proc isExternalTarget*(target: string): bool =
  target.startsWith("https://") or target.startsWith("http://")

proc stripFragment*(url: string): string =
  let hashIdx = url.find('#')
  if hashIdx >= 0: url[0 ..< hashIdx] else: url

proc githubContributorUrl*(relPath: string; basePath = ""): string =
  "https://github.com/metacraft-labs/codetracer/blob/" &
    channelBranch(basePath) & "/" & relPath

proc movedRoutesFor*(basePath = ""): seq[tuple[oldRoute, newRoute: string]] =
  ## Append-only list of previously published `book-isonim` clean routes that
  ## moved to new canonical destinations.
  @[
    # Legacy DeepReview / LiveDiff routes
    (oldRoute: "/usage_guide/deep_review", newRoute: "/live_diff"),
    (oldRoute: "/deep_review", newRoute: "/live_diff"),
    (oldRoute: "/deep_review/collecting", newRoute: "/live_diff/collecting"),
    (oldRoute: "/deep_review/reading", newRoute: "/live_diff/reading"),
    (oldRoute: "/deep_review/agent_workflow", newRoute: "/live_diff/agent_workflow"),
    (oldRoute: "/deep_review/not_yet_available", newRoute: "/live_diff/not_yet_available"),
    (oldRoute: "/livediff", newRoute: "/live_diff"),
    (oldRoute: "/livediff/collecting", newRoute: "/live_diff/collecting"),
    (oldRoute: "/livediff/reading", newRoute: "/live_diff/reading"),
    (oldRoute: "/livediff/agent_workflow", newRoute: "/live_diff/agent_workflow"),
    (oldRoute: "/livediff/not_yet_available", newRoute: "/live_diff/not_yet_available"),

    # Getting Started -> Get Started & Languages (mainstream Depth-1 / ZK Depth-2)
    (oldRoute: "/getting_started", newRoute: "/languages"),
    (oldRoute: "/getting_started/introduction", newRoute: "/get_started/what_is_codetracer"),
    (oldRoute: "/getting_started/installation", newRoute: "/get_started/installation"),
    (oldRoute: "/getting_started/python", newRoute: "/languages/python"),
    (oldRoute: "/getting_started/javascript", newRoute: "/languages/javascript"),
    (oldRoute: "/getting_started/ruby", newRoute: "/languages/ruby"),
    (oldRoute: "/getting_started/php", newRoute: "/languages/php"),
    (oldRoute: "/getting_started/elixir", newRoute: "/languages/elixir"),
    (oldRoute: "/getting_started/wasm", newRoute: "/languages/wasm"),
    (oldRoute: "/getting_started/noir", newRoute: "/languages/smart_contracts_and_zk/noir"),
    (oldRoute: "/getting_started/solidity", newRoute: "/languages/smart_contracts_and_zk/solidity"),
    (oldRoute: "/getting_started/cairo", newRoute: "/languages/smart_contracts_and_zk/cairo"),
    (oldRoute: "/getting_started/move", newRoute: "/languages/smart_contracts_and_zk/move"),
    (oldRoute: "/getting_started/solana", newRoute: "/languages/smart_contracts_and_zk/solana"),
    (oldRoute: "/getting_started/stylus", newRoute: "/languages/smart_contracts_and_zk/stylus"),
    (oldRoute: "/getting_started/circom", newRoute: "/languages/smart_contracts_and_zk/circom"),
    (oldRoute: "/getting_started/sway", newRoute: "/languages/smart_contracts_and_zk/sway"),
    (oldRoute: "/getting_started/aiken", newRoute: "/languages/smart_contracts_and_zk/aiken"),
    (oldRoute: "/getting_started/cadence", newRoute: "/languages/smart_contracts_and_zk/cadence"),
    (oldRoute: "/getting_started/leo", newRoute: "/languages/smart_contracts_and_zk/leo"),
    (oldRoute: "/getting_started/miden", newRoute: "/languages/smart_contracts_and_zk/miden"),
    (oldRoute: "/getting_started/polkavm", newRoute: "/languages/smart_contracts_and_zk/polkavm"),
    (oldRoute: "/getting_started/tolk", newRoute: "/languages/smart_contracts_and_zk/tolk"),

    # Usage Guide -> Core Debugging, Live Replay, LiveDiff, Languages
    (oldRoute: "/usage_guide", newRoute: "/core_debugging"),
    (oldRoute: "/usage_guide/cli", newRoute: "/core_debugging/desktop_and_terminal_ui"),
    (oldRoute: "/usage_guide/gui", newRoute: "/core_debugging/desktop_and_terminal_ui"),
    (oldRoute: "/usage_guide/terminal-setup", newRoute: "/core_debugging/terminal_setup"),
    (oldRoute: "/usage_guide/tracepoints", newRoute: "/core_debugging/tracepoints"),
    (oldRoute: "/usage_guide/value-origin-tracking", newRoute: "/core_debugging/value_origin_tracking"),
    (oldRoute: "/usage_guide/plugins", newRoute: "/core_debugging/plugins"),
    (oldRoute: "/usage_guide/visual_recordings", newRoute: "/live_replay/visual_replay"),
    (oldRoute: "/usage_guide/recording-a-browser-app", newRoute: "/live_replay/browser_js_apps"),
    (oldRoute: "/usage_guide/variable-rename-list", newRoute: "/live_replay/browser_js_apps#variable-rename-list"),
    (oldRoute: "/usage_guide/live-request-tracking", newRoute: "/live_replay/live_http_requests"),
    (oldRoute: "/usage_guide/live-requests-python", newRoute: "/live_replay/live_http_requests#python"),
    (oldRoute: "/usage_guide/live-requests-ruby", newRoute: "/live_replay/live_http_requests#ruby"),
    (oldRoute: "/usage_guide/live-requests-php", newRoute: "/live_replay/live_http_requests#php"),
    (oldRoute: "/usage_guide/live-requests-elixir", newRoute: "/live_replay/live_http_requests#elixir"),
    (oldRoute: "/usage_guide/live-requests-javascript", newRoute: "/live_replay/live_http_requests#javascript"),
    (oldRoute: "/usage_guide/live-requests-native", newRoute: "/live_replay/live_http_requests#native"),
    (oldRoute: "/usage_guide/cross-tracer-demo", newRoute: "/live_replay/multi_process"),
    (oldRoute: "/usage_guide/codetracer_shell", newRoute: "/live_replay/hot_code_reloading"),
    (oldRoute: "/usage_guide/incremental-testing", newRoute: "/core_debugging/incremental_testing"),
    (oldRoute: "/usage_guide/nim-compile-time-tracing", newRoute: "/languages/nim"),
    (oldRoute: "/usage_guide/omniscient-db-size-bench", newRoute: "/core_debugging/backends_and_overhead"),
    (oldRoute: "/usage_guide/native-omniscient-timing-bench", newRoute: "/core_debugging/backends_and_overhead"),
    (oldRoute: "/usage_guide/slice-prep-speed-bench", newRoute: "/core_debugging/backends_and_overhead"),
    (oldRoute: "/usage_guide/gui-ops-latency-bench", newRoute: "/core_debugging/backends_and_overhead"),

    # Reference renames & contributor doc migrations
    (oldRoute: "/reference/mcp-tools", newRoute: "/reference/mcp_tools"),
    (oldRoute: "/reference/origin-kinds", newRoute: "/reference/origin_kinds"),
    (oldRoute: "/reference/environment_variables", newRoute: "/reference/configuration"),
    (oldRoute: "/reference/logs", newRoute: "/get_started/logs_and_diagnostics"),
    (oldRoute: "/reference/troubleshooting", newRoute: "/get_started/troubleshooting"),
    (oldRoute: "/reference/contributing", newRoute: githubContributorUrl("CONTRIBUTING.md", basePath)),
    (oldRoute: "/reference/build_systems", newRoute: githubContributorUrl("docs/contributors/build-systems.md", basePath)),
    (oldRoute: "/reference/building_docs", newRoute: githubContributorUrl("docs/contributors/building-docs.md", basePath)),

    # Onboarding & retired auth stubs (CodeTracer docs require no account)
    (oldRoute: "/sign-in", newRoute: "/get_started/quickstart"),
    (oldRoute: "/sign-up", newRoute: "/get_started/quickstart"),
    (oldRoute: "/docs/try", newRoute: "/get_started/quickstart"),
  ]

const movedRoutes* = movedRoutesFor("")

proc mapNewRoute*(relNoExt: string; basePath = ""): string =
  ## Map a legacy mdBook source path (no `.md`, forward-slash) directly to its
  ## canonical Phase 2 destination with zero double-hops.
  case relNoExt
  of "introduction": "/get_started/what_is_codetracer"
  of "installation": "/get_started/installation"
  of "CONTRIBUTING": githubContributorUrl("CONTRIBUTING.md", basePath)
  of "getting_started/overview": "/languages"
  of "getting_started/python": "/languages/python"
  of "getting_started/ruby": "/languages/ruby"
  of "getting_started/javascript": "/languages/javascript"
  of "getting_started/wasm": "/languages/wasm"
  of "getting_started/noir": "/languages/smart_contracts_and_zk/noir"
  of "getting_started/circom": "/languages/smart_contracts_and_zk/circom"
  of "getting_started/miden": "/languages/smart_contracts_and_zk/miden"
  of "getting_started/leo": "/languages/smart_contracts_and_zk/leo"
  of "getting_started/solidity": "/languages/smart_contracts_and_zk/solidity"
  of "getting_started/stylus": "/languages/smart_contracts_and_zk/stylus"
  of "getting_started/cairo": "/languages/smart_contracts_and_zk/cairo"
  of "getting_started/aiken": "/languages/smart_contracts_and_zk/aiken"
  of "getting_started/cadence": "/languages/smart_contracts_and_zk/cadence"
  of "getting_started/move": "/languages/smart_contracts_and_zk/move"
  of "getting_started/solana": "/languages/smart_contracts_and_zk/solana"
  of "getting_started/sway": "/languages/smart_contracts_and_zk/sway"
  of "getting_started/polkavm": "/languages/smart_contracts_and_zk/polkavm"
  of "getting_started/tolk": "/languages/smart_contracts_and_zk/tolk"
  of "usage_guide/overview": "/core_debugging"
  of "usage_guide/cli": "/core_debugging/desktop_and_terminal_ui"
  of "usage_guide/gui": "/core_debugging/desktop_and_terminal_ui"
  of "usage_guide/visual_recordings": "/live_replay/visual_replay"
  of "usage_guide/tracepoints": "/core_debugging/tracepoints"
  of "usage_guide/plugins": "/core_debugging/plugins"
  of "usage_guide/incremental-testing": "/core_debugging/incremental_testing"
  of "usage_guide/value-origin-tracking": "/core_debugging/value_origin_tracking"
  of "usage_guide/cross-tracer-demo": "/live_replay/multi_process"
  of "usage_guide/variable-rename-list": "/live_replay/browser_js_apps#variable-rename-list"
  of "usage_guide/codetracer_shell": "/live_replay/hot_code_reloading"
  of "usage_guide/omniscient-db-size-bench",
     "usage_guide/native-omniscient-timing-bench",
     "usage_guide/slice-prep-speed-bench",
     "usage_guide/gui-ops-latency-bench":
    "/core_debugging/backends_and_overhead"
  of "reference/ct_cli": "/reference/ct_cli"
  of "reference/mcp-tools": "/reference/mcp_tools"
  of "reference/origin-kinds": "/reference/origin_kinds"
  of "reference/recorders": "/reference/recorders"
  of "reference/watchpoints": "/reference/watchpoints"
  of "building_and_packaging/build_systems":
    githubContributorUrl("docs/contributors/build-systems.md", basePath)
  of "building_and_packaging/writing_plugins": "/reference/writing_plugins"
  of "misc/logs": "/get_started/logs_and_diagnostics"
  of "misc/troubleshooting": "/get_started/troubleshooting"
  of "misc/environment_variables": "/reference/configuration"
  of "misc/building_docs":
    githubContributorUrl("docs/contributors/building-docs.md", basePath)
  else:
    if relNoExt.endsWith("/overview"):
      "/" & relNoExt[0 ..< relNoExt.len - "/overview".len]
    else:
      "/" & relNoExt

proc parseSummaryPaths*(summaryText: string): seq[string] =
  ## Extract every `](./PATH.md)` link target from an mdBook SUMMARY.md.
  for line in summaryText.splitLines():
    var i = 0
    while true:
      let open = line.find("](./", i)
      if open < 0: break
      let start = open + len("](./")
      let close = line.find(')', start)
      if close < 0: break
      let target = line[start ..< close]
      if target.endsWith(".md"):
        result.add target
      i = close + 1

proc legacyRedirects*(summaryPath: string; basePath = ""): seq[LegacyRedirect] =
  ## Enumerate legacy `*.html` URLs from `SUMMARY.md` and map each to its
  ## canonical destination.
  let text = readFile(summaryPath)
  for rel in parseSummaryPaths(text):
    let relNoExt = rel[0 ..< rel.len - ".md".len]
    let oldRelPath = relNoExt & ".html"
    result.add LegacyRedirect(
      oldUrl: "/" & oldRelPath,
      oldRelPath: oldRelPath,
      newRoute: mapNewRoute(relNoExt, basePath),
      needsStub: true)
  result.add LegacyRedirect(
    oldUrl: "/index.html",
    oldRelPath: "index.html",
    newRoute: "/",
    needsStub: false)

proc movedRouteRedirects*(basePath = ""): seq[LegacyRedirect] =
  for moved in movedRoutesFor(basePath):
    result.add LegacyRedirect(
      oldUrl: moved.oldRoute,
      oldRelPath: moved.oldRoute[1 .. ^1] & "/index.html",
      newRoute: moved.newRoute,
      needsStub: true)

proc metaRefreshStub*(targetUrl: string): string =
  ## Self-contained HTML redirect stub supporting both site-relative and
  ## absolute `https://` destinations. Preserves `#fragment` in refresh,
  ## `location.replace`, and fallback `<a>`, while stripping `#fragment` from
  ## `<link rel="canonical">`. The script also hands on the fragment the reader
  ## came with, so a link to a section still arrives there.
  ##
  ## The stub carries no `noindex`: it can be served at an address the site map
  ## lists (see `pageAddress`), and `noindex` there would hide the page.
  let canonical = stripFragment(targetUrl)
  let keepFragment = canonical == targetUrl and not isExternalTarget(targetUrl)
  "<!doctype html>\n" &
  "<html lang=\"en\">\n<head>\n" &
  "<meta charset=\"utf-8\">\n" &
  "<meta http-equiv=\"refresh\" content=\"0; url=" & targetUrl & "\">\n" &
  "<link rel=\"canonical\" href=\"" & canonical & "\">\n" &
  "<title>Redirecting…</title>\n" &
  "<script>location.replace(\"" & targetUrl & "\"" &
    (if keepFragment: " + location.hash" else: "") & ");</script>\n" &
  "</head>\n<body>\n" &
  "<p>This page has moved to <a href=\"" & targetUrl & "\">" & targetUrl & "</a>.</p>\n" &
  "</body>\n</html>\n"

proc metaRefreshTarget*(stubHtml: string): string =
  const marker = "url="
  let mIdx = stubHtml.find("http-equiv=\"refresh\"")
  if mIdx < 0: return ""
  let uIdx = stubHtml.find(marker, mIdx)
  if uIdx < 0: return ""
  let start = uIdx + marker.len
  let close = stubHtml.find('"', start)
  if close < 0: return ""
  stubHtml[start ..< close].strip()

proc isRedirectStub*(html: string): bool =
  html.contains("http-equiv=\"refresh\"")

proc resolveRedirectTarget*(newRoute, base: string): string =
  ## Prefix internal site-relative targets with `base`; leave external
  ## `https://` destinations untouched.
  if isExternalTarget(newRoute): newRoute
  else: base & newRoute

proc pageAddress*(target: string): string =
  ## The address GitHub Pages serves a page at: the route with a trailing "/",
  ## placed before any `#fragment`. External targets are returned unchanged.
  ##
  ## A stub must never send the reader to the route without the slash. For
  ## `/reference/ct_cli` GitHub Pages serves `reference/ct_cli.html` before it
  ## looks at `reference/ct_cli/index.html`; when a page kept its address, that
  ## `.html` file IS the stub, and it would redirect to itself for ever.
  if isExternalTarget(target): return target
  let route = stripFragment(target)
  if route.endsWith("/"): target
  else: route & "/" & target[route.len .. ^1]

proc generateRedirects*(publicDir, summaryPath: string;
                        basePath = ""): RedirectCounts =
  ## Write meta-refresh stubs for every legacy `*.html` path and every moved
  ## clean route under `publicDir`, plus a `_redirects` manifest covering both.
  let base = normalizeBasePath(basePath)
  var lines: seq[string] = @[]
  var counts: RedirectCounts = (legacy: 0, moved: 0)
  var clobbered: seq[string] = @[]

  proc emit(r: LegacyRedirect): bool =
    let target = resolveRedirectTarget(r.newRoute, base)
    lines.add base & r.oldUrl & " " & target & " 301"
    if not r.needsStub:
      return false
    let outPath = publicDir / r.oldRelPath
    if fileExists(outPath) and not isRedirectStub(readFile(outPath)):
      clobbered.add r.oldUrl
      return false
    createDir(outPath.parentDir())
    writeFile(outPath, metaRefreshStub(pageAddress(target)))
    true

  for r in legacyRedirects(summaryPath, base):
    if emit(r): inc counts.legacy
  for r in movedRouteRedirects(base):
    if emit(r): inc counts.moved

  writeFile(publicDir / "_redirects", lines.join("\n") & "\n")

  if clobbered.len > 0:
    raise newException(ValueError,
      "redirect target is still a real generated page, so the content did " &
      "not move: " & clobbered.join(", "))
  counts
