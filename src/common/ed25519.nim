## Pure-Nim Ed25519 (RFC 8032, PureEdDSA) signing and verification, plus the
## SHA-512 it needs.
##
## The field and group arithmetic follows TweetNaCl (16 x 16-bit limbs held in
## int64). It has no external dependencies, so the marketplace service and the
## CodeTracer client can carry byte-identical copies of this file.
##
## Hardening beyond TweetNaCl:
## - `verify` rejects a non-canonical scalar `S >= L` (signature malleability).
## - `verify` rejects public keys that do not decode to a curve point.
##
## Package-signature helpers (`packageSigningMessage`, `formatPackageSignature`,
## `parsePackageSignature`, `keyIdOf`) live here so both sides build the signed
## message from the same code.

import std/strutils

const
  Ed25519SeedBytes* = 32
  Ed25519PublicKeyBytes* = 32
  Ed25519SignatureBytes* = 64
  PackageSignaturePrefix* = "ed25519:"
  PackageSigningDomain* = "codetracer-extension-signature-v2"

type
  Ed25519Seed* = array[Ed25519SeedBytes, byte]
  Ed25519PublicKey* = array[Ed25519PublicKeyBytes, byte]
  Ed25519Signature* = array[Ed25519SignatureBytes, byte]

# ---------------------------------------------------------------------------
# SHA-512 (FIPS 180-4)
# ---------------------------------------------------------------------------

const sha512K: array[80, uint64] = [
  0x428a2f98d728ae22'u64, 0x7137449123ef65cd'u64, 0xb5c0fbcfec4d3b2f'u64, 0xe9b5dba58189dbbc'u64,
  0x3956c25bf348b538'u64, 0x59f111f1b605d019'u64, 0x923f82a4af194f9b'u64, 0xab1c5ed5da6d8118'u64,
  0xd807aa98a3030242'u64, 0x12835b0145706fbe'u64, 0x243185be4ee4b28c'u64, 0x550c7dc3d5ffb4e2'u64,
  0x72be5d74f27b896f'u64, 0x80deb1fe3b1696b1'u64, 0x9bdc06a725c71235'u64, 0xc19bf174cf692694'u64,
  0xe49b69c19ef14ad2'u64, 0xefbe4786384f25e3'u64, 0x0fc19dc68b8cd5b5'u64, 0x240ca1cc77ac9c65'u64,
  0x2de92c6f592b0275'u64, 0x4a7484aa6ea6e483'u64, 0x5cb0a9dcbd41fbd4'u64, 0x76f988da831153b5'u64,
  0x983e5152ee66dfab'u64, 0xa831c66d2db43210'u64, 0xb00327c898fb213f'u64, 0xbf597fc7beef0ee4'u64,
  0xc6e00bf33da88fc2'u64, 0xd5a79147930aa725'u64, 0x06ca6351e003826f'u64, 0x142929670a0e6e70'u64,
  0x27b70a8546d22ffc'u64, 0x2e1b21385c26c926'u64, 0x4d2c6dfc5ac42aed'u64, 0x53380d139d95b3df'u64,
  0x650a73548baf63de'u64, 0x766a0abb3c77b2a8'u64, 0x81c2c92e47edaee6'u64, 0x92722c851482353b'u64,
  0xa2bfe8a14cf10364'u64, 0xa81a664bbc423001'u64, 0xc24b8b70d0f89791'u64, 0xc76c51a30654be30'u64,
  0xd192e819d6ef5218'u64, 0xd69906245565a910'u64, 0xf40e35855771202a'u64, 0x106aa07032bbd1b8'u64,
  0x19a4c116b8d2d0c8'u64, 0x1e376c085141ab53'u64, 0x2748774cdf8eeb99'u64, 0x34b0bcb5e19b48a8'u64,
  0x391c0cb3c5c95a63'u64, 0x4ed8aa4ae3418acb'u64, 0x5b9cca4f7763e373'u64, 0x682e6ff3d6b2b8a3'u64,
  0x748f82ee5defb2fc'u64, 0x78a5636f43172f60'u64, 0x84c87814a1f0ab72'u64, 0x8cc702081a6439ec'u64,
  0x90befffa23631e28'u64, 0xa4506cebde82bde9'u64, 0xbef9a3f7b2c67915'u64, 0xc67178f2e372532b'u64,
  0xca273eceea26619c'u64, 0xd186b8c721c0c207'u64, 0xeada7dd6cde0eb1e'u64, 0xf57d4f7fee6ed178'u64,
  0x06f067aa72176fba'u64, 0x0a637dc5a2c898a6'u64, 0x113f9804bef90dae'u64, 0x1b710b35131c471b'u64,
  0x28db77f523047d84'u64, 0x32caab7b40c72493'u64, 0x3c9ebe0a15c9bebc'u64, 0x431d67c49c100d4c'u64,
  0x4cc5d4becb3e42b6'u64, 0x597f299cfc657e2a'u64, 0x5fcb6fab3ad6faec'u64, 0x6c44198c4a475817'u64,
]

proc rotr64(x: uint64; n: int): uint64 {.inline.} =
  (x shr n) or (x shl (64 - n))

proc sha512*(data: openArray[byte]): array[64, byte] =
  ## SHA-512 over `data`, processed block by block (no whole-message copy).
  var h: array[8, uint64] = [
    0x6a09e667f3bcc908'u64, 0xbb67ae8584caa73b'u64, 0x3c6ef372fe94f82b'u64, 0xa54ff53a5f1d36f1'u64,
    0x510e527fade682d1'u64, 0x9b05688c2b3e6c1f'u64, 0x1f83d9abfb41bd6b'u64, 0x5be0cd19137e2179'u64,
  ]
  var w: array[80, uint64]

  proc compress(h: var array[8, uint64]; w: var array[80, uint64]; blk: openArray[byte]) =
    for i in 0 ..< 16:
      var v = 0'u64
      for j in 0 ..< 8:
        v = (v shl 8) or uint64(blk[i * 8 + j])
      w[i] = v
    for i in 16 ..< 80:
      let s0 = rotr64(w[i - 15], 1) xor rotr64(w[i - 15], 8) xor (w[i - 15] shr 7)
      let s1 = rotr64(w[i - 2], 19) xor rotr64(w[i - 2], 61) xor (w[i - 2] shr 6)
      w[i] = w[i - 16] + s0 + w[i - 7] + s1
    var a = h[0]
    var b = h[1]
    var c = h[2]
    var d = h[3]
    var e = h[4]
    var f = h[5]
    var g = h[6]
    var hh = h[7]
    for i in 0 ..< 80:
      let S1 = rotr64(e, 14) xor rotr64(e, 18) xor rotr64(e, 41)
      let ch = (e and f) xor ((not e) and g)
      let t1 = hh + S1 + ch + sha512K[i] + w[i]
      let S0 = rotr64(a, 28) xor rotr64(a, 34) xor rotr64(a, 39)
      let maj = (a and b) xor (a and c) xor (b and c)
      let t2 = S0 + maj
      hh = g
      g = f
      f = e
      e = d + t1
      d = c
      c = b
      b = a
      a = t1 + t2
    h[0] += a
    h[1] += b
    h[2] += c
    h[3] += d
    h[4] += e
    h[5] += f
    h[6] += g
    h[7] += hh

  let fullBlocks = data.len div 128
  for blkIdx in 0 ..< fullBlocks:
    compress(h, w, data.toOpenArray(blkIdx * 128, blkIdx * 128 + 127))

  # Final block(s): remaining bytes + 0x80 + zero pad + 128-bit big-endian length.
  let rem = data.len - fullBlocks * 128
  var tail: array[256, byte]
  for i in 0 ..< rem:
    tail[i] = data[fullBlocks * 128 + i]
  tail[rem] = 0x80'u8
  let tailLen = if rem + 1 + 16 <= 128: 128 else: 256
  let bitLen = uint64(data.len) * 8'u64
  let hiBits = uint64(data.len) shr 61
  for i in 0 ..< 8:
    tail[tailLen - 16 + i] = byte((hiBits shr (56 - i * 8)) and 0xff'u64)
    tail[tailLen - 8 + i] = byte((bitLen shr (56 - i * 8)) and 0xff'u64)
  compress(h, w, tail.toOpenArray(0, 127))
  if tailLen == 256:
    compress(h, w, tail.toOpenArray(128, 255))

  for i in 0 ..< 8:
    for j in 0 ..< 8:
      result[i * 8 + j] = byte((h[i] shr (56 - j * 8)) and 0xff'u64)

# ---------------------------------------------------------------------------
# GF(2^255 - 19) arithmetic (TweetNaCl representation)
# ---------------------------------------------------------------------------

type Gf = array[16, int64]

const
  gf0: Gf = [0'i64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
  gf1: Gf = [1'i64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
  gfD: Gf = [0x78a3'i64, 0x1359, 0x4dca, 0x75eb, 0xd8ab, 0x4141, 0x0a4d, 0x0070,
             0xe898, 0x7779, 0x4079, 0x8cc7, 0xfe73, 0x2b6f, 0x6cee, 0x5203]
  gfD2: Gf = [0xf159'i64, 0x26b2, 0x9b94, 0xebd6, 0xb156, 0x8283, 0x149a, 0x00e0,
              0xd130, 0xeef3, 0x80f2, 0x198e, 0xfce7, 0x56df, 0xd9dc, 0x2406]
  gfX: Gf = [0xd51a'i64, 0x8f25, 0x2d60, 0xc956, 0xa7b2, 0x9525, 0xc760, 0x692c,
             0xdc5c, 0xfdd6, 0xe231, 0xc0a4, 0x53fe, 0xcd6e, 0x36d3, 0x2169]
  gfY: Gf = [0x6658'i64, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666,
             0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666]
  gfI: Gf = [0xa0b0'i64, 0x4a0e, 0x1b27, 0xc4ee, 0xe478, 0xad2f, 0x1806, 0x2f43,
             0xd7a7, 0x3dfb, 0x0099, 0x2b4d, 0xdf0b, 0x4fc1, 0x2480, 0x2b83]

  ## Group order L = 2^252 + 27742317777372353535851937790883648493, little endian.
  groupL: array[32, int64] = [
    0xed'i64, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58,
    0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10,
  ]

proc car25519(o: var Gf) =
  for i in 0 ..< 16:
    o[i] += (1'i64 shl 16)
    let c = ashr(o[i], 16)
    if i < 15:
      o[i + 1] += c - 1
    else:
      o[0] += 38 * (c - 1)
    o[i] -= c shl 16

proc sel25519(p, q: var Gf; b: int64) =
  let c = not (b - 1)
  for i in 0 ..< 16:
    let t = c and (p[i] xor q[i])
    p[i] = p[i] xor t
    q[i] = q[i] xor t

proc pack25519(o: var array[32, byte]; n: Gf) =
  var t = n
  var m: Gf
  car25519(t)
  car25519(t)
  car25519(t)
  for _ in 0 ..< 2:
    m[0] = t[0] - 0xffed
    for i in 1 ..< 15:
      m[i] = t[i] - 0xffff - ((ashr(m[i - 1], 16)) and 1)
      m[i - 1] = m[i - 1] and 0xffff
    m[15] = t[15] - 0x7fff - ((ashr(m[14], 16)) and 1)
    let b = (ashr(m[15], 16)) and 1
    m[14] = m[14] and 0xffff
    sel25519(t, m, 1 - b)
  for i in 0 ..< 16:
    o[2 * i] = byte(t[i] and 0xff)
    o[2 * i + 1] = byte((ashr(t[i], 8)) and 0xff)

proc bytesEq32(a, b: array[32, byte]): bool =
  var d = 0'u8
  for i in 0 ..< 32:
    d = d or (a[i] xor b[i])
  d == 0

proc neq25519(a, b: Gf): bool =
  var c, d: array[32, byte]
  pack25519(c, a)
  pack25519(d, b)
  not bytesEq32(c, d)

proc par25519(a: Gf): int64 =
  var d: array[32, byte]
  pack25519(d, a)
  int64(d[0] and 1)

proc unpack25519(o: var Gf; n: openArray[byte]) =
  for i in 0 ..< 16:
    o[i] = int64(n[2 * i]) + (int64(n[2 * i + 1]) shl 8)
  o[15] = o[15] and 0x7fff

proc fAdd(o: var Gf; a, b: Gf) =
  for i in 0 ..< 16:
    o[i] = a[i] + b[i]

proc fSub(o: var Gf; a, b: Gf) =
  for i in 0 ..< 16:
    o[i] = a[i] - b[i]

proc fMul(o: var Gf; a, b: Gf) =
  var t: array[31, int64]
  for i in 0 ..< 16:
    for j in 0 ..< 16:
      t[i + j] += a[i] * b[j]
  for i in 0 ..< 15:
    t[i] += 38 * t[i + 16]
  for i in 0 ..< 16:
    o[i] = t[i]
  car25519(o)
  car25519(o)

proc fSq(o: var Gf; a: Gf) =
  fMul(o, a, a)

proc inv25519(o: var Gf; i: Gf) =
  var c = i
  for a in countdown(253, 0):
    fSq(c, c)
    if a != 2 and a != 4:
      fMul(c, c, i)
  o = c

proc pow2523(o: var Gf; i: Gf) =
  var c = i
  for a in countdown(250, 0):
    fSq(c, c)
    if a != 1:
      fMul(c, c, i)
  o = c

# ---------------------------------------------------------------------------
# Extended twisted Edwards points
# ---------------------------------------------------------------------------

type GePoint = array[4, Gf]

proc geAdd(p: var GePoint; q: GePoint) =
  var a, b, c, d, t, e, f, g, h: Gf
  fSub(a, p[1], p[0])
  fSub(t, q[1], q[0])
  fMul(a, a, t)
  fAdd(b, p[0], p[1])
  fAdd(t, q[0], q[1])
  fMul(b, b, t)
  fMul(c, p[3], q[3])
  fMul(c, c, gfD2)
  fMul(d, p[2], q[2])
  fAdd(d, d, d)
  fSub(e, b, a)
  fSub(f, d, c)
  fAdd(g, d, c)
  fAdd(h, b, a)
  fMul(p[0], e, f)
  fMul(p[1], h, g)
  fMul(p[2], g, f)
  fMul(p[3], e, h)

proc cswap(p, q: var GePoint; b: int64) =
  for i in 0 ..< 4:
    sel25519(p[i], q[i], b)

proc gePack(r: var array[32, byte]; p: GePoint) =
  var tx, ty, zi: Gf
  inv25519(zi, p[2])
  fMul(tx, p[0], zi)
  fMul(ty, p[1], zi)
  pack25519(r, ty)
  r[31] = r[31] xor byte(par25519(tx) shl 7)

proc scalarMult(p: var GePoint; q: var GePoint; s: openArray[byte]) =
  p[0] = gf0
  p[1] = gf1
  p[2] = gf1
  p[3] = gf0
  for i in countdown(255, 0):
    let b = int64((s[i div 8] shr (i and 7)) and 1)
    cswap(p, q, b)
    var qq = q
    geAdd(qq, p)
    q = qq
    var pp = p
    geAdd(pp, p)
    p = pp
    cswap(p, q, b)

proc scalarBase(p: var GePoint; s: openArray[byte]) =
  var q: GePoint
  q[0] = gfX
  q[1] = gfY
  q[2] = gf1
  fMul(q[3], gfX, gfY)
  scalarMult(p, q, s)

proc unpackNeg(r: var GePoint; p: openArray[byte]): bool =
  ## Decodes `p` as the NEGATION of a curve point. Returns false if `p` is not
  ## a valid point encoding.
  var t, chk, num, den, den2, den4, den6: Gf
  r[2] = gf1
  unpack25519(r[1], p)
  fSq(num, r[1])
  fMul(den, num, gfD)
  fSub(num, num, r[2])
  fAdd(den, r[2], den)
  fSq(den2, den)
  fSq(den4, den2)
  fMul(den6, den4, den2)
  fMul(t, den6, num)
  fMul(t, t, den)
  pow2523(t, t)
  fMul(t, t, num)
  fMul(t, t, den)
  fMul(t, t, den)
  fMul(r[0], t, den)
  fSq(chk, r[0])
  fMul(chk, chk, den)
  if neq25519(chk, num):
    fMul(r[0], r[0], gfI)
  fSq(chk, r[0])
  fMul(chk, chk, den)
  if neq25519(chk, num):
    return false
  if par25519(r[0]) == int64(p[31] shr 7):
    fSub(r[0], gf0, r[0])
  fMul(r[3], r[0], r[1])
  true

# ---------------------------------------------------------------------------
# Scalar arithmetic mod L
# ---------------------------------------------------------------------------

proc modL(r: var openArray[byte]; x: var array[64, int64]) =
  for i in countdown(63, 32):
    var carry = 0'i64
    var j = i - 32
    while j < i - 12:
      x[j] += carry - 16 * x[i] * groupL[j - (i - 32)]
      carry = ashr(x[j] + 128, 8)
      x[j] -= carry shl 8
      inc j
    x[j] += carry
    x[i] = 0
  var carry = 0'i64
  for j in 0 ..< 32:
    x[j] += carry - (ashr(x[31], 4)) * groupL[j]
    carry = ashr(x[j], 8)
    x[j] = x[j] and 255
  for j in 0 ..< 32:
    x[j] -= carry * groupL[j]
  for i in 0 ..< 32:
    x[i + 1] += ashr(x[i], 8)
    r[i] = byte(x[i] and 255)

proc reduce64(r: var array[64, byte]) =
  var x: array[64, int64]
  for i in 0 ..< 64:
    x[i] = int64(r[i])
  for i in 0 ..< 64:
    r[i] = 0
  modL(r, x)

proc scalarIsCanonical(s: openArray[byte]): bool =
  ## True when the 32-byte little-endian scalar `s` is strictly below L.
  for i in countdown(31, 0):
    let si = int64(s[i])
    if si < groupL[i]:
      return true
    if si > groupL[i]:
      return false
  false # equal to L

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

proc expandSeed(seed: Ed25519Seed): array[64, byte] =
  result = sha512(seed)
  result[0] = result[0] and 248
  result[31] = result[31] and 127
  result[31] = result[31] or 64

proc publicKeyFromSeed*(seed: Ed25519Seed): Ed25519PublicKey =
  let d = expandSeed(seed)
  var p: GePoint
  scalarBase(p, d.toOpenArray(0, 31))
  var packed: array[32, byte]
  gePack(packed, p)
  for i in 0 ..< 32:
    result[i] = packed[i]

proc sign*(seed: Ed25519Seed; message: openArray[byte]): Ed25519Signature =
  ## RFC 8032 Ed25519 signature of `message` under the key derived from `seed`.
  let d = expandSeed(seed)
  let pk = publicKeyFromSeed(seed)

  # r = H(prefix || M) mod L
  var rIn = newSeq[byte](32 + message.len)
  for i in 0 ..< 32:
    rIn[i] = d[32 + i]
  for i in 0 ..< message.len:
    rIn[32 + i] = message[i]
  var r = sha512(rIn)
  reduce64(r)

  var p: GePoint
  scalarBase(p, r.toOpenArray(0, 31))
  var rPacked: array[32, byte]
  gePack(rPacked, p)

  # h = H(R || A || M) mod L
  var hIn = newSeq[byte](64 + message.len)
  for i in 0 ..< 32:
    hIn[i] = rPacked[i]
    hIn[32 + i] = pk[i]
  for i in 0 ..< message.len:
    hIn[64 + i] = message[i]
  var h = sha512(hIn)
  reduce64(h)

  # S = (r + h * a) mod L
  var x: array[64, int64]
  for i in 0 ..< 32:
    x[i] = int64(r[i])
  for i in 0 ..< 32:
    for j in 0 ..< 32:
      x[i + j] += int64(h[i]) * int64(d[j])
  var s: array[32, byte]
  modL(s, x)

  for i in 0 ..< 32:
    result[i] = rPacked[i]
    result[32 + i] = s[i]

proc verify*(publicKey: Ed25519PublicKey; message: openArray[byte];
             signature: Ed25519Signature): bool =
  ## RFC 8032 Ed25519 verification. Rejects non-canonical `S` and public keys
  ## that are not valid point encodings.
  if not scalarIsCanonical(signature.toOpenArray(32, 63)):
    return false
  var q: GePoint
  if not unpackNeg(q, publicKey):
    return false

  var hIn = newSeq[byte](64 + message.len)
  for i in 0 ..< 32:
    hIn[i] = signature[i]
    hIn[32 + i] = publicKey[i]
  for i in 0 ..< message.len:
    hIn[64 + i] = message[i]
  var h = sha512(hIn)
  reduce64(h)

  var p: GePoint
  scalarMult(p, q, h.toOpenArray(0, 31))
  var sb: GePoint
  scalarBase(sb, signature.toOpenArray(32, 63))
  geAdd(p, sb)
  var t: array[32, byte]
  gePack(t, p)
  var rPart: array[32, byte]
  for i in 0 ..< 32:
    rPart[i] = signature[i]
  bytesEq32(rPart, t)

# ---------------------------------------------------------------------------
# Hex helpers and package-signature wire format
# ---------------------------------------------------------------------------

proc toHexLowerEd(bytes: openArray[byte]): string =
  const digits = "0123456789abcdef"
  result = newString(bytes.len * 2)
  for i, b in bytes:
    result[i * 2] = digits[int(b shr 4)]
    result[i * 2 + 1] = digits[int(b and 0x0f'u8)]

proc parseHexExact(s: string; dst: var openArray[byte]): bool =
  ## Strict lowercase/uppercase hex decode of exactly `dst.len` bytes.
  if s.len != dst.len * 2:
    return false
  for i in 0 ..< dst.len:
    var v = 0
    for k in 0 .. 1:
      let c = s[i * 2 + k]
      let nib =
        case c
        of '0'..'9': ord(c) - ord('0')
        of 'a'..'f': ord(c) - ord('a') + 10
        of 'A'..'F': ord(c) - ord('A') + 10
        else: return false
      v = v * 16 + nib
    dst[i] = byte(v)
  true

proc keyIdOf*(publicKey: Ed25519PublicKey): string =
  ## Short, stable key identifier: first 16 hex chars of SHA-512(publicKey).
  toHexLowerEd(sha512(publicKey))[0 ..< 16]

proc formatPublicKey*(publicKey: Ed25519PublicKey): string =
  ## Pin format used in client configuration: `ed25519:<64 hex>`.
  PackageSignaturePrefix & toHexLowerEd(publicKey)

proc parsePublicKey*(text: string; outKey: var Ed25519PublicKey): bool =
  let t = text.strip()
  if not t.startsWith(PackageSignaturePrefix):
    return false
  parseHexExact(t[PackageSignaturePrefix.len .. ^1], outKey)

proc parseSeedHex*(text: string; outSeed: var Ed25519Seed): bool =
  parseHexExact(text.strip(), outSeed)

proc packageSigningMessage*(extId, version, sha256Hex: string): seq[byte] =
  ## Canonical bytes covered by a package signature. Fields are newline
  ## separated; none of them may contain a newline (ids, SemVer and hex
  ## digests cannot), so the encoding is unambiguous.
  let s = PackageSigningDomain & "\n" & extId & "\n" & version & "\n" &
          sha256Hex.toLowerAscii() & "\n"
  result = newSeq[byte](s.len)
  for i, c in s:
    result[i] = byte(c)

proc formatPackageSignature*(publicKey: Ed25519PublicKey; sig: Ed25519Signature): string =
  ## Wire format: `ed25519:<16 hex key id>:<128 hex signature>`.
  PackageSignaturePrefix & keyIdOf(publicKey) & ":" & toHexLowerEd(sig)

proc parsePackageSignature*(text: string; outKeyId: var string;
                            outSig: var Ed25519Signature): bool =
  let t = text.strip()
  if not t.startsWith(PackageSignaturePrefix):
    return false
  let rest = t[PackageSignaturePrefix.len .. ^1]
  let colon = rest.find(':')
  if colon != 16:
    return false
  let kid = rest[0 ..< 16]
  for c in kid:
    if c notin {'0'..'9', 'a'..'f'}:
      return false
  if not parseHexExact(rest[17 .. ^1], outSig):
    return false
  outKeyId = kid
  true

proc signPackageEd25519*(seed: Ed25519Seed; extId, version, sha256Hex: string): string =
  let pk = publicKeyFromSeed(seed)
  formatPackageSignature(pk, sign(seed, packageSigningMessage(extId, version, sha256Hex)))

proc verifyPackageEd25519*(trustedKeys: openArray[Ed25519PublicKey];
                           extId, version, sha256Hex, signature: string): bool =
  ## True only when `signature` parses, names the key id of one of
  ## `trustedKeys`, and verifies under that key over the canonical message.
  var kid: string
  var sig: Ed25519Signature
  if not parsePackageSignature(signature, kid, sig):
    return false
  let msg = packageSigningMessage(extId, version, sha256Hex)
  for pk in trustedKeys:
    if keyIdOf(pk) == kid:
      return verify(pk, msg, sig)
  false
