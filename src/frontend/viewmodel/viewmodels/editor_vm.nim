## viewmodels/editor_vm.nim
##
## EditorVM — ViewModel for the Editor panel.
##
## Holds reactive state for:
## - Active tab index (which editor tab is focused)
## - Cursor position (line, column)
## - Scroll position
## - Whether the flow overlay is visible
## - Whether the breakpoint gutter is visible
## - Whether the current execution cursor is live or historical
## - Open read-only virtual file tabs (e.g. `ct-ci://run/<id>/log`, `CIP-AREQ4`)
##   with search, line numbers, ANSI highlighting, jump-to-error, live tailing,
##   and direct jump-to-trace affordances.

import std/options

import std/tables
import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ../store/[replay_data_store, types]
import ./virtual_file_model

export virtual_file_model

type
  OpenVirtualFileProc* = proc(tab: VirtualFileTab)
  OpenTraceFromVirtualFileProc* = proc(runId, traceId: string)

  VirtualEditorTab* = object
    ## A virtual page opened as a tab inside the main editor area
    ## (e.g. `ct-virtual://extensions` for Extensions, `ct-virtual://settings`).
    uri*: string
    title*: string
    kind*: string

  EditorVM* = ref object of ViewModel
    ## Reactive state for the Editor panel.
    ##
    ## Mutable signals:
    ##   activeTabIndex       — index of the currently focused editor tab
    ##   cursorLine           — current cursor line (1-based)
    ##   cursorColumn         — current cursor column (1-based)
    ##   scrollTop            — scroll offset in lines from the top
    ##   showFlowOverlay      — whether the flow overlay is displayed
    ##   showBreakpointGutter — whether the breakpoint gutter is visible
    ##   virtualTabs          — virtual page tabs open in the main editor area
    ##   activeVirtualTabUri  — URI of the focused virtual tab ("" when viewing source)
    ##
    ## Derived memos:
    ##   activeFileName       — file name from the store's debugger location
    ##   activeSourceGeneration — source revision generation for the active
    ##                            debugger location
    ##   activeSourceDigest   — optional content digest for the active source
    ##                          revision
    ##   executionCursorKind  — semantic cursor kind for live/historical stops
    ##
    ## The store reference is kept for deriving state from the debugger.
    store*: ReplayDataStore

    # -- Mutable state --
    activeTabIndex*: Signal[int]
    cursorLine*: Signal[int]
    cursorColumn*: Signal[int]
    scrollTop*: Signal[int]
    showFlowOverlay*: Signal[bool]
    showBreakpointGutter*: Signal[bool]
    virtualTabs*: Signal[seq[VirtualEditorTab]]
    activeVirtualTabUri*: Signal[string]

    # -- Virtual files in the main editor area (CIP-AREQ4) --
    virtualFiles*: Signal[seq[VirtualFileTab]]
    activeVirtualUri*: Signal[string]
    activeVirtualFile*: Memo[Option[VirtualFileTab]]
    hasOpenVirtualFile*: Memo[bool]
    onOpenVirtualFile*: Signal[OpenVirtualFileProc]
    onOpenTraceFromVirtualFile*: Signal[OpenTraceFromVirtualFileProc]
    documentVersions*: Signal[Table[string, int]]
      ## Each open document's current `DocumentVersion`, by path
      ## (Extensibility-Model.md §11.4.5). A document absent from the table
      ## is at `InitialVersion` (0): a replay's sources are never edited. It
      ## is mirrored with the rest of the session, which is how a plugin
      ## learns the version its decorations must name (§11.4.4); the editing
      ## core is its only writer (`setDocumentVersion`).

    # -- Derived state --
    activeFileName*: Memo[string]
    activeSourceGeneration*: Memo[int]
    activeSourceDigest*: Memo[string]
    executionCursorKind*: Memo[string]

    # -- Degraded state (Page-Descriptions.md §14) --
    degradedState*: Memo[PaneDegradation]
    sourceAvailability*: Memo[SourceAvailability]
    instructionLevelStepping*: Memo[bool]

# ---------------------------------------------------------------------------
# Standard editor actions
# ---------------------------------------------------------------------------

proc switchTab*(vm: EditorVM; index: int) =
  if index < 0:
    vm.activeTabIndex.val = 0
  else:
    vm.activeTabIndex.val = index

proc closeTab*(vm: EditorVM; index: int) =
  if index == vm.activeTabIndex.val:
    vm.activeTabIndex.val = 0
  elif index < vm.activeTabIndex.val:
    vm.activeTabIndex.val = vm.activeTabIndex.val - 1

proc setCursor*(vm: EditorVM; line: int; column: int) =
  vm.cursorLine.val = max(1, line)
  vm.cursorColumn.val = max(1, column)

proc toggleFlowOverlay*(vm: EditorVM) =
  vm.showFlowOverlay.val = not vm.showFlowOverlay.val

proc setDocumentVersion*(vm: EditorVM; path: string; version: int) =
  ## Record that the document at `path` is now at `version`, after an edit
  ## the editing core applied. Writes only on a change, so a mirror sees one
  ## batch per edit rather than one per frame.
  if path.len == 0 or version < 0: return
  if vm.documentVersions.val.getOrDefault(path, 0) == version: return
  var t = vm.documentVersions.val
  t[path] = version
  vm.documentVersions.val = t

proc documentVersion*(vm: EditorVM; path: string): int =
  ## The version of the document at `path`; 0 for one never edited.
  if vm.isNil: 0 else: vm.documentVersions.val.getOrDefault(path, 0)

proc toggleBreakpointGutter*(vm: EditorVM) =
  vm.showBreakpointGutter.val = not vm.showBreakpointGutter.val

proc openVirtualTab*(vm: EditorVM; uri, title, kind: string) =
  ## Open or focus a deduplicated virtual page tab in the main editor area.
  if vm.isNil or uri.len == 0:
    return
  var tabs = vm.virtualTabs.val
  var found = false
  for i in 0 ..< tabs.len:
    if tabs[i].uri == uri:
      tabs[i].title = title
      tabs[i].kind = kind
      found = true
      break
  if not found:
    tabs.add(VirtualEditorTab(uri: uri, title: title, kind: kind))
  vm.virtualTabs.val = tabs
  vm.activeVirtualTabUri.val = uri

proc closeVirtualTab*(vm: EditorVM; uri: string) =
  ## Close a virtual page tab in the main editor area.
  if vm.isNil or uri.len == 0:
    return
  var nextTabs: seq[VirtualEditorTab] = @[]
  for t in vm.virtualTabs.val:
    if t.uri != uri:
      nextTabs.add(t)
  vm.virtualTabs.val = nextTabs
  if vm.activeVirtualTabUri.val == uri:
    vm.activeVirtualTabUri.val = if nextTabs.len > 0: nextTabs[^1].uri else: ""

# ---------------------------------------------------------------------------
# Virtual file tab actions (CIP-AREQ4)
# ---------------------------------------------------------------------------

proc findVirtualFileIdx(tabs: seq[VirtualFileTab]; uri: string): int =
  for i, t in tabs:
    if t.uri == uri:
      return i
  -1

proc openVirtualFile*(vm: EditorVM; tab: VirtualFileTab) =
  ## Opens or updates a read-only virtual file tab in the main editor area and
  ## focuses it. Invokes `onOpenVirtualFile` so the active front-end mounts or
  ## focuses the editor tab.
  var nextTab = tab
  nextTab.readOnly = true
  recomputeErrorIndices(nextTab)
  recomputeSearchMatches(nextTab)

  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, nextTab.uri)
  if idx >= 0:
    # Preserve existing search query when refreshing an already-open tab.
    if nextTab.searchQuery.len == 0 and tabs[idx].searchQuery.len > 0:
      nextTab.searchQuery = tabs[idx].searchQuery
      recomputeSearchMatches(nextTab)
    tabs[idx] = nextTab
  else:
    tabs.add(nextTab)
  vm.virtualFiles.val = tabs
  vm.activeVirtualUri.val = nextTab.uri
  if nextTab.autoTail and nextTab.lines.len > 0:
    vm.cursorLine.val = nextTab.lines[^1].lineNumber
    vm.scrollTop.val = max(0, nextTab.lines.len - 1)
  else:
    vm.cursorLine.val = 1
    vm.scrollTop.val = 0
  let hook = vm.onOpenVirtualFile.val
  if hook != nil:
    hook(nextTab)

proc activateVirtualFile*(vm: EditorVM; uri: string) =
  ## Makes the open virtual file `uri` the active one: a front end calls this
  ## when that file's tab becomes the shown tab of its stack. A `uri` that is
  ## not open is ignored.
  let tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx >= 0:
    vm.activeVirtualUri.val = uri

proc deactivateVirtualFile*(vm: EditorVM) =
  ## No virtual file is the active one any more: a front end calls this when
  ## a source tab becomes the shown tab. The virtual files stay open.
  ## `activeFileName` then names the debugger's file again, and a log that
  ## gains lines or is refilled no longer moves `cursorLine` and `scrollTop`.
  ##
  ## A procedure of its own rather than `activateVirtualFile(vm, "")`:
  ## `activateVirtualFile` ignores a URI that is not open, and "" is such a
  ## URI. Giving that one value the opposite meaning would make a caller that
  ## passes an empty or stale URI clear the active file without saying so.
  vm.activeVirtualUri.val = ""

proc closeVirtualFile*(vm: EditorVM; uri: string) =
  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return
  tabs.delete(idx)
  vm.virtualFiles.val = tabs
  if vm.activeVirtualUri.val == uri:
    if tabs.len > 0:
      vm.activeVirtualUri.val = tabs[min(idx, tabs.high)].uri
    else:
      vm.activeVirtualUri.val = ""

proc appendVirtualLogLines*(vm: EditorVM; uri: string;
                            newLines: seq[VirtualLogLine];
                            lastSequence: int = 0;
                            isFinal: bool = false) =
  ## Appends live-streamed log lines to an open virtual log tab without
  ## replacing the document. Updates search matches, error indices, and
  ## auto-tail scroll position.
  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return
  var tab = tabs[idx]
  var nextLineNo = tab.lines.len + 1
  for rawLine in newLines:
    var ln = rawLine
    ln.lineNumber = nextLineNo
    inc nextLineNo
    tab.lines.add(ln)
  if lastSequence > tab.lastSequence:
    tab.lastSequence = lastSequence
  if isFinal:
    tab.isLiveStreaming = false
  recomputeErrorIndices(tab)
  recomputeSearchMatches(tab)
  tabs[idx] = tab
  vm.virtualFiles.val = tabs
  if vm.activeVirtualUri.val == uri and tab.autoTail and tab.lines.len > 0:
    vm.cursorLine.val = tab.lines[^1].lineNumber
    vm.scrollTop.val = max(0, tab.lines.len - 1)

proc replaceVirtualLogContent*(vm: EditorVM; uri: string;
                               lines: seq[VirtualLogLine];
                               traceId: Option[string];
                               traceFileName: string;
                               lastSequence: int;
                               isFinal: bool): bool =
  ## Replaces the lines and linked trace of an already-open virtual log tab,
  ## keeping its search query, auto-tail choice and focus. Used when a log's
  ## content arrives after its tab was opened (the CI panel opens the tab at
  ## once and fills it when `ct ci logs` answers). False when `uri` is not
  ## open, so the caller never opens a tab the user did not ask for.
  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return false
  var tab = tabs[idx]
  tab.lines = lines
  if traceId.isSome and traceId.get().len > 0:
    tab.traceId = traceId
    tab.traceFileName = traceFileName
  tab.lastSequence = max(tab.lastSequence, lastSequence)
  tab.isLiveStreaming = not isFinal
  if isFinal:
    tab.autoTail = false
  recomputeErrorIndices(tab)
  recomputeSearchMatches(tab)
  tabs[idx] = tab
  vm.virtualFiles.val = tabs
  if vm.activeVirtualUri.val == uri and tab.autoTail and tab.lines.len > 0:
    vm.cursorLine.val = tab.lines[^1].lineNumber
    vm.scrollTop.val = max(0, tab.lines.len - 1)
  true

proc setVirtualSearch*(vm: EditorVM; uri, query: string) =
  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return
  var tab = tabs[idx]
  tab.searchQuery = query
  tab.activeMatchIdx = 0
  recomputeSearchMatches(tab)
  if tab.searchMatches.len > 0 and tab.activeMatchIdx >= 0:
    # The first match brought into view (`revealSerial`).
    tab.revealLine = tab.lines[tab.searchMatches[tab.activeMatchIdx]].lineNumber
    inc tab.revealSerial
  tabs[idx] = tab
  vm.virtualFiles.val = tabs
  if tab.searchMatches.len > 0 and tab.activeMatchIdx >= 0:
    let lineIdx = tab.searchMatches[tab.activeMatchIdx]
    vm.cursorLine.val = tab.lines[lineIdx].lineNumber
    vm.scrollTop.val = lineIdx

proc nextVirtualSearchMatch*(vm: EditorVM; uri: string): int =
  ## Advances to the next search match in `uri` and returns its 1-based line number (0 if none).
  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return 0
  var tab = tabs[idx]
  if tab.searchMatches.len == 0:
    return 0
  tab.activeMatchIdx = (tab.activeMatchIdx + 1) mod tab.searchMatches.len
  let lineIdx = tab.searchMatches[tab.activeMatchIdx]
  tab.revealLine = tab.lines[lineIdx].lineNumber
  inc tab.revealSerial
  tabs[idx] = tab
  vm.virtualFiles.val = tabs
  vm.cursorLine.val = tab.lines[lineIdx].lineNumber
  vm.scrollTop.val = lineIdx
  tab.lines[lineIdx].lineNumber

proc prevVirtualSearchMatch*(vm: EditorVM; uri: string): int =
  ## Moves to the previous search match in `uri` and returns its 1-based line number (0 if none).
  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return 0
  var tab = tabs[idx]
  if tab.searchMatches.len == 0:
    return 0
  tab.activeMatchIdx = (tab.activeMatchIdx - 1 + tab.searchMatches.len) mod tab.searchMatches.len
  let lineIdx = tab.searchMatches[tab.activeMatchIdx]
  tab.revealLine = tab.lines[lineIdx].lineNumber
  inc tab.revealSerial
  tabs[idx] = tab
  vm.virtualFiles.val = tabs
  vm.cursorLine.val = tab.lines[lineIdx].lineNumber
  vm.scrollTop.val = lineIdx
  tab.lines[lineIdx].lineNumber

proc jumpToNextVirtualError*(vm: EditorVM; uri: string): int =
  ## Jumps to the next error/stderr line in `uri`, disabling auto-tail so the
  ## view stays anchored at the failure. Returns 1-based line number (0 if none).
  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return 0
  var tab = tabs[idx]
  if tab.errorLineIndices.len == 0:
    return 0
  tab.activeErrorIdx = (tab.activeErrorIdx + 1) mod tab.errorLineIndices.len
  tab.autoTail = false
  let lineIdx = tab.errorLineIndices[tab.activeErrorIdx]
  tab.revealLine = tab.lines[lineIdx].lineNumber
  inc tab.revealSerial
  tabs[idx] = tab
  vm.virtualFiles.val = tabs
  vm.cursorLine.val = tab.lines[lineIdx].lineNumber
  vm.scrollTop.val = lineIdx
  tab.lines[lineIdx].lineNumber

proc jumpToPrevVirtualError*(vm: EditorVM; uri: string): int =
  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return 0
  var tab = tabs[idx]
  if tab.errorLineIndices.len == 0:
    return 0
  tab.activeErrorIdx =
    if tab.activeErrorIdx <= 0: tab.errorLineIndices.high
    else: tab.activeErrorIdx - 1
  tab.autoTail = false
  let lineIdx = tab.errorLineIndices[tab.activeErrorIdx]
  tab.revealLine = tab.lines[lineIdx].lineNumber
  inc tab.revealSerial
  tabs[idx] = tab
  vm.virtualFiles.val = tabs
  vm.cursorLine.val = tab.lines[lineIdx].lineNumber
  vm.scrollTop.val = lineIdx
  tab.lines[lineIdx].lineNumber

proc setVirtualAutoTail*(vm: EditorVM; uri: string; enabled: bool) =
  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return
  var tab = tabs[idx]
  tab.autoTail = enabled
  tabs[idx] = tab
  vm.virtualFiles.val = tabs
  if enabled and tab.lines.len > 0:
    vm.cursorLine.val = tab.lines[^1].lineNumber
    vm.scrollTop.val = max(0, tab.lines.len - 1)

proc toggleVirtualAutoTail*(vm: EditorVM; uri: string) =
  let tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx >= 0:
    vm.setVirtualAutoTail(uri, not tabs[idx].autoTail)

proc openTraceFromVirtualFile*(vm: EditorVM; uri: string): bool =
  ## Triggers `onOpenTraceFromVirtualFile` for the trace linked to `uri`.
  let tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return false
  let tab = tabs[idx]
  if tab.traceId.isNone or tab.traceId.get().len == 0:
    return false
  let hook = vm.onOpenTraceFromVirtualFile.val
  if hook != nil:
    hook(tab.runId, tab.traceId.get())
    return true
  false

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createEditorVM*(store: ReplayDataStore): EditorVM =
  withViewModel proc(dispose: proc()): EditorVM =
    let activeTabIndex = createSignal(0)
    let cursorLine = createSignal(1)
    let cursorColumn = createSignal(1)
    let scrollTop = createSignal(0)
    let showFlowOverlay = createSignal(false)
    let showBreakpointGutter = createSignal(true)
    let virtualTabs = createSignal(newSeq[VirtualEditorTab]())
    let activeVirtualTabUri = createSignal("")

    let virtualFiles = createSignal(newSeq[VirtualFileTab]())
    let activeVirtualUri = createSignal("")
    # TYPED VARS, for `test_results_vm`'s `noRunner` reason: `nim js` emits
    # `createSignal(OpenVirtualFileProc(nil))` as `null.bind(null)`, which
    # throws inside `createEditorVM` and leaves the whole layout empty.
    var noOpenVirtualFile: OpenVirtualFileProc
    var noOpenTraceFromVirtualFile: OpenTraceFromVirtualFileProc
    let onOpenVirtualFile = createSignal(noOpenVirtualFile)
    let onOpenTraceFromVirtualFile = createSignal(noOpenTraceFromVirtualFile)

    let activeVirtualFile = createMemo[Option[VirtualFileTab]] proc(): Option[VirtualFileTab] =
      let uri = activeVirtualUri.val
      if uri.len == 0:
        return none(VirtualFileTab)
      for t in virtualFiles.val:
        if t.uri == uri:
          return some(t)
      none(VirtualFileTab)

    let hasOpenVirtualFile = createMemo[bool] proc(): bool =
      activeVirtualFile.val.isSome
    let documentVersions = createSignal(initTable[string, int]())

    let activeFileName = createMemo[string] proc(): string =
      let vf = activeVirtualFile.val
      if vf.isSome:
        return vf.get().uri
      store.debugger.val.location.file

    let activeSourceGeneration = createMemo[int] proc(): int =
      store.debugger.val.location.sourceGeneration

    let activeSourceDigest = createMemo[string] proc(): string =
      store.debugger.val.location.sourceDigest

    let executionCursorKind = createMemo[string] proc(): string =
      case store.session.val.debugSessionMode
      of liveMcr:
        "live-mcr"
      of liveMaterialized:
        "live-recording"
      of historicalFromLive:
        "historical"
      of completedReplay:
        "replay"

    let degradedState = createMemo[PaneDegradation] proc(): PaneDegradation =
      resolveDegradation(store.degradedSnapshot(), EditorPaneDegradations)

    let sourceAvailability = createMemo[SourceAvailability] proc(): SourceAvailability =
      store.degraded.sourceAvailability.val

    let instructionLevelStepping = createMemo[bool] proc(): bool =
      store.degraded.sourceAvailability.val != savVerified

    EditorVM(
      store: store,
      activeTabIndex: activeTabIndex,
      cursorLine: cursorLine,
      cursorColumn: cursorColumn,
      scrollTop: scrollTop,
      showFlowOverlay: showFlowOverlay,
      showBreakpointGutter: showBreakpointGutter,
      virtualFiles: virtualFiles,
      activeVirtualUri: activeVirtualUri,
      activeVirtualFile: activeVirtualFile,
      hasOpenVirtualFile: hasOpenVirtualFile,
      onOpenVirtualFile: onOpenVirtualFile,
      onOpenTraceFromVirtualFile: onOpenTraceFromVirtualFile,
      virtualTabs: virtualTabs,
      activeVirtualTabUri: activeVirtualTabUri,
      documentVersions: documentVersions,
      activeFileName: activeFileName,
      activeSourceGeneration: activeSourceGeneration,
      activeSourceDigest: activeSourceDigest,
      executionCursorKind: executionCursorKind,
      degradedState: degradedState,
      sourceAvailability: sourceAvailability,
      instructionLevelStepping: instructionLevelStepping,
      disposeProc: dispose,
    )
