import
  std/[sequtils, strutils],
  ../communication,
  ../../common/ct_event,
  ui_imports, auto_hide

# The build identity this renderer is showing. Unconditional, not under
# `when defined(js)`: the accessors answer "" on every backend that never set
# one, which is the desktop's correct answer and keeps `statusBaseModel`
# backend-neutral.
from ../viewmodel/platform/displayed_build_identity import
  displayedBuildLabel, displayedBuildTitle

# SB-1's test-certificate indicator. Unconditional, like the build identity
# above and for the same reason: `statusCertificateModel(nil)` answers an empty
# model on every backend, and an empty model renders no element — so
# `statusBaseModel` stays backend-neutral instead of growing a `when`.
from certificate_indicator import statusCertificateModel
from ../notification_key import notificationKey
# Extensibility-Model.md §11: the installed plugins' status item.
import ./plugin_hooks

when defined(js):
  import isonim/web/web_renderer
  from isonim/web/dom_api import nil
  from ../viewmodel/views/isonim_status_view import
    StatusBaseModel, StatusNotificationActionRecord,
    StatusNotificationRecord, StatusShellCallbacks, StatusShellModel,
    StatusBuildModel, renderStatusInto, StatusReportModel, ReportPanelState,
    NotificationHistoryFilter, NotificationHistoryModel,
    NotificationHistoryCallbacks, renderNotificationHistoryInto
  # PLAT-56: the build indicator reads the shown tab's Build Output ViewModel.
  from build import buildVMInstance, onBuildStatusChange, revealBuildPane
  from ../viewmodel/viewmodels/build_vm import BuildVM, BuildStatus,
    statusText, statusIcon
  from isonim/core/signals import val
  from isonim/core/computation import val
  from certificate_indicator import
    certificateIndicator, ensureCertificateIndicator, selectCertificateIndicator
  from git_cli import gitWorkingDirectory
  from ./editor_chrome import statusBarSettingsOfConfig
  from ./word_wrap import activeWraps
  from ./mode_layouts import isEditingMode
  from ../viewmodel/viewmodels/status_bar_vm import
    StatusBarInputs, StatusSegmentKind, StatusSeverity, projectStatusBar,
    formatModeLabel, formatDiagnosticsLabel, formatIndentationLabel

  proc activeEditorMarkerCounts(monacoEd: JsObject): tuple[errors, warnings: int] =
    ## Count active Error (severity 8) and Warning (severity 4) diagnostics on
    ## the currently focused editor's model via Monaco's marker API.
    if monacoEd.isNil: return (0, 0)
    var errs = 0
    var warns = 0
    {.emit: ["""(function(ed){
      try {
        const me = globalThis.monaco && globalThis.monaco.editor;
        if (!me || typeof me.getModelMarkers !== 'function') return;
        const m = ed && typeof ed.getModel === 'function' ? ed.getModel() : null;
        if (!m || !m.uri) return;
        const list = me.getModelMarkers({ resource: m.uri }) || [];
        for (const item of list) {
          const sev = Number(item && item.severity || 0);
          if (sev >= 8) """, errs, """++;
          else if (sev >= 4) """, warns, """++;
        }
      } catch (_) {}
    })(""", monacoEd, ");"].}
    (errs, warns)

const NOTIFICATION_LIMIT = 3

method onCompleteMove*(self: StatusComponent, response: MoveState) {.async.} =
  self.stopSignal = response.stopSignal
  self.location = response.location
  self.state.stableBusy = false
  self.completeMoveId += 1
  self.redraw()

proc deactivateNotification*(self: StatusComponent, notification: Notification) =
  notification.active = false
  notification.hasTimeout = false
  windowClearTimeout(notification.timeoutId)

  self.redraw()

proc canAutoDismiss(notification: Notification): bool =
  notification.active and not notification.isOperationStatus and
    notification.actions.len == 0 and not notification.persistent

proc clearNotificationTimer(notification: Notification) =
  if not notification.hasTimeout:
    return

  notification.hasTimeout = false
  windowClearTimeout(notification.timeoutId)

proc notificationKindClass(notificationKind: NotificationKind): string =
  (($notificationKind)["Notification".len .. ^1]).toLowerAscii()

proc notificationVariantClass(notification: Notification, dismiss: bool): string =
  ## Keep the three notification variants tied to their current UI context:
  ## dismissible toast stack -> primary, notification history -> secondary,
  ## operation-status/debug line -> tertiary.
  if notification.isOperationStatus:
    "tertiary"
  elif dismiss:
    "primary"
  else:
    "secondary"

proc setNotificationTimer(self: StatusComponent, notification: Notification) =
  if self.activeNotificationsHovered or not canAutoDismiss(notification) or notification.hasTimeout:
    return

  notification.timeoutId = windowSetTimeout(proc =
    self.deactivateNotification(notification), self.activeNotificationDuration)
  notification.hasTimeout = true

proc pauseActiveNotificationTimers(self: StatusComponent) =
  if self.activeNotificationsHovered:
    return

  self.activeNotificationsHovered = true
  for notification in self.notifications:
    if canAutoDismiss(notification):
      clearNotificationTimer(notification)

proc resumeActiveNotificationTimers(self: StatusComponent) =
  if not self.activeNotificationsHovered:
    return

  self.activeNotificationsHovered = false
  for notification in self.notifications:
    if canAutoDismiss(notification):
      self.setNotificationTimer(notification)

when defined(js):
  # The "Report a problem" panel's state (Figma `issue-report-panel`). One
  # status bar per window, so one panel; kept here rather than on the shared
  # `StatusComponent` type because only this module and its view read it.
  # App logs are on by default, the trace and the screenshot opt-in (Figma).
  var report = StatusReportModel(state: rpEditing, attachLogs: true)

  # The Notifications panel's filter button (right sidebar), kept across
  # openings of the panel, like the Problems panel's.
  var notificationFilter = NotificationHistoryFilter.nhfAll

  proc localClockText(epochMs: float): cstring {.importjs:
    "new Date(#).toLocaleTimeString([], {hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false})".}
    ## The browser's own clock format. Not `std/times`: on the JS backend its
    ## int64 arithmetic is BigInt, and `Notification.time` arrives as a plain
    ## JS number, so `fromUnix(..).local` throws "Cannot mix BigInt and other
    ## types" and takes the whole status-bar render down with it.

  proc notificationTimeText(unixSeconds: int64): string =
    ## "14:05:31", the arrival time in local time; empty for a notice made
    ## without one.
    let seconds = float(unixSeconds)
    if seconds <= 0.0:
      return ""
    $localClockText(seconds * 1000.0)

  proc resetReport() =
    report = StatusReportModel(state: rpEditing, attachLogs: true)

  proc baseNameOf(path: string): string =
    let slash = path.rfind('/')
    if slash >= 0: path[slash + 1 .. ^1] else: path

  proc folderBytes(folder: cstring): float {.importjs: """(function (root) {
      // The trace folder's size on disk, for the "This trace" row. Capped
      // at 5000 entries so a huge folder cannot stall the panel's opening.
      // A browser has no node to ask: the row then shows the name alone.
      try {
        if (typeof require !== 'function') return -1;
        var fs = require('fs'), path = require('path');
        var total = 0, seen = 0, stack = [root];
        while (stack.length && seen < 5000) {
          var dir = stack.pop();
          var names = fs.readdirSync(dir);
          for (var i = 0; i < names.length && seen < 5000; i++, seen++) {
            var st = fs.statSync(path.join(dir, names[i]));
            if (st.isDirectory()) stack.push(path.join(dir, names[i]));
            else total += st.size;
          }
        }
        return total;
      } catch (e) { return -1; }
    })(#)""".}

  proc formatBytes(bytes: float): string =
    if bytes < 0: return ""
    if bytes < 1024 * 1024:
      return $max(1, int(bytes / 1024)) & " KB"
    let mb = bytes / (1024 * 1024)
    if mb < 1024:
      return formatFloat(mb, ffDecimal, 1) & " MB"
    formatFloat(mb / 1024, ffDecimal, 1) & " GB"

  var traceLabelCache: tuple[folder, label: string]

  proc reportTraceLabel(self: StatusComponent): string =
    ## The "This trace" caption: the name the app gives the session (the
    ## window title's `baseName(program)`), its first argument when it has
    ## one (`ruby script.rb`), and the size on disk. "" hides the row.
    if self.data.trace.isNil or self.data.trace.program.len == 0:
      return ""
    let folder = $self.data.trace.outputFolder
    if folder.len > 0 and traceLabelCache.folder == folder:
      return traceLabelCache.label
    var name = baseNameOf($self.data.trace.program)
    if self.data.trace.args.len > 0:
      name.add " " & baseNameOf($self.data.trace.args[0])
    let size = if folder.len > 0: formatBytes(folderBytes(cstring folder)) else: ""
    result = if size.len > 0: name & " · " & size else: name
    traceLabelCache = (folder, result)

  proc sendBugReport(self: StatusComponent; title, description: string) =
    if report.state == rpSending:
      return
    report.title = title
    report.description = description
    report.state = rpSending
    report.errorText = ""
    self.data.ipc.send "CODETRACER::send-bug-report-and-logs",
      BugReportArg(
        title: cstring title,
        description: cstring description,
        attachLogs: report.attachLogs,
        attachTrace: report.attachTrace and self.reportTraceLabel().len > 0,
        attachScreenshot: report.attachScreenshot
      )
    self.redraw()

  proc onBugReportResult*(self: StatusComponent; ok: bool;
                          reference, message: cstring) =
    ## The main process's answer to `send-bug-report-and-logs`.
    if report.state != rpSending:
      return
    if ok:
      report.state = rpSent
      report.reference = $reference
    else:
      report.state = rpFailed
      report.errorText = $message
    self.redraw()

  proc closeReport(self: StatusComponent) =
    ## ×, Cancel, Done, Escape. A sent report starts fresh next time; an
    ## unsent one keeps its text, so closing by accident loses nothing.
    if report.state == rpSent:
      resetReport()
    elif report.state == rpFailed:
      report.state = rpEditing
    self.showBugReport = false
    self.redraw()

proc onStatusUpdate*(self: StatusComponent, update: StatusState) =
  self.state = update
  self.redraw()

var notificationsDelivered* = 0
  ## How many notifications this page load has handed to a status bar.
  ##
  ## A COUNTER, NOT A FLAG, and that is the whole point of it. "Was the notice
  ## shown?" is answerable by a boolean, and a boolean is exactly what cannot
  ## tell a notice that was raised once from the same notice raised three
  ## times — which is what a user reported seeing on the live site. A flag read
  ## early is also stale-but-plausible, whereas a counter that has not advanced
  ## is unambiguous.
  ##
  ## It counts DELIVERIES rather than rendered nodes, so it separates the two
  ## explanations for N copies on screen: an emitter that fired N times moves
  ## this by N, while one delivery drawn N times by a render fault does not
  ## move it at all. `ci/test/noir_edit_persists_probe.mjs` reads it either
  ## side of a page load and `ci/test/noir-edit-persists.sh` asserts the delta.
  ##
  ## Module-level rather than a field, because the question is about the page
  ## and not about one component: a second status component would keep its own
  ## field at 1 each and hide precisely the duplication being measured.

proc onNotification*(self: StatusComponent, notification: Notification) =
  inc notificationsDelivered

  # The same words already showing are one notification. A replay that retries
  # its start reports each attempt in the same sentence, and the copies stacked
  # into a pile that covered the panes' tabs. Words that differ only in an
  # address are the same words: each worker's rr names where it stopped
  # (`notification_key.nim`).
  let key = notificationKey($notification.text)
  for shown in self.notifications:
    if shown.active and shown.kind == notification.kind and
       notificationKey($shown.text) == key:
      return

  if self.notifications.len == self.maxNotificationsCount:
    self.notifications.delete(0)

  self.notifications.add(notification)
  self.redraw()

proc onLaunchFailed*(self: StatusComponent, failure: LaunchFailure) =
  ## This tab's replay cannot start (`ct/launch-failed`).
  ##
  ## Nothing will ever answer the operation the bar shows as running, so it
  ## stops showing the tab busy, and the reason — the same sentence the server
  ## sends as an Error `ct/notification` beside this event — is kept on screen.
  self.state.stableBusy = false
  self.state.currentOperation = cstring""
  # The reason stays on screen until the user dismisses it
  # (`Multi-Window-Tab-Management.md` item 7). As a toast it was gone three
  # seconds after the launch, and the tab showed nothing at all: no editor,
  # no stop, and no word of why. The server's Error `ct/notification` with
  # the same sentence is the one kept, whichever of the two arrived first.
  if failure.message.len > 0:
    let key = notificationKey($failure.message)
    var shown: Notification = nil
    for notification in self.notifications:
      if notification.kind == NotificationError and notificationKey($notification.text) == key:
        shown = notification
    if shown.isNil:
      self.onNotification(newNotification(NotificationError, $failure.message))
      for notification in self.notifications:
        if notification.kind == NotificationError and notificationKey($notification.text) == key:
          shown = notification
    if not shown.isNil:
      clearNotificationTimer(shown)
      shown.active = true
      shown.persistent = true
  self.redraw()

when defined(js):
  proc displayLocation(self: StatusComponent): types.Location =
    ## When ViewTargetSource is active for Nim traces, show the C location so
    ## the status bar reflects the displayed C file, not the Nim source.
    result = self.location
    if not self.data.trace.isNil and self.data.trace.lang == LangNim and
       not self.data.services.editor.active.isNil and
       self.data.ui.editors.hasKey(self.data.services.editor.active) and
       not self.data.ui.editors[self.data.services.editor.active].isNil and
       self.data.ui.editors[self.data.services.editor.active].editorView == ViewTargetSource:
      let cLoc = self.data.services.debugger.cLocation
      if not cLoc.path.isNil and cLoc.path.len > 0:
        result = cLoc

  proc statusNotificationRecord(
      self: StatusComponent;
      notification: Notification;
      index: int;
      dismiss: bool): StatusNotificationRecord =
    var actions: seq[StatusNotificationActionRecord] = @[]
    for action in notification.actions:
      case action.kind:
        of ButtonAction:
          actions.add(StatusNotificationActionRecord(label: $action.name))
    StatusNotificationRecord(
      index: index,
      kindClass: notificationKindClass(notification.kind),
      variantClass: notificationVariantClass(notification, dismiss),
      text: $notification.text,
      dismissible: dismiss,
      actions: actions,
      timeText: notificationTimeText(notification.time))

  proc statusBuildModel(): StatusBuildModel =
    ## PLAT-56 (Build-Output-Pane.md §3.10): the current build of the shown
    ## tab, in the shared words; nothing before any build.
    let vm = buildVMInstance
    if vm.isNil:
      return
    let state = case vm.status.val
                of bsIdle: ""
                of bsRunning: "running"
                of bsSucceeded: "succeeded"
                of bsFailed: "failed"
                of bsCancelled: "cancelled"
    StatusBuildModel(text: vm.statusText, icon: vm.statusIcon,
                     stateClass: state)

  proc statusBaseModel(self: StatusComponent): StatusBaseModel =
    let activeKey = self.data.services.editor.active
    let editor =
      if not activeKey.isNil and self.data.ui.editors.hasKey(activeKey):
        self.data.ui.editors[activeKey]
      else:
        nil
    let lang = if not editor.isNil: $toName(editor.lang) else: "_"
    let encoding = if not editor.isNil: $editor.encoding else: "_"

    let processClass =
      if self.state.stableBusy:
        "busy-status"
      else:
        "ready-status"
    let processText =
      if self.state.stableBusy:
        "stable: " & $self.state.currentOperation
      else:
        "stable: ready"

    var disconnectedTitle = ""
    if not self.data.connection.connected:
      disconnectedTitle =
        if self.data.connection.detail.len > 0:
          $self.data.connection.detail
        else:
          $connectionLossMessage(self.data.connection.reason)

    var locationText = ""
    var locationTitle = ""
    let loc = self.displayLocation()
    if not loc.path.isNil:
      locationText = fmt"{loc.path}:{loc.line}#{loc.rrTicks}"
      locationTitle = locationText

    let editorFilePath =
      if not loc.path.isNil and loc.path.len > 0: $loc.path else: ""

    # The installed plugins' item (`ui/plugin_panes`): their status items,
    # the top plugin layer, a plugin waiting for consent. "" renders nothing.
    let (pluginsText, pluginsTitle) =
      if pluginStatusText.isNil: ("", "") else: pluginStatusText()

    let sbCfg = statusBarSettingsOfConfig(if self.data.isNil: nil else: self.data.config)
    let editingActive =
      not self.data.isNil and not self.data.ui.isNil and
      (isEditingMode(self.data.ui.mode) or not self.data.ui.readOnly)
    let productModeLabel =
      if editingActive: "EDIT"
      else: "DEBUG"
    let readOnlyFlag =
      not self.data.isNil and not self.data.ui.isNil and self.data.ui.readOnly and not editingActive
    let wrapActive = not self.data.isNil and activeWraps(self.data)
    let (diagErrors, diagWarnings) =
      if not editor.isNil and not editor.monacoEditor.isNil:
        activeEditorMarkerCounts(editor.monacoEditor.toJs)
      else:
        (0, 0)
    let proj = projectStatusBar(StatusBarInputs(
      productMode: if not editor.isNil: productModeLabel else: "",
      readOnly: readOnlyFlag and not editor.isNil,
      errorCount: diagErrors,
      warningCount: diagWarnings,
      wordWrapActive: wrapActive,
      insertSpaces: true,
      tabSize: if not editor.isNil: 4 else: 0,
      encoding: encoding,
      lineEndings: if not editor.isNil: "LF" else: "",
      language: lang,
      cursorLine: self.editorCursorLine,
      cursorCol: self.editorCursorCol
    ), sbCfg)
    var modeLabel = ""
    var diagLabel = ""
    var diagSeverity = ""
    var diagTitle = ""
    var indentLabel = ""
    var eolLabel = ""
    var wrapLabel = ""
    for seg in proj.left:
      case seg.kind
      of ssMode: modeLabel = seg.text
      of ssDiagnostics:
        diagLabel = seg.text
        diagSeverity = $seg.severity
        diagTitle = seg.title
      else: discard
    for seg in proj.right:
      case seg.kind
      of ssIndentation: indentLabel = seg.text
      of ssLineEndings: eolLabel = seg.text
      of ssWordWrap: wrapLabel = seg.text
      else: discard

    StatusBaseModel(
      language: lang,
      encoding: encoding,
      processClass: processClass,
      processText: processText,
      stableBusy: self.state.stableBusy,
      showTestMovement: data.startOptions.inTest,
      testMovementText: $self.completeMoveId,
      showDisconnected: not self.data.connection.connected,
      disconnectedText: "Disconnected",
      disconnectedTitle: disconnectedTitle,
      showFinished: self.state.finished,
      locationText: locationText,
      locationTitle: locationTitle,
      copyTooltipActive: self.copyMessageActive,
      editorFilePath: editorFilePath,
      editorCursorLine: self.editorCursorLine,
      editorCursorCol: self.editorCursorCol,
      # WHAT THIS PAGE WAS BUILT FROM. Both are "" on the desktop and on any
      # web build whose entry document carries no `commit`, and the view then
      # renders no element — see `StatusBaseModel.buildLabel`. The value is
      # pushed here once by `ui_js.nim`'s web arm, which is the only code that
      # reads the deployment descriptor.
      buildLabel: displayedBuildLabel(),
      buildTitle: displayedBuildTitle(),
      # WHETHER WHAT IS ON DISK IS COVERED BY A TEST CERTIFICATE (SB-1).
      # An ambient fact about the repository, not about any session — which is
      # why it is here and not in the Agent Activity panel, where it would be
      # unavailable exactly when no session is open (Status-Bar.md).
      #
      # `certificateIndicator()` is nil until `ensureCertificateIndicator` has
      # run, and the projection of nil is an empty model that renders nothing,
      # so the first paint of the bar is never blocked on a filesystem read.
      certificate: statusCertificateModel(certificateIndicator()),
      build: statusBuildModel(),
      plugins: pluginsText,
      pluginsTitle: pluginsTitle,
      hideStatusBar: not sbCfg.visible,
      compactStatusBar: sbCfg.compact,
      modeLabel: modeLabel,
      diagnosticsLabel: diagLabel,
      diagnosticsSeverity: diagSeverity,
      diagnosticsTitle: diagTitle,
      indentationLabel: indentLabel,
      lineEndingsLabel: eolLabel,
      wordWrapLabel: wrapLabel,
      hideLanguage: not sbCfg.showLanguage,
      hideEncoding: not sbCfg.showEncoding,
      hideCursorPosition: not sbCfg.showCursorPosition)

  proc statusShellModel(self: StatusComponent): StatusShellModel =
    var activeNotifications: seq[StatusNotificationRecord] = @[]
    for index, notification in self.notifications:
      if notification.active and not notification.isOperationStatus and
          activeNotifications.len < NOTIFICATION_LIMIT:
        self.setNotificationTimer(notification)
        activeNotifications.add(
          self.statusNotificationRecord(notification, index, dismiss = true))

    var hasOperationNotification = false
    var operationNotification = StatusNotificationRecord()
    if self.notifications.len > 0 and self.notifications[^1].isOperationStatus and
        self.notifications[^1].active:
      hasOperationNotification = true
      operationNotification = self.statusNotificationRecord(
        self.notifications[^1],
        self.notifications.high,
        dismiss = false)

    StatusShellModel(
      activeNotifications: activeNotifications,
      hasOperationNotification: hasOperationNotification,
      operationNotification: operationNotification,
      base: self.statusBaseModel(),
      showBugReport: self.showBugReport,
      report: (block:
        var r = report
        r.traceLabel = self.reportTraceLabel()
        r))

  proc notificationHistoryModel(self: StatusComponent): NotificationHistoryModel =
    ## The Notifications panel (right sidebar): every notice, newest first.
    result.filter = notificationFilter
    for notificationId in countdown(self.notifications.high, 0):
      result.history.add(self.statusNotificationRecord(
        self.notifications[notificationId],
        notificationId,
        dismiss = false))

  proc notificationHistoryCallbacks(
      self: StatusComponent): NotificationHistoryCallbacks =
    NotificationHistoryCallbacks(
      onFilter: proc(filter: NotificationHistoryFilter) =
        notificationFilter = filter
        self.redraw(),
      onAction: proc(notificationIndex: int; actionIndex: int) =
        if notificationIndex >= 0 and notificationIndex < self.notifications.len:
          let notification = self.notifications[notificationIndex]
          if actionIndex >= 0 and actionIndex < notification.actions.len:
            notification.actions[actionIndex].handler()
            self.deactivateNotification(notification))

  proc renderNotificationPanel(self: StatusComponent) =
    ## Fill the Notifications panel, wherever it sits (the right sidebar's
    ## slide-out, pinned, or docked as a tab). It has no session of its own
    ## to render it: the notices live on this component, so each status
    ## render pass draws it too, and `renderNotificationHistoryInto` skips
    ## the work while nothing in it changed.
    let host = dom_api.getElementById(dom_api.document,
                                      cstring"notificationsComponent-0")
    if dom_api.isNodeNil(dom_api.Node(host)):
      return
    renderNotificationHistoryInto(WebRenderer(), host,
      self.notificationHistoryModel(), self.notificationHistoryCallbacks())

  proc toggleNotificationsPane*(data: Data) =
    ## View › Notifications: the Notifications side panel opened or closed,
    ## the same as a click on its tab in the right sidebar strip. A panel
    ## docked into the sidebar is already on screen and stays; one the user
    ## moved into the layout as a tab is brought forward.
    if data.isNil:
      return
    if not autoHideState.isNil:
      let panel = autoHideState.findPanelByContent(Content.Notifications)
      if not panel.isNil:
        if not (autoHideState.dockedVisible and
                autoHideState.dockedPanel == panel):
          showOverlay(panel)
        return
    if not data.ui.layout.isNil and
        data.ui.componentMapping[Content.Notifications].len > 0:
      data.openLayoutTab(Content.Notifications)

  proc statusShellCallbacks(self: StatusComponent): StatusShellCallbacks =
    StatusShellCallbacks(
      onPauseActiveNotifications: proc() = self.pauseActiveNotificationTimers(),
      onResumeActiveNotifications: proc() = self.resumeActiveNotificationTimers(),
      onDismissNotification: proc(notificationIndex: int) =
        if notificationIndex >= 0 and notificationIndex < self.notifications.len:
          self.deactivateNotification(self.notifications[notificationIndex]),
      onNotificationAction: proc(notificationIndex: int; actionIndex: int) =
        if notificationIndex >= 0 and notificationIndex < self.notifications.len:
          let notification = self.notifications[notificationIndex]
          if actionIndex >= 0 and actionIndex < notification.actions.len:
            notification.actions[actionIndex].handler()
            self.deactivateNotification(notification),
      onCopyLocation: proc() =
        let loc = self.displayLocation()
        if not loc.path.isNil:
          clipboardCopy(loc.path)
          self.copyMessageActive = true
          self.redraw()
          discard setTimeout(proc() =
            self.copyMessageActive = false
            self.redraw(),
            2000),
      onSendBugReport: proc(title: string; description: string) =
        self.sendBugReport(title, description),
      onReportEdit: proc(title: string; description: string) =
        # No redraw: the DOM already shows what was typed.
        report.title = title
        report.description = description,
      onReportToggle: proc(attachment: string; on: bool) =
        case attachment
        of "logs": report.attachLogs = on
        of "trace": report.attachTrace = on
        else: report.attachScreenshot = on,
      onReportClose: proc() = self.closeReport(),
      onReportViewLogs: proc() =
        self.data.ipc.send("CODETRACER::show-report-logs", js{}),
      onReportCopyReference: proc() =
        if report.reference.len > 0:
          clipboardCopy(cstring report.reference),
      onSelectCertificate: proc() = selectCertificateIndicator(),
      onSelectBuildStatus: proc() = revealBuildPane())

  # ---------------------------------------------------------------------
  # Render bookkeeping
  #
  # A single trace open asks the status bar to redraw 60+ times. The
  # sources are all legitimate on their own and there is no one place to
  # fix them:
  #
  #   * `CtCompleteMove` — one per debugger step, plus the burst the
  #     replay backend emits while it settles on the entry location;
  #   * `InternalStatusUpdate` — one per `newOperationHandler` call in
  #     `middleware.nim`, i.e. one per queued operation;
  #   * `ui_js.nim::refreshStatusFromDebugger` — a deliberate 10x/500ms
  #     poll that re-pushes the debugger's last known location into the
  #     status component during startup;
  #   * `layout.nim`'s `autoHideState.onChanged` — every pin/unpin/dock;
  #   * notification arrival, dismissal and auto-dismiss timers.
  #
  # So the redraws are coalesced here instead: callers keep signalling
  # freely, and at most one render pass runs per task turn. The counters
  # are read by
  # `src/tests/gui/tests/status-bar/status-bar-render-stability.spec.ts`.
  # ---------------------------------------------------------------------
  var statusRenderRequests = 0
  var statusRenderPasses = 0
  var statusShellRebuilds = 0
  var statusRenderScheduled = false

  proc requestStatusRender*(self: StatusComponent)
    ## Forward-declared: `renderStatusNow` below hands this to the certificate
    ## indicator as its "the answer moved, draw again" callback, and the two
    ## are mutually recursive through that callback rather than through a call.

  proc shownStatus(self: StatusComponent): StatusComponent =
    ## The status component whose state belongs in `#status` now: that of the
    ## tab on screen.
    ##
    ## There is ONE `#status` element per window and one `StatusComponent`
    ## per tab, each registered on its own tab's views mediator. Any of them
    ## can ask for a render — a hidden tab receives its own notifications and
    ## moves — and without this the last one to ask painted its tab's bar over
    ## the tab the user is looking at.
    ##
    ## `self.data` is the window's `Data`, so `self.data.ui` is the active
    ## tab's components. `self` answers for itself when there is no active
    ## tab to compare with (a window still being built).
    let d = self.data
    if d.isNil or d.activeSessionIndex < 0 or
        d.activeSessionIndex >= d.sessions.len:
      return self
    let ui = d.sessions[d.activeSessionIndex].ui
    if ui.isNil or ui.status.isNil:
      return self
    ui.status

  proc renderStatusNow(self: StatusComponent) =
    ## Perform one coalesced render pass. Never call this directly from
    ## event handlers — use `requestStatusRender`.
    let container = dom_api.getElementById(dom_api.document, cstring"status")
    if dom_api.isNodeNil(dom_api.Node(container)):
      cerror "status: #status container missing during render"
      return

    try:
      inc statusRenderPasses
      # Create the indicator if it does not exist yet, and point it at the
      # project this window has open. Idempotent — see
      # `ensureCertificateIndicator` — so calling it from a render pass costs a
      # string comparison after the first one, and the alternative (a start-up
      # hook) would have to be added to every entry point the renderer has.
      ensureCertificateIndicator($gitWorkingDirectory(self.data),
                                 proc() = self.requestStatusRender())
      let model = self.statusShellModel()
      let r = WebRenderer()
      let rebuilt = renderStatusInto(
        r, container, model, self.statusShellCallbacks())
      self.renderNotificationPanel()
      if rebuilt:
        inc statusShellRebuilds
        # The collapsed icon zone and the bottom strip are hosts *inside*
        # the shell, so they only need re-mounting when the shell itself
        # was re-created. While the shell is only being patched their
        # contents are owned by `auto_hide.nim` / `layout.nim`, which
        # re-render them directly whenever the auto-hide state changes.
        # Deferring by a task turn keeps the previous ordering guarantee:
        # the hosts exist before anything mounts into them.
        discard windowSetTimeout(proc() =
          requestCollapsedIconZoneRender(cstring"auto-hide-collapsed-icon-zone")
          requestCollapsedIconZoneRender(cstring"auto-hide-collapsed-icon-zone-right", AutoHideEdge.Right)
          requestAutoHideBottomStripRender(cstring"auto-hide-bottom-strip")
        , 0)
    except CatchableError as e:
      cerror "status: render failed: " & e.msg

  proc requestStatusRender*(self: StatusComponent) =
    ## Ask for the shared status bar to be refreshed.
    ##
    ## Coalescing: repeated requests inside one task turn collapse into a
    ## single render pass on the next turn. Every reader of the status bar
    ## in the test suite polls (`expect.poll`, `toHaveText`, `StatusBar`'s
    ## own retry loop), so a one-turn delay is not observable, while the
    ## burst of identical renders it removes is.
    ##
    ## Only the bar of the tab on screen is drawn. A hidden tab's request is
    ## dropped, and its state waits on the component: a notification that
    ## arrives while its tab is hidden stays active, and its auto-dismiss
    ## timer — started when a render first lists it (`statusShellModel`) — has
    ## not begun. Switching to the tab redraws its bar
    ## (`session_switch.switchSession`), so the user sees the
    ## notice for its full display time, in its own tab and never over
    ## another one.
    if self.shownStatus() != self:
      return
    inc statusRenderRequests
    if statusRenderScheduled:
      return
    statusRenderScheduled = true
    discard windowSetTimeout(proc() =
      statusRenderScheduled = false
      # Resolved again when the pass runs, not when it was asked for: a tab
      # switch inside the same turn finds a pass already scheduled, and that
      # pass must draw the tab now on screen.
      self.shownStatus().renderStatusNow()
    , 0)

  proc statusRenderStats*(): JsObject =
    ## Render bookkeeping for the GUI stability spec (see above).
    js{
      requests: statusRenderRequests,
      passes: statusRenderPasses,
      rebuilds: statusShellRebuilds,
      # Not a render count — see `notificationsDelivered`. It rides on this
      # hook because a second `window.__ct*` global for one integer would be a
      # second thing for a probe to discover and keep in step.
      delivered: notificationsDelivered
    }

  {.emit: """
    window.__ctStatusRenderStats = function() {
      return `statusRenderStats`();
    };
  """.}

  method redraw*(self: StatusComponent) =
    self.requestStatusRender()
else:
  proc requestStatusRender*(self: StatusComponent) =
    discard

method register*(self: StatusComponent, api: MediatorWithSubscribers) =
  self.api = api
  when defined(js):
    # PLAT-56: the build indicator follows the build.
    onBuildStatusChange = proc() = self.requestStatusRender()
    # So does the plugins' item (Extensibility-Model.md §11).
    pluginStatusChanged = proc() = self.requestStatusRender()
    # A plugin's fault: a notification whose buttons are its actions.
    pluginNotify = proc(text: string; actions: seq[PluginPaletteCommand]) =
      var buttons: seq[NotificationAction]
      for a in actions:
        buttons.add newNotificationButtonAction(cstring(a.label), a.run)
      self.onNotification(newNotification(NotificationKind.NotificationError,
                                          text, actions = buttons))
  api.subscribe(InternalStatusUpdate, proc(kind: CtEventKind, response: StatusState, sub: Subscriber) =
    self.onStatusUpdate(response)
  )
  api.subscribe(CtCompleteMove, proc(kind: CtEventKind, response: MoveState, sub: Subscriber) =
    discard self.onCompleteMove(response)
  )
  api.subscribe(CtNotification, proc(kind: CtEventKind, response: Notification, sub: Subscriber) =
    self.onNotification(response)
  )
  api.subscribe(CtLaunchFailed, proc(kind: CtEventKind, response: LaunchFailure, sub: Subscriber) =
    self.onLaunchFailed(response)
  )
