## CTF-M3 slice 4e, the terminal, in Edit mode: the session strip's `+N`
## menu lists the tabs its chip hides, counting the editor's own tab
## (manager decision D91) as the strip does.
##
## In Edit mode, while an Agent Harbor session's tab is open, the strip
## starts with the editor's tab (`stripTabsOf`'s `editorTitle`). The fit's
## `hiddenTabs` are indexes into THAT strip, so the menu must be built from
## it too. Built from the strip without the editor's tab, every entry shows
## the label of the tab after the one it opens, and the last hidden tab has
## no entry at all, while choosing an entry still opens the tab its index
## names.
##
## Through the product's own entry point, `TuiRuntime.handleToken`, with the
## bytes a terminal sends for a left press and release (SGR mouse) on the
## chip's cell, and `shellScreenOf` for the layout the frame is drawn from.
## No Agent Harbor server is needed: the tabs are opened through the
## runtime's own `openAgentSessionTab`, the entry the terminal's Agent
## Harbor source calls when the operator opens a session, and nothing here
## reads a session's contents. No mocks.
##
## Falsifying mutation: build the menu in `runtime.toggleOverflowMenu` from
## `stripTabsOf(welcomeTabs)` without `editorTabTitle`; the labels compare
## unequal from the first entry on and the last hidden tab is missing.

import std/unittest

import codetracer_embed
import headless_app/context_menu_model
import headless_app/session_tabs
import headless_app/sessions_bar_config
import headless_app/welcome_tabs
import ../app/edit_binding
import ../app/runtime
import ../app/tui_app
import ../app/theme/capabilities
import ../app/views/shell
import ../app/views/top_bar
import ../../viewmodel/keymap/editing_keymap

const
  Cols = 140
    ## Wider than 100 columns, where the top bar keeps an opened Agent Harbor
    ## session's tab on a row of its own (the fit's rule 8): here the strip
    ## must overflow into the chip on the bar's line.
  Rows = 40
  Sessions = 12
    ## Far more tabs than the line holds at 140 columns beside the Edit
    ## toolbar, so several hide behind the chip.

proc caps(): TerminalCapabilities =
  ## A FIXED environment, never `getEnv`.
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc editRuntime(): TuiRuntime =
  ## A runtime in Edit mode under the CUA base, as the shipped binary
  ## starts one (`test_ctf_m3_agent_harbor_tui`'s Edit-mode case).
  let app = newTuiApp()
  app.modes = initModeRegister(pmEdit)
  app.editSession = newEditSession(bkCua)
  result = newTuiRuntime(app, caps(), Cols, Rows)
  discard result.enableLayoutBinding()
  result.refreshMenuForKeymap()

proc click(rt: TuiRuntime; row, col: int) =
  ## A left press and its release at screen cell (`row`, `col`), 0-based.
  discard rt.handleToken("\e[<0;" & $(col + 1) & ";" & $(row + 1) & "M", 0)
  discard rt.handleToken("\e[<0;" & $(col + 1) & ";" & $(row + 1) & "m", 0)

suite "CTF-M3 4e terminal, Edit mode: the +N menu counts the editor's tab":
  test "each entry is the hidden strip tab's, the last hidden tab included":
    let rt = editRuntime()
    var outcome = RuntimeOutcome()
    for i in 0 ..< Sessions:
      rt.openAgentSessionTab("overflow-session-" & $i,
                             "agent task " & $i, "", outcome)
    # The user's `sessionsBarOverflow: popup`: the tabs that do not fit stay
    # behind the chip on the bar's line.
    rt.app.sessionsBar.overflow = sboPopup
    # The editor shown, as after a press on its tab (that press is
    # `test_ctf_m3_agent_harbor_tui`'s): the active tab is then the strip's
    # first, so the tabs the chip hides run to the strip's end and the last
    # of them is the one a menu built off by one leaves out. Set directly
    # because the editor's tab need not be drawn while the last session's
    # tab is the active one.
    rt.app.welcomeTabs.active = -1
    check not rt.app.welcomeTabs.welcomeShown

    let strip = rt.app.shell.stripTabsOf(rt.app.welcomeTabs,
                                         rt.app.editorTabTitle)
    check rt.app.editorTabTitle == "Editor"
    check strip.len == Sessions + 1
    check strip[0].label == "Editor"

    let lay = rt.shellScreenOf().topBarLayout
    check lay.hiddenTabs.len > 0
    # The precondition that makes an off-by-one menu lose an entry: the
    # strip's last tab is behind the chip.
    if lay.hiddenTabs.len > 0:
      check lay.hiddenTabs[^1] == strip.high
    # The chip, or the active tab where the chip gave way to it (the fit's
    # rule 6): either is what the user presses to open the menu.
    let target = if lay.menuFromActive: lay.segmentOf(tpTab, lay.activeTab)
                 else: lay.segmentOf(tpTabMore)
    check target.width > 0
    rt.click(target.row, target.col)

    check rt.app.contextMenu.open
    check rt.app.contextMenu.menu.kind == cmkSessionTabsOverflow
    let entries = rt.app.contextMenu.menu.entries
    check entries.len == lay.hiddenTabs.len
    for k, i in lay.hiddenTabs:
      checkpoint "hidden strip tab " & $i
      if k < entries.len:
        check entries[k].label == strip[i].label
        check entries[k].value == $i
    # The last hidden tab has its entry, called by its own label. (Off by
    # one, its label still appears, on the entry that opens the tab before
    # it; what goes missing is the entry that opens it, and the first hidden
    # tab's label.)
    var lastEntry = -1
    for k, e in entries:
      if e.value == $strip.high: lastEntry = k
    check lastEntry >= 0
    if lastEntry >= 0:
      check entries[lastEntry].label == strip[^1].label
    if lay.hiddenTabs.len > 0 and entries.len > 0:
      check entries[0].label == strip[lay.hiddenTabs[0]].label
