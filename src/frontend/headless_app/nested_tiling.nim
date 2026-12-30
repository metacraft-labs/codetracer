## headless_app/nested_tiling.nim — CodeTracer's end of the nested-tiling
## protocol (Nested-Tiling-Protocol.md §6; PLAT-98 deliverable 1): the
## ViewModel between the wire codec (`ct_docking_layout/nested_tiling_wire`,
## shared with the ReproOS Desktop Shell's host) and the docking core's edge
## query (`edgeQuery`, `entryTarget`).
##
## The window manager (the host) owns chords such as `Super+h`. For a window
## CodeTracer registered, it first asks CodeTracer (`gesture`); CodeTracer
## answers `handled` when its own layout can do it, `at-edge` when the
## focused pane is already at that side (the host then acts on its own
## tree), or `refused`. Focus coming in from outside arrives as `enter`, and
## CodeTracer's own chord that reaches its edge goes out as `pass`.
##
## No I/O: bytes in (`receive`), bytes out (`takeOutgoing`). The socket is
## the host layer's (`viewmodel/host/nested_tiling_socket`); acting on an
## answer — applying the command, moving the focus — is the front end's.
##
## The rules of §6.4 this module keeps:
##
##   * an answer later than the host's budget is `at-edge`, and an app that
##     answers `at-edge` never acts (`answerGesture` says whether to act);
##   * the protocol is never required: before `welcome`, after `bye` or a
##     closed connection, nothing is sent and the front end's own keys work
##     as before.

import std/options

import ct_docking_layout/[layout_model, layout_gestures, nested_tiling_wire]

export nested_tiling_wire

type
  NestedTilingState* = enum
    ntsIdle = "idle"
      ## Nothing sent yet.
    ntsGreeting = "greeting"
      ## `hello` sent, waiting for `welcome`.
    ntsReady = "ready"
    ntsClosed = "closed"

  NestedEventKind* = enum
    neWelcome = "welcome"
    neGesture = "gesture"
    neEnter = "enter"
    neBye = "bye"
    neClosed = "closed"
      ## The connection must close (a framing error); `reason` says why.

  NestedEvent* = object
    kind*: NestedEventKind
    message*: NtMessage
      ## The `welcome`, `gesture`, `enter` or `bye` received.
    receivedMs*: int64
      ## When the bytes arrived: a gesture's budget runs from here.
    reason*: string

  NestedTilingEndpoint* = object
    state*: NestedTilingState
    app*: string
    windows*: seq[NtWindow]
    ops*: set[NtOp]
    budgetMs*: int64
      ## The host's budget from `welcome` (T3: 50 ms by default).
    reader: FrameReader
    outgoing: string

  GestureDecision* = object
    ## What CodeTracer's layout says about a host's `gesture`.
    result*: NtResult
    edge*: EdgeAnswer
      ## The core's answer: for `handled`, the command to apply or the pane
      ## to focus.
    detail*: string
      ## Why, for `refused`.

  GestureSettings* = object
    ## What the front end knows that the layout does not.
    stepPercent*: float
      ## The `resize-step` setting, used when the host sends step 0.
    dockShare*: int
    vocabulary*: PaneVocabulary
    preferred*: seq[PaneId]
      ## Most recently focused first.

const AllNestedOps* = {ntoFocus, ntoMove, ntoSwap, ntoResize, ntoZoom, ntoShrink}

func initNestedTilingEndpoint*(app: string; windows: seq[NtWindow];
                               ops = AllNestedOps): NestedTilingEndpoint =
  NestedTilingEndpoint(state: ntsIdle, app: app, windows: windows, ops: ops,
                       budgetMs: NtDefaultBudgetMs)

proc send(e: var NestedTilingEndpoint; m: NtMessage) =
  e.outgoing.add encode(m)

proc start*(e: var NestedTilingEndpoint) =
  ## Greet the host: `hello` with the app's windows and the ops it answers.
  if e.state != ntsIdle:
    return
  e.send NtMessage(kind: nmHello, helloVersion: uint64(NtVersion), app: e.app,
                   windows: e.windows, ops: e.ops)
  e.state = ntsGreeting

proc takeOutgoing*(e: var NestedTilingEndpoint): string =
  ## The bytes to write to the host, once.
  result = move e.outgoing
  e.outgoing = ""

func isReady*(e: NestedTilingEndpoint): bool = e.state == ntsReady

proc close(e: var NestedTilingEndpoint) =
  e.state = ntsClosed
  e.outgoing = ""

proc receive*(e: var NestedTilingEndpoint; bytes: string;
              nowMs: int64): seq[NestedEvent] =
  ## Bytes from the host, as they arrived; the events they complete. A
  ## framing error closes the endpoint (`neClosed`); a frame of an unknown
  ## type, a malformed one, and a message this side does not take from a
  ## host are passed over.
  if e.state == ntsClosed:
    return
  e.reader.feed(bytes)
  while true:
    let f = e.reader.next
    case f.kind
    of frNeedMore:
      return
    of frSkipped, frMalformed:
      discard
    of frClose:
      e.close()
      result.add NestedEvent(kind: neClosed, reason: f.reason,
                             receivedMs: nowMs)
      return
    of frMessage:
      let m = f.message
      case m.kind
      of nmWelcome:
        if e.state == ntsGreeting:
          e.state = ntsReady
          if m.budgetMs > 0'u64:
            e.budgetMs = int64(min(m.budgetMs, uint64(high(int32))))
          result.add NestedEvent(kind: neWelcome, message: m, receivedMs: nowMs)
      of nmGesture:
        if e.state == ntsReady:
          result.add NestedEvent(kind: neGesture, message: m, receivedMs: nowMs)
      of nmEnter:
        if e.state == ntsReady:
          result.add NestedEvent(kind: neEnter, message: m, receivedMs: nowMs)
      of nmBye:
        e.close()
        result.add NestedEvent(kind: neBye, message: m, receivedMs: nowMs)
        return
      of nmHello, nmAnswer, nmPass:
        discard    # an app's messages, never a host's

func nestedOpOf*(op: NtOp): NestedOp =
  case op
  of ntoFocus: noFocus
  of ntoMove: noMove
  of ntoSwap: noSwap
  of ntoResize: noResizeGrow
  of ntoShrink: noResizeShrink
  of ntoZoom: noZoom

func wireOpOf*(op: NestedOp): NtOp =
  case op
  of noFocus: ntoFocus
  of noMove: ntoMove
  of noSwap: ntoSwap
  of noResizeGrow: ntoResize
  of noResizeShrink: ntoShrink
  of noZoom: ntoZoom

func directionOf*(d: NtDirection): Option[Direction] =
  case d
  of ntdNone: none(Direction)
  of ntdLeft: some(dirLeft)
  of ntdRight: some(dirRight)
  of ntdUp: some(dirUp)
  of ntdDown: some(dirDown)

func wireDirectionOf*(d: Direction): NtDirection =
  case d
  of dirLeft: ntdLeft
  of dirRight: ntdRight
  of dirUp: ntdUp
  of dirDown: ntdDown

proc decideGesture*(layout: Layout; focused: PaneId; gesture: NtMessage;
                    settings: GestureSettings): GestureDecision =
  ## The layout's answer to a host's `gesture` with the focus on `focused`:
  ## the core's `edgeQuery`, read as the protocol's result. Pure.
  doAssert gesture.kind == nmGesture
  let op = nestedOpOf(gesture.gestureOp)
  let dir = directionOf(gesture.gestureDirection)
  if op != noZoom and dir.isNone:
    return GestureDecision(result: ntrRefused,
                           edge: EdgeAnswer(kind: eaRefused),
                           detail: $op & " needs a direction")
  let step = if gesture.step == 0'u64: settings.stepPercent
             else: float(min(gesture.step, 100'u64))
  let edge = edgeQuery(layout, focused, op, dir.get(dirRight),
                       settings.dockShare, step, settings.vocabulary,
                       settings.preferred)
  case edge.kind
  of eaInside:
    GestureDecision(result: ntrHandled, edge: edge)
  of eaAtEdge:
    GestureDecision(result: ntrAtEdge, edge: edge)
  of eaRefused:
    GestureDecision(result: ntrRefused, edge: edge,
                    detail: (if edge.problem.isSome: $edge.problem.get.kind
                             else: "refused"))

proc answerGesture*(e: var NestedTilingEndpoint; gesture: NestedEvent;
                    decision: GestureDecision; nowMs: int64): bool =
  ## Answer the host's `gesture` with `decision`, and say whether the front
  ## end may act on it. Past the host's budget the answer is `at-edge` and
  ## the op is dropped (§6.4): the host has acted by then, and two actors is
  ## the "focus moved twice" bug. Only a `handled` answer is acted on.
  doAssert gesture.kind == neGesture
  if e.state != ntsReady:
    return false
  let late = nowMs - gesture.receivedMs > e.budgetMs
  let result0 = if late: ntrAtEdge else: decision.result
  e.send NtMessage(kind: nmAnswer, answerId: gesture.message.gestureId,
                   result: result0,
                   detail: (if late: "answered past the budget"
                            elif result0 == ntrRefused: decision.detail
                            else: ""))
  result0 == ntrHandled

func alongOf*(scaled: uint16): float =
  ## A wire `along` (0–65 535) as a fraction of the side.
  float(scaled) / 65535.0

func scaledAlong*(fraction: float): uint16 =
  uint16(clamp(fraction, 0.0, 1.0) * 65535.0 + 0.5)

proc enterTargetOf*(layout: Layout; enter: NtMessage; dockShare: int;
                    preferred: openArray[PaneId] = []): Option[PaneId] =
  ## The pane that takes the focus when the host moves focus in (`enter`):
  ## the core's `entryTarget` on the side it came from, at `along`. `none`
  ## when the side is `none` or the layout shows no region.
  doAssert enter.kind == nmEnter
  let side = directionOf(enter.fromSide)
  if side.isNone:
    return none(PaneId)
  let p = entryTarget(unitRegionsOf(layout, dockShare), side.get,
                      alongOf(enter.enterAlong), preferred)
  if p.isEmpty: none(PaneId) else: some(p)

proc passOutwards*(e: var NestedTilingEndpoint; window: string; op: NestedOp;
                   dir: Option[Direction]; along = none(float)): bool =
  ## CodeTracer's own chord reached its edge: ask the host to continue the
  ## op outwards (`pass`). False — nothing sent — when not connected, so
  ## the caller does what it does without the protocol.
  if e.state != ntsReady:
    return false
  e.send NtMessage(kind: nmPass, passWindow: window, passOp: wireOpOf(op),
                   passDirection: (if dir.isSome: wireDirectionOf(dir.get)
                                   else: ntdNone),
                   passAlong: (if along.isSome: some(scaledAlong(along.get))
                               else: none(uint16)))
  true

proc sayBye*(e: var NestedTilingEndpoint) =
  ## Leave: `bye`, then nothing more.
  if e.state in {ntsGreeting, ntsReady}:
    e.send NtMessage(kind: nmBye)
  e.state = ntsClosed
