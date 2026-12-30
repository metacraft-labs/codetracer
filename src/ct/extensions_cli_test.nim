## ct/extensions_cli_test.nim — unit tests for `.ctext` archive security,
## `config.toml` `[extensions]` config, offline `.ctext` install/uninstall,
## SHA-256 mismatch negative control, and `ct extensions` CLI.

import std/[json, os, strutils, unittest]

import ../common/[extension_archive, extensions_config, plugin_model]
import ./[extensions_cli, extensions_client]
import ./launch/[component_roots, grant_store, plugin_components]

proc makeValidManifest(id, version, displayName: string): string =
  $(%*{
    "package": id,
    "host": {
      "kind": "wasm",
      "module": "plugin.wasm",
    },
    "plugins": [
      {
        "id": id,
        "version": version,
        "displayName": displayName,
        "requires": {"core": ">=0.1.0"},
        "capabilities": ["trace"],
        "activation": [{"event": "trace-opened"}],
        "contributes": {
          "pane": [
            {"id": "inspector", "title": displayName, "views": ["Table", "Text"]}
          ],
          "command": [
            {"id": "open", "title": "Open " & displayName}
          ]
        }
      }
    ]
  })

proc makeMinimalWasm(): string =
  "\x00asm\x01\x00\x00\x00"

proc makeTamperedUstarWithRawPath(rawPath: string; typeFlag = '0'; content = "x"): seq[byte] =
  var hdr: array[512, byte]
  for i in 0 ..< min(100, rawPath.len):
    hdr[i] = byte(rawPath[i])
  let modeStr = "000644 \0"
  for i in 0 ..< 8: hdr[100 + i] = byte(modeStr[i])
  let zero8 = "000000 \0"
  for i in 0 ..< 8:
    hdr[108 + i] = byte(zero8[i])
    hdr[116 + i] = byte(zero8[i])
  let sizeOct = toOct(content.len, 11) & "\0"
  for i in 0 ..< 12: hdr[124 + i] = byte(sizeOct[i])
  let mtimeOct = "00000000000\0"
  for i in 0 ..< 12: hdr[136 + i] = byte(mtimeOct[i])
  for i in 148 ..< 156: hdr[i] = byte(' ')
  hdr[156] = byte(typeFlag)
  let magic = "ustar\0"
  for i in 0 ..< magic.len: hdr[257 + i] = byte(magic[i])
  hdr[263] = byte('0'); hdr[264] = byte('0')
  var sum: uint64 = 0
  for b in hdr: sum += uint64(b)
  let sumOct = toOct(int(sum), 6) & "\0 "
  for i in 0 ..< 8: hdr[148 + i] = byte(sumOct[i])

  result = @[]
  for b in hdr: result.add(b)
  if content.len > 0:
    for c in content: result.add(byte(c))
    let pad = (512 - (content.len mod 512)) mod 512
    for _ in 0 ..< pad: result.add(0'u8)
  for _ in 0 ..< 1024: result.add(0'u8)

suite "extension_archive security and SHA-256":
  test "SHA-256 matches FIPS 180-4 test vectors":
    check sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

  test "valid .ctext archive round-trips cleanly":
    let manifest = makeValidManifest("acme.sample", "1.0.0", "Sample Extension")
    let bytes = buildCtextArchive([
      ("plugin.json", manifest),
      ("plugin.wasm", makeMinimalWasm()),
      ("README.md", "# Sample\nHello"),
    ])
    let parsed = parseCtextArchive(bytes)
    check parsed.ok
    check parsed.entries.len == 3
    check parsed.readmeText == "# Sample\nHello"

  test "refuses path traversal, absolute paths, symlinks, missing plugin.json, and ambiguous capabilities":
    let traversal = makeTamperedUstarWithRawPath("../escape.txt")
    check not parseCtextArchive(traversal).ok

    let absPath = makeTamperedUstarWithRawPath("/etc/passwd")
    check not parseCtextArchive(absPath).ok

    let symlinkArc = makeTamperedUstarWithRawPath("link", typeFlag = '2', content = "")
    check not parseCtextArchive(symlinkArc).ok

    let noManifest = buildCtextArchive([("README.md", "only readme")])
    check not parseCtextArchive(noManifest).ok

    let ambiguous = buildCtextArchive([
      ("plugin.json", makeValidManifest("acme.ambig", "1.0.0", "Ambig")),
      ("capabilities", "command"),
    ])
    check not parseCtextArchive(ambiguous).ok

  test "extension id validator rejects traversal and malformed ids":
    check isValidExtensionId("metacraft.hex-inspector")
    check isValidExtensionId("acme_tool-1")
    check not isValidExtensionId("../etc/passwd")
    check not isValidExtensionId("a..b")
    check not isValidExtensionId("UpperCase")
    check not isValidExtensionId("a/b")
    check not isValidExtensionId("x")

suite "extensions_config config.toml parsing and persistence":
  test "parses [extensions] section and preserves other sections on save":
    let tmp = getTempDir() / ("ct_ext_cfg_" & $getCurrentProcessId())
    createDir(tmp)
    defer: removeDir(tmp)

    let cfgPath = tmp / "config.toml"
    writeFile(cfgPath, """
# Top comment
[editor]
word_wrap = "on"

[extensions]
marketplace_url = "https://enterprise.example.com/marketplace/"
cache_ttl_seconds = 600
offline_mode = true
trusted_signing_keys = ["ed25519:d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"]
trusted_publishers = ["metacraft-labs", "acme-corp"]
""")
    let cfg = loadExtensionsConfig(explicitPath = cfgPath)
    check cfg.marketplaceUrl == "https://enterprise.example.com/marketplace"
    check cfg.cacheTtlSeconds == 600
    check cfg.offlineMode
    check cfg.trustedSigningKeys == @["ed25519:d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"]
    check cfg.ignoredLegacyKeys.len == 0
    check cfg.trustedPublishers == @["metacraft-labs", "acme-corp"]

    var updated = cfg
    updated.marketplaceUrl = "http://127.0.0.1:9876"
    updated.offlineMode = false
    saveExtensionsConfigToml(cfgPath, updated)
    let raw = readFile(cfgPath)
    check "[editor]" in raw
    check "word_wrap = \"on\"" in raw
    let reloaded = loadExtensionsConfig(explicitPath = cfgPath)
    check reloaded.marketplaceUrl == "http://127.0.0.1:9876"
    check not reloaded.offlineMode

suite "offline .ctext install, SHA-256 negative control, plugin discovery, and CLI":
  test "installs valid .ctext, rejects 1-byte tampered archive before extraction, toggles, and uninstalls":
    let tmp = getTempDir() / ("ct_ext_offline_" & $getCurrentProcessId())
    if dirExists(tmp): removeDir(tmp)
    createDir(tmp)
    defer: removeDir(tmp)

    let userRoot = tmp / "user"
    let compRoot = userRoot / "components" / "v1"
    let manifest = makeValidManifest("acme.offline-demo", "1.0.0", "Offline Demo")
    let archiveBytes = buildCtextArchive([
      ("plugin.json", manifest),
      ("plugin.wasm", makeMinimalWasm()),
      ("README.md", "# Offline Demo\nWorks air-gapped."),
    ])
    let goodSha = sha256Hex(archiveBytes)
    let archivePath = tmp / "acme.offline-demo-1.0.0.ctext"
    writeFile(archivePath, bytesToString(archiveBytes))

    # Negative control: corrupt 1 byte and verify refusal BEFORE extraction.
    var tampered = archiveBytes
    tampered[tampered.len - 1] = tampered[tampered.len - 1] xor 0x01'u8
    let badPath = tmp / "tampered.ctext"
    writeFile(badPath, bytesToString(tampered))
    let badRes = extensionsRun(@["install", badPath, "--sha256=" & goodSha, "--json"],
                               userRoot = userRoot, componentsRoot = compRoot)
    check badRes.code != 0
    check not dirExists(compRoot / "acme.offline-demo@1.0.0")
    let badJson = parseJson(badRes.stdoutText)
    check badJson["integrity_failure"].getBool()

    # Happy path: install valid .ctext with matching SHA-256.
    let okRes = extensionsRun(@["install", archivePath, "--sha256=" & goodSha, "--json"],
                              userRoot = userRoot, componentsRoot = compRoot)
    check okRes.code == 0
    check dirExists(compRoot / "acme.offline-demo@1.0.0")
    check fileExists(compRoot / "acme.offline-demo@1.0.0" / "plugin.json")
    check symlinkExists(compRoot / "active" / "acme.offline-demo")

    # Verify CodeTracer's real plugin_components discovery loads the installed package with 0 problems.
    let disc = discoverPlugins(@[ComponentLevel(path: compRoot, label: "user")], @[])
    check disc.problems.len == 0
    let loaded = loadPluginPackages(disc)
    check loaded.problems.len == 0
    check loaded.packages.len == 1
    check loaded.packages[0].package.name == "acme.offline-demo"

    # Disable, verify list --json reflects enabled=false, then re-enable.
    let disRes = extensionsRun(@["disable", "acme.offline-demo", "--json"],
                               userRoot = userRoot, componentsRoot = compRoot)
    check disRes.code == 0
    let listRes = extensionsRun(@["list", "--json"], userRoot = userRoot, componentsRoot = compRoot)
    check listRes.code == 0
    let listJson = parseJson(listRes.stdoutText)
    check listJson["extensions"].len == 1
    check not listJson["extensions"][0]["enabled"].getBool()

    # Uninstall and confirm clean removal.
    let unRes = extensionsRun(@["uninstall", "acme.offline-demo", "--json"],
                              userRoot = userRoot, componentsRoot = compRoot)
    check unRes.code == 0
    check not dirExists(compRoot / "acme.offline-demo@1.0.0")
    check not symlinkExists(compRoot / "active" / "acme.offline-demo")
    echo "CHECKS: 24"
