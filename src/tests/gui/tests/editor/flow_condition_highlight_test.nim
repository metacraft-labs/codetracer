import std/[tables, unittest]
import ../../../../frontend/ui/flow_condition_highlight
import ../../../../frontend/test_support/flow_condition_highlight_hooks

func sliceSpan(line: string; span: ConditionHighlightSpan): string =
  ## Extract the exact substring covered by a 1-based Monaco `[startCol, endCol)` span.
  line[span.startCol - 1 ..< span.endCol - 1]

suite "per-condition inline flow highlighting":
  test "single if condition highlights only the expression, not keyword or braces":
    let line = "        if note.is_active {"
    let taken = computeConditionHighlights(line, branchTaken = true)
    check taken.len == 1
    check sliceSpan(line, taken[0]) == "note.is_active"
    check taken[0].kind == chkTrue
    check conditionHighlightClass(taken[0].kind) == FlowConditionTrueClass

    let notTaken = computeConditionHighlights(line, branchTaken = false)
    check notTaken.len == 1
    check sliceSpan(line, notTaken[0]) == "note.is_active"
    check notTaken[0].kind == chkFalse
    check conditionHighlightClass(notTaken[0].kind) == FlowConditionFalseClass

  test "outer grouping parentheses, colon, and trailing comments are excluded":
    let cLine = "    if (vault_u64 >= total_debit) { // check balance"
    let spans = computeConditionHighlights(cLine, branchTaken = true)
    check spans.len == 1
    check sliceSpan(cLine, spans[0]) == "vault_u64 >= total_debit"
    check spans[0].kind == chkTrue

    let pyLine = "  if is_solvent: # python style"
    let pySpans = computeConditionHighlights(pyLine, branchTaken = false)
    check pySpans.len == 1
    check sliceSpan(pyLine, pySpans[0]) == "is_solvent"
    check pySpans[0].kind == chkFalse

  test "plain else lines receive NO red or green highlight":
    for elseLine in ["    } else {", "    else {", "    else:", "  } else { // fallback"]:
      check computeConditionHighlights(elseLine, branchTaken = true).len == 0
      check computeConditionHighlights(elseLine, branchTaken = false).len == 0

  test "else if and elif highlight only their condition expression":
    let elseIfLine = "    } else if vault_u64 >= min_reserve {"
    let spans = computeConditionHighlights(elseIfLine, branchTaken = true)
    check spans.len == 1
    check sliceSpan(elseIfLine, spans[0]) == "vault_u64 >= min_reserve"
    check spans[0].kind == chkTrue

    let elifLine = "  elif count > 0:"
    let elifSpans = computeConditionHighlights(elifLine, branchTaken = false)
    check elifSpans.len == 1
    check sliceSpan(elifLine, elifSpans[0]) == "count > 0"
    check elifSpans[0].kind == chkFalse

  test "compound && with a=true and b=false highlights green + red on the same line":
    let line = "    if a && b {"
    let vals = {"a": "true", "b": "false"}.toTable
    let spans = computeConditionHighlights(line, branchTaken = false, varValues = vals)
    check spans.len == 2
    check sliceSpan(line, spans[0]) == "a"
    check spans[0].kind == chkTrue
    check sliceSpan(line, spans[1]) == "b"
    check spans[1].kind == chkFalse

  test "compound && short-circuits when first condition is false (red + skipped)":
    let line = "    if a && b {"
    let vals = {"a": "false", "b": "true"}.toTable
    let spans = computeConditionHighlights(line, branchTaken = false, varValues = vals)
    check spans.len == 2
    check sliceSpan(line, spans[0]) == "a"
    check spans[0].kind == chkFalse
    check sliceSpan(line, spans[1]) == "b"
    check spans[1].kind == chkSkipped

  test "compound && when branch is taken highlights every sub-condition green":
    let line = "    if note.is_active && vault_u64 >= total_debit {"
    let spans = computeConditionHighlights(line, branchTaken = true)
    check spans.len == 2
    check sliceSpan(line, spans[0]) == "note.is_active"
    check spans[0].kind == chkTrue
    check sliceSpan(line, spans[1]) == "vault_u64 >= total_debit"
    check spans[1].kind == chkTrue

  test "compound || with a=false and b=true highlights red + green on the same line":
    let line = "    if is_paused || vault_u64 >= total_debit {"
    let vals = {"is_paused": "false", "vault_u64": "1000", "total_debit": "210"}.toTable
    let spans = computeConditionHighlights(line, branchTaken = true, varValues = vals)
    check spans.len == 2
    check sliceSpan(line, spans[0]) == "is_paused"
    check spans[0].kind == chkFalse
    check sliceSpan(line, spans[1]) == "vault_u64 >= total_debit"
    check spans[1].kind == chkTrue

  test "compound || short-circuits when first condition is true (green + skipped)":
    let line = "    if is_admin || has_token {"
    let vals = {"is_admin": "true", "has_token": "false"}.toTable
    let spans = computeConditionHighlights(line, branchTaken = true, varValues = vals)
    check spans.len == 2
    check sliceSpan(line, spans[0]) == "is_admin"
    check spans[0].kind == chkTrue
    check sliceSpan(line, spans[1]) == "has_token"
    check spans[1].kind == chkSkipped

  test "compound || when branch is not taken marks every sub-condition red":
    let line = "    if is_admin || has_token {"
    let spans = computeConditionHighlights(line, branchTaken = false)
    check spans.len == 2
    check sliceSpan(line, spans[0]) == "is_admin"
    check spans[0].kind == chkFalse
    check sliceSpan(line, spans[1]) == "has_token"
    check spans[1].kind == chkFalse

  test "word operators `and` / `or` (Nim/Python) support green + red on same line":
    let andLine = "  if note.is_active and debit <= remaining_vault:"
    let vals = {"note": "Note { amount: 420, is_active: true }", "debit": "430", "remaining_vault": "180"}.toTable
    let andSpans = computeConditionHighlights(andLine, branchTaken = false, varValues = vals)
    check andSpans.len == 2
    check sliceSpan(andLine, andSpans[0]) == "note.is_active"
    check andSpans[0].kind == chkTrue
    check sliceSpan(andLine, andSpans[1]) == "debit <= remaining_vault"
    check andSpans[1].kind == chkFalse

    let orLine = "  if not ready or retries >= max_retries:"
    let orVals = {"ready": "true", "retries": "3", "max_retries": "3"}.toTable
    let orSpans = computeConditionHighlights(orLine, branchTaken = true, varValues = orVals)
    check orSpans.len == 2
    check sliceSpan(orLine, orSpans[0]) == "not ready"
    check orSpans[0].kind == chkFalse
    check sliceSpan(orLine, orSpans[1]) == "retries >= max_retries"
    check orSpans[1].kind == chkTrue

  test "Noir compound boolean `&` highlights true + false sub-conditions on the same line":
    let noirLine = "        if note.is_active & (debit <= 250) {"
    let vals = {"note": "Note { amount: 600, is_active: true }", "debit": "610"}.toTable
    let spans = computeConditionHighlights(noirLine, branchTaken = false, varValues = vals)
    check spans.len == 2
    check sliceSpan(noirLine, spans[0]) == "note.is_active"
    check spans[0].kind == chkTrue
    check sliceSpan(noirLine, spans[1]) == "debit <= 250"
    check spans[1].kind == chkFalse

  test "Noir positional struct `Note(250, true)` resolves boolean field in compound `&`":
    let noirLine = "        if note.is_active & (debit <= 250) {"
    let vals = {"note": "Note(250, true)", "debit": "260"}.toTable
    let spans = computeConditionHighlights(noirLine, branchTaken = false, varValues = vals)
    check spans.len == 2
    check sliceSpan(noirLine, spans[0]) == "note.is_active"
    check spans[0].kind == chkTrue
    check sliceSpan(noirLine, spans[1]) == "debit <= 250"
    check spans[1].kind == chkFalse

    # Multiple booleans in positional tuple remain ambiguous (never mis-guess).
    let ambigVals = {"note": "Note(250, true, false)", "debit": "260"}.toTable
    let ambigSpans = computeConditionHighlights(noirLine, branchTaken = false, varValues = ambigVals)
    check ambigSpans.len == 2
    check ambigSpans[0].kind == chkFalse
    check ambigSpans[1].kind == chkSkipped

  test "standalone boolean comparison expression highlights inline green/red with arithmetic operands":
    let line = "        (vault_u64 - total_debit) >= min_reserve"
    let trueVals = {"vault_u64": "1000", "total_debit": "730", "min_reserve": "50"}.toTable
    let trueSpans = computeBooleanExprHighlights(line, varValues = trueVals)
    check trueSpans.len == 1
    check sliceSpan(line, trueSpans[0]) == "(vault_u64 - total_debit) >= min_reserve"
    check trueSpans[0].kind == chkTrue

    let falseVals = {"vault_u64": "1000", "total_debit": "980", "min_reserve": "50"}.toTable
    let falseSpans = computeBooleanExprHighlights(line, varValues = falseVals)
    check falseSpans.len == 1
    check sliceSpan(line, falseSpans[0]) == "(vault_u64 - total_debit) >= min_reserve"
    check falseSpans[0].kind == chkFalse

    # Non-comparison statements and bare literals receive NO highlight.
    check computeBooleanExprHighlights("        false", varValues = trueVals).len == 0
    check computeBooleanExprHighlights("    let vault_u64 = vault_balance as u64;", varValues = trueVals).len == 0
    check computeBooleanExprHighlights("    if vault_u64 >= total_debit {", varValues = trueVals).len == 0
