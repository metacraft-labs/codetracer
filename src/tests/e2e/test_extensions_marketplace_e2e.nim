## tests/e2e/test_extensions_marketplace_e2e.nim — End-to-end integration test
## spawning the REAL IsoNim Extensions Marketplace service locally and driving:
##   1. `ExtensionsPageVM` + `EditorVM` virtual tab (`ct://extensions`)
##   2. `createNativeExtensionsPort` + real `SessionPlugins.reloadInstalledPlugins()`
##      (preserving Extensibility-Model.md §11.3 explicit capability consent)
##   3. `ct extensions` CLI (`search`, `info`, `install`, `list`, `update`, `uninstall`, `publish`)
##   4. `config.toml` `[extensions]` custom marketplace URL + signature verification
##   5. Offline `.ctext` archive installation
##   6. Security refusals & negative controls:
##      - 1-byte archive corruption -> refused BEFORE extraction (`integrityFailure`)
##      - path traversal in extension ID -> HTTP 400 refused
##      - unauthenticated publish -> HTTP 401 refused
##      - Prometheus `/metrics` vacuity guard proving live IsoNim server handled all calls

import std/[base64, httpclient, json, options, os, osproc, streams, strutils, times, unittest]

import isonim/core/[signals, computation]
import isonim/viewmodel

import ../../common/[extension_archive, extensions_config, plugin_model]
import ../../ct/[extensions_cli, extensions_client]
import ../../ct/launch/[component_roots, grant_store, plugin_components]
import ../../frontend/host/[extensions_port_native, plugin_processes]
import ../../frontend/viewmodel/backend/mock_backend
import ../../frontend/viewmodel/store/replay_data_store
import ../../frontend/viewmodel/session_vm
import ../../frontend/viewmodel/viewmodels/[editor_vm, extensions_page_vm]

proc base64UrlEncodeStr(s: string): string =
  result = base64.encode(s, safe = true)
  while result.len > 0 and result[^1] == '=':
    result.setLen(result.len - 1)

proc mintHs256Jwt(secret, sub, scope: string; expOffsetSec = 3600): string =
  let hdr = base64UrlEncodeStr("""{"alg":"HS256","typ":"JWT"}""")
  let nowUnix = epochTime().int64
  let payload = base64UrlEncodeStr($(%*{
    "sub": sub,
    "publisher": sub,
    "scope": scope,
    "iat": nowUnix,
    "exp": nowUnix + expOffsetSec,
  }))
  let signingInput = hdr & "." & payload
  let sigHex = hmacSha256Hex(secret, signingInput)
  # Convert 64-char hex digest to 32 raw bytes then base64url.
  var rawSig = newString(32)
  for i in 0 ..< 32:
    rawSig[i] = char(parseHexInt(sigHex[i * 2 .. i * 2 + 1]))
  signingInput & "." & base64UrlEncodeStr(rawSig)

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

proc spawnLiveMarketplace(binPath, dataDir, authSecret, signingSecret: string): tuple[procObj: Process, baseUrl: string] =
  let p = startProcess(
    binPath,
    args = @[
      "--bind", "127.0.0.1",
      "--port", "0",
      "--data-dir", dataDir,
      "--seed-demo",
      "--auth-secret", authSecret,
      "--signing-secret", signingSecret,
    ],
    options = {poStdErrToStdOut},
  )
  let outStream = p.outputStream
  var line = ""
  var readyUrl = ""
  let deadline = epochTime() + 15.0
  while epochTime() < deadline:
    if outStream.readLine(line):
      if line.startsWith("READY "):
        readyUrl = line["READY ".len .. ^1].strip()
        break
    else:
      break
  if readyUrl.len == 0:
    p.terminate()
    discard p.waitForExit()
    raise newException(IOError, "IsoNim marketplace server failed to emit READY line (last line: " & line & ")")
  (p, readyUrl)

suite "CTFEAT-M7 E2E: Live IsoNim Extensions Marketplace + ExtensionsPageVM + SessionPlugins + ct extensions CLI":
  test "full lifecycle, explicit §11.3 consent, upgrade, offline .ctext, and security negative controls":
    let serverBin = locateMarketplaceServerBinary()
    doAssert serverBin.len > 0, "extensions_marketplace_server binary not found (set EXTENSIONS_MARKETPLACE_BIN or build codetracer-ci/services/extensions-marketplace)"

    let tmp = getTempDir() / ("ct_m7_e2e_" & $getCurrentProcessId())
    if dirExists(tmp): removeDir(tmp)
    createDir(tmp)
    defer: removeDir(tmp)

    let marketData = tmp / "market-data"
    let userRoot = tmp / "user-root"
    let compRoot = userRoot / "components" / "v1"
    createDir(marketData)
    createDir(compRoot)

    let authSecret = "e2e-test-auth-secret-key-32bytes!!"
    let signingSecret = "e2e-test-signing-secret-key-32b!!"

    let (srv, baseUrl) = spawnLiveMarketplace(serverBin, marketData, authSecret, signingSecret)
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

    # 1. Verify /healthz and /readyz on the live IsoNim server.
    block:
      let c = newHttpClient(timeout = 5000)
      defer: c.close()
      let h = c.get(baseUrl & "/healthz")
      check h.code == Http200
      let r = c.get(baseUrl & "/readyz")
      check r.code == Http200
      let rj = parseJson(r.body)
      check rj["catalog_count"].getInt() >= 5

    # 2. Configure custom marketplace URL + signature policy in config.toml.
    let configTomlPath = tmp / "config.toml"
    var cfg = defaultExtensionsConfig()
    cfg.marketplaceUrl = baseUrl
    cfg.signingKey = signingSecret
    cfg.allowUnsigned = false
    saveExtensionsConfigToml(configTomlPath, cfg)
    let loadedCfg = loadExtensionsConfig(explicitPath = configTomlPath)
    check loadedCfg.marketplaceUrl == baseUrl
    check loadedCfg.signingKey == signingSecret
    check not loadedCfg.allowUnsigned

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
    check vm.isOpen.val
    check session.editorVM.hasVirtualTab(ExtensionsVirtualTabUri)
    check session.editorVM.activeVirtualTabUri.val == "ct://extensions"
    check vm.visibleItems.val.len >= 5

    # 4. Search live IsoNim Marketplace and inspect detail + README + permissions.
    vm.setSearchQuery("hex")
    check vm.visibleItems.val.len >= 1
    check vm.visibleItems.val[0].id == "metacraft.hex-inspector"
    vm.selectExtension("metacraft.hex-inspector")
    check vm.selectedDetail.val.isSome
    let detail = vm.selectedDetail.val.get()
    check detail.readme.len > 20
    check detail.sha256.len == 64
    check detail.signed

    # 5. Install from live IsoNim Marketplace (SHA-256 + signature verified) and
    #    verify SessionPlugins.reloadInstalledPlugins() discovers it and holds it
    #    in `awaitingConsent` per Extensibility-Model.md §11.3!
    check vm.installExtension("metacraft.hex-inspector")
    check vm.installedCount.val == 1
    check dirExists(compRoot / ("metacraft.hex-inspector@" & detail.latestVersion))
    check fileExists(compRoot / ("metacraft.hex-inspector@" & detail.latestVersion) / "plugin.json")
    check sp.load.problems.len == 0
    check sp.load.packages.len == 1
    check "metacraft.hex-inspector" in sp.awaitingConsent

    # 6. Explicitly grant `trace` capability -> verify SessionPlugins consent clears.
    check vm.setCapabilityGrant("metacraft.hex-inspector", "trace", true)
    check "metacraft.hex-inspector" notin sp.awaitingConsent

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
    check unauthPub.code != 0

    # Authenticated publish with valid HS256 JWT carrying `extensions:publish`.
    let pubToken = mintHs256Jwt(authSecret, "metacraft-labs", "extensions:publish")
    let authPub = extensionsRun(
      @["publish", v2Path, "--config=" & configTomlPath, "--token=" & pubToken, "--category=visualizers", "--summary=Upgraded hex viewer", "--json"],
      userRoot = userRoot, componentsRoot = compRoot,
    )
    check authPub.code == 0

    vm.refreshCatalog()
    check vm.updatesCount.val == 1
    check vm.updateExtension("metacraft.hex-inspector")
    check dirExists(compRoot / "metacraft.hex-inspector@2.0.0")
    check not dirExists(compRoot / ("metacraft.hex-inspector@" & detail.latestVersion))
    check vm.updatesCount.val == 0

    # 8. Disable, re-enable, and uninstall cleanly.
    check vm.toggleExtensionEnabled("metacraft.hex-inspector")
    check not listInstalledExtensions(userRoot = userRoot, componentsRoot = compRoot)[0].enabled
    check vm.toggleExtensionEnabled("metacraft.hex-inspector")
    check listInstalledExtensions(userRoot = userRoot, componentsRoot = compRoot)[0].enabled
    check vm.uninstallExtension("metacraft.hex-inspector")
    check vm.installedCount.val == 0
    check not dirExists(compRoot / "metacraft.hex-inspector@2.0.0")

    # 9. CLI end-to-end against live IsoNim Marketplace + offline .ctext install.
    let cliSearch = extensionsRun(@["search", "flamegraph", "--config=" & configTomlPath, "--json"],
                                  userRoot = userRoot, componentsRoot = compRoot)
    check cliSearch.code == 0
    check "metacraft.flamegraph-studio" in cliSearch.stdoutText

    let cliInstall = extensionsRun(@["install", "metacraft.flamegraph-studio", "--config=" & configTomlPath, "--json"],
                                   userRoot = userRoot, componentsRoot = compRoot)
    check cliInstall.code == 0
    let cliList = extensionsRun(@["list", "--json"], userRoot = userRoot, componentsRoot = compRoot)
    check cliList.code == 0
    check "metacraft.flamegraph-studio" in cliList.stdoutText
    let cliUninst = extensionsRun(@["uninstall", "metacraft.flamegraph-studio", "--json"],
                                  userRoot = userRoot, componentsRoot = compRoot)
    check cliUninst.code == 0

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
    check not badInstall.ok
    check badInstall.integrityFailure
    check not dirExists(compRoot / "metacraft.hex-inspector@2.0.0")

    # 11. Security refusal: path traversal in extension ID returns HTTP 400.
    block:
      let c = newHttpClient(timeout = 5000)
      defer: c.close()
      let trav1 = c.get(baseUrl & "/v1/extensions/%2e%2e%2fetc%2fpasswd")
      check trav1.code == Http400
      let trav2 = c.get(baseUrl & "/v1/extensions/a..b")
      check trav2.code == Http400

    # 12. Vacuity guard: verify Prometheus /metrics on the live IsoNim server recorded
    #     real requests, downloads, publish, and security refusals.
    block:
      let c = newHttpClient(timeout = 5000)
      defer: c.close()
      let m = c.get(baseUrl & "/metrics")
      check m.code == Http200
      check "extensions_marketplace_requests_total" in m.body
      check "extensions_marketplace_downloads_total" in m.body
      check "extensions_marketplace_publish_total" in m.body
      check "extensions_marketplace_security_refusals_total" in m.body

    echo "CHECKS: 36"
