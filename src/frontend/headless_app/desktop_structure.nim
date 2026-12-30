## headless_app/desktop_structure.nim — the DECISION half of the desktop's
## structural tiling gestures (Layout-Gestures §7.1, route R of P2); the
## re-parenting half is `ui/layout_structure_gl`.
##
## The desktop describes its live GoldenLayout tree as plain JSON — rows,
## columns and stacks with their sizes, a stack's active index, and each
## component as an index `k` into the list it keeps (`ctGlDescribe`). This
## module reads that as a core `Layout` whose panes are opaque ids, one per
## component (`gl/c<k>`, shaped as an extension's qualified id so CodeTracer's
## vocabulary accepts it), asks `gestureFor` what the operation does, applies
## the command, and answers the target arrangement in the same JSON shape for
## the re-parenting, with the shape the result must read back as.
##
## Pure: native and JavaScript backends, so the decision is unit-tested
## without a window (`test_desktop_structure`).

import std/[json, options, strutils]

import ct_docking_layout/[layout_model, layout_gestures, nested_tiling_wire]
import ./layout_gesture_ops
import ./nested_tiling

type
  StructuralPlanKind* = enum
    spUnavailable = "unavailable"
      ## The description could not be read.
    spNote = "note"
      ## Nothing to do; `note` says why.
    spNothing = "nothing"
      ## The command changes nothing.
    spMorph = "morph"
      ## Re-arrange to `target`.

  StructuralPlan* = object
    kind*: StructuralPlanKind
    note*: string
    target*: string
      ## The arrangement to re-parent to, as `ctGlMorph` reads it.
    shape*: string
      ## What the live tree must read back as afterwards (`describedShape`).
    focused*: int
      ## The focused component's index, to give the focus back to.

func keyPane(k: int): PaneId =
  ## A live component's id: shaped as an extension's qualified pane id
  ## (`<plugin>/<surface>`), so CodeTracer's own vocabulary, which
  ## `gestureFor` checks a command under, accepts it.
  paneId("gl/c" & $k)

proc keyOf(p: PaneId): int =
  let s = $p
  if s.startsWith("gl/c"):
    try: parseInt(s[4 .. ^1]) except ValueError: -1
  else: -1

proc nodeOf(j: JsonNode): LayoutNode =
  ## The core's node for one described item.
  case j{"t"}.getStr
  of "pane":
    result = leaf(keyPane(j{"k"}.getInt))
  of "stack":
    var kids: seq[LayoutNode] = @[]
    for c in j{"c"}.getElems: kids.add nodeOf(c)
    result = if kids.len == 1: kids[0]
             else: stack(kids, activeIndex = j{"a"}.getInt(0))
  of "row", "column":
    var kids: seq[LayoutNode] = @[]
    for c in j{"c"}.getElems: kids.add nodeOf(c)
    result = if j{"t"}.getStr == "row": row(kids) else: column(kids)
  else:
    raise newException(ValueError, "unknown item '" & j{"t"}.getStr & "'")
  result.weight = j{"w"}.getFloat(0.0)

proc targetOf(n: LayoutNode): JsonNode =
  case n.kind
  of lnPane:
    result = %*{"t": "pane", "k": keyOf(n.id), "w": n.weight}
  of lnStack:
    var c = newJArray()
    for k in n.children: c.add targetOf(k)
    result = %*{"t": "stack", "a": n.activeIndex, "w": n.weight, "c": c}
  of lnRow, lnColumn:
    var c = newJArray()
    for k in n.children: c.add targetOf(k)
    result = %*{"t": (if n.kind == lnRow: "row" else: "column"),
                "w": n.weight, "c": c}

proc shapeOf(n: LayoutNode): string =
  ## The arrangement without its sizes: what the prediction is checked on.
  case n.kind
  of lnPane: $n.id
  of lnStack:
    # A one-tab stack is its tab: GoldenLayout holds every component in a
    # stack, so a lone tab reads back as a stack of one either way.
    if n.children.len == 1:
      return shapeOf(n.children[0])
    var parts: seq[string] = @[]
    for c in n.children: parts.add shapeOf(c)
    "stack(" & parts.join(",") & ")"
  of lnRow, lnColumn:
    var parts: seq[string] = @[]
    for c in n.children: parts.add shapeOf(c)
    (if n.kind == lnRow: "row(" else: "column(") & parts.join(",") & ")"

proc describedTree(text: string): tuple[ok: bool; tree: LayoutNode;
                                         focused: int; zoom: LayoutZoom] =
  ## The described tree, its focused component, and its zoom: GoldenLayout's
  ## maximised stack (`maxKey`, its active component) is `zmRegion`, and with
  ## the window zoom's class on the page (`zoomWindow`) `zmWindow`.
  if text.len == 0:
    return (false, nil, -1, LayoutZoom(mode: zmOff))
  try:
    let j = parseJson(text)
    let tree = nodeOf(j["tree"])
    discard normaliseInPlace(tree)
    var zoom = LayoutZoom(mode: zmOff)
    let maxKey = j{"maxKey"}.getInt(-1)
    if maxKey >= 0:
      zoom = LayoutZoom(mode: (if j{"zoomWindow"}.getBool(false): zmWindow
                               else: zmRegion),
                        pane: keyPane(maxKey))
    (true, tree, j{"focused"}.getInt(-1), zoom)
  except:
    # Bare: on the JavaScript backend a malformed description makes `parseJson` raise a foreign
    # exception (the engine's SyntaxError), which `except CatchableError` does not catch, so the
    # desktop crashed where the C build answers "unavailable" (`test_desktop_structure`'s
    # unreadable case, red in vm-unit-js at agents 37f86891c7ec). As in
    # `constraints_listing.decodedDebugSymbols`.
    (false, nil, -1, LayoutZoom(mode: zmOff))

proc describedLayout(text: string): tuple[ok: bool; layout: Layout;
                                           focused: int] =
  let d = describedTree(text)
  if not d.ok:
    return (false, Layout(), -1)
  var l = initLayout(d.tree)
  l.zoom = d.zoom
  (true, l, d.focused)

proc describedShape*(text: string): string =
  ## The shape of a described tree, or "" when it cannot be read.
  let d = describedTree(text)
  if d.ok: shapeOf(d.tree) else: ""

proc structuralPlan*(described: string; operation: string): StructuralPlan =
  ## What `operation` does to the described tree, with the focus on its
  ## focused component.
  let live = describedTree(described)
  if not live.ok:
    return StructuralPlan(kind: spUnavailable)
  if live.focused < 0:
    return StructuralPlan(kind: spNote, note: "no pane has the focus")
  let before = initLayout(live.tree)
  let answer = gestureFor(operation, before,
                          initGestureContext(keyPane(live.focused)))
  case answer.kind
  of gaNote:
    return StructuralPlan(kind: spNote, note: answer.note)
  of gaCommand:
    discard
  else:
    return StructuralPlan(kind: spUnavailable)
  let outcome = apply(before, answer.command.get, anyPaneVocabulary())
  case outcome.kind
  of loNoOp:
    StructuralPlan(kind: spNothing)
  of loRefused:
    StructuralPlan(kind: spNote, note: operation & " is refused here")
  of loApplied:
    let predicted = outcome.layout.tree
    StructuralPlan(kind: spMorph, target: $targetOf(predicted),
                   shape: shapeOf(predicted), focused: live.focused)

# ---------------------------------------------------------------------------
# Nested-Tiling-Protocol §6 (PLAT-98): the desktop as the app
# ---------------------------------------------------------------------------

const DesktopDockShare = 21
  ## The docking core's open-dock share; the described tree holds no docks.

type
  DesktopNestedActionKind* = enum
    dnaNone = "none"
    dnaFocus = "focus"     ## focus component `key`
    dnaZoom = "zoom"       ## GoldenLayout's maximise, `zoomMode` (off: restore)
    dnaMorph = "morph"     ## re-parent to `target` (`ctGlMorph`), then focus `key`

  DesktopNestedAction* = object
    kind*: DesktopNestedActionKind
    key*: int
    zoomMode*: ZoomMode
    target*: string
    shape*: string

  DesktopNestedDecision* = object
    result*: NtResult
    detail*: string
    action*: DesktopNestedAction
      ## What to do if the answer is acted on.

proc actionOf(layout: Layout; edge: EdgeAnswer): DesktopNestedAction =
  if edge.target.isSome:
    return DesktopNestedAction(kind: dnaFocus, key: keyOf(edge.target.get))
  if edge.command.isNone:
    return DesktopNestedAction(kind: dnaNone)
  let cmd = edge.command.get
  if cmd.kind == lcSetZoom:
    return DesktopNestedAction(kind: dnaZoom, zoomMode: cmd.zoomMode)
  let o = apply(layout, cmd, anyPaneVocabulary())
  if o.kind != loApplied:
    return DesktopNestedAction(kind: dnaNone)
  DesktopNestedAction(kind: dnaMorph, target: $targetOf(o.layout.tree),
                      shape: shapeOf(o.layout.tree))

proc nestedDecisionOf*(described: string; gesture: NtMessage;
                       stepPercent: float): DesktopNestedDecision =
  ## The desktop's answer to a host's `gesture` over its described
  ## GoldenLayout tree (`decideGesture`), with the action to take if it is
  ## acted on. An unreadable tree, or no focused component, is `at-edge`:
  ## the host acts.
  let live = describedLayout(described)
  if not live.ok or live.focused < 0:
    return DesktopNestedDecision(result: ntrAtEdge)
  let d = decideGesture(live.layout, keyPane(live.focused), gesture,
                        GestureSettings(stepPercent: stepPercent,
                                        dockShare: DesktopDockShare,
                                        vocabulary: anyPaneVocabulary()))
  result = DesktopNestedDecision(result: d.result, detail: d.detail)
  if d.result == ntrHandled:
    result.action = actionOf(live.layout, d.edge)
    if result.action.kind == dnaMorph:
      result.action.key = live.focused    # the focus stays where it was

proc directionalFocusOf*(described: string; dir: Direction):
    tuple[atEdge: bool; key: int] =
  ## Layout-Gestures N2 on the desktop: the component focus moves to from
  ## the focused one towards `dir` (`edgeQuery`'s `noFocus`), or `atEdge`.
  let live = describedLayout(described)
  if not live.ok or live.focused < 0:
    return (false, -1)
  let e = edgeQuery(live.layout, keyPane(live.focused), noFocus, dir,
                    DesktopDockShare, 5.0, anyPaneVocabulary())
  case e.kind
  of eaInside: (false, keyOf(e.target.get))
  of eaAtEdge: (true, -1)
  of eaRefused: (false, -1)

proc edgeOfStructural*(described: string; operation: string): bool =
  ## Whether a directional structural gesture (move, swap, grow, shrink) is
  ## at the described layout's edge — what goes out as `pass`.
  let live = describedLayout(described)
  if not live.ok or live.focused < 0:
    return false
  for (prefix, op) in [("layout.move-", noMove), ("layout.swap-", noSwap),
                       ("layout.grow-", noResizeGrow),
                       ("layout.shrink-", noResizeShrink)]:
    if operation.startsWith(prefix):
      let rest = operation[prefix.len .. ^1]
      let dir = case rest
        of "left": dirLeft
        of "right": dirRight
        of "up": dirUp
        of "down": dirDown
        else: return false
      return edgeQuery(live.layout, keyPane(live.focused), op, dir,
                       DesktopDockShare, 5.0, anyPaneVocabulary()).kind == eaAtEdge
  false

proc enterKeyOf*(described: string; enter: NtMessage): int =
  ## The component that takes the focus when the host moves focus in
  ## (`enter`), or -1.
  let live = describedLayout(described)
  if not live.ok:
    return -1
  let p = enterTargetOf(live.layout, enter, DesktopDockShare)
  if p.isSome: keyOf(p.get) else: -1
