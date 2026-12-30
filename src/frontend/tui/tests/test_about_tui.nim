## test_about_tui.nim — Help > About CodeTracer in the terminal
## (codetracer-pm GUI/About-Dialog.md): the item is the Help folder's last,
## choosing it from the menu shows the shared About model in the content
## overlay — the Version and Build fields and the Licenses section — and Esc
## closes it.
##
## No mocks: the shipped runtime over its real menu, router and overlay, given
## its notices by the shipped host (`host/about_host.wireAbout`, as `main.nim`
## does); the reader finds the shipped `resources/third-party-notices.json` in
## the checkout this suite was compiled in, as a development build does.

import std/[os, strutils, unittest]

import codetracer_embed

import ../app/runtime
import ../app/tui_app
import ../app/theme/capabilities
import ../host/about_host
from ../../viewmodel/host/native_notices import loadNotices

const
  Cols = 120
  Rows = 40

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc screenText(rt: TuiRuntime): string = rt.shellScreenOf().rows.join("\n")

proc newRuntime(): TuiRuntime =
  result = newTuiRuntime(newTuiApp(), caps(), Cols, Rows)
  discard result.enableLayoutBinding()
  result.wireAbout()

proc callsIn(source, call: string): int =
  ## How many lines of `source` that are not comments make `call`.
  for line in source.splitLines:
    if not line.strip.startsWith("#") and call in line: inc result

suite "Help > About CodeTracer":
  test "the item closes the Help folder and the terminal can run it":
    let rt = newRuntime()
    let help = rt.app.menu.folderIndexOf("Help")
    check help >= 0
    let items = rt.app.menu.root.children[help].children
    check items[^1].label == AboutMenuLabel
    check items[^1].action == AboutAction
    let route = rt.menuRouteOf(AboutAction)
    check route.kind == mrAbout
    check route.reason == ""

  test "choosing it in the menu shows the dialog over the body":
    let rt = newRuntime()
    discard rt.runNamedOperation("menu.open-folder", "Help", 0)
    check rt.app.menu.isOpen
    let folder = rt.app.menu.folderAt(rt.app.menu.path)
    var at = -1
    for i, it in folder.children:
      if it.action == AboutAction: at = i
    check at >= 0
    rt.app.menu.highlight = at
    discard rt.handleToken("\r", 0)
    check not rt.app.menu.isOpen
    check rt.app.content.open
    check rt.app.content.title == "About CodeTracer"
    let m = aboutModel(afTerminal, loadNotices())
    check rt.app.content.text == aboutText(m)
    let screen = rt.screenText()
    checkpoint screen
    check "About CodeTracer" in screen
    check ("Version: " & m.version) in screen
    check "Build:   Terminal · " in screen
    check "Licenses" in screen

  test "the licenses are the shipped notices, every one":
    let rt = newRuntime()
    var outcome = RuntimeOutcome(action: kaNone)
    rt.runMenuAction(AboutAction, outcome)
    let n = loadNotices()
    check n.problem == ""
    check n.entries.len > 100
    for d in n.entries:
      if disclosureHeading(d) notin rt.app.content.text:
        checkpoint "missing: " & disclosureHeading(d)
        check false
        break

  test "both of the terminal's sessions hand the runtime its notices":
    # `main.nim` builds a runtime in two places (a recording's session and
    # Edit mode's); each is given the reader, or its About shows no notice.
    const mainNim = staticRead(currentSourcePath().parentDir.parentDir / "main.nim")
    check callsIn(mainNim, "newTuiRuntime(") == 2
    check callsIn(mainNim, "wireAbout(rt)") == 2

  test "Esc closes it":
    let rt = newRuntime()
    var outcome = RuntimeOutcome(action: kaNone)
    rt.runMenuAction(AboutAction, outcome)
    check rt.app.content.open
    discard rt.handleToken("\x1b", 0)
    check not rt.app.content.open
