## tests/test_rich_html_page_bounds.nim
##
## The numbers a page gives the renderer: column spans and heights. A table has
## at most the thousand columns HTML allows a span to be, or one for every cell,
## and a page is drawn on a canvas of at most `MaxCanvasBytes`.
##
## falsifying_mutation: drop the clamp in `cellColspan` -- "a column span"
##   fails.
## falsifying_mutation: drop the check in `rasterizeDisplayList` -- "a page's
##   canvas" fails.
## negative_control: the first test of each suite, an ordinary page.

import std/[os, strutils, unittest]
import ../src/common/rich_html

proc table(cells: string): RichDisplayList =
  layoutRichHtml("<table><tr>" & cells & "</tr><tr><td>a</td><td>b</td></tr></table>",
                 defaultLayoutOptions(760, rtkDark), makeTtfMeasurer(nil))

suite "a column span":
  test "spans its columns":
    check table("<td colspan=\"2\">wide</td>").ops.len > 4

  test "over a thousand counts as a thousand":
    let most = table("<td colspan=\"1000\">wide</td><td>x</td>")
    for span in ["1001", "20000", "300000"]:
      checkpoint span
      let dl = table("<td colspan=\"" & span & "\">wide</td><td>x</td>")
      check dl.ops.len == most.ops.len
      for i in 0 ..< min(dl.ops.len, most.ops.len):
        check dl.ops[i].x == most.ops[i].x and dl.ops[i].w == most.ops[i].w

  test "leaves the cells after it a column of their own":
    for cells in ["<td colspan=\"1000\">first</td><td>second</td>",
                  "<td colspan=\"1000\">first</td><td colspan=\"1000\">middle</td><td>second</td>"]:
      var second = 0
      for op in table(cells).ops:
        if op.kind == ropText and "second" in op.text: inc second
      check second == 1

  test "past the range of an integer is a column span too":
    for span in ["9223372036854775807", "99999999999999999999", "-5", "0", "x"]:
      checkpoint span
      check table("<td colspan=\"" & span & "\">wide</td><td>x</td>").ops.len > 4

  test "a row of more cells than that keeps its cells":
    var texts = 0
    for op in table(repeat("<td>c</td>", 1200)).ops:
      if op.kind == ropText: inc texts
    check texts == 1202

suite "a page's canvas":
  proc page(height: string): string =
    "<div style=\"height:" & height & "px;background-color:#123456\">x</div>"
  let path = getTempDir() / "ct-page-bounds-" & $getCurrentProcessId() & ".png"

  test "of ordinary height is exported":
    defer: removeFile(path)
    check renderRichHtmlToPng(page("900"), path) == ""
    check fileExists(path)

  test "over the limit is refused with a reason, and no file":
    for height in ["3000000", "1000000000000", "9300000000000000000", "1e30"]:
      checkpoint height
      check "limit" in renderRichHtmlToPng(page(height), path)
      check not fileExists(path)

  test "takes positions past the range of an integer":
    defer: removeFile(path)
    for style in ["margin-left:1e19px", "margin-left:1e30px", "margin-left:-1e30px",
                  "padding:1e19px 0 0 1e19px", "display:flex;gap:1e19px"]:
      checkpoint style
      let answer = renderRichHtmlToPng("<div style=\"" & style & "\"><p>text</p><p>more</p></div>", path)
      check answer == "" or "limit" in answer

  test "has the limit its caller gives":
    let dl = layoutRichHtml("<p>x</p>", defaultLayoutOptions(760, rtkDark), makeTtfMeasurer(nil))
    let bytes = dl.width * dl.height * 4
    check rasterizeDisplayList(dl, nil, maxBytes = bytes).pixels.len == bytes
    expect ValueError: discard rasterizeDisplayList(dl, nil, maxBytes = bytes - 1)
