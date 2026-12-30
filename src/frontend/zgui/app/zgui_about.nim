## zgui/app/zgui_about.nim — the About CodeTracer dialog in the zgui window.
##
## It draws `viewmodels/about_vm.AboutModel` and decides nothing: the title,
## the Version and Build fields, the Licenses section and the Close button are
## the model's, shared with the desktop, the terminal and GPUI
## (codetracer-pm GUI/About-Dialog.md).
##
## The dialog sits in zgui's modal overlay root (`overlayRoot(.., olModal)`),
## above the panes and the menus. The license notices run to tens of thousands
## of lines, so the dialog lays out only the window of them that is shown
## (`LicenseRows` lines from `top`), as the terminal's and GPUI's content
## overlays do, and the keys and the wheel move that window: shaping the whole
## text at once would stall the window for seconds.

import std/strutils

import isonim_zgui/renderer

import viewmodels/about_vm

const
  LicenseRows* = 24
    ## The license lines shown at once.

  ZguiAboutCss* = """
.ct-about { position: absolute; display: flex; flex-direction: column;
  left: 10%; top: 8%; width: 80%; padding: 14px 18px; gap: 6px;
  background-color: #252526; border: 1px solid #454545; color: #cccccc;
  font-size: 13px; }
.ct-about-title { font-size: 16px; padding-bottom: 4px; }
.ct-about-field { display: flex; flex-direction: row; gap: 8px; }
.ct-about-label { width: 72px; color: #9d9d9d; }
.ct-about-licenses-title { padding-top: 6px; color: #9d9d9d; }
.ct-about-licenses { display: flex; flex-direction: column;
  border: 1px solid #3c3c3c; padding: 4px 6px; }
.ct-about-line { white-space: pre; overflow: hidden; height: 17px; }
.ct-about-close { align-self: flex-end; padding: 3px 12px; border-radius: 3px;
  background-color: #2d2d30; }
"""

type
  ZguiAbout* = ref object
    renderer*: ZguiRenderer
    el*: ZguiNode
      ## The dialog's element in the modal layer, or nil when it is closed.
    lines*: seq[string]
      ## The Licenses section's lines (`about_vm.licensesText`).
    top*: int
      ## The first license line shown.
    lineEls*: seq[ZguiNode]
    licensesEl*: ZguiNode

proc textEl(r: ZguiRenderer; cls, text: string): ZguiNode =
  result = r.createElement("div")
  r.setAttribute(result, "class", cls)
  r.appendChild(result, r.createTextNode(text))

proc isOpen*(a: ZguiAbout): bool = not a.isNil and not a.el.isNil

proc paintLines(a: ZguiAbout) =
  ## The shown window of the license lines, written into the row elements.
  let r = a.renderer
  for i, el in a.lineEls:
    let n = a.top + i
    r.setTextContent(el, if n < a.lines.len: a.lines[n] else: "")
  r.setAttribute(a.licensesEl, "data-about-top", $a.top)

proc scrollTo*(a: ZguiAbout; top: int) =
  if not a.isOpen: return
  a.top = max(0, min(top, a.lines.len - LicenseRows))
  a.paintLines()

proc closeAbout*(a: ZguiAbout) =
  if a.isOpen:
    a.el.release()
    a.el = noNode
    a.lineEls = @[]

proc onClose(a: ZguiAbout): ZguiHandler =
  result = proc(ev: ZguiEvent): uint32 =
    a.closeAbout()
    1'u32

proc onWheel(a: ZguiAbout): ZguiHandler =
  result = proc(ev: ZguiEvent): uint32 =
    a.scrollTo(a.top + (if ev.y < 0: -3 else: 3))
    1'u32

proc openAbout*(a: ZguiAbout; anchor: ZguiNode; m: AboutModel) =
  ## Show the dialog over the window `anchor` belongs to. A second open
  ## replaces the first.
  a.closeAbout()
  let r = a.renderer
  a.lines = licensesText(m.notices).splitLines()
  a.top = 0
  let dialog = r.createElement("div")
  r.setAttribute(dialog, "class", "ct-about")
  r.setAttribute(dialog, "role", "dialog")
  r.setAttribute(dialog, "aria-label", m.title)
  r.setAttribute(dialog, "data-ct-about", "true")
  r.appendChild(dialog, textEl(r, "ct-about-title", m.title))
  for (label, value) in m.fieldLines:
    let row = r.createElement("div")
    r.setAttribute(row, "class", "ct-about-field")
    r.setAttribute(row, "data-about-field", label)
    r.appendChild(row, textEl(r, "ct-about-label", label))
    r.appendChild(row, textEl(r, "ct-about-value", value))
    r.appendChild(dialog, row)
  r.appendChild(dialog, textEl(r, "ct-about-licenses-title", AboutLicensesLabel))
  a.licensesEl = r.createElement("div")
  r.setAttribute(a.licensesEl, "class", "ct-about-licenses")
  r.setAttribute(a.licensesEl, "data-about-lines", $a.lines.len)
  addListener(a.licensesEl, "wheel", a.onWheel())
  for i in 0 ..< LicenseRows:
    let line = textEl(r, "ct-about-line", "")
    r.appendChild(a.licensesEl, line)
    a.lineEls.add line
  r.appendChild(dialog, a.licensesEl)
  let close = textEl(r, "ct-about-close", AboutCloseLabel)
  r.setAttribute(close, "role", "button")
  r.setAttribute(close, "data-ct-action", "about-close")
  addListener(close, "click", a.onClose())
  r.appendChild(dialog, close)
  r.appendChild(overlayRoot(anchor, olModal), dialog)
  a.el = dialog
  a.paintLines()

proc aboutKey*(a: ZguiAbout; key: string): bool =
  ## A key while the dialog is open: Escape closes it, the arrows and the page
  ## keys move the licenses. Every other key is the dialog's too (it is modal).
  if not a.isOpen: return false
  case key
  of "Escape": a.closeAbout()
  of "ArrowDown": a.scrollTo(a.top + 1)
  of "ArrowUp": a.scrollTo(a.top - 1)
  of "PageDown", " ": a.scrollTo(a.top + LicenseRows)
  of "PageUp": a.scrollTo(a.top - LicenseRows)
  of "Home": a.scrollTo(0)
  of "End": a.scrollTo(a.lines.len)
  else: discard
  true
