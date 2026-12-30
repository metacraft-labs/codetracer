## CTF-M7 slice 4b, GPUI: the inbox popover's drawing and presses
## (`ah_inbox_popover.drawInboxPopover`), as the terminal's
## (`tui/tests/test_ctf_m7_inbox_popover.nim`): the header says where the
## reader is and holds the auto-switch toggle; the panel below has no
## Previous / Next band of its own; a press on a row asks for its item's
## session and calls `onOpened`, a press on the toggle turns auto-switch on.
##
## No doubles: an Inbox story's viewmodel and the production panel, drawn
## into isonim-gpui's in-process shadow tree and pressed there
## (`gpui_dispatch_event`), as the CTF-P3 covers do. It needs isonim-gpui's
## shim built. UNTESTED until that shim is built on this workspace's hosts
## (CTF-M7 plan, Note 566).

import std/unittest

import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree, gpui_dispatch_event

import ../agent_harbor/ah_changes_inbox_stories
import ../agent_harbor/ah_inbox_popover
import ./ctf_p3_gpui_cover

let r = GpuiRenderer()

suite "CTF-M7 4b GPUI: the inbox popover":
  test "the header, no band, a row press opening its session, the toggle":
    let vm = createInboxStoryVM("prev-next")
    gpui_reset_tree()
    let host = r.createElement("div")
    var opened = 0
    r.drawInboxPopover(host, vm, ahPalette(dmDark), 352, 480,
                       inboxStoryContext("prev-next", StoryHostRequests()),
                       onOpened = proc() = inc opened)
    let headers = host.all("inbox-popover-header")
    check headers.len == 1
    if headers.len == 1: check headers[0].fact("position") == vm.positionText
    check host.all("inbox-step").len == 0
    let rows = host.all("item")
    check rows.len > 0
    let requests = vm.requests.val
    if rows.len > 0: gpui_dispatch_event(rows[0], "mousedown")
    check vm.requests.val == requests + 1
    check opened == 1
    let autos = host.all("inbox-auto-switch")
    check autos.len == 1
    let before = vm.autoSwitch.val
    if autos.len == 1: gpui_dispatch_event(autos[0], "mousedown")
    check vm.autoSwitch.val == not before
    check opened == 1
    vm.dispose()
