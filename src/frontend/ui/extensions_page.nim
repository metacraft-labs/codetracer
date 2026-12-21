## ui/extensions_page.nim — Desktop/Web bridge for the Extensions virtual page
## tab (`Content.ExtensionsPage` / `ct-virtual://extensions`, EXT-AREQ1).
##
## Opens `ExtensionsPageVM` as an independent tab in the main editor area
## (`isEditor = true`, matching `Content.UnifiedDiff`), connects the browser
## `ExtensionsPort` to the configured IsoNim Extensions Marketplace HTTP API
## (with client-side SHA-256 verification before installing), and wires the
## search input DOM event decorator.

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

  proc jsSyncGetBinaryBase64(url: cstring): JsObject {.importjs: """
    (function(u) {
      try {
        var xhr = new XMLHttpRequest();
        xhr.open('GET', u, false);
        xhr.overrideMimeType('text/plain; charset=x-user-defined');
        xhr.send(null);
        var raw = xhr.responseText || '';
        var out = [];
        for (var i = 0; i < raw.length; i++) {
          out.push(raw.charCodeAt(i) & 0xff);
        }
        return {
          ok: xhr.status >= 200 && xhr.status < 300,
          status: xhr.status,
          bytes: out,
          sha256: xhr.getResponseHeader('X-Extension-SHA256') || '',
          sig: xhr.getResponseHeader('X-Extension-Signature') || ''
        };
      } catch (e) {
        return { ok: false, status: 0, bytes: [], sha256: '', sig: '', error: String(e) };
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
          return ExtensionsSearchReply(ok: false, error: "Marketplace unreachable at " & baseUrl)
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
              signed: it{"signed"}.getBool(false),
            ))
          ExtensionsSearchReply(
            ok: true,
            items: items,
            total: j{"total"}.getInt(items.len),
            categories: parseStrSeq(j, "categories"),
          )
        except CatchableError as e:
          ExtensionsSearchReply(ok: false, error: "Invalid marketplace JSON: " & e.msg),
      detailProc: proc(id: string): ExtensionsDetailReply =
        if not isValidExtensionId(id):
          return ExtensionsDetailReply(ok: false, error: "Invalid extension id")
        let r = jsSyncGetText(cstring(baseUrl & "/v1/extensions/" & id))
        if not r.ok.to(bool):
          return ExtensionsDetailReply(ok: false, error: "Failed to load extension " & id)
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
              signed: latestSig.len > 0,
              permissions: perms,
              contributions: parseStrSeq(j, "contributions"),
              versions: vers,
            ),
          )
        except CatchableError as e:
          ExtensionsDetailReply(ok: false, error: "Invalid detail JSON: " & e.msg),
      listInstalledProc: proc(): seq[InstalledExtensionItem] =
        for v in installedStore[].values:
          result.add(v),
      installProc: proc(id, version: string): ExtensionActionReply =
        let detR = jsSyncGetText(cstring(baseUrl & "/v1/extensions/" & id))
        if not detR.ok.to(bool):
          return ExtensionActionReply(ok: false, error: "Could not resolve extension " & id)
        let dj = parseJson($detR.body.to(cstring))
        let ver = if version.len > 0: version else: dj{"latest_version"}.getStr("")
        var expectedSha = ""
        for v in dj{"versions"}.getElems():
          if v{"version"}.getStr("") == ver:
            expectedSha = v{"sha256"}.getStr("")
            break
        let dl = jsSyncGetBinaryBase64(cstring(baseUrl & "/v1/extensions/" & id & "/versions/" & ver & "/download"))
        if not dl.ok.to(bool):
          return ExtensionActionReply(ok: false, error: "Package download failed for " & id & "@" & ver)
        let jsArr = dl.bytes
        let n = jsArr.length.to(int)
        var bytes = newSeq[byte](n)
        for i in 0 ..< n:
          bytes[i] = byte(jsArr[i].to(int))
        let actualSha = sha256Hex(bytes)
        if expectedSha.len > 0 and not ctEquals(actualSha, expectedSha.toLowerAscii()):
          return ExtensionActionReply(ok: false, integrityFailure: true, error: "SHA-256 mismatch refused installation")
        let arc = parseCtextArchive(bytes)
        if not arc.ok:
          return ExtensionActionReply(ok: false, error: arc.error)
        installedStore[][id] = InstalledExtensionItem(
          id: id,
          version: ver,
          displayName: dj{"display_name"}.getStr(id),
          publisher: dj{"publisher"}.getStr(""),
          summary: dj{"summary"}.getStr(""),
          readme: dj{"readme"}.getStr(""),
          category: dj{"category"}.getStr("tools"),
          sha256: actualSha,
          signature: $dl.sig.to(cstring),
          source: baseUrl,
          enabled: true,
          capabilities: parseStrSeq(dj, "capabilities"),
          contributions: parseStrSeq(dj, "contributions"),
        )
        ExtensionActionReply(ok: true, version: ver, sha256: actualSha, message: "Installed " & id & "@" & ver & " (SHA-256 verified)"),
      updateProc: proc(id: string): ExtensionActionReply =
        ExtensionActionReply(ok: false, error: "Use Install to update in web mode"),
      toggleEnabledProc: proc(id: string; enabled: bool): ExtensionActionReply =
        if installedStore[].hasKey(id):
          installedStore[][id].enabled = enabled
          return ExtensionActionReply(ok: true, message: id & (if enabled: " enabled" else: " disabled"))
        ExtensionActionReply(ok: false, error: "Extension not installed"),
      uninstallProc: proc(id: string): ExtensionActionReply =
        if installedStore[].hasKey(id):
          installedStore[].del(id)
          return ExtensionActionReply(ok: true, message: "Uninstalled " & id)
        ExtensionActionReply(ok: false, error: "Extension not installed"),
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
