## How a debugger session reports a launch that did not succeed
## (`sdk/debugger_session`, reached through the `codetracer_embed` facade).
##
## Three promises a consumer relies on to tell failures apart without reading
## message strings:
##
##   * An engine that cannot read a container's VERSION refuses the launch as
##     `UnsupportedTraceKind`, even when its message never says "unsupported".
##     The CTFS reader's own refusal (`CtfsError::UnsupportedVersion` in
##     `src/db-backend/src/ctfs_trace_reader/ctfs_container.rs`) reads
##     "CTFS container version N is not readable", and a consumer that
##     branches on the kind must not see it as a generic `BackendError`.
##   * The launch handshake (`initialize`, `configurationDone`, `launch`)
##     stops at the first refusal. A backend that refused `initialize` is not
##     sent the rest of the handshake, and the refusal it gave is the one
##     reported.
##   * `failStart` settles a session the host gave up on before it ever
##     launched (the worker never loaded). It is a no-op only on a session that
##     is already ready, failed or disposed, so a session that is still
##     `dspCreated` becomes `dspFailed` with the host's kind.
##
## Each case guards a behaviour that a mutation of the module once got past.
## The transport is a `MockBackendService` that answers before `send` returns.
## `launch` drains the platform's callbacks after every command, so its answers
## are applied before it returns on both the C and the JS backend. No engine,
## no network.

import std/[json, options, unittest]

import codetracer_embed

proc refusingAt(command, message: string): MockBackendService =
  ## A backend that accepts every handshake command before `command`, then
  ## refuses `command` with `message`. Commands after it fall through to the
  ## mock's automatic answer, so if one were sent it would be recorded.
  let mock = newMockBackendService(autoRespond = true)
  for c in ["initialize", "configurationDone", "launch"]:
    if c == command:
      mock.expect(c, %*{"success": false, "message": message})
      break
    mock.expect(c, %*{"success": true})
  mock

proc commandsSent(mock: MockBackendService): seq[string] =
  ## Every command the backend received, in order.
  for c in mock.receivedCommands:
    result.add c.command

const UnreadableVersion =
  "CTFS container version 9 is not readable: this reader reads versions 5 " &
  "and 6. Re-record the trace, or regenerate the fixture with its producer"
  ## The CTFS reader's version refusal, as it displays it.

suite "a container version the engine cannot read is UnsupportedTraceKind":
  test "the engine's version refusal is classified without the word unsupported":
    check classifyBackendFailure(%*{"success": false,
      "message": UnreadableVersion}) == dseUnsupportedTraceKind

  test "a launch refused for its container version fails as UnsupportedTraceKind":
    let mock = refusingAt("launch", UnreadableVersion)
    let session = newDebuggerSession(mock.toBackendService())
    session.launch(localFolderTrace("/tmp/future"))
    check session.phase.val == dspFailed
    check session.failure.val == some(dseUnsupportedTraceKind)
    session.dispose()

suite "the handshake stops at the first refusal":
  test "a refused initialize is the only command sent":
    let mock = refusingAt("initialize", "the gremlins ate it")
    let session = newDebuggerSession(mock.toBackendService())
    session.launch(localFolderTrace("/tmp/trace"))
    check session.phase.val == dspFailed
    check session.failure.val == some(dseBackendError)
    check mock.commandsSent == @["initialize"]
    session.dispose()

  test "a refused configurationDone is not followed by launch":
    let mock = refusingAt("configurationDone", "malformed CTFS container header")
    let session = newDebuggerSession(mock.toBackendService())
    session.launch(localFolderTrace("/tmp/trace"))
    check session.phase.val == dspFailed
    check session.failure.val == some(dseTraceCorrupt)
    check mock.commandsSent == @["initialize", "configurationDone"]
    session.dispose()

suite "a host that gives up before launching fails the session":
  test "failStart on a session that never launched settles it as failed":
    # The worker never loaded, so the host never called `launch`. Its
    # deadline still has to end the session in a state a consumer can render.
    let mock = newMockBackendService(autoRespond = true)
    let session = newDebuggerSession(mock.toBackendService())
    check session.phase.val == dspCreated
    session.failStart(classifyStartFailure(engineReached = false),
                      "the worker never loaded")
    check session.phase.val == dspFailed
    check session.failure.val == some(dseWorkerFailed)
    check session.failureMessage.val == "the worker never loaded"
    check not session.isReady
    check mock.receivedCommands.len == 0
    var kind = dseBackendError
    try:
      session.raiseIfFailed()
    except DebuggerSessionError as err:
      kind = err.kind
    check kind == dseWorkerFailed
    session.dispose()
