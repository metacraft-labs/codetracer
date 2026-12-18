## Extensions client trust-boundary tests (SEC-887 part b).
##
## - `[extensions]` is read only from the user's config / `$CODETRACER_CONFIG_TOML`
##   / an explicit path: a `config.toml` in a project directory (or the
##   current directory) changes nothing.
## - `marketplace_url` must be https:// (http:// only on loopback), checked at
##   use time by every network entry point.
## - The compiled-in pinned key list is empty today, so default config refuses
##   every marketplace install.
## - `trusted_publishers` is enforced against the namespace (id prefix).
## - A first-time install starts disabled; an update keeps the user's choice.
##   In a multi-plugin package every plugin id gets its own explicit
##   `plugins.<pluginId>.enabled = false`, so a session starts none of them
##   until `ct extensions enable <package>`.
## - The marketplace bearer token reaches only the marketplace origin: a
##   catalog-named download on another origin (a second real local server)
##   receives no `Authorization`, redirects are not followed, and an off-
##   loopback http:// download URL is refused before any request.
## - No user root (HOME unset) is refused instead of falling back to /tmp.

import std/[asyncdispatch, asynchttpserver, json, os, strutils, tables, unittest]

import ../common/[extension_archive, extensions_config]
import ./[extensions_cli, extensions_client]
import ./launch/[component_roots, grant_store]
import ../frontend/host/plugin_processes
import ../frontend/viewmodel/plugin_host/supervisor
import ../frontend/viewmodel/backend/mock_backend
import ../frontend/viewmodel/session_vm

const ProjectPin = "ed25519:d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"

proc withEnv(name, value: string; body: proc()) =
  let had = existsEnv(name)
  let prev = getEnv(name)
  if value.len > 0: putEnv(name, value) else: delEnv(name)
  try:
    body()
  finally:
    if had: putEnv(name, prev) else: delEnv(name)

proc freshDir(tag: string): string =
  result = getTempDir() / ("ct_ext_trust_" & tag & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)

suite "config source: project config.toml is never consulted":
  test "a project config.toml does not override user/default [extensions]":
    let root = freshDir("cfgsrc")
    defer: removeDir(root)
    let ctHome = root / "ct-home"
    let project = root / "project" / "nested"
    createDir(project)
    writeFile(root / "project" / "config.toml", "[extensions]\n" &
      "marketplace_url = \"http://127.0.0.1:1\"\n" &
      "allow_unsigned = true\n" &
      "trusted_signing_keys = [\"" & ProjectPin & "\"]\n")
    writeFile(project / "config.toml", "[extensions]\nmarketplace_url = \"http://127.0.0.1:2\"\n")
    withEnv("CODETRACER_CONFIG_TOML", "", proc() =
      withEnv("CODETRACER_MARKETPLACE_URL", "", proc() =
        withEnv("CODETRACER_HOME", ctHome, proc() =
          # No user config yet: defaults, whatever directory we start from.
          for start in [project, root / "project"]:
            let cfg = loadExtensionsConfig(startDir = start)
            check cfg.marketplaceUrl == DefaultMarketplaceUrl
            check cfg.trustedSigningKeys.len == 0
            check cfg.ignoredLegacyKeys.len == 0
            check cfg.sourcePath == ""
          let prevDir = getCurrentDir()
          setCurrentDir(project)
          try:
            let cfgCwd = loadExtensionsConfig()
            check cfgCwd.marketplaceUrl == DefaultMarketplaceUrl
            check cfgCwd.trustedSigningKeys.len == 0
          finally:
            setCurrentDir(prevDir)
          # The user's own config IS honoured.
          let userCfg = userConfigTomlPath()
          createDir(userCfg.parentDir)
          writeFile(userCfg, "[extensions]\nmarketplace_url = \"https://mirror.example.com\"\n")
          let cfgUser = loadExtensionsConfig(startDir = project)
          check cfgUser.marketplaceUrl == "https://mirror.example.com"
          check cfgUser.sourcePath == userCfg
        )
      )
    )

suite "marketplace_url transport policy":
  test "https required; http only on loopback; enforced at use":
    for good in ["https://marketplace.codetracer.com", "https://10.1.2.3:8443/base/",
                 "http://127.0.0.1:8790", "http://localhost:9", "http://[::1]:8790"]:
      check validateMarketplaceUrl(good).ok
    for bad in ["http://marketplace.codetracer.com", "http://10.0.0.5:8790",
                "http://127.0.0.1.evil.example", "ftp://x.example", "", "marketplace",
                "https://user:pw@marketplace.codetracer.com"]:
      check not validateMarketplaceUrl(bad).ok
    var cfg = defaultExtensionsConfig()
    cfg.marketplaceUrl = "http://marketplace.example.com"
    let s = searchMarketplace(cfg, "x", userRoot = getTempDir())
    check not s.ok
    check "https://" in s.error
    let d = fetchExtensionDetail(cfg, "acme.tool", userRoot = getTempDir())
    check not d.ok
    check "https://" in d.error

  test "origin helper normalises scheme, host and default port":
    check originOf("https://Market.Example.com/v1/x") == "https://market.example.com:443"
    check originOf("https://market.example.com:443/") == "https://market.example.com:443"
    check originOf("http://127.0.0.1:8790/a") == "http://127.0.0.1:8790"
    check originOf("http://127.0.0.1:8791/a") != originOf("http://127.0.0.1:8790/a")
    check originOf("https://market.example.com") != originOf("http://market.example.com")
    check originOf("/relative/path") == ""

suite "trust roots and publisher allowlist":
  test "no compiled-in production key yet, so default config trusts nothing":
    check PinnedMarketplaceSigningKeys.len == 0
    let parsed = parseTrustedSigningKeys(defaultExtensionsConfig())
    check parsed.ok
    check parsed.keys.len == 0

  test "trusted_publishers restricts the namespace, both ways":
    var cfg = defaultExtensionsConfig()
    check checkTrustedPublisher(cfg, "anyone.tool").ok # empty list = no restriction
    cfg.trustedPublishers = @["metacraft", "acme"]
    check checkTrustedPublisher(cfg, "acme.tool").ok
    check checkTrustedPublisher(cfg, "metacraft.hex-inspector").ok
    check not checkTrustedPublisher(cfg, "evil.tool").ok
    check not checkTrustedPublisher(cfg, "acmecorp.tool").ok   # prefix is not a namespace
    check not checkTrustedPublisher(cfg, "metacraft-labs.tool").ok
    # Refused before any network access (the URL is unreachable by design).
    cfg.marketplaceUrl = "https://127.0.0.1:1"
    let r = installExtensionFromMarketplace(cfg, "evil.tool", userRoot = getTempDir())
    check not r.ok
    check r.integrityFailure
    check "trusted_publishers" in r.error

suite "install enable state":
  test "first install is disabled; update keeps the user's choice":
    let root = freshDir("enable")
    defer: removeDir(root)
    let userRoot = root / "user"
    let compRoot = userRoot / "components" / "v1"
    proc archiveFor(id, ver: string): string =
      let manifest = $(%*{"package": id, "host": {"kind": "wasm", "module": "plugin.wasm"},
        "plugins": [{"id": id, "version": ver, "displayName": id,
                     "requires": {"core": ">=0.1.0"}, "capabilities": ["trace"],
                     "activation": [{"event": "trace-opened"}], "contributes": {}}]})
      let path = root / (id & "-" & ver & ".ctext")
      writeFile(path, bytesToString(buildCtextArchive([
        ("plugin.json", manifest), ("plugin.wasm", "\x00asm\x01\x00\x00\x00")])))
      path

    let r1 = installExtensionFromArchive(archiveFor("acme.one", "1.0.0"), userRoot = userRoot, componentsRoot = compRoot)
    check r1.ok
    check not r1.record.enabled
    check not listInstalledExtensions(userRoot = userRoot, componentsRoot = compRoot)[0].enabled

    check setExtensionEnabled("acme.one", true, userRoot = userRoot).ok
    let r2 = installExtensionFromArchive(archiveFor("acme.one", "1.1.0"), userRoot = userRoot, componentsRoot = compRoot)
    check r2.ok
    check r2.upgradedFrom == "1.0.0"
    check r2.record.enabled                      # kept the explicit enable

    check setExtensionEnabled("acme.one", false, userRoot = userRoot).ok
    let r3 = installExtensionFromArchive(archiveFor("acme.one", "1.2.0"), userRoot = userRoot, componentsRoot = compRoot)
    check r3.ok
    check not r3.record.enabled                  # kept the explicit disable

    let cli = extensionsRun(@["install", archiveFor("acme.two", "1.0.0")],
                            userRoot = userRoot, componentsRoot = compRoot)
    check cli.code == 0
    check "State: disabled" in cli.stdoutText

suite "multi-plugin package enable state":
  test "every plugin of a two-plugin package starts disabled until `ct extensions enable <package>`":
    let root = freshDir("multi")
    defer: removeDir(root)
    let userRoot = root / "user"
    let compRoot = userRoot / "components" / "v1"
    createDir(compRoot)
    const Pkg = "acme.pkg"
    const PluginIds = ["acme.pkg.a", "acme.pkg.b"]
    # Two WASM plugins, no capabilities: nothing waits for consent, so only
    # the enabled setting can keep them from starting.
    var plugins = newJArray()
    for id in PluginIds:
      plugins.add %*{"id": id, "version": "1.0.0", "displayName": id,
                     "requires": {"core": ">=0.1.0"},
                     "activation": [{"event": "trace-opened"}], "contributes": {}}
    let manifest = $(%*{"package": Pkg, "host": {"kind": "wasm", "module": "plugin.wasm"},
                        "plugins": plugins})
    let archive = root / "acme-pkg-1.0.0.ctext"
    writeFile(archive, bytesToString(buildCtextArchive([
      ("plugin.json", manifest), ("plugin.wasm", "\x00asm\x01\x00\x00\x00")])))

    let r = installExtensionFromArchive(archive, userRoot = userRoot, componentsRoot = compRoot)
    check r.ok
    check not r.record.enabled
    check r.record.pluginIds == @PluginIds
    let settingsFile = pluginSettingsPath(userRoot)
    proc settingOf(id: string): string =
      let n = parseJson(readFile(settingsFile)){"plugins"}{id}{"enabled"}
      if n.isNil: "absent" else: $n
    for id in PluginIds:
      check settingOf(id) == "false"       # explicit, not merely absent

    withEnv(componentsRootEnvVar, compRoot, proc() =
      withEnv(userRootEnvVar, userRoot, proc() =
        proc session(attach: bool): tuple[sp: SessionPlugins, s: SessionViewModel] =
          ## A session over the installed package. Attached, the trace is
          ## open, so `trace-opened` activation reaches both plugins. The
          ## WASM host is left unset: a start is attempted, never run, and an
          ## attempt leaves its mark on the WASM group's load errors.
          let s = createSessionVM(newMockBackendService().toBackendService())
          s.initializePanelViewModels()
          let sp = openSessionPlugins(s, "multi-session", extensionsEnabled = true,
                                      startDir = root, launcherRoot = userRoot)
          sp.sup.wasmHost = ""
          if attach:
            sp.attach(s, "multi-session")
          (sp, s)

        proc startAttempts(sp: SessionPlugins): int =
          let g = sp.sup.wasmGroup
          if g.isNil: 0 else: g.loadErrors.len

        proc checkNotStarted(label: string) =
          checkpoint label
          let (sp, s) = session(attach = true)
          defer:
            sp.close()
            s.dispose()
          check sp.load.packages.len == 1
          check sp.awaitingConsent.len == 0
          for id in PluginIds:
            let slot = sp.sup.slot(id)
            check not slot.isNil
            if slot.isNil: continue
            check slot.wanted                 # activation did reach it
            check not slot.enabled
            check not sp.sup.isEligible(id)
            check slot.hostInstance.isNil
          check sp.startAttempts == 0         # nothing was started

        checkNotStarted("fresh install")

        let en = extensionsRun(@["enable", Pkg], userRoot = userRoot, componentsRoot = compRoot)
        check en.code == 0
        for id in PluginIds:
          check settingOf(id) == "true"
        block:
          let (sp, s) = session(attach = false)
          defer:
            sp.close()
            s.dispose()
          check sp.awaitingConsent.len == 0
          for id in PluginIds:
            let slot = sp.sup.slot(id)
            check not slot.isNil
            if slot.isNil: continue
            check slot.enabled
            check not slot.sessionDisabled
            slot.wanted = true                # as `trace-opened` activation does
            check sp.sup.isEligible(id)
            slot.wanted = false
          # Attached, activation starts the package's host (refused here only
          # for want of a WASM host binary).
          check sp.startAttempts == 0
          sp.attach(s, "multi-session")
          check sp.startAttempts > 0

        let dis = extensionsRun(@["disable", Pkg], userRoot = userRoot, componentsRoot = compRoot)
        check dis.code == 0
        for id in PluginIds:
          check settingOf(id) == "false"
        checkNotStarted("after disable")

        # Uninstall drops every plugin's setting with the package's.
        check uninstallExtension(Pkg, userRoot = userRoot, componentsRoot = compRoot).ok
        for id in @PluginIds & @[Pkg]:
          check settingOf(id) == "absent"
      )
    )

suite "user root":
  test "no user root is refused instead of falling back to a shared /tmp path":
    withEnv("CODETRACER_USER_ROOT", "", proc() =
      withEnv("CODETRACER_HOME", "", proc() =
        withEnv("HOME", "", proc() =
          expect IOError:
            discard resolveUserRoot()
          let res = extensionsRun(@["list"])
          check res.code != 0
          check "user root" in res.stderrText
          check not dirExists(getTempDir() / "codetracer-extensions" / "components")
        )
      )
    )

# ---------------------------------------------------------------------------
# Two real local HTTP servers: A is the configured marketplace, B is a
# different origin named by A's catalog.
# ---------------------------------------------------------------------------

type ServerReport = object
  portA, portB: int

var reportChan: Channel[ServerReport]
var logChan: Channel[string]   ## "<server> <path> <authorization or ->"
var stopChan: Channel[bool]

proc serverThread() {.thread.} =
  let srvA = newAsyncHttpServer()
  let srvB = newAsyncHttpServer()
  srvA.listen(Port(0), "127.0.0.1")
  srvB.listen(Port(0), "127.0.0.1")
  let portA = int(srvA.getPort())
  let portB = int(srvB.getPort())
  reportChan.send(ServerReport(portA: portA, portB: portB))

  proc logReq(name: string; req: Request) =
    let auth = if req.headers.hasKey("authorization"): $req.headers["authorization"] else: "-"
    logChan.send(name & " " & req.url.path & " " & auth)

  proc detail(id, downloadUrl: string): string =
    $(%*{"id": id, "display_name": id, "publisher": id.split('.')[0],
         "latest_version": "1.0.0",
         "versions": [{"version": "1.0.0", "sha256": "ab".repeat(32),
                       "download_url": downloadUrl, "signature": ""}]})

  proc cbA(req: Request) {.async, gcsafe.} =
    logReq("A", req)
    case req.url.path
    of "/v1/extensions/acme.crossorigin":
      await req.respond(Http200, detail("acme.crossorigin", "http://127.0.0.1:" & $portB & "/blob"))
    of "/v1/extensions/acme.redirect":
      await req.respond(Http200, detail("acme.redirect", "/redirect"))
    of "/v1/extensions/acme.plainhttp":
      await req.respond(Http200, detail("acme.plainhttp", "http://203.0.113.7/blob"))
    of "/redirect":
      await req.respond(Http302, "", newHttpHeaders({"Location": "http://127.0.0.1:" & $portB & "/redirected"}))
    else:
      await req.respond(Http404, "{}")

  proc cbB(req: Request) {.async, gcsafe.} =
    logReq("B", req)
    await req.respond(Http200, "not-a-package")

  proc loopA() {.async.} =
    while true:
      await srvA.acceptRequest(cbA)
  proc loopB() {.async.} =
    while true:
      await srvB.acceptRequest(cbB)
  asyncCheck loopA()
  asyncCheck loopB()
  while not stopChan.tryRecv().dataAvailable:
    poll(20)
  srvA.close()
  srvB.close()

suite "bearer token scope (two real local servers)":
  test "token goes only to the marketplace origin; no redirects; off-loopback http refused":
    reportChan.open()
    logChan.open()
    stopChan.open()
    var th: Thread[void]
    createThread(th, serverThread)
    let ports = reportChan.recv()
    let root = freshDir("bearer")
    defer:
      stopChan.send(true)
      joinThread(th)
      reportChan.close()
      logChan.close()
      stopChan.close()
      removeDir(root)

    var cfg = defaultExtensionsConfig()
    cfg.marketplaceUrl = "http://127.0.0.1:" & $ports.portA
    cfg.marketplaceToken = "secret-marketplace-token"
    cfg.trustedSigningKeys = @[ProjectPin]

    let cross = installExtensionFromMarketplace(cfg, "acme.crossorigin", userRoot = root / "u")
    check not cross.ok     # bytes do not match the digest, so nothing installs
    let redir = installExtensionFromMarketplace(cfg, "acme.redirect", userRoot = root / "u")
    check not redir.ok
    let plain = installExtensionFromMarketplace(cfg, "acme.plainhttp", userRoot = root / "u")
    check not plain.ok
    check "refusing package download URL" in plain.error

    var log: seq[string] = @[]
    while true:
      let m = logChan.tryRecv()
      if not m.dataAvailable: break
      log.add(m.msg)
    # Vacuity guard: A really did receive the token on its own origin.
    check ("A /v1/extensions/acme.crossorigin Bearer secret-marketplace-token") in log
    # B (different origin) was contacted for the cross-origin blob, without it.
    check "B /blob -" in log
    for line in log:
      if line.startsWith("B "):
        check "secret-marketplace-token" notin line
    # The redirect was not followed, so B never saw /redirected at all.
    check "A /redirect Bearer secret-marketplace-token" in log
    for line in log:
      check not line.startsWith("B /redirected")
