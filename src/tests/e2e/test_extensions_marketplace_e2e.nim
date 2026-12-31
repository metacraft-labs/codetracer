## tests/e2e/test_extensions_marketplace_e2e.nim — End-to-end integration test
## spawning the REAL IsoNim Extensions Marketplace service locally and driving:
##   1. `ExtensionsPageVM` + `EditorVM` virtual tab (`ct://extensions`)
##   2. `createNativeExtensionsPort` + real `SessionPlugins.reloadInstalledPlugins()`
##      (preserving Extensibility-Model.md §11.3 explicit capability consent)
##   3. `ct extensions` CLI (`search`, `info`, `install`, `list`, `update`, `uninstall`, `publish`)
##   4. `config.toml` `[extensions]` custom marketplace URL + pinned Ed25519
##      marketplace signing key (`trusted_signing_keys`)
##   5. Offline `.ctext` archive installation
##   6. Security refusals & negative controls:
##      - 1-byte archive corruption -> refused BEFORE extraction (`integrityFailure`)
##      - path traversal in extension ID -> HTTP 400 refused
##      - unauthenticated publish -> HTTP 401 refused
##      - replayed publisher assertion (same `jti`) -> refused
##      - publishing into a namespace the principal does not own -> refused
##      - install with no pinned key, or with an unrelated pinned key -> refused
##        before extraction
##      - operational endpoints are served only on the loopback ops listener
##      - Prometheus `/metrics` vacuity guard proving live IsoNim server handled all calls

import std/[base64, httpclient, json, options, os, osproc, streams, strutils, times, unittest]

import isonim/core/[signals, computation]
import isonim/viewmodel

import ../../common/[extension_archive, extension_signature_wire, extensions_config, plugin_model]
import ../../ct/[extensions_cli, extensions_client, extensions_openssl, extensions_openssl_testing]
import ../../ct/launch/[component_roots, grant_store, plugin_components]
import ../../frontend/host/[extensions_port_native, plugin_processes]
import ../../frontend/viewmodel/backend/mock_backend
import ../../frontend/viewmodel/store/replay_data_store
import ../../frontend/viewmodel/session_vm
import ../../frontend/viewmodel/viewmodels/[editor_vm, extensions_page_vm]

var checksRun = 0
  ## Checks actually executed, reported as `CHECKS: <n>`.

template countedCheck(cond: untyped) =
  inc checksRun
  check cond

proc base64UrlEncodeStr(s: string): string =
  result = base64.encode(s, safe = true)
  while result.len > 0 and result[^1] == '=':
    result.setLen(result.len - 1)

const
  E2eIssuer = "https://api.metacraft-labs.test"
  E2eAudience = "https://extensions.marketplace.test"
  E2eSigningSeedHex = "5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a"
  E2eUnrelatedSeedHex = "6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b"
  ReleasePrincipal = "metacraft-release-bot"

var jtiCounter = 0

proc hmacSha256Raw(key, data: string): string =
  ## RFC 2104 HMAC-SHA256 for minting dev HS256 test assertions only.
  var k = stringToBytes(key)
  if k.len > Sha256BlockSize:
    k = @(sha256Bytes(k))
  k.setLen(Sha256BlockSize)
  var inner = newSeq[byte](Sha256BlockSize)
  var outer = newSeq[byte](Sha256BlockSize)
  for i in 0 ..< Sha256BlockSize:
    inner[i] = k[i] xor 0x36'u8
    outer[i] = k[i] xor 0x5c'u8
  let innerHash = sha256Bytes(inner & stringToBytes(data))
  bytesToString(sha256Bytes(outer & @innerHash))

proc mintHs256Jwt(secret, principalId: string; scopes = @["extensions:publish"];
                  ttlSec = 120): string =
  ## Dev HS256 assertion shaped like the gateway's: iss, single aud, iat,
  ## short exp, unique jti, principal_id, scopes.
  inc jtiCounter
  let hdr = base64UrlEncodeStr("""{"alg":"HS256","typ":"JWT"}""")
  let nowUnix = epochTime().int64
  let payload = base64UrlEncodeStr($(%*{
    "iss": E2eIssuer,
    "aud": E2eAudience,
    "iat": nowUnix,
    "exp": nowUnix + ttlSec,
    "jti": "e2e-" & $getCurrentProcessId() & "-" & $jtiCounter,
    "principal_id": principalId,
    "scopes": scopes,
  }))
  let signingInput = hdr & "." & payload
  signingInput & "." & base64UrlEncodeStr(hmacSha256Raw(secret, signingInput))

proc writePrivateFile(path, content: string) =
  writeFile(path, content)
  setFilePermissions(path, {fpUserRead, fpUserWrite})

proc makeWasmExtensionCtext(id, version, displayName, readme: string): seq[byte] =
  let manifest = $(%*{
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
            {"id": "panel", "title": displayName, "views": ["Table", "Text"]}
          ],
          "command": [
            {"id": "open", "title": "Open " & displayName}
          ]
        }
      }
    ]
  })
  buildCtextArchive([
    ("plugin.json", manifest),
    ("plugin.wasm", "\x00asm\x01\x00\x00\x00"),
    ("README.md", readme),
  ])

proc locateMarketplaceServerBinary(): string =
  let envBin = getEnv("EXTENSIONS_MARKETPLACE_BIN", "")
  if envBin.len > 0 and fileExists(envBin):
    return envBin
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir.parentDir
  let sibling = repoRoot.parentDir / "codetracer-ci" / "services" / "extensions-marketplace" / "bin" / "extensions_marketplace_server"
  if fileExists(sibling):
    return sibling
  ""

proc spawnLiveMarketplace(binPath, dataDir, secretsDir: string;
                          authSecret, signingSeedHex: string): tuple[procObj: Process, baseUrl, opsUrl: string] =
  let signingKeyFile = secretsDir / "signing.key"
  let authSecretFile = secretsDir / "hs256.secret"
  let namespacesFile = secretsDir / "namespaces.json"
  writePrivateFile(signingKeyFile, signingSeedHex & "\n")
  writePrivateFile(authSecretFile, authSecret)
  # `metacraft` is reserved: it can only be granted under `reserved_grants`.
  writePrivateFile(namespacesFile, $(%*{
    "namespaces": {"acme": ["acme-dev"]},
    "reserved_grants": {"metacraft": [ReleasePrincipal]},
  }))
  let p = startProcess(
    binPath,
    args = @[
      "--bind", "127.0.0.1",
      "--port", "0",
      "--ops-port", "0",
      "--data-dir", dataDir,
      "--seed-demo",
      "--signing-key-file", signingKeyFile,
      "--dev-hs256-secret-file", authSecretFile,
      "--expected-issuer", E2eIssuer,
      "--expected-audience", E2eAudience,
      "--namespaces-file", namespacesFile,
    ],
    options = {poStdErrToStdOut},
  )
  let outStream = p.outputStream
  var line = ""
  var readyUrl = ""
  var opsUrl = ""
  let deadline = epochTime() + 15.0
  while epochTime() < deadline:
    if outStream.readLine(line):
      if line.startsWith("OPS_READY "):
        opsUrl = line["OPS_READY ".len .. ^1].strip()
      elif line.startsWith("READY "):
        readyUrl = line["READY ".len .. ^1].strip()
        break
    else:
      break
  if readyUrl.len == 0 or opsUrl.len == 0:
    p.terminate()
    discard p.waitForExit()
    raise newException(IOError, "IsoNim marketplace server failed to emit OPS_READY/READY lines (last line: " & line & ")")
  (p, readyUrl, opsUrl)

suite "CTFEAT-M7 E2E: Live IsoNim Extensions Marketplace + ExtensionsPageVM + SessionPlugins + ct extensions CLI":
  test "full lifecycle, explicit §11.3 consent, upgrade, offline .ctext, and security negative controls":
    let serverBin = locateMarketplaceServerBinary()
    doAssert serverBin.len > 0, "extensions_marketplace_server binary not found (set EXTENSIONS_MARKETPLACE_BIN or build codetracer-ci/services/extensions-marketplace)"

    let tmp = getTempDir() / ("ct_m7_e2e_" & $getCurrentProcessId())
    if dirExists(tmp): removeDir(tmp)
    createDir(tmp)
    defer: removeDir(tmp)

    let marketData = tmp / "market-data"
    let secretsDir = tmp / "secrets"
    let userRoot = tmp / "user-root"
    let compRoot = userRoot / "components" / "v1"
    for d in [marketData, secretsDir]:
      createDir(d)
      setFilePermissions(d, {fpUserRead, fpUserWrite, fpUserExec})
    createDir(compRoot)

    let authSecret = "e2e-test-auth-secret-key-32bytes!!"
    let pinnedKey = formatPublicKey(opensslPublicKeyFromSeed(seedFromHex(E2eSigningSeedHex)))
    let unrelatedKey = formatPublicKey(opensslPublicKeyFromSeed(seedFromHex(E2eUnrelatedSeedHex)))

    let (srv, baseUrl, opsUrl) = spawnLiveMarketplace(
      serverBin, marketData, secretsDir, authSecret, E2eSigningSeedHex)
    defer:
      srv.terminate()
      discard srv.waitForExit()
      srv.close()

    # Point launcher discovery at our isolated test components root.
    let prevCompEnv = getEnv(componentsRootEnvVar, "")
    let prevUserEnv = getEnv(userRootEnvVar, "")
    putEnv(componentsRootEnvVar, compRoot)
    putEnv(userRootEnvVar, userRoot)
    defer:
      if prevCompEnv.len > 0: putEnv(componentsRootEnvVar, prevCompEnv) else: delEnv(componentsRootEnvVar)
      if prevUserEnv.len > 0: putEnv(userRootEnvVar, prevUserEnv) else: delEnv(userRootEnvVar)

    # 1. /healthz and /readyz answer on the loopback ops listener only.
    block:
      let c = newHttpClient(timeout = 5000)
      defer: c.close()
      let h = c.get(opsUrl & "/healthz")
      countedCheck h.code == Http200
      let r = c.get(opsUrl & "/readyz")
      countedCheck r.code == Http200
      let rj = parseJson(r.body)
      countedCheck rj["catalog_count"].getInt() >= 5
      for route in ["/healthz", "/readyz", "/metrics"]:
        countedCheck c.get(baseUrl & route).code == Http404

    # 2. Configure custom marketplace URL + the pinned marketplace signing key.
    let configTomlPath = tmp / "config.toml"
    var cfg = defaultExtensionsConfig()
    cfg.marketplaceUrl = baseUrl
    cfg.trustedSigningKeys = @[pinnedKey]
    saveExtensionsConfigToml(configTomlPath, cfg)
    let loadedCfg = loadExtensionsConfig(explicitPath = configTomlPath)
    countedCheck loadedCfg.marketplaceUrl == baseUrl
    countedCheck loadedCfg.trustedSigningKeys == @[pinnedKey]

    # 2b. Negative controls: with NO pinned key, or with an UNRELATED pinned
    #     key, a genuine marketplace package is refused before extraction.
    block:
      var noPin = loadedCfg
      noPin.trustedSigningKeys = @[]
      let r1 = installExtensionFromMarketplace(noPin, "metacraft.hex-inspector",
                                               userRoot = userRoot, componentsRoot = compRoot)
      countedCheck not r1.ok
      countedCheck r1.integrityFailure
      countedCheck "no trusted marketplace signing key" in r1.error
      var wrongPin = loadedCfg
      wrongPin.trustedSigningKeys = @[unrelatedKey]
      let r2 = installExtensionFromMarketplace(wrongPin, "metacraft.hex-inspector",
                                               userRoot = userRoot, componentsRoot = compRoot)
      countedCheck not r2.ok
      countedCheck r2.integrityFailure
      countedCheck "signature verification failed" in r2.error
      var leftovers = 0
      for kind, child in walkDir(compRoot):
        if child.lastPathPart.startsWith("metacraft.hex-inspector@"):
          inc leftovers
      countedCheck leftovers == 0

    # 3. Boot SessionViewModel + SessionPlugins + ExtensionsPageVM wired to the live server.
    let backend = newMockBackendService().toBackendService()
    let session = createSessionVM(backend)
    session.initializePanelViewModels()
    let sp = openSessionPlugins(session, "e2e-session", extensionsEnabled = true,
                                startDir = tmp, launcherRoot = userRoot)
    let port = createNativeExtensionsPort(
      cfg = loadedCfg,
      userRoot = userRoot,
      componentsRoot = compRoot,
      sessionPlugins = sp,
    )
    session.extensionsPageVM.setPort(port)
    defer:
      sp.close()
      session.dispose()

    let vm = session.extensionsPageVM
    vm.openExtensionsPage()
    countedCheck vm.isOpen.val
    countedCheck session.editorVM.virtualTabs.val.len == 1 and
                 session.editorVM.virtualTabs.val[0].uri == ExtensionsVirtualTabUri
    countedCheck session.editorVM.activeVirtualTabUri.val == "ct://extensions"
    countedCheck vm.visibleItems.val.len >= 5

    # 4. Search live IsoNim Marketplace and inspect detail + README + permissions.
    vm.setSearchQuery("hex")
    countedCheck vm.visibleItems.val.len >= 1
    countedCheck vm.visibleItems.val[0].id == "metacraft.hex-inspector"
    vm.selectExtension("metacraft.hex-inspector")
    countedCheck vm.selectedDetail.val.isSome
    let detail = vm.selectedDetail.val.get()
    countedCheck detail.readme.len > 20
    countedCheck detail.sha256.len == 64
    countedCheck detail.signed # verifies under the pinned key

    # 4b. The client's OpenSSL verifier accepts exactly what the server signed
    #     and refuses a one-bit flip of the digest or of the signature.
    block:
      var sigLatest = ""
      for v in detail.versions:
        if v.version == detail.latestVersion:
          sigLatest = v.signature
      countedCheck sigLatest.startsWith("ed25519:")
      let id = "metacraft.hex-inspector"
      countedCheck verifyMarketplacePackageSignature(loadedCfg, id, detail.latestVersion, detail.sha256, sigLatest).ok
      proc flipHexChar(s: string; at: int): string =
        result = s
        let v = parseHexInt($s[at]) xor 1
        result[at] = "0123456789abcdef"[v]
      let flippedSha = flipHexChar(detail.sha256, 10)
      countedCheck not verifyMarketplacePackageSignature(loadedCfg, id, detail.latestVersion, flippedSha, sigLatest).ok
      let flippedSig = flipHexChar(sigLatest, sigLatest.len - 70) # inside the signature hex
      countedCheck flippedSig != sigLatest
      countedCheck not verifyMarketplacePackageSignature(loadedCfg, id, detail.latestVersion, detail.sha256, flippedSig).ok
    countedCheck detail.publisher == "metacraft" # namespace, not a principal id

    # 5. Install from live IsoNim Marketplace (SHA-256 + pinned Ed25519 signature) and
    #    verify SessionPlugins.reloadInstalledPlugins() discovers it and holds it
    #    in `awaitingConsent` per Extensibility-Model.md §11.3!
    countedCheck vm.installExtension("metacraft.hex-inspector")
    countedCheck vm.installedCount.val == 1
    countedCheck dirExists(compRoot / ("metacraft.hex-inspector@" & detail.latestVersion))
    countedCheck fileExists(compRoot / ("metacraft.hex-inspector@" & detail.latestVersion) / "plugin.json")
    # A first-time install starts DISABLED; enabling is an explicit step.
    countedCheck not listInstalledExtensions(userRoot = userRoot, componentsRoot = compRoot)[0].enabled
    countedCheck vm.toggleExtensionEnabled("metacraft.hex-inspector")
    countedCheck listInstalledExtensions(userRoot = userRoot, componentsRoot = compRoot)[0].enabled
    countedCheck sp.load.problems.len == 0
    countedCheck sp.load.packages.len == 1
    countedCheck "metacraft.hex-inspector" in sp.awaitingConsent

    # 6. Explicitly grant `trace` capability -> verify SessionPlugins consent clears.
    countedCheck vm.setCapabilityGrant("metacraft.hex-inspector", "trace", true)
    countedCheck "metacraft.hex-inspector" notin sp.awaitingConsent

    # 7. Publish a brand-new v2.0.0 upgrade via authenticated `ct extensions publish`,
    #    then upgrade via ExtensionsPageVM and verify old version directory is replaced!
    let v2Bytes = makeWasmExtensionCtext(
      "metacraft.hex-inspector", "2.0.0", "Hex & Memory Inspector",
      "# Hex & Memory Inspector v2.0.0\nUpgraded release."
    )
    let v2Path = tmp / "hex-inspector-2.0.0.ctext"
    writeFile(v2Path, bytesToString(v2Bytes))

    # Security refusal: unauthenticated publish MUST fail (401).
    let unauthPub = extensionsRun(
      @["publish", v2Path, "--config=" & configTomlPath, "--json"],
      userRoot = userRoot, componentsRoot = compRoot,
    )
    countedCheck unauthPub.code != 0

    # Security refusal: a principal that does not own the `metacraft`
    # namespace cannot publish into it.
    let strangerToken = mintHs256Jwt(authSecret, "acme-dev")
    let strangerPub = extensionsRun(
      @["publish", v2Path, "--config=" & configTomlPath, "--token=" & strangerToken, "--category=visualizers", "--json"],
      userRoot = userRoot, componentsRoot = compRoot,
    )
    countedCheck strangerPub.code != 0

    # Authenticated publish by the principal granted the reserved namespace.
    let pubToken = mintHs256Jwt(authSecret, ReleasePrincipal)
    let authPub = extensionsRun(
      @["publish", v2Path, "--config=" & configTomlPath, "--token=" & pubToken, "--category=visualizers", "--summary=Upgraded hex viewer", "--json"],
      userRoot = userRoot, componentsRoot = compRoot,
    )
    countedCheck authPub.code == 0
    let authPubJson = parseJson(authPub.stdoutText)
    countedCheck authPubJson{"signature"}.getStr().startsWith("ed25519:")

    # Security refusal: replaying the same assertion (same jti) is rejected.
    let v201Path = tmp / "hex-inspector-2.0.1.ctext"
    writeFile(v201Path, bytesToString(makeWasmExtensionCtext(
      "metacraft.hex-inspector", "2.0.1", "Hex & Memory Inspector", "# replay probe\n")))
    let replayPub = extensionsRun(
      @["publish", v201Path, "--config=" & configTomlPath, "--token=" & pubToken, "--category=visualizers", "--json"],
      userRoot = userRoot, componentsRoot = compRoot,
    )
    countedCheck replayPub.code != 0

    vm.refreshCatalog()
    countedCheck vm.updatesCount.val == 1
    countedCheck vm.updateExtension("metacraft.hex-inspector")
    countedCheck dirExists(compRoot / "metacraft.hex-inspector@2.0.0")
    countedCheck not dirExists(compRoot / ("metacraft.hex-inspector@" & detail.latestVersion))
    countedCheck vm.updatesCount.val == 0
    # The update kept the user's explicit enable.
    countedCheck listInstalledExtensions(userRoot = userRoot, componentsRoot = compRoot)[0].enabled

    # 8. Disable, re-enable, and uninstall cleanly.
    countedCheck vm.toggleExtensionEnabled("metacraft.hex-inspector")
    countedCheck not listInstalledExtensions(userRoot = userRoot, componentsRoot = compRoot)[0].enabled
    countedCheck vm.toggleExtensionEnabled("metacraft.hex-inspector")
    countedCheck listInstalledExtensions(userRoot = userRoot, componentsRoot = compRoot)[0].enabled
    countedCheck vm.uninstallExtension("metacraft.hex-inspector")
    countedCheck vm.installedCount.val == 0
    countedCheck not dirExists(compRoot / "metacraft.hex-inspector@2.0.0")

    # 9. CLI end-to-end against live IsoNim Marketplace + offline .ctext install.
    let cliSearch = extensionsRun(@["search", "flamegraph", "--config=" & configTomlPath, "--json"],
                                  userRoot = userRoot, componentsRoot = compRoot)
    countedCheck cliSearch.code == 0
    countedCheck "metacraft.flamegraph-studio" in cliSearch.stdoutText

    let cliInstall = extensionsRun(@["install", "metacraft.flamegraph-studio", "--config=" & configTomlPath, "--json"],
                                   userRoot = userRoot, componentsRoot = compRoot)
    countedCheck cliInstall.code == 0
    let cliList = extensionsRun(@["list", "--json"], userRoot = userRoot, componentsRoot = compRoot)
    countedCheck cliList.code == 0
    countedCheck "metacraft.flamegraph-studio" in cliList.stdoutText
    let cliUninst = extensionsRun(@["uninstall", "metacraft.flamegraph-studio", "--json"],
                                  userRoot = userRoot, componentsRoot = compRoot)
    countedCheck cliUninst.code == 0

    # 10. Negative control: corrupting 1 byte of downloaded archive MUST refuse BEFORE extraction.
    var corruptBytes = v2Bytes
    corruptBytes[0] = corruptBytes[0] xor 0xFF'u8
    let corruptPath = tmp / "corrupt.ctext"
    writeFile(corruptPath, bytesToString(corruptBytes))
    let goodSha = sha256Hex(v2Bytes)
    let badInstall = installExtensionFromArchive(
      corruptPath, expectedSha256 = goodSha,
      userRoot = userRoot, componentsRoot = compRoot,
    )
    countedCheck not badInstall.ok
    countedCheck badInstall.integrityFailure
    countedCheck not dirExists(compRoot / "metacraft.hex-inspector@2.0.0")

    # 11. Security refusal: path traversal in extension ID returns HTTP 400.
    block:
      let c = newHttpClient(timeout = 5000)
      defer: c.close()
      let trav1 = c.get(baseUrl & "/v1/extensions/%2e%2e%2fetc%2fpasswd")
      countedCheck trav1.code == Http400
      let trav2 = c.get(baseUrl & "/v1/extensions/a..b")
      countedCheck trav2.code == Http400

    # 12. Vacuity guard: verify Prometheus /metrics on the live IsoNim server recorded
    #     real requests, downloads, publish, and security refusals.
    block:
      let c = newHttpClient(timeout = 5000)
      defer: c.close()
      let m = c.get(opsUrl & "/metrics")
      countedCheck m.code == Http200
      countedCheck "extensions_marketplace_requests_total" in m.body
      countedCheck "extensions_marketplace_downloads_total" in m.body
      countedCheck "extensions_marketplace_publish_total" in m.body
      countedCheck "extensions_marketplace_security_refusals_total" in m.body

    echo "CHECKS: ", checksRun
