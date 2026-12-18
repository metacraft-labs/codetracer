## views/isonim_terminal_groups_view.nim — Front-end-agnostic IsoNim DOM view
## for a `TerminalGroupsVM` terminal group.
##
## One generic builder serves both `MockRenderer` (headless suites) and
## `WebRenderer`. Renders the terminal group's tab strip, its per-group `+`
## launch button, optional profile picker menu, and the active tab's
## `ShellVM` via `renderShellPanel`.
##
## NOT MOUNTED BY ANY FRONT-END TODAY: the Desktop draws one GoldenLayout tab
## per terminal (its own strip, `+` and close, `ui/layout.nim`), GPUI and the
## terminal draw the group's tabs on the Shell pane's header
## (`gpui/shell_leaf.nim`, `tui/app/views/shell_session_pane.nim`). This view
## is the group's shape as shared DOM, exercised by the headless suite; its
## `+` and labels carry no press handlers until a front-end mounts it.

import isonim/core/[signals, computation]
import isonim/testing/mock_dom

export signals, computation

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../viewmodels/terminal_groups_vm
import ./isonim_shell_view

proc tgEl[R](r: R; tag, class: string): auto =
  result = r.createElement(tag)
  if class.len > 0:
    r.setAttribute(result, "class", class)

proc renderTerminalGroupPanel*[R, N](r: R; vm: TerminalGroupsVM;
                                     groupId = -1;
                                     showProfileMenu = false): N =
  ## Render one terminal tab group (or the active group when `groupId < 0`)
  ## including its tab strip, per-group `+` button, optional profile picker
  ## menu, and the active terminal's live `ShellVM` body.
  let root = tgEl(r, "div", "ct-terminal-group")
  r.setStyle(root, "display", "flex")
  r.setStyle(root, "flex-direction", "column")
  r.setStyle(root, "height", "100%")

  let header = tgEl(r, "div", "ct-terminal-group-header")
  r.setStyle(header, "display", "flex")
  r.setStyle(header, "align-items", "center")
  r.setStyle(header, "gap", "4px")
  r.setStyle(header, "flex", "0 0 auto")

  let tabsBar = tgEl(r, "div", "ct-terminal-group-tabs")
  r.setStyle(tabsBar, "display", "flex")
  r.setStyle(tabsBar, "align-items", "center")
  r.setStyle(tabsBar, "gap", "4px")
  r.setStyle(tabsBar, "flex", "1 1 auto")

  let controls = tgEl(r, "div", "ct-terminal-group-controls")
  r.setStyle(controls, "display", "flex")
  r.setStyle(controls, "align-items", "center")
  r.setStyle(controls, "flex", "0 0 auto")

  let body = tgEl(r, "div", "ct-terminal-group-body")
  r.setStyle(body, "flex", "1 1 auto")
  r.setStyle(body, "min-height", "0")

  r.appendChild(header, tabsBar)
  r.appendChild(header, controls)
  r.appendChild(root, header)
  r.appendChild(root, body)

  let menuBox = tgEl(r, "div", "ct-terminal-profile-menu")
  if showProfileMenu:
    r.appendChild(root, menuBox)

  createRenderEffect proc() =
    discard vm.revision.val
    let gid = if groupId >= 0: groupId else: vm.activeGroupId.val
    let group = vm.groupById(gid)
    r.setAttribute(root, "data-group-id", $gid)

    r.clearChildren(tabsBar)
    r.clearChildren(controls)
    r.clearChildren(body)
    if showProfileMenu:
      r.clearChildren(menuBox)

    if not group.isNil:
      for tid in group.tabIds:
        let tab = vm.tabById(tid)
        if tab.isNil:
          continue
        let isActive = (tid == group.activeTabId)
        let cls = if isActive: "ct-terminal-tab ct-terminal-tab--active"
                  else: "ct-terminal-tab"
        let tabNode = tgEl(r, "span", cls)
        r.setAttribute(tabNode, "data-tab-id", $tid)
        r.setAttribute(tabNode, "data-profile-id", tab.profileId)
        r.setAttribute(tabNode, "data-active", (if isActive: "true" else: "false"))
        if tab.isCtShell:
          r.setAttribute(tabNode, "data-ct-shell", "true")
        r.appendChild(tabNode, r.createTextNode(tab.title))
        r.appendChild(tabsBar, tabNode)

      let addBtn = tgEl(r, "button", "ct-terminal-add-btn")
      r.setAttribute(addBtn, "type", "button")
      r.setAttribute(addBtn, "data-ct-terminal-group", $group.groupId)
      r.setAttribute(addBtn, "title", "New Terminal (Right-click for profiles)")
      r.setAttribute(addBtn, "aria-label", "New Terminal")
      r.appendChild(addBtn, r.createTextNode("+"))
      r.appendChild(controls, addBtn)

      if showProfileMenu:
        for item in vm.profileMenuItems(group.groupId):
          case item.kind
          of tpmSeparator:
            let sep = tgEl(r, "div", "ct-terminal-profile-separator")
            r.appendChild(menuBox, sep)
          of tpmProfile:
            let row = tgEl(r, "div", "ct-terminal-profile-item")
            r.setAttribute(row, "data-profile-id", item.profileId)
            if item.isDefault:
              r.setAttribute(row, "data-default", "true")
            if item.isCtShell:
              r.setAttribute(row, "data-ct-shell", "true")
            r.appendChild(row, r.createTextNode(item.label))
            r.appendChild(menuBox, row)
          of tpmConfigureProfiles:
            let row = tgEl(r, "div", "ct-terminal-profile-item ct-terminal-profile-configure")
            r.setAttribute(row, "data-action", "configure-profiles")
            r.appendChild(row, r.createTextNode(item.label))
            r.appendChild(menuBox, row)

      let activeTab = vm.tabById(group.activeTabId)
      if not activeTab.isNil and not activeTab.shellVM.isNil:
        let shellPanel = renderShellPanel[R, N](r, activeTab.shellVM)
        r.appendChild(body, shellPanel)

  root
