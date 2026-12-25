import
  async, strutils, strformat, sequtils, algorithm, tables, jsffi, jsconsole,
  kdom, dom,
  types, lang,
  lib / [ logging, monaco_lib, monaco_appearance, jslib ],
  ui / [auto_hide, editor_focus]

import viewmodel / viewmodels / editor_gutter_lanes
from viewmodel / viewmodels / menu_vm import newMenuVM
from viewmodel / viewmodels / c_formatter import FormattedCResult,
  formatGeneratedC, primaryFormattedRow, rawLine1OfFormattedRow
from viewmodel / viewmodels / nim_c_producer import isGeneratedNimC
from ui / editor_chrome import demangleNimIdentifiersOfConfig
from ui / code_font import currentCodeFontEditorFamily
from ui / native_dock import NativeDock, nativeDockOf, openPane, activatePane,
  findPane, findPaneByLabel
from headless_app / desktop_panes import paneOfContent
from std / options import get
from headless_app / codetracer_panes import paneEditor

proc jsHasKey(obj: JsObject; key: cstring): bool {.importjs: "#.hasOwnProperty(#)".}

const
  VALUE_COMPONENT_NAME_WIDTH*: float = 40.0
  VALUE_COMPONENT_VALUE_WIDTH*: float = 55.0

const CODE_FONT_FAMILY* = cstring(monaco_appearance.CodeFontFamily)
  ## The face for every code surface in the app: the editors, the trace and
  ## agent editors, and the unified diff.
  ##
  ## Stated once because Monaco does not inherit it.  Each editor's font is an
  ## option, not CSS — Monaco measures the face to lay out its own gutter and
  ## then writes `font-family` inline onto its layers, so a stylesheet rule on
  ## the host cannot reach it and any editor that omits the option silently
  ## falls back to Monaco's own default (Menlo/Courier New), which is how the
  ## unified diff came to be rendered in a different face from the editor
  ## beside it.

proc codeFontFamily*(ui: Components): cstring =
  ## The code face to hand Monaco: whatever the user picked, else the default.
  ##
  ## Every editor goes through here rather than naming a face itself, so a font
  ## chosen from the menus only has to be written to `ui.codeFontFamily` to take
  ## effect everywhere.
  ##
  ## The default is View > Fonts' choice in force (`ui/code_font`, D-81),
  ## which is Space Mono until the user picks another.
  if ui.isNil or ui.codeFontFamily.isNil or ui.codeFontFamily == cstring"":
    cstring(currentCodeFontEditorFamily())
  else:
    ui.codeFontFamily

proc monacoLineNumbersMinChars*(lineCount: int): int =
  ## Reserve enough width for the largest line number currently visible in the
  ## editor model. We keep one extra character because the custom HTML gutter
  ## adds internal padding before the right-aligned text.
  max(4, ($max(1, lineCount)).len + 2)

proc monacoLineDecorationsWidth*(fontSize: int): int =
  ## Reserve the VCS lane and the folding chevron lane.
  ## The line-number column width is controlled separately via
  ## `lineNumbersMinChars`.
  ##
  ## DELEGATED, so the band map has one statement. The arithmetic and the
  ## reason the VCS band belongs in it are in
  ## `viewmodel/viewmodels/editor_gutter_lanes.lineDecorationsWidthPx`, which
  ## is a pure module and is therefore the version a test on either backend can
  ## reach — this one cannot be imported by a headless suite, because
  ## `utils.nim` reaches `kdom`.
  editor_gutter_lanes.lineDecorationsWidthPx(fontSize)

proc lineCountForGutter*(content: cstring): int =
  ## Count logical lines for gutter sizing from Monaco-facing cstring content.
  ($content).splitLines().len

const DEFAULT_SESSION_ID* = 0
  ## The session id used when there is only one replay session (M8 default).

proc sendWithSession*(data: Data, channel: cstring, msg: JsObject) =
  ## Send an IPC message with the active session's id attached.
  ## This is the renderer-side helper introduced in M8 (session-scoped IPC).
  ## Callers that already build a JsObject payload can use this instead of
  ## ``data.ipc.send`` to ensure the message is routable once multiple
  ## sessions exist.
  msg["sessionId"] = data.activeSessionIndex
  data.ipc.send(channel, msg)

proc sendWithSession*(data: Data, channel: cstring) =
  ## Overload for messages that carry no payload beyond the session id.
  let msg = js{}
  msg["sessionId"] = data.activeSessionIndex
  data.ipc.send(channel, msg)

proc getSessionIdFromMessage(raw: JsObject): int =
  ## Extract the sessionId from an incoming IPC message.
  ## Returns ``DEFAULT_SESSION_ID`` when the field is absent, which keeps
  ## backward compatibility during M8 (single session).
  if jsHasKey(raw, cstring"sessionId"):
    return raw["sessionId"].to(int)
  return DEFAULT_SESSION_ID

proc connectionLossMessage*(reason: ConnectionLossReason): cstring =
  ## Human-readable message describing why the connection is inactive.
  case reason:
  of ConnectionLossIdleTimeout:
    cstring"Host timed out after inactivity."
  of ConnectionLossSuperseded:
    cstring"Another browser tab took over the connection."
  else:
    cstring"Lost connection to the host."

proc openLayoutTab*(
  data: Data,
  content: Content,
  id: int = -1,
  isEditor: bool = false,
  path: cstring = "",
  editorView: EditorView = ViewSource,
  noInfoMessage: cstring = ""
)

proc asyncSend*[T](data: Data, id: string, arg: T, argId: string, U: type, noCache: bool = false): Future[U] =
  if data.asyncSendCache.hasKey(cstring(id)) and data.asyncSendCache[cstring(id)].hasKey(cstring(argId)):
    return cast[Future[U]](data.asyncSendCache[cstring(id)][cstring(argId)])
  result = newPromise() do (resolve: proc(response: U)):
    if not data.network.futures.hasKey(cstring(id)):
      data.network.futures[cstring(id)] = JsAssoc[cstring, JsObject]{}
    if not noCache and data.network.futures[cstring(id)].hasKey(cstring(argId)):
      cerror &"asyncSend: existing future {id} {argId}"
      return
    data.network.futures[cstring(id)][cstring(argId)] = functionAsJs(proc(value: JsObject): U =
      discard jsdelete data.asyncSendCache[cstring(id)][cstring(argId)]
      discard jsdelete data.network.futures[cstring(id)][cstring(argId)]
      resolve(value.to(U)))

    data.ipc.send cstring("CODETRACER::" & id), arg
    echo "<- sent: ", "CODETRACER::" & id
  if not data.asyncSendCache.hasKey(cstring(id)):
    data.asyncSendCache[cstring(id)] = JsAssoc[cstring, Future[JsObject]]{}
  data.asyncSendCache[cstring(id)][cstring(argId)] = cast[Future[JsObject]](result)

proc openPanel*(
  data: Data,
  content: Content,
  componentId: int,
  parent: GoldenContentItem,
  label: cstring,
  isEditor: bool,
  editorView: EditorView = ViewSource,
  noInfoMessage: cstring
): GoldenContentItem

proc makeEditorViewDetailed*(
  data: Data,
  name: cstring,
  editorView: EditorView,
  tabInfo: TabInfo,
  location: types.Location
)
  ## Register a tab whose CONTENT IS ALREADY IN HAND, and open a layout
  ## container for it.
  ##
  ## Exported for `renderer.openNewTab` (issue #735): an untitled buffer's
  ## source is the empty string by definition, so it must not go through
  ## `openNewEditorView`, which exists to ASK a host for the source and would
  ## send a `tab-load` for a path no filesystem has.

const WindowUniqueIdContents* = {Content.EditorView, Content.UnifiedDiff, Content.CiLog}
  ## The panes whose ids must be unique across EVERY tab of the window, not
  ## only within the tab that opens them (issue #835).
  ##
  ## Each tab is a `ReplaySession` with its own `ui.componentMapping`, but all
  ## tabs share one document: a hidden tab keeps its `session-container-<n>`
  ## mounted so switching back is instant (`ui/session_switch.nim`). These two
  ## panes are found by a document-global id derived from the component id —
  ## `editorComponent-<id>` (`ui/layout.nim`'s editor registration, and
  ## selectors elsewhere that reach an editor's DOM) and
  ## `unifiedDiffComponent-<id>` (`ui/unified_diff.nim`).
  ## `getElementById` returns the FIRST match in document order, which is the
  ## earlier tab's. So a second tab's editor 0 mounted into the replay tab's
  ## `editorComponent-0`: Monaco refused a second editor on that host
  ## ("Element already has context attribute: editor, code-editor, tab") and
  ## the new tab's own host stayed blank.
  ##
  ## Only these two, deliberately. They are the panes a tab opens any number
  ## of at runtime, so their ids come from `generateId`. The singleton chrome
  ## (Build, BuildErrors, Menu, WelcomeScreen, CommandPalette, Shell, …) is
  ## looked up by id 0 in every tab — `buildComponent(0)`, `shellComponent(0)`,
  ## `componentMapping[Content.Build][0]` in `ui/layout.nim` — and mounts into
  ## fixed, non-id hosts, so making those window-unique would break each of
  ## those lookups in every tab after the first.

proc componentIdUsedInWindow(data: Data, content: Content, id: int): bool =
  ## Whether `id` is taken for `content` — in the active tab always, and in
  ## any other tab of the window as well for `WindowUniqueIdContents`.
  if data.ui.componentMapping[content].hasKey(id):
    return true
  if content notin WindowUniqueIdContents:
    return false
  for session in data.sessions:
    if session.isNil or session.ui.isNil:
      continue
    let mapping = session.ui.componentMapping[content]
    # A session whose maps were never initialised has no components to clash
    # with; `closeSession` guards the same way.
    if not mapping.isNil and mapping.hasKey(id):
      return true
  false

proc generateId*(data: Data, content: Content): int =
  ## The lowest id that is free for `content`: within the active tab for most
  ## panes, and across the whole window for `WindowUniqueIdContents`.
  result = 0
  while data.componentIdUsedInWindow(content, result):
    result += 1

proc claimWindowUniqueLayoutIds*(data: Data, root: JsObject) =
  ## Re-number, IN PLACE, every `WindowUniqueIdContents` pane in a GoldenLayout
  ## config tree whose id another tab of the window already uses — before the
  ## tree is turned into components and loaded.
  ##
  ## `generateId` covers the panes a tab opens at runtime. This covers the
  ## ones that arrive with a layout: a restored edit layout carries one
  ## `editorComponent` node per tab that was open, with the ids it was saved
  ## with, and a "+" tab inherits the layout of the tab it was opened from
  ## (`session_switch.createNewSession`). Those ids collide exactly the way a
  ## generated one used to.
  ##
  ## Only a clash with ANOTHER tab is re-numbered. An id this tab already owns
  ## is kept, because `renderer.createUIComponents` can run twice for the same
  ## tab and must find its own components again rather than mint copies. The
  ## mutation is what makes it stick: `componentState.id` is what
  ## `createUIComponents` builds the component from, and what GoldenLayout
  ## hands back to the `editorComponent` registration that builds the host id.
  if root.isNil or root.isUndefined:
    return

  # Every node first, so a fresh id is never one a LATER node already holds.
  var states: seq[JsObject] = @[]
  proc collect(node: JsObject) =
    if node.isNil or node.isUndefined:
      return
    if node["type"].to(cstring) == cstring"component":
      let state = node["componentState"]
      if state.isNil or state.isUndefined or state["content"].isUndefined or
          state["id"].isUndefined:
        return
      let raw = state["content"].to(int)
      if raw >= ord(low(Content)) and raw <= ord(high(Content)) and
          Content(raw) in WindowUniqueIdContents:
        states.add(state)
    elif not node["content"].isNil and not node["content"].isUndefined:
      for _, child in node["content"]:
        collect(child)
  collect(root)

  proc usedByAnotherTab(content: Content, id: int): bool =
    for index, session in data.sessions:
      if index == data.activeSessionIndex or session.isNil or session.ui.isNil:
        continue
      let mapping = session.ui.componentMapping[content]
      if not mapping.isNil and mapping.hasKey(id):
        return true
    false

  var held: seq[(Content, int)] = @[]
  for state in states:
    held.add((Content(state["content"].to(int)), state["id"].to(int)))

  var claimed: seq[(Content, int)] = @[]
  for state in states:
    let content = Content(state["content"].to(int))
    let id = state["id"].to(int)
    if not usedByAnotherTab(content, id) and (content, id) notin claimed:
      claimed.add((content, id))
      continue
    var fresh = 0
    while data.componentIdUsedInWindow(content, fresh) or
        (content, fresh) in claimed or (content, fresh) in held:
      fresh += 1
    state["id"] = fresh
    claimed.add((content, fresh))

proc makeEventLogComponent*(data: Data, id: int): EventLogComponent =
  result = EventLogComponent(
    id: id,
    service: data.services.eventLog,
  )
  when defined(ctRenderer):
    data.registerComponent(result, Content.EventLog)

proc makeShellComponent*(data: Data, id: int): ShellComponent =
  result = ShellComponent(
    id: id,
    events: JsAssoc[int, JsAssoc[int, SessionEvent]]{},
    eventContainers: JsAssoc[int, kdom.Node]{},
    eventsDoms: JsAssoc[int, kdom.Node]{},
    lineHeight: 17,
    buffer: ShellBuffer(),
    themes: JsAssoc[cstring, ShellTheme]{
      "mac_classic": ShellTheme( background: "white", foreground: "black"),
      "default_white": ShellTheme( background: "#F5F5F5", foreground: "#6e6e6e"),
      "default_black": ShellTheme( background: "#black", foreground: "white"),
      "default_dark": ShellTheme( background: "#1e1f26", foreground: "#8e8f92"),
    }
  )
  when defined(ctRenderer):
    data.registerComponent(result, Content.Shell)

proc makeWelcomeScreenComponent*(data: Data): WelcomeScreenComponent =
  result = WelcomeScreenComponent(
    id: data.generateId(Content.WelcomeScreen),
    welcomeScreen: true,
    copyMessageActive: JsAssoc[int, bool]{},
    infoMessageActive: JsAssoc[int, bool]{},
    errorMessageActive: JsAssoc[int, MessageKind]{},
    isUploading: JsAssoc[cstring, bool]{}
  )
  data.ui.welcomeScreen = result
  when defined(ctRenderer):
    data.registerComponent(result, Content.WelcomeScreen)

proc makeStateComponent*(data: Data, id: int): StateComponent =
  result = StateComponent(
    id: id,
    locals: data.services.debugger.locals,
    values: JsAssoc[cstring, ValueComponent]{},
    completeMoveIndex: 0,
    nameWidth: 40,
    chevronClicked: false,
    minNameWidth: 30,
    maxNameWidth: 85,
    totalValueWidth: 95,
    valueHistory: JsAssoc[cstring, ValueHistory]{},
  )
  when defined(ctRenderer):
    data.registerComponent(result, Content.State)

proc makeBuildComponent*(data: Data): BuildComponent =
  result = BuildComponent(
    id: data.generateId(Content.Build),
    service: data.services.debugger,
    expanded: false)
  when defined(ctRenderer):
    data.registerComponent(result, Content.Build)

proc makeErrorsComponent*(data: Data): ErrorsComponent =
  result = ErrorsComponent(
    id: data.generateId(Content.BuildErrors),
    service: data.services.debugger,
    expanded: false,
    errors: @[],
    filter: FilterAll,
    groupByFile: false)
  when defined(ctRenderer):
    data.registerComponent(result, Content.BuildErrors)


proc carriedNotifications*(notifications: seq[Notification]): seq[Notification] =
  ## The notifications a rebuilt status bar keeps from the one it replaces.
  ##
  ## Loading a trace rebuilds the layout, and with it the status bar. A notice
  ## raised just before (a Ctrl+R refused because a recording is under way,
  ## while that recording finishes and its trace loads) vanished with the old
  ## bar a fraction of a second after it appeared, instead of staying its
  ## dismiss time. Each keeps its place in the history; a shown one loses the
  ## old bar's dismiss timer, whose redraw would reach a bar no longer on
  ## screen, and the new bar arms its own when it draws it.
  for notification in notifications:
    if notification.hasTimeout:
      windowClearTimeout(notification.timeoutId)
      notification.hasTimeout = false
    result.add(notification)

var notificationsAcrossLayoutReset: seq[Notification] = @[]
  ## What `renderer.resetLayoutState` kept of the status bar it threw away,
  ## for the bar `createUIComponents` builds next.

proc keepStatusNotificationsAcrossReset*(status: StatusComponent) =
  ## Called by `renderer.resetLayoutState` before it replaces `data.ui`.
  notificationsAcrossLayoutReset =
    if status.isNil: @[] else: carriedNotifications(status.notifications)

proc makeStatusComponent*(
  data: Data,
  build: BuildComponent,
  errors: ErrorsComponent,
  searchResults: SearchResultsComponent): StatusComponent =

  let previous = data.ui.status
  result = StatusComponent(
    build: build,
    errors: errors,
    maxNotificationsCount: 100,
    activeNotificationDuration: 3_000,
    # searchResults: searchResults -> not yet implemented
    searchResults: searchResults,
    versionControlBranch: cstring"master",
    service: data.services.debugger,
    copyMessageActive: false,
    state: StatusState(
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
    ))
  if not previous.isNil:
    result.notifications = carriedNotifications(previous.notifications)
  elif notificationsAcrossLayoutReset.len > 0:
    result.notifications = notificationsAcrossLayoutReset
  notificationsAcrossLayoutReset = @[]
  data.ui.status = result
  when defined(ctRenderer):
    data.registerComponent(result, Content.Status)


proc makeSearchResultsComponent*(data: Data): SearchResultsComponent =
  result = SearchResultsComponent(
    service: data.services.search)
  data.ui.searchResults = result
  when defined(ctRenderer):
    data.registerComponent(result, Content.SearchResults)

proc makeTestResultsComponent*(data: Data, id: int): TestResultsComponent =
  result = TestResultsComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.TestResults)

proc makeCIComponent*(data: Data, id: int): CIComponent =
  result = CIComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.CI)

proc makeCiLogTabComponent*(data: Data, id: int): CiLogTabComponent =
  result = CiLogTabComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.CiLog)

proc makePointListComponent*(data: Data, id: int): PointListComponent =
  result = PointListComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.PointList)

proc makeConstraintsComponent*(data: Data, id: int): ConstraintsComponent =
  result = ConstraintsComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.Constraints)

proc makeSequenceDiagramComponent*(data: Data, id: int): SequenceDiagramComponent =
  result = SequenceDiagramComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.SequenceDiagram)

proc makeExtensionsPageComponent*(data: Data, id: int): ExtensionsPageComponent =
  result = ExtensionsPageComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.ExtensionsPage)
proc makeNotificationsComponent*(data: Data, id: int): NotificationsComponent =
  result = NotificationsComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.Notifications)

proc makeTraceLogComponent*(data: Data, id: int): TraceLogComponent =
  result = TraceLogComponent(
    id: id,
    renderedLength: 0,
    service: data.services.trace,
    table: DataTableComponent(rowHeight: 35, autoScroll: true),
    traceSessionID: -1,
    traceUpdateId: -1)
  when defined(ctRenderer):
    data.registerComponent(result, Content.TraceLog)


proc canonicalSourceRevisionPath*(path: cstring): cstring =
  if path.isNil or path.len == 0:
    return cstring""
  let pathText = $path
  if pathText.startsWith("/private/var/"):
    return cstring(pathText.substr("/private".len))
  path

proc sameSourceRevisionPath*(left, right: cstring): bool =
  let canonicalLeft = canonicalSourceRevisionPath(left)
  let canonicalRight = canonicalSourceRevisionPath(right)
  canonicalLeft.len > 0 and canonicalRight.len > 0 and
    canonicalLeft == canonicalRight

proc sourceRevisionHasIdentity*(location: types.Location): bool =
  location.sourceGeneration != 0 or
    (not location.sourceDigest.isNil and location.sourceDigest.len > 0) or
    (not location.path.isNil and location.path.len > 0 and location.line > 0)

proc isAbsolutePath*(path: string): bool =
  ## POSIX absolute, UNC, or a Windows drive-letter path (``C:\`` / ``C:/``).
  ##
  ## Used wherever a path of unknown provenance reaches the editor: git, for
  ## instance, reports repository-relative paths, and those must be resolved
  ## against the work-tree root before a tab can be opened for them.
  path.len > 0 and
    (path[0] == '/' or path[0] == '\\' or
     (path.len >= 3 and path[1] == ':' and
      (path[2] == '\\' or path[2] == '/')))

proc editorTabPath*(path: cstring; editorView: EditorView): cstring =
  if editorView in {ViewSource, ViewTargetSource}:
    canonicalSourceRevisionPath(path)
  else:
    path

proc sourceRevisionPath*(location: types.Location): cstring =
  ## User-facing source identity prefers the high-level path when sourcemaps
  ## are present, and otherwise falls back to the debugger path.
  let path = if not location.highLevelPath.isNil and location.highLevelPath.len > 0:
    location.highLevelPath
  else:
    location.path
  canonicalSourceRevisionPath(path)

proc sourceRevisionKey*(location: types.Location): cstring =
  if not sourceRevisionHasIdentity(location):
    return cstring""
  let path = sourceRevisionPath(location)
  if path.isNil or path.len == 0:
    return cstring""
  let digest =
    if location.sourceDigest.isNil:
      cstring""
    else:
      location.sourceDigest
  cstring($path & "\n" & $location.sourceGeneration & "\n" &
          $digest)

proc cacheSourceRevision*(self: EditorService; location: types.Location;
                          source: cstring) =
  if source.isNil:
    return
  let key = sourceRevisionKey(location)
  if key.len > 0:
    self.sourceRevisionCache[key] = source

proc hasSourceRevision*(self: EditorService; location: types.Location): bool =
  let key = sourceRevisionKey(location)
  key.len > 0 and self.sourceRevisionCache.hasKey(key)

proc sourceRevisionSource*(self: EditorService; location: types.Location): cstring =
  let key = sourceRevisionKey(location)
  if key.len > 0 and self.sourceRevisionCache.hasKey(key):
    self.sourceRevisionCache[key]
  else:
    cstring""

var formattedTargetSources* = initTable[string, FormattedCResult]()

proc targetSourceFormattedLine*(cPath: cstring; rawCLine1: int): int =
  ## Map a 1-based raw `.nim.c` line to its 1-based line in a formatted
  ## `ViewTargetSource` editor tab.
  if cPath.isNil or rawCLine1 <= 0:
    return rawCLine1
  let key = $cPath
  if formattedTargetSources.hasKey(key):
    let fRow = formattedTargetSources[key].primaryFormattedRow(rawCLine1)
    if fRow >= 0:
      return fRow + 1
  rawCLine1

proc targetSourceRawLine*(cPath: cstring; formattedLine1: int): int =
  ## Map a 1-based line in a formatted `ViewTargetSource` editor tab back to
  ## its 1-based raw `.nim.c` line.
  if cPath.isNil or formattedLine1 <= 0:
    return formattedLine1
  let key = $cPath
  if formattedTargetSources.hasKey(key):
    let rLine = formattedTargetSources[key].rawLine1OfFormattedRow(formattedLine1 - 1)
    if rLine > 0:
      return rLine
  formattedLine1

proc forgetSourceRevisions*(self: EditorService; previous, loaded: cstring) =
  ## A different recording was loaded into this tab: drop the source
  ## revisions kept for the one it replaces.
  ##
  ## The cache is keyed by path, generation and digest, and a fresh
  ## recording's stops carry generation 0 and no digest, so the key of a stop
  ## in `main.py` is the same in every recording of `main.py`. A save made
  ## while the old recording was open stores the old text under that key
  ## (`renderer.reloadOpenFileFromDisk` keeps it so the old recording keeps
  ## showing what it ran), and a Ctrl+R recording of the saved file then
  ## showed that old text at its first stop, over the new source it had just
  ## loaded. `previous` and `loaded` are the recordings' output folders; a
  ## reload of the same recording keeps its revisions.
  if previous == loaded:
    return
  self.sourceRevisionCache = JsAssoc[cstring, cstring]{}
  self.pendingDiskSourceByPath = JsAssoc[cstring, cstring]{}
  formattedTargetSources.clear()

proc noteEditorContentChange*(tab: TabInfo): bool =
  ## What one change of a mounted editor's buffer means for `tab`; Monaco's
  ## `onDidChangeContent` (`ui/editor`) calls this for every change. A change
  ## the reload guard (`reloadChange`) announced is CodeTracer replacing the
  ## buffer, and consumes the guard; any other change is the user's edit and
  ## makes the tab dirty. Answers whether it was the user's edit.
  if tab.reloadChange:
    tab.reloadChange = false
    false
  else:
    tab.changed = true
    true

proc keepLiveTab*(self: EditorService; name: cstring; tab: TabInfo) =
  ## Put the mounted editor's `tab` back under `name` after
  ## `tabLoad(forceReload = true)` stored a fresh TabInfo there.
  ##
  ## The mounted Monaco editor's `onDidChangeContent` closes over `tab`, and
  ## only `tab` carries `monacoEditor`. With the fresh object left in `open`,
  ## every later edit dirtied a TabInfo nothing reads: the save path
  ## (`renderer.saveTargets`) saw a clean tab with no editor and Ctrl+S saved
  ## nothing.
  self.open[name] = tab

proc applyDiskSource*(tab: TabInfo; diskSource, editorBuffer: cstring): bool =
  ## Take `diskSource` as `tab`'s clean text after a reload from disk.
  ## `editorBuffer` is the mounted editor's current text (nil without an
  ## editor). Answers whether the caller must `setValue(diskSource)` on the
  ## editor; only then is the reload guard armed, for exactly that `setValue`.
  ##
  ## One atomic write (temp file + rename) reaches the watcher as two events.
  ## The second finds the buffer already equal to the disk and replaces
  ## nothing; a guard armed for it anyway swallowed the user's next keystroke,
  ## the tab never went dirty, and Ctrl+S saved nothing.
  tab.source = diskSource
  tab.lastSyncedSource = diskSource
  tab.sourceLines = diskSource.split(jsNl)
  tab.changed = false
  result = not editorBuffer.isNil and editorBuffer != diskSource
  if result:
    tab.reloadChange = true

# lowLevel: enum TODO
proc tabLoad*(self: EditorService, location: types.Location, editorView: EditorView, lang: Lang, forceReload: bool = false): Future[TabInfo] {.async.} =
  var name = cstring""
  if not location.isExpanded:
    name = if editorView in {ViewSource, ViewTargetSource}:
        sourceRevisionPath(location)
      elif editorView == ViewCalltrace:
        location.path & cstring":" & location.functionName & cstring"-" & location.key
      else:
        # <path>:<functionName> for the most general case
        cstring(fmt"{location.path}:{location.functionName}")
    if not forceReload and self.open.hasKey(name) and self.open[name].received:
      return self.open[name]

    # self.open[name].index = -2

  else:
    name = location.functionName # using it for expanded-<firstLine>

  if name.isNil:
    cwarn "tabs: tab load name is nil " & $editorView
    return TabInfo()

  cdebug "tabs: tab load " & $name & " " & $editorView & " " & $lang

  # TODO refactor out in smaller functions
  var tabInfo = await self.data.asyncSend(
    "tab-load",
    js{location: location, name: name, editorView: editorView, lang: lang},
    $name,
    TabInfo,
    noCache = forceReload)
  # TODO do we need location here
  tabInfo.viewLine = location.line # if tabInfo.fileInfo.isNil or tabInfo.fileInfo.line == -1: -1 else: tabInfo.fileInfo.line
  # if editorView != ViewCalltrace:
  #   tabInfo.index = len(self.open) + len(self.expandedOpen) - 1
  # else:
  #   tabInfo.index = len(self.open) + len(self.expandedOpen)

  proc formatLine(instruction: Instruction): cstring =
    # TODO : address? 10 length?
    cstring(align($instruction.offset, 4, ' ') & " " & alignLeft($instruction.name, 10, ' ') & alignLeft($instruction.args, 10, ' ') & alignLeft($instruction.other, 0, ' '))

  tabInfo.highlightLine = -1
  # tabInfo.fileInfo = if not tabInfo.fileLoaded.isNil: fileLoaded else: FileLoaded(tokens: @[], symbols: JsAssoc[cstring, seq[Symbol]]{}, sourceLines: @[], exe: @[])
  tabInfo.name = name
  if editorView in {ViewSource, ViewTargetSource}:
    tabInfo.path = name
    tabInfo.location.path = canonicalSourceRevisionPath(tabInfo.location.path)
    tabInfo.location.highLevelPath = canonicalSourceRevisionPath(tabInfo.location.highLevelPath)
  if editorView == ViewInstructions:
    tabInfo.sourceLines = tabInfo.instructions.instructions.mapIt(formatLine(it))
    tabInfo.source = tabInfo.sourceLines.join(jsNl) & jsNl
  if self.hasSourceRevision(location):
    tabInfo.source = self.sourceRevisionSource(location)
    tabInfo.sourceLines = tabInfo.source.split(jsNl)
  else:
    if editorView == ViewTargetSource and not tabInfo.source.isNil and
       isGeneratedNimC($name):
      let demangle = demangleNimIdentifiersOfConfig(
        if self.data.isNil: nil else: self.data.config)
      let formatted = formatGeneratedC($tabInfo.source, demangleNim = demangle)
      if formatted.rows.len > 0:
        formattedTargetSources[$name] = formatted
        tabInfo.sourceLines = formatted.rows.mapIt(cstring(it.text))
        tabInfo.source = tabInfo.sourceLines.join(jsNl) & jsNl
    self.cacheSourceRevision(location, tabInfo.source)
  if tabInfo.lastSyncedSource.isNil:
    tabInfo.lastSyncedSource = tabInfo.source

  if not location.isExpanded:
    self.open[name] = tabInfo
    # self.data.ui.editors[name].tabInfo = tabInfo
    # if not self.data.ui.editors[name].flow.isNil:
    #   self.data.ui.editors[name].flow.tab = tabInfo

    self.data.redraw()
  return tabInfo

proc expansionParentField(raw: JsObject; i: int): JsObject {.importjs:
  "((r, i) => Array.isArray(r) ? r[i] : r['Field' + i])(#, #)".}

proc expansionParent*(location: types.Location; index: int): (cstring, int, int) =
  ## `location.expansionParents[index]`: (path, line, first line of the
  ## expansion). The field is a Nim tuple, but the DAP answer
  ## (`ct/update-expansion`) carries each parent as a JSON array
  ## (`["main.nim", 17, 80]`) and is cast, not converted, so reading the tuple's
  ## fields gave `undefined` and Toggle Macro Expansion found no parent editor.
  ## Either shape is read here.
  let raw = cast[JsObject](location.expansionParents)[index]
  (expansionParentField(raw, 0).to(cstring),
   expansionParentField(raw, 1).to(int),
   expansionParentField(raw, 2).to(int))

proc makeEditorViewComponent*(
  data: Data,
  id: int,
  path: cstring,
  line: int,
  name: cstring,
  editorView: EditorView,
  isExpansion: bool,
  expandedLocation: types.Location,
  lang: Lang): EditorViewComponent =

  let canonicalPath = editorTabPath(path, editorView)
  let editorName = if not isExpansion:
      if editorView in {ViewSource, ViewTargetSource}:
        canonicalPath
      else:
        name
    else:
      name #cstring(&"expanded-{expandedLocation.expansionFirstLine}")
  if data.ui.editors.hasKey(editorName):
    cerror "tabs: " & $editorName & " already exists"
    raise newException(ValueError, &"editor {editorName} exists")
  let parentLine = if not isExpansion: -1 else: expandedLocation.expansionParent(0)[1]

  result = EditorViewComponent(
    id: id,
    path: canonicalPath, # TODO: fix this and .name , maybe use this for actual path, for asm files now this seems == to name, think of something here
    line: line,
    lang: lang,
    name: editorName,
    # lowLevel: lowLevel,
    editorView: editorView,
    testDom: JsAssoc[int, kdom.Node]{},
    testLines: JsAssoc[int, FlowLine]{},
    tokens: JsAssoc[int, JsAssoc[cstring, int]]{},
    decorations: @[],
    whitespace: Whitespace(character: WhitespaceSpaces, width: 2),
    encoding: cstring"UTF-8",
    lastMouseMoveLine: -1,
    isExpansion: isExpansion,
    parentLine: parentLine,
    traces: JsAssoc[int, TraceComponent]{},
    expanded: JsAssoc[int, EditorViewComponent]{},
    # monacoJsonSchemes: JsAssoc[cstring, js]{},
    service: data.services.editor,
    viewZones: JsAssoc[int, int]{},
    diffViewZones: JsAssoc[int, MultilineZone]{},
    diffEditors: JsAssoc[int, MonacoEditor]{},
    lastScrollFireTime: now())
  if not isExpansion:
    result.topLevelEditor = result
  # else: nil # will be assigned after
  data.ui.editors[editorName] = result
  when defined(ctRenderer):
    data.registerComponent(result, Content.EditorView)

proc makeCalltraceComponent*(data: Data, id: int): CalltraceComponent =
  result = CalltraceComponent(
    id: id,
    searchResults: @[],
    service: data.services.calltrace,
    debugger: data.services.debugger,
    expandedValues: JsAssoc[cstring, CallExpandedValuesComponent]{},
    callLines: @[],
    args: JsAssoc[cstring, seq[CallArg]]{},
    returnValues: JsAssoc[cstring, Value]{},
    lineIndex: JsAssoc[cstring, int]{},
    rawIgnorePatterns: "",
    loadedCallKeys: JsAssoc[cstring, int]{},
    callsByLine: @[],
    forceCollapse: false,
    depthStart: 0,
    coordinates: @[],
    width: "300",
    callValuePosition: JsAssoc[cstring, float]{},
    config: Config(calltrace: true), #TODO: For now hardcoded
    usesMaterializedTracesTrace: true, #TODO: For now hardcoded needs to be set dynamically to the component
    asyncFlowMode: afmReal,
    continuationLinks: @[],
    asyncThreads: @[],
    continuationsByCallKey: JsAssoc[cstring, ContinuationLinkInfo]{},
  )
  when defined(ctRenderer):
    data.registerComponent(result, Content.Calltrace)

proc makeAgentActivityComponent*(data: Data, id: int): AgentActivityComponent =
  result = AgentActivityComponent(
    id: id,
    shell: ShellComponent(
      id: 0,
      events: JsAssoc[int, JsAssoc[int, SessionEvent]]{},
      eventContainers: JsAssoc[int, kdom.Node]{},
      eventsDoms: JsAssoc[int, kdom.Node]{},
      lineHeight: 18,
      buffer: ShellBuffer(),
      themes: JsAssoc[cstring, ShellTheme]{
        "mac_classic": ShellTheme( background: "white", foreground: "black"),
        "default_white": ShellTheme( background: "#F5F5F5", foreground: "#6e6e6e"),
        "default_black": ShellTheme( background: "#black", foreground: "white"),
        "default_dark": ShellTheme( background: "#1e1f26", foreground: "#8e8f92"),
      }
    ),
    expandControl: @[],
    # messages: JsAssoc[cstring, AgentMessage]{},
    messageOrder: @[],
    terminals: JsAssoc[cstring, AgentTerminal]{},
    terminalOrder: @[],
    sessionId: cstring"",
    pendingSessionId: cstring(fmt"agent-session-{id}"),
    pendingPrompts: @[],
    promptInFlight: false,
    messageBuffers: JsAssoc[cstring, cstring]{},
    sessionMessageIds: JsAssoc[cstring, seq[AgentMessage]]{},
    diffEditors: JsAssoc[cstring, DiffEditor]{},
    workspaceDir: cstring"",
    acpInitSent: false,
    acpInitFailed: false,
    activeAgentMessageId: cstring""
  )
  when defined(ctRenderer):
    data.registerComponent(result, Content.AgentActivity)

proc makeFilesystemComponent*(data: Data, id: int): FilesystemComponent =
  result = FilesystemComponent(
    id: id,
    service: data.services.editor,
    forceRedraw: true,)
  when defined(ctRenderer):
    data.registerComponent(result, Content.Filesystem)

proc makeVerificationComponent*(data: Data, id: int): VerificationComponent =
  ## VN-M5. See `VerificationComponent`: a carrier, with no state of its own.
  result = VerificationComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.Verification)

proc makeUnifiedDiffComponent*(data: Data, id: int): UnifiedDiffComponent =
  ## One unified-diff editor tab.  ``diffTarget`` is filled in by
  ## ``openLayoutTab`` from the layout path the request carried, which is also
  ## the tab's reuse key.
  result = UnifiedDiffComponent(
    id: id,
    diffTarget: cstring"",
    reviewBacked: false,
    initialized: false,
    editorInitialized: false,
    lineLabels: @[])
  when defined(ctRenderer):
    data.registerComponent(result, Content.UnifiedDiff)

proc fileClickOpensFullFile(data: Data): bool =
  ## The configuration's `vcs.fileClickOpensFullFile` (VCS-Panel.md,
  ## "Configuration"); false when the config file has no `vcs:` entry.
  not data.config.isNil and not data.config.vcs.isNil and
    data.config.vcs.fileClickOpensFullFile

proc makeVCSComponent*(data: Data, id: int): VCSComponent =
  result = VCSComponent(
    id: id,
    # The View mode toggle starts where the configuration puts it.
    openFileMode: data.fileClickOpensFullFile(),
    currentBranch: cstring"",
    branches: @[],
    commits: @[],
    changedFiles: @[],
    selectedCommitIndices: @[],
    lastClickedCommitIndex: -1,
    branchDropdownOpen: false,
    initialized: false,
    isGitRepo: false,
    errorMessage: cstring"")
  when defined(ctRenderer):
    data.registerComponent(result, Content.VCS)

proc makeScratchpadComponent*(data: Data, id: int): ScratchpadComponent =
  result = ScratchpadComponent(
    id: id,
    service: data.services.debugger,
  )
  when defined(ctRenderer):
    data.registerComponent(result, Content.Scratchpad)

proc makeRequestPanelComponent*(data: Data, id: int): RequestPanelComponent =
  result = RequestPanelComponent(
    id: id,
    panelState: RequestPanelState(
      requests: @[],
      selectedIndex: -1,
      filterMethod: cstring"",
      filterStatus: cstring"",
      searchText: cstring"",
    ),
  )
  when defined(ctRenderer):
    data.registerComponent(result, Content.RequestPanel)

func setId*(c: ChartComponent, id: int) =
  c.chartId = id

proc makeChartComponent*(data:Data): ChartComponent =
  result = ChartComponent(
    data: data,
    datasets: @[],
    lineDatasetIndices: JsAssoc[cstring, int]{},
    lineDatasetValues: JsAssoc[cstring, seq[Value]]{},
    expressions: @[],
    pieLabels: @[],
    pieValues: @[])

proc makeFlowComponent(data: Data, position: int): FlowComponent =
  FlowComponent(
    # api: self.api,
    # id: self.id,
    flow: nil,
    # tab: self.tabInfo,
    # location: location,
    multilineZones: JsAssoc[int, MultilineZone]{},
    flowDom: JsAssoc[int, kdom.Node]{},
    shouldRecalcFlow: false,
    flowLoops: JsAssoc[int, FlowLoop]{},
    flowLines: JsAssoc[int, FlowLine]{},
    activeStep: FlowLayoutStep(rrTicks: -1),
    selectedLine: -1,
    selectedLineInGroup: -1,
    selectedStepCount: -1,
    lineHeight: 20,
    # multilineFlowLines: multilineFlowLines(),
    multilineValuesDoms: JsAssoc[int, JsAssoc[cstring, kdom.Node]]{},
    loopLineSteps: JsAssoc[int, int]{},
    inlineDecorations: JsAssoc[int, InlineDecorations]{},
    # editorUI: self,
    # editor: self.service,
    # service: self.data.services.flow,
    # data: self.data,
    lineGroups: JsAssoc[int, Group]{},
    status: FlowUpdateState(kind: FlowWaitingForStart),
    statusWidget: nil,
    # `sliderWidgets` used to be initialised here too.  Nothing ever wrote to
    # it, so every reader was an unconditional no-op; removed with the #562
    # fix — see the note at the sibling construction site in `ui/editor.nim`.
    lineWidgets: JsAssoc[int, js]{},
    multilineWidgets: JsAssoc[int, JsAssoc[cstring, js]]{},
    stepNodes: JsAssoc[int, kdom.Node]{},
    loopStates: JsAssoc[int, LoopState]{},
    viewZones: JsAssoc[int, int]{},
    loopViewZones: JsAssoc[int, int]{},
    loopColumnMinWidth: 15,
    shrinkedLoopColumnMinWidth: 8,
    pixelsPerSymbol: 8,
    distanceBetweenValues: 10,
    distanceToSource: 50,
    inlineValueWidth: 80,
    bufferMaxOffsetInPx: 300,
    maxWidth: 0,
    modalValueComponent: JsAssoc[cstring, ValueComponent]{},
    valueMode: BeforeValueMode,
    position: position,
    pendingRenderTimerId: -1
  )

proc makeTraceComponent*(data: Data, editorUI: EditorViewComponent = nil, name: cstring = "", line: int = 0): TraceComponent = # editorUI: EditorViewComponent, name: cstring,
  # let offset =
  #   if editorUI.lang == LangAsm:
  #     editorUI.tabInfo.instructions.instructions[line - 1].offset
  #   else:
  #     NO_OFFSET
  # let traceId = 0 # data.services.trace.tracePID

  let id = data.services.trace.tracePID
  data.services.trace.tracePID += 1

  result = TraceComponent(
    id: id,
    lineCount: 1,
    resultsHeight: 36,
    name: name,
    line: line,
    tracepoint: Tracepoint(
      tracepointId: id,
      mode: TracInlineCode,
      name: name,
      line: line,
      # offset: offset,
      # lang: editorUI.lang, # TODO: Fix this after extension implementation
      expression: "",
      lastRender: 0,
      results: @[],
      tracepointError: ""),
    chart: makeChartComponent(data),
    editorUI: editorUI,
    service: data.services.trace,
    editorWidth: 50,
    traceHeight: 210,
    dataTable: DataTableComponent(rowHeight: 30, inputFieldChange: false))

  result.chart.setId(data.ui.idMap["chart"])
  data.ui.idMap["chart"] = data.ui.idMap["chart"] + 1
  data.ui.editors[name].traces[line] = result
  when defined(ctRenderer):
    data.registerComponent(result, Content.Trace)

proc makeMenuComponent*(data: Data): MenuComponent =
  result = MenuComponent(
    id: data.generateId(Content.Menu),
    elements: MenuData(),
    vm: newMenuVM(),
    activePathWidths: JsAssoc[int,int]{},
    activePathOffsets: JsAssoc[int,int]{},
    prepared: @[],
    nameMap: JsAssoc[cstring, ClientAction]{},
    service: data.services.editor,
    iconWidth: 24,
    mainMenuWidth: 18,
    folderArrowCharWidth: 2)
  data.ui.menu = result
  when defined(ctRenderer):
    data.registerComponent(result, Content.Menu)

proc makeReplComponent*(data: Data, id: int): ReplComponent =
  result = ReplComponent(
    id: id,
    service: data.services.debugger,
    history: @[])
  when defined(ctRenderer):
    data.registerComponent(result, Content.Repl)

proc makeTerminalOutputComponent*(data: Data, id: int): TerminalOutputComponent =
  result = TerminalOutputComponent(
    id: id,
    cachedLines: JsAssoc[int, seq[TerminalEvent]]{},
    cachedEvents: @[],
    lineEventIndices: JsAssoc[int, int]{},
    service: data.services.eventLog,
    initialUpdate: true,
    usesMaterializedTracesTrace: true, #TODO: For now hardcoded needs to be set dynamically to the component
  )
  when defined(ctRenderer):
    data.registerComponent(result, Content.TerminalOutput)

proc makeCommandPaletteComponent*(data: Data): CommandPaletteComponent =
  result = CommandPaletteComponent(
    id: data.generateId(Content.CommandPalette),
    interpreter: CommandInterpreter(
      data: data,
      commands: JsAssoc[cstring, Command]{},
      commandsPrepared: @[],
      files: JsAssoc[cstring, cstring]{},
      filesPrepared: @[],
      symbols: JsAssoc[cstring, seq[Symbol]]{},
      symbolsPrepared: @[]),
    inputValue: cstring(""),
    inputPlaceholder: cstring(""))
  data.ui.commandPalette = result
  when defined(ctRenderer):
    data.registerComponent(result, Content.CommandPalette)

proc makeNoSourceComponent*(data: Data, id: int, noInfoMessage: cstring): NoSourceComponent =
  result = NoSourceComponent(
    id: id,
    message: noInfoMessage)
  when defined(ctRenderer):
    data.registerComponent(result, Content.NoInfo)

proc makeLowLevelCodeComponent*(data: Data, id: int): LowLevelCodeComponent =
  result = LowLevelCodeComponent(id: id)

  when defined(ctRenderer):
    data.registerComponent(result, Content.LowLevelCode)

proc openLowLevelCode*(data: Data) =
  if data.ui.componentMapping[Content.LowLevelCode].len() > 0:
    data.redraw()
  else:
    var lowLevelComponent = data.makeLowLevelCodeComponent(data.generateId(Content.LowLevelCode))
    data.openLayoutTab(Content.LowLevelCode, lowLevelComponent.id)

proc makeStepListComponent*(data: Data, id: int): StepListComponent =
  result = StepListComponent(
    id: id,
    lineSteps: @[],
    # startStepLineIndex: 0,
    # totalStepsCount: 0,
    # lastScrollFireTime: 0,
    service: data.services.flow)
  when defined(ctRenderer):
    data.registerComponent(result, Content.StepList)

proc makeAgentWorkspaceComponent*(data: Data, id: int): AgentWorkspaceComponent =
  ## Create a new AgentWorkspaceComponent.
  ## The component starts with an empty file list and waits for DeepReview
  ## notifications from the agent runtime to populate the workspace view.
  result = AgentWorkspaceComponent(
    id: id,
    viewState: WorkspaceViewState(
      activeView: AgentWorkspace,
      agentWorkspacePath: cstring"",
      agentSessionId: cstring""
    ),
    progress: AgentProgress(
      state: AgentIdle,
      taskName: cstring"",
      milestonesCompleted: 0,
      milestonesTotal: 0,
      currentMilestone: cstring"",
      milestones: @[]
    ),
    drSummary: ActivityDeepReviewSummary(
      totalLinesCovered: 0,
      totalLinesUncovered: 0,
      coveragePercent: 0.0,
      testsRun: 0,
      testsPassed: 0,
      testsFailed: 0,
      functionsTraced: 0,
      lastUpdatedMs: 0
    ),
    fileEntries: @[],
    selectedFileIndex: 0,
    editorInitialized: false,
    currentDecorationIds: jsNull,
    notifications: @[],
    coverageOverlayEnabled: true
  )
  when defined(ctRenderer):
    data.registerComponent(result, Content.AgentWorkspace)

proc makeCaptionBarProgressComponent*(data: Data, id: int): CaptionBarProgressComponent =
  ## Create a new CaptionBarProgressComponent.
  ## Starts in the idle state until the agent runtime sends progress updates.
  result = CaptionBarProgressComponent(
    id: id,
    progress: AgentProgress(
      state: AgentIdle,
      taskName: cstring"",
      milestonesCompleted: 0,
      milestonesTotal: 0,
      currentMilestone: cstring"",
      milestones: @[]
    ),
    viewState: WorkspaceViewState(
      activeView: UserWorkspace,
      agentWorkspacePath: cstring"",
      agentSessionId: cstring""
    ),
    animationFrame: 0,
    expanded: false,
    lastUpdateMs: 0
  )
  when defined(ctRenderer):
    data.registerComponent(result, Content.CaptionBarProgress)

## ``makeFrameViewerComponent`` was retired in M3 — Content.FrameViewer is no
## longer a registered pane.  The Video Player pane now owns the rendered
## frame and wraps the same ``FrameViewerVM`` for data loading.  The
## ``FrameViewerComponent`` type definition is kept in ``types.nim`` so legacy
## persisted layouts can still parse without throwing during the transition.

proc makePixelHistoryComponent*(data: Data, id: int): PixelHistoryComponent =
  result = PixelHistoryComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.PixelHistory)

proc makeCellHistoryComponent*(data: Data, id: int): CellHistoryComponent =
  result = CellHistoryComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.CellHistory)

proc makeValueOriginComponent*(data: Data, id: int): ValueOriginComponent =
  result = ValueOriginComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.ValueOrigin)

proc makeShaderDebugComponent*(data: Data, id: int): ShaderDebugComponent =
  result = ShaderDebugComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.ShaderDebug)

proc makeVideoPlayerComponent*(data: Data, id: int): VideoPlayerComponent =
  result = VideoPlayerComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.VideoPlayer)

proc makeAgentActivityDeepReviewComponent*(data: Data, id: int): AgentActivityDeepReviewComponent =
  ## Create the review's Agent Activity pillar pane.
  ##
  ## It has no state of its own since AA-1 deleted the DeepReview roll-up;
  ## the factory survives so a layout persisted by an older build — the only
  ## thing that hosts this content id, since no shipped layout declares it —
  ## still constructs and renders an empty pane instead of raising out of
  ## ``makeComponent``.
  result = AgentActivityDeepReviewComponent(id: id)
  when defined(ctRenderer):
    data.registerComponent(result, Content.AgentActivityDeepReview)

when defined(ctRenderer):
  data.ui = Components(
    editors: JsAssoc[cstring, EditorViewComponent]{},
    idMap: JsAssoc[cstring, int]{value: 0, chart: 0},
    layoutSizes: LayoutSizes(startSize: true),
    monacoEditors: @[],
    traceMonacoEditors: @[],
    fontSize: DefaultEditorFontSize,
    editModeHiddenPanels: @[],
    editModeLayout: nil,
    activeAgentSessionId: cstring"")
    # mode: CalltraceMode)

  for content in Content:
    data.ui.componentMapping[content] = JsAssoc[int, Component]{}
    data.ui.openComponentIds[content] = @[]

proc makeComponent*(data: Data, content: Content, id: int, path: cstring = "", noInfoMessage: cstring = ""): Component =
  case content:
  # singletons
  # The debugger toolbar is not a component: its state is the session's
  # `DebugControlsVM` and the menu shell renders it (`ui/debug_toolbar`).
  of Content.Debug:           nil
  of Content.Build:           data.makeBuildComponent()
  of Content.BuildErrors:     data.makeErrorsComponent()
  of Content.Status:          data.makeStatusComponent(
    data.buildComponent(0), data.errorsComponent(0), data.ui.searchResults) # TODO: fix components id
  of Content.SearchResults:   data.makeSearchResultsComponent()
  of Content.Menu:            data.makeMenuComponent()
  of Content.WelcomeScreen:   data.makeWelcomeScreenComponent()
  of Content.CommandPalette:  data.makeCommandPaletteComponent()
  of Content.NoInfo:          data.makeNoSourceComponent(id, noInfoMessage)
  of Content.EditorView:      data.makeEditorViewComponent(
    id, path, 1, "", EditorView.ViewSource, false, types.Location(), fromPath(path))
  # non-singleton
  of Content.EventLog:        data.makeEventLogComponent(id)
  of Content.State:           data.makeStateComponent(id)
  of Content.Calltrace:       data.makeCalltraceComponent(id)
  of Content.Filesystem:      data.makeFilesystemComponent(id)
  of Content.Scratchpad:      data.makeScratchpadComponent(id)
  of Content.Repl:            data.makeReplComponent(id)
  of Content.TraceLog:        data.makeTraceLogComponent(id)
  of Content.TestResults:     data.makeTestResultsComponent(id)
  of Content.CI:              data.makeCIComponent(id)
  of Content.CiLog:           data.makeCiLogTabComponent(id)
  of Content.Constraints:     data.makeConstraintsComponent(id)
  of Content.SequenceDiagram: data.makeSequenceDiagramComponent(id)
  of Content.ExtensionsPage:  data.makeExtensionsPageComponent(id)
  of Content.Notifications:   data.makeNotificationsComponent(id)
  of Content.TerminalOutput:  data.makeTerminalOutputComponent(id)
  of Content.Shell:           data.makeShellComponent(id)
  of Content.StepList:        data.makeStepListComponent(id)
  of Content.LowLevelCode:    data.makeLowLevelCodeComponent(id)
  of Content.AgentActivity:   data.makeAgentActivityComponent(id)
  of Content.AgentWorkspace:  data.makeAgentWorkspaceComponent(id)
  of Content.CaptionBarProgress: data.makeCaptionBarProgressComponent(id)
  # Content.FrameViewer dispatch removed in M3 — see the comment above
  # ``makePixelHistoryComponent``.  If a stale layout still references the
  # FrameViewer content id, ``makeComponent`` falls through to the catch-all
  # ``raise`` branch below; the additive walker ensures fresh sessions never
  # emit one.
  of Content.PixelHistory:    data.makePixelHistoryComponent(id)
  of Content.CellHistory:     data.makeCellHistoryComponent(id)
  of Content.ValueOrigin:     data.makeValueOriginComponent(id)
  of Content.ShaderDebug:     data.makeShaderDebugComponent(id)
  of Content.VideoPlayer:     data.makeVideoPlayerComponent(id)
  of Content.AgentActivityDeepReview: data.makeAgentActivityDeepReviewComponent(id)
  of Content.RequestPanel:    data.makeRequestPanelComponent(id)
  of Content.VCS:             data.makeVCSComponent(id)
  of Content.UnifiedDiff:     data.makeUnifiedDiffComponent(id)
  of Content.Verification:    data.makeVerificationComponent(id)
  of Content.PointList:       data.makePointListComponent(id)
  else:
    raise newException(ValueError, &"Could not create a component. Unexpected content {content} type was given.")

when defined(ctRenderer):
  data.services.eventLog.data = data
  data.services.debugger.data = data
  data.services.editor.data = data
  data.services.calltrace.data = data
  data.services.history.data = data
  data.services.flow.data = data
  data.services.eventLog.debugger = data.services.debugger
  data.services.search.data = data

  block:
    let emptyCache = JsAssoc[cstring, JsAssoc[cstring, Future[JsObject]]]{}
    data.asyncSendCache = emptyCache

# example - if it is an event log component content will be set to 8 which coresponds to Content enumeration in types.nim
proc openPanel*(
  data: Data,
  content: Content,
  componentId: int,
  parent: GoldenContentItem,
  label: cstring,
  isEditor: bool,
  editorView: EditorView = ViewSource,
  noInfoMessage: cstring): GoldenContentItem =
  # works for non-viewer tabs, TODO?
  # cdebug "tabs: openPanel " & label & " " & $content & " " & $editorView

  let componentName = if isEditor and content == Content.EditorView: cstring"editorComponent" else: cstring"genericUiComponent"

  var itemConfig = GoldenLayoutConfig(
    `type`: cstring"component",
    componentName: componentName,
    componentState: GoldenItemState(
      id: componentId,
      label: label,
      content: content,
      fullPath: label,
      name: label,
      editorView: editorView,
      isEditor: content in {Content.EditorView},
      noInfoMessage: noInfoMessage
    )
  )

  var contentItem: GoldenContentItem

  try:
    let index =
      if parent.contentItems.len == 0:
        0
      else:
        parent.contentItems.len

    let resolvedConfig = data.ui.contentItemConfig.resolve(itemConfig)
    contentItem = data.ui.layout.createAndInitContentItem(resolvedConfig, parent)
    discard parent.addChild(contentItem, index)
  except:
    cerror "tabs: panel: " & getCurrentExceptionMsg()
    raise newException(CatchableError, "Not able to add a new panel")

  return contentItem

proc convertComponentLabel*(content: Content, id: int): cstring =
  cstring(&"{($content)[0].toLowerAscii()}{($content).substr(1)}Component-{id}")

proc openNewLayoutContainer*(data: Data, itemType: cstring, isEditor: bool = false): GoldenContentItem =
  var index: int

  # A NIL LAYOUT IS A NIM ERROR HERE, not a JavaScript one thirty frames later.
  #
  # `data.ui.layout.groundItem` on a nil layout raises a native `TypeError`,
  # which no `except CatchableError` in this file catches and which therefore
  # surfaced as an uncaught page error with the editor pane missing. Raising a
  # Nim exception instead puts it inside `openLayoutTab`'s existing handler,
  # so the failure is logged with the panel it was for and the rest of the
  # session keeps its layout.
  if data.ui.layout.isNil or data.ui.layout.groundItem.isNil or
     data.ui.layout.groundItem.contentItems.len == 0:
    raise newException(ValueError,
      "no GoldenLayout ground item; a panel cannot be opened yet")

  let parent = data.ui.layout.groundItem
                             .contentItems[0]

  if isEditor:
    index = 1
  else:
    index += parent.contentItems.len

  let config = GoldenLayoutConfig(
    `type`: itemType,
    content: @[]
  )

  # THE EDITOR GETS THE SPACE THE LAYOUT LEFT FOR IT.
  #
  # `src/config/default_layout.json` has no editor component in it, and it
  # cannot: `sanitizeLayoutConfig` strips per-trace editor tabs on save, so a
  # declared editor stack would be emptied and dropped the first time a layout
  # was persisted (an empty stack is a config GoldenLayout rejects outright —
  # `Stack.init`'s activeItemIndex range check). The editor's container is
  # therefore always created here, at index 1, between the Filesystem column
  # and whatever follows.
  #
  # Created with NO SIZE, GoldenLayout gives it an equal share of the row.
  # Measured on a first-ever edit-mode launch, where the replay-only middle
  # column has been hidden and only the 20% Filesystem column survives: the
  # editor took 50%, the file tree took 50%, and §1a's 20/55/25 was nowhere.
  # A desktop `ct edit <folder>` on a machine with no saved edit layout hits
  # exactly the same path, so this is a shared defect and not a web one.
  #
  # The remainder of the sizes the layout DECLARED is the right number, and it
  # is the layout's own statement rather than a constant invented here: with
  # the Filesystem column at 20% and the NS9 panes' column at 25%, the editor
  # is 55%, which is §1a's figure arrived at rather than copied. When the
  # layout does not declare sizes for every top-level child the question has
  # no answer and this leaves GoldenLayout's behaviour alone.
  let resolvedConfig = data.ui.contentItemConfig.resolve(config)

  let contentItem = data.ui.layout.createAndInitContentItem(resolvedConfig, parent)

  discard parent.addChild(contentItem, index)

  # ...AND THEN TAKE THE WIDTH BACK, because `addChild` just threw it away.
  #
  # GoldenLayout's `RowOrColumn.addChild` does not read the size the config
  # asked for. It assigns `(1 / contentItems.length) * 100` to the new item and
  # scales every sibling by `(100 - newItemSize) / 100`
  # (`node_modules/golden-layout/dist/esm/ts/items/row-or-column.js:103-117`).
  # So a third child always arrives at 33.3% whatever it was created with —
  # measured on the deployed `/noir` as 29.3 / 33.0 / 36.6 where the layout
  # declares 20 / 55 / 25.
  #
  # Setting `size` afterwards and calling `updateSize` is how the same file
  # does it, so this is GoldenLayout's own mechanism rather than a workaround
  # around it. The siblings keep their RELATIVE proportions and are scaled into
  # what is left, which is what makes this a redistribution and not a second
  # layout: a user who has dragged a splitter still gets their ratio back,
  # narrowed.
  #
  # Guarded and total: a GoldenLayout without `updateSize`, a row whose
  # siblings report no size, or an editorAreaPercent of 0 all leave the tree
  # exactly as `addChild` left it.
  if isEditor and data.ui.editorAreaPercent > 0 and
     data.ui.editorAreaPercent < 100:
    let wanted = data.ui.editorAreaPercent
    {.emit: """
    try {
      var parent_ = `parent`;
      var added_ = `contentItem`;
      var kids_ = parent_ && parent_.contentItems;
      if (kids_ && kids_.length > 1) {
        var others_ = 0;
        for (var i_ = 0; i_ < kids_.length; i_++) {
          if (kids_[i_] !== added_) { others_ += Number(kids_[i_].size) || 0; }
        }
        if (others_ > 0) {
          var scale_ = (100 - `wanted`) / others_;
          for (var j_ = 0; j_ < kids_.length; j_++) {
            kids_[j_].size = (kids_[j_] === added_)
              ? `wanted`
              : (Number(kids_[j_].size) || 0) * scale_;
          }
          if (typeof parent_.updateSize === 'function') {
            parent_.updateSize(false);
          }
        }
      }
    } catch (e) {
      console.warn('layout: could not apply the editor width: ' +
        (e && e.message ? e.message : String(e)));
    }
    """.}

  return cast[GoldenContentItem](data.ui.layout.groundItem
                                               .contentItems[0]
                                               .contentItems[index])

proc removeEditorFromClosedTabs*(data: Data, path: cstring) =
  let editorService = data.services.editor

  if editorService.closedTabs.len == 0:
    return

  var editorPathIndex = -1
  for i, tab in editorService.closedTabs:
    if tab.name == path:
      editorPathIndex = i
      break

  if editorPathIndex != -1:
    editorService.closedTabs.delete(editorPathIndex)

proc removeEditorFromLoading*(data: Data, path: cstring) =
  let editorService = data.services.editor

  if editorService.loading.len == 0:
    return

  let editorPathIndex = editorService.loading.find(path)

  if editorPathIndex != -1:
    editorService.loading.delete(editorPathIndex)

proc isAttachedToLayout*(item: GoldenContentItem, layout: GoldenLayout): bool =
  ## Traverses the parent chain from the given item up to the root.
  ## Checks if the item is actually connected to the layout's ground item
  ## by verifying that each parent actually contains the current item in its
  ## contentItems array.
  if item.isNil or layout.isNil:
    return false
  var curr = item
  while not curr.isNil:
    if curr == layout.groundItem:
      return true
    let parent = curr.parent
    if parent.isNil:
      return false
    # Check if parent actually contains curr in its contentItems
    var found = false
    for child in parent.contentItems:
      if child == curr:
        found = true
        break
    if not found:
      return false
    curr = parent
  return false

proc hasActiveOpenEditors*(data: Data): bool =
  ## Returns true if there is at least one EditorView or NoInfo component
  ## that is currently attached to the GoldenLayout tree.
  for content in [Content.EditorView, Content.NoInfo]:
    let openIds = data.ui.openComponentIds[content]
    let mapping = data.ui.componentMapping[content]
    for id in openIds:
      if mapping.hasKey(id):
        let comp = mapping[id]
        if not comp.isNil and not comp.layoutItem.isNil:
          if isAttachedToLayout(comp.layoutItem, data.ui.layout):
            return true
  return false


proc openNativeLayoutTab(
  data: Data,
  dock: NativeDock,
  content: Content,
  id: int,
  isEditor: bool,
  layoutPath: cstring,
  editorView: EditorView,
  noInfoMessage: cstring
) =
  ## `openLayoutTab` on the native layout renderer (`ui/native_dock`): the
  ## same reuse rules and the same component, placed where GoldenLayout's API
  ## would put it (`NativeDock.openPane`).
  if content == Content.EditorView:
    let open = dock.findPaneByLabel(content, layoutPath)
    if not open.isNil:
      dock.activatePane(open)
      return
  elif opensAsIndependentTab(content, isEditor):
    for _, comp in data.ui.componentMapping[content]:
      if not comp.isNil and comp.independentTabPath == layoutPath:
        let open = dock.findPane(content, comp.id)
        if not open.isNil:
          dock.activatePane(open)
          return
  elif content != Content.AgentActivity:
    for compId, comp in data.ui.componentMapping[content]:
      let open = dock.findPane(content, compId)
      if not open.isNil:
        dock.activatePane(open)
        return

  let comp =
    if isEditor and data.ui.editors.hasKey(layoutPath):
      data.ui.editors[layoutPath]
    else:
      let c = data.makeComponent(content,
        if id != -1: id else: data.generateId(content), layoutPath)
      if content == Content.UnifiedDiff:
        cast[UnifiedDiffComponent](c).diffTarget = layoutPath
      elif content == Content.CiLog:
        cast[CiLogTabComponent](c).logUri = layoutPath
      c
  if content == Content.NoInfo:
    cast[NoSourceComponent](comp).message = noInfoMessage
  let label =
    if content == Content.EditorView: layoutPath
    else: convertComponentLabel(content, comp.id)
  let state = GoldenItemState(
    id: comp.id, label: label, content: content, fullPath: label, name: label,
    editorView: editorView,
    isEditor: isEditor and content == Content.EditorView,
    noInfoMessage: noInfoMessage)
  let inEditorArea = content in {Content.EditorView, Content.NoInfo} or
    opensAsIndependentTab(content, isEditor)
  discard dock.openPane(state, paneOfContent(ord(content)).get(paneEditor),
                        inEditorArea, float(data.ui.editorAreaPercent))

proc openLayoutTab*(
  data: Data,
  content: Content,
  id: int = -1,
  isEditor: bool = false,
  path: cstring = "",
  editorView: EditorView = ViewSource,
  noInfoMessage: cstring = ""
) =
  let layoutPath = editorTabPath(path, editorView)

  # If this panel lives in the auto-hide state (e.g. BUILD, PROBLEMS,
  # SEARCH RESULTS), show it via the auto-hide overlay instead of
  # trying to activate or create a GL tab.
  #
  # The match must be on the *document* the request names, not on the content
  # kind: `Content.EditorView` has one instance per open file and a VCS diff tab
  # one per target.  Matching on the kind alone meant that pinning a single
  # editor made every later "open a file" request resolve to that one panel, so
  # no other file could be opened again, and each request turned into a
  # `showOverlay` toggle that rebuilt the auto-hide edge strip.  See
  # `findPanelToRevealOnOpen` / `revealsPinnedPanel`.
  if not autoHideState.isNil:
    let autoHidePanel = autoHideState.findPanelToRevealOnOpen(
      content, isEditor, layoutPath)
    if not autoHidePanel.isNil:
      # `revealOverlay`, not `showOverlay`: an open request must never toggle a
      # panel closed, and this path fires repeatedly (every debugger step
      # re-opens the current source file).
      revealOverlay(autoHidePanel)
      return

  # The native layout renderer places the pane itself.
  let dock = data.nativeDockOf()
  if not dock.isNil:
    data.openNativeLayoutTab(dock, content, id, isEditor, layoutPath,
                             editorView, noInfoMessage)
    return

  var parent: GoldenContentItem
  let similarComponents = data.ui.componentMapping[content]
  let openSimilarComponentsTabs = data.ui.openComponentIds[content]

  # Reuse rules, in two flavours.
  #
  # A panel asked for with `isEditor` is an editor-area *document* keyed by the
  # thing it displays (the VCS panel's per-target diff tabs), so it is reused
  # only when a tab for the SAME target is already open; anything else gets a
  # new tab.  Every other panel kind is a singleton: asking for it while it is
  # on screen just focuses it.
  #
  # Before this distinction existed the singleton rule was applied to VCS diff
  # tabs too.  The docked VCS panel is component 0 and is always attached, so
  # every `View Diff` click re-activated the already-active VCS panel and
  # returned — silently, with no tab and no error (issues #561, #611).
  if opensAsIndependentTab(content, isEditor):
    for _, comp in data.ui.componentMapping[content]:
      if not comp.isNil and not comp.layoutItem.isNil and
        comp.independentTabPath == layoutPath and
        isAttachedToLayout(comp.layoutItem, data.ui.layout):
          comp.layoutItem.parent.setActiveContentItem(comp.layoutItem)
          return
  elif content != Content.EditorView and
    content != Content.AgentActivity and
    data.ui.componentMapping[content].len() > 0 and
    not data.ui.componentMapping[content][0].layoutItem.isNil and
    not data.ui.componentMapping[content].toJs[0].isUndefined and
    isAttachedToLayout(data.ui.componentMapping[content][0].layoutItem, data.ui.layout):
      data.ui.componentMapping[content][0].
        layoutItem.parent.setActiveContentItem(
          data.ui.componentMapping[content][0].layoutItem)
      return

  # Group a new panel with an already-open panel of the same kind.
  #
  # An independent editor-area tab may only join another *independent* tab.
  # Grouping it with the docked singleton would drop it into the sidebar stack
  # the singleton lives in, which is precisely the placement `isEditor` asks us
  # to avoid.
  let wantsIndependentTab = opensAsIndependentTab(content, isEditor)
  var similarParent: GoldenContentItem = nil
  if similarComponents.len > 0 and openSimilarComponentsTabs.len > 0:
    for i in countdown(openSimilarComponentsTabs.len - 1, 0):
      let similarId = openSimilarComponentsTabs[i]
      if similarComponents.hasKey(similarId):
        let comp = similarComponents[similarId]
        if not comp.isNil and not comp.layoutItem.isNil and isAttachedToLayout(comp.layoutItem, data.ui.layout):
          if wantsIndependentTab and comp.independentTabPath.len == 0:
            continue
          similarParent = cast[GoldenContentItem](comp.layoutItem.parent)
          break

  if not similarParent.isNil:
    parent = similarParent
  else:
    # `openNewLayoutContainer` raises when GoldenLayout has no ground item —
    # which happens when a panel is requested before the layout finished
    # mounting. Handled HERE rather than left to propagate: the two call sites
    # below sit inside `makeEditorViewDetailed`, which runs inside an `async`
    # proc, so an escaping exception would reject a promise nobody awaits and
    # the pane would go missing with nothing logged. That is the shape of the
    # defect this handler was added for.
    try:
      let hasOpenEditors = data.hasActiveOpenEditors()
      if (content == Content.EditorView or content == Content.NoInfo or wantsIndependentTab) and
        not data.ui.editorPanels[EditorView.ViewSource].isNil and
        hasOpenEditors:
        let activeEditorPanel = data.ui.editorPanels[EditorView.ViewSource]
        if isAttachedToLayout(activeEditorPanel, data.ui.layout):
          parent = activeEditorPanel
        else:
          parent = data.openNewLayoutContainer(cstring"stack", isEditor)
          if content == Content.EditorView:
            data.ui.editorPanels[EditorView.ViewSource] = parent
      elif content == Content.CellHistory:
        # Terminal-Output-Pane.md §5.1: additive Cell History tab opens in
        # GoldenLayout's state stack beside Variables / Watch.
        var stateParent: GoldenContentItem = nil
        if data.ui.componentMapping[Content.State].len() > 0:
          for _, stateComp in data.ui.componentMapping[Content.State]:
            if not stateComp.isNil and not stateComp.layoutItem.isNil and
               isAttachedToLayout(stateComp.layoutItem, data.ui.layout):
              stateParent = cast[GoldenContentItem](stateComp.layoutItem.parent)
              break
        if not stateParent.isNil:
          parent = stateParent
        else:
          parent = data.openNewLayoutContainer(cstring"stack", isEditor)
      elif content == Content.ValueOrigin:
        # D-119 (Nikolay, 2026-12-25): Value origin opens as a pane of its
        # own, in a new stack right after the stack that holds Variables —
        # beside it, not as a tab over it, so the variables stay in view while
        # a hop is followed (a click on a hop seeks, and Variables shows the
        # values there). Its room comes from the panes of that row (or column)
        # alone, the way GoldenLayout sizes any added child; the rest of the
        # window keeps its widths. Once open it is an ordinary pane: dragged,
        # docked, resized and closed like the others, and reopened where the
        # user last left it while it is still open (`similarParent` above).
        var stateStack: GoldenContentItem = nil
        if data.ui.componentMapping[Content.State].len() > 0:
          for _, stateComp in data.ui.componentMapping[Content.State]:
            if not stateComp.isNil and not stateComp.layoutItem.isNil and
               isAttachedToLayout(stateComp.layoutItem, data.ui.layout):
              stateStack = cast[GoldenContentItem](stateComp.layoutItem.parent)
              break
        let line =
          if stateStack.isNil: nil
          else: stateStack.parent
        if not line.isNil and not line.isStack and not line.parent.isNil:
          let at = line.contentItems.find(stateStack) + 1
          let stackConfig = GoldenLayoutConfig(`type`: cstring"stack",
                                               content: @[])
          parent = data.ui.layout.createAndInitContentItem(
            data.ui.contentItemConfig.resolve(stackConfig), line)
          discard line.addChild(parent, at)
        else:
          parent = data.openNewLayoutContainer(cstring"stack", isEditor)
      else:
        parent = data.openNewLayoutContainer(cstring"stack", isEditor)
        if content == Content.EditorView:
          data.ui.editorPanels[EditorView.ViewSource] = parent
    except CatchableError:
      cerror "tabs: cannot place " & $content & " (" & $layoutPath & "): " &
        getCurrentExceptionMsg()
      return

  var newComponent =
    if not (isEditor and data.ui.editors.hasKey(layoutPath)):
      var newId =
        if id != -1:
          id
        else:
          data.generateId(content)

      let comp = data.makeComponent(content, newId, layoutPath)
      if content == Content.UnifiedDiff:
        # The tab's identity: `independentTabPath` reads it back so a second
        # request for the same diff focuses this tab (#611).
        cast[UnifiedDiffComponent](comp).diffTarget = layoutPath
      elif content == Content.CiLog:
        cast[CiLogTabComponent](comp).logUri = layoutPath
      comp
    else:
      data.ui.editors[layoutPath]

  if content == Content.NoInfo:
    # (written by Alexander: sorry)
    cast[NoSourceComponent](newComponent).message = noInfoMessage

  var label: cstring

  if content == Content.EditorView:
    label = layoutPath
  else:
    label = convertComponentLabel(content, newComponent.id)

  try:
    discard data.openPanel(content, newComponent.id, parent, label, isEditor = isEditor, editorView = editorView, noInfoMessage = noInfoMessage)
  except CatchableError:
    cerror "tabs: open panel: " & $getCurrentExceptionMsg()

proc openNoSourceView*(data: Data, name: cstring, noInfoMessage: cstring) =
  # should be usually a singleton-like no info page,
  # as we should usually pass always "NO SOURCE" as a name
  # so if one is open, we should just reopen the same tab earlier
  # .. however we do update the info with noInfoMessage
  # but this should be ok enough for early usage
  cdebug "editor: openNoSourceView"
  let tabInfo = TabInfo(
    name: name,
    loading: false,
    noInfo: true,
    lang: LangUnknown)

  data.services.editor.open[name] = tabInfo
  data.removeEditorFromClosedTabs(name)
  data.removeEditorFromLoading(name)

  var editorComponent = data.makeEditorViewComponent(
    data.generateId(Content.EditorView),
    name,
    1,
    name,
    ViewNoSource,
    false,
    types.Location(missingPath: true),
    LangUnknown)
  editorComponent.tabInfo = tabInfo
  editorComponent.noInfo = data.makeNoSourceComponent(data.generateId(Content.NoInfo), noInfoMessage)
  cdebug "editor: openNoSourceView: openLayoutTab"
  data.openLayoutTab(Content.EditorView, isEditor = true, path = name, editorView = ViewNoSource)
  cdebug "editor: openNoSourceView: active = " & $name
  data.services.editor.active = name


var editorSourceInstalled*: proc(editor: EditorViewComponent)
  ## Set by `ui/editor`: finish the mount of an editor whose pane was built
  ## before its source arrived (`resumeEditorMount`). A hook, because this
  ## module sits below `ui/editor` and cannot import it.

proc makeEditorView*(
    data: Data,
    name: cstring,
    content: cstring,
    editorView: EditorView,
    lang: Lang
) =
  let editorName = editorTabPath(name, editorView)
  cdebug "editor: make editor view: " & $editorName & " " & $editorView
  let tabInfo = TabInfo(
    name: editorName,
    lang: lang,
    viewLine: 1,
    highlightLine: NO_LINE,
    loading: false,
    # maybe rename? to ready?
    received: true,
    location: types.Location(
      path: cstring"",
      line: 1,
      highLevelPath: cstring"",
      highLevelLine: 1,
      functionName: cstring"",
      missingPath: true),
    source: content,
    lastSyncedSource: content,
    sourceLines: content.split(jsNl),
    path: editorName
  )

  data.removeEditorFromClosedTabs(editorName)
  data.removeEditorFromLoading(editorName)

  data.makeEditorViewDetailed(
    editorName,
    editorView,
    tabInfo,
    tabInfo.location
  )
  var editorComponent = data.makeEditorViewComponent(
    data.generateId(Content.EditorView),
    editorName,
    1,
    editorName,
    editorView,
    false,
    tabInfo.location,
    lang)
  editorComponent.tabInfo = tabInfo

  cdebug "editor: make editor view: open layout tab"
  data.openLayoutTab(Content.EditorView, isEditor = true, path = editorName, editorView = editorView)
  cdebug "editor: make editor view: active = " & $editorName
  data.services.editor.active = editorName

const NO_COLUMN* = 0
  ## "no column was specified" for the caret-moving path below.
  ##
  ## Zero rather than -1 because that is the value this code has always
  ## passed to Monaco, which clamps a column below 1 up to 1. Keeping the
  ## default identical means every existing caller — search results,
  ## calltrace, stepping, the command palette — lands exactly where it landed
  ## before, and only a caller that asks for a column gets one.

proc focusLine(editor: EditorViewComponent, line: int, col: int = NO_COLUMN) =
  ## Move the caret to ``line`` (and ``col`` when given), scroll it into view
  ## and focus the editor — unless the user is typing in a text field outside
  ## it, which keeps the keyboard (`ui/editor_focus`). This runs on its own
  ## schedule (the first stop's editor tab calls it from a timer once Monaco
  ## exists), so it must not take keystrokes meant for, say, the watch box.
  ##
  ## The column is threaded through for build-error navigation: a diagnostic
  ## carries a column and landing on the start of the line instead of on the
  ## offending token is the difference between "go to error" and "go to the
  ## line the error is on". Monaco columns are 1-based, which is also how the
  ## compilers this feature reads report them, so the value passes straight
  ## through.
  revealLineAndFocus(editor.monacoEditor.toJs, line, col)

proc sleepMs*(ms: int): Future[void] {.importjs: "new Promise(resolve => setTimeout(resolve, #))".}

proc waitForLayoutGround*(data: Data): Future[bool] {.async.} =
  ## Wait until GoldenLayout has a ground item with something in it, and SAY
  ## WHETHER IT DID.
  ##
  ## ## Why it lives here and not in `ui_js.nim`
  ##
  ## It was private to `ui_js.nim`, so only the edit-mode and DeepReview paths
  ## there could wait for the layout; `openNewEditorView` below could not, and
  ## it is the path a replay's FIRST editor tab takes. That tab is opened by
  ## the first `ct/complete-move`, and nothing orders that move after the
  ## layout: `tryInitLayout` waits for `document.readyState == "complete"`
  ## (`ui_js.onReady`), while the backend's first move only waits for the
  ## replay to start. On a loaded host the move won. Measured on aarch64-darwin
  ## at `326657ab9`, five launches out of five: `TIME complete move 20484`,
  ## then `tabs: cannot place EditorView (…/main.py): no GoldenLayout ground
  ## item`, then `initLayout` 4 ms later — and the replay had no editor at all,
  ## because `openLayoutTab` logs and returns and nothing asks again.
  ##
  ## ## Why this returns a value now
  ##
  ## It used to return `void` after at most 50 × 20 ms, and a caller could not
  ## tell "the layout is ready" from "one second elapsed". `onNoTrace`'s
  ## `openTab` ran either way, and against a layout that had not arrived it
  ## reached `utils.openNewLayoutContainer`'s `data.ui.layout.groundItem` —
  ## measured on the first load of a freshly deployed `ide.codetracer.com/noir`
  ## as an uncaught `TypeError: Cannot read properties of null (reading
  ## 'groundItem')`, with the editor pane simply absent from a screen whose
  ## other four panes were correct. Three later loads of the same URL were
  ## clean, which is the signature of a budget rather than a bug in the layout.
  ##
  ## ## Why the budget is five seconds and not one
  ##
  ## One second is a guess about how long GoldenLayout takes to mount a tree,
  ## and on a warm cache it is a generous one. A COLD one is a different
  ## machine: the first visitor after a deploy fetches a 13 MB third-party
  ## bundle and a 14 MB renderer before any of this runs, and the browser is
  ## still parsing them. Five seconds is still a bound — this cannot hang —
  ## but it is a bound on a slow first load rather than on a fast repeat one.
  ##
  ## Timing out is now a REPORTED failure rather than a silent fall-through;
  ## see the call site.
  ##
  ## ## On the native layout renderer
  ##
  ## There is no GoldenLayout there: the layout is ready once the native
  ## renderer has drawn it (`nativeDockOf`), and `openLayoutTab` places the
  ## pane through it. Waiting for a ground item there only held every first
  ## editor tab back by the whole budget — a window opened by "Send to New
  ## Window" showed its pane for five seconds without the editor GoldenLayout's
  ## window opens with.
  for _ in 0 ..< 250:
    if not data.nativeDockOf().isNil:
      return true
    if not data.ui.layout.isNil and not data.ui.layout.groundItem.isNil and
        data.ui.layout.groundItem.contentItems.len > 0:
      return true
    await sleepMs(20)
  return false

proc openNewEditorView*(
    data: Data,
    name: cstring,
    editorView: EditorView,
    noInfoMessage: cstring = cstring"",
    line:int = NO_LINE,
    col: int = NO_COLUMN) {.async.} =
  if name == "NO SOURCE" or editorView == ViewNoSource:
    data.openNoSourceView(name, noInfoMessage)
    return
  let editorName = editorTabPath(name, editorView)
  if not data.services.editor.open.hasKey(editorName):
    data.services.editor.open[editorName] = TabInfo(loading: true)
    data.removeEditorFromClosedTabs(editorName)
    data.removeEditorFromLoading(editorName)

    var location: types.Location
    var lang: Lang
    if editorView in {ViewSource, ViewTargetSource}:
      location = types.Location(
        path: editorName,
        line: NO_LINE,
        highLevelPath: editorName,
        highLevelLine: NO_LINE,
        functionName: cstring"")
      lang = LangUnknown
    elif editorView == ViewInstructions:
      let tokens = ($name).split(":", 1)
      # cdebug "editor: tokens: " & $tokens
      let (path, functionName) = (cstring(tokens[0]), cstring(tokens[1]))
      location = types.Location(
        path: path,
        line: NO_LINE,
        highLevelPath: name,
        highLevelLine: NO_LINE,
        functionName: functionName
      )
      lang = LangAsm
    else:
      cwarn "editor: such a view not currently supported: " & $editorView
      return
    cdebug "editor: openNewEditorView location: " & $location
    var tabInfo = await data.services.editor.tabLoad(location, editorView, lang)
    # THE PANE NEEDS A LAYOUT TO GO IN. The source can arrive before
    # GoldenLayout has mounted (see `waitForLayoutGround`), and placing the tab
    # then fails once, for good. Waiting here is bounded and costs nothing when
    # the layout is already up; a timeout still falls through to the placement
    # below, which reports the failure by name.
    if not await data.waitForLayoutGround():
      cwarn "editor: GoldenLayout was not ready within 5s for " & $editorName
    tabInfo.lang = if lang != LangAsm: toLangFromFilename(location.path) else: lang
    # try:
    #   cdebug "editor: tabInfo received " & $(tabInfo[])
    # except:
    #   cwarn $tabInfo
    #   cerror "editor: tabInfo print: " & getCurrentExceptionMsg()

    # A RESTORED LAYOUT HAS ALREADY BUILT THIS PANE, AND IT IS EMPTY.
    #
    # `renderer.createUIComponents` walks `data.ui.resolvedConfig` once at
    # startup and calls `makeComponent` for every `component` node it finds.
    # Since the edit layout began being restored from the mode store
    # (`2b480df0a`, on top of `eb597f69a`'s `CODETRACER_MODE_LAYOUT_EDIT`), that
    # config carries one `editorComponent` node per tab the visitor had open, so
    # the walk registers an `EditorViewComponent` in `data.ui.editors` for each
    # — with a `layoutItem`, and with NO `tabInfo`, because nothing on that path
    # asks for the file's source. Its mount (`renderTopLevelEditorDirect`)
    # waits for the source, and the pane fills only when it is installed
    # below (`editorSourceInstalled`).
    #
    # Reaching here for such a pane used to raise out of `makeEditorViewComponent`
    # ("editor <name> exists"), which is an unhandled rejection inside this async
    # proc — so the ONE file edit-mode startup opens by itself died too, and a
    # click on any restored file in the tree died the same way. Adopting the pane
    # instead is what the visitor's own workaround does by hand: the content is
    # available, the container is real, and only the hand-off was missing.
    #
    # The guard is `tabInfo.isNil`, not `hasKey`: a component that already has a
    # tabInfo is a genuine duplicate tab, which is the invariant the raise was
    # put there to catch, and it still raises.
    let restored =
      if data.ui.editors.hasKey(editorName): data.ui.editors[editorName]
      else: nil
    if not restored.isNil and restored.tabInfo.isNil:
      data.services.editor.open[editorName] = tabInfo
      restored.tabInfo = tabInfo
      data.services.editor.active = editorName
      # The pane was mounted before its source arrived; finish the mount.
      if not editorSourceInstalled.isNil:
        editorSourceInstalled(restored)
      data.redraw()
    else:
      data.makeEditorViewDetailed(
        editorName,
        editorView,
        tabInfo,
        location
      )

    if line != NO_LINE:
      proc cb =
        if isNull(data.ui.editors[editorName].monacoEditor):
          discard kdom.setTimeout(cb, 10)
        else:
          data.ui.editors[editorName].focusLine(line, col)

      discard kdom.setTimeout(cb, 10)

proc makeEditorViewDetailed*(
    data: Data,
    name: cstring,
    editorView: EditorView,
    tabInfo: TabInfo,
    location: types.Location
) =
  let editorName = editorTabPath(name, editorView)
  data.services.editor.open[editorName] = tabInfo
  var editorComponent = data.makeEditorViewComponent(
    data.generateId(Content.EditorView),
    editorName,
    1,
    editorName,
    editorView,
    false,
    location,
    tabInfo.lang)
  editorComponent.tabInfo = tabInfo
  # if not self.data.ui.editors[name].flow.isNil:
    # self.data.ui.editors[name].flow.tab = tabInfo
  cdebug "editor: openLayoutTab.."
  data.openLayoutTab(Content.EditorView, isEditor = true, path = editorName, editorView = editorView)
  cdebug "editor: after open layout tab, active = " & $editorName
  data.services.editor.active = editorName

proc findLiveLayoutItemForEditor*(data: Data, editorName: cstring): GoldenContentItem =
  ## Ask the LIVE layout which component item currently carries ``editorName``,
  ## ignoring every cached reference.
  ##
  ## `EditorViewComponent.layoutItem` is a cache, and a mode switch or a
  ## close/reopen replaces the item it points at. The stale value still answers
  ## `.parent`, so `setActiveContentItem` is handed a stack that no longer
  ## contains the child and throws `componentItem is not a child of this stack`
  ## — inside an async proc, where it surfaces as an unhandled rejection and
  ## not as anything the user or the console makes obvious.
  ##
  ## The key is `componentState.fullPath`, which is the editor tab path
  ## `openPanel` stamped on the item at creation and is what
  ## `layout.nim`'s `itemDestroyed` handler already matches editors by.
  if data.ui.isNil or data.ui.layout.isNil or data.ui.layout.groundItem.isNil:
    return nil
  var pending: seq[GoldenContentItem] = @[data.ui.layout.groundItem]
  while pending.len > 0:
    let item = pending.pop()
    if item.isNil:
      continue
    if item.isComponent:
      let state =
        try:
          if not item.componentState.isNil: item.componentState
          else: cast[GoldenItemState](item.toConfig().componentState)
        except CatchableError:
          nil
      if not state.isNil and not state.fullPath.isNil and state.fullPath == editorName:
        return item
    for child in item.contentItems:
      pending.add(child)
  return nil

proc showTab*(data: Data, tab: cstring, noInfoMessage: cstring = cstring"", line: int = NO_LINE, col: int = NO_COLUMN) =
  if tab.isNil:
    cerror "tabs: tab is nil in showTab"
    return
  let editorName =
    if data.ui.editors.hasKey(tab):
      tab
    else:
      canonicalSourceRevisionPath(tab)
  if not data.ui.editors.hasKey(editorName):
     # not data.ui.lowLevels.hasKey(tab):
    cerror "tabs: no editor in showTab for " & $tab
    return

  var contentItem: GoldenContentItem
  # Carried out of the block below so the activation can name the view kind
  # when it has to re-create the tab.
  var tabEditorView = EditorView.ViewSource

  if data.ui.editors.hasKey(editorName):
    var editor: EditorViewComponent
    if not data.ui.editors[editorName].layoutItem.isNil:
      editor = data.ui.editors[editorName]
    else:
      editor = data.ui.editors[editorName].topLevelEditor

    if editor.isNil:
      cwarn "editor is nil in showTab " & $editorName
      return

    tabEditorView = editor.editorView
    # A NIL `layoutItem` IS NOT A REASON TO GIVE UP.
    # It used to return here, which is one of the ways a click in the file tree
    # did nothing at all. `contentItem` is left nil instead and the activation
    # below re-resolves it against the live layout.
    if editor.layoutItem.isNil:
      cwarn "editor.layoutItem is nil in showTab " & $editorName &
        "; resolving against the live layout"
    contentItem = editor.layoutItem
    if not editor.noInfo.isNil:
      editor.noInfo.message = noInfoMessage

    # else:
    #   # TODO expansions in low level editors?
    #   var editor: LLViewComponent
    #   if not data.ui.lowLevels[tab].contentItem.isNil:
    #     editor = data.ui.lowLevels[tab]
    #   else:
    #     editor = nil

    #   if editor.isNil:
    #     cwarn "editor is nil in showTab ", tab
    #     return

    #   if editor.contentItem.isNil:
    #     cwarn "editor.contentItem is nil in showTab ", tab
    #     return
    #   contentItem = editor.contentItem
  else:
    cwarn "no editor for " & $editorName
    return

  # ACTIVATE THROUGH AN ITEM THE LAYOUT STILL OWNS.
  #
  # The cached `.parent` used to be dereferenced unconditionally here — the
  # "TODO: bug sometimes here" that stood at this line. Reported twice from
  # `noirstudio.dev`: "I'm still unable to reliably open files. Some clicks in
  # the file tree work, others don't", with
  # `Error: componentItem is not a child of this stack` at
  # `setActiveContentItem` ← `showTab` ← `openTab` ← the filesystem row click.
  #
  # RE-RESOLVED, NOT GUARDED. `isAttachedToLayout` alone would stop the throw
  # and leave the tab unopened — turning a loud, diagnosable defect into
  # exactly the silent "some clicks do nothing" the user reported, with a clean
  # console. So a stale reference is re-bound to the item the layout actually
  # holds, and an item the layout does not hold at all is RE-CREATED. Only a
  # genuine failure of both refuses, and it says so by name.
  if not contentItem.isNil and isAttachedToLayout(contentItem, data.ui.layout):
    if not contentItem.parent.isNil and contentItem.parent.isStack:
      contentItem.parent.toJs.setActiveContentItem(contentItem)
    else:
      contentItem.container.show()
  else:
    let live = data.findLiveLayoutItemForEditor(editorName)
    if not live.isNil:
      # Re-bind the holder, not just this call: leaving the stale value in
      # place would re-pay the walk on every activation and keep every other
      # reader of `layoutItem` pointing at a detached node.
      data.ui.editors[editorName].layoutItem = live
      contentItem = live
      if not live.parent.isNil and live.parent.isStack:
        live.parent.toJs.setActiveContentItem(live)
      else:
        live.container.show()
    else:
      cwarn "tabs: showTab: " & $editorName &
        " has no live layout item; re-creating its tab"
      data.openLayoutTab(
        Content.EditorView, isEditor = true,
        path = editorName, editorView = tabEditorView)

  # AND THE ACTIVE-EDITOR POINTER IS SET HERE, NOT LEFT TO A LAYOUT EVENT.
  #
  # Everything above brings the tab to the front; until now nothing SAID so.
  # `data.services.editor.active` was reached from this path only INDIRECTLY,
  # by GoldenLayout emitting `activeContentItemChanged` into the listener
  # `layout.nim` registers inside `initLayout`. That listener is attached to
  # ONE stack — `data.viewerPanel()` as it stood at the time — and only on the
  # tab event where `data.ui.openComponentIds[state.content].len == 1`. A stack
  # produced later by a split, or by the layout rebuild that entering Debug
  # mode performs, carries no such listener, so activating an already-open tab
  # inside it updates nothing.
  #
  # THREE OF THIS PROC'S OWN PATHS NEVER EMIT THAT EVENT AT ALL: the two
  # `container.show()` branches above, taken when the parent is not a stack;
  # the re-creation branch, since `openLayoutTab` does not assign this field;
  # and a `setActiveContentItem` that GoldenLayout treats as a no-op because it
  # already considers the item active.
  #
  # BOTH JUMP FAMILIES ALREADY ASSIGN IT THEMSELVES and neither waits on an
  # event — `renderer.highlightLine` for jump-to-line, and
  # `EditorViewComponent.onCompleteMove` for a calltrace/trace jump. That
  # asymmetry is the whole defect, and it is why a jump looked healthy while a
  # tree click did not. MEASURED in a browser on 6853ec899, in Debug mode over
  # the demo: all 8 calltrace jumps moved the active editor, one of them across
  # files, while 5 of 6 file-tree clicks left it on `main.nr` — with the clicks
  # landing on their rows and no uncaught error or unhandled rejection. The
  # sixth was `main.nr` itself, already active, so it passed vacuously.
  #
  # Assigning it here is idempotent with the listener when the listener does
  # fire: both write the same editor name.
  data.services.editor.active = editorName

  # THE CARET IS MOVED AFTER THE TAB IS ON SCREEN.
  #
  # `focusLine` ran before the activation above, so `revealLineInCenter` was
  # computing a scroll offset against a container GoldenLayout had not shown
  # yet — and on the re-creation path it ran against the outgoing component
  # entirely. Both are the user's "the editor was not always following the
  # position of the caret/cursor after the jump".
  if line != -1 and data.ui.editors.hasKey(editorName):
    let shown = data.ui.editors[editorName]
    if not shown.isNil and not isNull(shown.monacoEditor):
      shown.focusLine(line, col)

# a function for opening various kinds of editor viewer tabs:
#   the `name` here is relatively generic:
#   it can mean:
#     a path usually, for files/sources
#     a name/path:name combination for functions/low level or asm views
#     a special name for no info/no location cases
#    eventually others
#   the `editorView` is about the editor-specific content: source/target source/instructions/ast or others
#   lang is .. not used for now actually
var recentSourcePaths*: seq[cstring]
  ## The source files opened in this window, most recent first, as `openTab`
  ## was given them: the ⌘P box's "Recent files" (D-113). Kept while the window
  ## is open; a restart starts it afresh.

const RecentSourcePathsKept = 20

proc noteRecentSource(name: cstring) =
  if name.isNil or name.len == 0:
    return
  var kept = @[name]
  for p in recentSourcePaths:
    if p != name and kept.len < RecentSourcePathsKept:
      kept.add p
  recentSourcePaths = kept

proc openTab*(
    data: Data,
    name: cstring,
    editorView: EditorView = EditorView.ViewSource,
    noInfoMessage: cstring = cstring"",
    line: int = NO_LINE,
    col: int = NO_COLUMN) = #  lang: Lang = LangUnknown) =
  var tabName = editorTabPath(name, editorView)
  if editorView in {EditorView.ViewSource, EditorView.ViewTargetSource} and
      not data.services.editor.open.hasKey(tabName):
    let nameText = $name
    if nameText.len > 0 and not isAbsolutePath(nameText):
      # Last-resort rescue for a relative path: match it against the tail of an
      # already-open tab.  Callers should resolve the path themselves — this
      # cannot find a file that is not open yet.
      let suffix = "/" & nameText
      for openName, info in data.services.editor.open:
        let openText = $openName
        if openText == nameText or openText.endsWith(suffix):
          tabName = openName
          break

  cdebug "editor: openTab: " & $tabName & " " & $editorView
  if editorView == EditorView.ViewSource:
    noteRecentSource(tabName)
  # let tabName = if name != "unknown": name else: "NO SOURCE"
  # singleton no info page?
  if not data.services.editor.open.hasKey(tabName):
    discard data.openNewEditorView(tabName, editorView, noInfoMessage=noInfoMessage, line=line, col=col)
  elif not data.services.editor.open[tabName].loading:
    data.showTab(tabName, noInfoMessage=noInfoMessage, line=line, col=col)
  # TODO: For now comment out and find a workaround later on
  # Issue is with recursion imports with event_helpers(communication.nim)
  # else:
  #   data.viewsApi.showNotification(
  #     newNotification(NotificationInfo, fmt"{name} already loading"))

  # let id = if level == 0 or level == 1: path else: cstring(fmt"low:{path}:{functionName}")
  # if level == 0 and not data.services.editor.open.hasKey(p) or level > 0:
  #   data.services.editor.loading[id] = (path, functionName, level)
  # elif data.services.editor.open.hasKey(id):
  #   data.showTab(id)

proc refreshEditorLine*(self: EditorViewComponent, line: int) =
  # moved here from ui/editor, so it can be used from here
  cdebug "editor: refreshEditorLine " & $line
  var editor = self.monacoEditor
  var zone = 0
  editor.changeViewZones do (view: js):
    zone = cast[int](view.addZone(js{afterLineNumber: line, heightInLines: 0, domNode: kdom.document.createElement(cstring"div")}))
  editor.changeViewZones do (view: js):
    view.removeZone(zone)
  # refresh editor
