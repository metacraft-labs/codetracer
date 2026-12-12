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
  buildSearchIndex(buildManifestFromEntries(entries), loadEmbeddedContentEntry)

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
  } catch (e) {}
})()
""".}

when isMainModule:
  let r = WebRenderer()
  wireSearch(r, siteSearchIndex())
  wireThemeToggle(r)
  wireSidebarCollapse()
