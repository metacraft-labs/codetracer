## viewmodels/flow_layout.nim
##
## **Omniscience layout, without a renderer.**
##
## `codetracer-specs/GUI/Debugging-Features/Omniscience-Flow.md` §"Value
## Positioning" names three computations that decide where an inline value goes:
##
##   1. **Expression Columns** — "Values aligned vertically by expression"
##   2. **Legend Columns** — "Variable names as column headers"
##   3. **Indentation Tracking** — "Proper nesting for control structures"
##
## plus the loop-iteration window ("Loop Visualization", "Loop Slider Control")
## and the Before/After value modes. Until this module existed all five lived in
## `src/frontend/ui/flow.nim`, a 5,161-line kdom/Monaco component — so the
## *only* way to draw omniscience anywhere was to be the Electron desktop app.
## `CodeTracer-Embed-SDK.md` §3.2 excludes Monaco, GoldenLayout and "any
## rendering, any CSS, any component" from the package, which meant it also
## excluded, by accident, the arithmetic that says which label belongs beside
## which expression.
##
## This module is that arithmetic, and nothing else.
##
## ## The boundary, stated
##
## Everything here answers a question about **trace data and source text**:
##
##   * which column of the source line does this expression start at?
##   * which expressions does this line of source even offer, and where?
##   * in what order do this line's labels read left to right?
##   * how many characters wide is this expression's share of the legend row?
##   * which step counts belong to iteration 4 of loop 2?
##   * given the two recorded values, is this a `[x=10]`, a `[→230]` or an
##     `[x: 10→20]`?
##
## Nothing here answers a question about **pixels**: no `px`, no `%` string, no
## CSS class, no DOM node, no font metric, no view zone. A consumer multiplies
## `expressionChars` by whatever a character costs in its own typography, or —
## if it is emitting server-rendered HTML, as BlockTracer does — ignores the
## width entirely and uses the *order* and the *share*, which are unitless.
##
## The line that stays in `ui/flow.nim` is therefore not "the view layer" but
## specifically: Monaco view-zone lifecycle, `noUiSlider`, direct kdom manipulation, Monaco
## decorations, DOM measurement, and the repaint-hazard scheduling its comments
## describe. See that file's header for the split.
##
## ## Units
##
## Two unit systems appear below and neither is a pixel:
##
##   * **columns** — 0-based character offsets into a source line. What
##     `findExpressionColumn` returns, and what a renderer turns into an x
##     coordinate (Monaco: `getOffsetForColumn(line, column + 1)`; a static HTML
##     renderer: a `<span>` boundary at that character index).
##   * **shares** — percentages of a row, as `float`. `legendShare` sums to 100
##     across a position's columns before the inter-column gaps are added; so
##     does `valueShare`. A renderer that lays the row out with CSS `width: %`
##     uses them directly; one that lays it out with a table ignores them.
##
## ## Provenance
##
## Every proc below carries the `ui/flow.nim` proc it was moved out of. The move
## is verbatim where the original was already pure (`findExpressionColumn`,
## `resolveFlowValueMode`, `closestIterationStepCount`) and a transcription
## where the original wrote its answer into a `JsAssoc` graph hanging off
## `FlowComponent` (`computeLoopColumnPlan`, `assignExpressionColumns`).
## `ui/flow.nim` now calls back into here, so there is one implementation of
## each rather than two that can drift.
##
## ## Relationship to the backend
##
## `src/db-backend/src/flow_preloader.rs` already shapes most of the *data*:
## which step touched which line (`positionStepCounts`), the expression
## evaluation order (`exprOrder`), the before/after values themselves, loop
## membership and iteration index, `rrTicksForIterations`, and the
## per-iteration line→step tables. None of that is recomputed here and none of
## it should be. What this module adds is strictly the *placement* decisions
## the backend has no business making, because they depend on source text and
## on what the surface is going to draw.

import std/[algorithm, json, math, strutils, tables]

import ../../ui/flow_loop_math
import ../json_ints
import ./flow_value_text
export flow_loop_math

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

const
  NoColumn* = -1
    ## `findExpressionColumn` found no standalone occurrence of the expression.

  NoStep* = -1
    ## No step of the current flow window satisfies the query. Mirrors
    ## `ui/flow.nim`'s `NO_STEP_COUNT`, restated rather than imported because
    ## that constant lives in an `include`d module of the desktop types.
  NoPass* = -1
    ## No pass of a loop: it has none selected, or its selected pass ran in
    ## another pass of a loop around it.

  FirstIterationIndex* = 0
    ## Mirrors `FLOW_ITERATION_START`; see `flow_loop_math`'s header for why
    ## the constant is restated rather than imported.

  MinExpressionChars* = 3
    ## A legend heading is never budgeted narrower than this, however short the
    ## variable's name. From `ui/flow.nim:calculatePositionMaxWidth`
    ## (`if expressionWidth < 3: expressionWidth = 3`).

  MinValueChars* = 3
  MaxValueChars* = 7
    ## A value cell's budget is clamped into `[3, 7]` characters regardless of
    ## how long the rendered value is — a loop column shows every iteration side
    ## by side, so one long value must not be allowed to set the width of the
    ## whole band. From the same proc's
    ## `if valueWidth < 3 … if valueWidth > 7 …`.

# ---------------------------------------------------------------------------
# 1. Before/After value modes
#    (spec: "Before/After Values"; from `ui/flow.nim:getFlowValueMode`)
# ---------------------------------------------------------------------------

type
  FlowValueMode* = enum
    ## Which of a step's two recorded values a label shows.
    ##
    ## The spec's table, with the renderings it asks for:
    ##
    ## | Mode                  | Display                     | Example      |
    ## | --------------------- | --------------------------- | ------------ |
    ## | `fvmBefore`           | value before the expression | `[x=10]`     |
    ## | `fvmAfter`            | value after the expression  | `[→230]`     |
    ## | `fvmBeforeAndAfter`   | both                        | `[x: 10→20]` |
    ##
    ## The desktop's `ValueMode` enum (`frontend/types.nim`) has the same three
    ## members and `ui/flow.nim` maps onto it; the names differ only so that
    ## this module names nothing the renderer owns.
    fvmBefore
    fvmAfter
    fvmBeforeAndAfter

func resolveFlowValueMode*(hasBefore, hasAfter, valuesEqual: bool;
                           suppressBefore = false):
    FlowValueMode =
  ## Which mode a label at one expression is in.
  ##
  ## Moved from `ui/flow.nim:getFlowValueMode`, which took two `Value`s and
  ## asked `testEq` / `isNil`. Those three bits are the entire input, so the
  ## decision travels while `Value` — a desktop type that reaches the DOM —
  ## does not.
  ##
  ## When `suppressBefore` is true (e.g. a Nim `var`/`let` declaration line
  ## where C stack bytes held uninitialized garbage before first assignment)
  ## and `hasAfter` is true, resolve to `fvmAfter` so `var pings = 0` renders
  ## `pings = 0` instead of `pings = 13877796544958 -> 0`.
  ##
  ## `valuesEqual` wins next, and deliberately: an assignment that did not
  ## change the variable reads `[x=10]`, not `[x: 10→10]`. That is also why a
  ## step with neither value recorded (`testEq(nil, nil)` was true in the
  ## original) resolves to `fvmBefore` — the caller then has nothing to print,
  ## which is the same outcome as before but now visible in the answer rather
  ## than in a `nil` dereference.
  if suppressBefore and hasAfter:
    fvmAfter
  elif valuesEqual:
    fvmBefore
  elif hasBefore and not hasAfter:
    fvmBefore
  elif hasAfter and not hasBefore:
    fvmAfter
  else:
    fvmBeforeAndAfter

func resolveFlowValueModeForText*(beforeText, afterText: string;
                                  hasBefore, hasAfter: bool): FlowValueMode =
  ## `resolveFlowValueMode` for a consumer that only has the rendered strings.
  ##
  ## A renderer working from a `.dr` review dataset or from a JSON wire format
  ## has no structured `Value` to compare, only what the collector printed. Two
  ## values that print identically are indistinguishable to such a consumer, and
  ## showing `[x: 10→10]` because the structures differed in a field it cannot
  ## see would be worse than the equality this makes.
  resolveFlowValueMode(hasBefore, hasAfter,
    valuesEqual = (hasBefore == hasAfter) and beforeText == afterText)

# ---------------------------------------------------------------------------
# 2. Expression columns
#    (spec: "Expression Columns"; from `ui/flow.nim:isFlowIdentifierChar`,
#     `findFlowExpressionPosition`, `fallbackFlowExpressionPosition`,
#     `calculateVariablePosition`, `prepareFlowLineVariables`)
# ---------------------------------------------------------------------------

type
  FlowExpressionColumn* = object
    ## One expression of one source line, and the column it was placed at.
    expression*: string
    column*: int
      ## 0-based character offset into the source line. Always >= 0 after
      ## `assignExpressionColumns`: an expression the line's text does not
      ## contain is parked past the end of the line by
      ## `fallbackExpressionColumn` rather than dropped, because a value that
      ## was recorded must be shown somewhere.
    found*: bool
      ## `true` when `column` is a real occurrence in the source text, `false`
      ## when it is the fallback. A renderer that draws a connector line from
      ## the label to the expression (the spec's "Multiline Visualization")
      ## needs to know which of the two it has; the desktop's inline mode does
      ## not and ignores this.

func isFlowIdentifierChar*(ch: char): bool =
  ## Moved verbatim from `ui/flow.nim:isFlowIdentifierChar`.
  ##
  ## Quotes count as identifier characters so that a search for `x` does not
  ## match inside `"x"`; that is a deliberate part of the original and is kept.
  ch in {'a'..'z', 'A'..'Z', '0'..'9', '_', '\'', '"'}

func findExpressionColumn*(text, expression: string): int =
  ## First standalone occurrence of `expression` in `text`, or `NoColumn`.
  ##
  ## Moved verbatim from `ui/flow.nim:findFlowExpressionPosition`. "Standalone"
  ## means not adjacent to another identifier character on either side, so
  ## `sum` does not match inside `sums` and `i` does not match inside `if`.
  if expression.len == 0:
    return NoColumn

  var start = 0
  while start < text.len:
    let index = text.find(expression, start)
    if index < 0:
      return NoColumn

    let beforeOk = index == 0 or not isFlowIdentifierChar(text[index - 1])
    let afterIndex = index + expression.len
    let afterOk = afterIndex >= text.len or
      not isFlowIdentifierChar(text[afterIndex])
    if beforeOk and afterOk:
      return index

    start = index + 1

  NoColumn

func fallbackExpressionColumn*(lineLength, alreadyPlaced: int): int =
  ## Where a label goes when its expression is nowhere in the line's text.
  ##
  ## Moved from `ui/flow.nim:fallbackFlowExpressionPosition`, whose two
  ## branches (Monaco's `getLineMaxColumn(position) - 1`, and `text.len` when
  ## the model is unavailable) are the same number — the line's length — reached
  ## two ways. The renderer-specific half was the *measurement*, not the
  ## arithmetic.
  ##
  ## The `+ 2 + alreadyPlaced * 2` trailing run is what keeps several such
  ## labels from stacking on one another: each unplaced expression is parked two
  ## columns past the previous one. It is not a gap size in any unit a renderer
  ## has to honour — it is an ordering.
  ##
  ## This is reached more often than it looks. A return value has no expression
  ## text at all (the spec's `[→230]`), and a compound assignment's target may
  ## be spelled differently in the trace than in the source.
  max(0, lineLength) + 2 + alreadyPlaced * 2

func assignExpressionColumns*(sourceText: string;
                              exprOrder, beforeExpressions,
                              afterExpressions: openArray[string]):
    seq[FlowExpressionColumn] =
  ## Place every expression a step recorded at a column of its source line.
  ##
  ## Transcribed from `ui/flow.nim:prepareFlowLineVariables`, which drove
  ## `calculateVariablePosition` over three lists in this exact order and wrote
  ## the answers into `flowLines[position].variablesPositions`. The order is
  ## load-bearing rather than incidental:
  ##
  ##   1. `exprOrder` — the backend's evaluation order
  ##     (`flow_preloader.rs:log_expressions`), restricted to expressions that
  ##     actually recorded a value;
  ##   2. any remaining `beforeValues` key;
  ##   3. any remaining `afterValues` key.
  ##
  ## It decides which expression gets the *earlier* fallback slot when two of
  ## them are absent from the source text, so changing it moves labels.
  ##
  ## The result is in placement order, not column order — `orderExpressionsByColumn`
  ## is the second step, exactly as `sortVariablesPositions` was.
  result = @[]

  func alreadyHas(placed: seq[FlowExpressionColumn]; expression: string): bool =
    for entry in placed:
      if entry.expression == expression:
        return true
    false

  proc place(placed: var seq[FlowExpressionColumn]; expression: string) =
    if expression.len == 0 or placed.alreadyHas(expression):
      return
    let found = findExpressionColumn(sourceText, expression)
    if found >= 0:
      placed.add(FlowExpressionColumn(
        expression: expression, column: found, found: true))
    else:
      placed.add(FlowExpressionColumn(
        expression: expression,
        column: fallbackExpressionColumn(sourceText.len, placed.len),
        found: false))

  for expression in exprOrder:
    var recorded = false
    for candidate in beforeExpressions:
      if candidate == expression:
        recorded = true
        break
    if not recorded:
      for candidate in afterExpressions:
        if candidate == expression:
          recorded = true
          break
    if recorded:
      result.place(expression)

  for expression in beforeExpressions:
    result.place(expression)

  for expression in afterExpressions:
    result.place(expression)

func orderExpressionsByColumn*(columns: openArray[FlowExpressionColumn];
                               ascending: bool = true):
    seq[FlowExpressionColumn] =
  ## The order the labels read in.
  ##
  ## Moved from `ui/flow.nim:sortVariablesPositions`, whose `ascending`
  ## parameter is inverted with respect to its name — `ascending = true` there
  ## sets `direction = -1` and sorts *descending*. Its single call site passes
  ## `false`, i.e. left-to-right by source column, which is what `ascending =
  ## true` means here. `ui/flow.nim` now delegates and flips the flag at the
  ## boundary rather than propagating the confusion into the SDK.
  ##
  ## The sort is stable, so two expressions parked at the same fallback column
  ## keep their placement order.
  result = @columns
  if ascending:
    result.sort(proc(a, b: FlowExpressionColumn): int =
      cmp(a.column, b.column))
  else:
    result.sort(proc(a, b: FlowExpressionColumn): int =
      cmp(b.column, a.column))

type
  FlowTokenLanguage* = object
    ## What `tokenizeSourceExpressions` needs to know about a language.
    ##
    ## A profile rather than a `Lang` enum, deliberately. `ui/flow.nim` built its
    ## keyword tables from `common/common_lang.flowKeywords(lang)`, and pulling
    ## that module into the SDK's graph would put `std/os` and forty languages'
    ## worth of tables behind an embeddable package for the sake of two sets of
    ## characters and a word list. It also would not serve the consumer the SDK
    ## exists for: a page rendering someone else's language wants to describe it,
    ## not to be told CodeTracer does not know it.
    identifierStart*: set[char]
      ## Characters that begin and continue an identifier. `ui/flow.nim`'s
      ## `isSymbol` answered `c.isAlphaAscii or c == '_'` for Nim and `false` for
      ## everything else — so DIGITS are not identifier characters and `x1`
      ## tokenizes as `x`. Preserved rather than corrected; see
      ## `nimFlowTokenLanguage`.
    stringDelimiters*: set[char]
      ## Characters that open and close a string literal. Text between them is
      ## not tokenized, which is what keeps a label off the `x` inside `"x"`.
    keywords*: seq[string]
      ## Words that are not expressions. A keyword is dropped from the result
      ## rather than emitted with an empty name.

  FlowSourceToken* = object
    ## One expression found in a source line, and where it starts.
    expression*: string
    column*: int   ## 0-based character offset into the line

func flowTokenLanguage*(identifierStart, stringDelimiters: set[char];
                        keywords: openArray[string]): FlowTokenLanguage =
  FlowTokenLanguage(
    identifierStart: identifierStart,
    stringDelimiters: stringDelimiters,
    keywords: @keywords)

func nimFlowTokenLanguage*(keywords: openArray[string]): FlowTokenLanguage =
  ## The profile `ui/flow.nim` used for Nim, restated.
  ##
  ## `{'a'..'z', 'A'..'Z', '_'}` and `{'"'}` are `isSymbol` and `isStringSymbol`
  ## for `LangNim`; both answered "no" for every other language, so on the
  ## desktop today only Nim yields tokens at all. A consumer that wants Noir or
  ## Rust builds its own profile — which is the point of the profile existing.
  flowTokenLanguage({'a'..'z', 'A'..'Z', '_'}, {'"'}, keywords)

func tokenizeSourceExpressions*(source: string;
                                language: FlowTokenLanguage):
    seq[FlowSourceToken] =
  ## Every expression in one source line, with its column, LAST FIRST.
  ##
  ## Moved from `ui/flow.nim:tokenizeExpressions`. This is the other half of the
  ## spec's "Expression Columns": `findExpressionColumn` locates an expression
  ## the *trace* named, while this enumerates the expressions the *source*
  ## offers — which is what a surface needs when it wants a slot beside every
  ## identifier on a line rather than only beside the ones a step recorded.
  ##
  ## Two behaviours of the original are preserved because callers depend on
  ## them, and both would look like bugs to someone reading only this signature:
  ##
  ##   * **The result is in descending column order.** The original ends with an
  ##     explicit `countdown` reversal, and `ensureTokens` consumes it that way.
  ##   * **A keyword is dropped, not emitted empty.** The tokenizer reserves a
  ##     slot at the first identifier character and fills in the word when the
  ##     identifier ends; a word that turns out to be a keyword pops its slot.
  ##
  ## Digits are not identifier characters (see `FlowTokenLanguage`), so `x1`
  ## yields `x`. That is the original's behaviour and changing it here would
  ## change what the desktop tokenizes.
  var forward: seq[FlowSourceToken] = @[]
  var state = 0   # 0 = between tokens, 1 = inside an identifier, 2 = in a string
  var token = ""

  func isKeyword(language: FlowTokenLanguage; word: string): bool =
    for keyword in language.keywords:
      if keyword == word:
        return true
    false

  func closeIdentifier(forward: var seq[FlowSourceToken];
                       language: FlowTokenLanguage; token: string) =
    if forward.len == 0:
      return
    if language.isKeyword(token):
      discard forward.pop()
    else:
      forward[^1].expression = token

  for i in 0 ..< source.len:
    let c = source[i]
    if c in language.identifierStart:
      case state
      of 0:
        state = 1
        token = $c
        forward.add(FlowSourceToken(expression: "", column: i))
      of 1:
        token.add(c)
      else:
        discard
    elif c in language.stringDelimiters:
      case state
      of 1:
        forward.closeIdentifier(language, token)
        token = ""
        state = 2
      of 0:
        state = 2
      else:
        state = 0
    else:
      if state == 1:
        forward.closeIdentifier(language, token)
        token = ""
        state = 0

  if state == 1:
    forward.closeIdentifier(language, token)

  result = @[]
  for i in countdown(forward.len - 1, 0):
    result.add(forward[i])

func inlineLabelAnchorColumn*(expressionColumn, expressionLength: int): int =
  ## Where an inline label attaches, as a 1-based source column.
  ##
  ## Moved from `ui/flow.nim:insertInlineDecorations`, which computed
  ## `variablesPositions[expression] + 1 + expression.len` and handed it to
  ## `newMonacoRange` as a zero-width range. Monaco columns are 1-based, hence
  ## the `+ 1`; the `+ expressionLength` puts the label immediately *after* the
  ## expression, which is the whole of the spec's `let sum = x + y  # [sum=30]`
  ## placement.
  ##
  ## A renderer with 0-based offsets subtracts one; the point of naming it is
  ## that "immediately after the expression" is a layout decision and belongs
  ## here, while "and Monaco expresses that as a zero-width decoration range"
  ## does not.
  expressionColumn + 1 + expressionLength

# ---------------------------------------------------------------------------
# 3. Indentation tracking
#    (spec: "Indentation Tracking"; replaces `ui/flow.nim:calculateLineIndentations`)
# ---------------------------------------------------------------------------

func sourceIndentLevel*(text: string; tabSize: int = 4): int =
  ## How many indent levels a source line is nested by.
  ##
  ## The spec asks for "proper nesting for control structures" and
  ## `ui/flow.nim:calculateLineIndentations` answered it by counting Monaco's
  ## rendered `.cigr` indent-guide elements in the line's view overlay — a
  ## measurement of the editor's DOM, available to no other renderer.
  ##
  ## **That proc had no call site.** It was forward-declared, defined, and
  ## invoked from nowhere in the tree; `FlowLine`'s matching
  ## `indentationsCount` field (`types.nim`) was never read either, and still
  ## is not. The proc itself is gone now — `ui/flow.nim` carries a tombstone
  ## comment where it stood, next to `createFlowViewZone`. So the spec's
  ## third positioning rule was, on the desktop, computed by nothing — which is
  ## also why replacing it here cannot change what the desktop draws.
  ##
  ## The replacement counts leading whitespace instead, expanding tabs to
  ## `tabSize` columns, which is the same number Monaco's guides are drawn from.
  ## A blank or whitespace-only line has no nesting of its own — its indentation
  ## is not a statement about structure — and yields 0.
  if tabSize <= 0:
    return 0
  var width = 0
  for ch in text:
    case ch
    of ' ':
      width += 1
    of '\t':
      # Advance to the next tab stop, which is what an editor does; a tab in
      # column 2 of a 4-wide tab stop is worth 2 columns, not 4.
      width += tabSize - (width mod tabSize)
    else:
      return width div tabSize
  # Reached the end without a non-blank character.
  0

func continuationIndentLevels*(lineAbove, lineBelow: string; tabSize: int = 2): int =
  ## Number of vertical indentation guide columns that should continue
  ## seamlessly through an inserted `ViewZone` sitting between `lineAbove` and
  ## `lineBelow`.
  if tabSize <= 0:
    return 0
  let above = sourceIndentLevel(lineAbove, tabSize)
  let below = sourceIndentLevel(lineBelow, tabSize)
  let trimmedAbove = lineAbove.strip()
  let trimmedBelow = lineBelow.strip()
  if trimmedAbove.len == 0 and trimmedBelow.len == 0:
    return 0
  if trimmedBelow.len == 0:
    return above
  if trimmedAbove.len == 0:
    return below
  if trimmedAbove.endsWith("{") or trimmedAbove.endsWith(":"):
    return max(above, below)
  if trimmedBelow.startsWith("}"):
    return above
  min(above, below)

# ---------------------------------------------------------------------------
# 4. The flow window, renderer-neutrally
# ---------------------------------------------------------------------------

type
  FlowValueText* = object
    ## One recorded variable at one step: its text, and the recorded value.
    ##
    ## Layout needs the *width* and the *identity* of a value, never its
    ## structure, so placement reads `text` (PLAT-2's rendering at the flow
    ## budget). The structure is carried beside it as the recorded value tree,
    ## for the readers that need it — a typed tooltip, the scratchpad — not as
    ## the desktop's `Value` (`frontend/types.nim`, banned from the SDK's
    ## import graph by `ci/test/sdk-facade-boundary.sh`): a `JsonNode`, which
    ## both backends hold and which is exactly the wire's value.
    expression*: string
    text*: string
    tooltip*: string
      ## Optional hover tooltip text (e.g. full 64-digit BN254 hex for Noir
      ## `Field` witnesses). Empty when no companion tooltip applies.
    value*: JsonNode
      ## The recorded value tree (`common_types` `Value` on the wire); nil
      ## when the step recorded none for `expression`.
    truncated*: bool
      ## `text` was cut to fit the flow budget (`Presentation.truncated`), so
      ## a surface offers the whole value some other way.
    presented*: FlowPresented
      ## The value's presentation, made on first read and shared by every
      ## copy of the value (`textOf`). Nil for a value built with its text.

  FlowPresented* = ref object
    ## One recorded value's presentation at the flow budget, shared by the
    ## copies a front-end takes of it: the session's window, the desktop
    ## editor's own copy, the flow pane's rows. Whichever reads first
    ## presents it, and the rest read the cache (Omniscience-Flow.md "A flow
    ## value is presented when it is drawn").
    done: bool
    text, tooltip: string
    truncated: bool

  FlowLayoutEvent* = object
    ## An event a step recorded (`FlowEvent`): output the program wrote, an
    ## error, an EVM event.
    kind*: int
      ## `EventLogKind`'s ordinal (`common_types/codetracer_features/events`).
    text*: string
    metadata*: string

  FlowLayoutStep* = object
    ## One `FlowStep` of the loaded window, with the desktop's `JsAssoc` and
    ## `cstring` replaced by types that compile on both backends.
    ##
    ## Field-for-field `common/common_types/codetracer_features/flow.nim:FlowStep`
    ## — the subset placement reads, and the content a surface draws (values
    ## and events).
    stepCount*: int
    line*: int          ## `FlowStep.position` — a source line number
    loopIndex*: int     ## `FlowStep.loop`; 0 means "outside any real loop"
    iteration*: int
    rrTicks*: int
    exprOrder*: seq[string]
    beforeValues*: seq[FlowValueText]
    afterValues*: seq[FlowValueText]
      ## The step's variables. The `return` pseudo-expression is not among
      ## them — placement treats it as no variable — but in the two fields
      ## below, for the surfaces that draw it.
    beforeReturn*: FlowValueText
    afterReturn*: FlowValueText
      ## The step's `return` value, if it recorded one (`value` nil if not).
    events*: seq[FlowLayoutEvent]
    originSummaries*: JsonNode
      ## Value Origin Tracking's per-variable summaries
      ## (`FlowStep.origin_summaries`), as the wire carries them; nil when the
      ## step has none. Content for a surface's origin badges.

  FlowLayoutLoop* = object
    ## One `Loop` of the loaded window.
    ##
    ## `iterationSteps[i]` is iteration `i`'s line→stepCount table, flattened to
    ## pairs so the type is backend-neutral and its iteration order is defined.
    ## It is the backend's `FlowViewUpdate.loopIterationSteps[loopIndex]`.
    base*: int
    baseIteration*: int
    internal*: seq[int]
    first*: int           ## the loop header's source line
    last*: int            ## the last source line of the body
    registeredLine*: int  ## the line the loop control is attached to
    stepCounts*: seq[int]
    rrTicksForIterations*: seq[Tick]
      ## Whole past 2^31 on every backend (`json_ints.Tick`).
    iteration*: int
      ## How many passes the loop made (`Loop.iteration`).
    iterationSteps*: seq[seq[tuple[line: int, stepCount: int]]]

  FlowBranchExtent* = object
    ## The lines of a conditional arm, its header excluded (`BranchExtent`).
    firstLine*: int
    lastLine*: int

  FlowBranchTable* = object
    ## One pass's branch states (`BranchesTaken`): header line → state
    ## (`BranchState`'s ordinal: 0 unknown, 1 taken, 2 not taken), and header
    ## line → the arm's interior where the engine located it.
    table*: Table[int, int]
    extents*: Table[int, FlowBranchExtent]

  FlowWindowSpan* = object
    ## The function the window is on, as lines (`Location.functionFirst` /
    ## `functionLast`).
    functionFirst*: int
    functionLast*: int

  FlowStopPlace* = object
    ## Where the debugger stands, as far as `sameCallAsWindow` compares it.
    key*: string
      ## The function call (`Location.key`); "" where the engine names none.
    path*: string
    functionFirst*, functionLast*: int
      ## The function's lines, 0 where the engine knows none.
    rrTicks*: int
      ## 0 in a recording without ticks.
    line*: int

  FlowLayoutWindow* = object
    ## Everything a placement decision needs about one loaded flow window.
    ##
    ## `sourceLines` is the file's text, 0-indexed (`sourceLines[n - 1]` is
    ## source line `n`). It is an input rather than something this module fetches
    ## because who owns the source differs per consumer: the desktop reads
    ## Monaco's model, BlockTracer reads the artifact it is rendering, a review
    ## reads the revision under review.
    steps*: seq[FlowLayoutStep]
    loops*: seq[FlowLayoutLoop]
    sourceLines*: seq[string]
    tabSize*: int
    # -- What the window is, and the per-line facts the flow's line styling
    #    reads (`common/flow_line_rule`, by these names). --
    key*: string
      ## The engine's identity of the window's function call
      ## (`Location.key`): a new key is a new structure (lines, loops).
    path*: string
    highLevelPath*: string
    functionName*: string
    rrTicks*: int
      ## The debugger tick the window was computed for.
    location*: FlowWindowSpan
    branchesTaken*: seq[seq[FlowBranchTable]]
      ## Per loop, per pass: `branchesTaken[0][0]` is the window outside every
      ## loop.
    commentLines*: seq[int]
    relevantStepCount*: seq[int]
      ## The lines the engine reports as reached (the wire's name).
    positionStepCounts*: Table[int, seq[int]]
      ## Source line → the steps that ran it, in order.
    finished*: bool
      ## The engine finished computing the window (`FlowUpdate.finished`).

func lineText*(window: FlowLayoutWindow; line: int): string =
  ## The source text of `line`, or `""` when the window does not carry it.
  ##
  ## `""` rather than a raise: `ui/flow.nim:flowLineSourceText` returns the empty
  ## string for a line outside the model, and every caller here treats an unknown
  ## line as "no expression can be found in it", which routes the labels through
  ## `fallbackExpressionColumn`. A window loaded before its file is a real state,
  ## not an error.
  if line <= 0 or line > window.sourceLines.len:
    ""
  else:
    window.sourceLines[line - 1]

# ---------------------------------------------------------------------------
# A value's text, presented when it is first read
#   (Omniscience-Flow.md "A flow value is presented when it is drawn")
# ---------------------------------------------------------------------------

func deferred(v: FlowValueText): bool =
  ## Decoded but not presented in place yet: it has a tree and no text. A
  ## value built with its text (a test, a review overlay) is never presented.
  v.text.len == 0 and not v.value.isNil and v.value.kind != JNull

proc `==`*(a, b: FlowPresented): bool =
  ## A presentation is a cache of the value beside it, not part of it: two
  ## values are equal when their texts and trees are.
  true

func presentedNow(v: FlowValueText): tuple[text: string; truncated: bool; tooltip: string] =
  ## `v`'s presentation: the shared one, made now if no copy made it before.
  ## Its side effects are that cache and the work counter
  ## (`flowValuePresentations`), which the layout's pure functions may bump.
  {.cast(noSideEffect).}:
    let cell = v.presented
    if cell.isNil:
      result = presentFlowValue(v.value)
    else:
      if not cell.done:
        (cell.text, cell.truncated, cell.tooltip) = presentFlowValue(v.value)
        cell.done = true
      result = (cell.text, cell.truncated, cell.tooltip)

proc present*(v: var FlowValueText) =
  ## Present `v` in place if it is not yet: its text, whether it was cut, and
  ## its tooltip, cached on it (and shared with its copies).
  if v.deferred:
    (v.text, v.truncated, v.tooltip) = presentedNow(v)

func isPresented*(v: FlowValueText): bool =
  ## Whether `v`'s text exists yet, on it or on a copy: false until some
  ## reader draws a copy of it. A value with nothing recorded has nothing to
  ## present, and counts as presented.
  not v.deferred or (not v.presented.isNil and v.presented.done)

func textOf*(v: FlowValueText): string =
  ## `v`'s text at the flow budget. A value is presented once, by the first
  ## reader of any copy of it; every later read is the cache.
  if v.deferred: presentedNow(v).text else: v.text

func truncatedOf*(v: FlowValueText): bool =
  if v.deferred: presentedNow(v).truncated else: v.truncated

func tooltipOf*(v: FlowValueText): string =
  if v.deferred: presentedNow(v).tooltip else: v.tooltip

proc presentLines*(window: var FlowLayoutWindow; first, last: int): int =
  ## Present, in place, every value of the steps on source lines
  ## `first .. last`: the band a front-end is about to draw. Answers how many
  ## values it placed (0 when the band was placed before); a value a copy
  ## already presented is placed from the shared cache, not presented again.
  for i in 0 ..< window.steps.len:
    let line = window.steps[i].line
    if line < first or line > last:
      continue
    for j in 0 ..< window.steps[i].beforeValues.len:
      if window.steps[i].beforeValues[j].deferred:
        present(window.steps[i].beforeValues[j]); inc result
    for j in 0 ..< window.steps[i].afterValues.len:
      if window.steps[i].afterValues[j].deferred:
        present(window.steps[i].afterValues[j]); inc result
    if window.steps[i].beforeReturn.deferred:
      present(window.steps[i].beforeReturn); inc result
    if window.steps[i].afterReturn.deferred:
      present(window.steps[i].afterReturn); inc result

# ---------------------------------------------------------------------------
# 5. Per-line grouping
#    (from `ui/flow.nim:createFlowLines` / `makeFlowLine` /
#     `sortedFlowLinePositions`, and the backend's `positionStepCounts`)
# ---------------------------------------------------------------------------

type
  FlowLineSteps* = object
    ## Every step of the window that touched one source line.
    line*: int
    stepCounts*: seq[int]
      ## Indices into `FlowLayoutWindow.steps`, in increasing step order — which
      ## is execution order, because the backend's walker only moves forward.

func groupStepsByLine*(window: FlowLayoutWindow): seq[FlowLineSteps] =
  ## Group the window's steps by source line, lines ascending.
  ##
  ## This is `createFlowLines`' walk over `flow.positionStepCounts` with the
  ## `JsAssoc` iteration order — which is insertion order, i.e. whatever the
  ## deserialiser happened to do — replaced by a defined one.
  ## `sortedFlowLinePositions` existed in `ui/flow.nim` precisely because that
  ## order could not be relied on; here the sort is not a repair applied
  ## afterwards, it is the contract.
  ##
  ## Every step is grouped, including steps of lines the consumer will not draw.
  ## Filtering to a viewport is the renderer's decision and depends on how much
  ## of the file it shows — a static page shows all of it.
  ##
  ## ONE PASS, BY INDEX, READING ONLY `line`. The walk was `for step in
  ## window.steps` once per line and `for index, step in` again: on the JS
  ## backend each pass copies every step, values and all (`nimCopy`), so a
  ## window was copied lines × steps times — 1.9 s of a flow load's 13.3 s
  ## main-thread task in the Pascal sudoku scenario (Chrome trace).
  result = @[]
  var byLine = initTable[int, seq[int]]()
  var lines: seq[int] = @[]
  for index in 0 ..< window.steps.len:
    let line = window.steps[index].line
    if line <= 0:
      continue
    if not byLine.hasKey(line):
      lines.add(line)
      byLine[line] = @[]
    byLine[line].add(index)
  lines.sort(system.cmp[int])
  for line in lines:
    result.add(FlowLineSteps(line: line, stepCounts: byLine[line]))

# ---------------------------------------------------------------------------
# 6. Loop iteration windowing
#    (from `ui/flow.nim:positionRRTicksToStepCount`,
#     `activeLoopIterationStepCounts`, `firstLoopBodyStepForIteration`,
#     `getClosestIterationStepCount`, `maxLoopIteration`)
# ---------------------------------------------------------------------------

func maxIterationIndex*(loop: FlowLayoutLoop): int =
  ## Highest selectable iteration index, or -1 when the loop recorded none.
  ##
  ## Moved from `ui/flow.nim:maxLoopIteration`, including its preference for
  ## `loopIterationSteps` over `rrTicksForIterations`: the two agree in a
  ## well-formed window, and where they do not it is the step tables that decide
  ## what can actually be shown.
  ##
  ## Single definition on purpose — the counter's "of N", the arrows' clamp and
  ## their end-stop state must all agree, and in `ui/flow.nim` they each used to
  ## recompute it inline.
  if loop.iterationSteps.len > 0:
    loop.iterationSteps.len - 1
  else:
    loop.rrTicksForIterations.len - 1

func stepIndexForTicks*(ticks: openArray[int]; rrTicks: int;
                        stopLine = false): int =
  ## Which of a line's steps the debugger's `rrTicks` falls on or inside.
  ##
  ## `ticks[i]` is the trace tick of that line's i-th step, in execution order.
  ## Returns an index into `ticks`, or `NoStep` when the line has no steps.
  ##
  ## Moved from `ui/flow.nim:positionRRTicksToStepCount`, whose three cases are
  ## kept exactly: before the line's first step clamps to that first step, after
  ## its last clamps to the last, and otherwise it is the step whose interval
  ## contains the tick.
  ##
  ## `stopLine` says that the debugger stands on this very line. Then a step
  ## that has the tick is the one it stands on, not the visit before it:
  ## stopped on the check that ended a loop, the loop's line showed the last
  ## round's change, `i 2 => 3`, instead of the check's `3 => 4`. On any other
  ## line a step with the stop's tick is not known to have run. Native
  ## recordings give neighbouring steps one tick, and the last line of a loop's
  ## body can share its tick with the check that comes after it.
  ##
  ## Split from the window lookup on purpose. The desktop asks this question on
  ## every debugger move, against `JsAssoc` structures it already holds; giving
  ## it a signature that takes the ticks directly is what lets it delegate the
  ## *arithmetic* without rebuilding a window per call. A line with no steps in
  ## this window is ordinary rather than exceptional — the window covers one
  ## call, and callers ask about lines that are blank, never executed, or
  ## outside it. The original logged that at ERROR level, 79 times in one GUI
  ## run.
  if ticks.len == 0:
    return NoStep
  if stopLine:
    let own = ticks.find(rrTicks)
    if own >= 0:
      return own
  if rrTicks < ticks[0]:
    return 0
  if rrTicks > ticks[^1]:
    return ticks.len - 1
  for i in 0 ..< ticks.len:
    let next = ticks[min(i + 1, ticks.len - 1)]
    if rrTicks >= ticks[i] and rrTicks <= next:
      return i
  ticks.len - 1

func stepCountForTicks*(window: FlowLayoutWindow; line, rrTicks: int;
                        stopLine = false): int =
  ## `stepIndexForTicks`, resolved against a whole window: the index into
  ## `window.steps` of the step at `line` that `rrTicks` falls on or inside, or
  ## `NoStep`.
  var stepIndices: seq[int] = @[]
  var ticks: seq[int] = @[]
  for index, step in window.steps:
    if step.line == line:
      stepIndices.add(index)
      ticks.add(step.rrTicks)
  let chosen = stepIndexForTicks(ticks, rrTicks, stopLine)
  if chosen == NoStep:
    NoStep
  else:
    stepIndices[chosen]

func orderIterationSteps*(candidates: openArray[
                            tuple[stepCount: int, line: int]]): seq[int] =
  ## Deduplicate an iteration's steps and put them in reading order.
  ##
  ## The tail of `ui/flow.nim:activeLoopIterationStepCounts`: unique by step
  ## count, then sorted by source line with the step count as the tie-break, so
  ## a line executed twice within one pass keeps execution order and the pass as
  ## a whole reads top to bottom. That ordering is what makes the spec's
  ## per-iteration column a column rather than a bag.
  ##
  ## Split out with a primitive signature for the same reason as
  ## `stepIndexForTicks`: `ui/flow.nim` holds the two candidate lists already and
  ## delegates the ordering without building a window.
  var picked: seq[tuple[stepCount: int, line: int]] = @[]
  for candidate in candidates:
    var seen = false
    for existing in picked:
      if existing.stepCount == candidate.stepCount:
        seen = true
        break
    if not seen:
      picked.add(candidate)
  picked.sort(proc(a, b: tuple[stepCount: int, line: int]): int =
    if a.line == b.line:
      cmp(a.stepCount, b.stepCount)
    else:
      cmp(a.line, b.line))
  result = @[]
  for entry in picked:
    result.add(entry.stepCount)

func activeLoopBodyLineVisibility*(
    activeLoops: openArray[tuple[loopIndex, iteration, registeredLine: int]],
    steps: openArray[tuple[stepCount, loopIndex, iteration, line: int]]):
    tuple[activeStepCounts: seq[int], visibleLines: seq[int], hiddenLines: seq[int]] =
  ## Partition loop-body lines for the currently selected loop iteration(s)
  ## into lines hit on the active pass (`visibleLines`) vs lines executed in
  ## other passes and skipped on the active pass (`hiddenLines`), alongside the
  ## ordered `activeStepCounts` to render.
  ##
  ## Shared with `ui/flow.nim:renderActiveLoopIterationValues` so stale inline
  ## value chips from earlier iterations are hidden on skipped loop-body lines
  ## and restored when a later pass executes them.
  var candidates: seq[tuple[stepCount: int, line: int]] = @[]
  var activeLines: seq[int] = @[]
  var allBodyLines: seq[int] = @[]
  for st in steps:
    for active in activeLoops:
      if st.loopIndex == active.loopIndex:
        if st.line != active.registeredLine and st.line notin allBodyLines:
          allBodyLines.add(st.line)
        if st.iteration == active.iteration:
          candidates.add((stepCount: st.stepCount, line: st.line))
          if st.line notin activeLines:
            activeLines.add(st.line)
        break
  var hidden: seq[int] = @[]
  for line in allBodyLines:
    if line notin activeLines:
      hidden.add(line)
  (
    activeStepCounts: orderIterationSteps(candidates),
    visibleLines: activeLines,
    hiddenLines: hidden,
  )

func firstBodyStepIn*(entries: openArray[tuple[line: int, stepCount: int]];
                      first, last, stepCountLimit: int): int =
  ## The lowest-numbered body line's step among `entries`, or `NoStep`.
  ##
  ## The core of `ui/flow.nim:firstLoopBodyStepForIteration`: strictly after the
  ## loop header (`> first`) and not past the body's end (`<= last`), so the
  ## header is excluded and the closing line is not. `stepCountLimit` is the
  ## number of steps in the window — the original's `validFlowStepCount` bound.
  ##
  ## Ties go to the earliest entry, matching the original's `if line <
  ## selectedLine` (strictly less), which keeps the first table entry for a line
  ## rather than the last.
  var selectedLine = int.high
  result = NoStep
  for entry in entries:
    if entry.line > first and entry.line <= last and
       entry.stepCount >= 0 and entry.stepCount < stepCountLimit:
      if entry.line < selectedLine:
        selectedLine = entry.line
        result = entry.stepCount

func iterationStepCounts*(window: FlowLayoutWindow;
                          loopIndex, iteration: int): seq[int] =
  ## Every step of `loopIndex`'s `iteration`, in source-line order.
  ##
  ## Moved from `ui/flow.nim:activeLoopIterationStepCounts`, both of its
  ## sources and its ordering intact:
  ##
  ##   * the iteration's own line→step table, which is what the backend built
  ##     for exactly this question, and
  ##   * a scan of the loop's `stepCounts` for steps tagged with this
  ##     iteration, which catches steps the table does not name.
  ##
  ## Deduplicated, then sorted by source line with the step index as the
  ## tie-break — so a line executed twice in one iteration keeps execution
  ## order, and the iteration as a whole reads top to bottom. That is what makes
  ## the spec's per-iteration column a column rather than a bag.
  result = @[]
  if loopIndex < 0 or loopIndex >= window.loops.len:
    return

  let loop = window.loops[loopIndex]
  var candidates: seq[tuple[stepCount: int, line: int]] = @[]

  if iteration >= 0 and iteration < loop.iterationSteps.len:
    for entry in loop.iterationSteps[iteration]:
      if entry.stepCount >= 0 and entry.stepCount < window.steps.len:
        candidates.add((stepCount: entry.stepCount,
                        line: window.steps[entry.stepCount].line))

  for stepCount in loop.stepCounts:
    if stepCount < 0 or stepCount >= window.steps.len:
      continue
    let step = window.steps[stepCount]
    if step.loopIndex == loopIndex and step.iteration == iteration:
      candidates.add((stepCount: stepCount, line: step.line))

  result = orderIterationSteps(candidates)

func iterationStepAt*(window: FlowLayoutWindow;
                      loopIndex, iteration, line: int): int =
  ## The step of `loopIndex`'s `iteration` that sits on `line`, or `NoStep`.
  ##
  ## Moved from `ui/flow.nim:loopIterationStepAt`. Used with `loop.first` it is
  ## "the loop header on this pass", which is what the loop control jumps to
  ## when the pass recorded no body statement.
  if loopIndex < 0 or loopIndex >= window.loops.len:
    return NoStep
  let loop = window.loops[loopIndex]
  if iteration < 0 or iteration >= loop.iterationSteps.len:
    return NoStep
  for entry in loop.iterationSteps[iteration]:
    if entry.line == line:
      if entry.stepCount >= 0 and entry.stepCount < window.steps.len:
        return entry.stepCount
      return NoStep
  NoStep

func passStepForLine*(window: FlowLayoutWindow;
                      loopIndex, iteration, line, intervalStep: int): int =
  ## The step whose values stand beside `line` while pass `iteration` of loop
  ## `loopIndex` is selected, given `intervalStep`, the step the line's own
  ## tick search chose (`stepIndexForTicks`).
  ##
  ## The pass's own step when the pass ran the line. When it did not, and the
  ## line is one of THIS loop's lines (the interval step is this loop's),
  ## `NoStep`: the pass has no value for the line, and the interval step is a
  ## step of ANOTHER pass, usually the previous one. Showing it put a wrong
  ## value beside the code, where the rule is "not available, never wrong"
  ## (Omniscience-Flow.md, "A loop line the selected pass did not run"): a
  ## line after a `continue`, an arm the pass did not take, a pass the walker
  ## split. A line outside the loop keeps its interval step, and so does a
  ## selection that names no pass of the window.
  if loopIndex < 0 or loopIndex >= window.loops.len:
    return intervalStep
  if iteration < 0 or iteration >= window.loops[loopIndex].iterationSteps.len:
    return intervalStep
  let own = window.iterationStepAt(loopIndex, iteration, line)
  if own != NoStep:
    return own
  if intervalStep >= 0 and intervalStep < window.steps.len and
     window.steps[intervalStep].loopIndex == loopIndex:
    # A step of this very pass on a line no table of the loop names: the
    # check that ended an inner loop, which the replay server gives to the
    # round it ran in without entering it in a table. It is this pass's
    # value; `beforeItsLoopEnded` holds it back until the debugger has
    # passed it.
    if window.steps[intervalStep].iteration == iteration and
       window.steps[intervalStep].line == line:
      return intervalStep
    return NoStep
  intervalStep

func sameCallAsWindow*(window: FlowLayoutWindow;
                       previous, next: FlowStopPlace): bool =
  ## Whether `next` is a stop in the function call `window` was loaded for at
  ## `previous`, so that the window can stay and only its selection moves.
  ##
  ## Different keys are different calls: two calls of one function share their
  ## lines, and a caller's ticks span every call it makes. An equal key proves
  ## less, since the emulator's is only the call's depth, so the function's
  ## lines are compared too, if they are known for both. Known for one of them
  ## only, these are two functions (a script's top level has no lines), unless
  ## the engine gave both one key: a top level that stands on the `def` line of
  ## a function reports that function's lines. What is left goes by the ticks
  ## or the lines the window covers.
  if previous.path != next.path:
    return false
  let keyed = previous.key.len > 0 and next.key.len > 0
  if keyed and previous.key != next.key:
    return false
  if previous.functionFirst > 0 and next.functionFirst > 0:
    return previous.functionFirst == next.functionFirst and
           previous.functionLast == next.functionLast
  if not keyed and (previous.functionFirst > 0 or next.functionFirst > 0):
    return false
  if window.steps.len == 0:
    return false
  let at = if next.rrTicks != 0: next.rrTicks else: next.line
  var first = high(int)
  var last = low(int)
  for step in window.steps:
    let covered = if next.rrTicks != 0: step.rrTicks else: step.line
    first = min(first, covered)
    last = max(last, covered)
  at in first .. last

func tickInSelectedEnclosingPasses(window: FlowLayoutWindow;
                                   loopIndex, ticks: int;
                                   selectedPass: openArray[int]): bool =
  ## Whether trace tick `ticks` lies in the selected pass of every loop that
  ## encloses loop `loopIndex` (see `inSelectedEnclosingPasses`).
  let inner = window.loops[loopIndex]
  for k, outer in window.loops:
    if k == loopIndex or k >= selectedPass.len or
       outer.first > inner.first or inner.last > outer.last or
       (outer.first == inner.first and outer.last == inner.last):
      continue
    let pass = selectedPass[k]
    if pass < 0 or pass >= outer.rrTicksForIterations.len:
      continue
    if Tick(ticks) < outer.rrTicksForIterations[pass]:
      return false
    if pass + 1 < outer.rrTicksForIterations.len and
       Tick(ticks) >= outer.rrTicksForIterations[pass + 1]:
      return false
  true

func inSelectedEnclosingPasses*(window: FlowLayoutWindow; loopIndex, step: int;
                                selectedPass: openArray[int]): bool =
  ## Whether `step`, chosen through a pass of loop `loopIndex`, lies within
  ## the selected pass of every loop that encloses that loop (by source
  ## lines). `selectedPass[k]` is loop `k`'s selected pass, or a negative
  ## number when it has none.
  ##
  ## A nested loop that did not run in the selected pass of an enclosing loop
  ## still has passes of its own, from earlier passes of the enclosing loop,
  ## and its own selection is the last of them begun before the debugger's
  ## position. Its step is then another pass's value; the line shows nothing
  ## instead (Omniscience-Flow.md, "A loop line the selected pass did not
  ## run"). A pass spans `[rrTicksForIterations[i], rrTicksForIterations[i+1])`,
  ## the last to the end of the loop.
  if loopIndex < 0 or loopIndex >= window.loops.len or
     step < 0 or step >= window.steps.len:
    return true
  window.tickInSelectedEnclosingPasses(
    loopIndex, window.steps[step].rrTicks, selectedPass)

func shownPass*(window: FlowLayoutWindow; loopIndex: int;
                selectedPass: openArray[int]): int =
  ## The pass of loop `loopIndex` whose values the editor shows:
  ## `selectedPass[loopIndex]`, or `NoPass` when that pass did not run within
  ## the selected pass of every loop around it. A nested loop that the
  ## selected outer pass skipped keeps the last pass of an EARLIER outer pass
  ## as its own selection; its lines show nothing instead of that pass's
  ## values (`inSelectedEnclosingPasses` is the same rule for one step).
  if loopIndex < 0 or loopIndex >= window.loops.len or
     loopIndex >= selectedPass.len:
    return NoPass
  let pass = selectedPass[loopIndex]
  if pass < 0 or pass >= window.loops[loopIndex].rrTicksForIterations.len:
    return NoPass
  let began = int(window.loops[loopIndex].rrTicksForIterations[pass])
  if window.tickInSelectedEnclosingPasses(loopIndex, began, selectedPass):
    pass
  else:
    NoPass

func selectionWithPass*(window: FlowLayoutWindow; loopIndex, pass: int;
                        selectedPass: openArray[int]): seq[int] =
  ## `selectedPass` once the user has chosen pass `pass` of loop `loopIndex`:
  ## every loop around it moves to the pass the chosen one ran in.
  ##
  ## A nested loop's passes are numbered through all passes of the loops
  ## around it, so its control reaches passes of other outer passes. Without
  ## moving those loops along, `shownPass` finds the chosen pass outside the
  ## selected outer one, and its lines show nothing until the debugger has
  ## arrived there. A pass the window does not have changes nothing.
  result = @selectedPass
  if loopIndex < 0 or loopIndex >= window.loops.len or
     loopIndex >= result.len or
     pass < 0 or pass >= window.loops[loopIndex].rrTicksForIterations.len:
    return
  result[loopIndex] = pass
  let inner = window.loops[loopIndex]
  for k, outer in window.loops:
    if k == loopIndex or k >= result.len or
       outer.first > inner.first or inner.last > outer.last or
       (outer.first == inner.first and outer.last == inner.last):
      continue
    for outerPass, began in outer.rrTicksForIterations:
      if began <= inner.rrTicksForIterations[pass]:
        result[k] = outerPass

func loopControlStep*(window: FlowLayoutWindow; loopIndex, pass: int): int =
  ## The step a loop's control is built from while pass `pass` is selected:
  ## the pass's own step on the loop's registered line, else the last one an
  ## earlier pass has there, else the first there is, else `NoStep`.
  ##
  ## Not the line's tick search: once the debugger has left the loop, that
  ## search lands on the check that ended it, which belongs to no pass of
  ## this loop (`beforeItsLoopEnded`), and the loop was left without its
  ## control and its body without values.
  if loopIndex < 0 or loopIndex >= window.loops.len:
    return NoStep
  let line = window.loops[loopIndex].registeredLine
  result = window.iterationStepAt(loopIndex, pass, line)
  if result != NoStep:
    return
  var bestPass = -1
  for stepCount, step in window.steps:
    if step.loopIndex != loopIndex or step.line != line:
      continue
    if result == NoStep or (step.iteration <= pass and step.iteration > bestPass):
      result = stepCount
      bestPass = step.iteration

func innermostLoopAt*(window: FlowLayoutWindow; line: int): int =
  ## The narrowest loop that has `line` among its lines, or `-1`. Reads the
  ## loops in place: a `let` of one copies all its steps on the JS backend.
  result = -1
  var narrowest = high(int)
  for k in 1 ..< window.loops.len:
    let first = window.loops[k].first
    let last = window.loops[k].last
    if first > 0 and first <= line and line <= last and last - first < narrowest:
      narrowest = last - first
      result = k

func linesOfSeveralLoops*(window: FlowLayoutWindow): seq[int] =
  ## The lines of a loop that also have a step which is not that loop's:
  ## every line of a header over several lines that the check which ended the
  ## loop reached (`beforeItsLoopEnded`), and two loops written on one line.
  ## No single loop's pass decides what stands beside such a line.
  var innermost: Table[int, int]
  for k in 0 ..< window.steps.len:
    let line = window.steps[k].line
    if line notin innermost:
      innermost[line] = window.innermostLoopAt(line)
    if innermost[line] > 0 and innermost[line] != window.steps[k].loopIndex and
       line notin result:
      result.add line

func beforeItsLoopEnded*(window: FlowLayoutWindow; stepCount, stopTicks: int): bool =
  ## Whether step `stepCount` must not be shown yet with the debugger at
  ## `stopTicks`: it is the check that ended a loop, and the debugger has not
  ## passed it.
  ##
  ## The replay server takes that check out of the loop: it is no round of
  ## the loop, so its steps belong to the round of the loop around it, or to
  ## no loop. It is then the one step that lies on a line of a loop it does
  ## not belong to, after that loop first began. A reader that
  ## shows a step regardless of where the debugger is (the tick search clamps
  ## a position before a line's first step to that step; the values outside
  ## every loop and an enclosing round's values are shown for the whole
  ## window) would otherwise show the check while the debugger is still
  ## inside the loop, or before it.
  if stepCount < 0 or stepCount >= window.steps.len:
    return false
  let step = window.steps[stepCount]
  if step.rrTicks <= stopTicks:
    return false
  let innermost = window.innermostLoopAt(step.line)
  innermost > 0 and innermost != step.loopIndex and
    window.loops[innermost].rrTicksForIterations.len > 0 and
    Tick(step.rrTicks) >= window.loops[innermost].rrTicksForIterations[0]

func firstBodyStepForIteration*(window: FlowLayoutWindow;
                                loopIndex, iteration: int): int =
  ## The first statement *inside* the loop body on this pass, or `NoStep`.
  ##
  ## Moved from `ui/flow.nim:firstLoopBodyStepForIteration`. Selecting an
  ## iteration is a navigation, and what the reader must end up looking at is
  ## the iteration's code rather than the `for` header they were already on —
  ## `Omniscience-Flow.md` lists `NoirSpaceShip.SimpleLoopIterationJump`
  ## ("Enter iteration number, verify cursor") among its implemented tests.
  ##
  ## Strictly `> loop.first` and `<= loop.last`, so the header is excluded and
  ## the closing line is not. Falls back to the header when the pass recorded no
  ## body statement at all — an empty body, or a recorder that only emits the
  ## header, is the one case where the header *is* where the iteration exists.
  if loopIndex < 0 or loopIndex >= window.loops.len:
    return NoStep
  let loop = window.loops[loopIndex]
  if iteration < 0 or iteration >= loop.iterationSteps.len:
    return NoStep

  let selected = firstBodyStepIn(
    loop.iterationSteps[iteration], loop.first, loop.last, window.steps.len)
  if selected == NoStep:
    return iterationStepAt(window, loopIndex, iteration, loop.first)
  selected

func closestIterationStepCount*(loop: FlowLayoutLoop; stepCount: int): int =
  ## `stepCount` clamped into the loop's recorded span.
  ##
  ## Moved verbatim from `ui/flow.nim:getClosestIterationStepCount` (called from
  ## `ui/editor.nim`). Returns `NoStep` for a loop with no steps, where the
  ## original indexed `stepCounts[0]` and raised.
  if loop.stepCounts.len == 0:
    return NoStep
  let first = loop.stepCounts[0]
  let last = loop.stepCounts[^1]
  if first < stepCount and stepCount < last:
    stepCount
  elif stepCount <= first:
    first
  else:
    last

func activeIteration*(loop: FlowLayoutLoop; locationTicks: int): int =
  ## Which pass through `loop` the debugger is currently inside.
  ##
  ## The containing-interval search of `flow_loop_math.activeIterationForTicks`,
  ## named against a loop so a consumer never has to know that
  ## `rrTicksForIterations` holds interval *starts* rather than positions the
  ## debugger stops on. That misunderstanding was issue #593.
  activeIterationForTicks(loop.rrTicksForIterations, locationTicks)

# ---------------------------------------------------------------------------
# 7. Legend columns and expression columns
#    (spec: "Legend Columns", "Parallel Columns Overlay";
#     from `ui/flow.nim:calculatePositionMaxWidth` + `realignPositionWidths`)
# ---------------------------------------------------------------------------

type
  FlowColumnShare* = object
    ## One variable's share of one line's value row inside a loop.
    expression*: string
    expressionChars*: int
      ## The heading's character budget — `max(len(expression), 3)`.
    valueChars*: int
      ## The cell's character budget — `len(rendered value)` clamped to `[3, 7]`.
    legendShare*: float
      ## Percent of the legend row this heading occupies.
    valueShare*: float
      ## Percent of the value row this cell occupies.

  FlowIterationColumns* = object
    ## One iteration's cell of the parallel band at one source line.
    ##
    ## The spec's "Advanced Loop Visualization": *"a single line in the code may
    ## be traversed multiple times during a single execution, so we need to group
    ## the labels into columns (each column representing one repeating of the
    ## loop)"*. This is one such column.
    iteration*: int
    maxValueChars*: int
      ## The widest this iteration's value row got across the steps that landed
      ## on this line. `valueShare` is a percentage of it.
    valueGapShare*: float
      ## Percent of the value row one inter-cell gap occupies — `100 /
      ## maxValueChars`, i.e. one character.
    columns*: seq[FlowColumnShare]

  FlowPositionColumns* = object
    ## Every iteration's column for one source line inside one loop.
    line*: int
    loopIndex*: int
    expressionChars*: int
      ## The legend row's total character budget, which every `legendShare` is a
      ## percentage of. Taken from the FIRST step seen at this line, matching
      ## `calculatePositionMaxWidth`'s `if loopPosition.expressionsChars == 0`:
      ## the heading row is written once and the iterations align to it, so a
      ## later step that captured more variables must not silently re-flow the
      ## headings the reader has already read.
    legendGapShare*: float
      ## Percent of the legend row one inter-heading gap occupies.
    maxPositionValueChars*: int
      ## The widest value row over all of this line's iterations. What a
      ## renderer multiplies by its character advance to get a default column
      ## width — `ui/flow.nim` called that `defaultIterationWidth` and did the
      ## multiplication by `pixelsPerSymbol` in the same proc, which is exactly
      ## the pixel that does not belong here.
    iterations*: seq[FlowIterationColumns]

  FlowLoopColumnPlan* = object
    ## The parallel band of one loop: its legend, and its lines' columns.
    loopIndex*: int
    legendChars*: int
      ## The legend's character budget for the whole loop — the widest
      ## `expressionChars` over its lines. `ui/flow.nim` kept this as
      ## `LoopState.legendWidth`, already multiplied into pixels.
    legend*: seq[string]
      ## The column headings, in the order they are drawn. The spec's "Legend
      ## Columns — variable names as column headers"; taken from the same first
      ## step `expressionChars` is.
    positions*: seq[FlowPositionColumns]

func valueBudgetChars*(valueText: string): int =
  ## A value cell's character budget.
  ##
  ## From `ui/flow.nim:calculatePositionMaxWidth`. The upper clamp is the
  ## interesting half: a loop draws every pass side by side, so one long value
  ## on one pass must not set the width of the entire band. A renderer truncates
  ## or ellipsises past this; the number is not a claim that the text fits.
  result = valueText.len
  if result < MinValueChars:
    result = MinValueChars
  if result > MaxValueChars:
    result = MaxValueChars

func expressionBudgetChars*(expression: string): int =
  ## A legend heading's character budget. From the same proc.
  max(expression.len, MinExpressionChars)

func computeLoopColumnPlan*(window: FlowLayoutWindow; loopIndex: int):
    FlowLoopColumnPlan =
  ## The parallel-column plan for one loop of the window.
  ##
  ## Transcribed from `ui/flow.nim:calculatePositionMaxWidth` (accumulation) and
  ## `realignPositionWidths` (the percentages), which between them are the whole
  ## of the spec's "Expression Columns" and "Legend Columns". Everything those
  ## two procs did in characters and percentages is here; the two places they
  ## multiplied by `pixelsPerSymbol` are not, and are the renderer's.
  ##
  ## **Neither original proc had a call site.** `calculatePositionMaxWidth` was
  ## defined at `ui/flow.nim:2150` and `realignPositionWidths` at 2210, and
  ## nothing in the tree called either. They were also the only writers of
  ## `LoopState.positions`, so `makeLegend` — which *is* called — indexes an
  ## empty map and dereferences the `undefined` it gets back. The desktop's loop
  ## legend does not render at all; it is not merely laid out at `0%`. That
  ## defect is deliberately NOT fixed by this extraction — a refactor must not
  ## change what the desktop draws — and is recorded in
  ## `Omniscience-Flow.md` and in `ui/flow.nim` where the procs used to be.
  ##
  ## The practical consequence for this extraction is that these percentages are
  ## reaching a renderer for the first time, and the first renderer to draw them
  ## will be BlockTracer's rather than the desktop's.
  result = FlowLoopColumnPlan(
    loopIndex: loopIndex, legendChars: 0, legend: @[], positions: @[])
  if loopIndex < 0 or loopIndex >= window.loops.len:
    return

  # The lines this loop touched, ascending — `calculatePositionMaxWidth` was
  # called per step and keyed `loopState.positions` by `step.position`.
  var lines: seq[int] = @[]
  for step in window.steps:
    if step.loopIndex != loopIndex or step.line <= 0:
      continue
    var seen = false
    for line in lines:
      if line == step.line:
        seen = true
        break
    if not seen:
      lines.add(step.line)
  lines.sort(system.cmp[int])

  for line in lines:
    var position = FlowPositionColumns(
      line: line, loopIndex: loopIndex, expressionChars: 0,
      legendGapShare: 0.0, maxPositionValueChars: 0, iterations: @[])
    var legendForLine: seq[string] = @[]

    for step in window.steps:
      if step.loopIndex != loopIndex or step.line != line:
        continue

      var iterIndex = -1
      for i, entry in position.iterations:
        if entry.iteration == step.iteration:
          iterIndex = i
          break
      if iterIndex < 0:
        position.iterations.add(FlowIterationColumns(
          iteration: step.iteration, maxValueChars: 0,
          valueGapShare: 0.0, columns: @[]))
        iterIndex = position.iterations.high

      var stepValueChars = 0
      var stepExpressionChars = 0
      for value in step.beforeValues:
        let expressionChars = expressionBudgetChars(value.expression)
        let valueChars = valueBudgetChars(textOf(value))
        var known = false
        for column in position.iterations[iterIndex].columns:
          if column.expression == value.expression:
            known = true
            break
        if not known:
          position.iterations[iterIndex].columns.add(FlowColumnShare(
            expression: value.expression,
            expressionChars: expressionChars,
            valueChars: valueChars,
            legendShare: 0.0,
            valueShare: 0.0))
        stepExpressionChars += expressionChars + 1
        stepValueChars += valueChars + 1
      # One trailing separator too many was added inside the loop.
      stepExpressionChars -= 1
      stepValueChars -= 1

      if position.expressionChars == 0 and stepExpressionChars > 0:
        position.expressionChars = stepExpressionChars
        position.legendGapShare = 100.0 / float(stepExpressionChars)
        for value in step.beforeValues:
          legendForLine.add(value.expression)

      if stepValueChars > position.iterations[iterIndex].maxValueChars:
        position.iterations[iterIndex].maxValueChars = stepValueChars
      if stepValueChars > position.maxPositionValueChars:
        position.maxPositionValueChars = stepValueChars

    # `realignPositionWidths`, per iteration.
    for i in 0 ..< position.iterations.len:
      let maxValueChars = position.iterations[i].maxValueChars
      if maxValueChars > 0:
        position.iterations[i].valueGapShare = 100.0 / float(maxValueChars)
      for j in 0 ..< position.iterations[i].columns.len:
        if maxValueChars > 0:
          position.iterations[i].columns[j].valueShare =
            float(position.iterations[i].columns[j].valueChars) * 100.0 /
              float(maxValueChars)
        if position.expressionChars > 0:
          position.iterations[i].columns[j].legendShare =
            float(position.iterations[i].columns[j].expressionChars) * 100.0 /
              float(position.expressionChars)

    position.iterations.sort(proc(a, b: FlowIterationColumns): int =
      cmp(a.iteration, b.iteration))

    if position.expressionChars > result.legendChars:
      result.legendChars = position.expressionChars
      result.legend = legendForLine
    result.positions.add(position)

func legendColumns*(plan: FlowLoopColumnPlan; line: int): seq[string] =
  ## The column headings drawn above `line`'s band, in order.
  ##
  ## Empty when the line carries no loop columns, which is the honest answer:
  ## the reader is looking at a line the loop never reached on any pass.
  for position in plan.positions:
    if position.line == line and position.iterations.len > 0:
      for column in position.iterations[0].columns:
        result.add(column.expression)
      return
  @[]

# ---------------------------------------------------------------------------
# 8. The composed layout — what a renderer consumes
# ---------------------------------------------------------------------------

type
  FlowLabel* = object
    ## One inline label: a variable, at a place, in a mode.
    ##
    ## Everything the spec's three renderings need and nothing more. The label
    ## text itself is the renderer's — `[x=10]`, `x: 10 → 20` and a two-cell
    ## table row are the same label in three surfaces, and picking the brackets
    ## here would be picking one of them.
    expression*: string
    beforeText*: string
    afterText*: string
    mode*: FlowValueMode
    sourceColumn*: int
      ## 0-based column of the expression in its source line.
    anchorColumn*: int
      ## 1-based column the label attaches at — `inlineLabelAnchorColumn`.
    slot*: int
      ## The label's ordinal in its line's left-to-right run. A renderer with no
      ## column geometry at all (a `<table>`, a list) uses this and ignores the
      ## two columns above.
    stepCount*: int
    loopIndex*: int
    iteration*: int

  FlowLineLayout* = object
    ## One source line's labels, and how the line sits.
    line*: int
    indentLevel*: int
    loopIndex*: int
      ## The loop the labels belong to; 0 for a line outside any real loop,
      ## matching the backend's placeholder `loops[0]`.
    iteration*: int
    labels*: seq[FlowLabel]

  FlowLayout* = object
    ## "These labels, at these line/column slots, in this order."
    ##
    ## The whole output of this module, and the whole input a renderer needs to
    ## draw omniscience. No pixel, no unit, no class, no node.
    lines*: seq[FlowLineLayout]
    loopPlans*: seq[FlowLoopColumnPlan]
    activeIterations*: seq[tuple[loopIndex: int, iteration: int]]
      ## Which pass each real loop is showing. Derived from the debugger's tick,
      ## so a consumer that only wants "what is on screen now" reads this rather
      ## than re-deriving it and disagreeing with the loop control (#593).

func labelsForStep*(window: FlowLayoutWindow; stepIndex: int): seq[FlowLabel] =
  ## Every label one step contributes, left to right.
  ##
  ## The composition `ui/flow.nim` performs across `prepareFlowLineVariables`
  ## (place), `sortVariablesPositions` (order) and `flowSimpleValue` (mode), with
  ## the DOM construction removed.
  result = @[]
  if stepIndex < 0 or stepIndex >= window.steps.len:
    return
  let step = window.steps[stepIndex]

  var beforeNames: seq[string] = @[]
  for value in step.beforeValues:
    beforeNames.add(value.expression)
  var afterNames: seq[string] = @[]
  for value in step.afterValues:
    afterNames.add(value.expression)

  let placed = assignExpressionColumns(
    window.lineText(step.line), step.exprOrder, beforeNames, afterNames)
  let ordered = orderExpressionsByColumn(placed, ascending = true)

  for slot, entry in ordered:
    var beforeText = ""
    var hasBefore = false
    for value in step.beforeValues:
      if value.expression == entry.expression:
        beforeText = textOf(value)
        hasBefore = true
        break
    var afterText = ""
    var hasAfter = false
    for value in step.afterValues:
      if value.expression == entry.expression:
        afterText = textOf(value)
        hasAfter = true
        break

    result.add(FlowLabel(
      expression: entry.expression,
      beforeText: beforeText,
      afterText: afterText,
      mode: resolveFlowValueModeForText(
        beforeText, afterText, hasBefore, hasAfter),
      sourceColumn: entry.column,
      anchorColumn: inlineLabelAnchorColumn(
        entry.column, entry.expression.len),
      slot: slot,
      stepCount: step.stepCount,
      loopIndex: step.loopIndex,
      iteration: step.iteration))

func computeFlowLayout*(window: FlowLayoutWindow;
                        locationTicks: int = 0;
                        selectedIterations: openArray[
                          tuple[loopIndex: int, iteration: int]] = []):
    FlowLayout =
  ## The whole placement of one flow window, for one debugger position.
  ##
  ## `selectedIterations` overrides the pass a given loop shows — the loop
  ## slider's state. A loop not named there shows the pass the debugger is
  ## inside, derived from `locationTicks`; that default is the thing #593 got
  ## wrong by defaulting to iteration 0 instead.
  ##
  ## A line inside a loop contributes the labels of its **selected pass only**.
  ## That is the desktop's inline behaviour and the spec's ("Slider allows
  ## iteration navigation; only one iteration shown at a time"). A consumer that
  ## wants every pass at once — the spec's proposed enhancement — reads
  ## `loopPlans` and `iterationStepCounts` instead, which is why both are
  ## exposed rather than folded in here.
  result = FlowLayout(lines: @[], loopPlans: @[], activeIterations: @[])

  # Which pass each real loop is on. Index 0 is the backend's placeholder
  # `Loop::default()` and is never a real loop — `pickFocusedLoop` and
  # `createLoopStates` skip it for the same reason.
  var chosen: seq[tuple[loopIndex: int, iteration: int]] = @[]
  for loopIndex in 1 ..< window.loops.len:
    var iteration = activeIteration(window.loops[loopIndex], locationTicks)
    for entry in selectedIterations:
      if entry.loopIndex == loopIndex:
        iteration = entry.iteration
        break
    let maxIteration = maxIterationIndex(window.loops[loopIndex])
    if maxIteration < 0:
      iteration = FirstIterationIndex
    elif iteration < FirstIterationIndex:
      iteration = FirstIterationIndex
    elif iteration > maxIteration:
      iteration = maxIteration
    chosen.add((loopIndex: loopIndex, iteration: iteration))
    result.loopPlans.add(computeLoopColumnPlan(window, loopIndex))
  result.activeIterations = chosen

  func selectedFor(loopIndex: int): int =
    for entry in chosen:
      if entry.loopIndex == loopIndex:
        return entry.iteration
    FirstIterationIndex

  for group in groupStepsByLine(window):
    var layout = FlowLineLayout(
      line: group.line,
      indentLevel: sourceIndentLevel(
        window.lineText(group.line),
        if window.tabSize > 0: window.tabSize else: 4),
      loopIndex: 0,
      iteration: FirstIterationIndex,
      labels: @[])

    for stepIndex in group.stepCounts:
      let step = window.steps[stepIndex]
      if window.beforeItsLoopEnded(stepIndex, locationTicks):
        continue
      if step.loopIndex > 0 and step.loopIndex < window.loops.len:
        if step.iteration != selectedFor(step.loopIndex):
          continue
      layout.loopIndex = step.loopIndex
      layout.iteration = step.iteration
      for label in labelsForStep(window, stepIndex):
        layout.labels.add(label)

    result.lines.add(layout)

# ---------------------------------------------------------------------------
# 9. Display modes & Zoomable Loop-Iteration Timeline
#    (Parallel Columns + Legends, Multiline Under-Variables, Token-Level
#     Inline Inlays, and Focus-Driven Zoomable Loop Timeline)
# ---------------------------------------------------------------------------

type
  FlowDisplayMode* = enum
    ## The four Omniscience inline variable visualization modes.
    fdmParallel
    fdmMultiline
    fdmInline
    fdmLoopTimeline

  FlowValueDisplayFilter* = enum
    ## Which side(s) of a recorded step value the user asked to display.
    fvdfBefore
    fvdfAfter
    fvdfBeforeAndAfter

  FlowExprValueInput* = object
    ## One recorded variable/expression value on a source line.
    name*: string
    beforeText*: string
    afterText*: string
    hasBefore*: bool
    hasAfter*: bool
    tooltip*: string

  FlowFormattedValue* = object
    ## Formatted value payload after applying `FlowValueDisplayFilter` and
    ## truncation (`maxValueChars`).
    displayText*: string
    beforeDisplay*: string
    afterDisplay*: string
    fullText*: string
    mode*: FlowValueMode
    changed*: bool
    truncated*: bool

  FlowParallelLineInput* = object
    ## Input line for `computeParallelColumnGrid`.
    line*: int
    sourceText*: string
    values*: seq[FlowExprValueInput]

  FlowParallelLegendCol* = object
    ## One header column in the Parallel Columns legend strip.
    name*: string
    charWidth*: int
    sharePercent*: float

  FlowParallelCell* = object
    ## One grid cell aligned under its `FlowParallelLegendCol`.
    present*: bool
    name*: string
    displayText*: string
    beforeText*: string
    afterText*: string
    fullText*: string
    mode*: FlowValueMode
    changed*: bool
    truncated*: bool

  FlowParallelRowLayout* = object
    ## One source line's row in the Parallel Columns overlay.
    line*: int
    indentLevel*: int
    cells*: seq[FlowParallelCell]

  FlowParallelGridPlan* = object
    ## Complete aligned Parallel Columns table (legend + rows).
    legend*: seq[FlowParallelLegendCol]
    rows*: seq[FlowParallelRowLayout]
    totalChars*: int

  FlowMultilineAnnotation* = object
    ## One between-lines annotation placed on its OWN separate sub-line
    ## (`rowIndex = 0, 1, ..., K - 1`) with its initial cell directly beneath
    ## its source identifier (`pillX == anchorX`).
    rowIndex*: int
      ## 0-based sub-line index directly below the source line (1 variable per line).
    name*: string
    value*: string
    beforeText*: string
    afterText*: string
    fullValue*: string
    mode*: FlowValueMode
    changed*: bool
    truncated*: bool
    targetCol*: int
      ## 0-based character offset in `sourceLine` (or fallback column).
    foundInSource*: bool
    anchorX*: float
      ## Exact horizontal pixel coordinate of `targetCol`.
    pillX*: float
      ## Horizontal pixel left edge of the initial cell (equals `anchorX`,
      ## directly below the variable, since each variable has its own sub-line).
    pillWidth*: float
      ## Width budget of the initial cell in pixels.
    needsConnector*: bool
      ## True when a vertical guide tick links the initial cell directly up to
      ## the identifier in the source line above.

  FlowInlineInlay* = object
    ## One true token-level inline inlay embedded directly beside its
    ## identifier inside the source line.
    name*: string
    displayText*: string
    beforeText*: string
    afterText*: string
    fullText*: string
    mode*: FlowValueMode
    changed*: bool
    truncated*: bool
    tokenStartCol*: int
      ## 0-based start offset of the identifier in `sourceLine`.
    insertCol*: int
      ## 0-based insertion offset right after the identifier token.
    anchorColumn*: int
      ## 1-based Monaco-compatible column (`inlineLabelAnchorColumn`).
    foundInSource*: bool

  TimelineTier* = enum
    ## Automatic visual density tier for a loop's iteration columns.
    ttValues       ## Full legible variable values (`widthPx >= minLegiblePx`).
    ttShrinked     ## Compact tick columns (`minShrinkPx <= widthPx < minLegiblePx`).
    ttContinuous   ## Gapless pixel-density strip (`widthPx < minShrinkPx`), values on hover.

  TimelineBranchState* = enum
    ## Per-iteration branch / outcome classification for subtle strip coloring.
    tbsNeutral
    tbsTaken
    tbsNotTaken
    tbsWarning

  TimelineIterValue* = object
    ## One variable recorded during a specific loop iteration.
    name*: string
    value*: string
    beforeText*: string
    afterText*: string
    changed*: bool
    line*: int

  TimelineLoopSpec* = object
    ## Hierarchical description of one loop (outer, nested child, or sibling)
    ## in a Zoomable Loop-Iteration Timeline.
    loopId*: int
    parentLoopId*: int
      ## `-1` for top-level loops; otherwise the enclosing parent's `loopId`.
    label*: string
    firstLine*: int
    lastLine*: int
    iterationCount*: int
    perIterationValues*: seq[seq[TimelineIterValue]]
    perIterationBranchState*: seq[TimelineBranchState]
    perIterationSummary*: seq[string]

  TimelineColumnLayout* = object
    ## Computed horizontal geometry and density tier for one iteration column.
    loopId*: int
    iteration*: int
    parentIteration*: int
    xPx*: float
    widthPx*: float
    tier*: TimelineTier
    valueSummary*: string
    changed*: bool
    branchState*: TimelineBranchState
    intensity*: float
      ## Normalized `[0.0, 1.0]` visual weight for pixel-density strip shading.

  TimelineRootFocus* = object
    ## Independent focus & zoom state for one top-level loop tree (`parentLoopId < 0`).
    ## Each top-level loop in a function scales and focuses independently from
    ## sibling top-level loops; by default every top-level loop focuses on itself
    ## at `zoomScale = 1.0`.
    rootLoopId*: int
    focusedLoopId*: int
    zoomScale*: float

  TimelineLoopTrack* = object
    ## All computed columns and state for one loop on its top-level loop tree's
    ## independent timeline.
    loopId*: int
    parentLoopId*: int
    rootLoopId*: int
    depth*: int
    label*: string
    firstLine*: int
    lastLine*: int
    focused*: bool
    stretched*: bool
      ## True when this loop is an ancestor stretched to frame a focused child.
    compressed*: bool
      ## True when this loop is compressed relative to its tree's focused loop.
    tier*: TimelineTier
    iterationCount*: int
    columnWidthPx*: float
    idealColumnWidthPx*: float
    xPx*: float
    totalWidthPx*: float
    columns*: seq[TimelineColumnLayout]

  ZoomableLoopTimelineLayout* = object
    ## Coherent multi-loop horizontal timeline layout.
    focusedLoopId*: int
    zoomScale*: float
    viewportWidthPx*: float
    totalWidthPx*: float
    minLegiblePx*: float
    minShrinkPx*: float
    tracks*: seq[TimelineLoopTrack]

  TimelineHoverResult* = object
    ## Deterministic pixel hit-test result for a loop timeline track.
    hit*: bool
    loopId*: int
    loopLabel*: string
    iteration*: int
    parentIteration*: int
    line*: int
    tier*: TimelineTier
    values*: seq[TimelineIterValue]
    valueSummary*: string
    changed*: bool
    branchState*: TimelineBranchState
    anchorXPx*: float
    columnWidthPx*: float

  FlowLoopTableVarRow* = object
    ## One variable sub-line inside an in-editor Zoomable Loop-Iteration Table.
    ## The initial cell sits directly below `name` at `targetCol` / `anchorXPx`;
    ## after the initial cell, the right-aligned table starts at `tableStartPx`
    ## spanning a single column per iteration.
    line*: int
    loopId*: int
    rowIndex*: int
    name*: string
    targetCol*: int
    foundInSource*: bool
    anchorXPx*: float
    initialCellWidthPx*: float
    perIterationValues*: seq[TimelineIterValue]

  FlowLoopTableLineLayout* = object
    ## All variable sub-lines for one evaluated source line in the loop table.
    ## When a source line has a single evaluated variable (`rows.len == 1`),
    ## `inlineOnCodeLine` is true so the iteration columns render directly on
    ## that source line (with or without the variable indicator label depending
    ## on available horizontal space between line end and `tableStartPx`).
    line*: int
    loopId*: int
    inlineOnCodeLine*: bool
    showInlineLabel*: bool
    rows*: seq[FlowLoopTableVarRow]

  FlowMultilineLoopTablePlan* = object
    ## Complete in-editor layout combining right-aligned variable labels
    ## immediately before the iteration columns (connected by non-crossing
    ## L-shaped dotted stems for multi-variable lines), inline single-variable
    ## rows, and the shared right-aligned single-column-per-iteration zoomable table.
    tableStartPx*: float
    tableViewportPx*: float
    labelColumnWidthPx*: float
    fitZoomScale*: float
    timeline*: ZoomableLoopTimelineLayout
    lines*: seq[FlowLoopTableLineLayout]

  ZoomScrubResult* = object
    ## Result of scrubbing the zoom numeric value along an exponential curve
    ## with a magnetic attractor around `fitZoom`.
    zoom*: float
    rawZoom*: float
    snappedToFit*: bool

  LoopVarHoverResult* = object
    ## Pixel hover hit on a specific variable's sub-line in the loop table.
    base*: TimelineHoverResult
    variableName*: string
    variableValue*: string
    variableBefore*: string
    variableAfter*: string
    variableChanged*: bool

const
  DefaultFlowInlineMaxChars* = 30
  TimelineMinZoom* = 0.02
  TimelineMaxZoom* = 8.0
  TimelineTopLevelGapPx* = 16.0

func truncateFlowValue*(text: string;
                        maxChars: int = DefaultFlowInlineMaxChars):
    tuple[display: string, truncated: bool] =
  ## Truncate a long rendered value to `maxChars` characters, signalling when
  ## a full-value eye-icon popover should be offered.
  if maxChars > 0 and text.len > maxChars:
    let keep = max(1, maxChars - 1)
    (display: text[0 ..< keep] & "…", truncated: true)
  else:
    (display: text, truncated: false)

func formatFlowExprValue*(item: FlowExprValueInput;
                          filter: FlowValueDisplayFilter = fvdfBeforeAndAfter;
                          maxChars: int = DefaultFlowInlineMaxChars):
    FlowFormattedValue =
  ## Format one recorded expression value according to the user's Before /
  ## After / Before→After filter and `maxChars` truncation cap.
  let changed = item.hasBefore and item.hasAfter and
    item.beforeText != item.afterText
  case filter
  of fvdfBefore:
    let raw = if item.hasBefore: item.beforeText else: item.afterText
    let (disp, trunc) = truncateFlowValue(raw, maxChars)
    FlowFormattedValue(
      displayText: disp,
      beforeDisplay: disp,
      afterDisplay: "",
      fullText: raw,
      mode: fvmBefore,
      changed: changed,
      truncated: trunc)
  of fvdfAfter:
    let raw = if item.hasAfter: item.afterText else: item.beforeText
    let (disp, trunc) = truncateFlowValue(raw, maxChars)
    FlowFormattedValue(
      displayText: disp,
      beforeDisplay: "",
      afterDisplay: disp,
      fullText: raw,
      mode: fvmAfter,
      changed: changed,
      truncated: trunc)
  of fvdfBeforeAndAfter:
    let resolved = resolveFlowValueModeForText(
      item.beforeText, item.afterText, item.hasBefore, item.hasAfter)
    case resolved
    of fvmBefore:
      let (disp, trunc) = truncateFlowValue(item.beforeText, maxChars)
      FlowFormattedValue(
        displayText: disp,
        beforeDisplay: disp,
        afterDisplay: "",
        fullText: item.beforeText,
        mode: fvmBefore,
        changed: false,
        truncated: trunc)
    of fvmAfter:
      let (disp, trunc) = truncateFlowValue(item.afterText, maxChars)
      FlowFormattedValue(
        displayText: "→" & disp,
        beforeDisplay: "",
        afterDisplay: disp,
        fullText: item.afterText,
        mode: fvmAfter,
        changed: false,
        truncated: trunc)
    of fvmBeforeAndAfter:
      let (bDisp, bTrunc) = truncateFlowValue(item.beforeText, maxChars)
      let (aDisp, aTrunc) = truncateFlowValue(item.afterText, maxChars)
      let full = item.beforeText & " → " & item.afterText
      FlowFormattedValue(
        displayText: bDisp & "→" & aDisp,
        beforeDisplay: bDisp,
        afterDisplay: aDisp,
        fullText: full,
        mode: fvmBeforeAndAfter,
        changed: true,
        truncated: bTrunc or aTrunc)

func computeParallelColumnGrid*(
    lines: openArray[FlowParallelLineInput];
    tabSize: int = 4;
    filter: FlowValueDisplayFilter = fvdfBeforeAndAfter;
    maxValueChars: int = DefaultFlowInlineMaxChars): FlowParallelGridPlan =
  ## Build a strictly aligned Parallel Columns Overlay grid with column-header
  ## legends and per-line indentation tracking.
  result = FlowParallelGridPlan(legend: @[], rows: @[], totalChars: 0)
  let effectiveTab = if tabSize > 0: tabSize else: 4

  var colNames: seq[string] = @[]
  var colWidths: seq[int] = @[]

  for ln in lines:
    for v in ln.values:
      if v.name.len == 0:
        continue
      let formatted = formatFlowExprValue(v, filter, maxValueChars)
      var idx = -1
      for i, existing in colNames:
        if existing == v.name:
          idx = i
          break
      let needed = max(MinExpressionChars,
                       min(max(v.name.len, formatted.displayText.len), 24))
      if idx < 0:
        colNames.add(v.name)
        colWidths.add(needed)
      elif needed > colWidths[idx]:
        colWidths[idx] = needed

  var total = 0
  for w in colWidths:
    total += w
  result.totalChars = total

  for i in 0 ..< colNames.len:
    let share = if total > 0: float(colWidths[i]) * 100.0 / float(total) else: 0.0
    result.legend.add(FlowParallelLegendCol(
      name: colNames[i],
      charWidth: colWidths[i],
      sharePercent: share))

  for ln in lines:
    var row = FlowParallelRowLayout(
      line: ln.line,
      indentLevel: sourceIndentLevel(ln.sourceText, effectiveTab),
      cells: newSeq[FlowParallelCell](colNames.len))
    for i, colName in colNames:
      row.cells[i] = FlowParallelCell(present: false, name: colName)
    for v in ln.values:
      var colIdx = -1
      for i, colName in colNames:
        if colName == v.name:
          colIdx = i
          break
      if colIdx >= 0:
        let formatted = formatFlowExprValue(v, filter, maxValueChars)
        row.cells[colIdx] = FlowParallelCell(
          present: true,
          name: v.name,
          displayText: formatted.displayText,
          beforeText: formatted.beforeDisplay,
          afterText: formatted.afterDisplay,
          fullText: formatted.fullText,
          mode: formatted.mode,
          changed: formatted.changed,
          truncated: formatted.truncated)
    result.rows.add(row)

func computeMultilineAnnotations*(
    sourceLine: string;
    exprValues: openArray[FlowExprValueInput];
    charWidthPx: float = 8.4;
    filter: FlowValueDisplayFilter = fvdfBeforeAndAfter;
    minGapPx: float = 8.0;
    pillPadPx: float = 16.0;
    maxValueChars: int = DefaultFlowInlineMaxChars;
    includeName: bool = true):
    seq[FlowMultilineAnnotation] =
  ## Place each evaluated variable/expression on its OWN separate sub-line
  ## (`rowIndex = 0, 1, ..., K - 1`), with its initial cell anchored directly
  ## beneath its exact character column in `sourceLine` (`pillX == anchorX`).
  ## Because every variable gets its own sub-line, adjacent variables never
  ## collide horizontally and never need rightward shifting off their identifier.
  discard minGapPx
  result = @[]
  let cw = if charWidthPx > 0.0: charWidthPx else: 8.4

  var fallbackIdx = 0
  for item in exprValues:
    if item.name.len == 0:
      continue
    let foundCol = findExpressionColumn(sourceLine, item.name)
    let found = foundCol >= 0
    let col =
      if found: foundCol
      else:
        let fb = fallbackExpressionColumn(sourceLine.len, fallbackIdx)
        inc fallbackIdx
        fb
    let formatted = formatFlowExprValue(item, filter, maxValueChars)
    let extraEyePx = if formatted.truncated: 18.0 else: 0.0
    let nameOverhead = if includeName: item.name.len + 2 else: 0
    let textCols = max(MinValueChars, nameOverhead + formatted.displayText.len)
    let widthPx = max(float(textCols) * cw + pillPadPx + extraEyePx, 40.0)
    let anchor = float(col) * cw
    result.add(FlowMultilineAnnotation(
      rowIndex: 0,
      name: item.name,
      value: formatted.displayText,
      beforeText: formatted.beforeDisplay,
      afterText: formatted.afterDisplay,
      fullValue: formatted.fullText,
      mode: formatted.mode,
      changed: formatted.changed,
      truncated: formatted.truncated,
      targetCol: col,
      foundInSource: found,
      anchorX: anchor,
      pillX: anchor,
      pillWidth: widthPx,
      needsConnector: found))

  # Order `found` variables RIGHT-TO-LEFT (`targetCol` descending) so the
  # rightmost variable sits on `rowIndex = 0` (top) and the leftmost variable
  # sits at the bottom. Because each box extends rightward from its column,
  # this guarantees every vertical connector stem from source token -> box
  # passes strictly to the left of all rows above it with ZERO crossings!
  # Absent fallback expressions (`found == false`, no connector) stay neatly
  # at the bottom in placement order.
  result.sort(proc(a, b: FlowMultilineAnnotation): int =
    if a.foundInSource != b.foundInSource:
      return if a.foundInSource: -1 else: 1
    if a.foundInSource:
      cmp(b.targetCol, a.targetCol)
    else:
      cmp(a.targetCol, b.targetCol))

  for i in 0 ..< result.len:
    result[i].rowIndex = i
    result[i].pillX = result[i].anchorX

func computeInlineInlayPlacements*(
    sourceLine: string;
    exprValues: openArray[FlowExprValueInput];
    filter: FlowValueDisplayFilter = fvdfBeforeAndAfter;
    maxValueChars: int = DefaultFlowInlineMaxChars): seq[FlowInlineInlay] =
  ## Compute exact token-end column insertion points right beside each
  ## identifier/expression within `sourceLine`, ordered left-to-right so a
  ## renderer can interleave code tokens and inline value pills in one pass.
  result = @[]
  for item in exprValues:
    if item.name.len == 0:
      continue
    let foundCol = findExpressionColumn(sourceLine, item.name)
    let found = foundCol >= 0
    let startCol = if found: foundCol else: sourceLine.len
    let insertCol = if found: foundCol + item.name.len else: sourceLine.len
    let anchorCol =
      if found: inlineLabelAnchorColumn(foundCol, item.name.len)
      else: sourceLine.len + 1
    let formatted = formatFlowExprValue(item, filter, maxValueChars)
    result.add(FlowInlineInlay(
      name: item.name,
      displayText: formatted.displayText,
      beforeText: formatted.beforeDisplay,
      afterText: formatted.afterDisplay,
      fullText: formatted.fullText,
      mode: formatted.mode,
      changed: formatted.changed,
      truncated: formatted.truncated,
      tokenStartCol: startCol,
      insertCol: insertCol,
      anchorColumn: anchorCol,
      foundInSource: found))

  result.sort(proc(a, b: FlowInlineInlay): int =
    cmp(a.insertCol, b.insertCol))

func classifyTimelineTier*(widthPx, minLegiblePx, minShrinkPx: float):
    TimelineTier =
  ## Map a loop iteration column's width in pixels onto one of the three
  ## density tiers (`ttValues` <-> `ttShrinked` <-> `ttContinuous`).
  if widthPx >= minLegiblePx:
    ttValues
  elif widthPx >= minShrinkPx:
    ttShrinked
  else:
    ttContinuous

func summarizeIterValues(values: openArray[TimelineIterValue]):
    tuple[summary: string, changed: bool] =
  var parts: seq[string] = @[]
  var anyChanged = false
  for v in values:
    if v.changed:
      anyChanged = true
    if v.beforeText.len > 0 and v.afterText.len > 0 and v.beforeText != v.afterText:
      parts.add(v.name & "=" & v.beforeText & "→" & v.afterText)
    elif v.value.len > 0:
      parts.add(v.name & "=" & v.value)
    elif v.afterText.len > 0:
      parts.add(v.name & "=" & v.afterText)
    elif v.beforeText.len > 0:
      parts.add(v.name & "=" & v.beforeText)
  (summary: parts.join(", "), changed: anyChanged)

func hasRecordedValue*(v: TimelineIterValue): bool =
  ## True when this variable actually executed and recorded a value on this
  ## iteration (as opposed to sitting inside a non-taken conditional branch).
  v.value.len > 0 or v.beforeText.len > 0 or v.afterText.len > 0

func computeLoopIdealColumnWidth*(
    iterationCount: int;
    viewportWidthPx: float;
    minLegiblePx: float;
    minShrinkPx: float): float =
  ## Ideal legible (`100%`) column width for a loop when it is focused.
  let safeViewport = max(160.0, viewportWidthPx)
  let safeMinShrink = max(2.0, minShrinkPx)
  let safeMinLegible = max(safeMinShrink + 8.0, minLegiblePx)
  let nIters = max(1, iterationCount)
  let visibleCols = float(min(nIters, 5))
  clamp(
    safeViewport / visibleCols,
    safeMinLegible * 1.06,
    max(safeMinLegible * 1.45, 132.0))

func computeZoomableLoopTimeline*(
    loops: openArray[TimelineLoopSpec];
    focusedLoopId: int = -1;
    zoomScale: float = 1.0;
    viewportWidthPx: float = 880.0;
    minLegiblePx: float = 96.0;
    minShrinkPx: float = 16.0;
    rootFocuses: openArray[TimelineRootFocus] = @[]): ZoomableLoopTimelineLayout =
  ## Compute independent horizontal time scales per top-level loop tree:
  ##
  ## - Every top-level loop (`parentLoopId < 0`) + its nested descendants forms
  ##   an independent scaling tree. Scaling or focusing inside one top-level
  ##   loop tree NEVER alters sibling top-level loops.
  ## - Default view (when a top-level loop tree has no override): **each
  ##   top-level loop starts focused on itself** at `zoomScale = 1.0` (`ttValues`
  ##   legible columns), while any nested child loops compress proportionally
  ##   beneath their parent's columns.
  ## - Focusing a nested child loop expands that child to legible `ttValues`
  ##   columns and stretches its enclosing ancestor(s) inside the same tree to
  ##   frame it, leaving independent sibling top-level loops untouched.
  let safeZoom = clamp(zoomScale, TimelineMinZoom, TimelineMaxZoom)
  let safeViewport = max(160.0, viewportWidthPx)
  let safeMinShrink = max(2.0, minShrinkPx)
  let safeMinLegible = max(safeMinShrink + 8.0, minLegiblePx)

  result = ZoomableLoopTimelineLayout(
    focusedLoopId: focusedLoopId,
    zoomScale: safeZoom,
    viewportWidthPx: safeViewport,
    totalWidthPx: 0.0,
    minLegiblePx: safeMinLegible,
    minShrinkPx: safeMinShrink,
    tracks: @[])

  if loops.len == 0:
    return

  func findLoopIdx(items: openArray[TimelineLoopSpec]; id: int): int =
    for i, lp in items:
      if lp.loopId == id:
        return i
    -1

  # Compute nesting depth and top-level root index for every loop.
  var depths = newSeq[int](loops.len)
  var rootOf = newSeq[int](loops.len)
  var topLevelIndices: seq[int] = @[]
  for i in 0 ..< loops.len:
    var d = 0
    var rootIdx = i
    var cur = loops[i].parentLoopId
    while cur >= 0 and d < loops.len:
      let p = findLoopIdx(loops, cur)
      if p < 0:
        break
      inc d
      rootIdx = p
      cur = loops[p].parentLoopId
    depths[i] = d
    rootOf[i] = rootIdx
    if d == 0:
      topLevelIndices.add(i)

  let primaryFocusIdx =
    if focusedLoopId >= 0: findLoopIdx(loops, focusedLoopId)
    else: (if topLevelIndices.len > 0: topLevelIndices[0] else: 0)
  let effectivePrimaryFocusIdx = if primaryFocusIdx >= 0: primaryFocusIdx else: 0
  result.focusedLoopId = loops[effectivePrimaryFocusIdx].loopId

  var colWidths = newSeq[float](loops.len)
  var idealWidths = newSeq[float](loops.len)
  var hasWidth = newSeq[bool](loops.len)
  var isFocused = newSeq[bool](loops.len)
  var isAncestor = newSeq[bool](loops.len)

  for i in 0 ..< loops.len:
    idealWidths[i] = computeLoopIdealColumnWidth(
      loops[i].iterationCount, safeViewport, safeMinLegible, safeMinShrink)

  let maxDepth =
    block:
      var m = 0
      for d in depths:
        if d > m: m = d
      m

  # Solve EACH top-level loop tree completely independently!
  for rIdx in topLevelIndices:
    let rootId = loops[rIdx].loopId
    var treeFocusIdx = rIdx
    var treeZoom = 1.0
    var hasExplicitRootFocus = false

    for rf in rootFocuses:
      if rf.rootLoopId == rootId:
        let fIdx = findLoopIdx(loops, rf.focusedLoopId)
        if fIdx >= 0 and rootOf[fIdx] == rIdx:
          treeFocusIdx = fIdx
        treeZoom = clamp(rf.zoomScale, TimelineMinZoom, TimelineMaxZoom)
        hasExplicitRootFocus = true
        break

    if not hasExplicitRootFocus and focusedLoopId >= 0 and
       primaryFocusIdx >= 0 and rootOf[primaryFocusIdx] == rIdx:
      treeFocusIdx = primaryFocusIdx
      treeZoom = safeZoom

    isFocused[treeFocusIdx] = true
    colWidths[treeFocusIdx] = idealWidths[treeFocusIdx] * treeZoom
    hasWidth[treeFocusIdx] = true

    # Propagate UP from `treeFocusIdx` to ancestors within this root tree.
    block:
      var curIdx = treeFocusIdx
      var guard = 0
      while loops[curIdx].parentLoopId >= 0 and guard < loops.len:
        let pIdx = findLoopIdx(loops, loops[curIdx].parentLoopId)
        if pIdx < 0 or rootOf[pIdx] != rIdx:
          break
        isAncestor[pIdx] = true
        let childCount = max(1, loops[curIdx].iterationCount)
        let parentCount = max(1, loops[pIdx].iterationCount)
        let perParent = max(1.0, float(childCount) / float(parentCount))
        colWidths[pIdx] = colWidths[curIdx] * perParent
        hasWidth[pIdx] = true
        curIdx = pIdx
        inc guard

    # Propagate DOWN from parent to any remaining descendants in this root tree.
    for d in 1 .. maxDepth:
      for i in 0 ..< loops.len:
        if rootOf[i] != rIdx or depths[i] != d or hasWidth[i]:
          continue
        let pIdx = findLoopIdx(loops, loops[i].parentLoopId)
        if pIdx >= 0 and hasWidth[pIdx]:
          let nIters = max(1, loops[i].iterationCount)
          let parentCount = max(1, loops[pIdx].iterationCount)
          let perParent = max(1.0, float(nIters) / float(parentCount))
          colWidths[i] = colWidths[pIdx] / perParent
          hasWidth[i] = true
        else:
          colWidths[i] = idealWidths[i] * treeZoom
          hasWidth[i] = true

  # Every top-level loop tree starts flush at `x = 0.0` (the shared right-aligned
  # `tableStartPx` rail inside the editor), while nested children align directly
  # beneath their enclosing parent's exact horizontal span.
  var trackStartX = newSeq[float](loops.len)
  var hasStartX = newSeq[bool](loops.len)
  for idx in topLevelIndices:
    trackStartX[idx] = 0.0
    hasStartX[idx] = true

  for d in 1 .. maxDepth:
    for i in 0 ..< loops.len:
      if depths[i] != d or hasStartX[i]:
        continue
      let pIdx = findLoopIdx(loops, loops[i].parentLoopId)
      trackStartX[i] = if pIdx >= 0 and hasStartX[pIdx]: trackStartX[pIdx] else: 0.0
      hasStartX[i] = true

  # Emit tracks and per-iteration column layouts.
  var maxRight = 0.0
  for i, lp in loops:
    let nIters = max(0, lp.iterationCount)
    let cw = colWidths[i]
    let tier = classifyTimelineTier(cw, safeMinLegible, safeMinShrink)
    let startX = trackStartX[i]
    let totalW = float(nIters) * cw
    if startX + totalW > maxRight:
      maxRight = startX + totalW

    let pIdx = if lp.parentLoopId >= 0: findLoopIdx(loops, lp.parentLoopId) else: -1
    let parentCount = if pIdx >= 0: max(1, loops[pIdx].iterationCount) else: 1
    let perParent =
      if pIdx >= 0 and nIters > 0: max(1.0, float(nIters) / float(parentCount))
      else: 1.0

    var cols: seq[TimelineColumnLayout] = @[]
    for iter in 0 ..< nIters:
      var summary = ""
      var changed = false
      if iter < lp.perIterationValues.len:
        let s = summarizeIterValues(lp.perIterationValues[iter])
        summary = s.summary
        changed = s.changed
      if iter < lp.perIterationSummary.len and lp.perIterationSummary[iter].len > 0:
        summary = lp.perIterationSummary[iter]
      let brState =
        if iter < lp.perIterationBranchState.len: lp.perIterationBranchState[iter]
        else: tbsNeutral
      let parentIter =
        if pIdx >= 0: min(parentCount - 1, int(floor(float(iter) / perParent)))
        else: -1
      let baseIntensity =
        case brState
        of tbsWarning: 0.95
        of tbsNotTaken: 0.28
        of tbsTaken: 0.72
        of tbsNeutral: 0.48
      let intensity = clamp(
        baseIntensity + (if changed: 0.16 else: 0.0),
        0.15, 1.0)
      cols.add(TimelineColumnLayout(
        loopId: lp.loopId,
        iteration: iter,
        parentIteration: parentIter,
        xPx: startX + float(iter) * cw,
        widthPx: cw,
        tier: tier,
        valueSummary: summary,
        changed: changed,
        branchState: brState,
        intensity: intensity))

    let focused = isFocused[i]
    let stretched = isAncestor[i]
    let compressed = (not focused) and (not stretched)
    result.tracks.add(TimelineLoopTrack(
      loopId: lp.loopId,
      parentLoopId: lp.parentLoopId,
      rootLoopId: loops[rootOf[i]].loopId,
      depth: depths[i],
      label: lp.label,
      firstLine: lp.firstLine,
      lastLine: lp.lastLine,
      focused: focused,
      stretched: stretched,
      compressed: compressed,
      tier: tier,
      iterationCount: nIters,
      columnWidthPx: cw,
      idealColumnWidthPx: idealWidths[i],
      xPx: startX,
      totalWidthPx: totalW,
      columns: cols))

  result.totalWidthPx = maxRight

func resolveTimelineHover*(
    specs: openArray[TimelineLoopSpec];
    layout: ZoomableLoopTimelineLayout;
    loopId: int;
    xPx: float): TimelineHoverResult =
  ## Deterministic O(log N) pixel hit-testing on a loop's timeline track.
  ## Works at every tier including 1-3px `ttContinuous` strips so moving the
  ## pointer across individual pixels resolves the exact iteration and values.
  result = TimelineHoverResult(
    hit: false, loopId: -1, iteration: -1, parentIteration: -1, line: 0)

  var trackIdx = -1
  for i, tr in layout.tracks:
    if tr.loopId == loopId:
      trackIdx = i
      break
  if trackIdx < 0:
    return

  let track = layout.tracks[trackIdx]
  if track.columns.len == 0:
    return
  let trackEnd = track.xPx + track.totalWidthPx
  if xPx < track.xPx or xPx > trackEnd:
    return

  # Binary search over sorted contiguous columns.
  var lo = 0
  var hi = track.columns.high
  var hitIdx = track.columns.high
  while lo <= hi:
    let mid = (lo + hi) div 2
    let col = track.columns[mid]
    if xPx < col.xPx:
      hi = mid - 1
    elif xPx >= col.xPx + col.widthPx:
      lo = mid + 1
    else:
      hitIdx = mid
      break

  if hitIdx < 0 or hitIdx >= track.columns.len:
    hitIdx = clamp(lo, 0, track.columns.high)

  let col = track.columns[hitIdx]
  var values: seq[TimelineIterValue] = @[]
  var lineNum = track.firstLine
  for sp in specs:
    if sp.loopId == loopId:
      if col.iteration >= 0 and col.iteration < sp.perIterationValues.len:
        values = sp.perIterationValues[col.iteration]
        if values.len > 0 and values[0].line > 0:
          lineNum = values[0].line
      break

  result = TimelineHoverResult(
    hit: true,
    loopId: track.loopId,
    loopLabel: track.label,
    iteration: col.iteration,
    parentIteration: col.parentIteration,
    line: lineNum,
    tier: col.tier,
    values: values,
    valueSummary: col.valueSummary,
    changed: col.changed,
    branchState: col.branchState,
    anchorXPx: col.xPx + col.widthPx * 0.5,
    columnWidthPx: col.widthPx)

func computeFitZoomScale*(
    loops: openArray[TimelineLoopSpec];
    focusedLoopId: int;
    viewportWidthPx: float;
    minLegiblePx: float = 68.0;
    minShrinkPx: float = 14.0): float =
  ## Compute the exact zoom scale at which all iterations of `focusedLoopId`
  ## fit flush inside `viewportWidthPx`.
  if loops.len == 0:
    return 1.0
  let safeViewport = max(160.0, viewportWidthPx)
  let safeMinShrink = max(2.0, minShrinkPx)
  let safeMinLegible = max(safeMinShrink + 8.0, minLegiblePx)
  var focusIdx = 0
  for i, lp in loops:
    if lp.loopId == focusedLoopId:
      focusIdx = i
      break
  let focusIters = max(1, loops[focusIdx].iterationCount)
  let visibleFocusCols = float(min(focusIters, 5))
  let baseLegiblePx = clamp(
    safeViewport / visibleFocusCols,
    safeMinLegible * 1.06,
    max(safeMinLegible * 1.45, 132.0))
  let denom = float(focusIters) * baseLegiblePx
  if denom <= 1e-6:
    return 1.0
  clamp(safeViewport / denom, TimelineMinZoom, TimelineMaxZoom)

func computeScrubZoom*(
    startZoom, dragDeltaPx, fitZoom: float;
    minZoom: float = TimelineMinZoom;
    maxZoom: float = TimelineMaxZoom;
    sensitivity: float = 0.011;
    snapRadiusLog: float = 0.09;
    shoulderRadiusLog: float = 0.24): ZoomScrubResult =
  ## Exponential zoom scrubbing (`startZoom * exp(dragDeltaPx * sensitivity)`)
  ## with a smooth magnetic attractor centered on `fitZoom`.
  let safeStart = clamp(startZoom, minZoom, maxZoom)
  let safeFit = clamp(fitZoom, minZoom, maxZoom)
  let raw = clamp(safeStart * exp(dragDeltaPx * sensitivity), minZoom, maxZoom)
  let logRatio = ln(raw / safeFit)
  let dist = abs(logRatio)
  if dist <= snapRadiusLog:
    return ZoomScrubResult(zoom: safeFit, rawZoom: raw, snappedToFit: true)
  if dist < shoulderRadiusLog and shoulderRadiusLog > snapRadiusLog:
    let t = (dist - snapRadiusLog) / (shoulderRadiusLog - snapRadiusLog)
    let eased = t * t * (3.0 - 2.0 * t)
    let pulled = clamp(safeFit * exp(logRatio * eased), minZoom, maxZoom)
    return ZoomScrubResult(zoom: pulled, rawZoom: raw, snappedToFit: false)
  ZoomScrubResult(zoom: raw, rawZoom: raw, snappedToFit: false)

func parseZoomInput*(text: string; fitZoom: float): tuple[ok: bool, zoom: float] =
  ## Parse user-typed zoom values: `"fit"`, `"150%"`, `"1.5x"`, `"1.5×"`, `"1.5"`.
  let s = text.strip().toLowerAscii()
  if s.len == 0:
    return (false, 1.0)
  if s == "fit":
    return (true, clamp(fitZoom, TimelineMinZoom, TimelineMaxZoom))
  var numPart = s
  var isPercent = false
  if numPart.endsWith("%"):
    isPercent = true
    numPart = numPart[0 ..< numPart.len - 1].strip()
  elif numPart.endsWith("x"):
    numPart = numPart[0 ..< numPart.len - 1].strip()
  elif numPart.endsWith("×"):
    numPart = numPart[0 ..< numPart.len - "×".len].strip()
  try:
    let v = parseFloat(numPart)
    if classify(v) in {fcNan, fcInf, fcNegInf} or v <= 0.0:
      return (false, 1.0)
    let scaled = if isPercent: v / 100.0 else: v
    (true, clamp(scaled, TimelineMinZoom, TimelineMaxZoom))
  except ValueError:
    (false, 1.0)

func computeMultilineLoopTableLayout*(
    sourceLines: openArray[string];
    loops: openArray[TimelineLoopSpec];
    focusedLoopId: int = -1;
    zoomScale: float = 1.0;
    editorContentWidthPx: float = 920.0;
    charWidthPx: float = 8.4;
    railGapPx: float = 20.0;
    minLegiblePx: float = 68.0;
    minShrinkPx: float = 14.0;
    rootFocuses: openArray[TimelineRootFocus] = @[]): FlowMultilineLoopTablePlan =
  ## Plan the in-editor Zoomable Loop-Iteration Table:
  ##
  ## - Multi-variable lines (`rows.len > 1`): every variable gets its own
  ##   sub-line ordered RIGHTMOST-on-top -> LEFTMOST-on-bottom, with compact
  ##   labels right-aligned immediately before `tableStartPx` and non-crossing
  ##   L-shaped dotted connectors dropping down from each variable and turning
  ##   right to its label.
  ## - Single-variable lines (`rows.len == 1`): `inlineOnCodeLine = true` so
  ##   the iteration columns render directly on the same code line (with or
  ##   without the variable indicator label depending on available space).
  let cw = if charWidthPx > 0.0: charWidthPx else: 8.4
  var maxCodePx = 0.0
  for src in sourceLines:
    let w = float(src.len) * cw
    if w > maxCodePx:
      maxCodePx = w

  # Group each loop's recorded variables by source line.
  var linesPlan: seq[FlowLoopTableLineLayout] = @[]
  var maxInitialRightPx = 0.0
  var maxLabelW = 36.0

  for lp in loops:
    if lp.perIterationValues.len == 0:
      continue
    # Discover unique (line, varName) pairs across iterations of this loop.
    var lineVars = initTable[int, seq[string]]()
    var lineOrder: seq[int] = @[]
    for iterVals in lp.perIterationValues:
      for v in iterVals:
        if v.line <= 0 or v.name.len == 0:
          continue
        if not lineVars.hasKey(v.line):
          lineVars[v.line] = @[]
          lineOrder.add(v.line)
        if v.name notin lineVars[v.line]:
          lineVars[v.line].add(v.name)
    lineOrder.sort(system.cmp[int])

    for ln in lineOrder:
      let srcText =
        if ln >= 1 and ln <= sourceLines.len: sourceLines[ln - 1]
        else: ""
      var rows: seq[FlowLoopTableVarRow] = @[]
      var fallbackIdx = 0
      for varName in lineVars[ln]:
        let foundCol = findExpressionColumn(srcText, varName)
        let found = foundCol >= 0
        let col =
          if found: foundCol
          else:
            let fb = fallbackExpressionColumn(srcText.len, fallbackIdx)
            inc fallbackIdx
            fb
        let anchorX = float(col) * cw
        let initCellW = max(float(varName.len) * cw + 16.0, 36.0)
        if initCellW > maxLabelW:
          maxLabelW = initCellW
        if anchorX + initCellW > maxInitialRightPx:
          maxInitialRightPx = anchorX + initCellW

        # Gather one value per iteration for this exact variable on this line.
        var perIter = newSeq[TimelineIterValue](lp.iterationCount)
        for iterIdx in 0 ..< lp.iterationCount:
          var matched = TimelineIterValue(name: varName, line: ln)
          if iterIdx < lp.perIterationValues.len:
            for cand in lp.perIterationValues[iterIdx]:
              if cand.name == varName and cand.line == ln:
                matched = cand
                break
          perIter[iterIdx] = matched

        rows.add(FlowLoopTableVarRow(
          line: ln,
          loopId: lp.loopId,
          rowIndex: 0,
          name: varName,
          targetCol: col,
          foundInSource: found,
          anchorXPx: anchorX,
          initialCellWidthPx: initCellW,
          perIterationValues: perIter))

      # Order `found` loop variables RIGHT-TO-LEFT (`targetCol` descending) so
      # the rightmost variable sits at `rowIndex = 0` (top) and the leftmost
      # variable sits at the bottom. Every L-shaped dotted connector drops down
      # to its row then turns right to its right-aligned label with ZERO crossings!
      rows.sort(proc(a, b: FlowLoopTableVarRow): int =
        if a.foundInSource != b.foundInSource:
          return if a.foundInSource: -1 else: 1
        if a.foundInSource:
          cmp(b.targetCol, a.targetCol)
        else:
          cmp(a.targetCol, b.targetCol))
      for rIdx in 0 ..< rows.len:
        rows[rIdx].rowIndex = rIdx

      linesPlan.add(FlowLoopTableLineLayout(
        line: ln,
        loopId: lp.loopId,
        inlineOnCodeLine: rows.len == 1,
        showInlineLabel: false,
        rows: rows))

  linesPlan.sort(proc(a, b: FlowLoopTableLineLayout): int =
    cmp(a.line, b.line))

  let tableStart = max(maxCodePx, maxInitialRightPx) + max(8.0, railGapPx)
  # Decide per single-variable line whether there is horizontal room between
  # the end of the source line and `tableStart` to show the variable label pill.
  for i in 0 ..< linesPlan.len:
    if linesPlan[i].inlineOnCodeLine and linesPlan[i].rows.len == 1:
      let ln = linesPlan[i].line
      let srcLen =
        if ln >= 1 and ln <= sourceLines.len: sourceLines[ln - 1].len
        else: 0
      let lineEndPx = float(srcLen) * cw
      let labelNeedPx = linesPlan[i].rows[0].initialCellWidthPx + 14.0
      linesPlan[i].showInlineLabel = (tableStart - lineEndPx) >= labelNeedPx

  let tableViewport = max(240.0, editorContentWidthPx - tableStart - 16.0)
  let fitZoom = computeFitZoomScale(
    loops,
    focusedLoopId = focusedLoopId,
    viewportWidthPx = tableViewport,
    minLegiblePx = minLegiblePx,
    minShrinkPx = minShrinkPx)
  let timeline = computeZoomableLoopTimeline(
    loops,
    focusedLoopId = focusedLoopId,
    zoomScale = zoomScale,
    viewportWidthPx = tableViewport,
    minLegiblePx = minLegiblePx,
    minShrinkPx = minShrinkPx,
    rootFocuses = rootFocuses)

  FlowMultilineLoopTablePlan(
    tableStartPx: tableStart,
    tableViewportPx: tableViewport,
    labelColumnWidthPx: maxLabelW,
    fitZoomScale: fitZoom,
    timeline: timeline,
    lines: linesPlan)

const
  FlowMultilineMaxValueChars* = 80
    ## Generous max character width for Multiline mode (each variable owns its
    ## own full sub-line, so 64-hex BN254 hashes display in full without ellipsis).

func computeScrollLeftForIteration*(
    track: TimelineLoopTrack;
    iteration: int;
    viewportWidthPx: float;
    currentScrollLeft: float;
    totalWidthPx: float = 0.0): float =
  ## Compute the horizontal scroll offset (`scrollLeftPx`) that guarantees
  ## `iteration`'s column is cleanly visible in `viewportWidthPx`.
  let safeVp = max(60.0, viewportWidthPx)
  let maxScroll = max(0.0, max(totalWidthPx, track.xPx + track.totalWidthPx) - safeVp)
  if maxScroll <= 0.5 or track.columns.len == 0:
    return 0.0
  let idx = clamp(iteration, 0, track.columns.high)
  let col = track.columns[idx]
  let colLeft = col.xPx
  let colRight = col.xPx + col.widthPx
  let pad = min(28.0, safeVp * 0.14)
  if colLeft >= currentScrollLeft + pad * 0.5 and colRight <= currentScrollLeft + safeVp - pad * 0.5:
    return clamp(currentScrollLeft, 0.0, maxScroll)
  if col.widthPx <= safeVp - pad:
    let target = colLeft + col.widthPx * 0.5 - safeVp * 0.5
    return clamp(target, 0.0, maxScroll)
  clamp(colLeft - pad * 0.5, 0.0, maxScroll)

func resolveLoopVarHover*(
    specs: openArray[TimelineLoopSpec];
    layout: ZoomableLoopTimelineLayout;
    loopId: int;
    variableName: string;
    xPx: float): LoopVarHoverResult =
  ## Pixel hit-test on one specific variable's sub-line in the zoomable loop
  ## table, resolving both the iteration and that exact variable's value.
  let base = resolveTimelineHover(specs, layout, loopId, xPx)
  result = LoopVarHoverResult(
    base: base,
    variableName: variableName)
  if not base.hit:
    return
  for v in base.values:
    if v.name == variableName:
      result.variableBefore = v.beforeText
      result.variableAfter = v.afterText
      result.variableChanged = v.changed
      if v.beforeText.len > 0 and v.afterText.len > 0 and v.beforeText != v.afterText:
        result.variableValue = v.beforeText & " => " & v.afterText
      elif v.value.len > 0:
        result.variableValue = v.value
      elif v.afterText.len > 0:
        result.variableValue = v.afterText
      else:
        result.variableValue = v.beforeText
      break

# ---------------------------------------------------------------------------
# Clever Column Width Negotiation for Per-Variable & Loop-Level Focus
# ---------------------------------------------------------------------------

type
  LoopValueVisualizerKind* = enum
    lvvkCompactScalar   ## Tiny integers/indices/booleans (0..999, true/false)
    lvvkMutationPair    ## Transition pair (`before => after`, e.g. `1291 => 1729`)
    lvvkMediumValue     ## Typical numeric/short-string values
    lvvkWideIdentifier  ## Long hashes/hex/strings (supports middle ellipsis `0x9f…7e1c`)

  LoopVarWidthDemand* = object
    name*: string
    visualizerKind*: LoopValueVisualizerKind
    minLegibleWidthPx*: float  ## Smallest width where this variable stays useful
    idealWidthPx*: float       ## Comfortable width showing typical (p85) values untruncated
    maxWidthPx*: float         ## Generous cap when this specific variable is focused

  LoopCellDisplayMode* = enum
    lcdmFull          ## Full value fits comfortably
    lcdmSmartTrunc    ## Adaptive truncation (`=> after` or middle ellipsis `0x9f…7e1c`)
    lcdmUltraCompact  ## Compact abbreviated indicator
    lcdmCondensedBar  ## Below min legible width: neutral strip + hover tooltip

  LoopFocusNegotiationResult* = object
    focusedVar*: string           ## Empty when loop-level balanced fit
    negotiatedColWidthPx*: float  ## Negotiated column width for this loop
    zoomScale*: float             ## Corresponding timeline zoom scale
    estimatedVisibleCols*: int    ## How many iterations fit in the viewport
    cellModeByVar*: seq[tuple[name: string, mode: LoopCellDisplayMode]]

func measureLoopVarDemand*(
    name: string;
    values: openArray[string];
    charWidthPx: float = 7.4): LoopVarWidthDemand =
  ## Measure one variable's min/ideal/max column width demands across a loop's
  ## iterations, classifying its adaptive visualizer kind.
  let cw = max(4.5, charWidthPx)
  var lens = newSeqOfCap[int](values.len)
  var hasMutation = false
  var hasHexPrefix = false
  var maxLen = 0
  for raw in values:
    let s = raw.strip()
    if s.len == 0: continue
    if " => " in s: hasMutation = true
    if s.startsWith("0x") or s.startsWith("0X"): hasHexPrefix = true
    lens.add s.len
    if s.len > maxLen: maxLen = s.len

  if lens.len == 0:
    return LoopVarWidthDemand(
      name: name,
      visualizerKind: lvvkCompactScalar,
      minLegibleWidthPx: 40.0,
      idealWidthPx: 52.0,
      maxWidthPx: 84.0)

  lens.sort()
  let p85Idx = clamp((lens.len * 85) div 100, 0, lens.high)
  let p85Len = lens[p85Idx]

  let kind =
    if hasMutation: lvvkMutationPair
    elif hasHexPrefix or p85Len >= 14: lvvkWideIdentifier
    elif maxLen <= 5: lvvkCompactScalar
    else: lvvkMediumValue

  let chipPad = 16.0
  let idealRaw = float(p85Len) * cw + chipPad
  let maxRaw = float(maxLen) * cw + chipPad + 6.0

  let (minW, idealW, maxW) =
    case kind
    of lvvkCompactScalar:
      let idealC = clamp(idealRaw, 42.0, 72.0)
      (clamp(idealC * 0.8, 36.0, idealC), idealC, clamp(maxRaw, idealC, 96.0))
    of lvvkMediumValue:
      let idealC = clamp(idealRaw, 54.0, 118.0)
      (clamp(idealC * 0.72, 46.0, idealC), idealC, clamp(maxRaw, idealC, 156.0))
    of lvvkMutationPair:
      let idealC = clamp(idealRaw, 84.0, 152.0)
      (clamp(idealC * 0.62, 62.0, idealC), idealC, clamp(maxRaw, idealC, 196.0))
    of lvvkWideIdentifier:
      let idealC = clamp(idealRaw, 92.0, 176.0)
      (clamp(idealC * 0.58, 68.0, idealC), idealC, clamp(maxRaw, idealC, 240.0))

  LoopVarWidthDemand(
    name: name,
    visualizerKind: kind,
    minLegibleWidthPx: minW,
    idealWidthPx: idealW,
    maxWidthPx: maxW)

func negotiateLoopFocusWidth*(
    demands: openArray[LoopVarWidthDemand];
    focusedVar: string;
    availableTableWidthPx: float;
    totalIterations: int;
    baseColWidthPx: float;
    minVisibleCols: int = 3;
    minValuesTierPx: float = 76.0): LoopFocusNegotiationResult =
  ## Fast multi-constraint column-width negotiation algorithm:
  ##   - When `focusedVar` is non-empty (user clicked a specific variable label),
  ##     prioritizes that variable's ideal/max width while ALWAYS staying at or
  ##     above `minValuesTierPx` so the focused loop renders legible `ttValues`
  ##     cells (never collapsing into condensed strips!), preserves multi-iteration
  ##     comparison context (`>= 2..minVisibleCols` visible iterations), and nudges
  ##     gently (+<=12px) if that keeps sibling rows above their min legible width.
  ##   - When `focusedVar` is empty (loop-level `Focus`), finds a balanced compromise
  ##     across all variables (p75 ideal width) that shows ~4 iterations side-by-side
  ##     without letting a single giant outlier blow up the table.
  let vp = max(140.0, availableTableWidthPx)
  let iters = max(1, totalIterations)
  let baseW = max(1.0, baseColWidthPx)
  let floorW = max(36.0, minValuesTierPx)
  var candidate = floorW

  if demands.len > 0:
    if focusedVar.len > 0:
      var found = false
      var target: LoopVarWidthDemand
      for d in demands:
        if d.name == focusedVar:
          target = d
          found = true
          break
      if found:
        let preferredCols = min(iters, max(2, minVisibleCols))
        let affordablePreferred = vp / float(preferredCols)
        let affordableMinTwo = vp / float(min(iters, 2))
        let targetIdeal = max(target.idealWidthPx, floorW)
        let targetMax = max(target.maxWidthPx, floorW)
        if targetIdeal <= affordablePreferred:
          candidate = clamp(targetIdeal, floorW,
                            max(floorW, min(targetMax, affordablePreferred)))
        else:
          # Wide focused variable: give it as much breathing room as possible
          # while still keeping at least 2 iterations visible for comparison.
          candidate = clamp(targetIdeal, floorW,
                            max(floorW, min(targetMax, affordableMinTwo)))
        # Sibling courtesy snap: if <= 12px extra unlocks another variable's
        # min legible width without dropping below 2 visible iterations, take it!
        for d in demands:
          if d.name != focusedVar and d.minLegibleWidthPx > candidate and
              d.minLegibleWidthPx - candidate <= 12.0 and
              d.minLegibleWidthPx <= affordableMinTwo:
            candidate = d.minLegibleWidthPx
      else:
        candidate = clamp(vp / float(min(iters, 4)), floorW, max(floorW, 128.0))
    else:
      var ideals = newSeqOfCap[float](demands.len)
      for d in demands:
        ideals.add max(d.idealWidthPx, floorW)
      ideals.sort()
      let p75Idx = clamp((ideals.len * 75) div 100, 0, ideals.high)
      let balancedIdeal = ideals[p75Idx]
      let targetCols = min(iters, 4)
      let maxBalancedW = max(floorW, vp / float(max(1, targetCols)))
      candidate = clamp(balancedIdeal, floorW, maxBalancedW)

  candidate = clamp(candidate, floorW, max(floorW, vp))
  let zoom = clamp(candidate / baseW, TimelineMinZoom, TimelineMaxZoom)
  let estCols = max(1, min(iters, int(floor(vp / max(1.0, candidate)))))

  var modes = newSeqOfCap[tuple[name: string, mode: LoopCellDisplayMode]](demands.len)
  for d in demands:
    let m =
      if candidate >= d.idealWidthPx - 2.0: lcdmFull
      elif candidate >= d.minLegibleWidthPx: lcdmSmartTrunc
      elif candidate >= 28.0: lcdmUltraCompact
      else: lcdmCondensedBar
    modes.add((d.name, m))

  LoopFocusNegotiationResult(
    focusedVar: focusedVar,
    negotiatedColWidthPx: candidate,
    zoomScale: zoom,
    estimatedVisibleCols: estCols,
    cellModeByVar: modes)

func formatAdaptiveLoopCellValue*(
    raw: string;
    colWidthPx: float;
    charWidthPx: float = 7.4): string =
  ## Adapt a cell value string cleanly to `colWidthPx`:
  ##   - Full text when it fits
  ##   - Mutation pair (`a => b`) adapts to `=> b` when narrow
  ##   - Hex/hash (`0x...`) uses middle ellipsis (`0x9f…7e1c`)
  ##   - General strings use clean head + `…` truncation
  let s = raw.strip()
  let maxChars = max(2, int(floor((colWidthPx - 10.0) / max(4.0, charWidthPx))))
  if s.len <= maxChars:
    return s
  let arrowIdx = s.find(" => ")
  if arrowIdx >= 0:
    let afterPart = s[arrowIdx + 4 .. ^1].strip()
    let compactMut = "=>" & afterPart
    if compactMut.len <= maxChars:
      return compactMut
    if afterPart.len <= maxChars:
      return afterPart
    return afterPart[0 ..< max(1, maxChars - 1)] & "…"
  if (s.startsWith("0x") or s.startsWith("0X")) and maxChars >= 7:
    let tailLen = max(2, (maxChars - 3) div 2)
    let headLen = max(3, maxChars - 1 - tailLen)
    if headLen + tailLen < s.len:
      return s[0 ..< headLen] & "…" & s[s.len - tailLen .. ^1]
  s[0 ..< max(1, maxChars - 1)] & "…"

proc passOfStep*(window: FlowLayoutWindow; step: FlowLayoutStep): int =
  ## The loop pass `step` ran on, counted from 0 as the loop counter counts
  ## them, or -1 outside any loop.  A step that names its loop
  ## (`loopIndex` > 0) says so itself; one that does not (the body of a Ruby
  ## block, recorded as its own frame) is looked up in the passes of the
  ## innermost loop whose lines hold it (`iterationSteps`).  `loops[0]` is
  ## the window outside any real loop, so it is skipped.
  if step.loopIndex > 0:
    return step.iteration
  result = -1
  var narrowest = high(int)
  for l in 1 ..< window.loops.len:
    let loop = window.loops[l]
    if step.line < loop.first or step.line > loop.last or
        loop.last - loop.first >= narrowest:
      continue
    for i, pass in loop.iterationSteps:
      for entry in pass:
        if entry.stepCount == step.stepCount:
          result = i
          narrowest = loop.last - loop.first

proc passAtTick*(window: FlowLayoutWindow; ticks: int): int =
  ## The loop pass the recording is on at ``ticks``: the pass of the last
  ## step the window holds at or before it (``passOfStep``), -1 when that
  ## step is outside any loop or the window holds none.
  result = -1
  var latest = -1
  for i, step in window.steps:
    if step.rrTicks <= ticks and
        (latest < 0 or step.rrTicks >= window.steps[latest].rrTicks):
      latest = i
  if latest >= 0:
    result = passOfStep(window, window.steps[latest])
