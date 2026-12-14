## IsoNim view for the global status bar shell.
##
## State derivation and legacy side effects stay in ``ui/status.nim``; this
## module owns the DOM structure for the shared ``#status`` host and exposes a
## generic view (`renderStatusShell[R, N]`) rendered under every renderer.

import isonim/dsl/ui
import ./field_keys
import isonim/core/[signals, computation]
import isonim/dsl/components
import isonim/testing/mock_dom

# The generic proc expands the DSL at its caller.
export signals, computation, components

when defined(js):
  import jsffi
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

type
  StatusCertificateDetailRow* = object
    ## One disclosed fact about the certificate in force. Kept as a
    ## label/value pair rather than pre-formatted prose so the view owns the
    ## presentation and the ViewModel owns the facts.
    label*: string
    value*: string

  StatusCertificateModel* = object
    ## The test-certificate indicator (SB-1, Status-Bar.md).
    ##
    ## ``label = ""`` RENDERS NO ELEMENT, exactly as ``buildLabel`` does, and
    ## for the same reason: on a build or a mode that has not wired an
    ## indicator, ``#status-base``'s DOM is byte-for-byte what it was, so the
    ## footer contract, the render-stability spec and the bottom-strip selector
    ## guard all see what they saw.
    label*: string
    stateClass*: string
      ## A CSS modifier naming the STATE, never a colour. The four states
      ## differ in meaning; the stylesheet decides how that reads, and a view
      ## that hard-coded green would have decided it here.
    title*: string
      ## The whole of what is known, for the hover. The disclosure below is the
      ## same content laid out; the tooltip is what survives a screenshot.
    disclosed*: bool
      ## Whether the detail is open. It renders INSIDE the indicator's own
      ## span, absolutely positioned, so selecting it neither opens a panel nor
      ## disturbs the layout (Status-Bar.md, "Interaction").
    summary*: string
    remedy*: string
      ## Empty when there is nothing to do. This is where "run the tests" and
      ## "fix the configuration" are kept apart, which is the practical payload
      ## of not collapsing *unverifiable* into *not certified*.
    authenticityNote*: string
      ## The sentence that stops "Certified" being read as "verified as
      ## unforgeable". Rendered in the disclosure unconditionally, never
      ## abbreviated away.
    detail*: seq[StatusCertificateDetailRow]

  StatusBuildModel* = object
    ## PLAT-56 (Build-Output-Pane.md §3.10): the build indicator — the
    ## current build's verdict in the shared words (`BuildVM.statusText`),
    ## its icon, and the verdict as a class (`running`, `succeeded`,
    ## `failed`, `cancelled`). `text == ""` (no build) renders nothing.
    text*: string
    icon*: string
    stateClass*: string

  StatusNotificationActionRecord* = object
    label*: string

  StatusNotificationRecord* = object
    index*: int
    kindClass*: string
    variantClass*: string
    text*: string
    dismissible*: bool
    actions*: seq[StatusNotificationActionRecord]

  StatusBaseModel* = object
    language*: string
    encoding*: string
    processClass*: string
    processText*: string
    stableBusy*: bool
    showTestMovement*: bool
    testMovementText*: string
    showDisconnected*: bool
    disconnectedText*: string
    disconnectedTitle*: string
    showFinished*: bool
    locationText*: string
    locationTitle*: string
    copyTooltipActive*: bool
    editorFilePath*: string
      ## Path of the file open in the active Monaco editor tab, or "" when no
      ## editor is open.  Shown on the right side of the status bar.
    editorCursorLine*: int
      ## 1-indexed cursor line in the active editor; 0 when unknown.
    editorCursorCol*: int
      ## 1-indexed cursor column; 0 when unknown.
    buildLabel*: string
      ## WHAT THIS PAGE WAS BUILT FROM, e.g. `cloud 7ae43783`, or "" when the
      ## build does not know — which is every desktop build, because Electron
      ## is not served by anything and carries no deployment descriptor.
      ##
      ## "" renders NO ELEMENT. That is the property that keeps this change
      ## invisible to the desktop: `#status-base`'s DOM is byte-for-byte what
      ## it was, so the status-bar footer contract, the render-stability spec
      ## and the bottom-strip selector guard all see exactly what they saw.
      ##
      ## Status-Bar.md's inclusion rule is "the status bar shows facts that are
      ## currently true", and "this tab is running commit X" is one — it is,
      ## in fact, the only fact about the page that a user cannot obtain from
      ## the page by any other means.
    buildTitle*: string
      ## The full 40-hex identity for the label's `title=`. The label is
      ## abbreviated so it fits; the tooltip is what a user copies into a bug
      ## report.
    certificate*: StatusCertificateModel
      ## SB-1's test-certificate indicator. `certificate.label == ""` renders
      ## nothing at all — see `StatusCertificateModel`.
    build*: StatusBuildModel
      ## PLAT-56: the build indicator; empty renders nothing.
    plugins*: string
      ## The installed plugins' item (Extensibility-Model.md §11): their
      ## status items, the top plugin layer and its plugin, a plugin waiting
      ## for consent. "" renders NO ELEMENT, so a renderer with no plugins
      ## emits the DOM it emitted before.
    pluginsTitle*: string
    hideStatusBar*: bool
      ## `editor.statusBar.visible == false`: hides `#status-base` while
      ## keeping floating notifications visible.
    compactStatusBar*: bool
      ## `editor.statusBar.compact == true`: renders compact 28px bar height.
    modeLabel*: string
      ## Optional product/keymap mode pill (from `status_bar_vm`).
    diagnosticsLabel*: string
      ## Optional file diagnostic counts (`E:2 W:1`).
    diagnosticsSeverity*: string
      ## `"error"` | `"warning"` | `""`.
    diagnosticsTitle*: string
    indentationLabel*: string
      ## Optional indentation fact (`Spaces: 4` / `Tabs: 4`).
    lineEndingsLabel*: string
      ## Optional line-ending fact (`LF` / `CRLF`).
    wordWrapLabel*: string
      ## Optional `"Wrap"` indicator when soft wrap is active.
    hideLanguage*: bool
    hideEncoding*: bool
    hideCursorPosition*: bool

  StatusShellModel* = object
    activeNotifications*: seq[StatusNotificationRecord]
    hasOperationNotification*: bool
    operationNotification*: StatusNotificationRecord
    base*: StatusBaseModel
    showNotifications*: bool
    notificationHistory*: seq[StatusNotificationRecord]
    showBugReport*: bool

  StatusShellCallbacks* = object
    onPauseActiveNotifications*: proc()
    onResumeActiveNotifications*: proc()
    onDismissNotification*: proc(notificationIndex: int)
    onNotificationAction*: proc(notificationIndex: int; actionIndex: int)
    onCopyLocation*: proc()
    onSendBugReport*: proc(title: string; description: string)
    onSelectBuildStatus*: proc()
      ## PLAT-56 (§3.10): the build indicator pressed — the Build Output pane
      ## revealed.
    onSelectCertificate*: proc()
      ## Selecting the indicator. Toggles the disclosure — and, on the way
      ## open, re-reads, because the detail is a claim about the current state
      ## and the moment the user asks is the worst moment to be stale.

const
  StatusRootClass* = "status-shell"
  StatusBaseId* = "status-base"
  CollapsedIconZoneHostId* = "auto-hide-collapsed-icon-zone"
  CollapsedIconZoneRightHostId* = "auto-hide-collapsed-icon-zone-right"
  CollapsedIconZoneClass* = "collapsed-icon-zone"
  BottomStripHostId* = "auto-hide-bottom-strip"
  BottomStripClass* = "auto-hide-bottom-strip"

proc invokePause(callbacks: StatusShellCallbacks) =
  if not callbacks.onPauseActiveNotifications.isNil:
    callbacks.onPauseActiveNotifications()

proc invokeResume(callbacks: StatusShellCallbacks) =
  if not callbacks.onResumeActiveNotifications.isNil:
    callbacks.onResumeActiveNotifications()

proc invokeDismiss(callbacks: StatusShellCallbacks; notificationIndex: int) =
  if not callbacks.onDismissNotification.isNil:
    callbacks.onDismissNotification(notificationIndex)

proc invokeAction(
    callbacks: StatusShellCallbacks;
    notificationIndex: int;
    actionIndex: int) =
  if not callbacks.onNotificationAction.isNil:
    callbacks.onNotificationAction(notificationIndex, actionIndex)

proc dismissHandler(callbacks: StatusShellCallbacks;
                    notificationIndex: int): proc() =
  ## The click handler of one notification's dismiss button.
  ##
  ## A FACTORY, as is `actionHandler` below: the notifications and their
  ## action buttons are built in `for` loops, and Nim closures capture by
  ## reference -- a `let` in a loop body is ONE variable for the whole loop.
  ## The inline closures these replace made every dismiss button dismiss the
  ## LAST notification, and every action button fire the last notification's
  ## last action (codetracer#860 sweep;
  ## https://nim-lang.org/docs/manual.html#procedures-closures).
  result = proc() = callbacks.invokeDismiss(notificationIndex)

proc actionHandler(callbacks: StatusShellCallbacks;
                   notificationIndex, actionIndex: int): proc() =
  ## The click handler of one notification action button; per button for
  ## the reason `dismissHandler` gives.
  result = proc() = callbacks.invokeAction(notificationIndex, actionIndex)

proc invokeCopyLocation(callbacks: StatusShellCallbacks) =
  if not callbacks.onCopyLocation.isNil:
    callbacks.onCopyLocation()

proc invokeSelectBuildStatus(callbacks: StatusShellCallbacks) =
  if not callbacks.onSelectBuildStatus.isNil:
    callbacks.onSelectBuildStatus()

proc invokeSelectCertificate(callbacks: StatusShellCallbacks) =
  if not callbacks.onSelectCertificate.isNil:
    callbacks.onSelectCertificate()

proc invokeSendBugReport(
    callbacks: StatusShellCallbacks;
    title: string;
    description: string) =
  if not callbacks.onSendBugReport.isNil:
    callbacks.onSendBugReport(title, description)

proc notificationClass(notification: StatusNotificationRecord): string =
  "status-notification ct-notification ct-notification-" &
    notification.kindClass & "-" & notification.variantClass

proc copyTooltipClass(active: bool): string =
  if active:
    "custom-tooltip active"
  else:
    "custom-tooltip "

proc notificationSignature(notification: StatusNotificationRecord): string =
  ## Everything about one notification record that decides its DOM shape.
  ## Notification text is included even though it is "just text": the
  ## notification list is rebuilt wholesale when it changes, so there is no
  ## in-place update path for it and no benefit in distinguishing the cases.
  result = $notification.index & "\x1f" & notification.kindClass & "\x1f" &
    notification.variantClass & "\x1f" & notification.text & "\x1f" &
    (if notification.dismissible: "1" else: "0")
  for action in notification.actions:
    result.add("\x1f" & action.label)

proc statusStructureSignature*(model: StatusShellModel): string =
  ## A digest of everything in `model` that changes the *shape* of the status
  ## bar's DOM, as opposed to the text/class values carried by nodes that
  ## already exist.
  ##
  ## `renderStatusInto` uses it as a cheap "can I patch instead of rebuild?"
  ## test.  Deliberately excluded — and therefore patched in place — are
  ## `language`, `encoding`, `processClass`, `processText`,
  ## `testMovementText`, `disconnectedText`, `disconnectedTitle`,
  ## `locationText`, `locationTitle`, `copyTooltipActive`,
  ## `editorFilePath`, `editorCursorLine` and `editorCursorCol`.  Those are
  ## exactly the fields that change on every debugger step, and keeping their
  ## nodes alive across a step is what makes `.location-path` a stable element
  ## rather than a new one 60+ times per trace open (Value-Origin-Tracking
  ## milestone M46).
  ##
  ## EVERY field of `StatusShellModel` must appear either here or in
  ## `patchStatusValues`.  A field in neither renders once and then never
  ## updates again, which is a silent staleness bug rather than a loud one —
  ## `disconnectedText` was in neither when this split was introduced, and
  ## escaped notice only because it is currently a constant.
  ##
  ## `locationText` participates only through `locationText.len > 0`, because
  ## an empty location renders no `.location-path` element at all while a
  ## non-empty one always renders the same three nodes.
  result = "v1"
  result.add("|tm:" & (if model.base.showTestMovement: "1" else: "0"))
  result.add("|dc:" & (if model.base.showDisconnected: "1" else: "0"))
  result.add("|fi:" & (if model.base.showFinished: "1" else: "0"))
  result.add("|sb:" & (if model.base.stableBusy: "1" else: "0"))
  result.add("|lo:" & (if model.base.locationText.len > 0: "1" else: "0"))
  # editorFilePath, editorCursorLine, editorCursorCol: patched in-place; no structural effect.
  # THE WHOLE LABEL, not a presence bit. It is a deployment constant, so it
  # never changes within a page and can never cost a rebuild; including it in
  # full is the cheapest way to satisfy this proc's own rule — every field of
  # the model appears here or in `patchStatusValues` — without adding a patch
  # path for a value that cannot vary. `buildTitle` is derived from the same
  # identity and rides along with it.
  result.add("|bu:" & model.base.buildLabel)
  # THE CERTIFICATE INDICATOR'S SHAPE, not its values. Presence decides whether
  # the span exists at all; `disclosed` decides whether the disclosure subtree
  # does; and the detail rows decide how many nodes are in it. `label`,
  # `stateClass`, `title`, `summary`, `remedy` and `authenticityNote` are
  # deliberately absent here and patched in place by `patchStatusValues` — they
  # change when the tree does, and rebuilding the shell for a state change
  # would reintroduce exactly the re-render churn M46 removed.
  # PLAT-56: the build indicator's presence; its words, icon and class are
  # patched in place.
  result.add("|bs:" & (if model.base.build.text.len > 0: "1" else: "0"))
  # The plugins' item: rebuilt when its words change, which is rare (a
  # plugin's status item, a layer pushed or popped), never on a step.
  result.add("|pl:" & model.base.plugins & "\x1e" & model.base.pluginsTitle)
  result.add("|hs:" & (if model.base.hideStatusBar: "1" else: "0"))
  result.add("|cs:" & (if model.base.compactStatusBar: "1" else: "0"))
  result.add("|ml:" & (if model.base.modeLabel.len > 0: "1" else: "0"))
  result.add("|dl:" & (if model.base.diagnosticsLabel.len > 0: "1" else: "0"))
  result.add("|il:" & (if model.base.indentationLabel.len > 0: "1" else: "0"))
  result.add("|el:" & (if model.base.lineEndingsLabel.len > 0: "1" else: "0"))
  result.add("|wl:" & (if model.base.wordWrapLabel.len > 0: "1" else: "0"))
  result.add("|hl:" & (if model.base.hideLanguage: "1" else: "0"))
  result.add("|he:" & (if model.base.hideEncoding: "1" else: "0"))
  result.add("|hc:" & (if model.base.hideCursorPosition: "1" else: "0"))
  result.add("|ce:" & (if model.base.certificate.label.len > 0: "1" else: "0"))
  result.add("|cd:" & (if model.base.certificate.disclosed: "1" else: "0"))
  if model.base.certificate.disclosed:
    result.add("|cr:" & (if model.base.certificate.remedy.len > 0: "1" else: "0"))
    result.add("|cn:" & $model.base.certificate.detail.len)
    for row in model.base.certificate.detail:
      result.add("\x1e" & row.label)
  result.add("|nh:" & (if model.showNotifications: "1" else: "0"))
  result.add("|br:" & (if model.showBugReport: "1" else: "0"))
  result.add("|op:" & (if model.hasOperationNotification: "1" else: "0"))
  if model.hasOperationNotification:
    result.add("\x1e" & notificationSignature(model.operationNotification))
  result.add("|an:" & $model.activeNotifications.len)
  for notification in model.activeNotifications:
    result.add("\x1e" & notificationSignature(notification))
  if model.showNotifications:
    result.add("|hi:" & $model.notificationHistory.len)
    for notification in model.notificationHistory:
      result.add("\x1e" & notificationSignature(notification))

proc renderStatusShell*[R, N](
    r: R;
    model: StatusShellModel;
    callbacks: StatusShellCallbacks = StatusShellCallbacks()): N =
  ## The status bar shell, for every renderer. `model` is a value: the host
  ## redraws on a structural change and patches values in place otherwise
  ## (`renderStatusInto`), so the loops below run once per render.
  let rootClass =
    if model.base.hideStatusBar: StatusRootClass & " ct-status-hidden"
    else: StatusRootClass
  let baseClass =
    if model.base.compactStatusBar: "ct-status-compact"
    else: ""
  ui(r):
    tdiv(id = "status", class = rootClass):
      tdiv(
          id = "active-notifications",
          onmouseenter = proc() = callbacks.invokePause(),
          onmouseleave = proc() = callbacks.invokeResume()):
        for modelIndex in 0 ..< model.activeNotifications.len:
          var notification = model.activeNotifications[modelIndex]
          let notificationIndex = notification.index
          tdiv(class = notificationClass(notification)):
            tdiv(class = "notification-wrapper"):
              tdiv(class = "notification-icon " & notification.kindClass):
                discard
              tdiv(class = "notification-message"):
                text notification.text
              if notification.dismissible:
                tdiv(
                    class = "notification-button dismiss-notification-button " &
                      notification.kindClass, title = "Dismiss",
                    onclick = dismissHandler(callbacks, notificationIndex)):
                  discard
            for actionIndex, action in notification.actions:
              let currentActionIndex = actionIndex
              tdiv(class = "notification-action-wrapper"):
                tdiv(
                    class = "notification-action-button action-notification-button " &
                      notification.kindClass,
                    onclick = actionHandler(callbacks, notificationIndex,
                                           currentActionIndex)):
                  text action.label

      if model.hasOperationNotification:
        tdiv(class = "debug-notification"):
          var notification = model.operationNotification
          let notificationIndex = notification.index
          tdiv(class = notificationClass(notification)):
            tdiv(class = "notification-wrapper"):
              tdiv(class = "notification-icon " & notification.kindClass):
                discard
              tdiv(class = "notification-message"):
                text notification.text
              if notification.dismissible:
                tdiv(
                    class = "notification-button dismiss-notification-button " &
                      notification.kindClass, title = "Dismiss",
                    onclick = dismissHandler(callbacks, notificationIndex)):
                  discard
            for actionIndex, action in notification.actions:
              let currentActionIndex = actionIndex
              tdiv(class = "notification-action-wrapper"):
                tdiv(
                    class = "notification-action-button action-notification-button " &
                      notification.kindClass,
                    onclick = actionHandler(callbacks, notificationIndex,
                                           currentActionIndex)):
                  text action.label

      tdiv(id = StatusBaseId, class = baseClass):
        tdiv(id = CollapsedIconZoneHostId, class = CollapsedIconZoneClass):
          discard
        tdiv(id = "file-info-status"):
          if model.base.modeLabel.len > 0:
            span(class = "status-mode-pill status-inline",
                 title = "Active mode: " & model.base.modeLabel):
              text model.base.modeLabel
          if not model.base.hideLanguage:
            span(class = "file-info-status-language status-inline"):
              text model.base.language
          if not model.base.hideLanguage and not model.base.hideEncoding:
            tdiv(class = "separate-bar"):
              discard
          if not model.base.hideEncoding:
            span(class = "file-info-status-encoding status-inline"):
              text model.base.encoding
          if model.base.indentationLabel.len > 0:
            span(class = "status-indentation status-buffer-fact status-inline"):
              text model.base.indentationLabel
          if model.base.lineEndingsLabel.len > 0:
            span(class = "status-line-endings status-buffer-fact status-inline"):
              text model.base.lineEndingsLabel
          if model.base.wordWrapLabel.len > 0:
            span(class = "status-word-wrap status-buffer-fact status-inline"):
              text model.base.wordWrapLabel
          if model.base.diagnosticsLabel.len > 0:
            span(class = "status-diagnostics status-inline status-diagnostics-" &
                         model.base.diagnosticsSeverity,
                 title = model.base.diagnosticsTitle):
              text model.base.diagnosticsLabel
          if not model.base.hideCursorPosition:
            span(class = "editor-cursor-position status-inline"):
              text (if model.base.editorCursorLine > 0:
                      "Ln " & $model.base.editorCursorLine & ", Col " &
                      $model.base.editorCursorCol
                    else: "")
          span(id = "operation-status"):
            if model.base.stableBusy:
              span(id = "stable-status", class = model.base.processClass):
                text model.base.processText
        tdiv(id = BottomStripHostId, class = BottomStripClass):
          discard
        if model.base.showTestMovement:
          span(class = "test-movement"):
            text model.base.testMovementText
        span(class = "status-right"):
          # The installed plugins' item (Extensibility-Model.md §11).
          if model.base.plugins.len > 0:
            span(class = "plugin-status status-inline", role = "status",
                 `aria-live` = "polite", title = model.base.pluginsTitle,
                 `data-ct-plugin-status` = "1"):
              text model.base.plugins
          # PLAT-56: THE BUILD INDICATOR (Build-Output-Pane.md §3.10) — the
          # current build's verdict, always on the bar; pressed, the Build
          # Output pane is revealed.
          if model.base.build.text.len > 0:
            span(
                class = "build-status status-inline build-status-" &
                        model.base.build.stateClass,
                role = "status",
                `aria-live` = "polite",
                title = model.base.build.text,
                onclick = proc() = callbacks.invokeSelectBuildStatus()):
              span(class = "build-status-icon"):
                text model.base.build.icon
              span(class = "build-status-text"):
                text model.base.build.text
          # THE TEST-CERTIFICATE INDICATOR (SB-1). Ambient chrome: a fact that
          # is currently true about the tree, not an event and not a panel.
          # Rendered only when a model was supplied, so every build and mode
          # that has not wired one emits exactly the DOM it emitted before.
          if model.base.certificate.label.len > 0:
            span(
                class = "test-certificate-status status-inline " &
                        "test-certificate-" & model.base.certificate.stateClass,
                role = "status",
                `aria-live` = "polite",
                `data-certificate-state` = model.base.certificate.stateClass,
                title = model.base.certificate.title,
                onclick = proc() = callbacks.invokeSelectCertificate()):
              span(class = "test-certificate-label"):
                text model.base.certificate.label
              # THE DISCLOSURE LIVES INSIDE THE INDICATOR. Status-Bar.md:
              # selecting it reveals detail "without opening a panel or
              # disturbing the layout" — so it is a child of the indicator's
              # own span, positioned out of flow by the stylesheet, and no
              # layout slot, tab or GoldenLayout arrangement is involved.
              if model.base.certificate.disclosed:
                tdiv(id = "test-certificate-disclosure",
                     class = "test-certificate-disclosure"):
                  tdiv(class = "test-certificate-summary"):
                    text model.base.certificate.summary
                  # NEVER ABBREVIATED AWAY. This is the sentence that keeps
                  # "Certified" from being read as "verified as unforgeable"
                  # (Status-Bar.md Notes), so it renders in every state.
                  tdiv(class = "test-certificate-authenticity"):
                    text model.base.certificate.authenticityNote
                  if model.base.certificate.remedy.len > 0:
                    tdiv(class = "test-certificate-remedy"):
                      text model.base.certificate.remedy
                  for rowIndex in 0 ..< model.base.certificate.detail.len:
                    let row = model.base.certificate.detail[rowIndex]
                    # Indexed by attribute rather than by position. The
                    # disclosure's other children (summary, authenticity, an
                    # optional remedy) are also `div`s, so `nth-of-type` would
                    # count them and `nth-child` would shift by one whenever
                    # the remedy is absent — which is exactly the certified
                    # state.
                    tdiv(class = "test-certificate-row",
                         `data-certificate-row` = $rowIndex):
                      span(class = "test-certificate-row-label"):
                        text row.label
                      span(class = "test-certificate-row-value"):
                        text row.value
          # THE BUILD IDENTITY, first in the right-hand group and rendered only
          # when this build knows one. See `StatusBaseModel.buildLabel`: on the
          # desktop it is "" and nothing at all is emitted here.
          if model.base.buildLabel.len > 0:
            span(
                class = "build-identity status-inline",
                title = model.base.buildTitle):
              text model.base.buildLabel
          if model.base.showDisconnected:
            span(
                class = "status-inline disconnected-status",
                role = "status",
                `aria-live` = "polite",
                title = model.base.disconnectedTitle):
              text model.base.disconnectedText
          span(id = "location-status"):
            if model.base.showFinished:
              span(class = "finished"):
                text "Finished"
            elif model.base.locationText.len > 0:
              span(
                  class = "location-path status-inline",
                  `data-toggle` = "tooltip",
                  `data-placement` = "bottom",
                  title = model.base.locationTitle):
                text model.base.locationText
              button(
                  id = "copy-path-image",
                  class = "ct-button-image-md-secondary ct-button-no-border",
                  onclick = proc() = callbacks.invokeCopyLocation()):
                discard
              tdiv(class = copyTooltipClass(model.base.copyTooltipActive)):
                text "Path copied to clipboard"

        tdiv(id = CollapsedIconZoneRightHostId, class = CollapsedIconZoneClass):
          discard

      if model.showNotifications:
        tdiv(id = "notifications-container"):
          tdiv(class = "status-notification-header"):
            text "Notifications"
          for modelIndex in 0 ..< model.notificationHistory.len:
            var notification = model.notificationHistory[modelIndex]
            let notificationIndex = notification.index
            tdiv(class = notificationClass(notification)):
              tdiv(class = "notification-wrapper"):
                tdiv(class = "notification-icon " & notification.kindClass):
                  discard
                tdiv(class = "notification-message"):
                  text notification.text
                if notification.dismissible:
                  tdiv(
                      class = "notification-button dismiss-notification-button " &
                        notification.kindClass, title = "Dismiss",
                      onclick = dismissHandler(callbacks, notificationIndex)):
                    discard
              for actionIndex, action in notification.actions:
                let currentActionIndex = actionIndex
                tdiv(class = "notification-action-wrapper"):
                  tdiv(
                      class = "notification-action-button action-notification-button " &
                        notification.kindClass,
                      onclick = actionHandler(callbacks, notificationIndex,
                                             currentActionIndex)):
                    text action.label

      if model.showBugReport:
        tdiv(id = "bug-report-container"):
          tdiv(class = "bug-report-header"):
            text "Report a problem"
          tdiv(class = "status-bug-report-form"):
            tdiv(class = "status-bug-report-textarea"):
              tdiv(class = "bug-report-text"):
                text "Title (Optional)"
              tdiv():
                # The shared panel field (input.styl, D-41); it had no class.
                input(id = "bug-report-title", `type` = "text", class = "ct-input-panel")
              tdiv(class = "bug-report-text"):
                text "Description (Optional)"
              tdiv():
                textarea(id = "bug-report-description"):
                  discard
            tdiv(class = "bug-report-button-container"):
              text "Your logs are attached. They can contain file " &
                   "paths and source code from this session."
              button(
                  class = "bug-report-button",
                  onclick = proc() =
                    callbacks.invokeSendBugReport("", "")):
                text "Send report"

when defined(js):
  proc inputValue(node: isonim_dom.Element): cstring {.importjs: "(#.value || '')".}
  proc setInputValue(node: isonim_dom.Element; value: cstring) {.importjs: "#.value = #".}
  proc statusEventKey(ev: isonim_dom.Event): cstring {.importjs: "(#.key || '')".}
  proc statusEventCtrl(ev: isonim_dom.Event): bool {.importjs: "!!#.ctrlKey".}
  proc statusEventMeta(ev: isonim_dom.Event): bool {.importjs: "!!#.metaKey".}

  proc readInputValue(id: cstring): string =
    let node = isonim_dom.getElementById(isonim_dom.document, id)
    if isonim_dom.isNodeNil(isonim_dom.Node(node)):
      return ""
    $node.inputValue()

  proc clearInputValue(id: cstring) =
    let node = isonim_dom.getElementById(isonim_dom.document, id)
    if not isonim_dom.isNodeNil(isonim_dom.Node(node)):
      node.setInputValue(cstring"")

  proc sendBugReportFromDom(callbacks: StatusShellCallbacks) =
    callbacks.invokeSendBugReport(
      readInputValue(cstring"bug-report-title"),
      readInputValue(cstring"bug-report-description"))
    clearInputValue(cstring"bug-report-title")
    clearInputValue(cstring"bug-report-description")

  proc wireBugReportShortcuts(callbacks: StatusShellCallbacks) =
    for id in [cstring"bug-report-title", cstring"bug-report-description"]:
      let node = isonim_dom.getElementById(isonim_dom.document, id)
      if isonim_dom.isNodeNil(isonim_dom.Node(node)):
        continue
      isonim_dom.addEventListener(isonim_dom.Node(node), cstring KeyDownEvent,
        proc(ev: isonim_dom.Event) =
          if fieldKeyOf($ev.statusEventKey(), ctrl = ev.statusEventCtrl(),
                        meta = ev.statusEventMeta()) == fkCommitModified:
            sendBugReportFromDom(callbacks))

  proc querySelectorIn(
      root: isonim_dom.Element;
      selector: cstring): isonim_dom.Element {.importjs: "#.querySelector(#)".}

  proc patchText(
      root: isonim_dom.Element; selector: cstring; value: string) =
    ## Replace the text of an existing node without touching the node itself.
    let node = root.querySelectorIn(selector)
    if isonim_dom.isNodeNil(isonim_dom.Node(node)):
      return
    let next = cstring(value)
    # Skip the write when nothing changed: assigning `textContent` discards
    # and recreates the child text node even for an identical string, and
    # the status bar is asked to re-render far more often than its text
    # actually moves.
    if isonim_dom.Node(node).textContent != next:
      isonim_dom.Node(node).textContent = next

  proc patchAttribute(
      root: isonim_dom.Element; selector, name: cstring; value: string) =
    let node = root.querySelectorIn(selector)
    if isonim_dom.isNodeNil(isonim_dom.Node(node)):
      return
    let next = cstring(value)
    if isonim_dom.getAttribute(node, name) != next:
      isonim_dom.setAttribute(node, name, next)

  proc patchStatusValues(
      container: isonim_dom.Element; model: StatusShellModel) =
    ## Update every value-carrying node the structure signature deliberately
    ## ignores, leaving the elements — and therefore any locator or reference
    ## already resolved against them — in place.
    container.patchText(cstring".file-info-status-language", model.base.language)
    container.patchText(cstring".file-info-status-encoding", model.base.encoding)
    if model.base.stableBusy:
      container.patchText(cstring"#stable-status", model.base.processText)
      container.patchAttribute(
        cstring"#stable-status", cstring"class", model.base.processClass)
    if model.base.showTestMovement:
      container.patchText(cstring".test-movement", model.base.testMovementText)
    if model.base.showDisconnected:
      container.patchText(
        cstring".disconnected-status", model.base.disconnectedText)
      container.patchAttribute(
        cstring".disconnected-status", cstring"title",
        model.base.disconnectedTitle)
    if model.base.build.text.len > 0:
      container.patchText(cstring".build-status-text", model.base.build.text)
      container.patchText(cstring".build-status-icon", model.base.build.icon)
      container.patchAttribute(
        cstring".build-status", cstring"class",
        "build-status status-inline build-status-" &
          model.base.build.stateClass)
      container.patchAttribute(
        cstring".build-status", cstring"title", model.base.build.text)
    if model.base.certificate.label.len > 0:
      container.patchText(
        cstring".test-certificate-label", model.base.certificate.label)
      container.patchAttribute(
        cstring".test-certificate-status", cstring"class",
        "test-certificate-status status-inline test-certificate-" &
          model.base.certificate.stateClass)
      container.patchAttribute(
        cstring".test-certificate-status", cstring"data-certificate-state",
        model.base.certificate.stateClass)
      container.patchAttribute(
        cstring".test-certificate-status", cstring"title",
        model.base.certificate.title)
      if model.base.certificate.disclosed:
        container.patchText(
          cstring".test-certificate-summary", model.base.certificate.summary)
        container.patchText(
          cstring".test-certificate-authenticity",
          model.base.certificate.authenticityNote)
        if model.base.certificate.remedy.len > 0:
          container.patchText(
            cstring".test-certificate-remedy", model.base.certificate.remedy)
        # The row LABELS are in the structure signature, so a disclosure whose
        # rows are patched here always has the same rows in the same order —
        # which is what makes indexing by position correct rather than lucky.
        for index in 0 ..< model.base.certificate.detail.len:
          container.patchText(
            cstring("[data-certificate-row=\"" & $index &
                    "\"] .test-certificate-row-value"),
            model.base.certificate.detail[index].value)
    if not model.base.showFinished and model.base.locationText.len > 0:
      container.patchText(cstring".location-path", model.base.locationText)
      container.patchAttribute(
        cstring".location-path", cstring"title", model.base.locationTitle)
      container.patchAttribute(
        cstring"#location-status .custom-tooltip", cstring"class",
        copyTooltipClass(model.base.copyTooltipActive))
    let lnCol =
      if model.base.editorCursorLine > 0:
        "Ln " & $model.base.editorCursorLine & ", Col " & $model.base.editorCursorCol
      else:
        ""
    container.patchText(cstring".editor-cursor-position", lnCol)
    if model.base.modeLabel.len > 0:
      container.patchText(cstring".status-mode-pill", model.base.modeLabel)
      container.patchAttribute(cstring".status-mode-pill", cstring"title",
        "Active mode: " & model.base.modeLabel)
    if model.base.diagnosticsLabel.len > 0:
      container.patchText(cstring".status-diagnostics", model.base.diagnosticsLabel)
      container.patchAttribute(cstring".status-diagnostics", cstring"class",
        "status-diagnostics status-inline status-diagnostics-" &
        model.base.diagnosticsSeverity)
      container.patchAttribute(cstring".status-diagnostics", cstring"title",
        model.base.diagnosticsTitle)
    if model.base.indentationLabel.len > 0:
      container.patchText(cstring".status-indentation", model.base.indentationLabel)
    if model.base.lineEndingsLabel.len > 0:
      container.patchText(cstring".status-line-endings", model.base.lineEndingsLabel)
    if model.base.wordWrapLabel.len > 0:
      container.patchText(cstring".status-word-wrap", model.base.wordWrapLabel)

  const
    ## Attribute stamped on the host so a later render can tell whether the
    ## DOM it finds was built from a structurally identical model.  Kept on
    ## the host rather than in a module-level `var` because the host is the
    ## thing whose children we are reasoning about: if anything else clears
    ## it, the attribute goes with it and we correctly fall back to a rebuild.
    StatusStructureAttr* = cstring"data-status-structure"

  proc renderStatusInto*(
      r: WebRenderer;
      container: isonim_dom.Element;
      model: StatusShellModel;
      callbacks: StatusShellCallbacks = StatusShellCallbacks()): bool
      {.discardable.} =
    ## Render `model` into the status host, reusing the existing DOM whenever
    ## the model's *structure* is unchanged.  Returns `true` when the subtree
    ## was rebuilt from scratch, so callers can re-mount anything they own
    ## inside it (the bottom strip and collapsed icon-zone hosts) exactly when
    ## those hosts are actually new.
    ##
    ## Why this is not an unconditional rebuild any more: the previous version
    ## removed every child of `#status` and re-created the whole subtree on
    ## each of the 60+ redraws a single trace open triggers, so `.location-path`,
    ## `#copy-path-image`, `#file-info-status` and both auto-hide hosts were
    ## destroyed and re-created dozens of times per second while the app was
    ## still loading.  See Value-Origin-Tracking milestone M46.
    let containerNode = isonim_dom.Node(container)
    let signature = cstring(statusStructureSignature(model))
    let previous = isonim_dom.getAttribute(container, StatusStructureAttr)

    if not isonim_dom.isNodeNil(containerNode.firstChild) and
       not previous.isNil and previous == signature:
      container.patchStatusValues(model)
      return false

    while not isonim_dom.isNodeNil(containerNode.firstChild):
      discard isonim_dom.removeChild(containerNode, containerNode.firstChild)

    let shell = renderStatusShell[WebRenderer, isonim_dom.Element](
      r, model, callbacks)
    let shellNode = isonim_dom.Node(shell)
    while not isonim_dom.isNodeNil(shellNode.firstChild):
      discard isonim_dom.appendChild(containerNode, shellNode.firstChild)

    isonim_dom.setAttribute(container, StatusStructureAttr, signature)

    if model.showBugReport:
      let button = isonim_dom.getElementById(
        isonim_dom.document,
        cstring"bug-report-container").toJs.querySelector(cstring".bug-report-button")
      if not button.isNil:
        button.onclick = proc() = sendBugReportFromDom(callbacks)
      wireBugReportShortcuts(callbacks)

    true
