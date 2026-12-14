## test_plat48_gpui_window.nim — PLAT-48, **the GPUI window read from its own
## pixels**: the top bar (the shared menu, the nine debugger controls drawn as
## the desktop's marks, the omnibar), the footer's auto-hide strip and its
## reveal overlay, pin / unpin, and the TOP dock edge.
##
## The record `src/tests/visual/plat48-gpui-window.json` is MEASURED off a
## real window on a headless sway, driven by a real pointer device and real
## keys (`just plat48-gpui-window`, then `just plat48-gpui-window-record` —
## `ci/test/plat48_gpui_window.py` says what every frame is). This suite
## asserts over the committed measurement, the arrangement PLAT-40/41/44/45/47
## use: a compositor is not a CI dependency, the frames are.
##
## What a step DID is read from which pixels changed and from OCR. The
## window's own report — its session's tick, the ViewModel's highlight index,
## which stack a placed pane joined — is carried under
## `ticksReportedByWindow` / `reportedByWindow`, labelled, and is asserted
## only BESIDE the pixel evidence for the same step, never instead of it. The
## geometry sidecar's rectangles say where to look.
##
## The top-docked document of the last case is WRITTEN BY THE TERMINAL
## (`codetracer-tui` on `calc` in a pty, focus a pane with `1`, `:dock top`),
## not by the capture script.
##
## No mocks: a real window, a real compositor, a real pointer, real OCR, the
## real `calc` recording stepped by a real replay-server.

import std/[editdistance, json, os, strutils, unittest]
import ../../../common/assertion_tally

import codetracer_embed
import ct_docking_layout/layout_model
import headless_app/codetracer_panes
import ../app/pane_names

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  Record = "src/tests/visual/plat48-gpui-window.json"
  ExpectedAssertions = 137
    ## The real Top context-menu frame adds one settled-frame assertion;
    ## pin and unpin each assert that they did not navigate the debugger.

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())

proc arr(n: JsonNode): seq[int] =
  for v in n.getElems: result.add v.getInt

suite "PLAT-48: the GPUI window's top bar and auto-hide panels, read from its pixels":

  let rec = parseJson(readFile(repo / Record))

  test "every frame of the capture settled":
    var n = 0
    for k, v in rec["settled"]:
      checkpoint(k)
      ck v.getBool
      inc n
    ck n >= 20

  test "one root menu button; the shared tree's folders drawn in its popover":
    # PLAT-49: the desktop's menu — the band shows no folder title; the
    # first level is a popover below the root button.
    let band = rec["menuBandOcr"].getStr
    let ocr = rec["menuTitlesOcr"].getStr
    let tree = nativeFrontEndMenu("calc")
    for i in tree.visibleChildren():
      checkpoint(tree.children[i].label)
      ck ocr.contains(tree.children[i].label)
      ck not band.contains(tree.children[i].label)
    let rootPop = arr(rec["menuRoot"]["popover"])
    let button = arr(rec["menuRoot"]["button"])
    ck rootPop[0] == button[0]
    ck rootPop[1] >= button[1] + button[3]

  test "the button, then Debug: its popover drawn, Step Over's active Vim chord":
    let pop = arr(rec["menuOpen"]["popover"])
    let box = arr(rec["menuOpen"]["changedBox"])
    let rootPop = arr(rec["menuOpen"]["rootPopover"])
    ck rec["menuOpen"]["changed"].getInt > 10_000
    # Debug's popover opens BESIDE the first level (PLAT-49's cascade).
    ck pop[0] >= rootPop[0] + rootPop[2]
    # What changed is that popover (and the Debug row it hangs from),
    # nothing further down the window.
    ck box[0] + box[2] >= pop[0] + pop[2]
    ck box[1] + box[3] <= pop[1] + pop[3] + 40
    ck rec["menuStepOverOcr"].getStr.contains("Step Over")
    ck rec["menuStepOverOcr"].getStr.endsWith(" n")
    ck rec["menuStepOverShortcut"].getStr == "n"

  test "the pointer highlights, the keyboard moves on, a click chooses":
    let rep = rec["reportedByWindow"]
    # Hover over Step In: its row repainted (pixels), the ViewModel's
    # highlight on it (the window's report).
    ck rec["menuHover"]["stepInRowChanged"].getInt > 0
    ck rep["menuHoverHighlight"].getInt == 2
    # `Down` then moves the highlight to Step Out — and a pointer that did
    # not move does not take it back.
    ck rec["menuKey"]["stepOutRowChanged"].getInt > 0
    ck rep["menuKeyHighlight"].getInt == 3
    # Choosing Step Over closes the menu (the popover's pixels gone) and
    # moves the debugger.
    ck rec["menuChoose"]["popoverPixelsChanged"].getInt > 10_000
    ck rep["menuClosed"].getBool
    ck rec["ticksReportedByWindow"]["menu-choose"].getInt !=
       rec["ticksReportedByWindow"]["base"].getInt

  test "every control is drawn as the desktop's mark, and clicking it performs it":
    var inked = 0
    for c in TransportControls:
      checkpoint(c.id)
      ck rec["controlMarkInk"].hasKey(c.id)
      if rec["controlMarkInk"].hasKey(c.id) and
         rec["controlMarkInk"][c.id].getInt > 0:
        inc inked
    ck inked == TransportControls.len
    var seen: seq[string] = @[]
    for click in rec["controlClicks"]:
      let id = click["id"].getStr
      let before = click["before"].getInt
      let after = click["after"].getInt
      checkpoint(id & ": " & $before & " -> " & $after)
      seen.add id
      # Every click moved the debugger, and in the direction it names.
      ck after != before
      if id.startsWith("reverse-"):
        ck after < before
      elif id == "run-to-entry":
        ck after == 0
      else:
        ck after > before
    for c in TransportControls:
      ck c.id in seen

  test "a hovered control names itself and its chord":
    let ocr = rec["controlHoverOcr"].getStr
    ck ocr.contains("Next")
    ck ocr.contains("Next (n)")

  test "the omnibar: a tick query goes there, :sym lists the program's functions":
    ck rec["ticksReportedByWindow"]["omni-tick"].getInt == 42
    # The query as drawn in the field, and the first result as drawn.
    ck rec["omnibarQueryOcr"].getStr.contains(":sym add")
    ck rec["omnibarSymOcr"].getStr.startsWith("add")
    let rep = rec["reportedByWindow"]
    ck rep["omnibarQuery"].getStr == ":sym add"
    ck rep["omnibarSymResults"].len >= 1
    ck rep["omnibarSymResults"][0].getStr == "add"

  test "the footer strip is the shared default's docked panes":
    # The labels are read by OCR, which on some hosts misreads one letter of
    # the small caps ("PROELEMS"). A label counts as drawn when a line reads
    # it exactly, or within one edit of it while no other pane's label is
    # that close: a misread letter is tolerated, a different label is not.
    var vocabulary: seq[string]
    for k in PaneKind:
      vocabulary.add desktopTabTitle(k)
    for d in sharedDefaultDocked():
      vocabulary.add d.title
    proc drawn(ocr, title: string): bool =
      if ocr.contains(title): return true
      for raw in ocr.splitLines:
        let line = raw.strip
        if line.len == 0 or editDistanceAscii(line, title) > 1: continue
        var others = 0
        for v in vocabulary:
          if v != title and editDistanceAscii(line, v) <= 1: inc others
        if others == 0: return true
      false
    # The controls: one misread letter passes; another pane's label in its
    # place, or a reading as close to another label, does not.
    ck drawn("BUILD\nPROELEMS\nFIND IN FILES\nREQUESTS", "PROBLEMS")
    ck not drawn("BUILD\nTESTS\nFIND IN FILES\nREQUESTS", "PROBLEMS")
    ck not drawn("BUILD\nPROBLEMXX\nFIND IN FILES\nREQUESTS", "PROBLEMS")
    let ocr = rec["footerOcr"].getStr
    for d in sharedDefaultDocked():
      checkpoint(d.title)
      ck drawn(ocr, d.title)

  test "hover reveals the pane itself as an overlay; Esc restores every pixel":
    let rect = arr(rec["revealBottom"]["rect"])
    ck rect[2] > 0 and rect[3] > 0
    # An overlay: nothing outside it (and the strip that marks it) moved —
    # the tree did not reflow.
    ck rec["revealBottom"]["changedOutside"].getInt == 0
    # The pane's own content under its title, and the Unpin button.
    let ocr = rec["revealBottom"]["ocr"].getStr
    ck ocr.contains("Build Output")
    ck ocr.contains("Unpin")
    ck rec["revealEscChanged"].getInt == 0
    # The capture explicitly selects Vim: Ctrl+O is its docked-pane reveal
    # binding. Under CUA the same chord opens a file.
    ck rec["keyRevealOcr"].getStr.contains("Build Output")
    ck rec["reportedByWindow"]["keyReveal"].getStr == "buildOutput"

  test "pin docks the pane, unpin puts it back where it was":
    ck rec["ticksReportedByWindow"]["pinned"].getInt ==
       rec["ticksReportedByWindow"]["omni-tick"].getInt
    ck rec["ticksReportedByWindow"]["unpinned"].getInt ==
       rec["ticksReportedByWindow"]["pinned"].getInt
    # Pinned: its label is drawn in the footer strip.
    ck rec["pinnedFooterOcr"].getStr.contains(gpuiPaneName(paneState))
    # Unpinned: gone from the footer, drawn as a tab again — into the stack
    # it was pinned from, beside Scratchpad as in the shared default, not
    # appended to the root.
    ck not rec["unpinnedFooterOcr"].getStr.contains(gpuiPaneName(paneState))
    # State goes back IN FRONT of Scratchpad, where it was.
    let tabs = rec["unpinnedTabsOcr"].getStr
    ck tabs.contains(desktopTabTitle(paneState)) and
       tabs.contains(desktopTabTitle(paneScratchpad))
    ck tabs.find(desktopTabTitle(paneState)) < tabs.find(desktopTabTitle(paneScratchpad))
    let rep = rec["reportedByWindow"]
    ck rep["pinnedDocked"].getBool and rep["unpinnedPlaced"].getBool
    var stack: seq[string] = @[]
    for p in rep["unpinnedStack"]: stack.add p.getStr
    ck stack == @["state", "scratchpad"]

  test "the TOP edge: Pin to Top docks, the strip reveals, Esc restores, a drag back":
    let rep = rec["reportedByWindow"]
    ck rec["topStrip"]["ocr"].getStr.contains(gpuiPaneName(paneState))
    ck rep["topDocked"].getBool
    # The reveal from the top is the pane's own content, and nothing outside
    # it moved; Esc restores every pixel.
    ck rec["topReveal"]["ocr"].getStr.contains(gpuiPaneName(paneState))
    ck rep["topRevealPane"].getStr == "state"
    ck rec["topReveal"]["changedOutside"].getInt == 0
    ck rec["topEscChanged"].getInt == 0
    ck rep["topBackPlaced"].getBool

  test "a layout document the TERMINAL saved with a top-docked pane opens with its top strip":
    # The terminal's document docks exactly one pane at the top, and the
    # window's top strip draws that pane's name.
    let docked = rec["docTop"]["terminalTopDocked"]
    ck docked.len == 1
    var kind = paneEditor
    var known = false
    for k in PaneKind:
      if $k == docked[0].getStr:
        kind = k
        known = true
    ck known
    checkpoint("terminal docked " & docked[0].getStr & " (" &
               gpuiPaneName(kind) & ")")
    ck rec["docTop"]["ocr"].getStr.contains(gpuiPaneName(kind))
    ck rec["reportedByWindow"]["docTopSlots"].len == 1
    ck rec["reportedByWindow"]["docTopSlots"][0].getStr == docked[0].getStr

  whenEveryTestRan "every assertion ran":
    echo "CHECKS: " & $CHECKS
    check CHECKS == ExpectedAssertions
