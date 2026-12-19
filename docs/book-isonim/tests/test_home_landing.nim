## codetracer/docs/book-isonim -- Phase 2 mainstream-first home landing test (C-target).

import std/[unittest, strutils]
import ../src/book_ssr
import ../src/dev

suite "book home renders the mainstream-first landing (hero + cards + real UI screenshot)":
  test "the home is the landing: hero + Start-here + Popular-guides grids":
    let (status, html) = renderRoute("/", "content")
    check status == 200

    check html.contains("class=\"docs-md-hero\"")
    check html.contains("class=\"docs-md-hero-title\"")
    check html.contains("CodeTracer Documentation")
    check html.contains("class=\"docs-md-button\" href=\"/get_started/quickstart\"")
    check html.contains("class=\"docs-md-button docs-md-button-secondary\" href=\"/get_started/installation\"")
    check not html.contains("class=\"docs-md-hero-subtitle\"")

    check html.contains("class=\"docs-md-card-grid\">")
    check html.contains("class=\"docs-md-card-grid docs-md-card-grid--compact\">")
    check html.count("class=\"docs-md-card\" href=") == 6
    check html.count("class=\"docs-md-card docs-md-card--compact\" href=") == 6
    check html.contains("class=\"docs-main")
    check not html.contains("docs-nav-adjacent")

  test "the six category cards route to all six top-level sections":
    let (_, html) = renderRoute("/", "content")
    for (title, href) in [
      ("Get Started", "/get_started"),
      ("Core Debugging", "/core_debugging"),
      ("Live Replay &amp; HCR", "/live_replay"),
      ("LiveDiff &amp; AI Agents", "/live_diff"),
      ("Languages", "/languages"),
      ("Reference", "/reference"),
    ]:
      check html.contains("class=\"docs-md-card\" href=\"" & href & "\"")
      check html.contains("class=\"docs-md-card-title\">" & title & "</div>")

  test "the popular-guides grid links six mainstream guides to real pages":
    let (_, html) = renderRoute("/", "content")
    for (title, href) in [
      ("Installation", "/get_started/installation"),
      ("2-Minute Quickstart", "/get_started/quickstart"),
      ("Omniscience &amp; Flow", "/core_debugging/omniscience_and_flow"),
      ("Hot Code Reloading", "/live_replay/hot_code_reloading"),
      ("LiveDiff Code Review", "/live_diff"),
      ("ct CLI Reference", "/reference/ct_cli"),
    ]:
      check html.contains("class=\"docs-md-card docs-md-card--compact\" href=\"" & href & "\"")
      check html.contains("class=\"docs-md-card-title\">" & title & "</div>")

  test "a normal article page keeps the narrow column + prev/next pager":
    let (status, html) = renderRoute("/get_started/what_is_codetracer", "content")
    check status == 200
    check html.contains("class=\"docs-main\" tabindex=\"-1\">")
    check not html.contains("docs-main--wide")
    check html.contains("docs-nav-adjacent")

  test "card/button hrefs are resolved routes, never raw .md content paths":
    let (_, html) = renderRoute("/", "content")
    let bodyAt = html.find("class=\"docs-md-body\"")
    check bodyAt >= 0
    let body = html[bodyAt .. ^1]
    check not body.contains(".md\"")
    check not body.contains("index.md")

  test "the home shows a real workspace screenshot and no legacy Noir YouTube embed":
    let (_, html) = renderRoute("/", "content")
    check html.contains("/assets/img/core/workspace-overview.png")
    check not html.contains("xZsJ55JVqmU")

  test "the 'Need some help?' footer block renders with support + FAQ and attribution":
    let (_, html) = renderRoute("/", "content")
    check html.contains("class=\"docs-need-help\"")
    check html.contains("class=\"docs-need-help-heading\">Need some help?</div>")
    check html.contains("class=\"docs-need-help-link\" href=\"/support\"")
    check html.contains("class=\"docs-need-help-link\" href=\"/faq\"")
    check html.contains("Built by <a href=\"https://github.com/metacraft-labs\">metacraft-labs</a>")
    let needHelpAt = html.find("docs-need-help")
    let footerAt = html.find("class=\"docs-footer\"")
    check needHelpAt >= 0 and footerAt >= 0
    check needHelpAt < footerAt

  test "the landing CSS matches the constrained central column and 2-up card grid":
    let (cssStatus, _, css) = handleRoute(newDocsDevServer(), "/assets/style.css")
    check cssStatus == 200
    check css.contains("grid-template-columns: repeat(2, minmax(0, 1fr))")
    check not css.contains("repeat(3, minmax(0, 1fr))")
    check not css.contains("2 / -1")
    check css.contains(".docs-main.docs-main--wide {")
