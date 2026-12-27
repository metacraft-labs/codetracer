## test_ctf_m6_gpui_session_changes.nim -- CTF-M6: an opened Agent Harbor
## session's changes in the GPUI window (Agent-Harbor-Front-End.md "A
## session's changes in its tab"): the tab shows its activity first and asks
## for no changes; `c` or a press on `Changes` shows the session's Changes
## panel, read from the server; the panel takes the keys and the wheel; `c`
## or a press on `Activity` returns; closing the tab, or the server removing
## the session, ends the panel; a failed read is told, and is tried again when
## the changes are shown again.
##
## The window's host procedures (`gpui/host/agent_harbor_window`), driven as
## the window's loop drives them, over the source the window builds, and the
## tab drawn as the window draws it into isonim-gpui's shadow tree.
##
## Test doubles, and why each is justified:
##
## - `test_support/fake_inbox_harbor` is a fake Agent Harbor server: a real
##   one cannot be told to hold a session with a known change without
##   running an agent, and the released `ah` serves no `/changes` route. Its
##   header says what it serves. What a real server answers is not shown by
##   these cases.
##
## Checks sit outside closures: a `check` inside one records its failure in
## a global and the case still reports OK.

import std/[monotimes, os, sequtils, strutils, times, unittest]
import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree
import nim_agents_isonim_viewmodels
import headless_app/welcome_tabs
import test_support/fake_inbox_harbor

import ../agent_harbor/[ah_agent_session_tab, ah_changes_inbox_parts, ah_changes_panel]
import ../host/agent_harbor_window
from ../../viewmodel/input/element_press import OperationAttribute
from ../../viewmodel/views/agent_harbor_changes_inbox_words import ChangesOpenFileOperation
import ../app/edit_arm   # `GpuiDelivery`: the window's router's delivery
import viewmodel/keymap/[base_keymaps, context_keys, keymap_router, editing_keymap]

const
  BodyWidthPx = 1200
  BodyHeightPx = 420
    ## Low enough that the Code tab's content is taller than its region.

let r = GpuiRenderer()

proc newWindow(fake: FakeHarbor): AgentHarborWindow =
  newAgentHarborWindow(newAgentHarborSource(AgentHarborServerChoice(
    found: true, baseUrl: fake.baseUrl, origin: soConfiguration)))

proc tickUntil(w: AgentHarborWindow; tabs: var WelcomeTabs;
               done: proc(): bool; seconds = 15): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard w.tick(tabs)
    if done(): return true
    sleep(10)
  false

proc key(w: AgentHarborWindow; tabs: WelcomeTabs; chord: string): bool =
  ## `chord` pressed in the window: resolved where the window's keys resolve
  ## and run as the window runs it.
  var router = initKeymapRouter(bkCua, GpuiDelivery)
  w.runActivityKey(tabs, router.route(SessionFacts(), w.activityScopePath(tabs),
                                      nmNormal, chord, 0))

proc collect(node: GpuiElement; name: string; into: var seq[GpuiElement]) =
  if node.isNil: return
  if getAttribute(node, name).len > 0: into.add node
  for i in 0 ..< childCount(node): collect(nthChild(node, i), name, into)

proc all(root: GpuiElement; fact: string): seq[GpuiElement] =
  collect(root, "data-ah-" & fact, result)

proc attr(e: GpuiElement; name: string): string = getAttribute(e, "data-ah-" & name)

proc draw(w: AgentHarborWindow; tabs: WelcomeTabs): GpuiElement =
  ## The shown tab as `main.drawAgentHarborTab` draws it.
  gpui_reset_tree()
  result = r.createElement("div")
  let changes = w.shownChanges(tabs)
  r.drawAgentSessionTab(result, w.shownView(tabs), ahPalette(dmDark),
    timeline = w.shownTimeline(tabs), bodyWidthPx = BodyWidthPx, bodyHeightPx = BodyHeightPx,
    onShowPart = (proc(part: SessionPart) = discard w.showPart(tabs, part)),
    changes = changes, changesCtx = w.shownChangesContext(tabs),
    changesScroll = w.shownChangesScroll(tabs),
    changesPress = (if changes.isNil: nil else: changesPresses(changes)))

proc pressPart(w: AgentHarborWindow; tabs: WelcomeTabs; part: SessionPart) =
  for e in w.draw(tabs).all("session-part"):
    if e.attr("session-part") == $part: fireEvent(e, "mousedown")

proc shownParts(root: GpuiElement): seq[string] =
  for e in root.all("session-part"):
    result.add e.attr("session-part") & (if e.attr("active") == "true": "*" else: "")

template withOpenTab(body: untyped) =
  ## item-a's session opened and shown over a fresh fake: `w`, `tabs`, `id`.
  let fake = startFake()
  defer: fake.stop()
  let w {.inject.} = newWindow(fake)
  defer: w.close()
  var tabs {.inject.} = initWelcomeTabs()
  let id {.inject.} = sessionOf("item-a")
  # An open is refused while the listing is read again, which the inbox
  # stream's first answers ask for at a time of their own: tried until taken.
  var why = ""
  let opened = w.tickUntil(tabs, proc(): bool =
    why = w.openSession(tabs, id)
    why == "")
  let loaded = w.tickUntil(tabs, proc(): bool =
    let t = w.shownTimeline(tabs)
    not t.isNil and t.state.val == asReady)
  check why == ""
  check opened
  check loaded
  if loaded: body

template withChanges(vm, shown, body: untyped) =
  ## `body` over the Changes panel `shown`, as `vm`; without one the test
  ## fails here, not at the first read of it.
  let vm = shown
  check not vm.isNil
  if not vm.isNil: body

suite "CTF-M6 GPUI: an opened session's changes in its tab":
  test "the activity first, with no change read; c shows the changes, read then; c returns":
    withOpenTab:
      # Each draw resets the shadow tree, so a drawing is read before the next.
      let before = w.draw(tabs)
      let partsBefore = before.shownParts
      let activitiesBefore = before.all("session-activity").len
      let panelsBefore = before.all("session-changes").len
      let readBefore = changesRead().len
      let partBefore = w.shownPart(tabs)
      let shown = w.key(tabs, "c")
      withChanges(vm, w.shownChanges(tabs)):
        let ready = w.tickUntil(tabs, proc(): bool = vm.state.val == asReady)
        let drawn = w.draw(tabs)
        let partsDrawn = drawn.shownParts
        let activitiesDrawn = drawn.all("session-activity").len
        let tabsDrawn = drawn.all("changes-tab").len
        let textDrawn = drawn.textContent
        let back = w.key(tabs, "c")
        let after = w.draw(tabs)
        let again = w.key(tabs, "c")
        let kept = w.shownChanges(tabs)
        # Read at the first showing and again at the second.
        let readTwice = w.tickUntil(tabs, proc(): bool =
          changesRead().count("/api/v1/sessions/" & id & "/changes") == 2)
        check partBefore == spActivity
        check partsBefore == @["Activity*", "Changes"]
        check activitiesBefore == 1
        check panelsBefore == 0
        check readBefore == 0
        check shown
        check ready
        check partsDrawn == @["Activity", "Changes*"]
        check activitiesDrawn == 0
        check tabsDrawn == 4
        check ChangedPath in textDrawn
        check back
        check after.all("session-activity").len == 1
        check after.all("session-changes").len == 0
        check again
        check kept == vm
        check readTwice

  test "a press on a part's name shows it":
    withOpenTab:
      w.pressPart(tabs, spChanges)
      let toChanges = w.shownPart(tabs)
      w.pressPart(tabs, spChanges)
      let still = w.shownPart(tabs)
      w.pressPart(tabs, spActivity)
      check toChanges == spChanges
      check still == spChanges
      check w.shownPart(tabs) == spActivity

  test "the changes take the keys and the wheel":
    withOpenTab:
      discard w.key(tabs, "c")
      withChanges(vm, w.shownChanges(tabs)):
        let ready = w.tickUntil(tabs, proc(): bool = vm.state.val == asReady)
        for _ in 1 .. 3: discard w.key(tabs, "Right")
        let tab = vm.activeTab.val
        let entered = w.key(tabs, "Down") and w.key(tabs, "Enter")
        let read = w.tickUntil(tabs, proc(): bool =
          vm.fileDiff(ChangedPath).state == fdLoaded)
        discard w.draw(tabs)
        let scroll = w.shownChangesScroll(tabs)
        let region = scroll.regionOf(ChangesRegionKey)
        let paged = w.key(tabs, "PageDown")
        discard w.draw(tabs)
        let pagedTo = scroll.regionOf(ChangesRegionKey).topPx
        let wheeled = w.wheelActivity(tabs, BodyWidthPx, BodyHeightPx, -1000)
        discard w.draw(tabs)
        # A key neither the panel nor its scope takes is the window's.
        let f1 = w.key(tabs, "F1")
        check ready
        check tab == rtCode
        check entered
        check read
        check region.contentPx > region.viewPx
        check paged
        check pagedTo > 0
        check wheeled
        check scroll.regionOf(ChangesRegionKey).topPx == 0
        check not f1

  test "a file left open is open with its diff when the tab returns to the changes":
    withOpenTab:
      discard w.key(tabs, "c")
      withChanges(vm, w.shownChanges(tabs)):
        let ready = w.tickUntil(tabs, proc(): bool = vm.state.val == asReady)
        discard w.key(tabs, "Down")
        discard w.key(tabs, "Enter")
        let loaded = w.tickUntil(tabs, proc(): bool =
          vm.fileDiff(ChangedPath).state == fdLoaded)
        discard w.key(tabs, "c")
        discard w.key(tabs, "c")
        let dropped = vm.fileDiff(ChangedPath).state
        let again = w.tickUntil(tabs, proc(): bool =
          vm.state.val == asReady and vm.fileDiff(ChangedPath).state == fdLoaded)
        check ready
        check loaded
        check dropped != fdLoaded
        check again
        check vm.selectedFile.val == ChangedPath

  test "a press on Open in editor says it is not available yet":
    withOpenTab:
      discard w.key(tabs, "c")
      withChanges(vm, w.shownChanges(tabs)):
        let ready = w.tickUntil(tabs, proc(): bool = vm.state.val == asReady)
        discard w.key(tabs, "Down")
        discard w.key(tabs, "Enter")
        discard w.tickUntil(tabs, proc(): bool = vm.fileDiff(ChangedPath).state == fdLoaded)
        let none = w.takeChangesRequest(tabs)
        var pressed = 0
        var carrying: seq[GpuiElement]
        collect(w.draw(tabs), OperationAttribute, carrying)
        for e in carrying:
          if getAttribute(e, OperationAttribute) == ChangesOpenFileOperation and pressed == 0:
            fireEvent(e, "mousedown")
            inc pressed
        let asked = w.takeChangesRequest(tabs)
        check ready
        check none == ""
        check pressed == 1
        check asked == NotFromChangesYetText
        check w.takeChangesRequest(tabs) == ""

  test "a failed read is told once; shown again, it is read again":
    withOpenTab:
      failChanges.store(true)
      discard w.key(tabs, "c")
      var why = ""
      let said = w.tickUntil(tabs, proc(): bool =
        why = w.takeChangesFailure()
        why.len > 0)
      withChanges(vm, w.shownChanges(tabs)):
        let settled = w.tickUntil(tabs, proc(): bool = vm.state.val == asReady)
        let failedFiles = vm.files.len
        failChanges.store(false)
        discard w.key(tabs, "c")
        discard w.key(tabs, "c")
        let read = w.tickUntil(tabs, proc(): bool =
          vm.state.val == asReady and vm.files.len == 1)
        check said
        check ChangesFailure in why
        check settled
        check failedFiles == 0
        check read

  test "the server removing the session ends its panel":
    withOpenTab:
      discard w.key(tabs, "c")
      let made = not w.shownChanges(tabs).isNil
      removeSession(id)
      let ended = w.tickUntil(tabs, proc(): bool = w.source.changesOf(id).isNil)
      check made
      check ended
      check tabs.agentTabIndex(id) < 0

  test "each tab keeps its own part, and closing a tab ends its panel":
    withOpenTab:
      discard w.key(tabs, "c")
      let other = sessionOf("item-b")
      discard w.openSession(tabs, other)
      discard w.tick(tabs)
      let otherPart = w.shownPart(tabs)
      discard w.closeSessionTab(tabs, tabs.agentTabIndex(id))
      discard w.tick(tabs)
      let ended = w.source.changesOf(id)
      discard w.openSession(tabs, id)
      discard w.tick(tabs)
      check otherPart == spActivity
      check ended.isNil
      check w.shownPart(tabs) == spActivity
      check w.shownChanges(tabs).isNil

  test "a window with no server has no part to show":
    let w = newAgentHarborWindow(nil)
    var tabs = initWelcomeTabs()
    check not w.showPart(tabs, spChanges)
    check w.shownChanges(tabs).isNil
    check w.activityScopePath(tabs).len == 0
