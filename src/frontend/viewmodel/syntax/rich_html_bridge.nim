## rich_html_bridge.nim — Thin DRY bridge connecting `src/common/rich_html`
## (`setRichCodeBlockHighlighter`) to the unified `SyntaxHighlightVM` core.
##
## Keeps `src/common/rich_html/` 100% pure (zero `viewmodel` imports, so
## `editor-import-closure.sh` and `sdk-facade-boundary.sh` remain clean) while
## letting Blessed HTML rendering (`docToBlessedHtml`) and TUI rich-document
## editing (`highlightDocLines`) delegate fenced/source code blocks to the exact
## same Monarch + incremental Tree-sitter `.scm` engine used by the editor.
##
## Pure Nim (zero C FFI in this module; compiles on C, JS, and WASM). Native
## targets attach Tree-sitter lazily via `tier1` or `tier1Factory`.

import std/strutils
import ../../../common/rich_html/code_highlight
import ../../tui/app/syntax/lexical
import ./token_model
import ./syntax_backend
import ./injection_scanner
import ./syntax_highlight_vm

export syntax_backend.SyntaxTier1Backend

type
  Tier1BackendFactory* = proc(): SyntaxTier1Backend

const
  TreeSitterCandidateLangs = [
    "nim", "aiken", "cairo", "cadence", "circom", "leo",
    "masm", "move", "sway", "tolk", "toml",
    "markdown", "org", "asciidoc", "rst", "html"
  ]

func tokenClassToCodeTokenKind*(cls: TokenClass;
                                hasSemantic = false;
                                semanticType = sttVariable): CodeTokenKind =
  ## Map a `SyntaxHighlightVM` `ResolvedSpan` (`TokenClass` + optional semantic
  ## hint from Tree-sitter `.scm` or LSP) into `rich_html`'s `CodeTokenKind`.
  if hasSemantic:
    case semanticType
    of sttFunction, sttMethod:
      return ctkFunc
    of sttMacro, sttDecorator, sttLabel:
      return ctkMeta
    of sttType, sttClass, sttEnum, sttInterface, sttStruct,
       sttTypeParameter, sttNamespace:
      return ctkType
    of sttKeyword, sttModifier:
      return ctkKeyword
    of sttComment:
      return ctkComment
    of sttString, sttRegexp:
      return ctkString
    of sttNumber:
      return ctkNumber
    of sttOperator:
      return ctkOperator
    else:
      discard
  case cls
  of tcPlain: ctkPlain
  of tcKeyword, tcKeywordOperator: ctkKeyword
  of tcType, tcTypeIdentifier, tcKeywordType, tcNamespace: ctkType
  of tcString, tcStringEscape, tcRegexp: ctkString
  of tcNumber: ctkNumber
  of tcComment, tcCommentDoc: ctkComment
  of tcOperator: ctkOperator
  of tcPunctuation, tcBracket: ctkPunct
  of tcTag, tcAttributeName, tcMetatag: ctkMeta
  of tcFunction: ctkFunc
  of tcIdentifier, tcVariable: ctkPlain

proc appendCodeSpan(spans: var seq[CodeSpan]; kind: CodeTokenKind; text: string) =
  if text.len == 0:
    return
  if spans.len > 0 and spans[^1].kind == kind:
    spans[^1].text.add text
  else:
    spans.add CodeSpan(kind: kind, text: text)

proc resolvedSpansToCodeSpans*(line: string;
                               spans: openArray[ResolvedSpan]): seq[CodeSpan] =
  ## Project a line's `ResolvedSpan`s into contiguous `CodeSpan`s whose `.text`
  ## concatenates verbatim to `line`.
  result = @[]
  if line.len == 0:
    return
  var at = 0
  for sp in spans:
    let s = clamp(sp.startByte, 0, line.len)
    let e = clamp(sp.endByte, s, line.len)
    if e <= s or e <= at:
      continue
    let effStart = max(s, at)
    if effStart > at:
      result.appendCodeSpan(ctkPlain, line[at ..< effStart])
    let kind = tokenClassToCodeTokenKind(sp.class, sp.hasSemantic, sp.semanticType)
    result.appendCodeSpan(kind, line[effStart ..< e])
    at = e
  if at < line.len:
    result.appendCodeSpan(ctkPlain, line[at .. ^1])

proc makeUnifiedCodeBlockHighlighter*(tier1: SyntaxTier1Backend = nil;
                                      tier1Factory: Tier1BackendFactory = nil):
    CodeBlockHighlighter =
  ## Create a `CodeBlockHighlighter` backed by `SyntaxHighlightVM`.
  ## If `tier1Factory` is provided instead of an eager `tier1`, the native
  ## Tree-sitter backend is constructed lazily on the first code block that can
  ## benefit from it — preserving `<30 ms` cold startup on Frame 0!
  var resolvedTier1 = tier1
  var factoryInvoked = not tier1.isNil

  result = proc(rawLang, code: string): seq[seq[CodeSpan]] =
    let norm = normalizeLanguageId(rawLang)
    if norm.len == 0:
      return @[]

    if not factoryInvoked and not tier1Factory.isNil and
       norm in TreeSitterCandidateLangs:
      factoryInvoked = true
      resolvedTier1 = tier1Factory()

    let hasTs = not resolvedTier1.isNil and
                not resolvedTier1.supportsLanguage.isNil and
                resolvedTier1.supportsLanguage(norm)
    # Note: `lxNim` uses Tree-sitter when attached; `monarch_languages.json`
    # does not ship a Nim Monarch table, so fall back to `code_highlight`'s
    # stateful Nim scanner when `tier1` is absent.
    let lexId = lexerIdForLanguage(norm)
    let hasMonarch = lexId != lxNone and lexId != lxNim
    let hasStructural = norm in ["markdown", "org", "asciidoc", "rst", "html", "css"]

    if not (hasTs or hasMonarch or hasStructural):
      return @[]

    let lines = code.splitLines()
    if lines.len == 0:
      return @[]

    let vm = newSyntaxHighlightVM("snippet." & norm, code,
                                  tier1 = resolvedTier1,
                                  languageId = norm)
    let resolved = vm.viewportHighlights(1, lines.len)
    if resolved.len != lines.len:
      return @[]

    result = newSeq[seq[CodeSpan]](lines.len)
    for i in 0 ..< lines.len:
      result[i] = resolvedSpansToCodeSpans(lines[i], resolved[i])

proc installUnifiedSyntaxHighlighter*(tier1: SyntaxTier1Backend = nil;
                                      tier1Factory: Tier1BackendFactory = nil) =
  ## Wire `src/common/rich_html`'s global `CodeBlockHighlighter` hook directly
  ## to `SyntaxHighlightVM` (Monarch + real Tree-sitter `.scm` when `tier1` or
  ## `tier1Factory` is supplied).
  setRichCodeBlockHighlighter(
    makeUnifiedCodeBlockHighlighter(tier1 = tier1, tier1Factory = tier1Factory))

proc uninstallUnifiedSyntaxHighlighter*() =
  ## Reset `src/common/rich_html`'s global code block highlighter to its built-in
  ## fallback (useful in tests).
  setRichCodeBlockHighlighter(nil)
