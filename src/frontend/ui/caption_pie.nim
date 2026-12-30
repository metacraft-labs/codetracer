## ui/caption_pie.nim — the progress pie of CodeTracer's own agent indicator
## on the web (`caption_bar_progress`): the agent's progress state as a pie
## role and its words, and its milestones as the wedge.
##
## A module of its own so the mapping can be held by a test without loading
## the renderer the indicator's view runs in (`tests/caption_pie_test.nim`);
## `caption_bar_progress` re-exports it.

import std/options

import ../types   # AgentProgress, AgentProgressState (the common types)
import nim_agents_isonim_viewmodels/agent_harbor/progress_pie

export progress_pie

proc captionPieOf*(progress: AgentProgress): Option[ProgressPie] =
  ## The progress pie of CodeTracer's own agent indicator: the agent's state
  ## as a role of the pies every session line and tab draws, and its
  ## milestones, completed of total, as the wedge. The roles:
  ## - initializing and working are running: success (as a starting or
  ##   working agent's tab);
  ## - waiting for input waits for the reader: warning;
  ## - paused is neither working nor ended: idle;
  ## - completed has ended: ended, grey;
  ## - failed is error.
  ## An idle agent has no task, and the indicator draws no pie (`none`); its
  ## container is the inactive one then. An agent that declared no
  ## milestones has unknown progress (the ring and the dot, never 0 %). The
  ## accessible name is the state's word, then the milestones:
  ## `working, 3 of 7 milestones, 42%`.
  if progress.state == AgentIdle:
    return none(ProgressPie)
  let (role, word) =
    case progress.state
    of AgentIdle: (prIdle, "idle")   # not drawn: answered above
    of AgentInitializing: (prSuccess, "initializing")
    of AgentWorking: (prSuccess, "working")
    of AgentWaitingInput: (prWarning, "waiting for input")
    of AgentPaused: (prIdle, "paused")
    of AgentCompleted: (prEnded, "completed")
    of AgentFailed: (prError, "failed")
  some(progressPie(role, word, progress.milestonesCompleted,
                   progress.milestonesTotal, puMilestones))
