## headless_app/context_menu_model.nim — a context menu as a value: what
## choosing an entry does (`ContextAction`, and the operation each runs), the
## menu a press opens (`ContextMenuModel`, its entries and what it was opened
## on) and an open menu's state (`ContextMenuState`).
##
## Kept apart from `pane_clicks`, which builds the menus and re-exports this
## module, so a front-end that only shows or routes a menu (the desktop
## renderer's Agent Harbor session list) imports the types without the menu
## builders' SDK dependencies. Pure data: native and JavaScript.

import ct_docking_layout/layout_model
import ./codetracer_panes

type
  ContextAction* = enum
    ## What choosing a context-menu entry does. One value per DISTINCT
    ## operation the context menus run, so a host's `case` over it is the
    ## exhaustive list of what it must route. Top is the native hosts'
    ## additional auto-hide edge; the remaining operations mirror desktop.
    caNone = "none"
    caPinLeft = "pin-left"
    caPinBottom = "pin-bottom"
    caPinRight = "pin-right"
    caPinTop = "pin-top"
    caUnpin = "unpin"
    caClosePane = "close-pane"
    caMaximise = "maximise"
    caCopy = "copy"
    caFind = "find"
    caJumpToLine = "jump-to-line"
    caRunToCursor = "run-to-cursor"
    caJumpBackwardToLine = "jump-backward-to-line"
    caJumpToCall = "jump-to-call"
    caJumpForwardToCall = "jump-forward-to-call"
    caJumpBackwardToCall = "jump-backward-to-call"
    caAddBreakpoint = "add-breakpoint"
    caToggleInlineBreakpoint = "toggle-inline-breakpoint"
    caDeleteBreakpoint = "delete-breakpoint"
    caEnableBreakpoint = "enable-breakpoint"
    caDisableBreakpoint = "disable-breakpoint"
    caDeleteBreakpointsInFile = "delete-breakpoints-in-file"
    caDeleteAllBreakpoints = "delete-all-breakpoints"
    caAddTracepoint = "add-tracepoint"
    caToggleCallChildren = "toggle-call-children"
    caCallJumpToDefinition = "call-jump-to-definition"
      ## D-117: a call-trace row's menu, the spec's six entries
      ## (codetracer-specs GUI/Core-Panes/Call-Trace-Pane.md § Context Menu)
      ## as `CalltraceVM.callRowMenuOf` decides them, in its order. The call
      ## is `ContextTarget.index`; its function's file and line are `path`
      ## and `line`, its name `text`, its arguments `values`.
    caCallJumpToCallSite = "call-jump-to-call-site"
    caCallExpandAllChildren = "call-expand-all-children"
    caCallCollapse = "call-collapse"
    caCallAddArgumentsToScratchpad = "call-add-arguments-to-scratchpad"
    caCallCopyFunctionName = "call-copy-function-name"
    caToggleValueHistory = "toggle-value-history"
    caShowValueOrigin = "show-value-origin"
    caAddValueToScratchpad = "add-value-to-scratchpad"
    caAddAllValuesToScratchpad = "add-all-values-to-scratchpad"
    caJumpToValue = "jump-to-value"
    caFileCreate = "file-create"
      ## The Files pane's menu (Filesystem-Pane.md § "Context menu"): the
      ## four entries `FilesystemVM.fileTreeMenu` decides, in its order.
    caFileRename = "file-rename"
    caFileDelete = "file-delete"
    caFileEdit = "file-edit"
    caAgentAttachUpload = "agent-attach-upload"
      ## PLAT-54: the Agent Activity prompt's `+` menu
      ## (`agentAddContextMenu`), its four items in the desktop's order.
    caAgentAttachFilesFolders = "agent-attach-files-folders"
    caAgentAttachEditorSelection = "agent-attach-editor-selection"
    caAgentAttachRecording = "agent-attach-recording"
    caRequestGoToHandler = "request-go-to-handler"
      ## PLAT-58: the Requests row's menu (Request-Panel.md § N.5), the
      ## entries `RequestPanelVM.rowMenu` decides, in its order; the request
      ## is `ContextTarget.index` (its id).
    caRequestCopyUrl = "request-copy-url"
    caRequestFilterMethod = "request-filter-method"
      ## …and a Method picker's choice: the filter becomes
      ## `ContextTarget.text` ("" for every method).
    caRequestFilterStatus = "request-filter-status"
      ## …and a Status picker's choice (`text`: "2xx" … "5xx", or "").
    caRequestClearFilters = "request-clear-filters"
    caLowLevelGoToSourceLine = "low-level-go-to-source-line"
      ## PLAT-60: an instruction's menu in the Low Level Code pane, the
      ## entries `LowLevelCodeVM.rowMenu` decides, in its order; the
      ## instruction is `ContextTarget.index`, its offset `line`.
    caLowLevelShowSourceLine = "low-level-show-source-line"
    caLowLevelCopyInstruction = "low-level-copy-instruction"
    caLowLevelCopySourceLocation = "low-level-copy-source-location"
    caVerificationGoToSource = "verification-go-to-source"
      ## PLAT-63: a line's menu in the Verification pane, the entries
      ## `VerificationVM.rowMenu` decides, in its order; the line is
      ## `ContextTarget.text` (its key).
    caVerificationOpenCounterexample = "verification-open-counterexample"
    caVerificationCopyMessage = "verification-copy-message"
    caVerificationCopyLocation = "verification-copy-location"
    caVerificationCloseCounterexample = "verification-close-counterexample"
    caConstraintGoToSource = "constraint-go-to-source"
      ## PLAT-62: a Constraints row's menu, the entries
      ## `ConstraintsVM.rowMenu` decides, in its order; the row is
      ## `ContextTarget.index` (its index in the ViewModel's rows) and its
      ## name `ContextTarget.text`.
    caConstraintCopyName = "constraint-copy-name"
    caConstraintCopySourceLocation = "constraint-copy-source-location"
    caTraceMacro = "trace-macro"
      ## Nim's compile-time tracing (`viewmodels/nim_tracing_vm`): the
      ## editor's four entries, offered where the caret is on what they
      ## trace; each runs its `editor.trace-*` operation at the menu's line
      ## and column.
    caTraceStaticBlock = "trace-static-block"
    caTraceConstant = "trace-constant"
    caTraceEval = "trace-eval"
    caToggleMacroExpansion = "toggle-macro-expansion"
      ## Editor-Hosted-Front-Ends §E15: Toggle Macro Expansion on the menu's
      ## line — the expansion of the Nim macro call there opened beside the
      ## source, or closed. Offered only by a front-end that draws the Macro
      ## Expansion pane (`editorTextContextMenu`'s `macroExpansion`).
    caPixelShowValueOrigin = "pixel-show-value-origin"
      ## A Pixel History entry's "Show value origin" (K76): the origin chain
      ## of the recorded value the colour that draw wrote came from, or the
      ## refusal by name (`pixel_history_vm.valueOriginOf`); the entry is
      ## `ContextTarget.index`.
    caOpenAgentHarborSession = "open-agent-harbor-session"
      ## CTF-M3: an entry of the Agent Harbor session list (the top bar's
      ## `[N Agent Harbor sessions]` menu): opens that session as a tab; the
      ## entry carries the session's id as its value.
    caActivateSessionTab = "activate-session-tab"
      ## CTF-M3 4e: an entry of the caption strip's `+N` menu: shows that
      ## session tab; the entry carries the tab's index as its value.
    caTestSmartOpenOrRecord = "test-smart-open-or-record"
      ## CTFEAT-M3 (`Test-Results-Pane.md` TR-AREQ1..3): per-row Test Results
      ## context menu operations, backed by `TestResultsVM.rowContextMenu`.
    caTestRerecord = "test-rerecord"
    caTestEnterLastRecording = "test-enter-last-recording"
    caTestRunWithoutRecording = "test-run-without-recording"
    caTestOpenInCurrentTab = "test-open-in-current-tab"
    caTestGoToSource = "test-go-to-source"
    caTestDeleteRecording = "test-delete-recording"

  ContextMenuKind* = enum
    cmkTab = "tab"
    cmkEditorText = "editor-text"
    cmkCallTraceRow = "call-trace-row"
    cmkCallArgument = "call-argument"
    cmkVariablesRow = "variables-row"
    cmkFlowValue = "flow-value"
    cmkValueHistoryEntry = "value-history-entry"
      ## PLAT-51: a row of a variable's value history (the desktop's history
      ## popover row, `ui/value.createHistoryContextMenu`).
    cmkDockLabel = "dock-label"
    cmkFileTreeNode = "file-tree-node"
      ## A row of the Files pane's tree (K19).
    cmkAgentAddContext = "agent-add-context"
      ## The Agent Activity prompt's `+` (the desktop's
      ## `.agent-add-context-dropdown`): opened by a press, not a right-click.
    cmkRequestRow = "request-row"
      ## PLAT-58: a row of the Requests pane (K59).
    cmkRequestPicker = "request-picker"
      ## PLAT-58: the Requests pane's Method or Status picker, opened as a
      ## dropdown (K60): one entry per option, the current one hinted.
    cmkLowLevelRow = "low-level-row"
      ## PLAT-60: an instruction of the Low Level Code pane (K62).
    cmkVerificationRow = "verification-row"
      ## PLAT-63: a finding, an offer or a step of the Verification pane
      ## (K65).
    cmkConstraintRow = "constraint-row"
      ## PLAT-62: a row of the Constraints pane (K68).
    cmkPixelHistoryEntry = "pixel-history-entry"
      ## A Pixel History entry, one draw call that wrote the pixel (K76).
    cmkAgentHarborSessions = "agent-harbor-sessions"
      ## CTF-M3: the Agent Harbor session list, opened from the top bar's
      ## item: every listed session without a tab.
    cmkTestResultsRow = "test-results-row"
      ## CTFEAT-M3: a test row's right-click context menu in the Test Results
      ## pane (`Test-Results-Pane.md` TR-AREQ2/TR-AREQ3).
    cmkSessionTabsOverflow = "session-tabs-overflow"
      ## CTF-M3 4e: the caption strip's `+N` menu, opened from its chip (or
      ## from the active tab when the chip gave way): the tabs it hides.

  ContextMenuEntry* = object
    label*: string
    hint*: string
      ## The desktop's hint column (a chord, a gesture).
    action*: ContextAction
    enabled*: bool
    reason*: string
      ## Why a disabled entry is disabled.
    carriesValue*: bool
      ## PLAT-58: the entry names its own value (a picker's option), which
      ## the chosen target carries in `text` (`choose`) — "" included.
    value*: string

  NamedValue* = tuple[name, value: string]

  ContextTarget* = object
    ## What the menu was opened ON — the facts its actions need.
    pane*: PaneKind
    path*: string
      ## A file (editor) or a variable path (Variables).
    line*: int
      ## An editor line, 1-based.
    column*: int
      ## The editor column pressed, 1-based (0: none).
    index*: int64
      ## A call-trace row's call index.
    tick*: uint64
      ## An event's or a history entry's moment.
    token*: string
      ## The word under the pointer in the editor — what the call jumps send
      ## (`callTokenAt`); empty when the press was not on a word.
    tokenError*: string
      ## Why there is no usable word (the desktop's "Multiple calls of 'x' on
      ## line N." for an ambiguous Rust path); the call jumps report it.
    text*: string
      ## The editor line's text (Copy) or a value's text (scratchpad).
    expression*: string
      ## A value's name (scratchpad, Jump to value).
    values*: seq[NamedValue]
      ## Every value shown on the editor line ("Add all values to scratchpad").
    edge*: LayoutEdge
      ## A docked pane's edge (`cmkDockLabel`).

  ContextMenuModel* = object
    kind*: ContextMenuKind
    target*: ContextTarget
    entries*: seq[ContextMenuEntry]

  ContextMenuState* = object
    ## An open (or closed) context menu.
    open*: bool
    menu*: ContextMenuModel
    selected*: int
      ## The entry the keyboard is on (-1 none); a pointer hovering an entry
      ## moves it there.
    anchorRow*, anchorCol*: int
      ## Where it was opened: a cell (terminal) or, scaled, a pixel (GPUI).

const ContextActionOperations*: array[ContextAction, string] = [
    caNone: "",
    caPinLeft: "layout.pin-pane-left",
    caPinBottom: "layout.pin-pane-bottom",
    caPinRight: "layout.pin-pane-right",
    caPinTop: "layout.pin-pane-top",
    caUnpin: "layout.unpin-pane",
    caClosePane: "layout.close-pane",
    caMaximise: "layout.maximize-pane",
    caCopy: "editor.copy-at",
    caFind: "find.open",
    caJumpToLine: "debugger.smart-jump",
    caRunToCursor: "debugger.run-to-cursor",
    caJumpBackwardToLine: "debugger.jump-backward-to-line",
    caJumpToCall: "debugger.source-call-jump",
    caJumpForwardToCall: "debugger.jump-forward-to-call",
    caJumpBackwardToCall: "debugger.jump-backward-to-call",
    caAddBreakpoint: "editor.add-breakpoint",
    caToggleInlineBreakpoint: "editor.toggle-inline-breakpoint",
    caDeleteBreakpoint: "editor.delete-breakpoint",
    caEnableBreakpoint: "editor.enable-breakpoint",
    caDisableBreakpoint: "editor.disable-breakpoint",
    caDeleteBreakpointsInFile: "editor.delete-breakpoints-in-file",
    caDeleteAllBreakpoints: "editor.delete-all-breakpoints",
    caAddTracepoint: "editor.toggle-tracepoint",
    caToggleCallChildren: "calltrace.toggle-call",
    caCallJumpToDefinition: "calltrace.jump-to-definition",
    caCallJumpToCallSite: "calltrace.jump-to-call-site",
    caCallExpandAllChildren: "calltrace.expand-all-children",
    caCallCollapse: "calltrace.collapse-call",
    caCallAddArgumentsToScratchpad: "calltrace.add-arguments-to-scratchpad",
    caCallCopyFunctionName: "calltrace.copy-function-name",
    caToggleValueHistory: "variables.value-history",
    caShowValueOrigin: "variables.show-value-origin",
    caAddValueToScratchpad: "scratchpad.add-value",
    caAddAllValuesToScratchpad: "scratchpad.add-all-values",
    caJumpToValue: "variables.jump-to-value",
    caFileCreate: "file-tree.create",
    caFileRename: "file-tree.rename",
    caFileDelete: "file-tree.delete",
    caFileEdit: "file-tree.edit",
    caAgentAttachUpload: "agent-activity.attach-upload",
    caAgentAttachFilesFolders: "agent-activity.attach-files-folders",
    caAgentAttachEditorSelection: "agent-activity.attach-editor-selection",
    caAgentAttachRecording: "agent-activity.attach-recording",
    caRequestGoToHandler: "requests.go-to-handler",
    caRequestCopyUrl: "requests.copy-url",
    caRequestFilterMethod: "requests.filter-method",
    caRequestFilterStatus: "requests.filter-status",
    caRequestClearFilters: "requests.clear-filters",
    caLowLevelGoToSourceLine: "low-level.go-to-source-line",
    caLowLevelShowSourceLine: "low-level.show-source-line",
    caLowLevelCopyInstruction: "low-level.copy-instruction",
    caLowLevelCopySourceLocation: "low-level.copy-source-location",
    caVerificationGoToSource: "verification.go-to-source",
    caVerificationOpenCounterexample: "verification.open-counterexample",
    caVerificationCopyMessage: "verification.copy-message",
    caVerificationCopyLocation: "verification.copy-location",
    caVerificationCloseCounterexample: "verification.close-counterexample",
    caConstraintGoToSource: "constraints.go-to-source",
    caConstraintCopyName: "constraints.copy-name",
    caConstraintCopySourceLocation: "constraints.copy-source-location",
    caTraceMacro: "editor.trace-macro-at-cursor",
    caTraceStaticBlock: "editor.trace-static-block-at-cursor",
    caTraceConstant: "editor.trace-constant-at-cursor",
    caTraceEval: "editor.trace-eval",
    caToggleMacroExpansion: "editor.toggle-macro-expansion",
    caPixelShowValueOrigin: "pixel-history.show-value-origin",
    caOpenAgentHarborSession: "agent-harbor.open-session",
    caActivateSessionTab: "session-tabs.activate",
    caTestSmartOpenOrRecord: "tests.smart-open-or-record",
    caTestRerecord: "tests.rerecord-test",
    caTestEnterLastRecording: "tests.enter-last-recording",
    caTestRunWithoutRecording: "tests.run-without-recording",
    caTestOpenInCurrentTab: "tests.open-test-in-current-tab",
    caTestGoToSource: "tests.go-to-source",
    caTestDeleteRecording: "tests.delete-recording"]
  ## The operation each context menu action runs (Input-Routing §3.2): the
  ## array's index type makes it total, and `test_plat64_operation_mapping`
  ## asserts every name is catalogued and none is listed twice.
