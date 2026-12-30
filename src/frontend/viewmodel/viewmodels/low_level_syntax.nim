## viewmodels/low_level_syntax.nim
##
## Shared syntax classification for low-level code surfaces (`.low-level-code`
## across web/desktop, TUI, and GPUI):
##   * Generated C (`llkGeneratedC`, `*.nim.c`): Monarch `lxC` augmented with
##     Nim C runtime types/macros and muted trace-bookkeeping statements;
##   * Disassembly (`llkDisassembly`, `ct/load-asm-function` / `nim.asm`):
##     `lxAsm` (`asm_tokens`) separating control-flow mnemonics, ALU/memory
##     mnemonics, registers, immediates/addresses, brackets, and comments;
##   * Circuit / IR opcodes (`llkGeneratedOpcodes`, Noir ACIR / Brillig):
##     opcode mnemonics, witness identifiers, field labels, and constants.
##
## LANE: `vm-unit` AND `vm-unit-js`. Pure, deterministic, and lossless: the
## `text` fields of a row's spans always concatenate back to the exact input
## string byte-for-byte.

import std/strutils

import ../../tui/app/syntax/[lexical, token_class]
import ../../tui/app/theme/editor_theme
import ./c_formatter

export token_class, editor_theme

type
  LowLevelListingKind* = enum
    llkDisassembly
      ## Native or VM instruction disassembly (`ct/load-asm-function`).
    llkGeneratedC
      ## Generated C source (`nim.c`).
    llkGeneratedOpcodes
      ## Compiler circuit / IR opcode listing (Noir ACIR / Brillig).

  LowLevelTokenSpan* = object
    text*: string
    cls*: TokenClass
    muted*: bool

func appendSpan(acc: var seq[LowLevelTokenSpan]; text: string; cls: TokenClass;
                muted = false) =
  if text.len == 0:
    return
  if acc.len > 0 and acc[^1].cls == cls and acc[^1].muted == muted:
    acc[^1].text.add text
  else:
    acc.add LowLevelTokenSpan(text: text, cls: cls, muted: muted)

func isCWordStart(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '_'}

func isCWordChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

func nimCRuntimeClass(word: string): TokenClass =
  case word
  of "NI", "NU", "NI8", "NI16", "NI32", "NI64",
     "NU8", "NU16", "NU32", "NU64",
     "NF", "NF32", "NF64", "NIM_BOOL", "NIM_CHAR":
    tcKeywordType
  of "NimStringV2", "NimStrPayload", "TFrame", "TNimTypeV2",
     "Exception", "RootObj", "NimSeqPayloadBase":
    tcType
  of "N_LIB_PRIVATE", "N_NIMCALL", "N_INLINE", "N_NOINLINE",
     "N_CDECL", "N_CLOSURE", "N_NOCONV", "NIM_THREADVAR",
     "NIM_CONST", "NIM_ALIGNOF", "SEQ_DECL_SIZE":
    tcKeyword
  of "NIM_NIL", "NIM_TRUE", "NIM_FALSE":
    tcNumber
  else:
    tcPlain

proc refineNimCPlainRun(acc: var seq[LowLevelTokenSpan]; text: string;
                        baseCls: TokenClass; muted: bool) =
  if baseCls notin {tcPlain, tcIdentifier}:
    acc.appendSpan(text, baseCls, muted)
    return
  var i = 0
  let n = text.len
  while i < n:
    if isCWordStart(text[i]):
      let start = i
      inc i
      while i < n and isCWordChar(text[i]):
        inc i
      let word = text[start ..< i]
      let promoted = nimCRuntimeClass(word)
      acc.appendSpan(word, (if promoted != tcPlain: promoted else: baseCls), muted)
    else:
      let start = i
      inc i
      while i < n and not isCWordStart(text[i]):
        inc i
      acc.appendSpan(text[start ..< i], baseCls, muted)

proc tokenizeGeneratedCLine*(line: string;
                             context: var string): seq[LowLevelTokenSpan] =
  ## Tokenize one generated C line (`lxC` + Nim C runtime types/macros),
  ## updating `context` across multi-line comments and marking bookkeeping
  ## rows (`#line`, `nimln_`, `nimlf_`, `nimfr_`, `popFrame`) as `muted`.
  result = @[]
  if line.len == 0:
    discard monacoLineTokens(lxC, line, context)
    return
  let muted = isBookkeepingStatement(line)
  let runs = tokenRuns(lxC, line, context)
  for r in runs:
    result.refineNimCPlainRun(r.text, r.class, muted)

proc tokenizeAsmMnemonic*(name: string): seq[LowLevelTokenSpan] =
  ## Tokenize the mnemonic cell (`LowLevelRowView.name`) of a disassembly row.
  result = @[]
  if name.len == 0:
    return
  if name == "<no instructions>":
    result.appendSpan(name, tcComment, muted = true)
    return
  var ctx = initialContext(lxAsm)
  for r in tokenRuns(lxAsm, name, ctx):
    result.appendSpan(r.text, r.class)

proc tokenizeAsmOperands*(args: string): seq[LowLevelTokenSpan] =
  ## Tokenize the operands cell (`LowLevelRowView.args`) of a disassembly row
  ## in operand position (so bare register names like `rax` are classified as
  ## registers rather than as mnemonics).
  result = @[]
  if args.len == 0:
    return
  const Prefix = "nop "
  var ctx = initialContext(lxAsm)
  let runs = tokenRuns(lxAsm, Prefix & args, ctx)
  var skipped = 0
  for r in runs:
    if skipped >= Prefix.len:
      result.appendSpan(r.text, r.class)
    elif skipped + r.text.len <= Prefix.len:
      skipped += r.text.len
    else:
      let cut = Prefix.len - skipped
      skipped = Prefix.len
      result.appendSpan(r.text[cut .. ^1], r.class)

proc tokenizeAsmAnnotation*(other: string): seq[LowLevelTokenSpan] =
  ## Tokenize the trailing annotation cell (`LowLevelRowView.other`).
  result = @[]
  if other.len == 0:
    return
  let t = other.strip()
  if t.startsWith(";") or t.startsWith("#") or t.startsWith("//"):
    result.appendSpan(other, tcComment)
  else:
    var ctx = initialContext(lxAsm)
    let runs = tokenRuns(lxAsm, "nop " & other, ctx)
    var skipped = 0
    for r in runs:
      if skipped >= 4:
        result.appendSpan(r.text, r.class, muted = true)
      elif skipped + r.text.len <= 4:
        skipped += r.text.len
      else:
        let cut = 4 - skipped
        skipped = 4
        result.appendSpan(r.text[cut .. ^1], r.class, muted = true)

func isWitnessIdent(word: string): bool =
  ## Noir ACIR / Brillig witness names: `w0`, `w12`, `_0`, `_42`.
  if word.len < 2:
    return false
  if word[0] notin {'w', 'W', '_'}:
    return false
  for i in 1 ..< word.len:
    if word[i] notin {'0'..'9'}:
      return false
  true

func isUpperOpcodeWord(word: string): bool =
  if word.len < 2:
    return false
  var hasUpper = false
  for c in word:
    if c in {'A'..'Z'}:
      hasUpper = true
    elif c notin {'0'..'9', '_'}:
      return false
  hasUpper

proc tokenizeCircuitLine*(text: string): seq[LowLevelTokenSpan] =
  ## Tokenize a Noir ACIR / Brillig opcode row (`ASSERT`, `BLACKBOX::RANGE`,
  ## `BRILLIG CALL`, witnesses `w0` / `_1`, field labels, and constants).
  result = @[]
  let n = text.len
  var i = 0
  var seenHead = false
  while i < n:
    let c = text[i]
    if c in {' ', '\t', '\r'}:
      let start = i
      inc i
      while i < n and text[i] in {' ', '\t', '\r'}:
        inc i
      result.appendSpan(text[start ..< i], tcPlain)
      continue
    if c == '/' and i + 1 < n and text[i + 1] == '/':
      result.appendSpan(text[i .. ^1], tcComment)
      break
    if c == ';':
      result.appendSpan(text[i .. ^1], tcComment)
      break
    if c in {'"', '\''}:
      let q = c
      let start = i
      inc i
      while i < n:
        if text[i] == '\\' and i + 1 < n: i += 2
        elif text[i] == q: inc i; break
        else: inc i
      result.appendSpan(text[start ..< i], tcString)
      continue
    if c in {'0'..'9'} or
       (c == '-' and i + 1 < n and text[i + 1] in {'0'..'9'}):
      let start = i
      if text[i] == '-': inc i
      if i + 1 < n and text[i] == '0' and text[i + 1] in {'x', 'X'}:
        i += 2
        while i < n and text[i] in {'0'..'9', 'a'..'f', 'A'..'F', '_'}:
          inc i
      else:
        while i < n and text[i] in {'0'..'9', '_'}:
          inc i
      result.appendSpan(text[start ..< i], tcNumber)
      continue
    if c in {'[', ']', '(', ')', '{', '}'}:
      result.appendSpan($c, tcBracket)
      inc i
      continue
    if c == ':' and i + 1 < n and text[i + 1] == ':':
      result.appendSpan("::", tcPunctuation)
      i += 2
      if i < n and isCWordStart(text[i]):
        let start = i
        inc i
        while i < n and isCWordChar(text[i]):
          inc i
        result.appendSpan(text[start ..< i], tcTypeIdentifier)
      continue
    if c in {',', ':'}:
      result.appendSpan($c, tcPunctuation)
      inc i
      continue
    if c in {'=', '+', '-', '*', '/', '<', '>', '!', '&', '|', '^'}:
      result.appendSpan($c, tcOperator)
      inc i
      continue
    if isCWordStart(c):
      let start = i
      inc i
      while i < n and isCWordChar(text[i]):
        inc i
      let word = text[start ..< i]
      if isWitnessIdent(word):
        result.appendSpan(word, tcVariable)
      elif not seenHead and isUpperOpcodeWord(word):
        seenHead = true
        result.appendSpan(word, tcKeyword)
      elif isUpperOpcodeWord(word):
        result.appendSpan(word, tcKeyword)
      elif i < n and text[i] == ':' and not (i + 1 < n and text[i + 1] == ':'):
        result.appendSpan(word, tcAttributeName)
      else:
        seenHead = true
        result.appendSpan(word, tcPlain)
      continue
    result.appendSpan($c, tcPlain)
    inc i

proc tokenCssClass*(span: LowLevelTokenSpan): string =
  ## Theme-hooked CSS class for a low-level token span.
  result = "ll-tok ll-tok-" & $span.cls
  if span.muted:
    result.add " ll-tok-muted"
