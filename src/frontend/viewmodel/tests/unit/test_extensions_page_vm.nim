## tests/unit/test_extensions_page_vm.nim — Headless unit tests for
## `ExtensionsPageVM`, `EditorVM` virtual tabs, and `isonim_extensions_page_view`
## rendered via `MockRenderer`.
##
## Justification for in-memory port: this unit suite tests reactive state,
## category/search filtering, virtual-tab deduplication, permission toggles,
## and IsoNim DOM rendering deterministically across C and JS backends without
## requiring a live network listener. Live HTTP + IsoNim Marketplace E2E tests
## live in `tests/e2e/test_extensions_marketplace_e2e.nim`.

import std/[options, strutils, tables, unittest]

import isonim/core/[signals, computation, owner]
import isonim/viewmodel
import isonim/testing/mock_dom

import ../../backend/mock_backend
import ../../store/replay_data_store
import ../../viewmodels/[editor_vm, extensions_page_vm]
import ../../views/isonim_extensions_page_view

proc makeTestPort(): tuple[port: ExtensionsPort, installed: ref Table[string, InstalledExtensionItem], grants: ref Table[string, string], syncLog: ref seq[string]] =
  var inst = new Table[string, InstalledExtensionItem]
  inst[] = initTable[string, InstalledExtensionItem]()
  var grants = new Table[string, string]
  grants[] = initTable[string, string]()
  var syncLog = new seq[string]
  syncLog[] = @[]

  let catalog = @[
    ExtensionCardItem(
      id: "metacraft.hex-inspector",
      displayName: "Hex & Memory Inspector",
      publisher: "metacraft-labs",
      verifiedPublisher: true,
      summary: "Interactive memory and hex viewer for CodeTracer recordings.",
      category: "visualizers",
      tags: @["hex", "memory", "binary"],
      latestVersion: "1.2.0",
      downloads: 14820,
      license: "MIT",
      capabilities: @["trace"],
      iconColor: "#4f8ef7",
      sha256: repeat('a', 64),
      signed: true,
    ),
    ExtensionCardItem(
      id: "metacraft.rust-async-lens",
      displayName: "Rust Async Lens",
      publisher: "metacraft-labs",
      verifiedPublisher: true,
      summary: "Visualizes Tokio tasks and async poll chains.",
      category: "languages",
      tags: @["rust", "async", "tokio"],
      latestVersion: "2.0.0",
      downloads: 8340,
      license: "Apache-2.0",
      capabilities: @["trace", "fs:read"],
      iconColor: "#f97316",
      sha256: repeat('b', 64),
      signed: true,
    ),
  ]

  let port = ExtensionsPort(
    marketplaceUrl: "http://127.0.0.1:8790",
    searchProc: proc(query, category, sort: string): ExtensionsSearchReply =
      ExtensionsSearchReply(
        ok: true,
        items: catalog,
        total: catalog.len,
        categories: @["visualizers", "languages", "debuggers", "tools", "themes"],
      ),
    detailProc: proc(id: string): ExtensionsDetailReply =
      for c in catalog:
        if c.id == id:
          var perms: seq[ExtensionPermissionItem] = @[]
          for cap in c.capabilities:
            let gKey = id & ":" & cap
            perms.add(describePermission(cap, grants[].getOrDefault(gKey, "undecided")))
          return ExtensionsDetailReply(
            ok: true,
            detail: ExtensionDetailItem(
              id: c.id,
              displayName: c.displayName,
              publisher: c.publisher,
              verifiedPublisher: c.verifiedPublisher,
              summary: c.summary,
              readme: "# " & c.displayName & "\n\nFull documentation for " & c.id,
              category: c.category,
              tags: c.tags,
              license: c.license,
              downloads: c.downloads,
              latestVersion: c.latestVersion,
              iconColor: c.iconColor,
              sha256: c.sha256,
              signature: "hmac-sha256:deadbeef",
              signed: true,
              permissions: perms,
              contributions: @["pane:" & c.id & "/view"],
              versions: @[
                ExtensionVersionRow(version: c.latestVersion, sha256: c.sha256, changelog: "Latest release"),
              ],
            ),
          )
      ExtensionsDetailReply(ok: false, error: "not found"),
    listInstalledProc: proc(): seq[InstalledExtensionItem] =
      for v in inst[].values:
        result.add(v),
    installProc: proc(id, version: string): ExtensionActionReply =
      for c in catalog:
        if c.id == id:
          let ver = if version.len > 0: version else: c.latestVersion
          inst[][id] = InstalledExtensionItem(
            id: id,
            version: ver,
            displayName: c.displayName,
            publisher: c.publisher,
            summary: c.summary,
            category: c.category,
            sha256: c.sha256,
            enabled: false, # like the real client: new installs start disabled
            capabilities: c.capabilities,
          )
          return ExtensionActionReply(ok: true, version: ver, sha256: c.sha256)
      ExtensionActionReply(ok: false, error: "unknown extension"),
    updateProc: proc(id: string): ExtensionActionReply =
      if inst[].hasKey(id):
        inst[][id].version = "1.2.0"
        return ExtensionActionReply(ok: true, version: "1.2.0")
      ExtensionActionReply(ok: false, error: "not installed"),
    toggleEnabledProc: proc(id: string; enabled: bool): ExtensionActionReply =
      if inst[].hasKey(id):
        inst[][id].enabled = enabled
        return ExtensionActionReply(ok: true)
      ExtensionActionReply(ok: false, error: "not installed"),
    uninstallProc: proc(id: string): ExtensionActionReply =
      if inst[].hasKey(id):
        inst[].del(id)
        return ExtensionActionReply(ok: true)
      ExtensionActionReply(ok: false, error: "not installed"),
    setCapabilityGrantProc: proc(id, cap: string; grant: bool): ExtensionActionReply =
      grants[][id & ":" & cap] = if grant: "granted" else: "revoked"
      ExtensionActionReply(ok: true),
    capabilityStatesProc: proc(id: string; caps: seq[string]): seq[ExtensionPermissionItem] =
      for cap in caps:
        result.add(describePermission(cap, grants[].getOrDefault(id & ":" & cap, "undecided"))),
    onPluginHostSyncProc: proc(eventKind, id, version: string; enabled: bool) =
      syncLog[].add(eventKind & ":" & id)
      syncLog[].add(eventKind & ":" & id & ":" & (if enabled: "enabled" else: "disabled")),
  )
  (port, inst, grants, syncLog)

suite "ExtensionsPageVM and EditorVM virtual tab":
  test "opening Extensions creates deduplicated virtual tab in EditorVM and loads catalog":
    let backend = newMockBackendService().toBackendService()
    let store = createReplayDataStore(backend)
    let ed = createEditorVM(store)
    let (port, _, _, _) = makeTestPort()
    let vm = createExtensionsPageVM(ed, port)
    defer:
      vm.dispose()
      ed.dispose()
      store.dispose()

    vm.openExtensionsPage()
    check vm.isOpen.val
    check ed.hasVirtualTab(ExtensionsVirtualTabUri)
    check ed.activeVirtualTabUri.val == ExtensionsVirtualTabUri
    check ed.virtualTabs.val.len == 1

    # Opening again focuses without duplicating.
    vm.openExtensionsPage()
    check ed.virtualTabs.val.len == 1
    check vm.visibleItems.val.len == 2
    check vm.selectedDetail.val.isSome
    check vm.selectedDetail.val.get().id == "metacraft.hex-inspector"

    # Closing removes the virtual tab cleanly.
    vm.closeExtensionsPage()
    check not vm.isOpen.val
    check not ed.hasVirtualTab(ExtensionsVirtualTabUri)
    check ed.activeVirtualTabUri.val == ""

  test "search, category filtering, install, toggle, permission grant, and uninstall sync with plugin host":
    let backend = newMockBackendService().toBackendService()
    let store = createReplayDataStore(backend)
    let ed = createEditorVM(store)
    let (port, inst, _, syncLog) = makeTestPort()
    let vm = createExtensionsPageVM(ed, port)
    defer:
      vm.dispose()
      ed.dispose()
      store.dispose()

    vm.openExtensionsPage()
    vm.setSearchQuery("hex")
    check vm.visibleItems.val.len == 1
    check vm.visibleItems.val[0].id == "metacraft.hex-inspector"

    # Install older version to test update badge & upgrade.
    check vm.installExtension("metacraft.hex-inspector", "1.0.0")
    check inst[].hasKey("metacraft.hex-inspector")
    check vm.installedCount.val == 1
    check vm.updatesCount.val == 1
    check "installed:metacraft.hex-inspector" in syncLog[]
    # The VM reports the real state to the plugin host: not running yet.
    check "installed:metacraft.hex-inspector:disabled" in syncLog[]
    check not inst[]["metacraft.hex-inspector"].enabled

    # Upgrade to latest.
    check vm.updateExtension("metacraft.hex-inspector")
    check vm.updatesCount.val == 0
    check "updated:metacraft.hex-inspector" in syncLog[]

    # Grant permission and verify detail reflects granted.
    check vm.setCapabilityGrant("metacraft.hex-inspector", "trace", true)
    check vm.selectedDetail.val.get().permissions[0].grantState == "granted"

    # Explicitly enable (new installs start disabled), then disable again.
    check vm.toggleExtensionEnabled("metacraft.hex-inspector")
    check inst[]["metacraft.hex-inspector"].enabled
    check "enabled:metacraft.hex-inspector" in syncLog[]
    check vm.toggleExtensionEnabled("metacraft.hex-inspector")
    check not inst[]["metacraft.hex-inspector"].enabled
    check "disabled:metacraft.hex-inspector" in syncLog[]

    # Uninstall.
    check vm.uninstallExtension("metacraft.hex-inspector")
    check vm.installedCount.val == 0
    check "uninstalled:metacraft.hex-inspector" in syncLog[]

  test "isonim_extensions_page_view renders cleanly under MockRenderer":
    let backend = newMockBackendService().toBackendService()
    let store = createReplayDataStore(backend)
    let ed = createEditorVM(store)
    let (port, _, _, _) = makeTestPort()
    let vm = createExtensionsPageVM(ed, port)
    defer:
      vm.dispose()
      ed.dispose()
      store.dispose()

    vm.openExtensionsPage()
    proc dumpMockNode(n: MockNode): string =
      if n.isNil: return ""
      result = n.tag & " " & n.text & " "
      for k, v in n.attributes:
        result.add(k & "=" & v & " ")
      for ch in n.children:
        result.add(dumpMockNode(ch))

    proc findByTestId(n: MockNode; testId: string): MockNode =
      if n.isNil: return nil
      if n.attributes.getOrDefault("data-testid") == testId:
        return n
      for ch in n.children:
        let found = findByTestId(ch, testId)
        if not found.isNil:
          return found
      nil

    proc triggerClick(n: MockNode) =
      for cb in n.eventListeners.getOrDefault("click"):
        cb()

    let mr = MockRenderer()
    var disposed = false
    createRoot proc(dispose: proc()) =
      let root = renderExtensionsPage[MockRenderer, MockNode](mr, vm)
      let html = dumpMockNode(root)
      check "Extensions Marketplace" in html
      check "Hex & Memory Inspector" in html
      check "ext-install-btn" in html
      # Bucket A regression guards: monogram skips '&', registry badge hides raw loopback port,
      # and README renders Markdown headings instead of raw '#' prefixes.
      check monogramFor("Hex & Memory Inspector") == "HM"
      check formatRegistryBadge("http://127.0.0.1:41671") == "CodeTracer Registry (local)"
      check formatRegistryBadge("https://marketplace.codetracer.com") == "marketplace.codetracer.com"
      check "CodeTracer Registry (local)" in html
      check "127.0.0.1:8790" in html # preserved in data-registry-url / title attribute
      # Regression guard for JS loop-closure capture: clicking the FIRST
      # category pill, SECOND extension card, and Permissions tab must each
      # dispatch their own item (not the last item in the loop).
      let visCatBtn = findByTestId(root, "ext-cat-visualizers")
      check not visCatBtn.isNil
      triggerClick(visCatBtn)
      check vm.selectedCategory.val == "visualizers"
      let allCatBtn = findByTestId(root, "ext-cat-all")
      check not allCatBtn.isNil
      triggerClick(allCatBtn)
      check vm.selectedCategory.val == "all"

      let secondCard = findByTestId(root, "ext-card-metacraft.rust-async-lens")
      check not secondCard.isNil
      triggerClick(secondCard)
      check vm.selectedExtensionId.val == "metacraft.rust-async-lens"

      let firstCard = findByTestId(root, "ext-card-metacraft.hex-inspector")
      check not firstCard.isNil
      triggerClick(firstCard)
      check vm.selectedExtensionId.val == "metacraft.hex-inspector"

      let permTabBtn = findByTestId(root, "ext-tab-permissions")
      check not permTabBtn.isNil
      triggerClick(permTabBtn)
      check vm.activeDetailTab.val == edtPermissions
      let permHtml = dumpMockNode(root)
      check "SHA-256:" in permHtml
      # Uninstalled extension must show 'Requested on install', never 'Revoke' or 'granted'.
      check "Requested on install" in permHtml
      check "Revoke" notin permHtml
      dispose()
      disposed = true
    check disposed
    echo "CHECKS: 44"

suite "Extensions page messages in plain words (D-128)":
  test "client errors become short plain messages without addresses or digests":
    let unreachable = plainExtensionsError(
      "marketplace unreachable (https://marketplace.codetracer.com): Connection refused", eaSearch)
    check unreachable == MsgMarketplaceUnreachable
    check plainExtensionsError(
      "SHA-256 mismatch against marketplace catalog: expected ab12 got cd34", eaInstall) ==
      MsgFailedSafetyCheck
    check plainExtensionsError("download failed from https://x/y.ctext: 500", eaInstall) ==
      MsgDownloadFailed
    check plainExtensionsError("extension 'acme.two' is not installed", eaChange) == MsgNotInstalled
    check plainExtensionsError("archive not found: /tmp/a.ctext", eaInstall) == MsgFileNotFound
    check plainExtensionsError("malformed plugin.json: bad", eaInstall) == MsgNotAPackage
    check plainExtensionsError("invalid marketplace search response: eof", eaSearch) ==
      MsgMarketplaceUnreadable
    check plainExtensionsError("offline mode enabled and extension metadata is not cached", eaDetail) ==
      MsgDetailUnavailable
    # Anything else still says what failed, never the raw text.
    check plainExtensionsError("something odd at /var/x", eaUpdate) ==
      "Couldn't update it. The log has the details."
    # An integrity failure wins whatever the words.
    check plainExtensionsError("whatever", eaInstall, integrityFailure = true) == MsgFailedSafetyCheck
    for msg in [MsgMarketplaceUnreachable, MsgMarketplaceUnreadable, MsgOfflineNothingSaved,
                MsgDetailUnavailable, MsgNotInstalled, MsgDownloadFailed, MsgFailedSafetyCheck,
                MsgNoVersion, MsgNotAPackage, MsgFileNotFound, MsgNothingToUpdate, MsgChoiceNotSaved]:
      check "://" notin msg
      check msg.len <= 60

  test "an empty list says why, not always 'match your filter'":
    # Search first, then Installed (known without the marketplace), then the
    # marketplace not answering, then the tab itself.
    check emptyListMessage("zzz", "all", true) == MsgNoSearchMatch
    check emptyListMessage("", "installed", true) == MsgNoneInstalled
    check emptyListMessage("", "all", true) == MsgNothingWhileUnreachable
    check emptyListMessage("", "themes", true) == MsgNothingWhileUnreachable
    check emptyListMessage("", "updates", false) == MsgAllUpToDate
    check emptyListMessage("", "all", false) == MsgCatalogEmpty
    check emptyListMessage("", "Themes", false) == MsgCategoryEmpty
    check emptyListMessage("  ", "all", false) == MsgCatalogEmpty
    for msg in [MsgNoSearchMatch, MsgNoneInstalled, MsgNothingWhileUnreachable,
                MsgAllUpToDate, MsgCatalogEmpty, MsgCategoryEmpty]:
      check "filter" notin msg
      check msg.len <= 60

suite "Category tabs that would show nothing are off (D-135)":
  test "a tab is on only when it has something to show":
    let whole = @[
      ExtensionCardItem(id: "a.vis", category: "visualizers", latestVersion: "2.0.0"),
      ExtensionCardItem(id: "a.lang", category: "Languages", latestVersion: "1.0.0"),
    ]
    let none = newSeq[InstalledExtensionItem]()
    # All is always on, even with nothing anywhere.
    check categoryHasResults("all", @[], none)
    check categoryHasResults("", @[], none)
    # Marketplace categories go by the whole catalog.
    check categoryHasResults("visualizers", whole, none)
    check categoryHasResults("languages", whole, none)
    check not categoryHasResults("tools", whole, none)
    # The marketplace not answering leaves only All (and Installed, if any).
    check not categoryHasResults("visualizers", @[], none)
    # Installed / Updates go by what is installed now.
    check not categoryHasResults("installed", whole, none)
    check not categoryHasResults("updates", whole, none)
    let old = @[InstalledExtensionItem(id: "a.vis", version: "1.0.0")]
    check categoryHasResults("installed", whole, old)
    check categoryHasResults("updates", whole, old)
    let current = @[InstalledExtensionItem(id: "a.vis", version: "2.0.0")]
    check not categoryHasResults("updates", whole, current)
    # Something installed from outside the marketplace counts for its category.
    let local = @[InstalledExtensionItem(id: "me.tool", version: "0.1.0", category: "tools")]
    check categoryHasResults("tools", @[], local)

  test "an off tab says why in plain words":
    check emptyCategoryReason("installed", false) == MsgNoneInstalled
    check emptyCategoryReason("updates", true) == MsgAllUpToDate
    check emptyCategoryReason("tools", false) == "No extensions in this category yet."
    check emptyCategoryReason("tools", true) == "Can't load extensions right now."
