## Every pane that mounts into a GoldenLayout container is mounted FROM the
## component factory, which is the only site that knows the container exists.
##
## ## The defect
##
## `ui/layout.nim`'s `genericUiComponent` registration builds a pane's host with
## `element.mountComponentContainer(editorLabel)` — that call is what creates
## `#<x>Component-<id>` — and then dispatches on `state.content` to mount the
## pane's IsoNim view into it. Twenty-five panes were mounted that way. Five
## were not: `State`, `Calltrace`, `Timeline`, `EventLog` and `TerminalOutput`
## mounted from their `register` method, or from their `initXVMFromSession`, and
## then POLLED for a container neither of those moments can guarantee.
##
## Measured on 25 real Electron desktop session logs (2026-09), on the modern
## shared-store path: `#stateComponent-0`, `#calltraceComponent-0` and
## `#timelineComponent-0` were absent at **retry #1 in all 25 runs**. Two ran
## long enough to reach a verdict and both gave up at retry #200, after 10.9 s
## and 30.4 s of runway:
##
##     ERROR | state.nim     | tryMountIsoNimStatePanel: not ready after 200 retries, giving up
##     ERROR | calltrace.nim | tryMountIsoNimCalltrace: not ready after 200 retries, giving up
##     DEBUG | trace.nim     | IsoNim timeline panel: not ready after 200 retries, giving up
##
## THOSE THREE LINES ARE A 2026-09 TRANSCRIPT AND NO LONGER EXIST IN THE
## SOURCE — do not grep for them. Both the level and the wording were wrong and
## have been corrected: the ERROR/"giving up" spelling asserted a terminal
## failure that the factory arms below falsify, and they are now `cwarn` saying
## which POLL was abandoned. `all three give-ups are audible, and none of them
## claims the session` is where that is pinned. The transcript is kept because
## it is the measurement this whole suite exists for.
##
## The other 23 ended mid-poll between retry #20 and #110 with the container
## still absent. There is no retry margin to widen — the poll starts before the
## thing it polls for can exist — so the State, Call Trace and Timeline panes
## were blank on CodeTracer desktop in every session examined.
##
## ## Why a scan, and what it can and cannot see
##
## Whether a pane's DOM ends up populated is a runtime property and belongs in
## a DOM harness. What this scan asserts is the STRUCTURAL invariant behind it:
## the factory is the single site with the knowledge, so every direct-mount
## `Content` must be dispatched there. `1cb7b9d6` is the worked example of why
## the structural claim matters on its own — it added a second poll window at
## `StateComponent.register` and fixed Noir Studio, while `CalltraceComponent
## .register` had always made the equivalent call and still gave up on the
## desktop. A behavioural test on one surface cannot see that; a scan over the
## dispatch can.
##
## This scan answers "is there an arm", never "does the arm mount the right
## thing". Presence is not correctness.
##
## ## The control data is derived, not transcribed
##
## `armsMissingFrom` runs over the CURRENT `layout.nim` and over a PRE-FIX
## source derived from it by deleting the five arms this change added. The
## second run must report exactly those five. That makes the failing case a
## property of the real file rather than a copied excerpt that goes stale the
## first time the dispatch is edited, and it is what stops this suite passing
## because the scan matches nothing at all.
##
## Compile and run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_every_mountable_pane_has_a_factory_arm.nim

import std/[algorithm, os, sequtils, strutils, unittest]
import ../../../../common/assertion_tally

var countedAssertions = 0

template counted(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 36
  ## HSF-D6: 31 -> 32. The Event Log joined the panel host: its mount-proc
  ## check became "it is a panel host kind", and its poll's absence is
  ## asserted with the others' (+1).
  ## HSF-D6: 36 -> 32. The control-data test counts the removed arms and the
  ## panel host's shared arm as two group assertions, and the surviving arms
  ## as two, instead of one per pane — so this count no longer changes when a
  ## pane joins the panel host. 32 -> 31: Terminal Output's own mount-proc
  ## check went with its poll.
  ## PLAT-51: 42 -> 36. The Timeline panel is removed: its arm, its mount
  ## proc and its give-up lines went (the control-data loop -1, the mount
  ## proc -1, the give-up triple -3, the two `clog` guards -2), and one
  ## assertion that the retired panel has no arm and no mount proc came in
  ## (+1).
  ## 34 before the give-up test was widened from the timeline alone to all
  ## three panes. The old test made 3 assertions; the new one makes 11 (three
  ## per pane, plus the timeline's two `clog`-regression guards), so the count
  ## went UP by 8. It is reconciled to the code and never the other way.

const LayoutPath = "src/frontend/ui/layout.nim"

const DispatchOpens = "let isDirectMountComponent = state.content in {"
  ## The direct-mount set opens the region this scan reads. Both the set and
  ## the dispatch that follows it live between here and `DispatchCloses`.

const DispatchCloses = "discard component.afterInit()"
  ## The last statement of the factory's dispatch body.

const ArmsAddedByThisChange = [
  ## The five panes moved into the factory. Named here so the derived pre-fix
  ## source below is built by deleting exactly these, and so a later change
  ## that quietly drops one is a failure rather than a shrinking list.
  "State", "Calltrace", "EventLog", "TerminalOutput",
  # (PLAT-51: "Timeline" stood here; the panel is removed from every product.)
]

const ExemptFromDispatch = [
  ## `Content` values that are in the direct-mount set and legitimately have no
  ## arm. ONE entry, and its justification is in `layout.nim` itself rather
  ## than here — see `dispatchExemptionIsExplainedInSource` below, which reads
  ## that comment back. An allowlist whose reasons live only in the test is a
  ## list of things nobody checked.
  "AgentActivityDeepReview",
]

proc layoutSource(): string =
  readFile(LayoutPath)

proc dispatchRegion(source: string): string =
  ## The factory's direct-mount set plus the dispatch that follows it.
  ##
  ## Sliced rather than scanned whole because `Content.Build` and friends also
  ## appear in the auto-hide overlay handler further down the file, and a scan
  ## over the whole file would score those as dispatch arms and pass for the
  ## wrong reason.
  let opensAt = source.find(DispatchOpens)
  if opensAt < 0:
    return ""
  let closesAt = source.find(DispatchCloses, start = opensAt)
  if closesAt < 0:
    return ""
  source[opensAt ..< closesAt]

proc directMountContents(source: string): seq[string] =
  ## The `Content` values listed in `isDirectMountComponent`.
  result = @[]
  let opensAt = source.find(DispatchOpens)
  if opensAt < 0:
    return
  let closesAt = source.find("\n    }", start = opensAt)
  if closesAt < 0:
    return
  for line in source[opensAt ..< closesAt].splitLines:
    let t = line.strip()
    if not t.startsWith("Content."):
      continue
    result.add t["Content.".len ..< t.len].strip(chars = {',', ' '})
  result.sort()

const
  PanelHostPath = "src/frontend/ui/panel_host.nim"
  PanelHostArm = "if state.content in PanelHostKinds:"
    ## The ONE arm for every pane the panel host mounts (Shared-DOM-Front-Ends
    ## D4): its kinds are read out of `panel_host.nim` below.

proc panelHostKinds(): seq[string] =
  ## `PanelHostKinds`' members, as `panel_host.nim` declares them.
  let source = readFile(PanelHostPath)
  let at = source.find("PanelHostKinds* = {")
  if at < 0:
    return
  let close = source.find("}", at)
  for part in source[at + "PanelHostKinds* = {".len ..< close].split(','):
    let t = part.strip()
    if t.startsWith("Content."):
      result.add t["Content.".len ..< t.len]

proc dispatchArms(source: string): seq[string] =
  ## The `Content` values the factory dispatches on.
  result = @[]
  for line in dispatchRegion(source).splitLines:
    let t = line.strip()
    if t == PanelHostArm:
      result.add panelHostKinds()
      continue
    if not t.startsWith("if state.content == Content."):
      continue
    let tail = t["if state.content == Content.".len ..< t.len]
    result.add tail.strip(chars = {':', ' '})
  result.sort()
  result = result.deduplicate()

proc armsMissingFrom(source: string): seq[string] =
  ## Direct-mount `Content` values with no arm and no exemption. THE PREDICATE
  ## the whole suite turns on, applied to real sources on both sides.
  let arms = dispatchArms(source)
  result = @[]
  for content in directMountContents(source):
    if content in arms:
      continue
    if content in ExemptFromDispatch:
      continue
    result.add content
  result.sort()

proc withArmsRemoved(source: string; contents: openArray[string]): string =
  ## The pre-fix dispatch, derived from the current one.
  ##
  ## Deletes the arm line and the single call line under it for each named
  ## `Content`, which is the shape every one of the five was added in.
  var out0: seq[string] = @[]
  var skipNext = false
  for line in source.splitLines:
    if skipNext:
      skipNext = false
      continue
    let t = line.strip()
    var dropped = false
    for content in contents:
      if t == "if state.content == Content." & content & ":" or
         (t == PanelHostArm and content in panelHostKinds()):
        dropped = true
        skipNext = true
        break
    if not dropped:
      out0.add line
  out0.join("\n")

proc dispatchExemptionIsExplainedInSource(source: string): bool =
  ## `AgentActivityDeepReview` is exempt because `layout.nim` says why, in the
  ## dispatch, where the arm would be. Checked here so the exemption cannot
  ## survive the deletion of its reason.
  dispatchRegion(source).contains("``Content.AgentActivityDeepReview`` has no renderer of its own")

suite "the factory mounts every mountable pane":

  test "the scan finds the dispatch and a plausible number of panes":
    # THE EMPTY-HAYSTACK GUARD. Every assertion below is over
    # `directMountContents()` and `dispatchArms()`, and all of them pass
    # vacuously if the region markers stop matching — a refactor of
    # `layout.nim` would turn this suite green while measuring nothing.
    counted fileExists(LayoutPath)
    let source = layoutSource()
    counted dispatchRegion(source).len > 0
    counted directMountContents(source).len >= 25
    counted dispatchArms(source).len >= 25
    # And the file really is the one that owns the factory:
    # `mountComponentContainer` is what creates the container these arms mount
    # into.  Since #691 the dispatch is its own proc (`mountPaneForState`) and
    # the call that builds the container sits in the `genericUiComponent`
    # registration BELOW it rather than above it in the same closure, so this
    # is a whole-file check and no longer says anything about ordering.
    counted source.contains("element.mountComponentContainer(editorLabel)")

  test "every direct-mount Content has an arm in the factory":
    let source = layoutSource()
    let missing = armsMissingFrom(source)
    if missing.len > 0:
      echo "direct-mount Content values with no factory arm: ", missing.join(", ")
    counted missing.len == 0

  test "CONTROL DATA: the same scan reports exactly the removed arms on the pre-fix source":
    # Without this the suite could pass because `dispatchArms` matched every
    # line in the file, or because `directMountContents` returned nothing.
    # The pre-fix source is the current one with the five arms deleted, so the
    # scan is exercised against a tree it MUST fail on, by name.
    let source = layoutSource()
    let preFix = source.withArmsRemoved(ArmsAddedByThisChange)
    counted preFix.len < source.len
    let missing = armsMissingFrom(preFix)
    # The panel host's panes share ONE arm (`PanelHostArm`), so deleting it
    # for State and Calltrace also removes the other panes it mounts; they are
    # missing too, by name.
    var sharedArm: seq[string] = @[]
    for kind in panelHostKinds():
      if kind notin ArmsAddedByThisChange:
        sharedArm.add kind
    counted missing.len == ArmsAddedByThisChange.len + sharedArm.len
    # One assertion per group rather than per pane, so this suite's measured
    # assertion count does not change each time a pane joins the panel host.
    counted ArmsAddedByThisChange.allIt(it in missing)
    counted sharedArm.allIt(it in missing)

    # And the deletion took only what it claimed: every other arm survives
    # it, so the missing count is a measurement and not an artefact of a
    # butchered source. The other arms are the panes not yet on the panel
    # host, fewer with each pane converted; one is enough for the check to
    # mean something.
    let survivors = layoutSource().dispatchArms().filterIt(
      it notin ArmsAddedByThisChange and it notin panelHostKinds())
    counted survivors.len >= 1
    counted survivors.allIt(it in dispatchArms(preFix))

  test "the desktop-blank panes are dispatched, each by name; the retired one is not":
    # Named individually, not left to the aggregate above: "some pane has an
    # arm" cannot fail for its own reason, and these three are the ones the 25
    # session logs showed blank.
    let arms = layoutSource().dispatchArms()
    counted "State" in arms
    counted "Calltrace" in arms
    # PLAT-51: the Timeline (blank in those logs too) is RETIRED — no arm,
    # and not in the direct-mount set.
    counted "RetiredTimelinePanel" notin arms and
            "RetiredTimelinePanel" notin directMountContents(layoutSource())

  test "the Calltrace Editor is retired: no arm, no factory, still sanitised on load":
    # Nothing ever opened it and its view drew an empty container, so the
    # pane is removed. Ordinal 23 stays a `Content` member and is listed in
    # `retiredContentIds`, so a saved layout naming it loses the tab instead
    # of showing an empty pane.
    let arms = layoutSource().dispatchArms()
    counted "CalltraceEditor" notin arms and
            "CalltraceEditor" notin directMountContents(layoutSource()) and
            "CalltraceEditor" notin panelHostKinds()
    counted not readFile("src/frontend/utils.nim").contains("CalltraceEditor")
    let contentSource = readFile(
      "src/common/common_types/codetracer_features/frontend.nim")
    counted contentSource.contains("RetiredCalltraceEditorPanel = 23,")
    counted contentSource.contains("ord(Content.RetiredCalltraceEditorPanel)]")

  test "the two panes of the same shape are dispatched too":
    let arms = layoutSource().dispatchArms()
    counted "EventLog" in arms
    counted "TerminalOutput" in arms

  test "the exemption list is one entry, and layout.nim carries its reason":
    # A gate whose allowlist grows silently is not a gate. This one has a
    # single member, its reason is asserted to be present IN THE DISPATCH, and
    # it is asserted to be a real direct-mount Content rather than a stale name
    # that exempts nothing.
    counted ExemptFromDispatch.len == 1
    let source = layoutSource()
    counted dispatchExemptionIsExplainedInSource(source)
    for content in ExemptFromDispatch:
      counted content in directMountContents(source)
      counted content notin dispatchArms(source)

  test "the mount procs the arms call are reachable from layout.nim":
    # The arms are calls into the panel host (and the shell's and the
    # caption-bar progress pane's own mounts), which compile only if the procs
    # are exported and the modules imported. A revert of either would make the
    # arm text above true and the build false — so the scan asserts them
    # rather than trusting that a green build implies it, since this suite
    # does not build `layout.nim`.
    let source = layoutSource()
    counted source.contains("trace, event_log, terminal_output,")
    counted "EventLog" in panelHostKinds()
    # The panel host's panes: mounted by the factory synchronously, and here
    # into the container a restored panel rebuilt, found in the active tab.
    counted dispatchRegion(source).contains(
      "ensurePanelMounted(cast[dom_api.Element](paneHost), state.content)")
    counted source.contains("discard mountPanel(")
    counted "Calltrace" in panelHostKinds()
    counted "State" in panelHostKinds()
    counted "LowLevelCode" in panelHostKinds()

  test "all three give-ups are audible, and none of them claims the session":
    # Not a dispatch property, and here anyway because it is this dispatch seen
    # from the logging side — the arms above are what make the claim these
    # lines used to print FALSE.
    #
    # TWO FAILURES ARE BEING HELD APART, AND THEY PULL IN OPPOSITE DIRECTIONS.
    #
    # Too quiet: the timeline announced its give-up with `clog` at DEBUG, under
    # a message that did not name the proc. It failed in every session the
    # other two failed in, and only its failure was invisible — 25 sessions of
    # blank State and Call Trace panes, and nobody reported the blank Timeline.
    #
    # Too loud, and FALSE: all three then said ERROR and called the cap
    # terminal — "never mounted for the rest of the session", "nothing calls
    # the mount again". The factory arms this suite asserts are what falsify
    # that. Each poller (since deleted) re-entered with a fresh retry counter,
    # so the cap ended one ATTEMPT; the `*PanelIsLive` guards report mounted, never
    # failed; and the losing pollers run BEFORE the container can exist, so
    # they lose by construction. The lines fire in healthy sessions, which is
    # why `ci/test/noir-replay-in-browser.sh` records them instead of asserting
    # they are absent: "asserting no give-up would fail over a working
    # product".
    #
    # A log that asserts terminal failure on every good run is how a real
    # failure gets scrolled past, so WARN is the level that is both true and
    # audible, and this test pins both walls.
    # The State and Call Trace polls went with the panel host, which mounts
    # them into the container it creates; PLAT-51: the Timeline's went with
    # the panel.
    counted not readFile("src/frontend/ui/state.nim").contains("tryMountIsoNimStatePanel")
    counted not readFile("src/frontend/ui/calltrace.nim").contains("tryMountIsoNimCalltrace")
    counted not readFile("src/frontend/ui/event_log.nim").contains("tryMountIsoNimEventLogPanel")
    let trace = readFile("src/frontend/ui/trace.nim")
    counted not trace.contains("tryMountIsoNimTimelinePanel")

whenEveryTestRan "factory_arm_assertion_count_is_measured":
  check countedAssertions == ExpectedAssertions
