## Marketplace package-signature and archive-hardening tests (SEC-887).
##
## - Ed25519 / SHA-512 known-answer tests (RFC 8032 §7.1 vectors 1-3, FIPS
##   180-4 SHA-512 vectors) so the signature primitive is pinned to the
##   standard rather than only to itself.
## - `verifyPackageEd25519` and the client's fail-closed
##   `verifyMarketplacePackageSignature`: a correct signature verifies; a
##   tampered digest/version/id, an unpinned key, an unknown key id, malformed
##   signatures, a non-canonical `S`, a legacy HMAC string, an empty trust set
##   and a malformed pin are all refused.
## - `[extensions]` config: `trusted_signing_keys` round-trips, and the
##   obsolete `allow_unsigned` / `signing_key` keys no longer weaken anything.
## - `.ctext` parser: case-folded duplicates, case-insensitive `capabilities`,
##   and a regular file that is also a parent directory are refused.

import std/[os, strutils, unittest]

import ../common/[ed25519, extension_archive, extensions_config]
import ./extensions_client

proc hexBytes(s: string): seq[byte] =
  for i in 0 ..< s.len div 2:
    result.add(byte(parseHexInt(s[2 * i .. 2 * i + 1])))

proc hexOf(b: openArray[byte]): string =
  for x in b:
    result.add(toHex(x, 2).toLowerAscii())

proc seedOf(hex: string): Ed25519Seed =
  let b = hexBytes(hex)
  for i in 0 ..< 32:
    result[i] = b[i]

proc strBytes(s: string): seq[byte] =
  for c in s:
    result.add(byte(c))

const
  SeedA = "1111111111111111111111111111111111111111111111111111111111111111"
  SeedB = "2222222222222222222222222222222222222222222222222222222222222222"
  ExtId = "acme.hex-viewer"
  ExtVer = "1.4.2"
  ExtSha = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"

suite "Ed25519 and SHA-512 known-answer tests":
  test "RFC 8032 section 7.1 test vectors 1-3 (public key, signature, verify)":
    let vectors = [
      ("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
       "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
       "",
       "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"),
      ("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
       "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c",
       "72",
       "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"),
      ("c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
       "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025",
       "af82",
       "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a"),
    ]
    for (sk, pk, msg, sig) in vectors:
      let seed = seedOf(sk)
      let pub = publicKeyFromSeed(seed)
      check hexOf(pub) == pk
      let s = sign(seed, hexBytes(msg))
      check hexOf(s) == sig
      check verify(pub, hexBytes(msg), s)
      var flipped = s
      flipped[7] = flipped[7] xor 0x01'u8
      check not verify(pub, hexBytes(msg), flipped)

  test "SHA-512 FIPS 180-4 vectors including the two-block tail case":
    check hexOf(sha512(strBytes("abc"))) ==
      "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a" &
      "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
    check hexOf(sha512(newSeq[byte]())) ==
      "cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce" &
      "47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e"
    # 112 bytes: padding + length spill into a second final block.
    check hexOf(sha512(strBytes(
      "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmno" &
      "ijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu"))) ==
      "8e959b75dae313da8cf4f72814fc143f8f7779c6eb9f7fa17299aeadb6889018" &
      "501d289e4900f7e4331b99dec4b5433ac7d329eeb6dd26545e96e55b874be909"
    # Multi-block message, digest cross-checked with `openssl dgst -sha512`.
    var big = newSeq[byte](1000)
    for i in 0 ..< big.len:
      big[i] = byte(i mod 251)
    check hexOf(sha512(big)) ==
      "5096498d96f50f9a137c4db5b8b0cd38383ad55350fb5a98805fedc31fa1262f" &
      "1f0cf4d6f12d7ecd8dedd933a4c9126344fe22e937a8ad35fdeae1e876ae698b"

suite "package signature verification (pinned Ed25519 keys)":
  let keyA = publicKeyFromSeed(seedOf(SeedA))
  let keyB = publicKeyFromSeed(seedOf(SeedB))
  let goodSig = signPackageEd25519(seedOf(SeedA), ExtId, ExtVer, ExtSha)

  test "a correctly signed package verifies under its pinned key":
    check goodSig.startsWith("ed25519:" & keyIdOf(keyA) & ":")
    check verifyPackageEd25519([keyA], ExtId, ExtVer, ExtSha, goodSig)
    check verifyPackageEd25519([keyB, keyA], ExtId, ExtVer, ExtSha, goodSig)

  test "tampered digest, version or id is refused":
    let otherSha = "0" & ExtSha[1 .. ^1]
    check not verifyPackageEd25519([keyA], ExtId, ExtVer, otherSha, goodSig)
    check not verifyPackageEd25519([keyA], ExtId, "1.4.3", ExtSha, goodSig)
    check not verifyPackageEd25519([keyA], "acme.hex-viewer2", ExtVer, ExtSha, goodSig)

  test "a key that is not pinned, or an unknown key id, is refused":
    check not verifyPackageEd25519([keyB], ExtId, ExtVer, ExtSha, goodSig)
    # Same signature bytes relabelled with the pinned key's id must still fail.
    let relabelled = "ed25519:" & keyIdOf(keyB) & goodSig["ed25519:".len + 16 .. ^1]
    check not verifyPackageEd25519([keyB], ExtId, ExtVer, ExtSha, relabelled)
    check not verifyPackageEd25519(newSeq[Ed25519PublicKey](), ExtId, ExtVer, ExtSha, goodSig)

  test "malformed signatures and the legacy HMAC format are refused":
    for bad in ["", "ed25519:", "ed25519:" & keyIdOf(keyA),
                "ed25519:" & keyIdOf(keyA) & ":" & "zz".repeat(64),
                "ed25519:" & keyIdOf(keyA) & ":" & "00".repeat(63),
                "ED25519" & goodSig["ed25519".len .. ^1],
                "hmac-sha256:" & "ab".repeat(32)]:
      check not verifyPackageEd25519([keyA], ExtId, ExtVer, ExtSha, bad)

  test "a non-canonical S (S + L) is refused even though it is algebraically equal":
    var kid: string
    var sig: Ed25519Signature
    check parsePackageSignature(goodSig, kid, sig)
    # L = 2^252 + 27742317777372353535851937790883648493 (little endian).
    let groupL = hexBytes("edd3f55c1a631258d69cf7a2def9de1400000000000000000000000000000010")
    var carry = 0
    for i in 0 ..< 32:
      let v = int(sig[32 + i]) + int(groupL[i]) + carry
      sig[32 + i] = byte(v and 0xff)
      carry = v shr 8
    check carry == 0
    let malleated = formatPackageSignature(keyA, sig)
    check malleated != goodSig
    check not verifyPackageEd25519([keyA], ExtId, ExtVer, ExtSha, malleated)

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

    # One good pin next to a malformed one is still an error, not a skip.
    cfg.trustedSigningKeys = @[formatPublicKey(keyA), "ed25519:"]
    check not verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig).ok

    cfg.trustedSigningKeys = @[formatPublicKey(keyA)]
    let unsigned = verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, "")
    check not unsigned.ok
    check "unsigned" in unsigned.error
    check verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig).ok
    # Uppercase digest from a header is normalised, not a bypass or a false refusal.
    check verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha.toUpperAscii(), goodSig).ok

    cfg.trustedSigningKeys = @[formatPublicKey(keyB)]
    let wrongKey = verifyMarketplacePackageSignature(cfg, ExtId, ExtVer, ExtSha, goodSig)
    check not wrongKey.ok
    check "signature verification failed" in wrongKey.error

suite "[extensions] trusted_signing_keys configuration":
  test "pins round-trip and obsolete allow_unsigned / signing_key are ignored":
    let tmp = getTempDir() / ("ct_ext_sigcfg_" & $getCurrentProcessId())
    createDir(tmp)
    defer: removeDir(tmp)
    let pinA = formatPublicKey(publicKeyFromSeed(seedOf(SeedA)))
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
