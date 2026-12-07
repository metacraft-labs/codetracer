## view_vocabulary/markdown_text.nim — a string as PLAIN TEXT inside a Monaco
## markdown hover.
##
## Monaco renders every `hoverMessage` and `glyphMarginHoverMessage` as
## markdown. With Monaco's HTML option off (CodeTracer never turns it on, nor
## the trusted flag) raw HTML in it is inert, but markdown is not: a breakpoint's
## condition or a plugin's marker text — strings a user or a plugin writes —
## would render `**x**` bold, `[x](https://…)` as a link, `![](https://…)` as
## an image fetched from the network, and a bare `https://…` or `www.…` as an
## autolink.
##
## `markdownText` makes the string render as exactly its characters: each
## ASCII punctuation character markdown can give a meaning to is
## backslash-escaped, and runs of spaces and tabs keep their width. That is
## Monaco's own `appendText` (`escapeMarkdownSyntaxTokens`,
## monaco-editor/esm/vs/base/common/htmlContent.js) plus `: . @ < & |`, which it
## leaves alone and which make autolinks, character references and tables.
## A newline becomes a paragraph break, as in `appendText`.
##
## `src/frontend/tests/monacoMarkdownSanitizer.test.mjs` renders the cases in
## `src/frontend/tests/markdown_text_cases.json` through Monaco's real renderer
## and asserts they draw no element and say exactly their text;
## `viewmodel/tests/unit/test_markdown_text.nim` asserts this proc produces
## those cases. Every hover CodeTracer builds passes its text through here
## (the same suite's source scan).

const MarkdownTextEscapes* = "\\`*_{}[]()#+-!~:.@<>&|"
  ## The characters escaped with a backslash.

func markdownText*(text: string): string =
  ## `text`, escaped so a Monaco markdown hover shows it verbatim.
  result = newStringOfCap(text.len + text.len div 4)
  for c in text:
    if c in MarkdownTextEscapes:
      result.add '\\'
      result.add c
    elif c == ' ' or c == '\t':
      result.add "&nbsp;"
    elif c == '\n':
      result.add "\n\n"
    else:
      result.add c
