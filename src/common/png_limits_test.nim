## png_limits_test — the PNG decoder's bounds (`src/common/png.nim`).
##
## Every file here is built in the test, with correct chunk CRCs, so a refusal
## is about the size or the data and not about a checksum. A refusal is always
## a `PngDecodeError`, which callers handle; the message is asserted, because
## "refused" for another reason is not what the test is about.
##
## falsifying_mutation: drop either `boundedProduct` limit in `imageDataLen` —
##   "the limit is exact" fails.
## falsifying_mutation: drop any one `needRoom` call — "data that unpacks past
##   the size" fails.
## falsifying_mutation: drop the length comparison after `inflate` — "data
##   shorter than the size" fails.
## negative_control: "pictures inside the limit decode" stays green.

import std/[strutils, unittest]
import ./png

proc be32(value: int64): string =
  for shift in [24, 16, 8, 0]:
    result.add char((value shr shift) and 0xFF)

proc crc32(data: string): int64 =
  var c = 0xFFFFFFFF'u32
  for ch in data:
    c = c xor uint32(ord(ch))
    for _ in 0 ..< 8:
      c = if (c and 1'u32) != 0: 0xEDB88320'u32 xor (c shr 1) else: c shr 1
  int64(c xor 0xFFFFFFFF'u32)

proc pngChunk(kind, data: string): string =
  be32(data.len) & kind & data & be32(crc32(kind & data))

proc header(width, height: int64; depth, colorType: int; interlace = 0): string =
  be32(width) & be32(height) & char(depth) & char(colorType) & "\x00\x00" &
    char(interlace)

proc pngOf(chunks: varargs[string]): string =
  result = "\x89PNG\r\n\x1A\n"
  for c in chunks: result.add c
  result.add pngChunk("IEND", "")

proc pngFile(width, height: int64; depth, colorType: int; idat: string;
             interlace = 0): string =
  pngOf(pngChunk("IHDR", header(width, height, depth, colorType, interlace)),
        pngChunk("IDAT", idat))

proc zlibStored(raw: string; goodSum = true): string =
  ## `raw` as a zlib stream of stored blocks: no compressor involved.
  result = "\x78\x01"
  var at = 0
  while true:
    let n = min(raw.len - at, 0xFFFF)
    let last = at + n == raw.len
    result.add(if last: '\x01' else: '\x00')
    result.add char(n and 0xFF)
    result.add char(n shr 8)
    result.add char((n xor 0xFFFF) and 0xFF)
    result.add char((n xor 0xFFFF) shr 8)
    result.add raw[at ..< at + n]
    at += n
    if last: break
  var a = 1
  var b = 0
  for ch in raw:
    a = (a + ord(ch)) mod 65521
    b = (b + a) mod 65521
  result.add be32(int64(b) shl 16 or int64(if goodSum: a else: a xor 1))

proc imageData(file: string): string =
  ## The data of the first IDAT chunk of an `encodePng` file (a compressed
  ## block; the stored ones come from `zlibStored`).
  let at = file.find("IDAT")
  var n = 0
  for i in at - 4 ..< at: n = n * 256 + ord(file[i])
  file[at + 4 ..< at + 4 + n]

proc refusal(file: string): string =
  ## The decoder's reason for refusing `file`; "decoded" when it did not.
  try:
    let d = decodePng(file)
    "decoded " & $d.width & "x" & $d.height
  except PngDecodeError as e:
    e.msg

proc refusal(file: string; limit: int): string =
  try:
    let d = decodePng(file, limit)
    "decoded " & $d.width & "x" & $d.height
  except PngDecodeError as e:
    e.msg

const
  Grey = 0
  Rgb = 2
  GreyAlpha = 4
  Rgba = 6

suite "PNG decoder: sizes and data lengths":

  test "pictures inside the limit decode":
    # The control: the same builders, sizes that are fine.
    let grey = decodePng(pngFile(2, 2, 8, Grey, zlibStored("\x00\x05\x09\x00\x06\x0A")))
    check grey.width == 2 and grey.height == 2
    check grey.rgba == @[5'u8, 5, 5, 255, 9, 9, 9, 255, 6, 6, 6, 255, 10, 10, 10, 255]
    # Sixteen bits a sample, two rows of one pixel.
    let deep = decodePng(pngFile(1, 2, 16, GreyAlpha,
      zlibStored("\x00\x11\x00\x22\x00\x00\x33\x00\x44\x00")))
    check deep.rgba == @[0x11'u8, 0x11, 0x11, 0x22, 0x33, 0x33, 0x33, 0x44]
    # One bit a sample: nine pixels need two bytes a row.
    let bits = decodePng(pngFile(9, 1, 1, Grey, zlibStored("\x00\x80\x80")))
    check bits.rgba.len == 36
    check bits.rgba[0] == 255 and bits.rgba[4] == 0 and bits.rgba[32] == 255
    # Interlaced, 1x1 to 9x9: the passes that hold no pixel have no row.
    for side in 1 .. 9:
      var raw = ""
      for (x0, y0, dx, dy) in [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8),
                               (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2),
                               (0, 1, 1, 2)]:
        let w = (side - x0 + dx - 1) div dx
        let h = (side - y0 + dy - 1) div dy
        if w > 0 and h > 0:
          for _ in 0 ..< h: raw.add "\x00" & repeat('\x07', w)
      let d = decodePng(pngFile(side, side, 8, Grey, zlibStored(raw), interlace = 1))
      check d.width == side and d.height == side
      check d.rgba.len == side * side * 4
      check 0'u8 notin d.rgba
    # A compressed block.
    var pixels = newSeq[uint8](40 * 30 * 4)
    for i in 0 ..< pixels.len: pixels[i] = uint8((i div 90) and 0xFF)
    check decodePng(encodePng(40, 30, pixels)).rgba == pixels

  test "a size over the limit is refused by its header":
    for (w, h) in [(0x7FFFFFFF'i64, 0x7FFFFFFF'i64), (0x7FFFFFFF'i64, 1'i64),
                   (1'i64, 0x7FFFFFFF'i64), (1'i64 shl 30, 1'i64 shl 30),
                   (1'i64 shl 24, 1'i64 shl 20), (40000'i64, 40000'i64)]:
      for (depth, colorType) in [(1, Grey), (8, Rgb), (16, Rgba)]:
        for interlace in [0, 1]:
          checkpoint($w & "x" & $h & " depth " & $depth & " interlace " & $interlace)
          check refusal(pngFile(w, h, depth, colorType, zlibStored("\x00"),
                                interlace)).contains("limit")

  test "a size PNG itself does not allow is refused":
    # Four-byte lengths in PNG stop at 2^31 - 1.
    for (w, h) in [(0x80000000'i64, 1'i64), (1'i64, 0xFFFFFFFF'i64),
                   (0x80000000'i64, 0x80000000'i64)]:
      checkpoint($w & "x" & $h)
      check refusal(pngFile(w, h, 8, Grey, zlibStored("\x00"))).contains("2^31")

  test "a zero size is refused":
    for (w, h) in [(0, 1), (1, 0), (0, 0)]:
      checkpoint($w & "x" & $h)
      check refusal(pngFile(w, h, 8, Grey, zlibStored("\x00"))).contains("zero extent")

  test "data shorter than the size is refused":
    let raw = "\x00\x05\x09\x00\x06\x0A"
    for n in 0 ..< raw.len:
      checkpoint($n & " of " & $raw.len & " bytes")
      check refusal(pngFile(2, 2, 8, Grey, zlibStored(raw[0 ..< n])))
        .contains("image data is " & $n & " bytes, not 6")
    # The compressed data itself cut off, in both kinds of block.
    let stored = zlibStored(raw)
    let packed = imageData(encodePng(2, 2, newSeq[uint8](16)))
    for n in 0 ..< stored.len:
      checkpoint("stored, " & $n)
      check refusal(pngFile(2, 2, 8, Grey, stored[0 ..< n])).startsWith("png: ")
    for n in 0 ..< packed.len:
      checkpoint("packed, " & $n)
      check refusal(pngFile(2, 2, 8, Rgba, packed[0 ..< n])).startsWith("png: ")

  test "data that unpacks past the size stops there":
    # The checksum of the long stream is wrong too: a decoder that unpacked it
    # all before it looked at the length would name the checksum instead.
    check refusal(pngFile(1, 1, 8, Grey, zlibStored(repeat('\x00', 300_000), goodSum = false)))
      .contains("more image data than")
    # Compressed, once as single bytes only and once as a byte and one repeat
    # of it (201 bytes), so each way of growing the output is held on its own.
    var varied = newSeq[uint8](5000 * 4)
    for i in 0 ..< varied.len: varied[i] = uint8((i * 7) mod 251)
    for file in [encodePng(5000, 1, varied), encodePng(50, 1, newSeq[uint8](200))]:
      var packed = imageData(file)
      packed[^1] = char(ord(packed[^1]) xor 1)
      check refusal(pngFile(1, 1, 8, Rgba, packed)).contains("more image data than")
    # One byte too many.
    check refusal(pngFile(2, 1, 8, Grey, zlibStored("\x00\x05\x09\x01")))
      .contains("more image data than")

  test "a header chunk of another length is refused":
    let full = header(1, 1, 8, Grey)
    for n in 0 ..< full.len:
      checkpoint($n & " bytes")
      check refusal(pngOf(pngChunk("IHDR", full[0 ..< n]))).contains("IHDR is")
    check refusal(pngOf(pngChunk("IHDR", full & "\x00"))).contains("IHDR is")

  test "a header that is not the first chunk, or not the only one, is refused":
    let head = pngChunk("IHDR", header(2, 1, 8, Grey))
    let tiny = pngChunk("IHDR", header(1, 1, 8, Grey))
    let data = pngChunk("IDAT", zlibStored("\x00\x05\x09"))
    check decodePng(pngOf(head, pngChunk("tEXt", "a\x00b"), data)).width == 2
    check refusal(pngOf(pngChunk("tEXt", "a\x00b"), head, data)).contains("the first chunk")
    check refusal(pngOf(tiny, head, data)).contains("a second IHDR")
    check refusal(pngOf(head, data, tiny)).contains("a second IHDR")

  test "a transparency chunk too short for its colour type is refused":
    for (colorType, need) in [(Grey, 2), (Rgb, 6)]:
      for n in 0 ..< need:
        checkpoint("type " & $colorType & ", " & $n & " bytes")
        # The file ends right after the chunk: nothing behind it to read.
        let file = "\x89PNG\r\n\x1A\n" &
          pngChunk("IHDR", header(1, 1, 8, colorType)) &
          pngChunk("tRNS", repeat('\x00', n))
        check refusal(file).contains("tRNS is")

  test "a damaged byte anywhere is a refusal or a picture, never a fault":
    # Every byte of the header, the palette and the data takes other values,
    # with the CRC recomputed so the decoder gets past it.
    let palette = "\x01\x02\x03\x04\x05\x06"
    let head = header(3, 2, 2, 3)
    let data = zlibStored("\x00\x10\x01\x10")
    var tried = 0
    for part in 0 .. 2:
      let source = [head, palette, data][part]
      for at in 0 ..< source.len:
        for value in [0, 1, 2, 3, 4, 7, 16, 127, 128, 255]:
          var changed = source
          changed[at] = char(value)
          let file = pngOf(
            pngChunk("IHDR", if part == 0: changed else: head),
            pngChunk("PLTE", if part == 1: changed else: palette),
            pngChunk("IDAT", if part == 2: changed else: data))
          let answer = refusal(file)
          check answer.startsWith("png: ") or answer.startsWith("decoded ")
          inc tried
    check tried == (head.len + palette.len + data.len) * 10

  test "the limit is exact, for the pixels and for the image data":
    # 4x4 RGBA8888 is 64 bytes, and its image data 4 * (1 + 4) = 20.
    let small = pngFile(4, 4, 8, Grey, zlibStored(repeat("\x00\x01\x02\x03\x04", 4)))
    check refusal(small, 64) == "decoded 4x4"
    check refusal(small, 63).contains("limit")
    # Sixteen-bit RGBA has more image data (2 * (1 + 16) = 34) than pixels
    # (16): the image data decides.
    let deep = pngFile(2, 2, 16, Rgba, zlibStored(repeat("\x00" & repeat('\x01', 16), 2)))
    check refusal(deep, 34) == "decoded 2x2"
    check refusal(deep, 33).contains("limit")
    # Interlaced, the passes add up: 5 rows for the 4x4 picture's 16 bytes.
    let woven = pngFile(4, 4, 16, Rgba, zlibStored(
      "\x00" & repeat('\x01', 8) & "\x00" & repeat('\x01', 8) &
      "\x00" & repeat('\x01', 16) & "\x00" & repeat('\x01', 16) &
      "\x00" & repeat('\x01', 16) & "\x00" & repeat('\x01', 32) &
      "\x00" & repeat('\x01', 32)), interlace = 1)
    check refusal(woven, 135) == "decoded 4x4"
    check refusal(woven, 134).contains("limit")
