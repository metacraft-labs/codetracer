## common/extension_archive.nim — pure-Nim `.ctext` extension package archive,
## SHA-256 integrity primitives, and strict identifier validators.
##
## Package signatures are Ed25519 and are verified by the native client
## (`ct/extensions_client.nim`) with OpenSSL (`ct/extensions_openssl.nim`);
## this module stays dependency-free so it keeps compiling on the JS backend.
##
## Zero external dependencies and compiles identically on C, JS, and WASM:
## - FIPS 180-4 SHA-256 with constant-time comparison.
## - Standard POSIX ustar (`.tar`) reader & writer for `.ctext` packages.
## - Security-hardened extraction/validation: refuses path traversal (`..`),
##   absolute paths, backslashes, NUL bytes, symlinks, hardlinks, device nodes,
##   oversized archives, missing `plugin.json`, and ambiguous `capabilities`
##   co-existence (`distribution.nim` `crAmbiguous` invariant).
## - Entry paths are compared case-folded, so an archive cannot carry two
##   entries that collide on a case-insensitive filesystem (`plugin.json` and
##   `PLUGIN.JSON`), and a file may not also be the parent of another entry.

import std/[strutils, tables]

const
  Sha256BlockSize* = 64
  Sha256DigestSize* = 32
  CtextMaxArchiveBytes* = 32 * 1024 * 1024 ## 32 MiB hard upper bound
  CtextMaxEntries* = 512
  CtextMaxPathLen* = 240
  UstarBlockSize* = 512

  sha256K: array[64, uint32] = [
    0x428a2f98'u32, 0x71374491'u32, 0xb5c0fbcf'u32, 0xe9b5dba5'u32,
    0x3956c25b'u32, 0x59f111f1'u32, 0x923f82a4'u32, 0xab1c5ed5'u32,
    0xd807aa98'u32, 0x12835b01'u32, 0x243185be'u32, 0x550c7dc3'u32,
    0x72be5d74'u32, 0x80deb1fe'u32, 0x9bdc06a7'u32, 0xc19bf174'u32,
    0xe49b69c1'u32, 0xefbe4786'u32, 0x0fc19dc6'u32, 0x240ca1cc'u32,
    0x2de92c6f'u32, 0x4a7484aa'u32, 0x5cb0a9dc'u32, 0x76f988da'u32,
    0x983e5152'u32, 0xa831c66d'u32, 0xb00327c8'u32, 0xbf597fc7'u32,
    0xc6e00bf3'u32, 0xd5a79147'u32, 0x06ca6351'u32, 0x14292967'u32,
    0x27b70a85'u32, 0x2e1b2138'u32, 0x4d2c6dfc'u32, 0x53380d13'u32,
    0x650a7354'u32, 0x766a0abb'u32, 0x81c2c92e'u32, 0x92722c85'u32,
    0xa2bfe8a1'u32, 0xa81a664b'u32, 0xc24b8b70'u32, 0xc76c51a3'u32,
    0xd192e819'u32, 0xd6990624'u32, 0xf40e3585'u32, 0x106aa070'u32,
    0x19a4c116'u32, 0x1e376c08'u32, 0x2748774c'u32, 0x34b0bcb5'u32,
    0x391c0cb3'u32, 0x4ed8aa4a'u32, 0x5b9cca4f'u32, 0x682e6ff3'u32,
    0x748f82ee'u32, 0x78a5636f'u32, 0x84c87814'u32, 0x8cc70208'u32,
    0x90befffa'u32, 0xa4506ceb'u32, 0xbef9a3f7'u32, 0xc67178f2'u32,
  ]

type
  Sha256Digest* = array[Sha256DigestSize, byte]

  CtextEntry* = object
    path*: string
    isDir*: bool
    mode*: uint32
    content*: seq[byte]

  CtextParseResult* = object
    ok*: bool
    error*: string
    entries*: seq[CtextEntry]
    manifestText*: string
    readmeText*: string

# ---------------------------------------------------------------------------
# Constant-time comparison & FIPS 180-4 SHA-256
# ---------------------------------------------------------------------------

proc rotr32(x: uint32; n: int): uint32 {.inline.} =
  (x shr n) or (x shl (32 - n))

proc ctEquals*(a, b: openArray[byte]): bool =
  ## Constant-time byte slice comparison.
  if a.len != b.len:
    return false
  var diff: byte = 0
  for i in 0 ..< a.len:
    diff = diff or (a[i] xor b[i])
  diff == 0

proc ctEquals*(a, b: string): bool =
  ## Constant-time string comparison.
  if a.len != b.len:
    return false
  var diff: uint8 = 0
  for i in 0 ..< a.len:
    diff = diff or (uint8(a[i]) xor uint8(b[i]))
  diff == 0

proc sha256Bytes*(data: openArray[byte]): Sha256Digest =
  var h: array[8, uint32] = [
    0x6a09e667'u32, 0xbb67ae85'u32, 0x3c6ef372'u32, 0xa54ff53a'u32,
    0x510e527f'u32, 0x9b05688c'u32, 0x1f83d9ab'u32, 0x5be0cd19'u32,
  ]

  let bitLen = uint64(data.len) * 8'u64
  let rem = (data.len + 1) mod 64
  let padZeros = if rem <= 56: 56 - rem else: 120 - rem
  var msg = newSeq[byte](data.len + 1 + padZeros + 8)
  for i in 0 ..< data.len:
    msg[i] = data[i]
  msg[data.len] = 0x80'u8
  let lenOff = msg.len - 8
  for i in 0 ..< 8:
    msg[lenOff + i] = byte((bitLen shr (56 - i * 8)) and 0xff'u64)

  var w: array[64, uint32]
  var offset = 0
  while offset < msg.len:
    for i in 0 ..< 16:
      let j = offset + i * 4
      w[i] = (uint32(msg[j]) shl 24) or
             (uint32(msg[j + 1]) shl 16) or
             (uint32(msg[j + 2]) shl 8) or
             uint32(msg[j + 3])
    for i in 16 ..< 64:
      let s0 = rotr32(w[i - 15], 7) xor rotr32(w[i - 15], 18) xor (w[i - 15] shr 3)
      let s1 = rotr32(w[i - 2], 17) xor rotr32(w[i - 2], 19) xor (w[i - 2] shr 10)
      w[i] = w[i - 16] + s0 + w[i - 7] + s1

    var a = h[0]
    var b = h[1]
    var c = h[2]
    var d = h[3]
    var e = h[4]
    var f = h[5]
    var g = h[6]
    var hh = h[7]

    for i in 0 ..< 64:
      let S1 = rotr32(e, 6) xor rotr32(e, 11) xor rotr32(e, 25)
      let ch = (e and f) xor ((not e) and g)
      let temp1 = hh + S1 + ch + sha256K[i] + w[i]
      let S0 = rotr32(a, 2) xor rotr32(a, 13) xor rotr32(a, 22)
      let maj = (a and b) xor (a and c) xor (b and c)
      let temp2 = S0 + maj

      hh = g
      g = f
      f = e
      e = d + temp1
      d = c
      c = b
      b = a
      a = temp1 + temp2

    h[0] += a
    h[1] += b
    h[2] += c
    h[3] += d
    h[4] += e
    h[5] += f
    h[6] += g
    h[7] += hh
    offset += 64

  for i in 0 ..< 8:
    result[i * 4]     = byte((h[i] shr 24) and 0xff'u32)
    result[i * 4 + 1] = byte((h[i] shr 16) and 0xff'u32)
    result[i * 4 + 2] = byte((h[i] shr 8) and 0xff'u32)
    result[i * 4 + 3] = byte(h[i] and 0xff'u32)

proc toHexLower*(bytes: openArray[byte]): string =
  const hexDigits = "0123456789abcdef"
  result = newString(bytes.len * 2)
  for i, b in bytes:
    result[i * 2] = hexDigits[int(b shr 4)]
    result[i * 2 + 1] = hexDigits[int(b and 0x0f'u8)]

proc stringToBytes*(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i in 0 ..< s.len:
    result[i] = byte(s[i])

proc bytesToString*(data: openArray[byte]): string =
  result = newString(data.len)
  for i in 0 ..< data.len:
    result[i] = char(data[i])

proc sha256Hex*(data: openArray[byte]): string =
  toHexLower(sha256Bytes(data))

proc sha256Hex*(s: string): string =
  sha256Hex(stringToBytes(s))

# ---------------------------------------------------------------------------
# Strict validators
# ---------------------------------------------------------------------------

proc isValidExtensionId*(id: string): bool =
  ## Strict lowercase marketplace extension identifier:
  ## `^[a-z0-9][a-z0-9._-]{1,63}$`, no `..`, no trailing `.`.
  if id.len < 2 or id.len > 64:
    return false
  if id[0] notin {'a'..'z', '0'..'9'}:
    return false
  if id[^1] == '.' or ".." in id:
    return false
  for c in id:
    if c notin {'a'..'z', '0'..'9', '.', '_', '-'}:
      return false
  true

proc isValidExtensionVersion*(ver: string): bool =
  ## Strict SemVer `major.minor.patch` (optional `-prerelease` segment).
  if ver.len < 5 or ver.len > 48:
    return false
  let dashIdx = ver.find('-')
  let core = if dashIdx >= 0: ver[0 ..< dashIdx] else: ver
  let parts = core.split('.')
  if parts.len != 3:
    return false
  for p in parts:
    if p.len == 0 or p.len > 9:
      return false
    for c in p:
      if c notin {'0'..'9'}:
        return false
  if dashIdx >= 0:
    let pre = ver[dashIdx + 1 .. ^1]
    if pre.len == 0 or ".." in pre:
      return false
    for c in pre:
      if c notin {'a'..'z', 'A'..'Z', '0'..'9', '.', '-'}:
        return false
  true

proc isValidSha256Hex*(s: string): bool =
  if s.len != 64:
    return false
  for c in s:
    if c notin {'0'..'9', 'a'..'f', 'A'..'F'}:
      return false
  true

proc validateArchiveEntryPath*(rawPath: string; normalized: var string): bool =
  ## Validates that an archive entry path is strictly relative and free of
  ## traversal (`..`), absolute roots, Windows drive prefixes, backslashes,
  ## control characters, or NUL bytes.
  var p = rawPath
  # Strip single leading "./" emitted by some tar producers.
  while p.startsWith("./"):
    p = p[2 .. ^1]
  # Strip trailing slash for directory entries during check.
  while p.len > 0 and p[^1] == '/':
    p.setLen(p.len - 1)
  if p.len == 0 or p.len > CtextMaxPathLen:
    return false
  if p[0] == '/' or p.contains('\\') or p.contains('\0'):
    return false
  if p.len >= 2 and p[1] == ':':
    return false
  for c in p:
    if ord(c) < 0x20 or ord(c) == 0x7f:
      return false
  let segs = p.split('/')
  for seg in segs:
    if seg.len == 0 or seg == "." or seg == "..":
      return false
  normalized = p
  true

# ---------------------------------------------------------------------------
# POSIX ustar `.ctext` archive writer & security-hardened reader
# ---------------------------------------------------------------------------

proc writeOctal(buf: var openArray[byte]; offset, width: int; value: uint64) =
  var v = value
  var pos = offset + width - 2
  buf[offset + width - 1] = 0'u8
  while pos >= offset:
    buf[pos] = byte(ord('0') + int(v and 7'u64))
    v = v shr 3
    dec pos

proc parseOctal(buf: openArray[byte]; offset, width: int; dest: var uint64): bool =
  var i = offset
  let stop = offset + width
  while i < stop and (buf[i] == byte(' ') or buf[i] == 0'u8):
    inc i
  var acc: uint64 = 0
  var sawDigit = false
  while i < stop and buf[i] != 0'u8 and buf[i] != byte(' '):
    let b = buf[i]
    if b < byte('0') or b > byte('7'):
      return false
    sawDigit = true
    acc = (acc shl 3) or uint64(b - byte('0'))
    inc i
  if not sawDigit:
    dest = 0'u64
    return true
  dest = acc
  true

proc readCString(buf: openArray[byte]; offset, width: int): string =
  result = ""
  for i in offset ..< offset + width:
    if buf[i] == 0'u8:
      break
    result.add(char(buf[i]))

proc isZeroBlock(data: openArray[byte]; offset: int): bool =
  for i in 0 ..< UstarBlockSize:
    if data[offset + i] != 0'u8:
      return false
  true

proc buildCtextArchive*(files: openArray[(string, string)]): seq[byte] =
  ## Builds a deterministic POSIX ustar `.ctext` archive from `(relPath, content)`
  ## pairs. Raises ValueError if any path is unsafe.
  result = @[]
  for (rawPath, content) in files:
    var cleanPath = ""
    if not validateArchiveEntryPath(rawPath, cleanPath):
      raise newException(ValueError, "unsafe archive entry path: " & rawPath)
    if cleanPath.len > 100:
      raise newException(ValueError, "archive entry path exceeds ustar name field (100 bytes): " & cleanPath)

    var hdr: array[UstarBlockSize, byte]
    for i in 0 ..< cleanPath.len:
      hdr[i] = byte(cleanPath[i])
    writeOctal(hdr, 100, 8, 0o644'u64)   # mode
    writeOctal(hdr, 108, 8, 0'u64)       # uid
    writeOctal(hdr, 116, 8, 0'u64)       # gid
    writeOctal(hdr, 124, 12, uint64(content.len)) # size
    writeOctal(hdr, 136, 12, 1734432000'u64) # deterministic mtime
    for i in 148 ..< 156:
      hdr[i] = byte(' ')
    hdr[156] = byte('0')                 # regular file
    const magic = "ustar\0"
    for i in 0 ..< magic.len:
      hdr[257 + i] = byte(magic[i])
    hdr[263] = byte('0')
    hdr[264] = byte('0')

    var chksum: uint64 = 0
    for b in hdr:
      chksum += uint64(b)
    writeOctal(hdr, 148, 7, chksum)
    hdr[155] = byte(' ')

    for b in hdr:
      result.add(b)
    for c in content:
      result.add(byte(c))
    let pad = (UstarBlockSize - (content.len mod UstarBlockSize)) mod UstarBlockSize
    for _ in 0 ..< pad:
      result.add(0'u8)

  # Two 512-byte zero blocks terminate a POSIX tar stream.
  for _ in 0 ..< (UstarBlockSize * 2):
    result.add(0'u8)

proc parseCtextArchive*(data: openArray[byte]): CtextParseResult =
  ## Validates and parses a POSIX ustar `.ctext` archive in memory without
  ## touching the filesystem. Refuses traversal, symlinks, bad checksums,
  ## missing `plugin.json`, and ambiguous `capabilities` files.
  if data.len == 0:
    return CtextParseResult(ok: false, error: "empty extension archive")
  if data.len > CtextMaxArchiveBytes:
    return CtextParseResult(ok: false, error: "extension archive exceeds 32 MiB limit")
  if (data.len mod UstarBlockSize) != 0:
    return CtextParseResult(ok: false, error: "invalid .ctext archive: length is not a multiple of 512 bytes")

  var offset = 0
  var seenPaths = initTable[string, bool]()   ## case-folded entry paths
  var filePaths = initTable[string, bool]()   ## case-folded regular-file paths
  var parentDirs = initTable[string, bool]()  ## case-folded ancestors of every entry
  var totalUncompressed = 0
  var hasManifest = false
  var hasCapabilitiesFile = false

  while offset + UstarBlockSize <= data.len:
    if isZeroBlock(data, offset):
      break
    if result.entries.len >= CtextMaxEntries:
      return CtextParseResult(ok: false, error: "extension archive exceeds maximum entry count")

    # Verify header checksum (unsigned sum with checksum field treated as spaces).
    var storedSum: uint64 = 0
    if not parseOctal(data, offset + 148, 8, storedSum):
      return CtextParseResult(ok: false, error: "invalid tar header checksum encoding")
    var computedSum: uint64 = 0
    for i in 0 ..< UstarBlockSize:
      if i >= 148 and i < 156:
        computedSum += uint64(byte(' '))
      else:
        computedSum += uint64(data[offset + i])
    if computedSum != storedSum:
      return CtextParseResult(ok: false, error: "corrupt .ctext archive: header checksum mismatch")

    let namePart = readCString(data, offset, 100)
    let prefixPart = readCString(data, offset + 345, 155)
    let rawPath = if prefixPart.len > 0: prefixPart & "/" & namePart else: namePart

    var modeVal: uint64 = 0o644'u64
    discard parseOctal(data, offset + 100, 8, modeVal)

    var sizeVal: uint64 = 0'u64
    if not parseOctal(data, offset + 124, 12, sizeVal):
      return CtextParseResult(ok: false, error: "invalid entry size in .ctext header")
    if sizeVal > uint64(CtextMaxArchiveBytes):
      return CtextParseResult(ok: false, error: "entry size exceeds maximum archive limit")

    let typeFlag = char(data[offset + 156])
    let isDir = typeFlag == '5'
    let isReg = typeFlag == '0' or typeFlag == '\0'
    if not isDir and not isReg:
      return CtextParseResult(
        ok: false,
        error: "unsafe .ctext entry type '" & $typeFlag & "' for '" & rawPath &
               "': symlinks, hardlinks, and special files are refused"
      )

    var cleanPath = ""
    if not validateArchiveEntryPath(rawPath, cleanPath):
      return CtextParseResult(
        ok: false,
        error: "unsafe .ctext entry path refused: '" & rawPath & "'"
      )

    # Case-folded so two entries that collide on a case-insensitive
    # filesystem (macOS, Windows) are refused, not extracted over each other.
    let foldedPath = cleanPath.toLowerAscii()
    if seenPaths.hasKey(foldedPath):
      return CtextParseResult(ok: false, error: "duplicate entry in .ctext archive (case-insensitive): '" & cleanPath & "'")
    seenPaths[foldedPath] = true
    # A regular file may not also be an ancestor directory of another entry.
    let segs = foldedPath.split('/')
    var ancestor = ""
    for i in 0 ..< segs.len - 1:
      ancestor = if ancestor.len == 0: segs[i] else: ancestor & "/" & segs[i]
      if filePaths.hasKey(ancestor):
        return CtextParseResult(ok: false, error: "entry '" & cleanPath & "' is nested under a regular file in .ctext archive")
      parentDirs[ancestor] = true
    if not isDir:
      if parentDirs.hasKey(foldedPath):
        return CtextParseResult(ok: false, error: "regular file '" & cleanPath & "' is also a parent directory in .ctext archive")
      filePaths[foldedPath] = true

    offset += UstarBlockSize
    let entrySize = int(sizeVal)
    totalUncompressed += entrySize
    if totalUncompressed > CtextMaxArchiveBytes:
      return CtextParseResult(ok: false, error: "uncompressed archive exceeds 32 MiB limit")
    if offset + entrySize > data.len:
      return CtextParseResult(ok: false, error: "truncated .ctext archive payload for '" & cleanPath & "'")

    var entryBytes = newSeq[byte](entrySize)
    for i in 0 ..< entrySize:
      entryBytes[i] = data[offset + i]

    let padded = ((entrySize + UstarBlockSize - 1) div UstarBlockSize) * UstarBlockSize
    offset += padded

    if not isDir:
      if cleanPath == "plugin.json":
        hasManifest = true
        result.manifestText = bytesToString(entryBytes)
      elif cleanPath == "README.md" or cleanPath == "readme.md":
        result.readmeText = bytesToString(entryBytes)
      elif foldedPath == "capabilities":
        hasCapabilitiesFile = true

    result.entries.add(CtextEntry(
      path: cleanPath,
      isDir: isDir,
      mode: uint32(modeVal and 0o777'u64),
      content: entryBytes,
    ))

  if not hasManifest:
    return CtextParseResult(ok: false, error: "invalid .ctext archive: missing root 'plugin.json'")
  if hasCapabilitiesFile:
    return CtextParseResult(
      ok: false,
      error: "invalid .ctext archive: carries both 'plugin.json' and 'capabilities' (ambiguous component role)"
    )

  result.ok = true
