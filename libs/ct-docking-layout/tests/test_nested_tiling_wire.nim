## test_nested_tiling_wire.nim — the nested-tiling protocol's binary framing
## (Nested-Tiling-Protocol.md §6.2), as laws over a corpus of messages:
##
##   * every message round-trips: `encode` then `FrameReader.next` gives it
##     back, fed whole, byte by byte, and several frames in one buffer;
##   * a payload with fields appended past the ones this version knows decodes
##     to the same message (append-only revisions);
##   * a wrong magic, an unknown version and an oversize length close the
##     connection, and the reader stays closed;
##   * a payload of exactly `NtMaxPayload` bytes is not oversize: `frameOf`
##     frames it and the reader reads it without closing;
##   * an unknown type is skipped by its length and the next frame is read;
##   * a payload shorter than its type's fields, or with a code outside its
##     table (an optional's flag other than 0 or 1 included), is skipped as
##     malformed and the stream stays in step;
##   * the header is the spec's bytes, and the varint is LEB128.

import std/[options, strutils, unittest]
import ./assertion_tally

import ct_docking_layout/nested_tiling_wire

const ExpectedAssertions = 20

var countedAssertions = 0
var lawChecks = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc corpus(): seq[NtMessage] =
  result = @[
    NtMessage(kind: nmHello, helloVersion: 1, app: "codetracer",
              windows: @[NtWindow(handle: "0x3a00007", kind: hkX11),
                         NtWindow(handle: "xdg:7f3c-é", kind: hkXdgForeign)],
              ops: {ntoFocus, ntoMove, ntoSwap, ntoResize, ntoZoom}),
    NtMessage(kind: nmHello, helloVersion: 1, app: "", windows: @[], ops: {}),
    NtMessage(kind: nmWelcome, welcomeVersion: 1, budgetMs: 50),
    NtMessage(kind: nmWelcome, welcomeVersion: 1, budgetMs: high(uint64)),
    NtMessage(kind: nmBye)]
  for op in NtOp:
    for d in NtDirection:
      result.add NtMessage(kind: nmGesture, gestureId: uint64(ord(op) * 300 + ord(d)),
                           gestureWindow: "%3", gestureOp: op,
                           gestureDirection: d, step: uint64(ord(d) * 5))
      result.add NtMessage(kind: nmPass, passWindow: "w", passOp: op,
                           passDirection: d,
                           passAlong: (if ord(d) mod 2 == 0: none(uint16)
                                       else: some(uint16(ord(op) * 9000))))
  for r in NtResult:
    result.add NtMessage(kind: nmAnswer, answerId: 127, result: r,
                         detail: (if r == ntrRefused: "a drag is in progress" else: ""))
    result.add NtMessage(kind: nmAnswer, answerId: 128, result: r, detail: "")
  for d in NtDirection:
    result.add NtMessage(kind: nmEnter, enterWindow: "0x1", fromSide: d,
                         enterAlong: uint16(ord(d) * 16383))

proc readAll(r: var FrameReader): seq[FrameResult] =
  while true:
    let f = r.next
    if f.kind == frNeedMore: return
    result.add f
    if f.kind == frClose: return

suite "Nested-Tiling-Protocol §6.2: the binary framing":

  test "every message round-trips, whole, byte by byte and back to back":
    let msgs = corpus()
    var whole, bytewise = true
    var all = ""
    for m in msgs:
      inc lawChecks
      let bytes = encode(m)
      all.add bytes
      var r: FrameReader
      r.feed(bytes)
      let got = r.readAll
      if got.len != 1 or got[0].kind != frMessage or got[0].message != m:
        whole = false
      var b: FrameReader
      var seen: seq[FrameResult] = @[]
      for ch in bytes:
        b.feed($ch)
        seen.add b.readAll
      if seen.len != 1 or seen[0].kind != frMessage or seen[0].message != m:
        bytewise = false
    var r: FrameReader
    r.feed(all)
    let got = r.readAll
    var inOrder = got.len == msgs.len
    if inOrder:
      for i, f in got:
        if f.kind != frMessage or f.message != msgs[i]: inOrder = false
    ck msgs.len >= 70
    ck whole
    ck bytewise
    ck inOrder and r.buffered == 0

  test "fields appended past the known ones are ignored":
    var same = true
    for m in corpus():
      inc lawChecks
      let longer = frameOf(typeByteOf(m.kind), payloadOf(m) & "\x05future\x00\xff")
      var r: FrameReader
      r.feed(longer)
      let f = r.next
      if f.kind != frMessage or f.message != m: same = false
    ck same

  test "a wrong magic, an unknown version or an oversize length closes":
    let good = encode(NtMessage(kind: nmBye))
    var wrongMagic = good
    wrongMagic[1] = 'X'
    var r1: FrameReader
    r1.feed(wrongMagic)
    ck r1.next.kind == frClose and r1.isClosed
    var v2 = good
    v2[2] = char(2)
    var r2: FrameReader
    r2.feed(v2)
    ck r2.next.kind == frClose
    # 65 537 announced: refused from the header alone, before any payload.
    var r3: FrameReader
    r3.feed("NT\x01\x07\x01\x00\x01\x00")
    let f3 = r3.next
    ck f3.kind == frClose and "limit" in f3.reason
    # A closed reader stays closed, whatever arrives after.
    r3.feed(good)
    ck r3.next.kind == frClose
    expect ValueError:
      discard frameOf(1, newString(NtMaxPayload + 1))
    inc countedAssertions

  test "an unknown type is skipped by its length; a malformed frame too":
    let bye = encode(NtMessage(kind: nmBye))
    var r: FrameReader
    r.feed(frameOf(42, "anything at all") & bye)
    let a = r.next
    ck a.kind == frSkipped and a.typeByte == 42
    ck r.next.kind == frMessage
    # A gesture cut short, then one naming op 9, then a good frame.
    var m: FrameReader
    m.feed(frameOf(3, "\x01\x02%3") & frameOf(3, "\x01\x02%3\x09\x01\x00") & bye)
    let s1 = m.next
    let s2 = m.next
    ck s1.kind == frMalformed and s2.kind == frMalformed and
       m.next.kind == frMessage

  test "the header and the varint are the spec's bytes":
    let f = encode(NtMessage(kind: nmWelcome, welcomeVersion: 1, budgetMs: 300))
    ck f[0 .. 7] == "NT\x01\x02\x03\x00\x00\x00"
    ck f[8 .. ^1] == "\x01\xac\x02"    # 1, then 300 = 0b10_0101100

  test "a payload of exactly NtMaxPayload bytes is framed and read back":
    # The limit is inclusive: `frameOf` raises only past it, and the reader
    # closes only over it. This answer is 1 (id) + 1 (result) + 3 (the
    # LEB128 length of its detail) + 65 531 bytes of detail: the limit.
    let m = NtMessage(kind: nmAnswer, answerId: 1, result: ntrRefused,
                      detail: repeat('x', NtMaxPayload - 5))
    ck payloadOf(m).len == NtMaxPayload
    var r: FrameReader
    r.feed(encode(m) & frameOf(42, newString(NtMaxPayload)))
    let a = r.next
    let b = r.next
    ck a.kind == frMessage and a.message == m
    ck b.kind == frSkipped and b.typeByte == 42 and not r.isClosed

  test "an optional whose flag is neither 0 nor 1 makes the frame malformed":
    # A `pass` ends with its optional `along`: a 0 flag, or a 1 flag and the
    # u16. Every other flag is a code outside its table.
    let bye = encode(NtMessage(kind: nmBye))
    var flagged, malformed = true
    for along in [none(uint16), some(513'u16)]:
      let p = payloadOf(NtMessage(kind: nmPass, passWindow: "w", passOp: ntoMove,
                                  passDirection: ntdLeft, passAlong: along))
      let flagAt = if along.isSome: p.len - 3 else: p.len - 1
      if p[flagAt] != (if along.isSome: '\x01' else: '\x00'):
        flagged = false
      for flag in 2 .. 255:
        inc lawChecks
        var bad = p
        bad[flagAt] = char(flag)
        var r: FrameReader
        r.feed(frameOf(typeByteOf(nmPass), bad) & bye)
        let f = r.next
        if f.kind != frMalformed or f.typeByte != typeByteOf(nmPass) or
            r.next.kind != frMessage:
          malformed = false
    ck flagged
    ck malformed

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions, " (", lawChecks, " law evaluations)"
  check countedAssertions == ExpectedAssertions
