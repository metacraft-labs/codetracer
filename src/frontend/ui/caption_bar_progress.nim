## Caption bar progress indicator for the CodeTracer GUI (M9).
##
## Displays an animated progress bar in the application caption/title bar
## area showing the agent's current milestone progress. The indicator:
##
## - Shows the agent state (Idle, Working, Completed, etc.) with colour coding
## - Draws the progress pie (`captionPieOf`): the state by its ink and the
##   milestones completed of total by its wedge, with the milestones in the
##   pie's accessible name and tooltip (no pie while the agent is idle)
## - Shows the name of the current milestone being worked on
## - Is clickable to toggle between user workspace and agent workspace views
## - Expands on hover to show the full milestone list with statuses
##
## The component receives state updates via ``AgentProgress`` objects pushed
## through the ``IPC_AGENT_PROGRESS`` IPC channel by the agent runtime.
##
## Reference: codetracer-specs/DeepReview/Agentic-Coding-Integration.md

import
  ui_imports, ../utils, ../communication,
  std/options
import nim_agents_isonim_viewmodels/agent_harbor/progress_pie
import ../viewmodel/views/agent_harbor_palette
import ./caption_pie

export caption_pie

when defined(js):
  import ../viewmodel/views/isonim_agent_harbor_pie_view
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom
  from isonim/dsl/ui import ui
  from isonim/core/computation import createRenderEffect

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc stateLabel(state: AgentProgressState): cstring =
  ## Human-readable label for each agent state.
  case state
  of AgentIdle: cstring"Idle"
  of AgentInitializing: cstring"Initializing..."
  of AgentWorking: cstring"Working"
  of AgentWaitingInput: cstring"Waiting for input"
  of AgentPaused: cstring"Paused"
  of AgentCompleted: cstring"Completed"
  of AgentFailed: cstring"Failed"

proc stateCssClass(state: AgentProgressState): cstring =
  ## CSS modifier class for the progress indicator based on state.
  case state
  of AgentIdle: cstring"caption-progress-idle"
  of AgentInitializing: cstring"caption-progress-initializing"
  of AgentWorking: cstring"caption-progress-working"
  of AgentWaitingInput: cstring"caption-progress-waiting"
  of AgentPaused: cstring"caption-progress-paused"
  of AgentCompleted: cstring"caption-progress-completed"
  of AgentFailed: cstring"caption-progress-failed"

proc milestoneStatusIcon(status: MilestoneStatus): cstring =
  ## Character icon for milestone status in the expanded list.
  case status
  of MilestonePending: cstring"[ ]"
  of MilestoneInProgress: cstring"[>]"
  of MilestoneCompleted: cstring"[x]"
  of MilestoneFailed: cstring"[!]"
  of MilestoneSkipped: cstring"[-]"

proc milestoneStatusClass(status: MilestoneStatus): cstring =
  ## CSS class for milestone status colouring.
  case status
  of MilestonePending: cstring"milestone-pending"
  of MilestoneInProgress: cstring"milestone-in-progress"
  of MilestoneCompleted: cstring"milestone-completed"
  of MilestoneFailed: cstring"milestone-failed"
  of MilestoneSkipped: cstring"milestone-skipped"

# ---------------------------------------------------------------------------
# Component lifecycle
# ---------------------------------------------------------------------------

method register*(self: CaptionBarProgressComponent, api: MediatorWithSubscribers) =
  ## Register the component with the mediator event system.
  self.api = api

proc updateProgress*(self: CaptionBarProgressComponent, progress: AgentProgress) =
  ## Update the component with new progress state from the agent runtime.
  self.progress = progress
  # Track the last update time for animation purposes.
  # In a browser environment we would use performance.now(); here we use
  # a simple counter that the caller increments.
  self.lastUpdateMs += 1

# ---------------------------------------------------------------------------
# IsoNim WebRenderer rendering
# ---------------------------------------------------------------------------

when defined(js):

  proc requestCaptionBarProgressRender*(self: CaptionBarProgressComponent)

  proc onContainerClick(self: CaptionBarProgressComponent): proc() =
    ## DSL `onclick = ...` shape factory. Toggles the workspace view
    ## and notifies the caller via IPC.
    result = proc() =
      self.viewState.activeView =
        if self.viewState.activeView == UserWorkspace: AgentWorkspace
        else: UserWorkspace
      self.data.ipc.send(cstring(IPC_WORKSPACE_VIEW_SWITCH), js{
        "view": cstring($self.viewState.activeView),
        "sessionId": self.viewState.agentSessionId
      })
      requestCaptionBarProgressRender(self)

  proc onContainerMouseEnter(self: CaptionBarProgressComponent): proc() =
    result = proc() =
      self.expanded = true
      requestCaptionBarProgressRender(self)

  proc onContainerMouseLeave(self: CaptionBarProgressComponent): proc() =
    result = proc() =
      self.expanded = false
      requestCaptionBarProgressRender(self)

  proc renderIsoNimCaptionBarProgress*(
      r: WebRenderer;
      container: isonim_dom.Element;
      self: CaptionBarProgressComponent) =
    ## Build the caption bar progress DOM using IsoNim WebRenderer,
    ## producing the same DOM structure as the legacy Karax render.
    ##
    ## Structure:
    ##   div.caption-progress-container[.caption-progress-active]
    ##     div.caption-progress-compact.{stateClass}
    ##       span.caption-progress-state  "Working"
    ##       span.caption-progress-task   "task name"  (if non-empty)
    ##       span.caption-progress-pie     (not while idle)
    ##         span.ah-pie[role=img][aria-label="working, 3 of 7 milestones, 42%"]
    ##       span.caption-progress-current "milestone"  (if non-empty)
    ##
    ## The pie (`captionPieOf`) is `PieCaptionPx` across and takes the inks
    ## of the ground drawn under it: the panel the indicator's pane is
    ## (`CaptionPieGround`), and the list hover fill while the row is
    ## hovered (the generated pie sheet's `HoveredCaptionPieSelector`).
    ##     div.caption-progress-milestones  (if expanded)
    ##       div.caption-progress-milestone-item.{statusClass} ...
    ##
    ## The caller invokes this whenever progress or local expanded state
    ## changes; the function clears the container and rebuilds the panel each
    ## time.
    ## (This is plain re-render rather than fine-grained reactivity
    ## because the upstream progress payload is stored on the legacy
    ## component carrier, not an IsoNim signal.)

    # Clear existing content for re-render.
    let containerNode = isonim_dom.Node(container)
    while not isonim_dom.isNodeNil(containerNode.firstChild):
      discard isonim_dom.removeChild(containerNode, containerNode.firstChild)

    let isActive = self.progress.state != AgentIdle
    let outerClass =
      if isActive: "caption-progress-container caption-progress-active"
      else: "caption-progress-container"

    let stateClass = stateCssClass(self.progress.state)
    let compactClass = "caption-progress-compact " & $stateClass

    let pie = captionPieOf(self.progress)
    var pieHost: isonim_dom.Element

    # `mouseenter` and `mouseleave` are non-bubbling DOM events; they
    # are delivered to the element they were registered on, regardless
    # of where the click landed within the subtree.
    let panel = ui(r):
      tdiv(class = outerClass,
           onclick = onContainerClick(self),
           onmouseenter = onContainerMouseEnter(self),
           onmouseleave = onContainerMouseLeave(self)):
        tdiv(class = compactClass):
          span(class = "caption-progress-state"):
            text $stateLabel(self.progress.state)
          if self.progress.taskName.len > 0:
            span(class = "caption-progress-task"):
              text $self.progress.taskName
          if pie.isSome:
            span(ref = pieHost, class = "caption-progress-pie"):
              discard
          if self.progress.currentMilestone.len > 0:
            span(class = "caption-progress-current"):
              text $self.progress.currentMilestone
        if self.expanded and self.progress.milestones.len > 0:
          tdiv(class = "caption-progress-milestones"):
            for milestone in self.progress.milestones:
              let status = milestone.status
              let content = milestone.content
              let priority = milestone.priority
              tdiv(class = "caption-progress-milestone-item " &
                            $milestoneStatusClass(status)):
                span(class = "caption-progress-milestone-icon"):
                  text $milestoneStatusIcon(status)
                span(class = "caption-progress-milestone-content"):
                  text $content
                if priority == cstring"high":
                  span(class = "caption-progress-milestone-priority"):
                    text "HIGH"

    if pie.isSome:
      r.appendChild(pieHost, pieIndicator[WebRenderer, isonim_dom.Element](
        r, pie.get, CaptionPieGround, PieCaptionPx))
    r.appendChild(container, panel)

  proc mountCaptionBarProgress*(host: isonim_dom.Element;
                                 self: CaptionBarProgressComponent) =
    ## Render the caption bar progress into `host`, the container GoldenLayout
    ## built for it, and remember the host for later refreshes.
    self.host = host.toJs
    if isonim_dom.isNodeNil(isonim_dom.Node(host)):
      return
    let r = WebRenderer()
    renderIsoNimCaptionBarProgress(r, host, self)

  proc requestCaptionBarProgressRender*(self: CaptionBarProgressComponent) =
    ## Refresh the direct IsoNim caption-bar mount after explicit progress or
    ## local UI-state changes. This replaces the old global redrawAll hook.
    if self.host.isNil:
      return
    mountCaptionBarProgress(cast[isonim_dom.Element](self.host), self)
else:
  proc requestCaptionBarProgressRender*(self: CaptionBarProgressComponent) =
    discard

# ---------------------------------------------------------------------------
# IPC handler
# ---------------------------------------------------------------------------

proc onAcpAgentProgress*(sender: js, response: JsObject) {.async.} =
  ## IPC handler for agent progress updates from the agent runtime.
  ## Parses the ``AgentProgress`` object from the IPC message and
  ## updates all CaptionBarProgressComponent instances.
  ##
  ## Expected IPC message shape:
  ## ```json
  ## {
  ##   "state": "AgentWorking",
  ##   "taskName": "Implement feature X",
  ##   "milestonesCompleted": 3,
  ##   "milestonesTotal": 7,
  ##   "currentMilestone": "write-tests",
  ##   "milestones": [...]
  ## }
  ## ```

  # Parse the state enum from the string value.
  let stateStr =
    if response.hasOwnProperty(cstring"state"):
      response[cstring"state"].to(cstring)
    else:
      cstring"AgentIdle"

  let state = case $stateStr
    of "AgentIdle": AgentIdle
    of "AgentInitializing": AgentInitializing
    of "AgentWorking": AgentWorking
    of "AgentWaitingInput": AgentWaitingInput
    of "AgentPaused": AgentPaused
    of "AgentCompleted": AgentCompleted
    of "AgentFailed": AgentFailed
    else: AgentIdle

  let taskName =
    if response.hasOwnProperty(cstring"taskName"):
      response[cstring"taskName"].to(cstring)
    else:
      cstring""

  let milestonesCompleted =
    if response.hasOwnProperty(cstring"milestonesCompleted"):
      response[cstring"milestonesCompleted"].to(int)
    else:
      0

  let milestonesTotal =
    if response.hasOwnProperty(cstring"milestonesTotal"):
      response[cstring"milestonesTotal"].to(int)
    else:
      0

  let currentMilestone =
    if response.hasOwnProperty(cstring"currentMilestone"):
      response[cstring"currentMilestone"].to(cstring)
    else:
      cstring""

  # Build the milestones list from the JSON array.
  var milestones: seq[Milestone] = @[]
  if response.hasOwnProperty(cstring"milestones"):
    let milestonesJs = response[cstring"milestones"]
    let length = milestonesJs.toJs.length.to(int)
    for i in 0 ..< length:
      let mJs = milestonesJs[i]
      let mId =
        if mJs.hasOwnProperty(cstring"id"): mJs[cstring"id"].to(cstring) else: cstring""
      let mContent =
        if mJs.hasOwnProperty(cstring"content"): mJs[cstring"content"].to(cstring) else: cstring""
      let mPriority =
        if mJs.hasOwnProperty(cstring"priority"): mJs[cstring"priority"].to(cstring) else: cstring"medium"
      let mStatusStr =
        if mJs.hasOwnProperty(cstring"status"): mJs[cstring"status"].to(cstring) else: cstring"MilestonePending"
      let mStatus = case $mStatusStr
        of "MilestonePending": MilestonePending
        of "MilestoneInProgress": MilestoneInProgress
        of "MilestoneCompleted": MilestoneCompleted
        of "MilestoneFailed": MilestoneFailed
        of "MilestoneSkipped": MilestoneSkipped
        else: MilestonePending
      milestones.add(Milestone(
        id: mId,
        content: mContent,
        priority: mPriority,
        status: mStatus
      ))

  let progress = AgentProgress(
    state: state,
    taskName: taskName,
    milestonesCompleted: milestonesCompleted,
    milestonesTotal: milestonesTotal,
    currentMilestone: currentMilestone,
    milestones: milestones
  )

  # Update all CaptionBarProgressComponent instances.
  for _, comp in data.ui.componentMapping[Content.CaptionBarProgress]:
    let captionBar = CaptionBarProgressComponent(comp)
    captionBar.updateProgress(progress)
    requestCaptionBarProgressRender(captionBar)
