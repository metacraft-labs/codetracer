## test_zgui_about.nim — Help > About CodeTracer in the zgui window
## (codetracer-pm GUI/About-Dialog.md): the top bar's Help folder ends with
## the item, a click on it reaches the window's action, and the dialog draws
## the shared About model in zgui's modal layer — the Version and Build
## fields, the license lines it shows, the keys that move them, Escape and
## the Close button.
##
## Run (needs the isonim-zgui shim on the library path, as `just test-zgui`
## puts it):
##   nim c -r --path:src/frontend/viewmodel src/frontend/zgui/tests/test_zgui_about.nim
##
## No mocks: the shipped top bar over the product menu, the shipped dialog over
## the shipped model and notices, and zgui's own headless document and
## pointer dispatch. The binary's own wiring (its action table, its key
## routing, its facts) is `test_zgui_real_recording.nim`'s.

import std/[strutils, unittest]
import ../../../common/assertion_tally

import isonim_zgui/[renderer, testing]

import viewmodels/[menu_vm, product_menu, about_vm]
import host/native_notices   # `loadNotices`, as `zgui/main` reads them
import ../app/[zgui_top_bar, zgui_about]

var countedAssertions = 0
const ExpectedAssertions = 21

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc tagged(r: ZguiRenderer; n: ZguiNode; attr, value: string): ZguiNode =
  if getAttribute(n, attr) == value: return n
  var c = r.firstChild(n)
  while not c.isNil:
    let found = r.tagged(c, attr, value)
    if not found.isNil: return found
    c = r.nextSibling(c)
  noNode

proc fieldValue(r: ZguiRenderer; dialog: ZguiNode; label: string): string =
  let row = r.tagged(dialog, "data-about-field", label)
  if row.isNil: return "<no field>"
  let labelEl = r.firstChild(row)
  textContent(r.nextSibling(labelEl))

suite "Help > About CodeTracer":
  test "the Help folder ends with the item, and its click reaches the window":
    var root: ZguiNode
    openHeadless(1200, 800, ZguiTopBarCss & ZguiAboutCss, zrNowhere,
                 proc(n: ZguiNode) = root = n)
    try:
      let r = ZguiRenderer()
      var actions: seq[string]
      let about = ZguiAbout(renderer: r)
      let menu = newMenuVM(nativeFrontEndMenu("calc"))
      var bar: ZguiTopBar
      bar = renderTopBar(r, menu, "calc — CodeTracer", newSeq[TopBarControl](),
                       proc(a: string) =
        actions.add a
        # What the window does with it (`zgui/main.onAction`).
        if a == AboutAction: about.openAbout(bar.el, aboutModel(afZgui, loadNotices())))
      root.mount(bar.el)
      discard settle()
      let help = r.tagged(bar.el, "data-ct-menu-button", "Help")
      ck not help.isNil
      help.fireEvent("click")
      discard settle()
      ck not bar.popup.isNil
      let item = r.tagged(bar.popup, "data-ct-action", AboutAction)
      ck not item.isNil
      ck textContent(item).contains("About CodeTracer")
      # The last item of the folder.
      var last = r.firstChild(bar.popup)
      var next = r.nextSibling(last)
      while not next.isNil:
        if getAttribute(next, "data-ct-action").len > 0: last = next
        next = r.nextSibling(next)
      ck getAttribute(last, "data-ct-action") == AboutAction
      item.fireEvent("click")
      discard settle()
      ck actions == @[AboutAction]
      ck bar.popup.isNil
      ck about.isOpen
      # In the modal layer, over the panes and the menus.
      ck r.parentNode(about.el) == overlayRoot(bar.el, olModal)
      let m = aboutModel(afZgui, loadNotices())
      ck getAttribute(about.el, "aria-label") == "About CodeTracer"
      ck r.fieldValue(about.el, "Version") == m.version
      ck r.fieldValue(about.el, "Build") == m.build
      ck m.build.startsWith("zgui · ")
      # The licenses: the first window of the notices' lines.
      let lines = licensesText(m.notices).splitLines
      ck about.lines == lines
      ck about.lineEls.len == LicenseRows
      ck textContent(about.lineEls[0]) == lines[0]
      # PageDown moves the window by a page; Escape closes the dialog.
      ck about.aboutKey("PageDown")
      ck textContent(about.lineEls[0]) == lines[LicenseRows]
      ck about.aboutKey("Escape") and not about.isOpen
    finally:
      closeHeadless()

  test "the Close button closes it":
    var root: ZguiNode
    openHeadless(1200, 800, ZguiTopBarCss & ZguiAboutCss, zrNowhere,
                 proc(n: ZguiNode) = root = n)
    try:
      let r = ZguiRenderer()
      let host = r.createElement("div")
      root.mount(host)
      let about = ZguiAbout(renderer: r)
      about.openAbout(host, aboutModel(afZgui, loadNotices()))
      discard settle()
      let close = r.tagged(about.el, "data-ct-action", "about-close")
      ck textContent(close) == "Close"
      close.fireEvent("click")
      discard settle()
      ck not about.isOpen
    finally:
      closeHeadless()

whenEveryTestRan "the declared count was reached":
  check countedAssertions == ExpectedAssertions
