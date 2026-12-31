## The Agent Harbor stories whose view has not landed in a host yet. Test
## support: only the story suites read it.
##
## A story is declared once (`codetracer_stories.nim`) and every host's
## story suite walks the whole declaration, so a story the web draws on the
## day it is declared is a story the GPUI and terminal suites expect to
## draw too. While a front-end's views are built in later steps than its web
## views, the stories of those views are listed here, each list for the
## suite that reads it and the step that empties it:
##
## - `GpuiPendingViews`: the GPUI cover test
##   (`test_ctf_p1b_gpui_views_cover_web_states`), until CTF-P4 step 4;
## - `GpuiLayoutPendingViews`: the GPUI layout lane
##   (`test_ctf_p1b_gpui_capture_matches_web_layout`, and its at-moments
##   companion), until CTF-P4 step 4;
## - `TuiPendingViews`: the terminal cover test
##   (`test_ctf_p1b_tui_views_cover_web_states`), the no-box-borders test and
##   the three hosts' playback agreement, until CTF-P4 step 5.
##
## A suite does not render a pending story as covered: it renders it, and
## a pending story that passes everything the suite checks is a FAILURE
## saying to remove it from the list (`stalePending`), so a list cannot
## outlive the view it waits for. A story that is not listed is checked
## exactly as before; an entry that names no declared story is a failure
## too (`unmatchedPending`), so a renamed story cannot leave a dead entry
## that would later hide another.
##
## An entry can instead be *interim*: the host draws the story today, but
## not as the view the story describes, which the named step adds. Such a
## story is drawn and checked like any covered story, and its failures
## count, so it cannot regress unnoticed; only its committed snapshot waits
## for the step. A suite neither compares nor records that snapshot, and
## fails while one is committed, so no snapshot of the interim drawing can
## be taken for the view's. It is not reported stale by passing, since it
## is expected to pass: the step that adds the view removes the entry and
## takes the snapshot.

import ../stories/codetracer_stories

type
  PendingView* = object
    ## Stories of one surface whose view a host does not draw yet.
    surface*: string
      ## The stories' surface.
    fixture*: string
      ## One story of the surface, by its fixture; "" for every story of it.
    step*: string
      ## The step that adds the view, and so empties this entry.
    interim*: string
      ## How the host draws the story until `step`, for a story it already
      ## draws in a form that is not the view; "" for a story the host has
      ## no view for yet.

const
  TestsSurface = "agent-harbor-tests"
  TraceLinksSurface = "agent-harbor-trace-links"
  TimelineLink = PendingView(surface: "agent-harbor-session-activity", fixture: "link",
                             step: "CTF-P4 step 4")
    ## `TimelineLink`, a story of the session activity timeline that GPUI
    ## draws as plain text: its trace link's own regions (`trace-link-first`,
    ## `trace-button-first`) come with GPUI's trace-link view.

  GpuiPendingViews* = [
    PendingView(surface: TestsSurface, step: "CTF-P4 step 4"),
    PendingView(surface: TraceLinksSurface, step: "CTF-P4 step 4")]
    ## The GPUI cover test's pending stories: the Tests panel and the trace
    ## links, whose GPUI views are CTF-P4 step 4's.
  GpuiLayoutPendingViews* = [
    PendingView(surface: TestsSurface, step: "CTF-P4 step 4"),
    PendingView(surface: TraceLinksSurface, step: "CTF-P4 step 4"),
    TimelineLink]
    ## The GPUI layout lane's: the same, and `TimelineLink`, whose GPUI
    ## capture lays out no trace link until step 4.
  TuiPendingViews* = [
    PendingView(surface: TestsSurface, step: "CTF-P4 step 5"),
    PendingView(surface: TraceLinksSurface, step: "CTF-P4 step 5"),
    PendingView(surface: "agent-harbor-session-activity", fixture: "link",
                step: "CTF-P4 step 5",
                interim: "drawn as plain text until CTF-P4 step 5")]
    ## The terminal's: the Tests panel and the trace links, whose terminal
    ## views are CTF-P4 step 5's; and, as an interim entry, `TimelineLink`,
    ## whose message the terminal draws as plain text (the trace's raw
    ## address, with no link and no focus mark) until CTF-P4 step 5 draws
    ## its trace link. `TimelineLink` is checked as a covered story; step 5
    ## takes its snapshots.

func names(v: PendingView; story: CodeTracerStory): bool =
  ## Whether the entry `v` names `story`.
  v.surface == story.surface and (v.fixture.len == 0 or v.fixture == story.fixture)

func isPending*(views: openArray[PendingView]; story: CodeTracerStory): bool =
  ## Whether `story` is one of the stories `views` lists as having no view
  ## in the host yet (an interim entry's story is drawn: see `isInterim`).
  for v in views:
    if v.interim.len == 0 and v.names(story): return true
  false

func isInterim*(views: openArray[PendingView]; story: CodeTracerStory): bool =
  ## Whether `views` lists `story` as drawn in an interim form, so its
  ## committed snapshot waits for the step that adds its view.
  for v in views:
    if v.interim.len > 0 and v.names(story): return true
  false

func pendingStep*(views: openArray[PendingView]; story: CodeTracerStory): string =
  ## The step that adds `story`'s view ("" when it is not listed).
  for v in views:
    if v.names(story): return v.step
  ""

func pendingSurfaces*(views: openArray[PendingView]): seq[string] =
  ## The surfaces whose every story is pending.
  for v in views:
    if v.interim.len == 0 and v.fixture.len == 0 and v.surface notin result:
      result.add v.surface

func unmatchedPending*(views: openArray[PendingView];
                       section: CodeTracerStorySection): seq[string] =
  ## Each entry that names no declared story: a dead entry, to be removed.
  for v in views:
    var found = false
    for story in section.stories:
      if v.names(story): found = true
    if not found:
      result.add "the pending entry " & v.surface &
                 (if v.fixture.len > 0: "/" & v.fixture else: "") &
                 " names no declared story: remove it from the pending list"

func stalePending*(id, step: string): string =
  ## The failure for a pending story that now passes.
  id & " passes, so its view has landed (it was pending until " & step &
    "): remove it from the pending list"
