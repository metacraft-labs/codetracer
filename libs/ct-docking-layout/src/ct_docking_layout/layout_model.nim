## headless_app/layout_model.nim — the session/layout model that is not
## GoldenLayout-typed.
##
## ## Why this module exists
##
## `ReplaySession.savedLayoutConfig` is a `GoldenLayoutResolvedConfig`
## (`src/frontend/types.nim`), and tab switching runs through
## `src/frontend/ui/session_switch.nim`, which casts to and from that type and
## calls `callInitLayoutSafe`. That is the one place where a *session* — a
## concept the replay core owns — is spelled in terms of a *renderer*, and it
## is why BlockTracer.milestones.org M2a says "the shell is the part that is
## still renderer-bound, not the ViewModels".
##
## This module is the replacement shape: a description of what a replay
## session shows, carrying no renderer, no measurement and no engine.
##
## ## What it deliberately is NOT
##
## It is **not a layout engine**, and the distinction is the reason it can
## exist at all. CodeTracer-Embed-SDK.md §3.2 excludes "Monaco, GoldenLayout,
## the desktop layout engine" and "any rendering, any CSS, any component".
## Nothing here computes a pixel, a size in any unit, a class name or a style
## string. `weight` is a unitless relative share that a renderer divides its
## own axis by; this module never learns what that axis is measured in.
##
## For the same reason the model lives on the **consumer** side of the SDK
## boundary rather than inside `src/frontend/viewmodel/`: arranging panes is
## the embedder's job (§3.2 row 1), and `ci/test/sdk-facade-boundary.sh` names
## "a headless app entrypoint" as the example of a consumer tree. Keeping it
## out of the facade is the conservative reading of §3.2 and costs nothing —
## `headless_app.nim` composes the two.
##
## ## Why the node is not a variant object
##
## A `case kind` object would be the idiomatic tree, and it is wrong here for
## one concrete reason: restoring a saved layout has to *mutate* a node's kind
## when a stack collapses to a single pane, and Nim forbids assigning a new
## discriminator to an existing object. The cost of a flat record is that
## `id` is meaningless on a container and `children` is meaningless on a
## pane; `validate` is what makes that cost visible rather than silent — a
## container with an `id` set, or a pane with children, is a reported
## structural error, not something a reader has to remember.
##
## ## Panes are named by opaque ids
##
## Every pane is a `PaneId`, a string the CALLER mints. This module never
## interprets one: which panes exist, what they are called and how their ids
## are spelled is the product's (CodeTracer's catalogue is
## `headless_app/codetracer_panes.nim`). A product that accepts ids from
## third parties describes that with a `PaneVocabulary`, which the commands,
## the validation and the codec take as a parameter.

import std/[hashes, json, options, sets, strutils, tables]

type
  PaneId* = distinct string
    ## A pane's identity: an opaque string THE CALLER MINTS.
    ##
    ## The core never interprets it. It compares ids, hashes them, writes them
    ## into a saved layout and reads them back; it does not know which panes a
    ## product has, what they draw or how their names are spelled. A product
    ## says which ids it accepts through a `PaneVocabulary` (below), and keeps
    ## its own catalogue — CodeTracer's is `headless_app/codetracer_panes.nim`.
    ##
    ## The empty id is no pane: it is what a container node carries, and a
    ## leaf carrying it is a structural defect (`lpUnknownPane`).

  PaneIdProblemFn* = proc (id: string): string {.nimcall, noSideEffect,
                                                gcsafe, raises: [].}
    ## A product's check of an id from its OPEN namespace: `""` when `id` is
    ## acceptable, else a sentence saying why not.

  PaneVocabulary* = object
    ## Which ids a product accepts, and how a saved layout spells each.
    ##
    ## A PARAMETER, NOT A TABLE OF THE CORE'S: the core has APIs, not a pane
    ## catalogue. The two namespaces exist because a saved layout keeps ids a
    ## product controls apart from ids a third party supplied (separate JSON
    ## keys, so a hostile third-party id spelled like one of the product's own
    ## can never be read back as it). Which ids are which is the product's.
    ##
    ## A plain value, so a product can hold its vocabulary as a constant. The
    ## zero value accepts nothing.
    closed*: HashSet[PaneId]
      ## The ids the product names itself. A saved layout writes them under
      ## the `pane` key, and the decoder refuses a `pane` it does not list
      ## (`ldeUnknownPane`).
    openIdProblem*: PaneIdProblemFn
      ## The ids third parties name (extensions, plugins): written under the
      ## `contributedPane` key and accepted when this answers `""`. `nil`
      ## means the product has no open namespace.
    permissive*: bool
      ## Accept every non-empty id, written under `pane`. For a caller with
      ## no catalogue at all (`anyPaneVocabulary`).



  LayoutNodeKind* = enum
    ## The four shapes a layout node can take.
    ##
    ## `lnStack` is the tabbed container: several panes occupy the same
    ## region and exactly one of them is active. It is the whole reason
    ## `visiblePanes` differs from `allPanes`, and the reason a shell can
    ## avoid loading data for a pane nobody can see.
    lnRow = "row"
    lnColumn = "column"
    lnStack = "stack"
    lnPane = "pane"

  LayoutNode* = ref object
    ## One node of a layout tree. See the module note for why this is a flat
    ## record rather than a variant object.
    kind*: LayoutNodeKind
    id*: PaneId
      ## The pane a leaf shows. Empty on a container; a container carrying an
      ## id is a structural defect (`lpContainerWithPaneField`).
    title*: string
      ## What a renderer would put on the tab. Free text; empty means "use
      ## the pane's own default", which this module does not decide either.
    weight*: float
      ## Relative share of the parent container's axis. Unitless: a renderer
      ## divides its own extent in these proportions. `0` means "equal share
      ## with the other zero-weighted siblings".
    activeIndex*: int
      ## Meaningful only when `kind == lnStack`: which child is the visible
      ## tab.
    children*: seq[LayoutNode]
      ## Meaningful only when `kind != lnPane`.

  LayoutProblemKind* = enum
    ## Every way a layout tree can be structurally wrong.
    ##
    ## Enumerated rather than reported as message strings for the same reason
    ## `DebuggerSessionErrorKind` is: a caller branches on the kind, and a
    ## test asserts on it, without matching on prose.
    lpEmptyContainer = "EmptyContainer"
      ## A row, column or stack with no children. A renderer would draw a
      ## hole; nothing can ever appear in it.
    lpPaneWithChildren = "PaneWithChildren"
      ## A leaf carrying children — the flat-record hazard, made visible.
    lpContainerWithPaneField = "ContainerWithPaneField"
      ## A container whose `id` was set. Harmless to a renderer and
      ## a reliable sign the tree was built by mistake, so it is reported
      ## rather than tolerated.
    lpStackChildNotPane = "StackChildNotPane"
      ## A stack holding a container. Tabs hold panes; nesting a row inside a
      ## tab is the GoldenLayout generality this model does not have.
    lpActiveIndexOutOfRange = "ActiveIndexOutOfRange"
      ## A stack whose active tab does not exist.
    lpDuplicatePane = "DuplicatePane"
      ## The same pane placed twice. Two views over one ViewModel is not a
      ## thing this shell supports, and a duplicate is far more often a
      ## restore bug than an intention.
    lpNegativeWeight = "NegativeWeight"
      ## A share smaller than nothing.
    lpUnknownPane = "UnknownPane"
      ## A leaf whose id the caller's `PaneVocabulary` does not accept, or an
      ## empty id on a leaf. A slot whose id nothing can resolve is a blank
      ## region, so it is reported rather than tolerated; `apply` refuses a
      ## command that would bring such an id in, and the decoder refuses one
      ## in a saved layout (`ldeUnknownPane`, `ldeBadContributedPane`).

    # -- PLAT-4 / Layout-ViewModel §7. Everything above this line is about a
    # bare `LayoutNode` and is reported by `validate(LayoutNode)`. Everything
    # below needs the whole `Layout` — the tree AND its `docked` sibling list —
    # and is reported only by `validate(Layout)`. Keeping them in ONE enum is
    # Layout-ViewModel §2.3's instruction ("refusals reuse `LayoutProblemKind`
    # where the reason is structural and extend it where the reason is an
    # operation"), and it is what lets a caller branch on one kind rather than
    # on two.
    lpPaneBothPlacedAndDocked = "PaneBothPlacedAndDocked"
      ## A pane that is in the tree AND in `docked`. Docking means "not in the
      ## tree", so both at once makes `allPanes` ambiguous — the invariant
      ## §3.3 names.
    lpPaneNeitherPlacedNorDocked = "PaneNeitherPlacedNorDocked"
      ## A pane the shell says it owns that appears nowhere. Reported only
      ## when the caller passes the owned set to `validate`, because nothing
      ## in this module can know it otherwise — see that overload's note.
    lpSingleChildContainer = "SingleChildContainer"
      ## A row or column with exactly one child (§2.4 rule 1 not applied). A
      ## row holding a single column is a hole in the tree, not a layout.
      ##
      ## Stacks are deliberately exempt: a stack with one tab is an ordinary
      ## arrangement, and collapsing it would delete the tab strip a user is
      ## about to drop a second tab onto.
    lpDockOrderCollision = "DockOrderCollision"
      ## Two docked panes claiming the same `(edge, order)`. A strip whose
      ## order is ambiguous renders differently on two builds.
    lpEmptyRoot = "EmptyRoot"
      ## A layout with no panes at all. §2.4 rule 3: there is no valid layout
      ## with no panes, and a shell that reaches one has no way back through
      ## the UI.

    # -- Refusal-only kinds. `validate` never produces these; they exist so
    # that `apply` can say *why* it refused with the same vocabulary a
    # structural defect is reported in. `LayoutProblemSources` below records
    # which side of the line each kind falls on, and the model's own suite
    # asserts that partition rather than trusting this comment.
    lpPaneNotPlaced = "PaneNotPlaced"
      ## A command named a pane that is not in the tree.
    lpPaneNotDocked = "PaneNotDocked"
      ## `ahRestore` named a pane that is not in `docked`.
    lpTargetNotAStack = "TargetNotAStack"
      ## `lcMoveTab` named a destination whose enclosing node is not a stack.
    lpIndexOutOfRange = "IndexOutOfRange"
      ## `lcMoveTab` named an insertion index outside `0 .. len`.
    lpNoDivider = "NoDivider"
      ## A divider resize (`lcSetWeight` with `weightDivider`) named a side of
      ## a node that has no divider on it: the node is the root, a tab of a
      ## stack (tabs share one region), or the first/last child of its row or
      ## column on the side named. Also a `weightLevel` that climbs past the
      ## root, or is negative.
    lpSamePane = "SamePane"
      ## `lcSwapPanes` named one pane twice. Refused rather than `loNoOp`,
      ## which would hide the caller's mistake.
    lpNoContainer = "NoContainer"
      ## A command about the row or column (or stack) around a pane named a
      ## level that has none: the pane is the root, or the level climbs past
      ## it, or the pane is not a tab of a stack where one is needed.
    lpZoomedPaneNotPlaced = "ZoomedPaneNotPlaced"
      ## A layout zoomed on a pane that is not in the tree. `apply` clears the
      ## zoom in the same command that removes its pane, so only a document
      ## built or edited by hand can hold one.

  LayoutProblemSource* = enum
    ## Where a `LayoutProblemKind` can come from. A kind may have both
    ## sources — `lpDuplicatePane` is a defect when a saved tree contains one
    ## and a refusal when a command would create one — so this is used as a
    ## SET per kind (`problemSources`), never as a single answer.
    lpsStructural
      ## `validate` can report it about a tree or a layout that exists.
    lpsRefusal
      ## `apply` can produce it, about a command it declined to perform.

  LayoutProblem* = object
    ## One structural defect, with enough context to find it.
    kind*: LayoutProblemKind
    path*: string
      ## Slash-separated child indices from the root, e.g. `"0/2"`. The root
      ## itself is `""`.
    id*: Option[PaneId]
      ## Set when the problem is about a specific pane.

  LayoutEdge* = enum
    ## The four strips a pane can be auto-hidden to.
    leLeft = "left"
    leRight = "right"
    leTop = "top"
    leBottom = "bottom"

  DockedPane* = object
    ## An auto-hidden pane: one that is NOT in the tree, because that is what
    ## docking means (Layout-ViewModel §3.1).
    ##
    ## A SIBLING LIST RATHER THAN A FIFTH `LayoutNodeKind`, and the reason is
    ## the Yoga projection: `tui/app/layout/project.nim` asserts that the
    ## regions it produces are total and pairwise disjoint over the cell grid.
    ## A node that occupies no region would have to be special-cased in
    ## `visiblePanes`, `allPanes`, the projection and the partition check — four
    ## places, each of which is a chance to get it wrong. Keeping docked panes
    ## out of `LayoutNode` means the tree still describes PRECISELY the
    ## region-occupying panes and that projection is untouched by this
    ## milestone.
    id*: PaneId
      ## The docked pane.
    title*: string
    edge*: LayoutEdge
    order*: int
      ## Position within the strip. Unique per edge — `lpDockOrderCollision`.
    revealed*: bool
      ## Transiently shown as an overlay. **NOT PERSISTED** (§3.2): a restore
      ## that reopened four overlays would be a bug, and `toJson` omitting
      ## this field is what prevents it. It lives here for locality; it
      ## belongs to PLAT-5's transient state.
    open*: bool
      ## PLAT-49 part B (finding 9): DOCKED OPEN — the desktop's clicked
      ## strip tab (`auto_hide.showDockedPanel`): the pane is shown INLINE at
      ## its edge and TAKES SPACE, the arrangement projected into what is
      ## left (no overlay), while its label stays on its strip. Set by
      ## `cmdOpenDocked`, cleared by `cmdCloseDocked`; at most ONE docked pane
      ## is open at a time (the desktop's single `dockedPanel`). NOT PERSISTED,
      ## as the desktop does not persist `dockedVisible`.
    besideId*: Option[PaneId]
      ## PLAT-48: where the pane came FROM — the placed pane it sat beside when
      ## it was docked (`pinPlaceOf`, read before the dock took it out of the
      ## tree). `ahRestore` without an explicit anchor puts it back there
      ## while that pane is still placed, so "pin, then unpin" — in any
      ## front-end, across a restart — returns a pane to its own container
      ## instead of appending it to the root. Persisted (`"beside"`, or
      ## `"besideContributedPane"` for an id of the vocabulary's open
      ## namespace); `none` for a pane that was never placed or was docked
      ## alone in its container.
    weight*: float
      ## PLAT-48: the share the pane had in its container when it was docked,
      ## given back on restore (0 — the neutral share — when it had none).
      ## Persisted (`"weight"`) when positive.
    besideBefore*: bool
      ## PLAT-48: the pane goes back BEFORE `beside` rather than after it —
      ## true when `beside` was its NEXT sibling, i.e. the pane was the first
      ## of its container. Without it a pane pinned from the front of a stack
      ## came back behind the pane that had followed it (Call Trace | Agent
      ## Activity became Agent Activity | Call Trace). Persisted
      ## (`"besideBefore": true`) only when set.
    openShare*: int
      ## How much of the arrangement's extent on its axis the pane takes when
      ## it is shown OPEN, in percent; 0 means the default share the caller
      ## gives `openSharePercent`.
      ## THE DOCK'S SIZE IS THE MODEL'S, not a front-end's: the terminal's
      ## open band, the GPUI window's open band and the dock document's
      ## `size` are all derived from this one number (`openSharePercent`),
      ## so a size set in one front-end is the size the others draw, and it
      ## survives a restart. Set by `cmdSetDockShare`, persisted
      ## (`"openShare"`, schema version 12) only when set.

  ZoomMode* = enum
    ## How much of the window a zoomed region takes.
    zmOff = "off"
    zmRegion = "region"
      ## The zoomed region fills the TREE's area; the dock strips and an open
      ## docked pane stay.
    zmWindow = "window"
      ## The zoomed region fills the layout's whole area; the dock strips are
      ## hidden and an open docked pane is masked (not closed) for the zoom's
      ## duration.

  LayoutZoom* = object
    ## Zoom is PROJECTION state, not tree state: it names the region to draw
    ## alone (the region holding `pane`: its stack, or the bare pane) and
    ## changes no node, weight or docked entry, so leaving it is exact.
    mode*: ZoomMode
    pane*: PaneId

  Layout* = object
    ## The persisted unit: a tree, the panes docked beside it, its zoom, and
    ## a version.
    ##
    ## `LayoutNode` stays exactly as it was, which is the point — see
    ## `DockedPane`.
    tree*: LayoutNode
    docked*: seq[DockedPane]
    version*: int
    zoom*: LayoutZoom
      ## `mode == zmOff` when nothing is zoomed. Set only by `lcSetZoom`;
      ## cleared by any command that takes its pane out of the tree.

  PanePlacement* = enum
    ## Where a pane is, and the enumeration IS Layout-ViewModel §3A.2's
    ## floating-panel non-goal made structural.
    ##
    ## There are exactly three answers, and none of them is a coordinate. A
    ## floating panel would need a fourth — "somewhere, at (x, y), over the
    ## top" — and adding one is a visible change to an exhaustive `case` in
    ## every consumer rather than a field nobody notices. A placed pane owns a
    ## region of the split tree, and the projection's total-and-disjoint
    ## invariant is what makes that region real.
    plAbsent
    plPlaced
      ## In the tree. It has a path, and therefore a region.
    plDocked
      ## In `docked`. It has an edge and an order, and no region until it is
      ## revealed — at which point PLAT-5's transient state owns the overlay.

  LayoutCommandKind* = enum
    ## Layout-ViewModel §2.2. Every operation a front-end can perform on a
    ## layout, as a value that can be described, refused, logged and replayed
    ## without being performed.
    lcActivateTab = "activateTab"
    lcSetWeight = "setWeight"
    lcAddPane = "addPane"
    lcRemovePane = "removePane"
    lcMoveTab = "moveTab"
    lcSplit = "split"
    lcMergeIntoStack = "mergeIntoStack"
    lcSetAutoHide = "setAutoHide"
    lcRename = "rename"
    lcSetDockShare = "setDockShare"
      ## How much of its axis a DOCKED pane takes when shown open
      ## (`DockedPane.openShare`). A command of its own rather than an
      ## `lcSetAutoHide` direction: it changes no placement, and a pane need
      ## not be open for its size to be set.
    lcSwapPanes = "swapPanes"
      ## Two placed panes exchange positions; each position keeps its weight.
    lcSetAxis = "setAxis"
      ## The row or column around a pane becomes the other kind of container.
    lcStackRegion = "stackRegion"
      ## The row or column around a pane becomes one stack of its panes.
    lcUnstack = "unstack"
      ## A stack's tabs are spread into a row or column.
    lcSetZoom = "setZoom"
      ## Zoom on the region holding a pane, or leave zoom. Not an arrangement
      ## change: `LayoutHistory` does not log it.
    lcEqualize = "equalize"
      ## The children of a container (and, recursively, of its descendants)
      ## take equal shares.
    lcRotateSiblings = "rotateSiblings"
      ## The children of a container (or a stack's tabs) rotate one place.
    lcReverseSiblings = "reverseSiblings"
      ## The children of a container (or a stack's tabs) reverse their order.
    lcSequence = "sequence"
      ## Several commands applied in order as ONE: refused when any step is
      ## refused (and then nothing changes), a no-op when every step is.
      ## `LayoutHistory` logs it as one entry, which is how a gesture made of
      ## steps — a keyboard resize session — is undone in one go.

  SplitAxis* = enum
    ## Which container a split creates.
    saRow = "row"
    saColumn = "column"

  SplitSide* = enum
    ## Where the new sibling lands relative to the node being split.
    ssBefore = "before"
    ssAfter = "after"

  AutoHideDirection* = enum
    ## `lcSetAutoHide` carries a direction (§3.3).
    ahDock = "dock"
      ## Remove the pane from the tree (applying §2.4) and append a
      ## `DockedPane`.
    ahRestore = "restore"
      ## Remove it from `docked` and place it back with `lcAddPane`'s
      ## semantics.
    ahOpen = "open"
      ## PLAT-49 part B: keep it docked and show it OPEN — inline at its
      ## edge, taking space (`DockedPane.open`); any other open docked pane
      ## closes.
    ahClose = "close"
      ## PLAT-49 part B: back to collapsed — its label only.

  LayoutCommand* = object
    ## A variant object, unlike `LayoutNode`, and for the reason the module
    ## header gives: the thing that forced `LayoutNode` flat is that a
    ## collapsing stack must change its own discriminator in place. A command
    ## is constructed once and never mutated, so nothing here has to.
    case kind*: LayoutCommandKind
    of lcActivateTab:
      activateTarget*: PaneId
    of lcSetWeight:
      weightTarget*: PaneId
      weightValue*: float
      weightDivider*: Option[SplitSide]
        ## `none` — every caller before this field existed — sets the weight
        ## of `weightTarget`'s own leaf and nothing else, so the node's share
        ## moves against ALL its siblings, which keep their proportions to
        ## each other.
        ##
        ## `some(side)` is a DIVIDER DRAG: the node named by `weightTarget` and
        ## `weightLevel` takes `weightValue` as its (effective) weight, and the
        ## ONE sibling across the divider on `side` absorbs the difference, so
        ## the pair's sum — and therefore every other sibling's share — is
        ## unchanged. Layout-ViewModel §4.3 needs this because `commit` yields
        ## ONE command and a divider between two of three panes moves two
        ## weights; two `lcSetWeight`s would make the transient layer sequence
        ## layout changes, which §4.3 forbids. A flag rather than a new
        ## command kind, for `splitMovesPane`'s reason: the same operation.
      weightLevel*: int
        ## Divider drags only. How many levels ABOVE `weightTarget`'s leaf the
        ## resized node sits: `0` is the leaf, `1` its parent, and so on.
        ## Every node holds at least one pane, so every node — a stack, a
        ## row of stacks — is some pane's ancestor at some level; this is how
        ## a pane-named command reaches a divider between two containers
        ## without a path, which is a renderer's way of pointing.
    of lcAddPane:
      addedPane*: PaneId
      addedTitle*: string
      addedWeight*: float
      addedFromOutside*: bool
        ## The caller vouches for `addedPane` less than for its own panes: it
        ## came from outside the product (an extension's manifest). `apply`
        ## then requires the vocabulary's OPEN namespace to accept it, so an
        ## outside id spelled like one of the product's own panes is refused
        ## (`lpUnknownPane`) instead of becoming that pane.
      addAfter*: Option[PaneId]
        ## The pane whose parent container receives the new leaf, appended
        ## after it. `none` means "the root container". When the receiving
        ## container is a stack the new tab is selected, which is what
        ## today's `addPane` does.
    of lcRemovePane:
      removedPane*: PaneId
    of lcMoveTab:
      movedPane*: PaneId
        ## Placed in the tree, OR DOCKED on an auto-hide strip (PLAT-5's
        ## closing pass, 2026-09-27 — the same decision PLAT-4's took for
        ## `splitMovesPane`). A docked source leaves `docked` with its strip
        ## title and lands at `moveIndex`, any slot from `0` to `len`; before
        ## this, `ahRestore` was its only way back and it places AFTER an
        ## anchor, so a stack's first slot was unreachable in one command. A
        ## pane in both places is `lpPaneBothPlacedAndDocked`.
      moveBeside*: PaneId
        ## A pane in the DESTINATION stack. Named by pane rather than by path
        ## because a path is a renderer's way of pointing and this module has
        ## no renderer.
      moveIndex*: int
    of lcSplit:
      splitTarget*: PaneId
      splitNewPane*: PaneId
      splitNewFromOutside*: bool
        ## As `addedFromOutside`, for a NEW pane split in (never a moved one).
      splitNewTitle*: string
      splitAxis*: SplitAxis
      splitSide*: SplitSide
      splitMovesPane*: bool
      splitRoot*: bool
        ## PLAT-49 part B (finding 11): split the WHOLE LAYOUT rather than
        ## `splitTarget` — GoldenLayout's ground drop (`GroundItem.onDrop`, a
        ## drop on one of its 50 px side areas along the layout's outer
        ## edges): the dragged pane goes to that side of the root. When the
        ## root is already a row (column) and the split is on that axis, the
        ## pane joins it at that end and takes HALF of the end sibling's
        ## share; otherwise the root is wrapped in a new row (column), half
        ## and half. `splitTarget` is not read. Only with `splitMovesPane`.
        ## PLAT-5. When false — every PLAT-4 caller — `splitNewPane` must NOT
        ## be in the tree and a duplicate is `lpDuplicatePane`. When true it
        ## must ALREADY be, and the split MOVES it: detach (§2.4's collapse
        ## rules), then split the target with the pane that came out.
        ##
        ## THE FLAG EXISTS BECAUSE `commit` YIELDS ONE COMMAND. Dragging a tab
        ## onto the edge of another pane is the headline drop gesture, and
        ## expressing it as remove-then-add would make the transient layer a
        ## second place that sequences layout changes — exactly what
        ## Layout-ViewModel §4.3 forbids by saying commit produces a
        ## `LayoutCommand` and `apply` remains the only thing that changes a
        ## layout. The same shape as `mergeWholeRegion`: a flag on the command
        ## rather than a tenth command kind, because it is the same operation
        ## with a different source of the pane.
        ##
        ## **A DOCKED pane is a legal source too** (PLAT-4's closing pass,
        ## 2026-09-26). PLAT-5 recorded that "drag a pane out of its auto-hide
        ## strip and drop it on an edge" had no single-command spelling: the
        ## flag demanded a PLACED pane and a docked one was refused
        ## `lpPaneBothPlacedAndDocked`, so the gesture was two commands
        ## (restore, then split) and the transient layer may not sequence two.
        ## The decision is that "the pane comes from somewhere else in this
        ## layout" covers the strip as well as the tree: a docked source
        ## leaves `docked` (its strip title carried, as `ahRestore` carries
        ## it) and becomes the new sibling. Nothing is detached from the tree,
        ## so no collapse rule fires, and the outcome is never `loNoOp` — the
        ## tree always gains a pane.
    of lcMergeIntoStack:
      mergedPane*: PaneId
        ## Placed or DOCKED, as `movedPane` — a docked pane dropped onto a
        ## bare pane makes the same two-tab stack a placed one does.
      mergeBeside*: PaneId
      mergeWholeRegion*: bool
        ## The §8-decision-1 gesture: drag a whole SPLIT into a tab, rather
        ## than one pane. Kept expressible so it can be REFUSED by kind
        ## (`lpStackChildNotPane`) instead of silently doing something else —
        ## "keep the restriction, and refuse that gesture with a typed
        ## outcome, until a user asks".
    of lcSetAutoHide:
      autoHideDirection*: AutoHideDirection
      autoHidePane*: PaneId
      autoHideEdge*: LayoutEdge
      autoHideOrder*: int
        ## Negative means "append to the end of that edge's strip". An
        ## explicit index already taken is `lpDockOrderCollision`.
      autoHideTitle*: string
      autoHideRestoreBeside*: Option[PaneId]
    of lcRename:
      renameTarget*: PaneId
      renameTitle*: string
    of lcSetDockShare:
      dockSharePane*: PaneId
      dockSharePercent*: int
        ## Clamped into `MinDockSharePercent .. MaxDockSharePercent` by
        ## `apply`, as a divider drag's weight is clamped: a gesture past
        ## the bound stops at it rather than being refused mid-drag.
      dockShareDefault*: int
        ## The caller's default share (`cmdSetDockShare`), against which
        ## "already that size" is judged for a pane with no share of its own.
    of lcSwapPanes:
      swapA*, swapB*: PaneId
    of lcSetAxis:
      axisPane*: PaneId
      axisLevel*: int
        ## The container `axisLevel` levels above the pane's REGION (0 = the
        ## row or column that holds the pane, or its stack).
      axisValue*: SplitAxis
    of lcStackRegion:
      stackPane*: PaneId
      stackLevel*: int
        ## As `axisLevel`.
    of lcUnstack:
      unstackPane*: PaneId
        ## A tab of the stack to spread.
      unstackAxis*: SplitAxis
    of lcSetZoom:
      zoomPane*: PaneId
      zoomMode*: ZoomMode
        ## `zmOff` leaves zoom; `zoomPane` is then not read.
    of lcEqualize:
      equalizePane*: PaneId
      equalizeLevel*: int
        ## As `axisLevel`.
      equalizeRecursive*: bool
    of lcRotateSiblings, lcReverseSiblings:
      siblingsPane*: PaneId
      siblingsLevel*: int
        ## As `axisLevel`; `-1` names the stack the pane is a tab of.
      rotateForward*: bool
        ## `lcRotateSiblings` only: the last child becomes the first.
    of lcSequence:
      steps*: seq[LayoutCommand]

  LayoutOutcomeKind* = enum
    ## Layout-ViewModel §2.3.
    loApplied = "applied"
      ## The command produced a new layout.
    loNoOp = "noOp"
      ## Legal, but the layout is already in that state.
      ##
      ## DISTINCT FROM `loApplied` ON PURPOSE: a drag that lands a tab back
      ## where it started must not push an undo entry, and a caller that
      ## cannot tell the difference will push one. That is also why the new
      ## layout is reachable ONLY from the `loApplied` branch — a caller
      ## cannot read it without having branched.
    loRefused = "refused"
      ## Illegal; the layout is unchanged and `problem` says why.

  LayoutOutcome* = object
    case kind*: LayoutOutcomeKind
    of loApplied:
      layout*: Layout
    of loNoOp:
      discard
    of loRefused:
      problem*: LayoutProblem

  LayoutHistory* = object
    ## Undo/redo as a command log (§2.5): the layout the session started from,
    ## the commands applied to it, and how many of them are currently in
    ## effect.
    ##
    ## A replay of the prefix rather than a set of inverse commands, because
    ## an inverse-command scheme is a second thing to keep correct and this is
    ## not a performance-sensitive path — layouts are small and a user issues
    ## a handful of layout commands a minute.
    initial*: Layout
    log*: seq[LayoutCommand]
    cursor*: int
      ## How many entries of `log` are applied. `log.len` means "fully
      ## redone"; `0` means "back at `initial`".
    value*: Layout
      ## The layout at `cursor`. Cached so that reading it is not a replay;
      ## every mutation of `cursor` recomputes it from `initial`, so it can
      ## never disagree with the log.
    vocab*: PaneVocabulary
      ## The vocabulary every dispatched command is applied under.

  LayoutDecodeErrorKind* = enum
    ## Why a serialised layout could not be read back.
    ldeNotAnObject = "NotAnObject"
    ldeUnknownVersion = "UnknownVersion"
    ldeUnknownPane = "UnknownPane"
    ldeUnknownNodeKind = "UnknownNodeKind"
    ldeMissingField = "MissingField"
    ldeWrongFieldType = "WrongFieldType"
    ldeUnknownEdge = "UnknownEdge"
      ## A `docked` entry naming an edge this build does not have. The same
      ## rule `ldeUnknownPane` embodies, applied to the second persisted
      ## vocabulary: a decodable, reportable condition, never a silently
      ## dropped strip.
    ldeBadContributedPane = "BadContributedPane"
      ## A `contributedPane` key whose value the vocabulary's open namespace
      ## refuses. REFUSED rather than kept: an id the product's own grammar
      ## rejects cannot be attributed to anything a later session could
      ## resolve, so it is corruption, not a slot.
    ldePaneAndContributedPane = "PaneAndContributedPane"
      ## A leaf carrying BOTH keys. The two namespaces are disjoint, so a node
      ## claiming one of each is a document written by something that does not
      ## understand the format — read either way it would silently place a
      ## pane the author did not ask for.
    ldeDockedPanesUnsupported = "DockedPanesUnsupported"
      ## A caller asked for the TREE of a document that carries docked panes.
      ## A bare `LayoutNode` cannot represent them, so handing one back would
      ## silently drop the panes — the blank-slot failure §1.3 exists to
      ## prevent, one level up. `restoreLayoutDocument` returns the whole
      ## `Layout` and has no such problem.

  LayoutDecodeError* = object of CatchableError
    ## A typed decode failure. Restoring a layout saved by a different build
    ## is a normal event, not a crash, and the kind is what lets a shell fall
    ## back to its default layout for the right reason.
    kind*: LayoutDecodeErrorKind
    detail*: string

const
  LayoutShapeVersion* = 5
    ## The version of the TREE'S SHAPE this build writes and reads: which
    ## keys a document has and what they mean, never which panes it names.
    ## The panes are the caller's vocabulary, and a product versions that
    ## itself (CodeTracer's `codetracer_panes.LayoutSchemaVersion`), running
    ## its own migrations on the document before this module decodes it.
    ##
    ## A decoder that meets a shape it does not know raises
    ## `ldeUnknownVersion` rather than guessing. A bump requires a migration
    ## from the immediately preceding shape (`migrateShape`); there is no
    ## backward migration.
    ##
    ## ### Shape history
    ##
    ## | Shape | Change |
    ## |---|---|
    ## | 1 | `{version, layout}` — the bare tree. |
    ## | 2 | adds `docked: []`: the panes auto-hidden beside the tree. The
    ##       tree encoding is unchanged, so 1 → 2 only supplies the array. |
    ## | 3 | a `docked` entry may name an open-namespace pane under
    ##       `contributedPane`, and its neighbour under
    ##       `besideContributedPane`. Every shape-2 document is a shape-3 one. |
    ## | 4 | a `docked` entry may carry `openShare`, the percent of its axis
    ##       the pane takes when shown open. Every shape-3 document is a
    ##       shape-4 one. |
    ## | 5 | the document may carry `zoom: {mode, pane}` (or
    ##       `contributedPane`), the region drawn alone. Every shape-4
    ##       document is a shape-5 one, unzoomed. |

  FirstLayoutShapeVersion* = 1
    ## The oldest shape this build can read. Below it, or above
    ## `LayoutShapeVersion`, is `ldeUnknownVersion`.

  MinDockSharePercent* = 5
  MaxDockSharePercent* = 80
    ## The bounds `cmdSetDockShare` is clamped into. Below 5% an open pane
    ## shows no row of content in a terminal; above 80% the arrangement it
    ## is docked beside has nothing left to show.

# ---------------------------------------------------------------------------
# Pane identity
# ---------------------------------------------------------------------------

func paneId*(s: string): PaneId {.inline.} =
  ## The id spelled `s`. The core attaches no meaning to the spelling.
  PaneId(s)

func `==`*(a, b: PaneId): bool {.borrow.}
func `<`*(a, b: PaneId): bool {.borrow.}
func `$`*(p: PaneId): string {.borrow.}
func len*(p: PaneId): int {.borrow.}
func hash*(p: PaneId): Hash {.borrow.}

func isEmpty*(p: PaneId): bool {.inline.} =
  ## The id of no pane — what a container carries.
  p.len == 0

func initPaneVocabulary*(closed: openArray[PaneId];
                         openIdProblem: PaneIdProblemFn = nil): PaneVocabulary =
  ## A product's vocabulary: the ids it names itself, and (optionally) the
  ## check for ids third parties name.
  PaneVocabulary(closed: closed.toHashSet, openIdProblem: openIdProblem)

func anyPaneVocabulary*(): PaneVocabulary =
  ## Every non-empty id is acceptable and written under `pane`. For a caller
  ## with no catalogue of its own, and for the core's own internal use where
  ## a command only rearranges panes a layout already holds.
  PaneVocabulary(permissive: true)

func isClosed*(v: PaneVocabulary; id: PaneId): bool =
  ## `id` is one the product names itself (written under `pane`).
  if v.permissive: not id.isEmpty else: id in v.closed

func openProblem*(v: PaneVocabulary; id: PaneId): string =
  ## Why the OPEN namespace refuses `id`, or `""` when it accepts it. An id
  ## of the closed namespace is refused here: the two never overlap, so an
  ## outside id spelled like one of the product's own is not that pane.
  if id.isEmpty: return "an empty pane id"
  if v.permissive: return ""
  if id in v.closed: return "'" & $id & "' is one of the product's own panes"
  if v.openIdProblem.isNil: return "this vocabulary has no open namespace"
  v.openIdProblem($id)

func accepts*(v: PaneVocabulary; id: PaneId): bool =
  ## `id` names a pane this vocabulary knows, in either namespace.
  v.isClosed(id) or v.openProblem(id).len == 0

# ---------------------------------------------------------------------------
# Construction
# ---------------------------------------------------------------------------

proc leaf*(id: PaneId; title: string = ""; weight: float = 0.0): LayoutNode =
  ## A leaf showing `id`.
  LayoutNode(kind: lnPane, id: id, title: title, weight: weight)

proc row*(children: openArray[LayoutNode]; weight: float = 0.0): LayoutNode =
  ## A left-to-right container.
  ##
  ## `openArray` rather than `varargs`, so the children are always written as
  ## a bracketed list. With `varargs` a trailing `weight = 2.0` is ambiguous
  ## against the variadic list and Nim rejects the call — the same reason
  ## `stack` takes one.
  LayoutNode(kind: lnRow, weight: weight, children: @children)

proc column*(children: openArray[LayoutNode]; weight: float = 0.0): LayoutNode =
  ## A top-to-bottom container.
  LayoutNode(kind: lnColumn, weight: weight, children: @children)

proc stack*(children: openArray[LayoutNode]; activeIndex: int = 0;
            weight: float = 0.0): LayoutNode =
  ## A tabbed container. `activeIndex` is which tab is visible.
  LayoutNode(kind: lnStack, activeIndex: activeIndex, weight: weight,
             children: @children)

proc clone*(node: LayoutNode): LayoutNode =
  ## A deep copy. Two sessions must never share a node: activating a tab in
  ## one would move it in the other, which is precisely the bug
  ## `savedLayoutConfig` exists to avoid and achieves only because
  ## GoldenLayout hands back a fresh config each time.
  if node.isNil:
    return nil
  result = LayoutNode(
    kind: node.kind, id: node.id,
    title: node.title, weight: node.weight,
    activeIndex: node.activeIndex, children: @[])
  for c in node.children:
    result.children.add(clone(c))

# ---------------------------------------------------------------------------
# Queries
# ---------------------------------------------------------------------------

proc allPaneIds*(node: LayoutNode): seq[PaneId] =
  ## Every pane in the tree, depth-first, whether or not it is visible.
  result = @[]
  if node.isNil:
    return
  if node.kind == lnPane:
    result.add(node.id)
    return
  for c in node.children:
    result.add(allPaneIds(c))

proc paneCount*(node: LayoutNode): int =
  ## Every leaf. §2.4 rule 3 is about this count: there is no valid layout
  ## with no panes.
  if node.isNil: return 0
  if node.kind == lnPane: return 1
  for c in node.children:
    result += paneCount(c)

proc visiblePaneIds*(node: LayoutNode): seq[PaneId] =
  ## Every pane a user can currently see: the whole tree, minus the
  ## non-active members of every stack.
  ##
  ## This is the derivation a shell needs and `GoldenLayoutResolvedConfig`
  ## can only answer by asking the live layout object — which is to say, only
  ## when a renderer exists.
  result = @[]
  if node.isNil:
    return
  case node.kind
  of lnPane:
    result.add(node.id)
  of lnStack:
    if node.activeIndex >= 0 and node.activeIndex < node.children.len:
      result.add(visiblePaneIds(node.children[node.activeIndex]))
  of lnRow, lnColumn:
    for c in node.children:
      result.add(visiblePaneIds(c))

proc find*(node: LayoutNode; id: PaneId): LayoutNode =
  ## The leaf holding `id`, or nil.
  if node.isNil:
    return nil
  if node.kind == lnPane:
    return if node.id == id: node else: nil
  for c in node.children:
    let hit = find(c, id)
    if not hit.isNil:
      return hit
  nil

proc contains*(node: LayoutNode; id: PaneId): bool =
  ## Whether `id` is placed anywhere in the tree.
  not find(node, id).isNil

proc isVisible*(node: LayoutNode; id: PaneId): bool =
  ## Whether `id` is placed AND on the active side of every stack above it.
  if node.isNil:
    return false
  case node.kind
  of lnPane:
    node.id == id
  of lnStack:
    node.activeIndex >= 0 and node.activeIndex < node.children.len and
      isVisible(node.children[node.activeIndex], id)
  of lnRow, lnColumn:
    for c in node.children:
      if isVisible(c, id):
        return true
    false

proc equalTrees*(a, b: LayoutNode): bool =
  ## Structural equality over exactly the fields `toJson` writes.
  ##
  ## It exists so that "the command produced the layout it was already in" is
  ## answerable for the commands whose no-op case is not a single field
  ## comparison — `lcSplit` with `splitMovesPane`, where the pane is detached
  ## and re-attached and only the resulting SHAPE says whether anything moved.
  ## `apply` is the only caller, which is what keeps `loNoOp` a single
  ## authority rather than something a transient layer decides for itself.
  if a.isNil or b.isNil:
    return a.isNil and b.isNil
  if a.kind != b.kind or a.title != b.title or a.weight != b.weight:
    return false
  if a.kind == lnPane:
    return a.id == b.id
  if a.kind == lnStack and a.activeIndex != b.activeIndex:
    return false
  if a.children.len != b.children.len:
    return false
  for i in 0 ..< a.children.len:
    if not equalTrees(a.children[i], b.children[i]):
      return false
  true

# ---------------------------------------------------------------------------
# §2.4 — the collapse rules, stated once
#
# GoldenLayout's behaviour here is implicit and its edge cases are where its
# bugs live. These four rules are the model's answer, and there is exactly one
# implementation of them: `normaliseInPlace` below. Both front doors reach it —
# `apply` (on a copy, so it can refuse) and the legacy mutators (on the
# caller's own tree, so node identity survives for a caller holding a
# reference into it).
# ---------------------------------------------------------------------------

proc activate*(node: LayoutNode; id: PaneId): bool
  ## Forward-declared: `apply` selects a tab through the SAME routine
  ## `session_switch.nim` calls, rather than through a private copy of the
  ## index assignment. Two implementations of "make this tab visible" is one
  ## more than the number of behaviours the desktop and the terminal are
  ## allowed to have.

proc effectiveWeight*(n: LayoutNode): float =
  ## What a renderer would actually divide by. `layout_model` documents `0` as
  ## "equal share with the other zero-weighted siblings" and one is the
  ## neutral share, so that is what a zero means here — the same rule
  ## `tui/app/layout/project.nim`'s `weightShare` applies.
  if n.isNil or n.weight <= 0.0: 1.0 else: n.weight

proc renormalise(children: var seq[LayoutNode]; targetSum: float) =
  ## §2.4 rule 4: the surviving siblings' weights are rescaled so they still
  ## sum to what the whole child list summed to before the change.
  ##
  ## This is the rule most likely to be argued with, so what it does and does
  ## not promise is worth being exact about. It does NOT stop a survivor's
  ## share of ITS OWN container from growing — the space a removed neighbour
  ## held has to go somewhere, and the remaining siblings are where. What it
  ## keeps is the container's TOTAL, so that a weight read out of a saved
  ## layout still means the same fraction after an edit as before it, and so
  ## that a subsequent §2.4-rule-1 collapse hands the parent a node whose
  ## weight is still denominated in the parent's units.
  ##
  ## A container whose children are ALL implicit (every weight `0`) is left
  ## alone: `0` is a symbolic value, scaling it would materialise an
  ## arbitrary number into a persisted document, and equal shares of a
  ## smaller list are still equal shares.
  var allImplicit = true
  var have = 0.0
  for c in children:
    if c.weight > 0.0:
      allImplicit = false
    have += effectiveWeight(c)
  if allImplicit or have <= 0.0 or targetSum <= 0.0:
    return
  let factor = targetSum / have
  if abs(factor - 1.0) < 1e-12:
    return
  for c in children:
    c.weight = effectiveWeight(c) * factor

proc becomes(node: LayoutNode; other: LayoutNode) =
  ## Rewrite `node` IN PLACE so that it is structurally `other`.
  ##
  ## This is the operation the module header says forced `LayoutNode` to be a
  ## flat record rather than a variant object: a row that collapses to its
  ## only child has to change its own `kind`, and Nim forbids assigning a new
  ## discriminator. Every field is read into a local first, because `other` is
  ## routinely one of `node`'s own children and the assignment order would
  ## otherwise matter.
  let
    k = other.kind
    i = other.id
    t = other.title
    w = other.weight
    a = other.activeIndex
    c = other.children
  node.kind = k
  node.id = i
  node.title = t
  node.weight = w
  node.activeIndex = a
  node.children = c

proc normaliseInPlace*(node: LayoutNode): bool =
  ## Apply §2.4 rules 1, 2 and 4 bottom-up, in place. Returns `false` when the
  ## subtree has no panes left at all and the caller must drop it.
  ##
  ## Rule 3 — "a root that would become empty is refused, not emptied" — is
  ## deliberately NOT here: refusing needs a channel to refuse on, and only
  ## `apply` has one. This returns the fact and lets the caller decide.
  if node.isNil:
    return false
  if node.kind == lnPane:
    return true
  var kept: seq[LayoutNode] = @[]
  var totalBefore = 0.0
  for c in node.children:
    totalBefore += effectiveWeight(c)
    if normaliseInPlace(c):
      kept.add(c)
  if kept.len == 0:
    return false                                  # rule 2: emptied, drop me
  if kept.len != node.children.len and node.kind != lnStack:
    # Rule 4, on the same terms as `detachPane`'s: a stack is exempt because
    # its children are tabs sharing one region, so their weights divide
    # nothing. (Reachable only for a tree that already fails `validate` with
    # `lpStackChildNotPane` — a stack holding an emptied container — but the
    # two sites must agree or the rule depends on which door was used.)
    renormalise(kept, totalBefore)                # rule 4
  node.children = kept
  if node.kind == lnStack:
    # A stack with one tab is an ordinary arrangement, not a hole: rule 1 does
    # not apply to it. Collapsing it would delete the tab strip the user is
    # about to drop a second tab onto.
    if node.activeIndex < 0:
      node.activeIndex = 0
    if node.activeIndex >= kept.len:
      node.activeIndex = kept.len - 1
    return true
  if kept.len == 1:
    # Rule 1. The survivor takes the collapsed container's share, because that
    # share is what the PARENT knew about and the parent is not being changed.
    let inherited = node.weight
    node.becomes(kept[0])
    node.weight = inherited
  true

# ---------------------------------------------------------------------------
# Tree primitives the algebra is built out of
# ---------------------------------------------------------------------------

proc detachPane(node: LayoutNode; id: PaneId): bool =
  ## Remove the leaf holding `id`, WITHOUT collapsing anything. Separated
  ## from the collapse so that a command which removes and re-inserts in one
  ## step does not collapse a container it is about to refill.
  ##
  ## §2.4 RULE 4 IS APPLIED HERE rather than in `normaliseInPlace`, and it has
  ## to be: by the time the collapse runs, the child is already gone and the
  ## total it contributed is unrecoverable. This is the only point in the pass
  ## that can see both sides of the removal.
  ##
  ## A STACK IS EXEMPT. Its children are tabs sharing one region, so their
  ## weights divide nothing; rescaling them would materialise arbitrary
  ## numbers into a persisted document for no visible change.
  if node.isNil or node.kind == lnPane:
    return false
  var kept: seq[LayoutNode] = @[]
  var removed = false
  var totalBefore = 0.0
  for c in node.children:
    totalBefore += effectiveWeight(c)
    if c.kind == lnPane and c.id == id:
      removed = true
      continue
    if detachPane(c, id):
      removed = true
    kept.add(c)
  if removed:
    if kept.len != node.children.len and node.kind != lnStack:
      renormalise(kept, totalBefore)
    node.children = kept
  removed

proc parentOf*(root: LayoutNode; target: LayoutNode): LayoutNode =
  ## The node whose `children` contains `target`, or nil when `target` is the
  ## root or is not in the tree.
  if root.isNil or target.isNil or root.kind == lnPane:
    return nil
  for c in root.children:
    if c == target:
      return root
  for c in root.children:
    let hit = parentOf(c, target)
    if not hit.isNil:
      return hit
  nil

proc indexIn(parent: LayoutNode; child: LayoutNode): int =
  if parent.isNil:
    return -1
  for i, c in parent.children:
    if c == child:
      return i
  -1

proc pinPlaceOf*(layout: Layout; pane: PaneId):
    tuple[beside: Option[PaneId], before: bool] =
  ## PLAT-48: the pane `pane` should come back BESIDE when it is unpinned —
  ## read BEFORE the pin (`cmdDock`) takes it out of the tree, and handed to
  ## `cmdRestoreDocked(pane, beside)` on unpin, so "pin, then unpin" puts a
  ## pane back in the container it left (its stack, or its split) rather
  ## than appending it to the root, which is `ahRestore`'s answer without an
  ## anchor: the previous sibling leaf when there is one (the restore lands
  ## directly after it), else the next one; `none` when the pane is alone in
  ## its container or not placed. And on which side of it the pane sat:
  ## `before` is true when the anchor is the pane's NEXT sibling (the pane
  ## was first in its container), so the restore goes in front of it, where
  ## the pane was.
  let leaf = find(layout.tree, pane)
  let parent = parentOf(layout.tree, leaf)
  if leaf.isNil or parent.isNil:
    return (none(PaneId), false)
  let at = indexIn(parent, leaf)
  for i in countdown(at - 1, 0):
    let c = parent.children[i]
    if c.kind == lnPane:
      return (some(c.id), false)
  for i in at + 1 ..< parent.children.len:
    let c = parent.children[i]
    if c.kind == lnPane:
      return (some(c.id), true)
  (none(PaneId), false)

proc copyOf(n: LayoutNode): LayoutNode =
  ## A shallow structural copy: the same fields, the same child refs. Used
  ## when a node is about to be rewritten by `becomes` but its old contents
  ## have to survive as a child of the replacement.
  LayoutNode(kind: n.kind, id: n.id,
             title: n.title, weight: n.weight,
             activeIndex: n.activeIndex, children: n.children)

proc wrapRootAround(root: LayoutNode; leaf: LayoutNode; leafFirst: bool) =
  ## Turn a root that has nowhere to put a new pane into a row that has. The
  ## root keeps its own weight (it is the whole area's share of nothing) and
  ## both children get equal shares.
  let inner = copyOf(root)
  inner.weight = 0.0
  let kids = if leafFirst: @[leaf, inner] else: @[inner, leaf]
  root.becomes(LayoutNode(kind: lnRow, weight: root.weight, children: kids))

proc insertBeside(root: LayoutNode; anchor: Option[PaneId];
                  leaf: LayoutNode; before = false): bool =
  ## `lcAddPane`'s placement rule, shared by `ahRestore`.
  ##
  ## With an anchor: the new leaf joins the anchor's own container, directly
  ## after it — which is what makes "restore this docked pane next to where it
  ## came from" expressible without a second mechanism. Without one: the root
  ## container, which is today's `addPane`. A bare-pane root is wrapped in a
  ## row rather than refused, because "there is nowhere to put it" is not an
  ## answer a user can act on.
  if root.isNil or leaf.isNil:
    return false
  if anchor.isSome:
    let target = find(root, anchor.get)
    if target.isNil:
      return false
    let parent = parentOf(root, target)
    if parent.isNil:
      wrapRootAround(root, leaf, leafFirst = false)
      return true
    let at = indexIn(parent, target)
    # `before`: in FRONT of the anchor (the pane was its container's first,
    # `DockedPane.besideBefore`); otherwise directly after it.
    let into = if before: at else: at + 1
    parent.children.insert(leaf, into)
    if parent.kind == lnStack:
      parent.activeIndex = into
    return true
  if root.kind == lnPane:
    wrapRootAround(root, leaf, leafFirst = false)
    return true
  root.children.add(leaf)
  if root.kind == lnStack:
    root.activeIndex = root.children.len - 1
  true

# ---------------------------------------------------------------------------
# `Layout` — the persisted unit, and its queries
# ---------------------------------------------------------------------------

proc initLayout*(tree: LayoutNode; docked: seq[DockedPane] = @[]): Layout =
  ## A layout at THIS build's schema version. The version is never defaulted
  ## to zero by accident: an object initialised field-by-field would carry
  ## `version == 0`, which is not a version this build ever wrote.
  Layout(tree: tree, docked: docked, version: LayoutShapeVersion)

proc clone*(layout: Layout): Layout =
  ## A deep copy. `docked` is a `seq` of values so it copies itself; the tree
  ## is a `ref` and does not, which is the whole reason this exists.
  Layout(tree: layout.tree.clone(), docked: layout.docked,
         version: layout.version, zoom: layout.zoom)

proc dockedIndex*(layout: Layout; id: PaneId): int =
  ## Where `id` sits in `docked`, or -1.
  for i, d in layout.docked:
    if d.id == id:
      return i
  -1

proc placement*(layout: Layout; id: PaneId): PanePlacement =
  ## Where `id` is. Total, and three-valued — see `PanePlacement` for why the
  ## absence of a fourth answer is the floating-panel non-goal.
  let inTree = layout.tree.contains(id)
  let docked = layout.dockedIndex(id) >= 0
  if inTree and docked:
    # Both at once is `lpPaneBothPlacedAndDocked`, which `validate` reports.
    # This query answers with the placement that OCCUPIES A REGION, because a
    # caller asking "where is this" is usually about to draw it.
    plPlaced
  elif inTree: plPlaced
  elif docked: plDocked
  else: plAbsent

proc allPaneIds*(layout: Layout): seq[PaneId] =
  ## Every pane the layout knows about, placed ones first then docked ones.
  result = allPaneIds(layout.tree)
  for d in layout.docked:
    result.add(d.id)

proc visiblePaneIds*(layout: Layout): seq[PaneId] =
  ## Every pane a user can currently see. A docked pane is not visible even
  ## when `revealed`: an overlay is PLAT-5's transient state, and a query on
  ## the committed layout must not depend on it.
  visiblePaneIds(layout.tree)

proc dockedAt*(layout: Layout; edge: LayoutEdge): seq[DockedPane] =
  ## The strip on one edge, in `order`.
  result = @[]
  for d in layout.docked:
    if d.edge == edge:
      result.add(d)
  # Insertion sort: strips are at most a handful of entries and this keeps
  # the module free of a comparator import.
  for i in 1 ..< result.len:
    var j = i
    while j > 0 and result[j - 1].order > result[j].order:
      swap(result[j - 1], result[j])
      dec j

# ---------------------------------------------------------------------------
# §2.2 — the commands, as values
# ---------------------------------------------------------------------------

proc cmdActivateTab*(pane: PaneId): LayoutCommand =
  LayoutCommand(kind: lcActivateTab, activateTarget: pane)

proc cmdSetWeight*(pane: PaneId; weight: float): LayoutCommand =
  LayoutCommand(kind: lcSetWeight, weightTarget: pane, weightValue: weight,
                weightDivider: none(SplitSide), weightLevel: 0)

proc cmdSetDivider*(pane: PaneId; weight: float; side: SplitSide;
                    level = 0): LayoutCommand =
  ## `lcSetWeight` as a DIVIDER DRAG: the node `level` levels above `pane`'s
  ## leaf takes `weight`, and its sibling on `side` absorbs the difference.
  ## See `weightDivider`.
  LayoutCommand(kind: lcSetWeight, weightTarget: pane, weightValue: weight,
                weightDivider: some(side), weightLevel: level)

proc cmdAddPane*(pane: PaneId; title = ""; weight = 0.0;
                 after: Option[PaneId] = none(PaneId);
                 fromOutside = false): LayoutCommand =
  ## Place `pane`, after `after` in its container or at the root's end.
  ## `fromOutside`: see `addedFromOutside`.
  LayoutCommand(kind: lcAddPane, addedPane: pane, addedTitle: title,
                addedWeight: weight, addAfter: after,
                addedFromOutside: fromOutside)

proc cmdRemovePane*(pane: PaneId): LayoutCommand =
  LayoutCommand(kind: lcRemovePane, removedPane: pane)

proc cmdMoveTab*(pane: PaneId; beside: PaneId; index: int): LayoutCommand =
  LayoutCommand(kind: lcMoveTab, movedPane: pane, moveBeside: beside,
                moveIndex: index)

proc cmdSplit*(target: PaneId; newPane: PaneId; axis: SplitAxis;
               side: SplitSide = ssAfter; title = "";
               fromOutside = false): LayoutCommand =
  ## Split `target`'s region and place the NEW pane `newPane` on `side`.
  LayoutCommand(kind: lcSplit, splitTarget: target, splitNewPane: newPane,
                splitNewTitle: title, splitAxis: axis, splitSide: side,
                splitMovesPane: false, splitNewFromOutside: fromOutside)

proc cmdSplitMove*(target: PaneId; movedPane: PaneId; axis: SplitAxis;
                   side: SplitSide = ssAfter; title = ""): LayoutCommand =
  ## PLAT-5: split `target` with a pane ALREADY in the layout, moving it.
  LayoutCommand(kind: lcSplit, splitTarget: target, splitNewPane: movedPane,
                splitNewTitle: title, splitAxis: axis, splitSide: side,
                splitMovesPane: true)

proc cmdSplitRootMove*(movedPane: PaneId; axis: SplitAxis;
                       side: SplitSide = ssAfter; title = ""): LayoutCommand =
  ## PLAT-49 part B: move a pane to one side of the WHOLE layout.
  LayoutCommand(kind: lcSplit, splitTarget: movedPane, splitNewPane: movedPane,
                splitNewTitle: title, splitAxis: axis, splitSide: side,
                splitMovesPane: true, splitRoot: true)

proc cmdMergeIntoStack*(pane: PaneId; beside: PaneId;
                        wholeRegion = false): LayoutCommand =
  LayoutCommand(kind: lcMergeIntoStack, mergedPane: pane, mergeBeside: beside,
                mergeWholeRegion: wholeRegion)

proc cmdDock*(pane: PaneId; edge: LayoutEdge; order = -1;
              title = ""): LayoutCommand =
  LayoutCommand(kind: lcSetAutoHide, autoHideDirection: ahDock,
                autoHidePane: pane, autoHideEdge: edge, autoHideOrder: order,
                autoHideTitle: title, autoHideRestoreBeside: none(PaneId))

proc cmdRestoreDocked*(pane: PaneId;
                       beside: Option[PaneId] = none(PaneId)): LayoutCommand =
  ## Restore a docked pane. `beside` names the anchor; `none` puts it back
  ## where it came from while that pane is placed (`DockedPane.besideId`),
  ## else at the root's end.
  LayoutCommand(kind: lcSetAutoHide, autoHideDirection: ahRestore,
                autoHidePane: pane, autoHideEdge: leLeft, autoHideOrder: -1,
                autoHideTitle: "", autoHideRestoreBeside: beside)

proc cmdOpenDocked*(pane: PaneId): LayoutCommand =
  ## PLAT-49 part B: show a docked pane OPEN (inline, taking space).
  LayoutCommand(kind: lcSetAutoHide, autoHideDirection: ahOpen,
                autoHidePane: pane, autoHideEdge: leLeft, autoHideOrder: -1,
                autoHideTitle: "", autoHideRestoreBeside: none(PaneId))

proc cmdCloseDocked*(pane: PaneId): LayoutCommand =
  ## PLAT-49 part B: back to its label only.
  LayoutCommand(kind: lcSetAutoHide, autoHideDirection: ahClose,
                autoHidePane: pane, autoHideEdge: leLeft, autoHideOrder: -1,
                autoHideTitle: "", autoHideRestoreBeside: none(PaneId))

proc openDocked*(layout: Layout): Option[DockedPane] =
  ## The docked pane shown open, if any (at most one).
  for d in layout.docked:
    if d.open:
      return some(d)
  none(DockedPane)

proc cmdSetDockShare*(pane: PaneId; percent: int;
                      defaultShare: int): LayoutCommand =
  ## Size the docked `pane`'s open band to `percent` of its axis.
  ## `defaultShare` is the caller's default (what a pane with no share of its
  ## own takes): setting a pane to exactly that is a no-op, as it changes
  ## nothing a medium draws.
  LayoutCommand(kind: lcSetDockShare, dockSharePane: pane,
                dockSharePercent: percent, dockShareDefault: defaultShare)

func openSharePercent*(d: DockedPane; defaultShare: int): int =
  ## The share `d` takes when shown open: its own, or the caller's default.
  if d.openShare > 0: d.openShare else: defaultShare

proc cmdRename*(pane: PaneId; title: string): LayoutCommand =
  LayoutCommand(kind: lcRename, renameTarget: pane, renameTitle: title)

proc cmdSwapPanes*(a, b: PaneId): LayoutCommand =
  ## Exchange two placed panes' positions; each position keeps its weight,
  ## so the geometry is unchanged and only the occupants trade. Within one
  ## stack it swaps tab order.
  LayoutCommand(kind: lcSwapPanes, swapA: a, swapB: b)

proc cmdSetAxis*(pane: PaneId; axis: SplitAxis; level = 0): LayoutCommand =
  ## Make the container `level` levels above `pane`'s region a row
  ## (`saRow`) or a column (`saColumn`). Where that makes it the same kind as
  ## its parent, it is flattened into the parent (collapse rule 5: a row
  ## directly inside a row is a hole in the tree).
  LayoutCommand(kind: lcSetAxis, axisPane: pane, axisLevel: level,
                axisValue: axis)

proc cmdStackRegion*(pane: PaneId; level = 0): LayoutCommand =
  ## Turn the container `level` above `pane`'s region into one stack of all
  ## its panes, in reading order; `pane` is the active tab.
  LayoutCommand(kind: lcStackRegion, stackPane: pane, stackLevel: level)

proc cmdUnstack*(pane: PaneId; axis: SplitAxis): LayoutCommand =
  ## Spread the stack `pane` is a tab of into a row or column of equal
  ## shares, in tab order.
  LayoutCommand(kind: lcUnstack, unstackPane: pane, unstackAxis: axis)

proc cmdSetZoom*(pane: PaneId; mode: ZoomMode): LayoutCommand =
  ## Zoom on the region holding `pane` (`zmRegion` / `zmWindow`), or leave
  ## zoom (`zmOff`; `pane` is not read).
  LayoutCommand(kind: lcSetZoom, zoomPane: pane, zoomMode: mode)

proc cmdEqualize*(pane: PaneId; level = 0; recursive = false): LayoutCommand =
  ## Give the children of the container `level` above `pane`'s region equal
  ## shares (and, with `recursive`, every container below it too).
  LayoutCommand(kind: lcEqualize, equalizePane: pane, equalizeLevel: level,
                equalizeRecursive: recursive)

proc cmdRotateSiblings*(pane: PaneId; level = 0;
                        forward = true): LayoutCommand =
  ## Rotate the children of the container `level` above `pane`'s region one
  ## place (`level` -1: the tabs of `pane`'s stack). Forward moves the last
  ## child to the front. Weights travel with the children.
  LayoutCommand(kind: lcRotateSiblings, siblingsPane: pane,
                siblingsLevel: level, rotateForward: forward)

proc cmdReverseSiblings*(pane: PaneId; level = 0): LayoutCommand =
  ## Reverse the children of the container `level` above `pane`'s region
  ## (`level` -1: the tabs of `pane`'s stack).
  LayoutCommand(kind: lcReverseSiblings, siblingsPane: pane,
                siblingsLevel: level)

proc cmdSequence*(steps: openArray[LayoutCommand]): LayoutCommand =
  ## `steps` applied in order as one command (`lcSequence`).
  LayoutCommand(kind: lcSequence, steps: @steps)

proc subjectId*(cmd: LayoutCommand): PaneId =
  ## The pane a command is about (a sequence's: its first step's).
  case cmd.kind
  of lcActivateTab: cmd.activateTarget
  of lcSetWeight: cmd.weightTarget
  of lcAddPane: cmd.addedPane
  of lcRemovePane: cmd.removedPane
  of lcMoveTab: cmd.movedPane
  of lcSplit: cmd.splitNewPane
  of lcMergeIntoStack: cmd.mergedPane
  of lcSetAutoHide: cmd.autoHidePane
  of lcRename: cmd.renameTarget
  of lcSetDockShare: cmd.dockSharePane
  of lcSwapPanes: cmd.swapA
  of lcSetAxis: cmd.axisPane
  of lcStackRegion: cmd.stackPane
  of lcUnstack: cmd.unstackPane
  of lcSetZoom: cmd.zoomPane
  of lcEqualize: cmd.equalizePane
  of lcRotateSiblings, lcReverseSiblings: cmd.siblingsPane
  of lcSequence:
    if cmd.steps.len > 0: subjectId(cmd.steps[0]) else: PaneId("")

proc anchorId*(cmd: LayoutCommand): Option[PaneId] =
  ## The pane a command places relative to, when it has one.
  case cmd.kind
  of lcAddPane: cmd.addAfter
  of lcMoveTab: some(cmd.moveBeside)
  of lcSplit:
    if cmd.splitRoot: none(PaneId) else: some(cmd.splitTarget)
  of lcMergeIntoStack: some(cmd.mergeBeside)
  of lcSwapPanes: some(cmd.swapB)
  of lcSetAutoHide:
    if cmd.autoHideDirection == ahRestore: cmd.autoHideRestoreBeside
    else: none(PaneId)
  else: none(PaneId)

proc `$`*(cmd: LayoutCommand): string =
  ## One line per command, for logs and failure messages.
  let subject = $cmd.subjectId
  let anchor = cmd.anchorId
  let anchorText = if anchor.isSome: $anchor.get else: "root"
  case cmd.kind
  of lcActivateTab: "activateTab(" & subject & ")"
  of lcSetWeight:
    if cmd.weightDivider.isSome:
      "setDivider(" & subject & "^" & $cmd.weightLevel & ", " &
        $cmd.weightValue & ", " & $cmd.weightDivider.get & ")"
    else:
      "setWeight(" & subject & ", " & $cmd.weightValue & ")"
  of lcAddPane:
    "addPane(" & subject & ", after=" & anchorText & ")"
  of lcRemovePane: "removePane(" & subject & ")"
  of lcMoveTab:
    "moveTab(" & subject & " -> beside " & anchorText & " @" &
      $cmd.moveIndex & ")"
  of lcSplit:
    (if cmd.splitRoot:
       "splitRoot(" & subject & ", " & $cmd.splitAxis & ", " &
         $cmd.splitSide & ")"
     else:
       (if cmd.splitMovesPane: "splitMove(" else: "split(") &
         anchorText & ", " & subject & ", " &
         $cmd.splitAxis & ", " & $cmd.splitSide & ")")
  of lcMergeIntoStack:
    "mergeIntoStack(" & subject & " -> " & anchorText &
      (if cmd.mergeWholeRegion: ", wholeRegion" else: "") & ")"
  of lcSetAutoHide:
    case cmd.autoHideDirection
    of ahDock:
      "dock(" & subject & ", " & $cmd.autoHideEdge & ", order=" &
        $cmd.autoHideOrder & ")"
    of ahRestore:
      "restoreDocked(" & subject & ")"
    of ahOpen:
      "openDocked(" & subject & ")"
    of ahClose:
      "closeDocked(" & subject & ")"
  of lcRename: "rename(" & subject & ", '" & cmd.renameTitle & "')"
  of lcSetDockShare:
    "setDockShare(" & subject & ", " & $cmd.dockSharePercent & "%)"
  of lcSwapPanes: "swapPanes(" & subject & ", " & anchorText & ")"
  of lcSetAxis:
    "setAxis(" & subject & "^" & $cmd.axisLevel & ", " & $cmd.axisValue & ")"
  of lcStackRegion: "stackRegion(" & subject & "^" & $cmd.stackLevel & ")"
  of lcUnstack: "unstack(" & subject & ", " & $cmd.unstackAxis & ")"
  of lcSetZoom:
    if cmd.zoomMode == zmOff: "setZoom(off)"
    else: "setZoom(" & subject & ", " & $cmd.zoomMode & ")"
  of lcEqualize:
    "equalize(" & subject & "^" & $cmd.equalizeLevel &
      (if cmd.equalizeRecursive: ", recursive" else: "") & ")"
  of lcRotateSiblings:
    "rotateSiblings(" & subject & "^" & $cmd.siblingsLevel &
      (if cmd.rotateForward: ", forward" else: ", back") & ")"
  of lcReverseSiblings:
    "reverseSiblings(" & subject & "^" & $cmd.siblingsLevel & ")"
  of lcSequence:
    var parts: seq[string] = @[]
    for step in cmd.steps:
      parts.add $step
    "sequence(" & parts.join("; ") & ")"

# ---------------------------------------------------------------------------
# §2.3 — apply
# ---------------------------------------------------------------------------

proc leafNode(id: PaneId; title = ""; weight = 0.0): LayoutNode =
  ## `leaf`, under a name `apply`'s locals called `leaf` do not shadow.
  leaf(id, title, weight)

proc refusedFor(kind: LayoutProblemKind; id: PaneId): LayoutOutcome =
  LayoutOutcome(kind: loRefused,
                problem: LayoutProblem(kind: kind, path: "", id: some(id)))

proc refusedAnonymously(kind: LayoutProblemKind): LayoutOutcome =
  LayoutOutcome(kind: loRefused,
                problem: LayoutProblem(kind: kind, path: "", id: none(PaneId)))

proc noOp(): LayoutOutcome = LayoutOutcome(kind: loNoOp)

proc appliedTo(l: Layout): LayoutOutcome =
  LayoutOutcome(kind: loApplied, layout: l)

proc maxOrderAt(layout: Layout; edge: LayoutEdge): int =
  result = -1
  for d in layout.docked:
    if d.edge == edge and d.order > result:
      result = d.order

proc orderTaken(layout: Layout; edge: LayoutEdge; order: int;
                excluding: PaneId; hasExclusion: bool): bool =
  ## Whether `(edge, order)` is held by a docked pane other than `excluding`.
  for d in layout.docked:
    if hasExclusion and d.id == excluding:
      continue
    if d.edge == edge and d.order == order:
      return true
  false

proc regionNodeOf(tree: LayoutNode; id: PaneId): LayoutNode =
  ## The region holding `id`: its stack when it is a tab, else its leaf; nil
  ## when `id` is not placed.
  let leaf = find(tree, id)
  if leaf.isNil:
    return nil
  let parent = parentOf(tree, leaf)
  if not parent.isNil and parent.kind == lnStack: parent else: leaf

proc containerAt(tree: LayoutNode; id: PaneId; level: int): LayoutNode =
  ## The container `level` levels above `id`'s REGION (0 = the row or column
  ## holding the region), or nil.
  if level < 0:
    return nil
  var node = regionNodeOf(tree, id)
  if node.isNil:
    return nil
  var c = parentOf(tree, node)
  for _ in 0 ..< level:
    if c.isNil:
      return nil
    c = parentOf(tree, c)
  c

proc spliceSameAxis(parent: LayoutNode; at: int) =
  ## Collapse rule 5: `parent.children[at]` has `parent`'s own axis, so it is
  ## a hole in the tree; its children take its place, their weights scaled
  ## so that together they keep its share.
  let child = parent.children[at]
  var total = 0.0
  for g in child.children:
    total += effectiveWeight(g)
  let share = effectiveWeight(child)
  var kids: seq[LayoutNode] = @[]
  for g in child.children:
    g.weight = effectiveWeight(g) / total * share
    kids.add g
  parent.children = parent.children[0 ..< at] & kids &
                    parent.children[at + 1 .. ^1]

proc flattenAround(tree, node: LayoutNode) =
  ## Apply rule 5 where `node`'s kind just changed: into its parent when they
  ## now share an axis, and its same-axis children into it.
  if node.kind notin {lnRow, lnColumn}:
    return
  var i = 0
  while i < node.children.len:
    if node.children[i].kind == node.kind:
      let n = node.children[i].children.len
      spliceSameAxis(node, i)
      i += n
    else:
      inc i
  let parent = parentOf(tree, node)
  if not parent.isNil and parent.kind == node.kind:
    spliceSameAxis(parent, indexIn(parent, node))

proc equalizeNode(n: LayoutNode; recursive: bool) =
  ## Equal shares for `n`'s children (the container's total is kept), and
  ## below, with `recursive`. A value already equal is left as it is, so a
  ## second equalize is a no-op byte for byte.
  if n.kind in {lnRow, lnColumn} and n.children.len > 0:
    var total = 0.0
    for c in n.children:
      total += effectiveWeight(c)
    let mean = total / float(n.children.len)
    for c in n.children:
      if abs(effectiveWeight(c) - mean) > 1e-12 * total:
        c.weight = mean
  if recursive:
    for c in n.children:
      if c.kind in {lnRow, lnColumn}:
        equalizeNode(c, recursive)

proc siblingsTarget(tree: LayoutNode; id: PaneId; level: int): LayoutNode =
  ## The node whose children `lcRotateSiblings` / `lcReverseSiblings` move:
  ## `id`'s stack for level -1, else the row or column at `level`.
  if level == -1:
    let leaf = find(tree, id)
    let parent = parentOf(tree, leaf)
    if not parent.isNil and parent.kind == lnStack: parent else: nil
  else:
    let c = containerAt(tree, id, level)
    if not c.isNil and c.kind in {lnRow, lnColumn}: c else: nil

proc applyCommand(layout: Layout; cmd: LayoutCommand;
                  vocab: PaneVocabulary): LayoutOutcome =
  ## Layout-ViewModel §2.1. **Never mutates its argument.**
  ##
  ## It returns either a new layout (`loApplied`), the statement that the
  ## layout is already in that state (`loNoOp`), or a typed refusal
  ## (`loRefused`) — and the new layout is reachable only from the first, so
  ## a caller physically cannot log an undo entry for a no-op.
  ##
  ## Purity is what makes undo a command log rather than a second mechanism
  ## (§2.5), and it is what lets a drag preview a drop without committing it.
  if cmd.kind == lcSequence:
    # Each step on the previous step's result, with `apply`'s zoom rule after
    # each; the first refusal is the sequence's, and the caller's layout is
    # untouched (every step works on a copy).
    var acc = layout
    var changed = false
    for step in cmd.steps:
      var o = applyCommand(acc, step, vocab)
      case o.kind
      of loApplied:
        if o.layout.zoom.mode != zmOff and
            not o.layout.tree.contains(o.layout.zoom.pane):
          o.layout.zoom = LayoutZoom(mode: zmOff)
        acc = o.layout
        changed = true
      of loNoOp:
        discard
      of loRefused:
        return o
    return (if changed: appliedTo(acc) else: noOp())
  # A command that brings a NEW id into the layout is checked against the
  # caller's vocabulary first: a slot whose id nothing can resolve is a blank
  # region. An id from outside the product (`addedFromOutside`,
  # `splitNewFromOutside`) must be one of the vocabulary's open namespace, so
  # an outside id spelled like one of the product's own panes is refused
  # rather than becoming that pane. Commands that only rearrange panes the
  # layout already holds introduce nothing and are not checked.
  case cmd.kind
  of lcAddPane:
    let bad =
      if cmd.addedFromOutside: vocab.openProblem(cmd.addedPane).len > 0
      else: not vocab.accepts(cmd.addedPane)
    if bad:
      return refusedFor(lpUnknownPane, cmd.addedPane)
  of lcSplit:
    if not cmd.splitMovesPane:
      let bad =
        if cmd.splitNewFromOutside: vocab.openProblem(cmd.splitNewPane).len > 0
        else: not vocab.accepts(cmd.splitNewPane)
      if bad:
        return refusedFor(lpUnknownPane, cmd.splitNewPane)
  else:
    discard

  if layout.tree.isNil:
    return refusedAnonymously(lpEmptyRoot)

  var next = layout.clone()
  let tree = next.tree

  case cmd.kind

  of lcActivateTab:
    let target = cmd.subjectId
    if not tree.contains(target):
      return refusedFor(lpPaneNotPlaced, target)
    if tree.isVisible(target):
      return noOp()
    discard tree.activate(target)
    return appliedTo(next)

  of lcSetWeight:
    let target = cmd.subjectId
    if cmd.weightDivider.isSome:
      # A DIVIDER DRAG: two weights move, their sum does not, so every other
      # sibling keeps its share exactly. Compared and computed on EFFECTIVE
      # weights (a zero is "one neutral share"), because that is what a
      # renderer divides by and therefore what "did not move" means.
      let leaf = tree.find(target)
      if leaf.isNil:
        return refusedFor(lpPaneNotPlaced, target)
      if cmd.weightLevel < 0:
        return refusedFor(lpNoDivider, target)
      var node = leaf
      for _ in 0 ..< cmd.weightLevel:
        node = parentOf(tree, node)
        if node.isNil:
          return refusedFor(lpNoDivider, target)
      let parent = parentOf(tree, node)
      if parent.isNil or parent.kind == lnStack:
        return refusedFor(lpNoDivider, target)
      let at = indexIn(parent, node)
      let across = if cmd.weightDivider.get == ssBefore: at - 1 else: at + 1
      if at < 0 or across < 0 or across >= parent.children.len:
        return refusedFor(lpNoDivider, target)
      let sibling = parent.children[across]
      if cmd.weightValue <= 0.0:
        return refusedFor(lpNegativeWeight, target)
      let pair = effectiveWeight(node) + effectiveWeight(sibling)
      let rest = pair - cmd.weightValue
      if rest <= 0.0:
        # The neighbour would be squeezed to nothing or less: refused by the
        # same kind a negative weight is, because that is what it would be.
        return refusedFor(lpNegativeWeight, target)
      if effectiveWeight(node) == cmd.weightValue:
        return noOp()
      node.weight = cmd.weightValue
      sibling.weight = rest
      return appliedTo(next)
    if cmd.weightValue < 0.0:
      return refusedFor(lpNegativeWeight, target)
    let leaf = tree.find(target)
    if leaf.isNil:
      return refusedFor(lpPaneNotPlaced, target)
    if leaf.weight == cmd.weightValue:
      return noOp()
    leaf.weight = cmd.weightValue
    return appliedTo(next)

  of lcAddPane:
    if tree.contains(cmd.addedPane):
      return refusedFor(lpDuplicatePane, cmd.addedPane)
    if next.dockedIndex(cmd.addedPane) >= 0:
      # Placing a docked pane is `ahRestore`'s job; doing it here would make
      # the pane both placed and docked at once.
      return refusedFor(lpPaneBothPlacedAndDocked, cmd.addedPane)
    let anchor = cmd.anchorId
    if anchor.isSome and not tree.contains(anchor.get):
      return refusedFor(lpPaneNotPlaced, anchor.get)
    let fresh = leafNode(cmd.addedPane, cmd.addedTitle, cmd.addedWeight)
    if not insertBeside(tree, anchor, fresh):
      return refusedFor(lpPaneNotPlaced, cmd.addedPane)
    return appliedTo(next)

  of lcRemovePane:
    if not tree.contains(cmd.removedPane):
      return refusedFor(lpPaneNotPlaced, cmd.removedPane)
    if paneCount(tree) <= 1:
      # §2.4 rule 3: there is no valid layout with no panes.
      return refusedFor(lpEmptyRoot, cmd.removedPane)
    discard detachPane(tree, cmd.removedPane)
    if not normaliseInPlace(tree):
      return refusedFor(lpEmptyRoot, cmd.removedPane)
    return appliedTo(next)

  of lcMoveTab:
    let moving = cmd.subjectId
    let besideRef = cmd.anchorId.get
    let source = tree.find(moving)
    let dockedFrom = next.dockedIndex(moving)
    if dockedFrom >= 0 and not source.isNil:
      # §3.3 broken on the INPUT; which copy would move is not a question
      # this command can answer — `lcSplit`'s move arm refuses it the same way.
      return refusedFor(lpPaneBothPlacedAndDocked, moving)
    if source.isNil and dockedFrom < 0:
      return refusedFor(lpPaneNotPlaced, moving)
    let anchor = tree.find(besideRef)
    if anchor.isNil:
      return refusedFor(lpPaneNotPlaced, besideRef)
    let destination = parentOf(tree, anchor)
    if destination.isNil or destination.kind != lnStack:
      return refusedFor(lpTargetNotAStack, besideRef)
    if dockedFrom >= 0:
      # FROM AN AUTO-HIDE STRIP, at any index — including 0. The same
      # decision PLAT-4's closing pass took for `splitMovesPane`: "the pane
      # comes from somewhere else in this layout" covers the strip as well as
      # the tree. `ahRestore` can only place AFTER an anchor, so before this
      # a docked pane could not be dropped into a stack's first slot in one
      # command. Nothing leaves the tree, so no collapse rule fires and the
      # outcome is never `loNoOp`; the strip's title travels with the pane.
      if cmd.moveIndex < 0 or cmd.moveIndex > destination.children.len:
        return refusedFor(lpIndexOutOfRange, moving)
      let entry = next.docked[dockedFrom]
      next.docked.delete(dockedFrom)
      destination.children.insert(leafNode(entry.id, entry.title),
                                  cmd.moveIndex)
      destination.activeIndex = cmd.moveIndex
      return appliedTo(next)
    let sourceParent = parentOf(tree, source)
    let sameStack = sourceParent == destination
    let finalLen =
      if sameStack: destination.children.len
      else: destination.children.len + 1
    if cmd.moveIndex < 0 or cmd.moveIndex >= finalLen:
      return refusedFor(lpIndexOutOfRange, moving)
    if sameStack:
      let at = indexIn(destination, source)
      if at == cmd.moveIndex:
        # A drag that lands where it started. §2.3's whole reason for
        # `loNoOp` being distinct.
        return noOp()
      destination.children.delete(at)
      destination.children.insert(source, cmd.moveIndex)
      destination.activeIndex = cmd.moveIndex
      return appliedTo(next)
    # Different stacks. Detach first, then collapse — and then RE-FIND the
    # destination, because collapsing can rewrite a container in place and
    # the ref taken above may no longer be in the tree. The anchor pane is
    # unique, so finding its parent again is exact.
    let moved = copyOf(source)
    discard detachPane(tree, moving)
    if not normaliseInPlace(tree):
      return refusedFor(lpEmptyRoot, moving)
    let anchorAgain = tree.find(besideRef)
    if anchorAgain.isNil:
      return refusedFor(lpPaneNotPlaced, besideRef)
    let destAgain = parentOf(tree, anchorAgain)
    if destAgain.isNil or destAgain.kind != lnStack:
      return refusedFor(lpTargetNotAStack, besideRef)
    let at = min(cmd.moveIndex, destAgain.children.len)
    destAgain.children.insert(moved, at)
    destAgain.activeIndex = at
    return appliedTo(next)

  of lcSplit:
    var movedTitle = cmd.splitNewTitle
    let newRef = cmd.subjectId
    let targetRef = cmd.splitTarget
    if cmd.splitMovesPane:
      # PLAT-5's drop gesture: the pane is already placed and the split MOVES
      # it. Every guard here is the mirror of the branch below — "must not be
      # in the tree" becomes "must be", and the detach brings §2.4's collapse
      # rules with it exactly as `lcMoveTab`'s cross-stack path does.
      if newRef == targetRef and not cmd.splitRoot:
        return refusedFor(lpDuplicatePane, newRef)
      let dockedAt = next.dockedIndex(newRef)
      let moving = tree.find(newRef)
      if dockedAt >= 0 and not moving.isNil:
        # Both at once is §3.3's invariant broken on the INPUT; which copy
        # would move is not a question this command can answer.
        return refusedFor(lpPaneBothPlacedAndDocked, newRef)
      if dockedAt < 0 and moving.isNil:
        return refusedFor(lpPaneNotPlaced, newRef)
      if not cmd.splitRoot and tree.find(targetRef).isNil:
        return refusedFor(lpPaneNotPlaced, targetRef)
      if dockedAt >= 0:
        # From the auto-hide strip: leave `docked`, keep the strip's title.
        # The tree loses nothing, so there is nothing to collapse.
        if movedTitle.len == 0:
          movedTitle = next.docked[dockedAt].title
        next.docked.delete(dockedAt)
      else:
        if movedTitle.len == 0:
          movedTitle = moving.title
        discard detachPane(tree, newRef)
        if not normaliseInPlace(tree):
          return refusedFor(lpEmptyRoot, newRef)
    else:
      if tree.contains(newRef):
        return refusedFor(lpDuplicatePane, newRef)
      if next.dockedIndex(newRef) >= 0:
        return refusedFor(lpPaneBothPlacedAndDocked, newRef)
    if cmd.splitRoot:
      # GOLDENLAYOUT'S GROUND DROP (`GroundItem.onDrop`), on the tree as it
      # is after the detach.
      if not cmd.splitMovesPane:
        return refusedFor(lpPaneNotPlaced, newRef)
      if not tree.find(newRef).isNil:
        # The pane was the whole tree: nothing is left to split beside it
        # (the only pane of a layout can be dragged nowhere).
        return refusedFor(lpEmptyRoot, newRef)
      let containerKind = if cmd.splitAxis == saRow: lnRow else: lnColumn
      let fresh = leafNode(newRef, movedTitle, 0.0)
      if tree.kind == containerKind and tree.children.len > 0:
        # The root already runs along that axis: join it at that end; the
        # end sibling gives the newcomer half of its share.
        let at = if cmd.splitSide == ssBefore: 0 else: tree.children.len
        let sibling = tree.children[if at == 0: 0 else: tree.children.high]
        let half = effectiveWeight(sibling) * 0.5
        sibling.weight = half
        fresh.weight = half
        tree.children.insert(fresh, at)
      else:
        let inner = copyOf(tree)
        let share = tree.weight
        inner.weight = 0.0
        let kids =
          if cmd.splitSide == ssBefore: @[fresh, inner] else: @[inner, fresh]
        tree.becomes(LayoutNode(kind: containerKind, weight: share,
                                children: kids))
      if equalTrees(tree, layout.tree):
        return noOp()
      return appliedTo(next)
    # RE-FOUND AFTER THE DETACH, for `lcMoveTab`'s reason: collapsing can
    # rewrite a container in place, so a ref taken before it may no longer be
    # in the tree. The target pane is unique, so finding it again is exact.
    let leaf = tree.find(targetRef)
    if leaf.isNil:
      return refusedFor(lpPaneNotPlaced, targetRef)
    # Splitting a TABBED pane splits the whole stack, not the tab: a user who
    # drags a new pane to the right of a tabbed region expects the region to
    # move, and a stack nested inside a row inside a stack is not a shape this
    # model has (`lpStackChildNotPane`).
    var replaced = leaf
    let leafParent = parentOf(tree, leaf)
    if not leafParent.isNil and leafParent.kind == lnStack:
      replaced = leafParent
    let share = replaced.weight
    let inner = copyOf(replaced)
    let fresh = leafNode(newRef, movedTitle, share)
    let kids =
      if cmd.splitSide == ssBefore: @[fresh, inner] else: @[inner, fresh]
    let containerKind = if cmd.splitAxis == saRow: lnRow else: lnColumn
    replaced.becomes(LayoutNode(kind: containerKind, weight: share,
                                children: kids))
    if cmd.splitMovesPane and equalTrees(tree, layout.tree):
      # A drag that ended where it began. §2.3's `loNoOp`, decided HERE —
      # `apply` is the one authority on "nothing happened", so PLAT-5's
      # `commit` can define its `none` as "`apply` did not say `loApplied`"
      # rather than forming a second opinion.
      return noOp()
    return appliedTo(next)

  of lcMergeIntoStack:
    let merging = cmd.subjectId
    let besideRef = cmd.anchorId.get
    if merging == besideRef:
      return refusedFor(lpDuplicatePane, merging)
    let source = tree.find(merging)
    let mergedFrom = next.dockedIndex(merging)
    if mergedFrom >= 0 and not source.isNil:
      return refusedFor(lpPaneBothPlacedAndDocked, merging)
    if source.isNil and mergedFrom < 0:
      return refusedFor(lpPaneNotPlaced, merging)
    if tree.find(besideRef).isNil:
      return refusedFor(lpPaneNotPlaced, besideRef)
    if cmd.mergeWholeRegion:
      # Open decision 1 of §8, answered: stacks hold only panes, and dragging
      # a whole SPLIT into a tab is refused BY KIND rather than silently
      # reinterpreted as dragging the one pane under the cursor. The
      # restriction stays until a user asks for it to be lifted, and this is
      # the typed outcome that says so.
      return refusedFor(lpStackChildNotPane, merging)
    var moved: LayoutNode
    if mergedFrom >= 0:
      # From an auto-hide strip — `lcMoveTab`'s docked arm, for a bare-pane
      # anchor: nothing leaves the tree, so there is nothing to collapse and
      # the outcome is never `loNoOp`.
      let entry = next.docked[mergedFrom]
      next.docked.delete(mergedFrom)
      moved = leafNode(entry.id, entry.title)
    else:
      let sourceParent = parentOf(tree, source)
      let anchorParent = parentOf(tree, tree.find(besideRef))
      if not anchorParent.isNil and anchorParent.kind == lnStack and
         sourceParent == anchorParent:
        return noOp()
      moved = copyOf(source)
      discard detachPane(tree, merging)
      if not normaliseInPlace(tree):
        return refusedFor(lpEmptyRoot, merging)
    let anchorAgain = tree.find(besideRef)
    if anchorAgain.isNil:
      return refusedFor(lpPaneNotPlaced, besideRef)
    let destAgain = parentOf(tree, anchorAgain)
    if not destAgain.isNil and destAgain.kind == lnStack:
      let at = indexIn(destAgain, anchorAgain)
      destAgain.children.insert(moved, at + 1)
      destAgain.activeIndex = at + 1
      return appliedTo(next)
    # The anchor is a bare pane: it becomes a two-tab stack holding itself
    # and the newcomer. This is "drop a tab onto a pane", which is the same
    # gesture as "drop a tab onto a stack" from the user's side.
    let existing = copyOf(anchorAgain)
    let share = anchorAgain.weight
    existing.weight = 0.0
    moved.weight = 0.0
    anchorAgain.becomes(LayoutNode(kind: lnStack, weight: share,
                                   activeIndex: 1,
                                   children: @[existing, moved]))
    return appliedTo(next)

  of lcSetAutoHide:
    let hiding = cmd.subjectId
    case cmd.autoHideDirection
    of ahDock:
      let already = next.dockedIndex(hiding)
      if already >= 0:
        let d = next.docked[already]
        # A negative order means "the end of that edge's strip" (`cmdDock`).
        # On the SAME edge that is where the pane already is; moving to
        # ANOTHER edge it is after that edge's last entry — keeping the old
        # order there collided with whatever sat at it (PLAT-48 found it: the
        # shared default docks the footer at bottom orders 0–3, so a pane
        # redocked from the left strip to the bottom was refused).
        let wanted =
          if cmd.autoHideOrder >= 0: cmd.autoHideOrder
          elif d.edge == cmd.autoHideEdge: d.order
          else: maxOrderAt(next, cmd.autoHideEdge) + 1
        if d.edge == cmd.autoHideEdge and d.order == wanted:
          return noOp()
        if orderTaken(next, cmd.autoHideEdge, wanted, hiding, true):
          return refusedFor(lpDockOrderCollision, hiding)
        next.docked[already].edge = cmd.autoHideEdge
        next.docked[already].order = wanted
        return appliedTo(next)
      let leaf = tree.find(hiding)
      if leaf.isNil:
        return refusedFor(lpPaneNotPlaced, hiding)
      if paneCount(tree) <= 1:
        # Docking the last placed pane would empty the root — §2.4 rule 3
        # again, reached from the other direction. Counted over BOTH
        # namespaces, as `lcRemovePane` counts: a tree that keeps an
        # extension's pane is not empty.
        return refusedFor(lpEmptyRoot, hiding)
      let order =
        if cmd.autoHideOrder < 0: maxOrderAt(next, cmd.autoHideEdge) + 1
        else: cmd.autoHideOrder
      if orderTaken(next, cmd.autoHideEdge, order, hiding, false):
        return refusedFor(lpDockOrderCollision, hiding)
      let title =
        if cmd.autoHideTitle.len > 0: cmd.autoHideTitle else: leaf.title
      # Where it came from, read before it leaves (PLAT-48) — in whichever
      # namespace that neighbour is.
      let (beside, besideBefore) = Layout(tree: tree).pinPlaceOf(hiding)
      let weight = leaf.weight
      discard detachPane(tree, hiding)
      if not normaliseInPlace(tree):
        return refusedFor(lpEmptyRoot, hiding)
      next.docked.add(DockedPane(id: hiding, title: title,
                                 edge: cmd.autoHideEdge, order: order,
                                 revealed: false, besideId: beside,
                                 besideBefore: besideBefore,
                                 weight: weight))
      return appliedTo(next)
    of ahRestore:
      let at = next.dockedIndex(hiding)
      if at < 0:
        return refusedFor(lpPaneNotDocked, hiding)
      if tree.contains(hiding):
        return refusedFor(lpPaneBothPlacedAndDocked, hiding)
      let named = cmd.anchorId
      if named.isSome and not tree.contains(named.get):
        return refusedFor(lpPaneNotPlaced, named.get)
      let entry = next.docked[at]
      let leaf = leafNode(entry.id, entry.title)
      leaf.weight = entry.weight
      # No anchor named: back beside the pane it was docked from, while that
      # pane is placed (PLAT-48); otherwise `lcAddPane`'s root placement.
      let cameFrom = entry.besideId
      let remembered = named.isNone and cameFrom.isSome and
                       tree.contains(cameFrom.get)
      let anchor =
        if named.isSome: named
        elif remembered: cameFrom
        else: none(PaneId)
      if not insertBeside(tree, anchor, leaf,
                          before = remembered and entry.besideBefore):
        return refusedFor(lpPaneNotPlaced, hiding)
      next.docked.delete(at)
      return appliedTo(next)
    of ahOpen, ahClose:
      # PLAT-49 part B: OPEN (docked inline, taking space) or CLOSED. The
      # pane stays docked — its label stays on the strip — so nothing moves
      # in the tree; the binding projects the tree into what the open pane
      # leaves.
      let at = next.dockedIndex(hiding)
      if at < 0:
        return refusedFor(lpPaneNotDocked, hiding)
      let opening = cmd.autoHideDirection == ahOpen
      var changed = false
      for i in 0 ..< next.docked.len:
        # Opening one closes every other (one docked pane open at a time);
        # closing touches only the pane named.
        let want = if opening: i == at
                   elif i == at: false
                   else: next.docked[i].open
        if next.docked[i].open != want:
          next.docked[i].open = want
          changed = true
      if not changed:
        return noOp()
      return appliedTo(next)

  of lcRename:
    let renaming = cmd.subjectId
    let leaf = tree.find(renaming)
    if not leaf.isNil:
      if leaf.title == cmd.renameTitle:
        return noOp()
      leaf.title = cmd.renameTitle
      return appliedTo(next)
    let at = next.dockedIndex(renaming)
    if at < 0:
      # Neither in the tree nor in `docked`: there is nothing to rename, and
      # saying so by kind is the difference between a reportable condition
      # and a rename that quietly did nothing.
      return refusedFor(lpPaneNeitherPlacedNorDocked, renaming)
    if next.docked[at].title == cmd.renameTitle:
      return noOp()
    next.docked[at].title = cmd.renameTitle
    return appliedTo(next)

  of lcSetDockShare:
    let sizing = cmd.subjectId
    let at = next.dockedIndex(sizing)
    if at < 0:
      return refusedFor(lpPaneNotDocked, sizing)
    let share = clamp(cmd.dockSharePercent, MinDockSharePercent,
                      MaxDockSharePercent)
    if next.docked[at].openSharePercent(cmd.dockShareDefault) == share:
      return noOp()
    next.docked[at].openShare = share
    return appliedTo(next)

  of lcSwapPanes:
    let (a, b) = (cmd.swapA, cmd.swapB)
    if a == b:
      return refusedFor(lpSamePane, a)
    let la = tree.find(a)
    if la.isNil:
      return refusedFor(lpPaneNotPlaced, a)
    let lb = tree.find(b)
    if lb.isNil:
      return refusedFor(lpPaneNotPlaced, b)
    # The positions keep their weights; only the occupants (and the titles
    # they carry) trade.
    swap(la.id, lb.id)
    swap(la.title, lb.title)
    return appliedTo(next)

  of lcSetAxis:
    let pane = cmd.axisPane
    if not tree.contains(pane):
      return refusedFor(lpPaneNotPlaced, pane)
    let c = containerAt(tree, pane, cmd.axisLevel)
    if c.isNil or c.kind notin {lnRow, lnColumn}:
      return refusedFor(lpNoContainer, pane)
    let want = if cmd.axisValue == saRow: lnRow else: lnColumn
    if c.kind == want:
      return noOp()
    c.kind = want
    flattenAround(tree, c)
    return appliedTo(next)

  of lcStackRegion:
    let pane = cmd.stackPane
    if not tree.contains(pane):
      return refusedFor(lpPaneNotPlaced, pane)
    let c = containerAt(tree, pane, cmd.stackLevel)
    if c.isNil or c.kind notin {lnRow, lnColumn}:
      return refusedFor(lpNoContainer, pane)
    # Reading order; a stack's tabs in tab order. A nested row or column
    # would have to become a tab, which a stack cannot hold (stacks hold
    # panes only), so it is refused by kind rather than reinterpreted.
    var tabs: seq[LayoutNode] = @[]
    for child in c.children:
      case child.kind
      of lnPane:
        tabs.add child
      of lnStack:
        for t in child.children:
          tabs.add t
      of lnRow, lnColumn:
        return refusedFor(lpStackChildNotPane, pane)
    var active = 0
    for i, t in tabs:
      t.weight = 0.0
      if t.id == pane:
        active = i
    c.becomes(LayoutNode(kind: lnStack, weight: c.weight, activeIndex: active,
                         children: tabs))
    return appliedTo(next)

  of lcUnstack:
    let pane = cmd.unstackPane
    let leaf = tree.find(pane)
    if leaf.isNil:
      return refusedFor(lpPaneNotPlaced, pane)
    let stackNode = parentOf(tree, leaf)
    if stackNode.isNil or stackNode.kind != lnStack:
      return refusedFor(lpNoContainer, pane)
    if stackNode.children.len <= 1:
      return noOp()
    for t in stackNode.children:
      t.weight = 0.0
    let kind = if cmd.unstackAxis == saRow: lnRow else: lnColumn
    stackNode.becomes(LayoutNode(kind: kind, weight: stackNode.weight,
                                 children: stackNode.children))
    flattenAround(tree, stackNode)
    return appliedTo(next)

  of lcSetZoom:
    if cmd.zoomMode == zmOff:
      if next.zoom.mode == zmOff:
        return noOp()
      next.zoom = LayoutZoom(mode: zmOff)
      return appliedTo(next)
    let pane = cmd.zoomPane
    if not tree.contains(pane):
      # Only a placed pane zooms: a docked pane's "show it large" is its
      # reveal.
      return refusedFor(lpPaneNotPlaced, pane)
    if next.zoom.mode == cmd.zoomMode and next.zoom.pane == pane:
      return noOp()
    next.zoom = LayoutZoom(mode: cmd.zoomMode, pane: pane)
    return appliedTo(next)

  of lcEqualize:
    let pane = cmd.equalizePane
    if not tree.contains(pane):
      return refusedFor(lpPaneNotPlaced, pane)
    let c = containerAt(tree, pane, cmd.equalizeLevel)
    if c.isNil or c.kind notin {lnRow, lnColumn}:
      return refusedFor(lpNoContainer, pane)
    equalizeNode(c, cmd.equalizeRecursive)
    if equalTrees(tree, layout.tree):
      return noOp()
    return appliedTo(next)

  of lcRotateSiblings, lcReverseSiblings:
    let pane = cmd.siblingsPane
    if not tree.contains(pane):
      return refusedFor(lpPaneNotPlaced, pane)
    let t = siblingsTarget(tree, pane, cmd.siblingsLevel)
    if t.isNil:
      return refusedFor(lpNoContainer, pane)
    if t.children.len < 2:
      return noOp()
    let active =
      if t.kind == lnStack: t.children[t.activeIndex] else: nil
    if cmd.kind == lcReverseSiblings:
      var reversed: seq[LayoutNode] = @[]
      for i in countdown(t.children.high, 0):
        reversed.add t.children[i]
      t.children = reversed
    elif cmd.rotateForward:
      let last = t.children.pop()
      t.children.insert(last, 0)
    else:
      let first = t.children[0]
      t.children.delete(0)
      t.children.add first
    if not active.isNil:
      # The tab the user was looking at stays the visible one.
      t.activeIndex = indexIn(t, active)
    return appliedTo(next)

  of lcSequence:
    # Handled before the case: a sequence is its steps, each one `apply`.
    return noOp()

proc apply*(layout: Layout; cmd: LayoutCommand;
            vocab: PaneVocabulary): LayoutOutcome =
  ## Apply `cmd` (`applyCommand`, above), then keep the zoom honest: a
  ## command that took the zoomed pane out of the tree — remove, dock, move
  ## to another window — clears the zoom in the same outcome, so no layout
  ## ever names an absent zoomed pane. Every other command keeps the zoom
  ## and changes the arrangement underneath it.
  result = applyCommand(layout, cmd, vocab)
  if result.kind == loApplied and result.layout.zoom.mode != zmOff and
      not result.layout.tree.contains(result.layout.zoom.pane):
    result.layout.zoom = LayoutZoom(mode: zmOff)

proc apply*(node: LayoutNode; cmd: LayoutCommand;
            vocab: PaneVocabulary): LayoutOutcome =
  ## `apply` over a bare tree with no docked panes.
  apply(initLayout(node), cmd, vocab)

proc zoomedRegion*(layout: Layout): LayoutNode =
  ## The node a front end draws alone while the layout is zoomed — the stack
  ## holding the zoomed pane, or its bare leaf — or nil when nothing is
  ## zoomed. The tree is not changed: leaving zoom is exact.
  if layout.zoom.mode == zmOff: nil
  else: regionNodeOf(layout.tree, layout.zoom.pane)

func showsDocks*(layout: Layout): bool =
  ## Whether the dock strips (and an open docked pane) are drawn: always,
  ## except under `zmWindow`.
  layout.zoom.mode != zmWindow

proc shownLayout*(layout: Layout): Layout =
  ## The layout a front end DRAWS for `layout`: itself when nothing is
  ## zoomed; while zoomed, the zoomed region alone as the whole tree (with
  ## the full share), the docked panes kept except under `zmWindow`, which
  ## hides them. `layout` is not changed, so leaving the zoom is exact. A
  ## zoom naming a pane the tree does not hold shows the layout unzoomed.
  result = layout
  let region = zoomedRegion(layout)
  if region.isNil:
    return
  result = clone(layout)
  result.tree = clone(region)
  result.tree.weight = 1.0
  if not layout.showsDocks:
    result.docked = @[]

proc layoutOr*(outcome: LayoutOutcome; fallback: Layout): Layout =
  ## The layout an outcome leaves in effect: the new one for `loApplied`, and
  ## `fallback` for the two outcomes that produced none. A convenience, NOT a
  ## way around §2.3 — the caller still had to name the fallback, so it
  ## still had to know the command might not have applied.
  if outcome.kind == loApplied: outcome.layout else: fallback

# ---------------------------------------------------------------------------
# Mutation — the tab switching `session_switch.nim` does through GoldenLayout
#
# These four are Layout-ViewModel §2.1's "the mutators stay, implemented in
# terms of the algebra". They share ITS primitives — `detachPane`,
# `normaliseInPlace`, `insertBeside` — rather than calling `apply`, and the
# difference is deliberate: `apply` works on a COPY, so the nodes it returns
# are not the nodes the caller is holding. `removePane` has callers that keep
# a reference to a node inside the tree and read it afterwards, so it mutates
# in place. Routing it through `apply` and grafting the result back would
# leave every such reference pointing at a detached subtree — a silent
# aliasing bug in exchange for one less line here.
# ---------------------------------------------------------------------------

proc activate*(node: LayoutNode; id: PaneId): bool =
  ## Make `id`'s tab the visible one in every stack above it. `false` when
  ## `id` is not placed.
  if node.isNil:
    return false
  if node.kind == lnPane:
    return node.id == id
  for i, c in node.children:
    if activate(c, id):
      if node.kind == lnStack:
        node.activeIndex = i
      return true
  false

proc setWeight*(node: LayoutNode; id: PaneId; weight: float): bool =
  ## Set the share of `id`'s region (its stack, when it is a tab).
  if weight < 0.0:
    return false
  let leaf = find(node, id)
  if leaf.isNil:
    return false
  let parent = parentOf(node, leaf)
  if not parent.isNil and parent.kind == lnStack:
    parent.weight = weight
  else:
    leaf.weight = weight
  true

proc removePane*(node: LayoutNode; id: PaneId): bool =
  ## Remove `id` in place, applying §2.4. Refused (`false`) for the last pane.
  if node.isNil or node.kind == lnPane:
    return false
  if not node.contains(id):
    return false
  if paneCount(node) <= 1:
    return false
  discard detachPane(node, id)
  discard normaliseInPlace(node)
  true

proc addPane*(node: LayoutNode; leaf: LayoutNode): bool =
  ## Append `leaf` to `node`'s children in place; refused for a duplicate.
  if node.isNil or leaf.isNil or node.kind == lnPane:
    return false
  if leaf.kind == lnPane and node.contains(leaf.id):
    return false
  node.children.add(leaf)
  if node.kind == lnStack:
    node.activeIndex = node.children.len - 1
  true

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------

proc validateNode(node: LayoutNode; path: string; vocab: PaneVocabulary;
                  seen: var HashSet[PaneId];
                  problems: var seq[LayoutProblem]) =
  if node.isNil:
    return
  if node.weight < 0.0:
    problems.add(LayoutProblem(kind: lpNegativeWeight, path: path,
                               id: none(PaneId)))
  if node.kind == lnPane:
    if node.children.len > 0:
      problems.add(LayoutProblem(kind: lpPaneWithChildren, path: path,
                                 id: some(node.id)))
    if not vocab.accepts(node.id):
      problems.add(LayoutProblem(kind: lpUnknownPane, path: path,
                                 id: some(node.id)))
    if seen.containsOrIncl(node.id):
      problems.add(LayoutProblem(kind: lpDuplicatePane, path: path,
                                 id: some(node.id)))
    return
  if not node.id.isEmpty:
    problems.add(LayoutProblem(kind: lpContainerWithPaneField, path: path,
                               id: some(node.id)))
  if node.children.len == 0:
    problems.add(LayoutProblem(kind: lpEmptyContainer, path: path,
                               id: none(PaneId)))
  if node.kind == lnStack:
    if node.children.len > 0 and
       (node.activeIndex < 0 or node.activeIndex >= node.children.len):
      problems.add(LayoutProblem(kind: lpActiveIndexOutOfRange, path: path,
                                 id: none(PaneId)))
    for i, c in node.children:
      if c.kind != lnPane:
        problems.add(LayoutProblem(
          kind: lpStackChildNotPane,
          path: (if path.len == 0: $i else: path & "/" & $i),
          id: none(PaneId)))
  for i, c in node.children:
    validateNode(c, (if path.len == 0: $i else: path & "/" & $i), vocab,
                 seen, problems)

proc validate*(node: LayoutNode; vocab: PaneVocabulary): seq[LayoutProblem] =
  ## Every structural defect in the tree, in depth-first order. Empty means
  ## the tree is well formed. A leaf whose id `vocab` does not accept is
  ## `lpUnknownPane`.
  result = @[]
  var seen = initHashSet[PaneId]()
  validateNode(node, "", vocab, seen, result)

proc isValid*(node: LayoutNode; vocab: PaneVocabulary): bool =
  ## Convenience over `validate`.
  validate(node, vocab).len == 0

proc problemSources*(kind: LayoutProblemKind): set[LayoutProblemSource] =
  ## Which of the two producers can report `kind`. The model's own suite
  ## asserts this table against reality — a witness tree for every kind with
  ## `lpsStructural`, and a witness COMMAND for every kind with `lpsRefusal` —
  ## so it cannot drift into being a comment that used to be true.
  case kind
  of lpEmptyContainer, lpPaneWithChildren, lpContainerWithPaneField,
     lpActiveIndexOutOfRange, lpSingleChildContainer:
    {lpsStructural}
  of lpStackChildNotPane, lpDuplicatePane, lpNegativeWeight,
     lpPaneBothPlacedAndDocked, lpEmptyRoot, lpDockOrderCollision:
    ## Both: a saved layout can already contain one, and a command can be
    ## refused for proposing to create one.
    {lpsStructural, lpsRefusal}
  of lpPaneNeitherPlacedNorDocked:
    {lpsStructural, lpsRefusal}
  of lpPaneNotPlaced, lpPaneNotDocked, lpTargetNotAStack, lpIndexOutOfRange,
     lpNoDivider, lpSamePane, lpNoContainer:
    {lpsRefusal}
  of lpZoomedPaneNotPlaced:
    ## Structural only: `apply` never leaves one behind (it clears the zoom
    ## with the pane), so only a document can hold it.
    {lpsStructural}
  of lpUnknownPane:
    ## Both: a hand-built or hand-edited tree can hold one (`validate`
    ## reports it), and a command can be asked to bring one in (`apply`
    ## refuses it). An id from outside the product reaches a layout through
    ## a command, so a kind that were structural-only would leave that door
    ## unguarded.
    {lpsStructural, lpsRefusal}

proc singleChildContainers(node: LayoutNode; path: string;
                           problems: var seq[LayoutProblem]) =
  if node.isNil or node.kind == lnPane:
    return
  if node.kind in {lnRow, lnColumn} and node.children.len == 1:
    problems.add(LayoutProblem(kind: lpSingleChildContainer, path: path,
                               id: none(PaneId)))
  for i, c in node.children:
    singleChildContainers(c, (if path.len == 0: $i else: path & "/" & $i),
                          problems)

proc validate*(layout: Layout; vocab: PaneVocabulary;
               owned: HashSet[PaneId]): seq[LayoutProblem] =
  ## Every structural defect in a whole layout: what `validate(LayoutNode)`
  ## reports about the tree, plus Layout-ViewModel §7's five, which need the
  ## `docked` list and therefore cannot live on the node overload.
  ##
  ## `owned` is the set of panes the SHELL says this layout is responsible
  ## for, and it is what makes `lpPaneNeitherPlacedNorDocked` answerable.
  ## Nothing in this module can know it: a layout is a description of an
  ## arrangement, and "which panes should be arranged" is the shell's.
  ##
  ## **`owned` HAS NO DEFAULT, and that is the point of it** (PLAT-4's closing
  ## pass, 2026-09-26). A default of "nothing" makes this one check VACUOUS,
  ## and a caller could reach the vacuous behaviour without having said so.
  ## Every caller spells its set: an empty one is still a legal answer, but
  ## it is a statement the call site makes rather than one it inherits.
  result = validate(layout.tree, vocab)
  singleChildContainers(layout.tree, "", result)
  if layout.tree.isNil or paneCount(layout.tree) == 0:
    result.add(LayoutProblem(kind: lpEmptyRoot, path: "", id: none(PaneId)))
  var seenDocked = initHashSet[PaneId]()
  var seenSlot = initHashSet[string]()
  for i, d in layout.docked:
    template problem(k: LayoutProblemKind): LayoutProblem =
      LayoutProblem(kind: k, path: "docked/" & $i, id: some(d.id))
    if not vocab.accepts(d.id):
      result.add(problem(lpUnknownPane))
    if layout.tree.contains(d.id):
      result.add(problem(lpPaneBothPlacedAndDocked))
    if seenDocked.containsOrIncl(d.id):
      result.add(problem(lpDuplicatePane))
    let slot = $d.edge & "#" & $d.order
    if seenSlot.containsOrIncl(slot):
      result.add(problem(lpDockOrderCollision))
  for p in owned:
    if not layout.tree.contains(p) and layout.dockedIndex(p) < 0:
      result.add(LayoutProblem(kind: lpPaneNeitherPlacedNorDocked, path: "",
                               id: some(p)))
  if layout.zoom.mode != zmOff and not layout.tree.contains(layout.zoom.pane):
    result.add(LayoutProblem(kind: lpZoomedPaneNotPlaced, path: "zoom",
                             id: some(layout.zoom.pane)))

proc isValid*(layout: Layout; vocab: PaneVocabulary;
              owned: HashSet[PaneId]): bool =
  ## `validate` as a predicate. `owned` has no default, for `validate`'s
  ## reason.
  validate(layout, vocab, owned).len == 0

# ---------------------------------------------------------------------------
# Serialisation — the replacement for `ReplaySession.savedLayoutConfig`
# ---------------------------------------------------------------------------

proc toJson*(node: LayoutNode; vocab: PaneVocabulary): JsonNode =
  ## The node as JSON. Unset optional fields are omitted, so a hand-written
  ## fixture and a round-tripped one are the same document.
  if node.isNil:
    return newJNull()
  result = newJObject()
  result["kind"] = %($node.kind)
  case node.kind
  of lnPane:
    # TWO KEYS, NEVER BOTH. This is the structural half of PLAT-9's collision
    # defence: an id of the vocabulary's OPEN namespace (an extension's) is
    # written under `contributedPane`, so even one spelled exactly like one of
    # the product's own panes cannot be read back as it — a decoder would have
    # to look in the wrong key to confuse them, and a document carrying both
    # is refused (`ldePaneAndContributedPane`).
    #
    # It also keeps the v2 format unchanged for every document that has no
    # open-namespace pane: the key is simply absent, `restoreLayoutDocument`
    # reads such a file exactly as it did before, and no version bump is owed.
    if vocab.isClosed(node.id):
      result["pane"] = %($node.id)
    else:
      result["contributedPane"] = %($node.id)
  of lnStack:
    result["activeIndex"] = %node.activeIndex
  of lnRow, lnColumn:
    discard
  if node.title.len > 0:
    result["title"] = %node.title
  if node.weight != 0.0:
    result["weight"] = %node.weight
  if node.kind != lnPane:
    var kids = newJArray()
    for c in node.children:
      kids.add(toJson(c, vocab))
    result["children"] = kids

proc toJson*(d: DockedPane; vocab: PaneVocabulary): JsonNode =
  ## One docked pane. `revealed` IS DELIBERATELY ABSENT (§3.2): a revealed
  ## strip is an overlay the user is currently looking at, it belongs to
  ## PLAT-5's transient state, and a restore that reopened four overlays would
  ## be a bug. The field not being written is what prevents it — a decoder
  ## cannot resurrect what an encoder never wrote.
  result = newJObject()
  # Two keys, never both — the tree leaf's rule (`toJson(LayoutNode)`), for
  # the same reason: an outside id is never read back as one of the
  # product's own.
  if vocab.isClosed(d.id):
    result["pane"] = %($d.id)
  else:
    result["contributedPane"] = %($d.id)
  result["edge"] = %($d.edge)
  result["order"] = %d.order
  if d.title.len > 0:
    result["title"] = %d.title
  if d.besideId.isSome:
    if vocab.isClosed(d.besideId.get):
      result["beside"] = %($d.besideId.get)
    else:
      result["besideContributedPane"] = %($d.besideId.get)
  if d.weight > 0.0:
    result["weight"] = %d.weight
  if d.besideBefore:
    result["besideBefore"] = %true
  if d.openShare > 0:
    result["openShare"] = %d.openShare

proc saveLayout*(layout: Layout; vocab: PaneVocabulary): JsonNode =
  ## A versioned document, which is what a shell persists. `docked` is always
  ## written, even when empty (§6): a front-end gaining auto-hide later must
  ## not be a schema bump.
  result = newJObject()
  result["version"] = %LayoutShapeVersion
  result["layout"] = toJson(layout.tree, vocab)
  var arr = newJArray()
  for d in layout.docked:
    arr.add(toJson(d, vocab))
  result["docked"] = arr
  if layout.zoom.mode != zmOff:
    # Written only when set (shape 5), under the key the pane's namespace
    # uses everywhere else.
    var z = newJObject()
    z["mode"] = %($layout.zoom.mode)
    if vocab.isClosed(layout.zoom.pane):
      z["pane"] = %($layout.zoom.pane)
    else:
      z["contributedPane"] = %($layout.zoom.pane)
    result["zoom"] = z

proc saveLayout*(node: LayoutNode; vocab: PaneVocabulary): JsonNode =
  ## The tree alone, as the same document with an empty `docked`.
  saveLayout(initLayout(node), vocab)

proc raiseDecode(kind: LayoutDecodeErrorKind; detail: string) {.noreturn.} =
  var e = newException(LayoutDecodeError, $kind & ": " & detail)
  e.kind = kind
  e.detail = detail
  raise e

proc closedId(vocab: PaneVocabulary; s: string; field: string): PaneId =
  ## A `pane` / `beside` value: one of the ids the product names itself.
  ## Anything else is `ldeUnknownPane` — a decodable, reportable condition,
  ## never a silently blank slot.
  let id = paneId(s)
  if not vocab.isClosed(id):
    raiseDecode(ldeUnknownPane, s)
  id

proc openId(vocab: PaneVocabulary; s: string): PaneId =
  ## A `contributedPane` / `besideContributedPane` value: an id from outside
  ## the product, which its vocabulary's open namespace must accept. THE
  ## CHECK IS APPLIED AT THE DOOR: the id has been sitting in a file on disk,
  ## and this is the point where the product decides whether it is an
  ## identity at all.
  let id = paneId(s)
  let problem = vocab.openProblem(id)
  if problem.len > 0:
    raiseDecode(ldeBadContributedPane, problem)
  id

proc parseNodeKind(s: string): LayoutNodeKind =
  for k in LayoutNodeKind:
    if $k == s:
      return k
  raiseDecode(ldeUnknownNodeKind, s)

proc fromJson*(j: JsonNode; vocab: PaneVocabulary): LayoutNode =
  ## Decode one node. Raises `LayoutDecodeError` with a typed `kind`.
  if j.isNil or j.kind == JNull:
    return nil
  if j.kind != JObject:
    raiseDecode(ldeNotAnObject, "node is " & $j.kind)
  if not j.hasKey("kind"):
    raiseDecode(ldeMissingField, "kind")
  if j["kind"].kind != JString:
    raiseDecode(ldeWrongFieldType, "kind is " & $j["kind"].kind)
  let nodeKind = parseNodeKind(j["kind"].getStr)
  result = LayoutNode(kind: nodeKind, children: @[])
  if nodeKind == lnPane:
    let hasBuiltin = j.hasKey("pane")
    let hasContributed = j.hasKey("contributedPane")
    if hasBuiltin and hasContributed:
      raiseDecode(ldePaneAndContributedPane,
        "'" & j["pane"].getStr & "' and '" & j["contributedPane"].getStr & "'")
    if hasContributed:
      if j["contributedPane"].kind != JString:
        raiseDecode(ldeWrongFieldType,
          "contributedPane is " & $j["contributedPane"].kind)
      result.id = openId(vocab, j["contributedPane"].getStr)
    else:
      if not hasBuiltin:
        raiseDecode(ldeMissingField, "pane")
      if j["pane"].kind != JString:
        raiseDecode(ldeWrongFieldType, "pane is " & $j["pane"].kind)
      result.id = closedId(vocab, j["pane"].getStr, "pane")
  elif j.hasKey("contributedPane"):
    # A CONTAINER carrying the key. Refused rather than ignored: a decoder that
    # dropped it would silently discard the only record that a pane was meant
    # to be there.
    raiseDecode(ldePaneAndContributedPane,
      "a " & $nodeKind & " node carries 'contributedPane'")
  if j.hasKey("title"):
    if j["title"].kind != JString:
      raiseDecode(ldeWrongFieldType, "title is " & $j["title"].kind)
    result.title = j["title"].getStr
  if j.hasKey("weight"):
    if j["weight"].kind notin {JInt, JFloat}:
      raiseDecode(ldeWrongFieldType, "weight is " & $j["weight"].kind)
    result.weight = j["weight"].getFloat
  if j.hasKey("activeIndex"):
    if j["activeIndex"].kind != JInt:
      raiseDecode(ldeWrongFieldType, "activeIndex is " & $j["activeIndex"].kind)
    result.activeIndex = j["activeIndex"].getInt
  if j.hasKey("children"):
    if j["children"].kind != JArray:
      raiseDecode(ldeWrongFieldType, "children is " & $j["children"].kind)
    for c in j["children"]:
      result.children.add(fromJson(c, vocab))

proc parseEdge(s: string): LayoutEdge =
  for e in LayoutEdge:
    if $e == s:
      return e
  raiseDecode(ldeUnknownEdge, s)

proc migrateShape1to2(doc: JsonNode): JsonNode =
  ## Shape 1 → 2: `docked` did not exist, so a shape-1 document describes a
  ## layout with nothing docked. The tree encoding did not change, so this is
  ## the whole migration.
  result = copy(doc)
  result["docked"] = newJArray()

proc migrateShape(doc: JsonNode; fromShape: int): JsonNode =
  ## Walk a document forward, ONE SHAPE AT A TIME, from `fromShape` to
  ## `LayoutShapeVersion`. Shapes 2 → 3 and 3 → 4 only ADD optional keys, so
  ## they change no document and have no step here.
  ##
  ## One step at a time rather than a jump table: with N shapes the chain is
  ## N-1 functions and the table is N(N-1)/2, and the second one is where a
  ## migration nobody exercised since three releases ago lives. There is no
  ## backward migration — an older build refusing a newer layout is correct
  ## and must stay loud.
  if fromShape > LayoutShapeVersion or fromShape < FirstLayoutShapeVersion:
    raiseDecode(ldeUnknownVersion, $fromShape)
  result = doc
  if fromShape < 2:
    result = migrateShape1to2(result)

proc restoreLayoutShape*(j: JsonNode; vocab: PaneVocabulary;
                         shape: int): Layout =
  ## Decode a document whose tree shape the CALLER states, migrating its
  ## shape forward to `LayoutShapeVersion`. The document's own `version` key
  ## is not read: it is the caller's numbering (a product that versions its
  ## pane vocabulary maps its version onto a shape and runs its own
  ## vocabulary migrations on `j` first).
  ##
  ## A shape this build does not know raises `ldeUnknownVersion` — the
  ## caller's cue to fall back to its default layout rather than render a
  ## half-understood tree.
  if j.isNil or j.kind != JObject:
    raiseDecode(ldeNotAnObject, "document is " &
      (if j.isNil: "nil" else: $j.kind))
  let doc = migrateShape(j, shape)
  if not doc.hasKey("layout"):
    raiseDecode(ldeMissingField, "layout")
  result = initLayout(fromJson(doc["layout"], vocab))
  if not doc.hasKey("docked"):
    raiseDecode(ldeMissingField, "docked")
  if doc["docked"].kind != JArray:
    raiseDecode(ldeWrongFieldType, "docked is " & $doc["docked"].kind)
  for entry in doc["docked"]:
    if entry.kind != JObject:
      raiseDecode(ldeNotAnObject, "docked entry is " & $entry.kind)
    let hasBuiltin = entry.hasKey("pane")
    let hasContributed = entry.hasKey("contributedPane")
    if hasBuiltin and hasContributed:
      raiseDecode(ldePaneAndContributedPane,
        "a docked entry carries both 'pane' and 'contributedPane'")
    if not hasBuiltin and not hasContributed:
      raiseDecode(ldeMissingField, "docked.pane")
    for field in ["edge", "order"]:
      if not entry.hasKey(field):
        raiseDecode(ldeMissingField, "docked." & field)
    var contributedId = none(PaneId)
    if hasContributed:
      if entry["contributedPane"].kind != JString:
        raiseDecode(ldeWrongFieldType,
          "docked.contributedPane is " & $entry["contributedPane"].kind)
      # The tree leaf's rule at the docked door (`openId`).
      contributedId = some(openId(vocab, entry["contributedPane"].getStr))
    elif entry["pane"].kind != JString:
      raiseDecode(ldeWrongFieldType, "docked.pane is " & $entry["pane"].kind)
    if entry["edge"].kind != JString:
      raiseDecode(ldeWrongFieldType, "docked.edge is " & $entry["edge"].kind)
    if entry["order"].kind != JInt:
      raiseDecode(ldeWrongFieldType, "docked.order is " & $entry["order"].kind)
    var d = DockedPane(
      id: (if contributedId.isSome: contributedId.get
           else: closedId(vocab, entry["pane"].getStr, "docked.pane")),
      edge: parseEdge(entry["edge"].getStr),
      order: entry["order"].getInt,
      revealed: false)
        ## `revealed` is forced false rather than read. Even a document that
        ## somehow carries the field — hand-edited, or written by a build
        ## that regressed §3.2 — restores with every overlay closed.
    if entry.hasKey("title"):
      if entry["title"].kind != JString:
        raiseDecode(ldeWrongFieldType, "docked.title is " & $entry["title"].kind)
      d.title = entry["title"].getStr
    if entry.hasKey("beside"):
      if entry["beside"].kind != JString:
        raiseDecode(ldeWrongFieldType, "docked.beside is " & $entry["beside"].kind)
      d.besideId = some(closedId(vocab, entry["beside"].getStr, "docked.beside"))
    if entry.hasKey("besideContributedPane"):
      if entry.hasKey("beside"):
        raiseDecode(ldePaneAndContributedPane,
          "a docked entry carries both 'beside' and 'besideContributedPane'")
      if entry["besideContributedPane"].kind != JString:
        raiseDecode(ldeWrongFieldType, "docked.besideContributedPane is " &
                    $entry["besideContributedPane"].kind)
      d.besideId = some(openId(vocab, entry["besideContributedPane"].getStr))
    if entry.hasKey("besideBefore"):
      if entry["besideBefore"].kind != JBool:
        raiseDecode(ldeWrongFieldType,
                    "docked.besideBefore is " & $entry["besideBefore"].kind)
      d.besideBefore = entry["besideBefore"].getBool
    if entry.hasKey("weight"):
      if entry["weight"].kind notin {JFloat, JInt}:
        raiseDecode(ldeWrongFieldType, "docked.weight is " & $entry["weight"].kind)
      d.weight = max(0.0, entry["weight"].getFloat)
    if entry.hasKey("openShare"):
      if entry["openShare"].kind != JInt:
        raiseDecode(ldeWrongFieldType,
                    "docked.openShare is " & $entry["openShare"].kind)
      # Clamped as `cmdSetDockShare` clamps, so a hand-edited document cannot
      # give a front-end a band it has no room for.
      d.openShare = clamp(entry["openShare"].getInt, MinDockSharePercent,
                          MaxDockSharePercent)
    result.docked.add(d)
  if doc.hasKey("zoom"):
    let z = doc["zoom"]
    if z.kind != JObject:
      raiseDecode(ldeWrongFieldType, "zoom is " & $z.kind)
    if not z.hasKey("mode") or z["mode"].kind != JString:
      raiseDecode(ldeMissingField, "zoom.mode")
    var mode = zmOff
    var known = false
    for m in ZoomMode:
      if $m == z["mode"].getStr:
        mode = m
        known = true
    if not known:
      raiseDecode(ldeWrongFieldType, "zoom.mode is '" & z["mode"].getStr & "'")
    # A zoom naming a pane this vocabulary does not know, or one not placed
    # in the decoded tree, is DROPPED: it is never restored as an empty
    # region, and the arrangement underneath it is still the user's.
    var pane = none(PaneId)
    if z.hasKey("pane") and z["pane"].kind == JString and
        vocab.isClosed(paneId(z["pane"].getStr)):
      pane = some(paneId(z["pane"].getStr))
    elif z.hasKey("contributedPane") and z["contributedPane"].kind == JString and
        vocab.openProblem(paneId(z["contributedPane"].getStr)).len == 0:
      pane = some(paneId(z["contributedPane"].getStr))
    if mode != zmOff and pane.isSome and result.tree.contains(pane.get):
      result.zoom = LayoutZoom(mode: mode, pane: pane.get)

proc restoreLayoutDocument*(j: JsonNode; vocab: PaneVocabulary): Layout =
  ## Decode a document whose `version` key IS its shape version (the
  ## numbering `saveLayout` writes).
  if j.isNil or j.kind != JObject:
    raiseDecode(ldeNotAnObject, "document is " &
      (if j.isNil: "nil" else: $j.kind))
  if not j.hasKey("version"):
    raiseDecode(ldeMissingField, "version")
  if j["version"].kind != JInt:
    raiseDecode(ldeWrongFieldType, "version is " & $j["version"].kind)
  restoreLayoutShape(j, vocab, j["version"].getInt)

proc raiseLayoutDecode*(kind: LayoutDecodeErrorKind; detail: string)
    {.noreturn.} =
  ## Raise the typed decode failure this module raises, for a caller that
  ## runs its own checks (its version range, its vocabulary migrations)
  ## before the core decodes.
  raiseDecode(kind, detail)

proc restoreLayout*(j: JsonNode; vocab: PaneVocabulary): LayoutNode =
  ## The TREE of a versioned document, for the callers that predate `Layout`.
  ##
  ## A document carrying docked panes is refused with
  ## `ldeDockedPanesUnsupported` rather than decoded and truncated: a bare
  ## `LayoutNode` cannot represent a docked pane, so returning one would drop
  ## the panes silently — §1.3's blank-slot failure, one level up. Callers
  ## that can hold them use `restoreLayoutDocument`.
  let layout = restoreLayoutDocument(j, vocab)
  if layout.docked.len > 0:
    raiseDecode(ldeDockedPanesUnsupported,
      $layout.docked.len & " docked pane(s) cannot be represented by a bare " &
      "LayoutNode; use restoreLayoutDocument")
  layout.tree

proc `$`*(node: LayoutNode): string =
  ## A one-line rendering for test failure output. Not a serialisation
  ## format — `saveLayout` is.
  if node.isNil:
    return "<nil>"
  case node.kind
  of lnPane:
    "pane:" & $node.id
  of lnStack:
    var parts: seq[string] = @[]
    for i, c in node.children:
      parts.add((if i == node.activeIndex: "*" else: "") & $c)
    "stack(" & parts.join(", ") & ")"
  of lnRow, lnColumn:
    var parts: seq[string] = @[]
    for c in node.children:
      parts.add($c)
    $node.kind & "(" & parts.join(", ") & ")"

proc `$`*(d: DockedPane): string =
  $d.id & "@" & $d.edge & "#" & $d.order

proc `$`*(layout: Layout): string =
  ## A one-line rendering for test failure output. `revealed` is not printed
  ## for the same reason it is not persisted: it is not part of the layout.
  result = $layout.tree
  if layout.docked.len > 0:
    var parts: seq[string] = @[]
    for d in layout.docked:
      parts.add($d)
    result.add(" +docked[" & parts.join(", ") & "]")

proc `$`*(outcome: LayoutOutcome): string =
  case outcome.kind
  of loApplied: "applied: " & $outcome.layout
  of loNoOp: "noOp"
  of loRefused:
    "refused: " & $outcome.problem.kind &
      (if outcome.problem.id.isSome: " (" & $outcome.problem.id.get & ")"
       else: "")

# ---------------------------------------------------------------------------
# §2.5 — undo/redo as a command log
# ---------------------------------------------------------------------------

proc replayPrefix(h: LayoutHistory): Layout =
  var acc = h.initial.clone()
  for i in 0 ..< h.cursor:
    let outcome = apply(acc, h.log[i], h.vocab)
    # Only `loApplied` commands ever enter the log, and `apply` is pure, so a
    # replay of the same prefix from the same start reaches the same layout.
    # A `loRefused` here would mean the log had been edited from outside; the
    # replay keeps the layout it had rather than inventing one.
    if outcome.kind == loApplied:
      acc = outcome.layout
  acc

proc newLayoutHistory*(initial: Layout; vocab: PaneVocabulary): LayoutHistory =
  ## Start a history at `initial`, applying commands under `vocab`. The
  ## layout is cloned, so a caller that keeps mutating its own tree cannot
  ## move the history's floor underneath it.
  result = LayoutHistory(initial: initial.clone(), log: @[], cursor: 0,
                         vocab: vocab)
  result.value = result.initial.clone()

proc dispatch*(h: var LayoutHistory; cmd: LayoutCommand): LayoutOutcome =
  ## Apply `cmd` to the current layout and, ONLY when it applied, append it to
  ## the log (§2.5).
  ##
  ## `loNoOp` is why this can be written at all: a drag that lands a tab where
  ## it started returns `loNoOp`, nothing is appended, and the user's next
  ## undo goes back to what they would expect rather than to the same screen.
  result = apply(h.value, cmd, h.vocab)
  if result.kind != loApplied:
    return
  if cmd.kind == lcSetZoom:
    # Zoom is not an arrangement: it changes what is shown, not the layout
    # undo walks through, so it never enters the log.
    h.value = result.layout
    return
  # A new command after an undo discards the redo tail — the standard editor
  # rule, and the only one under which the log stays a straight line.
  if h.cursor < h.log.len:
    h.log.setLen(h.cursor)
  h.log.add(cmd)
  h.cursor = h.log.len
  h.value = result.layout

proc keepZoom(h: var LayoutHistory; zoom: LayoutZoom) =
  ## Undo and redo replay arrangement commands only, so the zoom in effect
  ## carries over — and is cleared when its pane is not placed afterwards
  ## (the rule `apply` follows for a command that removes it).
  h.value.zoom =
    if zoom.mode != zmOff and h.value.tree.contains(zoom.pane): zoom
    else: LayoutZoom(mode: zmOff)

proc canUndo*(h: LayoutHistory): bool = h.cursor > 0
proc canRedo*(h: LayoutHistory): bool = h.cursor < h.log.len

proc undo*(h: var LayoutHistory): bool =
  ## Step back one command, by replaying the prefix before it. False when
  ## there is nothing to undo.
  if not h.canUndo():
    return false
  dec h.cursor
  let zoom = h.value.zoom
  h.value = h.replayPrefix()
  h.keepZoom(zoom)
  true

proc redo*(h: var LayoutHistory): bool =
  if not h.canRedo():
    return false
  inc h.cursor
  let zoom = h.value.zoom
  h.value = h.replayPrefix()
  h.keepZoom(zoom)
  true

proc mark*(h: LayoutHistory): int =
  ## Where the log is now, for a gesture made of several commands to come
  ## back to (`squashSince`, `revertTo`).
  h.cursor

proc squashSince*(h: var LayoutHistory; mark: int) =
  ## The entries applied since `mark` become ONE (`lcSequence`), so a single
  ## undo takes the whole gesture back. The layout does not change. Nothing
  ## happens with fewer than two entries, or with a mark the log has since
  ## been undone past.
  if mark < 0 or mark > h.cursor or h.cursor - mark < 2:
    return
  let steps = h.log[mark ..< h.cursor]
  h.log.setLen(mark)
  h.log.add cmdSequence(steps)
  h.cursor = h.log.len

proc revertTo*(h: var LayoutHistory; mark: int) =
  ## Back to `mark`, forgetting the entries after it — an abandoned gesture
  ## leaves nothing to redo. The zoom carries over as `undo` carries it.
  if mark < 0 or mark > h.cursor:
    return
  let zoom = h.value.zoom
  h.log.setLen(mark)
  h.cursor = mark
  h.value = h.replayPrefix()
  h.keepZoom(zoom)

# ---------------------------------------------------------------------------
# PLAT-45 — ONE default arrangement, shared by every front-end, and the fold
# ---------------------------------------------------------------------------
#
# Until PLAT-45 there were three defaults that shared nothing but this
# module's tree type: the desktop's hand-written `src/config/default_layout.json`
# (GoldenLayout, `Content` ordinals), the GPUI window's `defaultReplayLayout()`
# and the terminal's three hand-written profile trees. A change to "the
# default" had to be made three times, by hand, with nothing checking that it
# was. What follows is the replacement: ONE authored arrangement
# (`sharedDefaultLayout`), and each front-end's first screen a DERIVATION of it
# — the desktop translates it into GoldenLayout's config at build time
# (`headless_app/desktop_panes`), GPUI docks it, and the terminal lays it out
# as it is, folding only when its cells cannot give some pane its minimum.
#
# ## Why the fold order is in the model and the cell arithmetic is not
#
# Layout-ViewModel §8.2 (PLAT-6) refused to make the terminal's profiles
# re-flows of a shared default, because that would mean "either the shared
# default learns what a cell is … or the terminal renders panes it cannot
# fit". PLAT-45 avoids both horns rather than accepting one. The model gains a
# UNITLESS fold order — which region gives up its own place first: a RANKING,
# not a size — and the terminal's binding keeps every cell: it decides HOW
# MANY folds its cells require (`tui/app/layout/profile.depthFor`). A folded
# pane is never dropped; it becomes a tab of the region it folds into.

type
  FoldStep* = object
    ## One step of the fold: the region holding `region` gives up its own
    ## place and its panes become tabs of the region holding `into`.
    ##
    ## Regions are named BY A PANE THEY HOLD rather than by a path, because a
    ## path is exactly what the earlier steps of a fold change. A pane is
    ## stable under every step (the fold's first law), so "the region that
    ## holds the constraints pane" means the same region at every depth.
    region*: PaneId
    into*: PaneId

  SharedLayout* = object
    ## The authored default: a tree and its fold order.
    tree*: LayoutNode
    folds*: seq[FoldStep]
      ## LOWEST-RANKED FIRST: `folds[0]` is the first region to give up its
      ## own place when a front-end is too small to show everything. The
      ## order is DATA (PLAT-45's risk note: "if the folded compact result is
      ## worse … the order changes, not the rule").
    docked*: seq[DockedPane]
      ## PLAT-48. The panes the default keeps AUTO-HIDDEN beside the tree:
      ## the desktop's footer panels (`sharedDefaultDocked`). Empty for a
      ## mode whose default docks nothing.

proc regionOf*(tree: LayoutNode; id: PaneId): LayoutNode =
  ## The REGION holding `kind`: its stack when it is a tab, else its own leaf.
  ## nil when the pane is not placed.
  let leaf = find(tree, id)
  if leaf.isNil:
    return nil
  let parent = parentOf(tree, leaf)
  if not parent.isNil and parent.kind == lnStack: parent else: leaf

proc visibleRegionCount*(tree: LayoutNode): int =
  ## How many regions occupy space: stacks, and leaves that are not tabs. The
  ## quantity the fold's monotonicity law is stated over.
  if tree.isNil:
    return 0
  case tree.kind
  of lnPane, lnStack: 1
  of lnRow, lnColumn:
    var n = 0
    for c in tree.children:
      n += visibleRegionCount(c)
    n

proc foldStep(tree: LayoutNode; step: FoldStep) =
  ## One step, in place. A step whose two regions are already one (or whose
  ## panes are absent) changes nothing — `foldLayout` is TOTAL.
  let r = regionOf(tree, step.region)
  let t = regionOf(tree, step.into)
  if r.isNil or t.isNil or r == t:
    return
  let parent = parentOf(tree, r)
  if parent.isNil:
    return
  var moved: seq[LayoutNode] = @[]
  if r.kind == lnStack:
    for c in r.children:
      moved.add clone(c)
  else:
    moved.add clone(r)
  for m in moved:
    m.weight = 0.0
  # INTO THE TARGET FIRST, then detach: the collapse below may rewrite the
  # target's parent IN PLACE with the target's contents (`becomes`), and it
  # must copy the target as it is after the panes arrived.
  if t.kind == lnStack:
    for m in moved:
      t.children.add m
  else:
    let inner = copyOf(t)
    inner.weight = 0.0
    t.becomes(LayoutNode(kind: lnStack, weight: t.weight, activeIndex: 0,
                         children: @[inner] & moved))
  var kept: seq[LayoutNode] = @[]
  var totalBefore = 0.0
  for c in parent.children:
    totalBefore += effectiveWeight(c)
    if c != r:
      kept.add c
  if parent.kind != lnStack:
    renormalise(kept, totalBefore)
  parent.children = kept
  discard normaliseInPlace(tree)

proc maxFoldDepth*(s: SharedLayout): int =
  ## The deepest meaningful fold. `foldLayout` clamps to it.
  s.folds.len

proc foldLayout*(s: SharedLayout; depth: int): LayoutNode =
  ## **THE FOLD** (PLAT-45 deliverable 4). Pure and total: a fresh tree, the
  ## input untouched, any integer accepted (negative is 0, beyond the order is
  ## the deepest fold).
  ##
  ## Laws, each asserted over every depth by `test_shared_default_layout.nim`
  ## and each with a mutation arm in `run-plat45-layout-mutations.py`:
  ##
  ##   1. every pane of the input is in every output (a folded pane is a tab,
  ##      never dropped);
  ##   2. depth 0 is the identity;
  ##   3. folding is monotone — depth n+1 has no more visible regions than
  ##      depth n;
  ##   4. the result validates.
  result = clone(s.tree)
  let steps = min(max(depth, 0), s.folds.len)
  for i in 0 ..< steps:
    foldStep(result, s.folds[i])
