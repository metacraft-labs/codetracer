## host/edit_toolbar_host.nim — Edit mode's toolbar, composed as the desktop
## composes it.
##
## The desktop's Edit-mode topbar (`ui/desktop_edit_toolbar`) carries the
## project's Build and Run in place of the debugger controls
## (Edit-Mode-Toolbar.md §7.3). Its model is the shared
## `edit_mode_toolbar.editModeToolbar`, fed with what only a host knows: the
## platform profile (a native front-end runs native programs, so the
## desktop's — `native_test_host.runButtonFor` makes the same choice), no
## wasm registry, and the workspace listing (here the Files pane's project
## walk, the desktop's Files tree). This module is that host half for the
## terminal; `app/` reaches it through `TuiApp.editToolbarComposer`, because
## `app/` sees the ViewModels only through the Embed SDK facade.

import ../../viewmodel/viewmodels/edit_mode_toolbar
import ../../viewmodel/platform/capabilities
import ../app/views/top_bar

proc commandView(b: ToolbarButton): EditCommandView =
  ## A shared toolbar button as the top bar draws it. Its title follows the
  ## desktop view's `buttonTitle`: why it is off, else its tooltip, else the
  ## command line it runs.
  let title =
    if not b.enabled and b.reason.len > 0: b.reason
    elif b.tooltip.len > 0: b.tooltip
    elif b.commandLine.len > 0: b.commandLine
    else: b.label
  EditCommandView(id: b.id, label: b.label, enabled: b.enabled, title: title,
                  commandLine: b.commandLine)

proc composeEditCommands*(listing: seq[string]): seq[EditCommandView] =
  ## The buttons Edit mode's bar shows for a project whose files are
  ## `listing` (project-relative, `/`-separated): the shared model's
  ## `buttons`, each only while its action is on the bar (the desktop view's
  ## `visibleButtons`) — none at all for a folder nothing recognises.
  let model = editModeToolbar(desktopProfile, EditMode, listing = listing)
  for b in model.buttons:
    if b.action in model.actions:
      result.add commandView(b)
