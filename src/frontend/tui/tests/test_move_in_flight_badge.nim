## test_move_in_flight_badge.nim — the status line's busy state while a move
## is in flight: the desktop's `stable: <operation>` (`ui/status.nim`).
##
## (The file keeps its name from when the terminal drew this as a badge in a
## session header on the top bar — `[STEPPING]`, `[REVERSING]`, `[PAUSED]`.
## The user removed that header on 2026-11-29: no other front-end has it.
## The in-flight frame stayed, re-targeted to the desktop's busy state.)
##
## A move blocks the terminal's loop until the replay answers, so the host
## paints one frame just before the move is sent: its status line then says
## which operation is in flight, and an idle line — no busy state — never
## shows over a stop the replay is leaving. These cases pin the pieces the
## host builds that frame from:
##
##   * `operationWhileMoving` — the desktop's name for each move;
##   * `TuiApp.busyOperation` is what the status line draws (`shellModel`),
##     in Debug mode only — Edit mode has no replay to be busy;
##   * `TuiRuntime.moveStarting` is called once per move, BEFORE the move
##     reaches the engine (the engine still reports the old tick), for a key
##     and for a `:command` alike, and never for a token that does not move;
##   * the session header is gone from row 0 with a recording open.
##
## No mocks: the recording (`calc`), the replay server and the session are
## the real ones (`fixtures/fixture_provider`). The `moveStarting` closure is
## the host's seam, captured here the way `main.nim` installs it — the one
## stand-in, and it is not a mock: it records the call the product makes and
## does what the host does (set the busy state).

import std/[strutils, unittest]

import codetracer_embed
import backend/stdio_backend   # `DapReadBound`
import ../app/runtime
import ../app/tui_app
import ../app/views/shell
import ../app/theme/capabilities
import ../app/views/status_bar   # `BusyPrefix`
import ../host/tui_session
import ./fixtures/fixture_provider

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  Cols = 160
  Rows = 48

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc typeLine(rt: TuiRuntime; line: string): RuntimeOutcome =
  result = rt.handleToken(":", 0'i64)
  for ch in line:
    result = rt.handleToken($ch, 0'i64)
  result = rt.handleToken("\r", 0'i64)

proc screenOf(app: TuiApp): ShellScreen =
  app.shellModel(Cols, Rows).shellScreen(Cols, Rows)

proc statusRow(app: TuiApp): string =
  ## The status line as the screen shows it.
  app.screenOf().rows[^1]

proc topRow(app: TuiApp): string =
  app.screenOf().rows[0]

suite "the move-in-flight busy state":

  test "each move is named in the desktop's words":
    # The desktop's toolbar route (`debug_toolbar.dapStep`) names the step
    # by its control's id; a history move is its `history-jump`.
    ck operationWhileMoving(kaStepOver) == "next"
    ck operationWhileMoving(kaStepInto) == "step-in"
    ck operationWhileMoving(kaStepOut) == "step-out"
    ck operationWhileMoving(kaContinue) == "continue"
    ck operationWhileMoving(kaReverseStepOver) == "reverse-next"
    ck operationWhileMoving(kaReverseStepInto) == "reverse-step-in"
    ck operationWhileMoving(kaReverseStepOut) == "reverse-step-out"
    ck operationWhileMoving(kaReverseContinue) == "reverse-continue"
    ck operationWhileMoving(kaHistoryBack) == "history-jump"
    ck operationWhileMoving(kaSeekToTick) == "seek-to-tick"

  test "the status line draws the application's busy state, and only then":
    let app = newTuiApp()
    ck app.busyOperation == ""
    ck BusyPrefix notin app.statusRow
    app.busyOperation = "next"
    ck app.statusRow.contains("stable: next")
    app.busyOperation = "reverse-next"
    ck app.statusRow.contains("stable: reverse-next")
    # never on the top bar, where the old badge was
    ck BusyPrefix notin app.topRow
    ck not app.topRow.contains("REVERSING")
    # Edit mode has no replay to be busy, nor a location to show
    app.location = "/work/demo/main.py:3"
    app.modes.product = pmEdit
    ck BusyPrefix notin app.statusRow
    ck not app.statusRow.contains("main.py:3#")
    app.modes.product = pmDebug
    ck app.statusRow.contains("main.py:3#0")
    app.busyOperation = ""
    ck BusyPrefix notin app.statusRow

  let resolution = resolveFixture("calc")

  test "a move is announced before it reaches the engine, a non-move never":
    if resolution.outcome == foMissingPrereq:
      let message = missingPrereqMessage(resolution.spec, resolution.detail)
      echo "  ", message
      ck message.startsWith(MissingPrereqSkipPrefix)
      skip()
    else:
      let rt = newTuiRuntime(newTuiApp(), caps(), Cols, Rows)
      let s = openTuiSession(resolution.tracePath, viewportHeight = Rows - 6,
                             bound = DapReadBound(timeoutMs: 60_000,
                                                  interruptFd: -1))
      defer: s.close()
      s.setViewportHeight(rt.sourcePaneRows())
      s.header(rt)
      s.refresh(rt)
      var calls: seq[(KeyAction, uint64, string)] = @[]
      rt.moveStarting = proc(action: KeyAction) =
        rt.app.busyOperation = operationWhileMoving(action)
        calls.add (action, s.session.getCurrentRRTicks(), rt.app.statusRow)

      # --- a :command that moves ---------------------------------------------
      let before = s.session.getCurrentRRTicks()
      let moved = rt.typeLine("next")
      ck moved.awaitsMove
      ck moved.action == kaStepOver
      checkpoint("calls: " & $calls)
      ck calls.len == 1
      ck calls[0][0] == kaStepOver
      # announced while the engine was still at the old stop
      ck calls[0][1] == before
      # and the frame painted then says so on its status line, at the old
      # stop's tick
      ck calls[0][2].contains("stable: next")
      ck calls[0][2].contains("#" & $before)
      s.applyOutcome(rt, moved)
      rt.app.busyOperation = ""
      let after = s.session.getCurrentRRTicks()
      ck after != before
      ck BusyPrefix notin rt.app.statusRow
      # the stop it landed on is the location's tick, and row 0 still
      # carries no session header with a recording open
      ck rt.app.statusRow.contains("#" & $after)
      ck not rt.app.topRow.contains("[ct]")
      ck not rt.app.topRow.contains("tick:")
      ck rt.app.traceName.len > 0
      ck not rt.app.topRow.contains("trace:")

      # --- a :command that does not move ------------------------------------
      calls.setLen 0
      let other = rt.typeLine("break 1")
      s.applyOutcome(rt, other)
      ck not other.awaitsMove
      ck calls.len == 0

suite "the move-in-flight busy state — assertion tally":
  test "CHECKS":
    echo "CHECKS: ", CHECKS
    check CHECKS > 0
