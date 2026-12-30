## codetracer/docs/book-isonim -- FAQ / Support utility pages test (C-target).

import std/[unittest, strutils]
import ../src/book_ssr

suite "book FAQ / Support utility pages":
  test "/faq renders the standard layout + 5-item accordion + popular cards":
    let (status, html) = renderRoute("/faq", "content")
    check status == 200
    check html.contains("id=\"docs-region-nav\"")
    check html.contains("class=\"docs-header-nav\"")
    check html.contains("class=\"docs-footer\"")
    check html.contains("class=\"docs-md-faq\"")
    check html.count("<details class=\"docs-md-faq-item\">") == 5
    check html.contains(">What is CodeTracer?</summary>")
    check html.contains("time-travel debugger")
    check html.contains("<code>ct record")
    check html.contains("class=\"docs-md-card-grid docs-md-card-grid--compact\">")
    check html.contains("Still have questions?")
    check not html.contains("docs-frame--minimal")

  test "/support renders the contact form with all fields":
    let (status, html) = renderRoute("/support", "content")
    check status == 200
    check html.contains("class=\"docs-md-form\" action=\"/support\" method=\"get\">")
    check html.contains("type=\"email\" name=\"Email\"")
    check html.contains("type=\"text\" name=\"Name\"")
    check html.contains("<select class=\"docs-md-form-input docs-md-form-select\" name=\"Category\"")
    check html.contains("<option value=\"Software\">Software</option>")
    check html.contains("<option value=\"Account\">Account</option>")
    check html.contains("<option value=\"Payments\">Payments</option>")
    check html.contains("<textarea class=\"docs-md-form-input docs-md-form-textarea\" name=\"Message\"")
    check html.contains(">Send message</button>")
    check html.contains("href=\"/faq\"")
    check html.contains("id=\"docs-region-nav\"")
    check not html.contains("docs-frame--minimal")

  test "the utility pages are HIDDEN from the docs sidebar (routed, not listed)":
    let (status, html) = renderRoute("/get_started/what_is_codetracer", "content")
    check status == 200
    let navStart = html.find("<nav class=\"docs-nav-sidebar\"")
    let navEnd = html.find("</nav>", navStart)
    check navStart >= 0 and navEnd > navStart
    let sidebarHtml = html[navStart ..< navEnd]
    check not sidebarHtml.contains("href=\"/faq\"")
    check not sidebarHtml.contains("href=\"/support\"")
