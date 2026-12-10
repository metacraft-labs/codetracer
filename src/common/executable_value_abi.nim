## common/executable_value_abi.nim — a recorded value, encoded for a project's
## executable definition (Project-Definitions §7.1, ABI version 2).
##
## Version 1 handed a module the value's one-line RENDERING, so a module could
## not ask how many members a record has or what they are called. Version 2
## hands it the value as a tree, in a byte layout small enough to walk with the
## `i32`/`i64` loads the sandbox implements:
##
##   byte 0       completeness flag: 1 complete, 0 truncated
##   then, per node:
##     u8         kind   (`AbiKind`)
##     u16 + n    type name
##     u16 + n    text   (the scalar payload)
##     u16        member count — the members actually written
##     per member: u16 + n label, then the member's node
##
## All integers little-endian. Depth is capped at `MaxAbiDepth`, the whole
## encoding at `MaxExecutableInputBytes`; past either, members are left out,
## the container's count says how many were written, and the flag is 0 — so a
## module is never handed a count that disagrees with the bytes after it.
##
## ## THE BOUNDS ARE THE HOST'S, AND "COMPARE IN FULL" LIFTS THEM
##
## The input and depth bounds keep one call cheap and safe; they are not a
## limit on what a user can ask to compare (§7.1). `encodeStructuredValue` is
## the bounded encoding every call gets; `encodeWholeValue` is the one "Compare
## in full" asks for, with the input and depth bounds lifted and only the room
## the module's own memory has left to bound it. Either way the encoder says
## which bound it met (`AbiCut`), so a caller that wanted the whole value can
## tell the user why it does not have it rather than run over a prefix.
##
## PURE AND TOTAL: no I/O, every recursion bounded by depth and by the output
## budget, and it never raises.

import ./value_presentation
from ./project_executables import MaxExecutableInputBytes

type
  AbiKind* = enum
    akNil = 0, akInt = 1, akFloat = 2, akBool = 3, akString = 4, akChar = 5,
    akEnum = 6, akSequence = 7, akRecord = 8, akTuple = 9, akMap = 10,
    akVariant = 11, akPointer = 12, akOther = 13

  AbiCut* = enum
    ## Why an encoding is not the whole value. Each is a bound the HOST chose,
    ## named so the reason can be shown rather than only the flag.
    acBudget    ## the bytes ran out
    acDepth     ## a container deeper than the depth bound kept its members
    acField     ## a type name, text or label longer than the field bound
    acCount     ## more members than a u16 count can say

  AbiEncoding* = object
    bytes*: string
      ## The module's input: the completeness flag, then the tree.
    cuts*: set[AbiCut]
      ## Empty exactly when the flag says complete.

const
  MaxAbiDepth* = 8
  MaxAbiField* = 1024
    ## The longest type name, text or label one node carries; a longer one is
    ## cut and the flag says the tree is truncated.
  MaxAbiCount* = 0xFFFF
    ## A container's count is a u16, so it can say no more members than this:
    ## past it the rest are left out and the flag says so. Out of reach under
    ## `MaxExecutableInputBytes` (a member costs at least nine bytes); in reach
    ## once "Compare in full" lifts that bound, where a count that wrapped
    ## would be exactly the lie the flag exists to prevent.
  MaxWholeValueDepth* = 1024
    ## The depth bound "Compare in full" lifts `MaxAbiDepth` to (§7.1). A
    ## recorded value is at most `json_adapter.MaxWireDepth` (32) deep, so it
    ## never cuts one; it is here so the host's own recursion keeps a floor
    ## under a value assembled some other way.
  MaxWholeValueField* = 0xFFFF
    ## The field bound "Compare in full" lifts `MaxAbiField` to: a field's
    ## length is a u16, so this is the most the layout can carry.

func abiKindOf*(k: PValueKind): AbiKind =
  case k
  of pvkNil: akNil
  of pvkInt: akInt
  of pvkFloat: akFloat
  of pvkBool: akBool
  of pvkString, pvkCString: akString
  of pvkChar: akChar
  of pvkEnum: akEnum
  of pvkSequence: akSequence
  of pvkRecord: akRecord
  of pvkTuple: akTuple
  of pvkMap: akMap
  of pvkVariant: akVariant
  of pvkPointer, pvkReference: akPointer
  else: akOther

func u16(n: int): string =
  let v = min(n, 0xFFFF)
  $char(v and 0xFF) & $char((v shr 8) and 0xFF)

type
  Bounds = object
    depth: int
    field: int

func field(s: string; b: Bounds; cuts: var set[AbiCut]): string =
  ## A u16-length field, cut at the field bound. A cut is a truncation
  ## whatever the field is — a label included — because a module that is
  ## handed a shortened name and a complete flag has been handed a lie.
  let bound = min(b.field, 0xFFFF)
  if s.len > bound:
    cuts.incl acField
    return u16(bound) & s[0 ..< bound]
  u16(s.len) & s

func headerOf(v: PValue; b: Bounds; cuts: var set[AbiCut]): string =
  let text = if v.kind == pvkEnum and v.enumName.len > 0: v.enumName
             else: v.text
  result = $char(ord(abiKindOf(v.kind)))
  result.add field(v.typeName, b, cuts)
  result.add field(text, b, cuts)

func encodeNode(v: PValue; depth: int; budget: int; b: Bounds;
                cuts: var set[AbiCut]): string =
  ## One node and as many of its members as fit in `budget` bytes. Every
  ## member left out records the bound that left it out.
  if v.isNil:
    return $char(ord(akNil)) & u16(0) & u16(0) & u16(0)
  result = headerOf(v, b, cuts)
  var members: seq[(string, PValue)] = @[]
  case v.kind
  of pvkMap:
    for e in v.entries: members.add ("", PValue(kind: pvkTuple,
      typeName: "entry", members: @[PMember(value: e.key), PMember(value: e.val)]))
  of pvkPointer, pvkReference:
    if not v.target.isNil: members.add ("*", v.target)
  else:
    for m in v.members: members.add (m.label, m.value)
  var body = ""
  var written = 0
  if depth >= b.depth and members.len > 0:
    cuts.incl acDepth
  else:
    for (label, child) in members:
      if written >= MaxAbiCount:
        cuts.incl acCount
        break
      let room = budget - result.len - 2 - body.len
      if room <= 0:
        cuts.incl acBudget
        break
      let name = field(label, b, cuts)
      let enc = name & encodeNode(child, depth + 1, room - name.len, b, cuts)
      if enc.len > room:
        cuts.incl acBudget
        break
      body.add enc
      inc written
  result.add u16(written)
  result.add body

func encodeStructured(v: PValue; budget: int; b: Bounds): AbiEncoding =
  let tree = encodeNode(v, 0, budget - 1, b, result.cuts)
  # Only a root header longer than the budget can overrun it (the members are
  # each fitted), and only when the field bound is lifted past the budget.
  if 1 + tree.len > budget: result.cuts.incl acBudget
  result.bytes = (if result.cuts.len == 0: "\1" else: "\0") & tree

func encodeStructuredValue*(v: PValue;
                            budget = MaxExecutableInputBytes): string =
  ## The ABI version 2 input for `v`: the completeness flag, then the tree,
  ## within the bounds every call gets.
  encodeStructured(v, budget, Bounds(depth: MaxAbiDepth,
                                     field: MaxAbiField)).bytes

func encodeWholeValue*(v: PValue; room: int): AbiEncoding =
  ## "Compare in full" (§7.1): `v` with `MaxExecutableInputBytes` and the
  ## depth bound lifted for this one call. `room` is what still bounds it —
  ## the bytes of input the module's own declared memory can hold — so an
  ## encoding that would not fit stops there, says `acBudget`, and is never
  ## built larger than the module could be handed.
  encodeStructured(v, room, Bounds(depth: MaxWholeValueDepth,
                                   field: MaxWholeValueField))

func encodingIsComplete*(input: string): bool =
  ## Whether an encoded input's flag says the tree is the whole value.
  input.len > 0 and input[0] == '\1'
