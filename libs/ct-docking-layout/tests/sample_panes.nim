## sample_panes.nim — a SAMPLE PRODUCT for the docking-layout package's own
## suites: a pane catalogue, its mapping onto the package's opaque ids, its
## vocabulary and its default arrangement.
##
## The package names panes by ids it never interprets (`PaneId`); a product
## brings its own catalogue. The suites exercise the package through this
## one, which is spelled like a debugger's panes (`editor`, `calltrace`,
## `state`, …) so that a layout reads as a layout, and which is NOT
## CodeTracer's: it lives here, beside the suites, and the suites compile
## with nothing but the package's root and this directory on the path. A
## sample product that compiles against the package is itself the evidence
## that the package is not closed over any product's panes.
##
## It mirrors the shape of a product's ViewModel-side module: an enum whose
## spellings are the ids, converters so the enum stands wherever the package
## takes an id, readers that give a package value back in the product's
## terms, and the vocabulary-bound entry points (`apply`, `validate`,
## `saveLayout`, …). Saved layouts use the package's own numbering (the
## `version` key is the tree shape).

import std/[json, options, sets, strutils]

import ct_docking_layout

type
  PaneKind* = enum
    paneEditor = "editor"
    paneCalltrace = "calltrace"
    paneState = "state"
    paneEventLog = "eventLog"
    paneDebugControls = "debugControls"
    paneFlow = "flow"
    paneSearch = "search"
    panePointList = "pointList"
    paneScratchpad = "scratchpad"
    paneShell = "shell"
    paneFileTree = "fileTree"
    paneBuildOutput = "buildOutput"
    paneVcs = "vcs"
    paneAgentActivity = "agentActivity"
    paneTerminalOutput = "terminalOutput"
    paneTestResults = "testResults"
    paneConstraints = "constraints"
    paneProblems = "problems"
    paneRequests = "requests"
    paneLowLevelCode = "lowLevelCode"
    paneVerification = "verification"
    paneVideoPlayer = "videoPlayer"
    panePixelHistory = "pixelHistory"
    paneShaderDebug = "shaderDebug"
    paneMacroExpansion = "macroExpansion"

  PaneRefKind* = enum
    prBuiltin
    prContributed
    prUnloadedExtension

  PaneRef* = object
    kind*: PaneRefKind
    builtin*: PaneKind
    id*: string



const
  ReplayCorePanes* = {
    paneEditor, paneCalltrace, paneState, paneEventLog, paneDebugControls}
    ## The minimum set that makes a replay session navigable: source, the call
    ## structure, variable state, the event stream, and the controls that move
    ## through time. Named here so `defaultReplayLayout` and a consumer's own
    ## assertion read the same set rather than two hand-kept copies.
    ##
    ## Defined by what a replay needs, deliberately not by who consumes it.
    ## An earlier name tied this constant to one embedder; an exported symbol
    ## in this package naming a specific consumer is the boundary eroding from
    ## the inside, which no import lint would catch. See `.sdk-consumer`.

# ---------------------------------------------------------------------------
# the sample product's panes as ids of the docking core
# ---------------------------------------------------------------------------

static:
  # THE DISJOINTNESS IS A COMPILE ERROR TO BREAK, not a sentence in a comment.
  #
  # A contributed pane id cannot collide with a built-in `PaneKind` because
  # every contributed id contains the separator and no `PaneKind` spelling
  # does. That fact is checked here, over the WHOLE enum, at compile time:
  # adding a `PaneKind` whose spelling contained a `/` would stop the build
  # rather than open the collision. Both ids live in ONE namespace in the
  # docking core (`PaneId`), so this is the property that keeps them apart.
  for k in PaneKind:
    doAssert '/' notin $k, "PaneKind." & $k & " contains '/'"

func paneId*(kind: PaneKind): PaneId {.inline.} =
  ## The docking core's id of a built-in pane: its persisted spelling
  ## (`"editor"`, `"calltrace"`, …). Total.
  paneId($kind)

converter toPaneId*(kind: PaneKind): PaneId =
  ## A built-in pane wherever the docking core takes a `PaneId`, so
  ## `cmdActivateTab(paneEditor)` and `tree.contains(paneState)` read as they
  ## always did. One direction only: reading an id back as a `PaneKind` is
  ## partial (`paneKind`) and is always spelled out.
  paneId(kind)

func paneKind*(id: PaneId): Option[PaneKind] =
  ## The built-in pane `id` names, or `none` for a contributed id (or any id
  ## that is not one of the sample product's spellings). Partial: the inverse of
  ## `paneId` on its image.
  for k in PaneKind:
    if $k == $id:
      return some(k)
  none(PaneKind)

func isBuiltin*(id: PaneId): bool =
  ## `id` is one of the sample product's own panes.
  paneKind(id).isSome

func contributedPaneProblem(id: string): string {.nimcall.} =
  ## The sample product's open namespace: `<plugin>/<surface>`, both
  ## segments non-empty.
  let parts = id.split('/')
  if parts.len == 2 and parts[0].len > 0 and parts[1].len > 0: ""
  else: "'" & id & "' is not <plugin>/<surface>"

func builtinPaneIds(): HashSet[PaneId] =
  for k in PaneKind:
    result.incl paneId(k)

const SamplePanes* = PaneVocabulary(
  closed: builtinPaneIds(), openIdProblem: contributedPaneProblem)
  ## the sample product's pane vocabulary: the built-in panes (written under `pane`)
  ## and extensions' qualified ids (written under `contributedPane`). Every
  ## the sample product layout is applied, validated, saved and restored under it.

const lpMalformedContributedPane* = lpUnknownPane
  ## the sample product's name for the docking core's refusal of an id its vocabulary
  ## does not know: for the sample product, a malformed extension id (or an outside
  ## id spelled like one of its own panes).

# ---------------------------------------------------------------------------
# PaneRef — a pane id classified by the sample product's namespaces
# ---------------------------------------------------------------------------

func builtinRef*(kind: PaneKind): PaneRef =
  PaneRef(kind: prBuiltin, builtin: kind)

func contributedRef*(id: string): PaneRef =
  ## A contributed pane, assumed loaded; `classify` decides against a session.
  PaneRef(kind: prContributed, id: id)

func isContributed*(r: PaneRef): bool =
  ## True for both contributed kinds (loaded or not).
  r.kind != prBuiltin

func sameSlot*(a, b: PaneRef): bool =
  ## Slot identity, ignoring whether the extension is loaded.
  if a.isContributed != b.isContributed: return false
  if a.isContributed: a.id == b.id else: a.builtin == b.builtin

func `$`*(r: PaneRef): string =
  if r.isContributed: r.id else: $r.builtin

func paneIdOf*(r: PaneRef): PaneId =
  ## The docking core's id of the pane `r` names.
  if r.isContributed: paneId(r.id) else: paneId(r.builtin)

converter toPaneId*(r: PaneRef): PaneId =
  ## A `PaneRef` wherever the docking core takes a `PaneId`.
  paneIdOf(r)

func builtinOf*(id: PaneId): PaneKind =
  ## The built-in pane `id` names, or `PaneKind.low` when it names a
  ## contributed one: the two-field shape (`pane` + `contributed…`) older
  ## the sample product records keep. Read together with `contributedOf`.
  paneKind(id).get(PaneKind.low)

func contributedOf*(id: PaneId): string =
  ## `id` when it is a contributed pane's, else `""`.
  if id.isBuiltin: "" else: $id

func paneIdOf*(kind: PaneKind; contributed: string): PaneId =
  ## The id of a two-field record: the contributed id when set, else the
  ## built-in pane.
  if contributed.len > 0: paneId(contributed) else: paneId(kind)

func paneRefOf*(id: PaneId): PaneRef =
  ## `id` classified: a built-in pane, or a contributed one. An id that is
  ## neither (not the sample product's, never produced by its vocabulary) is
  ## reported as contributed, so it is never mistaken for a built-in pane.
  let k = paneKind(id)
  if k.isSome: builtinRef(k.get) else: contributedRef($id)

func classify*(r: PaneRef; loaded: HashSet[string]): PaneRef =
  ## Resolve a contributed reference against the extensions LOADED in this
  ## session: `prContributed` if one provides it, `prUnloadedExtension`
  ## otherwise. A built-in reference is returned unchanged.
  if r.kind == prBuiltin: return r
  if r.id in loaded: PaneRef(kind: prContributed, id: r.id)
  else: PaneRef(kind: prUnloadedExtension, id: r.id)

func describe*(r: PaneRef): string =
  ## A sentence for a report leaf: what the slot is, in words a user can act
  ## on. For an unloaded extension it names the extension to install.
  case r.kind
  of prBuiltin: $r.builtin
  of prContributed: r.id
  of prUnloadedExtension:
    "pane '" & r.id.split('/')[^1] & "' from the extension '" &
      r.id.split('/')[0] & "', which is not loaded in this session"

# ---------------------------------------------------------------------------
# Reading the docking core's values back in the sample product's terms
# ---------------------------------------------------------------------------

func isContributed*(n: LayoutNode): bool =
  ## A leaf holding an extension's pane.
  not n.isNil and n.kind == lnPane and not n.id.isEmpty and
    not n.id.isBuiltin

func pane*(n: LayoutNode): PaneKind =
  ## The built-in pane a leaf holds; `PaneKind.low` for a contributed leaf or
  ## a container, so a caller branches on `isContributed` / `kind` first.
  if n.isNil: PaneKind.low else: paneKind(n.id).get(PaneKind.low)

func contributedPane*(n: LayoutNode): string =
  ## The contributed pane id a leaf holds, or `""`.
  if n.isContributed: $n.id else: ""

func paneRefOf*(n: LayoutNode): PaneRef =
  ## A leaf's identity, in whichever namespace it is in.
  if n.isNil: builtinRef(PaneKind.low) else: paneRefOf(n.id)

func matches*(n: LayoutNode; r: PaneRef): bool =
  ## Whether leaf `n` holds the pane `r` names.
  not n.isNil and n.kind == lnPane and n.id == paneIdOf(r)

func isContributed*(d: DockedPane): bool = not d.id.isBuiltin

func pane*(d: DockedPane): PaneKind =
  paneKind(d.id).get(PaneKind.low)

func contributedPane*(d: DockedPane): string =
  if d.isContributed: $d.id else: ""

func paneRefOf*(d: DockedPane): PaneRef = paneRefOf(d.id)

func besideRef*(d: DockedPane): Option[PaneRef] =
  if d.besideId.isSome: some(paneRefOf(d.besideId.get)) else: none(PaneRef)

func beside*(d: DockedPane): Option[PaneKind] =
  ## The BUILT-IN pane `d` sat beside, if that is what it sat beside.
  if d.besideId.isSome: paneKind(d.besideId.get) else: none(PaneKind)

func besideContributed*(d: DockedPane): string =
  ## The CONTRIBUTED pane `d` sat beside, or `""`.
  if d.besideId.isSome and not d.besideId.get.isBuiltin: $d.besideId.get
  else: ""

func pane*(p: LayoutProblem): Option[PaneKind] =
  ## The built-in pane a problem is about, if it is about one.
  if p.id.isSome: paneKind(p.id.get) else: none(PaneKind)

func contributed*(p: LayoutProblem): string =
  ## The contributed (or otherwise non-built-in) id a problem is about, or
  ## `""`.
  if p.id.isSome and not p.id.get.isBuiltin: $p.id.get else: ""

func pane*(p: WindowSetProblem): Option[PaneKind] =
  if p.id.isSome: paneKind(p.id.get) else: none(PaneKind)

func pane*(info: NodeInfo): PaneKind =
  ## The built-in pane of a leaf's `NodeInfo`; `PaneKind.low` otherwise.
  paneKind(info.id).get(PaneKind.low)

func contributedPane*(info: NodeInfo): string =
  if info.kind == lnPane and not info.id.isBuiltin: $info.id else: ""

func paneRef*(info: NodeInfo): PaneRef =
  ## A leaf's identity in its own namespace. Only meaningful for a leaf.
  paneRefOf(info.id)

func anchorOf*(t: DropTarget): PaneRef = paneRefOf(t.stackAnchor)
func splitOf*(t: DropTarget): PaneRef = paneRefOf(t.splitTarget)
func sourceRef*(i: Interaction): PaneRef = paneRefOf(i.source)
func revealRef*(i: Interaction): PaneRef = paneRefOf(i.pane)

func pane*(r: AutoHideReply): PaneKind =
  ## The built-in pane an auto-hide cue is about; `PaneKind.low` for an
  ## extension's docked pane (`paneRef` names either).
  paneKind(r.id).get(PaneKind.low)

func paneRef*(r: AutoHideReply): PaneRef = paneRefOf(r.id)

func subjectRef*(cmd: LayoutCommand): PaneRef = paneRefOf(cmd.subjectId)

func anchorRef*(cmd: LayoutCommand): Option[PaneRef] =
  let a = cmd.anchorId
  if a.isSome: some(paneRefOf(a.get)) else: none(PaneRef)

# ---------------------------------------------------------------------------
# Built-in-only queries (the sample product's pane catalogue over a layout)
# ---------------------------------------------------------------------------

proc allPanes*(node: LayoutNode): seq[PaneKind] =
  ## Every BUILT-IN pane in the tree, depth-first. Contributed leaves are in
  ## `allContributedPanes`.
  for id in allPaneIds(node):
    let k = paneKind(id)
    if k.isSome: result.add k.get

proc allContributedPanes*(node: LayoutNode): seq[string] =
  ## Every contributed pane id in the tree, depth-first.
  for id in allPaneIds(node):
    if not id.isBuiltin: result.add $id

proc visiblePanes*(node: LayoutNode): seq[PaneKind] =
  ## The BUILT-IN panes a user can currently see.
  for id in visiblePaneIds(node):
    let k = paneKind(id)
    if k.isSome: result.add k.get

proc visibleContributedPanes*(node: LayoutNode): seq[string] =
  ## The contributed panes a user can currently see.
  for id in visiblePaneIds(node):
    if not id.isBuiltin: result.add $id

proc allPanes*(layout: Layout): seq[PaneKind] =
  ## Every built-in pane the layout knows about, placed then docked.
  for id in allPaneIds(layout):
    let k = paneKind(id)
    if k.isSome: result.add k.get

proc allContributedPanes*(layout: Layout): seq[string] =
  ## Every contributed pane the layout knows about, placed then docked.
  for id in allPaneIds(layout):
    if not id.isBuiltin: result.add $id

proc visiblePanes*(layout: Layout): seq[PaneKind] =
  visiblePanes(layout.tree)

proc containsContributed*(node: LayoutNode; id: string): bool =
  not id.paneId.isBuiltin and node.contains(paneId(id))

proc findContributed*(node: LayoutNode; id: string): LayoutNode =
  if paneId(id).isBuiltin: nil else: node.find(paneId(id))

proc pinPlaceOf*(layout: Layout; pane: PaneRef):
    tuple[beside: Option[PaneRef], before: bool] =
  ## `layout_model.pinPlaceOf` with the neighbour classified.
  let (b, before) = layout.pinPlaceOf(paneIdOf(pane))
  ((if b.isSome: some(paneRefOf(b.get)) else: none(PaneRef)), before)

proc pinPlaceOf*(layout: Layout; pane: PaneKind):
    tuple[beside: Option[PaneKind], before: bool] =
  ## The BUILT-IN neighbour `pane` should come back beside when unpinned:
  ## the previous built-in sibling leaf, else the next one.
  let leaf = find(layout.tree, pane)
  let parent = parentOf(layout.tree, leaf)
  if leaf.isNil or parent.isNil:
    return (none(PaneKind), false)
  var at = -1
  for i, c in parent.children:
    if c == leaf: at = i
  for i in countdown(at - 1, 0):
    let c = parent.children[i]
    if c.kind == lnPane and not c.isContributed:
      return (some(c.pane), false)
  for i in at + 1 ..< parent.children.len:
    let c = parent.children[i]
    if c.kind == lnPane and not c.isContributed:
      return (some(c.pane), true)
  (none(PaneKind), false)

# ---------------------------------------------------------------------------
# Construction and commands in the sample product's terms
# ---------------------------------------------------------------------------

proc pane*(kind: PaneKind; title: string = ""; weight: float = 0.0):
    LayoutNode =
  ## A leaf showing a built-in pane.
  leaf(paneId(kind), title, weight)

proc contributedPaneNode*(id: string; title: string = "";
                          weight: float = 0.0): LayoutNode =
  ## A leaf holding an extension's pane. It does NOT refuse a malformed id:
  ## `validate` reports one and the decoder refuses one, and a third opinion
  ## here would be a third place the grammar could drift.
  leaf(paneId(id), title, weight)

func optId(a: Option[PaneKind]): Option[PaneId] =
  if a.isSome: some(paneId(a.get)) else: none(PaneId)

func optId(a: Option[PaneRef]): Option[PaneId] =
  if a.isSome: some(paneIdOf(a.get)) else: none(PaneId)

proc cmdAddPane*(pane: PaneKind; title = ""; weight = 0.0;
                 after: Option[PaneKind]): LayoutCommand =
  cmdAddPane(paneId(pane), title, weight, optId(after))

proc cmdAddPane*(pane: PaneKind; title = ""; weight = 0.0;
                 after: Option[PaneRef]): LayoutCommand =
  cmdAddPane(paneId(pane), title, weight, optId(after))

proc cmdAddContributedPane*(id: string; title = ""; weight = 0.0;
                            after = none(PaneKind)): LayoutCommand =
  ## Add an extension's pane. The id came from a third-party manifest, so the
  ## command marks it as from outside: `apply` refuses it unless it is a
  ## well-formed contributed id — in particular one spelled like a built-in
  ## pane (`"editor"`) is refused rather than becoming that pane.
  cmdAddPane(paneId(id), title, weight, optId(after), fromOutside = true)

proc cmdAddContributedPane*(id: string; title = ""; weight = 0.0;
                            after: Option[PaneRef]): LayoutCommand =
  cmdAddPane(paneId(id), title, weight, optId(after), fromOutside = true)

proc cmdRemoveContributedPane*(id: string): LayoutCommand =
  cmdRemovePane(paneId(id))

proc cmdSplit*(target: PaneRef; newPane: PaneRef; axis: SplitAxis;
               side: SplitSide = ssAfter; title = ""): LayoutCommand =
  ## A split naming panes by reference; a contributed NEW pane is checked as
  ## an id from outside.
  cmdSplit(paneIdOf(target), paneIdOf(newPane), axis, side, title,
           fromOutside = newPane.isContributed)

proc cmdRestoreDocked*(pane: PaneId; beside: Option[PaneKind]): LayoutCommand =
  cmdRestoreDocked(pane, optId(beside))

proc cmdRestoreDocked*(pane: PaneId; beside: Option[PaneRef]): LayoutCommand =
  cmdRestoreDocked(pane, optId(beside))

const DefaultDockOpenSharePercent* = 21
  ## The share a docked pane shown open takes when it has none of its own
  ## (`DockedPane.openShare` 0): the desktop's docked panel, 280 px of a
  ## 1334 px layout (21%, measured, `plat49-panes-capture.spec.ts`).

proc cmdSetDockShare*(pane: PaneId; percent: int): LayoutCommand =
  ## `cmdSetDockShare` with the sample product's default share.
  cmdSetDockShare(pane, percent, DefaultDockOpenSharePercent)

func openSharePercent*(d: DockedPane): int =
  ## The share `d` takes when shown open: its own, or the sample product's default.
  ## The ONE answer every front-end's open band and the dock document's size
  ## read.
  openSharePercent(d, DefaultDockOpenSharePercent)

# ---------------------------------------------------------------------------
# The docking core under the sample product's vocabulary
# ---------------------------------------------------------------------------

proc apply*(layout: Layout; cmd: LayoutCommand): LayoutOutcome =
  ## `apply` under `SamplePanes`.
  apply(layout, cmd, SamplePanes)

proc apply*(node: LayoutNode; cmd: LayoutCommand): LayoutOutcome =
  apply(node, cmd, SamplePanes)

proc newLayoutHistory*(initial: Layout): LayoutHistory =
  newLayoutHistory(initial, SamplePanes)

proc validate*(node: LayoutNode): seq[LayoutProblem] =
  validate(node, SamplePanes)

proc isValid*(node: LayoutNode): bool =
  isValid(node, SamplePanes)

func ownedIds(owned: set[PaneKind]): HashSet[PaneId] =
  for k in owned:
    result.incl paneId(k)

proc validate*(layout: Layout; owned: set[PaneKind]): seq[LayoutProblem] =
  ## `validate` under `SamplePanes`. `owned` has no default, for the
  ## core's reason.
  validate(layout, SamplePanes, ownedIds(owned))

proc isValid*(layout: Layout; owned: set[PaneKind]): bool =
  isValid(layout, SamplePanes, ownedIds(owned))

proc toJson*(node: LayoutNode): JsonNode = toJson(node, SamplePanes)
proc toJson*(d: DockedPane): JsonNode = toJson(d, SamplePanes)
proc fromJson*(j: JsonNode): LayoutNode = fromJson(j, SamplePanes)



proc applyIn*(ws: WindowSet; id: WindowId;
              cmd: LayoutCommand): WindowSetOutcome =
  applyIn(ws, id, cmd, SamplePanes)

proc moveTabToWindow*(ws: WindowSet; pane: PaneKind;
                      source, destination: WindowId;
                      beside: Option[PaneKind]): WindowSetOutcome =
  moveTabToWindow(ws, paneId(pane), source, destination, optId(beside))

proc validate*(ws: WindowSet; owned: set[PaneKind]): seq[WindowSetProblem] =
  validate(ws, SamplePanes, ownedIds(owned))

proc isValid*(ws: WindowSet; owned: set[PaneKind]): bool =
  isValid(ws, SamplePanes, ownedIds(owned))


func pointerAt*(h: var AutoHideHover; label: Option[PaneKind];
                inOverlay: bool; labelIsOpen: bool;
                nowMs: int64): AutoHideReply =
  ## `pointerAt` over a built-in pane's label (or none).
  h.pointerAt(optId(label), inOverlay, labelIsOpen, nowMs)

func pointerAt*(h: var AutoHideHover; label: Option[PaneRef];
                inOverlay: bool; labelIsOpen: bool;
                nowMs: int64): AutoHideReply =
  h.pointerAt(optId(label), inOverlay, labelIsOpen, nowMs)

# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Saving and restoring under the sample vocabulary (the core's own numbering)
# ---------------------------------------------------------------------------

proc saveLayout*(layout: Layout): JsonNode = saveLayout(layout, SamplePanes)
proc saveLayout*(node: LayoutNode): JsonNode = saveLayout(node, SamplePanes)
proc restoreLayoutDocument*(j: JsonNode): Layout =
  restoreLayoutDocument(j, SamplePanes)
proc restoreLayout*(j: JsonNode): LayoutNode = restoreLayout(j, SamplePanes)
proc saveWindowSet*(ws: WindowSet): JsonNode =
  saveWindowSet(ws, proc (l: Layout): JsonNode = saveLayout(l))
proc restoreWindowSet*(j: JsonNode): WindowSet =
  restoreWindowSet(j, proc (doc: JsonNode): Layout = restoreLayoutDocument(doc))

# The sample product's default replay arrangement
# ---------------------------------------------------------------------------

proc defaultReplayLayout*(): LayoutNode =
  ## The arrangement a replay session opens with: the five panes of
  ## `ReplayCorePanes`, with State and Event Log sharing a tabbed region so
  ## that `visiblePanes` is smaller than `allPanes` in the default case too.
  ##
  ## A default that made every pane visible would let `visiblePanes` be wrong
  ## in the same direction everywhere and still look right in every test, so
  ## the default carries a stack on purpose.
  column([
    pane(paneDebugControls, "Debug Controls", weight = 1.0),
    row([
      pane(paneEditor, "Editor", weight = 3.0),
      column([
        pane(paneCalltrace, "Call Trace", weight = 1.0),
        stack([pane(paneState, "Variables"), pane(paneEventLog, "Event Log")],
              activeIndex = 0, weight = 1.0)],
        weight = 2.0)],
      weight = 9.0)])

proc defaultReplayLayoutValue*(): Layout =
  ## `defaultReplayLayout()` as a `Layout`, with no docked panes.
  initLayout(defaultReplayLayout())


