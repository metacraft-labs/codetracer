## viewmodel/views/isonim_extensions_page_view.nim — Generic IsoNim view for
## the Extensions virtual page tab (`ExtensionsPageVM`), rendered via
## `WebRenderer` (Desktop/Web) and `MockRenderer` (headless tests).

import std/[options, strutils]

import isonim/core/[signals, computation]
import isonim/renderers/abstract_renderer

import ../viewmodels/extensions_page_vm
import ./tab_list_a11y

proc formatDownloads(n: int): string =
  if n >= 1_000_000:
    let m = n div 100_000
    $(m div 10) & "." & $(m mod 10) & "M"
  elif n >= 1_000:
    let k = n div 100
    $(k div 10) & "." & $(k mod 10) & "k"
  else:
    $n

proc formatCategoryLabel(cat: string): string =
  case cat.toLowerAscii()
  of "all": "All"
  of "installed": "Installed"
  of "updates": "Updates"
  of "visualizers": "Visualizers"
  of "languages": "Languages"
  of "debuggers": "Debuggers"
  of "tools": "Tools"
  of "themes": "Themes"
  else: capitalizeAscii(cat)

proc monogramFor*(name: string): string =
  var letters = ""
  for part in name.split({' ', '-', '_', '.'}):
    if part.len > 0 and part[0] in {'a'..'z', 'A'..'Z', '0'..'9'}:
      letters.add(part[0].toUpperAscii())
      if letters.len >= 2:
        break
  if letters.len == 0: "EX" else: letters

proc formatRegistryBadge*(url: string): string =
  var s = url.strip()
  if s.startsWith("https://"):
    s = s[8 .. ^1]
  elif s.startsWith("http://"):
    s = s[7 .. ^1]
  let slashIdx = s.find('/')
  let hostPort = if slashIdx >= 0: s[0 ..< slashIdx] else: s
  let hostLower = hostPort.toLowerAscii()
  if hostLower.startsWith("127.0.0.1") or hostLower.startsWith("localhost") or hostLower.startsWith("[::1]"):
    return "CodeTracer Registry (local)"
  if hostPort.len > 0: hostPort else: "marketplace.codetracer.com"

proc appendInlineMarkdown[R, E](r: R; parent: E; text: string) =
  mixin createElement, createTextNode, appendChild, setAttribute
  var i = 0
  var buf = ""
  template flushBuf() =
    if buf.len > 0:
      r.appendChild(parent, r.createTextNode(buf))
      buf.setLen(0)
  while i < text.len:
    if text[i] == '`':
      let closeIdx = text.find('`', i + 1)
      if closeIdx > i:
        flushBuf()
        let codeEl = r.createElement("code")
        r.setAttribute(codeEl, "class", "ct-ext-md-inline-code")
        r.appendChild(codeEl, r.createTextNode(text[i + 1 ..< closeIdx]))
        r.appendChild(parent, codeEl)
        i = closeIdx + 1
        continue
    if i + 1 < text.len and text[i] == '*' and text[i + 1] == '*':
      let closeIdx = text.find("**", i + 2)
      if closeIdx > i + 1:
        flushBuf()
        let strongEl = r.createElement("strong")
        r.appendChild(strongEl, r.createTextNode(text[i + 2 ..< closeIdx]))
        r.appendChild(parent, strongEl)
        i = closeIdx + 2
        continue
    buf.add(text[i])
    inc i
  flushBuf()

proc renderMarkdownReadme[R, E](r: R; container: E; md: string) =
  mixin createElement, createTextNode, appendChild, setAttribute
  var inCodeBlock = false
  var codeLines: seq[string] = @[]
  var curList: E
  var hasList = false
  var paraLines: seq[string] = @[]

  template flushPara() =
    if paraLines.len > 0:
      let p = r.createElement("p")
      r.setAttribute(p, "class", "ct-ext-md-p")
      appendInlineMarkdown(r, p, paraLines.join(" "))
      r.appendChild(container, p)
      paraLines.setLen(0)

  template flushList() =
    if hasList:
      r.appendChild(container, curList)
      hasList = false

  for rawLine in md.splitLines():
    let trimmed = rawLine.strip()
    if trimmed.startsWith("```"):
      flushPara()
      flushList()
      if inCodeBlock:
        let pre = r.createElement("pre")
        r.setAttribute(pre, "class", "ct-ext-md-code")
        r.appendChild(pre, r.createTextNode(codeLines.join("\n")))
        r.appendChild(container, pre)
        codeLines.setLen(0)
        inCodeBlock = false
      else:
        inCodeBlock = true
      continue
    if inCodeBlock:
      codeLines.add(rawLine)
      continue
    if trimmed.len == 0:
      flushPara()
      flushList()
      continue
    if trimmed.startsWith("### "):
      flushPara()
      flushList()
      let h = r.createElement("h6")
      r.setAttribute(h, "class", "ct-ext-md-h3")
      appendInlineMarkdown(r, h, trimmed[4 .. ^1].strip())
      r.appendChild(container, h)
    elif trimmed.startsWith("## "):
      flushPara()
      flushList()
      let h = r.createElement("h5")
      r.setAttribute(h, "class", "ct-ext-md-h2")
      appendInlineMarkdown(r, h, trimmed[3 .. ^1].strip())
      r.appendChild(container, h)
    elif trimmed.startsWith("# "):
      flushPara()
      flushList()
      let h = r.createElement("h4")
      r.setAttribute(h, "class", "ct-ext-md-h1")
      appendInlineMarkdown(r, h, trimmed[2 .. ^1].strip())
      r.appendChild(container, h)
    elif trimmed.startsWith("- ") or trimmed.startsWith("* "):
      flushPara()
      if not hasList:
        curList = r.createElement("ul")
        r.setAttribute(curList, "class", "ct-ext-md-ul")
        hasList = true
      let li = r.createElement("li")
      appendInlineMarkdown(r, li, trimmed[2 .. ^1].strip())
      r.appendChild(curList, li)
    else:
      flushList()
      paraLines.add(trimmed)

  if inCodeBlock and codeLines.len > 0:
    let pre = r.createElement("pre")
    r.setAttribute(pre, "class", "ct-ext-md-code")
    r.appendChild(pre, r.createTextNode(codeLines.join("\n")))
    r.appendChild(container, pre)
  flushPara()
  flushList()

proc makeSelectCategoryHandler(vm: ExtensionsPageVM; cat: string): proc() =
  result = proc() =
    # D-135: a tab that would show nothing is off; it says why on hover.
    if vm.selectedCategory.val != cat and not vm.categoryHasResults(cat):
      return
    vm.selectCategory(cat)

proc makeSelectExtensionHandler(vm: ExtensionsPageVM; extId: string): proc() =
  result = proc() =
    vm.selectExtension(extId)

proc makeSelectDetailTabHandler(vm: ExtensionsPageVM; tab: ExtensionDetailTab): proc() =
  result = proc() =
    vm.setDetailTab(tab)

proc makeCapabilityGrantHandler(vm: ExtensionsPageVM; extId, capName: string; grant: bool): proc() =
  result = proc() =
    discard vm.setCapabilityGrant(extId, capName, grant)

proc makeInstallVersionHandler(vm: ExtensionsPageVM; extId, version: string): proc() =
  result = proc() =
    discard vm.installExtension(extId, version)

proc renderExtensionsPage*[R, E](
    r: R;
    vm: ExtensionsPageVM;
): E =
  ## Renders the complete Extensions virtual page (header + search + categories
  ## + master extension list + detail pane with Overview/Permissions/Versions)
  ## into an abstract renderer `r`.
  mixin createElement, createTextNode, appendChild, setAttribute,
        setTextContent, clearChildren, addEventListener
  let root = r.createElement("div")
  r.setAttribute(root, "class", "ct-extensions-page")
  r.setAttribute(root, "data-testid", "extensions-virtual-page")

  # ----- Top header bar -----------------------------------------------------
  let header = r.createElement("div")
  r.setAttribute(header, "class", "ct-ext-header")

  let titleRow = r.createElement("div")
  r.setAttribute(titleRow, "class", "ct-ext-title-row")

  # The title with the marketplace's address under it: one block, so the
  # notice and Refresh still wrap as a group beside it (part105).
  let titleBlock = r.createElement("div")
  r.setAttribute(titleBlock, "class", "ct-ext-title-block")

  let titleEl = r.createElement("h2")
  r.setAttribute(titleEl, "class", "ct-ext-title")
  r.appendChild(titleEl, r.createTextNode("Extensions Marketplace"))
  r.appendChild(titleBlock, titleEl)

  let urlBadge = r.createElement("span")
  r.setAttribute(urlBadge, "class", "ct-ext-url-badge")
  r.setAttribute(urlBadge, "data-testid", "extensions-marketplace-url")
  createEffect proc() =
    let u = vm.marketplaceUrl.val
    let cached = if vm.fromCache.val: " (offline cache)" else: ""
    r.setAttribute(urlBadge, "title", u)
    r.setAttribute(urlBadge, "data-registry-url", u)
    r.setTextContent(urlBadge, formatRegistryBadge(u) & cached)
  r.appendChild(titleBlock, urlBadge)
  r.appendChild(titleRow, titleBlock)

  # Status / error toast pill inline in title row (prevents vertical layout jump)
  # The words sit in their own span so a narrow page can cut them with "…"
  # (the pill is a flex box, which cannot); the tooltip has the whole
  # message (part100, D-125).
  let banner = r.createElement("span")
  r.setAttribute(banner, "class", "ct-ext-banner ct-ext-banner-hidden")
  r.setAttribute(banner, "data-testid", "extensions-status-banner")
  let bannerText = r.createElement("span")
  r.setAttribute(bannerText, "class", "ct-ext-banner-text")
  r.appendChild(banner, bannerText)
  createEffect proc() =
    let err = vm.errorMessage.val
    let st = vm.statusMessage.val
    if err.len > 0:
      r.setAttribute(banner, "class", "ct-ext-banner ct-ext-banner-error")
      r.setAttribute(banner, "title", err)
      r.setTextContent(bannerText, err)
    elif st.len > 0:
      r.setAttribute(banner, "class", "ct-ext-banner ct-ext-banner-ok")
      r.setAttribute(banner, "title", st)
      r.setTextContent(bannerText, st)
    else:
      r.setAttribute(banner, "class", "ct-ext-banner ct-ext-banner-hidden")
      r.setAttribute(banner, "title", "")
      r.setTextContent(bannerText, "")

  # The message and Refresh are one group: they wrap to the next line
  # together, never Refresh alone under a message (D-128, D-125).
  let titleActions = r.createElement("div")
  r.setAttribute(titleActions, "class", "ct-ext-title-actions")
  r.appendChild(titleActions, banner)

  let refreshBtn = r.createElement("button")
  r.setAttribute(refreshBtn, "class", "ct-button-md-secondary")
  r.setAttribute(refreshBtn, "data-testid", "extensions-refresh-btn")
  r.appendChild(refreshBtn, r.createTextNode("Refresh"))
  r.addEventListener(refreshBtn, "click", proc() =
    vm.refreshCatalog()
  )
  r.appendChild(titleActions, refreshBtn)
  r.appendChild(titleRow, titleActions)
  r.appendChild(header, titleRow)

  # Search input
  let searchRow = r.createElement("div")
  r.setAttribute(searchRow, "class", "ct-ext-search-row")

  let searchInput = r.createElement("input")
  r.setAttribute(searchInput, "type", "text")
  r.setAttribute(searchInput, "class", "ct-input-panel ct-input-search-image ct-ext-search-input")
  r.setAttribute(searchInput, "data-testid", "extensions-search-input")
  r.setAttribute(searchInput, "placeholder", "Search extensions by name, capability, or tag...")
  createEffect proc() =
    r.setAttribute(searchInput, "value", vm.searchQuery.val)
  r.appendChild(searchRow, searchInput)
  r.appendChild(header, searchRow)

  # Category pills
  let catBar = r.createElement("div")
  r.setAttribute(catBar, "class", "ct-ext-categories")
  r.setAttribute(catBar, "data-testid", "extensions-categories")
  # D-134: a tab list for screen readers; keyboard_focus moves in it.
  markTabList(r, catBar, "Extension categories")
  createEffect proc() =
    r.clearChildren(catBar)
    let activeCat = vm.selectedCategory.val
    let instN = vm.installedCount.val
    let updN = vm.updatesCount.val
    let marketplaceFailed = vm.errorMessage.val.len > 0
    for cat in vm.categories.val:
      let btn = r.createElement("button")
      var cls = if cat == activeCat: "ct-ext-cat-pill active" else: "ct-ext-cat-pill"
      # D-135: All shows its word while there is room (extensions_page.styl).
      if cat == "all": cls.add " ct-ext-cat-all"
      r.setAttribute(btn, "class", cls)
      markTab(r, btn, cat == activeCat)
      # D-135: a tab that would show nothing is off.  `aria-disabled`, not
      # `disabled`: a disabled button takes no pointer, so it could not say
      # why on hover.  The tab picked stays on, even once it is empty.
      let off = cat != activeCat and not vm.categoryHasResults(cat)
      r.setAttribute(btn, "data-testid", "ext-cat-" & cat)
      let label = formatCategoryLabel(cat)
      let count =
        if cat == "installed" and instN > 0: $instN
        elif cat == "updates" and updN > 0: $updN
        else: ""
      # D-126: each category leads with its design-system icon.  The name is
      # also the tooltip, for a narrow page where only the icons show (the
      # shared tooltip stays quiet while the label is on screen, D-28).
      r.setAttribute(btn, "title",
        if off: label & ": " & emptyCategoryReason(cat, marketplaceFailed)
        elif count.len > 0: label & " (" & count & ")"
        else: label)
      if off:
        r.setAttribute(btn, "aria-disabled", "true")
      r.setAttribute(btn, "aria-label", label)
      let icon = r.createElement("span")
      r.setAttribute(icon, "class",
        "ct-ext-cat-icon ct-ext-cat-icon-" & cat.toLowerAscii())
      r.setAttribute(icon, "aria-hidden", "true")
      r.appendChild(btn, icon)
      let labelEl = r.createElement("span")
      r.setAttribute(labelEl, "class", "ct-ext-cat-label")
      r.appendChild(labelEl, r.createTextNode(label))
      r.appendChild(btn, labelEl)
      if count.len > 0:
        let countEl = r.createElement("span")
        r.setAttribute(countEl, "class", "ct-ext-cat-count")
        r.appendChild(countEl, r.createTextNode(count))
        r.appendChild(btn, countEl)
      r.addEventListener(btn, "click", makeSelectCategoryHandler(vm, cat))
      r.appendChild(catBar, btn)
  r.appendChild(header, catBar)
  r.appendChild(root, header)

  # ----- Split body (master list + detail pane) -----------------------------
  let body = r.createElement("div")
  r.setAttribute(body, "class", "ct-ext-body")

  let listPane = r.createElement("div")
  r.setAttribute(listPane, "class", "ct-ext-list")
  r.setAttribute(listPane, "data-testid", "extensions-list")
  createEffect proc() =
    r.clearChildren(listPane)
    let items = vm.visibleItems.val
    let selId = vm.selectedExtensionId.val
    let busyId = vm.busyExtensionId.val
    if vm.loading.val and items.len == 0:
      let empty = r.createElement("div")
      r.setAttribute(empty, "class", "ct-ext-empty")
      r.appendChild(empty, r.createTextNode("Loading extensions from Marketplace..."))
      r.appendChild(listPane, empty)
      return
    if items.len == 0:
      let empty = r.createElement("div")
      r.setAttribute(empty, "class", "ct-ext-empty")
      r.appendChild(empty, r.createTextNode(emptyListMessage(vm)))
      r.appendChild(listPane, empty)
      return

    for item in items:
      let card = r.createElement("div")
      let cls = if item.id == selId: "ct-ext-card selected" else: "ct-ext-card"
      r.setAttribute(card, "class", cls)
      r.setAttribute(card, "data-testid", "ext-card-" & item.id)
      r.addEventListener(card, "click", makeSelectExtensionHandler(vm, item.id))

      let icon = r.createElement("div")
      r.setAttribute(icon, "class", "ct-ext-monogram")
      r.setAttribute(icon, "style", "--ct-ext-color:" & (if item.iconColor.len > 0: item.iconColor else: "#4f8ef7"))
      r.appendChild(icon, r.createTextNode(monogramFor(item.displayName)))
      r.appendChild(card, icon)

      let info = r.createElement("div")
      r.setAttribute(info, "class", "ct-ext-card-info")

      let topLine = r.createElement("div")
      r.setAttribute(topLine, "class", "ct-ext-card-top")
      let nameEl = r.createElement("span")
      r.setAttribute(nameEl, "class", "ct-ext-card-name")
      r.appendChild(nameEl, r.createTextNode(item.displayName))
      r.appendChild(topLine, nameEl)

      let verEl = r.createElement("span")
      r.setAttribute(verEl, "class", "ct-ext-ver-pill")
      let shownVer = if item.installed and item.installedVersion.len > 0: "v" & item.installedVersion
                     else: "v" & item.latestVersion
      r.appendChild(verEl, r.createTextNode(shownVer))
      r.appendChild(topLine, verEl)
      r.appendChild(info, topLine)

      let sumEl = r.createElement("div")
      r.setAttribute(sumEl, "class", "ct-ext-card-summary")
      r.appendChild(sumEl, r.createTextNode(item.summary))
      r.appendChild(info, sumEl)

      let metaLine = r.createElement("div")
      r.setAttribute(metaLine, "class", "ct-ext-card-meta")
      let pubEl = r.createElement("span")
      r.setAttribute(pubEl, "class", "ct-ext-publisher")
      r.appendChild(pubEl, r.createTextNode(item.publisher))
      if item.verifiedPublisher:
        # The design system's success icon, not a typed check mark (D-57).
        let vEl = r.createElement("span")
        r.setAttribute(vEl, "class", "ct-ext-verified")
        r.setAttribute(vEl, "role", "img")
        r.setAttribute(vEl, "aria-label", "Verified publisher")
        r.setAttribute(vEl, "title", "Verified publisher")
        r.appendChild(pubEl, vEl)
      r.appendChild(metaLine, pubEl)

      if item.downloads > 0:
        let dlEl = r.createElement("span")
        r.setAttribute(dlEl, "class", "ct-ext-downloads")
        r.appendChild(dlEl, r.createTextNode(formatDownloads(item.downloads) & " downloads"))
        r.appendChild(metaLine, dlEl)

      if item.installed:
        let stEl = r.createElement("span")
        let stCls =
          if item.updateAvailable: "ct-ext-badge ct-ext-badge-update"
          elif item.enabled: "ct-ext-badge ct-ext-badge-installed"
          else: "ct-ext-badge ct-ext-badge-disabled"
        r.setAttribute(stEl, "class", stCls)
        let stLabel =
          if item.updateAvailable: "Update v" & item.latestVersion
          elif item.enabled: "Installed"
          else: "Disabled"
        r.appendChild(stEl, r.createTextNode(stLabel))
        r.appendChild(metaLine, stEl)
      elif item.id == busyId:
        let bEl = r.createElement("span")
        r.setAttribute(bEl, "class", "ct-ext-badge")
        r.appendChild(bEl, r.createTextNode("Working..."))
        r.appendChild(metaLine, bEl)

      r.appendChild(info, metaLine)
      r.appendChild(card, info)
      r.appendChild(listPane, card)
  r.appendChild(body, listPane)

  # ----- Right detail pane --------------------------------------------------
  let detailPane = r.createElement("div")
  r.setAttribute(detailPane, "class", "ct-ext-detail")
  r.setAttribute(detailPane, "data-testid", "extensions-detail")
  createEffect proc() =
    r.clearChildren(detailPane)
    let opt = vm.selectedDetail.val
    if opt.isNone:
      # Nothing to pick: no hint either; the list says why it is empty.
      # `is-unpicked` lets a narrow page give the list the height (extensions_page.styl).
      if vm.visibleItems.val.len == 0:
        r.setAttribute(detailPane, "class", "ct-ext-detail is-unpicked is-blank")
        return
      r.setAttribute(detailPane, "class", "ct-ext-detail is-unpicked")
      let empty = r.createElement("div")
      r.setAttribute(empty, "class", "ct-ext-empty")
      r.appendChild(empty, r.createTextNode("Select an extension to inspect its README, permissions, and versions."))
      r.appendChild(detailPane, empty)
      return

    r.setAttribute(detailPane, "class", "ct-ext-detail")
    let d = opt.get()
    let capturedId = d.id

    # Hero header
    let hero = r.createElement("div")
    r.setAttribute(hero, "class", "ct-ext-detail-hero")

    let bigIcon = r.createElement("div")
    r.setAttribute(bigIcon, "class", "ct-ext-monogram ct-ext-monogram-lg")
    r.setAttribute(bigIcon, "style", "--ct-ext-color:" & (if d.iconColor.len > 0: d.iconColor else: "#4f8ef7"))
    r.appendChild(bigIcon, r.createTextNode(monogramFor(d.displayName)))
    r.appendChild(hero, bigIcon)

    let heroInfo = r.createElement("div")
    r.setAttribute(heroInfo, "class", "ct-ext-hero-info")

    let h3 = r.createElement("h3")
    r.setAttribute(h3, "class", "ct-ext-detail-title")
    r.setAttribute(h3, "data-testid", "ext-detail-title")
    r.appendChild(h3, r.createTextNode(d.displayName))
    r.appendChild(heroInfo, h3)

    let sub = r.createElement("div")
    r.setAttribute(sub, "class", "ct-ext-detail-sub")
    let verifiedTag = if d.verifiedPublisher: " (verified publisher)" else: ""
    let signedTag = if d.signed: " • Signature verified (pinned key)" else: " • Signature not verified"
    r.appendChild(sub, r.createTextNode(
      d.id & " • " & d.publisher & verifiedTag & " • v" & d.latestVersion & signedTag
    ))
    r.appendChild(heroInfo, sub)

    let summaryP = r.createElement("p")
    r.setAttribute(summaryP, "class", "ct-ext-detail-summary")
    r.appendChild(summaryP, r.createTextNode(d.summary))
    r.appendChild(heroInfo, summaryP)

    # Action buttons
    let actions = r.createElement("div")
    r.setAttribute(actions, "class", "ct-ext-actions")
    if not d.installed:
      let instBtn = r.createElement("button")
      r.setAttribute(instBtn, "class", "ct-button-lg-primary")
      r.setAttribute(instBtn, "data-testid", "ext-install-btn")
      r.appendChild(instBtn, r.createTextNode("Install"))
      r.addEventListener(instBtn, "click", proc() =
        discard vm.installExtension(capturedId)
      )
      r.appendChild(actions, instBtn)
    else:
      if d.updateAvailable:
        let updBtn = r.createElement("button")
        r.setAttribute(updBtn, "class", "ct-button-lg-primary")
        r.setAttribute(updBtn, "data-testid", "ext-update-btn")
        r.appendChild(updBtn, r.createTextNode("Update to v" & d.latestVersion))
        r.addEventListener(updBtn, "click", proc() =
          discard vm.updateExtension(capturedId)
        )
        r.appendChild(actions, updBtn)

      let togBtn = r.createElement("button")
      r.setAttribute(togBtn, "class", "ct-button-lg-secondary")
      r.setAttribute(togBtn, "data-testid", "ext-toggle-btn")
      r.appendChild(togBtn, r.createTextNode(if d.enabled: "Disable" else: "Enable"))
      r.addEventListener(togBtn, "click", proc() =
        discard vm.toggleExtensionEnabled(capturedId)
      )
      r.appendChild(actions, togBtn)

      let unBtn = r.createElement("button")
      r.setAttribute(unBtn, "class", "ct-button-lg-secondary")
      r.setAttribute(unBtn, "data-testid", "ext-uninstall-btn")
      r.appendChild(unBtn, r.createTextNode("Uninstall"))
      r.addEventListener(unBtn, "click", proc() =
        discard vm.uninstallExtension(capturedId)
      )
      r.appendChild(actions, unBtn)

    r.appendChild(heroInfo, actions)
    r.appendChild(hero, heroInfo)
    r.appendChild(detailPane, hero)

    # Sub-tabs: Overview / Permissions / Versions
    let tabBar = r.createElement("div")
    r.setAttribute(tabBar, "class", "ct-ext-tabs")
    markTabList(r, tabBar, "Extension details")
    let curTab = vm.activeDetailTab.val
    for (tKind, tLabel, tId) in [
      (edtOverview, "Overview", "overview"),
      (edtPermissions, "Permissions & Trust (" & $d.permissions.len & ")", "permissions"),
      (edtVersions, "Versions (" & $d.versions.len & ")", "versions"),
    ]:
      let tb = r.createElement("button")
      r.setAttribute(tb, "class", if curTab == tKind: "ct-ext-tab active" else: "ct-ext-tab")
      markTab(r, tb, curTab == tKind)
      r.setAttribute(tb, "data-testid", "ext-tab-" & tId)
      r.appendChild(tb, r.createTextNode(tLabel))
      r.addEventListener(tb, "click", makeSelectDetailTabHandler(vm, tKind))
      r.appendChild(tabBar, tb)
    r.appendChild(detailPane, tabBar)

    # Tab content
    let tabBody = r.createElement("div")
    r.setAttribute(tabBody, "class", "ct-ext-tab-body")
    case curTab
    of edtOverview:
      let readmeBox = r.createElement("div")
      r.setAttribute(readmeBox, "class", "ct-ext-readme")
      r.setAttribute(readmeBox, "data-testid", "ext-readme")
      renderMarkdownReadme(r, readmeBox,
        if d.readme.len > 0: d.readme else: d.summary
      )
      r.appendChild(tabBody, readmeBox)

      if d.contributions.len > 0:
        let cHdr = r.createElement("h4")
        r.setAttribute(cHdr, "class", "ct-ext-contrib-hdr")
        r.appendChild(cHdr, r.createTextNode("Contributed Surfaces"))
        r.appendChild(tabBody, cHdr)
        let ul = r.createElement("ul")
        r.setAttribute(ul, "class", "ct-ext-contrib-list")
        for c in d.contributions:
          let li = r.createElement("li")
          r.appendChild(li, r.createTextNode(c))
          r.appendChild(ul, li)
        r.appendChild(tabBody, ul)

    of edtPermissions:
      if d.sha256.len > 0:
        let dig = r.createElement("div")
        r.setAttribute(dig, "class", "ct-ext-digest-box")
        r.setAttribute(dig, "data-testid", "ext-sha256")
        r.appendChild(dig, r.createTextNode("SHA-256: " & d.sha256))
        r.appendChild(tabBody, dig)
      if d.permissions.len == 0:
        let noPerm = r.createElement("div")
        r.appendChild(noPerm, r.createTextNode("This extension requests no privileged capabilities."))
        r.appendChild(tabBody, noPerm)
      else:
        for perm in d.permissions:
          let row = r.createElement("div")
          r.setAttribute(row, "class", "ct-ext-perm-row")
          r.setAttribute(row, "data-testid", "ext-perm-" & perm.capability)
          let pLabel = r.createElement("div")
          if not d.installed:
            r.appendChild(pLabel, r.createTextNode(
              perm.capability & " [" & perm.riskLevel & "] — " & perm.description
            ))
            r.appendChild(row, pLabel)
            let reqPill = r.createElement("span")
            r.setAttribute(reqPill, "class", "ct-ext-perm-pill")
            r.setAttribute(reqPill, "data-testid", "ext-perm-state-" & perm.capability)
            r.appendChild(reqPill, r.createTextNode("Requested on install"))
            r.appendChild(row, reqPill)
          else:
            r.appendChild(pLabel, r.createTextNode(
              perm.capability & " [" & perm.riskLevel & "] — " & perm.description &
              " (status: " & perm.grantState & ")"
            ))
            r.appendChild(row, pLabel)
            let gBtn = r.createElement("button")
            r.setAttribute(gBtn, "class", "ct-button-sm-secondary")
            r.setAttribute(gBtn, "data-testid", "ext-perm-toggle-" & perm.capability)
            let willGrant = perm.grantState != "granted"
            r.appendChild(gBtn, r.createTextNode(if willGrant: "Grant" else: "Revoke"))
            r.addEventListener(gBtn, "click", makeCapabilityGrantHandler(vm, capturedId, perm.capability, willGrant))
            r.appendChild(row, gBtn)
          r.appendChild(tabBody, row)

    of edtVersions:
      for v in d.versions:
        let vRow = r.createElement("div")
        r.setAttribute(vRow, "class", "ct-ext-version-row")
        let vText = r.createElement("div")
        let shaShort = if v.sha256.len >= 16: v.sha256[0 .. 15] & "..." else: v.sha256
        r.appendChild(vText, r.createTextNode(
          "v" & v.version & " (" & v.publishedAt & ") — sha256: " & shaShort &
          (if v.changelog.len > 0: " — " & v.changelog else: "")
        ))
        r.appendChild(vRow, vText)

        let ivBtn = r.createElement("button")
        r.setAttribute(ivBtn, "class", "ct-button-sm-secondary")
        r.appendChild(ivBtn, r.createTextNode("Install v" & v.version))
        r.addEventListener(ivBtn, "click", makeInstallVersionHandler(vm, capturedId, v.version))
        r.appendChild(vRow, ivBtn)
        r.appendChild(tabBody, vRow)

    r.appendChild(detailPane, tabBody)

  r.appendChild(body, detailPane)
  r.appendChild(root, body)
  root
