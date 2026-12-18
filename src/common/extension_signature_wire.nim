## common/extension_signature_wire.nim — wire format of marketplace package
## signatures and pinned keys. No cryptography lives here: hashing and
## Ed25519 verification are done by OpenSSL (`ct/extensions_openssl.nim`).
##
## Formats (shared byte-for-byte with the marketplace signer):
## - pinned public key: `ed25519:<64 hex>` (32-byte raw Ed25519 public key)
## - signature:         `ed25519:<16 hex key id>:<128 hex signature>`, where the
##                      key id is the first 16 hex chars of SHA-512(public key)
## - signed message:    `codetracer-extension-signature-v2\n<id>\n<version>\n<sha256 hex>\n`

import std/strutils

const
  Ed25519PublicKeyBytes* = 32
  Ed25519SignatureBytes* = 64
  PackageSignaturePrefix* = "ed25519:"
  PackageSigningDomain* = "codetracer-extension-signature-v2"
  KeyIdHexChars* = 16

  ## Ed25519 group order L, little endian. Used only for the byte-wise
  ## canonical-S comparison below (no arithmetic).
  Ed25519GroupOrderLE*: array[32, byte] = [
    0xed'u8, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58,
    0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10,
  ]

type
  Ed25519PublicKey* = array[Ed25519PublicKeyBytes, byte]
  Ed25519Signature* = array[Ed25519SignatureBytes, byte]

proc toHexLowerWire*(bytes: openArray[byte]): string =
  const digits = "0123456789abcdef"
  result = newString(bytes.len * 2)
  for i, b in bytes:
    result[i * 2] = digits[int(b shr 4)]
    result[i * 2 + 1] = digits[int(b and 0x0f'u8)]

proc parseHexExact*(s: string; dst: var openArray[byte]): bool =
  ## Strict hex decode of exactly `dst.len` bytes.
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

proc formatPublicKey*(publicKey: Ed25519PublicKey): string =
  PackageSignaturePrefix & toHexLowerWire(publicKey)

proc parsePublicKey*(text: string; outKey: var Ed25519PublicKey): bool =
  let t = text.strip()
  if not t.startsWith(PackageSignaturePrefix):
    return false
  parseHexExact(t[PackageSignaturePrefix.len .. ^1], outKey)

proc packageSigningMessage*(extId, version, sha256Hex: string): seq[byte] =
  ## Canonical bytes covered by a package signature. Fields are newline
  ## separated; none of them can contain a newline (ids, SemVer and hex
  ## digests cannot), so the encoding is unambiguous.
  let s = PackageSigningDomain & "\n" & extId & "\n" & version & "\n" &
          sha256Hex.toLowerAscii() & "\n"
  result = newSeq[byte](s.len)
  for i, c in s:
    result[i] = byte(c)

proc formatPackageSignature*(keyId: string; sig: Ed25519Signature): string =
  PackageSignaturePrefix & keyId & ":" & toHexLowerWire(sig)

proc parsePackageSignature*(text: string; outKeyId: var string;
                            outSig: var Ed25519Signature): bool =
  let t = text.strip()
  if not t.startsWith(PackageSignaturePrefix):
    return false
  let rest = t[PackageSignaturePrefix.len .. ^1]
  let colon = rest.find(':')
  if colon != KeyIdHexChars:
    return false
  let kid = rest[0 ..< KeyIdHexChars]
  for c in kid:
    if c notin {'0'..'9', 'a'..'f'}:
      return false
  if not parseHexExact(rest[KeyIdHexChars + 1 .. ^1], outSig):
    return false
  outKeyId = kid
  true

proc signatureScalarIsCanonical*(sig: Ed25519Signature): bool =
  ## True when the S half of `sig` (little endian) is strictly below L.
  ## A plain byte comparison, kept as defence in depth in front of OpenSSL.
  for i in countdown(31, 0):
    let si = sig[32 + i]
    let li = Ed25519GroupOrderLE[i]
    if si < li:
      return true
    if si > li:
      return false
  false # equal to L
