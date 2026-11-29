## CTF-M7 4b, web: the inbox group and the bell's popover as components a
## story frame can place, not only the desktop's caption bar (Note 657, for
## CTF-P1d step 8's sessions-bar frames):
##   * `renderInboxGroup` (`isonim_session_tabs_view`) draws the group on its
##     own: the bell with the count, Previous and Next;
##   * `renderAgentHarborInboxPopover` (`isonim_agent_harbor_inbox_view`) is
##     the popover's content: a header holding where the reader is and the
##     auto-switch toggle, then the Inbox panel without its own Previous /
##     Next group. The header follows the inbox.
##
## Test doubles, and why each is justified: the inbox is read from
## nim-agents-isonim-viewmodels' `inboxFixture` (`synthetic_inbox`), the
## scripted source the Agent Harbor stories run on; a unit test may not reach
## a server. The views draw into IsoNim's mock DOM (`isonim/testing/mock_dom`),
## as the other view tests do. Checks sit outside the reactive roots.

import std/[strutils, tables, unittest]
import isonim/core/owner
import isonim/testing/mock_dom
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/synthetic_inbox
import ../../views/[isonim_agent_harbor_inbox_view, isonim_session_tabs_view]

proc findAllByClass(node: MockNode; cls: string): seq[MockNode] =
  if node.kind == mnkElement:
    for part in node.attributes.getOrDefault("class", "").split(' '):
      if part == cls:
        result.add(node)
        break
  for child in node.children:
    result.add(findAllByClass(child, cls))

proc findAllByAttr(node: MockNode; attr: string): seq[MockNode] =
  if node.kind == mnkElement and node.attributes.hasKey(attr): result.add node
  for child in node.children: result.add findAllByAttr(child, attr)

proc textOf(node: MockNode): string =
  if node.kind == mnkText: return node.text
  for child in node.children: result.add textOf(child)

type Popover = object
  position, autoBefore, autoAfter: string
  headerFirst: bool
  steppers, rows: int

proc drawnPopover(): Popover =
  var got: Popover
  createRoot proc(disposeRoot: proc()) =
    let vm = newInboxVM(inboxFixture("populated"), cursorName = "default",
                        showPages = false)
    vm.load()
    discard vm.next()
    let root = renderAgentHarborInboxPopover[MockRenderer, MockNode](MockRenderer(), vm)
    let heads = root.findAllByClass("agent-harbor-inbox-popover-head")
    got.headerFirst = root.children.len >= 2 and heads.len == 1 and
                      root.children[0] == heads[0]
    let pos = root.findAllByAttr("data-ah-position")
    if pos.len > 0: got.position = pos[0].textOf
    let toggle = root.findAllByAttr("data-ah-auto-switch")
    if toggle.len > 0: got.autoBefore = toggle[0].attributes["data-ah-auto-switch"]
    vm.setAutoSwitch(true)
    let after = root.findAllByAttr("data-ah-auto-switch")
    if after.len > 0: got.autoAfter = after[0].attributes["data-ah-auto-switch"]
    got.steppers = root.findAllByClass("ah-inbox-stepper").len
    let lists = root.findAllByClass("ah-inbox-list")
    if lists.len > 0: got.rows = lists[0].children.len
    vm.dispose()
    disposeRoot()
  got

suite "CTF-M7 4b web: the inbox components":
  test "the popover: the header first, with the reader's place and the toggle":
    let p = drawnPopover()
    check p.headerFirst
    check p.position == "1 of 5"
    check p.autoBefore == "off"

  test "the popover's header follows the inbox":
    check drawnPopover().autoAfter == "on"

  test "the popover's panel has no Previous / Next group of its own, and its rows":
    let p = drawnPopover()
    check p.steppers == 0
    check p.rows == 5

  test "the group drawn on its own: the bell with the count, Previous and Next":
    let g = renderInboxGroup[MockRenderer, MockNode](MockRenderer(),
      InboxGroupRecord(shown: true, badge: "5", badgeRole: "warning",
                       prevEnabled: true, nextEnabled: true),
      SessionTabsCallbacks())
    check g.attributes.getOrDefault("class") == SessionTabInboxGroupClass
    check g.findAllByClass(SessionTabInboxBellClass).len == 1
    check g.findAllByClass(SessionTabInboxBadgeClass)[0].textOf == "5"
    check g.findAllByClass(SessionTabInboxPrevClass).len == 1
    check g.findAllByClass(SessionTabInboxNextClass).len == 1
