type
  DebuggerAction* = enum
    StepIn,
    StepOut,
    Next,
    Continue,
    StepC,
    NextC,
    StepI,
    NextI,
    CoStepIn,
    CoNext,
    NonAction

  DebuggerDirection* = enum
    DebForward,
    DebReverse

  # Each member of this enum maps to some kind of frontend interaction. It is used to route events, set/get shortcuts, etc for a given frontend interaction
  ClientAction* = enum
    forwardContinue,
    reverseContinue,
    forwardNext,
    reverseNext,
    forwardStep,
    reverseStep,
    forwardStepOut,
    reverseStepOut,
    stop,
    build,
    switchTabLeft,
    switchTabRight,
    switchTabHistory,
    openFile,
    newTab,
    reopenTab,
    closeTab,
    switchEdit,
    switchDebug,
    commandSearch, # credits to Sublime Text
    fileSearch,
    fixedSearch,
    del,
    selectFlow,
    selectState,
    goUp,
    goDown,
    goRight,
    goLeft,
    pageUp,
    pageDown,
    gotoStart,
    gotoEnd,
    aEnter, # affects only renderer, map manually editor differently
    aEscape,
    zoomIn,
    zoomOut,
    example,
    aExit,
    newFile,
    preferences,
    openFolder,
    openRecent,
    aSave,
    saveAs,
    saveAll,
    closeAllDocuments,
    aCut,
    aCopy,
    aPaste,
    findOrFilter,
    aReplace,
    findInFiles,
    replaceInFiles,
    aToggleComment,
    aIncreaseIndentation,
    aDecreaseIndentation,
    aMakeUppercase,
    aMakeLowercase,
    aCollapseUnderCursor,
    aExpandUnderCursor,
    aExpandAll,
    aCollapseAll,
    aUndo,
    aRedo,
    aProgramCallTrace,
    aProgramStateExplorer,
    aFindResults,
    aBuildLog,
    aFileExplorer,
    aSaveLayout,
    aLoadLayout,
    switchDebugWide,
    switchEditNormal,
    aNewHorizontalTabGroup,
    aNewVerticalTabGroup,
    aNotifications,
    aStartWindow,
    aFullScreen,
    aTheme0,
    aTheme1,
    aTheme2,
    aTheme3,
    aMonacoTheme0,
    aMultiline,
    aSingleLine,
    aNoPreview,
    aLowLevel0,
    aLowLevel1
    aShowMinimap,
    aGotoFile,
    aGotoSymbol,
    aGotoDefinition,
    aFindReferences,
    aGotoLine,
    aGotoPreviousCursorLocation,
    aGotoNextCursorLocation,
    aGotoPrevious,
    aGotoNextEditLocation,
    aGotoPreviousPointInTime,
    aGotoNextPointInTime,
    aGotoNextError,
    aGotoPreviousError,
    aGotoNextSearchResult,
    aGotoPreviousSearchResult,
    aBuild,
    aCompile,
    aRunStatic,
    aTrace,
    aLoadTrace,
    aNewState,
    aNewEventLog,
    aNewFullCalltrace,
    aNewTerminal,
    aPointList,
    aLocalCalltrace,
    aFullCalltrace,
    aState,
    aEventLog,
    aTerminal,
    aStepList,
    aScratchpad,
    aAgentActivity,
    aFilesystem,
    aShell,
    aOptions,
    aDebug,
    aBreakpoint,
    aDeleteBreakpoint,
    aDeleteAllBreakpoints,
    aEnableBreakpoint,
    aEnableAllBreakpoint,
    aDisableBreakpoint,
    aDisableAllBreakpoints,
    aTracepoint,
    aDeleteTracepoint,
    aEnableTracepoint,
    aEnableAllTracepoints,
    aDisableTracepoint,
    aDisableAllTracepoints,
    aCollectEnabledTracepointResults,
    aUserManual,
    aReportProblem,
    aSuggestFeature,
    aAbout,
    aMenu,
    zoomFlowLoopIn,
    zoomFlowLoopOut,
    switchFocusedLoopLevelUp,
    switchFocusedLoopLevelDown,
    switchFocusedLoopLevelAtPosition,
    setFlowTypeToMultiline,
    setFlowTypeToParallel,
    setFlowTypeToInline,
    aRestart,
    findSymbol,
    aReRecord,
    aReRecordProject,
    aRestartDbBackend,
    aRestartBackendManager,
    aOpenTrace,          # Open existing trace file/folder
    aOpenTraceInNewTab,  # Open existing trace in a new session tab
    aRecordNewTrace,     # Show record new trace dialog
    aRecordFromLaunch,   # Record using launch.json configuration
    aNewTraceTab,        # Open a new empty session tab
    # Language-specific View-menu actions (currently Nim-only — see
    # `nimSpecificViewItems` in src/frontend/ui_js.nim).  Appended at
    # the end of the enum on purpose so existing ordinal-based menu
    # array layouts (the `actions` array in ui_js.nim) stay stable.
    aViewGeneratedCSource,    # View the C source generated for the current Nim file
    aViewDisassembly,         # View disassembly of the current binary
    aTraceMacroAtCursor,      # Trace macro expansion at the editor cursor
    aTraceStaticBlockAtCursor, # Trace `static:` block at the editor cursor
    aCollabInvite,            # Create/copy/revoke a collaboration invite URL
    aRetiredTimeline,         # Was "Open the Timeline panel"; the panel is
                              # removed (2026-10-05). Kept for the ordinal;
                              # no menu item, no command, no effect.
    aStartAgenticWorktreeSession, # Start a worktree-isolated agentic session
    # Visual Replay / Video Player keyboard shortcuts — M4.  Routed through the
    # standard ClientAction mechanism but scoped to the Video Player component
    # (handlers query a focus marker before delegating to VideoPlayerVM).  See
    # codetracer-specs/GUI/Debugging-Features/Visual-Replay.md §Keyboard
    # Shortcuts and Visual-Replay.milestones.org §M4.  Appended at the end of
    # the enum so existing ordinal-keyed arrays (notably the `actions` array in
    # `ui_js.nim`) stay layout-stable.
    videoPlayerTogglePlay,        # Space / K — Play / Pause
    videoPlayerRewind,            # J — Rewind / cycle reverse speed
    videoPlayerFastForward,       # L — Fast forward / cycle speed
    videoPlayerStepFrameBack,     # ← — Previous frame (paused only)
    videoPlayerStepFrameForward,  # → — Next frame (paused only)
    videoPlayerStepDrawBack,      # Shift+← — Previous draw call
    videoPlayerStepDrawForward,   # Shift+→ — Next draw call
    videoPlayerJumpStart,         # Home — Seek to first frame
    videoPlayerJumpEnd,           # End — Seek to last frame
    videoPlayerTogglePicker,      # P — Enter / exit picker mode
    videoPlayerCancelPicker,      # Esc (picker on) — Cancel picker without commit
    # VN-M5. Open the verification panel. Appended at the end for the reason
    # the two notes above give: the `actions` array in `ui_js.nim` is indexed
    # positionally by this enum, so inserting anywhere but the end silently
    # re-points every handler after the insertion.
    aVerification,                # Open the Verification panel
    # The five debug-toolbar controls that had no `ClientAction`, and so had no
    # chord that `ui/menu.nim`'s `loadShortcut` — or a tooltip — could read.
    #
    # The other eight toolbar buttons were already covered: `forwardNext` /
    # `reverseNext` / `forwardStep` / `reverseStep` / `forwardStepOut` /
    # `reverseStepOut` / `forwardContinue` / `reverseContinue` are in
    # `default_config.yaml` with exactly the conventional F10/F11/F12/F8 family
    # the toolbar's hardcoded tooltip strings had been *restating*. Nothing was
    # displaced to add these five; they occupy chords nothing claimed.
    #
    # Appended at the end for the reason the three notes above give: `actions`
    # in `ui_js.nim` is `array[ClientAction, ClientActionHandler]` written as a
    # positional literal, so inserting anywhere but the end silently re-points
    # every handler after the insertion. `test_verification_panel_registration`
    # pins `ord(aVerification) == 183`, which an append leaves true.
    aHistoryBack,                 # CTRL+ALT+B — toolbar `history-back`
    aHistoryForward,              # CTRL+ALT+F — toolbar `history-forward`
    aRunToEntry,                  # CTRL+ALT+E — toolbar `run-to-entry`
    aResetOperation,              # CTRL+ALT+R — toolbar `reset-operation`
    aRunTests,                    # ALT+L      — toolbar `run-tests`
    # OPENS THE KEYBOARD-SHORTCUTS DIALOG, and it is an action so the menu item
    # that opens it shows the chord that runs it (`help.keyboard-shortcuts`,
    # CUA's `Ctrl+K Ctrl+S`, resolved by the key router).
    #
    # Appended, per the note above — `actions` in `ui_js.nim` is a positional
    # literal and an insertion anywhere else re-points every handler after it.
    aKeyboardShortcuts,           # CTRL+ALT+K — menu `Keyboard Shortcuts`
    # TOGGLE READ-ONLY — `CTRL+E`, and the reason it is an action rather than
    # the two hardcoded binds it replaces.
    #
    # The chord had three claimants and dispatched two different things
    # depending on where the caret was. `default_config.yaml` declared it for
    # `switchEdit`; `ui_js.nim` bound it in code to `data.toggleReadOnly()`;
    # `ui/editor.nim`'s Monaco `commands` table bound it to the same proc "to
    # mirror the Mousetrap shortcut". Measured in a browser on the assembled
    # bundle: outside the editor `CTRL+E` dispatched `switchEdit`, and inside it
    # toggled read-only. One key, two actions, chosen by focus — which
    # `GUI/Keyboard-Shortcuts-System.md` forbids in as many words.
    #
    # Toggle read-only is the claim that wins, because it is the one the
    # product is documented to have (that document's own hardcoded-binding
    # table and `GUI/Core-Panes/Editor-Pane.md` both say `CTRL+E` toggles
    # read-only) and the one a user in the editor actually gets. `switchEdit`
    # is its one-way half: it can enter Edit mode and cannot leave, so handing
    # it the chord would have removed the way back.
    #
    # It is an ACTION and not a fourth hardcoded bind because a hardcoded bind
    # is what made this invisible: `initShortcutMap`'s `conflictList` sees only
    # collisions between two YAML entries, and `renderChord` — which the menu,
    # the toolbar tooltips and the shortcuts dialog all resolve through — can
    # only print a chord the config declares.
    #
    # Appended, per the note above: `actions` in `ui_js.nim` is a positional
    # literal, so an insertion anywhere else re-points every handler after it.
    aToggleReadOnly,              # CTRL+E — toggle Monaco read-only + mode
    # APPLY EDIT & HOT-RELOAD — the in-app command that pushes a source or
    # parameter edit into a running process through the HCR path, with no
    # restart, and reports what the provider said. It is an action rather than
    # a button wired straight to an IPC send for the reason every note above
    # gives: an action gets a menu entry, a command-palette entry and a
    # rebindable chord for free, and a refusal it cannot show the user is a
    # refusal nobody learns from.
    #
    # Appended at the end, per the notes above: `actions` in `ui_js.nim` is a
    # positional `array[ClientAction, ClientActionHandler]` written as a
    # literal, so inserting anywhere else silently re-points every handler
    # after the insertion.
    aApplyEditAndReload,          # Build > Apply Edit & Hot-Reload
    # THE SCENE-1 LIVE-EDIT PANEL — the input widget `aApplyEditAndReload`
    # deliberately did not have. It opens a field you type a parameter edit
    # into; typing publishes, debounced, into an already-open HCR session, so
    # the running program reshapes as you type rather than once per invocation.
    #
    # Appended at the end for the reason every note above gives, and the reason
    # has NOT gone away now that `actions` in `ui_js.nim` is written in Nim's
    # KEYED array form: keyed entries must still appear in enum order, and the
    # compiler enforces that with `invalid order in array constructor`. What
    # the keyed form removes is the SILENT failure — an insertion in the middle
    # now breaks the build instead of re-pointing every handler after it — not
    # the need to keep the two in step.
    aToggleLiveEditPanel,         # Build > Live Edit (HCR)…
    # LAUNCH THE TARGET UNDER HOT CODE RELOAD. The two actions above both need
    # a process that is already running under an already-open HCR session, and
    # until this one existed nothing in the product could produce one — a shell
    # harness started the coordinator and the program, and CodeTracer published
    # into a session somebody else had opened.
    #
    # It is a separate action rather than something the panel does on open
    # because it is a different verb with different consequences: opening a
    # panel shows a widget, and this starts two processes and owns them until
    # the program exits.
    #
    # Appended at the end, for the reason every note above gives.
    aLaunchUnderHcr,              # Build > Launch Under Live Edit (HCR)…
    # PLAT-45. View > Reset Layout: return THIS product to the one shared
    # default arrangement every CodeTracer front-end opens with, deleting only
    # the desktop's own saved layout files (the terminal and the GPUI window
    # keep theirs, and are not touched). Appended at the end, for the reason
    # every note above gives.
    aResetLayout,                 # View > Reset Layout
    # PLAT-70 Part B (Horizontal-Overflow.md §5): the table panes' palette
    # entries — **Show Detail** (`list.show-detail`, the focused row's full
    # text under it) and **Widen Column** / **Narrow Column**
    # (`table.resize-column` on the Event Log's focused column). Appended at
    # the end, for the reason every note above gives.
    aShowDetail,                  # palette: Show Detail
    aWidenColumn,                 # palette: Widen Column
    aNarrowColumn,                # palette: Narrow Column
    # PLAT-70 Part I (Horizontal-Overflow.md §4.4, §5.5): **View: Scroll
    # Left** / **View: Scroll Right** (`view.scroll-left` / `-right`) on the
    # focused output pane, or a table pane while its columns scroll.
    # Appended at the end, for the reason every note above gives.
    aScrollViewLeft,              # palette: View: Scroll Left
    aScrollViewRight,             # palette: View: Scroll Right
    # PLAT-70 Part C (Find-And-Incremental-Search.md §3.5): the palette's
    # **Find: Cancel and Return** (`find.cancel`) — under CUA the only exit
    # that restores the selection and the scroll. Appended at the end, for
    # the reason every note above gives.
    aFindCancel,                  # palette: Find: Cancel and Return
    # Test-Results-Pane.md §9.3: the workspace's `replay-open-in` — where a
    # test's recording opens when no modifier is held. Palette entries, the
    # native omniboxes' `replayOpenCommands`. Appended at the end, for the
    # reason every note above gives.
    aTestsOpenInNewTab,           # palette: Tests: Open Recordings in a New Tab
    aTestsOpenInCurrentTab,       # palette: Tests: Open Recordings in the Current Tab
    # Test-Results-Pane.md §9.3: the palette pair — the selected test,
    # recorded and opened at the command's destination. Appended at the end,
    # for the reason every note above gives.
    aTestsRun,                    # palette: Tests: Run
    aTestsRunInCurrentTab,        # palette: Tests: Run in Current Tab
    # Edit-Mode-Toolbar.md §9.4: the project's Run at the command's
    # destination — the project's program recorded and opened. Appended at
    # the end, for the reason every note above gives.
    aRunProgram,                  # palette: Project: Run
    aRunProgramInCurrentTab,      # palette: Project: Run in Current Tab
    aInlineBreakpoint,            # Shift+F9: a column breakpoint at the caret
    # View › Constraints: how a desktop user opens the pane where the layout
    # does not place it (Debug mode). Appended, for the same reason.
    aConstraints,                 # menu: View › Constraints
    # Nim's compile-time tracing at the editor's caret (`nim_tracing_vm`),
    # beside `aTraceMacroAtCursor` / `aTraceStaticBlockAtCursor`: the
    # constant's and the evaluation's. Appended, for the same reason.
    aTraceConstantAtCursor,       # palette: Nim: Trace Constant at Cursor
    aTraceEval,                   # palette: Nim: Trace NimScript Evaluation
    # The developer setting `sharedEditor` (`common/config.nim`), switched in
    # a running window: the source editors re-mount with the other editor.
    # Appended, for the same reason.
    aToggleSharedEditor,          # palette: Developer: Toggle Shared Editor
    # The base keymap of this window (Base-Keymaps-And-Layer-Stack.md §3: one
    # base, CUA by default), the terminal's `:keymap <name>`. Offered while
    # the shared editor is on, whose modal state the core keeps. Appended,
    # for the same reason.
    aKeymapCua,                   # palette: Keymap: CUA
    aKeymapEmacs,                 # palette: Keymap: Emacs
    aKeymapVim,                   # palette: Keymap: Vim
    aKeymapKakoune,               # palette: Keymap: Kakoune
    # The formatted view of a minified source (Column-Aware-Navigation M3:
    # the GUI sends `ct/set-active-source-view` on a view toggle): steps
    # then move by the formatted source's lines and the editor follows it.
    # Appended, for the same reason.
    aToggleFormattedSourceView,   # palette: View: Toggle Formatted Source View
    # VIEW > VCS: open the VCS panel from the View menu (issue #907: the VCS
    # panel was always present in layouts but had no menu entry to focus it).
    # Appended at the end, for the reason every note above gives.
    aVcs,                         # View > VCS
    # The active file's soft word wrap (`viewmodels/word_wrap_setting`):
    # View > Word Wrap, the palette's View: Toggle Word Wrap, `Alt+Z`.
    # Appended, for the same reason.
    aToggleWordWrap,              # View > Word Wrap
    # VIEW > FONTS (D-81): the face code and program data are drawn in,
    # one action per choice (`viewmodels/code_font_setting`), in the menu's
    # order. Appended, for the same reason.
    aCodeFont0,                   # View > Fonts > Space Mono
    aCodeFont1,                   # View > Fonts > Fira Code
    aCodeFont2,                   # View > Fonts > Silka Mono
    aCodeFont3,                   # View > Fonts > Commit Mono
    aCodeFont4,                   # View > Fonts > Cascadia Code
    aCodeFont5,                   # View > Fonts > Victor Mono
    aCodeFont6,                   # View > Fonts > SF Mono
    aCodeFont7,                   # View > Fonts > Recursive Mono
    aExtensions,                  # View > Extensions (opens Extensions virtual page tab)
    # The editor settings' menu items (`viewmodels/editor_menu`,
    # Editor-Configuration-Options.md §8.2). Appended, for the same reason.
    aToggleRenderWhitespace,      # View > Render Whitespace
    aLineNumbersOn,               # View > Line Numbers > On
    aLineNumbersRelative,         # View > Line Numbers > Relative
    aLineNumbersOff,              # View > Line Numbers > Off
    aToggleInsertSpaces,          # View > Indentation > Indent Using Spaces
    aToggleDetectIndentation,     # View > Indentation > Detect Indentation
    aTabWidth2,                   # View > Indentation > Tab Width > 2
    aTabWidth4,                   # View > Indentation > Tab Width > 4
    aTabWidth8,                   # View > Indentation > Tab Width > 8
    aCursorSurroundingLines0,     # File > Preferences > Editor > Cursor Surrounding Lines > 0
    aCursorSurroundingLines3,     # ... > 3
    aCursorSurroundingLines5,     # ... > 5
    aCursorSurroundingLines10,    # ... > 10
    aToggleMatchBrackets,         # File > Preferences > Editor > Highlight Matching Brackets
    aToggleOccurrencesHighlight   # File > Preferences > Editor > Highlight Occurrences

  InputShortcutMap* = TableLike[langstring, langstring]

  ShortcutMap* = object
    actionShortcuts*: array[ClientAction, seq[Shortcut]]
    shortcutActions*: TableLike[langstring, ClientAction]
    conflictList*: seq[(langstring, seq[ClientAction])]

  Shortcut* = object
    renderer*: langstring
    editor*: langstring

  StartOptions* = object ## Frontend start options
    loading*: bool
    screen*: bool
    inTest*: bool
    record*: bool
    isInstalled*: bool
    # M-REC-3: UUIDv7 recording-id string.  Pre-M-REC-2 this was an
    # ``int`` field named ``traceID``; M-REC-2 flipped the type and
    # M-REC-3 renamed it from ``traceID`` to ``recordingID`` so the
    # codebase speaks "recording" rather than the overloaded
    # "trace_id".
    recordingID*: langstring
    edit*: bool
    name*: langstring
    folder*: langstring
    welcomeScreen*: bool
    stylusExplorer*: bool
    app*: langstring
    shellUi*: bool
    address*: langstring
    port*: int
    frontendSocket*: SocketAddressInfo
    backendSocket*: SocketAddressInfo
    idleTimeoutMs*: int
    collabJoinUrl*: langstring
    collabDisplayName*: langstring
    rawTestStrategy*: langstring
    diff*: Diff
    withDiff*: bool
    rawDiffIndex*: langstring
    deepReview*: DeepReviewData
    withDeepReview*: bool
    reviewSession*: DeepReviewSessionTranscript
      ## RV-6 — the agent session the review's dataset named, already
      ## resolved by `ct` (`src/ct/review_session.nim`), or nil.
      ##
      ## Nil covers *two* cases and the panel must tell them apart, which is
      ## why the failures are not nil: a dataset with no reference has none
      ## of this (a complete review, no session shown), while a reference
      ## that would not resolve arrives here with a non-`"loaded"` `state`
      ## and the backend's own message, so the panel can say why rather than
      ## rendering an empty conversation (DeepReview-GUI.md §2.1).
      ##
      ## It is *not* part of the dataset and is never written back into one:
      ## `review.json` carries the reference only.

  # The contents of a window in the frontend
  Content* {.pure.} = enum
    History = 0,
    Trace = 1,
    EditorView = 2,
    Events = 3,
    State = 4,
    Statistics = 5,
    Calltrace = 6,
    Animate = 7,
    EventLog = 8,
    Filesystem = 9,
    Repl = 10,
    Build = 11,
    Errors = 12,
    FullCalltrace = 13,
    RegionGraph = 14,
    CommandView = 15,
    PointList = 16,
    Scratchpad = 17,
    LowLevelCode = 18,
    ## Ordinal 19 was `Timeline`, the Timeline panel. It is REMOVED from every
    ## product (the user, 2026-10-05: "not valuable"; Layout-System.md, "The
    ## Timeline panel is removed"): seeking across the recording is done by
    ## every list pane's scrollbar, a scrubber over the pane's whole
    ## population. Retired as `RetiredDeepReviewPanel` (36) is: the member
    ## stays so `Content` remains contiguous, it has no `makeComponent` arm,
    ## and a saved GoldenLayout config naming it is sanitised on load
    ## (`retiredContentIds`, `index/config.dropRetiredPanels`) — the tab is
    ## dropped instead of left empty. Do not reuse the ordinal.
    RetiredTimelinePanel = 19,
    SearchResults = 20,
    BuildErrors = 21,
    TraceLog = 22,
    ## Ordinal 23 was `CalltraceEditor`, a pane meant to frame nested per-call
    ## editors. Nothing ever opened it (`openCallViewer` had no caller) and its
    ## view drew an empty container, so it is REMOVED. Retired like
    ## `RetiredTimelinePanel` (19): the member stays so `Content` remains
    ## contiguous, it has no `makeComponent` arm, and a saved GoldenLayout
    ## config naming it is sanitised on load (`retiredContentIds`). Do not
    ## reuse the ordinal.
    RetiredCalltraceEditorPanel = 23,
    TerminalOutput = 24,
    Shell = 25,
    WelcomeScreen = 26,
    CallExpandedValue = 27,
    Value = 28,
    Debug = 29,
    Menu = 30,
    Status = 31,
    CommandPalette = 32,
    StepList = 33,
    NoInfo = 34,
    AgentActivity = 35,
    ## Ordinal 36 was `DeepReview`, the standalone review panel.  That panel
    ## is deleted: DeepReview introduces no panel of its own — it is a
    ## combination of features of the Editor, the VCS panel and the Agent
    ## Activity panel (codetracer-specs/DeepReview/DeepReview-GUI.md §7).
    ##
    ## The member survives only to keep `Content` a contiguous ordinal, which
    ## `Components.componentMapping` needs (`array[Content, ...]`), exactly as
    ## `FrameViewer` does after its own retirement.  It has no
    ## `makeComponent` arm, so a stale persisted layout that still names it
    ## logs through `renderer.createUIComponent`'s `ValueError` guard and
    ## leaves an empty tab instead of resurrecting a review surface.  Nothing
    ## emits it: `--deepreview` layouts are never persisted
    ## (`renderer.saveConfig`) and the agentic launcher stopped opening one in
    ## DR-R7.  Do not reuse the ordinal for a different panel.
    RetiredDeepReviewPanel = 36,
    AgentWorkspace = 37,
    CaptionBarProgress = 38,
    ## The review's identity in the Agent Activity pillar's layout.
    ##
    ## AA-1 deleted the roll-up this pane used to draw — the coverage summary,
    ## the test-results row, the per-file coverage table and the notification
    ## feed (DeepReview-GUI.md §2.1: "There is no 'DeepReview section' in this
    ## panel").  The *id* survives the deletion, unlike ordinal 36's: the panel
    ## keeps a review role (AA-2 renders `ct test` runs into it, AA-3 renders
    ## evidence tool calls), `index/config.reviewPillarContentIds` names it so
    ## review mode keeps it visible where edit mode would hide it, and a layout
    ## persisted by an older build may host a pane of it.  Its *contents*
    ## changed, not its identity: `makeComponent` still constructs a
    ## (stateless) component for it, which renders an empty pane until AA-2 /
    ## AA-3 fill it with the session's own content.
    AgentActivityDeepReview = 39,
    RequestPanel = 40,
    VCS = 41,
    FrameViewer = 42,
    PixelHistory = 43,
    ShaderDebug = 44,
    VideoPlayer = 45,
    ## An editor-area tab holding one unified diff, as a Monaco document.
    ##
    ## GUI/Core-Panes/VCS-Panel.md, "Unified Diff View (Editor Integration)":
    ## "clicking a file in the Changed Files list opens a special editor tab
    ## that shows the file's diff: Uses the standard CodeTracer Monaco
    ## editor".  It is a content kind of its own rather than a second instance
    ## of `VCS` because it is a *document*, keyed by its diff target, and
    ## shares nothing with the docked panel's branch picker and commit
    ## history.
    UnifiedDiff = 46,
    ## VN-M5. The verification panel: a Verno run's status and findings, and —
    ## when the run's payload carries a counterexample with values in it — the
    ## solver's counterexample, walked with the debugger's ordinary controls.
    ##
    ## **One content kind, not two, and that is the data-gating.** The
    ## counterexample is not a panel a user can open: it is a region of this
    ## one that exists only while a session is open, and a session opens only
    ## from a finding whose payload passes `canOpenCounterexample`. A
    ## `Content.Counterexample` with its own menu entry would be a standing
    ## affordance for a thing that usually is not there — the promise this
    ## campaign exists to avoid making.
    Verification = 47
    ## NS9. The two panes `Planned-Features/Noir-Studio.md` §1a's first screen
    ## shows beside the Filesystem and the Editor, and which no platform had.
    ##
    ## They are CodeTracer's rather than the studio's, which is why they are
    ## here and not in a web-only module: §1a is explicit that "a desktop user
    ## running Noir tests gets both, because the web is a build of the product
    ## and not a fork of it". Both are absent from `editModeHiddenContentIds`
    ## below, so an editing session shows them on either platform, and both
    ## are ordinary `genericUiComponent` panes with an IsoNim view — nothing
    ## about them is web-shaped.
    TestResults = 48
      ## Per-test pass/fail for the open project. Its model is the one that
      ## already existed and had no pane: `TestItem` / `TestCatalog` from
      ## `src/ct_test/contracts.nim` for what tests EXIST, and
      ## `TestRunSummary` / `TestRunRow` from
      ## `viewmodel/viewmodels/test_run_summary_vm.nim` for what a run SAID.
    Constraints = 49
      ## What the circuit costs, as `nargo info --json` reports it. See
      ## `src/common/noir_constraints.nim` for why the rows are per ACIR
      ## function rather than the per-module roll-up §1a's picture draws.
    CellHistory = 50
      ## Terminal Output per-cell write history (Terminal-Output-Pane.md §§5-6).
      ## Additive tab opened beside `Content.State` (Variables / Watch) when a
      ## terminal cell is clicked in Screen view, mirroring `PixelHistory`.
    SequenceDiagram = 51
      ## Multi-process Sequence Diagram pane (`ct/sequence-diagram-load`),
      ## strictly backend-windowed and lazily virtualized. Absent from default
      ## single-process layouts; opened on demand in multi-process sessions.
    CI = 52
    CiLog = 53
      ## CodeTracer CI narrow-sidebar panel (`CIP-AREQ1`–`CIP-AREQ4`). Placed
      ## beside Files / VCS / Tests in the default left sidebar stack; opens
      ## CI logs as read-only virtual files (`ct-ci://...`) in the editor area.
    ExtensionsPage = 54
      ## Extensions Marketplace virtual page tab (`ct-virtual://extensions`)
      ## opened inside the main editor area (`ExtensionsPageVM`, EXT-AREQ1).
    Notifications = 55
      ## View › Notifications: every notice this window was given, newest
      ## first, laid out as the PROBLEMS pane. A sidebar pane: `ui/layout`
      ## pins it to the RIGHT auto-hide edge on startup (the way BUILD and
      ## PROBLEMS go to the bottom one), so it reveals, pins, docks and
      ## unpins like every other sidebar pane. Drawn by `ui/status`, which
      ## owns the notifications, into the pane's `notificationsComponent-0`
      ## container wherever that container is.
    ValueOrigin = 56
      ## Value origin: where a value came from, hop by hop — the chain
      ## `Value-Origin-Tracking.md` §3.1 opens "in a side panel" (right-click a
      ## variable → "Show value origin", or "Show in side panel" under a row's
      ## inline chain) and §3.2.2 calls the "richer view".
      ##
      ## A pane of the layout like any other (D-119, Nikolay, 2026-12-25): it
      ## opens beside Variables, docks, moves, resizes and closes as every pane
      ## does. It used to be an element fixed to the window's right edge that
      ## the whole layout narrowed for. Drawn by `ui/state` (the module that
      ## owns the window's `OriginChainVM`) through the panel host.

  ConnectionLossReason* = enum
    ConnectionLossNone,
    ConnectionLossIdleTimeout,
    ConnectionLossSuperseded,
    ConnectionLossUnknown

  ConnectionState* = object
    connected*:        bool
    reason*:           ConnectionLossReason
    detail*:           cstring

  StatusState* = ref object
    lastDirection*:         DebuggerDirection
    currentOperation*:      langstring
    currentHistoryOperation*: langstring
    finished*:              bool
    stableBusy*:            bool
    historyBusy*:           bool
    traceBusy*:             bool
    hasStarted*: bool
    lastAction*:            langstring
    # TODO: how to depend on this, if in errors
    # error*:                 DebuggerError
    operationCount*:        int

  # updates the middleware current operation/operation count/stableBusy
  # and usually produces StatusUpdate from middleware
  NewOperation* = ref object
    name*: langstring
    stableBusy*: bool

# ---------------------------------------------------------------------------
# Layout routing rules
# ---------------------------------------------------------------------------
#
# Defined here (rather than in the JS-only frontend `utils.nim`) so the rule
# is a single definition shared by `src/frontend/types.nim` and
# `src/common/types.nim`, and therefore reachable from headless tests that
# compile on the C backend.  `openLayoutTab` itself cannot be tested that way
# because it manipulates GoldenLayout through the DOM.

func opensAsIndependentTab*(content: Content; isEditor: bool): bool =
  ## Whether a panel of `content` requested with `isEditor = true` must be
  ## opened as its own tab in the editor area rather than being collapsed onto
  ## the (usually sidebar-docked) singleton instance of that content kind.
  ##
  ## Most panel kinds — FILESYSTEM, EVENT LOG, STATE … — are singletons: asking
  ## for one when it is already on screen should just focus it.  But a panel
  ## may also be asked for as an *editor-area document*, keyed by the thing it
  ## displays; the VCS panel does this for `View Diff`, opening one tab per
  ## diff target.  Those instances are not interchangeable with the singleton
  ## and must not be folded into it.
  ##
  ## `EditorView` is excluded because editor tabs already have their own,
  ## richer reuse path in `openLayoutTab` (keyed by `data.ui.editors`), which
  ## also carries the tab-history and source-loading bookkeeping.
  isEditor and content != Content.EditorView

func opensAsDocumentTab*(content: Content; isEditor: bool): bool =
  ## Whether an `openLayoutTab` request names an editor-area *document* — an
  ## instance keyed by the thing it displays — rather than the singleton
  ## instance of a panel kind.
  ##
  ## Two shapes qualify: `Content.EditorView`, which has one instance per open
  ## file (`GUI/Core-Panes/Editor-Pane.md`, "Tab Management": "Multiple files
  ## can be open simultaneously as tabs"), and the independent tabs of
  ## `opensAsIndependentTab` (the VCS panel's per-diff-target `View Diff` tabs).
  content == Content.EditorView or opensAsIndependentTab(content, isEditor)

func revealsPinnedPanel*(
    content: Content;
    isEditor: bool;
    requestedPath: langstring;
    pinnedPath: langstring): bool =
  ## Whether an `openLayoutTab` request for `content` should be satisfied by
  ## revealing an already auto-hidden (pinned) panel of the same content kind
  ## instead of opening or focusing a GoldenLayout tab.
  ##
  ## `requestedPath` is the layout path the request is keyed by
  ## (`editorTabPath(path, editorView)`); `pinnedPath` is the layout path the
  ## candidate pinned panel carries in its serialised component state (empty
  ## for a singleton, which has no document identity).
  ##
  ## For a SINGLETON panel — FILESYSTEM, STATE, BUILD, PROBLEMS, SEARCH
  ## RESULTS, REQUESTS … — the pinned instance *is* the panel the request asks
  ## for, and revealing it is the entire point of pinning
  ## (`Planned-Features/Auto-Hide-Panes.md` §1.1: the panel "slides in as a
  ## floating overlay on top of the Golden Layout area, without displacing the
  ## existing layout").
  ##
  ## For a DOCUMENT tab the content kind is not an identity.  A pinned panel
  ## only answers a request for the SAME document; a request for a different
  ## file or a different diff target must open its own tab.
  ##
  ## Matching on the content kind alone is a real defect, not a nicety.  Pin one
  ## editor and every later "open a file" request resolves to that one panel, so
  ## no other file can ever be opened again — contradicting Editor-Pane.md's
  ## "Multiple files can be open simultaneously as tabs" — and each such request
  ## instead becomes a `showOverlay` call, i.e. an overlay show/hide toggle that
  ## rebuilds the edge strip from scratch.  The same mistake re-breaks the VCS
  ## `View Diff` button (issues #561 / #611) whenever the VCS panel is pinned.
  if opensAsDocumentTab(content, isEditor):
    requestedPath.len > 0 and requestedPath == pinnedPath
  else:
    true

proc retiredContentIds*(): seq[int] =
  ## The `Content` ordinals of panels that no longer exist. A saved
  ## GoldenLayout config naming one is sanitised on load (the tab dropped, its
  ## stack's active tab kept in range, a stack left empty removed), so a
  ## user's remembered layout opens WITHOUT the panel rather than with an
  ## empty tab (Layout-System.md, "The Timeline panel is removed").
  @[ord(Content.RetiredTimelinePanel), ord(Content.RetiredDeepReviewPanel),
    ord(Content.RetiredCalltraceEditorPanel)]

proc editModeHiddenContentIds*(): seq[int] =
  ## The replay-only panes an EDITING session does not show.
  ##
  ## ## Why this sits beside the `Content` enum rather than in the index process
  ##
  ## It lived in `frontend/index/config.nim`, whose only reachable caller is
  ## `loadEditLayoutConfig` — and `index/config.nim` imports `electron_lib`,
  ## which is `{.error.}` under `-d:ctWeb`. So the web build could not ask
  ## "which panes does edit mode hide?" without either importing Electron or
  ## writing the list a second time, and a second list is how a pane added to
  ## edit mode on one platform silently keeps appearing on the other. That is
  ## the property `Planned-Features/Noir-Studio.md` §3 exists to protect: "the
  ## web is a build of the product and not a fork of it".
  ##
  ## The set is a fact about `Content`, so it belongs where `Content` is
  ## declared. Both platforms now read this one declaration:
  ## `index/config.nim` for the desktop's `default_edit_layout.json`, and
  ## `ui/web_entry_surface.nim` for the layout the browser enters edit mode on.
  @[
    ord(Content.Trace),
    ord(Content.State),
    ord(Content.Scratchpad),
    ord(Content.Repl),
    ord(Content.EventLog),
    ord(Content.RetiredTimelinePanel),
    ord(Content.TerminalOutput),
    ord(Content.StepList),
    ord(Content.Calltrace),
    ord(Content.RetiredCalltraceEditorPanel),
    ord(Content.TraceLog),
    ord(Content.AgentActivity),
    ord(Content.AgentActivityDeepReview),
    # Content.FrameViewer removed in M3 — pane no longer dispatched.
    ord(Content.PixelHistory),
    ord(Content.CellHistory),
    ord(Content.ShaderDebug),
    ord(Content.VideoPlayer),
    # A value's origin is read from the recording: nothing to show while
    # editing.
    ord(Content.ValueOrigin)
  ]

proc modeHiddenContentIds*(mode: LayoutMode): seq[int] =
  ## Which panes `mode` does not show. One question, asked of the mode.
  ##
  ## `editModeHiddenContentIds` above answers it for the editing modes and is
  ## unchanged; this is the accessor that lets a caller ask WITHOUT already
  ## knowing which mode it is holding, which is what a switch does. Every
  ## previous caller spelled the question as a branch on the mode and then
  ## named edit mode's list directly, so a third mode had nowhere to be
  ## declared and `DebugMode` was represented by the literal `@[]` at four
  ## sites.
  case mode
  of DebugMode, CalltraceLayoutMode:
    # A replay session HAS the recording every replay-only pane is about.
    @[]
  of EditMode, QuickEditMode, InteractiveEditMode:
    editModeHiddenContentIds()

proc paneHomesForMode*(mode: LayoutMode): seq[seq[int]] =
  ## Where a mode puts the panes whose home is not the one the bundled layout
  ## draws. Each entry is `@[pane, host]` — two `Content` ordinals — read as
  ## "in this mode, `pane` is a tab of the stack that holds `host`".
  ##
  ## ## Why this exists at all
  ##
  ## `src/config/default_layout.json` is one tree, and until now a mode could
  ## only subtract from it (`modeHiddenContentIds` above). That made every
  ## mode's layout the same ARRANGEMENT with different panes missing, and the
  ## arrangement it fixed on is the one §1a draws for the Noir studio's editing
  ## surface: TEST RESULTS and CONSTRAINTS in a top-level column of their own.
  ## Debug mode hides neither, so a replay inherited that column — a standing
  ## pane of per-test verdicts and a standing pane of circuit costs, beside a
  ## running debugger, which is not a debugging surface anyone designed.
  ##
  ## Hiding them in debug mode would have been the wrong fix and is worth
  ## saying so here: both are about the circuit being replayed, and a user who
  ## wants to know what a failing test cost has to be able to reach them.
  ## The complaint was never that they are shown — it is that they were given
  ## COLUMNS. So the mode says where they live, and the answer is "as a tab of
  ## a pane this mode already has room for".
  ##
  ## ## The three rows, and why each host is the one it is
  ##
  ## * **TESTS with FILES, in BOTH modes.** The two are read together — a test
  ##   names a file, and the file is what you open next — and FILES is the pane
  ##   both modes keep in a narrow side column, so the tab costs no width in
  ##   either. It is `Content.Filesystem` and not `Content.VCS` even though they
  ##   share a stack: the stack is found through its host, so naming the pane
  ##   that is always there rather than the one that happens to sit beside it
  ##   survives a user moving VCS out.
  ##
  ##   **THE COST OF THIS ROW IS REAL, WAS MEASURED, AND IS ACCEPTED.** A nested
  ##   pane is a background tab; a background tab is `display: none`, so it is
  ##   not laid out and its controls are not hit-testable until the user clicks
  ##   the tab. On the editing surface that pane carries the ▶ Run Tests
  ##   control. When this row was first written for both modes, the pre-publish
  ##   mount gate refused the bundle over exactly that: the panes rendered at
  ##   19.8 / 54.4 / **0** where the layout declared 20/55/25, and the ▶ was
  ##   painted but took no click.
  ##
  ##   That is a statement about what nesting DOES, and it remains true. It was
  ##   raised as a trade and decided: TESTS belongs with FILES and VCS in both
  ##   modes, and the spec follows the product rather than the other way round.
  ##   `Planned-Features/Noir-Studio.md` §1a now draws it there, and
  ##   `ci/test/web-renderer-mounts.sh`'s arm R now measures the proportions
  ##   the new declaration states — 20/55/25 over FILES, the editor and
  ##   CONSTRAINTS — and additionally asserts that the TESTS tab is present in
  ##   the FILES strip with a box of its own. The gate was restated, not
  ##   weakened: it still fails if the layout drifts from what §1a draws.
  ##
  ## * **CONSTRAINTS has no home in debug mode — it is not in the debug
  ##   default at all** (`modeDefaultOmittedContentIds` below). It used to be a
  ##   tab of the EVENT LOG stack here. The user decided otherwise on
  ##   2026-09-27: CONSTRAINTS was reworked for the Noir studio's editing
  ##   surface and does not belong in the default REPLAY layout, and the
  ##   desktop's debug-mode default is the arrangement every CodeTracer
  ##   front-end opens with (`headless_app/layout_model.sharedDefaultLayout`
  ##   is generated from it). CONSTRAINTS keeps the column §1a gives it on the
  ##   editing surface, which is where a circuit's cost is a thing you act on.
  case mode
  of DebugMode, CalltraceLayoutMode:
    @[
      @[ord(Content.TestResults), ord(Content.Filesystem)],
      @[ord(Content.CI), ord(Content.Filesystem)]
    ]
  of EditMode, QuickEditMode, InteractiveEditMode:
    # CONSTRAINTS keeps its column here and TESTS/CI nest in the narrow left
    # sidebar stack alongside Files and VCS (`CIP-AREQ3`).
    @[
      @[ord(Content.TestResults), ord(Content.Filesystem)],
      @[ord(Content.CI), ord(Content.Filesystem)]
    ]

proc modeDefaultOmittedContentIds*(mode: LayoutMode): seq[int] =
  ## Which panes a mode's DEFAULT LAYOUT does not place, although the mode
  ## shows them.
  ##
  ## Distinct from `modeHiddenContentIds`, and the difference is the reason
  ## this is a second table rather than a row in the first: a HIDDEN pane is
  ## one the mode cannot show at all, so the hidden set is also applied to a
  ## user's own saved layout for that mode (`mode_layouts` sanitises every
  ## stored snapshot with it). An OMITTED pane is only absent from the
  ## starting point — a user who opens CONSTRAINTS in a replay and arranges it
  ## keeps it, because nothing strips it from their saved layout.
  ##
  ## Debug mode omits CONSTRAINTS: the user decided on 2026-09-27 that it was
  ## reworked for the Noir studio's editing surface and does not belong in the
  ## default replay layout, which every CodeTracer front-end opens with.
  case mode
  of DebugMode, CalltraceLayoutMode:
    @[ord(Content.Constraints)]
  of EditMode, QuickEditMode, InteractiveEditMode:
    @[]

proc modeDefaultHiddenContentIds*(mode: LayoutMode): seq[int] =
  ## Everything a mode's default layout leaves out: what the mode hides and
  ## what its default omits. The one set `modeDefaultLayout` removes.
  modeHiddenContentIds(mode) & modeDefaultOmittedContentIds(mode)
