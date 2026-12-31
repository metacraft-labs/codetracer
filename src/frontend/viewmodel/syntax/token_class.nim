## viewmodel/syntax/token_class.nim — the syntax classes every front end's
## highlighter sorts text into (CTUI-5), and which class a Monaco token type
## is (PLAT-47 B4). No imports and no colour: a ViewModel names a class, and
## each front end's theme paints it (the terminal's and GPUI's through
## `tui/app/theme/editor_theme.nim`, which maps a class to the desktop's
## Monaco token scope). The terminal's `highlighter.nim` re-exports it.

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
    # their own (see `MonacoScopeClass` below).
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


# ---------------------------------------------------------------------------
# PLAT-47 B4: a Monaco token TYPE -> the class that paints it
# ---------------------------------------------------------------------------

const MonacoScopeClass*: seq[(string, TokenClass)] = @[
  ("", tcPlain),
  ("keyword", tcKeyword), ("keyword.type", tcKeywordType),
  ("keyword.operator", tcKeywordOperator),
  ("type", tcType), ("type.identifier", tcTypeIdentifier),
  ("string", tcString), ("string.escape", tcStringEscape),
  ("number", tcNumber), ("number.hex", tcNumber), ("number.octal", tcNumber),
  ("number.binary", tcNumber), ("number.float", tcNumber),
  ("comment", tcComment), ("comment.doc", tcCommentDoc),
  ("operator", tcOperator),
  ("delimiter", tcPunctuation), ("delimiter.bracket", tcBracket),
  ("tag", tcTag), ("regexp", tcRegexp), ("variable", tcVariable),
  ("namespace", tcNamespace), ("attribute.name", tcAttributeName),
  ("metatag", tcMetatag), ("support.function", tcFunction),
  ("entity.name.function", tcFunction), ("identifier.function", tcFunction)]
  ## The Monaco token scopes the desktop's theme colours on their own, and the
  ## class each is. Every scope here is one of the theme's rules, and every
  ## rule a token of the exported tokenizers can reach has a row:
  ## `tui/tests/test_plat47_monaco_lexers.nim` walks every token type the
  ## definitions can produce and asserts both, and that each class is painted
  ## its rule's colour in BOTH themes. Together with `PlainMonacoScopes` the
  ## table names every theme rule exactly once; the same test holds that.
  ## (The number variants share `tcNumber` because both themes paint them the
  ## number colour; that test is what keeps it true.)

const PlainMonacoScopes*: seq[string] = @[
  "attribute.value", "comment.tag", "constant", "delimiter.backtick",
  "entity.name.type", "modifier.export", "namespace.except",
  "namespace.library", "namespace.std", "namespace.system",
  "variable.language", "variable.member", "variable.member.function",
  "variable.name", "variable.parameter", "variable.readOnly"]
  ## The theme's rules that no class paints: a type whose longest rule is one
  ## of these is plain, as it was when the class was looked up through the
  ## theme. The exported tokenizers reach none of them; the desktop's own
  ## definitions (`view_vocabulary/monarch_desktop_languages.json`) reach
  ## eleven: `constant` (most Web3 languages), and for Nim
  ## `delimiter.backtick`, `entity.name.type`, `modifier.export` and the
  ## `namespace.*` / `variable.*` ones but `namespace.except`,
  ## `namespace.library` and `variable.readOnly`.
  ## Without this list those types would fall to the shorter rule's class
  ## (`namespace.std.nim` to `tcNamespace`), a colour change nobody asked for.

func classForMonacoToken*(tokenType: string): TokenClass =
  ## The class of a Monaco token type: the class of its longest theme rule,
  ## which is how Monaco's theme picks a colour (the rule for the type, else
  ## for its longest dotted prefix). A rule in `PlainMonacoScopes` is plain. A
  ## type no rule matches is an identifier when it is one (no theme colours a
  ## name on its own, so it is the default colour, but the terminal still
  ## tells a name from other text), else plain.
  var s = tokenType
  while s.len > 0:
    # By index: on the JS backend `for r in` a constant table copies each
    # row, and this runs for every token drawn.
    for i in 0 ..< MonacoScopeClass.len:
      if MonacoScopeClass[i][0] == s:
        return MonacoScopeClass[i][1]
    for i in 0 ..< PlainMonacoScopes.len:
      if PlainMonacoScopes[i] == s:
        return tcPlain
    var cut = -1
    for i in countdown(s.high, 0):
      if s[i] == '.':
        cut = i
        break
    s = if cut < 0: "" else: s[0 ..< cut]
  if tokenType.len >= 10 and tokenType[0 ..< 10] == "identifier":
    tcIdentifier
  else:
    tcPlain
