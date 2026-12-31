## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule.
##
## app/syntax/token_class.nim — the syntax classes the terminal's highlighter
## sorts text into (CTUI-5), on their own. No imports: the theme
## (`app/theme/editor_theme.nim`, PLAT-47) maps each class to the desktop's
## Monaco token scope and needs the enum without the tree-sitter runtime the
## highlighter links. `highlighter.nim` re-exports it.

type
  TokenClass* = enum
    ## The palette a terminal source pane can actually distinguish.
    ##
    ## Deliberately small. §3.3.2 names "keywords, types, strings, comments,
    ## identifiers"; operators and punctuation are added because every grammar
    ## emits them as anonymous leaves and leaving them `tcPlain` makes a line
    ## of code read as one undifferentiated run.
    tcPlain
    tcKeyword
    tcType
    tcString
    tcNumber
    tcComment
    tcIdentifier
    tcOperator
    tcPunctuation
    tcStringEscape
      ## A string's quotes and prefix (`f"`) as the desktop's Monaco Python
      ## tokenizer scopes them: `string.escape`, which the desktop's theme
      ## colours apart from the string body. Produced by the Python lexer.
    tcBracket
      ## `[` / `]`, Monaco's `delimiter.bracket`, which the desktop's dark
      ## theme colours apart from other delimiters. Produced by the Python
      ## lexer.
    tcTag
      ## A decorator (`@name`), Monaco's `tag`. Produced by the Python lexer.
    # PLAT-47 B4: the scopes the desktop's other Monaco tokenizers colour on
    # their own (see `editor_theme.MonacoScopeClass`).
    tcTypeIdentifier
      ## A type name (`type.identifier`: JavaScript, TypeScript, shell).
    tcKeywordType
      ## A primitive type keyword (`keyword.type`: Rust's `f64`, `u32`).
    tcCommentDoc
      ## A documentation comment (`comment.doc`: `/** */` in C++, Go,
      ## JavaScript, TypeScript, Java).
    tcRegexp
      ## A regular-expression literal (`regexp`: JavaScript, TypeScript,
      ## Ruby).
    tcVariable
      ## A variable (`variable`: shell's `$name`).
    tcNamespace
      ## A namespace (`namespace`: Ruby's `::` paths, YAML's anchors).
    tcAttributeName
      ## An attribute name (`attribute.name`: shell's options).
    tcMetatag
      ## A meta tag (`metatag`: shell's `#!`, CSS class selectors, shader `#version`).
    tcFunction
      ## A function call or builtin (`support.function`: CSS `rgba()` / `blur()`,
      ## shader `texture()` / `mix()` / `main()`).
    tcKeywordOperator
      ## C++'s keyword `operator` (`keyword.operator`: the C++ tokenizer's
      ## `keyword.$0`). The desktop paints it its own rule's colour, the
      ## operator's in the dark theme and the keyword's in the light one, so
      ## neither class paints it. Last, so every other class keeps its `mtkN`.
