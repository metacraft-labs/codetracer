## test_unified_syntax_core.nim — Challenging, Zero-Mock Headless Test Suite
## for CodeTracer's Unified Syntax Highlighting Core.
##
## Exercises REAL compiled Tree-sitter grammars (`libcodetracer_tui_grammars.a`),
## REAL persistent `Rope`s, REAL `ChangeSet`s, REAL `.scm` highlight/injection
## queries, REAL `ts_parser_set_included_ranges`, REAL Monarch Tier 2 lexers,
## and REAL `reconcile.nim` (`pkTreeSitter` & `pkSemanticTokens`), 100%
## headlessly (zero terminal, zero window, zero DOM).

import std/[monotimes, strutils, times, unittest]
from isonim_tui/text/width import displayWidth
import ../../../../common/assertion_tally
import ../../editor/[rope, change_set, document_version, reconcile]
import ../token_model
import ../semantic_layer
import ../injection_scanner
import ../syntax_backend
import ../syntax_highlight_vm
import ../ts_incremental
import ../rich_html_bridge
import ../../../../common/rich_html/[code_highlight, markdown_doc, doc_formats]
import ../../../test_support/rich_html_bridge_hooks

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

proc ms(d: Duration): float =
  d.inMicroseconds.float / 1000.0

proc buildBigNimDoc(targetLines: int): string =
  ## Generate a realistic `>= targetLines` Nim source file (~3.5-4.5 MB for
  ## 100,000 lines) with procs, types, loops, strings, comments, and constants.
  result = newStringOfCap(targetLines * 44)
  result.add "import std/[strutils, tables]\n\n"
  result.add "const MAX_LIMIT = 100_000\n\n"
  var lines = 4
  var fnIdx = 0
  while lines < targetLines:
    result.add "proc computeItem" & $fnIdx & "(input: int; label: string): int =\n"
    result.add "  # Compute weighted score for batch " & $fnIdx & " with bounds guard\n"
    result.add "  let baseVal = input * 3 + " & $(fnIdx mod 97) & "\n"
    result.add "  var acc = baseVal + len(label)\n"
    result.add "  if acc > MAX_LIMIT:\n"
    result.add "    echo \"overflow in computeItem: \", label\n"
    result.add "    return acc - 1\n"
    result.add "  result = acc + len(label) + 1\n\n"
    lines += 9
    inc fnIdx

proc encodeLspTokens(toks: openArray[tuple[line, startChar, length: int;
                                           stt: SemanticTokenType;
                                           mods: set[SemanticModifier]]]): seq[int] =
  result = newSeqOfCap[int](toks.len * 5)
  var prevLine = 0
  var prevChar = 0
  for t in toks:
    let dl = t.line - prevLine
    let dc = if dl == 0: t.startChar - prevChar else: t.startChar
    result.add dl
    result.add dc
    result.add t.length
    result.add ord(t.stt)
    result.add modifierBitmask(t.mods)
    prevLine = t.line
    prevChar = t.startChar

proc findSpanWithText(lineText: string; spans: seq[ResolvedSpan];
                      needle: string): tuple[found: bool, span: ResolvedSpan] =
  let pos = lineText.find(needle)
  if pos < 0:
    return (false, ResolvedSpan())
  let stop = pos + needle.len
  for sp in spans:
    if sp.startByte <= pos and sp.endByte >= stop:
      return (true, sp)
    if sp.startByte == pos and sp.endByte == stop:
      return (true, sp)
  (false, ResolvedSpan())

# Deterministic PRNG (xorshift32) for 200-edit fuzz equivalence
type FastRng = object
  state: uint32

proc initFastRng(seed: uint32): FastRng =
  FastRng(state: if seed == 0: 0xCAFEBABE'u32 else: seed)

proc nextU32(r: var FastRng): uint32 =
  var x = r.state
  x = x xor (x shl 13)
  x = x xor (x shr 17)
  x = x xor (x shl 5)
  r.state = x
  x

proc randInt(r: var FastRng; bound: int): int =
  if bound <= 1: return 0
  int(r.nextU32() mod uint32(bound))

proc utf8Boundary(s: string; pos: int): int =
  result = clamp(pos, 0, s.len)
  while result > 0 and result < s.len and (uint8(s[result]) and 0xC0'u8) == 0x80'u8:
    dec result

# ===========================================================================
suite "1. Real compiled .scm queries & Tree-sitter capture verification":
# ===========================================================================

  test "bundled .scm highlight and injection queries compile cleanly on real grammars":
    for lang in ["nim", "aiken", "cairo", "circom", "tolk"]:
      let q = getHighlightQuery(lang)
      let err = getHighlightQueryError(lang)
      checkpoint(lang & " highlight query error: " & err)
      ck err.len == 0
      ck q != nil
    for lang in ["nim", "cairo"]:
      let iq = getInjectionQuery(lang)
      let err = getInjectionQueryError(lang)
      checkpoint(lang & " injection query error: " & err)
      ck err.len == 0
      ck iq != nil

  test "Nim .scm queries produce accurate semantic & syntactic captures":
    let src = """
const MAX_COUNT = 42
proc greet(user: string; count: int): string =
  # Regular comment
  echo "hello", user
  result = user
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("sample.nim", src, tier1 = backend)
    let vp = vm.viewportHighlights(1, 5)
    let lines = vm.viewportLines(1, 5)
    ck vp.len == 5

    # Line 1: const MAX_COUNT = 42
    let fConst = findSpanWithText(lines[0], vp[0], "const")
    let fMax = findSpanWithText(lines[0], vp[0], "MAX_COUNT")
    let fNum = findSpanWithText(lines[0], vp[0], "42")
    ck fConst.found and fConst.span.class == tcKeyword
    ck fMax.found and fMax.span.class == tcType
    ck fNum.found and fNum.span.class == tcNumber

    # Line 2: proc greet(user: string; count: int): string =
    let fProc = findSpanWithText(lines[1], vp[1], "proc")
    let fGreet = findSpanWithText(lines[1], vp[1], "greet")
    let fUser = findSpanWithText(lines[1], vp[1], "user")
    let fInt = findSpanWithText(lines[1], vp[1], "int")
    ck fProc.found and fProc.span.class == tcKeyword
    ck fGreet.found and fGreet.span.hasSemantic and fGreet.span.semanticType == sttFunction
    ck fUser.found and fUser.span.class == tcVariable
    ck fInt.found and fInt.span.class == tcKeywordType

    # Line 4 & 5: echo, "hello", result
    let fEcho = findSpanWithText(lines[3], vp[3], "echo")
    let fStr = findSpanWithText(lines[3], vp[3], "\"hello\"")
    let fRes = findSpanWithText(lines[4], vp[4], "result")
    ck fEcho.found and fEcho.span.hasSemantic and smDefaultLibrary in fEcho.span.modifiers
    ck fStr.found and fStr.span.class == tcString
    ck fRes.found and fRes.span.class == tcVariable

# ===========================================================================
suite "2. 100,000-line big file incremental Rope parsing, O(viewport) query & 200-edit fuzz":
# ===========================================================================

  test "100,000-line Nim file: zero-flatten Rope TSInput, fast incremental edit & <5ms viewport":
    let bigText = buildBigNimDoc(100_000)
    let bigRope = initRope(bigText)
    let totalLines = bigRope.newlineCount + 1
    let docBytes = bigRope.len
    ck totalLines >= 100_000
    ck docBytes > 3_000_000

    let backend = newTreeSitterBackend()

    # Measure scratch full parse directly from Rope
    let tFull0 = getMonoTime()
    let vm = newSyntaxHighlightVM(bigRope, "huge_100k.nim", tier1 = backend)
    let fullMs = ms(getMonoTime() - tFull0)
    let fullReadBytes = vm.lastParseStats.readBytes
    ck vm.fullParseCount == 1
    ck fullReadBytes >= docBytes

    # Edit inside a proc body deep in the file (line 85,003 is `  var acc = ...`)
    # without flattening the Rope! Apply two consecutive edits to measure both
    # initial tree rebalance and steady-state per-keystroke incremental cost.
    let editLine0 = 85_003
    let editLineStart = vm.rope.lineStartOffset(editLine0)
    let editInsert1 = "  let addedWarmVar = 4242\n"
    let cs1 = changeSet(vm.rope.len, editLineStart, editLineStart, editInsert1)
    let tInc1 = getMonoTime()
    discard vm.applyChangeSet(cs1)
    let inc1Ms = ms(getMonoTime() - tInc1)

    let editLineStart2 = vm.rope.lineStartOffset(editLine0 + 1)
    let editInsert2 = "  let addedHotVar = 123456\n"
    let cs2 = changeSet(vm.rope.len, editLineStart2, editLineStart2, editInsert2)
    let tInc0 = getMonoTime()
    let changed = vm.applyChangeSet(cs2)
    let incMs = ms(getMonoTime() - tInc0)
    let incReadBytes = vm.lastParseStats.readBytes
    let incCallbacks = vm.lastParseStats.readCallbacks

    # Viewport query at line 85,000 (40 visible rows)
    let tVp0 = getMonoTime()
    let vpSpans = vm.viewportHighlights(85_000, 40)
    let vpMs = ms(getMonoTime() - tVp0)

    echo "  [100k-line Nim benchmark]"
    echo "    lines=", totalLines, "  bytes=", docBytes
    echo "    full parse:        ", fullMs.formatFloat(ffDecimal, 2),
         " ms (readBytes=", fullReadBytes, ")"
    echo "    first inc parse:   ", inc1Ms.formatFloat(ffDecimal, 2), " ms"
    echo "    steady inc parse:  ", incMs.formatFloat(ffDecimal, 2),
         " ms (readBytes=", incReadBytes, ", callbacks=", incCallbacks,
         ", ratio=", (incReadBytes.float * 100.0 / docBytes.float).formatFloat(ffDecimal, 4), "%)"
    echo "    viewport@85000(40): ", vpMs.formatFloat(ffDecimal, 3), " ms"

    # Prove zero full-document flattening: incremental readBytes << docBytes
    ck vm.incrementalParseCount == 2
    ck vm.lastParseStats.incremental
    ck incReadBytes > 0
    ck incReadBytes * 20 < docBytes # strictly < 5% of file read!
    ck changed.len > 0

    # Prove incremental parse is dramatically faster than full parse
    ck incMs < fullMs / 5.0

    # Prove O(viewport) query at line 85,000 is < 5 ms and returns real spans
    ck vpMs < 5.0
    ck vpSpans.len == 40
    let vpLines = vm.viewportLines(85_000, 40)
    var sawAddedVar = false
    for i, ln in vpLines:
      if "addedHotVar" in ln:
        let fLet = findSpanWithText(ln, vpSpans[i], "let")
        let fNum = findSpanWithText(ln, vpSpans[i], "123456")
        ck fLet.found and fLet.span.class == tcKeyword
        ck fNum.found and fNum.span.class == tcNumber
        sawAddedVar = true
    ck sawAddedVar

  test "200-edit fuzz equivalence: incremental VM == fresh scratch parse on every edit":
    # ~1,800-line Nim file so block comments can span >1,000 lines while keeping
    # 200 fresh scratch parses fast and thorough.
    let baseText = buildBigNimDoc(1_800)
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("fuzz_equiv.nim", baseText, tier1 = backend)
    var rng = initFastRng(0x5177A001'u32)
    var undoStack: seq[ChangeSet] = @[]
    var redoStack: seq[ChangeSet] = @[]
    var blockCommentOpen = false
    var blockCommentOpenPos = 0
    var blockCommentToggles = 0
    var utf8Edits = 0
    var undoRedoSteps = 0

    for step in 0 ..< 200:
      let curLen = vm.rope.len
      var cs: ChangeSet

      if step == 30 or step == 90 or step == 140:
        # Toggle a block comment `#[` ... `]#` spanning >1,000 lines!
        if not blockCommentOpen:
          let startPos = vm.rope.lineStartOffset(100)
          let endPos = vm.rope.lineStartOffset(1_250)
          let edits = @[
            Edit(fromPos: startPos, toPos: startPos, insert: "#[\n"),
            Edit(fromPos: endPos, toPos: endPos, insert: "]#\n")
          ]
          cs = changeSet(curLen, edits)
          blockCommentOpen = true
          blockCommentOpenPos = startPos
          inc blockCommentToggles
        else:
          # Remove opening `#[` and closing `]#`
          let sText = vm.rope.sliceBytes(blockCommentOpenPos,
                                         min(curLen, blockCommentOpenPos + 3))
          if sText == "#[\n":
            cs = changeSet(curLen, blockCommentOpenPos, blockCommentOpenPos + 3, "")
          else:
            cs = changeSet(curLen, 0, 0, "# toggle\n")
          blockCommentOpen = false
          inc blockCommentToggles
      elif step mod 17 == 5 and undoStack.len > 0:
        # Undo
        cs = undoStack.pop()
        if cs.length != curLen:
          cs = changeSet(curLen, 0, 0, "# undo-fallback\n")
        else:
          let docBefore = vm.rope.text
          redoStack.add cs.invert(docBefore)
          inc undoRedoSteps
      elif step mod 17 == 6 and redoStack.len > 0:
        # Redo
        cs = redoStack.pop()
        if cs.length != curLen:
          cs = changeSet(curLen, 0, 0, "# redo-fallback\n")
        else:
          inc undoRedoSteps
      else:
        let kind = rng.randInt(5)
        let targetLine = 5 + rng.randInt(max(1, vm.lineCount - 15))
        let ls = vm.rope.lineStartOffset(targetLine)
        let nextLs = if targetLine + 1 < vm.lineCount:
                       vm.rope.lineStartOffset(targetLine + 1)
                     else:
                       curLen
        let lineSlice = vm.rope.sliceBytes(ls, nextLs)
        case kind
        of 0:
          # Single-char ASCII typing inside line
          let rel = utf8Boundary(lineSlice, rng.randInt(max(1, lineSlice.len)))
          let ch = $char(ord('a') + rng.randInt(26))
          cs = changeSet(curLen, ls + rel, ls + rel, ch)
        of 1:
          # Multi-line paste of real Nim code
          let paste = "\nproc pastedFn" & $step & "(v: int): int =\n  let q = v + " &
                      $step & "\n  result = q * 2\n"
          cs = changeSet(curLen, ls, ls, paste)
        of 2:
          # Deletion of a small slice within line (UTF-8 boundary safe)
          let delStartRel = utf8Boundary(lineSlice, rng.randInt(max(1, lineSlice.len)))
          let delEndRel = utf8Boundary(lineSlice, min(lineSlice.len, delStartRel + 1 + rng.randInt(8)))
          if delEndRel > delStartRel and lineSlice[delStartRel ..< delEndRel] != "\n":
            cs = changeSet(curLen, ls + delStartRel, ls + delEndRel, "")
          else:
            cs = changeSet(curLen, ls, ls, "  # del-noop\n")
        of 3:
          # Multi-byte UTF-8 / CJK / emoji in comment & string literal
          let utf8Line = "  let msg" & $step & " = \"日本語🚀テスト\" # 漢字コメント\n"
          cs = changeSet(curLen, ls, ls, utf8Line)
          inc utf8Edits
        else:
          # Delete a whole line
          if nextLs > ls and vm.lineCount > 200:
            cs = changeSet(curLen, ls, nextLs, "")
          else:
            cs = changeSet(curLen, ls, ls, "  discard " & $step & "\n")

      # Save inverse for occasional undo
      if step mod 17 == 4:
        undoStack.add cs.invert(vm.rope.text)

      discard vm.applyChangeSet(cs)

      # Verify 100% EXACT viewport equivalence against a fresh scratch parse!
      # Check every single edit at a viewport overlapping the edited/middle area
      # (and also top/middle/bottom on key milestones).
      let checkFirst =
        if step in [30, 90, 140]: 600 # squarely inside the >1,000-line block comment!
        else: 1 + (step * 7) mod max(1, vm.lineCount - 35)
      let incVp = vm.viewportHighlights(checkFirst, 30)
      let freshVm = newSyntaxHighlightVM("fuzz_equiv.nim", vm.rope.text,
                                         tier1 = backend)
      let freshVp = freshVm.viewportHighlights(checkFirst, 30)
      if incVp != freshVp:
        checkpoint("MISMATCH at fuzz step " & $step & " viewport line " & $checkFirst)
        checkpoint("incVp=" & $incVp)
        checkpoint("freshVp=" & $freshVp)
      ck incVp == freshVp

    ck blockCommentToggles >= 3
    ck utf8Edits > 0
    ck undoRedoSteps > 0

# ===========================================================================
suite "3. Nested grammars, recursive depth >= 2 injections & error isolation":
# ===========================================================================

  test "Markdown with disjoint Nim, Aiken, Cairo (TS) and Python (Monarch) blocks":
    let mdDoc = """# Multi-Language Architecture

Inline `code_ref` in prose.

```nim
proc doubleVal(x: int): int =
  result = x * 2
```

Some prose between blocks.

```aiken
pub fn verify_sig(x: Int) -> Bool {
  let y = x + 1
  y > 0
}
```

```cairo
fn add_felt(a: felt252, b: felt252) -> felt252 {
    return a + b;
}
```

```python
def greet_py(name):
    return "hi " + name
```
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("doc.md", mdDoc, tier1 = backend)
    let total = vm.lineCount
    let vp = vm.viewportHighlights(1, total)
    let lines = vm.viewportLines(1, total)

    # Check Markdown heading outside blocks
    ck vp[0].len > 0
    ck vp[0][0].languageId == "markdown"

    # Verify Nim block (Tier 1 Tree-sitter .scm captures!)
    var foundNim, foundAiken, foundCairo, foundPython = false
    for i, ln in lines:
      if "proc doubleVal" in ln:
        let fProc = findSpanWithText(ln, vp[i], "proc")
        let fInt = findSpanWithText(ln, vp[i], "int")
        ck fProc.found and fProc.span.class == tcKeyword and
           fProc.span.layer == hlInjection and fProc.span.languageId == "nim"
        ck fInt.found and fInt.span.class == tcKeywordType and
           fInt.span.languageId == "nim"
        foundNim = true
      elif "pub fn verify_sig" in ln:
        let fPub = findSpanWithText(ln, vp[i], "pub")
        let fFn = findSpanWithText(ln, vp[i], "fn")
        ck fPub.found and fPub.span.class == tcKeyword and
           fPub.span.layer == hlInjection and fPub.span.languageId == "aiken"
        ck fFn.found and fFn.span.class == tcKeyword and
           fFn.span.languageId == "aiken"
        foundAiken = true
      elif "return a + b" in ln:
        let fRet = findSpanWithText(ln, vp[i], "return")
        ck fRet.found and fRet.span.class == tcKeyword and
           fRet.span.layer == hlInjection and fRet.span.languageId == "cairo"
        foundCairo = true
      elif "def greet_py" in ln:
        let fDef = findSpanWithText(ln, vp[i], "def")
        ck fDef.found and fDef.span.class == tcKeyword and
           fDef.span.layer == hlInjection and fDef.span.languageId == "python"
        foundPython = true
    ck foundNim and foundAiken and foundCairo and foundPython

  test "Org-mode, AsciiDoc, reST, and HTML nested injections":
    let orgDoc = """* Org Heading
#+begin_src nim
let orgVar = 99
#+end_src

#+begin_src rust
fn rust_ok() -> i32 { 7 }
#+end_src
"""
    let backend = newTreeSitterBackend()
    let orgVm = newSyntaxHighlightVM("notes.org", orgDoc, tier1 = backend)
    let orgVp = orgVm.viewportHighlights(1, orgVm.lineCount)
    let orgLines = orgVm.viewportLines(1, orgVm.lineCount)
    ck orgVp[0].len > 0 and orgVp[0][0].class == tcMetatag # * Org Heading
    let fLet = findSpanWithText(orgLines[2], orgVp[2], "let")
    ck fLet.found and fLet.span.class == tcKeyword and fLet.span.languageId == "nim"
    let fRustFn = findSpanWithText(orgLines[6], orgVp[6], "fn")
    ck fRustFn.found and fRustFn.span.class == tcKeyword and fRustFn.span.languageId == "rust"

    let adocDoc = """= AsciiDoc Title

[source,nim]
----
proc adocFn(): int = 5
----
"""
    let adocVm = newSyntaxHighlightVM("guide.adoc", adocDoc, tier1 = backend)
    let adocVp = adocVm.viewportHighlights(1, adocVm.lineCount)
    let adocLines = adocVm.viewportLines(1, adocVm.lineCount)
    let fAdocProc = findSpanWithText(adocLines[4], adocVp[4], "proc")
    ck fAdocProc.found and fAdocProc.span.class == tcKeyword and
       fAdocProc.span.languageId == "nim"

    let rstDoc = """.. code-block:: nim

   let rstVal = 123
"""
    let rstVm = newSyntaxHighlightVM("doc.rst", rstDoc, tier1 = backend)
    let rstVp = rstVm.viewportHighlights(1, rstVm.lineCount)
    let rstLines = rstVm.viewportLines(1, rstVm.lineCount)
    let fRstLet = findSpanWithText(rstLines[2], rstVp[2], "let")
    ck fRstLet.found and fRstLet.span.class == tcKeyword and
       fRstLet.span.languageId == "nim"

    let htmlDoc = """<html>
<script>
const answer = 42;
</script>
<style>
body { color: red; }
</style>
</html>
"""
    let htmlVm = newSyntaxHighlightVM("page.html", htmlDoc, tier1 = backend)
    let htmlVp = htmlVm.viewportHighlights(1, htmlVm.lineCount)
    let htmlLines = htmlVm.viewportLines(1, htmlVm.lineCount)
    let fConstJs = findSpanWithText(htmlLines[2], htmlVp[2], "const")
    ck fConstJs.found and fConstJs.span.class == tcKeyword and
       fConstJs.span.languageId == "javascript"

  test "Recursive depth >= 2 injection: Nim -> ## Markdown doc-comment -> ```nim & ```aiken":
    let nimDoc = """## Module Documentation
##
## # Usage Example
##
## ```nim
## let innerVal: int = 77
## echo innerVal
## ```
##
## ```aiken
## pub fn inner_check(x: Int) -> Bool {
##   x > 0
## }
## ```
proc outerHost*(n: int): int =
  result = n + 1
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("documented.nim", nimDoc, tier1 = backend)

    # Confirm scanner discovered BOTH depth-1 markdown and depth-2 nim/aiken
    var sawDepth1Md = false
    var sawDepth2Nim = false
    var sawDepth2Aiken = false
    for reg in vm.injections:
      if reg.depth == 1 and reg.languageId == "markdown": sawDepth1Md = true
      if reg.depth == 2 and reg.languageId == "nim":
        sawDepth2Nim = true
        # Multi-line `## ` stripped into disjoint subRanges!
        ck reg.subRanges.len >= 2
      if reg.depth == 2 and reg.languageId == "aiken": sawDepth2Aiken = true
    ck sawDepth1Md and sawDepth2Nim and sawDepth2Aiken

    let vp = vm.viewportHighlights(1, vm.lineCount)
    let lines = vm.viewportLines(1, vm.lineCount)

    # Layer 1 (depth 0): outer Nim code
    var sawOuter, sawDocHeading, sawInnerNim, sawInnerAiken = false
    for i, ln in lines:
      if "proc outerHost" in ln:
        let fProc = findSpanWithText(ln, vp[i], "proc")
        ck fProc.found and fProc.span.class == tcKeyword and
           fProc.span.layer == hlTreeSitter and fProc.span.languageId == "nim"
        sawOuter = true
      elif "# Usage Example" in ln:
        # Depth 1 Markdown inside `## `
        let fHdr = findSpanWithText(ln, vp[i], "# Usage Example")
        ck fHdr.found and fHdr.span.languageId == "markdown"
        sawDocHeading = true
      elif "let innerVal: int = 77" in ln:
        # Depth 2 Nim parsed via `ts_parser_set_included_ranges`!
        let fLet = findSpanWithText(ln, vp[i], "let")
        let fInt = findSpanWithText(ln, vp[i], "int")
        let f77 = findSpanWithText(ln, vp[i], "77")
        ck fLet.found and fLet.span.class == tcKeyword and
           fLet.span.layer == hlInjection and fLet.span.languageId == "nim"
        ck fInt.found and fInt.span.class == tcKeywordType and
           fInt.span.layer == hlInjection
        ck f77.found and f77.span.class == tcNumber and
           f77.span.layer == hlInjection
        sawInnerNim = true
      elif "pub fn inner_check" in ln:
        # Depth 2 Aiken inside `## `
        let fPub = findSpanWithText(ln, vp[i], "pub")
        let fFn = findSpanWithText(ln, vp[i], "fn")
        ck fPub.found and fPub.span.class == tcKeyword and
           fPub.span.layer == hlInjection and fPub.span.languageId == "aiken"
        ck fFn.found and fFn.span.class == tcKeyword and
           fFn.span.languageId == "aiken"
        sawInnerAiken = true
    ck sawOuter and sawDocHeading and sawInnerNim and sawInnerAiken

  test "Dynamic fence splitting & syntax-error isolation between sibling blocks":
    let mdDoc = """# Error Isolation Test

```nim
let broken = "unterminated string without closing quote
proc badSyntax(
```

Middle prose paragraph.

```nim
proc healthyBlock(x: int): int =
  let okVal = x + 42
  result = okVal
```
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("isolated.md", mdDoc, tier1 = backend)
    let vp = vm.viewportHighlights(1, vm.lineCount)
    let lines = vm.viewportLines(1, vm.lineCount)

    # Block #2 MUST be 100% accurately highlighted despite syntax error in Block #1!
    var sawHealthy = false
    for i, ln in lines:
      if "proc healthyBlock" in ln:
        let fProc = findSpanWithText(ln, vp[i], "proc")
        let fInt = findSpanWithText(ln, vp[i], "int")
        ck fProc.found and fProc.span.class == tcKeyword and
           fProc.span.layer == hlInjection and fProc.span.languageId == "nim"
        ck fInt.found and fInt.span.class == tcKeywordType
        sawHealthy = true
      elif "let okVal = x + 42" in ln:
        let fLet = findSpanWithText(ln, vp[i], "let")
        let f42 = findSpanWithText(ln, vp[i], "42")
        ck fLet.found and fLet.span.class == tcKeyword
        ck f42.found and f42.span.class == tcNumber
    ck sawHealthy

    # Dynamic fence edit: close block #1 earlier by inserting ``` right after line 4
    let insertPos = vm.rope.lineStartOffset(4)
    let splitCs = changeSet(vm.rope.len, insertPos, insertPos, "```\n\nSplit prose\n\n```nim\n")
    discard vm.applyChangeSet(splitCs)
    ck vm.injections.len == 3 # Block #1 split into two + Block #2!

    # Delete the inserted split back out -> back to 2 blocks
    let undoCs = changeSet(vm.rope.len, insertPos,
                           insertPos + "```\n\nSplit prose\n\n```nim\n".len, "")
    discard vm.applyChangeSet(undoCs)
    ck vm.injections.len == 2

# ===========================================================================
suite "3b. Nested-Grammar Hardening (Incremental Edits, HTML JS/CSS/Comments, Semantic Overlay & Boundary-Crossing)":
# ===========================================================================

  test "Incremental edit INSIDE nested Nim block #1 preserves sibling Aiken/Cairo/Python & outer Markdown":
    let mdDoc = """# Outer Architecture Doc

## Section 1: Nim Core

```nim
proc computeSum(a: int; b: int): int =
  let base = a + b
  result = base
```

## Section 2: Aiken Validator

```aiken
pub fn check_limit(v: Int) -> Bool {
  let ok = v > 10
  ok
}
```

## Section 3: Cairo Kernel

```cairo
fn scale_felt(x: felt252) -> felt252 {
    return x * 2;
}
```

## Section 4: Python Driver

```python
def run_driver(tag):
    return "ok:" + tag
```
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("multi_edit.md", mdDoc, tier1 = backend)
    ck vm.injections.len == 4
    let beforeVp = vm.viewportHighlights(1, vm.lineCount)
    let beforeLines = vm.viewportLines(1, vm.lineCount)

    # Record baseline spans for sibling Aiken, Cairo, Python blocks and outer heading
    var baseAikenSpans, baseCairoSpans, basePySpans: seq[ResolvedSpan]
    for i, ln in beforeLines:
      if "pub fn check_limit" in ln: baseAikenSpans = beforeVp[i]
      elif "return x * 2" in ln: baseCairoSpans = beforeVp[i]
      elif "def run_driver" in ln: basePySpans = beforeVp[i]
    let baseHeadingSpans = beforeVp[0]
    ck baseAikenSpans.len > 0 and baseCairoSpans.len > 0 and basePySpans.len > 0

    # Apply incremental edit INSIDE Nim block #1 (right after `let base = a + b\n`)
    let targetNeedle = "  let base = a + b\n"
    let needlePos = vm.rope.text.find(targetNeedle)
    ck needlePos >= 0
    let insertAt = needlePos + targetNeedle.len
    let insertCode = "  let boosted: int = base + 777\n  echo \"nim-updated\"\n"
    let incBefore = vm.incrementalParseCount
    discard vm.applyChangeSet(changeSet(vm.rope.len, insertAt, insertAt, insertCode))
    ck vm.incrementalParseCount == incBefore + 1

    let afterVp = vm.viewportHighlights(1, vm.lineCount)
    let afterLines = vm.viewportLines(1, vm.lineCount)

    # 1. Outer Markdown heading untouched
    ck afterVp[0] == baseHeadingSpans
    ck afterVp[0][0].languageId == "markdown"

    # 2. Newly inserted Nim lines are accurately parsed by child Tree-sitter tree!
    var sawBoosted, sawEchoStr, sawAikenUnchanged, sawCairoUnchanged, sawPyUnchanged = false
    for i, ln in afterLines:
      if "let boosted: int = base + 777" in ln:
        let fLet = findSpanWithText(ln, afterVp[i], "let")
        let fInt = findSpanWithText(ln, afterVp[i], "int")
        let f777 = findSpanWithText(ln, afterVp[i], "777")
        ck fLet.found and fLet.span.class == tcKeyword and
           fLet.span.layer == hlInjection and fLet.span.languageId == "nim"
        ck fInt.found and fInt.span.class == tcKeywordType and
           fInt.span.languageId == "nim"
        ck f777.found and f777.span.class == tcNumber and
           f777.span.languageId == "nim"
        sawBoosted = true
      elif "echo \"nim-updated\"" in ln:
        let fStr = findSpanWithText(ln, afterVp[i], "\"nim-updated\"")
        ck fStr.found and fStr.span.class == tcString and
           fStr.span.layer == hlInjection and fStr.span.languageId == "nim"
        sawEchoStr = true
      elif "pub fn check_limit" in ln:
        ck afterVp[i] == baseAikenSpans
        sawAikenUnchanged = true
      elif "return x * 2" in ln:
        ck afterVp[i] == baseCairoSpans
        sawCairoUnchanged = true
      elif "def run_driver" in ln:
        ck afterVp[i] == basePySpans
        sawPyUnchanged = true
    ck sawBoosted and sawEchoStr
    ck sawAikenUnchanged and sawCairoUnchanged and sawPyUnchanged

    # 3. 100% equivalence with a fresh scratch parse of the edited document!
    let fresh = newSyntaxHighlightVM("multi_edit.md", vm.rope.text, tier1 = backend)
    ck afterVp == fresh.viewportHighlights(1, fresh.lineCount)

  test "HTML <script> (JS) + <style> (CSS) + multi-line comments resolve cleanly without leakage":
    let htmlDoc = """<!DOCTYPE html>
<html>
<!--
  Multi-line HTML comment containing fake <script>const fake = 1;</script>
  and fake <style>body { color: red; }</style> that MUST NOT inject!
-->
<head>
<style>
/* Multi-line CSS comment
   inside style block */
.card {
  color: #22d3ee;
  padding: 16px;
}
</style>
</head>
<body>
<div class="card">Host HTML after style</div>
<script>
const threshold = 42;
function greet(name) {
  return "hello " + name;
}
</script>
<footer>Host HTML after script</footer>
</body>
</html>
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("nested_web.html", htmlDoc, tier1 = backend)

    # Exactly 2 real injections (1 css + 1 javascript) — commented tags did NOT inject!
    ck vm.injections.len == 2
    ck vm.injections[0].languageId == "css"
    ck vm.injections[1].languageId == "javascript"

    let vp = vm.viewportHighlights(1, vm.lineCount)
    let lines = vm.viewportLines(1, vm.lineCount)

    var sawHtmlCmt, sawCssCmt, sawCssSel, sawCssProp, sawCssHex, sawCssPx = false
    var sawHostAfterStyle, sawJsConst, sawJsFn, sawJsStr, sawHostAfterScript = false
    for i, ln in lines:
      if "fake <script>const fake" in ln:
        # Must be HTML comment, NOT javascript injection!
        ck vp[i].len > 0
        for sp in vp[i]:
          ck sp.class == tcComment and sp.languageId == "html"
        sawHtmlCmt = true
      elif "inside style block */" in ln:
        let fCmt = findSpanWithText(ln, vp[i], "inside style block */")
        ck fCmt.found and fCmt.span.class == tcComment and
           fCmt.span.layer == hlInjection and fCmt.span.languageId == "css"
        sawCssCmt = true
      elif ".card {" in ln:
        let fSel = findSpanWithText(ln, vp[i], ".card")
        ck fSel.found and fSel.span.class == tcType and
           fSel.span.layer == hlInjection and fSel.span.languageId == "css"
        sawCssSel = true
      elif "color: #22d3ee;" in ln:
        let fProp = findSpanWithText(ln, vp[i], "color")
        let fHex = findSpanWithText(ln, vp[i], "#22d3ee")
        ck fProp.found and fProp.span.class == tcVariable and fProp.span.languageId == "css"
        ck fHex.found and fHex.span.class == tcNumber and fHex.span.languageId == "css"
        sawCssProp = true
        sawCssHex = true
      elif "padding: 16px;" in ln:
        let fPx = findSpanWithText(ln, vp[i], "16px")
        ck fPx.found and fPx.span.class == tcNumber and fPx.span.languageId == "css"
        sawCssPx = true
      elif "<div class=\"card\">Host HTML after style</div>" in ln:
        # Zero CSS leakage after </style>!
        let fDiv = findSpanWithText(ln, vp[i], "<div class=\"card\">")
        ck fDiv.found and fDiv.span.class == tcTag and fDiv.span.languageId == "html"
        for sp in vp[i]:
          ck sp.languageId == "html"
        sawHostAfterStyle = true
      elif "const threshold = 42;" in ln:
        let fConst = findSpanWithText(ln, vp[i], "const")
        let f42 = findSpanWithText(ln, vp[i], "42")
        ck fConst.found and fConst.span.class == tcKeyword and
           fConst.span.layer == hlInjection and fConst.span.languageId == "javascript"
        ck f42.found and f42.span.class == tcNumber and f42.span.languageId == "javascript"
        sawJsConst = true
      elif "function greet(name)" in ln:
        let fFn = findSpanWithText(ln, vp[i], "function")
        ck fFn.found and fFn.span.class == tcKeyword and fFn.span.languageId == "javascript"
        sawJsFn = true
      elif "return \"hello \"" in ln:
        let fStr = findSpanWithText(ln, vp[i], "\"hello \"")
        ck fStr.found and fStr.span.class == tcString and fStr.span.languageId == "javascript"
        sawJsStr = true
      elif "<footer>Host HTML after script</footer>" in ln:
        # Zero JS leakage after </script>!
        let fFoot = findSpanWithText(ln, vp[i], "<footer>")
        ck fFoot.found and fFoot.span.class == tcTag and fFoot.span.languageId == "html"
        for sp in vp[i]:
          ck sp.languageId == "html"
        sawHostAfterScript = true

    ck sawHtmlCmt and sawCssCmt and sawCssSel and sawCssProp and sawCssHex and sawCssPx
    ck sawHostAfterStyle and sawJsConst and sawJsFn and sawJsStr and sawHostAfterScript

  test "LSP Semantic Tokens overlaid INSIDE nested Markdown ```nim block refine TS without clobbering":
    let mdDoc = """# Embedded Semantic Token Guide

Prose before block.

```nim
macro traceBlock(body: untyped): untyped = body
proc inspect(argVal: int): int =
  let frozenVal = argVal + 10
  traceBlock:
    result = frozenVal
```

Prose after block.
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("guide_sem.md", mdDoc, tier1 = backend)
    let lines = vm.viewportLines(1, vm.lineCount)

    # Locate exact line indices inside the fenced Nim block
    var macroLine, procLine, letLine, callLine = -1
    for i, ln in lines:
      if "macro traceBlock" in ln: macroLine = i
      elif "proc inspect(argVal" in ln: procLine = i
      elif "let frozenVal = argVal" in ln: letLine = i
      elif "traceBlock:" in ln: callLine = i
    ck macroLine > 0 and procLine > macroLine and letLine > procLine and callLine > letLine

    let semPayload = encodeLspTokens([
      (macroLine, lines[macroLine].find("traceBlock"), "traceBlock".len,
       sttMacro, {smDeclaration, smDefinition}),
      (procLine, lines[procLine].find("argVal"), "argVal".len,
       sttParameter, {smDeclaration}),
      (letLine, lines[letLine].find("frozenVal"), "frozenVal".len,
       sttVariable, {smReadonly, smDeclaration}),
      (letLine, lines[letLine].find("argVal"), "argVal".len,
       sttParameter, {}),
      (callLine, lines[callLine].find("traceBlock"), "traceBlock".len,
       sttMacro, {}),
    ])
    let rangeStart = vm.rope.lineStartOffset(macroLine)
    let rangeEnd = vm.rope.lineStartOffset(callLine + 1)
    ck vm.applySemanticTokensRange(semPayload, rangeStart, rangeEnd)

    let vp = vm.viewportHighlights(1, vm.lineCount)

    # 1. Semantic tokens refine the injected Nim identifiers with exact metadata & languageId="nim"
    let fMacroCall = findSpanWithText(lines[callLine], vp[callLine], "traceBlock")
    ck fMacroCall.found and fMacroCall.span.layer == hlSemantic and
       fMacroCall.span.hasSemantic and fMacroCall.span.semanticType == sttMacro and
       fMacroCall.span.class == tcTag and fMacroCall.span.languageId == "nim"

    let fParam = findSpanWithText(lines[procLine], vp[procLine], "argVal")
    ck fParam.found and fParam.span.layer == hlSemantic and
       fParam.span.semanticType == sttParameter and
       smDeclaration in fParam.span.modifiers and fParam.span.languageId == "nim"

    let fFrozen = findSpanWithText(lines[letLine], vp[letLine], "frozenVal")
    ck fFrozen.found and fFrozen.span.layer == hlSemantic and
       fFrozen.span.semanticType == sttVariable and
       smReadonly in fFrozen.span.modifiers and fFrozen.span.languageId == "nim"

    # 2. Surrounding injected Tree-sitter Nim keywords/types/numbers remain intact!
    let fProcKw = findSpanWithText(lines[procLine], vp[procLine], "proc")
    let fIntTy = findSpanWithText(lines[procLine], vp[procLine], "int")
    let fLetKw = findSpanWithText(lines[letLine], vp[letLine], "let")
    let f10 = findSpanWithText(lines[letLine], vp[letLine], "10")
    ck fProcKw.found and fProcKw.span.class == tcKeyword and
       fProcKw.span.layer == hlInjection and fProcKw.span.languageId == "nim"
    ck fIntTy.found and fIntTy.span.class == tcKeywordType and
       fIntTy.span.layer == hlInjection
    ck fLetKw.found and fLetKw.span.class == tcKeyword and
       fLetKw.span.layer == hlInjection
    ck f10.found and f10.span.class == tcNumber and f10.span.layer == hlInjection

    # 3. Outer Markdown heading outside block is untouched!
    ck vp[0].len > 0 and vp[0][0].languageId == "markdown"

  test "Nested block boundary-crossing edits: delete & re-insert closing ``` fence recovers 100%":
    let mdDoc = """# Boundary Recovery Test

```nim
let firstBlockVal = 11
```

## Middle Prose Heading

Regular prose paragraph between blocks.

```aiken
pub fn verify_tail(n: Int) -> Bool {
  n > 0
}
```

```python
def tail_py(x):
    return x + 1
```
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("boundary.md", mdDoc, tier1 = backend)
    let baselineVp = vm.viewportHighlights(1, vm.lineCount)
    ck vm.injections.len == 3

    # Locate the first closing ``` fence (right after `let firstBlockVal = 11\n`)
    let closeFenceNeedle = "let firstBlockVal = 11\n```\n"
    let needleAt = vm.rope.text.find(closeFenceNeedle)
    ck needleAt >= 0
    let fenceStart = needleAt + "let firstBlockVal = 11\n".len
    let fenceLen = "```\n".len

    # Step 1: DELETE closing ``` fence mid-document -> Nim block swallows prose until next ```!
    discard vm.applyChangeSet(changeSet(vm.rope.len, fenceStart, fenceStart + fenceLen, ""))
    let brokenVp = vm.viewportHighlights(1, vm.lineCount)
    let freshBroken = newSyntaxHighlightVM("boundary.md", vm.rope.text, tier1 = backend)
    ck brokenVp == freshBroken.viewportHighlights(1, freshBroken.lineCount)
    # Confirm middle heading was absorbed into the unclosed Nim block during the broken state
    let brokenLines = vm.viewportLines(1, vm.lineCount)
    var middleInNim = false
    for i, ln in brokenLines:
      if "## Middle Prose Heading" in ln:
        for sp in brokenVp[i]:
          if sp.languageId == "nim": middleInNim = true
    ck middleInNim

    # Step 2: RE-INSERT the closing ``` fence -> downstream prose & Aiken/Python blocks recover 100%!
    discard vm.applyChangeSet(changeSet(vm.rope.len, fenceStart, fenceStart, "```\n"))
    ck vm.injections.len == 3
    let recoveredVp = vm.viewportHighlights(1, vm.lineCount)
    let freshRecovered = newSyntaxHighlightVM("boundary.md", vm.rope.text, tier1 = backend)
    ck recoveredVp == freshRecovered.viewportHighlights(1, freshRecovered.lineCount)
    ck recoveredVp == baselineVp

    # Explicitly confirm Aiken & Python & Markdown prose recovered cleanly
    let recLines = vm.viewportLines(1, vm.lineCount)
    var sawMdMid, sawAikenTail, sawPyTail = false
    for i, ln in recLines:
      if "## Middle Prose Heading" in ln:
        ck recoveredVp[i].len > 0 and recoveredVp[i][0].languageId == "markdown"
        sawMdMid = true
      elif "pub fn verify_tail" in ln:
        let fPub = findSpanWithText(ln, recoveredVp[i], "pub")
        ck fPub.found and fPub.span.class == tcKeyword and
           fPub.span.layer == hlInjection and fPub.span.languageId == "aiken"
        sawAikenTail = true
      elif "def tail_py" in ln:
        let fDef = findSpanWithText(ln, recoveredVp[i], "def")
        ck fDef.found and fDef.span.class == tcKeyword and
           fDef.span.layer == hlInjection and fDef.span.languageId == "python"
        sawPyTail = true
    ck sawMdMid and sawAikenTail and sawPyTail

# ===========================================================================
suite "3c. Markdown nested code-block edge cases & Rich-HTML <-> Unified Syntax parity":
# ===========================================================================

  test "Blockquote-prefixed fenced Nim block: exact host ByteSubRanges excluding '> ', real Tree-sitter tokens":
    let mdDoc = """# Quoted Code Example

> Note: quoted Nim routine with multi-line comment
> ```nim
> #[ multi-line
>    block comment inside quote ]#
> proc quotedAdd(a: int; b: int): int =
>   let total = a + b + 7
>   result = total
> ```
> Trailing quoted prose
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("quoted.md", mdDoc, tier1 = backend)

    # Injection scanner discovers 1 Nim fence with per-line subRanges excluding `> `
    ck vm.injections.len == 1
    let reg = vm.injections[0]
    ck reg.languageId == "nim" and reg.depth == 1 and reg.closed
    ck reg.subRanges.len == 5
    for sub in reg.subRanges:
      let slice = vm.rope.sliceBytes(sub.startByte, sub.endByte)
      ck not slice.startsWith(">")

    let lines = vm.viewportLines(1, vm.lineCount)
    let vp = vm.viewportHighlights(1, vm.lineCount)

    var sawCmt1, sawCmt2, sawProc, sawLet = false
    for i, ln in lines:
      if "#[ multi-line" in ln:
        # `> ` prefix MUST NOT receive Nim injection highlighting!
        for sp in vp[i]:
          if sp.startByte < 2:
            ck sp.languageId != "nim"
        let fCmt = findSpanWithText(ln, vp[i], "#[ multi-line")
        ck fCmt.found and fCmt.span.class == tcComment and
           fCmt.span.layer == hlInjection and fCmt.span.languageId == "nim"
        sawCmt1 = true
      elif "block comment inside quote ]#" in ln:
        # Multi-line Tree-sitter comment clipped to subRanges -> `> ` untouched!
        for sp in vp[i]:
          if sp.startByte < 2:
            ck sp.languageId != "nim"
        let fCmt = findSpanWithText(ln, vp[i], "block comment inside quote ]#")
        ck fCmt.found and fCmt.span.class == tcComment and
           fCmt.span.layer == hlInjection and fCmt.span.languageId == "nim"
        sawCmt2 = true
      elif "proc quotedAdd" in ln:
        for sp in vp[i]:
          if sp.startByte < 2:
            ck sp.languageId != "nim"
        let fProc = findSpanWithText(ln, vp[i], "proc")
        let fInt = findSpanWithText(ln, vp[i], "int")
        let fFn = findSpanWithText(ln, vp[i], "quotedAdd")
        ck fProc.found and fProc.span.class == tcKeyword and
           fProc.span.layer == hlInjection and fProc.span.languageId == "nim"
        ck fInt.found and fInt.span.class == tcKeywordType and
           fInt.span.layer == hlInjection
        ck fFn.found and fFn.span.hasSemantic and
           fFn.span.semanticType == sttFunction and fFn.span.layer == hlInjection
        sawProc = true
      elif "let total = a + b + 7" in ln:
        let fLet = findSpanWithText(ln, vp[i], "let")
        let fNum = findSpanWithText(ln, vp[i], "7")
        ck fLet.found and fLet.span.class == tcKeyword and fLet.span.layer == hlInjection
        ck fNum.found and fNum.span.class == tcNumber and fNum.span.layer == hlInjection
        sawLet = true
    ck sawCmt1 and sawCmt2 and sawProc and sawLet

  test "List-indented fenced Aiken (Tree-sitter) & Python (Monarch) blocks":
    let mdDoc = """# List-Indented Code Blocks

- Step 1: Verify on-chain validator

    ```aiken
    validator always_ok {
      spend(_d: Option<Data>, _r: Data, _o: OutputReference, _tx: Transaction) {
        let count = 42
        count > 0
      }
    }
    ```

1. Step 2: Check off-chain Python helper

    ```python
    def compute_score(items):
        '''Multi-line
        docstring inside list'''
        return len(items) + 99
    ```
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("list_blocks.md", mdDoc, tier1 = backend)

    ck vm.injections.len == 2
    ck vm.injections[0].languageId == "aiken" and vm.injections[0].closed
    ck vm.injections[1].languageId == "python" and vm.injections[1].closed
    # Opening fence indent (4 spaces) stripped cleanly from subRanges
    for sub in vm.injections[0].subRanges:
      let s = vm.rope.sliceBytes(sub.startByte, sub.endByte)
      ck not s.startsWith("    validator")

    let lines = vm.viewportLines(1, vm.lineCount)
    let vp = vm.viewportHighlights(1, vm.lineCount)

    var sawAikenVal, sawAikenLet, sawPyDef, sawPyDoc1, sawPyDoc2, sawPyRet = false
    for i, ln in lines:
      if "validator always_ok" in ln:
        let fVal = findSpanWithText(ln, vp[i], "validator")
        ck fVal.found and fVal.span.class == tcKeyword and
           fVal.span.layer == hlInjection and fVal.span.languageId == "aiken"
        sawAikenVal = true
      elif "let count = 42" in ln:
        let fLet = findSpanWithText(ln, vp[i], "let")
        let fNum = findSpanWithText(ln, vp[i], "42")
        ck fLet.found and fLet.span.class == tcKeyword and
           fLet.span.layer == hlInjection and fLet.span.languageId == "aiken"
        ck fNum.found and fNum.span.class == tcNumber and
           fNum.span.layer == hlInjection and fNum.span.languageId == "aiken"
        sawAikenLet = true
      elif "def compute_score" in ln:
        let fDef = findSpanWithText(ln, vp[i], "def")
        ck fDef.found and fDef.span.class == tcKeyword and
           fDef.span.layer == hlInjection and fDef.span.languageId == "python"
        sawPyDef = true
      elif "Multi-line" in ln:
        let fDoc = findSpanWithText(ln, vp[i], "Multi-line")
        ck fDoc.found and fDoc.span.class == tcString and
           fDoc.span.layer == hlInjection and fDoc.span.languageId == "python"
        sawPyDoc1 = true
      elif "docstring inside list" in ln:
        let fDoc = findSpanWithText(ln, vp[i], "docstring inside list")
        ck fDoc.found and fDoc.span.class == tcString and
           fDoc.span.layer == hlInjection and fDoc.span.languageId == "python"
        sawPyDoc2 = true
      elif "return len(items) + 99" in ln:
        let fRet = findSpanWithText(ln, vp[i], "return")
        let f99 = findSpanWithText(ln, vp[i], "99")
        ck fRet.found and fRet.span.class == tcKeyword and
           fRet.span.layer == hlInjection and fRet.span.languageId == "python"
        ck f99.found and f99.span.class == tcNumber and
           f99.span.layer == hlInjection and f99.span.languageId == "python"
        sawPyRet = true
    ck sawAikenVal and sawAikenLet and sawPyDef and sawPyDoc1 and sawPyDoc2 and sawPyRet

  test "Recursively nested Markdown fences (````markdown -> ```nim & > ````markdown -> > ```nim)":
    let mdDoc = """# Outer Markdown

````markdown
## Inner Markdown Spec

```nim
#[
  multi-line block comment
  inside recursively nested Nim fence
]#
proc nestedCalc(x: int): int =
  let doubled = x * 2
  result = doubled
```

```python
def nested_py(v):
    return v + 5
```
````

> ````markdown
> ```nim
> let deepQuoted = 123
> ```
> ````
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("recursive.md", mdDoc, tier1 = backend)

    # Expect depth-1 markdown regions AND depth-2 nim/python regions inside both!
    var mdD1Count, nimD2Count, pyD2Count = 0
    for reg in vm.injections:
      if reg.languageId == "markdown" and reg.depth == 1: inc mdD1Count
      elif reg.languageId == "nim" and reg.depth == 2: inc nimD2Count
      elif reg.languageId == "python" and reg.depth == 2: inc pyD2Count
    ck mdD1Count == 2
    ck nimD2Count == 2
    ck pyD2Count == 1

    let lines = vm.viewportLines(1, vm.lineCount)
    let vp = vm.viewportHighlights(1, vm.lineCount)

    var sawInnerCmt, sawInnerProc, sawInnerPy, sawDeepQuoted = false
    for i, ln in lines:
      if "inside recursively nested Nim fence" in ln:
        let fCmt = findSpanWithText(ln, vp[i], "inside recursively nested Nim fence")
        ck fCmt.found and fCmt.span.class == tcComment and
           fCmt.span.layer == hlInjection and fCmt.span.languageId == "nim"
        sawInnerCmt = true
      elif "proc nestedCalc" in ln:
        let fProc = findSpanWithText(ln, vp[i], "proc")
        let fInt = findSpanWithText(ln, vp[i], "int")
        ck fProc.found and fProc.span.class == tcKeyword and
           fProc.span.layer == hlInjection and fProc.span.languageId == "nim"
        ck fInt.found and fInt.span.class == tcKeywordType and
           fInt.span.layer == hlInjection and fInt.span.languageId == "nim"
        sawInnerProc = true
      elif "def nested_py" in ln:
        let fDef = findSpanWithText(ln, vp[i], "def")
        ck fDef.found and fDef.span.class == tcKeyword and
           fDef.span.layer == hlInjection and fDef.span.languageId == "python"
        sawInnerPy = true
      elif "let deepQuoted = 123" in ln:
        for sp in vp[i]:
          if sp.startByte < 2:
            ck sp.languageId != "nim"
        let fLet = findSpanWithText(ln, vp[i], "let")
        let f123 = findSpanWithText(ln, vp[i], "123")
        ck fLet.found and fLet.span.class == tcKeyword and
           fLet.span.layer == hlInjection and fLet.span.languageId == "nim"
        ck f123.found and f123.span.class == tcNumber and
           f123.span.layer == hlInjection and f123.span.languageId == "nim"
        sawDeepQuoted = true
    ck sawInnerCmt and sawInnerProc and sawInnerPy and sawDeepQuoted

  test "Rich-HTML <-> Unified SyntaxHighlightVM parity (Nim #[ ]#, Aiken validator, Python \"\"\" docstring)":
    let backend = newTreeSitterBackend()
    installUnifiedSyntaxHighlighter(tier1 = backend)
    defer: uninstallUnifiedSyntaxHighlighter()

    let nimCode = """#[
  multi-line Nim block comment
  spanning multiple lines
]#
proc verifySum(a: int): int =
  result = a + 7"""

    let aikenCode = """validator treasury {
  spend(_d: Option<Data>, _r: Data, _o: OutputReference, _tx: Transaction) {
    let limit = 100
    limit > 0
  }
}"""

    let pyCode =
      "def summarize(items):\n" &
      "    \"\"\"Multi-line Python\n" &
      "    triple-quoted docstring\"\"\"\n" &
      "    return len(items) + 1"

    let mdDoc = "# Unified Parity Doc\n\n```nim\n" & nimCode & "\n```\n\n```aiken\n" &
                aikenCode & "\n```\n\n```python\n" & pyCode & "\n```\n"

    # 1. Blessed HTML output via docToBlessedHtml(dfMarkdown, mdDoc)
    let html = docToBlessedHtml(dfMarkdown, mdDoc)
    ck "<code class=\"language-nim\">" in html
    ck "<code class=\"language-aiken\">" in html
    ck "<code class=\"language-python\">" in html
    # Multi-line Nim block comment line 2 & 3 MUST be ct-tok-cmt (impossible with single-line scanner!)
    ck "<span class=\"ct-tok-cmt\">  multi-line Nim block comment</span>" in html
    ck "<span class=\"ct-tok-cmt\">  spanning multiple lines</span>" in html
    # Real Tree-sitter Nim function definition & keyword & type
    ck "<span class=\"ct-tok-kw\">proc</span>" in html
    ck "<span class=\"ct-tok-fn\">verifySum</span>" in html
    ck "<span class=\"ct-tok-type\">int</span>" in html
    # Real Tree-sitter Aiken validator keyword & type & number
    ck "<span class=\"ct-tok-kw\">validator</span>" in html
    ck "<span class=\"ct-tok-type\">Option</span>" in html
    ck "<span class=\"ct-tok-num\">100</span>" in html
    # Multi-line Python triple-quoted docstring line 2 MUST be ct-tok-str!
    ck "<span class=\"ct-tok-str\">    triple-quoted docstring" in html
    ck "<span class=\"ct-tok-kw\">def</span>" in html
    ck "<span class=\"ct-tok-kw\">return</span>" in html

    # 2. TUI editor lines via highlightDocLines(dfMarkdown, mdDoc)
    let hlLines = highlightDocLines(dfMarkdown, mdDoc)
    var sawNimCmtLine2, sawNimFn, sawAikenVal, sawPyDocLine2 = false
    for ln in hlLines:
      for sp in ln.spans:
        if sp.kind == rskCodeCmt and "multi-line Nim block comment" in sp.text:
          sawNimCmtLine2 = true
        if sp.kind == rskCodeFn and sp.text == "verifySum":
          sawNimFn = true
        if sp.kind == rskCodeKw and sp.text == "validator":
          sawAikenVal = true
        if sp.kind == rskCodeStr and "triple-quoted docstring" in sp.text:
          sawPyDocLine2 = true
    ck sawNimCmtLine2 and sawNimFn and sawAikenVal and sawPyDocLine2

    # 3. Direct parity check against SyntaxHighlightVM line-for-line on all 3 blocks!
    for (lang, code) in [("nim", nimCode), ("aiken", aikenCode), ("python", pyCode)]:
      let directVm = newSyntaxHighlightVM("direct." & lang, code,
                                          tier1 = backend, languageId = lang)
      let rawLines = code.splitLines()
      let vmResolved = directVm.viewportHighlights(1, rawLines.len)
      let richSpans = highlightCodeBlock(rawLines, lang)
      ck richSpans.len == rawLines.len
      for i in 0 ..< rawLines.len:
        let expected = resolvedSpansToCodeSpans(rawLines[i], vmResolved[i])
        ck richSpans[i] == expected

# ===========================================================================
suite "4. LSP semantic highlighting overlay & adversarial stale async reconciliation":
# ===========================================================================

  test "LSP 5-int delta decoder, cache, and semantic overlay refining Tree-sitter":
    let src = """type
  Color = enum
    Red, Green
macro myMacro(body: untyped): untyped = body
proc run[T](paramVal: T): int =
  let oldVar = Red
  myMacro:
    echo "keep string", paramVal, oldVar
  result = 1
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("semantic_demo.nim", src, tier1 = backend)

    # Malformed payload (not a multiple of 5) is rejected cleanly without poisoning
    ck not vm.applySemanticTokensRange([0, 1, 2, 3])

    # Build real 5-int delta-encoded LSP payload matching nimSemanticTokens.js legend:
    # Line 2: Red (enumMember)
    # Line 3: myMacro (macro + declaration)
    # Line 4: T (typeParameter + declaration), paramVal (parameter + declaration)
    # Line 5: oldVar (variable + readonly + deprecated + declaration), Red (enumMember)
    # Line 6: myMacro (macro)
    let lines = vm.viewportLines(1, vm.lineCount)
    let lspPayload = encodeLspTokens([
      (2, lines[2].find("Red"), 3, sttEnumMember, {smDeclaration}),
      (3, lines[3].find("myMacro"), 7, sttMacro, {smDeclaration, smDefinition}),
      (4, lines[4].find("T"), 1, sttTypeParameter, {smDeclaration}),
      (4, lines[4].find("paramVal"), 8, sttParameter, {smDeclaration}),
      (5, lines[5].find("oldVar"), 6, sttVariable,
       {smReadonly, smDeprecated, smDeclaration}),
      (5, lines[5].find("Red"), 3, sttEnumMember, {}),
      (6, lines[6].find("myMacro"), 7, sttMacro, {}),
    ])

    let rangeStart = vm.rope.lineStartOffset(2)
    let rangeEnd = vm.rope.lineStartOffset(7)
    ck vm.applySemanticTokensRange(lspPayload, rangeStart, rangeEnd)
    # Second identical call hits LRU cache!
    let hitsBefore = vm.semanticCache.hits
    ck vm.applySemanticTokensRange(lspPayload, rangeStart, rangeEnd)
    ck vm.semanticCache.hits == hitsBefore + 1

    let vp = vm.viewportHighlights(1, vm.lineCount)

    # Semantic tokens refine identifiers with exact semanticType & modifiers
    let fMacro = findSpanWithText(lines[6], vp[6], "myMacro")
    ck fMacro.found and fMacro.span.layer == hlSemantic and
       fMacro.span.hasSemantic and fMacro.span.semanticType == sttMacro and
       fMacro.span.class == tcTag

    let fParam = findSpanWithText(lines[4], vp[4], "paramVal")
    ck fParam.found and fParam.span.layer == hlSemantic and
       fParam.span.semanticType == sttParameter and
       smDeclaration in fParam.span.modifiers

    let fTParam = findSpanWithText(lines[4], vp[4], "T")
    ck fTParam.found and fTParam.span.layer == hlSemantic and
       fTParam.span.semanticType == sttTypeParameter

    let fOldVar = findSpanWithText(lines[5], vp[5], "oldVar")
    ck fOldVar.found and fOldVar.span.layer == hlSemantic and
       fOldVar.span.semanticType == sttVariable and
       {smReadonly, smDeprecated, smDeclaration} <= fOldVar.span.modifiers

    let fRed = findSpanWithText(lines[5], vp[5], "Red")
    ck fRed.found and fRed.span.layer == hlSemantic and
       fRed.span.semanticType == sttEnumMember

    # Surrounding keywords, strings, and lines OUTSIDE semantic range remain intact!
    let fLet = findSpanWithText(lines[5], vp[5], "let")
    ck fLet.found and fLet.span.class == tcKeyword and fLet.span.layer == hlTreeSitter
    let fStr = findSpanWithText(lines[7], vp[7], "\"keep string\"")
    ck fStr.found and fStr.span.class == tcString and fStr.span.layer == hlTreeSitter
    let fTypeKw = findSpanWithText(lines[0], vp[0], "type")
    ck fTypeKw.found and fTypeKw.span.class == tcKeywordType and fTypeKw.span.layer == hlTreeSitter

  test "Adversarial out-of-order async race (v0->v4): remap untouched, drop edited, converge at v4":
    let srcV0 = """proc alpha(x: int): int =
  let keptToken = x + 1
  let targetVar = keptToken * 2
  result = targetVar
"""
    let backend = newTreeSitterBackend()
    # Defer synchronous Tree-sitter so we control exact async out-of-order arrival!
    let vm = newSyntaxHighlightVM("race.nim", srcV0, tier1 = backend,
                                  deferTreeSitter = true)

    # Helper to compute real Tree-sitter document spans at a snapshot
    proc computeRealTsAt(text: string; v: DocumentVersion): AsyncTreeSitterResult =
      let snap = newSyntaxHighlightVM("race.nim", text, tier1 = backend)
      let spans = backend.queryViewport(snap.tsHandle, snap.rope, 0, snap.rope.len)
      AsyncTreeSitterResult(computedAgainst: v, docLen: text.len, spans: spans)

    # v0 -> v1: insert a comment line at top
    discard vm.applyChangeSet(changeSet(vm.rope.len, 0, 0, "# header line\n"))
    let v1 = vm.version
    let textV1 = vm.rope.text
    let tsAtV1 = computeRealTsAt(textV1, v1)

    # v1 -> v2: insert a blank line at top (shifts everything down again)
    discard vm.applyChangeSet(changeSet(vm.rope.len, 0, 0, "# second header\n"))
    let v2 = vm.version
    let textV2 = vm.rope.text
    let linesV2 = textV2.split('\n')
    # Semantic tokens computed at v2 on `keptToken` (line 3) and `targetVar` (line 4)
    let semDataV2 = encodeLspTokens([
      (3, linesV2[3].find("keptToken"), "keptToken".len, sttVariable, {smReadonly}),
      (4, linesV2[4].find("targetVar"), "targetVar".len, sttVariable, {smDeprecated}),
    ])
    let semAtV2 = AsyncSemanticTokensResult(
      computedAgainst: v2,
      docLen: textV2.len,
      rangeStartByte: 0,
      rangeEndByte: textV2.len,
      rawData: semDataV2,
      legend: DefaultNimSemanticLegend)

    # v2 -> v3: edit INSIDE `targetVar` on line 4 ("targetVar" -> "tarXXgetVar")
    let targetPos = vm.rope.text.find("targetVar")
    ck targetPos >= 0
    discard vm.applyChangeSet(changeSet(vm.rope.len, targetPos + 3, targetPos + 3, "XX"))

    # v3 -> v4: insert a third header line at the very top (shifts unedited lines further!)
    discard vm.applyChangeSet(changeSet(vm.rope.len, 0, 0, "# third header\n"))
    let v4 = vm.version
    let textV4 = vm.rope.text

    # Deliver OUT OF ORDER: stale semantic tokens from v2 FIRST, then stale TS from v1!
    let semOutcome = vm.applyAsyncSemanticTokensResult(semAtV2)
    let tsOutcome = vm.applyAsyncTreeSitterResult(tsAtV1)
    ck semOutcome == roMapped
    ck tsOutcome == roMapped

    # Verify StalenessReport recorded non-zero roMapped AND roDropped for BOTH producers!
    ck vm.stalenessReport.count(pkTreeSitter, roMapped) > 0
    ck vm.stalenessReport.count(pkTreeSitter, roDropped) > 0
    ck vm.stalenessReport.count(pkSemanticTokens, roMapped) > 0
    ck vm.stalenessReport.count(pkSemanticTokens, roDropped) > 0
    ck vm.stalenessReport.reasonCount(drEvidenceEdited) > 0

    let staleVp = vm.viewportHighlights(1, vm.lineCount)
    let linesV4 = vm.viewportLines(1, vm.lineCount)

    # Unedited `keptToken` (now on line 5, 0-based index 4) remapped cleanly!
    let fKept = findSpanWithText(linesV4[4], staleVp[4], "keptToken")
    ck fKept.found and fKept.span.layer == hlSemantic and
       fKept.span.semanticType == sttVariable and smReadonly in fKept.span.modifiers

    # Edited `tarXXgetVar` (now on line 6, 0-based index 5) MUST NOT carry stale
    # `smDeprecated` semantic token or stale TS identifier span!
    let fEdited = findSpanWithText(linesV4[5], staleVp[5], "tarXXgetVar")
    ck not (fEdited.found and fEdited.span.layer == hlSemantic)
    ck not (fEdited.found and fEdited.span.layer == hlTreeSitter)

    # Now deliver fresh results at v4 -> 100% convergence with fresh ground truth!
    let tsAtV4 = computeRealTsAt(textV4, v4)
    let semDataV4 = encodeLspTokens([
      (4, linesV4[4].find("keptToken"), "keptToken".len, sttVariable, {smReadonly}),
      (5, linesV4[5].find("tarXXgetVar"), "tarXXgetVar".len, sttVariable, {smDeclaration}),
    ])
    let semAtV4 = AsyncSemanticTokensResult(
      computedAgainst: v4,
      docLen: textV4.len,
      rangeStartByte: 0,
      rangeEndByte: textV4.len,
      rawData: semDataV4,
      legend: DefaultNimSemanticLegend)

    ck vm.applyAsyncTreeSitterResult(tsAtV4) == roApplied
    ck vm.applyAsyncSemanticTokensResult(semAtV4) == roApplied
    ck vm.stalenessReport.count(pkTreeSitter, roApplied) > 0
    ck vm.stalenessReport.count(pkSemanticTokens, roApplied) > 0

    # Compare against fresh ground truth VM at v4
    let truth = newSyntaxHighlightVM("race.nim", textV4, tier1 = backend)
    ck truth.applySemanticTokensRange(semDataV4)
    ck vm.viewportHighlights(1, vm.lineCount) == truth.viewportHighlights(1, truth.lineCount)

# ===========================================================================
suite "5. 4-Surface Parity (Headless VM -> TUI, GPUI, ZGUI, WebUI)":
# ===========================================================================

  test "identical token boundaries, classes & semantic metadata across all 4 surfaces":
    let fixture = """## Doc header
## ```nim
## let embedded = 9
## ```
proc demo(arg: int): int =
  let val = arg + 1
  result = val
"""
    let backend = newTreeSitterBackend()
    let vm = newSyntaxHighlightVM("parity.nim", fixture, tier1 = backend)
    let lines = vm.viewportLines(1, vm.lineCount)
    let semPayload = encodeLspTokens([
      (4, lines[4].find("arg"), 3, sttParameter, {smDeclaration}),
      (5, lines[5].find("val"), 3, sttVariable, {smReadonly, smDefinition}),
    ])
    ck vm.applySemanticTokensRange(semPayload)

    let resolved = vm.viewportHighlights(1, vm.lineCount)
    let tuiRows = vm.viewportTuiSpans(1, vm.lineCount, displayWidth)
    let gpuiRows = vm.viewportGpuiRuns(1, vm.lineCount, displayWidth)
    let webRows = vm.viewportWebSpans(1, vm.lineCount, displayWidth)
    let webWire = toWebSemanticTokens(resolved)

    ck tuiRows.len == lines.len
    ck gpuiRows.len == lines.len
    ck webRows.len == lines.len
    ck webWire.len > 0 and webWire.len mod 5 == 0

    for i in 0 ..< lines.len:
      # GPUI / ZGUI runs MUST concatenate to the exact original line text
      var recon = ""
      for run in gpuiRows[i]:
        recon.add run.text
      ck recon == lines[i]

      # Non-plain spans across TUI, GPUI/ZGUI, and WebUI MUST agree 1-to-1 on
      # cell boundaries, TokenClass, semanticType, modifiers, layer, languageId!
      var gpuiNonPlain: seq[GpuiRun] = @[]
      for run in gpuiRows[i]:
        if run.class != tcPlain or run.hasSemantic:
          gpuiNonPlain.add run

      ck tuiRows[i].len == webRows[i].len
      ck gpuiNonPlain.len == webRows[i].len
      for k in 0 ..< webRows[i].len:
        let t = tuiRows[i][k]
        let g = gpuiNonPlain[k]
        let w = webRows[i][k]
        ck t.startCell == g.startCell and g.startCell == w.startCell
        ck t.endCell == g.endCell and g.endCell == w.endCell
        ck t.class == g.class and g.class == w.class
        ck t.hasSemantic == g.hasSemantic and g.hasSemantic == w.hasSemantic
        if w.hasSemantic:
          ck t.semanticType == g.semanticType and g.semanticType == w.semanticType
          ck t.modifiers == g.modifiers and g.modifiers == w.modifiers
          ck ("ct-sem-" & $w.semanticType) in w.cssClasses
        ck t.layer == g.layer and g.layer == w.layer
        ck t.languageId == g.languageId and g.languageId == w.languageId

whenEveryTestRan "CHECKS":
  echo "CHECKS: ", CHECKS
  check CHECKS > 0
