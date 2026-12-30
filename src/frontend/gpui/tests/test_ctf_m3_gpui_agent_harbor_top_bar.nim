## test_ctf_m3_gpui_agent_harbor_top_bar.nim — CTF-M3, the window's half of
## slice 3b: the top bar's Agent Harbor item and the opened Agent Harbor
## sessions' tabs in GPUI's caption bar (manager decisions D88, one strip,
## and D91, the editor's tab while Agent Harbor tabs are open).
##
## As the terminal's (`tui/app/views/top_bar.nim`): the item says how many
## sessions are listed, opens the session list, and gives up words before it
## gives up its place (its short form); an Agent Harbor session's tab is
## drawn even when it is the strip's only tab, with its close control.
##
## Pure functions over the shared ViewModels (`gpuiTopBarLayout`,
## `topBarHitAt`, `agentHarborMenuAnchor`); the strip's tabs are built the way
## the window builds them, from the welcome tabs (`stripTabsOf`). No mocks,
## no window.

import std/unittest

import codetracer_embed
import headless_app/headless_app
import headless_app/welcome_tabs
import ../window_geometry
import ../window_top_bar

proc menu(): MenuVM = newMenuVM(nativeFrontEndMenu("calc"))

proc item(full, short: string): GAgentHarborItem =
  GAgentHarborItem(full: full, short: short)

const
  Full = "2 Agent Harbor sessions"
  Short = "2 AH"

proc noOverlap(lay: GTopLayout): bool =
  ## Left to right, no part over another, except a tab's close control,
  ## which sits inside its tab. The tabs that do not fit leave the bar's
  ## line for rows above it (CTF-M3 slice 4e), so each row, and the line,
  ## is checked on its own: parts on different rows share columns.
  result = true
  var prevOf: seq[(int, PxRect)]
  for s in lay.segs:
    if s.part == gtTabClose or s.rect.w == 0: continue
    var k = -1
    for i, (y, _) in prevOf:
      if y == s.rect.y: k = i
    if k < 0:
      prevOf.add (s.rect.y, s.rect)
    else:
      let prev = prevOf[k][1]
      if s.rect.x < prev.x + prev.w: return false
      prevOf[k][1] = s.rect

proc agentStrip(editorTitle: string): seq[SessionTabView] =
  ## The strip with one opened Agent Harbor session, built as the window
  ## builds it.
  let app = newHeadlessApp()
  var w = initWelcomeTabs()
  discard w.openAgentSessionTab("s1", "Fix the uploader", "running")
  app.stripTabsOf(w, editorTitle = editorTitle)

suite "CTF-M3 GPUI: the top bar's Agent Harbor item":

  test "a wide window draws the item's full text after the tabs, and a press on it is the item":
    let lay = gpuiTopBarLayout(menu(), newOmnibarVM(), @[], 1920,
                               canAddTab = true, agentHarbor = item(Full, Short))
    let s = lay.segOf(gtAgentHarbor)
    check s.rect.w > 0
    check lay.agentHarborText == Full
    check s.rect.w >= textPx(Full)
    # After the "+", inside the band.
    check s.rect.x >= lay.segOf(gtTabAdd).rect.x + lay.segOf(gtTabAdd).rect.w
    check s.rect.x + s.rect.w <= lay.band.x + lay.band.w
    check lay.noOverlap
    let hit = lay.topBarHitAt(s.rect.x + s.rect.w div 2, s.rect.y + s.rect.h div 2)
    check hit.part == gtAgentHarbor

  test "with no text the bar is as it was":
    let before = gpuiTopBarLayout(menu(), newOmnibarVM(), @[], 1920,
                                  canAddTab = true)
    let after = gpuiTopBarLayout(menu(), newOmnibarVM(), @[], 1920,
                                 canAddTab = true, agentHarbor = item("", ""))
    check after.segOf(gtAgentHarbor).index == -1
    check after.agentHarborText == ""
    check after.segs == before.segs

  test "a narrow window keeps the item in its short form, and the window's buttons":
    let buttons: GWindowButtons = (@[], @[gwbMinimize, gwbMaximize, gwbClose])
    # Find the widest window in which the full text no longer fits.
    var width = 1920
    while width > 400:
      let lay = gpuiTopBarLayout(menu(), newOmnibarVM(), @[], width,
                                 canAddTab = true, windowButtons = buttons,
                                 agentHarbor = item(Full, Short))
      if lay.agentHarborText != Full: break
      width -= 10
    let lay = gpuiTopBarLayout(menu(), newOmnibarVM(), @[], width,
                               canAddTab = true, windowButtons = buttons,
                               agentHarbor = item(Full, Short))
    check width > 400
    check lay.agentHarborText == Short
    check lay.segOf(gtAgentHarbor).rect.w >= textPx(Short)
    check lay.segOf(gtWindowButton, ord(gwbClose)).rect.w > 0
    check lay.segOf(gtMenuButton).rect.w == MenuButtonPx
    check lay.noOverlap

  test "a window too narrow for either form draws no item, and nothing overlaps":
    let lay = gpuiTopBarLayout(menu(), newOmnibarVM(), @[], 200,
                               agentHarbor = item(Full, Short))
    check lay.agentHarborText == ""
    check lay.segOf(gtAgentHarbor).index == -1
    check lay.noOverlap

  test "the session list opens under the item":
    let lay = gpuiTopBarLayout(menu(), newOmnibarVM(), @[], 1920,
                               agentHarbor = item(Full, Short))
    let s = lay.segOf(gtAgentHarbor)
    let (x, y) = lay.agentHarborMenuAnchor()
    check x == s.rect.x
    check y == s.rect.y + s.rect.h

suite "CTF-M3 GPUI: Agent Harbor session tabs in the caption bar (D88, D91)":

  test "one opened Agent Harbor session's tab is drawn alone, with its close control":
    let tabs = agentStrip("")
    check tabs.len == 1
    let lay = gpuiTopBarLayout(menu(), newOmnibarVM(), tabs, 1920)
    check lay.segOf(gtTab, 0).rect.w > 0
    check lay.segOf(gtTabClose, 0).rect.w > 0
    # Without an Agent Harbor tab a lone tab stays hidden, as before.
    let plain = @[SessionTabView(title: "calc", active: true)]
    check gpuiTopBarLayout(menu(), newOmnibarVM(), plain, 1920)
      .segOf(gtTab, 0).index == -1

  test "a session's long title does not push the item off the bar":
    # Measured in the window on 2026-11-27 (1440 px, a recording and one
    # opened session): a tab as wide as its prompt left no room for the
    # item, so the sessions still waiting could not be reached. Every tab of
    # the strip is at most 10em (`CaptionStripPx.tabMax`, the web's
    # `.session-tab` `max-width`), its title elided.
    let long = "Migrate the CI runners to the ephemeral fleet and retire " &
               "the long-lived builders"
    let tabs = @[SessionTabView(title: "calc-2f0db4f45192", closable: true),
                 SessionTabView(title: long, active: true, closable: true,
                                agentSession: true)]
    let lay = gpuiTopBarLayout(menu(), newOmnibarVM(), tabs, 1440,
                               canAddTab = true, agentHarbor = item(Full, Short))
    check lay.segOf(gtTab, 1).rect.w > 0
    check lay.segOf(gtTab, 1).rect.w <= CaptionStripPx.tabMax
    check lay.agentHarborText.len > 0
    check lay.segOf(gtAgentHarbor).rect.w > 0
    check lay.noOverlap
    # A recording's tab is drawn as wide as the session's: the strip's tabs
    # are alike, as the web's are.
    check lay.segOf(gtTab, 0).rect.w == lay.segOf(gtTab, 1).rect.w

  test "in Edit mode the editor's tab comes first, without a close control":
    let tabs = agentStrip("main.nim")
    check tabs.len == 2
    let lay = gpuiTopBarLayout(menu(), newOmnibarVM(), tabs, 1920)
    let editor = lay.segOf(gtTab, 0)
    let agent = lay.segOf(gtTab, 1)
    check editor.rect.w > 0 and agent.rect.w > 0
    check editor.rect.x < agent.rect.x
    check lay.segOf(gtTabClose, 0).index == -1
    check lay.segOf(gtTabClose, 1).rect.w > 0
    check lay.noOverlap
