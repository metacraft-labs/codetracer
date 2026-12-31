## Test support for `viewmodel/syntax/rich_html_bridge`'s suite, over
## `common/rich_html/code_highlight`.

import ../../common/rich_html/code_highlight

proc uninstallUnifiedSyntaxHighlighter*() =
  ## Reset `src/common/rich_html`'s global code block highlighter to its built-in
  ## fallback (useful in tests).
  setRichCodeBlockHighlighter(nil)
