## test_plat47_monaco_lexers.nim — PLAT-47 B4. **Every terminal lexer
## tokenises as the desktop's Monaco does, character by character.**
##
## The desktop's side is `src/tests/visual/answers/plat47-monaco-lexers.electron.json`:
## the real Electron app's `monaco.editor.tokenize` over one sample file per
## language (`fixtures/monaco_lexers/`), captured by
## `plat47-monaco-lexers-capture.spec.ts` (`just plat47-capture-electron`).
## The terminal's side is its highlighter over the same files.
##
##   1. The TOKEN TYPES are equal at every character: the terminal runs the
##      desktop's own Monarch definitions (`monarch.nim`) and Monaco's JSON
##      scanner (`json_tokens.nim`), so a type that differs anywhere is a bug
##      in the interpreter, not a matter of taste.
##   2. The COLOURS are equal at every character, in both of the desktop's
##      themes: the terminal's span class through `tokenClassToken` and the
##      generated tokens, against the capture's type resolved against the
##      theme file the way Monaco resolves it.
##   3. COVERAGE: every token type the exported definitions can produce
##      (every literal token in every action, every `$0` of a word-list arm
##      expanded over its words, every bracket token, the JSON scanner's
##      types) resolves to a theme rule that
##      `token_class.MonacoScopeClass` maps, and the class it maps to is
##      painted that rule's colour in both themes. So a rule the samples do
##      not happen to exercise is still checked.
##   4. The path → tokenizer choice: every sample's extension selects the
##      tokenizer of the Monaco language it was captured in (C is Monaco's
##      `c` language, registered with the C++ definition; TOML has none, so
##      the desktop draws it plain and the terminal parses it with its
##      tree-sitter grammar instead — the one sample whose colours are not
##      compared, see `test_config_formats_highlighting.nim`).
##   5. The DESKTOP'S EDITOR opens every sample in that same Monaco language
##      (`diff_document.editorLanguageForPath`, what `ui/editor.nim` passes to
##      `createMonacoEditor`), so a file the terminal colours is never one the
##      desktop draws plain — and every extension the terminal lexes resolves,
##      on the desktop, to the language the terminal lexes it as.
##
## No mocks: the real definitions, the real theme files, a real capture.

import std/[json, os, sequtils, strutils, tables, unicode, unittest]

import isonim_tui
import ../app/syntax/highlighter
import ../../viewmodel/syntax/monarch
import ../app/theme/editor_theme
import ../../viewmodel/syntax/lexical
import ../../viewmodel/viewmodels/diff_document

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  DarkTheme = staticRead("../../../public/third_party/monaco-themes/themes/" &
                         "customThemes/json/codetracerDark.json")
  LightTheme = staticRead("../../../public/third_party/monaco-themes/themes/" &
                          "customThemes/json/codetracerWhite.json")
  Capture = "src/tests/visual/answers/plat47-monaco-lexers.electron.json"
  EditorLanguagesCapture =
    "src/tests/visual/answers/plat47-editor-languages.electron.json"
  Samples = "src/frontend/tui/tests/fixtures/monaco_lexers"
  MonarchDefinitions = staticRead("../../viewmodel/syntax/monarch_languages.json")
  JsonTokenTypes = ["delimiter.bracket.json", "delimiter.array.json",
                    "delimiter.colon.json", "delimiter.comma.json",
                    "keyword.json", "string.value.json", "number.json",
                    "string.key.json", "comment.block.json",
                    "comment.line.json", ""]
    ## `jsonMode.js`'s `TOKEN_*` constants, and the untyped whitespace.

proc repoRoot(): string =
  result = getEnv("CODETRACER_REPO_ROOT")
  if result.len == 0:
    result = currentSourcePath().parentDir.parentDir.parentDir.parentDir.parentDir

proc rulesOf(doc: JsonNode): Table[string, string] =
  for r in doc["rules"]:
    if r.hasKey("foreground"):
      result[r{"token"}.getStr] = "#" & r["foreground"].getStr.toLowerAscii
          .strip(chars = {'#'})

proc monacoResolve(rules: Table[string, string]; scope: string): string =
  ## Monaco's reading: the scope's rule, else its longest dotted prefix's,
  ## else the default rule.
  var parts = if scope.len > 0: scope.split('.') else: @[]
  while parts.len > 0:
    let k = parts.join(".")
    if k in rules: return rules[k]
    parts.setLen(parts.len - 1)
  rules[""]

proc typeAt(tokens: JsonNode; utf16: int): string =
  ## The capture's token type covering one UTF-16 offset of a line.
  var t = ""
  for tok in tokens:
    if tok[0].getInt <= utf16:
      t = tok[1].getStr
  t

proc termTypeAt(tokens: seq[MonarchToken]; byteOffset: int): string =
  var t = ""
  for tok in tokens:
    if tok.start <= byteOffset:
      t = tok.tokenType
  t

proc guardWords(guard: string; lang: JsonNode): seq[string] =
  ## The words a `cases` guard matches whole, which are then the arm's `$0`:
  ## a word list it names (`@keywords`), or an alternation of plain words
  ## (`if|unless`). Empty for any other guard (`@default`, a state test, a
  ## pattern), whose `$0` the definitions alone do not enumerate.
  if guard.startsWith("@"):
    let list = lang{"words"}{guard[1 .. ^1]}
    if not list.isNil and list.kind == JArray:
      for w in list: result.add w.getStr
  elif guard.len > 0 and allCharsInSet(guard, IdentChars + {'|'}):
    result = guard.split('|')

proc addToken(into: var seq[string]; t: string; words: seq[string]) =
  ## `t`, and when it substitutes `$0` and the guard names its words, `t` once
  ## per word: `keyword.$0` under `@keywords` is `keyword.operator` for C++'s
  ## `operator`, a type of its own that a walk of the literal text misses.
  if "$0" in t and words.len > 0:
    for w in words: into.add t.replace("$0", w)
  else:
    into.add t

proc producibleTokens(action, lang: JsonNode; into: var seq[string];
                      words: seq[string] = @[]) =
  case action.kind
  of JString:
    into.addToken(action.getStr, words)
  of JObject:
    if action.hasKey("group"):
      for g in action["group"]: producibleTokens(g, lang, into, words)
    elif action.hasKey("cases"):
      for pair in action["cases"]:
        producibleTokens(pair[1], lang, into,
                         guardWords(pair[0].getStr, lang))
    else:
      into.addToken(action{"token"}.getStr(""), words)
  else:
    discard

proc producibleTypes(): seq[string] =
  ## Every token type the exported definitions can produce (§3 of the
  ## header), each once.
  let defs = parseJson(MonarchDefinitions)
  for id, lang in defs["languages"].pairs:
    let postfix = lang["tokenPostfix"].getStr
    var raw: seq[string] = @[lang["defaultToken"].getStr]
    for state, rules in lang["states"].pairs:
      for r in rules:
        producibleTokens(r["action"], lang, raw)
    for t in raw:
      # `@brackets` resolves through the bracket table (below), `@rematch`
      # emits nothing; a `$0` under a word-list guard is expanded above, and
      # what is left substitutes a capture or a state, so it keeps its
      # literal prefix, which is what its rule resolves by.
      if t.startsWith("@") or t.len == 0:
        continue
      let literal = if '$' in t: t[0 ..< t.find('$')].strip(chars = {'.'})
                    else: t
      result.add literal & postfix
    for b in lang["brackets"]:
      result.add b["token"].getStr
  for t in JsonTokenTypes:
    result.add t
  result = deduplicate(result)

# The class of a token type is decided in the ViewModel layer, on
# `MonacoScopeClass`'s own scopes (`viewmodel/syntax/token_class`); its colour
# is the theme's. The two agree only while the table holds in BOTH directions,
# and each direction is a function of the table so a planted table can show
# that it refuses.

func rowsWithoutRule(rows: openArray[(string, TokenClass)]): seq[string] =
  ## Direction 1: every row's scope is one of the theme's rules. A row for a
  ## scope the theme does not colour would decide a class for types the
  ## desktop paints by a shorter rule.
  for (scope, _) in rows:
    var found = scope.len == 0
    for r in EditorThemeRules:
      if r.scope == scope: found = true
    if not found: result.add scope

func reachedRulesWithoutRow(types: openArray[string];
                            rows: openArray[(string, TokenClass)]): seq[string] =
  ## Direction 2: every theme rule a token type reaches has a row. A type
  ## whose rule has none is classed by a shorter prefix's row, not painted
  ## its rule's colour.
  for t in types:
    let rule = themeRuleOf(t)
    var mapped = false
    for (scope, _) in rows:
      if scope == rule: mapped = true
    if not mapped: result.add t & " -> " & rule

func rulesNamedOtherThanOnce(rows: openArray[(string, TokenClass)];
                             plain: openArray[string]): seq[string] =
  ## Every theme rule is a row or a plain scope, exactly once, and the plain
  ## list names nothing else. A rule in neither would be classed by a shorter
  ## prefix's row: the desktop's Nim definitions reach eleven of the plain
  ## ones, and `namespace.std.nim` would turn `tcNamespace`.
  for r in EditorThemeRules:
    var n = 0
    for (scope, _) in rows:
      if scope == r.scope: inc n
    for scope in plain:
      if scope == r.scope: inc n
    if n != 1: result.add r.scope & " x" & $n
  for scope in plain:
    var found = false
    for r in EditorThemeRules:
      if r.scope == scope: found = true
    if not found: result.add scope & " (no rule)"

suite "PLAT-47 B4: every terminal lexer tokenises as the desktop's Monaco does":

  let docs = [dmDark: parseJson(DarkTheme), dmLight: parseJson(LightTheme)]
  let root = repoRoot()
  let capturePath = root / Capture
  if not fileExists(capturePath):
    checkpoint(Capture & " is absent: run `just plat47-capture-electron`")
  let capture = if fileExists(capturePath): parseJson(readFile(capturePath))
                else: newJObject()

  test "the capture covers one sample per language, each tokenised in its Monaco language":
    ck fileExists(capturePath)
    var names: seq[string] = @[]
    for kind, path in walkDir(root / Samples):
      names.add path.extractFilename
    ck names.len == 14
    for name in names:
      ck capture{"samples"}.hasKey(name)
      let lexer = lexerForPath(name)
      let language = capture{"samples"}{name}{"language"}.getStr
      if language == "plaintext":
        # TOML: Monaco has no tokenizer, the desktop draws it plain; the
        # terminal parses it with tree-sitter-toml rather than lexing it.
        ck lexer == lxNone
        ck grammarForPath(name) == giToml
        ck modeForPath(name) == hmTreeSitter
      else:
        ck monacoLanguageOf(lexer) ==
           (if language == "c": "cpp" else: language)
        # Every language the capture tokenised is registered in the
        # desktop's Monaco.
        var registered = false
        for id in capture{"registered"}:
          if id.getStr == language: registered = true
        ck registered

  test "every character has the desktop's token type":
    var compared = 0
    var mismatches: seq[string] = @[]
    for name, sample in capture{"samples"}.pairs:
      let lexer = lexerForPath(name)
      let lines = readFile(root / Samples / name).split('\n')
      ck sample["lines"].len == lines.len
      var context = initialContext(lexer)
      for i, line in lines:
        let toks = monacoLineTokens(lexer, line, context)
        var utf16 = 0
        var byteAt = 0
        for r in line.runes:
          let desk = typeAt(sample["lines"][i], utf16)
          let term = if lexer == lxNone: "" else: termTypeAt(toks, byteAt)
          inc compared
          if desk != term and mismatches.len < 20:
            mismatches.add name & ":" & $(i + 1) & ":" & $utf16 & " '" & $r &
                           "' desktop " & desk & ", terminal " & term
          utf16 += (if int(r) > 0xFFFF: 2 else: 1)
          byteAt += size(r)
    if mismatches.len > 0:
      checkpoint("token types that differ:\n  " & mismatches.join("\n  "))
    ck mismatches.len == 0
    checkpoint("characters compared: " & $compared)
    ck compared > 7000

  test "every character has the desktop's colour, in both themes":
    var compared = 0
    var mismatches: seq[string] = @[]
    for mode in [dmDark, dmLight]:
      let rules = rulesOf(docs[mode])
      for name, sample in capture{"samples"}.pairs:
        if sample{"language"}.getStr == "plaintext":
          # TOML: drawn plain by the desktop, which has no tokenizer for it,
          # and parsed by the terminal (tree-sitter-toml). Its classes are
          # asserted by `test_config_formats_highlighting.nim`.
          continue
        let lines = readFile(root / Samples / name).split('\n')
        let h = highlightWindow(name, 1, lines)
        for i, line in lines:
          let spans = h.spansForLine(i + 1)
          var utf16 = 0
          var cell = 0
          for r in line.runes:
            let desk = monacoResolve(rules, typeAt(sample["lines"][i], utf16))
            var cls = tcPlain
            for sp in spans:
              if cell >= sp.startCell and cell < sp.endCell:
                cls = sp.class
            let term = DesignTokenHex[tokenClassToken(cls)][mode]
            inc compared
            if desk != term and mismatches.len < 20:
              mismatches.add $mode & " " & name & ":" & $(i + 1) & ":" &
                             $cell & " '" & $r & "' desktop " & desk &
                             ", terminal " & $cls & " " & term
            utf16 += (if int(r) > 0xFFFF: 2 else: 1)
            # The cells as the pane draws them: a tab to the next tab stop
            # (4, the editing core's columns), a wide glyph two.
            if r == Rune('\t'): cell = (cell div 4 + 1) * 4
            else: cell += max(1, displayWidth($r))
    if mismatches.len > 0:
      checkpoint("characters coloured otherwise than the desktop's:\n  " &
                 mismatches.join("\n  "))
    ck mismatches.len == 0
    ck compared > 14000

  test "every token type the definitions can produce is painted its rule's colour":
    let types = producibleTypes()
    let unmapped = reachedRulesWithoutRow(types, MonacoScopeClass)
    var wrong: seq[string] = @[]
    for t in types:
      if reachedRulesWithoutRow([t], MonacoScopeClass).len > 0:
        continue
      let cls = classForMonacoToken(t)
      for mode in [dmDark, dmLight]:
        let want = monacoResolve(rulesOf(docs[mode]), t)
        let got = DesignTokenHex[tokenClassToken(cls)][mode]
        if want != got:
          wrong.add $mode & " " & t & ": rule " & want & ", class " & $cls &
                    " " & got
    checkpoint("token types checked: " & $types.len)
    if unmapped.len > 0:
      checkpoint("unmapped: " & unmapped.join(", "))
    if wrong.len > 0:
      checkpoint("painted otherwise: " & wrong.join(", "))
    ck types.len > 300
    # The `$0` expansion really ran: C++'s `operator` keyword, the one type
    # it adds whose rule no literal reaches (2026-12-31: it was painted plain).
    ck "keyword.operator.cpp" in types
    ck "keyword.while.cpp" in types
    ck unmapped.len == 0
    ck wrong.len == 0

  test "the class table holds in both directions, and each refuses a planted fault":
    let types = producibleTypes()
    ck rowsWithoutRule(MonacoScopeClass).len == 0
    ck reachedRulesWithoutRow(types, MonacoScopeClass).len == 0
    # PLANTED, direction 1: a row for a scope no theme rule colours.
    var extra = MonacoScopeClass
    extra.add ("keyword.planted", tcKeyword)
    ck rowsWithoutRule(extra) == @["keyword.planted"]
    # PLANTED, direction 2: the row for a rule only the `$0` expansion
    # reaches, taken away. The C++ `operator` keyword is classed by
    # `keyword` then, the bug this table was repaired for on 2026-12-31.
    var missing: seq[(string, TokenClass)] = @[]
    for row in MonacoScopeClass:
      if row[0] != "keyword.operator": missing.add row
    ck rowsWithoutRule(missing).len == 0
    ck reachedRulesWithoutRow(types, missing) ==
       @["keyword.operator.cpp -> keyword.operator"]
    ck classForMonacoToken("keyword.operator.cpp") == tcKeywordOperator

  test "every theme rule is a row or a plain scope, once, and a planted fault is refused":
    ck rulesNamedOtherThanOnce(MonacoScopeClass, PlainMonacoScopes).len == 0
    # PLANTED: a rule the desktop's Nim definitions reach, dropped from the
    # plain list; and a plain scope no rule colours.
    var dropped: seq[string] = @[]
    for scope in PlainMonacoScopes:
      if scope != "namespace.std": dropped.add scope
    ck rulesNamedOtherThanOnce(MonacoScopeClass, dropped) == @["namespace.std x0"]
    ck rulesNamedOtherThanOnce(MonacoScopeClass,
                               @PlainMonacoScopes & @["keyword.planted"]) ==
       @["keyword.planted (no rule)"]
    # The class as the theme lookup gave it: the rule's row, plain for a
    # plain rule, the identifier for a type with no rule.
    ck classForMonacoToken("namespace.std.nim") == tcPlain
    ck classForMonacoToken("variable.name.nim") == tcPlain
    ck classForMonacoToken("delimiter.backtick.nim") == tcPlain
    ck classForMonacoToken("namespace.nim") == tcNamespace
    ck classForMonacoToken("identifier.nim") == tcIdentifier

  test "the desktop's editor opens every sample in the language the terminal lexes it as":
    # `ui/editor.nim` hands Monaco `editorLanguageForPath(path, toCLang(lang))`;
    # the fallback is spelled here as a value Monaco registers no tokenizer
    # for, so a sample that falls through is drawn plain.
    const Fallback = "unknown"
    for name, sample in capture{"samples"}.pairs:
      let language = sample{"language"}.getStr
      let opened = editorLanguageForPath("/src/" & name, Fallback)
      if language == "plaintext":
        ck opened == Fallback
      else:
        ck opened == language
    # And the other direction: every extension the terminal lexes with one of
    # the desktop's tokenizers opens in the desktop's editor in that
    # tokenizer's language (C and its header are Monaco's `c`, registered
    # with the C++ definition).
    for (ext, lexer) in LexerExtensions:
      let opened = editorLanguageForPath("/src/file" & ext, Fallback)
      checkpoint(ext & " -> " & opened)
      ck (if opened == "c": "cpp" else: opened) == monacoLanguageOf(lexer)
    # THE DESKTOP ITSELF: every sample opened from its Files pane in the real
    # Electron editor (`plat47-editor-languages-capture.spec.ts`) got a model
    # in exactly that language, and Monaco tokenised it (TOML: none, drawn
    # plain as in the terminal).
    let opened = root / EditorLanguagesCapture
    ck fileExists(opened)
    if fileExists(opened):
      let got = parseJson(readFile(opened))["samples"]
      ck got.len == capture{"samples"}.len
      for name, sample in capture{"samples"}.pairs:
        let language = sample{"language"}.getStr
        let desktop = got{name}{"language"}.getStr
        checkpoint(name & ": desktop editor " & desktop & ", tokens " &
                   $got{name}{"tokenTypes"}.getInt)
        if language == "plaintext":
          ck got{name}{"tokenTypes"}.getInt == 0
        else:
          ck desktop == language
          ck got{name}{"tokenTypes"}.getInt > 1

  test "the exported definitions are the desktop's monaco-editor":
    # The capture's Monaco and the exported JSON are one version: the desktop
    # links `node_modules/monaco-editor/min`, and the JSON was exported from
    # the same package (`ci/test/monarch-languages-fresh.sh` regenerates it).
    let pkg = root / "node_modules" / "monaco-editor" / "package.json"
    if fileExists(pkg):
      ck parseJson(readFile(pkg))["version"].getStr == monacoVersion()
    else:
      checkpoint("node_modules/monaco-editor is not installed here")
      ck monacoVersion().len > 0
    for id in ["python", "rust", "cpp", "go", "javascript", "typescript",
               "java", "ruby", "shell", "yaml", "markdown", "ini"]:
      ck not monarchLanguage(id).isNil

echo "CHECKS: ", CHECKS
