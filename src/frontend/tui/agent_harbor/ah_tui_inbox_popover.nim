## tui/agent_harbor/ah_tui_inbox_popover.nim -- the inbox popover the top
## bar's bell opens (CTF-M7 slice 4b; CTF-P1d step 8 D34).
##
## The popover is CTF-P3's Inbox panel (`ah_tui_inbox_panel.drawInboxPanel`)
## with its own Previous / Next band left out (`stepper = false`): the bar's
## group is the only Previous / Next. What the band also carried, where the
## reader is (`2 of 5`) and the auto-switch toggle, moves into the popover's
## header, one row above the panel. The words are every front-end's
## (`agent_harbor_changes_inbox_words`).

import nim_agents_isonim_viewmodels/agent_harbor/inbox_vm
import ../../viewmodel/views/agent_harbor_changes_inbox_words

import ./ah_tui_canvas
import ./ah_tui_changes_inbox_parts
import ./ah_tui_inbox_panel

const PopoverHeaderRows* = 1
  ## The header's height: one row, on the band's raised ground.

proc drawPopoverHeader(c: var AhCanvas; vm: InboxVM; row, col, width: int) =
  ## `2 of 5   ● Auto-switch: on` on the raised ground of P3's band: the
  ## position on the left, the auto-switch toggle after it. A press on the
  ## toggle turns auto-switch on or off.
  let g = c.p3Grounds
  c.area("inbox-popover-header", row, col, width, PopoverHeaderRows, g.tabBand)
  let position = vm.positionText
  let n = c.node(c.root, row, col, width, 1,
                 [("inbox-popover-header", "inbox"), ("position", position)])
  var x = col + 1
  if position.len > 0:
    discard c.text(n, row, x, widthOf(position), position, c.p.textLabel,
                   fact = "position")
    x += widthOf(position) + 2
  let on = vm.autoSwitch.val
  let words = autoSwitchText(on, compact = false)
  let a = c.node(n, row, x, widthOf(words) + 2, 1,
                 [("inbox-auto-switch", if on: "on" else: "off")])
  if on: discard c.put(row, x, DotGlyph, c.p.borderAction)
  discard c.text(a, row, x + 2, widthOf(words), words,
                 if on: c.p.textBody else: c.p.textLabel, fact = "auto-switch-text")
  let target = vm
  c.target(row, x, widthOf(words) + 2, 1, proc() = target.setAutoSwitch(not on))

proc drawInboxPopover*(c: var AhCanvas; vm: InboxVM; row, col, width, height: int;
                       ctx = AgentHarborInboxContext(); state: AhP3State = nil) =
  ## The popover at (`row`, `col`), `width` × `height` cells: the header, then
  ## the Inbox panel with no band of its own in the rows below it.
  if width <= 0 or height <= 0: return
  c.drawPopoverHeader(vm, row, col, width)
  if height > PopoverHeaderRows:
    c.drawInboxPanel(vm, row + PopoverHeaderRows, col, width,
                     height - PopoverHeaderRows, ctx, state, stepper = false)
