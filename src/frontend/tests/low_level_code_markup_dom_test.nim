## low_level_code_markup_dom_test.nim
##
## HSF-D3, Tier-2: a source line in the Low Level Code pane is TEXT in a real
## DOM. The line is a line of the recorded program's own source — markup by
## construction for HTML, JSX or template files — and the pane renders it
## under `WebRenderer` into jsdom's document; a line that parsed as markup
## would add an `<img>` whose `onerror` runs.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).
## Without `-d:nodejs` `std/unittest` cannot set the exit status, so this
## suite sets it.

import std/[unittest, tables, jsffi]

import isonim/core/[owner, signals]
import isonim/web/[web_renderer, dom_api]

import ../viewmodel/backend/mock_backend
import ../viewmodel/store/[replay_data_store, types]
import ../viewmodel/session_vm
import ../viewmodel/viewmodels/[low_level_code_vm, nim_c_producer]
import ../viewmodel/views/isonim_low_level_code_view
import ../ui/low_level_code_host
import ../viewmodel/input/[dom_pointer, element_press, dom_pane_presses]
import ../viewmodel/keymap/[context_keys, editing_keymap, keymap_router]
import ../viewmodel/viewmodels/product_mode
from ../../common/key_names import kpNative

const Markup = "<img src=x onerror=\"globalThis.ctLowLevelMarkupRan = true\">"

proc queryAll(root: Element; selector: cstring): seq[Element]
  {.importjs: "Array.from(#.querySelectorAll(#))".}
proc textOf(el: Element): cstring {.importjs: "#.textContent".}
proc childElementCount(el: Element): int {.importjs: "#.childElementCount".}
proc markupRan(): bool {.importjs: "(globalThis.ctLowLevelMarkupRan === true)".}
proc documentBody(): Node {.importjs: "(document.body)@".}

var failed = 0
template ck(cond: untyped) =
  if not (cond):
    inc failed
  check cond

suite "the Low Level Code pane sets source lines as text":
  test "a source line containing markup renders as text":
    createRoot proc(dispose: proc()) =
      let store = createReplayDataStore(newMockBackendService().toBackendService())
      let vm = createLowLevelCodeVM(store)
      vm.setInstructions(@[LowLevelInstruction(
        name: "mov", offset: 1, highLevelPath: "/src/page.html",
        highLevelLine: 3)])
      var text = initTable[string, string]()
      text[sourceKey("/src/page.html", 3)] = Markup
      vm.sourceText.val = text
      let panel = renderLowLevelCodePanel[WebRenderer, Element](
        WebRenderer(), vm)
      discard appendChild(documentBody(), Node(panel))
      let lines = panel.queryAll(cstring".low-level-code-source-line-text")
      ck lines.len == 1
      if lines.len == 1:
        ck $lines[0].textOf == Markup
        ck lines[0].childElementCount == 0
      ck panel.queryAll(cstring"img").len == 0
      ck not markupRan()
      dispose()

  test "Generated C mounts SharedEditor with .c tab title and the header Sync toggle, Disassembly shows module title and hex addresses":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createLowLevelCodeVM(store)
      let session = SessionViewModel(store: store, lowLevelCodeVM: vm)

      # Synthetic GoldenLayout stack shell matching `ui/layout.nim` markup.
      var stackJs, tabJs, hostJs: JsObject
      {.emit: """
        var stack = document.createElement('div');
        stack.className = 'lm_stack';
        stack.innerHTML =
          '<div class="lm_header"><ul class="lm_tabs">' +
          '<li class="lm_tab lm_active" data-ct-panel-content="LowLevelCode">' +
          '<span class="lm_title">LOW LEVEL CODE</span>' +
          '<div class="lm_pin_tab"></div><div class="lm_close_tab"></div>' +
          '</li></ul></div>' +
          '<div class="lm_items"><div class="lm_item_container">' +
          '<div class="lm_content"><div class="pane-host" data-scope-kind="pane" data-scope-id="lowLevelCode"></div></div>' +
          '</div></div>';
        document.body.appendChild(stack);
        `stackJs` = stack;
        `tabJs` = stack.querySelector('.lm_tab');
        `hostJs` = stack.querySelector('.pane-host');
      """.}
      let hostEl = cast[Element](hostJs)
      let panel = renderLowLevelCodePanel[WebRenderer, Element](WebRenderer(), vm)
      discard appendChild(Node(hostEl), Node(panel))
      decorateLowLevelCode(hostEl, session)

      # Load Generated C -> switches to SharedEditor, sets `.lm_title` to `.c` filename.
      let cText = "#define FX_0 \"/proj/src/framecodec.nim\"\n#line 2 FX_0\nN_LIB_PRIVATE void run(NI n) {\n\tnimln_(2);NI x = 42;\n}\n"
      let listing = nimCListing(cText, "/proj/src/framecodec.nim")
      var cInsns: seq[LowLevelInstruction] = @[]
      for r in listing.rows:
        cInsns.add LowLevelInstruction(name: r.text, offset: r.index + 1)
      discard vm.showGeneratedListing(cInsns, listing.anchors, listing.support,
                                      "/proj/src/framecodec.nim", 2, "",
                                      listingKind = llkGeneratedC)
      vm.setGeneratedCMapping("/proj/nimcache/@mframecodec.nim.c",
                              listing.rawLineByRow, listing.bookkeepingByRow)
      vm.markStopCLine(4)

      let stackEl = cast[Element](stackJs)
      let tabEl = cast[Element](tabJs)
      let titles = tabEl.queryAll(cstring".lm_title")
      ck titles.len == 1 and $titles[0].textOf == "@mframecodec.nim.c"

      # The Sync toggle is not in the tab (part 59, D-101): it is the panel
      # header's own button, shown for Generated C too, and toggles
      # `vm.syncSettings`.
      ck tabEl.queryAll(cstring".lm-tab-sync-toggle").len == 0
      let syncBtns = panel.queryAll(cstring".low-level-code-header > button.low-level-code-sync")
      ck syncBtns.len == 1
      # D-137: a checkbox with its words (D-127: a switch); the words stay "Sync", the state
      # is `aria-checked`.
      ck $syncBtns[0].textOf == "Sync"
      ck $syncBtns[0].getAttribute(cstring"aria-checked") == "true"
      var btnJs = cast[JsObject](syncBtns[0])
      # CONTROL: the button holds no click handler of its own. Its press is
      # the pointer router's (`data-ct-low-level-sync`), so before the
      # router's listener is installed a click toggles nothing.
      {.emit: "`btnJs`.click();".}
      ck vm.syncSettings.val.enabled
      ck $syncBtns[0].getAttribute(cstring"aria-checked") == "true"
      # The desktop's router (`ui/key_router` installs it), over the shipped
      # CUA base keymap, and the panes' press procedures over this session
      # (the host above is marked as the Low Level Code pane, as GoldenLayout
      # marks the real one).
      installSessionPanePresses(proc(): SessionViewModel = session)
      installDomPointerRouting(routerResolver(
        initKeymapRouter(bkCua, KeyDelivery(frontEnd: feDesktop,
                                            platform: pkLinux,
                                            keyProtocol: kpNative)),
        SessionFacts(product: pmDebug, replayLoaded: true)))
      {.emit: "`btnJs`.dispatchEvent(new window.MouseEvent('click', { bubbles: true, cancelable: true, button: 0 }));".}
      ck not vm.syncSettings.val.enabled
      ck $syncBtns[0].getAttribute(cstring"aria-checked") == "false"
      {.emit: "`btnJs`.dispatchEvent(new window.MouseEvent('click', { bubbles: true, cancelable: true, button: 0 }));".}
      ck vm.syncSettings.val.enabled
      ck $syncBtns[0].getAttribute(cstring"aria-checked") == "true"

      # SharedEditor is mounted and active for Generated C!
      ck stackEl.queryAll(cstring".low-level-code.low-level-code--editor-active").len == 1
      ck stackEl.queryAll(cstring".low-level-code-editor-host .ct-shared-editor").len == 1

      # Switching to Disassembly updates `.lm_title` to module name + hex addresses.
      vm.setInstructions(@[
        LowLevelInstruction(name: "movq", args: "$0x3c, -0x100(%rbp)",
                            offset: 0x5f6ca0cf3666'i64,
                            highLevelPath: "/proj/nimcache/@mframecodec.nim.c",
                            highLevelLine: 4)])
      vm.address.val = 0x5f6ca0cf3660'i64
      vm.setActiveLine("/proj/src/framecodec.nim", 2)
      ck $titles[0].textOf == "framecodec (asm)"
      ck stackEl.queryAll(cstring".low-level-code.low-level-code--editor-active").len == 0
      let offsets = stackEl.queryAll(cstring".low-level-code-instruction-offset")
      ck offsets.len == 1 and $offsets[0].textOf == "0x5f6ca0cf3666"
      dispose()

if failed > 0:
  {.emit: "process.exitCode = 1;".}
