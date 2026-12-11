## test_platform_vocabulary_contract.nim
##
## The platform vocabulary's small promises, pinned one at a time: the parts of
## `outcome.nim`, `capabilities.nim` and `platform.nim` that every facade and
## every ViewModel leans on, and that the larger suites exercise only in
## passing.
##
##   - `awaitSync` keeps its three endings apart: an answer, a failed future
##     (`pkTransport`, carrying the failure's text) and a future nobody has
##     answered yet (`pkTimeout`), and never turns one into a zero value.
##   - `settledLater` hands back a live future when the answer comes later,
##     and the answer given first when `settle` runs before `start` returns.
##   - `$` of a `PlatformError` names its kind, message and detail.
##   - `withNoCapabilities` removes what a profile can do and keeps what the
##     profile is: its kind and display name.
##   - `undeclaredDegradations` and `staleDegradations` name exactly the rows
##     that are wrong, in both directions.
##   - `canAll` is true for the whole of a platform's own set, not only for
##     part of it.
##
## Runs in `vm-unit` (C) and `vm-unit-js` (JS via node). Every assertion is
## backend-independent: an answer that genuinely arrives later is only ever
## checked as "not yet", which both backends can observe synchronously.
##
## Compile and run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_platform_vocabulary_contract.nim

import std/unittest

import ../../platform/platform

suite "awaitSync keeps its three endings apart":
  test "an answered future hands back the outcome it was answered with":
    let outcome = awaitSync(resolvedOk(42))
    check outcome.ok
    check outcome.value == 42

  test "a failed future is a transport failure that carries the failure's text":
    # The platform DID answer, with a failure. Reporting that as "nobody
    # answered" (`pkTimeout`) would send the caller to convert a call site that
    # is already asynchronous, and would drop the text that says what broke.
    let outcome = awaitSync(
      newFailedFuture[PlatformOutcome[int]]("the socket closed"))
    check not outcome.ok
    check outcome.error.kind == pkTransport
    check outcome.error.detail == "the socket closed"

  test "a future nobody has answered yet is a timeout, not a zero value":
    # `start` keeps `settle` for later, as a child process or a reply would.
    # The documented answer is `pkTimeout` naming the call site, so that a
    # remote instantiation reports "convert this caller" instead of a 0.
    var settle: proc(value: PlatformOutcome[int])
    let pending = settledLater[int](
      proc(answer: proc(value: PlatformOutcome[int])) = settle = answer)
    let outcome = awaitSync(pending)
    check not outcome.ok
    check outcome.error.kind == pkTimeout
    check outcome.error.message == "this call site needs an asynchronous caller"
    # Answer it now, so no test leaves an unanswered call behind it.
    settle(succeeded(7))

suite "settledLater answers once":
  test "an answer given before start returns is visible at once":
    let future = settledLater[int](
      proc(answer: proc(value: PlatformOutcome[int])) = answer(succeeded(5)))
    let outcome = awaitSync(future)
    check outcome.ok
    check outcome.value == 5

  test "a second answer is ignored":
    let future = settledLater[int](
      proc(answer: proc(value: PlatformOutcome[int])) =
        answer(succeeded(1))
        answer(failed[int](pkNotFound, "too late")))
    let outcome = awaitSync(future)
    check outcome.ok
    check outcome.value == 1

suite "a platform error reads as kind, message and detail":
  test "with a detail, the detail follows in parentheses":
    let error = PlatformError(kind: pkNotFound, message: "no such project",
                              detail: "ENOENT")
    check $error == "pkNotFound: no such project (ENOENT)"

  test "without a detail there is no empty parenthesis":
    let error = PlatformError(kind: pkQuotaExceeded,
                              message: "the store is full")
    check $error == "pkQuotaExceeded: the store is full"

suite "withNoCapabilities empties a profile without renaming it":
  test "the kind and display name survive; every capability is gone and explained":
    const because = "the tab has not finished starting"
    let profile = webProfile.withNoCapabilities(because)
    # What the profile IS stays: wording that names the platform ("your
    # browser") and diagnostics read these two fields.
    check profile.kind == pkWeb
    check profile.displayName == "web"
    # What it CAN DO goes, and every absence carries the one sentence.
    check profile.capabilities == {}
    check profile.undeclaredDegradations().len == 0
    check profile.staleDegradations().len == 0
    for capability in PlatformCapability:
      check profile.degradedBehaviour(capability) == because

  test "the platform handed out before installation still names its class":
    # `platform()` before `installPlatform` is the headless profile with every
    # capability removed, so it refuses everything and still says what it is.
    resetPlatformForTesting()
    let fallback = platform()
    check fallback.kind == pkHeadless
    check fallback.profile.displayName == "headless"
    check fallback.profile.capabilities == {}
    resetPlatformForTesting()

suite "the degradation table is checked in both directions":
  test "an explained absence is not reported and an unexplained one is":
    # Two absences, one rule. The rule explains its own capability and no
    # other one: a rule for the clipboard says nothing about the secret store.
    let profile = desktopProfile.withCapabilities(
      allCapabilities - {capClipboardRead, capSecretStore},
      @[DegradationRule(capability: capClipboardRead,
                        behaviour: "paste with the keyboard instead")])
    check profile.missing == {capClipboardRead, capSecretStore}
    check profile.undeclaredDegradations() == @[capSecretStore]
    check profile.staleDegradations().len == 0

  test "a rule for a capability the profile has is stale":
    let profile = desktopProfile.withCapabilities(
      allCapabilities,
      @[DegradationRule(capability: capShareLink,
                        behaviour: "copy the address by hand")])
    check profile.staleDegradations() == @[capShareLink]
    check profile.undeclaredDegradations().len == 0

suite "canAll":
  test "a platform can do the whole of what its profile declares":
    # The set a platform declares is a subset of itself. Asking for exactly
    # that set (a caller that needs everything this platform offers) must not
    # be refused for being equal rather than smaller.
    let web = newPlatform(webProfile)
    check web.canAll(webProfile.capabilities)
    check web.canAll({capFilesystemRead, capFilesystemWrite})
    check web.canAll({})
    check not web.canAll(webProfile.capabilities + {capSecretStore})

  test "a missing platform can do nothing, not even the empty set":
    let absent: Platform = nil
    check not absent.canAll({})
    check not absent.can(capFilesystemRead)
