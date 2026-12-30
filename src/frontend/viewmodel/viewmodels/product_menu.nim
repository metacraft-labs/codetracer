## viewmodels/product_menu.nim — PLAT-48 deliverable 1. THE PROGRAM MENU'S
## TREE, AS DATA, ONCE.
##
## Until PLAT-48 the tree was written inside `ui_js.webTechMenu` with the
## `defineMenu` macro, as `MenuNode`s — a JavaScript-only type holding
## `cstring`s — so no other front-end could read it, and a terminal or GPUI
## menu would have been a second hand-written copy that drifts. The tree is
## now this function's value: the desktop builds its `MenuNode`s from it
## (`ui_js.menuNodeOf`, which is also what the native macOS menu and the
## command palette read), and the terminal and GPUI put it in their
## `MenuVM` directly. The dynamic additions the desktop makes at run time —
## a launch configuration folder, the Nim-specific View items — stay the
## desktop's, because they depend on desktop state; they reach the desktop's
## `MenuVM` because that VM's tree is translated back out of the finished
## `MenuNode` tree.
##
## The platform bits (`os`) are the desktop's `MenuNodeOS` values, spelled
## as numbers here so this module imports nothing of the desktop's:
##
##   MacOS = 1, NonMacOS = 2, Host = 4, NonHost = 8.
##
## `applyPlatform` marks what a given front-end does not show.

import ./menu_vm
from ./about_vm import AboutMenuLabel, AboutAction
import ./code_font_setting
import ./editor_menu

export menu_vm

const
  OsMac* = 1
  OsNonMac* = 2
  OsHost* = 4
  OsNonHost* = 8

func macRole(role: string): MenuItem =
  ## An item macOS draws itself (`macrole` in the old DSL). Its action is
  ## never run — macOS performs the role — and the old macro gave it
  ## `forwardContinue` as a placeholder, which is kept so the translated
  ## `MenuNode` is the one the native menu has always been sent.
  item(role, "forwardContinue", os = OsMac, role = role)

func macStandardFolder(): MenuItem =
  # About CodeTracer (About-Dialog.md §3.1): the application menu's first item,
  # where Electron's `about` role used to put its own panel, which showed the
  # name and the version only. Same label, same place; it opens the About
  # dialog every front end shows (`about_vm`).
  folder("CodeTracer", @[
    sep(item(AboutMenuLabel, AboutAction, os = OsMac)),
    sep(macRole("services")),
    macRole("hide"), macRole("hideOthers"), sep(macRole("unhide")),
    macRole("quit")], os = OsMac, role = "")

func codeFontFolder(): MenuItem =
  ## View > Fonts: one toggle per code face, Space Mono (the default) set
  ## apart from the rest by a separator. SF Mono is the Mac's own font, so it
  ## is offered on macOS only.
  var children: seq[MenuItem] = @[]
  for i, c in CodeFontChoices:
    let it = toggleItem(c.label, c.action, checked = i == DefaultCodeFont,
                        os = (if c.source == cfsSystem: OsMac else: 0))
    children.add(if i == DefaultCodeFont: sep(it) else: it)
  folder(CodeFontMenuLabel, children)

proc productMenuTree*(program: string; shellUi = false): MenuItem =
  ## THE MENU. `program` titles the root (the trace's program name).
  ##
  ## Folder by folder the entries are the desktop's, in the desktop's order,
  ## with the desktop's labels and actions — see the history of
  ## `ui_js.webTechMenu` for why each is where it is (Stop in the Debug
  ## folder per Debugger-Controls.md; Keyboard Shortcuts in the menu and not
  ## on the top bar per Noir-Studio.md §1a.2; Report a Problem under Help).
  if shellUi:
    return folder(program, @[
      macStandardFolder(),
      folder("Themes", @[
        item("Mac Classic Theme", "aTheme0"),
        item("Default Light Theme", "aTheme1"),
        item("Default Black Theme", "aTheme2"),
        item("Default Dark Theme", "aTheme3")]),
      folder("Window", @[
        macRole("minimize"), sep(macRole("zoom")),
        sep(macRole("front")),
        macRole("window")], os = OsMac, role = "window"),
      folder("Help", @[], os = OsMac, role = "help"),
      folder("Help", @[item(AboutMenuLabel, AboutAction)], os = OsNonMac,
             mnemonic = 'h'),
      item("Exit CodeTracer", "aExit", os = OsNonMac)])

  folder(program, @[
    macStandardFolder(),
    # THE MNEMONICS (CUA-Keymap.md §3.8): VS Code's where CodeTracer's own
    # Alt chords leave the letter free — `Alt+E`, `Alt+V`, `Alt+C` focus the
    # Event Log, the editor and the call trace (§3.7), so Edit and View take
    # their second choice, as a Windows menu does. `cua_keymap`'s
    # `menu.open-folder` rows bind exactly these letters
    # (`test_plat68_menu_access` holds the two together).
    folder("File", mnemonic = 'f', children = @[
      item("Open Trace...", "aOpenTrace"),
      item("Open Trace in New Tab...", "aOpenTraceInNewTab"),
      item("Record New Trace...", "aRecordNewTrace"),
      item("New Trace Tab", "aNewTraceTab"),
      item("Close Current File", "closeTab"),
      item("Reopen File", "reopenTab"),
      item("Next File", "switchTabRight"),
      item("Previous File", "switchTabLeft"),
      sep(item("Switch File", "switchTabHistory")),
      # File › Preferences › Editor: the editor settings without a View
      # place (`editor_menu`).
      sep(folder("Preferences", @[editorPreferencesFolder()])),
      item("Exit CodeTracer", "aExit", os = OsNonHost or OsNonMac)]),
    folder("Edit", mnemonic = 'i', children = @[
      # macOS requires application-menu items with the standard roles for
      # Cmd+Z/X/C/V/A to reach text fields (Electron passes them through the
      # native menu, not via keyboard-event routing).  Without these the
      # shortcuts silently do nothing in every input in the app on macOS.
      macRole("undo"), sep(macRole("redo")),
      macRole("cut"), macRole("copy"), macRole("paste"),
      sep(macRole("selectAll")),
      item("Find in Files", "findInFiles"),
      sep(item("Find Symbol", "findSymbol")),
      item("Expand All", "aExpandAll"),
      item("Collapse All", "aCollapseAll")]),
    folder("View", mnemonic = 'w', children = @[
      # Panels — components that open in the layout
      item("Filesystem", "aFilesystem"),
      item("Calltrace", "aFullCalltrace"),
      item("Variables", "aState"),
      item("Event Log", "aEventLog"),
      item("Terminal Output", "aTerminal"),
      item("Scratchpad", "aScratchpad"),
      item("Breakpoints & Tracepoints", "aPointList"),
      item("VCS", "aVcs"),
      item("Verification", "aVerification"),
      item("Constraints", "aConstraints"),
      item("Notifications", "aNotifications"),
      sep(item("Agent Activity", "aAgentActivity")),
      # Layout — reset and appearance
      item("Reset Layout", "aResetLayout"),
      folder("Theme", @[
        item("Default Dark Theme", "aTheme3"),
        item("Default Light Theme", "aTheme1")]),
      # The code face (D-81, `code_font_setting`): Space Mono, the default,
      # then the seven others. Each is a toggle so the one in use carries the
      # tick; each front end ticks it from the remembered choice.
      sep(codeFontFolder()),
      # Tools
      sep(item("Shell", "aShell")),
      item("Extensions", "aExtensions"),
      # A toggle: the active file's soft wrap (`word_wrap_setting`), ticked
      # by each front end from that state.
      toggleItem("Word Wrap", "aToggleWordWrap"),
      # The editor's display settings (`editor_menu`, Editor-Configuration-
      # Options.md §8.2), ticked by each front end from `EditorSettings`.
      renderWhitespaceItem(),
      lineNumbersFolder(),
      sep(indentationFolder()),
      # Agent
      item("Start Agent Worktree Session", "aStartAgenticWorktreeSession")]),
    folder("Build", mnemonic = 'b', children = @[
      item("Rebuild/Re-record file", "aReRecord"),
      item("Rebuild/Re-record project", "aReRecordProject"),
      item("Apply Edit & Hot-Reload", "aApplyEditAndReload"),
      item("Live Edit (HCR)…", "aToggleLiveEditPanel"),
      sep(item("Launch Under Live Edit (HCR)…", "aLaunchUnderHcr")),
      item("Go to Next Error", "aGotoNextError"),
      item("Go to Previous Error", "aGotoPreviousError")]),
    folder("Reset", mnemonic = 'r', children = @[
      item("Restart replay-server", "aRestartDbBackend"),
      item("Restart session-manager", "aRestartBackendManager")]),
    folder("Debug", mnemonic = 'd', children = @[
      item("Continue", "forwardContinue"),
      item("Step Over", "forwardNext"),
      item("Step In", "forwardStep"),
      item("Step Out", "forwardStepOut"),
      item("Reverse Continue", "reverseContinue"),
      item("Reverse Step Over", "reverseNext"),
      item("Reverse Step In", "reverseStep"),
      item("Reverse Step Out", "reverseStepOut"),
      sep(item("Stop", "stop")),
      sep(item("Keyboard Shortcuts", "aKeyboardShortcuts")),
      item("Add a Breakpoint", "aBreakpoint"),
      item("Delete Breakpoint", "aDeleteBreakpoint"),
      item("Delete All Breakpoints", "aDeleteAllBreakpoints"),
      item("Enable Breakpoint", "aEnableBreakpoint"),
      item("Enable All Breakpoints", "aEnableAllBreakpoint"),
      item("Disable Breakpoint", "aDisableBreakpoint"),
      sep(item("Disable All Breakpoints", "aDisableAllBreakpoints")),
      item("Add a Tracepoint", "aTracepoint"),
      item("Delete Tracepoint", "aDeleteTracepoint"),
      item("Enable Tracepoint", "aEnableTracepoint"),
      item("Enable All Tracepoints", "aEnableAllTracepoints"),
      item("Disable Tracepoint", "aDisableTracepoint"),
      item("Disable All Tracepoints", "aDisableAllTracepoints"),
      sep(item("Run All Tracepoints", "aCollectEnabledTracepointResults")),
      item("Invite to Collaborative Session...", "aCollabInvite")]),
    folder("Window", @[], os = OsMac, role = "window"),
    folder("Help", @[item("Report a Problem...", "aReportProblem")],
           os = OsMac, role = "help"),
    # About CodeTracer closes the Help folder on Linux and Windows, after a
    # separator, as a classic Help menu does (About-Dialog.md §3.1); on macOS
    # it is the application menu's.
    folder("Help", @[sep(item("Report a Problem...", "aReportProblem")),
                     item(AboutMenuLabel, AboutAction)],
           os = OsNonMac, mnemonic = 'h')])

func hiddenOn*(os: int; ownsWindow: bool): bool =
  ## Whether an item with platform bits `os` is hidden in an in-page menu:
  ## the desktop's `ui/menu.shouldRenderMenuNode`, which every non-macOS
  ## in-page menu uses (macOS draws its menu natively and never shows this
  ## one). `ownsWindow` is `capWindowControls` on the desktop; the terminal
  ## and GPUI own their process and window, so they pass `true`.
  if ownsWindow:
    (os and OsHost) != 0 or (os and OsMac) != 0
  else:
    (os and OsNonHost) != 0 or (os and OsMac) != 0

proc applyPlatform*(root: var MenuItem; ownsWindow: bool) =
  ## Mark every item this front-end does not show `hidden`.
  for c in root.children.mitems:
    c.hidden = hiddenOn(c.os, ownsWindow)
    if c.kind == mikFolder:
      applyPlatform(c, ownsWindow)

proc nativeFrontEndMenu*(program: string): MenuItem =
  ## The tree the terminal and the GPUI window show: the product menu with
  ## the macOS-only entries hidden.
  result = productMenuTree(program)
  result.applyPlatform(ownsWindow = true)
