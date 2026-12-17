## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule. Imports `ExtensionsPageVM` strictly
## through `codetracer_embed`.
##
## app/views/extensions_view.nim — Native TUI editor-area virtual page view
## for `ExtensionsPageVM` (EXT-AREQ1).

import std/[options, strutils]

import codetracer_embed
import isonim/core/[signals, computation]
import ../layout/profile
import ../layout/project
import ./styled_row

proc truncCells(s: string; maxCols: int): string =
  if maxCols <= 0: return ""
  if s.len <= maxCols: return s
  if maxCols <= 1: return s[0 ..< maxCols]
  s[0 ..< maxCols - 1] & "…"

proc paintExtensionsPage*(
    g: var StyledGrid;
    area: CellArea;
    vm: ExtensionsPageVM;
) =
  ## Paints the Extensions Marketplace virtual page inside the TUI editor
  ## pane rectangle `area`.
  if vm.isNil or area.width <= 0 or area.height <= 0:
    return

  let headerStyle = CellStyle(role: srChromeAccent, bold: true)
  let normalStyle = CellStyle(role: srChromeText)
  let mutedStyle = CellStyle(role: srChromeMuted)
  let selStyle = CellStyle(role: srChromeText, surface: srSurfaceSelection, bold: true)
  let okStyle = CellStyle(role: srSourceVerified, bold: true)
  let errStyle = CellStyle(role: srChromeError, bold: true)

  var row = area.row
  let maxRow = area.row + area.height

  # Row 0: Title + marketplace URL + search/category summary
  if row < maxRow:
    let cacheTag = if vm.fromCache.val: " [cache]" else: ""
    let hdr = "EXTENSIONS  " & vm.marketplaceUrl.val & cacheTag &
              "  |  cat:" & vm.selectedCategory.val &
              "  q:" & (if vm.searchQuery.val.len > 0: vm.searchQuery.val else: "*") &
              "  installed:" & $vm.installedCount.val
    g.paint(row, area.col, truncCells(hdr, area.width), headerStyle)
    inc row

  # Row 1: Status or error banner (if any)
  if row < maxRow and (vm.errorMessage.val.len > 0 or vm.statusMessage.val.len > 0):
    if vm.errorMessage.val.len > 0:
      g.paint(row, area.col, truncCells("ERROR: " & vm.errorMessage.val, area.width), errStyle)
    else:
      g.paint(row, area.col, truncCells(vm.statusMessage.val, area.width), okStyle)
    inc row

  let bodyTop = row
  let bodyBottom = maxRow - 1  # reserve bottom row for key hints
  if bodyBottom > bodyTop:
    let splitCol = max(24, min(area.width div 2, 44))
    let listWidth = min(splitCol - 1, area.width)
    let detailCol = area.col + splitCol + 1
    let detailWidth = max(0, area.width - splitCol - 1)

    # Vertical divider between list and detail when wide enough
    if detailWidth >= 16:
      for r in bodyTop ..< bodyBottom:
        g.paint(r, area.col + splitCol, "│", mutedStyle)

    # Left column: Extension cards
    let items = vm.visibleItems.val
    let selId = vm.selectedExtensionId.val
    var lr = bodyTop
    if items.len == 0:
      g.paint(lr, area.col, truncCells("No extensions matched.", listWidth), mutedStyle)
    else:
      for item in items:
        if lr >= bodyBottom: break
        let isSel = item.id == selId
        let prefix = if isSel: "▸ " else: "  "
        let statusTag =
          if item.installed:
            if item.updateAvailable: " [UPD]"
            elif item.enabled: " [ON]"
            else: " [OFF]"
          else: ""
        let line1 = prefix & item.displayName & statusTag
        g.paint(lr, area.col, truncCells(line1, listWidth),
                if isSel: selStyle else: normalStyle)
        inc lr
        if lr < bodyBottom:
          let line2 = "  " & item.id & " v" & item.latestVersion
          g.paint(lr, area.col, truncCells(line2, listWidth), mutedStyle)
          inc lr

    # Right column: Detail panel
    if detailWidth >= 16:
      var dr = bodyTop
      let opt = vm.selectedDetail.val
      if opt.isNone:
        g.paint(dr, detailCol, truncCells("Select an extension to inspect.", detailWidth), mutedStyle)
      else:
        let d = opt.get()
        g.paint(dr, detailCol, truncCells(d.displayName & " (" & d.id & " v" & d.latestVersion & ")", detailWidth), headerStyle)
        inc dr
        if dr < bodyBottom:
          let pub = "Publisher: " & d.publisher & (if d.verifiedPublisher: " ✓" else: "") &
                    "  |  " & (if d.signed: "Signature verified (pinned key)" else: "Signature not verified")
          g.paint(dr, detailCol, truncCells(pub, detailWidth), mutedStyle)
          inc dr
        if dr < bodyBottom:
          let t1 = if vm.activeDetailTab.val == edtOverview: "[1:Overview]" else: " 1:Overview "
          let t2 = if vm.activeDetailTab.val == edtPermissions: "[2:Permissions]" else: " 2:Permissions "
          let t3 = if vm.activeDetailTab.val == edtVersions: "[3:Versions]" else: " 3:Versions "
          g.paint(dr, detailCol, truncCells(t1 & " " & t2 & " " & t3, detailWidth), normalStyle)
          inc dr
        if dr < bodyBottom:
          inc dr # blank separator

        case vm.activeDetailTab.val
        of edtOverview:
          let text = if d.readme.len > 0: d.readme else: d.summary
          for ln in text.splitLines():
            if dr >= bodyBottom: break
            g.paint(dr, detailCol, truncCells(ln, detailWidth), normalStyle)
            inc dr
        of edtPermissions:
          if d.sha256.len > 0 and dr < bodyBottom:
            g.paint(dr, detailCol, truncCells("SHA-256: " & d.sha256, detailWidth), okStyle)
            inc dr
          for perm in d.permissions:
            if dr >= bodyBottom: break
            let line = perm.capability & " [" & perm.riskLevel & "] (" & perm.grantState & ") — " & perm.description
            g.paint(dr, detailCol, truncCells(line, detailWidth), normalStyle)
            inc dr
        of edtVersions:
          for v in d.versions:
            if dr >= bodyBottom: break
            let shaShort = if v.sha256.len >= 12: v.sha256[0 .. 11] else: v.sha256
            let line = "v" & v.version & "  " & v.publishedAt & "  sha256:" & shaShort & "  " & v.changelog
            g.paint(dr, detailCol, truncCells(line, detailWidth), normalStyle)
            inc dr

  # Bottom key hint bar
  if area.height >= 2:
    let hints = "↑↓/jk select · 1/2/3 tab · i install · u update · e toggle · x uninstall · r refresh · Esc close"
    g.paint(maxRow - 1, area.col, truncCells(hints, area.width), mutedStyle)

proc handleTuiExtensionsKey*(vm: ExtensionsPageVM; key: string): bool =
  ## Keyboard handler for the TUI Extensions virtual tab.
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
  of "Escape", "q":
    vm.closeExtensionsPage()
    return true
  of "Down", "j":
    if items.len > 0:
      vm.selectExtension(items[if selIdx < 0: 0 else: min(items.high, selIdx + 1)].id)
    return true
  of "Up", "k":
    if items.len > 0:
      vm.selectExtension(items[if selIdx <= 0: 0 else: selIdx - 1].id)
    return true
  of "1":
    vm.setDetailTab(edtOverview); return true
  of "2":
    vm.setDetailTab(edtPermissions); return true
  of "3":
    vm.setDetailTab(edtVersions); return true
  of "r":
    vm.refreshCatalog(); return true
  of "i":
    if selId.len > 0: discard vm.installExtension(selId)
    return true
  of "u":
    if selId.len > 0: discard vm.updateExtension(selId)
    return true
  of "e":
    if selId.len > 0: discard vm.toggleExtensionEnabled(selId)
    return true
  of "x":
    if selId.len > 0: discard vm.uninstallExtension(selId)
    return true
  else:
    return false
