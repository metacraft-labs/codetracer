## test_nested_tiling.nim — CodeTracer's nested-tiling endpoint
## (`headless_app/nested_tiling`, Nested-Tiling-Protocol.md §6) driven by a
## scripted host over an in-memory byte pipe: the host's frames are written
## with the shared codec and fed in, and what the endpoint writes is read
## back with the same codec. The one stand-in is the pipe (a byte buffer in
## place of a socket); the endpoint and the core's edge query are the real
## ones. The socket itself is `test_nested_tiling_socket`'s.
##
## Over `row(a, column(b, c))`:
##
##   * `hello` goes first, with the app, its windows and its ops; nothing
##     else is sent before `welcome`, and `welcome` sets the budget;
##   * a `gesture` is `handled` when the layout can do it (focus right from
##     `a` targets a pane of the column) and `at-edge` when it cannot (focus
##     left from `a`); a directional op with no direction is `refused`;
##   * the zoom ladder: region, then window, then at-edge;
##   * an answer past the budget is `at-edge` and is not acted on;
##   * `enter` from the left focuses `a`, from the right the column's pane
##     covering `along`;
##   * `pass` is sent only when connected;
##   * an unknown type is passed over; a wrong magic closes; `bye` closes.

import std/[options, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/[layout_model, layout_gestures]
import ../../../headless_app/nested_tiling

const ExpectedAssertions = 22

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

let a = paneId("a")
let b = paneId("b")
let c = paneId("c")

proc sample(): Layout =
  initLayout(row([leaf(a, weight = 50.0),
                  column([leaf(b, weight = 50.0), leaf(c, weight = 50.0)],
                         weight = 50.0)]))

let settings = GestureSettings(stepPercent: 5.0, dockShare: 21,
                               vocabulary: anyPaneVocabulary())

proc hostReads(e: var NestedTilingEndpoint): seq[NtMessage] =
  ## What the endpoint wrote, read as the host reads it.
  var r: FrameReader
  r.feed(e.takeOutgoing)
  while true:
    let f = r.next
    case f.kind
    of frMessage: result.add f.message
    of frNeedMore: return
    else:
      checkpoint("the endpoint wrote a frame the host cannot read")
      return

proc connected(): NestedTilingEndpoint =
  result = initNestedTilingEndpoint("codetracer",
    @[NtWindow(handle: "0x3a00007", kind: hkX11)])
  result.start()
  discard result.hostReads
  discard result.receive(encode(NtMessage(kind: nmWelcome, welcomeVersion: 1,
                                          budgetMs: 50)), 0)

proc gesture(id: uint64; op: NtOp; d: NtDirection): NtMessage =
  NtMessage(kind: nmGesture, gestureId: id, gestureWindow: "0x3a00007",
            gestureOp: op, gestureDirection: d, step: 0)

proc ask(e: var NestedTilingEndpoint; l: Layout; focused: PaneId;
         g: NtMessage; atMs, answerMs: int64): tuple[act: bool;
                                                   decision: GestureDecision;
                                                   answer: NtMessage] =
  let evs = e.receive(encode(g), atMs)
  doAssert evs.len == 1 and evs[0].kind == neGesture
  result.decision = decideGesture(l, focused, evs[0].message, settings)
  result.act = e.answerGesture(evs[0], result.decision, answerMs)
  let out0 = e.hostReads
  doAssert out0.len == 1 and out0[0].kind == nmAnswer
  result.answer = out0[0]

suite "Nested-Tiling-Protocol §6: CodeTracer's endpoint":

  test "hello first; nothing before welcome; welcome sets the budget":
    var e = initNestedTilingEndpoint("codetracer",
      @[NtWindow(handle: "0x3a00007", kind: hkX11)])
    e.start()
    let sent = e.hostReads
    ck sent.len == 1 and sent[0].kind == nmHello and
       sent[0].app == "codetracer" and sent[0].windows.len == 1 and
       sent[0].ops == AllNestedOps
    # A gesture before welcome is not answered; pass is not sent.
    ck e.receive(encode(gesture(1, ntoFocus, ntdLeft)), 0).len == 0
    ck not e.passOutwards("0x3a00007", noFocus, some(dirLeft)) and
       e.hostReads.len == 0
    let evs = e.receive(encode(NtMessage(kind: nmWelcome, welcomeVersion: 1,
                                         budgetMs: 80)), 0)
    ck evs.len == 1 and evs[0].kind == neWelcome and e.isReady and
       e.budgetMs == 80

  test "handled inside, at-edge at the side, refused without a direction":
    var e = connected()
    let l = sample()
    let inside = e.ask(l, a, gesture(7, ntoFocus, ntdRight), 0, 1)
    ck inside.act and inside.answer.answerId == 7 and
       inside.answer.result == ntrHandled
    ck inside.decision.edge.target.isSome and
       inside.decision.edge.target.get in [b, c]
    let edge = e.ask(l, a, gesture(8, ntoFocus, ntdLeft), 0, 1)
    ck not edge.act and edge.answer.result == ntrAtEdge
    let grow = e.ask(l, a, gesture(9, ntoResize, ntdRight), 0, 1)
    ck grow.act and grow.decision.edge.command.isSome
    let none0 = e.ask(l, a, gesture(10, ntoMove, ntdNone), 0, 1)
    ck not none0.act and none0.answer.result == ntrRefused and
       none0.answer.detail.len > 0

  test "the zoom ladder: region, window, then at-edge":
    var e = connected()
    var l = sample()
    let first = e.ask(l, b, gesture(1, ntoZoom, ntdNone), 0, 1)
    ck first.act
    l = apply(l, first.decision.edge.command.get, anyPaneVocabulary()).layout
    ck l.zoom.mode == zmRegion
    let second = e.ask(l, b, gesture(2, ntoZoom, ntdNone), 0, 1)
    l = apply(l, second.decision.edge.command.get, anyPaneVocabulary()).layout
    ck second.act and l.zoom.mode == zmWindow
    let third = e.ask(l, b, gesture(3, ntoZoom, ntdNone), 0, 1)
    ck not third.act and third.answer.result == ntrAtEdge

  test "past the budget the answer is at-edge and nothing acts":
    var e = connected()
    let late = e.ask(sample(), a, gesture(4, ntoFocus, ntdRight), 100, 151)
    ck not late.act and late.answer.result == ntrAtEdge and
       late.decision.result == ntrHandled
    let onTime = e.ask(sample(), a, gesture(5, ntoFocus, ntdRight), 100, 150)
    ck onTime.act

  test "enter focuses the pane on the side focus came from":
    var e = connected()
    let fromLeft = e.receive(encode(NtMessage(kind: nmEnter, enterWindow: "0x3a00007",
                                              fromSide: ntdLeft,
                                              enterAlong: 60000)), 0)
    ck fromLeft.len == 1 and
       enterTargetOf(sample(), fromLeft[0].message, 21) == some(a)
    let low = NtMessage(kind: nmEnter, enterWindow: "0x3a00007",
                        fromSide: ntdRight, enterAlong: scaledAlong(0.9))
    let high = NtMessage(kind: nmEnter, enterWindow: "0x3a00007",
                         fromSide: ntdRight, enterAlong: scaledAlong(0.1))
    ck enterTargetOf(sample(), low, 21) == some(c) and
       enterTargetOf(sample(), high, 21) == some(b)

  test "pass goes out only when connected":
    var e = connected()
    ck e.passOutwards("0x3a00007", noMove, some(dirLeft), some(0.25))
    let sent = e.hostReads
    ck sent.len == 1 and sent[0].kind == nmPass and sent[0].passOp == ntoMove and
       sent[0].passDirection == ntdLeft and sent[0].passAlong.isSome

  test "unknown types are passed over; a wrong magic or bye closes":
    var e = connected()
    let evs = e.receive(frameOf(99, "x") & encode(gesture(6, ntoSwap, ntdRight)), 0)
    ck evs.len == 1 and evs[0].kind == neGesture
    var bad = connected()
    let closed = bad.receive("XX\x01\x07\x00\x00\x00\x00", 0)
    ck closed.len == 1 and closed[0].kind == neClosed and
       bad.state == ntsClosed
    var bye = connected()
    let gone = bye.receive(encode(NtMessage(kind: nmBye)), 0)
    ck gone.len == 1 and gone[0].kind == neBye and
       bye.receive(encode(gesture(7, ntoFocus, ntdLeft)), 0).len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
