## Agent Workspace view component for the CodeTracer GUI (M9).
##
## Displays the agent's working directory files with DeepReview coverage
## annotations overlaid on a Monaco editor. This component is activated
## when the user clicks the caption bar progress indicator to switch
## from their own workspace to the agent's workspace view.
##
## Key features:
## - File list sidebar showing agent workspace files with coverage badges
## - Monaco editor with coverage line highlighting (reuses DeepReview
##   decoration patterns from ``deepreview.nim``)
## - Real-time updates via ``DeepReviewNotification`` messages from the
##   ACP agent runtime
## - Test coverage overlay toggle
## - Workspace view switching via ``WorkspaceViewState``
##
## The component follows the same architecture as ``DeepReviewComponent``
## (offline Monaco viewer) but adds real-time notification handling and
## integration with the ACP session lifecycle.
##
## Reference: codetracer-specs/DeepReview/Agentic-Coding-Integration.md

import
  ui_imports, session_viewmodels, ../utils, ../communication,
  std/[strformat, jsconsole]

import std/json
import ../viewmodel/page_lifetime
from ../viewmodel/backend/backend_service import BackendService, BackendFuture
import ../viewmodel/store/replay_data_store
from ../viewmodel/store/types as vmtypes import
  AgentWorkspaceFileEntry, AgentWorkspaceSummary, AgentWorkspaceViewKind,
  awvkAgentWorkspace, awvkUserWorkspace
import ./editor_surface
from ../viewmodel/viewmodels/agent_workspace_vm import
  AgentWorkspaceVM, createAgentWorkspaceVM, setViewKind,
  setWorkspaceMetadata, setSummary, setFiles, setSelectedFileIndex,
  setCoverageOverlayEnabled, setNotificationCount
when defined(js):
  from isonim/web/dom_api as isonim_dom_api import nil
  import ../viewmodel/views/isonim_agent_workspace_view
  import isonim/web/web_renderer
  import ./panel_host
  from ../viewmodel/session_vm import SessionViewModel

# ---------------------------------------------------------------------------
# Monaco FFI helpers (similar to deepreview.nim but prefixed to avoid
# symbol clashes when both modules are compiled together)
# ---------------------------------------------------------------------------


proc awDeltaDecorations(editor: MonacoEditor, oldDecorations: js, newDecorations: js): js
  {.importjs: "#.deltaDecorations(#, #)".}

proc awSetMonacoValue(editor: MonacoEditor, value: cstring)
  {.importjs: "#.setValue(#)".}

proc awGetMonacoModel(editor: MonacoEditor): js
  {.importjs: "#.getModel()".}

proc awSetModelLanguage(model: js, language: cstring)
  {.importjs: "monaco.editor.setModelLanguage(#, #)".}

var agentWorkspaceVMStore: ReplayDataStore
var agentWorkspaceVMInstances*: JsAssoc[int, AgentWorkspaceVM] =
  JsAssoc[int, AgentWorkspaceVM]{}
var agentWorkspaceComponentRefs: JsAssoc[int, AgentWorkspaceComponent] =
  JsAssoc[int, AgentWorkspaceComponent]{}

proc syncLegacyAgentWorkspaceIntoVM*(self: AgentWorkspaceComponent)
proc requestAgentWorkspacePanelRefresh*(self: AgentWorkspaceComponent)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc selectedFileEntry(self: AgentWorkspaceComponent): ActivityFileEntry =
  ## Return the currently selected file entry.
  ## Returns a default (empty) entry if no files are present.
  if self.fileEntries.len == 0:
    return ActivityFileEntry()
  let idx = clamp(self.selectedFileIndex, 0, self.fileEntries.len - 1)
  return self.fileEntries[idx]

proc coverageBadgeText(entry: ActivityFileEntry): cstring =
  ## Format coverage as "covered/total" for display in the file list badge.
  if entry.totalLines == 0:
    return cstring"--"
  result = cstring(fmt"{entry.coveredLines}/{entry.totalLines}")

proc guessLanguageFromPath(path: cstring): cstring =
  ## Heuristically map a file extension to a Monaco language id.
  ## This mirrors the logic in ``deepreview.nim`` for consistency.
  let s = $path
  let dotIdx = s.rfind('.')
  if dotIdx < 0:
    return cstring"plaintext"
  let ext = s[dotIdx + 1 .. ^1]
  case ext
  of "rs": return cstring"rust"
  of "nim": return cstring"nim"
  of "py": return cstring"python"
  of "js": return cstring"javascript"
  of "ts": return cstring"typescript"
  of "c", "h": return cstring"c"
  of "cpp", "hpp", "cxx", "hxx", "cc": return cstring"cpp"
  of "go": return cstring"go"
  of "java": return cstring"java"
  of "rb": return cstring"ruby"
  of "json": return cstring"json"
  of "yaml", "yml": return cstring"yaml"
  of "toml": return cstring"toml"
  of "md": return cstring"markdown"
  of "sh", "bash": return cstring"shell"
  else: return cstring"plaintext"

proc fileBasename(path: cstring): cstring =
  ## Extract the filename from a path for sidebar display.
  let s = $path
  let idx = s.rfind('/')
  if idx >= 0:
    return cstring(s[idx + 1 .. ^1])
  return path

proc safeStr(s: cstring): string =
  if s.isNil:
    ""
  else:
    $s

proc legacyViewKindToVm(kind: WorkspaceViewKind): AgentWorkspaceViewKind =
  case kind
  of UserWorkspace: awvkUserWorkspace
  of AgentWorkspace: awvkAgentWorkspace

proc legacySummaryToVm(summary: ActivityDeepReviewSummary):
    AgentWorkspaceSummary =
  AgentWorkspaceSummary(
    totalLinesCovered: summary.totalLinesCovered,
    totalLinesUncovered: summary.totalLinesUncovered,
    coveragePercent: summary.coveragePercent,
    testsRun: summary.testsRun,
    testsPassed: summary.testsPassed,
    testsFailed: summary.testsFailed,
    functionsTraced: summary.functionsTraced,
  )

proc legacyFileEntryToVm(entry: ActivityFileEntry): AgentWorkspaceFileEntry =
  AgentWorkspaceFileEntry(
    path: safeStr(entry.path),
    coveredLines: entry.coveredLines,
    totalLines: entry.totalLines,
    hasFlow: entry.hasFlow,
  )

proc legacyFileEntriesToVm(entries: seq[ActivityFileEntry]):
    seq[AgentWorkspaceFileEntry] =
  result = @[]
  for entry in entries:
    result.add(legacyFileEntryToVm(entry))

proc ensureAgentWorkspaceVM(self: AgentWorkspaceComponent): AgentWorkspaceVM =
  ## The ViewModel of the pane `self`, on the session's store. `nil` until the
  ## session's store is installed (`initAgentWorkspaceVMWithStore`): the
  ## panel host mounts the pane only once the session exists.
  ##
  ## Per tab: on the store of the tab that holds `self`, keyed by that tab as
  ## well as the component id (`tabScopedId`: every tab's first pane has id 0).
  if self.isNil:
    return nil
  let key = data.tabScopedId(self)
  if agentWorkspaceVMInstances.hasKey(key):
    return agentWorkspaceVMInstances[key]
  let ownTab = sessionVMOf(data.sessionOfComponent(self))
  let store =
    if not ownTab.isNil: ownTab.store
    elif not data.anySessionViewModels(): agentWorkspaceVMStore
    else: nil
  if store.isNil:
    return nil
  result = createPageLived(proc(): AgentWorkspaceVM = createAgentWorkspaceVM(store))
  agentWorkspaceVMInstances[key] = result

proc initAgentWorkspaceVMWithStore*(store: ReplayDataStore) =
  ## Install the shown tab's store, and build the ViewModel of every pane that
  ## has none yet, each on its own tab's store. Called on every tab switch: a
  ## pane that has its ViewModel keeps it.
  agentWorkspaceVMStore = store
  for key, component in agentWorkspaceComponentRefs:
    if component.isNil or agentWorkspaceVMInstances.hasKey(key):
      continue
    discard ensureAgentWorkspaceVM(component)
    component.syncLegacyAgentWorkspaceIntoVM()

proc initAgentWorkspaceVM*(self: AgentWorkspaceComponent) =
  discard ensureAgentWorkspaceVM(self)

proc syncLegacyAgentWorkspaceIntoVM*(self: AgentWorkspaceComponent) =
  if self.isNil:
    return
  agentWorkspaceComponentRefs[data.tabScopedId(self)] = self
  let vm = ensureAgentWorkspaceVM(self)
  if vm.isNil:
    return
  vm.setViewKind(legacyViewKindToVm(self.viewState.activeView))
  vm.setWorkspaceMetadata(
    safeStr(self.viewState.agentWorkspacePath),
    safeStr(self.viewState.agentSessionId))
  vm.setSummary(legacySummaryToVm(self.drSummary))
  vm.setFiles(legacyFileEntriesToVm(self.fileEntries))
  vm.setSelectedFileIndex(self.selectedFileIndex)
  vm.setCoverageOverlayEnabled(self.coverageOverlayEnabled)
  vm.setNotificationCount(self.notifications.len)

proc requestAgentWorkspacePanelRefresh*(self: AgentWorkspaceComponent) =
  ## Bring the pane's ViewModel up to the component's state; the mounted
  ## view follows its signals.
  if self.isNil:
    return
  self.syncLegacyAgentWorkspaceIntoVM()

# ---------------------------------------------------------------------------
# Notification handling
# ---------------------------------------------------------------------------

proc handleDeepReviewNotification*(self: AgentWorkspaceComponent, notification: DeepReviewNotification) =
  ## Process an incoming DeepReview notification from the ACP agent runtime.
  ## Updates the component state and triggers a redraw.
  self.notifications.add(notification)

  case notification.kind
  of CoverageUpdate:
    # Update the file entry's coverage counts if we already have it.
    for i in 0 ..< self.fileEntries.len:
      if self.fileEntries[i].path == notification.filePath:
        self.fileEntries[i].coveredLines = notification.linesCovered.len
        self.fileEntries[i].totalLines =
          notification.linesCovered.len + notification.linesUncovered.len
        break
    # Update the summary.
    var totalCovered = 0
    var totalUncovered = 0
    for entry in self.fileEntries:
      totalCovered += entry.coveredLines
      totalUncovered += (entry.totalLines - entry.coveredLines)
    self.drSummary.totalLinesCovered = totalCovered
    self.drSummary.totalLinesUncovered = totalUncovered
    let totalLines = totalCovered + totalUncovered
    self.drSummary.coveragePercent =
      if totalLines > 0: (totalCovered.float / totalLines.float) * 100.0
      else: 0.0

  of FlowTraceUpdate:
    # Update the file entry's flow flag.
    for i in 0 ..< self.fileEntries.len:
      if self.fileEntries[i].path == notification.flowFilePath:
        self.fileEntries[i].hasFlow = true
        break
    self.drSummary.functionsTraced += 1

  of TestComplete:
    self.drSummary.testsRun += 1
    if notification.passed:
      self.drSummary.testsPassed += 1
    else:
      self.drSummary.testsFailed += 1

  of CollectionComplete:
    # Final summary; could trigger a full refresh.
    discard

  self.requestAgentWorkspacePanelRefresh()

# ---------------------------------------------------------------------------
# Decoration builders (coverage overlay)
# ---------------------------------------------------------------------------

proc buildCoverageOverlay(self: AgentWorkspaceComponent): seq[JsObject] =
  ## Build Monaco decoration descriptors for the test coverage overlay.
  ## Uses the same CSS classes as the standalone DeepReview viewer so
  ## that styling is consistent.
  result = @[]
  if not self.coverageOverlayEnabled:
    return

  # For each notification of type CoverageUpdate matching the selected file,
  # build line decorations.
  let selectedPath = self.selectedFileEntry().path
  if selectedPath.len == 0:
    return

  for notif in self.notifications:
    if notif.kind != CoverageUpdate:
      continue
    if notif.filePath != selectedPath:
      continue

    # Covered lines get the "executed" decoration.
    for line in notif.linesCovered:
      if line < 1:
        continue
      let lineNumber = line
      result.add(js{
        range: js{
          startLineNumber: lineNumber,
          startColumn: 1,
          endLineNumber: lineNumber,
          endColumn: 1
        },
        options: js{
          isWholeLine: true,
          className: cstring"deepreview-line-executed",
          glyphMarginClassName: cstring"deepreview-line-executed"
        }
      })

    # Uncovered lines get the "unreachable" decoration.
    for line in notif.linesUncovered:
      if line < 1:
        continue
      let lineNumber = line
      result.add(js{
        range: js{
          startLineNumber: lineNumber,
          startColumn: 1,
          endLineNumber: lineNumber,
          endColumn: 1
        },
        options: js{
          isWholeLine: true,
          className: cstring"deepreview-line-unreachable",
          glyphMarginClassName: cstring"deepreview-line-unreachable"
        }
      })

proc updateDecorations(self: AgentWorkspaceComponent) =
  ## Recompute and apply all Monaco decorations for the selected file.
  if not self.editorInitialized or self.editor.isNil:
    return

  let allDecorations = self.buildCoverageOverlay()
  let oldIds = if self.currentDecorationIds.isNil: newJsObject() else: self.currentDecorationIds
  self.currentDecorationIds = self.editor.awDeltaDecorations(oldIds, allDecorations.toJs)

# ---------------------------------------------------------------------------
# Component lifecycle
# ---------------------------------------------------------------------------

method register*(self: AgentWorkspaceComponent, api: MediatorWithSubscribers) =
  ## Register the component with the mediator event system.
  self.api = api
  self.initAgentWorkspaceVM()
  self.syncLegacyAgentWorkspaceIntoVM()

proc initEditor(self: AgentWorkspaceComponent) =
  ## Lazily initialise the Monaco editor after the DOM container is rendered.
  if self.editorInitialized:
    return

  let divId = cstring(fmt"agent-workspace-editor-{self.id}")
  let el = document.getElementById(divId)
  if el.isNil:
    return

  let entry = self.selectedFileEntry()
  let lang = if entry.path.len == 0: cstring"plaintext" else: guessLanguageFromPath(entry.path)
  let theme = monacoThemeName(self.data.config.theme)
  let placeholder = cstring"// Select a file to view agent workspace content"

  # Monaco, or the shared editor under the developer setting `sharedEditor`
  # (`editor_surface`).
  self.editor = cast[MonacoEditor](createEditorSurface(cast[JsObject](el), js{
    value: placeholder,
    language: lang,
    readOnly: true,
    theme: theme,
    automaticLayout: true,
    folding: true,
    fontSize: self.data.ui.fontSize,
    fontFamily: codeFontFamily(self.data.ui),
    minimap: js{ enabled: false },
    renderIndentGuides: true,
    renderLineHighlight: cstring"none",
    lineNumbersMinChars: monacoLineNumbersMinChars(lineCountForGutter(placeholder)),
    lineDecorationsWidth: monacoLineDecorationsWidth(self.data.ui.fontSize),
    showFoldingControls: cstring"always",
    scrollBeyondLastLine: false,
    contextmenu: false,
    glyphMargin: true
  }, self.data.config, "", self.data.ui.fontSize, $codeFontFamily(self.data.ui),
    darkTheme = $theme != "codetracerWhite"))
  self.editorInitialized = true
  self.currentDecorationIds = newJsObject()
  self.updateDecorations()

proc switchToFile(self: AgentWorkspaceComponent, fileIndex: int) =
  ## Switch the editor to display a different file from the agent workspace.
  if fileIndex == self.selectedFileIndex and self.editorInitialized:
    return
  self.selectedFileIndex = fileIndex

  if self.editorInitialized and not self.editor.isNil:
    let entry = self.selectedFileEntry()
    if entry.path.len > 0:
      # In a real implementation we would load the file content from the
      # agent workspace directory. For now, show a placeholder.
      let placeholder = cstring(fmt"// Agent workspace file: {entry.path}")
      self.editor.awSetMonacoValue(placeholder)
      let options = cast[MonacoEditorOptions](self.editor.getOptions())
      options.lineNumbersMinChars = monacoLineNumbersMinChars(lineCountForGutter(placeholder))
      options.lineDecorationsWidth = monacoLineDecorationsWidth(self.data.ui.fontSize)
      self.editor.updateOptions(options)
      let lang = guessLanguageFromPath(entry.path)
      let model = self.editor.awGetMonacoModel()
      if not model.isNil:
        awSetModelLanguage(model, lang)
    self.updateDecorations()
  self.syncLegacyAgentWorkspaceIntoVM()

# ---------------------------------------------------------------------------
# IsoNim mount
# ---------------------------------------------------------------------------

var workspaceToggleHook*: proc(): bool = nil
  ## Installed by `ui/agentic_session_launcher`: the switch made on the
  ## agentic session's ViewModel, which owns the workspace mode while an agent
  ## session drives the pane (`agentic_session_vm.toggleWorkspaceMode`).
  ## False when no agent session does, and the pane switches its own view.

proc toggleWorkspaceView(self: AgentWorkspaceComponent) =
  if not workspaceToggleHook.isNil and workspaceToggleHook():
    return
  self.viewState.activeView =
    if self.viewState.activeView == UserWorkspace: AgentWorkspace
    else: UserWorkspace
  self.data.ipc.send(cstring(IPC_WORKSPACE_VIEW_SWITCH), js{
    "view": cstring($self.viewState.activeView),
    "sessionId": self.viewState.agentSessionId
  })
  self.syncLegacyAgentWorkspaceIntoVM()

proc toggleCoverageOverlay(self: AgentWorkspaceComponent) =
  self.coverageOverlayEnabled = not self.coverageOverlayEnabled
  self.updateDecorations()
  self.syncLegacyAgentWorkspaceIntoVM()

when defined(js):
  proc hostComponentId(host: isonim_dom_api.Element): int {.importjs:
    "(function(e){var p=(e.id||'').split('-');var n=Number(p[p.length-1]);return isNaN(n)?0:n;})(#)".}
    ## The `<id>` of the host's `agentWorkspaceComponent-<id>`.

  # The panel host mounts each Agent Workspace pane into the container
  # GoldenLayout creates (`ui/panel_host`); the factory has created its
  # component by then.
  setPanelRenderer(Content.AgentWorkspace,
    proc(r: WebRenderer; host: isonim_dom_api.Element;
         session: SessionViewModel): isonim_dom_api.Element =
      if agentWorkspaceVMStore.isNil and not session.isNil:
        agentWorkspaceVMStore = session.store
      let componentId = hostComponentId(host)
      # The pane of the tab whose container holds `host`.
      let component = AgentWorkspaceComponent(
        data.hostTabComponent(host, Content.AgentWorkspace, componentId))
      component.syncLegacyAgentWorkspaceIntoVM()
      let vm = ensureAgentWorkspaceVM(component)
      if vm.isNil:
        return isonim_dom_api.createElement(isonim_dom_api.document, cstring"div")
      let callbacks = AgentWorkspaceCallbacks(
        onToggleView: proc() =
          component.toggleWorkspaceView(),
        onToggleOverlay: proc() =
          component.toggleCoverageOverlay(),
        onSelectFile: proc(index: int) =
          component.switchToFile(index),
        afterDynamicRender: proc() =
          component.initEditor(),
      )
      renderAgentWorkspacePanel[WebRenderer, isonim_dom_api.Element](
        r, vm, componentId, callbacks))

# ---------------------------------------------------------------------------
# IPC handlers
# ---------------------------------------------------------------------------

proc onAcpDeepReviewNotification*(sender: js, response: JsObject) {.async.} =
  ## IPC handler for DeepReview notifications from the agent runtime.
  ## Finds the matching AgentWorkspaceComponent by session id and
  ## dispatches the notification.
  let sessionId =
    if response.hasOwnProperty(cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""

  if sessionId.len == 0:
    return

  # Find the workspace component for this session.
  for _, comp in data.ui.componentMapping[Content.AgentWorkspace]:
    let workspace = AgentWorkspaceComponent(comp)
    if workspace.viewState.agentSessionId == sessionId:
      # Parse the notification kind from the response.
      let kindStr =
        if response.hasOwnProperty(cstring"kind"):
          response[cstring"kind"].to(cstring)
        else:
          cstring""

      # Build a minimal notification from the IPC message.
      # In a full implementation, this would deserialize the full
      # DeepReviewNotification object from JSON.
      case $kindStr
      of "CoverageUpdate":
        var linesCovered: seq[int] = @[]
        var linesUncovered: seq[int] = @[]
        # Parse arrays from the response (simplified).
        let notification = DeepReviewNotification(
          sessionId: sessionId,
          kind: CoverageUpdate,
          filePath: response[cstring"filePath"].to(cstring),
          linesCovered: linesCovered,
          linesUncovered: linesUncovered
        )
        workspace.handleDeepReviewNotification(notification)
      of "TestComplete":
        let notification = DeepReviewNotification(
          sessionId: sessionId,
          kind: TestComplete,
          testName: response[cstring"testName"].to(cstring),
          passed: response[cstring"passed"].to(bool),
          durationMs: response[cstring"durationMs"].to(int),
          traceContextId: response[cstring"traceContextId"].to(cstring)
        )
        workspace.handleDeepReviewNotification(notification)
      of "CollectionComplete":
        let notification = DeepReviewNotification(
          sessionId: sessionId,
          kind: CollectionComplete,
          totalFiles: response[cstring"totalFiles"].to(int),
          totalFunctions: response[cstring"totalFunctions"].to(int),
          totalTests: response[cstring"totalTests"].to(int)
        )
        workspace.handleDeepReviewNotification(notification)
      else:
        console.log cstring(fmt"[agent-workspace] unknown notification kind: {kindStr}")
      break
