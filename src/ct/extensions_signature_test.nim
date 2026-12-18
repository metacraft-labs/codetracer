## Marketplace package-signature and archive-hardening tests (SEC-887).
##
## The client verifies signatures with OpenSSL (`extensions_openssl.nim`).
## - RFC 8032 Ed25519 vectors 1, 2, 3, TEST 1024 and TEST SHA(abc) verify
##   through the OpenSSL path, each with a one-bit flip of the message and of
##   the signature as negative controls. TEST 1024 and TEST SHA(abc) come from
##   `fixtures/crypto/rfc8032-ed25519.txt` (copied from OpenSSL's test data).
## - Key ids (first 16 hex of SHA-512(public key)) are pinned to the values the
##   marketplace signer produces, cross-checked with `openssl dgst -sha512`.
## - OpenSSL SHA-256 agrees with the archive module's SHA-256.
## - Package signatures: a correct one verifies; tampered digest/version/id,
##   an unpinned key, an unknown key id, malformed strings, a non-canonical S
##   (S + L), the legacy HMAC format, an empty trust set and a malformed pin
##   are all refused.
## - Fail closed: if OpenSSL lacks the Ed25519 functions (< 1.1.1) the client
##   refuses rather than verifying any other way.
## - `[extensions]` config and `.ctext` parser hardening.

import std/[os, strutils, unittest]

import ../common/[extension_archive, extension_signature_wire, extensions_config]
import ./[extensions_client, extensions_openssl, extensions_openssl_testing]

proc hexBytes(s: string): seq[byte] =
  for i in 0 ..< s.len div 2:
    result.add(byte(parseHexInt(s[2 * i .. 2 * i + 1])))

proc hexOf(b: openArray[byte]): string = toHexLowerWire(b)

proc strBytes(s: string): seq[byte] =
  for c in s:
    result.add(byte(c))

proc toSig(hex: string): Ed25519Signature =
  doAssert parseHexExact(hex, result)

proc toPub(hex: string): Ed25519PublicKey =
  doAssert parseHexExact(hex, result)

type Vector = object
  name, seed, pub, msg, sig, keyId: string

proc loadVectors(): seq[Vector] =
  result = @[
    Vector(name: "RFC 8032 TEST 1",
      seed: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
      pub: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", msg: "",
      sig: "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b",
      keyId: "0e02a50225b4baaa"),
    Vector(name: "RFC 8032 TEST 2",
      seed: "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
      pub: "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", msg: "72",
      sig: "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00",
      keyId: "56c04d48d44f95fb"),
    Vector(name: "RFC 8032 TEST 3",
      seed: "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
      pub: "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025", msg: "af82",
      sig: "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a",
      keyId: "665f2b9558cf8e8c"),
  ]
  # TEST 1024 and TEST SHA(abc), verbatim from OpenSSL's evppkey_ecx.txt.
  let names = ["RFC 8032 TEST 1024", "RFC 8032 TEST SHA(abc)"]
  let keyIds = ["bea1ca1c4817ac1e", "b3f39d3b985a7db0"]
  var cur: Vector
  var idx = 0
  for line in lines(currentSourcePath().parentDir / "fixtures" / "crypto" / "rfc8032-ed25519.txt"):
    let eq = line.find(" = ")
    if line.startsWith("#") or eq < 0: continue
    let (k, v) = (line[0 ..< eq], line[eq + 3 .. ^1].strip())
    case k
    of "PrivateKeyRaw": cur = Vector(seed: v)
    of "PublicKeyRaw": cur.pub = v
    of "Input": cur.msg = v
    of "Output":
      cur.sig = v
      cur.name = names[idx]
      cur.keyId = keyIds[idx]
      result.add(cur)
      inc idx
    else: discard
  doAssert idx == 2, "fixture must hold TEST 1024 and TEST SHA(abc)"

const
  SeedA = "1111111111111111111111111111111111111111111111111111111111111111"
  SeedB = "2222222222222222222222222222222222222222222222222222222222222222"
  ExtId = "acme.hex-viewer"
  ExtVer = "1.4.2"
  ExtSha = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"

suite "OpenSSL Ed25519 known answers (RFC 8032)":
  let vectors = loadVectors()

  test "OpenSSL >= 1.1.1 Ed25519 functions are available in this build":
    check missingVerifySymbols().len == 0

  test "vectors 1, 2, 3, TEST 1024, TEST SHA(abc): verify, and 1-bit flips are refused":
    check vectors.len == 5
    for v in vectors:
      checkpoint v.name
      let pub = toPub(v.pub)
      let msg = hexBytes(v.msg)
      let sig = toSig(v.sig)
      check opensslEd25519Verify(pub, msg, sig) == evrValid
      # Message: flip one bit (or, for the empty message, add one byte).
      var badMsg = msg
      if badMsg.len == 0: badMsg.add(0x01'u8) else: badMsg[badMsg.len div 2] = badMsg[badMsg.len div 2] xor 0x01'u8
      check opensslEd25519Verify(pub, badMsg, sig) == evrInvalid
      # Signature: flip one bit in R and, separately, one bit in S.
      var badR = sig
      badR[3] = badR[3] xor 0x08'u8
      check opensslEd25519Verify(pub, msg, badR) == evrInvalid
      var badS = sig
      badS[40] = badS[40] xor 0x01'u8
      check opensslEd25519Verify(pub, msg, badS) == evrInvalid
      # Public key: flip one bit.
      var badPub = pub
      badPub[0] = badPub[0] xor 0x01'u8
      check opensslEd25519Verify(badPub, msg, sig) == evrInvalid

  test "test-only OpenSSL signer reproduces the vectors (deterministic Ed25519)":
    for v in vectors:
      checkpoint v.name
      let seed = seedFromHex(v.seed)
      check hexOf(opensslPublicKeyFromSeed(seed)) == v.pub
      check hexOf(opensslSign(seed, hexBytes(v.msg))) == v.sig

  test "key ids are unchanged (first 16 hex of SHA-512(public key))":
    for v in vectors:
      checkpoint v.name
      let k = opensslKeyIdOf(toPub(v.pub))
      check k.ok
      check k.keyId == v.keyId

  test "OpenSSL SHA-512 / SHA-256 known answers; SHA-256 agrees with the archive module":
    check hexOf(opensslSha512(strBytes("abc")).digest) ==
      "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a" &
      "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
    check opensslSha256Hex(strBytes("abc")).hex ==
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    check opensslSha256Hex(newSeq[byte]()).hex ==
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    for n in [0, 1, 55, 56, 63, 64, 65, 119, 120, 1000, 70_000]:
      var data = newSeq[byte](n)
      for i in 0 ..< n:
        data[i] = byte((i * 31 + 7) mod 256)
      check opensslSha256Hex(data).hex == sha256Hex(data)

suite "package signature verification (pinned Ed25519 keys, OpenSSL)":
  let keyA = opensslPublicKeyFromSeed(seedFromHex(SeedA))
  let keyB = opensslPublicKeyFromSeed(seedFromHex(SeedB))
  let kidA = opensslKeyIdOf(keyA).keyId
  let kidB = opensslKeyIdOf(keyB).keyId
  let goodSig = signPackageForTest(seedFromHex(SeedA), ExtId, ExtVer, ExtSha)

  test "a correctly signed package verifies under its pinned key":
    check goodSig.startsWith("ed25519:" & kidA & ":")
    check verifyPackageSignatureOpenssl([keyA], ExtId, ExtVer, ExtSha, goodSig) == evrValid
    check verifyPackageSignatureOpenssl([keyB, keyA], ExtId, ExtVer, ExtSha, goodSig) == evrValid

  test "tampered digest, version or id is refused":
    let otherSha = "0" & ExtSha[1 .. ^1]
    check verifyPackageSignatureOpenssl([keyA], ExtId, ExtVer, otherSha, goodSig) == evrInvalid
    check verifyPackageSignatureOpenssl([keyA], ExtId, "1.4.3", ExtSha, goodSig) == evrInvalid
    check verifyPackageSignatureOpenssl([keyA], "acme.hex-viewer2", ExtVer, ExtSha, goodSig) == evrInvalid

  test "a key that is not pinned, or an unknown key id, is refused":
    check verifyPackageSignatureOpenssl([keyB], ExtId, ExtVer, ExtSha, goodSig) == evrInvalid
    let relabelled = "ed25519:" & kidB & goodSig["ed25519:".len + 16 .. ^1]
    check verifyPackageSignatureOpenssl([keyB], ExtId, ExtVer, ExtSha, relabelled) == evrInvalid
    check verifyPackageSignatureOpenssl(newSeq[Ed25519PublicKey](), ExtId, ExtVer, ExtSha, goodSig) == evrInvalid

  test "malformed signatures and the legacy HMAC format are refused":
    for bad in ["", "ed25519:", "ed25519:" & kidA,
                "ed25519:" & kidA & ":" & "zz".repeat(64),
                "ed25519:" & kidA & ":" & "00".repeat(63),
                "ED25519" & goodSig["ed25519".len .. ^1],
                "hmac-sha256:" & "ab".repeat(32)]:
      check verifyPackageSignatureOpenssl([keyA], ExtId, ExtVer, ExtSha, bad) == evrInvalid

  test "a non-canonical S (S + L) is refused":
    var kid: string
    var sig: Ed25519Signature
    check parsePackageSignature(goodSig, kid, sig)
    check signatureScalarIsCanonical(sig)
    var carry = 0
    for i in 0 ..< 32:
      let v = int(sig[32 + i]) + int(Ed25519GroupOrderLE[i]) + carry
      sig[32 + i] = byte(v and 0xff)
      carry = v shr 8
    check carry == 0
    check not signatureScalarIsCanonical(sig)
    let malleated = formatPackageSignature(kidA, sig)
    check malleated != goodSig
    check verifyPackageSignatureOpenssl([keyA], ExtId, ExtVer, ExtSha, malleated) == evrInvalid

  test "client gate: refuses with no pinned key, malformed pin, unsigned, wrong key; accepts pinned":
    var cfg = defaultExtensionsConfig()
    check cfg.trustedSigningKeys.len == 0
    let noPin = verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig)
    check not noPin.ok
    check "no trusted marketplace signing key" in noPin.error
    cfg.trustedSigningKeys = @["ed25519:not-hex"]
    let badPin = verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig)
    check not badPin.ok
    check "invalid trusted_signing_keys entry" in badPin.error
    cfg.trustedSigningKeys = @[formatPublicKey(keyA), "ed25519:"]
    check not verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig).ok
    cfg.trustedSigningKeys = @[formatPublicKey(keyA)]
    let unsigned = verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, "")
    check not unsigned.ok
    check "unsigned" in unsigned.error
    check verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig).ok
    check verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha.toUpperAscii(), goodSig).ok
    cfg.trustedSigningKeys = @[formatPublicKey(keyB)]
    let wrongKey = verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig)
    check not wrongKey.ok
    check "signature verification failed" in wrongKey.error

  test "fail closed when OpenSSL lacks Ed25519 support (no fallback)":
    var cfg = defaultExtensionsConfig()
    cfg.trustedSigningKeys = @[formatPublicKey(keyA)]
    check verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig).ok
    for missing in ["EVP_DigestVerify", "EVP_PKEY_new_raw_public_key", "EVP_sha512"]:
      checkpoint missing
      simulatedMissingSymbolsForTest = @[missing]
      try:
        check missing in missingVerifySymbols()
        let r = verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig)
        check not r.ok
        check "OpenSSL >= 1.1.1" in r.error
        check missing in r.error
        check verifyPackageSignatureOpenssl([keyA], ExtId, ExtVer, ExtSha, goodSig) == evrUnavailable
      finally:
        simulatedMissingSymbolsForTest = @[]
    check verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig).ok

suite "[extensions] trusted_signing_keys configuration":
  test "pins round-trip and obsolete allow_unsigned / signing_key are ignored":
    let tmp = getTempDir() / ("ct_ext_sigcfg_" & $getCurrentProcessId())
    createDir(tmp)
    defer: removeDir(tmp)
    let pinA = formatPublicKey(opensslPublicKeyFromSeed(seedFromHex(SeedA)))
    let cfgPath = tmp / "config.toml"
    writeFile(cfgPath, "[extensions]\n" &
      "allow_unsigned = true\n" &
      "signing_key = \"shared-hmac-secret\"\n" &
      "trusted_signing_keys = [\"" & pinA & "\"]\n")
    let cfg = loadExtensionsConfig(explicitPath = cfgPath)
    check cfg.trustedSigningKeys == @[pinA]
    check "allow_unsigned" in cfg.ignoredLegacyKeys
    check "signing_key" in cfg.ignoredLegacyKeys
    # The obsolete keys cannot admit an unsigned package.
    check not verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, "").ok

    saveExtensionsConfigToml(cfgPath, cfg)
    let raw = readFile(cfgPath)
    check "allow_unsigned" notin raw
    check "signing_key =" notin raw
    check ("trusted_signing_keys = [\"" & pinA & "\"]") in raw
    check loadExtensionsConfig(explicitPath = cfgPath).trustedSigningKeys == @[pinA]

suite ".ctext parser case-folding and nesting hardening":
  let manifest = """{"id":"acme.x","version":"1.0.0"}"""

  test "case-variant duplicates collide (plugin.json + PLUGIN.JSON, README twice)":
    let dupManifest = parseCtextArchive(buildCtextArchive([
      ("plugin.json", manifest), ("PLUGIN.JSON", "{}")]))
    check not dupManifest.ok
    check "duplicate" in dupManifest.error
    let dupFile = parseCtextArchive(buildCtextArchive([
      ("plugin.json", manifest), ("lib/Main.wasm", "a"), ("lib/main.wasm", "b")]))
    check not dupFile.ok

  test "a root capabilities file is refused regardless of case":
    for name in ["capabilities", "Capabilities", "CAPABILITIES"]:
      let res = parseCtextArchive(buildCtextArchive([("plugin.json", manifest), (name, "process\n")]))
      check not res.ok
      check "capabilities" in res.error

  test "a regular file that is also a parent directory is refused (either order)":
    let fileFirst = parseCtextArchive(buildCtextArchive([
      ("plugin.json", manifest), ("assets", "x"), ("assets/icon.png", "y")]))
    check not fileFirst.ok
    let fileLast = parseCtextArchive(buildCtextArchive([
      ("plugin.json", manifest), ("Assets/icon.png", "y"), ("assets", "x")]))
    check not fileLast.ok
    let fine = parseCtextArchive(buildCtextArchive([
      ("plugin.json", manifest), ("assets/icon.png", "y"), ("assets/logo.png", "z")]))
    check fine.ok
