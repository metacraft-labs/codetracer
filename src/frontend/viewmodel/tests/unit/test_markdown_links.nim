## A plugin's Markdown reaches the page as elements (`view_vocabulary/
## web_binding`). Its links lead only to http, https and mailto; a link of any
## other scheme keeps its text and has no target, since a click on it would run
## or open what the text names.

import std/[tables, unittest]
import isonim/testing/mock_dom
import ../../../../common/view_vocabulary
import ../../../view_vocabulary/web_binding

proc anchors(node: MockNode; into: var seq[MockNode]) =
  if node.tag == "a": into.add node
  for child in node.children: child.anchors(into)

proc linkOf(target: string): MockNode =
  let r = MockRenderer()
  let root = renderWeb[MockRenderer, MockNode](
    r, viewMarkdown("m", "see [the text](" & target & ") here")).root
  var found: seq[MockNode]
  root.anchors(found)
  doAssert found.len == 1, target & ": " & $found.len & " links"
  found[0]

suite "a plugin's Markdown links":
  test "http, https and mailto keep their target":
    for target in ["https://example.com/a", "http://example.com", "mailto:a@example.com",
                   "HTTPS://example.com"]:
      check linkOf(target).attributes.getOrDefault("href") == target

  test "any other scheme keeps the text and gets no target":
    for target in ["javascript:alert`1`", "JavaScript:alert`1`", "file:///etc/hosts",
                   "data:text/html,x", "vscode:x", "//example.com", "x.html"]:
      let link = linkOf(target)
      check "href" notin link.attributes
      check link.textContent == "the text"
