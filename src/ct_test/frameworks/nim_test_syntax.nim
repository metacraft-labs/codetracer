## Pure Nim `std/unittest` declaration syntax scanner (C and JS backends).
##
## Mirrors `noir_test_syntax.nim`: imports no `std/os` and no `std/osproc`, so
## `index/ns9_panes.nim` (Node/JS), `host/native_test_host.nim` (C), and the
## browser arm can all build a `TestCatalog` whose `TestItem.id` and `selector`
## match `ct_test/frameworks/nim_unittest.nim` (`ct test run`) bit-for-bit.

import std/[options, sequtils, strutils, tables]

import ../contracts
import ../nim_lexer

const
  NimUnittestProviderId* = "nim-unittest"
  NimUnittestFramework* = "std/unittest"
  NimUnittestVersion* = "m2"

type
  NimSourceFile* = object
    path*: string
    content*: string

  NimDeclKind = enum
    ndkSuite
    ndkTest

  NimDecl = object
    kind: NimDeclKind
    name: string
    line: int
    column: int
    endColumn: int
    indent: int
    selector: string
    parentSelector: string

proc nimSyntaxProviderInfo*(): TestProviderInfo =
  TestProviderInfo(
    id: NimUnittestProviderId,
    language: "nim",
    framework: NimUnittestFramework,
    displayName: "Nim std/unittest",
    version: NimUnittestVersion,
    capabilities: TestCapabilities(
      canDiscoverProject: true,
      canDiscoverFile: true,
      canLocateTests: true,
      canRunSingle: true,
      canRecordSingle: true))

proc normalizeImportName(raw: string): string =
  raw.strip(chars = {' ', '\t', '\r', '\n', '"', '\'', '`', ','})

proc isSupportedUnittestImport(raw: string): tuple[ok: bool, entrypoints: bool] =
  let name = normalizeImportName(raw)
  case name
  of "unittest", "std/unittest", "ct_test_unittest_parallel":
    (true, false)
  else:
    if name == "entrypoints" or name.startsWith("entrypoints/"):
      (true, true)
    else:
      (false, false)

proc importCandidates(raw: string): seq[string] =
  let item = raw.strip
  if item.startsWith("std/[") and item.endsWith("]"):
    let inner = item["std/[".len ..< item.len - 1]
    for part in inner.split(','):
      result.add "std/" & part.strip
  else:
    result.add item

proc splitTopLevelImports(raw: string): seq[string] =
  var
    start = 0
    bracketDepth = 0
  for i, ch in raw:
    case ch
    of '[':
      inc bracketDepth
    of ']':
      if bracketDepth > 0:
        dec bracketDepth
    of ',':
      if bracketDepth == 0:
        result.add raw[start ..< i].strip
        start = i + 1
    else:
      discard
  result.add raw[start .. ^1].strip

proc continuesClause(token: NimToken): bool =
  token.kind == ntkPunct and token.ch in {',', '/', '.'}

proc importClauseEnd(tokens: seq[NimToken]; start: int): int =
  var
    index = start
    depth = 0
    previous = -1
  while index < tokens.len:
    let token = tokens[index]
    if token.kind == ntkComment:
      inc index
      continue
    if previous >= 0 and token.line > tokens[previous].endLine and
        depth == 0 and not tokens[previous].continuesClause:
      break
    if token.kind == ntkPunct:
      case token.ch
      of '[', '(', '{':
        inc depth
      of ']', ')', '}':
        if depth > 0:
          dec depth
      of ';':
        if depth == 0:
          break
      else:
        discard
    previous = index
    inc index
  max(start, previous + 1)

proc detectUnittestFramework(content: string; tokens: seq[NimToken]):
    tuple[found: bool, entrypoints: bool] =
  let masked = maskNimNonCode(content, tokens)
  var index = 0
  while index < tokens.len:
    let token = tokens[index]
    if token.kind != ntkIdent:
      inc index
      continue
    let keyword =
      if content.identIs(token, "import"): "import"
      elif content.identIs(token, "from"): "from"
      else: ""
    if keyword.len == 0:
      inc index
      continue
    if index > 0 and tokens[index - 1].kind == ntkPunct and
        tokens[index - 1].ch == '`':
      inc index
      continue
    let stop = importClauseEnd(tokens, index + 1)
    if stop <= index + 1:
      inc index
      continue
    let
      clauseStart = min(token.endOffset, masked.len)
      clauseEnd = min(tokens[stop - 1].endOffset, masked.len)
    if clauseStart < clauseEnd:
      let text = masked[clauseStart ..< clauseEnd]
      if keyword == "from":
        let m = text.split("import", maxsplit = 1)[0].strip
        let chk = isSupportedUnittestImport(m)
        if chk.ok:
          result.found = true
          if chk.entrypoints: result.entrypoints = true
      else:
        for part in splitTopLevelImports(text):
          for cand in importCandidates(part):
            let chk = isSupportedUnittestImport(cand)
            if chk.ok:
              result.found = true
              if chk.entrypoints: result.entrypoints = true
    index = stop

proc parseNimDeclarations(content: string; tokens: seq[NimToken];
                          testCases: bool): seq[NimDecl] =
  var
    suiteStack: seq[NimDecl] = @[]
    index = 0
    disabledColumn = 0

  proc nextCode(start: int): int =
    result = start
    while result < tokens.len and tokens[result].kind == ntkComment:
      inc result

  proc isName(token: NimToken): bool =
    token.kind == ntkString and token.terminated

  while index < tokens.len:
    let token = tokens[index]
    var
      keyword = ""
      name = ""
      endColumn = 0
      lastIndex = index

    if token.kind != ntkComment:
      if disabledColumn > 0 and token.column <= disabledColumn:
        disabledColumn = 0
      if disabledColumn == 0 and content.identIs(token, "when"):
        let falseIndex = nextCode(index + 1)
        if falseIndex < tokens.len and content.identIs(tokens[falseIndex], "false"):
          let colonIndex = nextCode(falseIndex + 1)
          if colonIndex < tokens.len and tokens[colonIndex].kind == ntkPunct and
              tokens[colonIndex].ch == ':':
            disabledColumn = token.column
            index = colonIndex + 1
            continue

    let keywordToken =
      if content.identIs(token, "suite"): "suite"
      elif content.identIs(token, "test"): "test"
      elif testCases and content.identIs(token, "testCase"): "test"
      else: ""

    if keywordToken.len > 0:
      var nameIndex = nextCode(index + 1)
      if nameIndex < tokens.len and tokens[nameIndex].kind == ntkPunct and
          tokens[nameIndex].ch == '(':
        nameIndex = nextCode(nameIndex + 1)
      if nameIndex < tokens.len and tokens[nameIndex].isName:
        keyword = keywordToken
        name = tokens[nameIndex].value
        endColumn = tokens[nameIndex].endColumn
        lastIndex = nameIndex
    elif token.kind == ntkString and token.prefix in ["suite", "test"] and
        token.terminated:
      keyword = token.prefix
      name = token.value
      endColumn = token.endColumn

    if keyword.len > 0 and disabledColumn > 0:
      index = lastIndex + 1
      continue

    if keyword.len > 0:
      let tokenIndent = token.column - 1
      while suiteStack.len > 0 and suiteStack[^1].indent >= tokenIndent:
        discard suiteStack.pop()
      let kind = if keyword == "suite": ndkSuite else: ndkTest
      let suitePath = suiteStack.mapIt(it.name)
      let selector =
        if kind == ndkSuite:
          (suitePath & @[name]).join("::") & "::"
        elif suitePath.len == 0:
          "::" & name
        else:
          suitePath.join("::") & "::" & name
      let parentSelector =
        if suiteStack.len == 0: "" else: suiteStack[^1].selector
      let decl = NimDecl(
        kind: kind,
        name: name,
        line: token.line,
        column: token.column,
        endColumn: endColumn,
        indent: tokenIndent,
        selector: selector,
        parentSelector: parentSelector)
      result.add decl
      if kind == ndkSuite:
        suiteStack.add decl
      index = lastIndex + 1
      continue

    inc index

proc nimCatalogFromSources*(files: seq[NimSourceFile]): TestCatalog =
  ## Build the `TestCatalog` of runnable `tikCase` items across `files`.
  ## `TestItem.id` and `selector` match `nim_unittest.nim` (`ct test run`).
  let info = nimSyntaxProviderInfo()
  result = TestCatalog(
    schemaVersion: TestCatalogSchemaVersion,
    provider: info,
    items: @[],
    diagnostics: @[])

  for f in files:
    let rel = f.path.replace('\\', '/')
    let tokens = scanNimSource(f.content)
    let fw = detectUnittestFramework(f.content, tokens)
    if not fw.found:
      continue
    let decls = parseNimDeclarations(f.content, tokens, fw.entrypoints)
    var suiteIds = initTable[string, string]()
    for d in decls:
      let id = makeTestItemId(info.id, info.language, info.framework, rel, d.selector)
      if d.kind == ndkSuite:
        suiteIds[d.selector] = id
        continue
      let parentId =
        if d.parentSelector.len > 0: suiteIds.getOrDefault(d.parentSelector, "")
        else: ""
      result.items.add TestItem(
        id: id,
        providerId: info.id,
        language: info.language,
        framework: info.framework,
        name: d.name,
        kind: tikCase,
        file: rel,
        range: SourceRange(
          startLine: d.line,
          startColumn: d.column,
          endLine: d.line,
          endColumn: d.endColumn),
        selector: d.selector,
        parentId: parentId,
        tags: @["nim", "std-unittest"],
        location: LocationProvenance(
          source: lskParser,
          detail: "Nim std/unittest lexical scanner",
          confidence: lcMedium),
        stale: false,
        staleReason: "")
