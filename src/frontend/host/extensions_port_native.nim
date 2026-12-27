## host/extensions_port_native.nim — Native host adapter binding `ExtensionsPageVM`
## to the real `ct/extensions_client` (IsoNim Marketplace HTTP + SHA-256
## verification + atomic `.ctext` extraction), `grant_store`, and live
## `PluginHost` / `SessionPlugins` activation.

import std/[os, strutils, times]

import ../../common/[extensions_config, plugin_model]
import ../../ct/extensions_client
import ../../ct/launch/[component_roots, grant_store, plugin_components]
import ../viewmodel/viewmodels/extensions_page_vm
import ../viewmodel/plugin_host/host
import ./plugin_processes

proc logged(raw: string) =
  ## Writes the client's own words (addresses, ids, digests) to the log; the
  ## page shows plain words instead (D-128).
  try: stderr.writeLine("[extensions] " & raw)
  except IOError: discard

proc plainErr(raw: string; action: ExtensionsErrorAction; integrityFailure = false): string =
  logged(raw)
  plainExtensionsError(raw, action, integrityFailure)

proc createNativeExtensionsPort*(
    cfg: ExtensionsConfig = loadExtensionsConfig();
    userRoot = "";
    componentsRoot = "";
    pluginHost: PluginHost = nil;
    sessionPlugins: SessionPlugins = nil;
    onSync: proc(eventKind, id, version: string; enabled: bool) = nil;
): ExtensionsPort =
  ## Creates a production `ExtensionsPort` backed by the real IsoNim
  ## Extensions Marketplace HTTP client, disk launcher layout, grant ledger,
  ## and optional live `PluginHost` / `SessionPlugins`.
  let activeCfg = cfg
  let uRoot = userRoot
  let cRoot = componentsRoot
  let pHost = pluginHost
  let sPlugins = sessionPlugins
  let userSync = onSync

  proc buildCapabilityItems(id: string; capabilities: seq[string]): seq[ExtensionPermissionItem] =
    let ledger = loadGrantLedger(resolveUserRoot(uRoot)).ledger
    for capStr in capabilities:
      var cap: Capability
      var st = "undecided"
      if capabilityByName(capStr, cap):
        case ledger.stateOf(id, cap)
        of gsGranted: st = "granted"
        of gsRevoked: st = "revoked"
        of gsUndecided: st = "undecided"
      result.add(describePermission(capStr, st))

  result = ExtensionsPort(
    marketplaceUrl: activeCfg.marketplaceUrl,
    searchProc: proc(query, category, sort: string): ExtensionsSearchReply =
      let res = searchMarketplace(activeCfg, query = query, category = category, sort = sort, userRoot = uRoot)
      if not res.ok:
        return ExtensionsSearchReply(ok: false, error: plainErr(res.error, eaSearch))
      var items: seq[ExtensionCardItem] = @[]
      for it in res.items:
        items.add(ExtensionCardItem(
          id: it.id,
          displayName: it.displayName,
          publisher: it.publisher,
          verifiedPublisher: it.verifiedPublisher,
          summary: it.summary,
          category: it.category,
          tags: it.tags,
          latestVersion: it.latestVersion,
          downloads: it.downloads,
          updatedAt: it.updatedAt,
          license: it.license,
          capabilities: it.capabilities,
          iconColor: it.iconColor,
          sha256: it.sha256,
          signed: it.signature.len > 0 and verifyMarketplacePackageSignature(
            activeCfg, it.id, it.latestVersion, it.sha256, it.signature).ok,
        ))
      ExtensionsSearchReply(
        ok: true,
        fromCache: res.fromCache,
        items: items,
        total: res.total,
        categories: res.categories,
      ),
    detailProc: proc(id: string): ExtensionsDetailReply =
      let res = fetchExtensionDetail(activeCfg, id, userRoot = uRoot)
      if not res.ok:
        return ExtensionsDetailReply(ok: false, error: plainErr(res.error, eaDetail))
      let d = res.detail
      var vers: seq[ExtensionVersionRow] = @[]
      var latestSha = ""
      var latestSig = ""
      for v in d.versions:
        if v.version == d.latestVersion:
          latestSha = v.sha256
          latestSig = v.signature
        vers.add(ExtensionVersionRow(
          version: v.version,
          sha256: v.sha256,
          sizeBytes: v.sizeBytes,
          signature: v.signature,
          publishedAt: v.publishedAt,
          minCoreVersion: v.minCoreVersion,
          changelog: v.changelog,
          downloadUrl: v.downloadUrl,
        ))
      if latestSha.len == 0 and vers.len > 0:
        latestSha = vers[0].sha256
        latestSig = vers[0].signature
      ExtensionsDetailReply(
        ok: true,
        fromCache: res.fromCache,
        detail: ExtensionDetailItem(
          id: d.id,
          displayName: d.displayName,
          publisher: d.publisher,
          verifiedPublisher: d.verifiedPublisher,
          summary: d.summary,
          readme: d.readme,
          category: d.category,
          tags: d.tags,
          homepage: d.homepage,
          repository: d.repository,
          license: d.license,
          downloads: d.downloads,
          updatedAt: d.updatedAt,
          latestVersion: d.latestVersion,
          iconColor: d.iconColor,
          sha256: latestSha,
          signature: latestSig,
          # True only when the catalog signature verifies under a locally
          # pinned key (the same check `install` enforces on the bytes).
          signed: latestSig.len > 0 and verifyMarketplacePackageSignature(
            activeCfg, d.id, d.latestVersion, latestSha, latestSig).ok,
          permissions: buildCapabilityItems(d.id, d.capabilities),
          contributions: d.contributions,
          versions: vers,
        ),
      ),
    listInstalledProc: proc(): seq[InstalledExtensionItem] =
      for r in listInstalledExtensions(userRoot = uRoot, componentsRoot = cRoot):
        result.add(InstalledExtensionItem(
          id: r.id,
          version: r.version,
          displayName: r.displayName,
          publisher: r.publisher,
          summary: r.summary,
          readme: r.readme,
          category: r.category,
          sha256: r.sha256,
          signature: r.signature,
          source: r.source,
          installDir: r.installDir,
          enabled: r.enabled,
          capabilities: r.capabilities,
          contributions: r.contributions,
          installedAt: r.installedAt,
        )),
    installProc: proc(id, version: string): ExtensionActionReply =
      let res = installExtensionFromMarketplace(
        activeCfg, id, version,
        userRoot = uRoot, componentsRoot = cRoot,
      )
      if not res.ok:
        return ExtensionActionReply(
          ok: false,
          integrityFailure: res.integrityFailure,
          error: plainErr(res.error, eaInstall, res.integrityFailure),
        )
      ExtensionActionReply(
        ok: true,
        message: "Installed " & res.record.id & "@" & res.record.version &
                 (if res.record.enabled: "" else: " (disabled; enable it to run)"),
        version: res.record.version,
        sha256: res.record.sha256,
      ),
    installLocalProc: proc(archivePath, expectedSha256: string): ExtensionActionReply =
      let res = installExtensionFromArchive(
        archivePath,
        expectedSha256 = expectedSha256,
        userRoot = uRoot, componentsRoot = cRoot,
      )
      if not res.ok:
        return ExtensionActionReply(
          ok: false,
          integrityFailure: res.integrityFailure,
          error: plainErr(res.error, eaInstall, res.integrityFailure),
        )
      ExtensionActionReply(
        ok: true,
        message: "Installed " & res.record.id & "@" & res.record.version &
                 (if res.record.enabled: "" else: " (disabled; enable it to run)"),
        version: res.record.version,
        sha256: res.record.sha256,
      ),
    updateProc: proc(id: string): ExtensionActionReply =
      let results = updateExtensions(activeCfg, id = id, userRoot = uRoot, componentsRoot = cRoot)
      if results.len == 0:
        return ExtensionActionReply(ok: false, error: MsgNothingToUpdate)
      let r = results[0]
      if not r.ok:
        return ExtensionActionReply(ok: false, integrityFailure: r.integrityFailure,
                                    error: plainErr(r.error, eaUpdate, r.integrityFailure))
      ExtensionActionReply(
        ok: true,
        message: (if r.upgradedFrom.len > 0: "Updated " & r.record.id & " " & r.upgradedFrom & " -> " & r.record.version
                  else: r.record.id & " is already up to date"),
        version: r.record.version,
        sha256: r.record.sha256,
      ),
    toggleEnabledProc: proc(id: string; enabled: bool): ExtensionActionReply =
      let res = setExtensionEnabled(id, enabled, userRoot = uRoot, componentsRoot = cRoot)
      ExtensionActionReply(ok: res.ok, message: res.message,
                           error: (if res.ok: "" else: plainErr(res.error, eaChange))),
    uninstallProc: proc(id: string): ExtensionActionReply =
      let res = uninstallExtension(id, userRoot = uRoot, componentsRoot = cRoot)
      ExtensionActionReply(ok: res.ok, message: res.message,
                           error: (if res.ok: "" else: plainErr(res.error, eaChange))),
    capabilityStatesProc: buildCapabilityItems,
    setCapabilityGrantProc: proc(id, capability: string; grant: bool): ExtensionActionReply =
      var cap: Capability
      if not capabilityByName(capability, cap):
        logged("unknown capability: " & capability)
        return ExtensionActionReply(ok: false, error: MsgChoiceNotSaved)
      let at = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
      var outcome = groNoPlugin
      let err = updateGrantLedger(resolveUserRoot(uRoot), proc(l: var GrantLedger) =
        if grant:
          outcome = l.grant(id, cap, at, "Extensions page")
        else:
          outcome = l.revoke(id, cap, at, "Extensions page")
      )
      if err.len > 0:
        logged(err)
        return ExtensionActionReply(ok: false, error: MsgChoiceNotSaved)
      if not decisionStands(outcome):
        logged("grant decision could not be recorded for " & id & " " & capability)
        return ExtensionActionReply(ok: false, error: MsgChoiceNotSaved)
      if not pHost.isNil:
        let ledger = loadGrantLedger(resolveUserRoot(uRoot)).ledger
        pHost.attachGrantLedger(ledger)
      ExtensionActionReply(ok: true, message: (if grant: "Granted " else: "Revoked ") & capability),
    onPluginHostSyncProc: proc(eventKind, id, version: string; enabled: bool) =
      # Reconcile live SessionPlugins (preserving §11.3 explicit consent) and
      # standalone PluginHost if attached.
      if not sPlugins.isNil:
        sPlugins.reloadInstalledPlugins()
      if not pHost.isNil:
        if eventKind in ["disabled", "uninstalled"]:
          try:
            discard pHost.deactivate(id)
          except CatchableError:
            discard
      if not userSync.isNil:
        userSync(eventKind, id, version, enabled),
  )
