## Behaviour tests for `view_vocabulary/markdown_blocks`: the block structure
## of a `Markdown` entry's source, read back as the `outline` the cross-medium
## suite compares two renderings on.
##
## Written against a mutation pass over the module (one small change at a
## time to its source, the existing suites run, the survivors read): every
## case below fails on at least one change that kept the rest of the tree
## green. The expectations are CommonMark's for the subset the module
## documents (ATX and setext headings, paragraphs with lazy continuation,
## bullet and ordered lists, fenced and indented code, block quotes,
## thematic breaks; emphasis, strong, code spans, links, backslash escapes
## and hard breaks), except where the module's own comments state where it
## follows the terminal's parser instead.

import std/unittest
import assertion_tally

import view_vocabulary/markdown_blocks

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 46
  ## Written from a run; the whole-run check at the end of the file compares.

proc ol(src: string): seq[string] =
  outline(parseMdBlocks(src))

suite "markdown_blocks: inline":

  test "a trailing backslash is a literal backslash":
    ck ol("a\\") == @["p a\\"]
    ck ol("\\*not emphasis\\*") == @["p *not emphasis*"]

  test "a code span closes on a run of exactly its opening length":
    ck ol("`a``b`") == @["p [c:a``b]"]
    ck ol("``a`b``") == @["p [c:a`b]"]

  test "a code span's padding spaces are stripped":
    ck ol("x ` a ` y") == @["p x [c:a] y"]

  test "an unclosed backtick is a literal backtick":
    ck ol("a `b") == @["p a `b"]

  test "underscores make emphasis and strong as asterisks do":
    ck ol("_a_ and __b__") == @["p [i:a] and [b:b]"]

  test "the closer consumes its whole run, as the terminal's parser does":
    ck ol("*a**") == @["p [i:a]"]

  test "a link's title is not part of its URL":
    ck ol("[x](http://e.com \"T\")") == @["p [a:http://e.com:x]"]

  test "a link with no closing parenthesis is literal text":
    ck ol("[x](http://e.com") == @["p [x](http://e.com"]

  test "a link's text may hold balanced brackets":
    ck ol("[a [b] c](u)") == @["p [a:u:a [b] c]"]

  test "a line ending is one space, however the line ended":
    ck ol("a \nb") == @["p a b"]
    ck ol("a\nb") == @["p a b"]

  test "two trailing spaces make a hard break":
    ck ol("a  \nb") == @["p a\nb"]

suite "markdown_blocks: leaf blocks":

  test "a tab indents to the next multiple of four columns":
    ck ol("\tx = 1") == @["code |x = 1"]
    ck ol("\t  x") == @["code |  x"]

  test "a thematic break needs three markers, of one kind, spaces allowed":
    ck ol("--") == @["p --"]
    ck ol("* * *") == @["hr"]
    ck ol("-*-") == @["p -*-"]
    ck ol("___") == @["hr"]

  test "four columns of indentation make code, not a break or a heading":
    ck ol("    ***") == @["code |***"]
    ck ol("    # x") == @["code |# x"]

  test "an ATX heading has one to six hashes":
    ck ol("###### x") == @["h6 x"]
    ck ol("####### x") == @["p ####### x"]

  test "a closing hash run is stripped only after a space":
    ck ol("# a #") == @["h1 a"]
    ck ol("# a#") == @["h1 a#"]

  test "a setext underline may carry trailing spaces":
    ck ol("Title\n===   ") == @["h1 Title"]
    ck ol("Title\n---  ") == @["h2 Title"]

  test "a fence is three or more backticks or tildes":
    ck ol("~~~\nx\n~~~") == @["code |x"]
    # Two backticks open no fence: the lines are a paragraph.
    let two = ol("``\nx\n``")
    ck two.len == 1
    ck two[0][0 .. 1] == "p "

  test "a fence closes on a run of its own character at least as long":
    ck ol("```\nx\n`````") == @["code |x"]
    ck ol("```\nx\n~~~\n```") == @["code |x\n~~~"]
    ck ol("````\nx\n```\n````") == @["code |x\n```"]

  test "a fenced block's lines lose the fence's own indentation":
    ck ol("  ```\n  x\n    y\n  ```") == @["code |x\n  y"]

  test "an unclosed fence runs to the end, and the final newline is no line":
    ck ol("```\nx\n") == @["code |x"]

  test "indented code drops its trailing blank lines":
    ck ol("    a\n\n\nb") == @["code |a", "p b"]

suite "markdown_blocks: containers and interruption":

  test "a bullet is -, * or +, followed by a space":
    ck ol("+ a") == @["ul{", "li{", "p a", "}", "}"]
    ck ol("-a") == @["p -a"]

  test "an ordered marker is up to nine digits, then . or ), then a space":
    ck ol("1) x") == @["ol1{", "li{", "p x", "}", "}"]
    ck ol("123456789. x") == @["ol123456789{", "li{", "p x", "}", "}"]
    ck ol("1234567890. x") == @["p 1234567890. x"]
    ck ol("1.x") == @["p 1.x"]

  test "a quote, a heading and a fence each interrupt a paragraph":
    ck ol("a\n> q") == @["p a", "quote{", "p q", "}"]
    ck ol("a\n# h") == @["p a", "h1 h"]
    ck ol("a\n```\nx\n```") == @["p a", "code |x"]

whenEveryTestRan "every assertion above ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
