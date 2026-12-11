## A new session tab is offered, and reported as opened, only when one opens.
##
## LANE: `vm-unit` AND `vm-unit-js`, both by the directory glob.
##
## Two promises of `backend/replay_session_service.nim` that a caller builds a
## menu and a status line on:
##
## * `canOpenSecondReplaySession` is asked BEFORE the "open in a new tab"
##   option is shown. A service installed without a `startProc` cannot open
##   anything at all, so it answers no even when its own predicate says yes;
##   otherwise the menu would offer a new tab on a host that cannot open one.
## * `requestReplaySession` answers "did a debugger open". A new-tab request
##   the host refused opened nothing, so it answers false; otherwise the Run
##   path would report a session the user cannot find.
##
## Each case guards a behaviour that a mutation of the module once got past.
## Every case installs its own service after a reset, so each one stands
## alone and none can pass on a neighbour's service.

import std/unittest

import ../../backend/replay_session_service

proc hostWithSecondSession(): bool = true
proc hostWithoutSecondSession(): bool = false
  ## Named rather than written inline: a `proc(): bool = false` inside a
  ## constructor's argument list is where Nim's parser wants a block.

proc newTabRequest(raw: string): ReplaySessionRequest =
  ## A request for a NEW tab over a non-empty trace, so the only thing that
  ## can refuse it is the tab.
  ReplaySessionRequest(
    rawMemoryTrace: raw, packageDir: "hello_noir", projectRoot: "/hello_noir",
    newSessionTab: true)

suite "a new session tab is offered and reported only when one can open":

  test "a service with no startProc offers no second tab, whatever its predicate says":
    # Half-installed: the predicate says yes, but nothing can open a session,
    # so the option must not be shown at all.
    resetReplaySessionServiceForTests()
    installReplaySessionService(ReplaySessionService(
      canOpenSecondSession: hostWithSecondSession))
    check not replaySessionServiceInstalled()
    check not canOpenSecondReplaySession()
    # The request itself is answered as "no host", not as a refused tab.
    check openReplaySession(newTabRequest("{\"events\":[1]}")) == rsoNoHost

  test "a new-tab request the host refused is not reported as a debugger that opened":
    resetReplaySessionServiceForTests()
    var seen: seq[ReplaySessionRequest]
    installReplaySessionService(ReplaySessionService(
      startProc: (proc(r: ReplaySessionRequest) = seen.add r),
      canOpenSecondSession: hostWithoutSecondSession))
    check not requestReplaySession(newTabRequest("{\"events\":[1]}"))
    # Nothing was opened, in this tab or another.
    check seen.len == 0

  test "a new-tab request to a service that never answers the question is not reported as opened":
    # No predicate is read as "cannot", so this is a refusal too.
    resetReplaySessionServiceForTests()
    var calls = 0
    installReplaySessionService(ReplaySessionService(
      startProc: proc(r: ReplaySessionRequest) = calls += 1))
    check not requestReplaySession(newTabRequest("{}"))
    check calls == 0

  test "a host that can hold a second session reports the new tab as opened":
    # The control: the same request answers true when a tab really opened, so
    # the false answers above are about the refusal and not about the request.
    resetReplaySessionServiceForTests()
    var seen: seq[ReplaySessionRequest]
    installReplaySessionService(ReplaySessionService(
      startProc: (proc(r: ReplaySessionRequest) = seen.add r),
      canOpenSecondSession: hostWithSecondSession))
    check canOpenSecondReplaySession()
    check requestReplaySession(newTabRequest("{\"events\":[1]}"))
    require seen.len == 1
    check seen[0].newSessionTab
