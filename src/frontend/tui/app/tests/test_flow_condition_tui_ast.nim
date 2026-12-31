## LAYER RULE — `src/frontend/tui/app/tests/` is inside the SDK-consuming half
## of the TUI (`test_tui_facade_boundary.nim`). Reaches `codetracer_embed`,
## `isonim_tui`, `../syntax/*`, `../views/*`, and `std/*` only.
##
## test_flow_condition_tui_ast.nim — Tree-sitter AST vs fallback parity over
## CodeTracer's bundled tree-sitter grammars AND TUI ANSI per-condition inline
## highlighting verification.

import std/[strutils, tables, unicode, unittest]
import ../../../../common/assertion_tally

import isonim_tui
import codetracer_embed

import ../syntax/condition_ast
import ../views/source_pane
import ../../../test_support/flow_condition_highlight_hooks

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this exact
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 71

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

func sliceSpan(line: string; span: ConditionHighlightSpan): string =
  line[span.startCol - 1 ..< span.endCol - 1]

suite "Tree-sitter AST condition parity & TUI per-condition ANSI highlighting":

  test "tree-sitter AST extraction matches pure-Nim fallback on bundled grammars":
    # 1. Nim: single-line compound `and`, `elif`, and multi-line `if`
    let nimLines = @[
      "proc check(a, b, ready: bool): int =",
      "  if a and b:",
      "    return 1",
      "  elif not ready:",
      "    return 2",
      "  if a and",
      "     b:",
      "    return 3",
      "  else:",
      "    return 0",
    ]
    let nimVals = {"a": "true", "b": "false", "ready": "false"}.toTable
    let nimOutcomes = {2: false, 4: true, 6: false, 9: true}.toTable
    let nimVars = {2: nimVals, 4: nimVals, 6: nimVals}.toTable

    let nimHeaders = extractTreeSitterConditions(nimLines.join("\n"), "check.nim")
    ck nimHeaders.len == 3

    let nimAst = computeFileConditionHighlights(
      nimLines, "check.nim", nimOutcomes, nimVars,
      astExtractor = extractTreeSitterConditions)
    let nimFallback = computeFileConditionHighlights(
      nimLines, "check.nim", nimOutcomes, nimVars,
      astExtractor = nil)
    ck nimAst == nimFallback
    ck nimAst[2].len == 2
    ck sliceSpan(nimLines[1], nimAst[2][0]) == "a"
    ck nimAst[2][0].kind == chkTrue
    ck sliceSpan(nimLines[1], nimAst[2][1]) == "b"
    ck nimAst[2][1].kind == chkFalse
    ck nimAst[4].len == 1
    ck sliceSpan(nimLines[3], nimAst[4][0]) == "not ready"
    ck nimAst[4][0].kind == chkTrue
    ck nimAst[6].len == 1
    ck sliceSpan(nimLines[5], nimAst[6][0]) == "a"
    ck nimAst[6][0].kind == chkTrue
    ck nimAst[7].len == 1
    ck sliceSpan(nimLines[6], nimAst[7][0]) == "b"
    ck nimAst[7][0].kind == chkFalse
    ck not nimAst.hasKey(9)

    # 2. Cairo: compound && and multi-line if
    let cairoLines = @[
      "fn check(a: bool, b: bool) -> u32 {",
      "    if a && b {",
      "        1",
      "    } else {",
      "        0",
      "    }",
      "}",
    ]
    let cairoVals = {"a": "true", "b": "false"}.toTable
    let cairoOutcomes = {2: false, 4: true}.toTable
    let cairoVars = {2: cairoVals}.toTable
    let cairoHeaders = extractTreeSitterConditions(cairoLines.join("\n"), "vault.cairo")
    ck cairoHeaders.len == 1
    let cairoAst = computeFileConditionHighlights(
      cairoLines, "vault.cairo", cairoOutcomes, cairoVars,
      astExtractor = extractTreeSitterConditions)
    let cairoFallback = computeFileConditionHighlights(
      cairoLines, "vault.cairo", cairoOutcomes, cairoVars,
      astExtractor = nil)
    ck cairoAst == cairoFallback
    ck cairoAst[2].len == 2
    ck sliceSpan(cairoLines[1], cairoAst[2][0]) == "a"
    ck cairoAst[2][0].kind == chkTrue
    ck sliceSpan(cairoLines[1], cairoAst[2][1]) == "b"
    ck cairoAst[2][1].kind == chkFalse
    ck not cairoAst.hasKey(4)

    # 3. Move on Aptos: parenthesized compound &&
    let moveLines = @[
      "module a::b {",
      "    public fun f(x: u64, active: bool): u64 {",
      "        if (x > 10 && active) {",
      "            1",
      "        } else {",
      "            0",
      "        }",
      "    }",
      "}",
    ]
    let moveVals = {"x": "5", "active": "true"}.toTable
    let moveOutcomes = {3: false, 5: true}.toTable
    let moveVars = {3: moveVals}.toTable
    let moveHeaders = extractTreeSitterConditions(moveLines.join("\n"), "coin.move")
    ck moveHeaders.len == 1
    let moveAst = computeFileConditionHighlights(
      moveLines, "coin.move", moveOutcomes, moveVars,
      astExtractor = extractTreeSitterConditions)
    let moveFallback = computeFileConditionHighlights(
      moveLines, "coin.move", moveOutcomes, moveVars,
      astExtractor = nil)
    ck moveAst == moveFallback
    ck moveAst[3].len == 2
    ck sliceSpan(moveLines[2], moveAst[3][0]) == "x > 10"
    ck moveAst[3][0].kind == chkFalse
    ck sliceSpan(moveLines[2], moveAst[3][1]) == "active"
    ck moveAst[3][1].kind == chkSkipped

    # 4. Sway: compound || with short-circuit
    let swayLines = @[
      "contract;",
      "fn main(a: bool, b: bool) -> u64 {",
      "    if a || b {",
      "        1",
      "    } else {",
      "        0",
      "    }",
      "}",
    ]
    let swayVals = {"a": "false", "b": "true"}.toTable
    let swayOutcomes = {3: true}.toTable
    let swayVars = {3: swayVals}.toTable
    let swayHeaders = extractTreeSitterConditions(swayLines.join("\n"), "main.sw")
    ck swayHeaders.len == 1
    let swayAst = computeFileConditionHighlights(
      swayLines, "main.sw", swayOutcomes, swayVars,
      astExtractor = extractTreeSitterConditions)
    let swayFallback = computeFileConditionHighlights(
      swayLines, "main.sw", swayOutcomes, swayVars,
      astExtractor = nil)
    ck swayAst == swayFallback
    ck swayAst[3].len == 2
    ck sliceSpan(swayLines[2], swayAst[3][0]) == "a"
    ck swayAst[3][0].kind == chkFalse
    ck sliceSpan(swayLines[2], swayAst[3][1]) == "b"
    ck swayAst[3][1].kind == chkTrue

    # 5. Global registry install/clear round-trip
    installTreeSitterConditionExtractor()
    ck hasAstConditionExtractor()
    let viaRegistry = computeFileConditionHighlights(
      nimLines, "check.nim", nimOutcomes, nimVars)
    ck viaRegistry == nimAst
    clearAstConditionExtractor()
    ck not hasAstConditionExtractor()

  test "TUI source pane renders per-condition green/red/skipped inline ANSI highlights":
    let lines = @[
      "fn check(a: bool, b: bool, c: bool) {",
      "    if a && b {",
      "        taken();",
      "    } else {",
      "        fallback();",
      "    }",
      "    if c && b {",
      "        never();",
      "    }",
      "}",
    ]
    let v2 = {"a": "true", "b": "false"}.toTable
    let v7 = {"c": "false", "b": "true"}.toTable
    let condSpans = computeFileConditionHighlights(
      lines, "check.rs",
      {2: false, 4: true, 7: false}.toTable,
      {2: v2, 7: v7}.toTable)
    ck condSpans.hasKey(2)
    ck condSpans.hasKey(7)
    ck not condSpans.hasKey(4)

    var spanPairs: seq[(int, seq[ConditionHighlightSpan])] = @[]
    for ln, sp in condSpans:
      spanPairs.add (ln, sp)

    let model = initSourcePaneModel(
      path = "check.rs",
      heldLines = lines,
      firstHeldLine = 1,
      totalLineCount = lines.len,
      viewportTop = 1,
      notTakenLines = @[3, 8],
      conditionSpans = spanPairs)

    let width = 60
    let height = lines.len + 1
    let screen = sourcePaneScreen(model, width, height)
    ck screen.materializedLines == lines.len

    # Row 2 (index 2, because index 0 is title row, index 1 is source line 1)
    # holds `    if a && b {`: `if` must NOT be green/red, `a` MUST be FlowCondTrueStyle,
    # `b` MUST be FlowCondFalseStyle!
    var sawIfPlainOrKw = false
    var sawAGreen = false
    var sawBRed = false
    for sp in screen.rows[2]:
      if "if" in sp.text:
        ck sp.style.role != FlowCondTrueStyle.role
        ck sp.style.role != FlowCondFalseStyle.role
        sawIfPlainOrKw = true
      if sp.text == "a":
        ck sp.style.role == FlowCondTrueStyle.role
        ck sp.style.bold
        sawAGreen = true
      if sp.text == "b":
        ck sp.style.role == FlowCondFalseStyle.role
        ck sp.style.bold
        sawBRed = true
    ck sawIfPlainOrKw
    ck sawAGreen
    ck sawBRed

    # Row 7 (source line 7: `    if c && b {` with c=false, b=true):
    # `c` MUST be red (`FlowCondFalseStyle`), `b` MUST be dimmed (`FlowCondSkippedStyle`)!
    var sawCRed = false
    var sawBSkipped = false
    for sp in screen.rows[7]:
      if sp.text == "c":
        ck sp.style.role == FlowCondFalseStyle.role
        sawCRed = true
      if sp.text == "b":
        ck sp.style.role == FlowCondSkippedStyle.role
        ck sp.style.dim
        sawBSkipped = true
    ck sawCRed
    ck sawBSkipped

    # Row 3 (untaken body `        taken();`) is dimmed (`FlowNotTakenStyle`),
    # and Row 4 (plain `    } else {`) has ZERO green/red condition spans!
    var sawUntakenDim = false
    for sp in screen.rows[3]:
      if "taken" in sp.text:
        ck sp.style.role == FlowNotTakenStyle.role
        sawUntakenDim = true
    ck sawUntakenDim
    for sp in screen.rows[4]:
      if "else" in sp.text:
        ck sp.style.role != FlowCondTrueStyle.role
        ck sp.style.role != FlowCondFalseStyle.role

    # Verify real compositor ANSI rendering via TerminalTestHarness!
    let h = newTerminalTestHarness(width, height)
    try:
      h.mount(proc(r: TerminalRenderer): TerminalNode =
        renderSourcePaneTree(model, r, width, height))
      h.flush()
      # Find column of `a` and `b` on row 2 and verify distinct resolved ANSI fg colours.
      let line2Text = rowText(screen.rows[2])
      let colA = line2Text.find("if a && b") + 3
      let colB = line2Text.find("if a && b") + 8
      ck colA > 3
      ck colB > colA
      let cellA = h.cellAt(2, colA)
      let cellB = h.cellAt(2, colB)
      ck $cellA.rune == "a"
      ck $cellB.rune == "b"
      ck cellA.fg != cellB.fg
      ck cellA.fg.kind != ckDefault
      ck cellB.fg.kind != ckDefault
    finally:
      h.dispose()

whenEveryTestRan "every case in this file ran":
  echo "CHECKS: " & $countedAssertions
  checkpoint("counted assertions: " & $countedAssertions)
  check countedAssertions == ExpectedAssertions
