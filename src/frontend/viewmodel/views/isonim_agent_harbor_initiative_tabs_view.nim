## IsoNim view of CodeTracer's tab bar with Agent Harbor initiatives as tabs,
## over `InitiativeTabStripVM` (nim-agents-isonim-viewmodels, the sessions
## family's initiative-tab-bar variant).
##
## Built from CodeTracer's own session tab strip (`session_tabs.styl`), in the
## caption bar, left to right:
##
## - one tab per active initiative: its state mark (needs input, working,
##   blocked, idle, ended), its name and `n/m` milestones; the active one
##   carries the recording switcher's numbered buttons for the replays loaded
##   for it (`isonim_recording_switcher_view.nim`); hovering one shows its
##   progress popup (executive summary, milestones by status, current
##   milestone, its sessions);
## - a tab per open session launched for no initiative;
## - the `+N` overflow chip, its menu hanging from it as the session strip's
##   does (`hangOverflowMenu`), and "+" right after the last tab;
## - at the bar's end, as ghost controls (no fill until hovered): the
##   sessions started elsewhere, a count badge and `Agent Harbor sessions`
##   (on a compact bar the badge alone, its label in the tooltip), a menu
##   listing each with its initiative and state, from which one is brought
##   into view; then Previous / Next session (`← 2 of 5 →`) and the
##   auto-switch toggle, which walk the sessions waiting for the operator.
##
## What a tab says is the viewmodel's; the view draws it.

import std/[options, strutils]
when defined(js):
  import ./isonim_activation

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]
# Its one-line texts (`data-ah-cut`) are cut in code, by the views' one rule
# for a cut (`ah_cut_text`, CTF-P1c D6).
import ./ah_cut_text

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import nim_agents_isonim_viewmodels/agent_harbor/initiative_tabs_vm
import ./isonim_session_tabs_view
when defined(js):
  from ./isonim_agent_harbor_session_tabs_view import hangOverflowMenu, onFontsLoaded
import ./isonim_recording_switcher_view
import ./isonim_agent_harbor_initiatives_view
import ./isonim_agent_harbor_pie_view

export signals, computation, components, initiative_tabs_vm

const
  InitiativeTabBarClass* = "session-tab-bar ah-tab-strip ah-initiative-tab-bar"

proc appendRendered[R, N](r: R; host, child: N) =
  mixin appendChild
  r.appendChild(host, child)

proc stateClass*(state: InitiativeState): string = "ah-ist-" & $state

proc countsLine*(counts: array[MilestoneStatusClass, int]): string =
  var parts: seq[string]
  for status in MilestoneStatusClass:
    if counts[status] > 0: parts.add $counts[status] & " " & $status
  parts.join(" \xC2\xB7 ")

proc renderPopup[R](r: R; popup: InitiativePopup; pie: ProgressPie): auto =
  ## The initiative's progress popup, under its tab. Its header draws `pie`,
  ## the pie of the tab it hangs from (`StripTab.pie`: the popup carries no
  ## pie of its own), and its session lines the Initiatives panel's
  ## (`renderSessionLine`), every pie on the popup's own ground
  ## (`PopupPieGround`).
  var sessions, barHost: typeof(r.createElement("div"))
  var pieHost: typeof(r.createElement("span"))
  let node = ui(r):
    tdiv(class = "ah-initiative-popup " & stateClass(popup.state), role = "tooltip"):
      tdiv(class = "ah-popup-head"):
        span(ref = pieHost, class = "ah-line-pie"):
          discard
        span(`data-ah-cut` = "line", class = "ah-popup-title"):
          text popup.title
        span(class = "ah-popup-state ah-popup-state-" & $popup.state):
          text stateWord(popup.state)
      tdiv(class = "ah-popup-headline"):
        text popup.headline
      tdiv(ref = barHost, class = "ah-initiative-bar-host")
      if popup.currentMilestone.len > 0:
        tdiv(class = "ah-initiative-current"):
          span(class = "ah-initiative-label"):
            text "Current"
          span(`data-ah-cut` = "line", class = "ah-initiative-current-text"):
            text popup.currentMilestone
      if popup.executiveSummary.len > 0:
        tdiv(class = "ah-popup-summary"):
          text popup.executiveSummary
      tdiv(ref = sessions, class = "ah-popup-sessions")
  r.appendRendered(pieHost, linePie(r, pie, PopupPieGround))
  r.appendRendered(barHost, renderMilestoneBar(r, popup.statusCounts, labelled = true))
  for item in popup.sessions:
    r.appendRendered(sessions, renderSessionLine(r, item, PopupPieGround))
  node

proc renderInitiativeTab[R](r: R; vm: InitiativeTabStripVM; tab: StripTab): auto =
  let key = initiativeKey(tab.id)
  let id = tab.id
  var node, switchHost: typeof(r.createElement("div"))
  var pieHost: typeof(r.createElement("span"))
  # The tab's pie says its state and its milestones' share; `n/m` is in its
  # tooltip (`StripTab.tooltip`), no longer on the tab.
  let res = ui(r):
    tdiv(ref = node, class = tabClass(tab.active) & " ah-tab ah-initiative-tab " &
                             stateClass(tab.state),
         title = tab.tooltip, role = "button", tabindex = "0",
         onclick = proc() = discard vm.activate(key)):
      span(ref = pieHost, class = "ah-tab-pie"):
        discard
      span(`data-ah-cut` = "line", class = SessionTabLabelClass):
        text tab.title
      tdiv(ref = switchHost, class = "ah-tab-recordings")
  r.appendRendered(pieHost, tabPie(r, tab.pie, tab.active))
  if tab.active:
    let buttons = vm.recordingButtonsOf(id)
    if buttons.buttons.len > 0:
      let target = vm
      r.appendRendered(switchHost, renderRecordingSwitcher[R, typeof(node)](r, buttons,
        proc(recordingId: string) = discard target.selectRecording(id, recordingId)))
  when defined(js):
    when typeof(node) is isonim_dom.Element:
      let target = vm
      isonim_dom.addEventListener(isonim_dom.Node(node), cstring"mouseenter",
        proc(ev: isonim_dom.Event) = target.popupId.val = id)
      isonim_dom.addEventListener(isonim_dom.Node(node), cstring"mouseleave",
        proc(ev: isonim_dom.Event) =
          if target.popupId.val == id: target.popupId.val = "")
  if vm.popupId.val == id:
    r.appendRendered(node, renderPopup(r, vm.popupOf(id), tab.pie))
  res

proc renderSessionTab[R](r: R; vm: InitiativeTabStripVM; tab: StripTab): auto =
  let key = sessionKey(tab.id)
  var pieHost: typeof(r.createElement("span"))
  let node = ui(r):
    tdiv(class = tabClass(tab.active) & " ah-tab ah-att-" & $tab.session.attention,
         title = tab.tooltip, role = "button", tabindex = "0",
         onclick = proc() = discard vm.activate(key)):
      span(ref = pieHost, class = "ah-tab-pie"):
        discard
      span(`data-ah-cut` = "line", class = SessionTabLabelClass):
        text tab.title
      if tab.session.originShort.len > 0:
        span(class = "ah-tab-origin", title = "started from " & tab.session.originLabel):
          text tab.session.originShort
  r.appendRendered(pieHost, tabPie(r, tab.pie, tab.active))
  node

proc renderOverflowTab[R](r: R; vm: InitiativeTabStripVM; tab: StripTab): auto =
  let key = if tab.kind == stkInitiative: initiativeKey(tab.id) else: sessionKey(tab.id)
  let cls = if tab.kind == stkInitiative: stateClass(tab.state)
            else: "ah-att-" & $tab.session.attention
  # The item's pie says its state and share; an initiative's `n/m` is in the
  # item's tooltip (`StripTab.tooltip`), no longer on the item.
  var pieHost: typeof(r.createElement("span"))
  let node = ui(r):
    tdiv(class = SessionTabOverflowItemClass & " ah-tab-overflow-item " & cls &
                 (if tab.active: " active" else: ""),
         title = tab.tooltip, onclick = proc() = discard vm.activate(key)):
      span(ref = pieHost, class = "ah-menu-pie"):
        discard
      span(`data-ah-cut` = "line", class = "ah-tab-overflow-title"):
        text tab.title
  r.appendRendered(pieHost, menuPie(r, tab.pie, tab.active))
  node

proc renderElsewhereItem[R](r: R; vm: InitiativeTabStripVM; entry: ElsewhereSession): auto =
  let id = entry.item.id
  var pieHost: typeof(r.createElement("span"))
  let node = ui(r):
    tdiv(class = SessionTabOverflowItemClass & " ah-tab-overflow-item ah-att-" &
                 $entry.item.attention,
         title = entry.item.tooltip, onclick = proc() = discard vm.openSession(id)):
      span(ref = pieHost, class = "ah-menu-pie"):
        discard
      span(`data-ah-cut` = "line", class = "ah-tab-overflow-title"):
        text entry.item.title
      # Its initiative beside its state: where it opens (inside that
      # initiative's tab, or as a tab of its own).
      span(`data-ah-cut` = "line", class = "ah-elsewhere-initiative" &
                   (if entry.initiativeTitle.len == 0: " ah-elsewhere-no-initiative" else: ""),
           title = (if entry.initiativeTitle.len > 0: "initiative: " & entry.initiativeTitle
                    else: "launched for no initiative")):
        text (if entry.initiativeTitle.len > 0: entry.initiativeTitle else: "no initiative")
      span(class = "ah-elsewhere-status"):
        text entry.item.statusLabel
      if entry.item.originShort.len > 0:
        span(class = "ah-tab-origin", title = "started from " & entry.item.originLabel):
          text entry.item.originShort
  # The session's pie, on the menu's ground (no item of this menu is active).
  r.appendRendered(pieHost, menuPie(r, entry.item.pie, false))
  node

proc renderInbox[R](r: R; vm: InitiativeTabStripVM): auto =
  ## Previous / Next session and auto-switch; a compact bar drops the
  ## position (the Next button's tooltip gives it) and shortens the toggle to
  ## `Auto: on|off`, its state always on the button.
  let target = vm
  let position = vm.inboxPosition
  let none = position.len == 0
  let auto = vm.autoSwitch.val
  let compact = vm.compact
  let positionText = if none: "inbox empty" else: position
  let autoLabel = (if compact: "Auto: " else: "Auto-switch: ") & (if auto: "on" else: "off")
  # A toolbar (WAI-ARIA `toolbar`: a set of controls): the steps, the
  # position they read out and the auto-switch toggle. Its `ah-inbox-empty`
  # modifier is the control's state with nothing waiting, not an empty-state
  # message of the bar.
  ui(r):
    tdiv(class = "ah-inbox" & (if none: " ah-inbox-empty" else: ""), role = "toolbar",
         title = "Sessions waiting for you"):
      button(class = "ah-inbox-step", title = "Previous session (inbox)",
             onclick = proc() = discard target.stepInbox(-1)):
        text "\xE2\x86\x90"
      if not compact:
        span(class = "ah-inbox-position"):
          text positionText
      button(class = "ah-inbox-step", title = "Next session (inbox)" &
                     (if compact and not none: ": " & positionText else: ""),
             onclick = proc() = discard target.stepInbox(1)):
        text "\xE2\x86\x92"
      button(class = "ah-inbox-auto" & (if auto: " ah-inbox-auto-on" else: ""),
             title = (if auto: "Auto-switch is on: after your instruction the next waiting session comes up"
                      else: "Auto-switch is off: turn it on to go to the next waiting session after each instruction"),
             onclick = proc() = target.autoSwitch.val = not target.autoSwitch.val):
        text autoLabel

proc renderElsewhere[R, N](r: R; vm: InitiativeTabStripVM; anchor: N) =
  ## The sessions started elsewhere: a count badge and its label (a compact
  ## bar keeps the badge and moves the label into the tooltip), and the
  ## menu that drops from it.
  mixin setAttribute
  let target = vm
  let compact = vm.compact
  let tooltip = vm.elsewhereTooltip
  var item: N
  let itemNode = ui(r):
    tdiv(ref = item, class = "ah-elsewhere" &
                             (if vm.elsewhereOpen.val: " ah-elsewhere-open" else: "") &
                             (if compact: " ah-elsewhere-compact" else: ""),
         role = "button", tabindex = "0", title = tooltip,
         onclick = proc() = target.elsewhereOpen.val = not target.elsewhereOpen.val):
      span(class = "ah-elsewhere-count"):
        text $vm.elsewhereCount
      if not compact:
        span(class = "ah-elsewhere-label"):
          text vm.elsewhereLabel
  r.setAttribute(item, "aria-label", tooltip)
  r.appendRendered(anchor, itemNode)
  if vm.elsewhereOpen.val:
    var menu: N
    let menuNode = ui(r):
      tdiv(ref = menu, class = SessionTabOverflowMenuClass & " ah-elsewhere-menu")
    for entry in vm.elsewhere:
      r.appendRendered(menu, renderElsewhereItem(r, vm, entry))
    r.appendRendered(anchor, menuNode)

proc renderAgentHarborInitiativeTabBar*[R, N](r: R; vm: InitiativeTabStripVM;
                                              inboxToolbar = true): N =
  ## The initiative tab bar. `inboxToolbar` draws its own Previous / Next and
  ## auto-switch controls at its right end; a window whose sessions bar
  ## carries the inbox group passes false, so the window has one Previous /
  ## Next pair, the group's.
  mixin clearChildren, setAttribute
  var bar, controls: N
  let host = ui(r):
    tdiv(class = "ah-tab-strip-host"):
      tdiv(ref = bar, id = SessionTabBarId, class = InitiativeTabBarClass)
  createRenderEffect proc() =
    r.clearChildren(bar)
    # Left to right, as CodeTracer's own strip: the tabs, the overflow chip
    # and "+" right after the last tab; then, at the bar's end, the
    # right-hand group -- the sessions started elsewhere and Previous/Next
    # with auto-switch -- as ghost controls, one unit that never shrinks. A
    # stacked bar puts the group on a line of its own.
    let controlsNode = ui(r):
      tdiv(ref = controls, class = "ah-bar-controls")
    case vm.state.val
    of asIdle, asLoading:
      let notice = ui(r):
        tdiv(class = SessionTabClass & " ah-tab-notice ah-tab-loading"):
          span(`data-ah-cut` = "line", class = SessionTabLabelClass):
            text "Loading initiatives\xE2\x80\xA6"
      r.appendRendered(bar, notice)
    of asError:
      let target = vm
      let message = "Initiatives unavailable: " & vm.error.val
      let notice = ui(r):
        tdiv(class = SessionTabClass & " ah-tab-notice ah-tab-error", title = message):
          span(`data-ah-cut` = "line", class = SessionTabLabelClass):
            text message
          button(class = "ah-tab-retry", onclick = proc() = target.load()):
            text "Retry"
      r.appendRendered(bar, notice)
    of asReady:
      let tabs = vm.tabs
      if tabs.len == 0:
        let notice = ui(r):
          tdiv(class = SessionTabClass & " ah-tab-notice ah-tab-empty"):
            span(`data-ah-cut` = "line", class = SessionTabLabelClass):
              text "No initiative is running."
        r.appendRendered(bar, notice)
      # One line: the tabs that fit, the active one always among them, and
      # the rest behind a +N chip (the session strip's rule).
      let line = vm.singleLine
      for i in line.visible:
        if tabs[i].kind == stkInitiative:
          r.appendRendered(bar, renderInitiativeTab(r, vm, tabs[i]))
        else:
          r.appendRendered(bar, renderSessionTab(r, vm, tabs[i]))
      if line.overflow.len > 0:
        let target = vm
        # The chip takes the most severe status of the tabs it hides, as
        # in the session strip (`hiddenBarTabs`).
        let hidden = hiddenBarTabs(tabs, line.overflow)
        # Its pie, as the session strip's chip's (`chipPie`).
        let pie = chipPie(hidden, "tab", "tabs")
        var pieHost: N
        let chip = ui(r):
          tdiv(class = SessionTabOverflowClass & " ah-tab-overflow-count" &
                       (if hidden.severity != hsNone: " ah-att-" & $hidden.severity else: ""),
               title = chipTitle(hidden, "tab", "tabs"),
               onclick = proc() = target.overflowOpen.val = not target.overflowOpen.val):
            if pie.isSome:
              span(ref = pieHost, class = "ah-chip-pie"):
                discard
            text "+" & $line.overflow.len
        if pie.isSome:
          r.appendRendered(pieHost, chipPieIndicator(r, pie.get, vm.overflowOpen.val))
        r.appendRendered(bar, chip)
        if vm.overflowOpen.val:
          var menu: N
          let menuNode = ui(r):
            tdiv(ref = menu, class = SessionTabOverflowMenuClass & " ah-overflow-menu")
          for i in line.overflow:
            r.appendRendered(menu, renderOverflowTab(r, vm, tabs[i]))
          r.appendRendered(bar, menuNode)
      if vm.elsewhereCount > 0:
        # The badge and its menu share an anchor, so the menu drops from the
        # badge; the anchor starts the right-hand group.
        var anchor: N
        let anchorNode = ui(r):
          tdiv(ref = anchor, class = "ah-elsewhere-anchor")
        renderElsewhere(r, vm, anchor)
        r.appendRendered(controls, anchorNode)
    # "+" directly after the last tab (or the notice), as in CodeTracer's
    # strip.
    let add = ui(r):
      button(class = "ct-button-image-sm-secondary ct-button-no-border session-tab-add",
             title = SessionTabAddTitle):
        discard
    r.appendRendered(bar, add)
    # Previous / Next and auto-switch at the right, beside the sessions
    # started elsewhere, so the initiative tabs start at the left edge as
    # CodeTracer's tabs do.
    if inboxToolbar and vm.state.val in {asReady, asError}:
      r.appendRendered(controls, renderInbox(r, vm))
    r.appendRendered(bar, controlsNode)
    let overflowing = vm.state.val == asReady and vm.singleLine.overflow.len > 0
    r.setAttribute(bar, "class", InitiativeTabBarClass &
      (if overflowing: " has-overflow" else: "") &
      (if vm.compact: " ah-bar-compact" else: "") &
      (if vm.stacked: " ah-bar-stacked" else: "") &
      # Each menu marks the bar with its own class, so opening one does not
      # draw the other's chip as pressed.
      (if vm.overflowOpen.val: " overflow-open" else: "") &
      (if vm.elsewhereOpen.val: " ah-elsewhere-open-bar" else: "") &
      (if vm.popupId.val.len > 0: " ah-popup-open" else: ""))
    # Open, the menu is drawn only now (the bar's `overflow-open`), so it is
    # placed only now.
    when defined(js):
      when N is isonim_dom.Element:
        if vm.overflowOpen.val: hangOverflowMenu(bar)
  host

when defined(js):
  proc measureWidth(el: isonim_dom.Element): int {.importjs: "(#.getBoundingClientRect().width | 0)".}
  proc onResize(cb: proc()) {.importjs: "window.addEventListener('resize', #)".}

  proc mountAgentHarborInitiativeTabBar*(container: isonim_dom.Element;
                                         vm: InitiativeTabStripVM) =
    ## Mounts the bar into `container` (the caption bar) and keeps the
    ## viewmodel told how wide it is, so one line knows what fits.
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderAgentHarborInitiativeTabBar[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    let measure = proc() =
      let width = measureWidth(container)
      if width > 0 and width != vm.stripWidth.val: vm.stripWidth.val = width
      hangOverflowMenu(container)
    measure()
    onResize(measure)
    onFontsLoaded(proc() = hangOverflowMenu(container))
