## viewmodels/async_click_motion.nim
##
## Async-aware editor click motions and token classification.
##
## Classifies the token under a mouse click `(lineText, lineNo, col0)` as a
## variable name, literal (number / string / boolean / null), or async
## control keyword (`await`, `async`, `then`, `spawn`, `go`, `gather`), and
## resolves the navigation target across async continuation/callback edges.
##
## Pure Nim — compiles on C, JS, and wasm32 for headless testing across all
## front-ends (Desktop/Web, GPUI, TUI).

import std/[json, options, strutils]

import isonim/core/signals
import ../store/[types, replay_data_store]
import ./origin_chain_types

type
  ClickedTokenKind* = enum
    ctkUnknown = "unknown"
    ctkVariable = "variable"
    ctkLiteral = "literal"
    ctkAsyncKeyword = "asyncKeyword"

  ClickedToken* = object
    kind*: ClickedTokenKind
    text*: string
    startCol*: int
    endCol*: int
    line*: int

  AsyncClickTargetKind* = enum
    actNone = "none"
    actStepIntoAsync = "stepIntoAsync"
    actOriginJump = "originJump"
    actLiteralOriginJump = "literalOriginJump"

  AsyncClickResolution* = object
    kind*: AsyncClickTargetKind
    token*: ClickedToken
    crossedAsyncEdge*: bool
    asyncLinkId*: uint64
    targetPath*: string
    targetLine*: int
    targetStepId*: int64
    targetCallKey*: string
    summary*: string

const
  AsyncKeywords = [
    "await", "async", "then", "catch", "finally",
    "spawn", "go", "gather", "yield", "Promise",
    "setTimeout", "setImmediate", "queueMicrotask",
  ]
  LiteralKeywords = [
    "true", "false", "True", "False", "null", "nil", "None", "undefined",
  ]

func isIdentStart(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '_', '$'}

func isIdentCont(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '$'}

func isDigitChar(c: char): bool =
  c in {'0'..'9'}

func isNumericChar(c: char): bool =
  c in {'0'..'9', '.', '_', 'x', 'X', 'a'..'f', 'A'..'F', 'b', 'B', 'o', 'O'}

func classifyTokenAt*(lineText: string; lineNo: int; col0: int): ClickedToken =
  ## Classify the source token under 0-based column `col0` on `lineText`.
  ## Handles quoted string literals, numeric literals, boolean/null literals,
  ## async keywords, and variable identifiers.
  result = ClickedToken(kind: ctkUnknown, text: "", startCol: col0, endCol: col0, line: lineNo)
  if lineText.len == 0 or col0 < 0 or col0 >= lineText.len:
    return

  # 1. Check if cursor falls inside a single-, double-, or backtick-quoted string literal.
  var i = 0
  while i < lineText.len:
    let ch = lineText[i]
    if ch in {'"', '\'', '`'}:
      let quote = ch
      let startIdx = i
      inc i
      while i < lineText.len:
        if lineText[i] == '\\' and i + 1 < lineText.len:
          i += 2
          continue
        if lineText[i] == quote:
          let endIdx = i + 1
          if col0 >= startIdx and col0 < endIdx:
            return ClickedToken(
              kind: ctkLiteral,
              text: lineText[startIdx ..< endIdx],
              startCol: startIdx,
              endCol: endIdx,
              line: lineNo,
            )
          inc i
          break
        inc i
    else:
      inc i

  let c = lineText[col0]

  # 2. Numeric literal (including leading `-` before digits, hex `0x...`, floats).
  if isDigitChar(c) or (c == '-' and col0 + 1 < lineText.len and isDigitChar(lineText[col0 + 1])):
    var s = col0
    while s > 0 and isNumericChar(lineText[s - 1]):
      dec s
    if s > 0 and lineText[s - 1] == '-' and (s == 1 or not isIdentCont(lineText[s - 2])):
      dec s
    var e = col0 + 1
    while e < lineText.len and isNumericChar(lineText[e]):
      inc e
    let tok = lineText[s ..< e]
    # Make sure this isn't the tail digits of an identifier like `x1`.
    if s == 0 or not isIdentStart(lineText[s - 1]):
      return ClickedToken(
        kind: ctkLiteral,
        text: tok,
        startCol: s,
        endCol: e,
        line: lineNo,
      )

  # 3. Identifier / keyword.
  if isIdentCont(c):
    var s = col0
    while s > 0 and isIdentCont(lineText[s - 1]):
      dec s
    var e = col0 + 1
    while e < lineText.len and isIdentCont(lineText[e]):
      inc e
    let tok = lineText[s ..< e]
    if tok.len > 0 and isIdentStart(tok[0]):
      if tok in LiteralKeywords:
        return ClickedToken(kind: ctkLiteral, text: tok, startCol: s, endCol: e, line: lineNo)
      if tok in AsyncKeywords:
        return ClickedToken(kind: ctkAsyncKeyword, text: tok, startCol: s, endCol: e, line: lineNo)
      return ClickedToken(kind: ctkVariable, text: tok, startCol: s, endCol: e, line: lineNo)

func matchesPath(a, b: string): bool =
  if a.len == 0 or b.len == 0:
    return false
  a == b or a.endsWith("/" & b) or b.endsWith("/" & a)

func findOutgoingAsyncLink*(
    links: seq[AsyncContinuationLink];
    currentCallKey: string;
    currentPath: string;
    currentLine: int): Option[AsyncContinuationLink] =
  ## The link REGISTERED on the clicked line (`currentPath:currentLine`) —
  ## the `await` / spawn the user pointed at, not wherever the debugger
  ## stands. Among several on that line (a loop that awaited each time), the
  ## one in `currentCallKey` wins, else the first. An unresolved link counts:
  ## clicking an `await` that never resumed must say so, not do nothing.
  var anyOnLine = none(AsyncContinuationLink)
  for link in links:
    if not matchesPath(link.registrationPath, currentPath) or
       link.registrationLine != currentLine:
      continue
    if currentCallKey.len > 0 and link.registrationCallKey == currentCallKey:
      return some(link)
    if anyOnLine.isNone:
      anyOnLine = some(link)
  anyOnLine

func findIncomingAsyncLink*(
    links: seq[AsyncContinuationLink];
    currentCallKey: string;
    currentPath: string;
    currentLine: int): Option[AsyncContinuationLink] =
  ## The link that RESUMED on the clicked line (its continuation line), the
  ## one into `currentCallKey` first; else the link that resumed into
  ## `currentCallKey` at all (a value read later in a resumed frame came
  ## across that edge). Unresolved links never resumed, so never count.
  var anyOnLine = none(AsyncContinuationLink)
  var intoCall = none(AsyncContinuationLink)
  for link in links:
    if link.outcome == aloUnresolved or link.registrationStep < 0:
      continue
    let onLine = matchesPath(link.continuationPath, currentPath) and
                 link.continuationLine == currentLine
    let inCall = currentCallKey.len > 0 and
                 link.continuationCallKey == currentCallKey
    if onLine and inCall:
      return some(link)
    if onLine and anyOnLine.isNone:
      anyOnLine = some(link)
    if inCall and intoCall.isNone:
      intoCall = some(link)
  if anyOnLine.isSome: anyOnLine else: intoCall

func resolveAsyncClickTarget*(
    token: ClickedToken;
    currentCallKey: string;
    currentPath: string;
    currentLine: int;
    links: seq[AsyncContinuationLink];
    originChain: Option[OriginChain]): AsyncClickResolution =
  ## Resolve an async-aware editor click target for `token`:
  ## - Clicking an async keyword (`await`, `then`, `spawn`, `go`, ...) with an
  ##   outgoing continuation link jumps directly into the async continuation.
  ## - Clicking a variable name or literal navigates to its defining / value-origin
  ##   line, seamlessly crossing async continuation/callback edges when the origin
  ##   chain traverses a `CrossThreadCopy` / async hop or when the current frame
  ##   was entered across an incoming async continuation link.
  result = AsyncClickResolution(
    kind: actNone,
    token: token,
    crossedAsyncEdge: false,
    asyncLinkId: 0'u64,
    targetPath: "",
    targetLine: 0,
    targetStepId: -1,
    targetCallKey: "",
    summary: "",
  )
  if token.kind == ctkUnknown or token.text.len == 0:
    return

  if token.kind == ctkAsyncKeyword:
    let outLink = findOutgoingAsyncLink(links, currentCallKey, currentPath, currentLine)
    if outLink.isSome:
      let link = outLink.get()
      return AsyncClickResolution(
        kind: actStepIntoAsync,
        token: token,
        crossedAsyncEdge: true,
        asyncLinkId: link.id,
        targetPath: link.continuationPath,
        targetLine: link.continuationLine,
        targetStepId: link.continuationStep,
        targetCallKey: link.continuationCallKey,
        summary: "Step Into Async -> " &
          (if link.continuationFunction.len > 0: link.continuationFunction
           else: link.continuationPath & ":" & $link.continuationLine),
      )
    return

  # Variable or literal click: check origin chain first.
  if originChain.isSome:
    let chain = originChain.get()
    if chain.hops.len > 0:
      var crossed = false
      for h in chain.hops:
        if h.kind == okCrossThreadCopy:
          crossed = true
        elif h.classificationProvenance.isSome and
             "async" in h.classificationProvenance.get().toLowerAscii():
          crossed = true
      let destHop = chain.hops[^1]
      let targetStep =
        if destHop.stepId >= 0: destHop.stepId
        else: int64(destHop.location.rrTicks)
      let targetKey =
        if destHop.frameTransition.isSome and destHop.frameTransition.get().callKey >= 0:
          $destHop.frameTransition.get().callKey
        else:
          ""
      let resKind =
        if token.kind == ctkLiteral or destHop.kind == okLiteral: actLiteralOriginJump
        else: actOriginJump
      var matchedLinkId = 0'u64
      if crossed:
        let incLink = findIncomingAsyncLink(links, currentCallKey, currentPath, currentLine)
        if incLink.isSome:
          matchedLinkId = incLink.get().id
      return AsyncClickResolution(
        kind: resKind,
        token: token,
        crossedAsyncEdge: crossed,
        asyncLinkId: matchedLinkId,
        targetPath: destHop.location.path,
        targetLine: destHop.location.line,
        targetStepId: targetStep,
        targetCallKey: targetKey,
        summary: (if crossed: "Origin (across async) -> " else: "Origin -> ") &
          destHop.location.path & ":" & $destHop.location.line,
      )

  # Fallback when inside an async continuation/callback and no intra-frame origin
  # hop resolved: follow the incoming async continuation link back to the
  # initiating registration line that supplied the captured/passed value.
  let incLink = findIncomingAsyncLink(links, currentCallKey, currentPath, currentLine)
  if incLink.isSome:
    let link = incLink.get()
    let resKind =
      if token.kind == ctkLiteral: actLiteralOriginJump
      else: actOriginJump
    return AsyncClickResolution(
      kind: resKind,
      token: token,
      crossedAsyncEdge: true,
      asyncLinkId: link.id,
      targetPath: link.registrationPath,
      targetLine: link.registrationLine,
      targetStepId: link.registrationStep,
      targetCallKey: link.registrationCallKey,
      summary: "Async origin (" & link.pattern & ") -> " &
        link.registrationPath & ":" & $link.registrationLine,
    )

proc executeAsyncClickResolution*(
    store: ReplayDataStore;
    res: AsyncClickResolution): bool =
  ## Dispatch the resolved async-aware click navigation through `store`.
  ## Returns true when a navigation command was issued.
  if store.isNil or res.kind == actNone:
    return false
  case res.kind
  of actNone:
    return false
  of actStepIntoAsync:
    # The resolved link's id, so the engine follows the link the click
    # named — not one it picks from the debugger's current step.
    store.requestStepIntoAsync(reverse = false,
                               linkId = some(res.asyncLinkId))
    return true
  of actOriginJump, actLiteralOriginJump:
    if res.targetStepId >= 0:
      store.requestHistoricalNavigation("ct/timeline-seek", %*{"rrTicks": res.targetStepId})
      return true
    elif res.targetCallKey.len > 0:
      store.requestHistoricalNavigation("ct/calltrace-jump",
        %*{"location": {"path": res.targetPath, "line": res.targetLine},
           "rrTicks": max(0'i64, res.targetStepId),
           "callKey": res.targetCallKey})
      return true
    return false

proc performAsyncClick*(store: ReplayDataStore; token: ClickedToken;
                        currentCallKey, path: string; line: int;
                        originChain = none(OriginChain)): AsyncClickResolution =
  ## The whole async-aware click, as the editor runs it: resolve `token` on
  ## `path:line` against the store's links (`resolveAsyncClickTarget`) and
  ## dispatch the result (`executeAsyncClickResolution`). A click on an async
  ## keyword that names no link says so (`asyncStepNotice`) rather than
  ## doing nothing. Every front-end's click and the headless harness's
  ## `asyncClickAt` come through here.
  if store.isNil:
    return AsyncClickResolution(kind: actNone, token: token, targetStepId: -1)
  result = resolveAsyncClickTarget(token, currentCallKey, path, line,
                                   store.calltrace.asyncLinks.val, originChain)
  if result.kind == actNone:
    if token.kind == ctkAsyncKeyword:
      store.calltrace.asyncStepNotice.val = AsyncStepNotice(
        kind: asnNoLink,
        reason: "no async continuation was registered at `" & token.text &
          "` on line " & $line)
    return
  discard executeAsyncClickResolution(store, result)
