## viewmodels/nim_display.nim
##
## Pure display helpers for Nim runtime traces across `VARIABLES`, inline Flow,
## and `EVENT LOG`.
##
## LANE: `vm-unit` AND `vm-unit-js`. Pure `std/strutils` + `store/types` only —
## no DOM, no host, no FFI — so Electron desktop, web, TUI, GPUI, and Embed SDK
## all render identical clean Nim identifiers, types, declarations, and event text.

import std/strutils
import ../store/types as store_types

func allDigits(s: string): bool =
  if s.len == 0:
    return false
  for c in s:
    if c notin {'0'..'9'}:
      return false
  true

func isIdentStart(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '_'}

func isIdentChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

func isNimSourcePath*(path: string): bool =
  ## True for `.nim` source files (and NOT generated `.nim.c` files).
  let lower = path.toLowerAscii()
  lower.endsWith(".nim") and not lower.endsWith(".nim.c")

func isGeneratedCPath*(path: string): bool =
  let lower = path.toLowerAscii()
  lower.endsWith(".nim.c") or lower.endsWith(".nim.cpp")

func isNimCompilerTemp*(rawName: string): bool =
  ## True when `rawName` is a Nim 2 C-codegen compiler temporary or runtime
  ## bookkeeping local that should be hidden in `VARIABLES` / inline Flow when
  ## viewing Nim source (Generated C unfocused).
  if rawName.len == 0:
    return false
  if rawName in ["FR_", "nimErr_", "nimErr", "NIM_NIL"]:
    return true
  for prefix in [
    "colontmpD_", "colontmp_", "colonc", "colonenv",
    "oldNimErrFin", "nimModInfo",
    "TM__", "NTIv2__", "NTI__", "Dl_",
    "framePtr__system_", "currException__system_",
    "excHandler__system_", "nimInErrorMode__system_",
  ]:
    if rawName.startsWith(prefix):
      return true
  if rawName == "nimErrorFlag":
    return true
  # Nim compiler temp locals: `T1_`, `T2_`, `T14_`, `T15_`, ...
  if rawName.len >= 3 and rawName[0] == 'T' and rawName[^1] == '_':
    if allDigits(rawName[1 .. ^2]):
      return true
  # Nim hidden openArray length helper parameter (`wire_p0Len_0`, `frames_p0Len_0`).
  if rawName.endsWith("Len_0") and rawName.len > "Len_0".len:
    return true
  false

func demangleNimVarName*(rawName: string): string =
  ## Strip Nim 2 C-mangled suffixes from runtime local / parameter / global names
  ## for display in `VARIABLES` and inline Flow:
  ## - `"Result"`              -> `"result"`
  ## - `"wire_p0"`             -> `"wire"`
  ## - `"step_p1"`             -> `"step"`
  ## - `"frameIdx_1"`          -> `"frameIdx"`
  ## - `"op_1"`                -> `"op"`
  ## - `"foo__netpulse_u12"`   -> `"foo"`
  ## Leaves plain names, snake_case (`my_var`), and double-underscore (`my__1`)
  ## untouched.
  if rawName.len == 0:
    return rawName
  if rawName == "Result":
    return "result"
  # 1. Module/uniqueness suffix: `<name>__<module>_u<digits>` or `<name>__<module>_<digits>`
  let dbl = rawName.rfind("__")
  if dbl > 0 and dbl + 2 < rawName.len:
    let suffix = rawName[dbl + 2 .. ^1]
    let uPos = suffix.rfind('_')
    if uPos > 0 and uPos + 1 < suffix.len:
      let modPart = suffix[0 ..< uPos]
      let numPart = suffix[uPos + 1 .. ^1]
      let validNum =
        (numPart.len >= 2 and numPart[0] == 'u' and allDigits(numPart[1 .. ^1])) or
        allDigits(numPart)
      if validNum and modPart.len > 0 and modPart[0] in {'a'..'z', 'A'..'Z'}:
        var base = rawName[0 ..< dbl]
        if base.len > 1 and base[^1] == '_':
          base.setLen(base.len - 1)
        if base.len > 0 and isIdentStart(base[0]):
          return base

  # 2. Parameter suffix: `<name>_p<digits>` (e.g. `wire_p0`, `step_p1`)
  let pPos = rawName.rfind("_p")
  if pPos > 0 and pPos + 2 < rawName.len:
    if allDigits(rawName[pPos + 2 .. ^1]):
      let base = rawName[0 ..< pPos]
      if base.len > 0 and base[^1] != '_' and isIdentStart(base[0]):
        return base

  # 3. Local uniqueness suffix: `<name>_<digits>` (e.g. `frameIdx_1`, `op_1`)
  let uPos = rawName.rfind('_')
  if uPos > 0 and uPos + 1 < rawName.len:
    if allDigits(rawName[uPos + 1 .. ^1]):
      let base = rawName[0 ..< uPos]
      if base.len > 0 and base[^1] != '_' and isIdentStart(base[0]):
        return base

  rawName

func stripTypeHash(name: string): string =
  let sep = name.rfind("__")
  var base = if sep > 0: name[0 ..< sep] else: name
  base = base.replace("colonObjectType_", "").replace("colonObjectType", "")
  while base.len > 0 and base[^1] == '_':
    base.setLen(base.len - 1)
  base

func isUnmistakableNimCType*(rawType: string): bool =
  ## True when `rawType` is a Nim C-codegen typedef/struct name (even without
  ## language context).
  var t = rawType.strip()
  for prefix in ["const ", "struct ", "enum "]:
    if t.startsWith(prefix):
      t = t[prefix.len .. ^1].strip()
  while t.endsWith("*"):
    t = t[0 ..< t.len - 1].strip()
  t in [
    "NI", "NI8", "NI16", "NI32", "NI64",
    "NU", "NU8", "NU16", "NU32", "NU64",
    "NF", "NF32", "NF64",
    "NIM_BOOL", "NIM_CHAR", "NCSTRING",
    "NimStringV2", "NimStringDesc",
  ] or
    t.startsWith("tyObject_") or
    t.startsWith("tyEnum_") or
    t.startsWith("tyDistinct_") or
    t.startsWith("tySequence_") or
    t.startsWith("tyOpenArray_") or
    t.startsWith("tyTuple_") or
    t.startsWith("tyArray_") or
    t.startsWith("tySet_") or
    t.startsWith("tyRange_") or
    t.startsWith("tyUncheckedArray_")

func mapNimDisplayType*(rawType: string): string =
  ## Map C primitive and Nim internal C-codegen type names to clean Nim types
  ## for `VARIABLES`:
  ## - `NI` / `long` / `long long`      -> `int`
  ## - `NI32`                           -> `int32`
  ## - `NI16` / `short`                 -> `int16`
  ## - `NI8` / `signed char`            -> `int8`
  ## - `NU16` / `unsigned short`        -> `uint16`
  ## - `NU8` / `unsigned char`          -> `uint8`
  ## - `NU32` / `unsigned int`          -> `uint32`
  ## - `NU64` / `unsigned long`         -> `uint64` / `uint`
  ## - `NF` / `double`                  -> `float`
  ## - `NF32` / `float`                 -> `float32`
  ## - `NIM_BOOL` / `_Bool`             -> `bool`
  ## - `NIM_CHAR`                       -> `char`
  ## - `NimStringV2` / `NimStringDesc`  -> `string`
  ## - `tyObject_<Name>__*`             -> `<Name>` (or `ref <Name>` if pointer)
  ## - `tySequence__*`                  -> `seq[...]`
  ## - `tyOpenArray__*`                 -> `openArray[...]`
  var t = rawType.strip()
  if t.len == 0:
    return t

  # Recursively clean generic wrappers like `seq[NU8]`, `openArray[tyObject_SensorPacket__abc]`,
  # `array[9, NU8]`, `ref tyObject_Foo__xyz`.
  for wrapper in ["seq[", "openArray["]:
    if t.startsWith(wrapper) and t.endsWith("]"):
      let inner = t[wrapper.len .. ^2].strip()
      if inner.len > 0:
        return wrapper & mapNimDisplayType(inner) & "]"
  if t.startsWith("array[") and t.endsWith("]"):
    let inner = t["array[".len .. ^2]
    let comma = inner.find(',')
    if comma > 0:
      let dim = inner[0 ..< comma].strip()
      let elem = inner[comma + 1 .. ^1].strip()
      return "array[" & dim & ", " & mapNimDisplayType(elem) & "]"
  if t.startsWith("ref "):
    return "ref " & mapNimDisplayType(t["ref ".len .. ^1])
  if t.startsWith("ptr "):
    return "ptr " & mapNimDisplayType(t["ptr ".len .. ^1])

  for prefix in ["const ", "struct ", "enum "]:
    if t.startsWith(prefix):
      t = t[prefix.len .. ^1].strip()

  var isPtr = false
  if t.endsWith("*"):
    isPtr = true
    t = t[0 ..< t.len - 1].strip()
    if t.startsWith("const "):
      t = t["const ".len .. ^1].strip()
    if t.startsWith("struct "):
      t = t["struct ".len .. ^1].strip()

  # Nim string pointer/value types always display as `string`.
  if t in ["NimStringV2", "NimStringDesc", "NimString"]:
    return "string"
  if t == "NCSTRING":
    return "cstring"

  # Primitive C / Nim typedef mappings.
  let prim = case t
    of "NI", "long", "long long", "long int", "long long int": "int"
    of "NI8", "signed char", "int8_t": "int8"
    of "NI16", "short", "short int", "int16_t": "int16"
    of "NI32", "int32_t": "int32"
    of "NI64", "int64_t": "int64"
    of "NU", "unsigned long", "unsigned long long": "uint"
    of "NU8", "unsigned char", "uint8_t": "uint8"
    of "NU16", "unsigned short", "uint16_t": "uint16"
    of "NU32", "unsigned int", "uint32_t": "uint32"
    of "NU64", "uint64_t": "uint64"
    of "NF", "NF64", "double": "float"
    of "NF32", "float": "float32"
    of "NIM_BOOL", "_Bool": "bool"
    of "NIM_CHAR": "char"
    else: ""
  if prim.len > 0:
    return if isPtr: "ptr " & prim else: prim

  # Nim generated object/enum/distinct types.
  for tyPrefix in ["tyObject_", "tyEnum_", "tyDistinct_"]:
    if t.startsWith(tyPrefix):
      let clean = stripTypeHash(t[tyPrefix.len .. ^1])
      if clean.len > 0:
        if isPtr and tyPrefix == "tyObject_":
          return "ref " & clean
        elif isPtr:
          return "ptr " & clean
        return clean

  # Nim sequence types (`tySequence__<elem>__<hash>` or `tySequence__<hash>`).
  if t.startsWith("tySequence__"):
    let rest = t["tySequence__".len .. ^1]
    let sep = rest.find("__")
    if sep > 0:
      let elem = mapNimDisplayType(rest[0 ..< sep])
      return "seq[" & elem & "]"
    return "seq[...]"
  if t.startsWith("tySequence_"):
    return "seq[...]"

  # Nim openArray types (`tyOpenArray__<elem>__<hash>` or `tyOpenArray__<hash>`).
  if t.startsWith("tyOpenArray__"):
    let rest = t["tyOpenArray__".len .. ^1]
    let sep = rest.find("__")
    if sep > 0:
      let elem = mapNimDisplayType(rest[0 ..< sep])
      return "openArray[" & elem & "]"
    return "openArray[...]"
  if t.startsWith("tyOpenArray_"):
    return "openArray[...]"

  if t.startsWith("tyTuple__") or t.startsWith("tyTuple_"):
    return "tuple"
  if t.startsWith("tyArray__") or t.startsWith("tyArray_"):
    return "array"
  if t.startsWith("tySet_"):
    let rest = t["tySet_".len .. ^1]
    for sub in ["tyEnum_", "tyObject_", "tyRange_"]:
      if rest.startsWith(sub):
        let clean = stripTypeHash(rest[sub.len .. ^1])
        if clean.len > 0:
          return "set[" & clean & "]"
    return "set"

  rawType

func normalizeNimVariableChildren(children: seq[store_types.Variable]): seq[store_types.Variable] =
  result = newSeqOfCap[store_types.Variable](children.len)
  for child in children:
    var c = child
    if c.name.len > 0 and c.name[0] != '[':
      c.name = demangleNimVarName(c.name)
    c.typeName = mapNimDisplayType(c.typeName)
    if c.children.len > 0:
      c.children = normalizeNimVariableChildren(c.children)
    result.add c

func normalizeNimVariable*(v: store_types.Variable): store_types.Variable =
  ## Clean a Nim runtime variable row for `VARIABLES` display: demangle name
  ## (preserving watch expressions verbatim) and map C/internal types to Nim types.
  result = v
  if not v.isWatch:
    result.name = demangleNimVarName(v.name)
  result.typeName = mapNimDisplayType(v.typeName)
  if v.children.len > 0:
    result.children = normalizeNimVariableChildren(v.children)

func splitDeclNames(lhs: string): seq[string] =
  ## Extract declared identifier names from a Nim `var`/`let` LHS such as:
  ## `pings`, `a, b`, `dx*, dy* {.zigZag.}: int16`, `(x, y)`.
  var s = lhs.strip()
  # Strip type annotation after `:` (outside pragmas/parens).
  var depth = 0
  var colonPos = -1
  for i, c in s:
    if c in {'(', '[', '{'}: inc depth
    elif c in {')', ']', '}'}: dec depth
    elif c == ':' and depth == 0:
      colonPos = i
      break
  if colonPos >= 0:
    s = s[0 ..< colonPos].strip()
  if s.len >= 2 and s[0] == '(' and s[^1] == ')':
    s = s[1 .. ^2]
  for part in s.split(','):
    var item = part.strip()
    let brace = item.find('{')
    if brace >= 0:
      item = item[0 ..< brace].strip()
    item = item.strip(chars = {'`', '*', ' ', '\t'})
    if item.len > 0 and isIdentStart(item[0]):
      result.add item

func lineDeclaresName(trimmedDecl: string; targetName: string): bool =
  ## True when `trimmedDecl` (after any `var`/`let` keyword) declares `targetName`.
  let eqPos = trimmedDecl.find('=')
  let lhs =
    if eqPos >= 0:
      trimmedDecl[0 ..< eqPos]
    else:
      trimmedDecl
  for declared in splitDeclNames(lhs):
    if declared == targetName:
      return true
  false

func isNimVarDeclLine*(sourceLine: string; varName: string): bool =
  ## True when `sourceLine` is a single-line Nim `var` or `let` declaration
  ## introducing `varName` (e.g. `var pings = 0`, `let u = ...`, `var x: int = 0`).
  ## Used to suppress uninitialized C stack garbage `before ->` transitions on
  ## first initialization lines.
  let cleanName = demangleNimVarName(varName)
  if cleanName.len == 0:
    return false
  let trimmed = sourceLine.strip()
  for kw in ["var ", "let ", "var\t", "let\t"]:
    if trimmed.startsWith(kw):
      return lineDeclaresName(trimmed[kw.len .. ^1].strip(), cleanName)
  false

func indentOf(line: string): int =
  for c in line:
    if c == ' ': inc result
    elif c == '\t': result += 2
    else: break

func isNimVarDeclAt*(sourceLines: openArray[string]; line1Based: int;
                     varName: string): bool =
  ## Declaration-line check that handles both single-line `var pings = 0` /
  ## `let u = ...` and indented multi-line `var` / `let` blocks:
  ##   var
  ##     pings = 0
  if line1Based < 1 or line1Based > sourceLines.len:
    return false
  let cleanName = demangleNimVarName(varName)
  if cleanName.len == 0:
    return false
  let line = sourceLines[line1Based - 1]
  if isNimVarDeclLine(line, cleanName):
    return true
  # Check enclosing `var` / `let` block header at strictly smaller indentation.
  let curIndent = indentOf(line)
  let trimmed = line.strip()
  if curIndent == 0 or trimmed.len == 0 or trimmed.startsWith("#"):
    return false
  if '=' notin trimmed and ':' notin trimmed:
    return false
  var idx = line1Based - 2
  while idx >= 0:
    let prev = sourceLines[idx]
    let prevTrim = prev.strip()
    if prevTrim.len == 0 or prevTrim.startsWith("#"):
      dec idx
      continue
    let prevIndent = indentOf(prev)
    if prevIndent < curIndent:
      if prevTrim in ["var", "let"] or prevTrim.startsWith("var #") or prevTrim.startsWith("let #"):
        return lineDeclaresName(trimmed, cleanName)
      return false
    dec idx
  false

func stripAnsiSgr*(text: string): string =
  ## Strip ANSI CSI / SGR escape sequences (`\x1b[...m`, etc.) so `std/unittest`
  ## colored stdout/stderr renders as clean readable text in `EVENT LOG` across
  ## all frontends instead of leaking raw escape codes.
  if '\x1b' notin text:
    return text
  result = newStringOfCap(text.len)
  var i = 0
  let n = text.len
  while i < n:
    if text[i] == '\x1b' and i + 1 < n and text[i + 1] == '[':
      i += 2
      while i < n and text[i] in {'0'..'9', ';', ':', '?', ' ', '<', '=', '>'}:
        inc i
      if i < n and text[i] in {'@'..'~'}:
        inc i
    else:
      result.add text[i]
      inc i

func isBinaryDataPlaceholder*(text: string): bool =
  ## True when `text` is the native backend's binary syscall placeholder
  ## (`<144 bytes of binary data>`, `<36 bytes of binary data>`).
  let t = text.strip()
  const Suffix = " bytes of binary data>"
  if t.len <= Suffix.len + 1 or t[0] != '<' or not t.endsWith(Suffix):
    return false
  allDigits(t[1 ..< t.len - Suffix.len])

func isHiddenDefaultEventRow*(kindId: int; kindName: string; value: string): bool =
  ## Hide raw non-stdout/stderr `kind=5` (`ReadOther`) binary syscalls (`fstat`
  ## 144B, `ioctl` 36B) from the default unfiltered `EVENT LOG` view.
  kindId == 5 and kindName != "stdout" and isBinaryDataPlaceholder(value)
