## The GPUI Inbox panel's stepper flag (`drawInboxPanel(stepper = …)`), as
## the terminal's (`tui/tests/test_ctf_p3_tui_inbox_stepper_flag.nim`): off,
## the panel draws no Previous / Next band, for a host whose own controls
## step the same cursor (the caption bar's inbox popover, CTF-P1d step 8
## D34). On, the default, nothing changes: the CTF-P3 covers
## (`test_ctf_p3_gpui_changes_inbox_cover.nim`) draw every Inbox story
## through the default and hold it to its viewmodel.
##
## No doubles: an Inbox story's viewmodel and the production panel, drawn
## into isonim-gpui's in-process shadow tree as the CTF-P3 covers draw it
## (it needs isonim-gpui's shim built).

import std/unittest

import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree

import ../agent_harbor/ah_changes_inbox_stories
import ./ctf_p3_gpui_cover

let r = GpuiRenderer()

proc drawn(stepper: bool): GpuiElement =
  let vm = createInboxStoryVM("prev-next")
  gpui_reset_tree()
  result = r.createElement("div")
  r.drawInboxPanel(result, vm, ahPalette(dmDark), 352,
                   inboxStoryContext("prev-next", StoryHostRequests()),
                   stepper = stepper)
  vm.dispose()

suite "the GPUI Inbox panel's stepper flag":
  test "on (the default): both steps are drawn":
    check drawn(true).all("inbox-step").len == 2

  test "off: no step is drawn, and the rows are still there":
    let view = drawn(false)
    check view.all("inbox-step").len == 0
    check view.all("item").len > 0
