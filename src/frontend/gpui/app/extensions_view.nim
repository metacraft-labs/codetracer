## gpui/app/extensions_view.nim — Native GPUI editor-area virtual page view
## for `ExtensionsPageVM` (EXT-AREQ1).
##
## Renders inside the GPUI editor leaf whenever the Extensions virtual tab
## (`ct-virtual://extensions`) is open, projecting the exact same reactive
## `ExtensionsPageVM` used by Desktop/Web and TUI.

import std/[options, strutils]

import isonim_gpui/renderer
import isonim/core/[signals, computation]
import codetracer_embed

proc renderGpuiExtensionsPage*(
    r: GpuiRenderer;
    host: GpuiElement;
    vm: ExtensionsPageVM;
) =
  ## Renders the Extensions Marketplace virtual page into `host` inside the
  ## GPUI main editor leaf.
  if vm.isNil:
    return

  let root = r.createElement("div")
  r.setAttribute(root, "data-testid", "gpui-extensions-virtual-page")
  r.setStyle(root, "display", "flex")
  r.setStyle(root, "flex-direction", "column")
  r.setStyle(root, "padding", "12px")
  r.setStyle(root, "gap", "10px")

  # Header & search query summary
  let header = r.createElement("div")
  r.setStyle(header, "display", "flex")
  r.setStyle(header, "flex-direction", "column")
  r.setStyle(header, "gap", "6px")

  let titleRow = r.createElement("div")
  let titleText = "Extensions Marketplace — " & vm.marketplaceUrl.val &
                  (if vm.fromCache.val: " (offline cache)" else: "")
  r.appendChild(titleRow, r.createTextNode(titleText))
  r.appendChild(header, titleRow)

  let searchRow = r.createElement("div")
  let qText = if vm.searchQuery.val.len > 0: vm.searchQuery.val else: "(type to filter)"
  r.appendChild(searchRow, r.createTextNode(
    "Search: " & qText & "   |   Category: " & vm.selectedCategory.val &
    "   |   Installed: " & $vm.installedCount.val &
    "   |   Updates: " & $vm.updatesCount.val
  ))
  r.appendChild(header, searchRow)

  if vm.errorMessage.val.len > 0:
    let errEl = r.createElement("div")
    r.setAttribute(errEl, "data-testid", "gpui-ext-error")
    r.appendChild(errEl, r.createTextNode("Error: " & vm.errorMessage.val))
    r.appendChild(header, errEl)
  elif vm.statusMessage.val.len > 0:
    let stEl = r.createElement("div")
    r.setAttribute(stEl, "data-testid", "gpui-ext-status")
    r.appendChild(stEl, r.createTextNode(vm.statusMessage.val))
    r.appendChild(header, stEl)

  r.appendChild(root, header)

  # Master-detail split row
  let body = r.createElement("div")
  r.setStyle(body, "display", "flex")
  r.setStyle(body, "flex-direction", "row")
  r.setStyle(body, "gap", "16px")

  # Left list of extensions
  let listCol = r.createElement("div")
  r.setAttribute(listCol, "data-testid", "gpui-ext-list")
  r.setStyle(listCol, "display", "flex")
  r.setStyle(listCol, "flex-direction", "column")
  r.setStyle(listCol, "gap", "6px")

  let items = vm.visibleItems.val
  let selId = vm.selectedExtensionId.val
  if items.len == 0:
    let emptyEl = r.createElement("div")
    r.appendChild(emptyEl, r.createTextNode("No extensions match current filter."))
    r.appendChild(listCol, emptyEl)
  else:
    for item in items:
      let row = r.createElement("div")
      r.setAttribute(row, "data-testid", "gpui-ext-card-" & item.id)
      let marker = if item.id == selId: "> " else: "  "
      let badge =
        if item.installed:
          if item.updateAvailable: " [UPDATE v" & item.latestVersion & "]"
          elif item.enabled: " [INSTALLED v" & item.installedVersion & "]"
          else: " [DISABLED v" & item.installedVersion & "]"
        else:
          " [v" & item.latestVersion & "]"
      let verified = if item.verifiedPublisher: " ✓" else: ""
      r.appendChild(row, r.createTextNode(
        marker & item.displayName & badge & " — " & item.publisher & verified
      ))
      r.appendChild(listCol, row)
  r.appendChild(body, listCol)

  # Right detail panel
  let detailCol = r.createElement("div")
  r.setAttribute(detailCol, "data-testid", "gpui-ext-detail")
  r.setStyle(detailCol, "display", "flex")
  r.setStyle(detailCol, "flex-direction", "column")
  r.setStyle(detailCol, "gap", "6px")

  let detailOpt = vm.selectedDetail.val
  if detailOpt.isNone:
    r.appendChild(detailCol, r.createTextNode("Select an extension to view details."))
  else:
    let d = detailOpt.get()
    let hdr = r.createElement("div")
    r.appendChild(hdr, r.createTextNode(
      d.displayName & " (" & d.id & " v" & d.latestVersion & ") by " & d.publisher
    ))
    r.appendChild(detailCol, hdr)

    let actionHint = r.createElement("div")
    let cta =
      if not d.installed: "[i] Install"
      elif d.updateAvailable: "[u] Update  [e] " & (if d.enabled: "Disable" else: "Enable") & "  [x] Uninstall"
      else: "[e] " & (if d.enabled: "Disable" else: "Enable") & "  [x] Uninstall"
    r.appendChild(actionHint, r.createTextNode(
      cta & "  |  [1] Overview  [2] Permissions  [3] Versions  [r] Refresh  [Esc] Close"
    ))
    r.appendChild(detailCol, actionHint)

    case vm.activeDetailTab.val
    of edtOverview:
      let readme = r.createElement("div")
      r.appendChild(readme, r.createTextNode(
        if d.readme.len > 0: d.readme else: d.summary
      ))
      r.appendChild(detailCol, readme)
    of edtPermissions:
      if d.sha256.len > 0:
        let dig = r.createElement("div")
        r.appendChild(dig, r.createTextNode("SHA-256: " & d.sha256))
        r.appendChild(detailCol, dig)
      for perm in d.permissions:
        let pr = r.createElement("div")
        r.appendChild(pr, r.createTextNode(
          "- " & perm.capability & " [" & perm.riskLevel & "] (" & perm.grantState & "): " & perm.description
        ))
        r.appendChild(detailCol, pr)
    of edtVersions:
      for v in d.versions:
        let vr = r.createElement("div")
        r.appendChild(vr, r.createTextNode(
          "- v" & v.version & " (" & v.publishedAt & ") sha256:" & v.sha256[0 .. min(15, v.sha256.high)]
        ))
        r.appendChild(detailCol, vr)

  r.appendChild(body, detailCol)
  r.appendChild(root, body)
  r.appendChild(host, root)

proc handleGpuiExtensionsKey*(vm: ExtensionsPageVM; key: string): bool =
  ## Keyboard dispatcher for GPUI Extensions virtual tab. Returns true when
  ## the key was consumed by the Extensions page.
  if vm.isNil or not vm.isOpen.val:
    return false
  let items = vm.visibleItems.val
  let selId = vm.selectedExtensionId.val
  var selIdx = -1
  for i, it in items:
    if it.id == selId:
      selIdx = i
      break

  case key
  of "Escape":
    vm.closeExtensionsPage()
    return true
  of "ArrowDown", "j":
    if items.len > 0:
      let nextIdx = if selIdx < 0: 0 else: min(items.high, selIdx + 1)
      vm.selectExtension(items[nextIdx].id)
    return true
  of "ArrowUp", "k":
    if items.len > 0:
      let prevIdx = if selIdx <= 0: 0 else: selIdx - 1
      vm.selectExtension(items[prevIdx].id)
    return true
  of "1":
    vm.setDetailTab(edtOverview)
    return true
  of "2":
    vm.setDetailTab(edtPermissions)
    return true
  of "3":
    vm.setDetailTab(edtVersions)
    return true
  of "r":
    vm.refreshCatalog()
    return true
  of "i":
    if selId.len > 0:
      discard vm.installExtension(selId)
    return true
  of "u":
    if selId.len > 0:
      discard vm.updateExtension(selId)
    return true
  of "e":
    if selId.len > 0:
      discard vm.toggleExtensionEnabled(selId)
    return true
  of "x":
    if selId.len > 0:
      discard vm.uninstallExtension(selId)
    return true
  else:
    return false
