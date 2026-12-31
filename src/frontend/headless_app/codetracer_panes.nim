## headless_app/codetracer_panes.nim — CodeTracer's panes, and its choices
## about them, over the reusable docking-layout core.
##
## The docking-layout core (`layout_model`, `layout_interaction`,
## `auto_hide_hover`, `window_set`, …) is a reusable library: it names panes
## by opaque ids (`PaneId`) and takes everything a product could choose
## differently as a parameter. This module is CodeTracer's side of that
## boundary, in its ViewModel layer:
##
##   * the pane CATALOGUE — `PaneKind`, whose spellings are the ids, and
##     `ReplayCorePanes`;
##   * the MAPPING onto the core — `paneId` (total) and `paneKind` (partial),
##     the converter that lets a `PaneKind` or a `PaneRef` stand wherever the
##     core takes an id, `PaneRef` (an id classified as built-in, contributed
##     or from an unloaded extension), and readers that give a core value
##     back in CodeTracer's terms (`node.pane`, `d.contributedPane`, …);
##   * CodeTracer's VOCABULARY, `CodeTracerPanes` — its built-in panes plus
##     extensions' qualified ids (`contributed_pane_id`) — and the codec,
##     validation and command entry points that apply it;
##   * CodeTracer's DEFAULT ARRANGEMENTS — `defaultReplayLayout`, the shared
##     default and edit layouts with their docked footer and fold orders —
##     and the per-front-end capability tables;
##   * CodeTracer's auto-hide timing.
##
## Every front end (terminal, GPUI, zgui, the desktop) and the shared models
## import it beside the core modules they use.

import std/[json, options, sets]

import ../../common/contributed_pane_id
import ct_docking_layout/auto_hide_hover
import ct_docking_layout/layout_interaction
import ct_docking_layout/layout_model
import ct_docking_layout/window_set

export contributed_pane_id

type
  PaneKind* = enum
    ## Every pane the headless shell can place.
    ##
    ## An enum rather than an open string id, deliberately. A saved layout
    ## that names an unknown pane must be a *decodable, reportable* condition
    ## (`lpUnknownPane` below) rather than a silently empty slot — which is
    ## exactly the failure mode the GoldenLayout config has today, where an
    ## unrecognised `componentName` produces a blank tab.
    ##
    ## The set is the panes `SessionViewModel` actually owns — the eleven
    ## mounted by `viewmodel/app/isonim_app.nim` plus the editor and the debug
    ## controls, which that module mounts elsewhere — the two edit-mode panes
    ## PLAT-16 added, and (PLAT-45) the five panes the desktop's default
    ## places that no native front-end has a view for yet. Those five are
    ## placed everywhere and drawn as REPORT leaves where a front-end cannot
    ## draw them (`PaneCapability`), which is what lets every product open
    ## with the same panes. The five that make a replay navigable are the
    ## first five values, and `ReplayCorePanes` below names them.
    paneEditor = "editor"
    paneCalltrace = "calltrace"
    paneState = "state"
    paneEventLog = "eventLog"
    paneDebugControls = "debugControls"
    paneFlow = "flow"
      ## (PLAT-51: `paneTimeline = "timeline"` stood here. The Timeline panel
      ## is removed from every product — Layout-System.md, "The Timeline panel
      ## is removed (2026-10-05)" — so it is no longer a pane a layout can
      ## place. Its spelling lives on only as `RetiredPaneSpellings`, which
      ## the v5→v6 migration drops from a saved layout.)
    paneSearch = "search"
    panePointList = "pointList"
    paneScratchpad = "scratchpad"
    paneShell = "shell"
    paneFileTree = "fileTree"
      ## PLAT-16. Edit mode's project browser.
      ##
      ## Adding these two values is a PERSISTED-FORMAT CHANGE and is what takes
      ## `LayoutSchemaVersion` to 3 — see that constant's rule, which this is
      ## the first application of. CodeTracer-TUI-Edit-Mode.md §4 names the
      ## cost in advance: *"`PaneKind` gains values (`paneFileTree`,
      ## `paneBuildOutput` or similar), and per Layout-ViewModel §6 that is a
      ## persisted-format change requiring a version bump. It is listed here so
      ## the cost is visible before it is paid."*
      ##
      ## They are LAST rather than beside the editor, so every existing
      ## member's ordinal is unchanged. Nothing in the persisted format depends
      ## on an ordinal — the encoding is the string — but `PaneKind.low` and
      ## `PaneKind.high` are read by four suites, and moving the ends of an
      ## enum to make a list read nicely is how an unrelated assertion changes
      ## meaning.
    paneBuildOutput = "buildOutput"
      ## PLAT-16. Where a build's output and its verdict go.
      ##
      ## A PANE AND NOT AN OVERLAY, which is a decision rather than a
      ## convenience — CodeTracer-TUI-Edit-Mode.md §5: *"Failure output belongs
      ## in a pane, not a modal. A compiler error list is something a user
      ## navigates while editing, which is the argument for `paneBuildOutput`
      ## over an overlay."*
    paneVcs = "vcs"
      ## PLAT-45. The desktop's version-control pane (`Content.VCS`).
      ##
      ## THE FIVE VALUES BELOW ARE THE PANES `src/config/default_layout.json`
      ## PLACED AND THIS ENUM LACKED, and they are here so the shared default
      ## (`sharedDefaultLayout`) can say "the same panes" and mean it. Adding
      ## them is the persisted-format change that takes `LayoutSchemaVersion`
      ## to 4 (see its version history). They are LAST, for the reason the two
      ## PLAT-16 values above give: no existing member's ordinal moves.
      ##
      ## Where they meet the desktop's `Content` ordinals is ONE table,
      ## `headless_app/desktop_panes.PaneContent`, and nowhere else.
    paneAgentActivity = "agentActivity"
      ## PLAT-45. The desktop's Agent Activity pane (`Content.AgentActivity`).
    paneTerminalOutput = "terminalOutput"
      ## PLAT-45. The recorded program's terminal output
      ## (`Content.TerminalOutput`).
    paneTestResults = "testResults"
      ## PLAT-45. The desktop's Test Results pane (`Content.TestResults`).
    paneConstraints = "constraints"
      ## PLAT-45. The desktop's Constraints pane (`Content.Constraints`).
    paneProblems = "problems"
      ## PLAT-48. The desktop's PROBLEMS footer panel (`Content.BuildErrors`).
      ##
      ## THE TWO VALUES BELOW ARE THE DESKTOP'S FOOTER AUTO-HIDE PANELS THIS
      ## ENUM COULD NOT NAME (BUILD and FIND IN FILES already were
      ## `paneBuildOutput` and `paneSearch`), added so the shared default can
      ## carry the footer as docked panes (`sharedDefaultDocked`). Schema
      ## version 5; LAST, for the ordinal reason the PLAT-16 values give.
    paneRequests = "requests"
      ## PLAT-48. The desktop's REQUESTS footer panel (`Content.RequestPanel`).
    paneLowLevelCode = "lowLevelCode"
      ## PLAT-60. The desktop's Low Level Code view (`Content.LowLevelCode`):
      ## the instructions of the function the debugger is in, under the source
      ## lines they came from. In NO default layout
      ## (Generated-Code-Listing.md §10): it is opened beside the source by
      ## the desktop's gesture (`view.low-level-code`, Alt+1). Schema version
      ## 7; LAST, for the ordinal reason the PLAT-16 values give.
    paneVerification = "verification"
      ## PLAT-63. The desktop's View › Verification pane
      ## (`Content.Verification`): a Verno run's findings by kind, the
      ## counterexample a failed obligation opens. In NO default layout: View
      ## › Verification opens it. Schema version 8; LAST, for the ordinal
      ## reason the PLAT-16 values give.
    paneVideoPlayer = "videoPlayer"
      ## PLAT-59. The desktop's Video Player (`Content.VideoPlayer`): the
      ## frame a visual recording drew at the current position, with its own
      ## transport and scrubbers (Visual-Replay.md). In NO default layout: it
      ## is added beside the editor when the opened recording carries
      ## graphics, and removed again for one that does not
      ## (`visual_replay_layout`). Schema version 9; LAST, for the ordinal
      ## reason the PLAT-16 values give.
    panePixelHistory = "pixelHistory"
      ## PLAT-59. The desktop's Pixel History (`Content.PixelHistory`): the
      ## draw calls that touched the picked pixel. Added beside the state
      ## pane with the Video Player.
    paneShaderDebug = "shaderDebug"
      ## PLAT-59. The desktop's Shader Debug (`Content.ShaderDebug`): the
      ## fragment shader's steps for the picked pixel. Added beside the state
      ## pane with the Video Player.
    paneMacroExpansion = "macroExpansion"
      ## Editor-Hosted-Front-Ends §E15. Toggle Macro Expansion's open
      ## expansions — the code a Nim macro call expanded to, the debugger's
      ## row in it — from the session's `MacroExpansionVM`. The desktop draws
      ## them inline under the call (an editor overlay, `dpNone`); the native
      ## front-ends and the editors place this pane beside the source when an
      ## expansion opens. In NO default layout. Schema version 10; LAST, for
      ## the ordinal reason the PLAT-16 values give.
    paneCi = "ci"
      ## CTFEAT-M4 (`CIP-AREQ3`). CodeTracer CI narrow-sidebar panel
      ## (`Content.CI`), docked in the left sidebar stack alongside
      ## Files / VCS / Tests / CI. Schema version 14; LAST, for the ordinal
      ## reason the PLAT-16 values give.
    paneSequenceDiagram = "sequenceDiagram"
      ## The desktop's multi-process Sequence Diagram
      ## (`Content.SequenceDiagram`, `ui/sequence_diagram.nim`): the
      ## messages the session's processes exchanged, one lifeline per
      ## process, a press on a message's end jumping to that process at that
      ## moment. Drawn from the session's own `SequenceDiagramVM`, bound when
      ## the pane opens (`sequence_diagram_binding.mountSequenceDiagramPane`,
      ## as `ui/panel_host.nim` mounts `Content.SequenceDiagram`). In NO
      ## default layout, and the desktop has no menu entry or shortcut for
      ## it: a saved arrangement or a layout command places it. Schema
      ## version 15; LAST, for the ordinal reason the PLAT-16 values give.

  PaneRefKind* = enum
    ## PLAT-9 / Extensibility-Model.md §6.1. WHAT KIND OF PANE A SLOT HOLDS.
    ##
    ## §6.1 asks for "an identity that is *not* a compile-time enum value while
    ## keeping the property that an unknown pane in a saved layout is a typed,
    ## reportable error rather than a blank region". These three values are
    ## that property: there is no fourth arm, and in particular no arm meaning
    ## "something we did not recognise, dropped".
    prBuiltin
      ## One of `PaneKind`'s values. The ZERO VALUE, so a `PaneRef` nobody
      ## filled in is a built-in pane rather than a contributed one — which is
      ## the safe direction: a builtin id is closed and checkable.
    prContributed
      ## A namespaced id from an extension that IS loaded in this session.
    prUnloadedExtension
      ## A WELL-FORMED contributed id naming a surface no loaded extension
      ## provides. THE TYPED "pane from an unloaded extension" PLAT-9 asks
      ## for: the layout keeps the slot, the front-end renders a report naming
      ## the extension, and reinstalling it restores the pane where it was.
      ##
      ## This is the whole point of the enum. GoldenLayout's failure mode is an
      ## unrecognised `componentName` producing a blank tab; here the same
      ## input produces a value a `case` must handle.

  PaneRef* = object
    ## A pane's identity, whichever namespace it is in.
    ##
    ## NOT A VARIANT OBJECT, for the same reason `LayoutNode` is not: a slot's
    ## classification CHANGES when an extension loads or unloads, and Nim
    ## forbids assigning a new discriminator to an existing object. The cost is
    ## that `builtin` is meaningless when `kind != prBuiltin` and `id` is
    ## meaningless when it is; `builtinRef`, `contributedRef`, `paneRefOf` and
    ## `classify` are the constructors, so the cost is paid in four small
    ## functions rather than everywhere.
    kind*: PaneRefKind
    builtin*: PaneKind
    id*: string
      ## The qualified, namespaced id — `contributed_pane_id.qualifiedPaneId`.
      ## Empty for `prBuiltin`.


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
# CodeTracer's panes as ids of the docking core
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
    doAssert PaneIdSeparator notin $k,
      "PaneKind." & $k & " contains '" & $PaneIdSeparator & "', which is the " &
      "character that keeps the built-in and contributed pane namespaces " &
      "disjoint"
    doAssert not isContributedPaneId($k),
      "PaneKind." & $k & " parses as a contributed pane id; the two " &
      "namespaces would overlap"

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
  ## that is not one of CodeTracer's spellings). Partial: the inverse of
  ## `paneId` on its image.
  for k in PaneKind:
    if $k == $id:
      return some(k)
  none(PaneKind)

func isBuiltin*(id: PaneId): bool =
  ## `id` is one of CodeTracer's own panes.
  paneKind(id).isSome

func contributedPaneProblem(id: string): string {.nimcall.} =
  ## CodeTracer's open namespace: an extension's qualified pane id,
  ## `<plugin>/<surface>` (`contributed_pane_id`).
  let problem = paneIdProblem(id)
  if problem == pipOk: "" else: describe(problem, id)

func builtinPaneIds(): HashSet[PaneId] =
  for k in PaneKind:
    result.incl paneId(k)

const CodeTracerPanes* = PaneVocabulary(
  closed: builtinPaneIds(), openIdProblem: contributedPaneProblem)
  ## CodeTracer's pane vocabulary: the built-in panes (written under `pane`)
  ## and extensions' qualified ids (written under `contributedPane`). Every
  ## CodeTracer layout is applied, validated, saved and restored under it.

const lpMalformedContributedPane* = lpUnknownPane
  ## CodeTracer's name for the docking core's refusal of an id its vocabulary
  ## does not know: for CodeTracer, a malformed extension id (or an outside
  ## id spelled like one of its own panes).

# ---------------------------------------------------------------------------
# PaneRef — a pane id classified by CodeTracer's namespaces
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
  ## CodeTracer records keep. Read together with `contributedOf`.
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
  ## neither (not CodeTracer's, never produced by its vocabulary) is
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
    "pane '" & surfaceOf(r.id) & "' from the extension '" & pluginOf(r.id) &
      "', which is not loaded in this session"

# ---------------------------------------------------------------------------
# Reading the docking core's values back in CodeTracer's terms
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
# Built-in-only queries (CodeTracer's pane catalogue over a layout)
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
# Construction and commands in CodeTracer's terms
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
  ## `cmdSetDockShare` with CodeTracer's default share.
  cmdSetDockShare(pane, percent, DefaultDockOpenSharePercent)

func openSharePercent*(d: DockedPane): int =
  ## The share `d` takes when shown open: its own, or CodeTracer's default.
  ## The ONE answer every front-end's open band and the dock document's size
  ## read.
  openSharePercent(d, DefaultDockOpenSharePercent)

# ---------------------------------------------------------------------------
# The docking core under CodeTracer's vocabulary
# ---------------------------------------------------------------------------

proc apply*(layout: Layout; cmd: LayoutCommand): LayoutOutcome =
  ## `apply` under `CodeTracerPanes`.
  apply(layout, cmd, CodeTracerPanes)

proc apply*(node: LayoutNode; cmd: LayoutCommand): LayoutOutcome =
  apply(node, cmd, CodeTracerPanes)

proc newLayoutHistory*(initial: Layout): LayoutHistory =
  newLayoutHistory(initial, CodeTracerPanes)

proc validate*(node: LayoutNode): seq[LayoutProblem] =
  validate(node, CodeTracerPanes)

proc isValid*(node: LayoutNode): bool =
  isValid(node, CodeTracerPanes)

func ownedIds(owned: set[PaneKind]): HashSet[PaneId] =
  for k in owned:
    result.incl paneId(k)

proc validate*(layout: Layout; owned: set[PaneKind]): seq[LayoutProblem] =
  ## `validate` under `CodeTracerPanes`. `owned` has no default, for the
  ## core's reason.
  validate(layout, CodeTracerPanes, ownedIds(owned))

proc isValid*(layout: Layout; owned: set[PaneKind]): bool =
  isValid(layout, CodeTracerPanes, ownedIds(owned))

proc toJson*(node: LayoutNode): JsonNode = toJson(node, CodeTracerPanes)
proc toJson*(d: DockedPane): JsonNode = toJson(d, CodeTracerPanes)
proc fromJson*(j: JsonNode): LayoutNode = fromJson(j, CodeTracerPanes)



proc applyIn*(ws: WindowSet; id: WindowId;
              cmd: LayoutCommand): WindowSetOutcome =
  applyIn(ws, id, cmd, CodeTracerPanes)

proc moveTabToWindow*(ws: WindowSet; pane: PaneKind;
                      source, destination: WindowId;
                      beside: Option[PaneKind]): WindowSetOutcome =
  moveTabToWindow(ws, paneId(pane), source, destination, optId(beside))

proc validate*(ws: WindowSet; owned: set[PaneKind]): seq[WindowSetProblem] =
  validate(ws, CodeTracerPanes, ownedIds(owned))

proc isValid*(ws: WindowSet; owned: set[PaneKind]): bool =
  isValid(ws, CodeTracerPanes, ownedIds(owned))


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
# CodeTracer's saved-layout versions and vocabulary migrations
# ---------------------------------------------------------------------------

const
  LayoutSchemaVersion* = 15
    ## CODETRACER'S saved-layout version: the number its layout documents
    ## carry under `version`. It moves when CodeTracer's pane VOCABULARY
    ## changes (a pane added, renamed or retired) and when the docking core's
    ## tree SHAPE does; `shapeOfVersion` says which shape each version's
    ## documents have, and `VocabularyMigrations` holds the steps that change
    ## a document's panes. A decoder that meets a version it does not know
    ## raises `ldeUnknownVersion` rather than guessing — the failure mode `savedLayoutConfig` has no way to express,
    ## because a `GoldenLayoutResolvedConfig` is whatever GoldenLayout last
    ## wrote.
    ##
    ## ## The rule this constant now carries (Layout-ViewModel §6)
    ##
    ##   * **A version bump states its shape and any vocabulary step.**
    ##     `restoreLayoutDocument` runs CodeTracer's vocabulary migrations
    ##     forward from the document's version, then the docking core
    ##     migrates the shape (`layout_model.restoreLayoutShape`). There is no backward
    ##     migration: an older build refusing a newer layout is correct, and
    ##     must stay loud.
    ##   * **The product's pane ids are a persisted vocabulary.** Adding one is
    ##     a version bump. Removing one requires a migration that decides what
    ##     happens to a saved layout mentioning it — `ldeUnknownPane` is the
    ##     floor, not the answer.
    ##   * **`docked` is part of the format from version 2 onwards even while
    ##     empty**, so a front-end gaining auto-hide later is not itself a
    ##     bump.
    ##
    ## ## Why the desktop is what makes this strict
    ##
    ## CTUI-3's review found the sharp edge: the pane vocabulary is
    ## persisted as JSON by the desktop, so widening it for an unrelated
    ## purpose changes a saved-layout format for a front-end that is not
    ## looking. Any change to it is a format change. The projection's
    ## `cpUncovered` sentinel in `tui/app/layout/project.nim` is the concrete
    ## case where that rule was applied and a sentinel member refused.
    ##
    ## ### Version history
    ##
    ## | Version | Change |
    ## |---|---|
    ## | 1 | `{version, layout}` — the bare tree. |
    ## | 2 | adds `docked: []` (PLAT-4). The tree encoding is unchanged, so
    ##       the v1→v2 migration only supplies the missing array. |
    ## | 3 | `PaneKind` gains `fileTree` and `buildOutput` (PLAT-16). |
    ## | 4 | `PaneKind` gains `vcs`, `agentActivity`, `terminalOutput`,
    ##       `testResults` and `constraints` (PLAT-45) — the panes the
    ##       desktop's default placed and the shared vocabulary could not
    ##       name. The document's shape is unchanged, so the step is the
    ##       identity (no vocabulary migration), for the v2→v3 reason below. |
    ## | 5 | `PaneKind` gains `problems` and `requests` (PLAT-48) — the
    ##       desktop's footer auto-hide panels, which the shared default now
    ##       docks. Shape unchanged; no vocabulary step is needed. |
    ## | 6 | `PaneKind` LOSES `timeline` (PLAT-51: the Timeline panel is
    ##       removed from every product). The first REMOVAL, so the first
    ##       migration that changes a document: `dropRetiredPanesFromDocument` DROPS every
    ##       `timeline` leaf (its stack keeps its other tabs, its active tab
    ##       follows the survivor; a container left empty goes) and every
    ##       docked `timeline` entry — a remembered layout that held the
    ##       Timeline opens without it, never with `ldeUnknownPane`. |
    ## | 7 | `PaneKind` gains `lowLevelCode` (PLAT-60) — the desktop's Low
    ##       Level Code view, opened beside the source on demand. Shape
    ##       unchanged; no vocabulary step is needed. |
    ## | 8 | `PaneKind` gains `verification` (PLAT-63) — the desktop's View ›
    ##       Verification pane, which no default places. Shape unchanged;
    ##       no vocabulary step is needed. |
    ## | 9 | `PaneKind` gains `videoPlayer`, `pixelHistory` and
    ##       `shaderDebug` (PLAT-59) — the desktop's Visual Replay panes, added
    ##       when a recording carries graphics. Shape unchanged;
    ##       no vocabulary step is needed. |
    ## | 10 | `PaneKind` gains `macroExpansion` (Editor-Hosted-Front-Ends
    ##       §E15) — the open macro expansions, placed beside the source when
    ##       one opens. Shape unchanged; no vocabulary step is needed. |
    ## | 11 | a `docked` entry may name a CONTRIBUTED pane (an extension's,
    ##       Extensibility-Model.md §10 decision 2) under `contributedPane`
    ##       instead of `pane`, and remember a contributed neighbour under
    ##       `besideContributedPane` instead of `beside` — the layout verbs
    ##       dock extension panes now. Every v10 document is a v11 document,
    ##       so no vocabulary step is needed; the bump makes an
    ##       older build refuse a document whose docked entry it could only
    ##       read as `ldeMissingField`. |
    ## | 12 | a `docked` entry may carry `openShare`, the percent of its axis
    ##       the pane takes when shown open — the dock's size, now the
    ##       model's rather than each front-end's. Every v11 document is a v12
    ##       document (no entry has the key, so each takes the default), so
    ##       no vocabulary step is needed; the bump makes an older
    ##       build refuse a document whose dock sizes it would drop. |
    ## | 13 | the document may carry `zoom` (`{mode, pane}`), the region shown
    ##       alone — the docking core's shape 5. Every v12 document is a v13
    ##       document, unzoomed, so no vocabulary step is needed; the bump
    ##       makes an older build refuse a document whose zoom it would
    ##       drop. |
    ## | 14 | `PaneKind` gains `ci` (CTFEAT-M4) — the CodeTracer CI sidebar
    ##       panel, placed by the shared default beside Files and VCS. Shape
    ##       unchanged; no vocabulary step is needed. |
    ## | 15 | `PaneKind` gains `sequenceDiagram` — the desktop's
    ##       multi-process Sequence Diagram, which no default places. Shape
    ##       unchanged; no vocabulary step is needed. |
    ##
    ## ### The v2→v3 migration changes nothing, and that is not a reason to
    ## ### have skipped the bump
    ##
    ## Widening a persisted VOCABULARY is a forward-compatible change in the
    ## reading direction — every v2 document decodes unchanged, because no v2
    ## document can name a pane that did not exist — and a BREAKING one in the
    ## writing direction: a layout containing `fileTree` handed to a build
    ## whose `PaneKind` has no such member decodes `ldeUnknownPane`, one pane
    ## silently absent from the user's arrangement. The version is what turns
    ## that into `ldeUnknownVersion` — a whole document refused, loudly, with
    ## the fallback the shell already has — instead of a blank slot.
    ##
    ## So the v2→v3 step is the identity on the document and only the version
    ## moves; `shapeOfVersion` names every version, so a document of any of
    ## them is read rather than refused.
    ##
    ## ### A RESIDUAL, RECORDED RATHER THAN REPAIRED
    ##
    ## Because the migration is the identity, **a hand-forged document that
    ## declares `"version": 2` and names `fileTree` loads without complaint.**
    ## It is not a document this product can produce — v2 predates the member —
    ## so the only way to hold one is to have written it by hand, and the
    ## outcome is the arrangement the file asks for rather than a wrong one.
    ## Refusing it would mean the v2→v3 step VALIDATING the pane vocabulary of
    ## the version it is leaving, which is work whose only beneficiary is a
    ## file nobody has. Found by PLAT-16's landing pass, 2026-09-14; recorded
    ## here so the next reader of this chain meets it instead of rediscovering
    ## it, and so nobody reads "the migration is the identity" as "every
    ## version's documents are validated against that version's vocabulary".

  FirstLayoutSchemaVersion* = 1
    ## The oldest document this build can still read. A document below it is
    ## `ldeUnknownVersion`, exactly as one above `LayoutSchemaVersion` is:
    ## "too old to migrate" and "too new to understand" are both "this build
    ## cannot read it", and a shell answers both by falling back.

func shapeOfVersion*(version: int): int =
  ## The docking core's tree shape (`layout_model.LayoutShapeVersion`'s
  ## history) that CodeTracer layout documents of `version` have.
  ## `version` must be within `FirstLayoutSchemaVersion ..
  ## LayoutSchemaVersion`.
  if version <= 1: 1        # {version, layout}
  elif version <= 10: 2     # + docked
  elif version == 11: 3     # + docked open-namespace panes
  elif version == 12: 4     # + openShare
  else: 5                   # + zoom

type
  VocabularyMigration* = object
    ## One step that changes which panes a CodeTracer document names: applied
    ## to every document OLDER than `before`.
    before*: int
      ## The first version whose documents no longer need the step.
    step*: proc (doc: JsonNode): JsonNode {.nimcall.}
    what*: string

const RetiredPaneSpellings* = ["timeline"]
  ## The spellings of panes `PaneKind` no longer has. A saved document naming
  ## one is migrated (the pane dropped), never decoded as `ldeUnknownPane`:
  ## the panel was removed on purpose, and a user's layout that held it is a
  ## layout to open, not an error to report (Layout-System.md, "The Timeline
  ## panel is removed").

proc dropRetiredPanes(node: JsonNode): JsonNode =
  ## The tree with every retired leaf removed, or nil when nothing is left.
  ## A stack's `activeIndex` follows the active tab when it survives, else
  ## falls on the tab that slid into its place (the nearest survivor to its
  ## right, clamped) — the same rule the desktop's
  ## `sanitizeLayoutConfig` applies to a GoldenLayout stack.
  if node.isNil or node.kind != JObject:
    return node
  if node.hasKey("pane") and node["pane"].kind == JString and
      node["pane"].getStr in RetiredPaneSpellings:
    return nil
  if not node.hasKey("children") or node["children"].kind != JArray:
    return node
  result = copy(node)
  var kept = newJArray()
  var survivors: seq[int] = @[]
  for i, c in node["children"].getElems:
    let k = dropRetiredPanes(c)
    if not k.isNil:
      kept.add k
      survivors.add i
  if survivors.len == 0 and node["children"].len > 0:
    return nil
  # A row or column left with ONE child is that child, in the container's
  # place and with its weight (`validate`'s single-child rule; GoldenLayout
  # collapses it the same way).
  if node.hasKey("kind") and node["kind"].kind == JString and
      node["kind"].getStr in ["row", "column"] and kept.len == 1 and
      node["children"].len > 1:
    var only = copy(kept[0])
    if node.hasKey("weight"):
      only["weight"] = node["weight"]
    else:
      if only.hasKey("weight"): only.delete("weight")
    return only
  result["children"] = kept
  if result.hasKey("activeIndex") and result["activeIndex"].kind == JInt:
    let old = result["activeIndex"].getInt
    var mapped = survivors.find(old)
    if mapped < 0:
      mapped = 0
      for s in survivors:
        if s < old: inc mapped
    result["activeIndex"] = %clamp(mapped, 0, max(0, survivors.len - 1))

proc dropRetiredPanesFromDocument(doc: JsonNode): JsonNode =
  ## PLAT-51. `PaneKind` lost `timeline`: the Timeline panel is removed from
  ## every product. A v5 document that placed it is opened WITHOUT it — the
  ## leaf is dropped, its stack keeps its other tabs, a container left empty
  ## is removed, and a docked `timeline` entry (or a docked pane placed
  ## `beside` it) loses that reference — rather than refused with
  ## `ldeUnknownPane`, which `PaneKind`'s removal rule calls the floor, not
  ## the answer.
  result = copy(doc)
  if result.hasKey("layout"):
    let t = dropRetiredPanes(result["layout"])
    result["layout"] = (if t.isNil: newJNull() else: t)
  if result.hasKey("docked") and result["docked"].kind == JArray:
    var kept = newJArray()
    for e in result["docked"]:
      if e.kind == JObject and e.hasKey("pane") and e["pane"].kind == JString and
          e["pane"].getStr in RetiredPaneSpellings:
        continue
      var d = copy(e)
      if d.kind == JObject and d.hasKey("beside") and
          d["beside"].kind == JString and
          d["beside"].getStr in RetiredPaneSpellings:
        d.delete("beside")
        if d.hasKey("besideBefore"): d.delete("besideBefore")
      kept.add d
    result["docked"] = kept


const VocabularyMigrations* = [
  VocabularyMigration(before: 6, step: dropRetiredPanesFromDocument,
                      what: "the Timeline panel is removed (PLAT-51)")]
  ## Every step that changes a document's PANES, oldest first. Versions that
  ## only ADDED panes need no step: an older document cannot name a pane that
  ## did not exist yet.

proc migrateVocabulary*(doc: JsonNode; fromVersion: int): JsonNode =
  ## Run CodeTracer's vocabulary migrations on a document of `fromVersion`,
  ## leaving its shape (and its `version` key) alone: the docking core
  ## migrates the shape afterwards.
  result = doc
  for m in VocabularyMigrations:
    if fromVersion < m.before:
      result = m.step(result)

proc checkedVersion(j: JsonNode): int =
  if j.isNil or j.kind != JObject:
    raiseLayoutDecode(ldeNotAnObject, "document is " &
      (if j.isNil: "nil" else: $j.kind))
  if not j.hasKey("version"):
    raiseLayoutDecode(ldeMissingField, "version")
  if j["version"].kind != JInt:
    raiseLayoutDecode(ldeWrongFieldType, "version is " & $j["version"].kind)
  result = j["version"].getInt
  if result > LayoutSchemaVersion or result < FirstLayoutSchemaVersion:
    raiseLayoutDecode(ldeUnknownVersion, $result)

proc restoreLayoutDocument*(j: JsonNode): Layout =
  ## Decode a saved CodeTracer layout of any version this build knows:
  ## CodeTracer's vocabulary migrations first, then the docking core's shape
  ## migrations and decode under `CodeTracerPanes`.
  let version = checkedVersion(j)
  result = restoreLayoutShape(migrateVocabulary(j, version), CodeTracerPanes,
                              shapeOfVersion(version))
  result.version = LayoutSchemaVersion

proc saveLayout*(layout: Layout): JsonNode =
  ## Encode a layout as a CodeTracer document (version `LayoutSchemaVersion`).
  result = saveLayout(layout, CodeTracerPanes)
  result["version"] = %LayoutSchemaVersion

proc saveLayout*(node: LayoutNode): JsonNode = saveLayout(initLayout(node))

proc restoreLayout*(j: JsonNode): LayoutNode =
  ## The tree of a saved CodeTracer layout that docks nothing.
  let layout = restoreLayoutDocument(j)
  if layout.docked.len > 0:
    raiseLayoutDecode(ldeDockedPanesUnsupported,
      $layout.docked.len & " docked pane(s) cannot be represented by a bare " &
      "LayoutNode; use restoreLayoutDocument")
  layout.tree

proc saveWindowSet*(ws: WindowSet): JsonNode =
  ## A window set, each window's layout as a CodeTracer document.
  saveWindowSet(ws, proc (l: Layout): JsonNode = saveLayout(l))

proc restoreWindowSet*(j: JsonNode): WindowSet =
  restoreWindowSet(j, proc (doc: JsonNode): Layout = restoreLayoutDocument(doc))

# ---------------------------------------------------------------------------
# CodeTracer's default replay arrangement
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


const
  HoverPreviewDelayMs* = 300'i64
    ## How long the pointer rests on an auto-hide strip label before its pane
    ## previews as an overlay. The desktop's `HOVER_PREVIEW_DELAY_MS`
    ## (`ui/auto_hide.nim`), which every front end matches.
  LeaveDismissDelayMs* = 300'i64
    ## How long a preview overlay survives the pointer leaving the hover zone
    ## (the labels and the overlay together). The desktop's
    ## `MOUSE_LEAVE_DELAY_MS` (`ui/auto_hide_overlay.nim`).

func initCodeTracerAutoHide*(): AutoHideHover =
  ## The auto-hide pointer machine every CodeTracer front end drives, timed
  ## as the desktop is.
  initAutoHideHover(HoverPreviewDelayMs, LeaveDismissDelayMs)

# ---------------------------------------------------------------------------
# The shared default arrangement (PLAT-45), CodeTracer's catalogue of it
# ---------------------------------------------------------------------------

type
  FrontEndKind* = enum
    ## The three products that open the shared default.
    feDesktop = "desktop"
    feGpui = "gpui"
    feTerminal = "terminal"

  PaneCapability* = object
    ## Which `PaneKind` values a front-end can DRAW, stated by the front-end
    ## (PLAT-45 deliverable 2). A pane of the shared default that a front-end
    ## cannot draw is still PLACED — as a report leaf naming the pane and the
    ## reason (`reportLeaves`) — never silently omitted, so "every product
    ## opens with the same panes" is literally true and an absent view is
    ## visible rather than a gap. PLAT-41's data-or-report rule, one level up.
    frontEnd*: FrontEndKind
    drawable*: set[PaneKind]
    reasons*: array[PaneKind, string]
      ## Why each pane NOT in `drawable` is not drawn. Empty for a drawable
      ## pane. A test asserts every undrawable pane has one, so a report leaf
      ## can never say nothing.

  ReportLeaf* = object
    ## A placed pane a front-end draws as a report instead of data.
    pane*: PaneKind
    frontEnd*: FrontEndKind
    reason*: string

const
  EditModeHiddenPanes*: set[PaneKind] = {
    paneState, paneScratchpad, paneEventLog, paneTerminalOutput,
    paneCalltrace, paneAgentActivity, paneVideoPlayer, panePixelHistory,
    paneShaderDebug}
    ## The replay-only panes an EDITING session does not show — the
    ## `PaneKind` image of the desktop's
    ## `frontend.editModeHiddenContentIds()` through the one table where the
    ## two id spaces meet (`desktop_panes.PaneContent`). Written out here
    ## because this module must not import the desktop's `Content`; the
    ## equality with the desktop's set is asserted, not assumed
    ## (`test_shared_default_layout.nim`).

proc sharedBundledLayout*(): LayoutNode =
  ## **THE BUNDLED TREE** — the one authored arrangement, and the INPUT every
  ## mode's default is derived from; nobody's layout as it stands.
  ##
  ## `src/config/default_layout.json` is its GoldenLayout translation
  ## (`desktop_panes.layoutNodeToGoldenConfig`, written by
  ## `generate_default_layout`), and the desktop derives each MODE's default
  ## from that file (`index/mode_default_layout.modeDefaultLayout`: the
  ## panes a mode hides or does not start with removed, the panes it homes
  ## elsewhere moved). What every front-end OPENS with is the DEBUG mode's
  ## default, read back from that derivation — `sharedDefaultLayout` below —
  ## not this tree. Until PLAT-47 it was this tree, and the terminal and GPUI
  ## window drew the standing TEST RESULTS / CONSTRAINTS column the desktop's
  ## own code calls "nobody's layout" (the user's report of 2026-09-27).
  ##
  ## ## Its content
  ##
  ## The desktop's arrangement as users already know it — the hand-written
  ## `default_layout.json` PLAT-45 replaced, plus the editor GoldenLayout
  ## inserts at runtime (`utils.openNewLayoutContainer` puts it at index 1 of
  ## the root row):
  ##
  ##   Files | VCS  ‖ Editor ‖ (State | Scratchpad ‖ Calltrace | Agent Activity)
  ##                           over Event Log | Terminal Output
  ##                         ‖ Test Results over Constraints
  ##
  ## (`|` separates tabs of one stack, `‖` side-by-side regions.) The right
  ## column exists for the EDITING surface (the Noir studio's §1a keeps
  ## CONSTRAINTS in a column of its own there); the debug mode re-homes TESTS
  ## into the FILES stack and does not start with CONSTRAINTS.
  ##
  ## ## The weights are the desktop's RENDERED shares
  ##
  ## With every top-level size declared, GoldenLayout's `addChild` gives the
  ## runtime editor `1/4` of the row and scales the others by `3/4`, so the
  ## declared 20 / 55 / 25 render as 15 / 25 / 41.25 / 18.75 — the weights
  ## here. `layoutNodeToGoldenConfig` re-derives the percentages the config
  ## must declare. Zero weights are the model's "equal share", which is what
  ## an unsized GoldenLayout child means.
  ##
  ## ## Titles are empty on purpose
  ##
  ## Each front-end names its panes; what is shared is WHERE a pane is.
  row([
    stack([pane(paneFileTree), pane(paneVcs)], weight = 15.0),
    pane(paneEditor, weight = 25.0),
    column([
      row([
        stack([pane(paneState), pane(paneScratchpad)], weight = 50.0),
        stack([pane(paneCalltrace), pane(paneAgentActivity)], weight = 50.0)],
        weight = 50.0),
      stack([pane(paneEventLog), pane(paneTerminalOutput)], weight = 50.0)],
      weight = 41.25),
    column([
      stack([pane(paneTestResults), pane(paneCi)]),
      stack([pane(paneConstraints)])],
      weight = 18.75)])

const SharedDefaultLayoutJson* =
  staticRead("shared_default_layout.generated.json")
  ## THE SHARED DEFAULT, AS GENERATED: the desktop's debug-mode default
  ## (`index/mode_default_layout.modeDefaultLayout(bundled, DebugMode)`) read
  ## back into this vocabulary by `desktop_panes.goldenConfigToLayoutNode`.
  ## Written by `generate_default_layout` (run under node, because the
  ## per-mode derivation is the desktop's own JavaScript) and checked fresh by
  ## `ci/test/default-layout-fresh.sh`, beside `default_layout.json`. A
  ## committed generated file rather than a computation here, because the
  ## derivation this vocabulary must equal is the desktop's, and the desktop's
  ## is JavaScript.

proc sharedDefaultDocked*(): seq[DockedPane] =
  ## **THE DESKTOP'S FOOTER, AS DOCKED PANES** (PLAT-48 deliverable 6).
  ##
  ## The desktop pins four panels to its bottom auto-hide strip on every
  ## start — BUILD, PROBLEMS, FIND IN FILES, REQUESTS — and until PLAT-48
  ## that list lived only in `ui/layout.nim`, so the terminal and GPUI opened
  ## without them. It is the shared default's now: the desktop builds its
  ## footer from this list (through `desktop_panes.PaneContent`), and the
  ## terminal and GPUI draw it as their bottom dock strip. The titles are
  ## the desktop's own strip labels.
  @[DockedPane(id: paneId(paneBuildOutput), title: "BUILD", edge: leBottom,
               order: 0),
    DockedPane(id: paneId(paneProblems), title: "PROBLEMS", edge: leBottom,
               order: 1),
    DockedPane(id: paneId(paneSearch), title: "FIND IN FILES", edge: leBottom,
               order: 2),
    DockedPane(id: paneId(paneRequests), title: "REQUESTS", edge: leBottom,
               order: 3)]

proc sharedDefaultLayout*(): SharedLayout =
  ## **THE DEFAULT EVERY PRODUCT OPENS WITH** — the desktop's DEBUG-mode
  ## layout (PLAT-47 deliverable 1): the bundled tree above with TESTS as a
  ## tab of the FILES panel beside VCS and no CONSTRAINTS, exactly as the
  ## desktop's per-mode layout draws it. The user, 2026-09-27: "The default
  ## layout of desktop is the shared arrangement. It has been reviewed and
  ## used for a long time." Each product then lets the user rearrange freely
  ## and remembers its OWN last layout in its own file.
  ##
  ##   Files | VCS | Tests ‖ Editor ‖ (State | Scratchpad ‖ Calltrace | Agent
  ##                                   Activity) over Event Log |
  ##                                   Terminal Output
  ##
  ## ## The fold order
  ##
  ## Lowest-ranked first: the file tree (into the call-trace stack, which is
  ## also navigation); then the call trace behind the state pane, the event
  ## stack behind it too, and last everything behind the editor — the one
  ## pane a replay cannot be read without, so it is the one that never becomes
  ## a hidden tab.
  let tree = fromJson(parseJson(SharedDefaultLayoutJson), CodeTracerPanes)
  SharedLayout(tree: tree, docked: sharedDefaultDocked(), folds: @[
    FoldStep(region: paneFileTree, into: paneCalltrace),
    FoldStep(region: paneCalltrace, into: paneState),
    FoldStep(region: paneEventLog, into: paneState),
    FoldStep(region: paneState, into: paneEditor)])

proc sharedEditLayout*(): SharedLayout =
  ## EDIT MODE'S shared default (PLAT-45 deliverable 5's second half).
  ##
  ## The same arrangement with the replay-only panes gone — which is what the
  ## desktop's edit mode shows, because it derives its edit layout from the
  ## debug default by hiding `editModeHiddenContentIds` — plus the terminal's
  ## build pane in front of the Test Results stack, where `:build`'s verdict
  ## lands. Its weights are the desktop's edit-mode shares (the hidden middle
  ## column leaves Files 20 / Editor 55 / NS9 25). The placement relation is
  ## asserted equal to "the debug default minus `EditModeHiddenPanes`, plus
  ## the build pane" by `test_shared_default_layout.nim`, so the two trees
  ## cannot drift apart silently. Its docked panes are the desktop's footer
  ## less the panes the tree places (PLAT-55).
  let tree = row([
    stack([pane(paneFileTree), pane(paneVcs), pane(paneCi)], weight = 20.0),
    pane(paneEditor, weight = 55.0),
    column([
      stack([pane(paneBuildOutput), pane(paneTestResults)]),
      stack([pane(paneConstraints)])],
      weight = 25.0)])
  # PLAT-55: THE DESKTOP'S FOOTER, as in Debug mode — the desktop registers
  # `sharedDefaultDocked` in every mode (`ui/layout.nim`), so its Edit mode
  # docks PROBLEMS, FIND IN FILES and REQUESTS too. A pane this tree already
  # places (the terminal's BUILD) is not docked a second time.
  var docked: seq[DockedPane] = @[]
  for d in sharedDefaultDocked():
    if find(tree, d.id).isNil:
      docked.add d
  SharedLayout(tree: tree, docked: docked, folds: @[
    FoldStep(region: paneConstraints, into: paneBuildOutput),
    FoldStep(region: paneFileTree, into: paneBuildOutput),
    FoldStep(region: paneBuildOutput, into: paneEditor)])

proc paneCapability*(frontEnd: FrontEndKind; drawable: set[PaneKind];
                     reasons: openArray[(PaneKind, string)]): PaneCapability =
  ## A front-end's capability declaration.
  result = PaneCapability(frontEnd: frontEnd, drawable: drawable)
  for (p, why) in reasons:
    result.reasons[p] = why

proc canDraw*(c: PaneCapability; kind: PaneKind): bool =
  kind in c.drawable

proc reportLeaves*(tree: LayoutNode; c: PaneCapability): seq[ReportLeaf] =
  ## Every placed pane this front-end cannot draw, in tree order — the slots
  ## it fills with a report rather than data. Never a pane it can draw, and
  ## never a pane that is not placed.
  for p in allPanes(tree):
    if not c.canDraw(p):
      result.add ReportLeaf(pane: p, frontEnd: c.frontEnd,
                            reason: c.reasons[p])

proc reportText*(r: ReportLeaf; name = ""): string =
  ## What the slot says. Names the pane AND the reason, because a report that
  ## said only "unavailable" would name nothing a user can act on. `name` is
  ## the front-end's own name for the pane (the terminal says "Test Results");
  ## empty means the pane's vocabulary spelling.
  (if name.len > 0: name else: $r.pane) & ": not drawn by the " &
    $r.frontEnd & " front-end — " & r.reason
