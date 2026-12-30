## The web Inbox panel's stepper flag (`renderAgentHarborInboxPanel(stepper =
## …)`): off, the panel draws no Previous / Next group and its rows follow
## the header, for a host whose own controls step the same cursor (the
## sessions bar's inbox popover, CTF-P1d step 8 D34). On, the default,
## nothing changes: the group is drawn as it always was.
##
## No doubles: the populated synthetic inbox (`synthetic_inbox`), the inbox
## viewmodel and the production view over IsoNim's mock DOM
## (`isonim/testing/mock_dom`), as the session-tab tests check their view.

import std/[strutils, tables, unittest]
import isonim/core/owner
import isonim/testing/mock_dom
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/synthetic_inbox
import ../../views/isonim_agent_harbor_inbox_view

proc findAllByClass(node: MockNode; cls: string): seq[MockNode] =
  if node.kind == mnkElement:
    for part in node.attributes.getOrDefault("class", "").split(' '):
      if part == cls:
        result.add(node)
        break
  for child in node.children:
    result.add(findAllByClass(child, cls))

type Drawn = object
  steppers, steps, rows: int
  bodyClasses: seq[string]   ## the panel body's children, in order

proc drawn(stepper: bool): Drawn =
  var got: Drawn
  createRoot proc(disposeRoot: proc()) =
    let vm = newInboxVM(inboxFixture("populated"))
    vm.load()
    let panel =
      if stepper:
        renderAgentHarborInboxPanel[MockRenderer, MockNode](MockRenderer(), vm)
      else:
        renderAgentHarborInboxPanel[MockRenderer, MockNode](MockRenderer(), vm,
                                                            stepper = false)
    got.steppers = panel.findAllByClass("ah-inbox-stepper").len
    got.steps = panel.findAllByClass("ah-step").len
    got.rows = panel.findAllByClass("ah-inbox-list")[0].children.len
    for child in panel.findAllByClass("ah-inbox-body")[0].children:
      got.bodyClasses.add child.attributes.getOrDefault("class", "")
    vm.dispose()
    disposeRoot()
  got

suite "the web Inbox panel's stepper flag":
  test "on (the default): the Previous / Next group is drawn after the header":
    let on = drawn(true)
    check on.steppers == 1
    check on.steps == 2
    check on.bodyClasses.len >= 2
    check on.bodyClasses[0] == "ah-fleet-head"
    check on.bodyClasses[1] == "ah-inbox-stepper"

  test "off: no group, and the rows follow the header":
    let on = drawn(true)
    let off = drawn(false)
    check off.steppers == 0
    check off.steps == 0
    check off.rows == on.rows
    check off.rows > 0
    check off.bodyClasses[0] == "ah-fleet-head"
    check "ah-inbox-stepper" notin off.bodyClasses
    check off.bodyClasses.len == on.bodyClasses.len - 1
