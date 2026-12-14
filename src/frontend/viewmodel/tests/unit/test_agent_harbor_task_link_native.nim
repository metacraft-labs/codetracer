## test_agent_harbor_task_link_native.nim
##
## `ShellFacade.openAgentHarborTask` on the native desktop: it cannot open an
## Agent Harbor link, it says so through `capOpenAgentHarborTask`, and its
## shell refuses the verb.
##
## A suite of its own because its subject, `host/desktop_native.nim`, is the
## C-backend host: it spawns processes (through `runquota_process`), which a
## wasm32 module cannot do, and it is a hard error under `nim js`. The
## portable cases are `test_agent_harbor_task_link.nim`, which runs on all
## three backends.

import std/unittest

import ../../platform/platform
import ../../host/desktop_native

proc awaitOutcome[T](future: PlatformFuture[PlatformOutcome[T]]
                    ): PlatformOutcome[T] =
  ## Settle a facade future.
  var captured: PlatformOutcome[T]
  var settled = false
  proc onValue(value: PlatformOutcome[T]) =
    captured = value
    settled = true
  proc onFailure(message: string) =
    captured = failed[T](pkTransport, "the future failed", message)
    settled = true
  future.onComplete(onValue, onFailure)
  drainPlatformCallbacks()
  doAssert settled, "a facade future never settled"
  captured

suite "agent-harbor task link on the native desktop":
  test "the native desktop lacks it and says what happens instead":
    let native = newDesktopNativePlatform()
    check not native.can(capOpenAgentHarborTask)
    check undeclaredDegradations(native.profile).len == 0
    let outcome = awaitOutcome(native.shell.openAgentHarborTask("abcdef"))
    check outcome.error.kind == pkNotSupported
