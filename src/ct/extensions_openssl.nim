## ct/extensions_openssl.nim — OpenSSL-backed hashing and Ed25519 verification
## for marketplace package signatures (native builds only).
##
## Binding: `std/openssl` links ct against libcrypto (`-lcrypto`, the same
## library ct's `-d:ssl` HTTPS uses). The EVP functions below are looked up at
## run time with `dlsym`, first in the process's global symbol scope (i.e. that
## already-linked libcrypto) and then, exactly like `std/openssl`'s own
## optional symbols, via `loadLibPattern(DLLUtilName)`. No second libcrypto is
## introduced.
##
## Fail closed: `EVP_PKEY_new_raw_public_key` and `EVP_DigestVerify` exist only
## in OpenSSL >= 1.1.1. If any required symbol is missing, verification reports
## `evrUnavailable` and the caller refuses the install. There is no fallback
## implementation.

import std/[dynlib, strutils]
from std/openssl import DLLUtilName, EVP_sha256

import ../common/extension_signature_wire

const EvpPkeyEd25519* = 1087.cint ## NID_ED25519 / EVP_PKEY_ED25519

type
  Ed25519VerifyResult* = enum
    evrValid
    evrInvalid
    evrUnavailable

  FnMdCtxNew = proc(): pointer {.cdecl, gcsafe.}
  FnMdCtxFree = proc(ctx: pointer) {.cdecl, gcsafe.}
  FnMd = proc(): pointer {.cdecl, gcsafe.}
  FnDigest = proc(data: pointer; count: csize_t; md: ptr uint8; size: ptr cuint;
                  typ: pointer; impl: pointer): cint {.cdecl, gcsafe.}
  FnNewRawPub = proc(typ: cint; e: pointer; key: ptr uint8; keylen: csize_t): pointer {.cdecl, gcsafe.}
  FnPkeyFree = proc(pkey: pointer) {.cdecl, gcsafe.}
  FnDigestVerifyInit = proc(ctx: pointer; pctx: pointer; typ: pointer; e: pointer;
                            pkey: pointer): cint {.cdecl, gcsafe.}
  FnDigestVerify = proc(ctx: pointer; sig: ptr uint8; siglen: csize_t;
                        tbs: ptr uint8; tbslen: csize_t): cint {.cdecl, gcsafe.}
  FnErrClear = proc() {.cdecl, gcsafe.}

const RequiredVerifySymbols* = [
  "EVP_MD_CTX_new", "EVP_MD_CTX_free", "EVP_sha256", "EVP_sha512", "EVP_Digest",
  "EVP_PKEY_new_raw_public_key", "EVP_PKEY_free", "EVP_DigestVerifyInit",
  "EVP_DigestVerify",
]

# Referencing a `std/openssl` import keeps libcrypto a real link dependency,
# so the process-scope lookup below resolves into that same library.
let linkAnchor {.used.} = cast[pointer](EVP_sha256)

when defined(testing):
  var simulatedMissingSymbolsForTest*: seq[string] = @[]
    ## TEST HOOK ONLY (`-d:testing`): names listed here are treated as
    ## absent, to exercise the fail-closed path an OpenSSL older than 1.1.1
    ## would take. Not compiled into production builds.

proc cryptoSym*(name: string): pointer =
  ## Resolves a libcrypto symbol, or nil when it is not available.
  var processScope {.global.}: LibHandle
  var utilLib {.global.}: LibHandle
  when defined(testing):
    if name in simulatedMissingSymbolsForTest:
      return nil
  if processScope.isNil:
    processScope = loadLib()
  if not processScope.isNil:
    result = symAddr(processScope, name)
  if result.isNil:
    if utilLib.isNil:
      utilLib = loadLibPattern(DLLUtilName)
    if not utilLib.isNil:
      result = symAddr(utilLib, name)

proc missingVerifySymbols*(): seq[string] =
  for name in RequiredVerifySymbols:
    if cryptoSym(name).isNil:
      result.add(name)

proc unavailableMessage*(): string =
  "OpenSSL >= 1.1.1 with Ed25519 support is required to verify marketplace " &
    "package signatures (missing: " & missingVerifySymbols().join(", ") & ")"

proc clearErrors() =
  let f = cast[FnErrClear](cryptoSym("ERR_clear_error"))
  if not f.isNil:
    f()

proc bytePtr(data: openArray[byte]): ptr uint8 =
  if data.len == 0: nil else: unsafeAddr data[0]

proc evpDigest(mdName: string; data: openArray[byte]; outLen: int;
               digest: var seq[byte]): bool =
  let fDigest = cast[FnDigest](cryptoSym("EVP_Digest"))
  let fMd = cast[FnMd](cryptoSym(mdName))
  if fDigest.isNil or fMd.isNil:
    return false
  let md = fMd()
  if md.isNil:
    return false
  digest = newSeq[byte](outLen)
  var size: cuint = 0
  let rc = fDigest(cast[pointer](bytePtr(data)), csize_t(data.len),
                   addr digest[0], addr size, md, nil)
  if rc != 1 or int(size) != outLen:
    clearErrors()
    return false
  true

proc opensslSha256Hex*(data: openArray[byte]): tuple[ok: bool, hex: string] =
  var d: seq[byte]
  if not evpDigest("EVP_sha256", data, 32, d):
    return (false, "")
  (true, toHexLowerWire(d))

proc opensslSha512*(data: openArray[byte]): tuple[ok: bool, digest: seq[byte]] =
  var d: seq[byte]
  if not evpDigest("EVP_sha512", data, 64, d):
    return (false, @[])
  (true, d)

proc opensslKeyIdOf*(publicKey: Ed25519PublicKey): tuple[ok: bool, keyId: string] =
  ## First 16 hex chars of SHA-512(public key), computed by OpenSSL.
  let h = opensslSha512(publicKey)
  if not h.ok:
    return (false, "")
  (true, toHexLowerWire(h.digest)[0 ..< KeyIdHexChars])

proc opensslEd25519Verify*(publicKey: Ed25519PublicKey; message: openArray[byte];
                           signature: Ed25519Signature): Ed25519VerifyResult =
  ## RFC 8032 Ed25519 verification by OpenSSL (EVP_DigestVerify). A
  ## non-canonical S is rejected before OpenSSL is consulted.
  let fNewPub = cast[FnNewRawPub](cryptoSym("EVP_PKEY_new_raw_public_key"))
  let fPkeyFree = cast[FnPkeyFree](cryptoSym("EVP_PKEY_free"))
  let fCtxNew = cast[FnMdCtxNew](cryptoSym("EVP_MD_CTX_new"))
  let fCtxFree = cast[FnMdCtxFree](cryptoSym("EVP_MD_CTX_free"))
  let fInit = cast[FnDigestVerifyInit](cryptoSym("EVP_DigestVerifyInit"))
  let fVerify = cast[FnDigestVerify](cryptoSym("EVP_DigestVerify"))
  if fNewPub.isNil or fPkeyFree.isNil or fCtxNew.isNil or fCtxFree.isNil or
     fInit.isNil or fVerify.isNil:
    return evrUnavailable

  if not signatureScalarIsCanonical(signature):
    return evrInvalid

  let pkey = fNewPub(EvpPkeyEd25519, nil, unsafeAddr publicKey[0], csize_t(Ed25519PublicKeyBytes))
  if pkey.isNil:
    clearErrors()
    return evrInvalid
  let ctx = fCtxNew()
  if ctx.isNil:
    fPkeyFree(pkey)
    clearErrors()
    return evrInvalid
  try:
    if fInit(ctx, nil, nil, nil, pkey) != 1:
      result = evrInvalid
    else:
      let rc = fVerify(ctx, unsafeAddr signature[0], csize_t(Ed25519SignatureBytes),
                       bytePtr(message), csize_t(message.len))
      result = if rc == 1: evrValid else: evrInvalid
  finally:
    fCtxFree(ctx)
    fPkeyFree(pkey)
    if result != evrValid:
      clearErrors()

proc verifyPackageSignatureOpenssl*(trustedKeys: openArray[Ed25519PublicKey];
                                    extId, version, sha256Hex, signature: string): Ed25519VerifyResult =
  ## `evrValid` only when `signature` parses, names the key id of one of
  ## `trustedKeys`, and verifies under that key over the canonical message.
  if missingVerifySymbols().len > 0:
    return evrUnavailable
  var kid: string
  var sig: Ed25519Signature
  if not parsePackageSignature(signature, kid, sig):
    return evrInvalid
  let msg = packageSigningMessage(extId, version, sha256Hex)
  for pk in trustedKeys:
    let k = opensslKeyIdOf(pk)
    if not k.ok:
      return evrUnavailable
    if k.keyId == kid:
      return opensslEd25519Verify(pk, msg, sig)
  evrInvalid
