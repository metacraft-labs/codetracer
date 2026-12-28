## viewmodels/extensions_page_vm.nim — headless ViewModel for the Extensions
## virtual page tab in the main editor area (EXT-AREQ1, EXT-AREQ3, EXT-AREQ4).
##
## Transport- and frontend-agnostic: compiles cleanly on Native C, JS, and WASM
## with zero direct filesystem or socket imports. Host platforms inject an
## `ExtensionsPort` (e.g. `host/extensions_port_native.nim` on Native/GPUI/TUI,
## or HTTP/IPC bridge on Desktop/Web) so all three frontends share one reactive
## state machine.

import std/[options, strutils, tables]

import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ./editor_vm

const
  ExtensionsVirtualTabUri* = "ct://extensions"
  ExtensionsVirtualTabTitle* = "Extensions"
  ExtensionsVirtualTabKind* = "extensions"

  DefaultExtensionCategories* = @[
    "all", "installed", "updates", "visualizers", "languages",
    "debuggers", "tools", "themes",
  ]

type
  ExtensionDetailTab* = enum
    edtOverview = "overview"
    edtPermissions = "permissions"
    edtVersions = "versions"

  ExtensionPermissionItem* = object
    capability*: string
    riskLevel*: string      ## "low" | "medium" | "high"
    description*: string
    grantState*: string     ## "granted" | "revoked" | "undecided"

  ExtensionVersionRow* = object
    version*: string
    sha256*: string
    sizeBytes*: int
    signature*: string
    publishedAt*: string
    minCoreVersion*: string
    changelog*: string
    downloadUrl*: string

  ExtensionCardItem* = object
    id*: string
    displayName*: string
    publisher*: string
    verifiedPublisher*: bool
    summary*: string
    category*: string
    tags*: seq[string]
    latestVersion*: string
    installedVersion*: string
    installed*: bool
    enabled*: bool
    updateAvailable*: bool
    downloads*: int
    updatedAt*: string
    license*: string
    capabilities*: seq[string]
    iconColor*: string
    sha256*: string
    signed*: bool

  InstalledExtensionItem* = object
    id*: string
    version*: string
    displayName*: string
    publisher*: string
    summary*: string
    readme*: string
    category*: string
    sha256*: string
    signature*: string
    source*: string
    installDir*: string
    enabled*: bool
    capabilities*: seq[string]
    contributions*: seq[string]
    installedAt*: string

  ExtensionDetailItem* = object
    id*: string
    displayName*: string
    publisher*: string
    verifiedPublisher*: bool
    summary*: string
    readme*: string
    category*: string
    tags*: seq[string]
    homepage*: string
    repository*: string
    license*: string
    downloads*: int
    updatedAt*: string
    latestVersion*: string
    installedVersion*: string
    installed*: bool
    enabled*: bool
    updateAvailable*: bool
    iconColor*: string
    sha256*: string
    signature*: string
    signed*: bool
    permissions*: seq[ExtensionPermissionItem]
    contributions*: seq[string]
    versions*: seq[ExtensionVersionRow]

  ExtensionsSearchReply* = object
    ok*: bool
    error*: string
    fromCache*: bool
    items*: seq[ExtensionCardItem]
    total*: int
    categories*: seq[string]

  ExtensionsDetailReply* = object
    ok*: bool
    error*: string
    fromCache*: bool
    detail*: ExtensionDetailItem

  ExtensionActionReply* = object
    ok*: bool
    error*: string
    integrityFailure*: bool
    message*: string
    version*: string
    sha256*: string

  ExtensionsPort* = ref object
    ## Injectable backend boundary for Marketplace HTTP, local `.ctext`
    ## installs, grant ledger persistence, and live PluginHost sync.
    marketplaceUrl*: string
    searchProc*: proc(query, category, sort: string): ExtensionsSearchReply
    detailProc*: proc(id: string): ExtensionsDetailReply
    listInstalledProc*: proc(): seq[InstalledExtensionItem]
    installProc*: proc(id, version: string): ExtensionActionReply
    installLocalProc*: proc(archivePath, expectedSha256: string): ExtensionActionReply
    updateProc*: proc(id: string): ExtensionActionReply
    toggleEnabledProc*: proc(id: string; enabled: bool): ExtensionActionReply
    uninstallProc*: proc(id: string): ExtensionActionReply
    setCapabilityGrantProc*: proc(id, capability: string; grant: bool): ExtensionActionReply
    capabilityStatesProc*: proc(id: string; capabilities: seq[string]): seq[ExtensionPermissionItem]
    onPluginHostSyncProc*: proc(eventKind, id, version: string; enabled: bool)

  ExtensionsPageVM* = ref object of ViewModel
    editorVM*: EditorVM
    port*: ExtensionsPort

    # Reactive state
    isOpen*: Signal[bool]
    searchQuery*: Signal[string]
    selectedCategory*: Signal[string]
    sortOrder*: Signal[string]
    categories*: Signal[seq[string]]
    catalogItems*: Signal[seq[ExtensionCardItem]]
    ## The marketplace's whole catalog, as its last answer for "All" with no
    ## search gave it (empty while it does not answer).  `catalogItems` holds
    ## only the picked category, so this is what tells which category tabs
    ## would show anything (D-135).
    wholeCatalog*: Signal[seq[ExtensionCardItem]]
    installedItems*: Signal[seq[InstalledExtensionItem]]
    selectedExtensionId*: Signal[string]
    selectedDetail*: Signal[Option[ExtensionDetailItem]]
    activeDetailTab*: Signal[ExtensionDetailTab]
    loading*: Signal[bool]
    busyExtensionId*: Signal[string]
    marketplaceUrl*: Signal[string]
    fromCache*: Signal[bool]
    statusMessage*: Signal[string]
    errorMessage*: Signal[string]
    hostSyncEvents*: Signal[seq[string]]

    # Derived state
    visibleItems*: Memo[seq[ExtensionCardItem]]
    installedCount*: Memo[int]
    updatesCount*: Memo[int]

# ---------------------------------------------------------------------------
# Permission metadata helpers
# ---------------------------------------------------------------------------

proc describePermission*(capability: string; grantState = "undecided"): ExtensionPermissionItem =
  case capability
  of "process":
    ExtensionPermissionItem(
      capability: capability,
      riskLevel: "high",
      description: "Spawns native OS processes with user authority (requires explicit consent).",
      grantState: grantState,
    )
  of "fs:write":
    ExtensionPermissionItem(
      capability: capability,
      riskLevel: "high",
      description: "Writes files inside declared workspace paths.",
      grantState: grantState,
    )
  of "socket:remote":
    ExtensionPermissionItem(
      capability: capability,
      riskLevel: "medium",
      description: "Opens outbound network connections to declared hosts.",
      grantState: grantState,
    )
  of "socket:local":
    ExtensionPermissionItem(
      capability: capability,
      riskLevel: "medium",
      description: "Connects to local Unix sockets or loopback services.",
      grantState: grantState,
    )
  of "fs:read":
    ExtensionPermissionItem(
      capability: capability,
      riskLevel: "low",
      description: "Reads files inside declared workspace paths.",
      grantState: grantState,
    )
  of "trace":
    ExtensionPermissionItem(
      capability: capability,
      riskLevel: "low",
      description: "Reads active CodeTracer recording events, symbols, and variables.",
      grantState: grantState,
    )
  else:
    ExtensionPermissionItem(
      capability: capability,
      riskLevel: "medium",
      description: "Requests capability '" & capability & "'.",
      grantState: grantState,
    )

# ---------------------------------------------------------------------------
# Messages in plain words (D-128)
# ---------------------------------------------------------------------------
#
# The page's message pill sits in the title row, beside Refresh. It says what
# happened in a few plain words and, when the user can do something, what to
# do. It never carries a web address (the title row already shows the
# marketplace's), raw error text, a checksum or a file path: the port writes
# those to the log. The same wording on the desktop and in the browser.

type ExtensionsErrorAction* = enum
  eaSearch     ## loading the marketplace list
  eaDetail     ## loading one extension's page
  eaInstall    ## installing from the marketplace or a file
  eaUpdate
  eaChange     ## turning on/off, uninstalling, a permission choice

const
  MsgMarketplaceUnreachable* = "Can't reach the marketplace."
  MsgMarketplaceUnreadable* = "Can't read the marketplace's reply."
  MsgOfflineNothingSaved* = "Offline, and nothing saved to show."
  MsgDetailUnavailable* = "Can't load this extension."
  MsgNotInstalled* = "This extension isn't installed."
  MsgDownloadFailed* = "Download failed. Try again."
  MsgFailedSafetyCheck* = "Not installed: the download failed its safety check."
  MsgNoVersion* = "No version of this extension to install."
  MsgNotAPackage* = "This file isn't an extension package."
  MsgFileNotFound* = "File not found."
  MsgNothingToUpdate* = "Nothing to update."
  MsgChoiceNotSaved* = "Couldn't save your choice."
  # The list's empty message names the real reason (D-128). It said "No
  # extensions match your filter." for every empty list, even under All with
  # nothing typed, when the marketplace could not be reached (Nikolay,
  # 2026-12-28: "why is the filter navigation broken?").
  MsgNoSearchMatch* = "No extensions match your search."
  MsgNoneInstalled* = "No extensions installed yet."
  MsgNothingWhileUnreachable* = "Nothing to show until the marketplace answers. Try Refresh."
  MsgAllUpToDate* = "Everything is up to date."
  MsgCatalogEmpty* = "The marketplace has no extensions yet."
  MsgCategoryEmpty* = "No extensions in this category yet."

proc plainExtensionsError*(raw: string; action: ExtensionsErrorAction;
                           integrityFailure = false): string =
  ## Turns an extensions client's error (written for the terminal: addresses,
  ## ids, digests) into the page's plain message. The caller logs `raw`.
  let r = raw.toLowerAscii
  if integrityFailure or "sha-256" in r or "cannot verify" in r or
      "refusing package download" in r or "signature" in r:
    return MsgFailedSafetyCheck
  if "unreachable" in r or "timed out" in r or "connection" in r:
    return MsgMarketplaceUnreachable
  if "offline mode" in r:
    return (if action == eaDetail: MsgDetailUnavailable else: MsgOfflineNothingSaved)
  if "invalid marketplace" in r or "marketplace json" in r:
    return MsgMarketplaceUnreadable
  if "not installed" in r:
    return MsgNotInstalled
  if "download failed" in r:
    return MsgDownloadFailed
  if "no published versions" in r or ("version" in r and "not found" in r):
    return MsgNoVersion
  if "archive not found" in r:
    return MsgFileNotFound
  if "archive" in r or "plugin.json" in r or "manifest" in r:
    return MsgNotAPackage
  case action
  of eaSearch: MsgMarketplaceUnreachable
  of eaDetail: MsgDetailUnavailable
  of eaInstall: "Couldn't install it. The log has the details."
  of eaUpdate: "Couldn't update it. The log has the details."
  of eaChange: "Couldn't change it. The log has the details."

proc mergeCatalogWithInstalled(
    catalog: seq[ExtensionCardItem];
    installed: seq[InstalledExtensionItem];
): seq[ExtensionCardItem]

proc emptyListMessage*(query, category: string; marketplaceFailed: bool): string =
  ## What the list says when it has nothing to show, from the most specific
  ## reason to the least: the search, the Installed tab (known without the
  ## marketplace), the marketplace not answering, then the tab itself.
  let cat = category.toLowerAscii
  if query.strip.len > 0: MsgNoSearchMatch
  elif cat == "installed": MsgNoneInstalled
  elif marketplaceFailed: MsgNothingWhileUnreachable
  elif cat == "updates": MsgAllUpToDate
  elif cat in ["", "all"]: MsgCatalogEmpty
  else: MsgCategoryEmpty

proc categoryHasResults*(category: string; wholeCatalog: seq[ExtensionCardItem];
                         installed: seq[InstalledExtensionItem]): bool =
  ## D-135: would this category tab show anything?  All always can: it is
  ## where the page starts and where its empty message explains itself.
  ## Installed and Updates go by what is installed now; a marketplace category
  ## by the whole catalog, plus what is installed from it.
  let cat = category.toLowerAscii
  if cat in ["", "all"]:
    return true
  if cat == "installed":
    return installed.len > 0
  for card in mergeCatalogWithInstalled(wholeCatalog, installed):
    if cat == "updates":
      if card.updateAvailable: return true
    elif card.category.toLowerAscii == cat:
      return true
  false

proc categoryHasResults*(vm: ExtensionsPageVM; category: string): bool =
  categoryHasResults(category, vm.wholeCatalog.val, vm.installedItems.val)

proc emptyCategoryReason*(category: string; marketplaceFailed: bool): string =
  ## The tooltip of a category tab that is off (D-135, in D-128's plain words).
  case category.toLowerAscii
  of "installed": MsgNoneInstalled
  of "updates": MsgAllUpToDate
  else:
    if marketplaceFailed: "Can't load extensions right now."
    else: "No extensions in this category yet."

proc emptyListMessage*(vm: ExtensionsPageVM): string =
  emptyListMessage(vm.searchQuery.val, vm.selectedCategory.val,
                   vm.errorMessage.val.len > 0)

proc compareVersionsSimple(a, b: string): int =
  proc parseNums(s: string): seq[int] =
    for part in s.split('-')[0].split('.'):
      try: result.add(parseInt(part))
      except ValueError: result.add(0)
  let na = parseNums(a)
  let nb = parseNums(b)
  for i in 0 ..< max(na.len, nb.len):
    let va = if i < na.len: na[i] else: 0
    let vb = if i < nb.len: nb[i] else: 0
    if va != vb:
      return cmp(va, vb)
  cmp(a, b)

# ---------------------------------------------------------------------------
# Internal merge & host sync helpers
# ---------------------------------------------------------------------------

proc recordHostSync(vm: ExtensionsPageVM; eventKind, id, version: string; enabled: bool) =
  var evs = vm.hostSyncEvents.val
  evs.add(eventKind & ":" & id & "@" & version & ":" & (if enabled: "enabled" else: "disabled"))
  vm.hostSyncEvents.val = evs
  if not vm.port.isNil and not vm.port.onPluginHostSyncProc.isNil:
    vm.port.onPluginHostSyncProc(eventKind, id, version, enabled)

proc mergeCatalogWithInstalled(
    catalog: seq[ExtensionCardItem];
    installed: seq[InstalledExtensionItem];
): seq[ExtensionCardItem] =
  var instMap = initTable[string, InstalledExtensionItem]()
  for item in installed:
    instMap[item.id] = item

  var seen = initTable[string, bool]()
  for raw in catalog:
    var card = raw
    seen[card.id] = true
    if instMap.hasKey(card.id):
      let inst = instMap[card.id]
      card.installed = true
      card.installedVersion = inst.version
      card.enabled = inst.enabled
      card.updateAvailable =
        card.latestVersion.len > 0 and inst.version.len > 0 and
        compareVersionsSimple(card.latestVersion, inst.version) > 0
    else:
      card.installed = false
      card.installedVersion = ""
      card.enabled = false
      card.updateAvailable = false
    result.add(card)

  # Include locally/offline-installed extensions that aren't in the remote catalog.
  for inst in installed:
    if not seen.hasKey(inst.id):
      result.add(ExtensionCardItem(
        id: inst.id,
        displayName: (if inst.displayName.len > 0: inst.displayName else: inst.id),
        publisher: (if inst.publisher.len > 0: inst.publisher else: "local"),
        verifiedPublisher: false,
        summary: inst.summary,
        category: (if inst.category.len > 0: inst.category else: "tools"),
        latestVersion: inst.version,
        installedVersion: inst.version,
        installed: true,
        enabled: inst.enabled,
        updateAvailable: false,
        capabilities: inst.capabilities,
        iconColor: "#6366f1",
        sha256: inst.sha256,
        signed: inst.signature.len > 0,
      ))

proc buildFallbackDetailFromInstalled(vm: ExtensionsPageVM; inst: InstalledExtensionItem): ExtensionDetailItem =
  var perms: seq[ExtensionPermissionItem] = @[]
  if not vm.port.isNil and not vm.port.capabilityStatesProc.isNil:
    perms = vm.port.capabilityStatesProc(inst.id, inst.capabilities)
  else:
    for cap in inst.capabilities:
      perms.add(describePermission(cap, "granted"))
  ExtensionDetailItem(
    id: inst.id,
    displayName: (if inst.displayName.len > 0: inst.displayName else: inst.id),
    publisher: (if inst.publisher.len > 0: inst.publisher else: "local"),
    verifiedPublisher: false,
    summary: inst.summary,
    readme: (if inst.readme.len > 0: inst.readme else: "# " & inst.displayName & "\n\nInstalled locally from `" & inst.source & "`."),
    category: inst.category,
    latestVersion: inst.version,
    installedVersion: inst.version,
    installed: true,
    enabled: inst.enabled,
    updateAvailable: false,
    iconColor: "#6366f1",
    sha256: inst.sha256,
    signature: inst.signature,
    signed: inst.signature.len > 0,
    permissions: perms,
    contributions: inst.contributions,
    versions: @[ExtensionVersionRow(
      version: inst.version,
      sha256: inst.sha256,
      signature: inst.signature,
      publishedAt: inst.installedAt,
    )],
  )

# ---------------------------------------------------------------------------
# Public actions
# ---------------------------------------------------------------------------

proc refreshInstalled*(vm: ExtensionsPageVM) =
  if vm.isNil or vm.port.isNil or vm.port.listInstalledProc.isNil:
    return
  let installed = vm.port.listInstalledProc()
  vm.installedItems.val = installed
  vm.catalogItems.val = mergeCatalogWithInstalled(vm.catalogItems.val, installed)

proc selectExtension*(vm: ExtensionsPageVM; id: string) =
  if vm.isNil:
    return
  vm.selectedExtensionId.val = id
  if id.len == 0:
    vm.selectedDetail.val = none(ExtensionDetailItem)
    return

  var instOpt = none(InstalledExtensionItem)
  for item in vm.installedItems.val:
    if item.id == id:
      instOpt = some(item)
      break

  if not vm.port.isNil and not vm.port.detailProc.isNil:
    let reply = vm.port.detailProc(id)
    if reply.ok:
      var d = reply.detail
      if instOpt.isSome:
        let inst = instOpt.get()
        d.installed = true
        d.installedVersion = inst.version
        d.enabled = inst.enabled
        d.updateAvailable =
          d.latestVersion.len > 0 and inst.version.len > 0 and
          compareVersionsSimple(d.latestVersion, inst.version) > 0
      else:
        d.installed = false
        d.installedVersion = ""
        d.enabled = false
        d.updateAvailable = false
      if d.installed and not vm.port.capabilityStatesProc.isNil:
        var capNames: seq[string] = @[]
        for p in d.permissions:
          capNames.add(p.capability)
        d.permissions = vm.port.capabilityStatesProc(d.id, capNames)
      elif not d.installed:
        for i in 0 ..< d.permissions.len:
          d.permissions[i].grantState = "requested"
      vm.selectedDetail.val = some(d)
      return

  if instOpt.isSome:
    vm.selectedDetail.val = some(vm.buildFallbackDetailFromInstalled(instOpt.get()))
    return

  # Fallback to catalog card summary if detail fetch failed.
  for c in vm.catalogItems.val:
    if c.id == id:
      var perms: seq[ExtensionPermissionItem] = @[]
      for cap in c.capabilities:
        perms.add(describePermission(cap, if c.installed: "undecided" else: "requested"))
      vm.selectedDetail.val = some(ExtensionDetailItem(
        id: c.id,
        displayName: c.displayName,
        publisher: c.publisher,
        verifiedPublisher: c.verifiedPublisher,
        summary: c.summary,
        readme: "# " & c.displayName & "\n\n" & c.summary,
        category: c.category,
        tags: c.tags,
        license: c.license,
        downloads: c.downloads,
        updatedAt: c.updatedAt,
        latestVersion: c.latestVersion,
        installedVersion: c.installedVersion,
        installed: c.installed,
        enabled: c.enabled,
        updateAvailable: c.updateAvailable,
        iconColor: c.iconColor,
        sha256: c.sha256,
        signed: c.signed,
        permissions: perms,
      ))
      return
  vm.selectedDetail.val = none(ExtensionDetailItem)

proc refreshCatalog*(vm: ExtensionsPageVM) =
  if vm.isNil:
    return
  vm.loading.val = true
  vm.errorMessage.val = ""

  var installed: seq[InstalledExtensionItem] = vm.installedItems.val
  if not vm.port.isNil and not vm.port.listInstalledProc.isNil:
    installed = vm.port.listInstalledProc()
    vm.installedItems.val = installed

  if not vm.port.isNil and not vm.port.searchProc.isNil:
    let cat = vm.selectedCategory.val
    let apiCat = if cat in ["all", "installed", "updates"]: "" else: cat
    let reply = vm.port.searchProc(vm.searchQuery.val, apiCat, vm.sortOrder.val)
    if reply.ok:
      if apiCat.len == 0 and vm.searchQuery.val.strip.len == 0:
        vm.wholeCatalog.val = reply.items
      vm.fromCache.val = reply.fromCache
      vm.catalogItems.val = mergeCatalogWithInstalled(reply.items, installed)
      if reply.categories.len > 0:
        var cats = @["all", "installed", "updates"]
        for c in reply.categories:
          if c notin cats: cats.add(c)
        vm.categories.val = cats
    else:
      vm.errorMessage.val = reply.error
      vm.wholeCatalog.val = @[]
      vm.catalogItems.val = mergeCatalogWithInstalled(@[], installed)
  else:
    vm.catalogItems.val = mergeCatalogWithInstalled(vm.catalogItems.val, installed)

  vm.loading.val = false

  # Keep current selection fresh or select the first visible item.
  let vis = vm.visibleItems.val
  let curSel = vm.selectedExtensionId.val
  var curStillPresent = false
  for item in vis:
    if item.id == curSel:
      curStillPresent = true
      break
  if curStillPresent:
    vm.selectExtension(curSel)
  elif vis.len > 0:
    vm.selectExtension(vis[0].id)
  else:
    vm.selectExtension("")

proc openExtensionsPage*(vm: ExtensionsPageVM) =
  ## Opens the Extensions virtual page as a tab in the main editor area and
  ## refreshes both installed extensions and the Marketplace catalog.
  if vm.isNil:
    return
  if not vm.editorVM.isNil:
    vm.editorVM.openVirtualTab(
      ExtensionsVirtualTabUri,
      ExtensionsVirtualTabTitle,
      ExtensionsVirtualTabKind,
    )
  vm.isOpen.val = true
  vm.refreshCatalog()

proc closeExtensionsPage*(vm: ExtensionsPageVM) =
  if vm.isNil:
    return
  if not vm.editorVM.isNil:
    vm.editorVM.closeVirtualTab(ExtensionsVirtualTabUri)
  vm.isOpen.val = false

proc setSearchQuery*(vm: ExtensionsPageVM; query: string) =
  if vm.isNil: return
  vm.searchQuery.val = query
  vm.refreshCatalog()

proc selectCategory*(vm: ExtensionsPageVM; category: string) =
  if vm.isNil: return
  vm.selectedCategory.val = if category.len > 0: category else: "all"
  vm.refreshCatalog()

proc setDetailTab*(vm: ExtensionsPageVM; tab: ExtensionDetailTab) =
  if vm.isNil: return
  vm.activeDetailTab.val = tab

proc installExtension*(vm: ExtensionsPageVM; id: string; version = ""): bool =
  if vm.isNil or vm.port.isNil or vm.port.installProc.isNil:
    return false
  vm.busyExtensionId.val = id
  vm.errorMessage.val = ""
  vm.statusMessage.val = "Installing " & id & "..."
  let reply = vm.port.installProc(id, version)
  vm.busyExtensionId.val = ""
  if not reply.ok:
    vm.errorMessage.val = reply.error
    vm.statusMessage.val = ""
    return false
  vm.statusMessage.val =
    if reply.message.len > 0: reply.message
    else: "Installed " & id & "@" & reply.version
  vm.refreshInstalled()
  # Report the state the port actually left it in: a first-time install is
  # disabled until the user enables it.
  var nowEnabled = false
  for item in vm.installedItems.val:
    if item.id == id:
      nowEnabled = item.enabled
  vm.recordHostSync("installed", id, reply.version, nowEnabled)
  vm.selectExtension(id)
  true

proc installFromArchive*(vm: ExtensionsPageVM; archivePath: string; expectedSha256 = ""): bool =
  if vm.isNil or vm.port.isNil or vm.port.installLocalProc.isNil:
    return false
  vm.busyExtensionId.val = archivePath
  vm.errorMessage.val = ""
  # The file's name, not its whole path (D-128).
  vm.statusMessage.val = "Installing " & archivePath.rsplit({'/', '\\'}, maxsplit = 1)[^1] & "..."
  let reply = vm.port.installLocalProc(archivePath, expectedSha256)
  vm.busyExtensionId.val = ""
  if not reply.ok:
    vm.errorMessage.val = reply.error
    vm.statusMessage.val = ""
    return false
  vm.statusMessage.val =
    if reply.message.len > 0: reply.message
    else: "Installed local archive"
  vm.refreshInstalled()
  let installed = vm.installedItems.val
  if installed.len > 0:
    let latest = installed[^1]
    vm.recordHostSync("installed", latest.id, latest.version, latest.enabled)
    vm.selectExtension(latest.id)
  true

proc updateExtension*(vm: ExtensionsPageVM; id: string): bool =
  if vm.isNil or vm.port.isNil or vm.port.updateProc.isNil:
    return false
  vm.busyExtensionId.val = id
  vm.errorMessage.val = ""
  vm.statusMessage.val = "Updating " & id & "..."
  let reply = vm.port.updateProc(id)
  vm.busyExtensionId.val = ""
  if not reply.ok:
    vm.errorMessage.val = reply.error
    vm.statusMessage.val = ""
    return false
  vm.statusMessage.val =
    if reply.message.len > 0: reply.message
    else: "Updated " & id & " to " & reply.version
  vm.recordHostSync("updated", id, reply.version, true)
  vm.refreshInstalled()
  vm.selectExtension(id)
  true

proc toggleExtensionEnabled*(vm: ExtensionsPageVM; id: string): bool =
  if vm.isNil or vm.port.isNil or vm.port.toggleEnabledProc.isNil:
    return false
  var curEnabled = true
  var curVersion = ""
  for item in vm.installedItems.val:
    if item.id == id:
      curEnabled = item.enabled
      curVersion = item.version
      break
  let nextEnabled = not curEnabled
  vm.busyExtensionId.val = id
  vm.errorMessage.val = ""
  let reply = vm.port.toggleEnabledProc(id, nextEnabled)
  vm.busyExtensionId.val = ""
  if not reply.ok:
    vm.errorMessage.val = reply.error
    return false
  vm.statusMessage.val = id & (if nextEnabled: " enabled" else: " disabled")
  vm.recordHostSync(if nextEnabled: "enabled" else: "disabled", id, curVersion, nextEnabled)
  vm.refreshInstalled()
  vm.selectExtension(id)
  true

proc uninstallExtension*(vm: ExtensionsPageVM; id: string): bool =
  if vm.isNil or vm.port.isNil or vm.port.uninstallProc.isNil:
    return false
  var curVersion = ""
  for item in vm.installedItems.val:
    if item.id == id:
      curVersion = item.version
      break
  vm.busyExtensionId.val = id
  vm.errorMessage.val = ""
  let reply = vm.port.uninstallProc(id)
  vm.busyExtensionId.val = ""
  if not reply.ok:
    vm.errorMessage.val = reply.error
    return false
  vm.statusMessage.val = "Uninstalled " & id
  vm.recordHostSync("uninstalled", id, curVersion, false)
  vm.refreshInstalled()
  vm.selectExtension(id)
  true

proc setCapabilityGrant*(vm: ExtensionsPageVM; id, capability: string; grant: bool): bool =
  if vm.isNil or vm.port.isNil or vm.port.setCapabilityGrantProc.isNil:
    return false
  vm.errorMessage.val = ""
  let reply = vm.port.setCapabilityGrantProc(id, capability, grant)
  if not reply.ok:
    vm.errorMessage.val = reply.error
    return false
  vm.statusMessage.val = (if grant: "Granted " else: "Revoked ") & capability & " for " & id
  vm.recordHostSync(if grant: "grant" else: "revoke", id, capability, grant)
  vm.selectExtension(id)
  true

proc setPort*(vm: ExtensionsPageVM; port: ExtensionsPort) =
  if vm.isNil: return
  vm.port = port
  if not port.isNil and port.marketplaceUrl.len > 0:
    vm.marketplaceUrl.val = port.marketplaceUrl

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createExtensionsPageVM*(
    editorVM: EditorVM = nil;
    port: ExtensionsPort = nil;
): ExtensionsPageVM =
  withViewModel proc(dispose: proc()): ExtensionsPageVM =
    let isOpen = createSignal(false)
    let searchQuery = createSignal("")
    let selectedCategory = createSignal("all")
    let sortOrder = createSignal("downloads")
    let categories = createSignal(DefaultExtensionCategories)
    let catalogItems = createSignal(newSeq[ExtensionCardItem]())
    let wholeCatalog = createSignal(newSeq[ExtensionCardItem]())
    let installedItems = createSignal(newSeq[InstalledExtensionItem]())
    let selectedExtensionId = createSignal("")
    let selectedDetail = createSignal(none(ExtensionDetailItem))
    let activeDetailTab = createSignal(edtOverview)
    let loading = createSignal(false)
    let busyExtensionId = createSignal("")
    let initUrl = if not port.isNil and port.marketplaceUrl.len > 0: port.marketplaceUrl
                  else: "https://marketplace.codetracer.com"
    let marketplaceUrl = createSignal(initUrl)
    let fromCache = createSignal(false)
    let statusMessage = createSignal("")
    let errorMessage = createSignal("")
    let hostSyncEvents = createSignal(newSeq[string]())

    let visibleItems = createMemo[seq[ExtensionCardItem]] proc(): seq[ExtensionCardItem] =
      let q = searchQuery.val.strip().toLowerAscii()
      let cat = selectedCategory.val.toLowerAscii()
      for item in catalogItems.val:
        if cat == "installed" and not item.installed:
          continue
        elif cat == "updates" and not item.updateAvailable:
          continue
        elif cat notin ["", "all", "installed", "updates"] and item.category.toLowerAscii() != cat:
          continue
        if q.len > 0:
          let hay = (item.id & " " & item.displayName & " " & item.summary & " " &
                     item.publisher & " " & item.tags.join(" ")).toLowerAscii()
          if q notin hay:
            continue
        result.add(item)

    let installedCount = createMemo[int] proc(): int =
      installedItems.val.len

    let updatesCount = createMemo[int] proc(): int =
      var n = 0
      for item in catalogItems.val:
        if item.updateAvailable:
          inc n
      n

    ExtensionsPageVM(
      editorVM: editorVM,
      port: port,
      isOpen: isOpen,
      searchQuery: searchQuery,
      selectedCategory: selectedCategory,
      sortOrder: sortOrder,
      categories: categories,
      catalogItems: catalogItems,
      wholeCatalog: wholeCatalog,
      installedItems: installedItems,
      selectedExtensionId: selectedExtensionId,
      selectedDetail: selectedDetail,
      activeDetailTab: activeDetailTab,
      loading: loading,
      busyExtensionId: busyExtensionId,
      marketplaceUrl: marketplaceUrl,
      fromCache: fromCache,
      statusMessage: statusMessage,
      errorMessage: errorMessage,
      hostSyncEvents: hostSyncEvents,
      visibleItems: visibleItems,
      installedCount: installedCount,
      updatesCount: updatesCount,
      disposeProc: dispose,
    )
