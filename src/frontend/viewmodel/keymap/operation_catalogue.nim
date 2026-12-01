## operation_catalogue.nim — THE NAMES a binding may run outside the
## editing vocabulary.
##
## Owns: every operation a keymap row may name that is not one of the
## editing vocabulary's (Editing-Operations §2.2, `editor/operations.nim`) —
## the debugger's, the layout's, the session tabs', the lists', the single-
## line inputs', the overlays' and the editor PANE's (scrolling, read-only,
## breakpoints) — each with its argument kind, its label and the table a
## user row naming it is installed in (Input-Routing §3.1's operation table,
## reduced to what a keymap needs).
##
## Refuses to own: what an operation DOES. That is the ViewModel's action
## procedure, reached through each front-end's dispatch
## (`tui/app/input/operation_dispatch`, `client_actions` for GPUI and the
## desktop). This module only makes the names a CLOSED set, so a row naming
## an operation that does not exist is a load error rather than a binding
## that silently does nothing.
##
## ## THE TWO NAMESPACES, AND HOW THEY ARE TOLD APART
##
## A vocabulary operation is spelled bare in a binding (`move-char-left`) —
## PLAT-30's names, unchanged, because DIFF-4 compares sequences of them —
## and written `editor.move-char-left` in data and in `keybindings.json`.
## Everything here is written and stored with its namespace
## (`debugger.step-over`). A vocabulary name never contains a dot, so
## `isCatalogued` is the one test.
##
## Pure; compiles on C, JS and wasm32.

import std/[strutils, tables]

import ./scope_path

type
  OperationArg* = enum
    oaNone = "none"
    oaNumber = "number"
      ## A positive integer: `layout.focus-pane-by-index(3)`.
    oaPane = "pane"
      ## A pane name: `layout.focus-pane(file-tree)`.
    oaMenuFolder = "menu folder"
      ## A top-level folder of the program menu: `menu.open-folder(debug)`.
    oaColumnResize = "column resize"
      ## A signed number of cells, after an optional column name:
      ## `table.resize-column(output,+4)`, or `table.resize-column(-2)` for
      ## the focused column (Horizontal-Overflow.md §5.2).
    oaEdgeFallback = "edge fallback"
      ## Optional: `edge` makes a resize step at the outer edge, where the
      ## pane has no divider on that side, act on the opposite divider
      ## (`layout.grow-down(edge)`, Vim's `CTRL-W +` on its last window;
      ## Layout-Gestures §5.3).
    oaTarget = "pane-target"
      ## The element the operation acts on: the row under the pointer, the
      ## row a context menu was opened on, or the focused row from a key
      ## (Input-Routing §3.1). A binding cannot supply it literally.

  CataloguedOperation* = object
    name*: string
    arg*: OperationArg
    table*: string
      ## Where a USER row naming this operation is installed (§5.1: the
      ## user layer is consulted scope by scope, like the base). A user who
      ## wants it elsewhere scopes it with a `when`.
    label*: string

const
  PaneArguments* = ["editor", "call-trace", "variables", "event-log",
                    "file-tree", "problems", "build-output", "terminal",
                    "points", "search", "flow", "scratchpad", "shell",
                    "agent-activity", "verification", "step-list",
                    "local-call-trace", "constraints", "vcs"]
    ## The pane names `layout.focus-pane(…)` takes, in the specification's
    ## spelling (CUA-Keymap.md §3.7, CodeTracer-TUI.md §4.2).

  MenuFolderArguments* = ["file", "edit", "view", "build", "reset", "debug",
                          "help"]
    ## The program menu's top-level folders `menu.open-folder(…)` takes — the
    ## shared tree's labels (`product_menu.productMenuTree`), lower-cased.

func op(name: string; table: string; label: string;
        arg = oaNone): CataloguedOperation =
  CataloguedOperation(name: name, arg: arg, table: table, label: label)

const
  FindTable* = "find"
  PaletteTable* = "palette"
  CommandLineTable* = "command-line"
  ContextMenuTable* = "context-menu"
  MenuTable* = "menu"
  ContentViewTable* = "content-view"
  TerminalInfoTable* = "terminal-info"
  LayoutGestureTable* = "layout-gesture"
  ArrangeTable* = "layout-arrange"
    ## Pushed while the arrange mode is open (Layout-Gestures §5.3): its single
    ## keys are the layout gestures; a key it does not bind ends the mode.
  ArrangeResizeTable* = "layout-arrange-resize"
    ## Pushed above `ArrangeTable` in the mode's `r` sub-mode.
    ## Pushed while a layout gesture (a drag, a held divider, a revealed dock) is
    ## live: its `Escape` beats every base's, as the terminal's always did.
  MoveInFlightTable* = "move-in-flight"
    ## Asked while a debugger move (a step, a continue) is still running in
    ## the terminal, whose keys are held until it lands: the one key it acts
    ## on then, `debugger.cancel-move` (`Ctrl+C` under every base, as the
    ## terminal's interrupt key always was), beats every base's.
  VideoPlayerTable* = PaneTablePrefix & "videoPlayer"
    ## The Video Player's own keys while it has the focus.
  VideoPickerTable* = "video-picker"
    ## Pushed while the Video Player's pixel picker is on, owned by the pane:
    ## its `Escape` cancels the picker and is nobody else's then.
  VideoMagnifierTable* = "video-magnifier"
    ## Pushed while the terminal's magnifier is open over the frame (the
    ## picker's keyboard stage): the arrows move the picked pixel, `Enter`
    ## picks it.
  StoryPlaybackTable* = PaneTablePrefix & "storyPlayback"
    ## A story host's playback chrome (the bar under an Agent Harbor
    ## playback story): its keys, while a playback story is shown.
  SessionActivityTable* = PaneTablePrefix & "sessionActivity"
    ## The session activity timeline's keys (`agent_harbor_activity_words`),
    ## while the timeline has the focus.
  ComposerTable* = PaneTablePrefix & "composer"
    ## The omnibox composer's keys (`agent_harbor_composer_words`), while
    ## its field or its sheet has the focus.
  ControlCenterTable* = PaneTablePrefix & "controlCenter"
    ## The control center's keys (`agent_harbor_control_center_words`), while
    ## it has the focus outside its launch form.
  ProcessSwitcherTable* = PaneTablePrefix & "processSwitcher"
    ## A multi-process recording's process switcher's keys
    ## (`agent_harbor_process_switcher_words`), while it has the focus.
  ResultsTable* = PaneTablePrefix & "results"
    ## The omnibox's result commands' keys (`agent_harbor_results_words`),
    ## while their field or their sheet has the focus.
  ChangesTable* = PaneTablePrefix & "changes"
    ## The Agent Harbor Changes panel's keys (`agent_harbor_changes_inbox_words`),
    ## while the panel has the focus.
  InboxTable* = PaneTablePrefix & "inbox"
    ## The Agent Harbor Inbox's keys (`agent_harbor_changes_inbox_words`):
    ## Previous / Next over the server's cursor and the item's priority,
    ## while the Inbox panel or an inbox item's page has the focus.
  TestResultsTable* = PaneTablePrefix & "testResults"
    ## The Test Results pane's per-row operations (`Test-Results-Pane.md`
    ## `TR-AREQ3`): smart open/record, re-record, enter last recording, run
    ## without recording, open in current tab, go to test source, delete
    ## recording.
  PointerTable* = "pointer"
    ## The rows whose key is a pointer gesture (`pointer_rows`). Never on a
    ## scope path: only `keymap_router.routePointer` consults it.

  Catalogue*: seq[CataloguedOperation] = @[
    # --- The debugger (CUA-Keymap.md §4, CodeTracer-TUI.md §4.2) ---------
    op("debugger.continue", GlobalTable, "Continue"),
    op("debugger.reverse-continue", GlobalTable, "Reverse Continue"),
    op("debugger.step-over", GlobalTable, "Step Over"),
    op("debugger.reverse-step-over", GlobalTable, "Reverse Step Over"),
    op("debugger.step-into", GlobalTable, "Step Into"),
    op("debugger.reverse-step-into", GlobalTable, "Reverse Step Into"),
    op("debugger.step-out", GlobalTable, "Step Out"),
    op("debugger.reverse-step-out", GlobalTable, "Reverse Step Out"),
    op("debugger.step-over-statement", GlobalTable, "Step Over Statement"),
    op("debugger.reverse-step-over-statement", GlobalTable,
       "Reverse Step Over Statement"),
    op("debugger.stop", GlobalTable, "Stop"),
    op("debugger.restart", GlobalTable, "Restart"),
    op("debugger.run-to-entry", GlobalTable, "Run to Entry"),
    op("debugger.reset-operation", GlobalTable, "Reset Operation"),
    op("debugger.smart-jump", GlobalTable, "Smart Jump"),
    op("debugger.run-to-cursor", GlobalTable, "Run to Cursor"),
    op("debugger.source-call-jump", GlobalTable, "Jump to Call"),
    op("debugger.previous-call", GlobalTable, "Jump to Previous Call"),
    op("debugger.next-call", GlobalTable, "Jump to Next Call"),
    op("debugger.previous-mutation", GlobalTable, "Jump to Previous Mutation"),
    op("debugger.next-mutation", GlobalTable, "Jump to Next Mutation"),
    op("debugger.jump-to-start", GlobalTable, "Jump to Start"),
    op("debugger.jump-to-end", GlobalTable, "Jump to End"),
    op("debugger.seek-to-tick", GlobalTable, "Seek to Tick"),
    op("debugger.reverse-origin", GlobalTable, "Reverse Origin"),

    # --- The editor PANE: acts on the pane, not on `EditorState` ----------
    op("editor.scroll-line-up", EditorTable, "Scroll Line Up"),
    op("editor.scroll-line-down", EditorTable, "Scroll Line Down"),
    op("editor.scroll-page-up", EditorTable, "Scroll Page Up"),
    op("editor.scroll-page-down", EditorTable, "Scroll Page Down"),
    op("editor.scroll-half-page-up", EditorTable, "Scroll Half Page Up"),
    op("editor.scroll-half-page-down", EditorTable, "Scroll Half Page Down"),
    op("editor.toggle-word-wrap", EditorTable, "Toggle Word Wrap"),
    op("editor.toggle-render-whitespace", EditorTable, "Toggle Render Whitespace"),
    op("editor.toggle-tab-moves-focus", EditorTable, "Toggle Tab Moves Focus"),
    op("editor.toggle-read-only", GlobalTable, "Toggle Read-Only"),
    op("editor.toggle-macro-expansion", EditorTable, "Toggle Macro Expansion"),
    op("editor.center-on-pointer", EditorTable, "Center on Execution Pointer"),
    op("editor.jump-to-value-origin", GlobalTable, "Jump to Value Origin"),
    op("editor.toggle-breakpoint", EditorTable, "Toggle Breakpoint"),
    op("editor.toggle-inline-breakpoint", EditorTable, "Toggle Inline Breakpoint"),
    op("editor.toggle-tracepoint", EditorTable, "Toggle Tracepoint"),
    # Nim's compile-time code, traced into a recording that opens in a new
    # session tab (`viewmodels/nim_tracing_vm`).
    # (macro and static block are catalogued with the editor's other
    # target operations below.)
    op("editor.trace-constant-at-cursor", EditorTable,
       "Trace Constant Initializer"),
    op("editor.trace-eval", EditorTable, "Trace NimScript Evaluation"),

    # --- Find (CUA-Keymap.md §3.5) ----------------------------------------
    op("find.open", GlobalTable, "Find"),
    op("find.open-backward", GlobalTable, "Find Backward"),
    op("find.open-replace", GlobalTable, "Replace"),
    op("find.next", FindTable, "Find Next"),
    op("find.previous", FindTable, "Find Previous"),
    op("find.next-selection-match", EditorTable, "Find Next Selection"),
    op("find.previous-selection-match", EditorTable, "Find Previous Selection"),
    op("find.toggle-case", FindTable, "Toggle Match Case"),
    op("find.toggle-whole-word", FindTable, "Toggle Whole Word"),
    op("find.toggle-regex", FindTable, "Toggle Regular Expression"),
    op("find.toggle-in-selection", FindTable, "Toggle Find in Selection"),
    op("find.toggle-preserve-case", FindTable, "Toggle Preserve Case"),
    op("find.replace-one", FindTable, "Replace"),
    op("find.replace-all", FindTable, "Replace All"),
    op("find.select-all-matches", FindTable, "Select All Matches"),
    op("find.close", FindTable, "Close Find"),
    # PLAT-70 Part C (Find-And-Incremental-Search.md §3.5, §4.5): the
    # session's two exits by name — `find.close` is CUA's spelling of the
    # first — Emacs's `C-w`, and Emacs's `M-s .` launcher.
    op("find.accept", FindTable, "Find: Accept"),
    op("find.cancel", FindTable, "Find: Cancel and Return"),
    op("find.yank-word", FindTable, "Find: Pull Word into Query"),
    op("find.open-symbol-at-caret", GlobalTable, "Find Symbol at Caret"),

    # --- Lists and trees (§3.6) -------------------------------------------
    op("list.focus-previous", ListTable, "Previous Row"),
    op("list.focus-next", ListTable, "Next Row"),
    op("list.focus-page-up", ListTable, "Page Up"),
    op("list.focus-page-down", ListTable, "Page Down"),
    op("list.focus-first", ListTable, "First Row"),
    op("list.focus-last", ListTable, "Last Row"),
    op("list.collapse", ListTable, "Collapse"),
    op("list.expand", ListTable, "Expand"),
    op("list.toggle-expand", ListTable, "Toggle Expand"),
    op("list.activate", ListTable, "Open"),
    op("list.activate-redirected", ListTable, "Open in the Other Tab"),
    op("list.clear-selection", ListTable, "Clear Selection"),
    op("list.filter", ListTable, "Filter"),
    op("list.copy", ListTable, "Copy"),
    # --- The table panes' overflow (Horizontal-Overflow.md §5) -------------
    op("list.show-detail", ListTable, "Show Detail"),
    op("table.resize-column", ListTable, "Resize Column", oaColumnResize),

    # --- Single-line inputs (§3.6) ----------------------------------------
    op("input.move-left", InputTable, "Left"),
    op("input.move-right", InputTable, "Right"),
    op("input.move-word-left", InputTable, "Word Left"),
    op("input.move-word-right", InputTable, "Word Right"),
    op("input.move-start", InputTable, "Start"),
    op("input.move-end", InputTable, "End"),
    op("input.extend-left", InputTable, "Select Left"),
    op("input.extend-right", InputTable, "Select Right"),
    op("input.extend-word-left", InputTable, "Select Word Left"),
    op("input.extend-word-right", InputTable, "Select Word Right"),
    op("input.extend-start", InputTable, "Select to Start"),
    op("input.extend-end", InputTable, "Select to End"),
    op("input.delete-backward", InputTable, "Delete Backward"),
    op("input.delete-forward", InputTable, "Delete Forward"),
    op("input.delete-word-backward", InputTable, "Delete Word Backward"),
    op("input.delete-word-forward", InputTable, "Delete Word Forward"),
    op("input.select-all", InputTable, "Select All"),
    op("input.cut", InputTable, "Cut"),
    op("input.copy", InputTable, "Copy"),
    op("input.paste", InputTable, "Paste"),
    op("input.undo", InputTable, "Undo"),
    op("input.redo", InputTable, "Redo"),
    op("input.history-previous", InputTable, "Previous in History"),
    op("input.history-next", InputTable, "Next in History"),
    op("input.complete", InputTable, "Complete"),
    op("input.toggle-overwrite", InputTable, "Toggle Overwrite"),
    op("input.commit", InputTable, "Accept"),
    op("input.cancel", InputTable, "Cancel"),

    # --- The palette and the command line (§3.7, §3.8) ---------------------
    op("palette.quick-open-file", GlobalTable, "Go to File"),
    op("palette.open-commands", GlobalTable, "Show All Commands"),
    op("palette.go-to-symbol-in-file", GlobalTable, "Go to Symbol in File"),
    op("palette.go-to-symbol", GlobalTable, "Go to Symbol"),
    op("palette.go-to-line", GlobalTable, "Go to Line"),
    op("palette.focus-previous", PaletteTable, "Previous Item"),
    op("palette.focus-next", PaletteTable, "Next Item"),
    op("palette.focus-page-up", PaletteTable, "Page Up"),
    op("palette.focus-page-down", PaletteTable, "Page Down"),
    op("palette.accept", PaletteTable, "Accept"),
    op("palette.close", PaletteTable, "Close"),
    op("command-line.open", GlobalTable, "Open Command Line"),

    # --- The context menu (§3.8) -------------------------------------------
    op("context-menu.open", GlobalTable, "Show Context Menu"),
    op("context-menu.focus-previous", ContextMenuTable, "Previous Entry"),
    op("context-menu.focus-next", ContextMenuTable, "Next Entry"),
    op("context-menu.focus-first", ContextMenuTable, "First Entry"),
    op("context-menu.focus-last", ContextMenuTable, "Last Entry"),
    op("context-menu.enter-submenu", ContextMenuTable, "Open Submenu"),
    op("context-menu.leave-submenu", ContextMenuTable, "Close Submenu"),
    op("context-menu.accept", ContextMenuTable, "Choose"),
    op("context-menu.close", ContextMenuTable, "Close Menu"),

    # --- The workbench (§3.7) ----------------------------------------------
    op("search.find-in-files", GlobalTable, "Find in Files"),
    op("search.next-result", GlobalTable, "Next Search Result"),
    op("search.previous-result", GlobalTable, "Previous Search Result"),
    op("search.toggle-case", GlobalTable, "Toggle Match Case"),
    op("search.toggle-whole-word", GlobalTable, "Toggle Match Whole Word"),
    op("search.toggle-regex", GlobalTable, "Toggle Use Regular Expression"),
    op("session-tabs.next-recent", GlobalTable, "Next Recently Used Tab"),
    op("session-tabs.previous-recent", GlobalTable,
       "Previous Recently Used Tab"),
    op("session-tabs.next", GlobalTable, "Next Tab"),
    op("session-tabs.previous", GlobalTable, "Previous Tab"),
    op("session-tabs.close", GlobalTable, "Close Tab"),
    op("session-tabs.close-all", GlobalTable, "Close All Tabs"),
    op("session-tabs.reopen-closed", GlobalTable, "Reopen Closed Tab"),
    op("session-tabs.new", GlobalTable, "New Tab"),
    op("session.open-file", GlobalTable, "Open File"),
    op("session.toggle-product-mode", GlobalTable, "Toggle Debug / Edit Mode"),
    op("session.re-record", GlobalTable, "Re-record"),
    op("navigation.back", GlobalTable, "Go Back"),
    op("navigation.forward", GlobalTable, "Go Forward"),
    op("layout.focus-next-pane", GlobalTable, "Focus Next Pane"),
    op("layout.focus-previous-pane", GlobalTable, "Focus Previous Pane"),
    op("layout.focus-left", GlobalTable, "Focus Pane Left"),
    op("layout.focus-right", GlobalTable, "Focus Pane Right"),
    op("layout.focus-up", GlobalTable, "Focus Pane Above"),
    op("layout.focus-down", GlobalTable, "Focus Pane Below"),
    op("layout.focus-pane-by-index", GlobalTable, "Focus Pane by Index",
       oaNumber),
    op("layout.focus-pane", GlobalTable, "Focus Pane", oaPane),
    op("layout.maximize-pane", GlobalTable, "Maximize / Restore Pane"),
    op("layout.toggle-side-panels", GlobalTable, "Toggle Side Panels"),
    op("layout.toggle-bottom-panel", GlobalTable, "Toggle Bottom Panel"),
    op("layout.toggle-shell-pane", GlobalTable, "Toggle Shell"),
    op("layout.cancel-drag", GlobalTable, "Cancel Drag"),
    op("debugger.cancel-move", GlobalTable, "Cancel the Move in Flight"),
    op("layout.reveal-next-docked", GlobalTable, "Reveal Next Docked Pane"),
    # The tiling gestures over the docking-layout core (Layout-Gestures
    # §5.2): named here so the palette and a user's row reach them; each
    # front end's default chords arrive with its bindings.
    op("layout.focus-last", GlobalTable, "Focus Previous Focused Pane"),
    op("layout.next-tab", GlobalTable, "Next Tab"),
    op("layout.previous-tab", GlobalTable, "Previous Tab"),
    op("layout.move-left", GlobalTable, "Move Pane Left"),
    op("layout.move-right", GlobalTable, "Move Pane Right"),
    op("layout.move-up", GlobalTable, "Move Pane Up"),
    op("layout.move-down", GlobalTable, "Move Pane Down"),
    op("layout.move-to-edge-left", GlobalTable, "Move Pane to Left Edge"),
    op("layout.move-to-edge-right", GlobalTable, "Move Pane to Right Edge"),
    op("layout.move-to-edge-up", GlobalTable, "Move Pane to Top Edge"),
    op("layout.move-to-edge-down", GlobalTable, "Move Pane to Bottom Edge"),
    op("layout.swap-left", GlobalTable, "Swap Pane Left"),
    op("layout.swap-right", GlobalTable, "Swap Pane Right"),
    op("layout.swap-up", GlobalTable, "Swap Pane Up"),
    op("layout.swap-down", GlobalTable, "Swap Pane Down"),
    op("layout.swap-next", GlobalTable, "Swap with Next Pane"),
    op("layout.grow-left", GlobalTable, "Grow Pane Left",
       oaEdgeFallback),
    op("layout.grow-right", GlobalTable, "Grow Pane Right",
       oaEdgeFallback),
    op("layout.grow-up", GlobalTable, "Grow Pane Up",
       oaEdgeFallback),
    op("layout.grow-down", GlobalTable, "Grow Pane Down",
       oaEdgeFallback),
    op("layout.shrink-left", GlobalTable, "Shrink Pane Left",
       oaEdgeFallback),
    op("layout.shrink-right", GlobalTable, "Shrink Pane Right",
       oaEdgeFallback),
    op("layout.shrink-up", GlobalTable, "Shrink Pane Up",
       oaEdgeFallback),
    op("layout.shrink-down", GlobalTable, "Shrink Pane Down",
       oaEdgeFallback),
    op("layout.split-out-right", GlobalTable, "Split Tab Out Right"),
    op("layout.split-out-down", GlobalTable, "Split Tab Out Down"),
    op("layout.toggle-axis", GlobalTable, "Toggle Split Direction"),
    op("layout.toggle-tabbed", GlobalTable, "Toggle Tabbed / Split"),
    op("layout.zoom", GlobalTable, "Zoom Region"),
    op("layout.zoom-window", GlobalTable, "Zoom Region to Window"),
    op("layout.equalize", GlobalTable, "Equalize Sizes"),
    op("layout.equalize-all", GlobalTable, "Equalize All Sizes"),
    op("layout.rotate", GlobalTable, "Rotate Panes"),
    op("layout.rotate-back", GlobalTable, "Rotate Panes Back"),
    op("layout.reverse", GlobalTable, "Reverse Panes"),
    op("layout.dock-toggle", GlobalTable, "Dock / Restore Pane"),
    op("layout.move-pane-to-new-window", GlobalTable, "Move Pane to New Window"),
    op("layout.arrange-mode", GlobalTable, "Arrange Mode"),
    # The arrange mode's own keys, catalogued so a user can rebind them; their
    # labels were approved on 2026-12-07 (Layout-Gestures §5.3).
    op("layout.arrange-leave", ArrangeTable, "Leave Arrange Mode"),
    op("layout.arrange-resize", ArrangeTable, "Resize Panes"),
    op("layout.arrange-resize-keep", ArrangeResizeTable, "Keep Resize"),
    op("layout.arrange-resize-cancel", ArrangeResizeTable, "Cancel Resize"),
    op("layout.undo", GlobalTable, "Undo Layout Change"),
    op("layout.redo", GlobalTable, "Redo Layout Change"),
    op("menu.open", GlobalTable, "Open Menu"),
    op("menu.toggle", GlobalTable, "Toggle Menu"),
    op("menu.open-folder", GlobalTable, "Open Menu Folder", oaMenuFolder),
    op("window.zoom-in", GlobalTable, "Zoom In"),
    op("window.zoom-out", GlobalTable, "Zoom Out"),
    op("window.toggle-fullscreen", GlobalTable, "Toggle Full Screen"),
    op("window.new", GlobalTable, "New Window"),
    op("window.close", GlobalTable, "Close Window"),
    op("help.keyboard-shortcuts", GlobalTable, "Keyboard Shortcuts"),
    op("help.check-key-delivery", GlobalTable, "Check Key Delivery"),
    op("preferences.open", GlobalTable, "Open Settings"),
    op("app.quit", GlobalTable, "Quit"),
    op("app.suspend", GlobalTable, "Suspend"),
    op("router.cancel-pending", GlobalTable, "Cancel Pending Chord"),
    op("problems.next", GlobalTable, "Next Problem"),
    op("problems.previous", GlobalTable, "Previous Problem"),
    op("build.run", GlobalTable, "Build"),
    op("build.run-program", GlobalTable, "Build and Run"),
    op("project.export", GlobalTable, "Export Project"),
    op("view.low-level-code", GlobalTable, "Show Low Level Code"),
    # --- The text panes' horizontal view (Horizontal-Overflow.md §4.4) -------
    op("view.scroll-left", GlobalTable, "View: Scroll Left"),
    op("view.scroll-right", GlobalTable, "View: Scroll Right"),
    op("view.scroll-left-half", GlobalTable, "View: Scroll Left Half a View"),
    op("view.scroll-right-half", GlobalTable, "View: Scroll Right Half a View"),
    op("view.scroll-to-line-start", GlobalTable, "View: Scroll to Line Start"),
    op("tests.run", GlobalTable, "Run Tests"),
    op("flow.set-multiline", GlobalTable, "Flow: Multiline"),
    op("flow.set-parallel", GlobalTable, "Flow: Parallel"),
    op("flow.set-inline", GlobalTable, "Flow: Inline"),
    op("flow.loop-level-up", GlobalTable, "Flow: Loop Level Up"),
    op("flow.loop-level-down", GlobalTable, "Flow: Loop Level Down"),
    op("variables.toggle-hex-dec", PaneTablePrefix & "state",
       "Toggle Hex / Dec"),
    op("variables.view-memory-dump", PaneTablePrefix & "state",
       "View Memory Dump"),
    op("variables.show-value-origin", PaneTablePrefix & "state",
       "Show Value Origin"),

    # --- The overlays every base shares (`overlay_rows`) ---------------------
    op("menu.focus-previous", MenuTable, "Previous Menu Item"),
    op("menu.focus-next", MenuTable, "Next Menu Item"),
    op("menu.enter-folder", MenuTable, "Open Submenu"),
    op("menu.leave-folder", MenuTable, "Close Submenu"),
    op("menu.accept", MenuTable, "Choose Menu Item"),
    op("menu.close", MenuTable, "Close Menu"),
    op("content-view.close", ContentViewTable, "Close"),
    op("content-view.scroll-up", ContentViewTable, "Scroll Up"),
    op("content-view.scroll-down", ContentViewTable, "Scroll Down"),
    op("content-view.page-up", ContentViewTable, "Page Up"),
    op("content-view.page-down", ContentViewTable, "Page Down"),
    op("terminal-info.close", TerminalInfoTable, "Close"),
    op("terminal-info.scroll-up", TerminalInfoTable, "Scroll Up"),
    op("terminal-info.scroll-down", TerminalInfoTable, "Scroll Down"),
    op("terminal-info.ask-again", TerminalInfoTable, "Ask the Terminal Again"),
    op("terminal-info.glyphs-look-right", TerminalInfoTable,
       "The Glyphs Look Right"),
    op("terminal-info.glyphs-look-wrong", TerminalInfoTable,
       "The Glyphs Look Wrong"),
    op("terminal-info.copy-test", TerminalInfoTable, "Copy a Test String"),
    op("terminal-output.toggle-view", PaneTablePrefix & "terminalOutput",
       "Toggle Lines / Screen"),

    # --- Everything else a user can reach (Input-Routing §3.2) --------------
    # The desktop's `ClientAction`s that name no Monaco command, and the
    # context menus' `ContextAction`s (`client_actions`,
    # `pane_clicks.ContextActionOperations`). No base binds a default chord to
    # these: they are reached from a menu or an element, and a user's row can
    # bind any of them.
    op("session.switch-to-edit", GlobalTable, "Switch to Edit Mode"),
    op("session.switch-to-debug", GlobalTable, "Switch to Debug Mode"),
    op("session.new-file", GlobalTable, "New File"),
    op("session.open-folder", GlobalTable, "Open Folder"),
    op("session.open-recent", GlobalTable, "Open Recent"),
    op("session.save", GlobalTable, "Save"),
    op("session.save-as", GlobalTable, "Save As"),
    op("session.save-all", GlobalTable, "Save All"),
    op("session.debug", GlobalTable, "Debug"),
    op("session.trace", GlobalTable, "Trace"),
    op("session.load-trace", GlobalTable, "Load Trace"),
    op("session.open-trace", GlobalTable, "Open Trace"),
    op("session.open-trace-in-new-tab", GlobalTable, "Open Trace in New Tab"),
    op("session.record-new-trace", GlobalTable, "Record New Trace"),
    op("session.record-from-launch", GlobalTable, "Record from Launch"),
    op("session.new-trace-tab", GlobalTable, "New Trace Tab"),
    op("session.re-record-project", GlobalTable, "Re-record Project"),
    op("session.restart-db-backend", GlobalTable, "Restart DB Backend"),
    op("session.restart-backend-manager", GlobalTable,
       "Restart Backend Manager"),
    op("session.collab-invite", GlobalTable, "Invite Collaborators"),
    op("session.apply-edit-and-reload", GlobalTable, "Apply Edit and Reload"),
    op("session.launch-under-hcr", GlobalTable, "Launch under Hot Code Reload"),
    op("layout.toggle-live-edit-panel", GlobalTable, "Toggle Live Edit Panel"),
    op("tests.open-in-new-tab", PaneTablePrefix & "testResults",
       "Open in a New Tab"),
    op("tests.open-in-current-tab", PaneTablePrefix & "testResults",
       "Open in the Current Tab"),
    op("tests.run-test", PaneTablePrefix & "testResults", "Run Test"),
    op("tests.run-test-in-current-tab", PaneTablePrefix & "testResults",
       "Run Test in the Current Tab"),
    # --- Test Results row actions (`Test-Results-Pane.md` TR-AREQ1..3) ------
    op("tests.smart-open-or-record", TestResultsTable,
       "Smart Open / Run Test"),
    op("tests.rerecord-test", TestResultsTable, "Re-record Test"),
    op("tests.enter-last-recording", TestResultsTable,
       "Enter Last Recording"),
    op("tests.run-without-recording", TestResultsTable,
       "Run Without Recording"),
    op("tests.open-test-in-current-tab", TestResultsTable,
       "Open in Current Tab"),
    op("tests.go-to-source", TestResultsTable, "Go to Test Source"),
    op("tests.delete-recording", TestResultsTable, "Delete Recording"),
    op("build.run-program-in-current-tab", GlobalTable,
       "Build and Run in the Current Tab"),
    op("palette.fixed-search", GlobalTable, "Search in Project"),
    op("search.replace-in-files", GlobalTable, "Replace in Files"),
    op("build.compile", GlobalTable, "Compile"),
    op("build.run-static", GlobalTable, "Run Static"),
    op("layout.save", GlobalTable, "Save Layout"),
    op("layout.load", GlobalTable, "Load Layout"),
    op("layout.reset", GlobalTable, "Reset Layout"),
    op("layout.switch-debug-wide", GlobalTable, "Wide Debug Layout"),
    op("layout.switch-edit-normal", GlobalTable, "Normal Edit Layout"),
    op("layout.new-horizontal-group", GlobalTable, "New Horizontal Tab Group"),
    op("layout.new-vertical-group", GlobalTable, "New Vertical Tab Group"),
    op("layout.new-state", GlobalTable, "New State Pane"),
    op("layout.new-event-log", GlobalTable, "New Event Log"),
    op("layout.new-full-calltrace", GlobalTable, "New Call Trace"),
    op("layout.new-terminal", GlobalTable, "New Terminal"),
    op("layout.pin-pane-left", GlobalTable, "Pin Pane to Left", oaTarget),
    op("layout.pin-pane-bottom", GlobalTable, "Pin Pane to Bottom", oaTarget),
    op("layout.pin-pane-right", GlobalTable, "Pin Pane to Right", oaTarget),
    op("layout.pin-pane-top", GlobalTable, "Pin Pane to Top", oaTarget),
    op("layout.unpin-pane", GlobalTable, "Unpin Pane", oaTarget),
    op("layout.close-pane", GlobalTable, "Close Pane", oaTarget),
    op("view.notifications", GlobalTable, "Show Notifications"),
    op("view.start-window", GlobalTable, "Show Start Window"),
    op("view.theme-0", GlobalTable, "Mac Classic Theme"),
    op("view.theme-1", GlobalTable, "Default Light Theme"),
    op("view.theme-2", GlobalTable, "Default Black Theme"),
    op("view.theme-3", GlobalTable, "Default Dark Theme"),
    # View > Fonts (D-81, `viewmodels/code_font_setting`): the code face.
    op("view.code-font-0", GlobalTable, "Code Font: Space Mono"),
    op("view.code-font-1", GlobalTable, "Code Font: Fira Code"),
    op("view.code-font-2", GlobalTable, "Code Font: Silka Mono"),
    op("view.code-font-3", GlobalTable, "Code Font: Commit Mono"),
    op("view.code-font-4", GlobalTable, "Code Font: Cascadia Code"),
    op("view.code-font-5", GlobalTable, "Code Font: Victor Mono"),
    op("view.code-font-6", GlobalTable, "Code Font: SF Mono"),
    op("view.code-font-7", GlobalTable, "Code Font: Recursive Mono"),
    op("view.extensions", GlobalTable, "Extensions: Open Marketplace"),
    op("view.editor-theme-0", GlobalTable, "Editor Theme"),
    op("view.preview-multiline", GlobalTable, "Preview: Multiline"),
    op("view.preview-single-line", GlobalTable, "Preview: Single Line"),
    op("view.preview-none", GlobalTable, "Preview: None"),
    op("view.source-code", GlobalTable, "Show Source Code"),
    op("view.disassembly", GlobalTable, "View Disassembly"),
    op("view.generated-c-source", GlobalTable, "View Generated C Source"),
    op("view.previous-point-in-time", GlobalTable, "Previous Point in Time"),
    op("view.next-point-in-time", GlobalTable, "Next Point in Time"),
    op("preferences.options", GlobalTable, "Options"),
    # The desktop's editor (the `sharedEditor` developer setting) and the
    # shared editor's base keymap, from the palette.
    op("preferences.toggle-shared-editor", GlobalTable, "Developer: Toggle Shared Editor"),
    op("preferences.keymap-cua", GlobalTable, "Keymap: CUA"),
    op("preferences.keymap-emacs", GlobalTable, "Keymap: Emacs"),
    op("preferences.keymap-vim", GlobalTable, "Keymap: Vim"),
    op("preferences.keymap-kakoune", GlobalTable, "Keymap: Kakoune"),
    # A minified source's formatted view (its source map's), from the palette.
    op("view.toggle-formatted-source", GlobalTable, "View: Toggle Formatted Source View"),
    op("help.user-manual", GlobalTable, "User Manual"),
    op("help.report-problem", GlobalTable, "Report a Problem"),
    op("help.suggest-feature", GlobalTable, "Suggest a Feature"),
    op("help.about", GlobalTable, "About"),
    op("flow.zoom-loop-in", GlobalTable, "Flow: Zoom Loop In"),
    op("flow.zoom-loop-out", GlobalTable, "Flow: Zoom Loop Out"),
    op("flow.loop-level-at-position", GlobalTable,
       "Flow: Loop Level at Position"),
    op("debugger.jump-backward-to-line", GlobalTable, "Jump Backward to Line",
       oaTarget),
    op("debugger.jump-forward-to-call", GlobalTable, "Jump Forward to Call",
       oaTarget),
    op("debugger.jump-backward-to-call", GlobalTable, "Jump Backward to Call",
       oaTarget),
    op("editor.add-breakpoint", EditorTable, "Add Breakpoint", oaTarget),
    op("editor.delete-breakpoint", EditorTable, "Delete Breakpoint", oaTarget),
    op("editor.delete-breakpoints-in-file", EditorTable,
       "Delete Breakpoints in File", oaTarget),
    op("editor.delete-all-breakpoints", EditorTable, "Delete All Breakpoints"),
    op("editor.enable-breakpoint", EditorTable, "Enable Breakpoint", oaTarget),
    op("editor.enable-all-breakpoints", EditorTable, "Enable All Breakpoints"),
    op("editor.disable-breakpoint", EditorTable, "Disable Breakpoint",
       oaTarget),
    op("editor.disable-all-breakpoints", EditorTable,
       "Disable All Breakpoints"),
    op("editor.delete-tracepoint", EditorTable, "Delete Tracepoint"),
    op("editor.enable-tracepoint", EditorTable, "Enable Tracepoint"),
    op("editor.enable-all-tracepoints", EditorTable, "Enable All Tracepoints"),
    op("editor.disable-tracepoint", EditorTable, "Disable Tracepoint"),
    op("editor.disable-all-tracepoints", EditorTable,
       "Disable All Tracepoints"),
    op("editor.collect-tracepoint-results", EditorTable,
       "Collect Enabled Tracepoint Results"),
    op("editor.copy-at", EditorTable, "Copy", oaTarget),
    op("editor.trace-macro-at-cursor", EditorTable,
       "Trace Macro Execution"),
    op("editor.trace-static-block-at-cursor", EditorTable,
       "Trace Static Block Execution"),

    # --- The panes' own (a row's hotspots and context menus) ----------------
    op("calltrace.go-to-call", PaneTablePrefix & "calltrace",
       "Go to this call", oaTarget),
    op("calltrace.toggle-call", PaneTablePrefix & "calltrace",
       "Expand or collapse this call", oaTarget),
    # D-117: a call-trace row's menu, in the spec's words
    # (`CalltraceVM.callRowMenuOf`).
    op("calltrace.jump-to-definition", PaneTablePrefix & "calltrace",
       "Jump to Definition", oaTarget),
    op("calltrace.jump-to-call-site", PaneTablePrefix & "calltrace",
       "Jump to Call Site", oaTarget),
    op("calltrace.expand-all-children", PaneTablePrefix & "calltrace",
       "Expand All Children", oaTarget),
    op("calltrace.collapse-call", PaneTablePrefix & "calltrace", "Collapse",
       oaTarget),
    op("calltrace.add-arguments-to-scratchpad", PaneTablePrefix & "calltrace",
       "Add Arguments to Scratchpad", oaTarget),
    op("calltrace.copy-function-name", PaneTablePrefix & "calltrace",
       "Copy Function Name", oaTarget),
    op("event-log.jump", PaneTablePrefix & "eventLog", "Go to this event",
       oaTarget),
    op("event-log.show-content", PaneTablePrefix & "eventLog",
       "Show the event's full content", oaTarget),
    op("event-log.sort", PaneTablePrefix & "eventLog",
       "Order the log by this column", oaTarget),
    op("layout.activate-tab", GlobalTable, "Activate Tab", oaTarget),
    op("session-tabs.activate", GlobalTable, "Activate Session Tab", oaTarget),
    op("session-tabs.close-tab", GlobalTable, "Close This Session Tab",
       oaTarget),
    # A same-workspace session tab's trace sub-tab (the desktop's caption
    # bar): show that trace, or dismiss a failed one.
    op("session-tabs.activate-sub-tab", GlobalTable, "Activate Trace Sub-Tab",
       oaTarget),
    op("layout.toggle-docked-pane", GlobalTable,
       "Show or Hide This Docked Pane", oaTarget),
    op("editor.add-column-breakpoint", EditorTable, "Add Column Breakpoint",
       oaTarget),
    op("variables.hide-other-process-watches", PaneTablePrefix & "state",
       "Hide Watches from Other Processes"),
    op("video-player.seek-frame", GlobalTable, "Video: Seek to Frame", oaTarget),
    op("video-player.seek-draw", GlobalTable, "Video: Show Draw Call", oaTarget),
    op("video-player.select-pixel", GlobalTable, "Video: Select Pixel", oaTarget),
    op("pixel-history.activate", GlobalTable, "Pixel History: Go to Draw Call",
       oaTarget),
    op("pixel-history.show-value-origin", GlobalTable,
       "Pixel History: Show Value Origin", oaTarget),
    op("shader-debug.step", GlobalTable, "Shader Debug: Step", oaTarget),
    op("point-list.select", PaneTablePrefix & "pointList", "Select this point",
       oaTarget),
    op("terminal-output.jump-to-write", PaneTablePrefix & "terminalOutput",
       "Go to this output", oaTarget),
    op("scratchpad.remove", PaneTablePrefix & "scratchpad", "Remove this value",
       oaTarget),
    op("vcs.open-file-diff", PaneTablePrefix & "vcs", "Open this file's diff",
       oaTarget),
    op("vcs.toggle-commit", PaneTablePrefix & "vcs",
       "Expand or collapse this commit", oaTarget),
    op("search.open-result", PaneTablePrefix & "search", "Open this result",
       oaTarget),
    op("status.copy-path", GlobalTable, "Copy the Current File's Path"),
    op("low-level.toggle-sync", PaneTablePrefix & "lowLevelCode",
       "Keep the Listing in Step with the Source"),
    op("verification.run", PaneTablePrefix & "verification",
       "Run the Project's Verifier"),
    op("verification.stop", PaneTablePrefix & "verification",
       "Stop the Verifier"),
    op("requests.select", PaneTablePrefix & "requests", "Select this request",
       oaTarget),
    op("variables.toggle-expand", PaneTablePrefix & "state",
       "Expand or collapse this value", oaTarget),
    op("variables.value-history", PaneTablePrefix & "state",
       "Show this value's history", oaTarget),
    op("variables.value-origin", PaneTablePrefix & "state",
       "Show this value's origin", oaTarget),
    op("variables.load-more", PaneTablePrefix & "state", "Load more members",
       oaTarget),
    op("variables.jump-to-value", PaneTablePrefix & "state", "Jump to value",
       oaTarget),
    op("history.seek-to-tick", PaneTablePrefix & "state", "Go to this moment",
       oaTarget),
    op("scratchpad.add-value", GlobalTable, "Add value to scratchpad",
       oaTarget),
    op("scratchpad.add-all-values", GlobalTable,
       "Add all values to scratchpad", oaTarget),
    op("file-tree.open", PaneTablePrefix & "fileTree", "Open this file",
       oaTarget),
    op("file-tree.toggle-folder", PaneTablePrefix & "fileTree",
       "Expand or collapse this folder", oaTarget),
    op("file-tree.activate", PaneTablePrefix & "fileTree",
       "Open this file, or expand or collapse this folder", oaTarget),
    op("file-tree.create", PaneTablePrefix & "fileTree", "Create", oaTarget),
    op("file-tree.rename", PaneTablePrefix & "fileTree", "Rename", oaTarget),
    op("file-tree.delete", PaneTablePrefix & "fileTree", "Delete", oaTarget),
    op("file-tree.edit", PaneTablePrefix & "fileTree", "Edit", oaTarget),
    op("agent-activity.attach-upload", PaneTablePrefix & "agentActivity",
       "Attach: Upload"),
    op("agent-activity.attach-files-folders", PaneTablePrefix & "agentActivity",
       "Attach: Files and Folders"),
    op("agent-activity.attach-editor-selection",
       PaneTablePrefix & "agentActivity", "Attach: Editor Selection"),
    op("agent-activity.attach-recording", PaneTablePrefix & "agentActivity",
       "Attach: Recording"),
    op("agent-activity.start-worktree-session", GlobalTable,
       "Start Agentic Worktree Session"),
    op("agent-harbor.sessions", GlobalTable, "Agent Harbor: Sessions"),
    op("agent-harbor.inbox", GlobalTable, "Agent Harbor: Inbox"),
    op("agent-harbor.open-session", GlobalTable, "Agent Harbor: Open Session",
       oaTarget),
    op("requests.go-to-handler", PaneTablePrefix & "requests", "Go to Handler",
       oaTarget),
    op("requests.copy-url", PaneTablePrefix & "requests", "Copy URL", oaTarget),
    op("requests.filter-method", PaneTablePrefix & "requests",
       "Filter by Method", oaTarget),
    op("requests.filter-status", PaneTablePrefix & "requests",
       "Filter by Status", oaTarget),
    op("requests.clear-filters", PaneTablePrefix & "requests", "Clear Filters"),
    op("low-level.go-to-source-line", PaneTablePrefix & "lowLevelCode",
       "Go to Source Line", oaTarget),
    op("low-level.show-source-line", PaneTablePrefix & "lowLevelCode",
       "Show Source Line", oaTarget),
    op("low-level.copy-instruction", PaneTablePrefix & "lowLevelCode",
       "Copy Instruction", oaTarget),
    op("low-level.copy-source-location", PaneTablePrefix & "lowLevelCode",
       "Copy Source Location", oaTarget),
    op("verification.go-to-source", PaneTablePrefix & "verification",
       "Go to Source", oaTarget),
    op("verification.open-counterexample", PaneTablePrefix & "verification",
       "Step Through the Counterexample", oaTarget),
    op("verification.copy-message", PaneTablePrefix & "verification",
       "Copy Message", oaTarget),
    op("verification.copy-location", PaneTablePrefix & "verification",
       "Copy Location", oaTarget),
    op("verification.close-counterexample", PaneTablePrefix & "verification",
       "Close the Counterexample"),
    op("constraints.go-to-source", PaneTablePrefix & "constraints",
       "Go to Source", oaTarget),
    op("constraints.copy-name", PaneTablePrefix & "constraints", "Copy Name",
       oaTarget),
    op("constraints.copy-source-location", PaneTablePrefix & "constraints",
       "Copy Source Location", oaTarget),
    op("frame-viewer.next-frame", GlobalTable, "Next frame", oaTarget),
    op("frame-viewer.previous-frame", GlobalTable, "Previous frame", oaTarget),
    op("frame-viewer.go-to-frame", GlobalTable, "Go to this frame", oaTarget),
    # The Video Player's own keys (Visual-Replay.md § Keyboard Shortcuts): its
    # pane's table while it has the focus, the picker's and the magnifier's
    # layers while they are open (`overlay_rows`).
    # A story host's playback chrome (`stories/agent_harbor_playback`): the
    # controls its buttons carry, and the terminal story host's keys for them
    # (`overlay_rows`).
    op("story-playback.play", StoryPlaybackTable, "Playback: Play / Pause"),
    op("story-playback.step", StoryPlaybackTable, "Playback: Step"),
    op("story-playback.previous", StoryPlaybackTable, "Playback: Previous Moment"),
    op("story-playback.next", StoryPlaybackTable, "Playback: Next Moment"),
    op("story-playback.rewind", StoryPlaybackTable, "Playback: Rewind"),
    # The session activity timeline (`agent_harbor_activity_words`): open and
    # close the focused line, step into it, open every group, close
    # everything, and move the focus.
    op("session-activity.open", SessionActivityTable, "Activity: Open the Line"),
    op("session-activity.close", SessionActivityTable, "Activity: Close the Line"),
    op("session-activity.step-in", SessionActivityTable, "Activity: Step In"),
    op("session-activity.expand-all", SessionActivityTable, "Activity: Expand All"),
    op("session-activity.collapse-all", SessionActivityTable, "Activity: Collapse All"),
    op("session-activity.focus-next", SessionActivityTable, "Activity: Next Line"),
    op("session-activity.focus-previous", SessionActivityTable, "Activity: Previous Line"),
    op("session-activity.toggle", SessionActivityTable, "Activity: Open or Close",
       oaTarget),
    op("session-activity.copy", SessionActivityTable, "Activity: Copy", oaTarget),
    # The composer under an opened Agent Harbor session's activity (CTF-M13):
    # its field takes the focus (`agent_harbor_session_composer_words`).
    op("session-composer.focus", SessionActivityTable, "Activity: Write an Instruction"),
    # The tab's other part, the session's changes
    # (`agent_harbor_session_parts`).
    op("session-activity.show-changes", SessionActivityTable,
       "Activity: Show the Changes"),
    op("session-activity.jump-to-latest", SessionActivityTable,
       "Activity: Jump to Latest"),
    op("session-activity.retry", SessionActivityTable, "Activity: Retry"),
    # The suggested-actions block at a session timeline's end
    # (`agent_harbor_suggested_actions_words`): presses only.
    op("suggested-actions.toggle", SessionActivityTable,
       "Suggested Actions: Check or Uncheck", oaTarget),
    op("suggested-actions.approve", SessionActivityTable, "Suggested Actions: Approve"),
    op("suggested-actions.dismiss", SessionActivityTable, "Suggested Actions: Dismiss"),
    # The control center (`agent_harbor_control_center_words`): the launch
    # form's mode and initiative (presses), and the waiting sessions (keys
    # and presses).
    op("control-center.new-task", ControlCenterTable, "Control Center: New Task"),
    op("control-center.new-initiative", ControlCenterTable,
       "Control Center: New Initiative"),
    op("control-center.launch-for", ControlCenterTable,
       "Control Center: Launch For an Initiative", oaTarget),
    op("control-center.open-session", ControlCenterTable,
       "Control Center: Open a Waiting Session", oaTarget),
    op("control-center.next", ControlCenterTable, "Control Center: Next Waiting Session"),
    op("control-center.previous", ControlCenterTable,
       "Control Center: Previous Waiting Session"),
    op("control-center.open", ControlCenterTable,
       "Control Center: Open the Focused Session"),
    # The status line's gaze mark (`agent_harbor_gaze_words`): the one key
    # that pauses and resumes gaze tracking (Eye-Tracking-Context "Privacy
    # and control"), and a press on the mark.
    op("gaze.toggle-pause", GlobalTable, "Gaze: Pause or Resume Tracking"),
    # A multi-process recording's process switcher
    # (`agent_harbor_process_switcher_words`, P2c study D82): the next and
    # previous process anywhere in the window, and a process by its number
    # while the switcher has the focus or by a press on its button. Following
    # a correlation marker is the marker's own jump (Correlation-Markers.md
    # §5.3), not an operation of the switcher.
    op("process-switcher.next", GlobalTable, "Process Switcher: Next Process"),
    op("process-switcher.previous", GlobalTable, "Process Switcher: Previous Process"),
    op("process-switcher.select", ProcessSwitcherTable,
       "Process Switcher: Show Process by Number", oaNumber),
    # The omnibox composer (`agent_harbor_composer_words`): send, move the
    # destination, and what a press on its chips, rows and Recent does.
    op("composer.send", ComposerTable, "Composer: Send"),
    op("composer.next-destination", ComposerTable, "Composer: Next Destination"),
    op("composer.previous-destination", ComposerTable, "Composer: Previous Destination"),
    op("composer.cite", ComposerTable, "Composer: Cite or Uncite", oaTarget),
    op("composer.add-context", ComposerTable, "Composer: Add Context"),
    op("composer.send-again", ComposerTable, "Composer: Send Here as Well", oaTarget),
    op("composer.retry", ComposerTable, "Composer: Retry"),
    op("composer.stop", ComposerTable, "Composer: Stop the Agent"),
    op("composer.recall", ComposerTable, "Composer: Recall an Instruction", oaTarget),
    # The omnibox's result commands (`agent_harbor_results_words`): open,
    # move, insert, and what a press on `+N more` and the way back does.
    op("results.open", ResultsTable, "Results: Open", oaTarget),
    op("results.next", ResultsTable, "Results: Next Row"),
    op("results.previous", ResultsTable, "Results: Previous Row"),
    op("results.insert", ResultsTable, "Results: Insert the Completion"),
    op("results.more", ResultsTable, "Results: Show the Whole Group", oaTarget),
    op("results.all", ResultsTable, "Results: Show Every Group"),
    # The Agent Harbor Changes panel (`agent_harbor_changes_inbox_words`):
    # move the keyboard through the spec cards or the files, open or close
    # the one it is on, step the tabs, scroll a page.
    op("changes.focus-next", ChangesTable, "Changes: Next Item"),
    op("changes.focus-previous", ChangesTable, "Changes: Previous Item"),
    op("changes.toggle", ChangesTable, "Changes: Open or Close the Item"),
    op("changes.next-tab", ChangesTable, "Changes: Next Tab"),
    op("changes.previous-tab", ChangesTable, "Changes: Previous Tab"),
    op("changes.page-down", ChangesTable, "Changes: Scroll Down a Page"),
    op("changes.page-up", ChangesTable, "Changes: Scroll Up a Page"),
    # In an opened session's tab: back to its activity.
    op("changes.show-activity", ChangesTable, "Changes: Show the Activity"),
    # The Agent Harbor Inbox (`agent_harbor_changes_inbox_words`): Previous
    # and Next over the server's cursor, the item's priority, scrolling.
    op("inbox.next", InboxTable, "Inbox: Next Item"),
    op("inbox.previous", InboxTable, "Inbox: Previous Item"),
    op("inbox.priority-1", InboxTable, "Inbox: Priority Urgent"),
    op("inbox.priority-2", InboxTable, "Inbox: Priority High"),
    op("inbox.priority-3", InboxTable, "Inbox: Priority Normal"),
    op("inbox.priority-4", InboxTable, "Inbox: Priority Low"),
    op("inbox.scroll-down", InboxTable, "Inbox: Scroll Down"),
    op("inbox.scroll-up", InboxTable, "Inbox: Scroll Up"),
    op("inbox.page-down", InboxTable, "Inbox: Scroll Down a Page"),
    op("inbox.page-up", InboxTable, "Inbox: Scroll Up a Page"),
    op("video-player.toggle-play", VideoPlayerTable, "Video: Play / Pause"),
    op("video-player.rewind", VideoPlayerTable, "Video: Rewind"),
    op("video-player.fast-forward", VideoPlayerTable, "Video: Fast Forward"),
    op("video-player.step-frame-back", VideoPlayerTable, "Video: Previous Frame"),
    op("video-player.step-frame-forward", VideoPlayerTable, "Video: Next Frame"),
    op("video-player.step-draw-back", VideoPlayerTable, "Video: Previous Draw"),
    op("video-player.step-draw-forward", VideoPlayerTable, "Video: Next Draw"),
    op("video-player.jump-start", VideoPlayerTable, "Video: Jump to Start"),
    op("video-player.jump-end", VideoPlayerTable, "Video: Jump to End"),
    op("video-player.toggle-picker", VideoPlayerTable, "Video: Toggle Picker"),
    op("video-player.cancel-picker", VideoPickerTable, "Video: Cancel Picker"),
    op("video-player.move-magnifier-left", VideoMagnifierTable,
       "Video: Move the Picked Pixel Left", oaNumber),
    op("video-player.move-magnifier-right", VideoMagnifierTable,
       "Video: Move the Picked Pixel Right", oaNumber),
    op("video-player.move-magnifier-up", VideoMagnifierTable,
       "Video: Move the Picked Pixel Up", oaNumber),
    op("video-player.move-magnifier-down", VideoMagnifierTable,
       "Video: Move the Picked Pixel Down", oaNumber),
    op("video-player.commit-pick", VideoMagnifierTable,
       "Video: Pick This Pixel"),

    # --- The terminal's modal machine, under the Vim and Kakoune bases ----
    # (§5.5 / CodeTracer-TUI.md §4.1: its mode is state; these are the
    # operations its keys run.)
    op("inspect.open", GlobalTable, "Inspect"),
    op("modal.return-to-normal", GlobalTable, "Return to NORMAL"),
  ]

func parseColumnResize*(arg: string):
    tuple[ok: bool; column: string; delta: int] =
  ## `table.resize-column`'s argument: `[column,]delta`, `delta` a non-zero
  ## signed number of cells; `column` "" for the focused one.
  let comma = arg.rfind(',')
  let column = if comma < 0: "" else: arg[0 ..< comma].strip
  let number = (if comma < 0: arg else: arg[comma + 1 .. ^1]).strip
  var delta = 0
  try:
    delta = parseInt(if number.startsWith("+"): number[1 .. ^1] else: number)
  except ValueError:
    return (false, "", 0)
  if delta == 0:
    return (false, "", 0)
  (true, column, delta)

const CatalogueIndex = (block:
  var index = initTable[string, int]()
  for i, o in Catalogue: index[o.name] = i
  index)
  ## Each catalogued name's position, built when this module compiles. A
  ## base checks every row's operation here as it loads; the scan this
  ## replaced copied each of the catalogue's 507 entries it passed on the
  ## JavaScript backend, about half of building a base there.

func operationIndex*(name: string): int =
  CatalogueIndex.getOrDefault(name, -1)

func isCatalogued*(name: string): bool =
  ## A namespaced name (it contains a dot) that this catalogue lists. A
  ## vocabulary operation never contains a dot.
  '.' in name and operationIndex(name) >= 0

func splitOperation*(text: string): tuple[name, arg: string] =
  ## `layout.focus-pane(file-tree)` → (`layout.focus-pane`, `file-tree`).
  let open = text.find('(')
  if open < 0 or not text.endsWith(")"):
    return (text, "")
  (text[0 ..< open], text[open + 1 ..< text.len - 1])

func argumentProblem*(name, arg: string): string =
  ## Why `arg` is not an argument of catalogued operation `name`, or "".
  let i = operationIndex(name)
  if i < 0:
    return "'" & name & "' is not an operation"
  case Catalogue[i].arg
  of oaNone:
    if arg.len > 0: "'" & name & "' takes no argument" else: ""
  of oaNumber:
    var n = 0
    try: n = parseInt(arg)
    except ValueError: return "'" & name & "' takes a number, not '" & arg & "'"
    if n < 1: "'" & name & "' takes a positive number" else: ""
  of oaPane:
    if arg notin PaneArguments:
      "'" & name & "' takes a pane (" & PaneArguments.join(", ") & ")"
    else: ""
  of oaMenuFolder:
    if arg notin MenuFolderArguments:
      "'" & name & "' takes a menu folder (" & MenuFolderArguments.join(", ") &
        ")"
    else: ""
  of oaColumnResize:
    let parsed = parseColumnResize(arg)
    if parsed.ok: ""
    else: "'" & name & "' takes [column,]cells, a signed number of cells"
  of oaEdgeFallback:
    if arg notin ["", "edge"]: "'" & name & "' takes edge or nothing" else: ""
  of oaTarget:
    if arg.len > 0: "'" & name & "' acts on an element, not on '" & arg & "'"
    else: ""

func tableOfOperation*(name: string): string =
  ## Where a user row naming `name` is installed: the catalogue's table for
  ## a namespaced operation, the editor table for a vocabulary one.
  let i = operationIndex(name)
  if i >= 0: Catalogue[i].table else: EditorTable

func operationLabelOf*(name: string): string =
  ## The catalogue's human label for `name` (the name itself when it has
  ## none) — what an inert operation's note and the shortcut reference say.
  let i = operationIndex(name)
  if i >= 0: Catalogue[i].label else: name
