## caption_pie_test.nim
##
## The progress pie of CodeTracer's own agent indicator on the web
## (`ui/caption_pie.captionPieOf`, which `ui/caption_bar_progress` draws):
## every state of the agent's progress (`AgentProgressState`) maps to its pie
## role and its words, an idle agent draws no pie, and the milestones are the
## pie's wedge and its accessible name.
##
## The roles are the ones every Agent Harbor pie uses, so CodeTracer's own
## agent reads like any session: initializing and working are running
## (success), waiting for input waits for the reader (warning), paused is
## neither working nor ended (idle), completed has ended (ended, grey), failed
## is error.
##
## JS-only because its subject is: the caption is a module of the web front
## end, and `AgentProgress` comes from the common types the JS build includes
## (`types.nim`). No mocks: the function under test is the one the indicator
## draws from.

import std/[options, strutils, unittest]

import ../types
import ../ui/caption_pie
import nim_agents_isonim_viewmodels/agent_harbor/progress_pie

proc progressOf(state: AgentProgressState; done = 3, total = 7): AgentProgress =
  AgentProgress(state: state, taskName: cstring"Port the parser",
                milestonesCompleted: done, milestonesTotal: total)

suite "the caption indicator's progress pie":
  test "an idle agent draws no pie":
    check captionPieOf(progressOf(AgentIdle)).isNone

  test "every other state has its role and its words":
    const Expected = [
      (AgentInitializing, prSuccess, "initializing"),
      (AgentWorking, prSuccess, "working"),
      (AgentWaitingInput, prWarning, "waiting for input"),
      (AgentPaused, prIdle, "paused"),
      (AgentCompleted, prEnded, "completed"),
      (AgentFailed, prError, "failed")]
    var seen = @[AgentIdle]
    for (state, role, word) in Expected:
      checkpoint $state
      seen.add state
      let pie = captionPieOf(progressOf(state))
      check pie.isSome
      check pie.get.role == role
      check pie.get.label == word & ", 3 of 7 milestones, " & $pie.get.percent & "%"
    # Every state is answered, so a state added later fails here first.
    check seen.len == ord(high(AgentProgressState)) + 1

  test "the milestones are the wedge, completed of total":
    let pie = captionPieOf(progressOf(AgentWorking, 3, 7)).get
    check pie.known
    check pie.done == 3 and pie.total == 7
    check abs(pie.fraction - 3 / 7) < 1e-9
    check pie.label.startsWith("working, 3 of 7 milestones, ")

  test "no milestones declared is unknown progress, never 0 %":
    let pie = captionPieOf(progressOf(AgentWorking, 0, 0)).get
    check not pie.known
    check pie.label == "working, " & ProgressUnknownWords
