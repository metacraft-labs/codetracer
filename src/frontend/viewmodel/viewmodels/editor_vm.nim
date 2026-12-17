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

import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ../store/[replay_data_store, types]
import ./virtual_file_model

export virtual_file_model

type
  OpenVirtualFileProc* = proc(tab: VirtualFileTab)
  OpenTraceFromVirtualFileProc* = proc(runId, traceId: string)

  EditorVM* = ref object of ViewModel
    store*: ReplayDataStore

    # -- Mutable state --
    activeTabIndex*: Signal[int]
    cursorLine*: Signal[int]
    cursorColumn*: Signal[int]
    scrollTop*: Signal[int]
    showFlowOverlay*: Signal[bool]
    showBreakpointGutter*: Signal[bool]

    # -- Virtual files in the main editor area (CIP-AREQ4) --
    virtualFiles*: Signal[seq[VirtualFileTab]]
    activeVirtualUri*: Signal[string]
    activeVirtualFile*: Memo[Option[VirtualFileTab]]
    hasOpenVirtualFile*: Memo[bool]
    onOpenVirtualFile*: Signal[OpenVirtualFileProc]
    onOpenTraceFromVirtualFile*: Signal[OpenTraceFromVirtualFileProc]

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

proc toggleBreakpointGutter*(vm: EditorVM) =
  vm.showBreakpointGutter.val = not vm.showBreakpointGutter.val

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
  let tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx >= 0:
    vm.activeVirtualUri.val = uri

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

proc setVirtualSearch*(vm: EditorVM; uri, query: string) =
  var tabs = vm.virtualFiles.val
  let idx = findVirtualFileIdx(tabs, uri)
  if idx < 0:
    return
  var tab = tabs[idx]
  tab.searchQuery = query
  tab.activeMatchIdx = 0
  recomputeSearchMatches(tab)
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

    let virtualFiles = createSignal(newSeq[VirtualFileTab]())
    let activeVirtualUri = createSignal("")
    let onOpenVirtualFile = createSignal(OpenVirtualFileProc(nil))
    let onOpenTraceFromVirtualFile = createSignal(OpenTraceFromVirtualFileProc(nil))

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
      activeFileName: activeFileName,
      activeSourceGeneration: activeSourceGeneration,
      activeSourceDigest: activeSourceDigest,
      executionCursorKind: executionCursorKind,
      degradedState: degradedState,
      sourceAvailability: sourceAvailability,
      instructionLevelStepping: instructionLevelStepping,
      disposeProc: dispose,
    )
