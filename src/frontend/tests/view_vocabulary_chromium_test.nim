## view_vocabulary_chromium_test.nim — PLAT-3's web arm, in a real browser.
##
## PLAT-3's first integration test asks that "one view written once in the
## vocabulary renders and behaves equivalently on the terminal and the web".
## `src/frontend/tui/tests/test_view_vocabulary_cross_medium.nim` measures that
## on isonim-tui's widgets and on isonim's in-memory DOM, and PLAT-3's status
## recorded the bound on it: *"the web arm runs against `MockRenderer`, not a
## browser"*. This suite is the browser.
##
## ## WHAT IS REAL HERE
##
##   * THE DOCUMENT. The view is rendered by `web_binding` instantiated at
##     `[WebRenderer, Element]` — isonim's live-DOM renderer — into a page in
##     headless Chromium (`src/frontend/tests/chromium-run.mjs`, the
##     `renderer-chromium` lane).
##   * THE KEYS. Every key is pressed by Playwright's `keyboard.press`, which
##     Chromium receives through its own input pipeline as a TRUSTED event:
##     the browser decides which element it reaches (whatever holds focus),
##     runs its own default actions unless a handler prevents them, and makes
##     inert whatever a modal dialog has made inert. Nothing in this file
##     constructs a `KeyboardEvent`.
##   * THE READ-BACK. State is read off the live elements — the `data-*`
##     projection `readWebFacts` walks, and, separately, the DOM's OWN
##     properties (`.checked`, `.open`, `.selectedIndex`, `.value`,
##     `.selectionStart`, `:modal`, `.hidden`), which are the browser's
##     reading of the markup rather than this repository's.
##
## ## THE COMPARISONS, AND WHY THE TERMINAL IS NOT IN THIS PROCESS
##
## The scripted cases and their expected values are
## `frontend/view_vocabulary/cross_medium_script` — the same data the terminal
## suite holds isonim-tui's widgets to. This suite holds Chromium to the same
## expected values, and after EVERY key compares Chromium's whole fact set
## with the same binding running on isonim's in-memory DOM in this page. The
## terminal cannot be linked into a browser page (isonim-tui needs a pty and
## tree-sitter); meeting the same expectations, step for step, is the
## comparison that survives the process boundary.
##
## And after every key, `keysHandled` must have grown exactly when the
## in-memory twin says the vocabulary consumed the key: a state change the
## binding's handler did not make would mean the BROWSER changed the control
## on its own, behind the model's back.
##
## ## NO MOCKS
##
## `isonim.testing.mock_dom.MockRenderer` is the comparison twin, and it is
## not a mock in the policy's sense: it is one of the four renderer backends
## isonim ships and satisfies the same `checkRendererBackend` conformance proof
## `WebRenderer` does (see `test_view_vocabulary_cross_medium.nim`'s header).
## Nothing else here stands in for anything: the browser, the input pipeline
## and the DOM are Chromium's.
##
## ## COUNTED ASSERTIONS (Verification-Harness-Traps §4c)
##
## `std/unittest` cannot `await`, and a `check` inside a proc sets the global
## status rather than the test's (the trap `test_view_vocabulary_cross_medium`
## records). So this file counts its own: `ck` tallies, each case prints
## `[OK]` or `[FAILED]`, and the tally is compared with a number written from
## a run.

import std/[asyncjs, json, strutils, tables, unicode]

import isonim/web/dom_api
import isonim/web/web_renderer
import isonim/testing/mock_dom

import ../../common/view_vocabulary
import ../view_vocabulary/cross_medium_script
import ../view_vocabulary/web_binding as wbind
import ../ui/script_link_guard
from ../viewmodel/plugin_host/protocol as pluginWire import nil
import ../view_vocabulary/graphemes

# ---------------------------------------------------------------------------
# The page's side of the runner
# ---------------------------------------------------------------------------

proc ctPress(selector, key: cstring): Future[void] {.importjs:
  "window.ctPress(#, #)".}
proc ctClick(selector, button: cstring): Future[void] {.importjs:
  "window.ctClick(#, #)".}
proc ctKey(kind, key: cstring): Future[void] {.importjs:
  "window.ctKey(#, #)".}
proc ctFinish(code: int) {.importjs: "window.ctFinish(#)".}

proc body(): Element {.importjs: "(document.body)".}
proc qsa(sel: cstring): seq[Element] {.importjs:
  "Array.from(document.querySelectorAll(#))".}
proc qs(sel: cstring): Element {.importjs: "document.querySelector(#)".}
proc activeEl(): Element {.importjs: "(document.activeElement)".}
proc attr(e: Element; name: cstring): cstring {.importjs:
  "(#.getAttribute(#) ?? '')".}
proc hasAttr(e: Element; name: cstring): bool {.importjs: "#.hasAttribute(#)".}
proc propBool(e: Element; name: cstring): bool {.importjs: "(!!#[#])".}
proc propNum(e: Element; name: cstring): float {.importjs: "Number(#[#])".}
proc propStr(e: Element; name: cstring): cstring {.importjs: "String(#[#])".}
proc matchesSel(e: Element; sel: cstring): bool {.importjs: "#.matches(#)".}
proc insideDialog(e: Element): bool {.importjs:
  "((e) => e != null && e.closest('dialog') != null)(#)".}
proc setHtml(e: Element; html: cstring) {.importjs: "#.innerHTML = #".}
proc newDiv(): Element {.importjs: "(document.createElement('div'))".}
proc appendEl(p, c: Element) {.importjs: "#.appendChild(#)".}
proc removeEl(e: Element) {.importjs: "#.remove()".}
proc showModalEl(e: Element) {.importjs: "#.showModal()".}
proc macPlatform(): bool {.importjs: "(/^Mac/.test(navigator.platform))".}
  ## Whether the browser runs on macOS, read from the PAGE rather than from
  ## the runner: what decides a native element's key handling is the platform
  ## the browser was built for. Headless Chromium on macOS answers `MacIntel`
  ## on arm64 too.
  ## https://html.spec.whatwg.org/multipage/system-state.html#dom-navigator-platform
proc blurEl(e: Element) {.importjs: "#.blur()".}
proc setSelectedIndex(e: Element; i: int) {.importjs: "#.selectedIndex = #".}
proc preventAllKeys(e: Element) {.importjs:
  "#.addEventListener('keydown', (ev) => ev.preventDefault())".}
proc countClicks(e: Element) {.importjs:
  "((el) => { el.__clicks = 0; el.addEventListener('click', () => el.__clicks++); })(#)".}
proc setValue(e: Element; v: cstring) {.importjs: "#.value = #".}
proc setCaret(e: Element; at: int) {.importjs:
  "((el, n) => el.setSelectionRange(n, n))(#, #)".}
proc isTrustedLast(): bool {.importjs: "(window.__ctLastKeyTrusted === true)".}
proc installTrustProbe() {.importjs:
  "(document.addEventListener('keydown', function(e){ window.__ctLastKeyTrusted = e.isTrusted; }, true))".}

# ---------------------------------------------------------------------------
# Counting
# ---------------------------------------------------------------------------

var checks = 0
var caseFailed = false
var failedCases = 0
var passedCases = 0

template ck(cond: untyped; detail: string = "") =
  inc checks
  if not (cond):
    caseFailed = true
    echo "    Check failed: " & astToStr(cond) &
      (if detail.len > 0: "  -- " & detail else: "")

proc beginCase() = caseFailed = false

proc endCase(name: string) =
  if caseFailed:
    inc failedCases
    echo "  [FAILED] " & name
  else:
    inc passedCases
    echo "  [OK] " & name

const
  ExpectedChecksMac = 643
  ExpectedChecksElsewhere = 632
  ## Written from a run. See the end of `main`. Two numbers because the
  ## closed-`<select>` group of "what the browser does on its own" asserts
  ## each platform's own facts: 17 checks on macOS, 6 elsewhere.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

type
  Chrome = WebBinding[WebRenderer, Element]
  Twin = WebBinding[MockRenderer, MockNode]

proc selectorFor(id: string): cstring =
  cstring("[data-view-id=\"" & id & "\"]")

func playwrightKey(k: Key; ch: string): cstring =
  ## Playwright's name for a key. The DOM spells Space `" "`; Playwright
  ## names it `"Space"` and delivers `key: " "`.
  case k
  of kSpace: cstring"Space"
  of kChar: cstring(ch)
  else: cstring(domKeyName(k))

proc factTable(fs: seq[StateFact]): Table[string, string] =
  for f in fs: result[f.id & "." & f.field] = f.value

proc diff(a, b: Table[string, string]): seq[string] =
  for k, v in a:
    let o = b.getOrDefault(k, "<absent>")
    if o != v: result.add k & ": chromium=" & v & " twin=" & o
  for k, v in b:
    if k notin a: result.add k & ": chromium=<absent> twin=" & v

var host: Element = nil

proc freshHost(): Element =
  if not host.isNil: removeEl(host)
  host = newDiv()
  appendEl(body(), host)
  host

proc mountFresh(): (Chrome, Twin) =
  let c = renderWeb[WebRenderer, Element](WebRenderer(), settingsPanel())
  mountWeb(c, freshHost())
  let t = renderWeb[MockRenderer, MockNode](MockRenderer(), settingsPanel())
  (c, t)

proc caretUnits(e: Element): int =
  ## Where the BROWSER's caret must be, in its own unit (UTF-16 code units),
  ## for the model's `data-cursor` (grapheme clusters) on `data-text`.
  let text = $attr(e, "data-text")
  let bounds = graphemeBoundaries(text)
  let c = parseInt($attr(e, "data-cursor"))
  if c < 0 or c >= bounds.len: return -1
  for ru in runes(text[0 ..< bounds[c]]):
    result += (if int32(ru) > 0xFFFF: 2 else: 1)

proc nativeMismatches(): seq[string] =
  ## Every place where the BROWSER's reading of an element disagrees with the
  ## `data-*` state the binding stamped on it. Empty is the only good answer.
  for e in qsa("input[type=checkbox][data-view-id]"):
    if propBool(e, "checked") != ($attr(e, "data-checked") == "true"):
      result.add $attr(e, "data-view-id") & ": .checked"
  for e in qsa("details[data-view-id]"):
    if propBool(e, "open") != ($attr(e, "data-expanded") == "true"):
      result.add $attr(e, "data-view-id") & ": details.open"
  for e in qsa("select[data-view-id]"):
    if int(propNum(e, "selectedIndex")) != parseInt($attr(e, "data-selected")):
      result.add $attr(e, "data-view-id") & ": .selectedIndex"
    # The entry's `open` is the binding's, never the browser's own popup:
    # on macOS a closed `<select>` OPENS its popup on Up / Down instead of
    # committing, so without the guard the selection stays right and this is
    # the only reading that shows the browser acting behind the model.
    if matchesSel(e, ":open"):
      result.add $attr(e, "data-view-id") & ": select:open"
  for e in qsa("dialog[data-view-id]"):
    let open = $attr(e, "data-open") == "true"
    if propBool(e, "open") != open:
      result.add $attr(e, "data-view-id") & ": dialog.open"
    if matchesSel(e, ":modal") != open:
      result.add $attr(e, "data-view-id") & ": :modal"
  for e in qsa("progress[data-view-id]"):
    let p = parseInt($attr(e, "data-progress"))
    if p == ProgressIndeterminate:
      if propNum(e, "position") != -1.0:
        result.add $attr(e, "data-view-id") & ": progress.position"
    elif int(propNum(e, "value")) != p:
      result.add $attr(e, "data-view-id") & ": progress.value"
  for e in qsa("input[type=text][data-view-id]"):
    if $propStr(e, "value") != $attr(e, "data-text"):
      result.add $attr(e, "data-view-id") & ": input.value"
    if activeEl() == e and
       int(propNum(e, "selectionStart")) != caretUnits(e):
      result.add $attr(e, "data-view-id") & ": input.selectionStart"
  for e in qsa("[data-view-kind=Menu]"):
    if propBool(e, "hidden") != ($attr(e, "data-open") != "true"):
      result.add $attr(e, "data-view-id") & ": menu.hidden"

# ---------------------------------------------------------------------------
# The cases
# ---------------------------------------------------------------------------

proc caseRendersIntoADocument() {.async.} =
  beginCase()
  let (c, t) = mountFresh()
  # THE POSITIVE CONTROL: it rendered, into THIS document.
  ck qsa("[data-view-id]").len == 19
  ck not qs("[data-view-id=\"panel\"]").isNil
  let cf = factTable(readWebFacts(c))
  let tf = factTable(readWebFacts(t))
  ck cf.len == 29, $cf.len
  ck diff(cf, tf).len == 0, $diff(cf, tf)
  let nm = nativeMismatches()
  ck nm.len == 0, $nm
  # The open Modal is shown MODALLY, which only a document can do.
  ck matchesSel(qs("[data-view-id=\"dlg\"]"), ":modal")
  # Markdown: rendered as blocks, read back off the elements.
  let outline = webMarkdownOutline(c, "doc")
  ck outline.len == 23, $outline
  ck outline == webMarkdownOutline(t, "doc")
  ck "h1 Title" in outline
  ck "p Some [b:bold] text and [c:code]." in outline
  ck "code nim|echo 1" in outline
  ck qsa("[data-view-id=\"doc\"] h1").len == 1
  ck qsa("[data-view-id=\"doc\"] blockquote").len == 1
  ck qsa("[data-view-id=\"doc\"] ol > li").len == 2
  endCase("the binding renders into a real document, and the browser reads it the same way")

proc caseScript(sc: ScriptCase): Future[void] {.async.} =
  beginCase()
  let (c, t) = mountFresh()
  var handledHere = 0
  for st in sc.steps:
    case st.kind
    of skKey, skKeyHere:
      let before = c.keysHandled
      let sel = if st.kind == skKey: selectorFor(st.id) else: cstring""
      await ctPress(sel, playwrightKey(st.key, st.ch))
      ck isTrustedLast(), "the key Chromium delivered was not trusted"
      let twin = t.sendKey(st.id, st.key, st.ch)
      let grew = c.keysHandled - before
      # The browser's key reached the binding's handler EXACTLY when the
      # vocabulary consumed it — never more (a double delivery), never less
      # (the browser, or a lost focus, swallowed it).
      ck grew == (if twin.handled: 1 else: 0),
        sc.name & ": " & st.id & " " & $st.key & " handled twin=" &
        $twin.handled & " chromium grew by " & $grew
      if twin.handled: inc handledHere
      let d = diff(factTable(readWebFacts(c)), factTable(readWebFacts(t)))
      ck d.len == 0, sc.name & " after " & st.id & " " & $st.key & ": " & $d
      let nm = nativeMismatches()
      ck nm.len == 0, sc.name & " after " & st.id & " " & $st.key & ": " & $nm
      if st.kind == skKeyHere:
        # Focus stayed where the reader left it across the re-render.
        ck $attr(activeEl(), "data-view-id") == st.id
    of skExpect:
      let v = factTable(readWebFacts(c)).getOrDefault(st.fact, "<absent>")
      ck v == st.value, sc.name & ": " & st.fact & " = " & v &
        ", expected " & st.value
  ck handledHere > 0
  endCase("scripted: " & sc.name)

proc caseModalExclusivity() {.async.} =
  ## An open Modal takes input until dismissed — supplied by `showModal()`,
  ## measured with keys the browser routes.
  beginCase()
  let (c, _) = mountFresh()
  ck matchesSel(qs("[data-view-id=\"dlg\"]"), ":modal")
  # Aim a key at the checkbox OUTSIDE the dialog. The browser will not move
  # focus into an inert element, so the key lands inside the dialog, and the
  # checkbox is untouched.
  await ctPress(selectorFor("wrap"), "Space")
  ck $attr(qs("[data-view-id=\"wrap\"]"), "data-checked") == "false"
  ck insideDialog(activeEl()), "focus left the modal dialog"
  # Dismiss, and the same key now reaches the checkbox.
  await ctPress(selectorFor("dlg"), "Escape")
  ck $attr(qs("[data-view-id=\"dlg\"]"), "data-open") == "false"
  ck not matchesSel(qs("[data-view-id=\"dlg\"]"), ":modal")
  await ctPress(selectorFor("wrap"), "Space")
  ck $attr(qs("[data-view-id=\"wrap\"]"), "data-checked") == "true"
  ck propBool(qs("[data-view-id=\"wrap\"]"), "checked")
  ck c.keysHandled == 2
  endCase("an open Modal takes input until it is dismissed (showModal, inert page)")

proc caseNativeSemantics() {.async.} =
  ## WHAT THE BROWSER DOES ON ITS OWN, with no binding and no handler: bare
  ## HTML elements, trusted keys. `mappings.webMapping`'s notes cite these
  ## as their evidence, and `web_binding.nativeDefaultChangesState` is built
  ## from the last two groups. They are facts about Chromium ON THE PLATFORM
  ## IT RUNS ON — a closed `<select>` follows the platform's convention, so
  ## that group asserts per platform; if a release changes one, this case
  ## goes red and the note it supports is the thing to re-read.
  beginCase()
  let h = freshHost()
  setHtml(h, "<input type=checkbox id=ncb><button id=nbt>b</button>" &
    "<select id=nsel><option>a<option>b<option>c</select>" &
    "<details id=ndet><summary id=nsum>s</summary>body</details>" &
    "<dialog id=ndlg><button>x</button></dialog>" &
    "<progress id=npr max=100></progress><input id=ntx value=abcdef>")
  # Checkbox: Space toggles; Enter does NOT. The vocabulary's Checkbox
  # answers both, so Enter is the binding's.
  await ctPress("#ncb", "Space")
  ck propBool(qs("#ncb"), "checked")
  await ctPress("#ncb", "Enter")
  ck propBool(qs("#ncb"), "checked"), "Enter toggled a native checkbox"
  # Button: Enter and Space both activate.
  countClicks(qs("#nbt"))
  await ctPress("#nbt", "Enter")
  await ctPress("#nbt", "Space")
  ck int(propNum(qs("#nbt"), "__clicks")) == 2
  # Select, CLOSED. Chromium follows the PLATFORM's convention for a closed
  # popup control, so this group is two sets of facts, and each platform is
  # held to its own (2026-10-21 issue "native-select case is red on macOS").
  # `:open` is the popup's state, which a page can read but not style.
  # https://html.spec.whatwg.org/multipage/semantics-other.html#selector-open
  if macPlatform():
    # macOS, the popup-menu convention (measured, Chromium 141 headless on
    # aarch64-darwin): Up, Down (and Space) OPEN the popup and commit
    # nothing; Home, End, PageUp and PageDown do nothing; type-ahead still
    # commits at once. The popup is the platform's own menu, which a
    # headless browser never shows, so no key reaches it — Escape and Enter
    # leave it `:open` — and the case closes it the way a click elsewhere
    # does, by taking focus away (`blur`, which ends in the same place as
    # Tab).
    await ctPress("#nsel", "ArrowDown")
    ck int(propNum(qs("#nsel"), "selectedIndex")) == 0
    ck matchesSel(qs("#nsel"), ":open"), "Down did not open the popup"
    blurEl(qs("#nsel"))
    ck not matchesSel(qs("#nsel"), ":open")
    ck int(propNum(qs("#nsel"), "selectedIndex")) == 0
    for k in ["End", "PageDown"]:
      await ctPress("#nsel", k.cstring)
      ck int(propNum(qs("#nsel"), "selectedIndex")) == 0, k & " moved it"
      ck not matchesSel(qs("#nsel"), ":open"), k & " opened it"
    await ctPress("#nsel", "c")                    # type-ahead
    ck int(propNum(qs("#nsel"), "selectedIndex")) == 2
    for k in ["Home", "PageUp"]:
      await ctPress("#nsel", k.cstring)
      ck int(propNum(qs("#nsel"), "selectedIndex")) == 2, k & " moved it"
      ck not matchesSel(qs("#nsel"), ":open"), k & " opened it"
    await ctPress("#nsel", "ArrowUp")
    ck int(propNum(qs("#nsel"), "selectedIndex")) == 2
    ck matchesSel(qs("#nsel"), ":open"), "Up did not open the popup"
    blurEl(qs("#nsel"))
    ck not matchesSel(qs("#nsel"), ":open")
    ck int(propNum(qs("#nsel"), "selectedIndex")) == 2
  else:
    # Linux and Windows: Down and End COMMIT at once — no highlight step,
    # and no popup.
    await ctPress("#nsel", "ArrowDown")
    ck int(propNum(qs("#nsel"), "selectedIndex")) == 1
    await ctPress("#nsel", "End")
    ck int(propNum(qs("#nsel"), "selectedIndex")) == 2
    await ctPress("#nsel", "Home")
    ck int(propNum(qs("#nsel"), "selectedIndex")) == 0
    await ctPress("#nsel", "c")                    # type-ahead
    ck int(propNum(qs("#nsel"), "selectedIndex")) == 2
    await ctPress("#nsel", "ArrowUp")
    ck int(propNum(qs("#nsel"), "selectedIndex")) == 1
    ck not matchesSel(qs("#nsel"), ":open")
  # What the binding's guard needs, on EVERY platform: each key the closed
  # entry leaves to the browser (Enter and Space it claims, to open) whose
  # default changes the element — a commit here, an opened popup there — is
  # one `nativeDefaultChangesState` prevents; and preventing it leaves the
  # element exactly as it was. A fresh element per key, so an opened popup
  # cannot carry into the next press; beside the host, not in place of it,
  # because the groups below still use the host's elements.
  for k in ["ArrowUp", "ArrowDown", "Home", "End", "PageUp", "PageDown", "c"]:
    for prevented in [false, true]:
      let g = newDiv()
      appendEl(body(), g)
      setHtml(g, "<select id=gsel><option>a<option>b<option>c</select>")
      setSelectedIndex(qs("#gsel"), 1)
      if prevented: preventAllKeys(qs("#gsel"))
      await ctPress("#gsel", k.cstring)
      let changed = int(propNum(qs("#gsel"), "selectedIndex")) != 1 or
                    matchesSel(qs("#gsel"), ":open")
      if prevented:
        ck not changed, k & ": its default ran through preventDefault"
      else:
        ck (not changed) or wbind.nativeDefaultChangesState(pkSelect, false, k),
          k & " changes a closed <select> natively and the guard lets it"
      removeEl(g)
  # Details: Enter and Space on the summary disclose and close.
  await ctPress("#nsum", "Enter")
  ck propBool(qs("#ndet"), "open")
  await ctPress("#nsum", "Space")
  ck not propBool(qs("#ndet"), "open")
  # Dialog: shown modally, Escape dismisses it.
  showModalEl(qs("#ndlg"))
  ck matchesSel(qs("#ndlg"), ":modal")
  await ctPress("", "Escape")
  ck not propBool(qs("#ndlg"), "open")
  # Progress with no value is indeterminate.
  ck propNum(qs("#npr"), "position") == -1.0
  # Text input: Up and Down move the caret to the ends.
  setCaret(qs("#ntx"), 3)
  await ctPress("#ntx", "ArrowUp")
  ck int(propNum(qs("#ntx"), "selectionStart")) == 0
  setCaret(qs("#ntx"), 3)
  await ctPress("", "ArrowDown")
  ck int(propNum(qs("#ntx"), "selectionStart")) == 6
  # And the caret moves by GRAPHEME CLUSTER: `e` + U+0301 is one step of
  # Right (two UTF-16 units), as it is one step in isonim-tui's InputWidget.
  setValue(qs("#ntx"), "e\u0301x")
  setCaret(qs("#ntx"), 0)
  await ctPress("", "ArrowRight")
  ck int(propNum(qs("#ntx"), "selectionStart")) == 2
  endCase("what the browser does on its own (the evidence behind the web mapping)")

proc caseLinkSchemes() {.async.} =
  beginCase()
  # A Markdown entry's text can come from a recording or a plugin: only an
  # http, https or mailto address is drawn as a link; any other stays its
  # source, shown as text. Read back off the page's own elements.
  let c = renderWeb[WebRenderer, Element](WebRenderer(), viewMarkdown("md",
    "[a](https://x/y) [b](javascript:alert(1)) [d](data:text/html,x) " &
    "[e](JaVaScRiPt:x)"))
  mountWeb(c, freshHost())
  let links = qsa("[data-view-id=\"md\"] a")
  ck links.len == 1 and $attr(links[0], "href") == "https://x/y", $links.len
  ck qsa("[data-view-id=\"md\"] a[href^=\"javascript\" i], " &
         "[data-view-id=\"md\"] a[href^=\"data\" i]").len == 0
  let text = $propStr(qs("[data-view-id=\"md\"]"), "textContent")
  ck "[b](javascript:alert(1))" in text, text
  ck "[d](data:text/html,x)" in text, text
  ck "[e](JaVaScRiPt:x)" in text, text
  ck "a" in text and "[a](" notin text, text
  ck webMarkdownOutline(c, "md") == @["p [a:https://x/y:a] " &
    "[b](javascript:alert(1)) [d](data:text/html,x) [e](JaVaScRiPt:x)"]
  endCase("a Markdown link is drawn only for an http, https or mailto address")

proc installClickProbe() {.importjs:
  "(window.__ctClicks = [], window.__ctClickProbe || (window.__ctClickProbe = true, window.addEventListener('click', e => window.__ctClicks.push('click:' + e.defaultPrevented)), window.addEventListener('auxclick', e => window.__ctClicks.push('auxclick' + e.button + ':' + e.defaultPrevented))))".}
proc clicksSeen(): cstring {.importjs: "(window.__ctClicks.join(' '))".}
proc clearClicks() {.importjs: "(window.__ctClicks = [])".}
proc locationHref(): cstring {.importjs: "(location.href)".}

proc caseLinkClicks() {.async.} =
  beginCase()
  # Every kind of click on a drawn link reaches `openLink` with the address,
  # and the page's own action (follow it, open a window or a tab) is
  # cancelled: a plain, Ctrl, Cmd and Shift click, the middle button, and
  # Enter on the focused link. Real input, through Chromium's pipeline.
  let c = renderWeb[WebRenderer, Element](WebRenderer(), viewMarkdown("lk",
    "[go](https://example.invalid/p)"))
  mountWeb(c, freshHost())
  var opened: seq[string]
  c.openLink = proc(url: string) = opened.add url
  installClickProbe()
  let sel = cstring("[data-view-id=\"lk\"] a")
  let before = $locationHref()
  ck qsa(sel).len == 1
  var n = 0
  for (label, modifier) in [("plain", ""), ("Ctrl", "Control"),
                            ("Cmd", "Meta"), ("Shift", "Shift")]:
    clearClicks()
    if modifier.len > 0: await ctKey("down", cstring(modifier))
    await ctClick(sel, "left")
    if modifier.len > 0: await ctKey("up", cstring(modifier))
    inc n
    ck opened.len == n and opened[^1] == "https://example.invalid/p", label & ": " & $opened
    ck $clicksSeen() == "click:true", label & ": " & $clicksSeen()
  clearClicks()
  await ctClick(sel, "middle")
  inc n
  ck opened.len == n, "middle: " & $opened
  ck "auxclick1:true" in $clicksSeen(), "middle: " & $clicksSeen()
  clearClicks()
  await ctPress(sel, "Enter")
  inc n
  ck opened.len == n, "Enter: " & $opened
  ck $clicksSeen() == "click:true", "Enter: " & $clicksSeen()
  ck $locationHref() == before
  endCase("every kind of click on a drawn link goes to openLink, never to the page")

proc setInnerHtml(el: Element; html: cstring) {.importjs: "#.innerHTML = #".}
proc scriptRuns(): int {.importjs: "(window.__ctScriptRan || 0)".}
proc pause(ms: int): Future[void] {.importjs: "(new Promise(r => setTimeout(r, #)))".}
proc animatedHref(sel: cstring): cstring {.importjs: "(document.querySelector(#).href.animVal)".}

const UiJsSource = staticRead("../ui_js.nim")

proc caseScriptLinkGuard() {.async.} =
  beginCase()
  # Markup not drawn by the view vocabulary: a `javascript:` link, written
  # as it might be (scheme in any case, a blank before it). The document's
  # one capture-phase guard cancels every kind of activation of it before
  # the page's own action: a plain, Ctrl, Cmd and Shift click, the middle
  # button, and Enter on the focused link. Real input, through Chromium.
  installScriptLinkGuard()
  installClickProbe()
  let host = freshHost()
  host.setAttribute("data-view-id", "sg")
  setInnerHtml(host, cstring(" <a href=\" JaVaScRiPt:window.__ctScriptRan = (window.__ctScriptRan || 0) + 1\">run</a>"))
  let sel = cstring("[data-view-id=\"sg\"] a")
  let before = $locationHref()
  ck qsa(sel).len == 1
  for (label, modifier) in [("plain", ""), ("Ctrl", "Control"),
                            ("Cmd", "Meta"), ("Shift", "Shift")]:
    clearClicks()
    if modifier.len > 0: await ctKey("down", cstring(modifier))
    await ctClick(sel, "left")
    if modifier.len > 0: await ctKey("up", cstring(modifier))
    ck $clicksSeen() == "click:true", label & ": " & $clicksSeen()
    ck scriptRuns() == 0, label & ": the link's script ran"
  clearClicks()
  await ctClick(sel, "middle")
  ck "auxclick1:true" in $clicksSeen(), "middle: " & $clicksSeen()
  ck scriptRuns() == 0, "middle: the link's script ran"
  ck $locationHref() == before
  # An SVG link whose address is animated: the attribute names a harmless
  # address or none, and the browser follows the animated one.
  for (label, attribute) in [("animated over an address", " href=\"https://example.invalid/\""),
                             ("animated, no address", "")]:
    setInnerHtml(host, cstring("<svg width=\"300\" height=\"60\"><a" & attribute &
      "><animate attributeName=\"href\" values=\"javascript:window.__ctScriptRan = (window.__ctScriptRan || 0) + 1\"" &
      " dur=\"0.01s\" fill=\"freeze\"/><text x=\"10\" y=\"40\" font-size=\"30\">run</text></a></svg>"))
    await pause(200)
    ck ($animatedHref(sel)).startsWith("javascript:"), label & ": " & $animatedHref(sel)
    clearClicks()
    await ctClick(sel, "left")
    ck $clicksSeen() == "click:true", label & ": " & $clicksSeen()
    ck scriptRuns() == 0, label & ": the link's script ran"
  # The renderer installs it before it draws anything.
  let installed = UiJsSource.find("  installScriptLinkGuard()\n")
  ck installed > 0 and installed < UiJsSource.find("data.tryInitLayout()")
  endCase("a javascript: link written in markup is never followed, by any kind of click")

proc caseScriptLinkEnter() {.async.} =
  beginCase()
  # Enter on a focused `javascript:` link, on its own: the browser turns it
  # into a click, and the guard cancels it like any other.
  installScriptLinkGuard()
  installClickProbe()
  let host = freshHost()
  host.setAttribute("data-view-id", "se")
  setInnerHtml(host, cstring("<a href=\"javascript:window.__ctScriptRan = (window.__ctScriptRan || 0) + 1\">run</a>"))
  let sel = cstring("[data-view-id=\"se\"] a")
  let before = $locationHref()
  ck qsa(sel).len == 1
  clearClicks()
  await ctPress(sel, "Enter")
  ck $clicksSeen() == "click:true", "Enter: " & $clicksSeen()
  ck scriptRuns() == 0, "Enter: the link's script ran"
  ck $locationHref() == before
  endCase("Enter on a focused javascript: link does not follow it")

const PluginPanesSource = staticRead("../ui/plugin_panes.nim")
proc newPaneHost(id: cstring): Element {.importjs: """
  (() => { const h = document.createElement('div');
    h.setAttribute('class', 'plugin-pane'); h.setAttribute('data-contributed-pane', #);
    h.setAttribute('data-ct-pane', 'pluginPane'); document.body.appendChild(h); return h; })()""".}
proc appendHtml(el: Element; html: cstring) {.importjs: "#.insertAdjacentHTML('beforeend', #)".}

proc caseLinksInPluginPane() {.async.} =
  beginCase()
  # A plugin pane's content, drawn the way `plugin_panes.renderPane` draws
  # it: the plugin's tree crosses the plugin wire as JSON, is decoded, and
  # the web binding mounts it into a pane host in the main document. The
  # harness does not mount `plugin_panes` itself (it needs the session, its
  # IPC and the layout); the last checks read that it still draws this way.
  installScriptLinkGuard()
  installClickProbe()
  let wire = $pluginWire.toJson(viewMarkdown("pm",
    "[ok](https://example.invalid/ok) and [bad](javascript:window.__ctScriptRan = 1)"))
  let decoded = pluginWire.decodeViewTree(parseJson(wire))
  ck decoded.error.len == 0, decoded.error
  let pane = newPaneHost("example.pane")
  let b = renderWeb[WebRenderer, Element](WebRenderer(), decoded.tree)
  var opened: seq[string]
  b.openLink = proc(url: string) = opened.add url
  mountWeb(b, pane)
  let links = cstring("[data-contributed-pane=\"example.pane\"] a")
  ck qsa(links).len == 1
  ck "[bad](javascript:window.__ctScriptRan = 1)" in $propStr(pane, "textContent")
  let before = $locationHref()
  clearClicks()
  await ctClick(links, "left")
  ck opened == @["https://example.invalid/ok"], $opened
  ck $clicksSeen() == "click:true", "drawn link: " & $clicksSeen()
  # Markup written into the pane by anything other than the binding.
  appendHtml(pane, cstring("<a id=\"pane-js\" href=\"javascript:window.__ctScriptRan = (window.__ctScriptRan || 0) + 1\">run</a>"))
  let js = cstring"#pane-js"
  clearClicks()
  await ctClick(js, "left")
  ck $clicksSeen() == "click:true", "pane, plain: " & $clicksSeen()
  clearClicks()
  await ctPress(js, "Enter")
  ck $clicksSeen() == "click:true", "pane, Enter: " & $clicksSeen()
  ck scriptRuns() == 0, "pane: the link's script ran"
  ck $locationHref() == before
  ck "host.setAttr(\"class\", \"plugin-pane\")" in PluginPanesSource
  ck "let b = renderWeb[WebRenderer, Element](WebRenderer(), tree)" in PluginPanesSource
  ck "mountWeb(b, m.host)" in PluginPanesSource
  removeEl(pane)
  endCase("links in a plugin pane: only the https one is drawn, and no javascript: link is followed")

proc main() {.async.} =
  installTrustProbe()
  echo ""
  echo "[Suite] PLAT-3: the web arm in a real browser (Chromium)"
  await caseRendersIntoADocument()
  let cases = scriptedCases()
  for sc in cases:
    await caseScript(sc)
  await caseModalExclusivity()
  await caseNativeSemantics()
  await caseLinkSchemes()
  await caseLinkClicks()
  await caseScriptLinkGuard()
  await caseScriptLinkEnter()
  await caseLinksInPluginPane()
  beginCase()
  ck cases.len == 13
  # THE TALLY. Compared with a number written from a run, so a case that
  # returned early or a loop that skipped its body is a count mismatch rather
  # than a silent pass. `CHECKS:` is the line the lane runner reads.
  inc checks
  echo "CHECKS: " & $checks
  let expectedChecks =
    if macPlatform(): ExpectedChecksMac else: ExpectedChecksElsewhere
  if checks != expectedChecks:
    caseFailed = true
    echo "    assertion count is " & $checks & ", expected " & $expectedChecks
  endCase("every assertion above ran")
  ctFinish(if failedCases > 0: 1 else: 0)

discard main()
