## gpui/agent_harbor/ah_inbox_popover.nim -- the inbox popover the caption
## bar's bell opens in GPUI (CTF-M7 slice 4b; CTF-P1d step 8 D34), as the
## terminal's (`tui/agent_harbor/ah_tui_inbox_popover.nim`).
##
## CTF-P3's Inbox panel (`ah_inbox_panel.drawInboxPanel`) with its own
## Previous / Next band left out (`stepper = false`): the bar's group is the
## only Previous / Next. What the band also carried, where the reader is
## (`2 of 5`) and the auto-switch toggle, is the popover's header, above the
## panel. The parts' presses are the panel's own route (`inboxPresses`); a
## press that asks for an item's session (a row) calls `onOpened`, and the
## window then opens that session's tab and closes the popover.

import isonim_gpui/renderer
import isonim/core/signals
import nim_agents_isonim_viewmodels/agent_harbor/inbox_vm
import ../../viewmodel/views/agent_harbor_changes_inbox_words
import ../../styles/agent_harbor_palette
import ../../../common/pointer_shape

import ./ah_theme
import ./ah_changes_inbox_parts
import ./ah_inbox_panel

const PopoverHeaderPx* = 5 + ControlPx + 5 + 1
  ## The header's height: the band's (`drawStepper`), padding and hairline.

proc drawPopoverHeader(r: GpuiRenderer; p: AhPalette; vm: InboxVM): GpuiElement =
  ## `2 of 5   Auto-switch: on`: the position, then the auto-switch toggle
  ## (the band's own part, carrying `inbox.toggle-auto-switch`).
  let position = vm.positionText
  let on = vm.autoSwitch.val
  result = r.box(pairs = [("gap", "6px"), ("items", "center"), ("padding-top", "5px"),
                          ("padding-bottom", "5px"), ("padding-left", $InsetPx & "px"),
                          ("padding-right", $InsetPx & "px"), ("flex-shrink", "0"),
                          ("height", $PopoverHeaderPx & "px")])
  r.rule(result, p.borderSecondary)
  r.tag(result, "inbox-popover-header", "inbox")
  r.tag(result, "position", position)
  if position.len > 0:
    let pos = r.text(position, LabelPx, p.textLabel, shrink = false)
    r.tag(pos, "position", position)
    r.appendChild(result, pos)
  let words = autoSwitchText(on, compact = false)
  let auto = r.box(pairs = [("height", $ControlPx & "px"), ("items", "center"),
                            ("padding-left", "8px"), ("padding-right", "8px"),
                            ("margin-left", "8px"), ("rounded", $ControlRadiusPx & "px"),
                            ("flex-shrink", "0"), ("cursor", cursorOf(hkControl))])
  let label = r.text(words, LabelPx, if on: p.textBody else: p.textLabel, shrink = false)
  r.tag(label, "auto-switch-text", words)
  r.appendChild(auto, label)
  r.tag(auto, "inbox-auto-switch", if on: "on" else: "off")
  let target = vm
  r.pressable(auto, InboxToggleAutoSwitchOperation, proc() = target.setAutoSwitch(not on))
  r.appendChild(result, auto)

proc drawInboxPopover*(r: GpuiRenderer; host: GpuiElement; vm: InboxVM; p: AhPalette;
                       widthPx, heightPx: int; ctx = AgentHarborInboxContext();
                       onOpened: proc() = nil) =
  ## The popover into `host`, `widthPx` × `heightPx`: the header, then the
  ## Inbox panel with no band of its own. `onOpened` runs after a press that
  ## asked for an item's session.
  r.clearChildren(host)
  r.styles(host, [("display", "flex"), ("flex-direction", "column"),
                  ("width", $widthPx & "px"), ("height", $heightPx & "px"),
                  ("background", p.panel), ("overflow", "hidden")])
  r.tag(host, "surface", "agent-harbor-inbox-popover")
  let base = inboxPresses(vm, nil)
  let route: PanelPress = proc(operation: string; run: proc()) =
    let before = vm.requests.val
    base(operation, run)
    if vm.requests.val != before and not onOpened.isNil: onOpened()
  drawingWith(route):
    r.appendChild(host, r.drawPopoverHeader(p, vm))
  let panel = r.box(column = true, pairs = [("flex-grow", "1"), ("min-height", "0px")])
  r.appendChild(host, panel)
  r.drawInboxPanel(panel, vm, p, widthPx, ctx, max(0, heightPx - PopoverHeaderPx),
                   press = route, stepper = false)
