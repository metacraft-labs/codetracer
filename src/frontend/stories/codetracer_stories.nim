## The one declaration of CodeTracer's stories.
##
## A story is a named state of a CodeTracer surface: which surface (a panel,
## a shell view, a building-block component or a whole layout), which fixture
## its viewmodel is built over, and how a reviewer finds it. Two review
## surfaces show the same stories:
##
## - StoryBook (`storybook/`). `tools/stories/emit_storybook_stories.nim`
##   writes one CSF file per section into `storybook/stories/generated/` from
##   this list; nothing else declares a StoryBook story.
## - The IsoNim Editor instance (`src/frontend/isonim_editor_codetracer.nim`,
##   `just isonim-editor-codetracer`). It turns each section into an editor
##   story group and each story into a component story.
##
## Both mount a story the same way: `mountCodeTracerStory(container, kind,
## surface, fixture)` in `storybook_components.nim` builds the story's
## viewmodel over its fixture and renders the production IsoNim view. So a
## story added, renamed or removed here changes both surfaces, and neither can
## carry a story the other lacks.
##
## This module is plain data: it compiles natively (for the StoryBook
## generator) and to JavaScript (for the editor and the StoryBook bundle), and
## imports nothing from either surface.

import std/[sets, strutils]
import ./layout_moments

type
  CodeTracerStory* = object
    exportName*: string
      ## The CSF export name. StoryBook derives the story's id and its
      ## sidebar name from it (`FleetSnapshot` -> `...--fleet-snapshot`,
      ## "Fleet Snapshot"), so changing it changes the story's URL.
    name*: string
      ## The story's name in StoryBook and the editor, and the title its frame
      ## shows (the golden-layout tab of a panel story) unless `frameTitle`
      ## names the panel.
    frameTitle*: string
      ## The panel's own name for its golden-layout tab (`Initiatives`),
      ## where the story's name says which state it shows (`Initiatives:
      ## Error`); empty: the story's name (`frameTitleOf`).
    kind*: string
      ## `panel`, `view`, `component` or `layout`: how the surface is framed
      ## (`storybook/stories/lib/surfaces.js` `renderSurface`).
    surface*: string
      ## The surface `mountCodeTracerStory` dispatches on.
    fixture*: string
      ## The fixture the surface's viewmodel is built over.
    check*: string
      ## A named StoryBook play check (`storybook/stories/lib/plays.js`) run
      ## after the default "the surface mounted" check; empty for none.
    state*: string
      ## What the story claims to show: `data` (its surface over realistic
      ## data, the default) or a declared `empty`, `loading` or `error`
      ## state. `storybook/scripts/check-story-render.mjs` (`just
      ## storybook-check-render`) fails a `data` story that renders a
      ## placeholder, an empty panel or a component's empty / loading / error
      ## fallback, and a story that declares a state but does not show it.
    description*: string

  CodeTracerStorySection* = object
    title*: string
      ## The StoryBook title (`CodeTracer/Agent Harbor`); part of every
      ## story id in the section.
    group*: string
      ## The editor's story-group name.
    module*: string
      ## The generated CSF file's stem (`<module>.stories.js`).
    description*: string
    stories*: seq[CodeTracerStory]

const storyKinds* = ["panel", "view", "component", "layout"]
const storyStates* = ["data", "empty", "loading", "error"]
  ## The states a story may declare (`CodeTracerStory.state`).

func story(exportName, name, kind, surface: string; fixture = "populated";
           check = ""; description = ""; state = "data"): CodeTracerStory =
  CodeTracerStory(exportName: exportName, name: name, kind: kind,
                  surface: surface, fixture: fixture, check: check,
                  description: description, state: state)

func panel(exportName, name, surface: string; fixture = "populated";
           check = ""; description = ""; state = "data"): CodeTracerStory =
  story(exportName, name, "panel", surface, fixture, check, description, state)

func sessionActivityStories(): seq[CodeTracerStory] =
  ## The session activity timeline (`agent-harbor-session-activity`): one
  ## session's activity as a cardless timeline, framed as the Agent Activity
  ## panel, over the invented timelines and the invented `session-run`
  ## scenario (`stories/agent_harbor_stories.createSessionActivityStoryVM`).
  ## Every story runs the play check that holds the timeline cardless.
  const surface = "agent-harbor-session-activity"
  const check = "agent-harbor-session-activity"
  func activity(exportName, name, fixture, description: string;
                state = "data"; check = check): CodeTracerStory =
    panel(exportName, name, surface, fixture, check, description, state)
  @[
    activity("SessionActivity", "Session Activity", "populated",
             "A session with every group kind, each group closed: reads, searches, " &
               "shell commands with one failed, edits with their totals, a repeated hook"),
    activity("SessionActivityShort", "Session Activity: Short", "short",
             "A few lines and no group"),
    activity("SessionActivityKinds", "Session Activity: Every Kind", "every-kind",
             "One line of each kind of event, none grouped"),
    activity("SessionActivityGroupOpen", "Session Activity: Group Open", "group-open",
             "The shell commands' group open: its commands one line each"),
    activity("SessionActivityDetails", "Session Activity: Details", "details",
             "An edit's diff and a failed command's arguments and output open, each with Copy"),
    activity("SessionActivityCommandTrace", "Session Activity: Command Trace", "command-trace",
             "The commands' traces open: a pipeline with a failing stage, a long-running " &
               "child, a child that outlives its parent, a command with no trace"),
    activity("SessionActivityRunning", "Session Activity: Running", "running",
             "A command still running inside a group, named on the group line"),
    activity("SessionActivityNeedsInput", "Session Activity: Needs Input", "needs-input",
             "The agent waits on its question"),
    activity("SessionActivityFailed", "Session Activity: Failed", "failed",
             "Failed commands in a group, then the failure the agent stopped on: red once"),
    activity("SessionActivityLong", "Session Activity: Long Session", "long",
             "About four hundred events over twelve turns, with pauses; the list scrolls"),
    activity("SessionActivityReadingBack", "Session Activity: Reading Back", "reading-back",
             "The reader scrolled away while lines arrived: the view holds its place " &
               "and offers the new lines"),
    activity("SessionActivityFocused", "Session Activity: Focused Line", "focused",
             "A group line with the focus"),
    activity("SessionActivityLongNames", "Session Activity: Long Names", "long-names",
             "Long messages wrap; long paths are cut in their middle, long commands at their end"),
    activity("SessionActivityFilter", "Session Activity: Filtered", "filter",
             "The list filter keeps the lines that name the upload client"),
    activity("SessionActivityAgainstCards", "Session Activity: Against The Cards",
             "against-cards",
             "The same session's events as the cardless timeline and as today's " &
               "Agent Activity cards, side by side",
             check = "agent-harbor-session-activity-against-cards"),
    activity("SessionActivityEmpty", "Session Activity: Empty", "empty",
             "A session with no events yet", state = "empty"),
    activity("SessionActivityLoading", "Session Activity: Loading", "loading",
             "Waiting for the session's events", state = "loading"),
    activity("SessionActivityError", "Session Activity: Error", "error",
             "The session's events could not be read", state = "error"),
    activity("SessionActivityUnresolvable", "Session Activity: Unresolvable Session",
             "unresolvable",
             "A session the server does not hold: it says so, never an empty timeline",
             state = "error"),
    # CTF-P4: a trace link and a file link in an agent's message, drawn by
    # the trace-link view inside this timeline (the session activity view's
    # link renderer); the line's text and copy are as without the links.
    activity("TimelineLink", "Session Activity: Trace Link", "link",
             "An agent's message with a trace link and a file link, the trace link " &
               "focused by the keyboard; the line reads and copies as without them",
             check = "agent-harbor-timeline-link"),
    activity("SessionActivityPlayback", "Session Activity: Playback", "playback-session-run",
             "One session's work event by event while another session's events interleave; " &
               "its first frame is before the session's first event",
             state = "empty", check = "agent-harbor-session-activity-playback"),
    activity("SessionActivityPlaybackExpanded", "Session Activity: Playback, Group Open",
             "playback-session-run+expanded",
             "The same, with the shell group opened when it forms and kept open while " &
               "lines arrive below it",
             state = "empty", check = "agent-harbor-session-activity-playback"),
  ]

func suggestedActionsStories(): seq[CodeTracerStory] =
  ## The suggested UI actions (`agent-harbor-suggested-actions`, CTF-P2c step
  ## 3): the drained-field session's timeline, framed as the Agent Activity
  ## panel, with an agent's suggested actions in a block at its end, and the
  ## line the timeline keeps once they are decided
  ## (`stories/agent_harbor_suggested_actions_stories.nim`, over the CTF-P2L
  ## project). Every story runs its play check, which holds the block's facts.
  const surface = "agent-harbor-suggested-actions"
  func suggested(exportName, name, fixture, description: string): CodeTracerStory =
    panel(exportName, name, surface, fixture, "agent-harbor-suggested-actions-" & fixture,
          description)
  @[
    suggested("SuggestedActionsOne", "Suggested Actions: One", "one",
              "The agent suggests one UI action: its reason, the action checked, " &
                "Approve and Dismiss"),
    suggested("SuggestedActions", "Suggested Actions: Several", "several",
              "Three suggested actions, each with its check box, all checked"),
    suggested("SuggestedActionsPartial", "Suggested Actions: One Unchecked", "partial",
              "The operator unchecked the second action: it is dimmed and the " &
                "button reads Approve 2 of 3"),
    suggested("SuggestedActionsUnsupported", "Suggested Actions: One CodeTracer Cannot Perform",
              "unsupported",
              "An action CodeTracer cannot perform: unchecked, disabled, with its reason"),
    suggested("SuggestedActionsApproved", "Suggested Actions: Approved", "approved",
              "Two actions approved: the timeline's line Approved 2 UI actions, each " &
                "outcome under it"),
    suggested("SuggestedActionsDismissed", "Suggested Actions: Dismissed", "dismissed",
              "The suggestion dismissed: the quiet line Dismissed 2 suggested UI actions"),
    suggested("SuggestedActionsAutoApproved", "Suggested Actions: Auto-Approved",
              "auto-approved",
              "An action the operator's configuration auto-approves: no block, the line " &
                "Ran 1 UI action with a quiet auto-approved, its outcome under it"),
  ]

func controlCenterStories(): seq[CodeTracerStory] =
  ## The control center (`agent-harbor-control-center`, CTF-P2c step 4): the
  ## tab that fills the window to launch tasks and initiatives and to show
  ## every initiative with the sessions waiting for the operator
  ## (`stories/agent_harbor_control_center_stories.nim`, over the CTF-P2L
  ## project). Its narrow state is `ControlCenter` at the sidebar size. Every
  ## story runs its play check, which holds the control center's facts.
  const surface = "agent-harbor-control-center"
  func center(exportName, name, fixture, description: string;
              state = "data"): CodeTracerStory =
    story(exportName, name, "view", surface, fixture,
          "agent-harbor-control-center-" & fixture, description, state)
  @[
    center("ControlCenter", "Control Center", "populated",
           "Launch on the left (New task, For, the form, recent launches); every " &
             "initiative and the sessions waiting for you on the right; one column, " &
             "launch first, at the sidebar size"),
    center("ControlCenterEmpty", "Control Center: Empty Fleet", "empty",
           "No initiative and no session: the launch form and No initiatives yet.",
           state = "empty"),
    center("ControlCenterLaunching", "Control Center: Launching", "launching",
           "Launch pressed for a task for Shield model hardening, Agent Harbor not " &
             "answering yet: the form locked, Launch busy, Launching... under it"),
    center("ControlCenterLaunched", "Control Center: Launched", "launched",
           "A task launched for Shield model hardening: Agent Harbor's notice under " &
             "the form, the form ready for the next one, the new session queued " &
             "under its initiative"),
    center("ControlCenterLaunchFailed", "Control Center: Launch Failed", "launch-failed",
           "Agent Harbor refused a launch: Could not launch under the form, the " &
             "instruction back in the field to try again"),
    center("ControlCenterLoading", "Control Center: Loading", "loading",
           "The initiatives not answered yet; the launch form ready", state = "loading"),
    center("ControlCenterError", "Control Center: Error", "error",
           "The server cannot be reached: the error where the overview goes; the " &
             "launch form ready", state = "error"),
    story("ControlCenterPlayback", "Control Center: Playback", "view", surface,
          "playback-front-ends", "agent-harbor-playback",
          "The front-ends scenario: sessions start, wait for you and end, the " &
            "initiatives and the waiting list following them"),
  ]

func gazeStories(): seq[CodeTracerStory] =
  ## The status line's gaze mark (`agent-harbor-status-gaze`, CTF-P2c step
  ## 4): the window's status line with the mark at the start of its
  ## right-hand zone, under the control center as L7 shows it
  ## (`stories/agent_harbor_gaze_stories.nim`). Off is the control: no mark
  ## (tracking is opt-in, study D66).
  const surface = "agent-harbor-status-gaze"
  func gaze(exportName, name, fixture, description: string): CodeTracerStory =
    story(exportName, name, "view", surface, fixture,
          "agent-harbor-status-gaze-" & fixture, description)
  @[
    gaze("StatusGazeOff", "Status Line: Gaze Off", "off",
         "Gaze tracking off: no mark in the status line under the control center"),
    gaze("StatusGazeTracking", "Status Line: Gaze Tracking", "tracking",
         "Gaze tracked: the eye and Gaze in the quiet role; its tooltip names the " &
           "key that pauses it"),
    gaze("StatusGazePaused", "Status Line: Gaze Paused", "paused",
         "Gaze paused: the eye struck through and Gaze paused; its tooltip names " &
           "the key that resumes it"),
  ]

func processSwitcherStories(): seq[CodeTracerStory] =
  ## A multi-process recording's session tab with its process switcher
  ## (`agent-harbor-process-switcher`, CTF-P2c step 5, study §2.6 and D25):
  ## the recording switcher's numbered buttons for its processes, over the
  ## invented `envelope-flow` recording
  ## (`stories/agent_harbor_process_switcher_stories.nim`).
  const surface = "agent-harbor-process-switcher"
  func ps(exportName, name, fixture, description: string): CodeTracerStory =
    story(exportName, name, "view", surface, fixture,
          "agent-harbor-process-switcher-" & fixture, description)
  @[
    ps("ProcessSwitcher", "Process Switcher", "three",
       "A multi-process recording's tab with its processes 1 2 3; each button's " &
         "tooltip names the process, its pid and binary"),
    ps("ProcessSwitcherCorrelation", "Process Switcher: Correlation Marker", "correlation",
       "A correlation marker at the front end leads to the back end: process 2 is " &
         "ringed until the reader goes there"),
    ps("ProcessSwitcherMany", "Process Switcher: Many Processes", "many",
       "Eight processes: five buttons and +3, which carries the failed worker's " &
         "error severity"),
    ps("ProcessSwitcherManyRinged", "Process Switcher: Ringed Behind +N", "many-ringed",
       "Eight processes; the marker leads to the sixth worker, behind +N: the chip " &
         "carries the ring"),
    ps("ProcessSwitcherLoading", "Process Switcher: Loading and Missing", "loading-and-missing",
       "The back end's trace still loading, the worker's missing from the bundle"),
  ]

func sessionsBarStories(): seq[CodeTracerStory] =
  ## The Agent Harbor sessions bar's frames (`agent-harbor-sessions-bar`):
  ## a whole window with an empty body, its top bar and its status line,
  ## with the session tabs where the `sessionsBar:` setting puts them and
  ## doing what `sessionsBarOverflow:` says when they do not fit
  ## (`stories/agent_harbor_sessions_bar_stories.nim`). Every story runs the
  ## play check that holds the bar's tabs to the shared fit: the rows beyond
  ## their bar, never split from the line, no more than the cap (three in a
  ## window, two in a terminal), and the active tab always drawn; and the
  ## inbox group last on the line (in the docked list's head under `panel`),
  ## its width kept clear of every tab, with one Previous / Next pair in the
  ## window.
  const surface = "agent-harbor-sessions-bar"
  func frame(exportName, name, fixture, description: string): CodeTracerStory =
    story(exportName, name, "view", surface, fixture, "sessions-bar-frame", description)
  @[
    frame("SessionsBarBottom", "Sessions Bar: Bottom", "bottom",
          "The default: the session tabs in the status line, after its own words"),
    frame("SessionsBarTop", "Sessions Bar: Top", "top",
          "The session tabs in the top bar, between the omnibox and the window buttons"),
    frame("SessionsBarPanel", "Sessions Bar: Panel", "panel",
          "The sessions docked as a list on the window's left; neither bar draws a tab"),
    frame("SessionsBarBottomRows", "Sessions Bar: Bottom Rows", "bottom-rows",
          "Forty sessions: the most rows the bar takes, below the status line, the " &
            "last ending in +N"),
    frame("SessionsBarTopRows", "Sessions Bar: Top Rows", "top-rows",
          "Forty sessions: the most rows the bar takes, above the debugger's controls, " &
            "the last ending in +N"),
    frame("SessionsBarBottomPopup", "Sessions Bar: Bottom Popup", "bottom-popup",
          "Forty sessions on one line in the status line: the tabs that fit, the active " &
            "one among them, then +N"),
    frame("SessionsBarTopPopup", "Sessions Bar: Top Popup", "top-popup",
          "Forty sessions on one line in the top bar: the tabs that fit, the active one " &
            "among them, then +N"),
    frame("SessionsBarInboxEmpty", "Sessions Bar: Inbox Empty", "empty-inbox",
          "Nothing waits in the inbox: the bell muted with no count, Previous and Next " &
            "disabled, the group still at the line's end"),
    frame("SessionsBarInboxAfterNext", "Sessions Bar: Inbox After Next", "inbox-after-next",
          "Next pressed twice: the bell's tooltip says where the reader is in the inbox " &
            "(2 of N), Previous and Next enabled"),
  ]

func testsStories(): seq[CodeTracerStory] =
  ## The Tests panel (`agent-harbor-tests`, CTF-P4): a change's tests by
  ## platform, the Test Results pane in its Agent Harbor mode, over the
  ## invented test runs of the relay backpressure session and the invented
  ## `test-run` scenario; and the trace links (`agent-harbor-trace-links`):
  ## the same session's timeline framed as the Agent Activity panel, its
  ## links and its test-run summary item
  ## (`stories/agent_harbor_tests_stories.nim`). Every write a story's reader
  ## makes goes to the scripted action source and nowhere else. Every story
  ## runs its play check: the rows cardless (with planted controls), the form
  ## controls the design system's, and the facts the story shows.
  func t(exportName, name, fixture, description: string; state = "data";
         check = "agent-harbor-tests-rows"): CodeTracerStory =
    panel(exportName, name, "agent-harbor-tests", fixture, check, description, state)
  func l(exportName, name, fixture, description: string;
         check = "agent-harbor-trace-links"): CodeTracerStory =
    panel(exportName, name, "agent-harbor-trace-links", fixture, check, description)
  @[
    t("Tests", "Tests", "populated",
      "A change's twelve tests by file on three platforms, not run yet: each platform's " &
        "Switch, its backend and whether it can record; Run and Record with its mode"),
    t("TestsRunning", "Tests: Running", "running",
      "A run under way: Linux and macOS running on their backends, Windows queued; " &
        "marks fill in as tests finish; Cancel run"),
    t("TestsRecordWaiting", "Tests: Record Waiting", "record-waiting",
      "Run pressed and still being sent: the header's Run says Sending, and each " &
        "platform's Record says in words that it waits behind it"),
    t("TestsFinished", "Tests: Finished", "finished",
      "A finished run: the counts in the headline and per platform, one failure"),
    t("TestsSplitResult", "Tests: Split Result", "split",
      "A test that passes on Linux and fails on Windows: one row, two marks"),
    t("TestsReused", "Tests: Reused", "reused",
      "Results reused from a certified run: reused chips with no duration, the backend named"),
    t("TestsRecording", "Tests: Recording", "recording",
      "The failing test being recorded on Linux; on macOS, where it passed, the open " &
        "control records and opens"),
    t("TestsRecorded", "Tests: Recorded", "recorded",
      "A kept trace's open control in its row; a test whose recording was not kept, " &
        "opened, says so"),
    t("TestsRecordedShift", "Tests: Recorded, Shift Held", "recorded-shift",
      "Shift held: the kept trace's control records again, then opens, and its tooltip says so"),
    t("TestsRowOpen", "Tests: Row Open", "row-open",
      "A failure opened to each platform: the message, where it is, the last output; " &
        "an errored test with its platform's diagnostic",
      check = "agent-harbor-tests-row-open"),
    t("TestsCancelConfirm", "Tests: Cancel, Confirm", "cancel-confirm",
      "Cancel run pressed: the panel asks before anything is sent, Cancel run or Keep running",
      check = "agent-harbor-tests-cancel-confirm"),
    t("TestsCancelling", "Tests: Cancelling", "cancelling",
      "The cancel confirmed and not answered yet: Cancelling"),
    t("TestsCancelled", "Tests: Cancelled", "cancelled",
      "A cancelled run: unfinished tests cancelled, finished ones keep their results"),
    t("TestsRefused", "Tests: Run Refused", "refused-unpushed",
      "The run refused: the change's commit is on no remote the executors can reach",
      check = "agent-harbor-tests-refused"),
    t("TestsStreamLost", "Tests: Events Lost", "stream-lost",
      "The run's event stream lost: the panel says so and keeps what it had"),
    t("TestsPlatforms", "Tests: Platforms", "platforms",
      "The platform strip with its legend open: every mark, chip and backend with its meaning"),
    t("TestsRecordDisabled", "Tests: Record Disabled", "record-disabled",
      "A platform with no recorder: its Record disabled, the reason in its tooltip",
      check = "agent-harbor-tests-record-disabled"),
    t("TestsUnservable", "Tests: Platform Not Served", "unservable",
      "A platform no backend serves: Run refused on it by name",
      check = "agent-harbor-tests-refused"),
    t("TestsOnePlatform", "Tests: One Platform", "one-platform",
      "A fleet that offers one platform: one column"),
    t("TestsNoPlatform", "Tests: No Platform", "no-platform",
      "No platform offered: the panel says what would fill it", "empty",
      check = "agent-harbor-tests"),
    t("TestsDiscovering", "Tests: Discovering", "discovering",
      "A platform still discovering its tests: its strip says so"),
    t("TestsDiscoveryFailed", "Tests: Discovery Failed", "discovery-failed",
      "A platform whose discovery failed: its diagnostic under its name"),
    t("TestsNotInCatalog", "Tests: Not In The Catalog", "not-in-catalog",
      "A plan's Verification entries no catalog test matches, under their milestone, " &
        "with no Run or Record",
      check = "agent-harbor-tests-not-in-catalog"),
    t("TestsFiltered", "Tests: Filtered", "filtered",
      "The failing tests whose names hold `metric`"),
    t("TestsLong", "Tests: Long Catalog", "long",
      "Three hundred and twenty tests in many files; the list scrolls"),
    t("TestsLongKeyboard", "Tests: Long Catalog, Keyboard Far Down", "long-keyboard",
      "The keyboard on the last test's first cell, far down the list, which is " &
        "scrolled to keep it in view",
      check = "agent-harbor-tests-keyboard"),
    t("TestsSelected", "Tests: Selected", "selected",
      "One test selected, as the Changes panel opens it"),
    t("TestsEmpty", "Tests: Empty", "empty",
      "A change with no tests: the panel says what would fill it", "empty",
      check = "agent-harbor-tests"),
    t("TestsLoading", "Tests: Loading", "loading",
      "Waiting for the platforms and the catalog", "loading", check = "agent-harbor-tests"),
    t("TestsError", "Tests: Error", "error",
      "The platforms could not be read, with Retry", "error", check = "agent-harbor-tests"),
    t("TestsPlayback", "Tests: Playback", "playback-test-run",
      "One run of the change's tests on three platforms, event by event: started, " &
        "first results, reused, recording, recorded, cancelled",
      check = "agent-harbor-tests-playback"),
    l("TraceLink", "Trace Link", "one-link",
      "An agent's message with a trace link: its short label, Load trace and Download"),
    l("TraceLinkMany", "Trace Link: Many", "many-links",
      "Two traces in one message, an https one on the session's server among them"),
    l("TraceLinkMalformed", "Trace Link: Malformed", "malformed",
      "Text that looks like trace links and is not: plain text, each with its reason",
      check = "agent-harbor-trace-links-malformed"),
    l("TraceLinkConnecting", "Trace Link: Connecting", "connecting",
      "Load trace pressed: connecting to the replay",
      check = "agent-harbor-trace-links-connecting"),
    l("TraceLinkReplaying", "Trace Link: Replaying", "replaying",
      "The replay running: Show trace", check = "agent-harbor-trace-links-replaying"),
    l("TraceLinkUnavailable", "Trace Link: Replay Unavailable", "unavailable",
      "No replay host is free: the reason and Retry",
      check = "agent-harbor-trace-links-unavailable"),
    l("TraceLinkGone", "Trace Link: Trace Gone", "gone",
      "A trace that is no longer stored: the reason and no Retry",
      check = "agent-harbor-trace-links-gone"),
    l("TraceLinkDownload", "Trace Link: Downloaded", "download",
      "Download pressed and answered: the saved file's name",
      check = "agent-harbor-trace-links-download"),
    l("TraceLinkDownloadFailed", "Trace Link: Download Failed", "download-failed",
      "Download refused: the reason, and Download again",
      check = "agent-harbor-trace-links-download-failed"),
    l("TraceLinkTestRun", "Trace Link: Test Run", "summary",
      "The session's test runs as cardless timeline items with their counts and " &
        "Open in Test Results"),
    l("TraceLinkTestRunOpen", "Trace Link: Test Run Open", "summary-open",
      "The recorded run open with both tests open: the failure with its trace's " &
        "button, and the test whose recording was not kept"),
    l("TraceLinkFiles", "Trace Link: Files", "file-links",
      "The files a message names: one target, several (its menu open), missing, a directory"),
    l("TraceLinkLocalRecording", "Trace Link: Local Recording", "local-recording",
      "A local recording and a fleet trace in one message, each with its own label; " &
        "Open recording pressed asks the host to open it",
      check = "agent-harbor-trace-links-local"),
  ]

func agentHarborSection(): CodeTracerStorySection =
  ## CodeTracer as an Agent Harbor front-end: the prototypes of the panels
  ## that show an Agent Harbor fleet, over the viewmodels of
  ## nim-agents-isonim-viewmodels fed through its data-source seam
  ## (`src/frontend/stories/agent_harbor_stories.nim`). Inventory items
  ## INV-P2-01, INV-P2-12 (the fleet list); INV-C-01 to INV-C-06, INV-D-01,
  ## INV-D-02 (sessions as tabs, in the strip, the sidebar and docked);
  ## INV-D-04, INV-P2-26 (initiatives); INV-D-05, INV-P2-44 (initiative
  ## progress); INV-C-20 to INV-C-24, INV-C-40, INV-P2-30 to INV-P2-34,
  ## INV-P2-42, INV-P2-61 (the omnibox composer, CTF-P2c); INV-C-25 to
  ## INV-C-31, INV-P2-38 (its result commands and search);
  ## INV-C-38 (an agent's suggested UI actions, CTF-P2c step 3);
  ## INV-C-37 (the control center) and INV-C-40 (the gaze mark), CTF-P2c
  ## step 4; INV-C-33's multi-process half (the process switcher), CTF-P2c
  ## step 5.
  CodeTracerStorySection(
    title: "CodeTracer/Agent Harbor",
    group: "Agent Harbor",
    module: "AgentHarbor",
    description: "Prototypes of the panels that show an Agent Harbor fleet",
    stories: @[
      panel("FleetSnapshot", "Fleet Snapshot", "agent-harbor-fleet",
            "snapshot", "agent-harbor-fleet-snapshot",
            "Every session of the captured fleet, those waiting for a person first"),
      panel("FleetNeedsInput", "Fleet: Needs Input", "agent-harbor-fleet",
            "needs-input", "agent-harbor-fleet-needs-input",
            "The snapshot under the needs-input filter"),
      panel("FleetFailed", "Fleet: Failed", "agent-harbor-fleet",
            "failed", "agent-harbor-fleet-failed",
            "The snapshot under the failed filter"),
      panel("FleetSelected", "Fleet: Selected Session", "agent-harbor-fleet",
            "selected", "agent-harbor-fleet-selected",
            "The snapshot with its first session selected"),
      panel("FleetLoading", "Fleet: Loading", "agent-harbor-fleet",
            "loading", "agent-harbor-fleet-loading",
            "Waiting for the server's first answer",
            state = "loading"),
      panel("FleetError", "Fleet: Error", "agent-harbor-fleet",
            "error", "agent-harbor-fleet-error",
            "The server could not be reached",
            state = "error"),
      panel("FleetEmpty", "Fleet: Empty", "agent-harbor-fleet",
            "empty", "agent-harbor-fleet-empty",
            "A server with no sessions",
            state = "empty"),
      panel("FleetFilteredEmpty", "Fleet: Filter Leaves Nothing", "agent-harbor-fleet",
            "filtered-empty", "agent-harbor-fleet-filtered-empty",
            "The working set under the Queued filter: no session matches",
            state = "empty"),
      panel("FleetExpanded", "Fleet: Activity Unfolded", "agent-harbor-fleet",
            "expanded", "agent-harbor-fleet-expanded",
            "The snapshot with one row's activity lines unfolded"),
      story("SessionTabsSingleLine", "Session Tabs: One Line", "view", "agent-harbor-session-tabs", "single-line",
            "agent-harbor-session-tabs",
            "The working set as tabs on one line, the rest in the overflow menu"),
      story("SessionTabsActiveOverflowed", "Session Tabs: Active Tab From The Overflow", "view", "agent-harbor-session-tabs", "single-line-active-late",
            "agent-harbor-session-tabs-active",
            "A late tab active (it takes the last visible place); the overflow menu open"),
      # The same menu over a panel's ground rather than the window's: a panel
      # lies under the caption bar, as in the shell, where the menu drops over
      # whichever panel is below the bar.
      story("SessionTabsMenuOverPanel", "Session Tabs: Overflow Menu Over A Panel", "view",
            "agent-harbor-session-tabs", "menu-over-panel",
            "agent-harbor-session-tabs-active",
            "The overflow menu opening over the panel under the caption bar"),
      story("SessionTabsMultiLine", "Session Tabs: Several Lines", "view", "agent-harbor-session-tabs", "multi-line",
            "agent-harbor-session-tabs-multi",
            "The working set wrapping onto several lines"),
      story("SessionTabsSingleLineOverflow", "Session Tabs: One Line, 40 Sessions", "view", "agent-harbor-session-tabs", "single-line-40",
            "agent-harbor-session-tabs-overflow",
            "Forty invented sessions over five initiatives on one line"),
      story("SessionTabsMultiLineOverflow", "Session Tabs: Several Lines, 40 Sessions", "view", "agent-harbor-session-tabs", "multi-line-40",
            "agent-harbor-session-tabs-multi-overflow",
            "Forty invented sessions over five initiatives, wrapped"),
      story("SessionTabsLongNames", "Session Tabs: Long Names", "view", "agent-harbor-session-tabs", "long-names",
            "agent-harbor-session-tabs",
            "Invented sessions with very long titles"),
      story("SessionTabsNeedsInputWins", "Session Tabs: Every Wait Needs Input", "view", "agent-harbor-session-tabs", "needs-input-wins",
            "agent-harbor-session-tabs",
            "The other effective-status policy: an ended turn reads needs input too"),
      story("SessionTabsFocusedInitiative", "Session Tabs: Initiative Focused", "view", "agent-harbor-session-tabs", "focused-initiative",
            "agent-harbor-session-tabs-focus",
            "An initiative selected: its tabs highlighted, its first active"),
      story("SessionTabsEmpty", "Session Tabs: Empty", "view", "agent-harbor-session-tabs", "empty",
            "agent-harbor-session-tabs-empty",
            "A server with no sessions",
            state = "empty"),
      story("SessionTabsLoading", "Session Tabs: Loading", "view", "agent-harbor-session-tabs", "loading",
            "agent-harbor-session-tabs-loading",
            "Waiting for the server's first answer",
            state = "loading"),
      story("SessionTabsError", "Session Tabs: Error", "view", "agent-harbor-session-tabs", "error",
            "agent-harbor-session-tabs-error",
            "The server could not be reached",
            state = "error"),
      story("SessionListSidebar", "Session List: Sidebar", "view", "agent-harbor-session-list", "sidebar",
            "agent-harbor-session-list",
            "The tabs as a sidebar list, grouped by initiative"),
      story("SessionListSidebarUngrouped", "Session List: Sidebar, Ungrouped", "view", "agent-harbor-session-list", "sidebar-ungrouped",
            "agent-harbor-session-list",
            "The sidebar in launch order, no groups"),
      story("SessionListSidebarCollapsed", "Session List: Sidebar Collapsed", "view", "agent-harbor-session-list", "sidebar-collapsed",
            "agent-harbor-session-list-collapsed",
            "The sidebar collapsed to a rail of status marks"),
      story("SessionListSidebarOverflow", "Session List: Sidebar, 40 Sessions", "view", "agent-harbor-session-list", "sidebar-40",
            "agent-harbor-session-list",
            "Forty invented sessions over five initiatives; the list scrolls"),
      story("SessionListDocked", "Session List: Docked", "panel", "agent-harbor-session-list", "docked",
            "agent-harbor-session-list",
            "The tabs docked as a panel"),
      story("SessionListDockedOverflow", "Session List: Docked, 40 Sessions", "panel", "agent-harbor-session-list", "docked-40",
            "agent-harbor-session-list",
            "Forty invented sessions docked as a panel"),
      story("InitiativeTabs", "Initiative Tabs", "view", "agent-harbor-initiative-tabs", "tabs",
            "agent-harbor-initiative-tabs",
            "One tab per initiative with its state and n/m milestones; the active one with its recordings"),
      story("InitiativeTabsPopup", "Initiative Tabs: Progress Popup", "view", "agent-harbor-initiative-tabs", "popup",
            "agent-harbor-initiative-tabs-popup",
            "The first initiative's progress popup, as on hover"),
      # The same popup over a panel's ground rather than the window's: a
      # panel lies under the caption bar, as in the shell, where the popup
      # drops over whichever panel is below the bar.
      story("InitiativeTabsPopupOverPanel", "Initiative Tabs: Popup Over A Panel", "view",
            "agent-harbor-initiative-tabs", "popup-over-panel",
            "agent-harbor-initiative-tabs-popup",
            "The progress popup opening over the panel under the caption bar"),
      story("InitiativeTabsElsewhere", "Initiative Tabs: Sessions Started Elsewhere", "view", "agent-harbor-initiative-tabs", "elsewhere",
            "agent-harbor-initiative-tabs-elsewhere",
            "The [N agent harbor sessions] menu open"),
      story("InitiativeTabsElsewhereOverPanel", "Initiative Tabs: Elsewhere Menu Over A Panel", "view",
            "agent-harbor-initiative-tabs", "elsewhere-over-panel",
            "agent-harbor-initiative-tabs-elsewhere",
            "The [N agent harbor sessions] menu opening over the panel under the caption bar"),
      story("InitiativeTabsNext", "Initiative Tabs: Next Session", "view", "agent-harbor-initiative-tabs", "next",
            "agent-harbor-initiative-tabs-inbox",
            "Next taken: the first waiting session in view, its position in the inbox"),
      story("InitiativeTabsAutoSwitch", "Initiative Tabs: Auto-Switch", "view", "agent-harbor-initiative-tabs", "auto-switch",
            "agent-harbor-initiative-tabs-inbox",
            "Auto-switch on: after the instruction, the next waiting session came up"),
      story("InitiativeTabsRecordingsMany", "Initiative Tabs: Many Recordings", "view", "agent-harbor-initiative-tabs", "recordings-many",
            "agent-harbor-initiative-tabs-recordings",
            "Twelve recordings: five buttons and +7 on a wide bar, the active one and +11 on a compact one; one loading, one failed, one missing"),
      story("InitiativeTabsOverflow", "Initiative Tabs: 40 Sessions Over 5", "view", "agent-harbor-initiative-tabs", "overflow-40",
            "agent-harbor-initiative-tabs",
            "Five invented initiatives and forty sessions"),
      story("InitiativeTabsOverflowMenuOverPanel", "Initiative Tabs: Overflow Menu Over A Panel", "view",
            "agent-harbor-initiative-tabs", "overflow-menu-over-panel",
            "agent-harbor-initiative-tabs-overflow-menu",
            "Forty invented sessions over five initiatives, the +N menu opening over the panel under the caption bar"),
      # The menu hangs from its chip; with the chip near the window's left
      # edge (a narrow bar draws only the short active tab before it), it
      # shifts right only as far as the window requires.
      story("InitiativeTabsOverflowMenuNearLeft", "Initiative Tabs: Overflow Menu Near The Left Edge", "view",
            "agent-harbor-initiative-tabs", "overflow-menu-near-left",
            "agent-harbor-initiative-tabs-overflow-menu",
            "Forty invented sessions over five initiatives, the shortest-named one active and the +N menu open"),
      story("InitiativeTabsLongNames", "Initiative Tabs: Long Names", "view", "agent-harbor-initiative-tabs", "long-names",
            "agent-harbor-initiative-tabs",
            "Invented initiatives with very long names"),
      story("InitiativeTabsRealPlans", "Initiative Tabs: Real Plans", "view", "agent-harbor-initiative-tabs", "real",
            "agent-harbor-initiative-tabs",
            "The real running plans and the real fleet sessions: Agent Harbor reports no session's plan yet, so only the capturing host's own session is associated (with the CodeTracer plan)"),
      story("InitiativeTabsEmpty", "Initiative Tabs: Empty", "view", "agent-harbor-initiative-tabs", "empty",
            "agent-harbor-initiative-tabs-empty",
            "No initiative is running",
            state = "empty"),
      story("InitiativeTabsLoading", "Initiative Tabs: Loading", "view", "agent-harbor-initiative-tabs", "loading",
            "agent-harbor-initiative-tabs-loading",
            "Waiting for the server's first answer",
            state = "loading"),
      story("InitiativeTabsError", "Initiative Tabs: Error", "view", "agent-harbor-initiative-tabs", "error",
            "agent-harbor-initiative-tabs-error",
            "The server could not be reached",
            state = "error"),
      story("SessionListSidebarTreeFolded", "Session List: Initiatives Tree, Folded", "view", "agent-harbor-session-list", "sidebar-tree-folded",
            "agent-harbor-session-list-tree",
            "The sidebar as the initiatives tree, its first two nodes folded"),
      story("SessionListEmpty", "Session List: Empty", "view", "agent-harbor-session-list", "empty",
            "agent-harbor-session-list-empty",
            "A server with no sessions",
            state = "empty"),
      story("SessionListLoading", "Session List: Loading", "view", "agent-harbor-session-list", "loading",
            "agent-harbor-session-list-loading",
            "Waiting for the server's first answer",
            state = "loading"),
      story("SessionListError", "Session List: Error", "view", "agent-harbor-session-list", "error",
            "agent-harbor-session-list-error",
            "The server could not be reached",
            state = "error"),
      panel("Initiatives", "Initiatives", "agent-harbor-initiatives", "populated",
            "agent-harbor-initiatives",
            "The running initiatives of the captured plans and their sessions"),
      panel("InitiativesSelected", "Initiatives: Selected", "agent-harbor-initiatives", "selected",
            "agent-harbor-initiatives-selected",
            "The initiative most sessions work on, selected"),
      panel("InitiativesOverflow", "Initiatives: 40 Sessions Over 5", "agent-harbor-initiatives", "overflow-40",
            "agent-harbor-initiatives",
            "Five invented initiatives with forty sessions"),
      panel("InitiativesLongNames", "Initiatives: Long Names", "agent-harbor-initiatives", "long-names",
            "agent-harbor-initiatives",
            "Invented initiatives and sessions with very long names"),
      panel("InitiativesRealPlans", "Initiatives: Real Plans", "agent-harbor-initiatives", "real",
            "agent-harbor-initiatives",
            "The real running plans and the real fleet sessions; only the capturing host's own session is associated with a plan (Agent Harbor reports no association yet)"),
      panel("InitiativesEmpty", "Initiatives: Empty", "agent-harbor-initiatives", "empty",
            "agent-harbor-initiatives-empty",
            "A server with no running initiative",
            state = "empty"),
      panel("InitiativesLoading", "Initiatives: Loading", "agent-harbor-initiatives", "loading",
            "agent-harbor-initiatives-loading",
            "Waiting for the server's first answer",
            state = "loading"),
      panel("InitiativesError", "Initiatives: Error", "agent-harbor-initiatives", "error",
            "agent-harbor-initiatives-error",
            "The server could not be reached",
            state = "error"),
      panel("InitiativeProgress", "Initiative Progress", "agent-harbor-initiative-progress", "current",
            "agent-harbor-progress",
            "The progress of the initiative most sessions work on"),
      panel("InitiativeProgressBlocked", "Initiative Progress: Blocked Milestone", "agent-harbor-initiative-progress", "blocked",
            "agent-harbor-progress-blocked",
            "An initiative with a blocked milestone"),
      panel("InitiativeProgressEvent", "Initiative Progress: Milestone Completed", "agent-harbor-initiative-progress", "progress-event",
            "agent-harbor-progress",
            "After a progress event: the current milestone completed"),
      panel("InitiativeProgressLongNames", "Initiative Progress: Long Names", "agent-harbor-initiative-progress", "long-names",
            "agent-harbor-progress",
            "An invented initiative with very long milestone titles"),
      panel("InitiativeProgressNoSummary", "Initiative Progress: No Summary", "agent-harbor-initiative-progress", "no-summary",
            "agent-harbor-progress",
            "A plan that states no executive summary"),
      panel("InitiativeProgressRealPlan", "Initiative Progress: Real Plan", "agent-harbor-initiative-progress", "real-plan",
            "agent-harbor-progress",
            "A real running plan's progress (the CodeTracer plan, the one a real session runs)"),
      panel("InitiativeProgressUnknown", "Initiative Progress: Unknown Initiative", "agent-harbor-initiative-progress", "unknown",
            "agent-harbor-progress-empty",
            "An initiative the server does not know",
            state = "empty"),
      panel("InitiativeProgressLoading", "Initiative Progress: Loading", "agent-harbor-initiative-progress", "loading",
            "agent-harbor-progress-loading",
            "Waiting for the server's first answer",
            state = "loading"),
      panel("InitiativeProgressError", "Initiative Progress: Error", "agent-harbor-initiative-progress", "error",
            "agent-harbor-progress-error",
            "The server could not be reached",
            state = "error"),
      # Playback stories (`agent_harbor_playback.nim`): each surface over a
      # synthetic scenario replayed on a clock, which the story host's chrome
      # plays, pauses, steps and seeks. Each opens at the scenario's first
      # frame (a host can open it at a named moment instead).
      story("SessionTabsPlayback", "Session Tabs: Playback", "view",
            "agent-harbor-session-tabs", "playback-front-ends", "agent-harbor-playback",
            "Sessions from several front-ends start, ask, are answered, fail and end; a tab appears mid-run"),
      story("SessionListPlayback", "Session List: Playback", "view",
            "agent-harbor-session-list", "playback-front-ends", "agent-harbor-playback",
            "The sidebar's initiatives tree while its sessions move between states"),
      story("InitiativeTabsPlayback", "Initiative Tabs: Playback", "view",
            "agent-harbor-initiative-tabs", "playback-initiative-run", "agent-harbor-playback",
            "An initiative's milestones move and its recordings appear loading, fail and turn ready"),
      panel("InitiativesPlayback", "Initiatives: Playback", "agent-harbor-initiatives",
            "playback-front-ends", "agent-harbor-playback",
            "The running initiative while its sessions and milestones move"),
      panel("InitiativeProgressPlayback", "Initiative Progress: Playback",
            "agent-harbor-initiative-progress", "playback-initiative-run",
            "agent-harbor-playback",
            "An initiative's milestones over its run: one blocked and resumed, the plan completed"),
      panel("FleetPlayback", "Fleet: Playback", "agent-harbor-fleet", "playback-front-ends",
            "agent-harbor-playback",
            "The fleet list while sessions start, need input, fail, end and are removed"),
      # The omnibox as the composer for agent instructions (CTF-P2c; inventory
      # INV-C-20 to INV-C-24, INV-C-40, INV-P2-30 to -34, -42, -61): its
      # states over the CTF-P2L project, in the caption bar over the window.
      story("ComposerRecent", "Composer: Recent Instructions", "view", "agent-harbor-composer", "recent",
            "agent-harbor-composer-recent",
            "`/ai` and nothing typed: the hint and the five recent instructions with where each went"),
      story("ComposerTyping", "Composer: Typing", "view", "agent-harbor-composer", "typing",
            "agent-harbor-composer-typing",
            "An instruction typed: the router's decision shown live (this session), the context it cites, Send"),
      story("ComposerMultiLine", "Composer: Several Lines", "view", "agent-harbor-composer", "multi-line",
            "agent-harbor-composer-multi-line",
            "A three-line instruction: the field's first line and +2 lines, the whole text in the sheet"),
      story("ComposerRouting", "Composer: Routing", "view", "agent-harbor-composer", "routing",
            "agent-harbor-composer-routing",
            "The router has not answered yet; Enter would send when it does"),
      story("ComposerSendsWhenRouted", "Composer: Sends When Routed", "view", "agent-harbor-composer", "sends-when-routed",
            "agent-harbor-composer-sends-when-routed",
            "Enter pressed before the decision: it is sent as soon as the router answers"),
      story("ComposerRoutedManager", "Composer: Routed To The Manager", "view", "agent-harbor-composer", "manager",
            "agent-harbor-composer-manager",
            "A question about the plan, routed to the initiative's manager, citing nothing"),
      story("ComposerRoutedUiAction", "Composer: Routed To A UI Action", "view", "agent-harbor-composer", "ui-action",
            "agent-harbor-composer-ui-action",
            "A request CodeTracer performs, routed to a UI action"),
      story("ComposerRedirected", "Composer: Redirected Before Sending", "view", "agent-harbor-composer", "redirected",
            "agent-harbor-composer-redirected",
            "The router chose the manager; the operator chose this session"),
      story("ComposerNoSession", "Composer: No Session In The Window", "view", "agent-harbor-composer", "no-session",
            "agent-harbor-composer-no-session",
            "A window with no agent session and nothing in view: the session cannot be chosen"),
      story("ComposerContextEdited", "Composer: Citations Changed", "view", "agent-harbor-composer", "context-edited",
            "agent-harbor-composer-context-edited",
            "The operator uncited one of the router's citations and cited another chip"),
      story("ComposerAddContext", "Composer: Add Context", "view", "agent-harbor-composer", "add-context",
            "agent-harbor-composer-add-context",
            "The add-context menu open: the Agent Activity prompt's four items"),
      story("ComposerSending", "Composer: Sending", "view", "agent-harbor-composer", "sending",
            "agent-harbor-composer-sending",
            "The instruction on its way to this session"),
      story("ComposerSent", "Composer: Sent", "view", "agent-harbor-composer", "sent",
            "agent-harbor-composer-sent",
            "Sent to this session; it can still be sent to another destination"),
      story("ComposerSentAgain", "Composer: Redirected After Sending", "view", "agent-harbor-composer", "sent-again",
            "agent-harbor-composer-sent-again",
            "Sent to this session, then redirected to the manager; nothing withdrawn"),
      story("ComposerSendFailed", "Composer: Send Failed", "view", "agent-harbor-composer", "send-failed",
            "agent-harbor-composer-send-failed",
            "The manager could not be reached: the reason and Retry"),
      story("ComposerRouteFailed", "Composer: Routing Failed", "view", "agent-harbor-composer", "route-failed",
            "agent-harbor-composer-route-failed",
            "The router did not answer: the reason, and Enter sends to the destination shown"),
      story("ComposerStop", "Composer: Session Running", "view", "agent-harbor-composer", "stop",
            "agent-harbor-composer-stop",
            "The window's session is running a turn: Stop agent on its row"),
      story("ComposerUiActionDone", "Composer: UI Action Done", "view", "agent-harbor-composer", "ui-done",
            "agent-harbor-composer-ui-done",
            "A UI action performed, its result in place"),
      story("ComposerUiActionRefused", "Composer: UI Action Refused", "view", "agent-harbor-composer", "ui-refused",
            "agent-harbor-composer-ui-refused",
            "A UI action CodeTracer refused, with the reason"),
      story("ComposerUiActionPartial", "Composer: UI Action Partly Done", "view", "agent-harbor-composer", "ui-partial",
            "agent-harbor-composer-ui-partial",
            "A UI action done in part, saying which part"),
      story("ComposerLaunch", "Composer: Launch A Task", "view", "agent-harbor-composer", "launch",
            "agent-harbor-composer-launch",
            "A request for new work, routed to the manager with the launch options"),
      story("ComposerLaunchInvalid", "Composer: Launch Options With Problems", "view", "agent-harbor-composer", "launch-invalid",
            "agent-harbor-composer-launch-invalid",
            "The launch form's problems under their fields; Launch disabled with the first"),
      story("ComposerLaunchScheduled", "Composer: Launch On A Schedule", "view", "agent-harbor-composer", "launch-scheduled",
            "agent-harbor-composer-launch-scheduled",
            "The launch on an executor, with its schedule open and filled"),
      story("ComposerLaunched", "Composer: Launched", "view", "agent-harbor-composer", "launched",
            "agent-harbor-composer-launched",
            "The launch notice: where the new session started"),
      story("ComposerNewInitiative", "Composer: New Initiative", "view", "agent-harbor-composer", "new-initiative",
            "agent-harbor-composer-new-initiative",
            "A new goal, routed to the manager with the initiative's fields and plan file"),
      story("ComposerNewInitiativeInvalid", "Composer: New Initiative With Problems", "view", "agent-harbor-composer", "new-initiative-invalid",
            "agent-harbor-composer-new-initiative-invalid",
            "An iteration count of 0 and a plan file outside the workspace"),
      story("ComposerGaze", "Composer: Gaze Context", "view", "agent-harbor-composer", "gaze",
            "agent-harbor-composer-gaze",
            "Eye tracking on: what the operator looked at, offered and cited"),
      story("ComposerGazePaused", "Composer: Gaze Paused", "view", "agent-harbor-composer", "gaze-paused",
            "agent-harbor-composer-gaze-paused",
            "Eye tracking paused: a note among the chips, never cited"),
      story("ComposerGazeNothing", "Composer: Gaze On Nothing", "view", "agent-harbor-composer",
            "gaze-nothing", "agent-harbor-composer-gaze-nothing",
            "Eye tracking on, the gaze on nothing the window can attach: a quiet note, " &
              "never cited"),
      story("ComposerLongNames", "Composer: Long Names", "view", "agent-harbor-composer", "long-names",
            "agent-harbor-composer-long-names",
            "A long instruction, session and initiative: cut by the one rule, prose wrapped"),
      # The omnibox's result commands and search (CTF-P2c step 2; inventory
      # INV-C-25 to INV-C-31, INV-P2-38): `/s`, `/ah`, rich rows and the
      # instruction's sigil completions, over the same window.
      story("SearchPartial", "Search: Partly Answered", "view", "agent-harbor-results", "search-partial",
            "agent-harbor-results-search-partial",
            "`/s shield`: files, symbols and Agent Harbor's sessions answered, the program text still searching"),
      story("SearchFinal", "Search: Every Provider Answered", "view", "agent-harbor-results", "search-final",
            "agent-harbor-results-search-final",
            "`/s shield`: every group with its count, the long one ending in `+N more`"),
      story("SearchProviderFailed", "Search: One Provider Failing", "view", "agent-harbor-results", "search-failed",
            "agent-harbor-results-search-failed",
            "Agent Harbor's sessions failed: Agent Harbor is not reachable; the others answered"),
      story("SearchProviderEmpty", "Search: One Provider Empty", "view", "agent-harbor-results", "search-no-symbols",
            "agent-harbor-results-search-no-symbols",
            "`/s field`: no symbol matches; the files, the program text and the sessions do"),
      story("SearchNoResults", "Search: Nothing Matches", "view", "agent-harbor-results", "search-none",
            "agent-harbor-results-search-none",
            "`/s warp drive`: one line in place of the groups"),
      story("SearchLong", "Search: A Long Group", "view", "agent-harbor-results", "search-long",
            "agent-harbor-results-search-long",
            "`/s remaining`: the program text's first eight rows and `+N more`"),
      story("SearchGroupOpen", "Search: One Group Alone", "view", "agent-harbor-results", "search-group",
            "agent-harbor-results-search-group",
            "The program text shown alone with every row, under the way back"),
      story("SearchSuperseded", "Search: Superseded", "view", "agent-harbor-results", "search-superseded",
            "agent-harbor-results-search-superseded",
            "`/s shield_pct` after `/s shield`: only the newer query's rows; the slow provider searching"),
      story("AhCommands", "Agent Harbor Commands", "view", "agent-harbor-results", "ah-commands",
            "agent-harbor-results-ah-commands",
            "`/ah`: every command with its alias, description and source, an extension's among them"),
      story("AhSearch", "Agent Harbor Command By Alias", "view", "agent-harbor-results", "ah-search",
            "agent-harbor-results-ah-search",
            "`/ahs shield` is `/ah-search`: Agent Harbor's session search and its rows"),
      story("AhUnknown", "Agent Harbor Command Unknown", "view", "agent-harbor-results", "ah-unknown",
            "agent-harbor-results-ah-unknown",
            "`/ah-sessions`: no command has that name"),
      story("AhUnreachable", "Agent Harbor Not Reachable", "view", "agent-harbor-results", "ah-unreachable",
            "agent-harbor-results-ah-unreachable",
            "`/ah` while Agent Harbor's discovery fails: the error in place of the rows"),
      story("AhExtensionCommand", "Agent Harbor Extension Command", "view", "agent-harbor-results", "ah-extension",
            "agent-harbor-results-ah-extension",
            "`/ahsp shield`: the Spec index extension's command and its rows, tagged with the extension"),
      story("ResultRichRows", "Results: Rich Rows", "view", "agent-harbor-results", "rich-rows",
            "agent-harbor-results-rich-rows",
            "`/s clamp`: a session's summary box, a tall box that scrolls, an untrusted box whose script is not run"),
      story("ResultTextFallback", "Results: Text Fallback", "view", "agent-harbor-results", "text-fallback",
            "agent-harbor-results-text-fallback",
            "The same rows with HTML off: each row's text form"),
      story("ResultOpenedOutside", "Results: Opened Outside CodeTracer", "view", "agent-harbor-results", "opened-outside",
            "agent-harbor-results-opened-outside",
            "A row whose URL CodeTracer cannot open, passed on to the system"),
      story("ComposerAtCompletion", "Composer: @ Completion", "view", "agent-harbor-results", "at-completion",
            "agent-harbor-results-at-completion",
            "An instruction ending in `@`: agents, repositories and files to insert"),
      story("ComposerSlashCompletion", "Composer: / Completion", "view", "agent-harbor-results", "slash-completion",
            "agent-harbor-results-slash-completion",
            "An instruction ending in `/`: workflows and chat capabilities to insert"),
      # The Changes panel and the Inbox (CTF-P3): invented data only
      # (`agent_harbor_changes_inbox_stories.nim`). Every write a story's
      # reader makes goes to the scripted action source and nowhere else.
      panel("Changes", "Changes", "agent-harbor-changes", "populated", "agent-harbor-changes-cards",
            "A session's change in four tabs, opening on Spec Changes: the three tiers and their approval states, and the session's roll-up"),
      panel("ChangesSpecChanges", "Changes: Spec Changes", "agent-harbor-changes", "spec-changes", "agent-harbor-changes-cards",
            "A requirement's card open on its inline diff; a pending spec with its open approval request and Approve"),
      panel("ChangesSpecChangesStaged", "Changes: Staged Updates", "agent-harbor-changes", "staged", "agent-harbor-changes-cards",
            "Distilled updates held for approval in tiers 1 and 2: Approve & Apply, Discard, Request Changes"),
      panel("ChangesSpecChangesRequestOpen", "Changes: Request Changes", "agent-harbor-changes", "request-open", "agent-harbor-changes-cards",
            "The Request Changes input open under a card, with typed text"),
      panel("ChangesSpecChangesRevertConfirm", "Changes: Revert, Confirm", "agent-harbor-changes", "revert-confirm", "agent-harbor-changes-cards",
            "Undo / Revert pressed: the card asks before anything is sent, with Revert and Cancel"),
      panel("ChangesSpecChangesReverting", "Changes: Reverting", "agent-harbor-changes", "reverting", "agent-harbor-changes-cards",
            "The confirmed revert while the source has not answered"),
      panel("ChangesSpecChangesRevertFailed", "Changes: Revert Failed", "agent-harbor-changes", "revert-failed", "agent-harbor-changes-cards",
            "The scripted source refused the revert; the card stays with the reason"),
      panel("ChangesSpecChangesMalformed", "Changes: Records That Cannot Approve", "agent-harbor-changes", "malformed", "agent-harbor-changes-cards",
            "Malformed records read malformed: <field>; legacy entries read approval not recorded; none reads approved"),
      panel("ChangesTests", "Changes: Tests", "agent-harbor-changes", "tests", "agent-harbor-changes",
            "Verification entries by milestone, failing first; an annotated status read by its leading token"),
      panel("ChangesTestsAllPassing", "Changes: Tests All Passing", "agent-harbor-changes", "all-passing", "agent-harbor-changes"),
      panel("ChangesTestsAllPending", "Changes: Tests All Pending", "agent-harbor-changes", "all-pending", "agent-harbor-changes"),
      panel("ChangesImplementation", "Changes: Implementation Details", "agent-harbor-changes", "implementation", "agent-harbor-changes",
            "Each milestone's notes as written and its key source files as links"),
      panel("ChangesCode", "Changes: Code", "agent-harbor-changes", "code", "agent-harbor-changes",
            "Committed and uncommitted files drawn with the VCS panel's rows, key source files first, the base selector"),
      panel("ChangesCodeFileOpen", "Changes: Code, File Open", "agent-harbor-changes", "code-file-open", "agent-harbor-changes",
            "One file's hunks under its row, with n of m and previous / next file"),
      panel("ChangesCodeFiltered", "Changes: Code, Filter Leaves Nothing", "agent-harbor-changes", "code-filtered", "agent-harbor-changes",
            "A search no file matches",
            state = "empty"),
      panel("ChangesCodeLong", "Changes: Code, 300 Files", "agent-harbor-changes", "code-long", "agent-harbor-changes",
            "Hundreds of files under deep paths, cut in their middle"),
      panel("ChangesKeyboard", "Changes: Keyboard", "agent-harbor-changes", "keyboard", "agent-harbor-changes-keys",
            "The keys: Down twice puts the keyboard on the second card, Enter opens it; the keyboard's card is marked"),
      panel("ChangesCodeLongKeyboard", "Changes: Code, Keyboard Far Down", "agent-harbor-changes", "code-long-keyboard", "agent-harbor-changes-keys-scroll",
            "The keys walked a hundred and twenty files down and Enter opened one; the list is scrolled to keep it in view"),
      panel("ChangesNoPlan", "Changes: Task With No Plan", "agent-harbor-changes", "no-plan", "agent-harbor-changes",
            "Only Spec Changes, read from the diff, and Code"),
      panel("ChangesOpensOnTests", "Changes: No Spec Changes", "agent-harbor-changes", "no-spec-changes", "agent-harbor-changes",
            "A change with no Spec Changes entry opens on Tests"),
      panel("ChangesMilestone", "Changes: One Milestone", "agent-harbor-changes", "milestone", "agent-harbor-changes",
            "The milestone selector narrowed to one milestone; every tab's count follows it"),
      panel("ChangesRunning", "Changes: Running Session", "agent-harbor-changes", "running", "agent-harbor-changes",
            "A running session's change: the roll-up is hidden while the diff still moves"),
      panel("ChangesEmpty", "Changes: Empty", "agent-harbor-changes", "empty", "agent-harbor-changes",
            "A change of nothing: each tab's empty line, the roll-up hidden",
            state = "empty"),
      panel("ChangesLoading", "Changes: Loading", "agent-harbor-changes", "loading", "agent-harbor-changes",
            "Waiting for the review record and the diff",
            state = "loading"),
      panel("ChangesError", "Changes: Error", "agent-harbor-changes", "error", "agent-harbor-changes",
            "The review record could not be read",
            state = "error"),
      panel("Inbox", "Inbox", "agent-harbor-inbox", "populated", "agent-harbor-inbox-rows",
            "One row per waiting item in the server's order: kind, session, chips, explanation, age"),
      panel("InboxLong", "Inbox: Long", "agent-harbor-inbox", "long", "agent-harbor-inbox-rows",
            "Forty items scroll; long session labels are cut"),
      panel("InboxLongKeyboard", "Inbox: Long, Keyboard Far Down", "agent-harbor-inbox", "long-keyboard", "agent-harbor-inbox-keys-scroll",
            "Far down a walk of forty items, [ steps back: the item on screen is past the list's foot; the list is scrolled to keep it in view"),
      panel("InboxFleet", "Inbox: Fleet", "agent-harbor-inbox", "fleet", "agent-harbor-inbox-rows",
            "Items from several servers, each run headed by its server; a server that could not be read"),
      panel("InboxPrevNext", "Inbox: Previous And Next", "agent-harbor-inbox", "prev-next", "agent-harbor-inbox-prev-next",
            "Mid-walk: 3 of 5, Previous enabled, the explanation strip and the item's page"),
      panel("InboxPrevNextFirst", "Inbox: Previous And Next, First", "agent-harbor-inbox", "prev-next-first", "agent-harbor-inbox-prev-next-first",
            "Next from no item lands on the top of the order: 1 of 5, Previous enabled (it wraps)"),
      panel("InboxPrevWrap", "Inbox: Previous Wraps", "agent-harbor-inbox", "prev-wrap", "agent-harbor-inbox-prev-wrap",
            "Previous from the first item, with nothing visited, wraps to the last: 5 of 5"),
      panel("InboxPrevNextEnd", "Inbox: Previous And Next, Last", "agent-harbor-inbox", "prev-next-end", "agent-harbor-inbox-prev-next-end",
            "On the last item of the order, 5 of 5: Previous and Next stay enabled while items wait"),
      panel("InboxManagerHeld", "Inbox: Held Items", "agent-harbor-inbox", "manager-held", "agent-harbor-inbox-rows",
            "Items whose agent died, with the Manager or needing you; a kind the client does not know"),
      panel("InboxEmpty", "Inbox: Empty", "agent-harbor-inbox", "empty", "agent-harbor-inbox-empty",
            "Nothing is waiting; Previous and Next disabled",
            state = "empty"),
      panel("InboxEmptied", "Inbox: Emptied", "agent-harbor-inbox", "emptied", "agent-harbor-inbox-empty",
            "Every item answered elsewhere while one was on screen: nothing is waiting, Previous and Next disabled, the gone item's page still beside",
            state = "empty"),
      panel("InboxLoading", "Inbox: Loading", "agent-harbor-inbox", "loading", "agent-harbor-inbox",
            "Waiting for the inbox",
            state = "loading"),
      panel("InboxError", "Inbox: Error", "agent-harbor-inbox", "error", "agent-harbor-inbox",
            "The inbox could not be read",
            state = "error"),
      # `inbox-run` keeps an item waiting from before its first moment to its
      # end, so its first frame and every named moment show data (the empty
      # inbox is `InboxEmpty`).
      panel("InboxPlayback", "Inbox: Playback", "agent-harbor-inbox", "playback-inbox-run",
            "agent-harbor-inbox-playback",
            "Items arrive, are walked with Next and Previous, answered with and without auto-switch, answered elsewhere, and arrive while a page is read"),
      panel("InboxQuestion", "Inbox: Question", "agent-harbor-inbox-item", "question", "agent-harbor-inbox-item",
            "A blocked question: the banner, the question, a text answer"),
      panel("InboxQuestionSingle", "Inbox: Single-Choice Question", "agent-harbor-inbox-item", "question-single", "agent-harbor-inbox-item-presses"),
      panel("InboxQuestionMulti", "Inbox: Multiple-Choice Question", "agent-harbor-inbox-item", "question-multi", "agent-harbor-inbox-item"),
      panel("InboxQuestionConfirmation", "Inbox: Confirmation", "agent-harbor-inbox-item", "question-confirmation", "agent-harbor-inbox-item"),
      panel("InboxQuestionNoOptions", "Inbox: Question Without Options", "agent-harbor-inbox-item", "question-no-options", "agent-harbor-inbox-item"),
      panel("InboxIdlePrompt", "Inbox: Ended Turn", "agent-harbor-inbox-item", "ended-turn", "agent-harbor-inbox-item",
            "The agent's last reply and the next instruction"),
      panel("InboxPermissionGate", "Inbox: Permission Request", "agent-harbor-inbox-item", "permission", "agent-harbor-inbox-item",
            "An agent's permission request with its four options, cardless"),
      panel("InboxSudo", "Inbox: Sudo Approvals", "agent-harbor-inbox-item", "sudo", "agent-harbor-inbox-item",
            "Two queued sudo approvals, each with a password field"),
      panel("InboxNetwork", "Inbox: Network Approval", "agent-harbor-inbox-item", "network", "agent-harbor-inbox-item"),
      panel("InboxLogin", "Inbox: Login Request", "agent-harbor-inbox-item", "login", "agent-harbor-inbox-item",
            "A sign-in on this desktop: Open sign-in and Cancel"),
      panel("InboxLoginCarryError", "Inbox: Login Request, Carry Error", "agent-harbor-inbox-item", "login-carry-error-pending", "agent-harbor-inbox-item",
            "Signed in, but the agent could not take the session up: the error inline, the request still pending"),
      panel("InboxLoginCancelling", "Inbox: Login Request, Cancelling", "agent-harbor-inbox-item", "login-cancelling", "agent-harbor-inbox-item"),
      panel("InboxLoginCompleted", "Inbox: Login Request, Completed", "agent-harbor-inbox-item", "login-completed", "agent-harbor-inbox-item",
            "Signed in, shown in place, with Continue"),
      panel("InboxLoginFailed", "Inbox: Login Request, Failed", "agent-harbor-inbox-item", "login-failed", "agent-harbor-inbox-item",
            "The sign-in failed, with its reason"),
      panel("InboxLoginEmpty", "Inbox: Login Request, None Pending", "agent-harbor-inbox-item", "login-none", "agent-harbor-inbox-item",
            "A login item whose request is gone: No pending login requests."),
      panel("InboxFeedback", "Inbox: Feedback Request", "agent-harbor-inbox-item", "feedback", "agent-harbor-inbox-item"),
      panel("InboxFeedbackOptions", "Inbox: Feedback Options", "agent-harbor-inbox-item", "feedback-options", "agent-harbor-inbox-item"),
      panel("InboxFeedbackInvalid", "Inbox: Feedback Not Valid", "agent-harbor-inbox-item", "feedback-invalid", "agent-harbor-inbox-item",
            "Submitted empty: Response cannot be empty"),
      panel("InboxFeedbackOptionsInvalid", "Inbox: Feedback Options Not Valid", "agent-harbor-inbox-item", "feedback-options-invalid", "agent-harbor-inbox-item",
            "Submitted with no option chosen: Please select at least one option"),
      panel("InboxFeedbackExpired", "Inbox: Feedback Expired", "agent-harbor-inbox-item", "feedback-expired", "agent-harbor-inbox-item",
            "Expired: the form disabled"),
      panel("InboxDraft", "Inbox: Draft Ready", "agent-harbor-inbox-item", "draft", "agent-harbor-inbox-item",
            "A manager's draft with its rationale and confidence, and Send draft"),
      panel("InboxUnfamiliar", "Inbox: Unfamiliar Session", "agent-harbor-inbox-item", "unfamiliar", "agent-harbor-inbox-item",
            "The executive summary leads the page"),
      panel("InboxAnswered", "Inbox: Answered", "agent-harbor-inbox-item", "answered", "agent-harbor-inbox-item",
            "Answer sent; the page stays"),
      panel("InboxAnswerFailed", "Inbox: Answer Failed", "agent-harbor-inbox-item", "answer-failed", "agent-harbor-inbox-item",
            "The scripted source refused the answer"),
    ] & sessionActivityStories() & suggestedActionsStories() & controlCenterStories() &
      testsStories() &
      gazeStories() & processSwitcherStories() & sessionsBarStories() & @[
      # The progress pie on its own (agent_harbor_pie_stories.nim): every
      # role at each share and with no known progress, on every ground it
      # sits on. No panel, tab or line draws it yet.
      story("PieIndicatorEveryState", "Pie Indicator: Every State", "component",
            "agent-harbor-pie", "every-state",
            description = "Every state's colour at 0, 16, 50, 84 and 100 % and with no " &
              "known progress, on the window, a panel, the active tab, a selected row and a menu"),
    ])

func panelsSection(): CodeTracerStorySection =
  CodeTracerStorySection(
    title: "CodeTracer/Panels",
    group: "Panels",
    module: "CodeTracerSurfaces",
    description: "Every CodeTracer panel over its populated fixture",
    stories: @[
      panel("AgentActivity", "Agent Activity", "agent-activity"),
      CodeTracerStory(
        exportName: "AgentActivityCardsCollapsed",
        name: "Agent Activity: Cards Collapsed",
        frameTitle: "Agent Activity",
        kind: "panel",
        surface: "agent-activity-noir",
        fixture: "collapsed",
        state: "data",
        description: "Calm post-investigation Agent Activity: collapsed Thought for 14s, " &
          "collapsed 5 tools used summary row, Root cause explanation, Unified diff + " &
          "Accept Changes buttons, with live expand/collapse toggles"),
      CodeTracerStory(
        exportName: "AgentActivityCardsExpanded",
        name: "Agent Activity: Cards Expanded",
        frameTitle: "Agent Activity",
        kind: "panel",
        surface: "agent-activity-noir",
        fixture: "expanded",
        state: "data",
        description: "Expanded Agent Activity turn: Thought for 14s and 5 tools used unfolded " &
          "showing Get state, Value Origin (with Field wrap output), Tracepoint (8-pass log), " &
          "Run command, Re-record trace, green Completed badges, Root cause, and Changes accepted"),
      CodeTracerStory(
        exportName: "AgentActivityNarrowCards",
        name: "Agent Activity: Narrow Badge Collapse",
        frameTitle: "Agent Activity",
        kind: "panel",
        surface: "agent-activity-noir",
        fixture: "narrow",
        state: "data",
        description: "Narrow 320px Agent Activity panel demonstrating @container badge collapse " &
          "to compact green checkmark indicators with 0px horizontal overflow"),
      panel("AgentWorkspace", "Agent Workspace", "agent-workspace"),
      panel("Build", "Build", "build"),
      panel("Calltrace", "Calltrace", "calltrace"),
      panel("CommandPalette", "Command Palette", "command-palette"),
      # The toolbar in the caption bar, where the app draws it.
      story("DebugControls", "Debug Controls", "view", "debug-controls"),
      story("LiveMcrDebugControls", "Live MCR Debug Controls", "view",
            "debug-controls", "live-mcr"),
      story("DebugControlsTransportComparison",
            "Debug Controls: Transport Marks Comparison", "view",
            "debug-controls", "transport-comparison",
            description = "Side-by-side review group comparing the production " &
              "noirstudio.dev debugger control marks above the experimental " &
              "1.1px directional transport marks"),
      story("DeepReview", "LiveDiff", "layout", "deepreview", check = "deep-review",
            description = "A review with src/shield.nr selected: the VCS panel in " &
              "LiveDiff mode and the file's diff tab, with the values the " &
              "recording holds beside the changed lines"),
      CodeTracerStory(
        exportName: "LiveDiffNoirCall1",
        name: "LiveDiff: Noir Call 1 / 2 (Passing Guard)",
        frameTitle: "LiveDiff: src/settlement.nr",
        kind: "panel",
        surface: "livediff-noir",
        fixture: "call-1",
        state: "data",
        description: "Production LiveDiff on Noir settlement.nr at check_solvency call 1 / 2 " &
          "(vault_u64=1000, total_debit=730, min_reserve=50): green passing guard, green " &
          "boolean expression, dimmed else body, inline Flow chips, and interactive call switcher"),
      CodeTracerStory(
        exportName: "LiveDiffNoirCall2",
        name: "LiveDiff: Noir Call 2 / 2 (Failing Guard)",
        frameTitle: "LiveDiff: src/settlement.nr",
        kind: "panel",
        surface: "livediff-noir",
        fixture: "call-2",
        state: "data",
        description: "Production LiveDiff on Noir settlement.nr at check_solvency call 2 / 2 " &
          "(vault_u64=1000, total_debit=1250): coral-red failing guard, dimmed if body, bright " &
          "else { false }, harmonious forest-tinted Omniscience chips, interactive call switcher, " &
          "and right-click Omniscience menu (Default | Inline | Timeline)"),
      CodeTracerStory(
        exportName: "LiveDiffNoirInline",
        name: "LiveDiff: Noir Inline Omniscience",
        frameTitle: "LiveDiff: src/settlement.nr",
        kind: "panel",
        surface: "livediff-noir",
        fixture: "inline",
        state: "data",
        description: "Production LiveDiff with Inline Omniscience token-level inlays tinted " &
          "harmoniously over added green diff lines, interactive call/loop sliders, and right-click mode switcher"),
      CodeTracerStory(
        exportName: "LiveDiffNoirTimeline",
        name: "LiveDiff: Noir Timeline Omniscience",
        frameTitle: "LiveDiff: src/settlement.nr",
        kind: "panel",
        surface: "livediff-noir",
        fixture: "timeline",
        state: "data",
        description: "Production LiveDiff with Timeline Omniscience: aligned variable labels, " &
          "rounded elbow connectors over green added diff lines, clickable loop iteration columns, " &
          "and right-click mode switcher"),
      CodeTracerStory(
        exportName: "LiveDiffNoirValuesBelowLines",
        name: "LiveDiff: Noir Values Below Lines (Video Repro)",
        frameTitle: "LiveDiff",
        kind: "panel",
        surface: "livediff-noir",
        fixture: "video-values-below",
        state: "data",
        description: "Exact Noir v6 video reproduction of production LiveDiff when " &
          "reviewValueBandFitsBeside is false: separate-line Monaco ViewZone value bands " &
          "below lines 4, 5, 6, 8, 9, 10, 11 with zebra striping, duplicated gutter line " &
          "numbers, repeated values, and interactive Call 1 / 2 <-> Call 2 / 2 vertical jump"),
      panel("Editor", "Editor", "editor", check = "editor-gutter"),
      CodeTracerStory(
        exportName: "GutterExplorationSharedEditor",
        name: "Gutter: Exploration (SharedEditor)",
        frameTitle: "src/settlement_guard.nr",
        kind: "panel",
        surface: "gutter-exploration",
        fixture: "shared",
        state: "data",
        description: "Interactive SharedEditor gutter exploration with live knobs for " &
          "Left Rail, Nested, Full IDE, and Compact gutter styles, Folding, Fold Icons, " &
          "VCS diff bars/deleted triangle, Diagnostics/Quick-Fix, and click-any-line " &
          "active execution-pointer nesting"),
      CodeTracerStory(
        exportName: "GutterExplorationMonaco",
        name: "Gutter: Exploration (Monaco)",
        frameTitle: "src/settlement_guard.nr",
        kind: "panel",
        surface: "gutter-exploration",
        fixture: "monaco",
        state: "data",
        description: "Interactive Monaco gutter exploration with exact 1:1 parity across " &
          "Left Rail, Nested, Full IDE, and Compact gutter styles, Folding, Fold Icons, " &
          "VCS diff, Diagnostics/Quick-Fix, and click-any-line execution-pointer nesting"),
      CodeTracerStory(
        exportName: "GutterAllStatesGallery",
        name: "Gutter: All States Gallery",
        frameTitle: "Gutter Architecture Gallery",
        kind: "panel",
        surface: "gutter-exploration",
        fixture: "gallery",
        state: "data",
        description: "4-column visual comparison board showing Option A (Left Rail), " &
          "Option B (Nested Execution Pointer), Option C (Full Modern IDE with Diagnostics, " &
          "Quick-Fix & VCS), and Option D (Compact Debugger) side-by-side with all nested " &
          "active glyph states in Dark and Light themes"),
      panel("Errors", "Errors", "errors"),
      panel("EventLog", "Event Log", "event-log"),
      # The Messages section proposal (isonim_event_log_messages_view.nim):
      # the boundary marker rows as one part of the panel that folds away.
      CodeTracerStory(
        exportName: "EventLogMessages", name: "Event Log: Messages",
        frameTitle: "Event Log", kind: "panel", surface: "event-log-messages",
        fixture: "open", state: "data",
        description: "Proposal: the messages this process sent and received " &
          "(account-balance recording) as a Messages section above the " &
          "table, open, with Sent / Received filters"),
      CodeTracerStory(
        exportName: "EventLogMessagesFolded", name: "Event Log: Messages Folded",
        frameTitle: "Event Log", kind: "panel", surface: "event-log-messages",
        fixture: "folded", state: "data",
        description: "Proposal: the Messages section folded to one line " &
          "that names the last message"),
      panel("Filesystem", "Filesystem", "filesystem"),
      CodeTracerStory(
        exportName: "OmniscienceMonaco",
        name: "Omniscience (Monaco)",
        frameTitle: "src/settlement_engine.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "default-monaco",
        state: "data",
        description: "Production Omniscience inside Monaco: approved borderless .ct-omni-value " &
          "chips placed after each line's code, slim vertical-thumb noUiSlider loop control, " &
          "and per-editor multi-modification right-click menu"),
      CodeTracerStory(
        exportName: "OmniscienceSharedEditor",
        name: "Omniscience (SharedEditor)",
        frameTitle: "src/settlement_engine.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "default-shared",
        state: "data",
        description: "Production Omniscience inside CodeTracer's in-house SharedEditor: approved " &
          "borderless .ct-omni-value chips placed after each line's code, slim vertical-thumb " &
          "noUiSlider loop control, and per-editor multi-modification right-click menu"),
      CodeTracerStory(
        exportName: "OmniscienceAlignedLabelsMonaco",
        name: "Omniscience: Aligned Labels (Monaco)",
        frameTitle: "src/settlement_engine.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "aligned-monaco",
        state: "data",
        description: "Production Omniscience inside Monaco with optional vertical column label " &
          "alignment enabled (toggleable per-editor via right-click menu)"),
      CodeTracerStory(
        exportName: "OmniscienceAlignedLabelsSharedEditor",
        name: "Omniscience: Aligned Labels (SharedEditor)",
        frameTitle: "src/settlement_engine.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "aligned-shared",
        state: "data",
        description: "Production Omniscience inside SharedEditor with optional vertical column " &
          "label alignment enabled (toggleable per-editor via right-click menu)"),
      CodeTracerStory(
        exportName: "OmniscienceContextMenuMonaco",
        name: "Omniscience: Context Menu (Monaco)",
        frameTitle: "src/settlement_engine.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "context-menu-monaco",
        state: "data",
        description: "Production Omniscience in Monaco with the per-editor multi-modification " &
          "right-click context menu open: stays open across changes, applies locally to this " &
          "editor, and offers Set as Default"),
      CodeTracerStory(
        exportName: "OmniscienceContextMenuSharedEditor",
        name: "Omniscience: Context Menu (SharedEditor)",
        frameTitle: "src/settlement_engine.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "context-menu-shared",
        state: "data",
        description: "Production Omniscience in SharedEditor with the per-editor multi-modification " &
          "right-click context menu open: stays open across changes, applies locally to this " &
          "editor, and offers Set as Default"),
      CodeTracerStory(
        exportName: "OmniscienceIfExpressionsMonaco",
        name: "Omniscience: If Expressions (Monaco)",
        frameTitle: "src/settlement.nr",
        kind: "panel",
        surface: "flow-if-expressions",
        fixture: "settlement-monaco",
        state: "data",
        description: "Production Omniscience in Monaco on Noir settlement.nr showing clean " &
          "per-condition green/red highlights (no bottom border), dimmed else body, same-line " &
          "shipped .ct-omni-value chips, and shipped loop slider"),
      CodeTracerStory(
        exportName: "OmniscienceIfExpressionsSharedEditor",
        name: "Omniscience: If Expressions (SharedEditor)",
        frameTitle: "src/settlement.nr",
        kind: "panel",
        surface: "flow-if-expressions",
        fixture: "settlement-shared",
        state: "data",
        description: "Production Omniscience in SharedEditor on Noir settlement.nr showing clean " &
          "per-condition green/red highlights, dimmed else body, same-line shipped .ct-omni-value " &
          "chips, and shipped loop slider"),
      CodeTracerStory(
        exportName: "OmniscienceIfExpressionsCompoundMonaco",
        name: "Omniscience: If Expressions — Compound (Monaco)",
        frameTitle: "src/guards.nr",
        kind: "panel",
        surface: "flow-if-expressions",
        fixture: "compound-monaco",
        state: "data",
        description: "Production Omniscience in Monaco comparing single if, compound && mixed " &
          "(green + red), && short-circuit, || short-circuit, else if, and dimmed plain else"),
      CodeTracerStory(
        exportName: "OmniscienceIfExpressionsCompoundSharedEditor",
        name: "Omniscience: If Expressions — Compound (SharedEditor)",
        frameTitle: "src/guards.nr",
        kind: "panel",
        surface: "flow-if-expressions",
        fixture: "compound-shared",
        state: "data",
        description: "Production Omniscience in SharedEditor comparing single if, compound && mixed, " &
          "short-circuiting, else if, and dimmed plain else"),
      CodeTracerStory(
        exportName: "OmniscienceInlineMonaco",
        name: "Omniscience: Inline (Monaco)",
        frameTitle: "src/settlement_engine.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "inline-monaco",
        state: "data",
        description: "Production Omniscience Inline token-level inlays in Monaco styled identically " &
          "to shipped .ct-omni-value chips with Before=>After deltas and clickable full-value popover"),
      CodeTracerStory(
        exportName: "OmniscienceInlineSharedEditor",
        name: "Omniscience: Inline (SharedEditor)",
        frameTitle: "src/settlement_engine.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "inline-shared",
        state: "data",
        description: "Production Omniscience Inline token-level inlays in SharedEditor styled identically " &
          "to shipped .ct-omni-value chips with Before=>After deltas and clickable full-value popover"),
      CodeTracerStory(
        exportName: "OmniscienceTimelineOuterMonaco",
        name: "Omniscience: Timeline — Outer Focus (Monaco)",
        frameTitle: "src/batch_verifier.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "timeline-outer-monaco",
        state: "data",
        description: "Production Omniscience Timeline in Monaco: non-loop variables (inline + " &
          "per-variable sub-lines with hairline connectors and untruncated 64-hex hash), shipped " &
          "noUiSlider loop headers, clickable variable labels, whitespace-hover zoom %, Outer loop " &
          "focused in legible columns, and Inner & Sibling pixel-budgeted strips"),
      CodeTracerStory(
        exportName: "OmniscienceTimelineOuterSharedEditor",
        name: "Omniscience: Timeline — Outer Focus (SharedEditor)",
        frameTitle: "src/batch_verifier.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "timeline-outer-shared",
        state: "data",
        description: "Production Omniscience Timeline in SharedEditor with non-loop variables and Outer loop focused"),
      CodeTracerStory(
        exportName: "OmniscienceTimelineInnerMonaco",
        name: "Omniscience: Timeline — Inner Focus (Monaco)",
        frameTitle: "src/batch_verifier.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "timeline-inner-monaco",
        state: "data",
        description: "Production Omniscience Timeline in Monaco: non-loop variables + Inner 64-pass loop " &
          "focused in legible columns (slider-driven scrolling, no bottom scrollbar), Outer stretched, Sibling compressed"),
      CodeTracerStory(
        exportName: "OmniscienceTimelineInnerSharedEditor",
        name: "Omniscience: Timeline — Inner Focus (SharedEditor)",
        frameTitle: "src/batch_verifier.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "timeline-inner-shared",
        state: "data",
        description: "Production Omniscience Timeline in SharedEditor with non-loop variables and Inner loop focused"),
      CodeTracerStory(
        exportName: "OmniscienceModesInteractiveMonaco",
        name: "Omniscience: Mode Switcher (Monaco)",
        frameTitle: "src/settlement_engine.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "interactive-monaco",
        state: "data",
        description: "Production Monaco editor toggling live between Default, Inline, and Timeline Omniscience"),
      CodeTracerStory(
        exportName: "OmniscienceModesInteractiveSharedEditor",
        name: "Omniscience: Mode Switcher (SharedEditor)",
        frameTitle: "src/settlement_engine.nr",
        kind: "panel",
        surface: "flow-display-modes",
        fixture: "interactive-shared",
        state: "data",
        description: "Production SharedEditor toggling live between Default, Inline, and Timeline Omniscience"),
      panel("FrameViewer", "Frame Viewer", "frame-viewer", check = "frame-viewer"),
      panel("PixelHistory", "Pixel History", "pixel-history"),
      panel("ShaderDebug", "Shader Debugger", "shader-debug",
            description = "Unified shader debugging composed from CodeTracer's standard Editor + " &
              "Omniscience, standard Variables tree (expandable vec2/vec3/vec4), and standard Call Trace"),
      CodeTracerStory(
        exportName: "ShaderOmniscienceDefaultMonaco",
        name: "Shader Debugging: Source + Omniscience (Monaco)",
        frameTitle: "shaders/pbr_lighting.frag",
        kind: "panel",
        surface: "shader-omniscience",
        fixture: "default-monaco",
        state: "data",
        description: "Standard Monaco editor over GLSL PBR fragment shader with full 3-mode Omniscience " &
          "(Default | Inline | Timeline), 3-light loop slider, dimmed untaken else branch, and right-click menu"),
      CodeTracerStory(
        exportName: "ShaderOmniscienceDefaultShared",
        name: "Shader Debugging: Source + Omniscience (SharedEditor)",
        frameTitle: "shaders/pbr_lighting.frag",
        kind: "panel",
        surface: "shader-omniscience",
        fixture: "default-shared",
        state: "data",
        description: "Standard in-house SharedEditor (native GLSL tokenizer) over PBR fragment shader with " &
          "full 3-mode Omniscience, 3-light loop slider, dimmed untaken else branch, and right-click menu"),
      CodeTracerStory(
        exportName: "ShaderOmniscienceTimelineMonaco",
        name: "Shader Debugging: Timeline Omniscience (Monaco)",
        frameTitle: "shaders/pbr_lighting.frag",
        kind: "panel",
        surface: "shader-omniscience",
        fixture: "timeline-monaco",
        state: "data",
        description: "Standard Monaco editor in Timeline Omniscience mode over shaders/pbr_lighting.frag: " &
          "non-loop vec3/vec4 variables + 3-column light loop timeline"),
      panel("LowLevelCode", "Low Level Code", "low-level-code"),
      panel("NoSource", "No Source", "no-source"),
      panel("PointList", "Point List", "point-list"),
      panel("Repl", "Repl", "repl"),
      panel("RequestPanel", "Request Panel", "request-panel"),
      panel("Scratchpad", "Scratchpad", "scratchpad"),
      panel("Search", "Search", "search"),
      panel("SearchResults", "Search Results", "search-results"),
      panel("Shell", "Shell", "shell", check = "shell-rows"),
      panel("State", "State", "state"),
      panel("StepList", "Step List", "step-list"),
      panel("TerminalOutput", "Terminal Output", "terminal-output"),
      panel("TestResults", "Test Results", "test-results"),
      panel("TraceLog", "Trace Log", "trace-log"),
      panel("Vcs", "VCS", "vcs"),
      panel("WelcomeScreen", "Welcome Screen", "welcome-screen"),
    ])

func shellPieces(kind: string): seq[CodeTracerStory] =
  ## The shell's building blocks, shown as a bare `component` and inside the
  ## app frame as a `view`; the two sections list the same pieces.
  @[
    story("MenuShell", "Menu Shell", kind, "menu-shell"),
    story("StatusShell", "Status Shell", kind, "status-shell"),
    story("SessionTabs", "Session Tabs", kind, "session-tabs"),
  ]

func autoHidePieces(kind: string): seq[CodeTracerStory] =
  @[
    story("AutoHideBottomStrip", "Auto Hide Bottom Strip", kind,
          "auto-hide-bottom-strip"),
    story("AutoHideCollapsedIcons", "Auto Hide Collapsed Icons", kind,
          "auto-hide-collapsed-icons"),
    story("AutoHideOverlayTabs", "Auto Hide Overlay Tabs", kind,
          "auto-hide-overlay-tabs"),
    story("AutoHideSideStrip", "Auto Hide Side Strip", kind,
          "auto-hide-side-strip"),
  ]

func componentsSection(): CodeTracerStorySection =
  CodeTracerStorySection(
    title: "CodeTracer/Components",
    group: "Components",
    module: "CodeTracerComponents",
    description: "The shell's building blocks, unframed",
    stories: shellPieces("component") & autoHidePieces("component"))

func viewsSection(): CodeTracerStorySection =
  CodeTracerStorySection(
    title: "CodeTracer/Views",
    group: "Views",
    module: "CodeTracerViews",
    description: "The shell's building blocks in the app frame",
    stories: shellPieces("view") &
      @[story("DebugShell", "Debug Shell", "view", "debug-shell",
              check = "debug-shell")] &
      autoHidePieces("view") &
      @[story("AutoHideSideStripCollapsed", "Auto Hide Side Strip Collapsed",
              "view", "auto-hide-side-strip", "collapsed")])

func fixturesSection(): CodeTracerStorySection =
  CodeTracerStorySection(
    title: "CodeTracer/Fixtures",
    group: "Fixtures",
    module: "CodeTracerFixtures",
    description: "Panels in their loading, empty and alternative states",
    stories: @[
      panel("BuildRunning", "Build Running", "build", "running"),
      panel("ErrorsEmpty", "Errors Empty", "errors", "empty",
            state = "empty"),
      panel("TerminalEmpty", "Terminal Empty", "terminal-output", "empty",
            state = "empty"),
      panel("TerminalLoading", "Terminal Loading", "terminal-output", "loading",
            state = "loading"),
      panel("WelcomeRecord", "Welcome Record", "welcome-screen", "record"),
      panel("WelcomeOnlineTrace", "Welcome Online Trace", "welcome-screen",
            "online"),
    ])

func agenticWindows(): seq[CodeTracerStory] =
  ## CodeTracer as an Agent Harbor front-end in whole windows: one moment of
  ## one invented project per story (`stories/layout_story_data.nim`, its
  ## fixture names the moment), the window as the app composes it -- caption
  ## bar with the Agent Harbor tabs the story shows, the panels in the
  ## session container, the status bar -- with Deep Review, the debugger
  ## panels, Test Results and the agent's session side by side: sessions as
  ## tabs (one row, several rows, a sidebar), initiatives as tabs with their
  ## recording buttons, the sessions started elsewhere, Previous/Next with
  ## auto-switch, and the initiatives and their progress, in context.
  ##
  ## The sessions bar is where the `sessionsBar:` setting puts it
  ## (`layout_story_data.layoutSessionsBarOf`): in the status line, the
  ## default; and every moment whose sessions are a bar has a second story,
  ## `<name> (top bar)` (export `<export>TopBar`), with the bar in the top
  ## bar. The moments whose sessions are a pane (a docked list, the
  ## Initiatives panel) draw no tab in either bar and have no such variant.
  func window(exportName, name, fixture, description: string): CodeTracerStory =
    let moment = layoutMomentOf(fixture).moment
    # The moments whose editor replays a recording made before the clamp
    # (`storybook_components.mountReplayEditor`): their play checks that the
    # editor shows that revision, not the reviewed one.
    const replayMoments = ["debug-failing-test", "needs-input", "inbox-next",
                           "remote-test-triage", "initiatives-popup",
                           "session-sidebar", "top-bar-one-row", "top-bar-rows",
                           "omnibox-routing"]
    # L3 shows the suggested-actions block at the end of the session's
    # timeline (CTF-P2c step 3), in place of the permission card that stood
    # in for it: its check holds both the editor's revision and the block.
    # L7 is the control center itself (CTF-P2c step 4): its check holds the
    # control center's facts in the window. Each of these checks, and the
    # one the other moments run, first holds the window's sessions bar to
    # its setting (`plays.js`, `layoutSessionsBar`). A moment's top-bar
    # variant runs the same check as the moment.
    let check = if moment == "needs-input": "layout-l3-suggested-actions"
                elif moment == "control-center": "layout-l7-control-center"
                elif moment in replayMoments: "layout-editor-before-clamp"
                else: "layout-sessions-bar"
    story(exportName, name, "layout", "agentic-window", fixture, check = check,
          description = description)
  let atTheBottom = @[
    window("L1FailingTestAgentAtWork", "L1 Failing Test, Agent At Work",
           "debug-failing-test",
           "Debugging shield_never_negative in its recording while the agent " &
             "clamps the damage: initiative tabs with recording buttons, editor, " &
             "the failing nargo test, Variables, the call trace, the agent's session"),
    window("L2ReviewingAnAgentsChange", "L2 Reviewing An Agent's Change",
           "review-agent-change",
           "The agent's clamp in LiveDiff (changed lines with recorded values), " &
             "the tests it ran with their recordings, and the call trace of the " &
             "recording, opened from its session tab"),
    window("L3AgentNeedsInput", "L3 Agent Needs Input Mid-Debugging", "needs-input",
           "Next took the view to the drained-field test's question; its agent " &
             "suggests opening the recording in a new tab, waiting in the suggested " &
             "actions block at the end of its timeline"),
    window("L4AgentHarborArrangement", "L4 Agent Harbor Arrangement",
           "harbor-arrangement",
           "The Initiatives panel docked left, each initiative over its sessions, the " &
             "session in view in the centre, its change in LiveDiff on the right"),
    window("L5RemoteTestRunsStreaming", "L5 Remote Test Runs Streaming",
           "remote-test-runs",
           "nargo test on the arm64 and macOS runners streaming into Test Results " &
             "with a recording per test, beside the agent that started them and " &
             "its initiative's progress"),
    window("L6InitiativesPopupAndElsewhere", "L6 Initiatives, Popup And Sessions Elsewhere",
           "initiatives-popup",
           "Four initiatives as tabs, the progress popup over Shield model " &
             "hardening and the sessions-started-elsewhere menu open"),
    window("L7ControlCenter", "L7 Control Center Tab", "control-center",
           "The control center as a full-window tab: launch on the left with the " &
             "recent launches; every initiative and the sessions waiting for you " &
             "on the right"),
    window("L8AgentDeliversADeepReview", "L8 Agent Delivers A LiveDiff",
           "agent-delivers-review",
           "The agent's session ends with its result, which opened LiveDiff on " &
             "the changed lines with recorded values and the tests it ran"),
    window("L9SessionTabsInASidebar", "L9 Session Tabs In A Sidebar", "session-sidebar",
           "The sessions as a sidebar list beside a debugging layout"),
    window("L10SessionTabsOnOneRow", "L10 Session Tabs On One Row", "top-bar-one-row",
           "The sessions as tabs on one row of the caption bar, the rest in the " &
             "open overflow menu"),
    window("L11SessionTabsOnSeveralRows", "L11 Session Tabs On Several Rows",
           "top-bar-rows",
           "The sessions as tabs wrapping onto several rows; the caption bar grows"),
    window("L12OmniboxInstructionRouted", "L12 Omnibox Instruction Routed",
           "omnibox-routing",
           "An instruction typed in the omnibox for an agent, with where it can " &
             "go: the session in view, the initiative's manager agent, a UI action"),
    window("L13InboxMovesToTheNextSession", "L13 Inbox Moves To The Next Session",
           "inbox-next",
           "Auto-switch on: once the drained-field question was answered the view " &
             "moved to the next waiting session, the macOS timeout"),
    window("L14RemoteTestFailureTriaged", "L14 Remote Test Failure Triaged",
           "remote-test-triage",
           "negative_field_fails timed out on macOS: its remote recording opened " &
             "from the Runners tab, the failed row selected, the agent's report"),
  ]
  # Each story above, then its top-bar variant when it has one: the same
  # moment, the same check, the bar's line beside the omnibox and its extra
  # rows above the controls.
  for bottom in atTheBottom:
    result.add bottom
    if layoutHasTopBar(bottom.fixture):
      result.add window(bottom.exportName & "TopBar", bottom.name & " (top bar)",
                        layoutFixtureOf(bottom.fixture, top = true),
                        bottom.description & "; the sessions bar in the top bar")

func layoutsSection(): CodeTracerStorySection =
  func debug(exportName, name, fixture: string): CodeTracerStory =
    story(exportName, name, "layout", "default-debug", fixture)
  CodeTracerStorySection(
    title: "CodeTracer/Layouts",
    group: "Layouts",
    module: "CodeTracerLayouts",
    description: "Whole windows: the agentic surfaces in realistic development " &
      "moments, the default debugging layout and the app shell",
    stories: agenticWindows() & @[
      debug("DefaultDebug", "Default Debug", "populated"),
      debug("McrVisualDebug", "MCR Visual Debug", "mcr-visual"),
      debug("NoirFilesystemActive", "Noir Filesystem Active", "filesystem-active"),
      debug("NoirStateActive", "Noir State Active", "state-active"),
      debug("NoirCalltraceActive", "Noir Calltrace Active", "calltrace-active"),
      debug("NoirCalltraceSearchStatusReport",
            "Noir Calltrace Search Status Report",
            "calltrace-search-status-report"),
      debug("NoirMenuViewOpen", "Noir Menu View Open", "menu-view-open"),
      debug("NoirStatusExpanded", "Noir Status Expanded", "status-expanded"),
      debug("NoirFixedSearchVisible", "Noir Fixed Search Visible",
            "fixed-search-visible"),
      debug("NoirSearchResultsPopulated", "Noir Search Results Populated",
            "search-results-populated"),
      debug("NoirCommandPaletteOpen", "Noir Command Palette Open",
            "command-palette-open"),
      debug("NoirBuildOpen", "Noir Build Open", "build-open"),
      debug("NoirTraceLogOpen", "Noir Trace Log Open", "trace-log-open"),
      debug("NoirDebugControlsHeader", "Noir Debug Controls Header",
            "debug-controls-header"),
      story("NoirOmniscienceIfExpressions", "Noir Omniscience: If Expressions", "layout",
            "noir-workbench", "flow-if-expressions",
            description = "Full-screen CodeTracer workbench focused on settlement.nr with " &
              "Omniscience per-condition if-expression highlights, dimmed else body, shipped " &
              "noUiSlider loop control, inline value chips, Variables, and Calltrace panels"),
      story("NoirLiveDiffReview", "Noir LiveDiff: Multi-Invocation Review", "layout",
            "noir-workbench", "livediff-review",
            description = "Full-screen CodeTracer workbench matching the Noir video review " &
              "moment: interactive LiveDiff (Call 1 / 2 <-> Call 2 / 2 on settlement.nr) " &
              "beside Agent Activity with expanded MCP tool cards and Accept Changes"),
      story("NoirLiveDiffVideoRepro", "Noir LiveDiff: Video Layout (Values Below Lines)", "layout",
            "noir-workbench", "livediff-video-repro",
            description = "Full-screen 1920x1080 CodeTracer workbench faithfully reproducing " &
              "the Noir v6 video LiveDiff screen: src/main.nr / src/settlement.nr / active " &
              "LiveDiff tabs with separate-line ViewZone value bands below code lines " &
              "alongside Agent Activity (top) and Variables / Scratchpad (bottom)"),
      story("NoirAgentActivityCollapsed", "Noir Agent Activity: Collapsed", "layout",
            "noir-workbench", "agent-activity-collapsed",
            description = "Full-screen CodeTracer workbench showing calm collapsed post-turn " &
              "Agent Activity cards beside the green patched settlement.nr Omniscience editor"),
      story("NoirAgentActivityExpanded", "Noir Agent Activity: Expanded", "layout",
            "noir-workbench", "agent-activity-expanded",
            description = "Full-screen CodeTracer workbench showing expanded Agent Activity " &
              "MCP tool cards (Value Origin and Tracepoint drawers open) beside LiveDiff Call 2 / 2"),
      story("OmniscienceDisplayModesWorkbench", "Omniscience Display Modes Workbench", "layout",
            "flow-modes-workbench", "modes",
            description = "Full-screen 1920x1080 CodeTracer debugging workbench with FILES, interactive " &
              "Omniscience editor (Default | Inline | Timeline + Before/After " &
              "selector), VARIABLES, CALLTRACE, caption bar, and status bar"),
      story("OmniscienceTimelineWorkbench", "Omniscience Timeline (Full Screen)", "layout",
            "flow-modes-workbench", "timeline",
            description = "Full-screen 1920x1080 CodeTracer debugging workbench focused on Omniscience " &
              "Timeline with non-loop variables, nested 4x16 + 48-step loop tracks, shipped noUiSlider " &
              "headers, clickable variable labels, whitespace-hover zoom %, FILES, VARIABLES, and CALLTRACE"),
      story("ShaderDebuggingWorkbench", "Shader Debugging Workbench (First-Class GPU Context)", "layout",
            "shader-workbench", "gpu-context",
            description = "Full-screen 1920x1080 CodeTracer debugger with an active first-class GPU shader " &
              "execution context in the caption-bar switcher alongside the CPU process: standard Source Editor " &
              "with 3-mode Omniscience over shaders/pbr_lighting.frag, Low-Level Code (SPIR-V + SSA registers), " &
              "standard Variables tree (expandable vec2/vec3/vec4), standard Call Trace, and Pixel History"),
      story("StandaloneAppShell", "Standalone App Shell", "layout",
            "standalone-app-shell"),
      panel("Welcome", "Welcome", "welcome-screen"),
    ])

func terminalOutputSection(): CodeTracerStorySection =
  CodeTracerStorySection(
    title: "CodeTracer/Compatibility/Terminal Output",
    group: "Compatibility / Terminal Output",
    module: "TerminalOutput",
    description: "The terminal output panel's original stories",
    stories: @[
      panel("Populated", "Populated", "terminal-output", "demo",
            "terminal-output-populated"),
      panel("Empty", "Empty", "terminal-output", "empty",
            "terminal-output-empty",
            state = "empty"),
      panel("Loading", "Loading", "terminal-output", "loading",
            "terminal-output-loading",
            state = "loading"),
    ])

const agentHarborPanelNames = [
  ("agent-harbor-fleet", "Fleet Snapshot"),
  ("agent-harbor-session-list", "Sessions"),
  ("agent-harbor-initiatives", "Initiatives"),
  ("agent-harbor-initiative-progress", "Initiative Progress"),
  ("agent-harbor-session-activity", "Agent Activity"),
  ("agent-harbor-suggested-actions", "Agent Activity"),
  ("agent-harbor-changes", "Changes"),
  ("agent-harbor-inbox", "Inbox"),
  ("agent-harbor-inbox-item", "Inbox"),
  ("agent-harbor-tests", "Test Results"),
  ("agent-harbor-trace-links", "Agent Activity"),
]
  ## Each Agent Harbor panel's own name: what its golden-layout tab says in
  ## every story of it, whichever state the story shows.

func withAgentHarborPanelNames(section: CodeTracerStorySection): CodeTracerStorySection =
  result = section
  for story in result.stories.mitems:
    if story.kind == "panel":
      for (surface, title) in agentHarborPanelNames:
        if story.surface == surface: story.frameTitle = title

func codeTracerStorySections*(): seq[CodeTracerStorySection] =
  ## Every story, by section, in the order the editor lists them: the Agent
  ## Harbor prototypes first, then CodeTracer's existing surfaces.
  @[
    agentHarborSection().withAgentHarborPanelNames(),
    panelsSection(),
    componentsSection(),
    viewsSection(),
    fixturesSection(),
    layoutsSection(),
    terminalOutputSection(),
  ]

func frameTitleOf*(story: CodeTracerStory): string =
  ## The title the story's frame shows: the panel's own name where the
  ## story names one, else the story's name.
  if story.frameTitle.len > 0: story.frameTitle else: story.name

func describe*(story: CodeTracerStory): string =
  ## The story's description, or one naming what it mounts.
  if story.description.len > 0: story.description
  else: story.kind & " " & story.surface & ", fixture " & story.fixture

func validateStorySections*(sections: seq[CodeTracerStorySection]): seq[string] =
  ## The problems that would make the two surfaces disagree or a story
  ## unreachable: a duplicate section title, group or module, a duplicate
  ## export or name inside a section (StoryBook ids and editor story refs
  ## must be unique), an export name StoryBook cannot index (it must be a
  ## capitalised identifier), an unknown kind or state, and a fixture named
  ## for a state (`empty`, `loading`, `error`) in a story that does not
  ## declare that state. Empty means valid.
  var titles, groups, modules: HashSet[string]
  for section in sections:
    if section.title in titles: result.add "duplicate section title " & section.title
    if section.group in groups: result.add "duplicate editor group " & section.group
    if section.module in modules: result.add "duplicate module " & section.module
    titles.incl section.title
    groups.incl section.group
    modules.incl section.module
    if section.stories.len == 0:
      result.add section.title & " has no stories"
    var exports, names: HashSet[string]
    for story in section.stories:
      let where = section.title & "/" & story.exportName
      if story.exportName in exports: result.add "duplicate export " & where
      if story.name in names: result.add "duplicate name " & section.title & "/" & story.name
      exports.incl story.exportName
      names.incl story.name
      if story.exportName.len == 0 or story.exportName[0] notin {'A'..'Z'} or
          not story.exportName.allCharsInSet(IdentChars):
        result.add "export name is not a capitalised identifier: " & where
      if story.kind notin storyKinds:
        result.add "unknown kind " & story.kind & " in " & where
      if story.surface.len == 0 or story.fixture.len == 0:
        result.add "missing surface or fixture in " & where
      if story.state notin storyStates:
        result.add "unknown state " & story.state & " in " & where
      # A fixture named for a state shows that state, so the story must say
      # so: the render check holds a `data` story to showing data.
      for word in ["empty", "loading", "error"]:
        if (story.fixture == word or story.fixture.endsWith("-" & word)) and
            story.state != word:
          result.add where & ": fixture " & story.fixture & " shows the " &
            word & " state; declare state = \"" & word & "\""
