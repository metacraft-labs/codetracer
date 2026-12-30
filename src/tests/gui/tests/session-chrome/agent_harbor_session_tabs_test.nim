## The desktop app's caption tab bar with Agent Harbor sessions (CTF-M3 slice
## 3b, the Electron side; manager decisions D88 and D92).
##
## As in the terminal and the GPUI window
## (`spec/GUI/Multi-Window-Tab-Management.md` "Agent Harbor session tabs",
## `spec/GUI/Agent-Harbor-Front-End.md` "Connecting to Agent Harbor"):
##   * the bar's Agent Harbor item comes after the "+", says how many
##     sessions wait in the session list, and opens it;
##   * with no words for it the item is not drawn and the bar is as before;
##   * an opened Agent Harbor session is a tab of the one strip, drawn even
##     when it is the strip's only tab, always with its close control, and
##     marked as a session's tab, with the session's state as its tooltip;
##   * a recording's lone tab stays hidden, as before.
##
## The renderer-generic view over IsoNim's mock DOM (`isonim/testing/mock_dom`),
## as `session_tab_overflow_test.nim` checks the same view. No mocks of the
## view itself.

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

proc press(node: MockNode; callbacks: SessionTabsCallbacks;
           tabs: seq[SessionTabRecord] = @[]): bool =
  ## A press on `node` as the desktop's one pointer listener performs it: the
  ## operation the element carries (`runCarriedOperation`), with the bar's
  ## `callbacks` and `tabs`. The element holds no handler of its own: a press
  ## is routed (Input-Routing-And-Keymaps.md section 5.1).
  doAssert node.eventListeners.len == 0 and node.eventHandlers.len == 0,
    "an element of the bar handles its own press"
  runCarriedOperation(callbacks, tabs, proc(name: string): string =
    node.attributes.getOrDefault(name))

proc panel(tabs: seq[SessionTabRecord]; item = AgentHarborItemRecord();
           callbacks = SessionTabsCallbacks()): MockNode =
  renderSessionTabsPanel[MockRenderer, MockNode](MockRenderer(), tabs, 0,
    callbacks = callbacks, agentHarbor = item)

suite "CTF-M3 Electron: the caption bar's Agent Harbor item":
  test "the item comes after the \"+\", with its words, and a press opens the session list":
    var opened = 0
    let callbacks = SessionTabsCallbacks(onAgentHarbor: proc() = inc opened)
    let bar = panel(@[SessionTabRecord(label: "calc")],
      AgentHarborItemRecord(text: "2 Agent Harbor sessions",
                            tooltip: "Sessions waiting in the session list"),
      callbacks)
    let items = bar.findAllByClass(SessionTabAgentHarborClass)
    check items.len == 1
    check items[0].textOf == "2 Agent Harbor sessions"
    check items[0].attributes.getOrDefault("title") ==
      "Sessions waiting in the session list"
    let add = bar.findAllByClass("session-tab-add")[0]
    check bar.childIndex(items[0]) > bar.childIndex(add)
    check items[0].press(callbacks)
    check opened == 1

  test "with no words the item is not drawn, and the bar is as before":
    let tabs = @[SessionTabRecord(label: "calc"), SessionTabRecord(label: "ruby")]
    let bar = panel(tabs)
    check bar.findAllByClass(SessionTabAgentHarborClass).len == 0
    check bar.attributes.getOrDefault("class") == tabBarClass(tabs)

suite "CTF-M3 Electron: Agent Harbor session tabs in the caption bar (D88)":
  test "one opened session's tab is drawn alone, with its close control":
    var closed: seq[int]
    let tabs = @[SessionTabRecord(label: "Fix the uploader", agentSession: true,
                                  tooltip: "running")]
    let callbacks = SessionTabsCallbacks(onClose: proc(i: int) = closed.add i)
    let bar = panel(tabs, callbacks = callbacks)
    check tabBarClass(tabs) != SessionTabBarSingleClass
    let tab = bar.findAllByClass(SessionTabAgentSessionClass)
    check tab.len == 1
    check tab[0].attributes.getOrDefault("title") == "running"
    let close = bar.findAllByClass("session-tab-close")
    check close.len == 1
    check close[0].press(callbacks, tabs)
    check closed == @[0]

  test "a recording's lone tab stays hidden, as before":
    let tabs = @[SessionTabRecord(label: "calc")]
    check tabBarClass(tabs) == SessionTabBarSingleClass
    check panel(tabs).findAllByClass("session-tab-close").len == 0

  test "beside a recording, the session's tab is marked and both can be closed":
    let tabs = @[SessionTabRecord(label: "calc"),
                 SessionTabRecord(label: "Fix the uploader", agentSession: true)]
    let bar = panel(tabs)
    check bar.findAllByClass(SessionTabAgentSessionClass).len == 1
    check bar.findAllByClass("session-tab-close").len == 2
    check bar.findAllByClass("session-tab").len == 2
