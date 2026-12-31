## Headless ViewModel & row-projection test suite for multi-language
## per-condition inline Flow highlighting (`flow_condition_highlight`).
##
## Compiles and runs identically on BOTH C (`vm-unit`) and JS (`vm-unit-js`)
## with zero browser/Electron/DOM dependencies.

import std/[json, strutils, tables, unittest]

import ../../viewmodels/flow_condition_highlight
import ../../viewmodels/flow_vm
import ../../viewmodels/diff_document
import ../../viewmodels/review_flow_overlay
import ../../editor/[row_projection, document_version]
import ../../backend/[backend_service, mock_backend]
import ../../store/replay_data_store
import ../../../view_vocabulary/[editor_dom_frame, editor_replay_classes, editor_surface]
import ../../../../common/value_presentation
import isonim/core/signals
import isonim/viewmodel
import ../../../test_support/flow_condition_highlight_hooks

func sliceSpan(line: string; span: ConditionHighlightSpan): string =
  line[span.startCol - 1 ..< span.endCol - 1]

suite "multi-language per-condition Flow highlighting (shared ViewModel)":

  test "1. Noir: bitwise `&`, multi-line `if`, and standalone boolean comparison":
    let lines = @[
      "fn settle(note: Note, debit: u64, vault_u64: u64, total_debit: u64, min_reserve: u64) -> bool {",
      "    if note.is_active & (debit <= 250) {",
      "        true",
      "    }",
      "    if note.is_active &",
      "       (debit <= 250) {",
      "        true",
      "    }",
      "    (vault_u64 - total_debit) >= min_reserve",
      "}",
    ]
    let vals = {
      "note": "Note { amount: 600, is_active: true }",
      "debit": "610",
      "vault_u64": "1000",
      "total_debit": "730",
      "min_reserve": "50",
    }.toTable
    let planned = computeFileConditionHighlights(
      lines, "src/main.nr",
      {2: false, 5: false}.toTable,
      {2: vals, 5: vals}.toTable)
    # Single-line Noir `&`: note.is_active true, debit <= 250 false
    check planned.hasKey(2)
    check planned[2].len == 2
    check sliceSpan(lines[1], planned[2][0]) == "note.is_active"
    check planned[2][0].kind == chkTrue
    check sliceSpan(lines[1], planned[2][1]) == "debit <= 250"
    check planned[2][1].kind == chkFalse
    # Multi-line Noir `&`: line 5 has note.is_active (true), line 6 has debit <= 250 (false)
    check planned.hasKey(5)
    check planned[5].len == 1
    check sliceSpan(lines[4], planned[5][0]) == "note.is_active"
    check planned[5][0].kind == chkTrue
    check planned.hasKey(6)
    check planned[6].len == 1
    check sliceSpan(lines[5], planned[6][0]) == "debit <= 250"
    check planned[6][0].kind == chkFalse
    # Standalone boolean expression with arithmetic
    let exprSpans = computeBooleanExprHighlights(lines[8], varValues = vals, languageId = "noir")
    check exprSpans.len == 1
    check sliceSpan(lines[8], exprSpans[0]) == "(vault_u64 - total_debit) >= min_reserve"
    check exprSpans[0].kind == chkTrue

  test "2. Rust: compound &&, multi-line if, if let, lifetimes vs char literals":
    let lines = @[
      "fn check<'a>(s: &'a str, ch: char, a: bool, b: bool, opt: Option<i32>) {",
      "    if a && b {",
      "        println!(\"ok\");",
      "    }",
      "    if a &&",
      "       ch == '#' {",
      "        println!(\"hash\");",
      "    }",
      "    if let Some(x) = opt {",
      "        println!(\"{}\", x);",
      "    }",
      "    if let Some(x) = opt && x > 0 {",
      "        println!(\"{}\", x);",
      "    }",
      "}",
    ]
    let valsAB = {"a": "true", "b": "false"}.toTable
    let valsChar = {"a": "true", "ch": "'#'"}.toTable
    let valsLet = {"opt": "Some(5)", "x": "0"}.toTable
    let planned = computeFileConditionHighlights(
      lines, "src/lib.rs",
      {2: false, 5: true, 9: true, 12: false}.toTable,
      {2: valsAB, 5: valsChar, 9: valsLet, 12: valsLet}.toTable)
    check planned[2].len == 2
    check sliceSpan(lines[1], planned[2][0]) == "a"
    check planned[2][0].kind == chkTrue
    check sliceSpan(lines[1], planned[2][1]) == "b"
    check planned[2][1].kind == chkFalse

    # Multi-line with char literal '#' (must NOT be treated as comment in Rust!)
    check planned[5].len == 1
    check sliceSpan(lines[4], planned[5][0]) == "a"
    check planned[5][0].kind == chkTrue
    check planned[6].len == 1
    check sliceSpan(lines[5], planned[6][0]) == "ch == '#'"
    check planned[6][0].kind == chkTrue

    # `if let Some(x) = opt {`
    check planned[9].len == 1
    check sliceSpan(lines[8], planned[9][0]) == "let Some(x) = opt"
    check planned[9][0].kind == chkTrue

    # `if let Some(x) = opt && x > 0 {` with opt=Some(5) (true) and x=0 (false)
    check planned[12].len == 2
    check sliceSpan(lines[11], planned[12][0]) == "let Some(x) = opt"
    check planned[12][0].kind == chkTrue
    check sliceSpan(lines[11], planned[12][1]) == "x > 0"
    check planned[12][1].kind == chkFalse

    # Rust lifetime `'a` in expression must NOT confuse string/char lexing.
    let lifeLine = "    if is_valid::<'a>(x) && ready {"
    let lifeVals = {"is_valid::<'a>(x)": "true", "ready": "false"}.toTable
    let lifeSpans = computeConditionHighlights(lifeLine, branchTaken = false,
                                               varValues = lifeVals, languageId = "rust")
    check lifeSpans.len == 2
    check sliceSpan(lifeLine, lifeSpans[0]) == "is_valid::<'a>(x)"
    check lifeSpans[0].kind == chkTrue
    check sliceSpan(lifeLine, lifeSpans[1]) == "ready"
    check lifeSpans[1].kind == chkFalse

  test "3. C / C++: inline single-line body, C++17 init-clause, block comments":
    let lines = @[
      "int f(int a, int b, int x) {",
      "    if (a && b) return x;",
      "    if (auto v = compute(); v > 0) {",
      "        return v;",
      "    }",
      "    if (/* guard */ a > 0 && /* second */ b < 10) {",
      "        return 1;",
      "    }",
      "}",
    ]
    let vals1 = {"a": "true", "b": "false"}.toTable
    let vals2 = {"v": "7"}.toTable
    let vals3 = {"a": "5", "b": "20"}.toTable
    let planned = computeFileConditionHighlights(
      lines, "main.cpp",
      {2: false, 3: true, 6: false}.toTable,
      {2: vals1, 3: vals2, 6: vals3}.toTable)

    # Inline body `return x;` is EXCLUDED!
    check planned[2].len == 2
    check sliceSpan(lines[1], planned[2][0]) == "a"
    check planned[2][0].kind == chkTrue
    check sliceSpan(lines[1], planned[2][1]) == "b"
    check planned[2][1].kind == chkFalse

    # C++17 init clause `auto v = compute();` is EXCLUDED; ONLY `v > 0` highlighted!
    check planned[3].len == 1
    check sliceSpan(lines[2], planned[3][0]) == "v > 0"
    check planned[3][0].kind == chkTrue

    # Block comments inside condition are EXCLUDED!
    check planned[6].len == 2
    check sliceSpan(lines[5], planned[6][0]) == "a > 0"
    check planned[6][0].kind == chkTrue
    check sliceSpan(lines[5], planned[6][1]) == "b < 10"
    check planned[6][1].kind == chkFalse

  test "4. Python: single-quoted '#'-strings, elif in, multi-line (), inline body, is not None":
    let lines = @[
      "def handle(msg, count, x, items, ok):",
      "    if msg == 'a#b' and count > 0:",
      "        return 1",
      "    elif x in items:",
      "        return 2",
      "    if (",
      "        a and",
      "        b",
      "    ):",
      "        return 3",
      "    if ok: return 1",
      "    if x is not None and count == 0:",
      "        return 4",
    ]
    let v2 = {"msg": "'a#b'", "count": "0"}.toTable
    let v4 = {"x": "2", "items": "[1, 2, 3]"}.toTable
    let v6 = {"a": "true", "b": "false"}.toTable
    let v11 = {"ok": "true"}.toTable
    let v12 = {"x": "42", "count": "5"}.toTable
    let planned = computeFileConditionHighlights(
      lines, "handler.py",
      {2: false, 4: true, 6: false, 11: true, 12: false}.toTable,
      {2: v2, 4: v4, 6: v6, 11: v11, 12: v12}.toTable)

    # Single-quoted `'a#b'` does NOT truncate at `#`!
    check planned[2].len == 2
    check sliceSpan(lines[1], planned[2][0]) == "msg == 'a#b'"
    check planned[2][0].kind == chkTrue
    check sliceSpan(lines[1], planned[2][1]) == "count > 0"
    check planned[2][1].kind == chkFalse

    # `elif x in items:`
    check planned[4].len == 1
    check sliceSpan(lines[3], planned[4][0]) == "x in items"
    check planned[4][0].kind == chkTrue

    # Multi-line `if (\n  a and\n  b\n):` emits spans on lines 7 and 8!
    check not planned.hasKey(6)
    check planned[7].len == 1
    check sliceSpan(lines[6], planned[7][0]) == "a"
    check planned[7][0].kind == chkTrue
    check planned[8].len == 1
    check sliceSpan(lines[7], planned[8][0]) == "b"
    check planned[8][0].kind == chkFalse

    # Inline `if ok: return 1` highlights ONLY `ok`!
    check planned[11].len == 1
    check sliceSpan(lines[10], planned[11][0]) == "ok"
    check planned[11][0].kind == chkTrue

    # `x is not None` evaluates true when x=42, count == 0 evaluates false!
    check planned[12].len == 2
    check sliceSpan(lines[11], planned[12][0]) == "x is not None"
    check planned[12][0].kind == chkTrue
    check sliceSpan(lines[11], planned[12][1]) == "count == 0"
    check planned[12][1].kind == chkFalse

  test "5. JavaScript / TypeScript: ===/!==, single-quoted '//'-strings, multi-line, inline body":
    let lines = @[
      "function check(a: string, b: number | null, ok: boolean) {",
      "  if (a === 'x//y' && b !== null) {",
      "    return 1;",
      "  }",
      "  if (ok) return;",
      "  if (",
      "    a === 'x//y' ||",
      "    b !== null",
      "  ) {",
      "    return 2;",
      "  }",
      "}",
    ]
    let vals = {"a": "x//y", "b": "null", "ok": "true"}.toTable
    let planned = computeFileConditionHighlights(
      lines, "app.ts",
      {2: false, 5: true, 6: true}.toTable,
      {2: vals, 5: vals, 6: vals}.toTable)

    check planned[2].len == 2
    check sliceSpan(lines[1], planned[2][0]) == "a === 'x//y'"
    check planned[2][0].kind == chkTrue
    check sliceSpan(lines[1], planned[2][1]) == "b !== null"
    check planned[2][1].kind == chkFalse

    # Inline `if (ok) return;` highlights ONLY `ok`!
    check planned[5].len == 1
    check sliceSpan(lines[4], planned[5][0]) == "ok"
    check planned[5][0].kind == chkTrue

    # Multi-line `||` short-circuits: line 7 true, line 8 skipped!
    check planned[7].len == 1
    check sliceSpan(lines[6], planned[7][0]) == "a === 'x//y'"
    check planned[7][0].kind == chkTrue
    check planned[8].len == 1
    check sliceSpan(lines[7], planned[8][0]) == "b !== null"
    check planned[8][0].kind == chkSkipped

  test "6. Go: init-clause `if err := run(); err != nil`, multi-line, && short-circuit":
    let lines = @[
      "func process() error {",
      "    if err := run(); err != nil {",
      "        return err",
      "    }",
      "    if ready &&",
      "        count > 0 {",
      "        return nil",
      "    }",
      "    return nil",
      "}",
    ]
    let v2 = {"err": "nil"}.toTable
    let v5 = {"ready": "false", "count": "5"}.toTable
    let planned = computeFileConditionHighlights(
      lines, "worker.go",
      {2: false, 5: false}.toTable,
      {2: v2, 5: v5}.toTable)

    # Go init clause `err := run();` excluded!
    check planned[2].len == 1
    check sliceSpan(lines[1], planned[2][0]) == "err != nil"
    check planned[2][0].kind == chkFalse

    # Multi-line Go `&&` short-circuit: ready=false (red), count > 0 (skipped)
    check planned[5].len == 1
    check sliceSpan(lines[4], planned[5][0]) == "ready"
    check planned[5][0].kind == chkFalse
    check planned[6].len == 1
    check sliceSpan(lines[5], planned[6][0]) == "count > 0"
    check planned[6][0].kind == chkSkipped

  test "7. Nim: `if a and b:`, `elif not ready:`, multi-line, inline `if ok: return true`":
    let lines = @[
      "proc check(a, b, ready, ok: bool): bool =",
      "  if a and b:",
      "    return true",
      "  elif not ready:",
      "    return false",
      "  if a and",
      "     b:",
      "    return true",
      "  if ok: return true",
    ]
    let vals = {"a": "true", "b": "false", "ready": "false", "ok": "true"}.toTable
    let planned = computeFileConditionHighlights(
      lines, "check.nim",
      {2: false, 4: true, 6: false, 9: true}.toTable,
      {2: vals, 4: vals, 6: vals, 9: vals}.toTable)

    check planned[2].len == 2
    check sliceSpan(lines[1], planned[2][0]) == "a"
    check planned[2][0].kind == chkTrue
    check sliceSpan(lines[1], planned[2][1]) == "b"
    check planned[2][1].kind == chkFalse

    check planned[4].len == 1
    check sliceSpan(lines[3], planned[4][0]) == "not ready"
    check planned[4][0].kind == chkTrue

    check planned[6].len == 1
    check sliceSpan(lines[5], planned[6][0]) == "a"
    check planned[6][0].kind == chkTrue
    check planned[7].len == 1
    check sliceSpan(lines[6], planned[7][0]) == "b"
    check planned[7][0].kind == chkFalse

    check planned[9].len == 1
    check sliceSpan(lines[8], planned[9][0]) == "ok"
    check planned[9][0].kind == chkTrue

  test "8. Ruby: unless (inverted polarity), elsif, postfix `return if`, single-quoted '#'-string":
    let lines = @[
      "def run(empty, a, b, failed, tag)",
      "  unless empty",
      "    puts 'ok'",
      "  elsif a && b",
      "    puts 'both'",
      "  end",
      "  return if failed && tag == 'a#b'",
      "end",
    ]
    let v2 = {"empty": "false"}.toTable
    let v4 = {"a": "true", "b": "false"}.toTable
    let v7 = {"failed": "true", "tag": "a#b"}.toTable
    let planned = computeFileConditionHighlights(
      lines, "app.rb",
      {2: true, 4: false, 7: true}.toTable,
      {2: v2, 4: v4, 7: v7}.toTable)

    # `unless empty` taken => `empty` evaluated to FALSE (chkFalse)!
    check planned[2].len == 1
    check sliceSpan(lines[1], planned[2][0]) == "empty"
    check planned[2][0].kind == chkFalse

    # `elsif a && b`
    check planned[4].len == 2
    check sliceSpan(lines[3], planned[4][0]) == "a"
    check planned[4][0].kind == chkTrue
    check sliceSpan(lines[3], planned[4][1]) == "b"
    check planned[4][1].kind == chkFalse

    # Postfix `return if failed && tag == 'a#b'` (highlights condition, never `return`)
    check planned[7].len == 2
    check sliceSpan(lines[6], planned[7][0]) == "failed"
    check planned[7][0].kind == chkTrue
    check sliceSpan(lines[6], planned[7][1]) == "tag == 'a#b'"
    check planned[7][1].kind == chkTrue

  test "9. Lua: `if a and b then`, `elseif x ~= 0 then -- comment`, inline `if ok then return 1 end`":
    let lines = @[
      "local function f(a, b, x, ok)",
      "  if a and b then",
      "    return 0",
      "  elseif x ~= 0 then -- non-zero guard",
      "    return x",
      "  end",
      "  if ok then return 1 end",
      "end",
    ]
    let vals = {"a": "true", "b": "false", "x": "3", "ok": "true"}.toTable
    let planned = computeFileConditionHighlights(
      lines, "script.lua",
      {2: false, 4: true, 7: true}.toTable,
      {2: vals, 4: vals, 7: vals}.toTable)

    check planned[2].len == 2
    check sliceSpan(lines[1], planned[2][0]) == "a"
    check planned[2][0].kind == chkTrue
    check sliceSpan(lines[1], planned[2][1]) == "b"
    check planned[2][1].kind == chkFalse

    check planned[4].len == 1
    check sliceSpan(lines[3], planned[4][0]) == "x ~= 0"
    check planned[4][0].kind == chkTrue

    # Inline Lua body `return 1 end` is EXCLUDED!
    check planned[7].len == 1
    check sliceSpan(lines[6], planned[7][0]) == "ok"
    check planned[7][0].kind == chkTrue

  test "10. Solidity / Cairo / Move / Bash + direct call-expression value lookup":
    # Solidity
    let solLine = "        if (balance >= amount && !paused) {"
    let solVals = {"balance": "500", "amount": "100", "paused": "true"}.toTable
    let solSpans = computeConditionHighlights(solLine, branchTaken = false,
                                              varValues = solVals, languageId = "Vault.sol")
    check solSpans.len == 2
    check sliceSpan(solLine, solSpans[0]) == "balance >= amount"
    check solSpans[0].kind == chkTrue
    check sliceSpan(solLine, solSpans[1]) == "!paused"
    check solSpans[1].kind == chkFalse

    # Cairo
    let cairoLine = "    if is_valid(x) && amount > 0 {"
    let cairoVals = {"is_valid(x)": "true", "amount": "0"}.toTable
    let cairoSpans = computeConditionHighlights(cairoLine, branchTaken = false,
                                                varValues = cairoVals, languageId = "vault.cairo")
    check cairoSpans.len == 2
    check sliceSpan(cairoLine, cairoSpans[0]) == "is_valid(x)"
    check cairoSpans[0].kind == chkTrue
    check sliceSpan(cairoLine, cairoSpans[1]) == "amount > 0"
    check cairoSpans[1].kind == chkFalse

    # Move
    let moveLine = "        if (balance >= fee && active) {"
    let moveVals = {"balance": "50", "fee": "100", "active": "true"}.toTable
    let moveSpans = computeConditionHighlights(moveLine, branchTaken = false,
                                               varValues = moveVals, languageId = "coin.move")
    check moveSpans.len == 2
    check sliceSpan(moveLine, moveSpans[0]) == "balance >= fee"
    check moveSpans[0].kind == chkFalse
    check sliceSpan(moveLine, moveSpans[1]) == "active"
    check moveSpans[1].kind == chkSkipped

    # Bash `if [[ $a -eq 1 && $b -eq 2 ]]; then`
    let bashLine = "if [[ $a -eq 1 && $b -eq 2 ]]; then"
    let bashVals = {"a": "1", "b": "9"}.toTable
    let bashSpans = computeConditionHighlights(bashLine, branchTaken = false,
                                               varValues = bashVals, languageId = "deploy.sh")
    check bashSpans.len == 2
    check sliceSpan(bashLine, bashSpans[0]) == "$a -eq 1"
    check bashSpans[0].kind == chkTrue
    check sliceSpan(bashLine, bashSpans[1]) == "$b -eq 2"
    check bashSpans[1].kind == chkFalse

  test "11. Plain `else` across all syntaxes emits ZERO condition spans while untaken body dims":
    let elseLines = @[
      "    } else {",
      "    else:",
      "    else",
      "  } else { // fallback",
      "  else -- lua fallback",
    ]
    var outcomes = initTable[int, bool]()
    for i in 1 .. elseLines.len:
      outcomes[i] = false
    for lang in ["rust", "python", "ruby", "lua", "go", "nim", "cpp", "javascript"]:
      let planned = computeFileConditionHighlights(elseLines, lang, outcomes)
      check planned.len == 0

  test "12. Shared ViewModel + row_projection + editor_surface + replayRowRequests + reviewConditionDecorations":
    let docLines = @[
      "fn settle(a: bool, b: bool) {",
      "    if a && b {",
      "        run_taken();",
      "    } else {",
      "        run_else();",
      "    }",
      "}",
    ]
    let docText = docLines.join("\n")

    # Drive FlowVM with a real wire-shaped flow update.
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    let flowVM = createFlowVM(store)
    defer:
      flowVM.dispose()
      store.dispose()

    let flowUpdate = %*{
      "location": {
        "path": "src/settle.rs",
        "functionName": "settle",
        "functionFirst": 1,
        "functionLast": 7,
        "rrTicks": 10
      },
      "finished": true,
      "viewUpdates": [{
        "location": {
          "path": "src/settle.rs",
          "functionName": "settle",
          "functionFirst": 1,
          "functionLast": 7,
          "rrTicks": 10
        },
        "commentLines": [],
        "relevantStepCount": [2, 5],
        "branchesTaken": [[{
          "table": {"2": FlowWireNotTakenOrdinal, "4": FlowWireTakenOrdinal},
          "extents": {"2": {"firstLine": 3, "lastLine": 3}}
        }]],
        "loops": [],
        "loopIterationSteps": [],
        "steps": [{
          "stepCount": 1,
          "position": 2,
          "loop": 0,
          "iteration": 0,
          "rrTicks": 10,
          "exprOrder": ["a", "b"],
          "beforeValues": {
            "a": {"kind": 12, "b": true, "typ": {"kind": 12, "langType": "bool"}},
            "b": {"kind": 12, "b": false, "typ": {"kind": 12, "langType": "bool"}}
          },
          "afterValues": {},
          "events": []
        }]
      }]
    }
    flowVM.applyFlowUpdate(flowUpdate)

    # 1. FlowVM shared planner produces per-condition spans on line 2 and NONE on plain `else` line 4.
    let vmSpans = flowConditionHighlights(flowVM, "src/settle.rs", docLines, tick = 10, visible = true)
    check vmSpans.hasKey(2)
    check vmSpans[2].len == 2
    check sliceSpan(docLines[1], vmSpans[2][0]) == "a"
    check vmSpans[2][0].kind == chkTrue
    check sliceSpan(docLines[1], vmSpans[2][1]) == "b"
    check vmSpans[2][1].kind == chkFalse
    check not vmSpans.hasKey(4)

    # 2. row_projection round-trip (`decorationsForRow` -> `editorRowsOf` -> `EditorRow.conditionSpans`).
    let starts = projectionLineStarts(docText)
    var decs: seq[Decoration] = @[]
    var nextId = 0
    for idx in 0 ..< docLines.len:
      let ln = idx + 1
      let fState = flowStateOf(flowVM.styledLines.val, ln)
      let cSpans = vmSpans.getOrDefault(ln, @[])
      for d in decorationsForRow(emNone, eptNone, fState, @[], starts[idx], docLines[idx].len, nextId, cSpans):
        decs.add d
        inc nextId
    let rows = editorRowsOf(RowProjection(
      doc: docText, decorations: decorationSet(decs),
      firstLine: 1, viewportTop: 1, viewportHeight: 0, trailing: tlpKeep))
    check rows.len == docLines.len
    check rows[1].line == 2
    check rows[1].conditionSpans.len == 2
    check sliceSpan(rows[1].text, rows[1].conditionSpans[0]) == "a"
    check rows[1].conditionSpans[0].kind == chkTrue
    check sliceSpan(rows[1].text, rows[1].conditionSpans[1]) == "b"
    check rows[1].conditionSpans[1].kind == chkFalse
    # Untaken body (line 3) is dimmed (`efsNotTaken`) with zero condition spans.
    check rows[2].flow == efsNotTaken
    check rows[2].conditionSpans.len == 0
    # Plain `else` (line 4) has ZERO condition spans.
    check rows[3].conditionSpans.len == 0

    # 3. `replayRowRequests` emits exact inline column decorations for `conditionSpans`.
    let ix = buildLineIndex(docText, DocumentVersion(0))
    let reqs = replayRowRequests(rows, ix, docText)
    var sawCondTrue = false
    var sawCondFalse = false
    for r in reqs:
      if r.options.inlineClassName == FlowConditionTrueClass:
        sawCondTrue = true
        check not r.options.isWholeLine
        check docText[r.fromOffset ..< r.toOffset] == "a"
      elif r.options.inlineClassName == FlowConditionFalseClass:
        sawCondFalse = true
        check not r.options.isWholeLine
        check docText[r.fromOffset ..< r.toOffset] == "b"
    check sawCondTrue and sawCondFalse

    # 4. `reviewConditionDecorations` maps spans onto DiffDocument model lines.
    var diffLines: seq[DiffDocumentLine] = @[]
    for idx, txt in docLines:
      diffLines.add DiffDocumentLine(
        kind: dlkAdded, text: txt, newNumber: idx + 1, fileIndex: 0, hunkIndex: 0)
    let diffDoc = DiffDocument(lines: diffLines)
    let reviewDecs = reviewConditionDecorations(diffDoc, 0, vmSpans)
    check reviewDecs.len == 2
    check reviewDecs[0].modelLine == 2
    check reviewDecs[0].inlineClassName == FlowConditionTrueClass
    check docLines[1][reviewDecs[0].startColumn - 1 ..< reviewDecs[0].endColumn - 1] == "a"
    check reviewDecs[1].modelLine == 2
    check reviewDecs[1].inlineClassName == FlowConditionFalseClass
    check docLines[1][reviewDecs[1].startColumn - 1 ..< reviewDecs[1].endColumn - 1] == "b"
