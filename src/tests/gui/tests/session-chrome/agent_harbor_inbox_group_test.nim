## The desktop app's caption bar: the inbox group (CTF-M7 slice 4b, the
## Electron side; CTF-P1d step 8, D32), as in the terminal and the GPUI
## window:
##   * the group comes after the Agent Harbor item: the bell, Previous and
##     Next, and the auto-switch mark while auto-switch is on;
##   * the bell carries the count while something waits, inked by its role,
##     and its tooltip and accessible name are the shared words; with
##     nothing waiting it is muted and has no count;
##   * a press on the bell opens the popover, Previous and Next step; a
##     disabled step is drawn disabled and its press does nothing;
##   * a group that is not shown is not drawn, and the bar is as before.
##
## The renderer-generic view over IsoNim's mock DOM (`isonim/testing/mock_dom`),
## as `agent_harbor_session_tabs_test.nim` checks the same view. No mocks of
## the view itself.

import std/[strutils, tables, unittest]
import isonim/testing/mock_dom
import views/isonim_session_tabs_view

proc findAllByClass(node: MockNode; cls: string): seq[MockNode] =
  if node.kind == mnkElement:
    for part in node.attributes.getOrDefault("class", "").split(' '):
      if part == cls:
        result.add(node)
        break
  for child in node.children:
    result.add(findAllByClass(child, cls))

proc textOf(node: MockNode): string =
  if node.kind == mnkText: return node.text
  for child in node.children: result.add textOf(child)

proc childIndex(parent, child: MockNode): int =
  for i, c in parent.children:
    if c == child: return i
  -1

proc click(node: MockNode) = node.fireEvent("click")

proc only(bar: MockNode; cls: string): MockNode =
  let found = bar.findAllByClass(cls)
  doAssert found.len == 1, cls & ": " & $found.len
  found[0]

proc panel(group: InboxGroupRecord; callbacks = SessionTabsCallbacks()): MockNode =
  renderSessionTabsPanel[MockRenderer, MockNode](MockRenderer(),
    @[SessionTabRecord(label: "calc")], 0, callbacks = callbacks,
    agentHarbor = AgentHarborItemRecord(text: "2 Agent Harbor sessions"),
    inboxGroup = group)

const Waiting = InboxGroupRecord(shown: true, badge: "3", badgeRole: "warning",
  prevEnabled: true, nextEnabled: true,
  bellTitle: "3 tasks need input · Alt+] next · Alt+[ previous",
  prevTitle: "Previous item (Alt+[)", nextTitle: "Next item (Alt+])")

suite "CTF-M7 Electron: the caption bar's inbox group":
  test "the group comes after the Agent Harbor item: bell, Previous, Next":
    let bar = panel(Waiting)
    let group = bar.only(SessionTabInboxGroupClass)
    check bar.childIndex(group) > bar.childIndex(bar.only(SessionTabAgentHarborClass))
    check group.children.len == 3
    check group.childIndex(group.only(SessionTabInboxBellClass)) == 0
    check group.childIndex(group.only(SessionTabInboxPrevClass)) == 1
    check group.childIndex(group.only(SessionTabInboxNextClass)) == 2
    check group.findAllByClass(SessionTabInboxAutoClass).len == 0

  test "the bell carries the count, inked by its role, and the shared words":
    let bell = panel(Waiting).only(SessionTabInboxBellClass)
    let badge = bell.only(SessionTabInboxBadgeClass)
    check badge.textOf == "3"
    check "warning" in badge.attributes.getOrDefault("class")
    check bell.attributes.getOrDefault("title") == Waiting.bellTitle
    check bell.attributes.getOrDefault("aria-label") == Waiting.bellTitle
    check "muted" notin bell.attributes.getOrDefault("class")

  test "with nothing waiting the bell is muted and has no count":
    var quiet = Waiting
    quiet.badge = ""
    quiet.muted = true
    quiet.nextEnabled = false
    let bell = panel(quiet).only(SessionTabInboxBellClass)
    check "muted" in bell.attributes.getOrDefault("class")
    check bell.findAllByClass(SessionTabInboxBadgeClass).len == 0

  test "Previous and Next carry their words and step; the bell opens the popover":
    var bells, prevs, nexts = 0
    proc onBell() = inc bells
    proc onPrevious() = inc prevs
    proc onNext() = inc nexts
    let bar = panel(Waiting, SessionTabsCallbacks(onInboxBell: onBell,
      onInboxPrevious: onPrevious, onInboxNext: onNext))
    let prev = bar.only(SessionTabInboxPrevClass)
    let next = bar.only(SessionTabInboxNextClass)
    check prev.attributes.getOrDefault("title") == Waiting.prevTitle
    check next.attributes.getOrDefault("title") == Waiting.nextTitle
    check prev.textOf == InboxPreviousGlyph
    check next.textOf == InboxNextGlyph
    bar.only(SessionTabInboxBellClass).click()
    prev.click()
    next.click()
    next.click()
    check (bells, prevs, nexts) == (1, 1, 2)

  test "a disabled step is drawn disabled and its press does nothing":
    var nexts = 0
    var idle = Waiting
    idle.nextEnabled = false
    proc onNext() = inc nexts
    let bar = panel(idle, SessionTabsCallbacks(onInboxNext: onNext))
    let next = bar.only(SessionTabInboxNextClass)
    check next.attributes.hasKey("disabled")
    check not bar.only(SessionTabInboxPrevClass).attributes.hasKey("disabled")
    next.click()
    check nexts == 0

  test "auto-switch on: the mark is drawn after Next":
    var on = Waiting
    on.autoOn = true
    let group = panel(on).only(SessionTabInboxGroupClass)
    let mark = group.only(SessionTabInboxAutoClass)
    check mark.textOf == "auto"
    check group.childIndex(mark) == 3

  test "a group that is not shown is not drawn":
    let bar = panel(InboxGroupRecord())
    check bar.findAllByClass(SessionTabInboxGroupClass).len == 0
