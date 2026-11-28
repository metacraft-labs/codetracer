## The terminal Inbox panel's stepper flag (`drawInboxPanel(stepper = …)`):
## off, the panel draws no Previous / Next band and its rows start where the
## band was, for a host whose own controls step the same cursor (the sessions
## bar's inbox popover, CTF-P1d step 8 D34). On, the default, nothing changes:
## the CTF-P3 covers (`test_ctf_p3_tui_changes_inbox_cover.nim`) draw every
## Inbox story through the default and hold it to its viewmodel.
##
## No doubles: the populated synthetic inbox (`synthetic_inbox`), the inbox
## viewmodel and the production painter on a canvas, as the story host draws.

import std/unittest
import isonim/core/owner
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/synthetic_inbox

import ../agent_harbor/[ah_tui_canvas, ah_tui_inbox_panel]
import ../../viewmodel/views/agent_harbor_palette

proc drawn(stepper: bool): AhCanvas =
  var c = newAhCanvas(45, 40, ahPalette(dmDark))
  createRoot proc(disposeRoot: proc()) =
    let vm = newInboxVM(inboxFixture("populated"))
    vm.load()
    if stepper: c.drawInboxPanel(vm, 0, 0, 45, 40)
    else: c.drawInboxPanel(vm, 0, 0, 45, 40, stepper = false)
    vm.dispose()
    disposeRoot()
  c

proc firstItemRow(c: AhCanvas): int =
  let item = c.root.first("item")
  if item.isNil: -1 else: item.row

suite "the Inbox panel's stepper flag":
  test "on (the default): the Previous / Next band is drawn":
    let c = drawn(true)
    check c.root.all("inbox-step").len == 2
    check c.root.first("stepper") != nil

  test "off: no band, and the rows start one row higher":
    let on = drawn(true)
    let off = drawn(false)
    check off.root.all("inbox-step").len == 0
    check off.root.first("stepper").isNil
    check on.firstItemRow > 0
    check off.firstItemRow == on.firstItemRow - 1
