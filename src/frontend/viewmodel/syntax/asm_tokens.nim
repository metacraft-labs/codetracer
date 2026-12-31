## LAYER RULE — a ViewModel module (`src/frontend/viewmodel/`): it produces
## Monaco token types, never a colour, and imports no view. It reaches
## `std/*` and `monarch`'s token type and nothing else.
##
## viewmodel/syntax/asm_tokens.nim — Lexical assembly / disassembly tokenizer (`lxAsm`)
## shared by the desktop's `SharedEditor` (`ViewInstructions`), `.low-level-code`,
## the terminal's panes, and GPUI.
##
## Handles AT&T (`movq -0x18(%rbp), %rax`), Intel (`mov rax, qword ptr [rbp - 24]`),
## and AArch64 (`ldr x0, [sp, #16]`, `b.eq 0x400580`) disassembly lines, plus
## leading offsets/addresses, labels, directives, `<symbol+0x14>` target
## annotations, and `;` / `//` / `#` / `/* */` comments.

import std/strutils

import ./monarch

type
  AsmLineState* = object
    inBlockComment*: bool

const
  TokenKeyword = "keyword.asm"
  TokenKeywordType = "keyword.type.asm"
  TokenMnemonic = "type.asm"
  TokenRegister = "variable.asm"
  TokenNumber = "number.asm"
  TokenHex = "number.hex.asm"
  TokenString = "string.asm"
  TokenComment = "comment.asm"
  TokenBracket = "delimiter.bracket.asm"
  TokenDelim = "delimiter.asm"
  TokenOperator = "operator.asm"
  TokenLabel = "tag.asm"
  TokenDirective = "metatag.asm"
  TokenSymbol = "namespace.asm"

func encodeAsmState*(s: AsmLineState): string =
  if s.inBlockComment: "asm:1" else: ""

func decodeAsmState*(s: string): AsmLineState =
  AsmLineState(inBlockComment: s == "asm:1")

func isIdentStart(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '_', '.'}

func isIdentCont(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '.', '$'}

func isHexDigit(c: char): bool =
  c in {'0'..'9', 'a'..'f', 'A'..'F'}

proc isControlFlowMnemonic*(wordLower: string): bool =
  if wordLower.len >= 3 and wordLower.startsWith("b."):
    return true
  if wordLower.len >= 2 and wordLower[0] == 'j':
    case wordLower
    of "jmp", "ljmp", "jmpq", "jmpl",
       "ja", "jae", "jb", "jbe", "jc", "jcxz", "jecxz", "jrcxz",
       "je", "jg", "jge", "jl", "jle", "jna", "jnae", "jnb", "jnbe",
       "jnc", "jne", "jng", "jnge", "jnl", "jnle", "jno", "jnp",
       "jns", "jnz", "jo", "jp", "jpe", "jpo", "js", "jz":
      return true
    else:
      discard
  case wordLower
  of "call", "callq", "calll", "lcall",
     "ret", "retq", "retl", "retn", "retf", "lret", "iret", "iretd", "iretq",
     "loop", "loope", "loopz", "loopne", "loopnz",
     "syscall", "sysenter", "sysexit", "sysret", "sysretq",
     "int", "int3", "into", "ud2", "hlt",
     "b", "bl", "blr", "br", "bx", "blx",
     "cbz", "cbnz", "tbz", "tbnz", "svc", "eret",
     "beq", "bne", "blt", "ble", "bgt", "bge", "bhi", "bls", "bcc", "bcs":
    true
  else:
    false

proc isSizeOrQualifier*(wordLower: string): bool =
  case wordLower
  of "byte", "word", "dword", "qword", "tbyte", "oword",
     "xmmword", "ymmword", "zmmword",
     "ptr", "offset", "rel", "abs", "short", "near", "far",
     "lock", "rep", "repe", "repz", "repne", "repnz", "bnd":
    true
  else:
    false

proc numberedRegInRange(rest: string; lo, hi: int; allowSuffix = false): bool =
  if rest.len == 0 or rest[0] notin {'0'..'9'}:
    return false
  var i = 0
  var n = 0
  while i < rest.len and rest[i] in {'0'..'9'}:
    n = n * 10 + (ord(rest[i]) - ord('0'))
    if n > hi:
      return false
    inc i
  if n < lo or n > hi:
    return false
  if i == rest.len:
    return true
  if allowSuffix and i == rest.len - 1 and rest[i] in {'b', 'w', 'd'}:
    return true
  false

proc isRegisterName*(word: string): bool =
  ## Bare Intel / AArch64 register identifier (AT&T `%reg` is recognized at `%`).
  let w = word.toLowerAscii()
  case w
  of "rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "rsp", "rip",
     "eax", "ebx", "ecx", "edx", "esi", "edi", "ebp", "esp", "eip",
     "ax", "bx", "cx", "dx", "si", "di", "bp", "sp", "ip",
     "al", "bl", "cl", "dl", "ah", "bh", "ch", "dh",
     "sil", "dil", "bpl", "spl",
     "cs", "ds", "es", "fs", "gs", "ss",
     "eflags", "rflags", "flags",
     "xzr", "wzr", "lr", "fp", "pc", "cpsr", "fpsr", "fpcr":
    return true
  else:
    discard
  if w.len >= 2:
    case w[0]
    of 'r':
      if numberedRegInRange(w[1 .. ^1], 8, 15, allowSuffix = true):
        return true
    of 'x', 'w':
      if numberedRegInRange(w[1 .. ^1], 0, 30):
        return true
    of 'v', 'q', 'd', 's':
      if numberedRegInRange(w[1 .. ^1], 0, 31):
        return true
    of 'k':
      if numberedRegInRange(w[1 .. ^1], 0, 7):
        return true
    else:
      discard
  for prefix in ["xmm", "ymm", "zmm", "cr", "dr", "mm", "st"]:
    if w.startsWith(prefix):
      let hi = if prefix in ["xmm", "ymm", "zmm"]: 31
               elif prefix in ["cr", "dr"]: 15
               else: 7
      if numberedRegInRange(w[prefix.len .. ^1], 0, hi):
        return true
  false

proc isImmediateHash(line: string; pos: int): bool =
  ## ARM immediate `#42`, `#-16`, `#0x20` vs `# comment`.
  var i = pos + 1
  if i < line.len and line[i] in {'+', '-'}:
    inc i
  i < line.len and line[i] in {'0'..'9'}

proc scanNumberEnd(line: string; start: int): tuple[stop: int; isHex: bool] =
  var i = start
  if i < line.len and line[i] in {'$', '#'}:
    inc i
  if i < line.len and line[i] in {'+', '-'}:
    inc i
  var hex = false
  if i + 1 < line.len and line[i] == '0' and line[i + 1] in {'x', 'X'}:
    hex = true
    i += 2
    while i < line.len and (isHexDigit(line[i]) or line[i] == '_'):
      inc i
  else:
    while i < line.len and (line[i] in {'0'..'9'} or line[i] == '_'):
      inc i
    if i < line.len and line[i] in {'h', 'H'}:
      hex = true
      inc i
  (i, hex)

proc asmTokenizeLine*(line: string; state: var AsmLineState): seq[MonarchToken] =
  result = @[]
  let n = line.len
  var i = 0
  var seenMnemonic = false

  if state.inBlockComment:
    let closeAt = line.find("*/")
    if closeAt < 0:
      if n > 0:
        result.add MonarchToken(start: 0, tokenType: TokenComment)
      return
    result.add MonarchToken(start: 0, tokenType: TokenComment)
    state.inBlockComment = false
    i = closeAt + 2

  while i < n:
    let c = line[i]
    if c in {' ', '\t', '\r'}:
      inc i
      continue

    # Line comments: `; ...` or `// ...`, or `# ...` when not an ARM immediate.
    if c == ';' or (c == '/' and i + 1 < n and line[i + 1] == '/') or
       (c == '#' and not isImmediateHash(line, i)):
      result.add MonarchToken(start: i, tokenType: TokenComment)
      break

    # Block comment: `/* ... */`.
    if c == '/' and i + 1 < n and line[i + 1] == '*':
      let closeAt = line.find("*/", i + 2)
      result.add MonarchToken(start: i, tokenType: TokenComment)
      if closeAt < 0:
        state.inBlockComment = true
        break
      i = closeAt + 2
      continue

    # String or character literal.
    if c in {'"', '\''}:
      let quote = c
      let start = i
      inc i
      while i < n:
        if line[i] == '\\' and i + 1 < n:
          i += 2
        elif line[i] == quote:
          inc i
          break
        else:
          inc i
      result.add MonarchToken(start: start, tokenType: TokenString)
      continue

    # AT&T register `%rax`, `%xmm0`, `%fs`.
    if c == '%' and i + 1 < n and isIdentStart(line[i + 1]):
      let start = i
      inc i
      while i < n and isIdentCont(line[i]):
        inc i
      result.add MonarchToken(start: start, tokenType: TokenRegister)
      continue

    # Immediate `$0x10`, `$-8`, `$symbol` or ARM `#16`, `#0x20`.
    if c == '$' or (c == '#' and isImmediateHash(line, i)):
      let start = i
      if i + 1 < n and (line[i + 1] in {'0'..'9'} or
         (line[i + 1] in {'+', '-'} and i + 2 < n and line[i + 2] in {'0'..'9'})):
        let (stop, hex) = scanNumberEnd(line, start)
        result.add MonarchToken(start: start,
          tokenType: if hex: TokenHex else: TokenNumber)
        i = max(start + 1, stop)
      else:
        inc i
        while i < n and isIdentCont(line[i]):
          inc i
        result.add MonarchToken(start: start, tokenType: TokenSymbol)
      continue

    # Hex or decimal literal (including leading instruction offset/address).
    if c in {'0'..'9'} or
       (c in {'+', '-'} and not seenMnemonic and i + 1 < n and line[i + 1] in {'0'..'9'}):
      let start = i
      let (stop, hex) = scanNumberEnd(line, start)
      result.add MonarchToken(start: start,
        tokenType: if hex: TokenHex else: TokenNumber)
      # Optional trailing `:` on an address column (`401120:`).
      if stop < n and line[stop] == ':':
        result.add MonarchToken(start: stop, tokenType: TokenDelim)
        i = stop + 1
      else:
        i = max(start + 1, stop)
      continue

    # Disassembler symbol reference `<func+0x14>`.
    if c == '<' and seenMnemonic:
      let closeAt = line.find('>', i + 1)
      if closeAt > i:
        result.add MonarchToken(start: i, tokenType: TokenBracket)
        var k = i + 1
        while k < closeAt:
          if line[k] in {'+', '-'}:
            result.add MonarchToken(start: k, tokenType: TokenOperator)
            inc k
            if k < closeAt and line[k] in {'0'..'9'}:
              let (stop, hex) = scanNumberEnd(line, k)
              let endNum = min(stop, closeAt)
              result.add MonarchToken(start: k,
                tokenType: if hex: TokenHex else: TokenNumber)
              k = max(k + 1, endNum)
          else:
            let symStart = k
            while k < closeAt and line[k] notin {'+', '-'}:
              inc k
            result.add MonarchToken(start: symStart, tokenType: TokenSymbol)
        result.add MonarchToken(start: closeAt, tokenType: TokenBracket)
        i = closeAt + 1
        continue

    # Brackets `[` `]` `(` `)` `{` `}`.
    if c in {'[', ']', '(', ')', '{', '}'}:
      result.add MonarchToken(start: i, tokenType: TokenBracket)
      inc i
      continue

    # Delimiters `,` `:`.
    if c in {',', ':'}:
      result.add MonarchToken(start: i, tokenType: TokenDelim)
      inc i
      continue

    # Operators `+` `-` `*` `!`.
    if c in {'+', '-', '*', '!', '<', '>', '='}:
      result.add MonarchToken(start: i, tokenType: TokenOperator)
      inc i
      continue

    # Identifiers, directives (`.cfi_startproc`), labels (`LBB0_1:`), mnemonics, registers.
    if isIdentStart(c):
      let start = i
      inc i
      while i < n and isIdentCont(line[i]):
        inc i
      let word = line[start ..< i]
      let lower = word.toLowerAscii()
      if i < n and line[i] == ':' and not (i + 1 < n and line[i + 1] == ':'):
        # Label definition (`main:`, `.LBB0_1:`), or segment override (`fs:[0x28]`).
        if not seenMnemonic:
          result.add MonarchToken(start: start, tokenType: TokenLabel)
          result.add MonarchToken(start: i, tokenType: TokenDelim)
          inc i
          continue
        elif isRegisterName(word):
          result.add MonarchToken(start: start, tokenType: TokenRegister)
          continue
      if word[0] == '.' and not seenMnemonic:
        result.add MonarchToken(start: start, tokenType: TokenDirective)
        seenMnemonic = true
        continue
      if not seenMnemonic:
        seenMnemonic = true
        if isSizeOrQualifier(lower):
          # Prefix instruction (`lock`, `rep`, `bnd`) — next word is still the mnemonic!
          seenMnemonic = false
          result.add MonarchToken(start: start, tokenType: TokenKeyword)
        elif isControlFlowMnemonic(lower):
          result.add MonarchToken(start: start, tokenType: TokenKeyword)
        else:
          result.add MonarchToken(start: start, tokenType: TokenMnemonic)
      else:
        if isRegisterName(word):
          result.add MonarchToken(start: start, tokenType: TokenRegister)
        elif isSizeOrQualifier(lower):
          result.add MonarchToken(start: start, tokenType: TokenKeywordType)
        elif isControlFlowMnemonic(lower):
          result.add MonarchToken(start: start, tokenType: TokenKeyword)
        else:
          result.add MonarchToken(start: start, tokenType: TokenSymbol)
      continue

    # Any other punctuation/byte: advance cleanly without emitting a spurious class.
    inc i
