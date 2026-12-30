## A plugin's Markdown reaches the page as elements (`view_vocabulary/
## web_binding`). Its links lead only to http, https and mailto; one with any
## other address is not drawn as a link, since a click on it would run or open
## what the text names. Its source stays readable instead.

import std/[strutils, tables, unittest]
import isonim/testing/mock_dom
import ../../../../common/view_vocabulary
import ../../../view_vocabulary/web_binding

proc anchors(node: MockNode; into: var seq[MockNode]) =
  if node.tag == "a": into.add node
  for child in node.children: child.anchors(into)

proc drawn(target: string): tuple[links: seq[MockNode], text: string] =
  let r = MockRenderer()
  let root = renderWeb[MockRenderer, MockNode](
    r, viewMarkdown("m", "see [the text](" & target & ") here")).root
  root.anchors(result.links)
  result.text = root.textContent

suite "a plugin's Markdown links":
  test "http, https and mailto keep their target":
    for target in ["https://example.com/a", "http://example.com", "mailto:a@example.com",
                   "HTTPS://example.com"]:
      let links = drawn(target).links
      check links.len == 1
      if links.len == 1:
        check links[0].attributes.getOrDefault("href") == target
        check links[0].textContent == "the text"

  test "an address of any other kind is no link, and its source stays readable":
    for target in ["javascript:alert`1`", "JavaScript:alert`1`", "file:///etc/hosts",
                   "data:text/html,x", "vscode:x", "//example.com", "x.html"]:
      let got = drawn(target)
      check got.links.len == 0
      check "see [the text](" & target.split('`')[0] in got.text
