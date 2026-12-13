## codetracer/docs/book-isonim -- header/sidebar chrome test (C-target).

import std/[unittest, strutils]
import ../src/book_ssr

proc headerRegion(html: string): string =
  let startMarker = "id=\"docs-region-header\""
  let s = html.find(startMarker)
  if s < 0: return ""
  let e = html.find("</header>", s)
  if e < 0: return ""
  html[s ..< e]

suite "book chrome: header nav buttons + sidebar social + theme pill":
  test "the header carries the Install / Support / FAQ / codetracer.com nav buttons":
    let (status, html) = renderRoute("/", "content")
    check status == 200
    check html.contains("class=\"docs-header-nav\"")
    check html.contains("class=\"docs-header-nav-btn\" href=\"/get_started/installation\">Install</a>")
    check html.contains("class=\"docs-header-nav-btn\" href=\"/support\">Support</a>")
    check html.contains("class=\"docs-header-nav-btn\" href=\"/faq\">FAQ</a>")
    check html.contains("class=\"docs-header-nav-btn\" href=\"https://codetracer.com\">codetracer.com</a>")

  test "the sidebar carries the Github + Twitter social links with icons":
    let (_, html) = renderRoute("/", "content")
    check html.contains("class=\"docs-sidebar-extras\"")
    check html.contains(
      "class=\"docs-sidebar-link\" href=\"https://github.com/metacraft-labs/codetracer\"")
    check html.contains("class=\"docs-sidebar-link\" href=\"https://x.com/CodeTracerIDE\"")
    check html.contains("/assets/img/icon__github.svg")
    check html.contains("/assets/img/icon__twitter.svg")
    check html.contains("<span>Github</span>")
    check html.contains("<span>Twitter</span>")

  test "the theme toggle lives in the sidebar pill; the header does not emit it":
    let (_, html) = renderRoute("/", "content")
    check html.contains("class=\"docs-theme-switch-wrap\"")
    check html.contains("id=\"docs-theme-toggle\"")
    check html.count("id=\"docs-theme-toggle\"") == 1
    let header = headerRegion(html)
    check header.len > 0
    check not header.contains("docs-theme-toggle")

  test "an ordinary article page gets the same header + sidebar chrome":
    let (status, html) = renderRoute("/get_started/what_is_codetracer", "content")
    check status == 200
    check html.contains("class=\"docs-header-nav-btn\" href=\"/faq\">FAQ</a>")
    check html.contains("class=\"docs-theme-switch-wrap\"")
    let header = headerRegion(html)
    check not header.contains("docs-theme-toggle")

  test "structured reference pages share the identical header + sidebar theme-pill chrome":
    for route in ["/reference/cli", "/reference/mcp", "/reference/api", "/reference/sdk"]:
      let (status, html) = renderRoute(route, "content")
      check status == 200
      check html.contains("class=\"docs-header-nav-btn\" href=\"/faq\">FAQ</a>")
      check html.contains("class=\"docs-theme-switch-wrap\"")
      check html.count("id=\"docs-theme-toggle\"") == 1
      let header = headerRegion(html)
      check header.len > 0
      check not header.contains("docs-theme-toggle")
