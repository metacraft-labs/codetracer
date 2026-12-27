## ui/extensions_page.nim — Desktop/Web bridge for the Extensions virtual page
## tab (`Content.ExtensionsPage` / `ct-virtual://extensions`, EXT-AREQ1).
##
## Opens `ExtensionsPageVM` as an independent tab in the main editor area
## (`isEditor = true`, matching `Content.UnifiedDiff`), connects the browser
## `ExtensionsPort` to the configured IsoNim Extensions Marketplace HTTP API
## for browsing, and wires the search input DOM event decorator.
##
## Installing is refused in this browser build: marketplace packages are
## admitted only after Ed25519 signature verification against pinned keys,
## which the native client (`ct extensions install`, desktop host) performs.

import
  std/[json, options, strutils, tables],
  ui_imports,
  ../[ types, utils, communication ],
  ../../common/extension_archive

import isonim/core/[signals, computation, owner]

when defined(js):
  import std/[dom, jsffi]
  import isonim/web/dom_api as isonim_dom
  import isonim/web/web_renderer

import ../viewmodel/session_vm
import ../viewmodel/viewmodels/extensions_page_vm
import ../viewmodel/views/isonim_extensions_page_view
import ./panel_host

method register*(self: ExtensionsPageComponent, api: MediatorWithSubscribers) =
  self.api = api

proc registerExtensionsPageComponent*(component: ExtensionsPageComponent,
                                      api: MediatorWithSubscribers) {.exportc.} =
  component.register(api)

when defined(js):
  proc jsResolveMarketplaceUrl(): cstring {.importjs: """
    (function() {
      if (typeof window !== 'undefined') {
        if (window.__CT_MARKETPLACE_URL__) return String(window.__CT_MARKETPLACE_URL__);
        try {
          var p = new URLSearchParams(window.location.search).get('marketplaceUrl');
          if (p) return p;
          var saved = window.localStorage && window.localStorage.getItem('ct.marketplace_url');
          if (saved) return saved;
        } catch (_) {}
      }
      return 'https://marketplace.codetracer.com';
    })()
  """.}

  proc jsLogWarn(msg: cstring) {.importjs: "console.warn(#)".}

  proc logExtensionsError(what: string) =
    ## The technical side of a page message (D-128): the address, the HTTP
    ## status, the parser's words. The page itself shows plain words.
    jsLogWarn(cstring("[extensions] " & what))

  proc jsSyncGetText(url: cstring): JsObject {.importjs: """
    (function(u) {
      try {
        var xhr = new XMLHttpRequest();
        xhr.open('GET', u, false);
        xhr.setRequestHeader('Accept', 'application/json');
        xhr.send(null);
        return { ok: xhr.status >= 200 && xhr.status < 300, status: xhr.status, body: xhr.responseText || '' };
      } catch (e) {
        return { ok: false, status: 0, body: String(e) };
      }
    })(#)
  """.}

  proc jsBindSearchInput(host: isonim_dom.Element; onInput: proc(val: cstring)) {.importjs: """
    (function(el, cb) {
      if (!el || !el.querySelector) return;
      var inp = el.querySelector('.ct-ext-search-input');
      if (!inp || inp.__ctExtBound) return;
      inp.__ctExtBound = true;
      inp.addEventListener('input', function(e) {
        cb(e.target.value || '');
      });
    })(#, #)
  """.}

  # The page's look is `styles/components/extensions_page.styl`, built on the
  # design system's tokens and shared pieces like every other panel. It used to
  # inject its own stylesheet from here (navy Tailwind greys, system font, px).

  proc createWebExtensionsPort*(marketplaceUrl = ""): ExtensionsPort =
    let baseUrl = (if marketplaceUrl.len > 0: marketplaceUrl else: $jsResolveMarketplaceUrl()).strip(leading = false, chars = {'/'})
    var installedStore = new Table[string, InstalledExtensionItem]
    installedStore[] = initTable[string, InstalledExtensionItem]()
    var grantStore = new Table[string, string]
    grantStore[] = initTable[string, string]()

    proc parseStrSeq(n: JsonNode; k: string): seq[string] =
      let a = n{k}
      if not a.isNil and a.kind == JArray:
        for e in a:
          if e.kind == JString: result.add(e.getStr())

    ExtensionsPort(
      marketplaceUrl: baseUrl,
      searchProc: proc(query, category, sort: string): ExtensionsSearchReply =
        var qs = "?page=1&limit=50"
        if query.len > 0: qs.add("&q=" & query)
        if category.len > 0 and category != "all": qs.add("&category=" & category)
        if sort.len > 0: qs.add("&sort=" & sort)
        let r = jsSyncGetText(cstring(baseUrl & "/v1/extensions/search" & qs))
        if not r.ok.to(bool):
          logExtensionsError("marketplace unreachable at " & baseUrl & " (status " & $r.status.to(int) & ")")
          return ExtensionsSearchReply(ok: false, error: MsgMarketplaceUnreachable)
        try:
          let j = parseJson($r.body.to(cstring))
          var items: seq[ExtensionCardItem] = @[]
          for it in j{"items"}.getElems():
            items.add(ExtensionCardItem(
              id: it{"id"}.getStr(""),
              displayName: it{"display_name"}.getStr(it{"id"}.getStr("")),
              publisher: it{"publisher"}.getStr(""),
              verifiedPublisher: it{"verified_publisher"}.getBool(false),
              summary: it{"summary"}.getStr(""),
              category: it{"category"}.getStr("tools"),
              tags: parseStrSeq(it, "tags"),
              latestVersion: it{"latest_version"}.getStr(""),
              downloads: it{"downloads"}.getInt(0),
              updatedAt: it{"updated_at"}.getStr(""),
              license: it{"license"}.getStr(""),
              capabilities: parseStrSeq(it, "capabilities"),
              iconColor: it{"icon_color"}.getStr("#4f8ef7"),
              sha256: it{"sha256"}.getStr(""),
              signed: false, # not verified in the browser build
            ))
          ExtensionsSearchReply(
            ok: true,
            items: items,
            total: j{"total"}.getInt(items.len),
            categories: parseStrSeq(j, "categories"),
          )
        except CatchableError as e:
          logExtensionsError("invalid marketplace search reply from " & baseUrl & ": " & e.msg)
          ExtensionsSearchReply(ok: false, error: MsgMarketplaceUnreadable),
      detailProc: proc(id: string): ExtensionsDetailReply =
        if not isValidExtensionId(id):
          logExtensionsError("invalid extension id '" & id & "'")
          return ExtensionsDetailReply(ok: false, error: MsgDetailUnavailable)
        let r = jsSyncGetText(cstring(baseUrl & "/v1/extensions/" & id))
        if not r.ok.to(bool):
          logExtensionsError("could not load extension " & id & " from " & baseUrl & " (status " & $r.status.to(int) & ")")
          return ExtensionsDetailReply(ok: false, error: MsgDetailUnavailable)
        try:
          let j = parseJson($r.body.to(cstring))
          var vers: seq[ExtensionVersionRow] = @[]
          var latestSha = ""
          var latestSig = ""
          let latestVer = j{"latest_version"}.getStr("")
          for v in j{"versions"}.getElems():
            let vr = ExtensionVersionRow(
              version: v{"version"}.getStr(""),
              sha256: v{"sha256"}.getStr(""),
              sizeBytes: v{"size_bytes"}.getInt(0),
              signature: v{"signature"}.getStr(""),
              publishedAt: v{"published_at"}.getStr(""),
              minCoreVersion: v{"min_core_version"}.getStr("0.1.0"),
              changelog: v{"changelog"}.getStr(""),
              downloadUrl: v{"download_url"}.getStr(""),
            )
            if vr.version == latestVer:
              latestSha = vr.sha256
              latestSig = vr.signature
            vers.add(vr)
          var perms: seq[ExtensionPermissionItem] = @[]
          for cap in parseStrSeq(j, "capabilities"):
            perms.add(describePermission(cap, grantStore[].getOrDefault(id & ":" & cap, "undecided")))
          ExtensionsDetailReply(
            ok: true,
            detail: ExtensionDetailItem(
              id: j{"id"}.getStr(id),
              displayName: j{"display_name"}.getStr(id),
              publisher: j{"publisher"}.getStr(""),
              verifiedPublisher: j{"verified_publisher"}.getBool(false),
              summary: j{"summary"}.getStr(""),
              readme: j{"readme"}.getStr(""),
              category: j{"category"}.getStr("tools"),
              tags: parseStrSeq(j, "tags"),
              homepage: j{"homepage"}.getStr(""),
              repository: j{"repository"}.getStr(""),
              license: j{"license"}.getStr(""),
              downloads: j{"downloads"}.getInt(0),
              updatedAt: j{"updated_at"}.getStr(""),
              latestVersion: latestVer,
              iconColor: j{"icon_color"}.getStr("#4f8ef7"),
              sha256: latestSha,
              signature: latestSig,
              # The browser build does not verify signatures, so it never
              # claims a package is signed-and-verified.
              signed: false,
              permissions: perms,
              contributions: parseStrSeq(j, "contributions"),
              versions: vers,
            ),
          )
        except CatchableError as e:
          logExtensionsError("invalid detail reply for " & id & ": " & e.msg)
          ExtensionsDetailReply(ok: false, error: MsgDetailUnavailable),
      listInstalledProc: proc(): seq[InstalledExtensionItem] =
        for v in installedStore[].values:
          result.add(v),
      installProc: proc(id, version: string): ExtensionActionReply =
        ExtensionActionReply(
          ok: false,
          integrityFailure: true,
          # Package signatures are verified only by the native client, so
          # this page sends the user to the terminal (D-128: plain words).
          error: "Install from the terminal: ct extensions install " & id,
        ),
      updateProc: proc(id: string): ExtensionActionReply =
        ExtensionActionReply(ok: false, error: "Update from the terminal: ct extensions update " & id),
      toggleEnabledProc: proc(id: string; enabled: bool): ExtensionActionReply =
        if installedStore[].hasKey(id):
          installedStore[][id].enabled = enabled
          return ExtensionActionReply(ok: true, message: id & (if enabled: " enabled" else: " disabled"))
        ExtensionActionReply(ok: false, error: MsgNotInstalled),
      uninstallProc: proc(id: string): ExtensionActionReply =
        if installedStore[].hasKey(id):
          installedStore[].del(id)
          return ExtensionActionReply(ok: true, message: "Uninstalled " & id)
        ExtensionActionReply(ok: false, error: MsgNotInstalled),
      setCapabilityGrantProc: proc(id, cap: string; grant: bool): ExtensionActionReply =
        grantStore[][id & ":" & cap] = if grant: "granted" else: "revoked"
        ExtensionActionReply(ok: true),
      capabilityStatesProc: proc(id: string; caps: seq[string]): seq[ExtensionPermissionItem] =
        for cap in caps:
          result.add(describePermission(cap, grantStore[].getOrDefault(id & ":" & cap, "undecided"))),
    )

  setPanelDecorator(Content.ExtensionsPage, proc(host: isonim_dom.Element; session: SessionViewModel) =
    if session.isNil or session.extensionsPageVM.isNil:
      return
    let vm = session.extensionsPageVM
    if vm.port.isNil:
      vm.setPort(createWebExtensionsPort())
      vm.refreshCatalog()
    jsBindSearchInput(host, proc(val: cstring) =
      vm.setSearchQuery($val)
    )
  )

  proc openExtensionsVirtualTab*(data: Data) =
    ## Opens the Extensions virtual page as a tab inside the main editor area
    ## (`ct-virtual://extensions`), matching `Content.UnifiedDiff`.
    let session = panelSession()
    if not session.isNil and not session.extensionsPageVM.isNil:
      if session.extensionsPageVM.port.isNil:
        session.extensionsPageVM.setPort(createWebExtensionsPort())
      session.extensionsPageVM.openExtensionsPage()
    data.openLayoutTab(
      Content.ExtensionsPage,
      isEditor = true,
      path = cstring(ExtensionsVirtualTabUri),
    )
else:
  proc openExtensionsVirtualTab*(data: Data) =
    discard
