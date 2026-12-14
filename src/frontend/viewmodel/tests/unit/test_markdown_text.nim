## test_markdown_text.nim — `view_vocabulary/markdown_text.markdownText`
## produces exactly the escaped form `monacoMarkdownSanitizer.test.mjs` proves
## inert in Monaco's renderer: the cases are one file both suites read
## (`src/frontend/tests/markdown_text_cases.json`).

import std/[json, unittest]
import ../../../view_vocabulary/markdown_text

const CasesJson = staticRead("../../../tests/markdown_text_cases.json")

var countedAssertions = 0
template ck(cond: untyped) =
  inc countedAssertions
  check cond

suite "markdownText: a hover's text renders as its characters":
  test "every case in the shared file":
    let cases = parseJson(CasesJson)
    ck cases.len == 10
    for c in cases:
      checkpoint(c["text"].getStr)
      ck markdownText(c["text"].getStr) == c["markdown"].getStr

  test "an ordinary condition keeps every character":
    ck markdownText("a < b && c.d == \"x|y\"") ==
      "a&nbsp;\\<&nbsp;b&nbsp;\\&\\&&nbsp;c\\.d&nbsp;==&nbsp;\"x\\|y\""

  test "plain words and digits pass through":
    ck markdownText("line 12 column 5") == "line&nbsp;12&nbsp;column&nbsp;5"
    ck markdownText("") == ""

  test "every assertion ran":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == 14
