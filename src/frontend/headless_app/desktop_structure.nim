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

import ct_docking_layout/layout_model
import ./layout_gesture_ops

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
                                         focused: int] =
  if text.len == 0:
    return (false, nil, -1)
  try:
    let j = parseJson(text)
    let tree = nodeOf(j["tree"])
    discard normaliseInPlace(tree)
    (true, tree, j{"focused"}.getInt(-1))
  except CatchableError:
    (false, nil, -1)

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
