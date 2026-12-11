## test_agent_harbor_activity_input_press_outcome.nim -- what a host is told
## after a press on an opened Agent Harbor session's activity
## (`viewmodel/input/agent_harbor_activity_input.pressActivityElement`, the
## GPUI window's route), on the C and JS backends.
##
## A press on one of the timeline's elements is resolved in the activity's
## scope (the window's pointer rows: a user's row first, else the operation
## the element carries) and run on the timeline. The answer is the operation
## that ran, and "" when none did: the host runs a press the timeline did not
## run itself, as it runs every other press. What is pinned, a behaviour that
## a mutation of the module once got past: a press the timeline did not run
## (a user's row took it to a window operation, or the timeline refused it)
## is reported as no operation, never as one the timeline ran.
##
## The resolver stands in for the host's router over its pointer rows, which
## this module is handed and does not own: one with no rows, so a press runs
## what its element carries, and one with a user's row that takes the press.
## The timeline is the shared viewmodel over a source serving one invented
## session's history.

import std/[json, unittest]

import nim_agents_isonim_viewmodels/agent_harbor/[data_source, session_events]

import ../../input/[agent_harbor_activity_input, element_press]
import ../../keymap/editing_keymap
import ../../viewmodels/agent_harbor_activity_words

const Session = "5ca1ab1e-0e01-4e00-8000-00000000e0a1"

proc stamp(seconds: int; body: JsonNode): JsonNode =
  result = body.copy
  result["timestamp"] = %(int64(seconds) * 1_000_000)

proc loadedTimeline(): SessionTimelineVM =
  ## An opened session's timeline with its history loaded; its reads fold
  ## into a group, a line that opens.
  let source = newTimelineDataSource(@[(Session, @[
    stamp(1, statusEvent("running")),
    stamp(2, userInput("Add jitter to the upload client.")),
    stamp(3, fileRead("src/upload/retry/client.py")),
    stamp(4, fileRead("src/upload/config.py")),
    stamp(5, commandCall("c1", "pytest -q"))])], label = "test timeline")
  result = newSessionTimelineVM(source, Session)
  result.load()

proc closedLine(vm: SessionTimelineVM): string =
  ## The id of a line that opens and is closed; "" when there is none.
  for line in vm.lines:
    if line.expandable and not line.expanded:
      return line.id

proc noRows(path: ScopePath; gesture: string): EditingResolution =
  ## Pointer rows with none for the press: it runs what its element carries.
  EditingResolution(kind: erNothing)

proc userRowFor(operation: string): PressResolver =
  ## Pointer rows holding a user's row that takes the press to `operation`.
  result = proc(path: ScopePath; gesture: string): EditingResolution =
    EditingResolution(kind: erOperation, operation: operation)

suite "a press the timeline runs is reported as run":
  test "a press on a line that opens opens it and reports the toggle":
    let vm = loadedTimeline()
    let line = vm.closedLine
    check line.len > 0
    check vm.pressActivityElement(noRows, ActivityToggleOperation, line) ==
      ActivityToggleOperation
    check vm.isExpanded(line)

  test "a Copy hands its text to the host and reports the copy":
    let vm = loadedTimeline()
    var copied: seq[string]
    let copy = proc(text: string) = copied.add text
    check vm.pressActivityElement(noRows, ActivityCopyOperation, "pytest -q",
                                  copy) == ActivityCopyOperation
    check copied == @["pytest -q"]

suite "a press the timeline does not run is reported as no operation":
  test "a user's row that takes the press to a window operation":
    let vm = loadedTimeline()
    let line = vm.closedLine
    check line.len > 0
    # The window runs `debugger.continue` itself, so it must be told that
    # the timeline ran nothing.
    check vm.pressActivityElement(userRowFor("debugger.continue"),
                                  ActivityToggleOperation, line) == ""
    check not vm.isExpanded(line)

  test "a press the timeline refuses: a line toggle that names no line":
    let vm = loadedTimeline()
    check vm.pressActivityElement(noRows, ActivityToggleOperation, "") == ""
    check vm.expandedIds.len == 0

  test "CONTROL: with no timeline shown, nothing runs":
    check pressActivityElement(nil, noRows, ActivityCopyOperation, "x") == ""
