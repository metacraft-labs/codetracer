## web_core/core_subscriptions.nim — the event kinds the WebAssembly core
## reads, as it declares them to its host (Uniform-WASM-Core.md §11).
##
## The page's transport used to hand the core every event kind that has a
## DAP name. The core reads few of them, and one it does not read,
## `ct/updated-flow`, is the flow window of the call the debugger is in:
## about 9 MB for the Pascal sudoku solver's `main`, copied into a core that
## draws no flow. The core now declares the DAP event names it reads, and its
## host delivers only those. An event of a kind it has not declared is not
## delivered, whatever the kind. Responses are not events, and always reach
## the core.
##
## The declaration is the whole set, sent again whenever it changes, so a
## repeated one is harmless. `SubscriptionDeclarer` sends it ahead of any
## request that follows a change, so the request that opening a pane issues
## (the flow at the current stop) leaves after the declaration that lets its
## answer in.
##
## Works on both the JS and the wasm32 builds of the core.

import std/json

import isonim/core/signals

import ../viewmodel/sdk/[debugger_session, stop_loader]
import ../viewmodel/session_vm
import ../viewmodel/viewmodels/flow_vm

const
  CoreBaseEvents* = ["ct/complete-move", "capabilities",
                     "ct/mcr-get-recording-head", "ct/updated-http-requests",
                     "ct/load-request-spans-since"]
    ## What the core reads whatever panes are open, by the name the core
    ## receives (the DAP event name): the moves
    ## (`DebuggerSession.followBackendMoves`), and the events
    ## `ReplayDataStore.installBackendEventHandlers` reads.
  FlowEvent* = "ct/updated-flow"
    ## `FlowVM`'s window and the diff's flow. Read only while a flow pane is
    ## open, or a flow request is owed its event.

proc coreSubscriptions*(openPanes: set[StopPane]; flowEventsOwed: bool):
    seq[string] =
  ## The event names the core reads, given its stop loader's open panes and
  ## whether a flow request it made is still owed an event.
  for name in CoreBaseEvents:
    result.add name
  if spFlow in openPanes or spDiffFlow in openPanes or flowEventsOwed:
    result.add FlowEvent

proc coreSubscriptions*(session: DebuggerSession): seq[string] =
  ## The same, read off `session`. A session with no trace open has no stop
  ## loader yet: it reads the base events only.
  var panes: set[StopPane] = {}
  var owed = false
  if not session.isNil:
    if not session.stops.isNil:
      panes = session.stops.openPanes.val
    if not session.app.isNil and not session.session.isNil:
      owed = session.session.flowVM.flowEventsOwed
  coreSubscriptions(panes, owed)

type
  SubscriptionDeclarer* = ref object
    ## Sends the declaration when it has changed since the last one sent.
    current*: proc(): seq[string]
    send*: proc(names: string)
      ## The host's `ctwHostSubscribe`: the names as a JSON array.
    last: string

proc newSubscriptionDeclarer*(current: proc(): seq[string];
                              send: proc(names: string)): SubscriptionDeclarer =
  SubscriptionDeclarer(current: current, send: send)

proc declare*(d: SubscriptionDeclarer) =
  ## Send the current set if it differs from the last one sent.
  let text = $(%d.current())
  if text != d.last:
    d.last = text
    d.send(text)

proc declaringFirst*(d: SubscriptionDeclarer;
                     post: proc(message: string)): proc(message: string) =
  ## `post` (the core's request path), with the declaration sent ahead of
  ## each request whenever it has changed.
  result = proc(message: string) =
    d.declare()
    post(message)
