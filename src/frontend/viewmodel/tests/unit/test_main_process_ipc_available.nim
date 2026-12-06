## test_main_process_ipc_available.nim — **a renderer that is not Electron's
## has no main process, and says so instead of failing on `require`.**
##
## Run (JavaScript only; under node, which has `require` but no `electron`):
##   nim js -d:nodejs -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_main_process_ipc_available.nim
##
## The desktop's renderer bundle is also what `ct host` serves to a browser.
## The window's Agent Harbor feed used to reach `require('electron')`
## unconditionally (`viewmodel/host/desktop_electron.mainProcessIpc`), which
## threw on trace load in a browser and left the page blank (codetracer-pm
## issues/2026-12-06-ct-host-in-a-browser-is-a-blank-page-because-the-agent-
## harbor-session-feed-requires-electron.md). `ui/agent_harbor_sessions`
## now starts the feed only when `mainProcessIpcAvailable()`.
##
## What it asserts, against the real `desktop_electron`:
##   1. with no `electron` module and no IPC installed, there is no main
##      process, and asking costs no exception;
##   2. with an IPC installed (as the window-feed suite installs its
##      loopback), there is one, and `mainProcessIpc` is that IPC.
##
## No mocks: the installed IPC is the one stand-in, a recorder of what is
## sent; it replaces the main process, which a unit test does not have.

import std/[jsffi, unittest]

import ../../host/desktop_electron

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

suite "mainProcessIpcAvailable":
  test "outside Electron there is no main process, and asking does not throw":
    rendererIpc = nil
    var threw = false
    var available = true
    try:
      available = mainProcessIpcAvailable()
    except CatchableError:
      threw = true
    ck not threw
    ck not available

  test "an installed IPC is a main process, and is the one used":
    var sent: seq[string] = @[]
    proc record(channel: cstring; payload: JsObject) =
      sent.add $channel
    proc ignore(channel: cstring; handler: proc(payload: JsObject)) =
      discard
    let ipc = RendererIpc(send: record, listen: ignore)
    rendererIpc = ipc
    ck mainProcessIpcAvailable()
    ck mainProcessIpc() == ipc
    mainProcessIpc().send(cstring"probe", JsObject{})
    ck sent == @["probe"]
    rendererIpc = nil

echo "CHECKS: ", CHECKS
