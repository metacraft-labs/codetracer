import std/macros

const FrameBytes* = 2

proc makeTag(slot: int): byte {.compileTime.} =
  result = byte((slot shl 4) or 0x01)
  echo "tag slot ", slot, " -> ", result

macro defOpcodes(names: varargs[untyped]): untyped =
  result = newStmtList()
  var slot = 1
  for name in names:
    let tag = makeTag(slot)
    result.add newConstStmt(postfix(name, "*"), newLit(tag))
    inc slot
  echo "defined ", names.len, " frame opcodes"

static:
  var wireVersion = 1
  let headerBits = FrameBytes * 8
  echo "framecodec v", wireVersion, " (", headerBits, "-bit frames)"

defOpcodes(opReset, opDelta, opPing)

type
  BatchSummary* = object
    frames*: int
    pings*: int
    lastValue*: int
    peakValue*: int

proc encodeReset*(baseline: byte): array[FrameBytes, byte] =
  [opReset, baseline]

proc encodeDelta*(delta: int): array[FrameBytes, byte] =
  [opDelta, byte(delta and 0xFF)]

proc encodePing*(seqNo: byte): array[FrameBytes, byte] =
  [opPing, seqNo]

proc decodeDelta*(raw: byte; step: int = 1): int =
  let signed = int(raw)
  result = signed * step

proc decodeBatch*(wire: openArray[byte]; step: int = 1): BatchSummary =
  let count = wire.len div FrameBytes
  var current = 0
  var peak = 0
  var pings = 0
  for idx in 0 ..< count:
    let base = idx * FrameBytes
    let op = wire[base]
    let arg = wire[base + 1]
    if op == opReset:
      current = int(arg)
      if current > peak:
        peak = current
    elif op == opDelta:
      let delta = decodeDelta(arg, step)
      current += delta
      if current > peak:
        peak = current
    elif op == opPing:
      inc pings
      echo "ping seq=", arg
  result = BatchSummary(
    frames: count,
    pings: pings,
    lastValue: current,
    peakValue: peak
  )
