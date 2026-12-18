## ct/extensions_openssl_testing.nim — TEST-ONLY Ed25519 signing helpers.
##
## Tests need to produce signatures (and derive public keys from seeds) to
## exercise the client's verifier. These helpers use OpenSSL
## (EVP_PKEY_new_raw_private_key + EVP_DigestSign) through the same symbol
## resolution as `extensions_openssl.nim`. Production code does not import
## this module; the client only verifies.

import ../common/extension_signature_wire
import ./extensions_openssl

type
  Ed25519Seed* = array[32, byte]

  FnNewRawPriv = proc(typ: cint; e: pointer; key: ptr uint8; keylen: csize_t): pointer {.cdecl, gcsafe.}
  FnGetRawPub = proc(pkey: pointer; pub: ptr uint8; len: ptr csize_t): cint {.cdecl, gcsafe.}
  FnPkeyFree = proc(pkey: pointer) {.cdecl, gcsafe.}
  FnMdCtxNew = proc(): pointer {.cdecl, gcsafe.}
  FnMdCtxFree = proc(ctx: pointer) {.cdecl, gcsafe.}
  FnDigestSignInit = proc(ctx: pointer; pctx: pointer; typ: pointer; e: pointer;
                          pkey: pointer): cint {.cdecl, gcsafe.}
  FnDigestSign = proc(ctx: pointer; sig: ptr uint8; siglen: ptr csize_t;
                      tbs: ptr uint8; tbslen: csize_t): cint {.cdecl, gcsafe.}

proc sym[T](name: string): T =
  result = cast[T](cryptoSym(name))
  doAssert not result.isNil, "test helper needs OpenSSL symbol " & name

proc withPrivateKey[R](seed: Ed25519Seed; body: proc(pkey: pointer): R): R =
  let newPriv = sym[FnNewRawPriv]("EVP_PKEY_new_raw_private_key")
  let pkeyFree = sym[FnPkeyFree]("EVP_PKEY_free")
  let pkey = newPriv(EvpPkeyEd25519, nil, unsafeAddr seed[0], csize_t(32))
  doAssert not pkey.isNil, "EVP_PKEY_new_raw_private_key failed"
  try:
    result = body(pkey)
  finally:
    pkeyFree(pkey)

proc opensslPublicKeyFromSeed*(seed: Ed25519Seed): Ed25519PublicKey =
  withPrivateKey(seed, proc(pkey: pointer): Ed25519PublicKey =
    var n = csize_t(Ed25519PublicKeyBytes)
    doAssert sym[FnGetRawPub]("EVP_PKEY_get_raw_public_key")(pkey, addr result[0], addr n) == 1
    doAssert n == csize_t(Ed25519PublicKeyBytes))

proc opensslSign*(seed: Ed25519Seed; message: openArray[byte]): Ed25519Signature =
  let msg = @message
  withPrivateKey(seed, proc(pkey: pointer): Ed25519Signature =
    let ctx = sym[FnMdCtxNew]("EVP_MD_CTX_new")()
    doAssert not ctx.isNil
    defer: sym[FnMdCtxFree]("EVP_MD_CTX_free")(ctx)
    doAssert sym[FnDigestSignInit]("EVP_DigestSignInit")(ctx, nil, nil, nil, pkey) == 1
    var n = csize_t(Ed25519SignatureBytes)
    let mp = if msg.len == 0: nil else: unsafeAddr msg[0]
    doAssert sym[FnDigestSign]("EVP_DigestSign")(ctx, addr result[0], addr n, mp, csize_t(msg.len)) == 1
    doAssert n == csize_t(Ed25519SignatureBytes))

proc seedFromHex*(hex: string): Ed25519Seed =
  doAssert parseHexExact(hex, result), "bad seed hex"

proc signPackageForTest*(seed: Ed25519Seed; extId, version, sha256Hex: string): string =
  ## Signature string in the marketplace wire format.
  let pk = opensslPublicKeyFromSeed(seed)
  let kid = opensslKeyIdOf(pk)
  doAssert kid.ok
  formatPackageSignature(kid.keyId, opensslSign(seed, packageSigningMessage(extId, version, sha256Hex)))
