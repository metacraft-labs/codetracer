import nim_sourcemap_types
export nim_sourcemap_types

import
  std/[ jsffi, dom, asyncjs, typetraits, tables ],
  kdom,
  lang, communication, dap,
  lib/[ monaco_lib, jslib ],
  rr_gdb

from viewmodel/viewmodels/menu_vm import MenuVM
from viewmodel/viewmodels/flow_layout import FlowLayoutStep, FlowLayoutLoop,
  FlowLayoutWindow, FlowValueText, FlowLayoutEvent
export FlowLayoutStep, FlowLayoutLoop, FlowLayoutWindow, FlowValueText,
  FlowLayoutEvent
import context_menu_item
export context_menu_item
from ui/flow_reload_gate import FlowReloadGate
export FlowReloadGate

type
  defaultstring = cstring
  langstring = cstring
  TableLike = JsAssoc

include ../common/common_types

type
  CodetracerFile* = ref object
    text*:          langstring
    children*:      seq[CodetracerFile]
    state*:         JsObject
    icon*:          langstring
    original*:      CodetracerFileData
    index*:         int
    parentIndices*: seq[int]

  CodetracerFileData* = object
    text*:          langstring
    path*:          langstring
      ## The display path: the folder or file the node stands for.
    payloadPath*:   langstring
      ## Where the index process read the node in a self-contained trace's
      ## payload, relative to its ``files/`` root (``src/lib``); empty for
      ## a node read from the live disk.  Sent back with
      ## ``load-path-content`` so a "Loading..." stub is listed from the
      ## same place the root load read it (``index/files.loadFile``).  A
      ## DECLARED field on purpose: ``ui_js.onUpdatePathContent`` copies
      ## the answer into the tree with ``node[] = content[]``, which keeps
      ## only the fields the Nim type declares.

  Group* = ref object
    baseID*:        int
    focusedLoopID*: int
    loopWidths*: TableLike[int, seq[float]]
    loopFinal*: TableLike[int, float]
    lastCalculationID*: int
    baseWidth*:     float
    visibleStart*:  float
    element*:       JsObject


  TabInfo* = ref object
    viewLine*:        int
    highlightLine*:   int
    activeOverlay*:   Overlay
    overlayExpanded*: int
    monacoEditor*:    MonacoEditor
    lang*:            Lang
    name*:            cstring
    changed*:          bool
    reloadChange*:    bool
    lastSyncedSource*: cstring
    untitled*:        bool
    location*:        Location
    offset*:          int
    error*:           cstring
    instructions*:    Instructions
    active*:          int
    source*:          cstring
    sourceLines*:     seq[cstring]
    received*:        bool
    path*:            cstring
    loading*:         bool
    noInfo*:          bool

  FrontendLaunchConfig* = object
    index*: int
    name*: cstring
    program*: cstring
    args*: seq[cstring]
    cwd*: cstring
    configType*: cstring

  BreakpointMenu* = ref object
    program*: int
    frame*: seq[int]
    active*: bool
    jumped*: int

  ContextMenu* = ref object
    options*: JsAssoc[int, cstring]
    actions*: JsAssoc[int, proc()]
    dom*: dom.Node

  ExpireTraceState* = enum ThreeDaysLeft, Expired, NotExpiringSoon, NoExpireState

  # works great yes
  WithLocation* = concept a
    a.path is cstring
    a.line is int
    a.event is int
    # a.codeID is int64
    # a.functionID is FunctionID
    # a.callID is int64

  MenuLocation* = ref object
    x*:           int
    y*:           int

  Completion* = object
    line*:  int
    text*:  cstring

  MoveState* = ref object
    status*:  cstring
    location*: Location
    cLocation*: Location
    main*:    bool
    resetFlow*: bool
    stopSignal*: RRGDBStopSignal
    frameInfo*: FrameInfo
    eventLogIndex*: int
    redelivered*: bool
      ## The last move handed again to a pane built after it
      ## (`InternalLastCompleteMove`), not a new one. It brings that pane up
      ## to the stop; it does not take the active editor back to the stop's
      ## file from one the user opened since. Never set by the backend.

  RunTestOptions* = ref object
    testName*: cstring
    path*: cstring
    line*: int
    column*: int
    newWindow*: bool
    keepWindow*: bool
      ## Record the test and STAY: do not load the recording into this window
      ## (`index/traces.onRunTest`). The Test Results row's `⟳`; false for
      ## every caller that existed before it, which keeps their behaviour.

  ValueWithExpression* = ref object
    expression*: cstring
    value*: Value
    # Where and when the value was read, for a sender that knows (a flow
    # value box: its step).  The Scratchpad shows it under the pinned value
    # and can go back to it (D-115); without it the Scratchpad takes the
    # debugger's current stop.
    hasMoment*: bool
    path*: cstring
    line*: int
    rrTicks*: int
    iteration*: int
      ## The loop pass the value was read on, counted from 0; -1 outside a
      ## loop.

  SourceLine* = object
    path*:                  cstring
    line*:                  int

  Overlay* {.pure.} = enum None, LowLevel, Hit

  TagKind* = enum TagLine, TagRegex

  Tag* = object
    path*:  cstring
    case kind*: TagKind:
    of TagLine:
      line*:  int
    of TagRegex:
      regex*: cstring

const CALLSTACK_DEFAULT_LIMIT* = -1 # 8

const MAX_WHITESPACE_WIDTH = 8

type
  OriginHopLineRef* = object
    ## Value Origin Tracking (M4) — per-hop `(path, line)` reference
    ## used by `ui/editor.nim` to colour origin-chain hop lines
    ## with the spec §8.1 `ct-origin-hop-gutter` /
    ## `ct-origin-hop-line` decorations. Kept here so the JS-only
    ## `EditorViewComponent` field that holds them does not pull in
    ## the platform-neutral ViewModel types.
    path*: cstring
    line*: int
    stepId*: int64

  Service* = ref object of RootObj
    data*: Data
    rrTicks*: int

  EventLogService* = ref object of Service
    events*: seq[ProgramEvent]
    debugger*: DebuggerService
    ignoreOutput*: bool
    started*: bool
    updatedContent*: bool
    onUpdatedEvents*: proc(self: EventLogService, response: seq[ProgramEvent]): Future[void]
    # onUpdatedTrace*: proc(self: EventLogService, response: TraceUpdate): Future[void]
    onUpdatedEventsContent*: proc(self: EventLogService, response: cstring): Future[void]
    onCompleteMove*: proc(self: EventLogService, response: MoveState): Future[void]

  ShellService* = ref object of Service
    onUpdatedShell*: proc(self: ShellService, response: ShellUpdate): Future[void]

  CalltraceService* = ref object of Service
    # slice*: GraphSlice
    calltraceJumps*: seq[cstring]
    # calltraceCallstack*: seq[Call]
    nonLocalJump*: bool


    isCalltrace*:    bool
    # callstack*:             seq[Call] # the names of the functions
    inCalltraceJump*:       bool
    calltraceCodeID*:       int64
    calltraceFunction*:     string
    callstackCollapse*:     tuple[name: cstring, level: int]
    callstackLimit*:        int
    # current*:     int64
    # callNames*: JsAssoc[cstring, cstring]
    loadingArgs*: JsSet[cstring]
    # onUpdatedCallArgs*: proc(self: CalltraceService, response: CallArgsUpdateResults): Future[void]

  TabService* = ref object of Service
    tabs*:          JsAssoc[cstring, TabInfo]
    active*:        cstring

  DebuggerService* = ref object of Service
    location*: Location
    formattedSourceView*: bool
      ## The replay steps by a minified source's formatted view (its source
      ## map's lines) and the editor follows it
      ## (`ui/formatted_source_view`).
    locals*:  seq[Variable] # the locals while stepping
    registerState*: JsAssoc[cstring, cstring]
    watchExpressions*:    seq[cstring]
    startedFutures*: seq[Future[void]]
    hasStarted*: bool
    stableBusy*:            bool
    historyBusy*:           bool
    traceBusy*:             bool
    finished*:              bool
    currentOperation*:      cstring
    currentHistoryOperation*: cstring
    lastDirection*:         DebuggerDirection
    stableBuffer*:          seq[(string, bool)]
    editorView*:            EditorView
    lastAction*:            cstring
    cLocation*:             Location
    error*:                 DebuggerError
    pointStore*: JsObject
      ## The session's `ReplayDataStore`, where its breakpoints are held
      ## (`services/debugger_service`, Shared-DOM-Front-Ends D7.4). Opaque here
      ## because this module cannot import the ViewModel types; the renderer
      ## sets it when it builds the session. Nil until then.
    currentJump*: int
    stopSignal*:            RRGDBStopSignal
    frameInfo*:             FrameInfo
    timer*:                 Timer
    operationCount*:        int
    lastRRTickTime*:        float
    avgRRTickTime*:         float
    valueHistory*:          JsAssoc[cstring, ValueHistory]
    skipInternal*:          bool
    skipNoSource*:          bool
    jumpHistory*:           seq[JumpHistory]
    historyIndex*:          int
    historyDirection*:      bool
    listHistory*:           bool
    fullHistory*:           bool
    activeHistory*:         cstring
    usingContextMenu*:      bool

    # TODO: think if this is the best place for it
    paths*:                 seq[string]
    functions*:             seq[Function]

    onCompleteMove*: proc(self: DebuggerService, response: MoveState): Future[void]
    onLoadedLocals*: proc(self: DebuggerService, response: JsAssoc[cstring, Value]): Future[void]
    onDebuggerStarted*: proc(self: DebuggerService, response: int): Future[void]
    onUpdatedEvents*: proc(self: DebuggerService, response: seq[ProgramEvent]): Future[void]
    onFinished*:  proc(self: DebuggerService, response: JsObject): Future[void]
    onError*: proc(self: DebuggerService, response: DebuggerError): Future[void]
    onUpdatedWatches*: proc(self: DebuggerService, response: seq[Variable])
    onDebugOutput*: proc(self: DebuggerService, response: DebugOutput): Future[void]
    onAddBreakResponse*: proc(self: DebuggerService, response: BreakpointInfo): Future[void]
    onAddBreakCResponse*: proc(self: DebuggerService, response: BreakpointInfo): Future[void]

  JumpHistory* = ref object
    location*:  Location
    lastOperation*: cstring

  LowLevel* = ref object
    code*:      cstring
    functionName*: cstring

  EditorViewTabArgs* = object
    name*: cstring
    editorView*: EditorView

  EditorService* = ref object of Service
    loading*:   seq[cstring]
    open*:      JsAssoc[cstring, TabInfo]
    onCompleteMove*: proc(self: EditorService, response: MoveState): Future[void]
    onOpenedTab*: proc(self: EditorService, response: OpenedTab): Future[void]
    onExpansionResponse*: proc(self: EditorService, location: Location): Future[void]
    # lowLevelTabs*:      JsAssoc[cstring, LowLevelTab]
    # lowLevelActive*:    array[LowLevelView, (cstring, int)]
    # lowLevelPanels*:    array[LowLevelView, GoldenTab] # sorry, easier for now
    active*:    cstring
    # lowLevel*:  LowLevel
    tabHistory*: seq[EditorViewTabArgs]
    closedTabs*: seq[EditorViewTabArgs]
    historyIndex*: int
    lastSwitch*: BiggestInt
    untitledIndex*: int
    changeLine*: bool
    filesystem*: CodetracerFile
    filesystemLoadError*: cstring
      ## Why the last root load of the file tree failed, as the index process
      ## reported it in ``filesystem-loaded``; empty or nil when ``filesystem``
      ## holds the answer.  The Files pane shows it instead of "Loading..."
      ## (GitHub #785).
    currentLine*: int
    tags*:                  JsAssoc[cstring, seq[Tag]]
    completeMoveResponses*: JsAssoc[cstring, MoveState]
    expandedOpen*: JsAssoc[cstring, TabInfo]
    saveHistoryTimeoutId*: int
    hasSaveHistoryTimeout*: bool
    switchTabHistoryLimit*: int
    cachedFiles*: JsAssoc[cstring, TabInfo]
    sourceRevisionCache*: JsAssoc[cstring, cstring]
    pendingDiskSourceByPath*: JsAssoc[cstring, cstring]
    addedDiffId*: seq[cstring]
    changedDiffId*: seq[cstring]
    deletedDiffId*: seq[cstring]
    index*: int
    # commandData*: CommandData


  PluginClient* = ref object
    cancelled*: bool
    running*: bool
    cancelOrWaitFunction*: proc: void
    window*: js
    trace*: Trace
    startOptions*: StartOptions
    # debugger*: DebuggerIPC


  SearchContext* = enum SearchContextClient, SearchContextIndex, SearchContextBackend

  SearchSource* = ref object
    # TODO fields it takes/supports
    # renderer-specific things like hints/checkboxes/color
    # search is nil when ctRenderer
    name*: cstring # used in menu
    helpText*: cstring # used in menu
    customFieldNames*: seq[cstring]
    context*: SearchContext
    search*: proc(query: SearchQuery, client: PluginClient): Future[void]

  SearchMode* = enum
    SearchCommandRealtime,
    SearchFileRealtime,
    SearchFixed,
    SearchFindInFiles,
    SearchFindSymbol
    ## Realtime is based on commandP (Sublime Text-like)
    ## Fixed on results panel (inspired by Vim/VsCode/Sublime Text/discussion with zahary)

  CommandKind* = enum ParentCommand, ActionCommand

  Command* = ref object
    name*: cstring
    menu*: cstring
      ## The menu it is listed in (View, Debug…), which the palette shows as
      ## the row's dim detail (D-113). Empty at the top level.
    case kind*: CommandKind:
    of ParentCommand:
      subcommands*: seq[cstring]
    of ActionCommand:
      action*: ClientAction
      shortcut*: cstring
      run*: proc()
        ## Run in place of `action` when set: an entry no `ClientAction`
        ## names (an installed plugin's command, `ui/plugin_panes`).

  CommandInterpreter* = ref object
    data*: Data
    commands*: JsAssoc[cstring, Command]
    commandsPrepared*: seq[js]
    files*: JsAssoc[cstring, cstring]
    filesPrepared*: seq[js]
    symbols*: JsAssoc[cstring, seq[Symbol]]
    symbolsPrepared*: seq[js]
  # SearchCommand* = enum SearchCommandText, SearchCommandPlugin

  SearchService* = ref object of Service
    active*:  array[SearchMode, bool]
    mode*: SearchMode
    results*: array[SearchMode, seq[SearchResult]]
    queries*: array[SearchMode, cstring]
    selected*: int
    paths*:     JsAssoc[cstring, bool]
    pathsPrepared*:  seq[js]
    commandsPrepared*: seq[js]
    functionsPrepared*: seq[js]
    functionsInSourcemapPrepared*: seq[js]
    # currentCommand*: SearchCommand
    pluginCommands*: JsAssoc[cstring, SearchSource]
    activeCommandName*: cstring
    query*: SearchQuery
    onSearchResultsUpdated*: proc(self: SearchService, batch: SearchResultsBatch): Future[void]

  QueryKind* = enum
    CommandQuery,
    FileQuery,
    ProgramQuery,
    TextSearchQuery,
    SymbolQuery,
    AgentQuery

  CommandPanelResult* = ref object
    value*: cstring
    valueHighlighted*: cstring
    # if warn/error, only value used for now
    # as an warn/error message
    level*: NotificationKind
    label*: cstring
      ## What the row shows when it differs from `value` (a file's name, where
      ## `value` is its path). Empty: the row shows `value`.
    marks*: seq[int]
      ## The positions in the shown text of the letters the query matched,
      ## which the row draws in the brand text colour (D-112).
    detail*: cstring
      ## The row's dim second part: a file's folder, a build task's command.
    note*: bool
      ## A message, not a choice: Enter and a click pass it by, the arrow keys
      ## skip it (D-112).
    opensMenu*: bool
      ## A menu folder: choosing it lists its items (`:View: `).
    keys*: cstring
      ## The command's keyboard shortcut, at the row's right (D-113).
    tag*: cstring
      ## A pill at the row's right: a mode's prefix (`:sym`) or a build
      ## task's "default" (D-113).
    tagIsCode*: bool
      ## The tag is typed text (a prefix), drawn in the code font.
    section*: cstring
      ## The heading the row is listed under ("Recent files", "Commands"…);
      ## the list draws it once above the first row of each run (D-113).
    fill*: cstring
      ## Choosing the row types this into the field instead of running
      ## anything: a mode's prefix, or another search for the same text.
    fillRuns*: bool
      ## After typing `fill`, run it at once (`:grep …` searches).
    detailIsCode*: bool
      ## The detail is program text (a build task's command): code font.
    case kind*: QueryKind:
    of FileQuery:
      fullPath*: cstring
    of CommandQuery:
      shortcut*: cstring
      action*: ClientAction
    of ProgramQuery:
      # content is in value
      # possibly additional context like
      # `var = x` / # ticks/step_id or others
      codeSnippet*: CodeSnippet
      location*: SourceLocation
    of TextSearchQuery, SymbolQuery:
      file*: cstring
      line*: int
      symbolKind*: cstring
    of AgentQuery:
      discard

  CodeSnippet* = object
    line*: int
    source*: cstring
    # eventually: lines*: seq[CodeSnippetLinecstring]
    # location*: SourceLocation


  SearchQuery* = ref object
    value*: cstring
    expectArgs*: bool
    case kind*: QueryKind
    of CommandQuery:
      args*: seq[cstring]
    else:
      discard

    query*: cstring
    includePattern*: cstring
    excludePattern*: cstring
    searchMode*: SearchMode

  HistoryService* = ref object of Service
    loading*:    bool

  FlowService* = ref object of Service
    enabledFlow*:  bool

  TraceService* = ref object of Service
    traceSessions*:   seq[TraceSession] # all traces
    unchanged*:       seq[ProgramEvent] # all current active and unchanged trace logs
    drawId*:          int
    tracePID*:        int

  ServiceConcept* = concept a
    a.restart() is void
    a.clearCache() is void

  GoldenLayoutConfigClass* = ref object of js
    fromResolved*: proc(resolvedConfig: GoldenLayoutResolvedConfig): GoldenLayoutConfig
    resolve*: proc(config: GoldenLayoutConfig): GoldenLayoutResolvedConfig

  GoldenLayoutItemConfigClass* = ref object of js
    resolve*: proc(config: GoldenLayoutConfig): GoldenLayoutResolvedConfig

  GoldenLayoutConfig* = ref object of js
    `type`*: cstring
    componentName*: cstring
    componentState*: GoldenItemState
    content*: seq[GoldenContentItem]

  GoldenLayoutResolvedConfig* = ref object of js

  ModeLayouts* = array[LayoutMode, GoldenLayoutResolvedConfig]
    ## The session's arrangement for each mode, or `nil` for a mode the user
    ## has not been in yet.
    ##
    ## `nil` is a meaningful value and not a missing one: it is what sends
    ## `ui/mode_layouts.resolveLayoutForMode` on to the mode's persisted store,
    ## and from there to the mode's default. A zero-initialised array is
    ## therefore already correct for a fresh session, which is why nothing
    ## constructs one.

  GoldenLayout* = ref object of js
    loadLayout*:        proc(layoutConfig: GoldenLayoutResolvedConfig)
    saveLayout*:        proc(): GoldenLayoutResolvedConfig
    toConfig*:          proc(): GoldenLayoutResolvedConfig
    groundItem*:        GoldenContentItem
    registerComponent*: proc(name: cstring, factoryFunction: proc(container: GoldenContainer, state: GoldenItemState))
    newItem*:           proc(config: js): GoldenContentItem
    newItemAtLocation*: proc(config: js, locationSelectors: seq[GoldenLayoutLocationSelector]): GoldenContentItem
    createAndInitContentItem*: proc(resolvedConfig: GoldenLayoutResolvedConfig, parent: GoldenContentItem): GoldenContentItem

  GoldenLayoutLocationsSelectorTypeId* = enum
    FocusedItem,
    FocusedStack,
    FirstStack,
    FirstRowOrColumn,
    FirstRow,
    FirstColumn,
    Empty,
    Root

  GoldenLayoutLocationSelector* = ref object of js
    typeId*: GoldenLayoutLocationsSelectorTypeId
    index*: int

  GoldenTab* = ref object of js
    contentItem*:          GoldenContentItem
    titleElement*:         JsObject
    element*:              JsObject

  GoldenContent* = ref object of js
    container*:           GoldenContainer

  GoldenContainer* = ref object of js
    isHidden*:   bool
    tab*:        JsObject
    getElement*: proc(): JsObject

  GoldenContentItem* =     ref object
    container*:            GoldenContainer
    componentState*:       GoldenItemState
    contentItems*:         seq[GoldenContentItem]
    parent*:               GoldenContentItem
    tab*:                  GoldenTab
    isComponent*:          bool
    isStack*:              bool
    toggleMaximize*:       proc()
    remove*:               proc()
    setSize*:              proc(width: int, height: int)
    popout*:               proc()
    addItem*:              proc(itemConfig: js, index: int = 0): int
    addChild*:             proc(child: GoldenContentItem, index: int = 0, suspendResize: bool = false): int
    removeChild*:          proc(child: GoldenContentItem)
    undisplayChild*:       proc(child: GoldenContentItem)
    getActiveContentItem*: proc(): GoldenContentItem
    setActiveContentItem*: proc(contentItem: GoldenContentItem)
    toConfig*: proc(): GoldenLayoutResolvedConfig

  GoldenItemState* = ref object
    id*: int
    name*: cstring
    label*: cstring
    content*: Content
    fullPath*: cstring
    isEditor*: bool
    editorView*: EditorView
    lang*: Lang
    noInfoMessage*: cstring
    isReparenting*: bool

  Component* = ref object of RootObj
    data*: Data
    usesMaterializedTracesTrace*: bool
    usesMaterializedTracesTraceSet*: bool
    config*: Config
    id*: int
    rendered*: bool
    rrTicks*: int
    readOnly*: js
    content*: Content
    layoutItem*: GoldenContentItem
    api*: MediatorWithSubscribers
    location*: Location
    stableBusy*: bool

  DataTableComponent* = ref object
    context*: js
    rowsCount*: int
    startRow*: int
    endRow*: int
    scrollAreaHeight*: int
    rowHeight*: float
    activeRowIndex*: int
    autoScroll*: bool
    inputFieldChange*: bool
    footerDom*: kdom.Element

  EventLogComponent* = ref object of Component
    ## The Event Log's identity in the layout. Its view is the session's
    ## `EventLogVM` rendered by the panel host (`ui/event_log.nim`).
    service*:       EventLogService



  ChartComponent* = ref object of Component
    viewKind*:      ViewKind
    stateID*:       int
    line*:          js
    lineConfig*:    js
    pie*:           js
    pieConfig*:     js
    changed*:       bool
    trace*:         TraceComponent
    datasets*:      seq[JsObject]
    pieDatasets*:   seq[JsObject]
    pieLabels*:     seq[cstring]
    pieValues*:     seq[float]
    lineLabels*:    seq[cstring]
    lineDatasetIndices*: JsAssoc[cstring, int]
    pieDatasetIndices*: JsAssoc[cstring, int]
    lineDatasetValues*:  JsAssoc[cstring,seq[Value]]
    results*:       seq[float]
    expression*:    cstring
    expressions*:   seq[cstring]
    chartId*:       int
    kindSelectorIsClicked*: bool
    historyScrollTop*: int

  ValueComponent* = ref object of Component
    expanded*:           JsAssoc[cstring, bool]
    state*:              StateComponent
    showInline*:         JsAssoc[cstring, bool]
    baseValue*:          Value
    baseExpression*:     cstring
    baseAddress*:        int
    charts*:             JsAssoc[cstring, ChartComponent]
    i*:                  int
    fresh*:              bool
    freshIndex*:         int
    stateID*:            int
    selected*:           bool
    nameWidth*:          float
    valueWidth*:         float
    customRedraw*:       proc(self: ValueComponent): void
    isTooltipValue*:     bool
    isScratchpadValue*:  bool
    isOperationRunning*: bool
    historyScrollTop*:   int
    heldBackLoader*:     proc(path: seq[int], start: int,
                              apply: proc(elements: seq[Value], more: bool))
      ## Set on a flow value's popup: loads the next elements of a collection
      ## the flow's preview cut short (`ct/load-flow-value-elements`) and
      ## hands them to `apply`. `path` is the element indices from the base
      ## value to the collection.

  ScratchpadComponent* = ref object of Component
    i*:             int
    programValues*:   seq[(cstring, Value)]
    values*:        seq[ValueComponent]
    service*:       DebuggerService
    locals*:        seq[Variable]

  # (PLAT-51: `TimelineMode` and `TimelineComponent` stood here; the Timeline
  # panel is removed.)

  # TimelineVariablesComponent* = ref object of Component
  #   timeline*:      TimelineComponent
  #   service*:       FlowService

  # TimelineRegistersComponent* = ref object of Component
  #   timeline*:      TimelineComponent
  #   service*:          FlowService

  FilesystemComponent* = ref object of Component
    files*:         JsAssoc[cstring, CodetracerFile]
    initFilesystem*: bool
    service*:       EditorService
    forceRedraw*:   bool

  VCSCommit* = object
    hash*: cstring         ## abbreviated SHA-1 (7 chars) for display
    message*: cstring      ## commit subject line
    relativeTime*: cstring ## human-readable relative age ("2 hours ago")
    date*: cstring         ## absolute date in YYYY-MM-DD format (git %cs token)
    fullHash*: cstring     ## full 40-char SHA-1; used for graph lane tracking
    author*: cstring       ## author name shown in the expanded accordion row
    parents*: seq[cstring] ## full hashes of parent commits (1 normal, 2+ merge)

  VcsRefreshCheck* = ref object
    ## The VCS panel's change check in flight, if any — the state
    ## `ui/git_cli.requestRefreshCheck` keeps so that overlapping triggers
    ## (the 5 s tick, window focus, the first baseline) coalesce instead of
    ## stacking up git processes or being lost. VCS-Panel.md, "An
    ## auto-refresh never stalls the window": "A trigger that arrives while a
    ## check is in flight is not dropped: one more check follows the one in
    ## flight."
    inFlight*: bool
      ## A status + log read has been issued and has not answered yet.
    followUp*: bool
      ## At least one trigger arrived while `inFlight`: exactly one more
      ## check starts when the current one answers, however many arrived.

  VcsPanelReload* = ref object
    ## The VCS panel's reload in flight, if any — the state
    ## `ui/vcs_reload.requestPanelReload` keeps so that a reload requested
    ## while one is reading is neither stacked nor lost. VCS-Panel.md, "An
    ## auto-refresh never stalls the window": "A reload superseded by a newer
    ## check or reload is still applied, and the newer one then reads again".
    inFlight*: bool
      ## The reload's reads have been issued and have not all answered.
    followUp*: bool
      ## Another reload was requested while `inFlight` (or the answer turned
      ## out stale): exactly one more reload starts when the reads in flight
      ## answer — after they are applied, or discarded if stale.
    released*: bool
      ## The reads in flight were given up by ``vcs_reload.releaseInFlight``:
      ## the panel's state was written by someone else while they read, so
      ## their answers are discarded and no follow-up starts from them.

  VCSChangedFile* = object
    status*: cstring       ## "M", "A", "D", etc.
    filename*: cstring
    additions*: int
    deletions*: int

  VCSComponent* = ref object of Component
    ## The docked VCS panel: branch picker, commit history, changed files.
    ##
    ## It is never a diff surface.  A unified diff is its own editor-area
    ## document (``UnifiedDiffComponent``) — VCS-Panel.md, "Unified Diff View
    ## (Editor Integration)" — and this panel only decides what a click on a
    ## changed file opens (``VCSVM.openActionFor``).
    openFileMode*: bool
      ## View-mode toggle for the docked panel (VCS-Panel.md "View mode
      ## toggle").  ``false`` — the spec's ``defaultView: "unified-diff"`` —
      ## means clicking a file opens a unified diff tab; ``true`` means it
      ## opens the file itself in the editor.
    currentBranch*: cstring
    branches*: seq[cstring]
    commits*: seq[VCSCommit]
    changedFiles*: seq[VCSChangedFile]
    workingTreeChanges*: seq[VCSChangedFile]
      ## PLAT-47: the working tree's changed files (`git status`), each with
      ## the one-letter state `vcs_vm.workingTreeStatusLetter` gives it — the
      ## list the terminal's and GPUI's VCS panes draw from the same reader.
    selectedCommitIndices*: seq[int]   ## all expanded commit indices (multi-select)
    lastClickedCommitIndex*: int       ## anchor for shift-click range (-1 = none)
    commitFilesCache*: JsAssoc[int, seq[VCSChangedFile]]
      ## files per commit index loaded on demand; keyed by commit index
    branchDropdownOpen*: bool
    initialized*: bool
    isGitRepo*: bool
    errorMessage*: cstring
    # File watching / auto-refresh state (Task #68).
    refreshTimerId*: int
      ## ID of the periodic ``windowSetTimeout`` timer. -1 when no timer
      ## is active. Stored so it can be cancelled.
    lastStatusSnapshot*: cstring
      ## The most recent ``git_cli.readRefreshSnapshot`` answer — the
      ## working tree's status and the last 30 commit ids, in one string.
      ## Used to detect whether anything actually changed before reloading
      ## and redrawing. Nil until ``startFileWatching``'s baseline (or the
      ## first check after it) has answered: the first answer is recorded,
      ## not compared, so it cannot cause a spurious reload.
    refreshCheck*: VcsRefreshCheck
      ## The change check in flight, if any (``VcsRefreshCheck``). Created
      ## by the first ``ui/vcs.requestSnapshotCheck`` — the baseline
      ## ``startFileWatching`` requests.
    reload*: VcsPanelReload
      ## The reload in flight, if any (``VcsPanelReload``). Created by the
      ## first ``ui/vcs.refreshVCSData``.
    watchAfterReload*: bool
      ## The first load is in flight: when it is applied, auto-refresh starts
      ## if it found a repository (``ui/vcs.ensureVCSDataLoaded``). The load
      ## used to finish before ``refreshVCSData`` returned, so this was a
      ## plain ``if`` after the call.
    debounceTimerId*: int
      ## ID of the debounce ``windowSetTimeout``. -1 when idle.
    debounceActive*: bool
      ## True while the 1-second debounce window is open.
    refreshOnFocus*: proc()
      ## The window's focus listener, kept so that it can be removed. Nil
      ## when the panel does not watch its repository.
    # Commit graph pagination state.
    commitOffset*: int
      ## Number of commits already fetched; used as the --skip argument when
      ## loading the next page of commits for the infinite-scroll graph.
    loadingMore*: bool
      ## True while a background git-log call is in progress to load the
      ## next commit page.  Prevents concurrent overlapping fetches.
    allCommitsLoaded*: bool
      ## True once a page came back short (or empty), i.e. the repository has
      ## no commits beyond the ones already in ``commits``.
      ##
      ## Without this the infinite-scroll sentinel is a busy loop on every
      ## repository whose history is shorter than the panel: the sentinel sits
      ## permanently inside the viewport, its IntersectionObserver fires,
      ## ``loadMoreCommits`` shells out to ``git log`` for a page that does not
      ## exist, publishes the unchanged list anyway, the panel's render effect
      ## tears the whole subtree down and rebuilds it — sentinel included — and
      ## the new sentinel is intersecting the moment it is attached.  Measured
      ## at ~60 ``git log`` processes and ~440 DOM rebuilds per second, which is
      ## also why nothing in the panel could ever be clicked: every element was
      ## detached again before a click could land on it.
      ## Reset wherever ``commitOffset`` is reset.

  VerificationComponent* = ref object of Component
    ## VN-M5 / VN-M3. The GoldenLayout carrier for the verification panel.
    ##
    ## It owns no state: the panel is an IsoNim view over `VerificationVM` and
    ## `CounterexampleSessionVM`, which live in `ui/verification.nim` because
    ## the run outlives any one tab. This type exists so the panel has a
    ## `Content` identity, a container id (`verificationComponent-{id}`) and a
    ## place on the event bus — the same three things every other IsoNim panel
    ## gets from its legacy component.

  UnifiedDiffComponent* = ref object of Component
    ## One unified-diff editor tab: a Monaco document showing the diff for a
    ## single target.
    ##
    ## VCS-Panel.md, "Unified Diff View (Editor Integration)": "Uses the
    ## standard CodeTracer Monaco editor".  Before DR-R4 this was a second
    ## ``VCSComponent`` instance rendering nested ``tdiv`` elements, which had
    ## no find, no cross-document selection, no minimap and no surface for the
    ## Omniscience decorations DR-R6 adds.
    ##
    ## The component owns the *data* and the Monaco instance.  The selection
    ## model and the patch builder live in ``VCSVM`` (see
    ## ``viewmodel/viewmodels/vcs_vm.nim``), so there is one hunk-editor model
    ## rather than one per surface.
    diffTarget*: cstring
      ## The layout path identifying what this tab shows —
      ## ``diff:file:<path>``, ``diff:commit:<hash>[:<path>]`` or
      ## ``diff:Working Tree``.  It is the tab's identity: asking for the same
      ## target again focuses this tab instead of stacking a duplicate.
    sectionPath*: cstring
      ## Non-empty for one section of a whole-commit document (VCS-Panel.md,
      ## "Whole-Commit Document"): the one file of the parent's target this
      ## tab shows. The loaded diff is narrowed to it.
    sectionOf*: UnifiedDiffComponent
      ## The document tab this section belongs to, or nil for a tab of its
      ## own. A section is never in GoldenLayout's component mapping.
    sections*: seq[UnifiedDiffComponent]
      ## A document tab's sections, one per file, in document order; empty
      ## for a single-file tab.
    diffData*: DeepReviewData
      ## Parsed hunks for the target.  Filled from the review dataset when the
      ## session is a review and from ``git diff`` otherwise — VCS-Panel.md,
      ## "Data Sources and Instantiation Modes".
    gitNewRevision*: cstring
      ## For a git-loaded tab, the revision its diff's new side shows
      ## (``DiffGitPlan.newRevision``; ``""`` is the working tree), recorded
      ## when the diff is loaded so context expansion keeps reading that
      ## revision even after the review that scoped it has ended.
    gitReviewScoped*: bool
      ## True when a git-loaded tab diffs the active review's commit
      ## (``DiffGitPlan.reviewScoped``) rather than the working tree.  Such a
      ## diff is read-only, like a review-backed one.
    reviewBacked*: bool
      ## True when ``diffData`` came from ``deepReviewData`` rather than from
      ## live git.  Drives *only* whether the mutating hunk operations are
      ## offered ("Commit operations: Disabled (read-only view)"); the diff
      ## rendering never consults it, per "Unified Diff View (Shared)".
    initialized*: bool
    diffEditor*: js
      ## The Monaco **diff editor** (UD-1), or nil before the container
      ## exists.  ``monaco.editor.createDiffEditor`` with
      ## ``renderSideBySide: false`` is the unified view, and it owns both
      ## revisions of the file, so the syntax highlighting and the word-level
      ## intra-line marking come from the editor rather than from us.
    editor*: MonacoEditor
      ## The diff editor's **modified** side — the new revision, and the one
      ## the inline view actually renders into.  Everything keyed on new-side
      ## source lines attaches here: the diff decorations, the Omniscience
      ## overlay, the value chips, the two steppers' view zones and the click
      ## dispatch.  Nil before the container exists.
    originalEditor*: MonacoEditor
      ## The diff editor's **original** side — the old revision.  It carries
      ## its own decorations (the removed lines' classes and its half of the
      ## dual gutter); in the unified view Monaco draws its content as deleted
      ## lines inside the modified editor's scroll.
    originalModel*: js
    modifiedModel*: js
      ## The two models, held so they can be disposed when GoldenLayout
      ## destroys the tab's DOM.  A model created with
      ## ``monaco.editor.createModel`` outlives the editor it was handed to —
      ## unlike the implicit model ``monaco.editor.create`` builds from
      ## ``value`` — so not disposing them leaks one pair per tab open.
    editorInitialized*: bool
    decorationCollection*: js
      ## Monaco decorations collection holding the modified side's per-line
      ## diff decorations.
    originalDecorationCollection*: js
      ## The same for the original side.  Separate because a decorations
      ## collection belongs to one editor.
    lineLabels*: seq[cstring]
      ## Dual old/new line-number labels for the *modified* model, one per
      ## model line, handed to Monaco's ``lineNumbers`` callback.
    originalLineLabels*: seq[cstring]
      ## The same for the original model.  Two sequences rather than one
      ## because the two models are renumbered independently — a removed line
      ## occupies a line of the original model and none of the modified one.
    flowDecorationCollection*: js
      ## Monaco decorations collection holding the review's Omniscience flow
      ## decorations (RV-5).  A *second* collection rather than more entries in
      ## ``decorationCollection`` because the two have different lifetimes: the
      ## diff decorations change when a hunk is selected or context is
      ## expanded, the flow ones when the reader picks another invocation, and
      ## a single collection would make each rebuild throw the other away.
    flowValueWidgets*: seq[js]
      ## The Monaco **content widgets** carrying the review's parallel value
      ## bands (UD-3) — one per annotated line, each holding a `.flow-parallel`
      ## row of the shared flow views (`isonim_flow_value_view`).
      ##
      ## A content widget rather than an injected-text decoration, which is
      ## what RV-5 used: injected text is part of the code line, so it starts
      ## where that line happens to end (a ragged strip, not a column) and it
      ## cannot hold the nested column elements the flow view lays a loop's
      ## passes out in.  Held so a repaint can remove the previous set — Monaco
      ## keys a content widget by the id its `getId` returns and silently keeps
      ## the old node otherwise.
    flowValueZoneIds*: seq[int]
      ## Monaco view-zone ids of the value bands, when the pane is too narrow
      ## to hold one beside the code and they are drawn on their own row under
      ## it instead (UD-3).  Separate from `flowViewZoneIds`, which holds the
      ## two in-editor *controls*: those are rebuilt whenever the reader's
      ## choice changes, and the bands whenever the geometry does.
    flowValueWidgetMax*: int
      ## Where the value band was last laid out, in pixels from the editor's
      ## content left.  Kept for the same reason the debugger keeps
      ## `maxFlowLineWidth`: the band's offset is one number for every line, so
      ## the values line up into columns a reader can scan downwards.
    flowViewZoneIds*: seq[int]
      ## Monaco view-zone ids of the review's in-editor controls — the
      ## invocation selectors (DeepReview-GUI.md §7) and the loop iteration
      ## controls (§4.4) alike — so a rebuild can remove the previous ones
      ## instead of stacking a second control above every function — the defect
      ## #562 recorded for the loop slider.
      ##
      ## One seq for both kinds because they are rebuilt together, by the same
      ## proc, from the same document: the anchors of both move whenever
      ## context expansion renumbers the model, so a rebuild that dropped one
      ## kind and kept the other would leave that one pointing at somebody
      ## else's lines.

  ViewKind* =       enum ViewTable, ViewLine, ViewPie

  StateComponent* = ref object of Component
    isState*:       bool
    watchExpressions*: seq[cstring]
    valueHistory*:  JsAssoc[cstring, ValueHistory]
    i*:             int
    inState*:       bool
    locals*:        seq[Variable]
    values*:        JsAssoc[cstring, ValueComponent]
    completeMoveIndex*: int
    nameWidth*:     float
    valueWidth*:    float
    chevronClicked*: bool
    minNameWidth*: float # %
    maxNameWidth*: float # %
    totalValueWidth*: float # %

  CallExpandedValuesComponent* = ref object of Component
    values*:        JsAssoc[cstring, ValueComponent]
    depth*:         int
    backIndentCount*: int
    callHasChildren*: bool
    callIsLastChild*: bool
    callIsCollapsed*: bool
    callIsLastElement*: bool

  CalltraceLineKind* = enum LineCall, LineHiddenCallstack, LineHiddenCalls

  CalltraceLine* = ref object
    kind*: CalltraceLineKind
    call*: Call

  AsyncFlowMode* = enum
    afmReal      ## Show the actual call trace as executed
    afmVirtual   ## Show the logical async flow (follow continuations)

  ContinuationLinkInfo* = ref object
    registrationGEID*: int64
    continuationGEID*: int64
    futurePtr*: cstring
    linkType*: cstring         ## "await", "callback", "then"
    continuationFunction*: cstring

  AsyncThreadInfo* = ref object
    id*: cstring
    links*: seq[ContinuationLinkInfo]

  CalltraceComponent* = ref object of Component
    callstack*:             seq[Call] # the names of the functions
    searchResults*: seq[Call]
    lastChange*: BiggestInt
    lastSearch*: BiggestInt
    lastQuery*: cstring
    expandedValues*: JsAssoc[cstring, CallExpandedValuesComponent]
    callLines*: seq[CallLine]
    originalCallLines*: seq[CallLine]
    args*: JsAssoc[cstring, seq[CallArg]] # location key
    returnValues*: JsAssoc[cstring, Value]
    lastSelectedCallKey*: cstring
    rawIgnorePatterns*: cstring
    lineIndex*: JsAssoc[cstring, int]
    callsByLine*: seq[CalltraceLine]
    selectedCallNumber*: int
    isSearching*: bool
    searchText*: cstring
    # call key => index in rendered call lines
    # including between potential non-expanded info lines
    loadedCallKeys*: JsAssoc[cstring, int]
    totalCallsCount*: int
    startCallLineIndex*: int
    activeCallIndex*:       int
    lastScrollFireTime*: int64
    forceCollapse*: bool
    depthStart*: int
    coordinates*: seq[(float, float, float)]
    callValuePosition*: JsAssoc[cstring, float]
    width*: cstring
    resizeObserver*: ResizeObserver
    isCalltrace*: bool

    debugger*:       DebuggerService
    service*:        CalltraceService
    modalValueComponent*: JsAssoc[cstring, ValueComponent]
    forceRerender*: JsAssoc[cstring, bool]

    # Async flow visualization (M4)
    asyncFlowMode*: AsyncFlowMode
    continuationLinks*: seq[ContinuationLinkInfo]
    asyncThreads*: seq[AsyncThreadInfo]
    # Map from call key to continuation link (for showing jump icons)
    continuationsByCallKey*: JsAssoc[cstring, ContinuationLinkInfo]

  LogEntry* = ref object
    title*: cstring
    status*: cstring
    output*: cstring

  AgentMessageRole* = enum
    AgentMessageAgent
    AgentMessageUser

  ToolCallEntry* = ref object
    toolCallId*: cstring
    name*: cstring
    status*: cstring  # "in_progress", "completed", "failed"

  AgentSegment* = ref object
    ## One ordered unit of agent output: either a block of streamed text
    ## or a single tool invocation.  Segments are appended in arrival
    ## order so the view can interleave text and tool calls correctly
    ## instead of grouping them all into two separate blobs.
    isToolCall*: bool
    content*: cstring      # text segment: accumulated streamed text
    toolCallId*: cstring   # tool segment: ACP toolCallId
    toolName*: cstring     # tool segment: human-readable name
    toolStatus*: cstring   # tool segment: "in_progress"|"completed"|"failed"

  AgentMessage* = ref object
    id*: cstring
    content*: cstring
    role*: AgentMessageRole
    canceled*: bool
    isLoading*: bool
    sessionDiffs*: seq[DiffPreview]
    createdAt*: float
    duration*: float
    toolCalls*: seq[ToolCallEntry]
    segments*: seq[AgentSegment]
    ## Epoch-ms timestamp when the first content arrived (text or tool call).
    ## 0.0 means the agent is still in the "thinking" / waiting phase.
    thinkingEndedAt*: float
    images*: seq[string]
      ## Base64 data URLs of images the user attached to this message.
    failed*: bool
      ## #862: the agent refused or aborted this turn (`session/prompt`
      ## answered with an error) — `AgentFailed` in
      ## `DeepReview/Agentic-Coding-Integration.md` §3.2.
    errorMessage*: cstring
      ## The agent's reason when `failed`, as the main process described it.

  AgentTerminal* = object
    id*: cstring
    shell*: ShellComponent

  DiffPreview* = ref object
    id*: int
    path*: cstring
    original*: cstring
    modified*: cstring

  AgentActivityComponent* = ref object of Component
    shell*:   ShellComponent
    sessionId*: cstring         ## ACP session id once established
    pendingSessionId*: cstring  ## Local placeholder used during init until sessionId arrives
    pendingPrompts*: seq[cstring] ## Queue prompts until the ACP session is ready
    promptInFlight*: bool       ## Prevent duplicate prompt sends per component
    messageBuffers*: JsAssoc[cstring, cstring] ## Buffer streamed content by message id
    sessionMessageIds*: JsAssoc[cstring, seq[AgentMessage]] ## sessionId -> ordered message ids
    workspaceDir*: cstring      ## Workspace root returned by the ACP session init (agent-harbor)
    branchRead*: int            ## Number of the latest read of the branches; an earlier one's answer is dropped
    inputField*: dom.Node
    inputValue*: cstring
    commandPalette*: CommandPaletteComponent
    expandControl*: seq[bool]
    diffEditors*: JsAssoc[cstring, DiffEditor]
    monacoEditor*: MonacoEditor
    messages*: JsAssoc[cstring, AgentMessage]
    messageOrder*: seq[cstring]
    isLoading*: bool
    reRecordInProgress*: bool
    wantsPassword*: bool
    wantsPermission*: bool
    permissionDescription*: cstring
    wasCancelled*: bool
    terminals*: JsAssoc[cstring, AgentTerminal]
    terminalOrder*: seq[cstring]
    acpInitSent*: bool
    ## Latches once the per-component ``acp-session-init`` request has
    ## been emitted to the main process.  Combined with ``acpInitFailed``
    ## below to gate retries.
    acpInitFailed*: bool
    ## Set when the main process replies with ``acp-session-load-error``.
    ## Prevents the runtime guard from re-emitting another init on the
    ## next sync cycle — without this, the error handler's
    ## ``syncLegacyAgentActivityIntoVM`` call re-enters
    ## ``ensureAgentActivityRuntime``, immediately sends another
    ## ``acp-session-init``, gets another error back, and the loop
    ## floods the IPC channel until the renderer can no longer make
    ## progress on layout init.  Manual retries (user action) should
    ## clear this flag explicitly.
    activeAgentMessageId*: cstring
    commandInputId*: cstring
    inCommandPalette*: bool

  StepListComponent* = ref object of Component
    lineSteps*: seq[LineStep]
    # startStepLineIndex*: int
    # totalStepsCount*: int
    # lastScrollFireTime*: int64
    service*: FlowService

  AgentWorkspaceComponent* = ref object of Component
    ## Agent workspace view showing the agent's working directory files
    ## with DeepReview coverage annotations and test coverage overlay.
    ## Integrates with the Golden Layout panel system and supports
    ## real-time updates from ACP DeepReview notifications.
    viewState*: WorkspaceViewState
    progress*: AgentProgress
    drSummary*: ActivityDeepReviewSummary
    fileEntries*: seq[ActivityFileEntry]
    selectedFileIndex*: int
    editor*: MonacoEditor
    editorInitialized*: bool
    currentDecorationIds*: js
    notifications*: seq[DeepReviewNotification]
    coverageOverlayEnabled*: bool

  CaptionBarProgressComponent* = ref object of Component
    ## Animated progress indicator in the caption bar that shows the
    ## agent's current milestone progress. Clickable to toggle between
    ## user workspace and agent workspace views.
    progress*: AgentProgress
    viewState*: WorkspaceViewState
    host*: JsObject
      ## The container the progress is rendered into (`mountCaptionBarProgress`).
    animationFrame*: int
    expanded*: bool
    lastUpdateMs*: int

  FrameViewerComponent* = ref object of Component

  PixelHistoryComponent* = ref object of Component

  CellHistoryComponent* = ref object of Component

  ValueOriginComponent* = ref object of Component
    ## The Value origin pane (`Content.ValueOrigin`, D-119). Its view and the
    ## chain it shows are the window's `OriginChainVM`'s (`ui/state`); the
    ## component is the pane's place in the layout.

  ShaderDebugComponent* = ref object of Component

  VideoPlayerComponent* = ref object of Component
    ## Video-player UI for visual replay traces. Wraps the existing
    ## FrameViewerVM with playback chrome (Play/Pause/scrub/FF/RW/Step)
    ## and a colour-picker-style pixel selector.
    ## See codetracer-specs/GUI/Debugging-Features/Visual-Replay.md.

  AgentActivityDeepReviewComponent* = ref object of Component
    ## The review's identity in the Agent Activity pillar's layout —
    ## ``Content.AgentActivityDeepReview``.
    ##
    ## It carried a DeepReview roll-up (a coverage summary, a test-results
    ## row, a per-file coverage table and a notification feed) until AA-1
    ## removed that outright: every fact it held is one the VCS panel already
    ## carries, and DeepReview-GUI.md §2.1 is explicit that "there is no
    ## 'DeepReview section' in this panel".  The type survives with no state
    ## because the *id* does — a layout persisted by an older build may host a
    ## pane of this content, and the id is what AA-2/AA-3 will render the
    ## session's own content into.  An instance therefore renders an empty
    ## pane rather than failing to construct.

  # -- HTTP Request Panel (M3) ------------------------------------------------
  HttpRequestEntry* = object
    ## A single captured HTTP request with timing and size metadata.
    id*: int
    httpMethod*: cstring
    url*: cstring
    statusCode*: int
    durationMs*: int
    responseSize*: int
    startGEID*: int64        ## Global Event ID at handler entry
    sliceFile*: cstring      ## Optional path to the trace slice

  RequestPanelState* = object
    requests*: seq[HttpRequestEntry]
    selectedIndex*: int
    filterMethod*: cstring   ## "" = all, "GET", "POST", etc.
    filterStatus*: cstring   ## "" = all, "2xx", "4xx", "5xx"
    searchText*: cstring     ## Free-text URL search

  RequestPanelComponent* = ref object of Component
    panelState*: RequestPanelState

  LowLevelCodeComponent* = ref object of Component
    ## The Low Level Code pane's layout entry. The pane itself is the
    ## session's `LowLevelCodeVM`, mounted by the panel host
    ## (`ui/panel_host`) and loaded by the session's stop loader; the
    ## component holds nothing.

  EditorViewComponent* = ref object of Component
    renderedByIsoNim*: bool
      ## The IsoNim editor view renders this editor (`ui/editor
      ## .takeOverEditorRendering`); it dies with the component.
    editorView*:     EditorView
    path*:           cstring
    line*:           int
    name*:           cstring
    lang*:           Lang
    tokens*:         JsAssoc[int, JsAssoc[cstring, int]]
    decorations*:    seq[(DeltaDecoration, bool)]
    ## M6 — Column-aware breakpoint markers tracked separately from
    ## the per-line `decorations` array so the column-anchored
    ## inline decorations (anchored at `(line, column..column+1)`)
    ## can be refreshed independently of the line-wide styling
    ## emitted by ``styleLines``.  The IDs are the values returned by
    ## ``MonacoEditor.deltaDecorations``; passing them back lets
    ## Monaco diff the column-marker layer cleanly on each refresh.
    columnBreakpointDecorations*: seq[cstring]
    glyphDecorations*: seq[cstring]
      ## The glyph column's marks and hover hint (`trace.updateGlyphMarks`).
    glyphHintLine*: int
      ## The line the pointer is over in the glyph column, 0 for none.
    whitespace*:     Whitespace
    encoding*:       cstring
    # monacoJsonSchemes*: JsAssoc[cstring, js]
    monacoEditor*:   MonacoEditor
    contentItem*:    GoldenTab
    lastMouseMoveLine*: int
    lastMouseClickCol*:  int
    lastMouseClickLine*: int
    lastTraceToggleTime*: int64
    viewZone*:       JsObject
    topLevelEditor*: EditorViewComponent
    zoneId*:        cstring
      ## The expansion's Monaco view zone (`addZone` answers a string id,
      ## such as "b2"), or "" while it has none. It was an `int` cast from
      ## that string, so `zoneId >= 0` compared "b2" with 0, was false, and
      ## toggling an expansion closed never removed its zone (codetracer-pm
      ## issue 2026-11-17).
    isExpanded*:    bool # zone expanded
    isExpansion*:   bool # is an expansion editor
    parentLine*:    int
    tabInfo*:       TabInfo
    flow*:          FlowComponent
    traces*:        JsAssoc[int, TraceComponent]
    expanded*:      JsAssoc[int, EditorViewComponent]
    noInfo*:        NoSourceComponent
    service*:       EditorService
    currentTooltip*: (int, int, int)
    viewZones*:     JsAssoc[int, int]
    shouldLoadFlow*: bool
    # NSS-1.68 FRONTEND fix: when monaco isn't ready at onCompleteMove time, we defer
    # loadFlow until afterInit. The original tabInfo.location reflects the *open-tab*
    # location (rrTicks=0, line=NO_LINE) — not the cursor position from the latest
    # move. Cache the response.location here so the deferred loadFlow uses the correct
    # rrTicks/line, otherwise the data layer returns no loop steps.
    pendingFlowLocation*: Location
    hasPendingFlowLocation*: bool
    lastScrollFireTime*: int64
    diffViewZones*: JsAssoc[int, MultilineZone]
    diffAddedLines*: seq[int]
    diffEditors*: JsAssoc[int, MonacoEditor]
    testDom*: JsAssoc[int, kdom.Node]
    testLines*: JsAssoc[int, FlowLine]
    activeTestId*: cstring

    # Value Origin Tracking (M4) — list of `(path, line)` decorated by
    # the active origin chain. Populated by the
    # `OriginChainVM.activeChain` subscriber installed on the editor
    # component; consumed by `originHopStyleLines` in `ui/editor.nim`
    # to emit `ct-origin-hop-gutter` / `ct-origin-hop-line` Monaco
    # decorations alongside (not on top of) the existing
    # `line-flow-hit` / `line-flow-skip` / `flow-taken` /
    # `flow-not-taken` layers. The gutter is wide enough to render
    # both glyphs side-by-side (spec §8.1).
    activeOriginHopLines*: seq[OriginHopLineRef]

  # LowLevelComponent* = ref object of Component
    # levels*:        array[LowLevelView, LLViewComponent]

  # LLViewComponent* = ref object of Component
    # view*:          LowLevelView
    # tab*:           LowLevelTab
    # contentItem*:   GoldenTab
    # service*:       EditorService


  # LLMonacoComponent* = ref object of LLViewComponent
    # monacoEditor*:  MonacoEditor
    # decorations*:   seq[cstring]

  # LLSourceComponent* = ref object of LLMonacoComponent


    # contentItem*:   GoldenTab
    # service*:       EditorService

  # LLInstructionsComponent* = ref object of LLMonacoComponent
    # functionName*:  cstring
    # instructions*:  seq[Instruction]
    # contentItem*:   GoldenTab
    # service*:       EditorService
  MonacoEditorPosition* = object of RootObj
    lineNumber*: float
    column*:     float

  TraceComponent* = ref object of Component
    expanded*:      bool
    line*:          int
    name*:          cstring
    tableCallback*: proc(data: js)
    drawId*:        int
    locals*:        seq[seq[(langstring, Value)]]
    zoneId*:                int
    newZoneId*:             int
    dataTable*:             DataTableComponent
    # editorId*:              int
    viewZone*:              js
    indexInSession*:        int
    isDisabled*:            bool
    forceReload*:           bool
    isRan*:                 bool
    showSettings*:          bool
    showSearch*:            bool
    error*:                 DebuggerError
    monacoEditor*:          MonacoEditor
    monacoMountScheduled*:  bool
    monacoMountAttempts*:   int
    source*:                cstring
    selectorId*:            cstring
    isChanged*:             bool
    loggedSource*:          cstring
    isUpdating*:            bool
    isLoading*:             bool
    isReached*:             bool
    editorWidth*:           float
    splitterClicked*:       bool
    chevronPosition*:       int
    traceHeight*:           float
    traceWidth*:            int
    hamburgerButton*:       kdom.Element
    hamburgerDropdownList*: kdom.Element
    overlayDom*:            kdom.Element
    resultsOverlayDom*:     kdom.Element
    kindSwitchButton*:      kdom.Element
    kindSwitchDropDownList*:kdom.Element
    chartTableDom*:          kdom.Element
    chartLineDom*:          kdom.Element
    chartPieDom*:           kdom.Element
    runTraceButtonDom*:     kdom.Element
    searchInput*:           kdom.Element
    traceViewDom*:          kdom.Element
    lineCount*:             int
    resultsHeight*:         int
    toggleState*:           bool

    chart*:         ChartComponent
    tracepoint*:    Tracepoint
    editorUI*:      EditorViewComponent
    modalValueComponent*: ValueComponent
    service*:       TraceService

    resizeObserver*: ResizeObserver
    mouseIsOverTable*: bool

  FlowLoopBackgroundStyleProps* = ref object
    top*: int
    left*: int
    width*: int
    height*: float

  FlowLoopBackground* = ref object
    dom*: kdom.Node
    backgroundProps*: FlowLoopBackgroundStyleProps
    maxWidth*: int

  LoopViewState* = enum LoopInitial, LoopValues, LoopShrinked, LoopContinuous

  LoopState* = ref object
    legendWidth*: int
    minWidth*: int
    maxWidth*: int
    totalLoopWidth*: int
    defaultIterationWidth*: int
    maxPositionValuesChars*: int
    iterationsWidth*: JsAssoc[int, float]
    sumOfPreviousIterations*: JsAssoc[int, float]
    positions*: JsAssoc[int, LoopPosition]
    containerDoms*: JsAssoc[int, kdom.Node]
    viewState*: LoopViewState
    viewStateChangesCount*: int
    sliderIteration*: int
    activeIteration*: int
    containerOffset*: float
    focused*: bool
    background*: FlowLoopBackground
    backgroundHeight*: float

  PositionColumn* = ref object
    iteration*: int
    positionMaxValuesChars*: int
    valuesExpressions*: JsAssoc[cstring, ExpressionColumn]
    valueGapPercentage*: float

  LoopPosition* = ref object
    positionColumns*: JsAssoc[int, PositionColumn]
    loopIndex*: int
    expressionsChars*: int
    legendValueGapPercentage*: float
    # add all info from flowLines for loops

  ExpressionColumn* = ref object
    expressionCharacters*: int
    expressionLegendPercent*: float
    valueCharsCount*: int
    valuePercent*: float

  LegendColumn* = ref object
    width*: int
    positions*: JsAssoc[int, PositionColumn]

  FlowBufferKind* = enum FlowLineBuffer, FlowLoopBuffer
  FlowBuffer* = ref object
    domElement*: kdom.Node
    initialSize*: int
    size*: int
    case kind*: FlowBufferKind:
    of FlowLineBuffer:
      position*: int
      firstLoopId*: int
      loopIds*: seq[int]
    of FlowLoopBuffer:
      loopId*: int
      firstIteration*: int
      iterations*: seq[int]

  FlowLineContainerStyleProps* = ref object
    left*: int
    width*: int
    height*: int

  FlowLine* = ref object
    startBuffer*: FlowBuffer
    endBuffer*: FlowBuffer
    firstLoopId*: int
    firstIteration*: int
    number*:  int
    baseOffsetleft*: int
    offsetLeft*: float
    totalLineWidth*: int
    indentationsCount*: int
    variablesPositions*: JsAssoc[cstring, int]
    sortedVariables*: JsAssoc[cstring, FlowValueText]
    decorationsIds*: seq[cstring]
    decorationsDoms*: JsAssoc[cstring, kdom.Node]
    stepLoopCells*: JsAssoc[int, JsAssoc[int, kdom.Node]]
    loopContainers*: JsAssoc[int, kdom.Node]
    iterationContainers*: JsAssoc[int, kdom.Node]
    mainLoopContainer*: kdom.Node
    loopIds*: seq[int]
    activeLoopIteration*: tuple[loopIndex: int, iteration: int]
    activeIterationPosition*: float
    sliderDom*: kdom.Node
    sliderPosition*: tuple[loopIndex: int, iteration: int]
    sliderPositions*: seq[int]
    contentWidget*: kdom.Node
    legendDom*: kdom.Node
    loopStepCounts*: JsAssoc[int, seq[int]]

  FlowWindowRef* = ref FlowLayoutWindow
    ## A flow window held by reference, so the component and its readers share
    ## one decoded window instead of copying it.

  FlowLoop* = ref object
    flowDom*: kdom.Node
    flowZones*: MultilineZone
    sliderDom*: kdom.Node
    loopStep*: FlowLayoutStep

  FlowComponent* = ref object of Component
    bufferMaxOffsetInPx*: int
    distanceBetweenValues*: int
    distanceToSource*: int
    editor*: EditorService
    editorUI*: EditorViewComponent
    focusedLine*: int
    flow*: FlowWindowRef
      ## The flow window this component draws: the session `FlowVM`'s decoded
      ## window for this editor's view (`flow_layout.FlowLayoutWindow`).
    ## Set when `EditorViewComponent.loadFlow` replaces this component with a
    ## newer one for the same editor.  A superseded component still owns the
    ## loop-control DOM the user can see and click until the replacement has
    ## rendered, so it is not torn down — but it must stop *repainting*: its
    ## deferred redraw/render timers were scheduled against the previous
    ## debugger position and would otherwise rebuild the flow view zones (and
    ## the loop counter inside them) from a stale location, on top of the ones
    ## the live component is about to create.  See `ui/flow.nim::flowIsLive`.
    superseded*: bool
    handoffFlow*: FlowComponent
      ## Previous `FlowComponent` whose Monaco view zones are still alive in
      ## the editor and must be removed after the replacement has rendered.
      ## `loadFlow` stores the outgoing component here so `onUpdatedFlow` can
      ## call `resetFlow` on it only after the new DOM is fully constructed —
      ## giving zero blank time compared with clearing eagerly before the load.
    widgetScope*: int
      ## This component's own namespace in the Monaco content-widget ids it
      ## registers (`ui/flow.nim::widgetIdScope`), so it never shares an id
      ## with the component it replaces — or the one replacing it — while
      ## both are alive. `0` until the first widget is registered.
    flowLines*: JsAssoc[int, FlowLine]
    flowViewWidth*: int
    flowLoops*: JsAssoc[int, FlowLoop]
    lineHeight*: int
    fontSize*: int
    shouldRecalcFlow*: bool
    flowDom*: JsAssoc[int, kdom.Node]
    activeStep*: FlowLayoutStep
    groups*: seq[Group]
    inlineDecorations*: JsAssoc[int, InlineDecorations]
    inlineValueWidth*: int
    key*: cstring
    lastSliderUpdateTimeInMs*: int64
    pendingRenderTimerId*: int
      ## Timer ID of the debounced loop-iteration render scheduled by
      ## ``scheduleActiveLoopIterationValueRender``. -1 when no timer is
      ## pending. Stored so each new schedule can cancel the previous one and
      ## prevent cascading re-renders during fast slider drags.
    lineGroups*: JsAssoc[int, Group]
    lineWidgets*: JsAssoc[int, js]
    loopColumnMinWidth*: int
    loopLineSteps*: JsAssoc[int, int]
    severalLoopLines*: seq[int]
      ## `flow_layout.linesOfSeveralLoops` of `severalLoopLinesOf`.
    severalLoopLinesOf*: FlowWindowRef
    loopStates*: JsAssoc[int, LoopState]
    maxLoopActiveIterationOffset*: float
    maxFlowLineWidth*: int
    multilineValuesDoms*: JsAssoc[int, JsAssoc[cstring, kdom.Node]]
    multilineWidgets*: JsAssoc[int, JsAssoc[cstring, js]]
    multilineZones*: JsAssoc[int, MultilineZone]
    mutationObserver*: MutationObserver
    reloadGate*: FlowReloadGate
      ## Bounds the `.view-lines` watcher's re-renders (`ui/flow_reload_gate`).
    renderTargets*: seq[int]
      ## The step counts the last `renderFlowLines` tried to give a node: the
      ## watcher counts only these as missing.
    pixelsPerSymbol*: int
    recalculate*: bool
    selected*: bool
    selectedLine*: int
    selectedLineInGroup*: int
    selectedGroup*: Group
    selectedIndex*: int
    selectedStepCount*: int
    service*: FlowService
    shrinkedLoopColumnMinWidth*: int
    status*: FlowUpdateState
      ## The last adopted window's state: `FlowFinished` once the engine has
      ## finished computing it (`adoptWindows`).
    statusDom*: kdom.Node
    statusWidget*: js
    stepNodes*: JsAssoc[int, kdom.Node]
    tab*: TabInfo
    valueMode*: ValueMode
    viewZones*: JsAssoc[int, int]
    loopViewZones*: JsAssoc[int, int]
    width*: int
    maxWidth*: int
    tooltipId*: cstring
    modalValueComponent*: JsAssoc[cstring, ValueComponent]
    tippyElement*: JsObject
    leftPos*: cstring
    lastScrollFireTime*: float
      ## When the last value jump was asked for, in milliseconds since the
      ## epoch (`jslib.dateNowMs`, a JS Number). Not an `int64`: that is a
      ## BigInt on the JS backend, and adding the JS Number a clock returns to
      ## one throws (`flow.afterJump`).
    position*: int
    # codeID*: int64



  XTermBufferNamespace* = ref object
    normal*: XTermBuffer

  XTermBuffer* = ref object
    cursorY*: int
    length*: int
    viewportY*: int

  XtermJsLib* = ref object
    Terminal*: Terminal

  TerminalIEvent* = ref object
    key*: cstring
    domEvent*: dom.KeyboardEvent
    cols*: int
    rows*: int

  TerminalDimensions* = ref object
    rows*: int
    cols*: int

  RenderEvent* = ref object
    start*: int
    `end`*: int

  TerminalAddon* = ref object of RootObj

  XtermFitAddon* = ref object of TerminalAddon

  XtermFitAddonLib* = ref object
    FitAddon*: XtermFitAddon

  ShellBuffer* = ref object
    viewportY*: int

  ShellTheme* = ref object
    background*: cstring
    foreground*: cstring

  TerminalOptions* = ref object
    theme*: ShellTheme

  Terminal* {.importc.} = ref object
    allowProposedApi*: bool
    buffer*: XTermBufferNamespace
    cols*: int
    lineHeight*: int
    prompt*: proc(): void
    rendererType*: cstring
    rows*: int
    write*: proc(data: cstring): void
    options*: TerminalOptions
    theme*: ShellTheme

  ShellComponent* = ref object of Component
    initialized*: bool
    lineHeight*: int
    shell*: Terminal
    gutterDom*: kdom.Node
    events*: JsAssoc[int, JsAssoc[int, SessionEvent]]
    eventContainers*: JsAssoc[int, kdom.Node]
    eventsDoms*: JsAssoc[int, kdom.Node]
    progressOffset*: int
    rowIsClicked*: bool
    clickedRow*: int
    buffer*: ShellBuffer
    themes*: JsAssoc[cstring, ShellTheme]

  RecordStatusKind* = enum RecordInit, InProgress, RecordError, RecordSuccess
  RecordStatus* = ref object
    kind*: RecordStatusKind
    errorMessage*: cstring

  NewDownloadRecord* = ref object
    args*: seq[cstring]
    status*: RecordStatus

  NewTraceRecord* = ref object
    kit*: cstring
    executable*: cstring
    args*: seq[cstring]
    workDir*: cstring
    runInTerminal*: bool
    breakAtMain*: bool
    debugInfo*: cstring
    recent*: cstring
    status*: RecordStatus
    pid*: cstring
    outputFolder*: cstring
    defaultOutputFolder*: bool
    languageHint*: cstring
    targetKind*: cstring
    recordBackend*: cstring
    formValidator*: RecordScreenFormValidator

  RecordScreenFormValidator* = ref object
    validExecutable*: bool
    invalidExecutableMessage*: cstring
    validWorkDir*: bool
    invalidWorkDirMessage*: cstring
    validOutputFolder*: bool
    invalidOutputFolderMessage*: cstring
    requiredFields*: JsAssoc[cstring, bool]


  WelcomeScreenOption* = ref object
    name*: cstring
    command*: proc: void
    hovered*: bool
    inactive*: bool # grayed out by default (lower opacity)

  MessageKind* = enum UploadError, DeleteError, ResetMessage

  WelcomeScreenComponent* = ref object of Component
    options*: seq[WelcomeScreenOption]
    welcomeScreen*: bool
    newRecordScreen*: bool
    openOnlineTrace*: bool
    newRecord*: NewTraceRecord
    newDownload*: NewDownloadRecord
    loading*: bool
      ## Copy of the welcome ViewModel's ``loading`` after each load event,
      ## for scripted observers. The ViewModel owns the overlay; nothing in
      ## the renderer decides from this field.
    loadError*: cstring
    recentTracesScroll*: int
    recentFoldersScroll*: int
    copyMessageActive*: JsAssoc[int, bool]
    infoMessageActive*: JsAssoc[int, bool]
    errorMessageActive*: JsAssoc[int, MessageKind]
    # M-REC-2: keyed by UUIDv7 recording-id string.
    isUploading*: JsAssoc[cstring, bool]
    showTraceSharing*: bool

  ReplComponent* = ref object of Component
    history*: seq[DebugInteraction]
    service*: DebuggerService

  ValueMode* = enum BeforeAndAfterValueMode, BeforeValueMode, AfterValueMode

  MultilineZone* = ref object
    dom* : kdom.Node
    expanded*: bool
    zoneID*: int
    variables*: JsAssoc[cstring, bool]

  InlineZone* = ref object
    line*: int
    column*: int
    length*: int

  InlineDecorations* = ref object
    # expanded*: bool
    # variables*: JsAssoc[cstring, InlineDecoration]
    identifiers*: seq[cstring]

  InlineDecoration* = ref object
    expanded*: bool
    decoration*: DeltaDecoration

  BuildComponent* = ref object of Component
    build*: Build
    builds*: seq[Build]
    expanded*: bool
    service*: DebuggerService

  ProblemFilter* = enum
    ## Which problems to show in the Problems panel.
    FilterAll,
    FilterErrors,
    FilterWarnings

  ErrorsComponent* = ref object of Component
    errors*: seq[(Location, cstring)]
    expanded*: bool
    service*: DebuggerService
    filter*: ProblemFilter   ## Active severity filter
    groupByFile*: bool       ## Whether to group problems by file path

  SearchResultsComponent* = ref object of Component
    query*: cstring
    includePattern*: cstring
    excludePattern*: cstring
    findQuery*: cstring
    results*: seq[SearchResult]
    active*: bool
    service*: SearchService

  CommandPaletteMode* = enum
    CommandPaletteNormal

  CommandPaletteComponent* = ref object of Component
    active*:  bool
    mode*: CommandPaletteMode
    query*: SearchQuery
    prevCommandValue*: cstring
    queries*: seq[string]
    activeCommandName*: cstring
    selected*: int
    keyNavigation*: bool
    interpreter*: CommandInterpreter
    results*: seq[CommandPanelResult]
    inputField*: dom.Node
    inputValue*: cstring
    inputPlaceholder*: cstring
    inAgentMode*: bool
    agent*: AgentActivityComponent

  NoSourceComponent* = ref object of Component
    message*: cstring
    instructions*: Instructions

  MenuComponent* = ref object of Component
    ## PLAT-48: the desktop's RENDERER of the program menu. Whether the menu
    ## is open, the entered folder path, the highlighted item, whether the
    ## highlight came from the keyboard and the menu's search all live in
    ## `vm` (`viewmodel/viewmodels/menu_vm.MenuVM`) — the same model the
    ## terminal and GPUI menus draw — and nowhere here. What stays here is
    ## the DOM's: measured widths and offsets, the DOM element to refocus.
    vm*: MenuVM
    activeDomElement*: dom.Node
    elements*: MenuData
    activePathWidths*: JsAssoc[int, int]
    activePathOffsets*: JsAssoc[int, int]
    prepared*: seq[js]
    nameMap*: JsAssoc[cstring, ClientAction]
    service*: EditorService
    iconWidth*: int
    mainMenuWidth*: int
    folderArrowCharWidth*: int
    search*: bool
    skipNextBlur*: bool
    focusByMouse*: bool

  TestResultsComponent* = ref object of Component
    ## NS9's Test Results pane. Stateless: everything it draws lives in
    ## `viewmodel/viewmodels/test_results_vm.TestResultsVM`, which is where a
    ## pane built today keeps its state. The component exists so the pane is
    ## constructed, registered and found the way every other CodeTracer pane
    ## is — through `makeComponent` and `componentMapping` — rather than being
    ## a div someone mounted into a GoldenLayout container.
    discard

  CIComponent* = ref object of Component
    ## CodeTracer CI narrow-sidebar pane (`Content.CI`). Stateless: all state
    ## lives in `viewmodel/viewmodels/ci_panel_vm.CiPanelVM`.
    discard

  CiLogTabComponent* = ref object of Component
    ## Read-only virtual-file CI log tab (`Content.CiLog`) opened in the main
    ## editor area (`ct-ci://run/<id>/log`, `ct-ci://run/<id>/process/<pid>/log`).
    logUri*: cstring
    logTitle*: cstring

  PointListComponent* = ref object of Component
    ## PLAT-40's Point List pane. Stateless: it draws
    ## `viewmodel/viewmodels/point_list_vm.PointListVM`, the ViewModel
    ## session's point list; see `ui/point_list.nim`.
    discard

  ConstraintsComponent* = ref object of Component
    ## NS9's Constraints pane. Stateless for the same reason; see
    ## `viewmodel/viewmodels/constraints_vm.ConstraintsVM`.
    discard

  SequenceDiagramComponent* = ref object of Component
    ## Strictly backend-windowed multi-process Sequence Diagram pane; see
    ## `viewmodel/viewmodels/sequence_diagram_vm.SequenceDiagramVM`.
    discard

  ExtensionsPageComponent* = ref object of Component
    ## Extensions Marketplace virtual page tab (`ct-virtual://extensions`);
    ## see `viewmodel/viewmodels/extensions_page_vm.ExtensionsPageVM`.
  NotificationsComponent* = ref object of Component
    ## The notification history sidebar pane (`Content.Notifications`). It
    ## holds no state: the notices are the status component's, which draws
    ## them into the pane's container (`ui/status.renderNotificationPanes`).
    discard

  TraceLogComponent* = ref object of Component
    table*: DataTableComponent
    renderedLength*: int
    service*: TraceService
    resizeObserver*: ResizeObserver
    traceSessionID*: int
    traceUpdateID*:  int

  MenuData* = ref object
    node*:    MenuNode


  MenuNodeOS* = enum
    MenuNodeOSAny       = 0,
    MenuNodeOSMacOS     = 1 shl 0,
    MenuNodeOSNonMacOS  = 1 shl 1,
    MenuNodeOSHost      = 1 shl 2,
    MenuNodeOSNonHost   = 1 shl 3,
    MenuNodeOSMax       = ord(MenuNodeOSMacOS) or ord(MenuNodeOSNonMacOS) or ord(MenuNodeOSHost) or ord(MenuNodeOSNonHost)

  MenuNodeKind* = enum MenuFolder, MenuElement

  MenuNode* = ref object
    name*:                  cstring
    action*:                ClientAction
    actionData*:            JsObject  # Optional data passed to action handler
    enabled*:               bool
    kind*:                  MenuNodeKind
    elements*:              seq[MenuNode]
    isBeforeNextSubGroup*:  bool
    menuOs*:                int
    role*:                  cstring
    mnemonic*:              char
      ## A top-level folder's access key (`menu_vm.MenuItem.mnemonic`),
      ## `'\0'` for none.
    checkable*:             bool
      ## A toggle item (`menu_vm.toggleItem`): drawn with a check column.
    checked*:               bool
      ## Its state, kept current by the state it toggles (View > Word Wrap:
      ## `ui/word_wrap.activeWraps`).

  StatusComponent* = ref object of Component
    build*: BuildComponent
    errors*: ErrorsComponent
    notifications*: seq[Notification]
    maxNotificationsCount*: int
    showNotifications*: bool
    activeNotificationDuration*: int
    activeNotificationsHovered*: bool
    searchResults*: SearchResultsComponent
    versionControlBranch*: cstring
    service*: DebuggerService
    flowMenuIsOpen*: bool
    showBugReport*: bool
    copyMessageActive*: bool
    completeMoveId*: int
    stopSignal*: RRGDBStopSignal
    state*: StatusState
    editorCursorLine*: int  ## 1-indexed cursor line in the active Monaco editor; 0 = unknown
    editorCursorCol*: int   ## 1-indexed cursor column; 0 = unknown

  TerminalEvent* = ref object
    text*: cstring
    eventIndex*: int

  TerminalOutputComponent* = ref object of Component
    cachedLines*: JsAssoc[int, seq[TerminalEvent]]
    cachedEvents*: seq[ProgramEvent]
    lineEventIndices*: JsAssoc[int, int]
    service*:     EventLogService
    renderedEventIndex*: int
    currentLine*:    int
    initialUpdate*:  bool

  LayoutSizes* = ref object
    normalSize*: float
    filesystemSize*: float
    lowLevelCodeSize*: float
    editorSize*: float
    othersSize*: float
    startSize*: bool

  ComponentConcept* = concept a
    a.restart() is void

  Services* = ref object
    eventLog*:      EventLogService
    calltrace*:     CalltraceService
    trace*:         TraceService
    tab*:           TabService
    debugger*:      DebuggerService
    history*:       HistoryService
    editor*:        EditorService
    flow*:          FlowService
    search*:        SearchService
    shell*:         ShellService

  EditModeHiddenPanel* = object
    content*: Content
    id*: int
    parent*: GoldenContentItem
    index*: int
    config*: GoldenLayoutResolvedConfig

  Components* = ref object
    welcomeScreen*:  WelcomeScreenComponent
    editors*:        JsAssoc[cstring, EditorViewComponent] # ast! ir kind etc
    status*:         StatusComponent
    searchResults*:  SearchResultsComponent
    menu*:           MenuComponent
    activeAgentSessionId*: cstring
    commandPalette*: CommandPaletteComponent
    idMap*:          JsAssoc[cstring, int] # inside editor => traces, flows
    lastRedraw*:     int64
    componentMapping*:  array[Content, JsAssoc[int, Component]]
    layoutConfig*:   GoldenLayoutConfigClass
    contentItemConfig*: GoldenLayoutItemConfigClass
    resolvedConfig*: GoldenLayoutResolvedConfig
    editorAreaPercent*: int
      ## How wide the editor's own container should be, as a percentage of the
      ## top-level row, or `0` for "the layout has no opinion — let
      ## GoldenLayout distribute".
      ##
      ## Written once per session load from the layout config AS SENT (see
      ## `index/layout_config_repair.unclaimedTopLevelPercent` for why it
      ## cannot be read later) and consumed by `utils.openNewLayoutContainer`,
      ## which is the only place an editor container is ever created.
    modeLayouts*:    ModeLayouts
      ## ONE ARRANGEMENT PER MODE, addressed by the mode.
      ##
      ## This replaces `savedLayoutBeforeEdit` and `lastUsedEditLayout` — two
      ## single slots, one filled on the way out of each mode and consumed on
      ## the way back — which is the exact shape
      ## `GUI/Layout-And-Navigation/Mode-Transitions.md` §6 predicts will be
      ## "correct for one round trip, and thereafter holding either nothing or
      ## the wrong mode's arrangement". It was: `switchToDebug`'s restore arm
      ## had been disabled with a comment recording that enabling it degraded
      ## the workspace over three round trips.
      ##
      ## An ARRAY over `LayoutMode` rather than two fields, so that the mode is
      ## the address rather than something a call site has to remember to
      ## match, and so a member added to `LayoutMode` gets a cell rather than
      ## silently sharing another mode's. `ui/mode_layouts.nim` owns every read
      ## and write; see its header for the store behind it.
      ##
      ## The type CHANGED rather than the field being renamed, deliberately: a
      ## rename would have preserved every existing binding and left the old
      ## single-slot reasoning in place at sites that still compiled.
    layoutBeforeAuxiliaryClose*: GoldenLayoutResolvedConfig
      ## The layout as it stood before `closeAuxiliaryPanels` removed the
      ## replay-only panels, so `reopenAuxiliaryPanels` can put them back in
      ## one restore instead of one `openLayoutTab` per panel.
      ##
      ## THIS USED TO BE `savedLayoutBeforeEdit`, WHICH THE MODE SWITCH ALSO
      ## USED, and the sharing is the defect that disabled the switch's restore
      ## arm. Two unrelated jobs wrote one field: the auxiliary-panel close
      ## (a read-only transition, which can happen without a mode change) and
      ## the Debug → Edit snapshot (a mode transition). Whichever ran last won,
      ## so `switchToDebug` could be handed a layout that
      ## `closeAuxiliaryPanels` had saved mid-teardown — which is exactly what
      ## the comment at that call site recorded when it measured trip 2's Run
      ## restoring "a `savedLayoutBeforeEdit` that had lost the Files and VCS
      ## tabs", and trip 3 failing to reach the debugger at all.
      ##
      ## The mode's own arrangement now lives in `modeLayouts`, addressed by
      ## the mode. This field keeps ONLY the auxiliary-close job, which is
      ## why it is named for it.
    editModeLayout*: GoldenLayoutResolvedConfig         # NEW - persistent edit layout
    layout*:         GoldenLayout
    nativeDock*:     RootRef
      ## The native layout renderer's state (`ui/native_dock.NativeDock`)
      ## when `layoutRenderer: native` drew this window's layout; nil under
      ## GoldenLayout. A `RootRef` because `native_dock` imports this module.
    mode*:           LayoutMode
    readOnly*:       bool
    # not the same: we might want DebugMode layout with readonly off soon
    # or readonly editor to browse
    layoutSizes*:    LayoutSizes
    activeFocus*:    Component
    fontSize*:       int
    codeFontFamily*: cstring
      ## The face for code surfaces, when the user has chosen one.  Empty means
      ## "use the default" — read it through `codeFontFamily()` in utils.nim
      ## rather than directly, so the fallback lives in one place.
    monacoEditors*:  seq[MonacoEditor]
    traceMonacoEditors*: seq[MonacoEditor]
    hasLowLevelTabs*: bool
    editorPanels*:    array[EditorView, GoldenContentItem]
    activeEditorPanel*: GoldenContentItem
    openViewOnCompleteMove*: array[EditorView, bool]
    openComponentIds*:        array[Content, seq[int]]
    saveLayout*:     bool
    layoutResetPending*: bool
      ## PLAT-45. Set by View > Reset Layout between asking the index process
      ## to delete the saved layout files and applying the shared default it
      ## sends back (in place — the window is not reloaded). While it
      ## is set NOTHING persists the layout — neither the `stateChanged`
      ## write-through nor the `beforeunload` snapshot — or the arrangement
      ## being reset would be written straight back into the file the reset
      ## just deleted.
    isReparenting*:  bool
    isLoadingLayout*: bool
      ## Set while GoldenLayout is being handed a WHOLE new layout, so the
      ## `itemDestroyed` handler can tell a wholesale swap from the user
      ## closing a tab. See `ui/layout.swapLayout`.
    menuNode*: MenuNode
    launchConfigs*: seq[FrontendLaunchConfig]
    pageLoaded*: bool
    initEventReceived*: bool
    focusHistory*: seq[JsObject]
    editModeHiddenPanels*: seq[EditModeHiddenPanel]


  ClientActionHandler* = proc(actionData: JsObject): void {.nimcall.}

  RestartKind* = enum
    NoRestart,
    RestartNewTrace,
    RestartSubsystem,
    RestartRerecord

  # Multi-replay-window architecture (M0): a distinct integer identifying a
  # replay session so that callers cannot accidentally mix up plain ints with
  # session identifiers.
  ReplaySessionId* = distinct int

  # Multi-replay-window architecture (M0): holds all per-replay state.
  # During the incremental migration (M1-M6) the corresponding fields in
  # Data will be forwarded here via templates so that existing code keeps
  # compiling without changes.
  PendingTabAnswer* = object
    ## One answer queued for a hidden tab (`ReplaySession.pendingTabAnswers`):
    ## the IPC message it is and its handler applied to it. An object, not a
    ## tuple, so its fields keep their names in the JS a test reads.
    message*: cstring
    deliver*: proc()

  ReplaySession* = ref object
    id*:              ReplaySessionId
    trace*:           Trace
    dapApi*:          DapApi
    services*:        Services
    viewsApi*:        MediatorWithSubscribers
    ui*:              Components
    connection*:      ConnectionState
    status*:          StatusState
    startOptions*:    StartOptions
    network*:         Network
    asyncSendCache*:  JsAssoc[cstring, JsAssoc[cstring, Future[JsObject]]]
    pointList*:       PointListData
    minRRTicks*:      int
    maxRRTicks*:      int
    # Backend Manager replay ID for this session.  Set when the main
    # process sends ``dap-replay-selected`` with the assigned replayId.
    # Used to stop the correct replay when the session is closed.
    replayId*:          int
    # True while this session is driven by a live debugger launch.  The generic
    # DAP-initialized middleware must not also launch the trace folder as a
    # replay while this is set.
    liveDebugSession*:  bool
    # M11: saved GL layout config for tab switching (destroy/recreate approach).
    savedLayoutConfig*: GoldenLayoutResolvedConfig
    # Nim-to-C sourcemap for ViewTargetSource (S3).
    sourcemap*: FrontendSourcemap
    # The generated C of a `ct record` Nim recording and its Source Map v3
    # files, on disk in `<trace>/nimcache/` (`index/nim_sourcemap_paths`):
    # where View Generated C Source reads what the replay does not serve
    # (`ui/generated_code`, Generated-Code-Listing §13.4).
    nimcacheFiles*: seq[cstring]
    # S6: Whether a macro sourcemap was found for this trace.
    # The actual macro expansion resolution happens in the backend;
    # this flag lets the frontend know that ALT+E expansion is available.
    hasMacroSourcemap*: bool
    # MCR visual replay capability advertised for this session. M1 only
    # controls layout/panel availability; M2 will populate player lifecycle.
    visualReplayAvailable*: bool
    visualReplayPlayerUrl*: cstring
    visualReplayPlayerError*: cstring
    # THE SESSION'S OWN VIEWMODELS — its `SessionViewModel` and the
    # `DebuggerSession` (or `ct host` mirror) that built it, plus the
    # per-tab panes' ViewModels the session layer does not hold
    # (Multi-Window-Tab-Management.md §Tab Behavior rule 1: each tab is an
    # independent session; Shared-DOM-Front-Ends.md D7: one VM set per
    # session). A `ui/session_viewmodels.SessionViewModels`, which this module
    # cannot name: the ViewModel layer is built over the types declared here.
    # Read and written only through `ui/session_viewmodels.nim`. Nil until the
    # session first gets a trace, an edit session or a dataset review
    # (`ui_js.onTraceLoaded`, `ui_js.onNoTrace`, `ui_js.onStartDeepReview`),
    # or is first asked for a per-tab pane ViewModel.
    viewModels*: RootRef
    # THE ANSWERS THAT ARRIVED FOR THIS TAB WHILE ANOTHER WAS ON SCREEN, in
    # arrival order. An answer from the main process names the tab that asked
    # (`index/tab_answers.nim`); its handler writes through `Data`'s
    # active-session forwarding and draws the window's chrome, so it runs
    # when its tab is the one shown: at once if it is, else from here, when
    # the tab is next shown (`ui/tab_answer_routing.deliverTabAnswer`,
    # `switchSession`). Dropped with the tab when it closes.
    pendingTabAnswers*: seq[PendingTabAnswer]
    # Same-workspace trace sub-tab metadata (Multi-Window-Tab-Management.md
    # §"Same-workspace trace sub-tabs and calm in-place loading").
    # `parentSessionId < 0` marks a top-level workspace tab; `>= 0` attaches
    # this session as a numbered sub-tab of that workspace root session.
    parentSessionId*: int
    subTabKind*: cstring
    subTabLabel*: cstring
    subTabState*: cstring
    subTabError*: cstring
    calmSubTabLoad*: bool
    calmSubTabReadyScheduled*: bool
    onCalmSubTabMove*: proc(target: ReplaySession)
    pendingCalmReplaySelection*: JsObject
    pendingCalmMoveState*: MoveState

  Data* = ref object
    redraw*:                proc: void
    ipc*:                   JsObject
    config*:                Config
    lastNoInfoMessage*:     cstring
    functions*:             Functions
    actions*: array[ClientAction, ClientActionHandler]
    contentActions*: array[ClientAction, array[Content, proc(data: Data): void]]
    recentProjects*:        seq[Project]
    recentTraces*:          seq[Trace]
    recentFolders*:         seq[RecentFolder]
    stylusTransactions*:    seq[StylusTransaction]
    breakpointMenu*:        JsAssoc[cstring, JsAssoc[int, BreakpointMenu]]

    # FrontendTestRunner, but i(alexander) don't want
    # to depend on the frontend test code here
    # so we use casting in ui_js.nim/similar for it
    testRunner*:            JsObject
    lastAgentPrompt*:       cstring

    save*:                  Save
    homedir*:               cstring
    lspStarted*:            bool
    lastRestartKind*:       RestartKind
    workspaceFolder*:       cstring  # The folder opened in edit mode (persists across mode switches)
    pendingReRecord*:       JsObject

    # True while `deliverTabAnswer` / `onTraceLoaded` temporarily binds
    # `activeSessionIndex` to a background-loading same-workspace sub-tab
    # so global window chrome (title, toolbar, welcome overlay) stays calm.
    backgroundPreparingSession*: bool

    # DeepReview data: populated when DeepReview mode is active.
    # Stored at the Data level because a review has no panel of its own —
    # the Editor, the VCS panel and the Agent Activity panel each read it
    # (DeepReview-GUI.md §7).  Set from data.startOptions.deepReview in
    # onStartDeepReview, or from a diff-associated trace / an agentic
    # session handoff (ui/vcs.startDeepReviewNavigation).
    deepReviewActive*:      bool
    deepReviewData*:        DeepReviewData
    deepReviewSelectedFileIndex*: int
      ## Index into ``deepReviewData.files`` of the review's currently
      ## selected file.  It describes the review rather than one panel —
      ## the VCS panel's Changed Files list and the Agent Activity panel's
      ## per-file coverage table are "two views of one selection"
      ## (DeepReview-GUI.md §2.1) — so it is stored next to the data it
      ## indexes.
    deepReviewSelectedTraceContextId*: int
      ## Id of the selected entry of ``deepReviewData.traceContexts``, shared
      ## the same way: the selector lives in the VCS panel header
      ## (DeepReview-GUI.md §2) but the selection describes the review, not
      ## one panel, so it is stored next to the data it indexes.  Zero means
      ## "not chosen yet"; the VCS panel resolves that to the first declared
      ## context, which the export contract says is the default.

    # Multi-replay-window architecture (M0): session management.
    # During the migration the first (and only) session mirrors the
    # fields above; later milestones will move the per-replay state
    # exclusively into ReplaySession.
    sessions*:              seq[ReplaySession]
    activeSessionIndex*:    int
    nextSessionId*:         int
      ## The id the window's next tab gets (`allocateSessionId`). Only grows:
      ## a tab's id is never one another tab of the window has held.


  # workaround for calling data ui_js functions: their impls are be defined there to be able to eventually use
  # services and components, but we need to call them sometimes in components/services
  Functions* = object
    toggleMode*:     proc(data: Data): void
    toggleReadOnly*: proc(data: Data): void
    update*:         proc(data: Data, build: bool): void
    switchToDebug*:    proc(data: Data): void
    switchToEdit*:     proc(data: Data): void
    focusEventLog*:    proc(data: Data): void
    focusCalltrace*:   proc(data: Data): void
    focusEditorView*:      proc(data: Data): void

  Network* = ref object
    futures*:               JsAssoc[cstring, JsAssoc[cstring, JsObject]] # easier to type, but they are futures of different types, we use type only in asyncSend?

  PointListData* = ref object
    init*: bool
    tracepointTable*: js
    lastTracepoint*: int
    # The desktop's tracepoints are rows of the tab's store
    # (`store.pointList.rows`, written by `ui/trace` through
    # `sdk/tracepoints`); this record keeps no copy of them (codetracer#886).
    redrawTracepoints*: bool

  ProblemSeverity* = enum
    ## Severity level for a parsed build problem.
    ProbError,
    ProbWarning,
    ProbInfo

  BuildProblem* = object
    ## A structured build problem extracted from build output.
    ## Used by the Problems panel (BP-M4) to display a filterable,
    ## clickable list of errors and warnings.
    severity*: ProblemSeverity
    path*: cstring          ## Source file path
    line*: int              ## 1-based line number
    col*: int               ## 1-based column number, or -1 when unknown
    message*: cstring       ## The diagnostic message text

  Build* = object
    output*: seq[(cstring, bool)]
    errors*: seq[(Location, cstring, cstring)]
    problems*: seq[BuildProblem]
    code*:   int
    running*: bool
    command*: cstring
    autoScroll*: bool       ## When true (default), build output scrolls to bottom on new lines.
    buildStartTime*: float  ## Timestamp (ms since epoch) when the build started; 0 when idle.

  BuildOutput* = object
    data*:    cstring

  BuildCommand* = object
    command*: cstring

  BuildCode* = object
    code*: int
    cancelled*: bool
      ## The user stopped it (`index/build_runner`).
    runner*: bool
      ## It came from the desktop's build runner (a task or a typed
      ## command), not the record-and-debug flow: the mode stays.

  OpenedTab* = object
    path*: cstring
    lang*: Lang

  SearchResult* = object
    text*:      cstring
    path*:      cstring
    line*:      int
    customFields*: seq[cstring]
    # names are in SearchSource

  SearchResultRow* = object
    ## One Find in Files row as the main process sends it
    ## (`index/ipc_utils.searchBatchToJs`).
    text*:      cstring
    path*:      cstring
    line*:      int
    matchStart*: int
    matchLength*: int

  SearchResultsBatch* = object
    ## `CODETRACER::search-results-updated`: one batch of the shared runner's
    ## rows for the search `id`; `done` on the last one, `note` saying why a
    ## search could read nothing.
    id*: int
    rows*: seq[SearchResultRow]
    done*: bool
    note*: cstring

  FlowConfigObjWrapper* = object
    enabled*: bool
    ui*: cstring
    realFlowUI*: FlowUI

  TraceSharingConfigObj* = object
    enabled*:             bool
    baseUrl*:             cstring
    getUploadUrlApi*:     cstring
    downloadApi*:         cstring
    deleteApi*:           cstring

  Config* = ref object
    # The config object is the schema for config yaml files
    # keep it in sync with common/config.nim definition
    theme*:                   cstring
    version*:                 cstring
    flow*:                    FlowConfigObjWrapper
    callArgs*:                bool
    history*:                 bool
    repl*:                    bool
    trace*:                   bool
    default*:                 cstring
    calltrace*:               bool
    layout*:                  cstring
    telemetry*:               bool
    test*:                    bool
    debug*:                   bool
    events*:                  bool
    bindings*:                InputShortcutMap
    shortcutMap*:             ShortcutMap
    defaultBuild*:            cstring
    showMinimap*:             bool
    traceSharing*:            TraceSharingConfigObj
    skipInstall*:             bool
    rrBackend*:               RRBackendConfig
    ## "tab" (default) or "window" — see common/config.nim for docs.
    newTracePolicy*:          cstring
    vcs*:                     VcsConfig
      ## The `vcs:` entry, or nil in a config file written before it existed.
      ## Read through `vcsFileClickOpensFullFile`.
    sharedEditor*:            bool
    layoutRenderer*:          cstring
      ## `layoutRenderer:` (see `common/config.nim`), read only through
      ## `ui/layout_renderer_flag`; undefined in a config written before it
      ## existed, which reads as GoldenLayout.
    agentHarbor*:             AgentHarborConfig
      ## `agentHarbor:` (Agentic-Coding-Integration.md §6.8); nil when the
      ## file has none. `index/config` applies `CODETRACER_AGENT_HARBOR_URL`
      ## and `CODETRACER_AGENT_HARBOR_API_KEY` over it.
      ## `sharedEditor:` (see `common/config.nim`): the editor pane draws the
      ## shared editing core, or Monaco when it is `false`. js-yaml leaves it
      ## undefined in a config written before it existed, which
      ## `shared_editor_flag` reads as the default (on); `index/config`
      ## applies `CODETRACER_SHARED_EDITOR` over it.
    window*:                  WindowConfig
      ## PLAT-69: the `window:` entry, as js-yaml read it. nil (undefined)
      ## in a config file written before the entry existed; its fields are
      ## whatever the user typed, so they are read defensively
      ## (`index/window.windowLaunchOf`) and validated by
      ## `common/window_policy`, never trusted as typed here.
    autoHide*:                AutoHideConfig
      ## Default sidebar strip mode. nil in a config written before this
      ## entry existed; read through layout.nim's `applyAutoHideConfigDefaults`.

  AgentHarborConfig* = ref object
    ## `agentHarbor:` (see `common/config.nim`), as js-yaml read it; nil in a
    ## config written before it existed. Read through `agentHarborSettings`.
    baseUrl*:   cstring
    apiKey*:    cstring
    agent*:     cstring
    agentArgs*: seq[cstring]
    model*:     cstring

  AutoHideConfig* = ref object
    ## `autoHide:` (see `common/config.nim`), as js-yaml read it. nil when
    ## the config file was written before this entry existed. Read through
    ## `autoHideConfigLeftMinimal` / `autoHideConfigRightMinimal`.
    leftMinimal*: bool
      ## Start the left sidebar collapsed to a thin line.
    rightMinimal*: bool
      ## Start the right sidebar collapsed to a thin line.

  VcsConfig* = ref object
    fileClickOpensFullFile*: bool
      ## VCS-Panel.md, "Configuration": a click on a file in the VCS panel
      ## opens the full file rather than the unified diff.

  WindowConfig* = ref object
    initial*: cstring
    width*: int
    height*: int

  RRBackendConfig* = ref object
    enabled*: bool
    path*: cstring

  BreakpointSave* = ref object of js
    # Serialized breakpoint
    line*:   int
    path*:   int

  Layout* = ref object
    # a wrapper
    # sys*: SysConfig

# --- Multi-replay-window helpers (M0) ---

proc `==`*(a, b: ReplaySessionId): bool {.borrow.}
proc `$`*(a: ReplaySessionId): string {.borrow.}

proc activeSession*(d: Data): ReplaySession =
  ## Returns the currently active replay session.
  ## During M0 there is exactly one session; multi-session support
  ## will be added in later milestones.
  d.sessions[d.activeSessionIndex]

# Forwarding templates for per-replay state (M1 migration).
# These delegate to activeSession so existing code works unchanged.
# TODO: Remove once all callers are migrated to use activeSession directly.

template trace*(d: Data): untyped = d.sessions[d.activeSessionIndex].trace
template `trace=`*(d: Data, v: Trace) = d.sessions[d.activeSessionIndex].trace = v

template minRRTicks*(d: Data): untyped = d.sessions[d.activeSessionIndex].minRRTicks
template `minRRTicks=`*(d: Data, v: int) = d.sessions[d.activeSessionIndex].minRRTicks = v

template maxRRTicks*(d: Data): untyped = d.sessions[d.activeSessionIndex].maxRRTicks
template `maxRRTicks=`*(d: Data, v: int) = d.sessions[d.activeSessionIndex].maxRRTicks = v

template status*(d: Data): untyped = d.sessions[d.activeSessionIndex].status
template `status=`*(d: Data, v: StatusState) = d.sessions[d.activeSessionIndex].status = v

template startOptions*(d: Data): untyped = d.sessions[d.activeSessionIndex].startOptions
template `startOptions=`*(d: Data, v: StartOptions) = d.sessions[d.activeSessionIndex].startOptions = v

# M2 migration: dapApi and asyncSendCache forwarding.
template dapApi*(d: Data): untyped = d.sessions[d.activeSessionIndex].dapApi
template `dapApi=`*(d: Data, v: DapApi) = d.sessions[d.activeSessionIndex].dapApi = v

proc sessionOwning*(d: Data; dapApi: DapApi): ReplaySession =
  ## The replay session whose `DapApi` is `dapApi`, or nil when no open
  ## session owns it.
  ##
  ## A handler registered on one session's `DapApi` runs for that session's
  ## events whichever tab is on screen (`event_helpers.deliverDapEvent` routes
  ## each event by the session it was tagged with), so it must act on this
  ## session's state, not on the `Data` forwarders above, which name the tab on
  ## screen.
  if dapApi.isNil:
    return nil
  for session in d.sessions:
    if not session.isNil and session.dapApi == dapApi:
      return session
  nil

template asyncSendCache*(d: Data): untyped = d.sessions[d.activeSessionIndex].asyncSendCache
template `asyncSendCache=`*(d: Data, v: auto) =
  d.sessions[d.activeSessionIndex].asyncSendCache = v

# M3 migration: services forwarding.
template services*(d: Data): untyped = d.sessions[d.activeSessionIndex].services
proc `services=`*(d: Data, v: Services) = d.sessions[d.activeSessionIndex].services = v

# M4 migration: viewsApi forwarding.
template viewsApi*(d: Data): untyped = d.sessions[d.activeSessionIndex].viewsApi
proc `viewsApi=`*(d: Data, v: MediatorWithSubscribers) = d.sessions[d.activeSessionIndex].viewsApi = v

# M5 migration: ui (Components) forwarding.
template ui*(d: Data): untyped = d.sessions[d.activeSessionIndex].ui
proc `ui=`*(d: Data, v: Components) = d.sessions[d.activeSessionIndex].ui = v

# M6 migration: connection, network, pointList forwarding.
template connection*(d: Data): untyped = d.sessions[d.activeSessionIndex].connection
proc `connection=`*(d: Data, v: ConnectionState) = d.sessions[d.activeSessionIndex].connection = v

template network*(d: Data): untyped = d.sessions[d.activeSessionIndex].network
proc `network=`*(d: Data, v: Network) = d.sessions[d.activeSessionIndex].network = v

template pointList*(d: Data): untyped = d.sessions[d.activeSessionIndex].pointList
proc `pointList=`*(d: Data, v: PointListData) = d.sessions[d.activeSessionIndex].pointList = v

# S3: sourcemap accessor for ViewTargetSource.
template sourcemap*(d: Data): untyped = d.sessions[d.activeSessionIndex].sourcemap
proc `sourcemap=`*(d: Data, v: FrontendSourcemap) = d.sessions[d.activeSessionIndex].sourcemap = v

proc newReplaySession*(id: ReplaySessionId): ReplaySession =
  ## Create a new, minimally-initialized ReplaySession.
  ## The caller is responsible for populating the heavyweight fields
  ## (dapApi, services, etc.) after construction.
  ReplaySession(id: id, replayId: -1, parentSessionId: -1)

proc allocateSessionId*(data: Data): int =
  ## The id of a new tab of this window: its `ReplaySession.id` and its
  ## `DapApi.sessionId`, one number.
  ##
  ## FROM A COUNTER THAT ONLY GROWS, never from the tabs open now. The id
  ## names the tab to the main process and in the renderer's per-tab tables
  ## (`event_helpers.sessionDapApi`, `tab_answer_routing.deliverTabAnswer`,
  ## `session_viewmodels.tabScopedKey`), all of which take it to be unique per
  ## window; an event or an answer still in flight for a closed tab must then
  ## reach no tab. Derived from the open tabs it was not: `data.sessions.len`
  ## gave the next tab the id of the third of three tabs once the middle one
  ## closed, and "one past the largest id in use" gave it the CLOSED tab's id
  ## once the last one closed (open 0 and 1, close 1, "+": 1 again) — codetracer-pm
  ## `issues/2026-10-23-a-tab-opened-after-closing-a-middle-tab-reuses-a-live-tabs-session-id.md`,
  ## `GUI/Multi-Window-Tab-Management.md` §Tab Behavior rule 8.
  ##
  ## The counter starts past the window's first tab (id 0, built with
  ## `data`). It is also kept past every id open, so a tab added without it
  ## (a test's hand-built tab) cannot be named twice either.
  result = max(data.nextSessionId, 1)
  for open in data.sessions:
    if not open.isNil:
      result = max(result, int(open.id) + 1)
      if not open.dapApi.isNil:
        result = max(result, open.dapApi.sessionId + 1)
  data.nextSessionId = result + 1

proc assignReplay*(session: ReplaySession; replayId: int) =
  ## `replayId` is the replay `session`'s tab talks to from now on — the id
  ## the Backend Manager answered `ct/start-replay` with for it
  ## (`dap-replay-selected` / `dap-live-session-selected`) — or, when
  ## negative, it has none (Stop, `ui/stop_command`).
  ##
  ## Kept on the session (what closing the tab stops) AND on its `DapApi`,
  ## which names it on every request it sends (`dap.dispatchCtRequest`) so the
  ## main process selects THIS replay for it. The tab's own id is not that
  ## replay: the Backend Manager numbers replays in the order it starts them
  ## and never reuses a number, so the two part after Stop and a new run, a
  ## refused start, or a "+" tab left on the Welcome Screen while a later tab
  ## loads (`GUI/Multi-Window-Tab-Management.md` §Tab Behavior rule 8).
  if session.isNil:
    return
  session.replayId = if replayId < 0: -1 else: replayId
  if not session.dapApi.isNil:
    session.dapApi.setReplay(replayId)

# --- end M0 helpers ---

when defined(ctRenderer):
  import
    std / jsconsole,
    .. / common / ct_event

  type
    LocalToViewsTransport* = ref object of Transport
      data*: Data

  proc newFlowUpdate*: FlowUpdate

  proc newLocalToViewsTransport(data: Data): LocalToViewsTransport =
    LocalToViewsTransport(data: data)

  proc setupSinglePageViewsApi*(name: cstring): MediatorWithSubscribers =
    # let transport = newLocalToViewsTransport(data)
    let x = Transport()
    newMediatorWithSubscribers(name, isRemote=true, singleSubscriber=false, transport=x)

  proc inheritSessionServiceCallbacks*(target, source: Services) =
    ## Copy module-level service callbacks (installed on `sessions[0]` when
    ## `services/*_service.nim` load) onto a newly created or switched session's
    ## services whenever its own callback slots are nil.
    if target.isNil or source.isNil:
      return
    if not target.debugger.isNil and not source.debugger.isNil and
       target.debugger.onCompleteMove.isNil:
      target.debugger.onCompleteMove = source.debugger.onCompleteMove
    if not target.editor.isNil and not source.editor.isNil:
      if target.editor.onCompleteMove.isNil:
        target.editor.onCompleteMove = source.editor.onCompleteMove
      if target.editor.onOpenedTab.isNil:
        target.editor.onOpenedTab = source.editor.onOpenedTab
      if target.editor.onExpansionResponse.isNil:
        target.editor.onExpansionResponse = source.editor.onExpansionResponse

  proc wireSessionServiceMoves*(data: Data; session: ReplaySession;
                                source: Services = nil) =
    ## Make `session`'s own legacy services follow `session`'s moves: its
    ## debugger service (location, frame, stop signal — what the status bar
    ## is seeded from and the debugger actions read) and, while its tab is the
    ## one on screen, its editor service (which opens the moved-to file in the
    ## layout on screen, so never in another tab's editor).
    ##
    ## EVERY TAB'S SESSION, not only the window's first (rule 1 of
    ## `GUI/Multi-Window-Tab-Management.md` §Tab Behavior: each tab is an
    ## independent session). The callbacks are installed by
    ## `services/*_service.nim` on the first session's services when those
    ## modules load; a tab opened later gets copies of them from `source` (the
    ## services of a session that has them, `session_switch.createNewSession`
    ## passes the tab it was opened from) with fallback to `sessions[0]`. They
    ## act on `self` — the service object they are called on — so a copy updates
    ## this tab's services.
    ##
    ## A move is routed to the `DapApi` of the session it was tagged for
    ## (`event_helpers.deliverDapEvent`), so this handler runs for `session`'s
    ## moves whichever tab is on screen.
    if session.isNil or session.dapApi.isNil:
      return
    if not session.services.isNil:
      if not source.isNil:
        inheritSessionServiceCallbacks(session.services, source)
      if data.sessions.len > 0 and not data.sessions[0].isNil and
         data.sessions[0] != session:
        inheritSessionServiceCallbacks(session.services, data.sessions[0].services)
    let sessionDapApi = session.dapApi
    sessionDapApi.on(CtCompleteMove, proc(kind: CtEventKind, value: MoveState) =
      # Guard against -1 sentinel: activeSessionIndex is -1 when no session
      # is active (a CtCompleteMove before the session is fully initialized).
      # Dropping the event is safe; the component path (register ->
      # api.subscribe) handles it independently.
      if data.activeSessionIndex >= 0:
        # The callbacks are installed by `services/*_service.nim` when they
        # load; a session whose services have none yet takes no service
        # update.
        let owner = data.sessionOwning(sessionDapApi)
        if owner.isNil or owner.services.isNil:
          return
        let debugger = owner.services.debugger
        if not debugger.isNil and not debugger.onCompleteMove.isNil:
          discard debugger.onCompleteMove(debugger, value)
        let editor = owner.services.editor
        if owner == data.sessions[data.activeSessionIndex] and
            not data.backgroundPreparingSession and
            not editor.isNil and not editor.onCompleteMove.isNil:
          discard editor.onCompleteMove(editor, value)
        elif owner.calmSubTabLoad:
          # Remember the initial stop so the editor opens/scrolls cleanly the
          # moment this background-prepared sub-tab becomes active.
          owner.pendingCalmMoveState = value)

  var data* = Data(
    lastAgentPrompt: "",
    breakpointMenu: JsAssoc[cstring, JsAssoc[int, BreakpointMenu]]{},
    sessions: @[],
    activeSessionIndex: 0,
    # The session built just below is tab 0; the next tab is 1.
    nextSessionId: 1)

  # Multi-replay-window (M0 + M1 + M2): create the initial (and currently only)
  # replay session.  Per-replay fields (trace, status, startOptions,
  # minRRTicks, maxRRTicks, dapApi, asyncSendCache) now live exclusively on
  # ReplaySession and are forwarded from Data via templates.  The session must
  # be added to data.sessions before any forwarding template is used.
  block:
    var session = newReplaySession(ReplaySessionId(0))
    session.dapApi = DapApi()
    session.viewsApi = setupSinglePageViewsApi(cstring"single-page-frontend-to-views")
    session.services = Services(
      eventLog: EventLogService(),
      debugger: DebuggerService(
        locals: @[],
        registerState: JsAssoc[cstring, cstring]{},
        valueHistory: JsAssoc[cstring, ValueHistory()]{},
        paths: @[],
        skipInternal: true,
        skipNoSource: false,
        historyIndex: 1),
      editor: EditorService(
        open: JsAssoc[cstring, TabInfo]{},
        loading: @[],
        completeMoveResponses: JsAssoc[cstring, MoveState]{},
        closedTabs: @[],
        saveHistoryTimeoutId: -1,
        switchTabHistoryLimit: 2000,
        expandedOpen: JsAssoc[cstring, TabInfo]{},
        cachedFiles: JsAssoc[cstring, TabInfo]{},
        sourceRevisionCache: JsAssoc[cstring, cstring]{},
        pendingDiskSourceByPath: JsAssoc[cstring, cstring]{},
        addedDiffId: @[],
        changedDiffId: @[],
        deletedDiffId: @[],
        index: 1),
      calltrace: CalltraceService(
        callstackCollapse: (name: cstring"", level: -1),
        callstackLimit: CALLSTACK_DEFAULT_LIMIT,
        calltraceJumps: @[cstring""],
        nonLocalJump: true,
        isCalltrace: true,
        loadingArgs: initJsSet[cstring]()),
      history: HistoryService(),
      flow: FlowService(),
      trace: TraceService(),
      search: SearchService(
        paths: JsAssoc[cstring, bool]{},
        pathsPrepared: @[],
        commandsPrepared: @[],
        functionsPrepared: @[],
        functionsInSourcemapPrepared: @[],
        pluginCommands: JsAssoc[cstring, SearchSource]{},
        activeCommandName: cstring"",
        selected: 0),
      shell: ShellService())
    session.ui = Components(
      focusHistory: @[],
      editModeHiddenPanels: @[],
      editModeLayout: nil,
    )
    session.connection = ConnectionState(
      connected: true,
      reason: ConnectionLossNone,
      detail: cstring""
    )
    session.network = Network(
      futures: JsAssoc[cstring, JsAssoc[cstring, JsObject]]{})
    session.pointList = PointListData()
    session.status = StatusState(
      lastDirection: DebForward,
      currentOperation: cstring"",
      currentHistoryOperation: cstring"",
      finished: false,
      stableBusy: true,
      historyBusy: false,
      traceBusy: false,
      hasStarted: false,
      lastAction: cstring"",
      operationCount: 0,
    )
    session.startOptions = StartOptions(
      loading: true,
      screen: true,
      inTest: false,
      record: false,
      edit: false,
      name: cstring"",
      frontendSocket: SocketAddressInfo(),
      backendSocket: SocketAddressInfo(),
      idleTimeoutMs: 10 * 60 * 1_000)
    session.maxRRTicks = 100_000 # TODO, not based on events which don't update? somehow record/send from record
    # TODO max for program, maybe min as well?
    data.sessions.add(session)

  console.log "data.dapApi"
  console.log data.dapApi

  console.log "data.viewsApi"
  console.log data.viewsApi

  wireSessionServiceMoves(data, data.sessions[0])

  # The macro expansion response (S6) is handed to the editor service by each
  # session's middleware (`middleware.setupMiddlewareApis`), on the `DapApi`
  # the answer arrives on.

  # Expose the global `data` object on `window` as a debugging aid in the
  # renderer / webview.  The VS Code central extension context
  # (`-d:ctInCentralExtensionContext`, used for ct_vscode.js) runs in a
  # Node.js extension host with no `window` global, so dereferencing it here
  # at module-init time throws `ReferenceError: window is not defined` and
  # aborts extension activation.  Skip the debug hook in that context.
  when not defined(ctInCentralExtensionContext):
    var domwindow {.importc: "window".}: JsObject
    domwindow.data = data
    # ---------------------------------------------------------------------
    # JS-accessible forwarding properties for the multi-replay templates.
    #
    # The Nim templates above (``services``, ``ui``, ``dapApi``, ``trace``,
    # ``status``, ``viewsApi``, ``startOptions``, ``connection``, ``network``,
    # ``pointList``, ``sourcemap``, ``minRRTicks``, ``maxRRTicks``,
    # ``asyncSendCache``) forward ``data.<field>`` to
    # ``data.sessions[data.activeSessionIndex].<field>``.  Nim templates are
    # substituted at compile time, so they only work for Nim call sites — the
    # generated JS Data object has no such property.
    #
    # Playwright e2e tests (``page.evaluate``) and other JS-side consumers
    # (diagnostics, the storybook host, third-party panels) routinely read
    # ``window.data.services``/``window.data.ui``/``window.data.activeSession``.
    # Without these getters those reads return ``undefined`` and tests silently
    # observe stale values (``rrTicks`` reads ``-1`` forever after a session
    # switch, ``data.ui.layout`` looks ``null``, etc.).
    #
    # Define an enumerable getter for every forwarded field plus a convenience
    # ``activeSession`` getter that returns the active ``ReplaySession``.  We
    # mirror only the fields that have a JS-side reader; updates from JS still
    # need to go through Nim accessors.
    {.emit: """
    (function(d) {
      if (!d || typeof Object.defineProperty !== "function") return;
      var currentProto = Object.getPrototypeOf(d);
      var target = Object.create(currentProto || null);
      if (typeof Object.setPrototypeOf === "function") {
        Object.setPrototypeOf(d, target);
      } else if ("__proto__" in d) {
        d.__proto__ = target;
      } else {
        target = d;
      }
      function defineForward(name) {
        if (Object.prototype.hasOwnProperty.call(d, name)) return;
        if (Object.prototype.hasOwnProperty.call(target, name)) return;
        Object.defineProperty(target, name, {
          configurable: true,
          enumerable: true,
          get: function() {
            var sessions = this.sessions;
            if (!sessions) return undefined;
            var idx = this.activeSessionIndex | 0;
            if (idx < 0 || idx >= sessions.length) return undefined;
            return sessions[idx][name];
          },
          set: function(value) {
            var sessions = this.sessions;
            if (!sessions) return;
            var idx = this.activeSessionIndex | 0;
            if (idx < 0 || idx >= sessions.length) return;
            sessions[idx][name] = value;
          }
        });
      }
      [
        "trace", "minRRTicks", "maxRRTicks", "status", "startOptions",
        "dapApi", "asyncSendCache", "services", "viewsApi", "ui",
        "connection", "network", "pointList", "sourcemap"
      ].forEach(defineForward);
      if (!Object.prototype.hasOwnProperty.call(d, "activeSession")) {
        if (Object.prototype.hasOwnProperty.call(target, "activeSession")) return;
        Object.defineProperty(target, "activeSession", {
          configurable: true,
          enumerable: true,
          get: function() {
            var sessions = this.sessions;
            if (!sessions) return undefined;
            var idx = this.activeSessionIndex | 0;
            if (idx < 0 || idx >= sessions.length) return undefined;
            return sessions[idx];
          },
          set: function(value) {
            var sessions = this.sessions;
            if (!sessions) return;
            var idx = this.activeSessionIndex | 0;
            if (idx < 0 || idx >= sessions.length) return;
            sessions[idx] = value;
          }
        });
      }
    })(`data`);
    """.}

  method register*(self: Component, api: MediatorWithSubscribers) {.base.} =
    self.api = api

  method unregister*(self: Component) {.base.} =
    ## Counterpart of ``register`` — detach a destroyed component from the
    ## event bus.
    ##
    ## ``register`` subscribes the component's handlers on a private mediator
    ## created by ``setupLocalViewToMiddlewareApi``; that mediator in turn
    ## registers itself as a subscriber of ``data.viewsApi``.  Neither side
    ## used to have a removal path, so every panel that was closed and
    ## reopened (``closeLayoutTab``), every layout reset
    ## (``renderer.resetLayoutState``) and every closed session left its
    ## handlers subscribed for the lifetime of the page.  A single emit was
    ## then delivered once per dead component as well as to the live one —
    ## the "Add to Scratchpad adds the value N times" symptom (#612).
    ##
    ## ``api`` is cleared so a component object that is later re-registered
    ## (``registerComponent`` skips components that already carry an ``api``)
    ## gets a fresh mediator instead of the silenced one.
    if not self.api.isNil:
      self.api.unsubscribeAll()
      self.api = nil

  # === LocalViewSubscriber:

  type
    LocalViewSubscriber* = ref object of Subscriber
      # viewApi*: MediatorWithSubscribers
      viewTransport*: Transport

  const logging* = true # TODO: maybe reuse/use a dynamic log level mechanism

  method emitRaw*(l: LocalViewSubscriber, kind: CtEventKind, value: JsObject, subscriber: Subscriber) =
    if logging: console.log cstring"webview subscriber emitRaw: ", cstring($kind), cstring" ", value
    l.viewTransport.internalRawReceive(CtRawEvent(kind: kind, value: value).toJs, subscriber)

  proc newLocalViewSubscriber(viewTransport: Transport): LocalViewSubscriber =
    LocalViewSubscriber(viewTransport: viewTransport)

  # === end


  # LocalViewToMiddlewareTransport:

  type
    LocalViewToMiddlewareTransport* = ref object of Transport
      # component*: JsObject
      middlewareToViewsTransport*: Transport

  method send(l: LocalViewToMiddlewareTransport, data: JsObject, subscriber: Subscriber) =
    l.middlewareToViewsTransport.internalRawReceive(data, subscriber)

  # internalRawReceive for this is called by the subscriber in the middleware

  proc newLocalViewToMiddlewareTransport(middlewareToViewsTransport: Transport): LocalViewToMiddlewareTransport =
    LocalViewToMiddlewareTransport(middlewareToViewsTransport: middlewareToViewsTransport)

  # === end

  proc setupLocalViewToMiddlewareApi*(name: cstring, middlewareToViewsApi: MediatorWithSubscribers): MediatorWithSubscribers =
    let transport = newLocalViewToMiddlewareTransport(middlewareToViewsApi.transport)
    result = newMediatorWithSubscribers(name, isRemote=true, singleSubscriber=true, transport=transport)
    result.asSubscriber = newLocalViewSubscriber(transport)
    # Remember which mediator this one subscribes to, so ``Component.unregister``
    # can take the component off ``middlewareToViewsApi.subscribers`` as well as
    # clear its own handlers.  See ``communication.unsubscribeAll``.
    result.parent = middlewareToViewsApi

  proc registerComponent*(data: Data, component: Component, content: Content) =
    ## Bind a component to its ``Data`` and put it in the per-session
    ## component registry.
    ##
    ## ``component.data`` IS THE ONLY WAY A PANEL REACHES ITS SESSION.  Every
    ## `self.data.<field>` in `ui/` goes through a Data forwarding template
    ## (`services`, `ui`, `trace`, `startOptions`, ... above), each of which
    ## expands to `data.sessions[data.activeSessionIndex].<field>` — so a
    ## component whose `data` is nil does not fail with "data is nil", it
    ## fails on the *next* hop, as `TypeError: Cannot read properties of null
    ## (reading 'sessions')`.
    ##
    ## Both assignments used to live in the `else` branch below, i.e. a
    ## component was only bound if the registry ACCEPTED it.  That is not
    ## sound, because the `make*Component` helpers in `utils.nim` publish the
    ## component before registering it — `makeStatusComponent`
    ## (`utils.nim`) does `data.ui.status = result` and only then calls this
    ## proc.  So a rejected duplicate is still the component the app renders,
    ## with `data == nil`.
    ##
    ## The duplicate is reachable, not hypothetical.  `makeStatusComponent`
    ## and `makeSearchResultsComponent` are the two singleton helpers that
    ## pass no `id` at all — the rest call `generateId`, which hands out the
    ## lowest FREE id and so quietly makes a second component instead of a
    ## duplicate — so those two build id 0 every time.  And they are built
    ## twice for one session: `ui/session_switch.nim`'s `createNewSession`
    ## builds the chrome for a new tab, then `switchSession` calls
    ## `renderer.createUIComponents` for the same session on its first
    ## activation.  The second `makeStatusComponent` won `data.ui.status`,
    ## unbound, and the first status render after the tab switch died in
    ## `ui/status.nim`'s `statusBaseModel` on `self.data.services`.
    ##
    ## So: bind first, unconditionally.  And when the id is taken by a
    ## DIFFERENT object, hand the slot to the newcomer rather than dropping
    ## it — the old one is unregistered first, because leaving both
    ## subscribed is the #612 handler leak (see `Component.unregister` and
    ## `src/frontend/tests/scratchpad_add_dispatch_test.nim`).
    component.data = data
    component.content = content

    # data.ui and data.viewsApi are templates that expand to
    # data.sessions[data.activeSessionIndex].*. When there are no sessions yet
    # (e.g. VS Code extension module-level init runs before any debug session is
    # created), accessing them raises an IndexError and leaves the component
    # global undefined. Guard the entire session-dependent block so that
    # registerComponent is always safe to call regardless of session state.
    # The component is still returned to the caller with data/content bound;
    # the componentMapping entry and api registration happen later when a session
    # exists (or on the DOMContentLoaded re-registration path in VS Code webviews).
    if data.sessions.len > 0:
      # componentMapping entries default to nil (Nim's JS backend uses null for
      # JsAssoc defaults in fixed arrays).  Guard every access so that the very
      # first registerComponent call for a given Content slot does not crash with
      # "Cannot read properties of null".
      if data.ui.componentMapping[content].isNil:
        data.ui.componentMapping[content] = JsAssoc[int, Component]{}

      let existing =
        if data.ui.componentMapping[content].hasKey(component.id):
          data.ui.componentMapping[content][component.id]
        else:
          nil

      if not existing.isNil and not (existing == component):
        echo fmt"WARNING: replacing the component for {content} with id {component.id}"
        try:
          existing.unregister()
        except CatchableError:
          echo fmt"WARNING: unregister of the replaced {content} #{component.id} failed"

      if not data.viewsApi.isNil and component.api.isNil:
        let componentToMiddlewareApi = setupLocalViewToMiddlewareApi(cstring(fmt"{content} #{component.id} api"), data.viewsApi)
        component.register(componentToMiddlewareApi)
      echo "register component ", content, " ", component.id
      data.ui.componentMapping[content][component.id] = component

  proc projectPath*(project: cstring, path: string): cstring =
    return data.startOptions.app & cstring("/") & project & cstring(path)

  proc newFlowUpdate*: FlowUpdate =
    FlowUpdate(
      # hits: JsAssoc[int, seq[int]]{},
      location: Location())
      # oldValues: JsAssoc[int, JsAssoc[int, JsAssoc[cstring, Value]]]{},
      # lastValues: JsAssoc[cstring, Value]{},
      # afterValues: JsAssoc[StepCount, JsAssoc[cstring, Value]]{},
      # beforeValues: JsAssoc[StepCount, JsAssoc[cstring, Value]]{},
      # stepCounts: StepCountSeq[PreloadStep](@[]),
      # loops: LoopIDSeq[Loop](@[]),
      # lineSteps: JsAssoc[int, LineStep]{},
      # loopIndex: 0)


template eecho*(s: untyped) =
  # eventual echo
  when IN_DEBUG:
    echo s
  else:
    discard

proc duration*(call: nil Call): int64 =
  # TODO
  0
  # if not call.isNil:
  #   delta(call.finishTime, call.startTime)
  # else:
  #   0

proc toCamelCase*(name: string): string =
  let tokens = name.split("-")
  tokens[0] & tokens[1..^1].mapIt(it.capitalizeAscii).join("")

method independentTabPath*(self: Component): cstring {.base.} =
  ## The layout path this component instance is *keyed by* when it is opened
  ## as an independent editor-area tab (see `opensAsIndependentTab`).
  ##
  ## The empty string means "no independent identity": the component is the
  ## singleton instance of its content kind.  Because `openLayoutTab` only ever
  ## compares this against a non-empty requested path, singleton instances can
  ## never be mistaken for an independent tab.
  cstring""

method independentTabPath*(self: UnifiedDiffComponent): cstring =
  ## A diff tab is identified by the target it shows, so a second `View Diff`
  ## on the same file focuses the tab that already shows it (#611).
  if self.diffTarget.isNil: cstring"" else: self.diffTarget

method independentTabPath*(self: CiLogTabComponent): cstring =
  ## A virtual CI log tab is keyed by its `ct-ci://` URI so clicking the same
  ## run or process log focuses the already-open editor-area tab.
  if self.logUri.isNil: cstring"" else: self.logUri

method restart*(self: Component) {.base.} =
  discard

method clear*(self: Component) {.base.} =
  discard

method dispose*(self: Component) {.base.} =
  discard

method onUp*(self: Component) {.base, async.} =
  discard

method onDown*(self: Component) {.base, async.} =
  discard

method onPageUp*(self: Component) {.base, async.} =
  discard

method onPageDown*(self: Component) {.base, async.} =
  discard

method delete*(self: Component) {.base, async.} =
  discard

method select*(self: Component) {.base, async.} =
  discard

method onRight*(self: Component) {.base, async.} =
  discard

method onLeft*(self: Component) {.base, async.} =
  discard

method onGotoStart*(self: Component) {.base, async.} =
  discard

method onGotoEnd*(self: Component) {.base, async.} =
  discard

method onEnter*(self: Component) {.base, async.} =
  discard

method onFindOrFilter*(self: Component) {.base, async.} =
  discard

method aLowLevel1*(self: Component) {.base, async.} =
  discard

method onEscape*(self: Component) {.base, async.} =
  discard

method onCtrlNumber*(self: Component, number: int) {.base, async.} =
  discard

method onDebuggerStarted*(self: Component, response: int) {.base, async.} =
  discard

method afterInit*(self: Component) {.base, async.} =
  discard

method onCompleteMove*(self: Component, response: MoveState) {.base, async.} =
  # echo "no complete"
  discard

method onFocus*(self: Component) {.base, async.} =
  discard

method showHistory*(self: Component, expression: cstring) {.base, async.} =
  discard

method onUpdatedHistory*(self: Component, update: HistoryUpdate) {.base, async.} =
  discard

method onUpdatedTable*(self: Component, update: TableUpdate) {.base, async.} =
  discard

method onUpdatedTrace*(self: Component, response: TraceUpdate) {.base, async.} =
  discard

method onUpdatedEvents*(self: Component, response: seq[ProgramEvent]) {.base, async.} =
  discard

method onLoadedTerminal*(self: Component, response: seq[ProgramEvent]) {.base, async.} =
  discard

method onAsdTrace*(self: Component) {.base, async.} =
  discard

method onLoadedFlowShape*(self: Component, update: FlowShape) {.base, async.} =
  discard

method onBuildCommand*(self: Component, response: BuildCommand) {.base, async.} =
  discard

method onBuildStdout*(self: Component, response: BuildOutput) {.base, async.} =
  discard

method onBuildStderr*(self: Component, response: BuildOutput) {.base, async.} =
  discard

method onBuildCode*(self: Component, response: BuildCode) {.base, async.} =
  discard

method onUpdatedTable*(self: Component, response: CtUpdatedTableResponseBody) {.base, async.} =
  discard

method onUpdatedCalltrace(self: Component, response: CtUpdatedCalltraceResponseBody) {.base, async.} =
  discard

method onUpdatedShell*(self: Component, response: ShellUpdate) {.base, async.} =
  discard

method restart*(self: Service) {.base.} =
  discard

method resetBeforeRestart*(self: Component) {.base.} =
  discard

method onDebugOutput*(self: Component, response: DebugOutput) {.base, async.} =
  discard

method onError*(self: Component, error: DebuggerError) {.base, async.} =
  discard

method onAddBreakResponse*(self: Component, response: BreakpointInfo) {.base, async.} =
  discard

method onAddBreakCResponse*(self: Component, response: BreakpointInfo) {.base, async.} =
  discard

method onOutputJumpFromShellUi*(self: Component, response: int) {.base, async.} =
  discard

method onDapStopped*(self: Component, response: DapStoppedEvent) {.base, async.} =
  discard

method increaseWhitespaceWidth*(self: EditorViewComponent) {.base.} =
  if self.whitespace.width < MAX_WHITESPACE_WIDTH:
    self.whitespace.width += 1

method decreaseWhitespaceWidth*(self: EditorViewComponent) {.base.} =
  if self.whitespace.width > 1:
    self.whitespace.width -= 1

method onTracepointLocals*(self: Component, response: TraceValues) {.base, async.} =
  discard

method onProgramSearchResults*(self: Component, response: seq[CommandPanelResult]) {.base, async.} =
  discard

method onUpdatedLoadStepLines*(self: Component, stepLinesUpdate: LoadStepLinesUpdate) {.base, async.} =
  discard

method refreshTrace*(self: Component) {.base.} =
  discard

method onUploadTraceProgress*(self: Component, uploadProgress: UploadProgress) {.base, async.} =
  discard

# `handleHistoryJump` WAS HERE, AS A `{.base.}` METHOD RETURNING `discard`,
# AND IT ATE A GESTURE.
#
# The debugger's history was a `proc` on the debug component, so this base was
# never overridden: `ui/shortcuts.nim`'s two mouse side-button handlers bound
# to THIS declaration, dispatched dynamically, and discarded. Deleted rather
# than fixed; the history now belongs to `DebugControlsVM`, which the mouse
# handlers reach through `ui/debug_toolbar.moveInDebugHistory`.

method redrawForSinglePage*(self: Component) {.base.} =
  discard

method redraw*(self: Component) {.base.} =
  self.redrawForSinglePage()

# templates for getting a component from the common mapping
template buildComponent*(data: Data, id: int): BuildComponent =
  BuildComponent(data.ui.componentMapping[Content.Build][id])

template errorsComponent*(data: Data, id: int): ErrorsComponent =
  ErrorsComponent(data.ui.componentMapping[Content.BuildErrors][id])

template shellComponent*(data: Data, id: int): ShellComponent =
  ShellComponent(data.ui.componentMapping[Content.Shell][id])


# macro delegate*(namespace: static[string], messages: untyped): untyped =
#   # ipc.on message do (sender: js, response: js):
#   #   mainWindow.webContents.send message, response
#   let ipc = ident("debuggeripc")
#   let mainWindow = ident("mainWindow")
#   result = nnkStmtList.newTree()
#   for message in messages:
#     let fullMessage = (namespace & $message).newLit
#     let code = quote:
#       `ipc`.on(`fullMessage`) do (sender: js, response: js):
#         `mainWindow`.webContents.send `fullMessage`, response
#     result.add(code)
#     # echo result.repr

# macro delegateDebugger*(namespace: static[string], messages: untyped): untyped =
#   # ipc.on message do (sender: js, response: js):
#   #   discard debugger.message()
#   let ipc = ident("ipc")
#   let debugger = ident("debugger")
#   result = nnkStmtList.newTree()
#   for message in messages:
#     var fullMessage: NimNode
#     var label: NimNode
#     if message.kind != nnkStrLit:
#       fullMessage = (namespace & $(message[1])).newLit
#       label = ident($message[2])
#     else:
#       fullMessage = (namespace & $(message)).newLit
#       label = ident(toCamelCase($message))
#     let code = quote:
#       `ipc`.on(`fullMessage`) do (sender: js, response: js):
#         discard `debugger`.`label`()
#     result.add(code)

# let INT_TYPE = readType(0)
# let FLOAT_TYPE = readType(48)
# let STRING_TYPE = readType(22)
# let BOOL_TYPE = readType(37)
# let CHAR_TYPE = readType(61)
# let RAW_TYPE* = readType(100)
# let NIL_VALUE* = 2.Value2
# let NIL_TYPE* = 2.Type2

let INT_TYPE = Type(kind: Literal, langType: "int")
let FLOAT_TYPE = Type(kind: Literal, langType: "float")
let STRING_TYPE = Type(kind: Literal, langType: "string")
let BOOL_TYPE = Type(kind: Literal, langType: "bool")
let CHAR_TYPE = Type(kind: Literal, langType: "char")
let RAW_TYPE* = Type(kind: Raw, langType: defaultstring(""), cType: defaultstring(""))
let NIL_VALUE*: Value = nil
let NIL_TYPE*: Type = nil

proc newValue*(kind: TypeKind, typ: Type, i: BiggestInt): Value =
  discard

proc newValue*(kind: TypeKind, typ: Type, f: float): Value =
  discard

proc newValue*(kind: TypeKind, typ: Type, text: string): Value =
  discard

proc newValue*(kind: TypeKind, typ: Type, b: bool): Value =
  discard

proc newValue*(kind: TypeKind, typ: Type, c: char): Value =
  discard

proc newValue*(kind: TypeKind, typ: Type, elements: seq[Value]): Value =
  discard

proc toLiteral*(i: BiggestInt): Value =
  newValue(Int, INT_TYPE, i)

proc toLiteral*(f: float): Value =
  newValue(Float, FLOAT_TYPE, f)

proc toLiteral*(text: string): Value =
  newValue(String, STRING_TYPE, text)

proc toLiteral*(b: bool): Value =
  newValue(Bool, BOOL_TYPE, b)

proc toLiteral*(c: char): Value =
  newValue(Char, CHAR_TYPE, c)

template toSequence*(argKind: TypeKind, argElements: seq[Value]): Value =
  0

proc toInstance*(langType: string, members: JsAssoc[cstring, Value]): Value =
  discard

proc toEnum*(langType: string, i: int, n: defaultstring): Value =
  discard

proc baseName*(a: cstring): cstring =
  ## Last path segment of ``a``.  Handles both POSIX (``/``) and Windows
  ## (``\``) separators: a `/`-only split returns the entire string for
  ## an absolute Windows path (``D:\repo\src\main.nr``).
  ##
  ## The split is done with a JS regex written in a raw ``{.emit.}`` block.
  ## A Nim ``cstring`` backslash literal (``cstring"\\"``) round-trips
  ## through Nim's JS codegen as the *two-character* JS string ``"\\\\"``,
  ## so ``"D:\repo".split("\\\\")`` (split on two backslashes) never
  ## matches a single path separator and the whole path is returned —
  ## which is exactly the bug this proc was meant to fix.  Splitting with
  ## a literal regex ``/[\\/]/`` in emitted JS avoids the escaping
  ## ambiguity entirely.
  var lastSegment: cstring
  {.emit: """
  {
    var parts = (`a` || "").split(/[\\/]/).filter(function (s) { return s.length > 0; });
    `lastSegment` = parts.length > 0 ? parts[parts.length - 1] : `a`;
  }
  """.}
  result = lastSegment
