## codetracer/docs/book-isonim -- client JS mount entry.
##
## Progressive enhancement over SSR/SSG HTML:
##   * live theme toggle (`#docs-theme-toggle`),
##   * live client-side search (`#docs-search-input`),
##   * click-to-collapse sidebar sections & subsections (`.docs-nav-section-title`).

when not defined(js):
  {.error: "main.nim requires the JS backend: nim js -o:app.js src/main.nim".}

import std/[os, tables]
import isonim/web/dom_api
import isonim/web/web_renderer
import core/content
import core/content_embed
import core/routes
import core/search_vm
import core/theme_vm
import components/search_view
import components/theme_toggle

const embeddedContent = embedContentDir(currentSourcePath().parentDir() / "../content")

proc loadEmbeddedContentEntry(contentPath: string): ContentEntry =
  parseContentEntry(embeddedContent[contentPath], contentPath)

proc siteSearchIndex(): SearchIndex =
  var entries: seq[ContentEntry] = @[]
  for contentPath, raw in embeddedContent:
    let entry = parseContentEntry(raw, contentPath)
    if not entry.front.draft:
      entries.add entry
  sortContentEntries(entries)
  result = buildSearchIndex(buildManifestFromEntries(entries), loadEmbeddedContentEntry)
  result.entries.add @[
    SearchEntry(
      routePath: "/reference/cli",
      title: "CLI Reference",
      section: "reference",
      summary: "Interactive command, flag, environment variable, and exit-code reference for the CodeTracer ct CLI.",
      headings: @["ct record", "ct replay", "ct run", "ct review", "ct test", "ct trace", "ct upload"],
      aliases: @["/reference/ct_cli"],
    ),
    SearchEntry(
      routePath: "/reference/mcp",
      title: "MCP & JSON-RPC Reference",
      section: "reference",
      summary: "Interactive schema reference for the 15 stdio JSON-RPC 2.0 MCP tools in session-manager trace mcp.",
      headings: @["get_recording_digest", "get_failure_path", "get_value_origin", "exec_script", "materialize_session"],
      aliases: @["/reference/mcp_tools"],
    ),
    SearchEntry(
      routePath: "/reference/api",
      title: "REST API Reference",
      section: "reference",
      summary: "OpenAPI 3.1 reference for the LiveDiff Cloud REST API endpoints, authentication, caching, and response schemas.",
      headings: @["/annotations", "/trace-query", "/manifest", "/symbols", "/coverage", "/flow", "/calltrace"],
      aliases: @["/reference/livediff_api"],
    ),
    SearchEntry(
      routePath: "/reference/sdk",
      title: "Python SDK Reference",
      section: "reference",
      summary: "Symbol, signature, and type reference for the codetracer Python Trace Query SDK.",
      headings: @["open_trace", "Trace", "OriginChain", "ValueTrace", "Location", "Variable"],
      aliases: @["/reference/trace_format"],
    ),
  ]

proc getInputValue(e: Element): cstring {.importcpp: "#.value".}
proc eventKey(e: Event): cstring {.importcpp: "#.key".}
proc elemIsNil(e: Element): bool {.importcpp: "(function(x){return x==null||x==undefined;})(#)".}
proc navigateTo(path: cstring) {.importcpp:
  "(typeof window !== 'undefined' && window.location) && (window.location.href = #)".}
proc documentElement(d: Document): Element {.importcpp: "#.documentElement".}
proc localStorageGetItem(key: cstring): cstring {.importcpp:
  "(function(){try{var v=localStorage.getItem(#);return (v===null||v===undefined)?'':v;}catch(e){return '';}})()".}
proc localStorageSetItem(key, value: cstring) {.importcpp:
  "(function(){try{localStorage.setItem(#, #);}catch(e){}})()".}
proc prefersDarkColorScheme(): bool {.importcpp:
  "(typeof window !== 'undefined' && window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches === true)".}

proc wireSearch(r: WebRenderer; index: SearchIndex) =
  let inputEl = getElementById(document, cstring(searchInputId))
  if elemIsNil(inputEl): return
  let wrapperEl = getElementById(document, cstring(searchResultsWrapperId))
  if elemIsNil(wrapperEl): return

  var vm = newSearchViewModel()

  proc rerenderResults() =
    r.clearChildren(wrapperEl)
    r.appendChild(wrapperEl, renderSearchResultsContent[WebRenderer, Node](r, vm))

  proc onInput(ev: Event) =
    vm = setQuery(vm, index, $getInputValue(inputEl))
    rerenderResults()

  proc onKeydown(ev: Event) =
    case $eventKey(ev)
    of "ArrowDown":
      vm = moveCursor(vm, 1); rerenderResults()
    of "ArrowUp":
      vm = moveCursor(vm, -1); rerenderResults()
    of "Enter":
      let selected = selectedResult(vm)
      if selected.routePath.len > 0: navigateTo(cstring(selected.routePath))
    else: discard

  r.addEventListener(inputEl, "input", onInput)
  r.addEventListener(inputEl, "keydown", onKeydown)

proc setTextContent(e: Element; s: cstring) {.importcpp: "(#.textContent = #)".}

proc wireThemeToggle(r: WebRenderer) =
  let btn = getElementById(document, cstring(themeToggleId))
  if elemIsNil(btn): return
  let docEl = documentElement(document)
  var vm = newThemeViewModel($localStorageGetItem(cstring(themeStorageKey)), prefersDarkColorScheme())

  proc applyTheme() =
    let themeStr = themeToString(vm.theme)
    let otherStr = themeToString(otherTheme(vm.theme))
    setAttribute(docEl, cstring(themeAttrName), cstring(themeStr))
    localStorageSetItem(cstring(themeStorageKey), cstring(themeStr))
    setAttribute(btn, "data-theme", cstring(themeStr))
    setAttribute(btn, "aria-pressed", cstring(if vm.theme == thDark: "true" else: "false"))
    setAttribute(btn, "aria-label", cstring("Switch to " & otherStr & " theme"))
    setTextContent(btn, cstring(if vm.theme == thDark: "\xE2\x98\x80" else: "\xE2\x98\xBE"))

  applyTheme()
  proc onClick(ev: Event) =
    vm = toggle(vm)
    applyTheme()
  r.addEventListener(btn, "click", onClick)

proc wireSidebarCollapse() {.importcpp: """
(function(){
  try {
    var toggles = document.querySelectorAll('.docs-nav-section-title');
    for (var i = 0; i < toggles.length; i++) {
      (function(btn){
        btn.addEventListener('click', function(){
          var section = btn.parentNode;
          if (!section) return;
          var open = section.classList.contains('docs-nav-section-expanded');
          if (open) {
            section.classList.remove('docs-nav-section-expanded');
            btn.setAttribute('aria-expanded', 'false');
          } else {
            section.classList.add('docs-nav-section-expanded');
            btn.setAttribute('aria-expanded', 'true');
          }
        });
      })(toggles[i]);
    }
    var drawerBtn = document.querySelector('.docs-nav-drawer-toggle');
    var drawerBody = document.getElementById('docs-nav-drawer-body');
    if (drawerBtn && drawerBody) {
      drawerBtn.addEventListener('click', function(){
        var open = drawerBody.getAttribute('data-open') === 'true';
        drawerBody.setAttribute('data-open', open ? 'false' : 'true');
        drawerBtn.setAttribute('aria-expanded', open ? 'false' : 'true');
      });
    }
    var activeItem = document.querySelector('.docs-nav-item-active');
    if (activeItem && typeof activeItem.scrollIntoView === 'function') {
      activeItem.scrollIntoView({ block: 'nearest' });
    }
    var refMobileToggle = document.querySelector('.docs-ref-mobile-toggle');
    if (refMobileToggle) {
      var refNav = refMobileToggle.closest('.docs-ref-nav');
      if (refNav) {
        refMobileToggle.addEventListener('click', function(){
          var open = refNav.getAttribute('data-open') === 'true';
          refNav.setAttribute('data-open', open ? 'false' : 'true');
          refMobileToggle.setAttribute('aria-expanded', open ? 'false' : 'true');
        });
        refNav.querySelectorAll('a.docs-cli-tree-link, a.docs-rpc-nav-link, a.docs-api-nav-link, a.docs-sym-nav-link').forEach(function(link){
          link.addEventListener('click', function(){
            refNav.setAttribute('data-open', 'false');
            refMobileToggle.setAttribute('aria-expanded', 'false');
          });
        });
      }
    }
    var refSearchInputs = document.querySelectorAll('.docs-ref-search');
    refSearchInputs.forEach(function(inp){
      inp.addEventListener('input', function(){
        var q = (inp.value || '').trim().toLowerCase();
        var root = inp.closest('.docs-ref-layout') || document;
        root.querySelectorAll('.docs-cli-command, .docs-rpc-entry, .docs-api-operation, .docs-sym-entry').forEach(function(sec){
          if (!q) { sec.hidden = false; return; }
          sec.hidden = (sec.textContent || '').toLowerCase().indexOf(q) < 0;
        });
      });
    });
    document.querySelectorAll('.docs-ref-btn-copy').forEach(function(btn){
      btn.addEventListener('click', function(){
        var card = btn.closest('.docs-cli-synopsis, .docs-ref-code-card');
        var codeEl = card && card.querySelector('pre code');
        if (codeEl && navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(codeEl.textContent || '').catch(function(){});
        }
        var prev = btn.textContent;
        btn.textContent = 'Copied!';
        btn.setAttribute('data-copied', 'true');
        setTimeout(function(){
          btn.textContent = prev === 'Copied!' ? 'Copy' : prev;
          btn.setAttribute('data-copied', 'false');
        }, 1500);
      });
    });
    document.querySelectorAll('.docs-ref-segmented [role="tab"]').forEach(function(tab){
      tab.addEventListener('click', function(){
        var list = tab.closest('[role="tablist"]');
        if (!list) return;
        list.querySelectorAll('[role="tab"]').forEach(function(t){
          var active = t === tab;
          t.setAttribute('aria-selected', active ? 'true' : 'false');
          t.setAttribute('tabindex', active ? '0' : '-1');
        });
      });
    });
  } catch (e) {}
})()
""".}

when isMainModule:
  let r = WebRenderer()
  wireSearch(r, siteSearchIndex())
  wireThemeToggle(r)
  wireSidebarCollapse()
