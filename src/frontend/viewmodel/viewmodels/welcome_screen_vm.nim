## viewmodels/welcome_screen_vm.nim
##
## WelcomeScreenVM — ViewModel for the Welcome Screen.
##
## The Welcome Screen is the first surface the IDE shows when launched
## without a trace argument.  The legacy ``WelcomeScreenComponent``
## (see ``frontend/ui/welcome_screen.nim``) implemented it via a Karax
## ``method render`` that:
##
## - Held the recent-traces and recent-folders lists on the component
##   instance (``self.data.recentTraces`` / ``self.data.recentFolders``).
## - Held the start-options buttons as a stateful ``seq`` with a
##   per-option ``hovered`` flag mutated by ``onmouseover`` /
##   ``onmouseleave`` handlers.
## - Switched between three mutually-exclusive surfaces via three
##   ``bool`` flags (``welcomeScreen`` / ``newRecordScreen`` /
##   ``openOnlineTrace``).
## - Stored the new-record form state on the component instance under
##   ``newRecord`` (executable / args / workDir / outputFolder /
##   defaultOutputFolder + a ``RecordScreenFormValidator``).
##
## This ViewModel mirrors the same concepts in a platform-neutral,
## reactive shape so headless tests can drive the same flows the
## ``welcome-screen/*.spec.ts`` files assert.  Three GUI specs live in
## the welcome-screen directory (per
## ``.agents/gui-vm-test-pairing-audit.txt`` Cluster B):
##
##   - ``welcome_screen.spec.ts``   (7 tests)  — recent-traces /
##     recent-folders / start-options / hover tooltip.
##   - ``edit_mode.spec.ts``        (4 tests)  — edit-mode swap, no
##     welcome surface, file-system panel becomes available.
##   - ``launch_config.spec.ts``   (10 tests)  — Debug submenu /
##     Launch Configurations entries / clickable items / Python:
##     Fibonacci + Ruby: Fibonacci entries.
##
## Reactive surface (per the audit's §3.2 signal listing):
## - ``recentTraces``    — list of recently captured traces (oldest
##                         first; the legacy view renders newest at
##                         the top after sorting upstream).
## - ``recentFolders``   — list of recently opened project folders.
## - ``startOptions``    — start-options buttons in render order.
## - ``startOptionsNote`` — a standing sentence under the start-options
##                         strip, or ``""`` for none.  Set by the arm
##                         alongside ``startOptions``; see
##                         ``webWelcomeStartOptions`` / issue #734.
## - ``hoveredRecording`` — UUIDv7 recording-id of the currently-hovered
##                         recent-trace row (the legacy view used a
##                         per-trace tooltip; mirroring it as one
##                         signal lets a single render-effect drive
##                         the ``recent-trace-tooltip`` visibility).
##                         Empty string == ``NO_HOVERED_RECORDING``.
## - ``hoveredOption``   — ``Option[string]`` of the currently-hovered
##                         option ``key``.  Mirrors the legacy
##                         ``WelcomeScreenOption.hovered`` field but
##                         derived from one signal so option records
##                         stay immutable.
## - ``editMode``        — ``true`` when the IDE is in edit mode (no
##                         welcome surface; main UI shown).  Mirrors
##                         the GUI spec's ``launchMode = "edit"``
##                         path.
## - ``mode``            — currently active welcome surface
##                         (``wsmWelcome`` / ``wsmNewRecord`` /
##                         ``wsmOnlineTrace`` / ``wsmEdit``).
## - ``loading``         — overlay flag while a trace, folder or shell
##                         started from the welcome screen is loading.
##                         Owned here: hosts report what happened through
##                         ``applyLoadEvent`` and never keep a copy.
## - ``loadingRecordingId`` — UUIDv7 recording-id of the trace currently
##                         being loaded; empty string ==
##                         ``NO_LOADING_RECORDING`` means "no recording
##                         being loaded".
## - ``launchConfig``    — reactive ``LaunchConfigState`` carrying the
##                         configs list, the currently selected slug,
##                         and the ``editFolderPath`` fixture
##                         parameter.
## - ``newRecord``       — reactive ``NewRecordFormState`` (executable
##                         / args / workDir / outputFolder /
##                         defaultOutputFolder).
##
## Derived:
## - ``hasRecentTraces``  — convenience memo for the empty-state
##                          fallback in ``recentProjectsView``.
## - ``hasRecentFolders`` — convenience memo for the empty-state
##                          fallback in ``recentFoldersView``.
## - ``activeStartOptions`` — start-options filtered to the
##                            non-inactive entries (the legacy view
##                            still renders inactive ones with a
##                            modifier; this memo lets headless
##                            tests assert on the click-effective
##                            list separately).
## - ``selectedLaunchConfig`` — convenience memo of the launch-config
##                              entry whose slug matches
##                              ``launchConfig.selectedSlug``.
##
## The VM never imports the legacy ``frontend/types`` ref-object
## bestiary so the same code compiles on native and JS without
## touching ``cstring`` / ``langstring``.  The legacy bridge
## (``ui/welcome_screen.nim``, future iteration) is responsible for
## translating ``Trace`` / ``RecentFolder`` / ``WelcomeScreenOption``
## ref-objects into the value-record shapes below.

import std/[json, options, strutils]

import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ../backend/backend_service
import ../store/[replay_data_store, types]

const
  NO_HOVERED_RECORDING* = ""
    ## Sentinel for ``hoveredRecording`` — mirrors the legacy "no trace
    ## hovered" state where the Karax view rendered no
    ## ``recent-trace-tooltip`` with the ``visible`` modifier.
    ## M-REC-3: switched from ``-1`` (int) to ``""`` (UUIDv7 string)
    ## per the recording-id type flip, and the sentinel was renamed
    ## from ``NO_HOVERED_TRACE`` for the wider recording-id semantic
    ## cleanup.
  NO_LOADING_RECORDING* = ""
    ## Sentinel for ``loadingRecordingId``.  M-REC-3: see
    ## ``NO_HOVERED_RECORDING``.

type
  WelcomeLoadEventKind* = enum
    ## What happened to a load started from the welcome screen.
    wleStarted  ## a load began: a click here, or the host announcing one
    wleRefused  ## the main process refused or failed the load
    wleEnded    ## the load finished, or the welcome surface went away

  WelcomeLoadEvent* = object
    ## One fact a host reports about a load. A load is fired over IPC and its
    ## outcome only comes back as pushes, so there is no future to await: the
    ## host turns each push into one of these and `applyLoadEvent` decides.
    case kind*: WelcomeLoadEventKind
    of wleStarted:
      recordingId*: string
        ## `NO_LOADING_RECORDING` for a load that is not a recording.
    of wleRefused:
      message*: string
      preserveLoading*: bool
        ## The refused request was a second one in the tab whose own load is
        ## still running: explain, but leave that load's overlay alone.
      surfaceShown*: bool
        ## The host shows a welcome surface (welcome, new-record or online
        ## trace view) in the active tab.
    of wleEnded:
      discard

  NewRecordFormState* = object
    ## Reactive state for the new-record form surface.
    ##
    ## Mirrors the legacy ``NewTraceRecord`` ref-object minus the
    ## ``RecordScreenFormValidator`` ref (validation is recomputed
    ## as a derived memo, not held on the form state).  All fields
    ## are plain ``string`` / ``seq[string]`` to stay platform-neutral.
    executable*: string
    args*: seq[string]
    workDir*: string
    outputFolder*: string
    defaultOutputFolder*: bool
    languageHint*: string
    targetKind*: RecordTargetKind
    backendChoice*: RecordBackendChoice

  LaunchConfigRequest* = object
    ## What `launchSelectedConfig` resolved, handed to the host to perform.
    ##
    ## `configIndex` is the entry's position in `launchConfig.configs`, which
    ## is the ONE field the VM cannot check for itself. The main process keys
    ## `CODETRACER::record-with-launch-config` by index into
    ## `getLaunchConfigsForWorkspace` (`index/traces.nim:1034`), while
    ## everything on this side is keyed by `slug`. The two agree only because
    ## the host installs `setLaunchConfigs` from that same list, in order — so
    ## a host that reorders or filters the list before installing it MUST
    ## translate the slug itself rather than trusting this index.
    configIndex*: int
    slug*: string
    language*: string
    program*: string
    recordBackend*: string
    startsLive*: bool
    debugSessionMode*: DebugSessionMode

  NewRecordRequest* = object
    ## What `submitNewRecord` resolved, handed to the host to perform.
    ## Mirrors the fields the legacy `CODETRACER::new-record` payload carries
    ## plus the session-mode decision the VM owns.
    executable*: string
    args*: seq[string]
    workDir*: string
    outputFolder*: string
    defaultOutputFolder*: bool
    languageHint*: string
    targetKind*: RecordTargetKind
    recordBackend*: string
    startsLive*: bool
    debugSessionMode*: DebugSessionMode

  WelcomeScreenVM* = ref object of ViewModel
    ## Reactive state for the Welcome Screen surface.
    store*: ReplayDataStore

    # -- Mutable state --
    recentTraces*: Signal[seq[RecentTraceRecord]]
    recentFolders*: Signal[seq[RecentFolderRecord]]
    startOptions*: Signal[seq[WelcomeStartOptionRecord]]
    startOptionsNote*: Signal[string]
      ## A standing sentence under the start-options strip, or "" for none.
      ## The desktop leaves it empty; the web arm sets `WebStartOptionsNote`,
      ## because on that arm EVERY option is refused and a screen of grey
      ## buttons with no text is what got issue #734 filed as a bug.
    # M-REC-2: trace ids are UUIDv7 strings now.
    hoveredRecording*: Signal[string]
    hoveredOption*: Signal[string]
    editMode*: Signal[bool]
    mode*: Signal[WelcomeScreenMode]
    loading*: Signal[bool]
    loadingRecordingId*: Signal[string]
    loadError*: Signal[string]
    onlineTraceInput*: Signal[string]
    launchConfig*: Signal[LaunchConfigState]
    newRecord*: Signal[NewRecordFormState]
    recordBackendAvailability*: Signal[RecordBackendAvailability]

    # -- Derived state --
    hasRecentTraces*: Memo[bool]
    hasRecentFolders*: Memo[bool]
    activeStartOptions*: Memo[seq[WelcomeStartOptionRecord]]
    selectedLaunchConfig*: Memo[Option[LaunchConfigEntry]]
    recordBackendOptions*: Memo[seq[RecordBackendOption]]
    showRecordBackendChoice*: Memo[bool]
    newRecordStartsLive*: Memo[bool]
    newRecordSessionMode*: Memo[DebugSessionMode]

    # -- Host seam: callbacks wired by the host (ui/welcome_screen.nim) --
    #
    # These four flows are Electron main-process concerns — opening a
    # recording, opening a folder, starting a recorder, launching a debug
    # configuration. They are NOT replay-engine commands, and the four
    # `ct/...` strings they used to send through `store.backend` were
    # implemented by no engine in this repo (`backend/dap_dialect.md` §7
    # listed them among nine such). In production this VM's backend is a stub
    # that resolves `%*{}` for every command (`ui/welcome_screen.nim`'s
    # `ensureWelcomeScreenVm`), so those sends reached nothing at all while
    # the mock-backend tests stayed green — the same shape as
    # `ErrorsVM.jumpToProblem`'s `ct/jump-location`, and fixed the same way.
    #
    # The host owns the IPC; the VM owns the decision. A host that installs
    # these callbacks performs the flow, a host that does not gets an
    # explicit no-op rather than a command nothing answers.
    onLoadRecentTrace*: proc(recordingId: string)
      ## Open a recording by id. `ui/welcome_screen.nim` sends
      ## `CODETRACER::load-recent-trace`.
    onLoadRecentFolder*: proc(folderPath: string)
      ## Open a project folder. `CODETRACER::load-recent-folder`.
    onLaunchConfig*: proc(request: LaunchConfigRequest)
      ## Launch a debug configuration.
      ## `CODETRACER::record-with-launch-config`, keyed by `configIndex`.
    onSubmitNewRecord*: proc(request: NewRecordRequest)
      ## Start a new recording. `CODETRACER::new-record`.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc defaultRecordHostPlatform*(): RecordHostPlatform =
  when defined(windows):
    rhpWindows
  elif defined(macosx):
    rhpMacos
  elif defined(linux):
    rhpLinux
  else:
    rhpOther

proc defaultRecordBackendAvailability*(): RecordBackendAvailability =
  RecordBackendAvailability(
    nativeBackendInstalled: false,
    hostPlatform: defaultRecordHostPlatform(),
  )

proc emptyNewRecord*(): NewRecordFormState =
  ## Fresh ``NewRecordFormState`` with the defaults the Karax
  ## ``loadInitialOptions`` proc seeds when the user clicks
  ## ``"Record new trace"``.  ``defaultOutputFolder`` starts ``true``
  ## so the output-folder input is rendered as a placeholder until
  ## the user explicitly disables it.
  NewRecordFormState(
    executable: "",
    args: @[],
    workDir: "",
    outputFolder: "",
    defaultOutputFolder: true,
    languageHint: "",
    targetKind: recordTargetAuto,
    backendChoice: recordBackendMcr,
  )

proc normalizeLanguageName(value: string): string =
  result = value.strip.toLowerAscii
  if result.startsWith("."):
    result = result[1..^1]

proc extensionFromPath(path: string): string =
  let slash = max(path.rfind('/'), path.rfind('\\'))
  let filename =
    if slash >= 0 and slash + 1 < path.len: path[slash + 1..^1]
    else: path
  let dot = filename.rfind('.')
  if dot >= 0 and dot + 1 < filename.len:
    result = filename[dot + 1..^1].normalizeLanguageName
  else:
    result = ""

proc languageHintForForm(form: NewRecordFormState): string =
  if form.languageHint.strip.len > 0:
    form.languageHint.normalizeLanguageName
  else:
    extensionFromPath(form.executable)

proc classifyLanguageOrPath*(languageOrExtension, path: string):
    RecordTargetKind =
  let lang =
    if languageOrExtension.strip.len > 0:
      languageOrExtension.normalizeLanguageName
    else:
      extensionFromPath(path)

  case lang
  of "c", "h", "cc", "cpp", "cxx", "hpp", "hxx", "rust", "rs",
     "nim", "go", "pascal", "pas", "fortran", "f90", "d", "dlang",
     "crystal", "cr", "lean", "julia", "jl", "ada", "adb", "asm", "s":
    recordTargetNative
  of "python", "py", "ruby", "rb", "ruby(db)", "javascript", "js", "lua",
     "bash", "sh", "zsh", "elixir", "ex", "exs", "erlang", "erl", "hrl",
     "wasm", "rust-wasm", "rustwasm", "cpp-wasm", "cppwasm":
    recordTargetMaterializedLive
  of "noir", "nr", "solidity", "sol", "masm", "miden", "sway", "sw",
     "move", "polkavm", "cairo", "circom", "leo", "tolk", "aiken", "ak",
     "cadence", "cdc", "solana":
    recordTargetMaterializedReplayOnly
  else:
    if path.strip.len > 0 and extensionFromPath(path).len == 0:
      recordTargetNative
    else:
      recordTargetAuto

proc inferredRecordTargetKind*(form: NewRecordFormState): RecordTargetKind =
  if form.targetKind != recordTargetAuto:
    return form.targetKind
  classifyLanguageOrPath(form.languageHintForForm, form.executable)

proc recordBackendWireName*(backend: RecordBackendChoice): string =
  case backend
  of recordBackendMcr: "mcr"
  of recordBackendRr: "rr"
  of recordBackendTtd: "ttd"
  of recordBackendMaterialized: "db"

proc recordBackendChoiceFromWireName*(value: string): RecordBackendChoice =
  case value.normalizeLanguageName
  of "rr": recordBackendRr
  of "ttd": recordBackendTtd
  of "db", "materialized": recordBackendMaterialized
  else: recordBackendMcr

proc nativeBackendAllowed(backend: RecordBackendChoice;
                          platform: RecordHostPlatform): bool =
  case platform
  of rhpLinux:
    backend in {recordBackendMcr, recordBackendRr}
  of rhpWindows:
    backend in {recordBackendMcr, recordBackendTtd}
  of rhpMacos:
    backend == recordBackendMcr
  of rhpOther:
    backend == recordBackendMcr

proc nativeBackendOptions(availability: RecordBackendAvailability):
    seq[RecordBackendOption] =
  if not availability.nativeBackendInstalled:
    return @[]

  result.add(RecordBackendOption(
    backend: recordBackendMcr,
    label: "MCR",
    description: "Live debugging and replay",
  ))
  case availability.hostPlatform
  of rhpLinux:
    result.add(RecordBackendOption(
      backend: recordBackendRr,
      label: "RR",
      description: "Record first, replay after completion",
    ))
  of rhpWindows:
    result.add(RecordBackendOption(
      backend: recordBackendTtd,
      label: "TTD",
      description: "Record first, replay after completion",
    ))
  of rhpMacos, rhpOther:
    discard

proc effectiveRecordBackend*(form: NewRecordFormState;
                             availability: RecordBackendAvailability):
    RecordBackendChoice =
  let target = form.inferredRecordTargetKind
  if target != recordTargetNative:
    return recordBackendMaterialized
  if form.backendChoice.nativeBackendAllowed(availability.hostPlatform):
    form.backendChoice
  else:
    recordBackendMcr

proc sessionModeForRecording*(target: RecordTargetKind;
                              backend: RecordBackendChoice;
                              availability: RecordBackendAvailability):
    DebugSessionMode =
  case target
  of recordTargetNative:
    if availability.nativeBackendInstalled and backend == recordBackendMcr:
      liveMcr
    else:
      completedReplay
  of recordTargetMaterializedLive:
    liveMaterialized
  of recordTargetMaterializedReplayOnly, recordTargetAuto:
    completedReplay

proc emptyLaunchConfig*(): LaunchConfigState =
  ## Fresh ``LaunchConfigState`` with no configs and no selection.
  LaunchConfigState(
    configs: @[],
    selectedSlug: "",
    editFolderPath: "",
  )

proc optionKey*(name: string): string =
  ## Mirror of the Karax view's option-class derivation:
  ## ``toLowerAscii($(option.name)).split().join("-")``.  Headless
  ## tests can use this to look up by stable key without hard-coding
  ## the Nim ``cstring`` / ``string`` divide.
  result = name.toLowerAscii
  result = result.replace(' ', '-')

# ---------------------------------------------------------------------------
# Start options — the arms, and the invariant that used to be violated
# ---------------------------------------------------------------------------
#
# ISSUE #734. The welcome screen's start-options strip is built once per arm:
# the desktop arm from a live `WelcomeScreenComponent`, the web arm from
# nothing at all (a statically hosted tab has no main process). Both used to
# hand-write one `WelcomeStartOptionRecord` literal per row, and the web arm's
# first literal said `inactive: false` for "Open folder" — an option nothing on that
# arm can perform. The view's `triggerStartOption` prefers the host callbacks,
# the web arm passes an EMPTY `WelcomeScreenCallbacks()` (there is no legacy
# component to build one from), and its `case` fallback has no `open-folder`
# arm, so the click reached `discard`. A live button that does nothing.
#
# The fix is not to flip that one literal. It is to make the literal
# impossible: an option is ACTIVE if and only if its kind is in the set of
# kinds the arm declares it can HANDLE, and every inactive option carries a
# reason. Both properties are established by `welcomeStartOptionRecords` and
# neither arm can restate them differently, because neither arm writes a
# record any more.

type
  WelcomeStartOptionKind* = enum
    ## The six start options, in render order.  The enum — rather than the
    ## bare key strings — is what lets an arm's ACTIVE set and its HANDLED set
    ## be the same value instead of two lists that agree by review.
    ##
    ## ISSUE #735 added `wsoNewFile`, and it is FIRST rather than appended.
    ## Order here is render order, and this is the only option every arm can
    ## perform: it needs no folder, no file on disk, no recorder and no main
    ## process.  On the web arm it is the only live row, and the one live
    ## action in a strip of refusals must not be the last thing read.
    wsoNewFile
    wsoOpenFolder
    wsoRecordNewTrace
    wsoOpenLocalTrace
    wsoOpenOnlineTrace
    wsoCodetracerShell

  StartOptionDisabledReasons* = array[WelcomeStartOptionKind, string]
    ## Per-kind explanation shown when the kind is not in an arm's active set.
    ## An empty entry falls back to ``StartOptionUnavailableHereReason`` so a
    ## disabled option is never reasonless.

const
  StartOptionNames*: array[WelcomeStartOptionKind, string] = [
    "New file",
    "Open folder",
    "Record new trace",
    "Open local trace",
    "Open online trace",
    "CodeTracer shell",
  ]

  StartOptionUnavailableHereReason* =
    "This option is not available on this CodeTracer surface."
    ## Last-resort reason.  Reaching it means an arm disabled an option and
    ## did not say why — better than silence, and the VM test names any
    ## option that falls through to it.

  # -- The desktop arm ------------------------------------------------------
  DesktopHandledStartOptions*: set[WelcomeStartOptionKind] =
    {wsoNewFile, wsoOpenFolder, wsoRecordNewTrace, wsoOpenLocalTrace,
     wsoOpenOnlineTrace, wsoCodetracerShell}
    ## Every kind `WelcomeScreenComponent.triggerWelcomeStartOption`'s `case`
    ## has an arm for.  Delete an arm there and this set must shrink with it.
    ##
    ## This one edge is MANUAL and nothing enforces it: `ui/welcome_screen.nim`
    ## is a `when defined(js)` renderer module this VM layer does not (and must
    ## not) import, so no test here can read that `case`.  Everything DOWNSTREAM
    ## of this set is enforced — `welcomeStartOptionRecords` computes `inactive`
    ## from it, and `unreachableStartOptions` checks the result — but the set
    ## itself is a claim about a file this module cannot see.

  DesktopTraceSharingOffReason* =
    "Trace sharing is turned off in this CodeTracer configuration."
  DesktopShellUnavailableReason* =
    "The CodeTracer shell is not available in this build yet."

  # -- The web arm ----------------------------------------------------------
  WebHandledStartOptions*: set[WelcomeStartOptionKind] = {wsoNewFile}
    ## ISSUE #735. Exactly one, and the promise behind it is built rather than
    ## claimed: `ui/web_entry_surface.enterNewFileEditMode` delivers
    ## `CODETRACER::no-trace` through the in-page transport — the same door
    ## `enterTemplateEditMode` uses and the same door `index/traces.nim` uses on
    ## the desktop — so the tab lands in Edit mode with one untitled buffer, and
    ## `installUntitledSaveHost` answers the save.
    ##
    ## The other five stay refused for the reason M52 established, which has not
    ## changed: a statically hosted tab has no Electron main process, so none of
    ## the `CODETRACER::…` messages `triggerWelcomeStartOption` sends for them is
    ## answered by anything; the platform facade refuses the folder picker by
    ## design (`viewmodel/host/web_browser.nim`'s `pickDirectory` resolves
    ## `unsupported`); and the two options the view can serve from the VM alone
    ## ("Record new trace", "Open online trace") open forms whose SUBMIT is the
    ## same unanswered IPC. Making this set larger is a promise, and the promise
    ## needs the flow behind it first.

  WebOpenFolderReason* =
    "This browser tab cannot read folders from your computer. " &
    "Install the CodeTracer desktop app to open a local project."
  WebRecordNewTraceReason* =
    "Recording runs a program on your machine, which a browser tab cannot " &
    "do. Use the CodeTracer desktop app to record a trace."
  WebOpenLocalTraceReason* =
    "This browser tab cannot read trace files from your computer. " &
    "Use the CodeTracer desktop app to open a local trace."
  WebOpenOnlineTraceReason* =
    "Downloading a shared trace is not available on this page yet."
  WebCodetracerShellReason* =
    "The CodeTracer shell records commands on your machine and is not " &
    "available in a browser tab."

  WebStartOptionsNote* =
    "This page runs CodeTracer in a browser tab, which has no access to " &
    "your computer's files and cannot run programs. Opening folders and " &
    "traces, and recording, need the CodeTracer desktop app — but " &
    "\"New file\" works here and opens an editor straight away."
    ## The standing line under the strip on the web arm.
    ##
    ## A per-button `title` explains ONE refusal to a user who already
    ## suspects the button and hovers it. Issue #734's reporter did not: four
    ## buttons were grey, one did nothing, and the screen said nothing at all
    ## — so the conclusion available to them was "broken". `Noir-Studio.md`
    ## §4.2 states the same rule for the storage tier ("stated in the UI",
    ## "says so before the first keystroke", "Never a blank failure"); this is
    ## that rule applied to the capability tier.
    ##
    ## ISSUE #735 added the second sentence's tail. The line's job is to stop
    ## the reader concluding the page is broken, and "everything here needs the
    ## desktop app" would now be FALSE as well as discouraging: one row is live,
    ## and a standing line that does not name it leaves the reader hunting for
    ## the single button that is not grey.

  # -- The native arm (the terminal and the GPUI window) -------------------
  NativeHandledStartOptions*: set[WelcomeStartOptionKind] =
    {wsoOpenFolder, wsoRecordNewTrace, wsoOpenLocalTrace}
    ## PLAT-51 deliverable 8 (Multi-Window-Tab-Management.md rule 3, the user,
    ## 2026-10-05): a new session tab on the terminal and in the GPUI window
    ## opens THIS screen, from these same records, and these three are what
    ## its host performs (`native_welcome.NativeWelcomeIntent`): open a
    ## folder (Edit mode over it), record a program (`ct record`, then open
    ## the recording), open a recording on disk. Same strip shape as every
    ## arm; the other three are refused with their reasons.

  NativeNewFileReason* =
    "New file opens an untitled editor, which the terminal and the GPUI " &
    "window do not have yet. Open a folder to edit its files."
  NativeOnlineTraceReason* =
    "Downloading a shared trace is not available in the terminal and the " &
    "GPUI window yet."

proc startOptionName*(kind: WelcomeStartOptionKind): string =
  StartOptionNames[kind]

proc startOptionKey*(kind: WelcomeStartOptionKind): string =
  ## Derived through `optionKey` rather than written out, so the key a record
  ## carries and the key the view turns into a CSS class cannot drift.
  optionKey(StartOptionNames[kind])

proc startOptionKindForKey*(key: string): Option[WelcomeStartOptionKind] =
  for kind in WelcomeStartOptionKind:
    if startOptionKey(kind) == key:
      return some(kind)
  none(WelcomeStartOptionKind)

proc welcomeStartOptionRecords*(active: set[WelcomeStartOptionKind];
                                reasons: StartOptionDisabledReasons):
    seq[WelcomeStartOptionRecord] =
  ## Build the full strip — one row per `WelcomeStartOptionKind` — for one arm.
  ##
  ## Two invariants hold by CONSTRUCTION here, which is the point of routing
  ## both arms through one builder:
  ##
  ## 1. ``inactive == (kind notin active)``. An arm that passes the set of
  ##    kinds it can HANDLE therefore cannot render a live button with no
  ##    behaviour behind it — issue #734's "Open folder" bug.
  ## 2. A record with ``inactive == true`` always has a non-empty
  ##    ``disabledReason``. A greyed control that does not say why is the
  ##    other half of the same issue.
  result = @[]
  for kind in WelcomeStartOptionKind:
    let inactive = kind notin active
    result.add(WelcomeStartOptionRecord(
      key: startOptionKey(kind),
      name: startOptionName(kind),
      inactive: inactive,
      disabledReason:
        if not inactive: ""
        elif reasons[kind].len > 0: reasons[kind]
        else: StartOptionUnavailableHereReason,
    ))

proc desktopWelcomeStartOptions*(showTraceSharing: bool):
    seq[WelcomeStartOptionRecord] =
  ## The desktop arm's strip.  Derived FROM `DesktopHandledStartOptions` by
  ## subtraction, so the active set is a subset of the handled set by
  ## construction rather than by two lists agreeing.
  var active = DesktopHandledStartOptions - {wsoCodetracerShell}
  if not showTraceSharing:
    active.excl(wsoOpenOnlineTrace)
  var reasons: StartOptionDisabledReasons
  reasons[wsoOpenOnlineTrace] = DesktopTraceSharingOffReason
  reasons[wsoCodetracerShell] = DesktopShellUnavailableReason
  welcomeStartOptionRecords(active, reasons)

proc nativeWelcomeStartOptions*(): seq[WelcomeStartOptionRecord] =
  ## PLAT-51: the native arm's strip — the terminal's and the GPUI window's
  ## new tab. The active set IS `NativeHandledStartOptions`.
  var reasons: StartOptionDisabledReasons
  reasons[wsoNewFile] = NativeNewFileReason
  reasons[wsoOpenOnlineTrace] = NativeOnlineTraceReason
  reasons[wsoCodetracerShell] = DesktopShellUnavailableReason
  welcomeStartOptionRecords(NativeHandledStartOptions, reasons)

proc webWelcomeStartOptions*(): seq[WelcomeStartOptionRecord] =
  ## The web arm's strip.  The active set IS `WebHandledStartOptions`, the
  ## same symbol, so "shown as live" and "can be performed" are one fact.
  var reasons: StartOptionDisabledReasons
  reasons[wsoOpenFolder] = WebOpenFolderReason
  reasons[wsoRecordNewTrace] = WebRecordNewTraceReason
  reasons[wsoOpenLocalTrace] = WebOpenLocalTraceReason
  reasons[wsoOpenOnlineTrace] = WebOpenOnlineTraceReason
  reasons[wsoCodetracerShell] = WebCodetracerShellReason
  welcomeStartOptionRecords(WebHandledStartOptions, reasons)

proc unreachableStartOptions*(options: openArray[WelcomeStartOptionRecord];
                              handled: set[WelcomeStartOptionKind]):
    seq[string] =
  ## The keys of every option rendered as LIVE that the arm cannot perform.
  ## Empty is the only acceptable answer; a non-empty one is issue #734.
  ##
  ## An unrecognised key counts as unreachable: a hand-written record whose
  ## key is misspelled reaches the view's `case` fallback and `discard`s, which
  ## is exactly the same dead click.
  result = @[]
  for opt in options:
    if opt.inactive:
      continue
    let kind = startOptionKindForKey(opt.key)
    if kind.isNone or kind.get notin handled:
      result.add(opt.key)

proc reasonlessDisabledStartOptions*(
    options: openArray[WelcomeStartOptionRecord]): seq[string] =
  ## The keys of every greyed-out option that does not say why it is greyed
  ## out — the usability half of issue #734.
  result = @[]
  for opt in options:
    if opt.inactive and opt.disabledReason.len == 0:
      result.add(opt.key)

# ---------------------------------------------------------------------------
# Actions — recent traces / recent folders
# ---------------------------------------------------------------------------

proc setRecentTraces*(vm: WelcomeScreenVM; traces: seq[RecentTraceRecord]) =
  ## Bulk-replace the recent-traces list.  Used by the legacy bridge
  ## to mirror ``self.data.recentTraces`` into the VM whenever the
  ## main process emits the latest list.  Resets ``hoveredRecording`` so
  ## a stale tooltip from the previous list cannot bleed through.
  vm.recentTraces.val = traces
  vm.hoveredRecording.val = NO_HOVERED_RECORDING

proc addRecentTrace*(vm: WelcomeScreenVM; trace: RecentTraceRecord) =
  ## Append a single trace to the recent-traces list.  Used when the
  ## main process emits ``CODETRACER::recent-trace-added`` after a
  ## fresh recording.
  var entries = vm.recentTraces.val
  entries.add(trace)
  vm.recentTraces.val = entries

proc setRecentFolders*(vm: WelcomeScreenVM; folders: seq[RecentFolderRecord]) =
  ## Bulk-replace the recent-folders list.
  vm.recentFolders.val = folders

proc setStartOptions*(vm: WelcomeScreenVM;
                     options: seq[WelcomeStartOptionRecord]) =
  ## Bulk-replace the start-options list.  Resets ``hoveredOption``
  ## so a stale ``hovered`` modifier from a previously-rendered
  ## option does not survive into the new list.
  vm.startOptions.val = options
  vm.hoveredOption.val = ""

proc setStartOptionsNote*(vm: WelcomeScreenVM; note: string) =
  ## Set (or clear, with "") the standing line under the start-options strip.
  vm.startOptionsNote.val = note

# ---------------------------------------------------------------------------
# Actions — hover state
# ---------------------------------------------------------------------------

proc hoverTrace*(vm: WelcomeScreenVM; recordingId: string) =
  ## Set the currently-hovered recording.  ``NO_HOVERED_RECORDING``
  ## clears the hover.
  vm.hoveredRecording.val = recordingId

proc clearHoveredTrace*(vm: WelcomeScreenVM) =
  ## Clear the recording-hover state — mirrors a Karax ``onmouseleave``
  ## firing on the recent-trace row.
  vm.hoveredRecording.val = NO_HOVERED_RECORDING

proc hoverOption*(vm: WelcomeScreenVM; key: string) =
  ## Set the currently-hovered start-option.  Empty string clears
  ## the hover.
  vm.hoveredOption.val = key

proc clearHoveredOption*(vm: WelcomeScreenVM) =
  ## Clear the start-option hover state.
  vm.hoveredOption.val = ""

# ---------------------------------------------------------------------------
# Actions — mode / edit-mode toggling
# ---------------------------------------------------------------------------

proc setMode*(vm: WelcomeScreenVM; mode: WelcomeScreenMode) =
  ## Switch the welcome-screen surface.  ``wsmEdit`` also flips
  ## ``editMode`` to ``true`` so the legacy bridge can mirror both
  ## flags from one action.  Conversely, switching to any other
  ## mode flips ``editMode`` back to ``false`` to keep the two
  ## signals consistent.
  vm.mode.val = mode
  vm.editMode.val = mode == wsmEdit

proc enterEditMode*(vm: WelcomeScreenVM; folderPath: string = "") =
  ## Convenience wrapper: switch to edit mode and persist the
  ## ``folderPath`` on the launch-config so the GUI spec's
  ## ``editFolderPath`` fixture parameter has a single observable
  ## location in the VM.
  vm.setMode(wsmEdit)
  var lc = vm.launchConfig.val
  lc.editFolderPath = folderPath
  vm.launchConfig.val = lc

proc exitEditMode*(vm: WelcomeScreenVM) =
  ## Leave edit mode and return to the welcome surface.  The
  ## launch-config ``editFolderPath`` is cleared so subsequent
  ## edit-mode entries cannot inherit a stale path.
  vm.setMode(wsmWelcome)
  var lc = vm.launchConfig.val
  lc.editFolderPath = ""
  vm.launchConfig.val = lc

proc showWelcome*(vm: WelcomeScreenVM) =
  ## Swap to the welcome surface (used by the new-record / online-
  ## trace surfaces' "Back" buttons).
  vm.setMode(wsmWelcome)
  vm.onlineTraceInput.val = ""

proc showNewRecord*(vm: WelcomeScreenVM) =
  ## Swap to the new-record-form surface and reset the form to its
  ## empty defaults — mirrors the legacy ``Record new trace`` button.
  vm.setMode(wsmNewRecord)
  vm.newRecord.val = emptyNewRecord()

proc showOnlineTrace*(vm: WelcomeScreenVM) =
  ## Swap to the online-trace download surface — mirrors the legacy
  ## ``Open online trace`` button.
  vm.setMode(wsmOnlineTrace)
  vm.onlineTraceInput.val = ""

proc setOnlineTraceInput*(vm: WelcomeScreenVM; value: string) =
  ## Update the current online-trace download input value.  The
  ## legacy Karax view stored this on ``newDownload.args``; the VM
  ## keeps the typed text as one plain string so the IsoNim view can
  ## bind the input field directly without depending on the legacy ref.
  vm.onlineTraceInput.val = value

# ---------------------------------------------------------------------------
# Actions — loading overlay
# ---------------------------------------------------------------------------

proc beginLoadingTrace*(vm: WelcomeScreenVM; recordingId: string) =
  ## Flip the loading overlay on and remember which recording is being
  ## loaded, clearing any earlier refusal.  Hosts reach it through
  ## ``applyLoadEvent(loadStarted(...))``.
  vm.loading.val = true
  vm.loadError.val = ""
  vm.loadingRecordingId.val = recordingId

proc endLoading*(vm: WelcomeScreenVM) =
  ## Tear the loading overlay down (``applyLoadEvent(loadEnded())`` for
  ## hosts).  Used after the trace has finished loading
  ## (or after the load failed) so the welcome surface becomes
  ## interactive again.
  vm.loading.val = false
  vm.loadingRecordingId.val = NO_LOADING_RECORDING

proc setLoadError*(vm: WelcomeScreenVM; message: string) =
  ## Feedback is independent of loading: a refused second request from the
  ## same tab must explain itself without ending the original operation.
  vm.loadError.val = message

proc loadStarted*(recordingId = NO_LOADING_RECORDING): WelcomeLoadEvent =
  WelcomeLoadEvent(kind: wleStarted, recordingId: recordingId)

proc loadRefused*(message: string; preserveLoading, surfaceShown: bool):
    WelcomeLoadEvent =
  WelcomeLoadEvent(kind: wleRefused, message: message,
                   preserveLoading: preserveLoading,
                   surfaceShown: surfaceShown)

proc loadEnded*(): WelcomeLoadEvent =
  WelcomeLoadEvent(kind: wleEnded)

proc applyLoadEvent*(vm: WelcomeScreenVM; ev: WelcomeLoadEvent): bool
    {.discardable.} =
  ## The one place the loading overlay and the refused-load message change
  ## in response to the host. Returns whether the event concerns the welcome
  ## surface, i.e. whether the host should redraw it.
  ##
  ## A refusal applies only when something of the welcome surface is shown:
  ## a welcome view, or this overlay (a load the host pushed into a replay
  ## tab shows the overlay alone). A welcome component that stays behind a
  ## replay must not be redrawn over it. When it applies, the message is
  ## shown and, unless the refused request was a second one while this load
  ## keeps running, the overlay ends so the user can retry.
  case ev.kind
  of wleStarted:
    vm.beginLoadingTrace(ev.recordingId)
    true
  of wleEnded:
    vm.endLoading()
    true
  of wleRefused:
    if not (ev.surfaceShown or vm.loading.val):
      return false
    vm.setLoadError(ev.message)
    if not ev.preserveLoading:
      vm.endLoading()
    true

# ---------------------------------------------------------------------------
# Actions — launch config
# ---------------------------------------------------------------------------

proc setLaunchConfigs*(vm: WelcomeScreenVM;
                      configs: seq[LaunchConfigEntry]) =
  ## Bulk-replace the launch-config list.  Resets the selection if
  ## the previously-selected slug is no longer present so a stale
  ## reference cannot survive a refresh.
  var lc = vm.launchConfig.val
  lc.configs = configs
  let stillPresent = block:
    var found = false
    for entry in configs:
      if entry.slug == lc.selectedSlug:
        found = true
        break
    found
  if not stillPresent:
    lc.selectedSlug = ""
  vm.launchConfig.val = lc

proc selectLaunchConfig*(vm: WelcomeScreenVM; slug: string) =
  ## Set the selected launch-config slug.  Empty string clears the
  ## selection.  Out-of-range slugs are accepted verbatim so the VM
  ## stays compatible with optimistic updates from the legacy
  ## bridge.
  var lc = vm.launchConfig.val
  lc.selectedSlug = slug
  vm.launchConfig.val = lc

proc setEditFolderPath*(vm: WelcomeScreenVM; folderPath: string) =
  ## Update the edit-mode folder path without changing ``mode`` /
  ## ``editMode``.
  var lc = vm.launchConfig.val
  lc.editFolderPath = folderPath
  vm.launchConfig.val = lc

# ---------------------------------------------------------------------------
# Actions — new-record form
# ---------------------------------------------------------------------------

proc updateNewRecord*(vm: WelcomeScreenVM;
                     mutate: proc(form: var NewRecordFormState)) =
  ## Apply ``mutate`` to a copy of the current ``NewRecordFormState``
  ## and write it back.  Lets headless tests update one field at a
  ## time without the VM exposing a setter per legacy field.
  var form = vm.newRecord.val
  mutate(form)
  vm.newRecord.val = form

proc setRecordExecutable*(vm: WelcomeScreenVM; path: string) =
  ## Update the executable path on the new-record form.
  vm.updateNewRecord(proc(form: var NewRecordFormState) =
    form.executable = path)

proc setRecordArgs*(vm: WelcomeScreenVM; args: seq[string]) =
  ## Update the command-line arguments on the new-record form.
  vm.updateNewRecord(proc(form: var NewRecordFormState) =
    form.args = args)

proc setRecordWorkDir*(vm: WelcomeScreenVM; path: string) =
  ## Update the working directory on the new-record form.
  vm.updateNewRecord(proc(form: var NewRecordFormState) =
    form.workDir = path)

proc setRecordOutputFolder*(vm: WelcomeScreenVM; path: string) =
  ## Update the output folder on the new-record form.  Implicitly
  ## flips ``defaultOutputFolder`` off so the value is actually
  ## persisted (the Karax checkbox / input are mutually exclusive
  ## via the ``disabled`` attribute).
  vm.updateNewRecord(proc(form: var NewRecordFormState) =
    form.outputFolder = path
    form.defaultOutputFolder = path.len == 0)

proc setRecordLanguageHint*(vm: WelcomeScreenVM; language: string) =
  ## Set the recorder language hint supplied by launch config parsing or
  ## target detection. Empty falls back to extension-based inference.
  vm.updateNewRecord(proc(form: var NewRecordFormState) =
    form.languageHint = language)

proc setRecordTargetKind*(vm: WelcomeScreenVM; targetKind: RecordTargetKind) =
  ## Explicitly classify the target when extension inference is ambiguous
  ## (notably compiled binaries without a source extension).
  vm.updateNewRecord(proc(form: var NewRecordFormState) =
    form.targetKind = targetKind)

proc setRecordBackendChoice*(vm: WelcomeScreenVM;
                             backend: RecordBackendChoice) =
  ## Select the native recorder backend. Invalid choices for the host are
  ## ignored at dispatch time by ``effectiveRecordBackend``.
  vm.updateNewRecord(proc(form: var NewRecordFormState) =
    form.backendChoice = backend)

proc setRecordBackendAvailability*(vm: WelcomeScreenVM;
                                   availability: RecordBackendAvailability) =
  vm.recordBackendAvailability.val = availability
  if not vm.newRecord.val.backendChoice.nativeBackendAllowed(
      availability.hostPlatform):
    vm.setRecordBackendChoice(recordBackendMcr)

proc toggleDefaultOutputFolder*(vm: WelcomeScreenVM) =
  ## Flip the ``defaultOutputFolder`` flag.  Mirrors the Karax
  ## ``onchange`` handler on the form's checkbox.
  vm.updateNewRecord(proc(form: var NewRecordFormState) =
    form.defaultOutputFolder = not form.defaultOutputFolder)

proc isNewRecordValid*(vm: WelcomeScreenVM): bool =
  ## Lightweight client-side validity check.  Required: a non-empty
  ## ``executable``.  ``workDir`` and ``outputFolder`` are optional
  ## (the legacy ``RecordScreenFormValidator.requiredFields`` table
  ## marks only ``executable`` as required).
  vm.newRecord.val.executable.len > 0

# ---------------------------------------------------------------------------
# Actions — backend dispatches
# ---------------------------------------------------------------------------

proc loadRecentTrace*(vm: WelcomeScreenVM; recordingId: string) =
  ## Open a recent recording through the host.
  ##
  ## Unknown recording-ids are accepted (the bridge logs a warning); we
  ## pre-flip the loading overlay so the spec sees the spinner immediately,
  ## which is also why the state changes happen before the host call rather
  ## than in a completion handler.
  vm.store.setSessionMode(completedReplay)
  vm.beginLoadingTrace(recordingId)
  if vm.onLoadRecentTrace != nil:
    vm.onLoadRecentTrace(recordingId)

proc loadRecentFolder*(vm: WelcomeScreenVM; folderPath: string) =
  ## Open a recent project folder through the host.
  ##
  ## Folder loads transition the welcome surface into edit mode on the
  ## main-process side, so we mirror that locally rather than let the GUI
  ## race the IPC roundtrip.
  vm.loadError.val = ""
  vm.enterEditMode(folderPath)
  if vm.onLoadRecentFolder != nil:
    vm.onLoadRecentFolder(folderPath)

proc launchSelectedConfig*(vm: WelcomeScreenVM): bool =
  ## Launch the currently-selected launch-config entry through the host.
  ## Returns ``true`` when a launch was issued, ``false`` when no entry is
  ## selected, the selected slug is no longer in the configs list, or the
  ## entry is disabled.
  ##
  ## The return value reports the VM's DECISION, not the host's success: it
  ## is ``true`` for a resolved, enabled entry even when no host callback is
  ## installed, because "should this launch?" is what the caller asks and
  ## what every test here asserts.
  let lc = vm.launchConfig.val
  if lc.selectedSlug.len == 0:
    return false
  for index, entry in lc.configs:
    if entry.slug == lc.selectedSlug:
      if not entry.enabled:
        return false
      vm.loadError.val = ""
      let target = classifyLanguageOrPath(entry.language, entry.program)
      let backend =
        if target == recordTargetNative: recordBackendMcr
        else: recordBackendMaterialized
      let mode = sessionModeForRecording(
        target,
        backend,
        vm.recordBackendAvailability.val,
      )
      vm.store.setSessionMode(mode)
      if vm.onLaunchConfig != nil:
        vm.onLaunchConfig(LaunchConfigRequest(
          configIndex: index,
          slug: entry.slug,
          language: entry.language,
          program: entry.program,
          recordBackend: backend.recordBackendWireName,
          startsLive: mode in {liveMcr, liveMaterialized},
          debugSessionMode: mode,
        ))
      return true
  return false

proc submitNewRecord*(vm: WelcomeScreenVM): bool =
  ## Start a new recording through the host if the current
  ## ``NewRecordFormState`` is valid.  Returns ``true`` when the form
  ## passed validation, ``false`` when it did not.
  ##
  ## As with ``launchSelectedConfig``, the bool reports validation, not host
  ## success — an uninstalled callback is a host that does not record, not
  ## an invalid form.
  if not vm.isNewRecordValid:
    return false
  vm.loadError.val = ""
  let form = vm.newRecord.val
  let availability = vm.recordBackendAvailability.val
  let target = form.inferredRecordTargetKind
  let backend = form.effectiveRecordBackend(availability)
  let mode = sessionModeForRecording(target, backend, availability)
  vm.store.setSessionMode(mode)
  if vm.onSubmitNewRecord != nil:
    vm.onSubmitNewRecord(NewRecordRequest(
      executable: form.executable,
      args: form.args,
      workDir: form.workDir,
      outputFolder: form.outputFolder,
      defaultOutputFolder: form.defaultOutputFolder,
      languageHint: form.languageHint,
      targetKind: target,
      recordBackend: backend.recordBackendWireName,
      startsLive: mode in {liveMcr, liveMaterialized},
      debugSessionMode: mode,
    ))
  return true

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createWelcomeScreenVM*(store: ReplayDataStore): WelcomeScreenVM =
  ## Create a WelcomeScreenVM inside a reactive root owned by
  ## ``withViewModel``.  Sets every signal to its empty/inert default
  ## so headless tests start from a clean state and the IsoNim view
  ## (future iteration) renders the empty-state placeholders on
  ## first paint.  The reactive root is disposed via ``vm.dispose()``.
  withViewModel proc(dispose: proc()): WelcomeScreenVM =
    let recentTraces = createSignal(newSeq[RecentTraceRecord]())
    let recentFolders = createSignal(newSeq[RecentFolderRecord]())
    let startOptions = createSignal(newSeq[WelcomeStartOptionRecord]())
    let startOptionsNote = createSignal("")
    let hoveredRecording = createSignal(NO_HOVERED_RECORDING)
    let hoveredOption = createSignal("")
    let editMode = createSignal(false)
    let mode = createSignal(wsmWelcome)
    let loading = createSignal(false)
    let loadingRecordingId = createSignal(NO_LOADING_RECORDING)
    let loadError = createSignal("")
    let onlineTraceInput = createSignal("")
    let launchConfig = createSignal(emptyLaunchConfig())
    let newRecord = createSignal(emptyNewRecord())
    let recordBackendAvailability =
      createSignal(defaultRecordBackendAvailability())

    let hasRecentTraces = createMemo[bool] proc(): bool =
      recentTraces.val.len > 0

    let hasRecentFolders = createMemo[bool] proc(): bool =
      recentFolders.val.len > 0

    let activeStartOptions = createMemo[seq[WelcomeStartOptionRecord]] proc(): seq[WelcomeStartOptionRecord] =
      let all = startOptions.val
      result = newSeqOfCap[WelcomeStartOptionRecord](all.len)
      for opt in all:
        if not opt.inactive:
          result.add(opt)

    let selectedLaunchConfig = createMemo[Option[LaunchConfigEntry]] proc(): Option[LaunchConfigEntry] =
      let lc = launchConfig.val
      if lc.selectedSlug.len == 0:
        return none(LaunchConfigEntry)
      for entry in lc.configs:
        if entry.slug == lc.selectedSlug:
          return some(entry)
      none(LaunchConfigEntry)

    let recordBackendOptions = createMemo[seq[RecordBackendOption]] proc():
        seq[RecordBackendOption] =
      if newRecord.val.inferredRecordTargetKind == recordTargetNative:
        nativeBackendOptions(recordBackendAvailability.val)
      else:
        @[]

    let showRecordBackendChoice = createMemo[bool] proc(): bool =
      recordBackendOptions.val.len > 1

    let newRecordSessionMode = createMemo[DebugSessionMode] proc():
        DebugSessionMode =
      let form = newRecord.val
      let availability = recordBackendAvailability.val
      let target = form.inferredRecordTargetKind
      let backend = form.effectiveRecordBackend(availability)
      sessionModeForRecording(target, backend, availability)

    let newRecordStartsLive = createMemo[bool] proc(): bool =
      newRecordSessionMode.val in {liveMcr, liveMaterialized}

    WelcomeScreenVM(
      store: store,
      recentTraces: recentTraces,
      recentFolders: recentFolders,
      startOptions: startOptions,
      startOptionsNote: startOptionsNote,
      hoveredRecording: hoveredRecording,
      hoveredOption: hoveredOption,
      editMode: editMode,
      mode: mode,
      loading: loading,
      loadingRecordingId: loadingRecordingId,
      loadError: loadError,
      onlineTraceInput: onlineTraceInput,
      launchConfig: launchConfig,
      newRecord: newRecord,
      recordBackendAvailability: recordBackendAvailability,
      hasRecentTraces: hasRecentTraces,
      hasRecentFolders: hasRecentFolders,
      activeStartOptions: activeStartOptions,
      selectedLaunchConfig: selectedLaunchConfig,
      recordBackendOptions: recordBackendOptions,
      showRecordBackendChoice: showRecordBackendChoice,
      newRecordStartsLive: newRecordStartsLive,
      newRecordSessionMode: newRecordSessionMode,
      disposeProc: dispose,
    )
