## CTF-M7 slice 4b: the inbox popover's drawing (`drawInboxPopover`), the
## header CTF-P1d step 8 D34 gives it (where the reader is, and the
## auto-switch toggle), above CTF-P3's Inbox panel with no Previous / Next
## band of its own: the bar's group is the only one.
##
## No doubles: the populated synthetic inbox (`synthetic_inbox`), the inbox
## viewmodel and the production painters on a canvas, as the terminal's host
## draws the popover.

import std/unittest
import isonim/core/owner
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/synthetic_inbox

import ../agent_harbor/[ah_tui_canvas, ah_tui_inbox_popover]
import ../../viewmodel/views/agent_harbor_palette

const Cols = 45
const Rows = 24

proc header(c: AhCanvas): AhNode = c.root.first("inbox-popover-header")

suite "CTF-M7 4b: the inbox popover":
  test "the header says where the reader is; the panel below has no steps of its own":
    var before, after: AhCanvas
    var autoBefore, autoOn, autoOff = false
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxVM(inboxFixture("populated"))
      vm.load()
      before = newAhCanvas(Cols, Rows, ahPalette(dmDark))
      before.drawInboxPopover(vm, 0, 0, Cols, Rows)
      discard vm.next()
      after = newAhCanvas(Cols, Rows, ahPalette(dmDark))
      after.drawInboxPopover(vm, 0, 0, Cols, Rows)
      # The toggle: a press on its words turns auto-switch on, and again off.
      autoBefore = vm.autoSwitch.val
      let toggle = after.root.first("inbox-auto-switch")
      let at = after.targetAt(toggle.row, toggle.col + 2)
      if at >= 0: after.targets[at].click()
      autoOn = vm.autoSwitch.val
      var again = newAhCanvas(Cols, Rows, ahPalette(dmDark))
      again.drawInboxPopover(vm, 0, 0, Cols, Rows)
      let toggle2 = again.root.first("inbox-auto-switch")
      let at2 = again.targetAt(toggle2.row, toggle2.col + 2)
      if at2 >= 0: again.targets[at2].click()
      autoOff = vm.autoSwitch.val
      vm.dispose()
      disposeRoot()
    check before.header != nil
    check before.header.row == 0
    check before.header.attr("position") == "5 waiting"
    check after.header.attr("position") == "1 of 5"
    check after.root.all("inbox-step").len == 0
    check after.root.first("stepper").isNil
    check after.root.first("item") != nil
    check after.root.first("item").row > PopoverHeaderRows
    check not autoBefore
    check autoOn
    check not autoOff
