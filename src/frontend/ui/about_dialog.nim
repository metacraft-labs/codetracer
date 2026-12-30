## The About CodeTracer dialog on the desktop and in the web build.
##
## It draws `viewmodels/about_vm.AboutModel` and decides nothing: the labels,
## the fields and how a notice reads are the model's, shared with the terminal,
## GPUI and zgui front ends.
##
## Like the Keyboard Shortcuts dialog (`shortcut_dialog`), it is built as a
## `DialogNode` tree — a plain value `buildAboutDialog` returns and the tests
## assert — and mounted with `createElement` / `setAttribute` / `textContent`
## only, so no markup enters the document (`htmlSinks.test.mjs` pins the
## renderer's `innerHTML` population). License notices are third-party text;
## as `textContent` they can never be read as markup.

import std/strutils

import ./shortcut_dialog
import ../viewmodel/viewmodels/about_vm
import ../viewmodel/input/element_press

const AboutCloseOperation* = "about-dialog.close"
  ## The operation the Close button carries (`data-ct-operation`): the pointer
  ## router runs it on the press (`dom_pointer`), as it runs the plugins
  ## dialog's buttons, so the dialog holds no click handler of its own.


proc fieldNode(label, value: string): DialogNode =
  DialogNode(tag: "div", attrs: @[("class", "about-field"),
                                  ("data-about-field", label)],
             children: @[
               DialogNode(tag: "span", attrs: @[("class", "about-label")],
                          text: label),
               DialogNode(tag: "span", attrs: @[("class", "about-value")],
                          text: value)])

proc noticeNode(heading, text, attr, key: string): DialogNode =
  result = DialogNode(tag: "div", attrs: @[("class", "about-license"),
                                           (attr, key)])
  result.children.add DialogNode(tag: "div",
                                 attrs: @[("class", "about-license-heading")],
                                 text: heading)
  if text.strip.len > 0:
    result.children.add DialogNode(tag: "pre",
                                   attrs: @[("class", "about-license-notice")],
                                   text: text.strip(leading = false))

proc buildAboutDialog*(m: AboutModel): DialogNode =
  ## The whole dialog, as a value: the title, the Version and Build fields, the
  ## Licenses section (scrolling on its own, so the fields stay in view) and
  ## the Close button.
  var licenses = DialogNode(
    tag: "div",
    attrs: @[("class", "about-licenses"),
             ("data-about-licenses", $m.notices.entries.len),
             ("style", "max-height: 50vh; overflow: auto")])
  if m.notices.problem.len > 0:
    licenses.children.add DialogNode(
      tag: "div", attrs: @[("class", "about-licenses-problem")],
      text: m.notices.problem)
  for d in m.notices.entries:
    licenses.children.add noticeNode(disclosureHeading(d), d.notice,
                                     "data-about-license",
                                     d.name & "@" & d.version)
  for t in m.notices.texts:
    licenses.children.add noticeNode(t.id, t.text, "data-about-license-text",
                                     t.id)
  var fields = DialogNode(tag: "div", attrs: @[("class", "about-fields")])
  for (label, value) in m.fieldLines:
    fields.children.add fieldNode(label, value)
  DialogNode(
    tag: "div",
    attrs: @[("class", "about-dialog"), ("role", "dialog"),
             ("aria-modal", "true"), ("aria-label", m.title)],
    children: @[
      DialogNode(tag: "h2", attrs: @[("class", "about-title")], text: m.title),
      fields,
      DialogNode(tag: "h3", attrs: @[("class", "about-licenses-title")],
                 text: AboutLicensesLabel),
      licenses,
      DialogNode(tag: "button",
                 attrs: @[("class", "about-close"), ("data-about-close", "true"),
                          (OperationAttribute, AboutCloseOperation)],
                 text: AboutCloseLabel)])

when defined(js):
  import std/dom
  import ../viewmodel/input/dom_pointer

  const AboutDialogHostId* = "about-codetracer-dialog"

  proc electronPlatform(): string =
    ## The Electron process's platform (`linux-x64`), or "" in a browser.
    var platform: cstring = ""
    {.emit: [platform, """ = (typeof process !== 'undefined' && process &&
      process.versions && process.versions.electron && process.platform &&
      process.arch) ? (process.platform + '-' + process.arch) : '';"""].}
    $platform

  proc aboutFrontEnd*(): AboutFrontEnd =
    ## Asked of the running page rather than of a compile-time define: one
    ## renderer bundle, whose web build and desktop build differ by where it
    ## runs. Electron's renderer is the desktop; a browser tab is the web.
    if electronPlatform().len > 0: afDesktop else: afWeb

  proc closeAboutDialog*() =
    ## Remove the dialog if it is open. Idempotent.
    let existing = document.getElementById(cstring(AboutDialogHostId))
    if not existing.isNil and not existing.parentNode.isNil:
      existing.parentNode.removeChild(existing)

  proc openAboutDialog*() =
    ## Help > About CodeTracer (the application menu's on macOS). A second
    ## choice while it is open replaces it.
    closeAboutDialog()
    # The bundle's notices: neither the Electron renderer nor a browser tab
    # has an install directory to read them from.
    let model = aboutModel(aboutFrontEnd(), loadNotices(),
                           platform = electronPlatform())
    let host = mountShortcutDialog(buildAboutDialog(model))
    host.setAttribute("id", cstring(AboutDialogHostId))
    # Over the window, as the Keyboard Shortcuts dialog is, with its look
    # (`ui/shortcuts.openShortcutsDialog`) so the two dialogs read as one kind.
    host.setAttribute("style", "position: fixed; top: 8vh; left: 50%; " &
      "transform: translateX(-50%); z-index: 10000; max-height: 84vh; " &
      "overflow: auto; min-width: 440px; max-width: 80vw; padding: 16px 20px; " &
      "background: var(--bg-primary, #1e1e1e); color: var(--text-primary, #ddd); " &
      "border: 1px solid var(--border-color, #555); border-radius: 16px; " &
      "box-shadow: 0 8px 32px rgba(0, 0, 0, 0.5)")
    document.body.appendChild(host)

  registerElementOperation(AboutCloseOperation, proc(press: ElementPress): bool =
    closeAboutDialog()
    true)
