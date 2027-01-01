# FIRST, AND THE POSITION IS LOAD-BEARING — NS9.
#
# `web_boot` starts the web instantiation's `boot()` in its own module
# initialiser, and a Nim module initialises before the module that imports it.
# Putting this line at the top is what makes `boot()` run BEFORE
# `ui/agent_activity`'s module-scope `monaco.editor.createModel`.
#
# That matters because `monaco` comes from the third-party bundle, and a
# deployment that loses it makes this file raise `ReferenceError` a quarter of
# the way through its own top-level code. When the boot call sat at the TAIL of
# this file, such a throw meant the platform never booted and the page reported
# nothing about why — `ci/test/web-renderer-mounts.sh`'s arm A is that
# deployment, and its twin assertion ("the loop arm still booted") is what
# caught the regression when the two Nim bundles were merged into this one.
#
# `boot()` is async, so it returns at its first `await` with its continuation
# already queued; a later synchronous throw in the same module-init pass does
# not cancel it. So the boot line is still reported, and a renderer that dies
# is still distinguishable from a storage layer that refused.
#
# A `from ... import` rather than a plain `import`: `web_boot` re-exports
# `host/web_browser`, and this file's import list is the tree's most
# collision-prone. Two names is the whole surface.
when defined(ctWeb):
  from web_boot import startWebSession, describeRunningPlatform

import nim_sourcemap

import
  asyncjs, strformat, strutils, sequtils, jsffi, algorithm, jsconsole, macros,
  options, json, tables,
  ui/[agent_activity, agent_workspace, layout, editor, trace, event_log,
      sequence_diagram, extensions_page, state, calltrace, menu, status,
      debug_toolbar, flow, filesystem, vcs, value, repl,
      build, errors, search_results, welcome_screen, scratchpad,
      trace_log, terminal_output, shell,
      no_source, ui_imports, shortcuts, chord_display, step_list,
      request_panel, session_switch, tab_answer_routing, session_tabs, command, frame_viewer,
      pixel_history, cell_history, shader_debug, video_player, agentic_session_launcher],
  # `layout_config_repair` is dependency-free by design (its own header says
  # so) precisely so a non-Electron caller can use it; `onNoTrace` reads the
  # editor's declared width out of the layout config with it.
  index/[layout_config_repair, editor_working_set],
  ui/[test_results, constraints, ci_panel, generated_code, low_level_code_host,
      editor_chrome, point_list, editor_points, verification],
  # Extensibility-Model.md §11: the installed plugins' panes, palette
  # entries, status item and keys (`ui/plugin_panes`, over `plugin_hooks`).
  ui/[plugin_panes, plugin_hooks],
  # A click on a `javascript:` link is cancelled (`installScriptLinkGuard`).
  ui/script_link_guard,
  # ONE LAYOUT PER MODE. `applyModeLayout` below is this module's only caller;
  # everything about where a mode's arrangement lives is in there.
  ui/mode_layouts,
  ui/editor_tab_title,  # writes an editor tab's GoldenLayout title as text
  # WHAT A READ-ONLY TRANSITION MUST DO, decided in an importless module so it
  # can be exercised headlessly. `Mode-Transitions.md` §5a states the transition
  # as an arrival; it was implemented as a diff, and the two disagree exactly
  # when the flag and the editors have got out of step.
  ui/read_only_transition,
  # THE SCENE-1 LIVE-EDIT PANEL. A leaf module — `std/jsffi` and `kdom` only —
  # for `file_conflict_dialog.nim`'s reason: its markup is a constant and
  # everything variable goes in as text, and that rule is worth being able to
  # test without loading the renderer.
  ui/hcr_live_edit_panel,
  # The developer setting `sharedEditor`: its palette toggle.
  ui/shared_editor_flag,
  ui/formatted_source_view,
  ui/word_wrap,
  ui/code_font,
  ui/theme_menu,
  ui/panel_menu,
  ui/about_dialog,
  ui/editor_options,
  # THE CONTAINER DEPLOYMENT'S CLIENT — WD1b. `container_boot` performs §6.3's
  # handshake over the socket `startIPC` opens below and installs the platform
  # the server describes; `browser_tab` supplies the ten operations that are
  # the TAB's rather than the container's (§6.6). Both are browser-only and
  # link no Electron, which is what lets this arm run in a plain tab.
  viewmodel/host/container_boot,
  viewmodel/host/browser_tab,
  # `setGitRefreshHook` — see the call below.
  ui/git_cli,
  # `installFrontendPlatform`, which is what makes the handshake's answer the
  # front end's platform rather than a value nobody reads.
  platform_host,
  ../ct_test/contracts,
  ../common/noir_constraints,
  viewmodel/viewmodels/[test_results_vm, constraints_vm, ci_panel_vm, point_list_vm],
  # THE DESKTOP TEST-RUNNER HOST (`GUI/Core-Panes/Test-Results-Pane.md` §4).
  # Imported unconditionally: it is backend-agnostic by construction — its two
  # effects are injected — and compiling it on both arms is what keeps the
  # renderer lanes checking it.
  viewmodel/viewmodels/desktop_test_host,
  viewmodel/viewmodels/replay_open_setting,
  # `electron_presence` supplies `inElectron`, which the two `if inElectron:`
  # blocks at the bottom of this file read to choose an IPC transport.
  #
  # THIS IMPORT IS NOT DECORATION AND ITS ABSENCE WAS A BUILD BREAK. Until now
  # the symbol arrived here by accident, through `ui/ui_imports`' blanket
  # re-export of `electron_lib`. NS1 residual 1 removed that re-export after
  # auditing electron_lib's 14 exported symbols for uses "anywhere under
  # `ui/`" — and this file is `src/frontend/ui_js.nim`, which is not under
  # `ui/`. The audit's scope had a hole exactly the shape of the renderer
  # entry point, and because no CI lane compiled it, `dev` carried a renderer
  # that did not build. Naming the dependency is what stops it recurring.
  lib/[ jslib, logging, electron_presence ],
  types, lang, utils, renderer, config, dap, edit_mode,
  viewmodel/store/replay_data_store,
  viewmodel/viewmodels/video_player_vm,
  # WHAT THIS INSTANCE CALLS ITSELF, and the one composer of the document
  # title. Imported by BOTH arms deliberately: `traceLoaded` sets the title and
  # is compiled for the desktop and the web, and a literal product name there
  # is exactly the defect this replaced. See the module's header.
  viewmodel/platform/displayed_product,
  ../common/ct_logging,
  property_test / test,
  event_helpers,
  .. / common / ct_event
# Find in Files' toggles: the operations the pane's field keys run.
from viewmodel/viewmodels/search_results_vm import SearchOptionOperations
from viewmodel/viewmodels/flow_vm import clearFlowWindow
# PLAT-70 Part B: the table panes' palette entries.
from viewmodel/viewmodels/omnibar_sources import ShowDetailLabel,
  WidenColumnLabel, NarrowColumnLabel, ScrollLeftLabel, ScrollRightLabel,
  FindCancelLabel
from viewmodel/viewmodels/table_overflow import ColumnStepCells
from viewmodel/viewmodels/build_vm as build_vm import shownSnapshot
from viewmodel/viewmodels/build_tasks import hasProjectFolder,
  NoProjectFolderBuildText
from viewmodel/viewmodels/build_output_model import BuildSnapshot
from recording_runs import readsBesideProgram
from build_sources import listedBuildSources


# Desktop-test machinery: it drives an agentic worktree by running arbitrary
# programs, and its own guard declares it absent from a web build because
# `capProcessArbitraryPrograms` is absent there. A tab can run the declared
# wasm modules and nothing else, so there is no web arm to write.
when not defined(ctWeb):
  import ui/agentic_worktree_test_hooks
  # The caption bar's Agent Harbor sessions and inbox (CTF-M3, CTF-M7): its
  # half of the caption bar, and the inbox's keys (`Alt+]` / `Alt+[`).
  import ui/agent_harbor_sessions
  installCaptionBarSessions()

# The Electron desktop's edit-mode topbar (#812). The web studio composes its
# own in `ui/web_noir_build`.
when not defined(ctWeb):
  import ui/desktop_edit_toolbar
  # A window opened for a session (`index/window.openSessionWindow`) learns
  # its tab and replay, and every window keeps the list of the others.
  from ui/panel_transfer import registerInitSessionHandler,
    registerWindowListHandler

from dom import Element, getAttribute, Node, preventDefault, document,
                getElementById, querySelectorAll, querySelector

proc configureIPC(data: Data)

proc jsMissing(value: JsObject): bool {.
  importjs: "((function(v) { return v === undefined || v === null; })(#))".}

proc stringifyJsObject(o: JsObject): cstring {.importjs: "JSON.stringify(#)".}

proc wireSafe(response: js): js {.importjs: """
  (function(value) {
    if (value === undefined || value === null) return value;
    return JSON.parse(JSON.stringify(value, (_, v) =>
      typeof v === "bigint"
        ? (Number.isSafeInteger(Number(v)) ? Number(v) : v.toString())
        : v));
  })(#)""".}
  ## What socket.io can send. A Nim `int64` is a JS BigInt, which Electron's
  ## structured clone carries and `JSON.stringify` refuses by throwing, so in web
  ## mode a message with one (`tab-load`'s location) never left and the editor
  ## opened with no tab. A number too large for a double keeps its digits as a
  ## string, the form the host's JSON readers already take for a large tick.

proc parseJsonFromJsObject(o: JsObject): JsonNode =
  ## Convert a raw DAP payload into a stdlib `JsonNode`.
  ##
  ## Nim's JS backend represents `JsonNode` as a tagged Nim object, not
  ## a plain JavaScript value, so a payload must round-trip through a
  ## JSON string before the `kind` checks in the decoders will hold.
  ## Same conversion as `viewmodel/backend/real_backend.parseJsonFromJs`
  ## and `ui/state.nim`; duplicated rather than exported because those
  ## modules would otherwise pull their whole dependency graph in here.
  parseJson($stringifyJsObject(o))

proc fileExistsHere(path: string): bool =
  ## Whether `path` names an existing entry, asked of the platform facade. A
  ## host that cannot answer (a browser tab, a page `ct host` serves) counts
  ## as "no".
  let answer = ctAwaitSync(ctPlatform().fs.exists(path))
  answer.ok and answer.value

proc nimSourceCandidate(program: string): cstring =
  if program.len == 0:
    return cstring""
  if program.endsWith(".nim"):
    return cstring(program)

  let adjacentSource = program & ".nim"
  if fileExistsHere(adjacentSource):
    return cstring(adjacentSource)

  let buildSourcesPath = program & ".ct-build-sources.json"
  if fileExistsHere(buildSourcesPath):
    try:
      for source in listedBuildSources(buildSourcesPath):
        if ($source).endsWith(".nim") and fileExistsHere($source):
          return source
    except:
      cwarn "failed to inspect Nim build sources for " & program & ": " &
        getCurrentExceptionMsg()

  return cstring""

proc normalizeTraceProgramForUi(trace: Trace) =
  ## Names the Nim source of an own recording's program, found beside the
  ## program or in its build-sources list. A recording that is not own keeps
  ## the program it names: nothing beside that path is read.
  if trace.isNil or not readsBesideProgram(trace.ownRecording == true):
    return
  if trace.lang != LangNim and trace.lang != LangUnknown:
    return
  let program = $trace.program
  let sourceCandidate = nimSourceCandidate(program)
  if sourceCandidate.len == 0:
    return
  trace.program = sourceCandidate
  trace.lang = LangNim

proc bootstrapCollabJoinFromLocation() {.importjs: """
(async function() {
  if (window.CODETRACER_COLLAB_BOOTSTRAP_STARTED) return;
  const prefix = "/collab/join/";
  const pathname = window.location.pathname;
  if (!pathname.startsWith(prefix)) return;
  window.CODETRACER_COLLAB_BOOTSTRAP_STARTED = true;
  const tokenPart = pathname.slice(prefix.length);
  if (!tokenPart || tokenPart.includes("/")) return;

  const token = decodeURIComponent(tokenPart);
  const response = await fetch("/api/v1/collab/invites/exchange" + (window.location.search || ""), {
    method: "POST",
    credentials: "include",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token })
  });
  if (!response.ok) {
    window.CODETRACER_COLLAB_JOIN_ERROR = await response.text();
    return;
  }

  const bootstrap = await response.json();
  window.CODETRACER_COLLAB_BOOTSTRAP = bootstrap;
  window.CODETRACER_REPLAY_ID = bootstrap.replayId;
  window.localStorage.setItem("CODETRACER_REPLAY_ID", bootstrap.replayId);
  window.localStorage.setItem("CODETRACER_COLLAB_ROOM_ID", bootstrap.roomId);
  if (bootstrap.rendezvousUrl) {
    const rendezvous = await fetch(bootstrap.rendezvousUrl, {
      method: "POST",
      credentials: "include",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        inviteToken: token,
        payload: {
          client: "webui",
          roomId: bootstrap.roomId,
          grants: bootstrap.initialGrants || []
        }
      })
    });
    if (rendezvous.ok) {
      window.CODETRACER_COLLAB_RENDEZVOUS = await rendezvous.json();
    } else {
      window.CODETRACER_COLLAB_RENDEZVOUS_ERROR = await rendezvous.text();
    }
  }
  const activate = typeof window.activateCollabJoinBootstrap === "function"
    ? window.activateCollabJoinBootstrap
    : (typeof activateCollabJoinBootstrap === "function"
      ? activateCollabJoinBootstrap
      : null);
  if (typeof activate === "function") {
    const activationRaw = activate(JSON.stringify(bootstrap));
    try {
      window.CODETRACER_COLLAB_SESSION = JSON.parse(activationRaw);
    } catch (_error) {
      window.CODETRACER_COLLAB_SESSION = {
        activated: false,
        error: "collaboration activation returned invalid JSON"
      };
    }
    window.CODETRACER_COLLAB_JOIN_READY = true;
  }
})()
""".}

# IPC HANDLERS

var vex* {.importc.}: js
var dapSessionSelectionReady = false
var pendingDapReplaySelection: JsObject
var pendingDapLiveSelection: JsObject
const TAB_LIMIT = 20

proc hideWelcomeScreenSurface() =
  if not data.ui.welcomeScreen.isNil:
    data.ui.welcomeScreen.resetView()
  welcome_screen.clearIsoNimWelcomeScreen()

# ---------------------------------------------------------------------------
# ViewModel layer — one SessionViewModel PER TAB, each over that tab's own
# DapApi. Created by `configureSessionMiddleware` when the tab's session first
# gets a trace or an edit session, owned by its `ReplaySession`
# (`ui/session_viewmodels.nim`), and handed to the window's pane bridges by
# `bindWindowToSession` whenever that tab is the one on screen.
# ---------------------------------------------------------------------------
import viewmodel/session_vm
from lsp_controller import syncLanguageServersWithWindowRecordings
import ui/session_viewmodels
import ui/panel_host   # the panes it mounts render their tab's ViewModels
import ui/pointer_stamp
# Every drop-down stays inside the window (D-63).
import ui/keep_in_window
# A squeezed pane tab becomes a "⋯", and no tab leaves its strip (D-122).
import ui/tab_fit
import ui/panel_scrollbars   # every pane's scrollbar drawn as the editor's
import ui/project_visualisers   # the checkout's per-type visualisers
from viewmodel/keymap/editing_keymap import BaseKeymap, bkCua, bkEmacs, bkVim,
  bkKakoune
from ui/pane_host_lookup import tabOfPaneHost
from ui/key_router import userBindsKey   # a key a user row binds is the user's, not a plugin's
import ui/layout_preference   # Layout-Gestures §5.5: the desktop's layout settings
from ui/shared_editor import sharedEditors, setFont   # View > Fonts reaches every open editor
from ui/unified_diff import applyCodeFont   # ...and every Monaco diff tab
from isonim/web/dom_api as isonim_dom import nil
import viewmodel/sdk/[debugger_session, trace_source]
from viewmodel/viewport import timeoutScheduler
from viewmodel/sdk/stop_loader import claimLocalsLoading, paneSettled, spLocals, spFlow
from viewmodel/viewmodels/event_log_vm import resetLog
import viewmodel/sync/[mirror_session, socket_transport]
from viewmodel/platform/deployment_descriptor import SessionPlacement,
  spServer, decodePlacement, DescriptorError
import viewmodel/backend/[backend_service, real_backend]
import dap_backend
when defined(ctWasmPanes):
  import web_core/renderer_transport
import viewmodel/collab/[front_end_adapter, invite_bootstrap, join_session,
  reducer, session_core, types]
import ui/collab_bridge
import viewmodel/app/isonim_app
import viewmodel/views/tooltips
import viewmodel/viewmodels/visual_replay_layout
import viewmodel/viewmodels/nim_tracing_vm   # the palette's Nim trace entries
import viewmodel/viewmodels/deepreview_layout
from viewmodel/viewmodels/product_menu import productMenuTree, MenuItem, mikFolder
from isonim/core/batch as isoBatch import batch
import hmr_runtime
from viewmodel/store/types import liveMcr
from ui/process_tree import consumeListProcessesEvent
import viewmodel/viewmodels/state_vm
from viewmodel/viewmodels/low_level_code_vm import instructionStepRequest
import viewmodel/viewmodels/origin_chain_types
from viewmodel/viewmodels/origin_chain_vm import OriginChainVM,
  applyChainResponse, applyChainAnswer,
  noteChainRequestSent, openSidePanel, rejectChainAnswer
from isonim/core/signals import val, `val=`
from isonim/core/computation import val
from viewmodel/viewmodels/trace_open import
  TraceOpenService, TraceOpenRequest, TraceOpenPolicy, topCurrentTab, topNewTab
from viewmodel/viewmodels/review_open import
  ReviewOpenService, ReviewDatasetRequest, ReviewDatasetRequestKind
from viewmodel/viewmodels/evidence_call_vm import
  EvidenceDataset, EvidenceDatasetState, edsReady, edsUnavailable
template shownSessionVM(): SessionViewModel =
  ## The ViewModels of the tab on screen (`session_viewmodels.activeSessionVM`)
  ## — for the readers that act on what the user sees: the collaboration
  ## hooks, a replay selected for the shown tab. A reader that handles an
  ## event asks for the ViewModels of the session the event belongs to
  ## instead (`sessionVMOf(data.sessionOwning(dapApi))`, or the session it
  ## was wired for).
  data.activeSessionVM()

from ui/editor_focus import focusInLowLevelListing
  # Whether the keyboard is in a Low Level Code listing, on a row or on the
  # pane that holds it (where a press on the header puts the focus). Asking
  # for `.low-level-code` alone answered false on the pane, and F10 /
  # Shift+F10 went by source line (codetracer-pm issue 2026-11-14).

# A step pressed while the tab's Low Level Code listing has the focus goes by
# instruction when the tab's engine says it can (`renderer.step`,
# `debug_toolbar.dapStep`), as on the terminal and in the GPUI window.
listingStepsByInstruction = proc(action: CtEventKind): bool =
  let operation = case action
    of DapNext: "debugger.step-over"
    of DapStepIn: "debugger.step-into"
    of DapStepBack: "debugger.reverse-step-over"
    of CtReverseStepIn: "debugger.reverse-step-into"
    else: ""
  if operation.len == 0 or not focusInLowLevelListing():
    return false
  let vm = shownSessionVM()
  not vm.isNil and not vm.lowLevelCodeVM.isNil and
    vm.lowLevelCodeVM.instructionStepRequest(operation).offered

var pageSocket: JsObject
  ## The socket to the page's server, when it has one; every replay tab's
  ## mirror channel rides on it (`socket_transport.sessionSyncEventFor`).
var sessionPlacementName {.importc: "CODETRACER_SESSION_PLACEMENT".}: cstring
  ## The deployment descriptor's `session.placement`, recorded by the page's
  ## `/deployment.json` fetch; undefined where nothing recorded it.

proc placementRecorded(): bool {.importjs:
  "(typeof CODETRACER_SESSION_PLACEMENT === 'string')".}

proc serverOwnsSession(): bool =
  ## Whether the deployment said its server owns the session. A page with no
  ## socket cannot mirror one, and an unknown placement is refused by the
  ## descriptor's decoder; both keep the session in the page.
  if pageSocket.isNil or not placementRecorded():
    return false
  try:
    decodePlacement($sessionPlacementName) == spServer
  except DescriptorError:
    false
var pendingCollabJoinBootstrapRaw: cstring = cstring""
const MIN_FONTSIZE = 6
const MAX_FONTSIZE = 40
const EDITOR_GUTTER_PADDING = 2 #px

var disconnectedNotification: Notification

proc seqIsNil[T](s: seq[T]): bool {.importjs: "(# == null)".}

proc publishCollabJoinState(raw: cstring) {.importjs: """
  (function(raw) {
    let state = null;
    try {
      state = JSON.parse(String(raw || "{}"));
    } catch (error) {
      state = { activated: false, error: String(error && error.message || error) };
    }
    window.CODETRACER_COLLAB_SESSION = state;
    window.CODETRACER_COLLAB_JOIN_READY = true;
  })(#);
""".}

proc activateCollabJoinBootstrap*(raw: cstring): cstring {.exportc.} =
  ## JS-callable M6 join hook. Invite exchange can complete before the real
  ## SessionViewModel exists, so this stores the bootstrap and
  ## `configureSessionMiddleware` replays it once the shown tab's
  ## collaboration core is available.
  if shownSessionVM().isNil or shownSessionVM().collabCore.isNil:
    pendingCollabJoinBootstrapRaw = raw
    result = cstring($(%*{
      "activated": false,
      "pending": true,
    }))
    publishCollabJoinState(result)
    return

  try:
    let activation = shownSessionVM().collabCore.startCollabJoinSession(
      parseJson($raw))
    pendingCollabJoinBootstrapRaw = cstring""
    result = cstring($(activation.toJson))
  except CatchableError as e:
    result = cstring($(%*{
      "activated": false,
      "pending": false,
      "error": e.msg,
    }))
  publishCollabJoinState(result)

proc activateCollabHostInvite*(raw: cstring): cstring {.exportc.} =
  ## JS-callable M6 host hook. Creating an invite starts the same browser
  ## collaboration transport as joining through an invite URL.
  if shownSessionVM().isNil or shownSessionVM().collabCore.isNil:
    result = cstring($(%*{
      "activated": false,
      "pending": true,
    }))
    publishCollabJoinState(result)
    return

  try:
    let activation = shownSessionVM().collabCore.startCollabHostSession(
      parseJson($raw))
    result = cstring($(activation.toJson))
  except CatchableError as e:
    result = cstring($(%*{
      "activated": false,
      "pending": false,
      "error": e.msg,
    }))
  publishCollabJoinState(result)

proc collabTestDispatchSetRegister*(targetPath, value: cstring): cstring {.exportc.} =
  if shownSessionVM().isNil or shownSessionVM().collabCore.isNil:
    return cstring($(%*{"status": "missingCore"}))
  let core = shownSessionVM().collabCore
  let applyResult = core.dispatchLocalViewOp(
    vokSetRegister,
    $targetPath,
    %*{"value": $value})
  let last =
    if core.dispatchLog.len == 0:
      LocalViewOpDispatch()
    else:
      core.dispatchLog[^1]
  cstring($(%*{
    "status": $applyResult.status,
    "reason": applyResult.reason,
    "publishedToPeer": last.publishedToPeer,
    "localOnly": last.localOnly,
    "opId": last.op.opId,
    "selectedPath": core.document.state.statePane.selectedPath.value,
  }))

proc collabTestDispatchDebugCommand*(command, leaseId: cstring): cstring {.exportc.} =
  if shownSessionVM().isNil or shownSessionVM().collabCore.isNil:
    return cstring($(%*{"status": "missingCore"}))
  let core = shownSessionVM().collabCore
  let applyResult = core.dispatchLocalViewOp(
    vokDebugCommand,
    "debugger.commands",
    %*{
      "command": $command,
      "leaseId": $leaseId,
    })
  let last =
    if core.dispatchLog.len == 0:
      LocalViewOpDispatch()
    else:
      core.dispatchLog[^1]
  cstring($(%*{
    "status": $applyResult.status,
    "reason": applyResult.reason,
    "publishedToPeer": last.publishedToPeer,
    "localOnly": last.localOnly,
    "opId": last.op.opId,
  }))

proc collabTestState*(): cstring {.exportc.} =
  if shownSessionVM().isNil or shownSessionVM().collabCore.isNil:
    return cstring($(%*{"status": "missingCore"}))
  let core = shownSessionVM().collabCore
  var grants = newJArray()
  for grant in core.document.state.capabilityGrants:
    if grant.subject == core.localPrincipalId and grant.revokedByOpId.len == 0:
      for cap in grant.capabilities:
        grants.add %($cap)
  cstring($(%*{
    "status": "ready",
    "sessionId": core.document.state.sessionId,
    "traceIdentity": core.document.state.traceIdentity,
    "localPrincipalId": core.localPrincipalId,
    "selectedPath": core.document.state.statePane.selectedPath.value,
    "collaborationEnabled": core.collaborationEnabled,
    "peerTransportStarted": core.peerTransportStarted,
    "localOperationLogLen": core.localOperationLog.len,
    "grants": grants,
  }))

bootstrapCollabJoinFromLocation()
discard collab_bridge.ensureCollabClientInstalled()

proc rrBackendPath(data: Data): cstring =
  ## Safely retrieve the RR backend executable path from the config.
  ## Returns an empty string when config or rrBackend is nil — this can
  ## happen in web mode when DapInitialized arrives before onInit has
  ## populated data.config (bootstrap-cache replay timing race).
  if not data.config.isNil and not data.config.rrBackend.isNil:
    data.config.rrBackend.path
  else:
    cstring""

proc connectionDetailMessage(reason: ConnectionLossReason, detail: cstring): cstring =
  if detail.len > 0:
    return detail
  connectionLossMessage(reason)

proc showDisconnectedWarning(data: Data, reason: ConnectionLossReason, detail: cstring) =
  let message = $connectionDetailMessage(reason, detail)
  let reconnectAction = newNotificationButtonAction(cstring"Reconnect", proc = domwindow.location.reload())

  if disconnectedNotification.isNil:
    disconnectedNotification = newNotification(
      NotificationKind.NotificationWarning,
      message,
      actions = @[reconnectAction]
    )
    data.viewsApi.showNotification(disconnectedNotification)
  else:
    disconnectedNotification.text = message
    disconnectedNotification.active = true
    disconnectedNotification.seen = false
    if not data.ui.isNil and not data.ui.status.isNil:
      data.ui.status.redraw()

proc clearDisconnectedWarning(data: Data) =
  if disconnectedNotification.isNil:
    return
  disconnectedNotification.active = false
  disconnectedNotification.seen = false
  if not data.ui.isNil and not data.ui.status.isNil:
    data.ui.status.redraw()

proc updateConnectionState(data: Data, connected: bool, reason: ConnectionLossReason, detail: cstring = cstring"") =
  data.connection.connected = connected
  data.connection.reason = reason
  data.connection.detail = detail

  if connected:
    clearDisconnectedWarning(data)
    if not data.ui.isNil and not data.ui.status.isNil:
      data.ui.status.redraw()
  else:
    showDisconnectedWarning(data, reason, detail)

proc connectionReasonFromPayload(reason: cstring): ConnectionLossReason =
  case $reason
  of "idle-timeout":
    ConnectionLossIdleTimeout
  of "superseded":
    ConnectionLossSuperseded
  else:
    ConnectionLossUnknown

when defined(ctmacos):
  proc registerMenu*(menu: MenuNode) =
    ipc.send("CODETRACER::register-menu", js{menu: menu})
else:
  proc registerMenu*(menu: MenuNode) = discard

proc `or`*(a: MenuNodeOS, b: MenuNodeOS): MenuNodeOS =
  return MenuNodeOS(ord(a) or ord(b))

proc `and`*(a: MenuNodeOS, b: MenuNodeOS): MenuNodeOS =
  return MenuNodeOS(ord(a) and ord(b))

proc defineMenuImpl(node: NimNode): (NimNode, bool) =
  case node.kind:
  of nnkCommand:
    let kindOriginal = node[0]
    let nameNode = node[1]
    var currentParent: MenuNode

    if kindOriginal.repr == "folder"                  or
       kindOriginal.repr == "macexclude_folder"       or
       kindOriginal.repr == "macfolder"               or
       kindOriginal.repr == "hostexclude_folder"      or
       kindOriginal.repr == "hostfolder"              or
       kindOriginal.repr == "mac_and_host_exclude_folder":

      var folderType: MenuNodeOS = MenuNodeOSAny;

      if kindOriginal.repr == "macfolder":
        folderType = folderType or MenuNodeOSMacOs

      if kindOriginal.repr == "macexclude_folder":
        folderType = folderType or MenuNodeOSNonMacOS

      if kindOriginal.repr == "hostfolder":
        folderType = folderType or MenuNodeOSHost

      if kindOriginal.repr == "hostexclude_folder":
        folderType = folderType or MenuNodeOSNonHost

      if kindOriginal.repr == "mac_and_host_exclude_folder":
        folderType = folderType or MenuNodeOSNonHost or MenuNodeOSNonMacOS

      var elementsNode: NimNode = quote do: @[]
      if node.len > 2:
        # One more entry for text labels
        let index = if bool(ord(folderType and MenuNodeOSMacOs)): 3 else: 2
        if node.len > index:
          for element in node[index]:
            let (element, isSeparator) = defineMenuImpl(element)
            if not isSeparator:
              elementsNode[1].add(element)
            else:
              elementsNode[1][^1].add(nnkExprColonExpr.newTree(ident"isBeforeNextSubGroup", newLit(true)))

      let tmpcstr = quote do: cast[cstring]("")
      let roleExpr: NimNode =
        if bool(ord(folderType and MenuNodeOSMacOs)):
          node[2]
        else:
          tmpcstr
      let folderTypeInt = ord(folderType)

      var r = quote:
        MenuNode(
          kind: MenuFolder,
          name: `nameNode`,
          elements: `elementsNode`,
          enabled: true,
          menuOs: `folderTypeInt`,
          role: `roleExpr`
        )
      result = (r, false)
    elif  kindOriginal.repr == "element"              or
          kindOriginal.repr == "macexclude_element"   or
          kindOriginal.repr == "macelement"           or
          kindOriginal.repr == "macrole"              or
          kindOriginal.repr == "hostexclude_element"  or
          kindOriginal.repr == "hostelement"          or
          kindOriginal.repr == "mac_and_host_exclude_element":

      var elementType: MenuNodeOS = MenuNodeOSAny;

      if kindOriginal.repr == "macelement" or kindOriginal.repr == "macrole":
        elementType = elementType or MenuNodeOSMacOs

      if kindOriginal.repr == "macexclude_element":
        elementType = elementType or MenuNodeOSNonMacOS

      if kindOriginal.repr == "hostelement":
        elementType = elementType or MenuNodeOSHost

      if kindOriginal.repr == "hostexclude_element":
        elementType = elementType or MenuNodeOSNonHost

      if kindOriginal.repr == "mac_and_host_exclude_element":
        elementType = elementType or MenuNodeOSNonHost or MenuNodeOSNonMacOS

      let bMacRole: bool = kindOriginal.repr == "macrole"
      if node.len < 3 and not bMacRole:
        macros.error "no action " & node.repr & " "

      # If it's a role, insert a random action. It will not get used anyway
      let actionNode = if not bMacRole: node[2] else: newLit(ClientAction.forwardContinue)
      let last = if node.len == 3 or bMacRole: newLit(true) else: node[^1]
      let elementTypeInt = ord(elementType)

      var r = quote:
        MenuNode(
          kind: MenuElement,
          name: `nameNode`,
          action: `actionNode`,
          elements: @[],
          enabled: `last`,
          menuOs: `elementTypeInt`,
          role: if bool(`bMacRole`): `nameNode` else: cast[cstring]("")
        )
      result = (r, false)
  of nnkPrefix:
    if node.repr == "--sub":
      result = (nil, true)
      return
  else:
    echo "menu: expect command or prefix " & $node.kind

macro defineMenu(code: untyped): untyped =
  ## defineMenu:
  ##   folder "menu":
  ##     element name, action, [enabled=MEnabled] or false or name of check
  ## =>
  ## MenuNode(
  ##   kind: MenuFolder, name: "menu", elements: @[
  ##     MenuNode(kind: MenuElement, name: name, action: action, enabled: true)])
  ##
  ## NOTE: this macro USED to call `registerMenu(m)` inside its
  ## expansion.  That ran BEFORE any runtime post-processing
  ## (launch-config injection, per-language View items), which silently
  ## stripped those dynamic additions on macOS where the application
  ## menu is owned by the OS.  The fix is to keep this macro pure
  ## (just emit the `MenuNode`) and call `registerMenu` once at the END
  ## of `webTechMenu`, after every dynamic mutation has happened.
  let menuNode = defineMenuImpl(code[0])[0]
  result = quote do:
    `menuNode`

proc makeMenuElement(label: cstring, action: ClientAction): MenuNode =
  ## Convenience constructor for a leaf View-menu item.  Mirrors the
  ## `MenuElement` shape produced by `defineMenuImpl` so the dynamic
  ## items round-trip the same way through `getCommands`, the IsoNim
  ## menu component, and the macOS Menu.setApplicationMenu bridge.
  MenuNode(
    kind: MenuElement,
    name: label,
    action: action,
    actionData: nil,
    enabled: true,
    elements: @[],
    isBeforeNextSubGroup: false,
    menuOs: ord(MenuNodeOSAny),
    role: cstring""
  )

proc nimSpecificViewItems(data: Data): seq[MenuNode] =
  ## Per-language View-menu items shown when a Nim trace is loaded.
  ## Wired through `appendLanguageSpecificViewItems` from `webTechMenu`
  ## so the four entries appear in the View folder on every supported
  ## OS (Linux uses the in-app MenuComponent; macOS uses the native
  ## application menu via `registerMenu`).
  result = @[
    makeMenuElement(cstring"View Generated C Source", aViewGeneratedCSource),
    makeMenuElement(cstring"View Disassembly", aViewDisassembly),
    makeMenuElement(cstring"Trace Macro at Cursor", aTraceMacroAtCursor),
    makeMenuElement(cstring"Trace Static Block at Cursor",
      aTraceStaticBlockAtCursor)
  ]

var editModeLang = LangUnknown
  ## The language of the project Edit mode opened (`onNoTrace`), which
  ## `effectiveTraceLang` answers while no recording is loaded.

proc editProjectLang(lang: Lang; filenames: seq[string]): Lang =
  ## The Edit-mode project's language: the one the main process classified,
  ## else Nim when the project holds a Nim source (the classification reads a
  ## save's project, which a folder opened for the first time has not got).
  if lang != LangUnknown:
    return lang
  for f in filenames:
    if f.endsWith(".nim"):
      return LangNim
  LangUnknown

proc effectiveTraceLang(data: Data): Lang =
  ## Resolve the language of the currently loaded trace defensively.
  ##
  ## `data.trace.lang` is the canonical signal, but historically the
  ## importer (storage_and_import.importTrace) classified some rr/ttd
  ## recordings as `LangUnknown` when `meta.paths` did not lead with
  ## a recognisable source file.  Fall back to deriving the language
  ## from the trace's `program` filename extension so the menu still
  ## reflects reality on traces that were recorded before that
  ## upstream classifier fix landed.
  if data.trace.isNil:
    # Edit mode has no recording: its project's language, so View Generated
    # C Source — which compiles the edited file then (Generated-Code-Listing
    # §13.4, HSF-E11) — is in the menu of a Nim project too.
    return editModeLang
  if data.trace.lang != LangUnknown:
    return data.trace.lang
  let program = $data.trace.program
  if program.len == 0:
    return LangUnknown
  let dot = program.rfind('.')
  if dot < 0 or dot == program.len - 1:
    return LangUnknown
  # Keep the extension whitelist minimal — every entry below has a
  # matching `nimSpecificViewItems` / future per-language item set
  # so a wrong fallback never surfaces wrong menu items.
  let ext = program.substr(dot + 1).toLowerAscii()
  case ext
  of "nim": LangNim
  else:     LangUnknown

proc appendLanguageSpecificViewItems(menu: MenuNode, data: Data) =
  ## Append items that depend on `data.trace.lang` (or nothing if no
  ## trace is loaded yet) to the View folder.  Each language registers
  ## its own item set via a small dispatcher; for now only Nim has any.
  ##
  ## We mutate the View folder in place so the resulting MenuNode tree
  ## stays a single source of truth for the IsoNim menu component
  ## (Linux) and the macOS Menu.setApplicationMenu bridge.
  if menu.isNil or seqIsNil(menu.elements):
    return
  let lang = effectiveTraceLang(data)
  let items =
    case lang
    of LangNim: nimSpecificViewItems(data)
    else: @[]
  if items.len == 0:
    return

  proc appendToViewFolder(node: MenuNode): bool =
    if node.isNil or node.kind != MenuFolder:
      return false
    if node.name == cstring"View":
      if seqIsNil(node.elements):
        node.elements = @[]
      for item in items:
        node.elements.add(item)
      return true
    if seqIsNil(node.elements):
      return false
    for child in node.elements:
      if appendToViewFolder(child):
        return true
    false

  discard appendToViewFolder(menu)

proc menuNodeOf(item: MenuItem): MenuNode =
  ## PLAT-48. A `MenuNode` from the shared menu tree
  ## (`viewmodel/viewmodels/product_menu.productMenuTree`): the node the
  ## `defineMenu` macro used to spell by hand, field for field — the action
  ## by its `ClientAction` name, `enabled`, the separator after it
  ## (`isBeforeNextSubGroup`), the platform bits (`menuOs`) and the macOS
  ## role. A folder carries the enum's zero value as its action, as the
  ## macro's folders did.
  result = MenuNode(
    kind: (if item.kind == mikFolder: MenuFolder else: MenuElement),
    name: cstring(item.label),
    action: (if item.action.len > 0: parseEnum[ClientAction](item.action)
             else: ClientAction.low),
    actionData: nil,
    enabled: item.enabled,
    elements: @[],
    isBeforeNextSubGroup: item.separatorAfter,
    menuOs: item.os,
    role: cstring(item.role),
    mnemonic: item.mnemonic,
    checkable: item.checkable,
    checked: item.checked)
  for child in item.children:
    result.elements.add menuNodeOf(child)

proc webTechMenu(data: Data, program: cstring): MenuNode =
  ## THE PROGRAM MENU. Since PLAT-48 its tree is the shared one
  ## (`product_menu.productMenuTree`) that the terminal and the GPUI window
  ## put in their Menu ViewModels too, translated into the desktop's
  ## `MenuNode`s here — which the in-page menu (through its Menu ViewModel),
  ## the command palette and the native macOS menu all read. The run-time
  ## additions below (launch configurations, per-language View items) stay
  ## the desktop's.
  result = menuNodeOf(productMenuTree($program,
                                      shellUi = data.startOptions.shellUi))
  if not data.startOptions.shellUi:
    # Add dynamic launch configurations to Debug menu if available
    if not seqIsNil(data.ui.launchConfigs) and data.ui.launchConfigs.len > 0:
      let topLevelMenuNodes =
        if seqIsNil(result.elements): @[] else: result.elements
      for element in topLevelMenuNodes:
        if element.kind == MenuFolder and element.name == cstring"Debug":
          if seqIsNil(element.elements):
            element.elements = @[]
          var launchFolder = MenuNode(
            kind: MenuFolder,
            name: cstring"Launch Configurations",
            enabled: true,
            elements: @[],
            isBeforeNextSubGroup: true,
            menuOs: 0,
            role: cstring""
          )
          for i, config in data.ui.launchConfigs:
            launchFolder.elements.add(MenuNode(
              kind: MenuElement,
              name: config.name,
              action: aRecordFromLaunch,
              actionData: js{configIndex: i},
              enabled: true,
              elements: @[],
              isBeforeNextSubGroup: false,
              menuOs: 0,
              role: cstring""
            ))
          # Insert at the beginning of the Debug menu
          element.elements.insert(launchFolder, 0)
          break

    # Inject language-specific View-menu items AFTER any other dynamic
    # mutation (currently: launch configs).  Doing this before the
    # macOS `registerMenu` call below is critical: macOS owns the
    # application menu, and any items not present at registration time
    # silently never appear in the OS menu bar.
    appendLanguageSpecificViewItems(result, data)

  # View > Fonts ticks the code face in force (D-81), View > Theme the theme.
  markCodeFontChecked(result, currentCodeFont())
  markThemeChecked(result, data.config.theme)
  # View's panel rows tick the panels that are open (D-107, `ui/panel_menu`).
  discard markPanelsChecked(result, data)

  # Register the (possibly mutated) menu with the macOS native menu
  # bar.  Previously `defineMenu`'s macro expansion did this BEFORE
  # any runtime injection ran, which meant launch configs and the new
  # per-language View items never reached macOS users.  See the
  # comment on `defineMenu` for the rationale.
  when defined(ctmacos):
    registerMenu(result)


var buildRequestSession: ReplaySession
  ## The tab whose build is running, from the moment it asked for one: the
  ## window runs one build at a time, and its output (`CODETRACER::build-*`)
  ## belongs in that tab's Build pane whichever tab is on screen when it
  ## arrives (`ipcUiTarget`).

editor.onMonacoEditorReady = proc() = build.refreshBuildEditorMarks()

build.onDesktopBuildRequested = proc() =
  ## A build the renderer asked the main process for (`ui/build`): its output
  ## belongs to the tab on screen now.
  buildRequestSession = data.activeSession

proc ipcUiTarget(data: Data; message: cstring): ReplaySession =
  ## The tab whose components a `=> [ui]` IPC message is dispatched to
  ## (`uiIpcHandlers`). A build's output goes to the tab that started it, if
  ## that tab is still open; every other message to the tab on screen, the
  ## only tab a main-process answer without a tab of its own can be meant for.
  if ($message).startsWith("CODETRACER::build-") and
     not buildRequestSession.isNil and buildRequestSession in data.sessions:
    return buildRequestSession
  data.activeSession

proc update*(self: Data, build: bool = false) =
  if build:
    let buildComponent = data.buildComponent(0)
    buildComponent.builds.add(buildComponent.build)
    buildComponent.build = Build(output: @[], running: true, autoScroll: true, buildStartTime: dateNowMs())
    data.saveFiles()
  else:
    let activePath = self.services.editor.active
    if not activePath.isNil and activePath.len > 0:
      console.log(cstring(fmt"[ui] saving active editor path: {activePath}"))
      data.saveFiles(activePath)
    else:
      console.log(cstring"[ui] skip saveFiles — no active editor")
  if build:
    data.services.calltrace.restart()
    data.services.eventLog.restart()
    data.services.debugger.restart()
    data.services.flow.restart()
    data.services.history.restart()
    # maybe not? we want the files there data.services.editor
    for content, map in data.ui.componentMapping:
      for id, component in map:
        component.restart()

  # TODO : are undefined/null cstrings handled as cstring"" in the javascript backend?
  # there are a possible edge case, good to be handled as an empty cstring
  # is active focus ok in general?
  # document with active
  var currentPath = cstring""
  if not self.services.editor.active.isNil:
    currentPath = self.services.editor.active
  elif not self.ui.activeFocus.isNil:
    let focusPath = self.ui.activeFocus.toJs.path
    if not focusPath.isNil:
      currentPath = cast[cstring](focusPath)

  if build:
    buildRequestSession = self.activeSession
  console.log(cstring(fmt"[ui] sending CODETRACER::update (build={build}) for path: {currentPath}"))
  ipc.send "CODETRACER::update", js{build: build, currentPath: currentPath}
  redrawAll()

# alt+1 => low level view source 1
# alt+2/alt+i => low level view source2 / instructions for now
# alt+a => low level ast view
# alt+c => low level cfg view
# they all share the same window, but they are displayed in the order in which they are toggled

proc setEditorsEditable*(data: Data, editable: bool) =
  ## Update Monaco editors to match requested editability.
  ##
  ## A review opened from a dataset is the one state that never becomes
  ## editable, whichever way the read-only flag is driven (`toggleReadOnly`,
  ## the edit/debug mode switch).  DeepReview-GUI.md §5.1 requires the review
  ## representation to stay read-only, and such a tab has no writable target to
  ## begin with: its text is the dataset's snapshot of the reviewed commit
  ## (`index/config.reviewSourceLookup`) and its name is the dataset's
  ## repo-relative path, so a save would land under whatever directory
  ## `ct review` was launched from — silently overwriting an unrelated file
  ## that happens to sit at the same relative path.
  let reallyEditable = editable and not data.isReviewDatasetSession()
  for label, editor in data.ui.editors:
    if editor.monacoEditor.isNil:
      continue
    let minimapEnabled =
      if reallyEditable: data.config.showMinimap
      else: false
    # Set the two options this proc is about, and nothing else. A
    # `MonacoEditorOptions` object literal would carry every other field at its
    # zero value — including `fontSize: 0` and `fontFamily: ""` — and Monaco
    # reads them, so this call silently reset the editor font to Monaco's own
    # defaults on every mode switch. See `monacoEditorSetEditable`.
    editor.monacoEditor.monacoEditorSetEditable(
      not reallyEditable, minimapEnabled)
    editor.updateLineNumbersOnly()
    editor.syncDebugOverlaysForEditState()

const editModeAuxiliaryContents = [
  Content.State,
  Content.Scratchpad,
  Content.Repl,
  Content.EventLog,
  Content.TerminalOutput,
  Content.StepList,
  Content.Calltrace
]

proc closeAuxiliaryPanels(data: Data) =
  ## Close side panels that should disappear while edit mode is active.

  if data.ui.editModeHiddenPanels.len > 0:
    return
  if not data.ui.layout.isNil and data.ui.layoutBeforeAuxiliaryClose.isNil:
    let snapshot = data.ui.layout.saveLayout()
    # Clone the resolved config so later layout mutations don't modify our snapshot.
    let snapshotCopy = cast[GoldenLayoutResolvedConfig](JSON.parse(JSON.stringify(snapshot)))
    data.ui.layoutBeforeAuxiliaryClose = snapshotCopy
  for content in editModeAuxiliaryContents:
    var idsToClose: seq[int] = @[]
    for id, component in data.ui.componentMapping[content]:
      if component.isNil or component.layoutItem.isNil:
        continue
      idsToClose.add(id)
    for id in idsToClose:
      if not data.ui.componentMapping[content].hasKey(id):
        continue
      let component = data.ui.componentMapping[content][id]
      let layoutItem = component.layoutItem
      if component.isNil or layoutItem.isNil:
        continue
      let parent = layoutItem.parent
      if parent.isNil:
        continue
      var insertIdx = parent.contentItems.len
      for index, item in parent.contentItems:
        if item == layoutItem:
          insertIdx = index
          break
      let config = cast[GoldenLayoutResolvedConfig](JSON.parse(JSON.stringify(layoutItem.toConfig())))
      data.ui.editModeHiddenPanels.add(EditModeHiddenPanel(
        content: content,
        id: id,
        parent: parent,
        index: insertIdx,
        config: config
      ))
      try:
        layoutItem.remove()
      except:
        cwarn fmt"edit-mode: failed to close {$content} layout tab {id}: {getCurrentExceptionMsg()}"
      component.layoutItem = nil

  # Rebalance the top-level row after hiding debugger auxiliary panels:
  # when Agent Activity survives in the right-hand column that previously held
  # State / CallTrace / EventLog (~40-55% of viewport), narrow that column to
  # ~22% (~25% of the non-Files area) and give the freed width to the Editor
  # column (~75% of the center+right area). Debug mode's original proportions
  # are restored verbatim by `reopenAuxiliaryPanels` from
  # `layoutBeforeAuxiliaryClose`.
  if not data.ui.layout.isNil and not data.ui.layout.groundItem.isNil and
     data.ui.layout.groundItem.contentItems.len > 0:
    let topRow = data.ui.layout.groundItem.contentItems[0]
    let agentContentId = ord(Content.AgentActivity)
    let editorContentId = ord(Content.EditorView)
    {.emit: """
    try {
      var row_ = `topRow`;
      var kids_ = row_ && row_.contentItems;
      if (kids_ && kids_.length >= 2) {
        var containsContent = function(item, target) {
          if (!item) return false;
          var cfg = item.config || item;
          var st = cfg.componentState || (item.container && (item.container.state || item.container.initialState)) || (item.component && item.component.state);
          if (st && Number(st.content) === target) return true;
          var ch = item.contentItems;
          if (Array.isArray(ch)) {
            for (var i = 0; i < ch.length; i++) {
              if (containsContent(ch[i], target)) return true;
            }
          }
          return false;
        };
        var agentIdx = -1;
        var editorIdx = -1;
        for (var k = 0; k < kids_.length; k++) {
          if (editorIdx < 0 && containsContent(kids_[k], `editorContentId`)) editorIdx = k;
          if (agentIdx < 0 && containsContent(kids_[k], `agentContentId`)) agentIdx = k;
        }
        if (agentIdx >= 0 && editorIdx >= 0 && agentIdx !== editorIdx) {
          var agentSize = Number(kids_[agentIdx].size) || 0;
          var editorSize = Number(kids_[editorIdx].size) || 0;
          var pairTotal = agentSize + editorSize;
          if (pairTotal > 0 && agentSize > pairTotal * 0.27) {
            var targetAgent = Math.min(22, Math.round(pairTotal * 0.25));
            var delta = agentSize - targetAgent;
            if (delta > 0) {
              kids_[agentIdx].size = targetAgent;
              kids_[editorIdx].size = editorSize + delta;
              if (typeof row_.updateSize === 'function') row_.updateSize(false);
            }
          }
        }
      }
    } catch (_) {}
    """.}

proc restoreSavedLayout(data: Data, saved: GoldenLayoutResolvedConfig,
                        what: string): bool {.discardable.} =
  ## Hand GoldenLayout a config it can actually read, and say so when it cannot.
  ##
  ## `saveLayout()` returns a **resolved** config and `loadLayout` takes an
  ## **unresolved** one. GoldenLayout's own conversion between the two is
  ## `LayoutConfig.fromResolved`, and two call sites in this repository already
  ## use it — `renderer.saveConfig` (`renderer.nim:311`) and
  ## `session_switch.createNewSession` (`session_switch.nim:266`). The three
  ## mode-transition sites below did not: they read a layout back out of
  ## `saveLayout()` and passed it straight to `loadLayout`.
  ##
  ## What that produced, measured in a browser against the assembled bundle:
  ##
  ##     debug-mode: failed to restore debug layout:
  ##     e.trimStart is not a function
  ##
  ## on every Edit -> Debug and Debug -> Edit transition. GoldenLayout reaches
  ## `trimStart` while parsing a component's `type` field, which a resolved
  ## config states differently from an unresolved one, so the very first item
  ## it walks throws. The exception was caught by a bare `except:` and
  ## discarded, so the mode flag flipped, the toolbar swapped, `resolvedConfig`
  ## was updated to a layout that had NOT been applied — and the panes on
  ## screen stayed exactly as they were. A transition that changed the chrome
  ## and not the workspace.
  ##
  ## The Nim type is not the authority on which of the two this is:
  ## `GoldenLayout.loadLayout` is declared `proc(layoutConfig:
  ## GoldenLayoutResolvedConfig)` in `types.nim:526` and `GoldenLayout
  ## ResolvedConfig` is `ref object of js` with no fields, so both shapes cast
  ## to it and the compiler cannot tell them apart. That is why this has to be
  ## a runtime conversion at the call site and not a signature change.
  ##
  ## RETURNS whether the layout was applied, so a caller can tell "restored"
  ## from "logged and carried on" — the whole reason this defect was invisible
  ## is that its three call sites could not.
  if data.ui.layout.isNil or saved.isNil:
    return false
  if data.ui.layoutConfig.isNil or data.ui.layoutConfig.fromResolved.isNil:
    # `ui/layout.initLayout` assigns this from `window.LayoutConfig`, which
    # `frontend/frontend_imports.js` exports on both hosts. Nil means the
    # layout was never initialised, and there is nothing honest to do but say
    # so — converting is not optional, and skipping the conversion is what
    # this proc exists to stop.
    cerror fmt"layout: cannot restore {what}: LayoutConfig.fromResolved is unavailable"
    return false
  var unresolved: GoldenLayoutResolvedConfig
  try:
    unresolved = cast[GoldenLayoutResolvedConfig](
      data.ui.layoutConfig.fromResolved(saved))
  except:
    cerror fmt"layout: cannot convert {what} out of its resolved form: {getCurrentExceptionMsg()}"
    return false
  try:
    data.swapLayout(unresolved)
  except:
    cerror fmt"layout: GoldenLayout rejected {what}: {getCurrentExceptionMsg()}"
    return false
  # ONLY ON SUCCESS. `resolvedConfig` is what `renderer.saveConfig` persists
  # and what `ui_js`'s reload path re-applies, so recording a layout that was
  # never applied writes the failure to disk.
  data.ui.resolvedConfig = saved
  true

proc reopenAuxiliaryPanels(data: Data) =
  ## Re-open panels closed while edit mode was active.

  if data.ui.editModeHiddenPanels.len == 0:
    data.ui.layoutBeforeAuxiliaryClose = nil
    return

  if not data.ui.layoutBeforeAuxiliaryClose.isNil and not data.ui.layout.isNil:
    for panel in data.ui.editModeHiddenPanels:
      if not data.ui.componentMapping[panel.content].hasKey(panel.id):
        console.log("Key missing!")
        discard data.makeComponent(panel.content, panel.id)
    if data.restoreSavedLayout(data.ui.layoutBeforeAuxiliaryClose,
                               "the layout saved before the auxiliary panels were closed"):
      data.ui.editModeHiddenPanels.setLen(0)
      data.ui.layoutBeforeAuxiliaryClose = nil
      return
    # Not a `return`: the per-panel `openLayoutTab` loop below is the fallback,
    # and it is why this site degraded visibly while the two in the mode
    # switches did not.

  for panel in data.ui.editModeHiddenPanels:
    if not data.ui.componentMapping[panel.content].hasKey(panel.id):
      discard data.makeComponent(panel.content, panel.id)
    try:
      data.openLayoutTab(panel.content, id = panel.id)
    except:
      cwarn fmt"edit-mode: failed to reopen {$panel.content} layout tab with id {panel.id}: {getCurrentExceptionMsg()}"
  data.ui.editModeHiddenPanels.setLen(0)
  data.ui.layoutBeforeAuxiliaryClose = nil

proc applyReadOnlyToEditors(data: Data, readOnly: bool;
                            plan: ReadOnlyTransitionPlan) =
  ## Bring the panels, the shortcuts and every Monaco instance into line with a
  ## `data.ui.readOnly` that has ALREADY been assigned.
  ##
  ## UNCONDITIONAL NOW, and `panels` carries the one decision that is still
  ## conditional. This proc used to be reached only when the flag had CHANGED,
  ## which meant the editors were reconciled only when the model already agreed
  ## they needed to be — see `ui/read_only_transition.nim` for why that cannot
  ## establish §5a's postcondition.
  ##
  ## Split out from `setEditorsReadOnlyState` so a mode transition can assign
  ## the flag before it rearranges GoldenLayout and still do this work after —
  ## see `beginReadOnlyTransition` for why the order matters.
  ##
  ## ## `rearrangePanels = false`, and why a mode transition passes it
  ##
  ## The auxiliary pair below is an INCREMENTAL hide-and-show: it removes the
  ## replay-only panels from the live tree on the way into edit mode and puts
  ## them back from its own snapshot on the way out. That is the job a mode's
  ## layout now does DECLARATIVELY — `modeHiddenContentIds` says which panes a
  ## mode has and `applyModeLayout` installs the whole arrangement — and
  ## `Mode-Transitions.md` §4.5 says only one of them may: "panels are not
  ## created or destroyed by a transition beyond what each mode's layout
  ## declares".
  ##
  ## Running both is not redundant, it is destructive, and it was MEASURED. On
  ## the second round trip `reopenAuxiliaryPanels` ran AFTER `applyModeLayout`
  ## and restored `layoutBeforeAuxiliaryClose` — the edit layout as it stood
  ## before the panels were closed — straight over the debug layout that had
  ## just been installed. In a browser, on the assembled bundle: trips 2 and 3
  ## reached `data.ui.mode == DebugMode` with `data-topbar-surface` reading
  ## `debugger-controls`, while the workspace was the EDIT arrangement tab for
  ## tab (`FILES, VCS, TEST RESULTS, src/main.nr, CONSTRAINTS`, three columns,
  ## no EVENT LOG), and the register's debug cell had been overwritten with the
  ## edit layout — 3071 bytes where the debug layout is 4901.
  ##
  ## So the transition owns the panels and says so, and `Ctrl+E` — which
  ## changes editability WITHOUT changing the mode or the layout — keeps the
  ## incremental path, which is the only caller that still needs it.
  # THE PANEL WORK MUST NOT BE ABLE TO EAT THE EDITOR WORK.
  #
  # `data.ui.readOnly` has already been assigned by the caller, and everything
  # in this proc is what makes the editors agree with it. Both helpers rearrange
  # GoldenLayout — `reopenAuxiliaryPanels` restores a saved layout and
  # `closeAuxiliaryPanels` removes layout items — so both can raise out of
  # GoldenLayout, and an exception here used to leave the flag saying one thing
  # and every Monaco instance doing the other: a replay session whose source
  # the user can type into, with `data.ui.readOnly == true`.
  #
  # A `Defect` arm as well as `CatchableError`, for the reason the component
  # loop in `switchToEdit` documents at length: `clear` and friends are
  # `{.base.}` methods and a nil dispatcher raises `NilAccessDefect`, which a
  # bare `except:` does not stop.
  try:
    case plan.panels
    of apaLeaveAlone:
      # The caller has already installed the entering mode's whole layout. The
      # panels it declares are on screen; the ones it does not are absent
      # rather than emptied, which is what §4.5 asks for.
      discard
    of apaReopenDebugPanels:
      data.reopenAuxiliaryPanels()
    of apaCloseDebugPanels:
      data.closeAuxiliaryPanels()
  except CatchableError:
    cerror "layout: auxiliary panels while going readOnly=" & $readOnly &
      ": " & getCurrentExceptionMsg()
  except Defect:
    cerror "layout: auxiliary panels while going readOnly=" & $readOnly &
      " raised a Defect; the editors are still brought into line below"
  if plan.applyShortcutContextKeys:
    for _, editor in data.ui.editors:
      if editor.isNil:
        continue
      if readOnly:
        editor.enableDebugShortcuts()
      else:
        editor.disableDebugShortcuts()
  if plan.applyEditability:
    data.setEditorsEditable(not readOnly)
  # THE EDITORS A TRANSITION IS STILL BUILDING ARE NOT REACHED BY THIS WALK,
  # and that is why the flag is now assigned by a separate, EARLIER call.
  #
  # `setEditorsEditable` skips any entry whose `monacoEditor` is nil, which is
  # correct — but a mode transition rearranges GoldenLayout on its way here and
  # the Monaco instance behind a tab the rearrangement opened is created by a
  # Karax redraw that nothing in this call awaits. Such an editor is
  # constructed reading `data.ui.readOnly` (`ui/editor.nim:2762`), so if the
  # flag were still the previous mode's answer at that moment, the editor would
  # come up wrong and nothing would revisit it.
  #
  # Measured on `cloud` and before this change, three round trips: after Stop
  # the topbar was `edit-commands`, and `getRawOptions().readOnly` was still
  # `true` — Edit mode you cannot type in (`ci/test/noir-mode-roundtrip.sh`,
  # "the editors are writable again"). A deferred re-application by one
  # macrotask was tried here and measured to change nothing; it is not left
  # behind pretending to, and it must not be reinvented.
  #
  # `beginReadOnlyTransition` / `finishReadOnlyTransition` are the fix: the
  # flag lands before the layout, this walk runs after it.

proc beginReadOnlyTransition(data: Data, readOnly: bool): bool
    {.discardable.} =
  ## Assign `data.ui.readOnly` NOW — ahead of any layout the caller is about to
  ## restore — and answer whether it actually changed.
  ##
  ## THIS IS THE ORDERING, AND IT IS THE WHOLE POINT. A mode transition
  ## restores a saved GoldenLayout, and every editor that layout opens is a
  ## FRESH Monaco built by a later Karax redraw which reads `data.ui.readOnly`
  ## at construction (`ui/editor.nim:2762`). Assigning the flag after the
  ## restore — which is what `setEditorsReadOnlyState` alone does — builds every
  ## one of those editors against the mode the tab is LEAVING.
  ##
  ## Shared with the desktop: `switchToEdit` and `switchToDebug` are this
  ## renderer's, not the web's.
  ##
  ## THE EDITORS THAT ALREADY EXIST ARE BROUGHT INTO LINE HERE TOO, and that is
  ## not a duplicate of `finishReadOnlyTransition`'s walk. A layout the caller
  ## is about to restore DETACHES the current editors: their `monacoEditor`
  ## goes nil (or their entry leaves `data.ui.editors` outright) while the
  ## Monaco instance itself stays alive in the document. The later walk skips
  ## exactly those, so an instance detached mid-transition keeps whatever
  ## editability it had when it was detached. Measured: with the flag moved
  ## ahead of the restore but this walk absent, the one surviving Monaco read
  ## `readOnly == false` through every replay leg of three round trips — a
  ## replay whose source claimed to be editable.
  ##
  ## THE WALK IS NO LONGER GUARDED ON THE FLAG HAVING CHANGED. `data.ui.readOnly`
  ## and the `readOnly` option on a live Monaco instance are two different facts,
  ## and the guard assumed they could not disagree. They can: `CTRL+E`
  ## (`toggleReadOnly`) clears the flag mid-session without moving `data.ui.mode`
  ## — `Mode-Transitions.md` §4.4 requires exactly that — so a Stop pressed
  ## afterwards saw `false == false`, made NO call here and none in
  ## `finishReadOnlyTransition` either, and left every instance holding whatever
  ## it was last given. §5a is a statement about the state the transition
  ## ARRIVES AT, and a diff cannot establish a postcondition it is blind to.
  ##
  ## `result` still reports whether the flag moved, because the PANEL half
  ## legitimately depends on it — see `panelAction`.
  result = data.ui.readOnly != readOnly
  data.ui.readOnly = readOnly
  if readOnlyTransitionAppliesEditability(result):
    data.setEditorsEditable(not readOnly)

proc finishReadOnlyTransition(data: Data, readOnly: bool, changed: bool;
                              rearrangePanels: bool = true) =
  ## The other half of `beginReadOnlyTransition`, run once the caller has
  ## finished rearranging the layout.
  ##
  ## `changed` has to be carried from the earlier call rather than re-derived:
  ## the flag has already been assigned, so `data.ui.readOnly == readOnly`
  ## always holds by now and the question cannot be asked again.
  ##
  ## IT NO LONGER DECIDES WHETHER THE EDITORS ARE RECONCILED. It used to: this
  ## proc returned early on `not changed`, which under Stop skipped both
  ## `setEditorsEditable` AND the `disableDebugShortcuts` loop that resets
  ## Monaco's `readOnly` context key. `changed` now reaches only the panel
  ## decision, which is the one thing it is genuinely about.
  let plan = planReadOnlyTransition(
    flagChanged = changed,
    readOnly = readOnly,
    rearrangePanels = rearrangePanels,
    modeIsEdit = data.ui.mode == EditMode)
  data.applyReadOnlyToEditors(readOnly, plan)

proc setEditorsReadOnlyState(data: Data, readOnly: bool;
                             rearrangePanels: bool = true) =
  ## Keep Monaco editor options, context keys, and auxiliary debug panels
  ## aligned with the requested read-only flag, for callers that are NOT
  ## swapping the whole mode layout between the two halves (such as `Ctrl+E`).
  let changed = data.beginReadOnlyTransition(readOnly)
  data.finishReadOnlyTransition(readOnly, changed,
                                rearrangePanels = rearrangePanels)

proc reportLayoutDegraded(data: Data; sentence: string) =
  ## SAY IT ON THE SURFACE THE USER IS LOOKING AT, not only in the console.
  ##
  ## Layout persistence has already produced a total failure in this product —
  ## after Stop the workspace came back empty, because the restore threw and
  ## the console line about it was the only trace. A user whose arrangement has
  ## been reset and who is not told concludes the product forgets things at
  ## random, and the one thing they could do about it (rearrange the panes,
  ## which saves a new layout) is the thing they do not know to do.
  ##
  ## `cerror` as well as the notification: the console line is what a CI probe
  ## and a bug report read, and the notification is what the user reads. They
  ## are different audiences and neither substitutes for the other.
  cerror "mode-layout: " & sentence
  # `showNotification` is a PROC over the mediator, not a field on it, so the
  # mediator itself is the only thing there is to check. A session whose views
  # api has not been built yet — the boot window before `createUIComponents` —
  # still gets the `cerror` above, which is the audience that exists at that
  # point anyway.
  if data.isNil or data.viewsApi.isNil:
    return
  try:
    data.viewsApi.showNotification(
      newNotification(NotificationError, sentence))
  except CatchableError:
    cerror "mode-layout: the degradation notice could not be shown: " &
      getCurrentExceptionMsg()

proc constructDeclaredComponents(data: Data; config: js) =
  ## Construct every component a layout config names that does not exist yet.
  ##
  ## GoldenLayout builds containers, not components: a layout installed after
  ## startup names panes `renderer.createUIComponents` never made, and they
  ## come up empty. Only the missing ones — constructing a component that
  ## already exists makes a SECOND one, and for the menu that is a second
  ## render-gate owner. Shared by the mode switch and the PLAT-45 reset, the
  ## two paths that install a whole layout after startup.
  for declared in mode_layouts.layoutComponents(config):
    if declared.content == ord(Content.Trace): continue
    if declared.content < 0 or declared.content > ord(Content.high): continue
    if data.ui.componentMapping[Content(declared.content)].hasKey(declared.id):
      continue
    try:
      discard data.makeComponent(Content(declared.content), declared.id)
    except CatchableError as e:
      cerror "layout: component " & $declared.content & ": " & e.msg
    except:
      cerror "layout: component " & $declared.content & " failed"

proc ensureTerminalOutputInEditLayout(config: js; terminalContentId, constraintsContentId: int): js {.importjs: """
  (function(config, termId, constraintsId) {
    if (!config || !config.root) return config;

    // Strip unavailable Noir Constraints panel from Edit Mode so Editor + Live
    // Terminal Output have clean breathing room with zero wasted columns.
    function pruneConstraints(node) {
      if (!node) return null;
      if (node.type === 'component' && node.componentState &&
          Number(node.componentState.content) === constraintsId) {
        return null;
      }
      if (Array.isArray(node.content)) {
        var kept = [];
        for (var i = 0; i < node.content.length; i++) {
          var ch = pruneConstraints(node.content[i]);
          if (ch) kept.push(ch);
        }
        node.content = kept;
        if (kept.length === 0) return null;
        if (node.type === 'stack' && typeof node.activeItemIndex === 'number') {
          node.activeItemIndex = Math.max(0, Math.min(kept.length - 1, node.activeItemIndex));
        }
      }
      return node;
    }
    var pruned = pruneConstraints(config.root);
    if (pruned) config.root = pruned;

    var hasTerm = false;
    function scan(node) {
      if (!node) return;
      if (node.type === 'component' && node.componentState &&
          Number(node.componentState.content) === termId) {
        hasTerm = true;
        return;
      }
      if (Array.isArray(node.content)) {
        for (var i = 0; i < node.content.length; i++) scan(node.content[i]);
      }
    }
    scan(config.root);
    if (hasTerm) return config;

    var termStack = {
      type: 'stack',
      size: '46%',
      content: [{
        type: 'component',
        componentType: 'genericUiComponent',
        componentState: {
          id: 0,
          label: 'terminalOutputComponent-0',
          content: termId
        },
        title: 'TERMINAL OUTPUT'
      }]
    };

    if (config.root.type === 'row' && Array.isArray(config.root.content)) {
      var items = config.root.content;
      var parsed = [];
      var sum = 0;
      for (var i = 0; i < items.length; i++) {
        var sz = items[i] && items[i].size ? parseFloat(String(items[i].size)) : 0;
        if (!isFinite(sz) || sz <= 0) sz = 100 / Math.max(1, items.length);
        parsed.push(sz);
        sum += sz;
      }
      if (sum <= 0) sum = 100;
      for (var j = 0; j < items.length; j++) {
        var scaled = Math.max(12, Math.round((parsed[j] / sum) * 54));
        items[j].size = String(scaled) + '%';
      }
      items.push(termStack);
    } else {
      var prev = config.root;
      prev.size = '54%';
      config.root = {
        type: 'row',
        size: '100%',
        isClosable: false,
        content: [prev, termStack]
      };
    }
    return config;
  })(#, #, #)""".}

proc applyModeLayout(data: Data; leaving, entering: LayoutMode) =
  ## THE LAYOUT MOVES WITH THE MODE, in both directions and every time.
  ##
  ## `GUI/Layout-And-Navigation/Mode-Transitions.md` §4, all five obligations,
  ## in one place so that neither direction can implement four of them:
  ##
  ##   1. the entering mode's layout is restored as the user last left it —
  ##      this session's arrangement first, then the mode's store, and only
  ##      then the mode's default (§4.1);
  ##   2. the leaving mode's is preserved, so returning restores it (§4.2);
  ##   3. it is WRITTEN to the mode's store and not only held in memory, so a
  ##      reload keeps both arrangements and not whichever was last live
  ##      (§4.3);
  ##   4. mode and layout change together — this proc is the only thing that
  ##      changes either, and it takes both modes as arguments rather than
  ##      reading `data.ui.mode`, so there is no instant at which the flag and
  ##      the workspace disagree about which mode is being saved (§4.4);
  ##   5. panes come from the entering layout, not from the leaving one (§4.5),
  ##      which is what replacing the layout wholesale gives for free and what
  ##      an incremental hide-and-show cannot.
  ##
  ## ## Why this replaced two single slots
  ##
  ## `switchToEdit` wrote `savedLayoutBeforeEdit` and `switchToDebug` wrote
  ## `lastUsedEditLayout`, and `switchToDebug`'s read arm was disabled with a
  ## comment recording that enabling it degraded the workspace across three
  ## round trips. §6 names that shape and predicts exactly that outcome. The
  ## register is addressed BY MODE, so the nth switch reads the same cell the
  ## first one wrote.
  ##
  ## ## Idempotence
  ##
  ## A switch to the mode the session is already in returns immediately, and
  ## §6 requires it to: without the guard the "leaving" snapshot would file the
  ## live layout into the mode it is already the layout OF, which is harmless,
  ## and then the "entering" resolve would hand it straight back — but a
  ## `Stop` arriving in Edit mode would also overwrite the DEBUG cell with an
  ## edit layout, which is §6's "must not overwrite the other mode's saved
  ## arrangement" and is not harmless at all.
  if leaving == entering:
    return
  if data.ui.isNil or data.ui.layout.isNil:
    return

  # THE LEAVING MODE'S, FIRST AND UNCONDITIONALLY. Reading the live layout
  # after it has been replaced reads the new one.
  mode_layouts.rememberModeLayout(data, leaving)

  let resolution = mode_layouts.resolveLayoutForMode(data, entering)
  if resolution.config.isNil:
    # NEVER NOTHING. The only way to get here is a bundled `default_layout.json`
    # that does not parse, i.e. a broken build; there is no layout to apply and
    # the honest response is to leave the workspace as it is rather than empty
    # it. An empty workspace is the failure this whole path exists to prevent.
    cerror "mode-layout: no layout could be produced for " & $entering &
      "; the workspace was left as it was"
    return

  # The mode owns the pane arrangement; the session owns the live documents.
  # A saved mode layout may predate an open or close in the other mode.
  let activeEditor = data.services.editor.active
  let liveEditors = cast[js](data.ui.layoutConfig.fromResolved(
    data.ui.layout.saveLayout()))
  var editorStates: seq[tuple[editor, state: JsObject]] = @[]
  for _, component in data.ui.editors:
    if not component.isNil and not component.monacoEditor.isNil:
      let monaco = component.monacoEditor.toJs
      editorStates.add (monaco, monaco.saveViewState())

  proc install(config: js; resolved: bool): bool =
    try:
      let unresolved = if resolved:
          cast[js](data.ui.layoutConfig.fromResolved(
            cast[GoldenLayoutResolvedConfig](config)))
        else: config
      data.ui.editorAreaPercent = max(0, unclaimedTopLevelPercent(unresolved))
      var merged = carryEditorWorkingSet(unresolved, liveEditors,
                                         ord(Content.EditorView), activeEditor)
      if entering == EditMode:
        merged = ensureTerminalOutputInEditLayout(
          merged, ord(Content.TerminalOutput), ord(Content.Constraints))
      data.constructDeclaredComponents(merged)
      data.swapLayout(cast[GoldenLayoutResolvedConfig](merged))
      data.ui.resolvedConfig = data.ui.layout.saveLayout()
      return true
    except:
      cerror "mode-layout: could not install the " & $entering &
        " layout: " & getCurrentExceptionMsg()
      return false

  # Only the in-session register is resolved; the store and bundled default
  # already have loadLayout's unresolved shape. The installer also computes
  # the entering layout's editor share, so Edit's width cannot squeeze Debug's
  # auxiliary panes, and constructs any components that mode has not mounted.
  var applied = install(resolution.config, resolution.source == mlsSession)

  if not applied and resolution.source in {mlsSession, mlsStored}:
    # WHAT THE USER LEFT COULD NOT BE PUT BACK — degrade to the mode's default
    # rather than to whatever happens to be on screen, and SAY SO. This is the
    # arm that produced a total failure before: after Stop the workspace came
    # back empty because the restore threw and nothing followed it. A layout
    # that cannot be loaded must land the user in a working workspace.
    data.ui.modeLayouts[entering] = nil
    mode_layouts.forgetStoredLayoutForMode(entering)
    let fallback = mode_layouts.bundledLayoutForMode(entering)
    if not fallback.isNil:
      applied = install(fallback, false)
    data.reportLayoutDegraded(
      "The " & (if mode_layouts.isEditingMode(entering): "edit" else: "debug") &
      " layout could not be restored and was reset to the default. " &
      "Rearranging the panes will save a new one.")
  else:
    let note = mode_layouts.describeDegradation(resolution, entering)
    if note.isSome:
      data.reportLayoutDegraded(note.get)

  # THE AUXILIARY-PANEL BOOKKEEPING DESCRIBES PANELS THAT NO LONGER EXIST.
  #
  # `closeAuxiliaryPanels` records a `parent` GoldenLayout item and an index
  # per closed panel, so it can put each one back where it was. A wholesale
  # layout swap destroys every one of those parents. Left in place, the records
  # are a set of instructions to re-insert panels into a tree that has been
  # replaced — which is exactly the clobbering this transition just stopped
  # happening, waiting for the next `Ctrl+E` to trigger it instead.
  #
  # Cleared on any applied swap, and only then: a transition that could not
  # apply a layout has not invalidated anything.
  if applied:
    # Mount callbacks visit every tab and can leave the global active pointer
    # on the last one constructed, even when another stack/tab was selected.
    if activeEditor.len > 0 and data.ui.editors.hasKey(activeEditor):
      let item = data.ui.editors[activeEditor].layoutItem
      if not item.isNil:
        if not item.parent.isNil and item.parent.isStack:
          item.parent.setActiveContentItem(item)
        data.ui.activeEditorPanel = item.parent
      data.services.editor.active = activeEditor
    for saved in editorStates:
      if not saved.state.isNil and not saved.state.isUndefined:
        saved.editor.restoreViewState(saved.state)
    data.ui.editModeHiddenPanels.setLen(0)
    data.ui.layoutBeforeAuxiliaryClose = nil

# The Electron desktop's edit-mode composer. The web arm installs its own
# beside `installEditModeToolbar`, far below, which is the only place that has
# the `invoke` it needs.
when not defined(ctWeb):
  debug_toolbar.installEditToolbarComposer(proc() =
    installDesktopEditModeToolbar())

proc switchToEdit*(data: Data) =
  # THE FLAG BEFORE THE LAYOUT. `restoreSavedLayout` below rebuilds
  # GoldenLayout, and the editors it opens read `data.ui.readOnly` as they are
  # constructed; this used to be assigned by the `setEditorsReadOnlyState` at
  # the foot of the proc, so a returning session came back read-only and no
  # later walk could reach the editors that had not been built yet.
  let readOnlyChanged = data.beginReadOnlyTransition(false)
  var switched = false
  if data.ui.mode != EditMode:
    let leaving = data.ui.mode
    data.ui.mode = EditMode
    # ONE CALL FOR BOTH HALVES. The debug layout is preserved and the edit
    # layout restored by the same proc, which is what makes §4.4's "changed
    # together or not at all" a property of the code rather than of two call
    # sites agreeing.
    data.applyModeLayout(leaving = leaving, entering = EditMode)
    switched = true

    for content, map in data.ui.componentMapping:
      if content == Content.TerminalOutput:
        # Keep the live Terminal Output session alive and uninterrupted across
        # Debug -> Edit transitions while debug-only panels hide.
        continue
      for id, component in map:
        # NIL IS A REAL ENTRY IN THIS TABLE, and until now it ended the whole
        # transition.
        #
        # `clear` is a `{.base.}` METHOD (`types.nim:2649`), so calling it on a
        # nil `Component` is a nil DISPATCH, and Nim raises `NilAccessDefect`
        # — "cannot dispatch; dispatcher is nil". A `Defect` is not what the
        # bare `except:` below survives, so the exception escaped `switchToEdit`
        # from inside its own handler and everything after this loop never ran:
        # `setEditorsReadOnlyState`, `redrawAfterModeSwitch`, and the topbar
        # refresh. `data.ui.mode` had already been set to `EditMode` at the top,
        # so the session was left claiming Edit while showing Debug, and the
        # next `switchToDebug` was a no-op because the mode already said so.
        #
        # Measured in a browser on the assembled bundle: `data.actions[17]`
        # (switchEdit) threw `NilAccessDefect` on EVERY call, trace innermost
        # frame `ui_js.nim(1214) at ui_js.switchToEdit`, and the toolbar never
        # came back. The web had NO working path from a replay session to Edit
        # mode at all — the return leg of the build/run round trip.
        #
        # `closeAuxiliaryPanels` walks the same table and has guarded
        # `component.isNil` since it was written; this loop simply never did.
        if component.isNil:
          continue
        try:
          component.clear()
        except CatchableError:
          cerror "layout: component clear " & $content & "/" & $id & ": " &
            getCurrentExceptionMsg()
        except Defect:
          # AND A DEFECT IS THE CASE THAT ACTUALLY HAPPENS HERE.
          #
          # `clear` is `{.base.}` (`types.nim:2649`), so it dispatches through
          # the object's type descriptor. A component that is NOT nil can still
          # have no dispatcher — `nim js` resolves a method through `m_type`,
          # and a component that reached this table without one raises
          # `NilAccessDefect: cannot dispatch; dispatcher is nil`. A bare
          # `except:` did not stop it: measured in a browser, `switchToEdit`
          # threw on every call with its innermost frame inside this handler,
          # so the whole tail of the proc — `setEditorsReadOnlyState`,
          # `redrawAfterModeSwitch` and the topbar refresh — never ran, while
          # `data.ui.mode` had already been set to `EditMode` at the top.
          #
          # The session was then a lie in both directions: it claimed Edit and
          # showed Debug, and the next `switchToDebug` did nothing because the
          # mode already agreed with it. There was NO working path back to edit
          # mode in the browser.
          #
          # Naming `content` and `id` because a defect here is a malformed
          # component, and the next person needs to know WHICH — the guard
          # below keeps the product usable, it does not make the component
          # correct.
          cerror "layout: component clear " & $content & "/" & $id &
            " raised a Defect and was skipped"
  data.finishReadOnlyTransition(false, readOnlyChanged,
                                rearrangePanels = not switched)
  if not data.ui.isNil and not data.ui.status.isNil:
    data.ui.status.redraw()
  redrawAfterModeSwitch()
  # THE TOPBAR FOLLOWS THE MODE. Every one of these three call sites has just
  # assigned `data.ui.mode`; `syncTopbarToMode` recomposes the edit-mode model
  # for it and the toolbar ViewModel's `topbarSurface` memo does the rest.
  debug_toolbar.syncTopbarToMode()

proc switchToDebug*(data: Data) =
  # THE FLAG BEFORE THE LAYOUT, for the reason `beginReadOnlyTransition` gives:
  # every editor the restored layout builds reads `data.ui.readOnly` as it is
  # constructed, and a walk afterwards cannot reach the ones that did not exist
  # yet. Assigned before `applyModeLayout` below, so a replay session's editors
  # are built read-only rather than being made so afterwards.
  let readOnlyChanged = data.beginReadOnlyTransition(true)

  var switched = false
  if data.ui.mode != DebugMode:
    let leaving = data.ui.mode
    data.ui.mode = DebugMode
    # THE RESTORE ARM IS BACK ON, AND THIS IS WHAT MADE IT SAFE.
    #
    # It used to be `swapLayout(data.ui.savedLayoutBeforeEdit)` and it was
    # disabled, with a comment recording that enabling it degraded the
    # workspace across three round trips — trip 2's Run restored a layout that
    # had lost the Files and VCS tabs, and by trip 3 the Run no longer reached
    # the debugger surface at all. The comment's diagnosis was right about the
    # symptom and named a different cause; the cause was that
    # `savedLayoutBeforeEdit` had TWO writers. `closeAuxiliaryPanels` wrote it
    # mid-teardown, on a read-only transition that is not a mode change at all,
    # and whichever writer ran last won. So each transition really did apply a
    # layout the previous one had damaged, exactly as measured — but the damage
    # came from the other writer, not from restoring.
    #
    # That field is now `layoutBeforeAuxiliaryClose` and belongs to the
    # auxiliary-panel pair alone; the debug arrangement lives in
    # `data.ui.modeLayouts[DebugMode]`, which only `ui/mode_layouts.nim`
    # writes and which is addressed by the mode. There is no longer a second
    # writer to feed damage forward.
    #
    # It also no longer restores NOTHING on the first Run of a tab. The old arm
    # was a plain `if not ... .isNil`, so a session that had never been in
    # Debug mode simply kept the edit layout and the user got a replay on an
    # editing surface. `applyModeLayout` falls through to the mode's stored
    # arrangement and then to the mode's default, so the first Run installs a
    # debugging layout rather than none.
    data.applyModeLayout(leaving = leaving, entering = DebugMode)
    switched = true

  data.finishReadOnlyTransition(true, readOnlyChanged,
                                rearrangePanels = not switched)
  if not data.ui.isNil and not data.ui.status.isNil:
    data.ui.status.redraw()
  redrawAfterModeSwitch()
  # THE TOPBAR FOLLOWS THE MODE. Every one of these three call sites has just
  # assigned `data.ui.mode`; `syncTopbarToMode` recomposes the edit-mode model
  # for it and the toolbar ViewModel's `topbarSurface` memo does the rest.
  debug_toolbar.syncTopbarToMode()

proc toggleMode*(data: Data) =
  if data.ui.mode == DebugMode:
    data.switchToEdit()
  else:
    data.switchToDebug()

proc toggleReadOnly*(data: Data) =
  ## Toggle Monaco read-only state and the accompanying panels. NOT a mode
  ## change, and it no longer pretends to be one.
  ##
  ## It used to assign `data.ui.mode` — `DebugMode` when going read-only,
  ## `EditMode` when coming back — while leaving the layout exactly where it
  ## was. `Mode-Transitions.md` §4.4 is about precisely this: "a command that
  ## flips the mode while leaving the layout in place puts the session in a
  ## state where the *next* switch saves the wrong arrangement into the wrong
  ## file — it reads the mode to decide which file it is leaving — and the user
  ## loses an arrangement to a command that appeared to do something else
  ## entirely. A command that wants to change what the editor allows without
  ## changing the mode must not touch the mode."
  ##
  ## `Ctrl+E` is that command. It is bound as `ClientAction.aToggleReadOnly`
  ## and its whole purpose is to let a user browse a session's source without
  ## typing into it; nothing about it is a request to rearrange the workspace.
  ## With the mode assigned here, a `Ctrl+E` in Edit mode left the session
  ## claiming Debug, so the next real switch filed the EDIT layout into the
  ## DEBUG cell and the user's debugging arrangement was gone — and the
  ## following `switchToDebug` was a no-op, because the mode already agreed
  ## with it.
  ##
  ## `data.ui.readOnly` and `data.ui.mode` are already documented as separate
  ## in `types.nim` ("not the same: we might want DebugMode layout with
  ## readonly off"). This makes the code agree with the type.
  let goingReadOnly = not data.ui.readOnly
  data.setEditorsReadOnlyState(goingReadOnly, rearrangePanels = true)
  if not data.ui.isNil and not data.ui.status.isNil:
    data.ui.status.redraw()
  redrawAfterModeSwitch()
  # THE TOPBAR FOLLOWS THE MODE. Every one of these three call sites has just
  # assigned `data.ui.mode`; `syncTopbarToMode` recomposes the edit-mode model
  # for it and the toolbar ViewModel's `topbarSurface` memo does the rest.
  debug_toolbar.syncTopbarToMode()

data.functions.toggleMode = toggleMode
# NOTHING CALLS THIS ONE ANY MORE, and that is worth saying here rather than
# leaving the next reader to assume it is the keyboard path. `data.functions` is
# the callback surface `ui/` modules use to reach this module without an import
# cycle, and `ui/editor.nim`'s Monaco `commands` table was this entry's only
# consumer. `CTRL+E` now comes from the config as `ClientAction.aToggleReadOnly`,
# so the keyboard reaches `toggleReadOnly` through `data.actions` instead. The
# hook is left in place because it is the surface any future non-keyboard
# caller — a toolbar control, a menu item — would use; it is not a second path
# the keyboard takes.
data.functions.toggleReadOnly = toggleReadOnly
data.functions.update = update
data.functions.switchToEdit = switchToEdit
data.functions.switchToDebug = switchToDebug
data.functions.focusEventLog = focusEventLog
data.functions.focusCalltrace = focusCalltrace
data.functions.focusEditorView = focusEditorView


proc windowPaintsControlsOverPage(): bool {.importjs:
  "(typeof navigator !== 'undefined' && !!navigator.windowControlsOverlay && navigator.windowControlsOverlay.visible === true)".}
  ## Whether the window draws its own buttons over the page right now.
  ## Electron turns the Window Controls Overlay on when `index/window.nim`
  ## asks for `titleBarOverlay` (macOS: the traffic lights), and reports the
  ## covered strip through `navigator.windowControlsOverlay`. False in a
  ## browser tab, on a window with a normal title bar, and in fullscreen.

proc configure(data: Data) =
  # macOS keeps its native traffic-light buttons and paints them over the top
  # left of the web contents (`titleBarStyle: hidden`, `index/window.nim`), so
  # the caption bar must start clear of them.  Marked here, at startup, rather
  # than only when the menu shell renders: the session tab bar is rendered into
  # `#menu` by `ui/session_tabs.nim` independently of the shell, and on the
  # welcome screen it is the only thing there — it would sit under the buttons
  # while waiting for a shell render that never comes.
  #
  # Asked of the window as well as of the build. The buttons are painted by
  # the main process (`index.js`), the room for them is kept by this renderer
  # (`ui.js`), and the two are compiled separately: a `ui.js` compiled without
  # `-d:ctmacos` beside an `index.js` compiled with it kept no room, and
  # Back / Forward sat under the traffic lights (part104). The window knows
  # whether it covers the page, so the renderer no longer has to guess from
  # its own build flags. `applyCaptionBarWindowMode` still reads the platform
  # profile (`process.platform`), so nothing changes on Windows or Linux.
  if defined(ctmacos) or windowPaintsControlsOverPage():
    # Reserve room for the traffic-light buttons the OS paints over the caption
    # bar, and follow the window in and out of fullscreen, where they vanish.
    applyCaptionBarWindowMode()
    let fullscreenIpc = data.ipc
    fullscreenIpc["on"].call(
        fullscreenIpc, cstring"CODETRACER::window-fullscreen-changed") do (
        sender: js, response: js):
      setCaptionBarFullscreen(response["fullscreen"].to(bool))

  # Hot module reload — only active when the binary was built with
  # `-d:ctHmr`. The renderer connects to the external LiveReload
  # daemon that `just build` started; `CT_HMR=0` opts out per
  # launch. The bundleUrl is the same relative URL the document's
  # initial `<script>` tag used; the transport resolves it to a
  # file:// path for inline-script bundle reload.
  when defined(ctHmr):
    discard installCtHmrTransport(bundleUrl = cstring"ui.js")

  # PLAT-68: `Ctrl+F5` (`session.toggle-product-mode`) and `Ctrl+S`
  # (`save`) are rows of the keymap now, run by `ui/key_router`; the
  # Mousetrap binds that stood here (and the notes on why the config loop
  # overwrote their neighbours) went with the binding table. The router's two
  # hooks into modules it cannot import:
  toggleSidePanelsHook = proc(data: Data) = toggleSidePanels(data)
  # PLAT-70 Part B: `table.resize-column` on the Event Log.
  resizeEventLogColumnHook = proc(arg: string) =
    event_log.resizeEventLogColumn(arg)
  # Space on the call trace.
  toggleCallTraceRowHook = proc() = calltrace.toggleSelectedCall()
  # Find in Files' field toggles (`Alt+C` / `Alt+W` / `Alt+R` where the
  # field has the focus, `searchInputFocus`).
  proc registerSearchToggle(operation: string) =
    registerHostOperation(operation, proc() =
      search_results.toggleSearchOption(operation))
  for operation in SearchOptionOperations:
    registerSearchToggle(operation)
  # View's panel rows (D-107): the ticks follow the layout. Every open,
  # close, pin and unpin announces itself as `ct:layoutUpdated`
  # (`ui/layout`, `ui/auto_hide`); a strip panel's expand and collapse reach
  # `requestPanelTicks` from `autoHideState.onChanged`. The native macOS menu
  # is re-sent only when a tick changed.
  onPanelTicks = proc() =
    if not data.ui.menuNode.isNil and markPanelsChecked(data.ui.menuNode, data):
      registerMenu(data.ui.menuNode)
  listenForLayoutChanges()
  # View > Word Wrap's checkmark follows the active file's wrap.
  onWordWrapChanged = proc(path: string) =
    if not data.ui.menuNode.isNil:
      markWordWrapChecked(data.ui.menuNode, activeWraps(data))
      registerMenu(data.ui.menuNode)
    if not data.redraw.isNil: data.redraw()
  # The editor settings' items (`ui/editor_options`): every open editor takes
  # the new settings, its line numbers redrawn; the menu re-ticks.
  onEditorSettingsChanged = proc() =
    if not data.ui.editors.isNil:
      for _, editor in data.ui.editors:
        if not editor.monacoEditor.isNil:
          applyEditorOptionsTo(data, editor.monacoEditor.toJs)
          editor.updateLineNumbersOnly()
    if not data.ui.menuNode.isNil:
      markEditorItemsChecked(data.ui.menuNode)
      registerMenu(data.ui.menuNode)
    if not data.redraw.isNil: data.redraw()
  toggleMacroExpansionHook = proc(editor: EditorViewComponent) =
    # The line under the pointer is in `pointerEditor`; `editor` (the active
    # one) only when the pointer has not been over an editor yet.
    let target = if pointerEditor.isNil: editor else: pointerEditor
    target.toggleMacroExpansion()
  editorJumpHook = proc(editor: EditorViewComponent; operation: string): bool =
    editor.runEditorJump(operation)
  onKeymapChanged = proc() =
    # The menus and the toolbar's tooltips show the router's chords; a
    # `keybindings.json` (re)load re-reads them.
    wireDebugToolbarShortcuts()
    if not data.ui.menu.isNil: data.ui.menu.requestMenuRender()
    # The shortcuts dialog, if open, shows the new chords (D-138).
    refreshShortcutsDialog()

  domwindow.onresize = proc(e: js) =
    if not data.isNil and not data.ui.isNil and not data.ui.layout.isNil:
      data.ui.layout.updateSize()
    elif not data.isNil and not data.ui.isNil:
      updateNativeLayoutSize()

  # AA-2 — drilling from a `ct test` result in the Agent Activity session feed
  # into the recording of that test.
  #
  # DeepReview-GUI.md §2.1.2 requires "the existing trace-opening path and tab
  # model, honouring the `--open-policy` distinction between replacing the
  # current tab and opening a new one", so the service is assembled from the
  # two pieces that already implement it and nothing else:
  #
  #   * `createNewSession(data)` — the same call `onOpenTraceInTabReady` makes
  #     for the "tab" newTracePolicy, i.e. the new-tab half of the policy;
  #   * `CODETRACER::load-trace-file` — the existing open-a-trace-by-path IPC
  #     (`index/traces.onLoadTraceFile`), which also owns the "no trace
  #     registered at that path" answer.  §2.1.2 would rather the panel say so
  #     than open a broken tab, and that handler already replies
  #     `CODETRACER::trace-load-error` instead of creating one.
  #
  # `TraceOpenRequest.tracePath` is the recording's output *directory*, which
  # is what every `ct test` provider reports as `TraceMetadata.path`.
  #
  # Installed here rather than beside the other panel-VM wiring in
  # `configureSessionMiddleware`: that routine used to run only from `onTraceLoaded`
  # and `onNoTrace` — the handlers for `CODETRACER::trace-loaded` and
  # `CODETRACER::no-trace` — and a `ct review` dataset launch reaches neither
  # (`index/startup.nim` sends `CODETRACER::start-deepreview` and returns),
  # so a review —
  # the one mode this feature exists for — got a panel with no trace-opening
  # service at all.  `onStartDeepReview` runs it too now, but `configure`
  # runs once per renderer in every launch mode, which no handler-specific
  # routine can promise.
  agent_activity.installAgentActivityTraceOpenService(
    TraceOpenService(openProc: proc(request: TraceOpenRequest) =
      if request.policy == topNewTab:
        createNewSession(data)
      data.ipc.send cstring"CODETRACER::load-trace-file",
        js{tracePath: cstring(request.tracePath)}))

  # AA-3 — reading the review dataset an evidence tool call produced, so the
  # session feed can name its shape and enter a review over it
  # (DeepReview-GUI.md §2.1.1).
  #
  # The renderer cannot read files, so this is the request half of a round
  # trip whose answer arrives as `CODETRACER::review-dataset-read` and is
  # handled by `onReviewDatasetRead`.  The *read* on the other side is
  # `index/review_dataset.readReviewDatasetFile` — the same one
  # `index/args.nim`'s `--deepreview` branch performs for
  # `ct review <PATH>` — and entering the review is
  # `vcs.openReviewDataset`, which publishes the dataset where every launch
  # path publishes it and calls the one host entry point.  Nothing here is a
  # second way to open a review.
  #
  # Installed beside AA-2's service, in `configure`, and for the same
  # reason: `configureSessionMiddleware` runs only from the launch handlers
  # (`onTraceLoaded`, `onNoTrace`, `onStartDeepReview`), and a review is the
  # one mode this feature exists for, so a launch path that skipped the
  # routine — as the dataset review's did until 2026-10-23 — would make
  # wiring placed there a silent no-op exactly where it is needed.
  # `configure` runs once per renderer in every launch mode.
  agent_activity.installAgentActivityReviewOpenService(
    ReviewOpenService(requestProc: proc(request: ReviewDatasetRequest) =
      data.ipc.send cstring"CODETRACER::open-review-dataset",
        js{
          anchorId: cstring(request.anchorId),
          datasetPath: cstring(request.datasetPath),
          kind: cstring($request.kind)
        }))

proc menuNodeChildren(node: MenuNode): seq[MenuNode] =
  if node.isNil or seqIsNil(node.elements):
    @[]
  else:
    node.elements

proc getCommand(node: MenuNode, names: var JsAssoc[cstring, Command], parent: Command = nil,
                depth = 0) =
  ## `depth`: 0 for the menu's root (named after the recording), 1 for the
  ## menu bar's folders (CodeTracer, File, View…), 2 and more inside them.
  if node.isNil or not node.enabled:
    return

  let children = menuNodeChildren(node)
  if children.len == 0:
    # A macOS system item (`selectAll`, `hideOthers`, `quit`…) is the
    # operating system's, named by its role, with no action of ours behind
    # it: the palette listed it under that internal name and could not run
    # it (D-112).
    if not node.role.isNil and node.role.len > 0:
      return

    # add node as a subcommand to its parent if it  has one
    if not parent.isNil:
      if not names.hasKey(parent.name):
        names[parent.name] = parent
      names[parent.name].subcommands.add(node.name)

    # add node as a command in commands collection
    if not names.hasKey(node.name):
      names[node.name] = Command(
        name: node.name,
        # The folder it is in; not the root, which is the recording's name.
        menu: (if parent.isNil or depth < 2: cstring"" else: parent.name),
        kind: ActionCommand,
        action: node.action,
        shortcut: displayedChord(node.action))

  else:
    # create a parent command from parent
    let outerMenu = if parent.isNil or depth < 2: cstring"" else: parent.name
    let parent = Command(
      name: node.name,
      menu: outerMenu,
      kind: ParentCommand,
      subcommands: @[])

    # get commands of parent children
    for node in children:
      node.getCommand(names, parent, depth + 1)

proc getCommands(node: MenuNode): JsAssoc[cstring, Command] =
  var names = JsAssoc[cstring, Command]{}
  node.getCommand(names)
  return names

proc layoutSettingChoice(data: Data; which: LayoutSetting;
                         value, label: string): proc() =
  ## One palette entry's action: set and remember the value, and say so. A
  ## proc of its own so each entry keeps its own value (a closure made in the
  ## loop would share the loop's last one).
  result = proc() =
    if setDesktopLayoutSetting(which, value):
      data.viewsApi.showNotification(newNotification(
        NotificationKind.NotificationInfo, label))

proc refreshCommandPaletteMenuIndex*(data: Data) =
  if data.isNil or data.ui.isNil or data.ui.menuNode.isNil:
    return
  if data.ui.commandPalette.isNil or data.ui.commandPalette.interpreter.isNil:
    return

  data.ui.commandPalette.interpreter.commands = getCommands(data.ui.menuNode)
  # PLAT-70 Part B: the table panes' palette entries, which no menu item
  # carries (the terminal's and GPUI's are `omnibar_sources.tableCommands`).
  for (label, action) in [(ShowDetailLabel, aShowDetail),
                          (WidenColumnLabel, aWidenColumn),
                          (NarrowColumnLabel, aNarrowColumn),
                          (ScrollLeftLabel, aScrollViewLeft),
                          (ScrollRightLabel, aScrollViewRight),
                          (FindCancelLabel, aFindCancel),
                          # The editor's soft wrap (the natives'
                          # `omnibar_sources.wordWrapCommands`).
                          (ToggleWordWrapLabel, aToggleWordWrap),
                          # The palette's View: Toggle Render Whitespace.
                          (ToggleRenderWhitespaceLabel, aToggleRenderWhitespace),
                          # Test-Results-Pane.md §9.3 (the natives'
                          # `omnibar_sources.replayOpenCommands`).
                          (OpenRecordingsInNewTabLabel, aTestsOpenInNewTab),
                          (OpenRecordingsInCurrentTabLabel,
                           aTestsOpenInCurrentTab),
                          # …and the palette pair.
                          (RunTestLabel, aTestsRun),
                          (RunTestInCurrentTabLabel, aTestsRunInCurrentTab),
                          # Nim's compile-time tracing (the natives'
                          # `omnibar_sources.nimTraceCommands`).
                          (NimTracePaletteLabels[0], aTraceMacroAtCursor),
                          (NimTracePaletteLabels[1], aTraceStaticBlockAtCursor),
                          (NimTracePaletteLabels[2], aTraceConstantAtCursor),
                          (NimTracePaletteLabels[3], aTraceEval),
                          # The developer setting `sharedEditor`.
                          (ToggleSharedEditorLabel, aToggleSharedEditor),
                          # A minified source's formatted view.
                          (ToggleFormattedSourceViewLabel,
                           aToggleFormattedSourceView)]:
    data.ui.commandPalette.interpreter.commands[cstring(label)] = Command(
      name: cstring(label), kind: ActionCommand, action: action,
      shortcut: displayedChord(action))
  if sharedEditorEnabled(data.config):
    # The base keymap, while the shared editor (whose modal state the core
    # keeps) is the editor: Monaco has no Vim or Kakoune modes. A parent
    # command with the four bases as its subcommands, so `:Keymap: vim` picks
    # the base by name (the palette reads `Parent: argument`).
    let keymaps = Command(name: cstring"Keymap", kind: ParentCommand,
                          subcommands: @[])
    for (label, action) in [("Keymap CUA", aKeymapCua),
                            ("Keymap Emacs", aKeymapEmacs),
                            ("Keymap Vim", aKeymapVim),
                            ("Keymap Kakoune", aKeymapKakoune)]:
      data.ui.commandPalette.interpreter.commands[cstring(label)] = Command(
        name: cstring(label), kind: ActionCommand, action: action,
        shortcut: displayedChord(action))
      keymaps.subcommands.add cstring(label)
    data.ui.commandPalette.interpreter.commands[cstring"Keymap"] = keymaps
  # The layout settings the desktop has (Layout-Gestures §5.5), one entry
  # per offered value, labelled as the native front ends' omnibox labels them
  # (`Resize step: 10`). Each setting is also a parent command over its
  # values, so `:Resize step: 10` picks the value by its argument, as
  # `:Keymap: vim` picks a base.
  for choice in desktopSettingChoices():
    let (which, value, label) = choice
    let parentName = cstring(settingCommandLabel(which, value).
                             split(": ", 1)[0])
    if not data.ui.commandPalette.interpreter.commands.hasKey(parentName):
      data.ui.commandPalette.interpreter.commands[parentName] = Command(
        name: parentName, kind: ParentCommand, subcommands: @[])
    data.ui.commandPalette.interpreter.commands[parentName].subcommands.add(
      cstring(label))
    data.ui.commandPalette.interpreter.commands[cstring(label)] = Command(
      name: cstring(label), kind: ActionCommand,
      run: layoutSettingChoice(data, which, value, label))
  # The installed plugins' entries (Extensibility-Model.md §11.7.6): the
  # reserved `Plugins:` verbs, which no plugin can shadow, and the running
  # plugins' commands and panes.
  if not pluginPaletteCommands.isNil:
    for entry in pluginPaletteCommands():
      data.ui.commandPalette.interpreter.commands[cstring(entry.label)] = Command(
        name: cstring(entry.label), kind: ActionCommand, run: entry.run)
  if not debug_toolbar.projectRunRoute.isNil:
    # Edit-Mode-Toolbar.md §9.4: the project's Run at the command's
    # destination (the natives' `omnibar_sources.replayOpenCommands`), where
    # the window has a route for it. The web studio runs a program in its own
    # tab (`build.run-program`).
    for (label, action) in [(RunProgramLabel, aRunProgram),
                            (RunProgramInCurrentTabLabel,
                             aRunProgramInCurrentTab)]:
      data.ui.commandPalette.interpreter.commands[cstring(label)] = Command(
        name: cstring(label), kind: ActionCommand, action: action,
        shortcut: displayedChord(action))
  data.ui.commandPalette.interpreter.commandsPrepared = @[]
  for key, command in data.ui.commandPalette.interpreter.commands:
    data.ui.commandPalette.interpreter.commandsPrepared.add(
      fuzzysort.prepare(key))

proc collectFilesystemFilePaths(node: CodetracerFile, acc: var seq[cstring]) =
  ## Walk a loaded filesystem tree and collect the paths of leaf files.
  if node.isNil:
    return
  if node.children.len == 0:
    # Leaf node — a file (folders always have children, or are empty
    # roots).  Use the original path; skip synthetic group nodes whose
    # path is blank (e.g. the "source folders" root).
    let p = node.original.path
    if p.len > 0:
      acc.add(p)
  else:
    for child in node.children:
      collectFilesystemFilePaths(child, acc)

proc refreshCommandPaletteFileIndex*(data: Data) =
  if data.isNil or data.ui.isNil:
    return
  if data.ui.commandPalette.isNil or data.ui.commandPalette.interpreter.isNil:
    return

  data.ui.commandPalette.interpreter.files = JsAssoc[cstring, cstring]{}
  data.ui.commandPalette.interpreter.filesPrepared = @[]

  proc addPath(path: cstring) =
    if path.len == 0:
      return
    if data.ui.commandPalette.interpreter.files.hasKey(path):
      return
    data.ui.commandPalette.interpreter.files[path] = path
    data.ui.commandPalette.interpreter.filesPrepared.add(
      fuzzysort.prepare(path))

  # Primary source: the debugger's filename list (sent by the backend
  # via the `filenames` event).  Some DB-trace backends (e.g. the Noir
  # materialized path) do not emit that event, so also harvest the file
  # paths from the loaded filesystem tree — the same tree the Files
  # panel renders — so Ctrl+P file search works for those traces too.
  for path in data.services.debugger.paths:
    addPath(path)
  if not data.services.editor.isNil and not data.services.editor.filesystem.isNil:
    var fsPaths: seq[cstring] = @[]
    collectFilesystemFilePaths(data.services.editor.filesystem, fsPaths)
    for path in fsPaths:
      addPath(path)

proc refreshSearchServiceIndex*(data: Data) =
  ## Rebuild the OTHER fuzzy index — `services.search`, the one the `open` and
  ## `view` verbs read — from the current project.
  ##
  ## ## There are two indexes with the same field names, and only one was
  ## ## being maintained
  ##
  ## `CommandInterpreter` (`types.nim:413-420`) and `SearchService`
  ## (`types.nim:423-433`) both carry a `commandsPrepared`. The first is
  ## rebuilt correctly: the three procs above and `onSymbolsLoaded` each clear
  ## with `= @[]` and then re-add. The second was only ever APPENDED TO. Its
  ## four seqs — `pathsPrepared`, `commandsPrepared`, `functionsPrepared`,
  ## `functionsInSourcemapPrepared` — had no clear, no reset and no
  ## invalidator anywhere in the tree, and `data` itself is one module-level
  ## global that is never recreated. So they only ever grew, for the lifetime
  ## of the window.
  ##
  ## Three ways that went stale, all reachable without reloading:
  ##
  ## 1. **Opening another project.** `CODETRACER::no-trace` is the one door
  ##    used both for first launch and for opening a recent folder while
  ##    already running (`ui/web_entry_surface.nim:270-272` says so), and
  ##    `onNoTrace` ran these loops. Project B's files were APPENDED to project
  ##    A's, so `open <name>` kept offering files from a project the user had
  ##    left — and opening one of them opens a path that is no longer in the
  ##    workspace.
  ##
  ## 2. **A rescan within one project.** `onFilenamesLoaded` REPLACES
  ##    `services.debugger.paths` and refreshes the command-palette index, and
  ##    never touched this one. So after files were added or deleted on disk,
  ##    one of the two indexes was current and the other — the one `open`
  ##    actually reads (`renderer.nim:1220`) — still held the old list. Deleted
  ##    files stayed offerable; new files never appeared.
  ##
  ## 3. **Session switch.** `session_switch.nim` never referenced
  ##    `services.search` at all, and `SearchService` is not per-session, so a
  ##    switch simply inherited whatever the last project left behind.
  ##
  ## Clearing first is the whole fix, and it is deliberately one proc called
  ## from every producer rather than a clear added at each of them: the reason
  ## this drifted is that the rebuild lived inline in `onNoTrace` where the
  ## second and third producers could not see it.
  ##
  ## `functionsPrepared` is rebuilt with the rest even though nothing reads it
  ## today (`renderer.nim` reads `commandsPrepared`, `pathsPrepared` and
  ## `functionsInSourcemapPrepared`; `renderer.nim:1059` carries a
  ## `# TODO functionsPrepared ?`). Leaving one member of a set to go stale
  ## while its three siblings are refreshed is how the next reader concludes
  ## that staleness here is acceptable.
  if data.isNil or data.services.isNil or data.services.search.isNil:
    return

  data.services.search.pathsPrepared = @[]
  data.services.search.commandsPrepared = @[]
  data.services.search.functionsPrepared = @[]
  data.services.search.functionsInSourcemapPrepared = @[]

  if not data.services.debugger.isNil:
    for path in data.services.debugger.paths:
      data.services.search.pathsPrepared.add(fuzzysort.prepare(path))

  for name, source in data.services.search.pluginCommands:
    data.services.search.commandsPrepared.add(fuzzysort.prepare(name))

  if not data.services.debugger.isNil:
    for function in data.services.debugger.functions:
      var prepared = fuzzysort.prepare(function.signature)
      prepared.obj = function
      data.services.search.functionsPrepared.add(prepared)
      if function.inSourcemap:
        data.services.search.functionsInSourcemapPrepared.add(prepared)

proc followMouse(event: dom.Event) =
  # dont support ancient IE
  var ev = event
  if ev == nil:
    ev = dom.window.event
  # data.mouseCoords = (ev.pageX, ev.pageY)
  # dom.document.toJs.body.classList.remove(cstring"global-no-cursor")
  # if TELEMETRY_ENABLED:
  #   telemetryBackupIndex += 1
  #   if telemetryBackupIndex == 10:
  #   #  updateTelemetryLog()
  #    telemetryBackupIndex = 0

proc resolvedConfigToJsonNode(config: GoldenLayoutResolvedConfig): JsonNode =
  ## Bridge between the JS-side GoldenLayout config object and Nim's parsed
  ## ``JsonNode`` tree so the pure helpers in ``visual_replay_layout`` can
  ## operate on it.  Returns ``nil`` if the config is missing or unparsable.
  if config.isNil:
    return nil
  let raw = $cast[cstring](JSON.stringify(config))
  if raw.len == 0:
    return nil
  try:
    parseJson(raw)
  except CatchableError:
    nil

proc jsonNodeToResolvedConfig(node: JsonNode): GoldenLayoutResolvedConfig =
  ## Inverse of ``resolvedConfigToJsonNode`` — round-trips a Nim ``JsonNode``
  ## back into the JS object shape GoldenLayout expects.
  if node.isNil:
    return nil
  cast[GoldenLayoutResolvedConfig](JSON.parse(cstring($node)))

proc applyVisualReplayTabsToResolvedConfig*(data: Data) =
  ## Wire the additive walker into the trace-load path.  When the freshly
  ## loaded trace exposes visual-replay artefacts, the Video Player /
  ## Pixel History / Shader Debug tabs are inserted into the user's existing
  ## layout (either the pre-trace welcome layout already in
  ## ``data.ui.resolvedConfig`` or, when a layout is already live, the
  ## currently-rendered tree).  When the trace lacks artefacts but the
  ## previous trace had them mounted, the tabs are pruned again.
  ##
  ## Idempotent on repeat invocation — both ``addVisualReplayTabs`` and
  ## ``removeVisualReplayTabs`` are no-ops when there is nothing to do.
  let visualAvailable = not data.activeSession.isNil and
    data.activeSession.visualReplayAvailable
  let layoutLive = not data.ui.layout.isNil

  var sourceConfig =
    if layoutLive:
      try:
        data.ui.layout.saveLayout()
      except CatchableError:
        data.ui.resolvedConfig
    else:
      data.ui.resolvedConfig

  let layoutNode = resolvedConfigToJsonNode(sourceConfig)
  if layoutNode.isNil:
    return

  let updated =
    if visualAvailable:
      addVisualReplayTabs(layoutNode)
    else:
      removeVisualReplayTabs(layoutNode)

  let newConfig = jsonNodeToResolvedConfig(updated)
  if newConfig.isNil:
    return
  data.ui.resolvedConfig = newConfig

  # A LIVE LAYOUT WAS READ WITH `saveLayout()`, so `newConfig` is RESOLVED, and
  # `loadLayout` takes an unresolved config: handed straight over, GoldenLayout
  # throws `value.trimStart is not a function` on the first size it parses and
  # the panes are never built. `restoreSavedLayout` converts first (its header
  # has the whole story). This path runs whenever the trace finishes loading
  # after the layout is up, which a slow replay start makes the usual order.
  if layoutLive:
    data.restoreSavedLayout(newConfig, "the layout with the Visual Replay tabs")

proc applyVisualReplayTabsNow() =
  applyVisualReplayTabsToResolvedConfig(data)

# THE LIVE-LAYOUT ORDER, ON DEMAND: `layout/visual_replay_tabs_on_a_live_layout`
# re-places the Visual Replay tabs after the panes are up, which is the order a
# slow replay start produces and the one a fast one never reaches.
{.emit: """
window.__ctApplyVisualReplayTabs = function() {
  `applyVisualReplayTabsNow`();
};
""".}

proc callInitLayoutUnchecked(config: GoldenLayoutResolvedConfig) =
  # Before the layout: its first stacks hand their headers to it.
  installTabFit()
  initLayout(config)
  installPointerStamp()
  installKeepInWindow()

proc tryInitLayout*(data: Data) =
  ## Mount the GoldenLayout tree once both the page and the init event are in.
  ##
  ## `initLayout` reaches into GoldenLayout, which throws *native* JavaScript
  ## `Error`s that Nim's `except` does not catch — so a single bad saved layout
  ## aborted this proc half-way and `redrawAll()` below never ran, leaving a
  ## blank window with nothing in the log.  The guard therefore has to be
  ## written in raw JS, the same way `ui/session_switch.nim` does it.
  if data.ui.pageLoaded and data.ui.initEventReceived:
    if data.ui.layout.isNil:
      var ok = false
      {.emit: """
        try {
          `callInitLayoutUnchecked`(`data`.ui.resolvedConfig);
          `ok` = true;
        } catch (e) {
          console.error("ui_js: initLayout failed: " +
            (e && e.message ? e.message : String(e)));
        }
      """.}
      if not ok:
        cerror "ui_js: layout initialisation failed; see the console"
        # A blank window with only a console line is exactly the class of
        # silent failure this pass is removing.  The notification host is
        # rendered outside the GoldenLayout tree, so it survives this.
        try:
          data.viewsApi.errorMessage(cstring(
            "The saved panel layout could not be restored. " &
            "Reset it from the View menu if the window stays empty."))
        except:
          cerror "ui_js: could not report the layout failure: " &
            getCurrentExceptionMsg()
    if not data.backgroundPreparingSession:
      redrawAll()
    else:
      panel_host.refreshPanelSessions()

    # DeepReview-GUI.md §7, "Transition into a Review", step 2: "The first
    # modified file opens in the editor with unified diff view."
    #
    # It happens here rather than in `onStartDeepReview` because opening a tab
    # needs a mounted GoldenLayout, and `CODETRACER::start-deepreview` can
    # arrive before the document finishes loading — in which case the tree is
    # only built on the later `onReady` pass through this proc.
    # `startDeepReviewNavigation` is a one-shot, so a review opens its first
    # file exactly once however many times the layout is initialised.
    if data.deepReviewActive and not data.ui.layout.isNil:
      vcs.startDeepReviewNavigation(data)

# In both these `on` functions, we must communicate them to the ui

# We receive a DAP "Response" from the index process
proc onDapReceiveResponse*(sender: JsObject, raw: JsObject) =
  # M49 — settle the `asyncSendCtRequest` continuation waiting on this
  # request's `seq` first. This is what makes `BackendService.send`
  # resolve with the response the backend actually sent; before it, the
  # future was resolved with an empty object at send time and every
  # ViewModel that read a body got `{}`.
  #
  # It runs *before* the `receiveResponse` fan-out and outside its
  # try/except on purpose: the fan-out is keyed on
  # `commandToCtResponseEventKind`, which raises for any command with
  # no `*Response` CtEventKind — `ct/event-load` among them — and that
  # must not swallow the continuation for a command the fan-out has no
  # mapping for. The two paths are independent: legacy subscribers keep
  # receiving exactly what they received before.
  #
  # WHICH commands can still land in the `except` below is no longer a
  # question anyone has to answer by reading the table. It is pinned, by
  # name and with a reason each, as `RESPONSE_RESIDUE_KNOWN_GAPS` in
  # `ci/test/dap-command-sync.py`; anything not on that list and not in
  # `RESPONSE_RESIDUE_NO_RESPONSE` reddens the guard. Issue #690 —
  # `ct/load-request-spans-since` logging here on every Request-Panel
  # poll — was reachable because this was the one command table nothing
  # reconciled.
  #
  # The continuation is settled on the `DapApi` that *sent* the request,
  # which is not necessarily `data.dapApi`. Every replay session owns its
  # own `DapApi` with its own `seq` counter, while `data.dapApi` forwards
  # to whichever session is on screen; a user with a second tab open
  # would otherwise leave the first tab's continuations unclaimed until
  # their liveness timeout, and — since the counters both start at zero —
  # risk handing a response to an identically numbered request in the
  # wrong session. The main process already tags every response with the
  # session that issued it (`ipc_subsystems/dap.nim::resolveSessionId`),
  # so the owner is known without any new wire field. `dapApiForFrame` is the
  # lookup events are routed by too. A response for a tab that has since been
  # closed still falls back to the tab on screen, as it did before that
  # lookup was shared.
  var responseDap = dapApiForFrame(data, raw)
  if responseDap.isNil:
    responseDap = data.dapApi
  #
  # `deliverDapResponse` also stamps a TRACKED answer (`ct/load-locals`) with
  # the identity of the request it answers before the fan-out, so a
  # subscriber can match it to that request rather than to an order.
  deliverDapResponse(data.dapApi, responseDap, raw)

# We receive a DAP "Event" from the index process
proc onDapReceiveEvent*(sender: JsObject, raw: JsObject) =
  # Routed to the session the main process tagged the event with, not to the
  # tab on screen: see `event_helpers.deliverDapEvent`.
  deliverDapEvent(data, raw)

proc onReady(event: dom.Event) =
  # First of all, before anything is drawn: from here on a click on a
  # `javascript:` link anywhere in the document is cancelled.
  installScriptLinkGuard()
  if cast[cstring](cast[js](dom.document).readyState) == cstring"complete":
    data.ui.pageLoaded = true
    data.tryInitLayout()
    cast[js](dom.document).onmousemove = followMouse

    # Track whether focus was triggered by mouse or keyboard so that CSS can
    # suppress the focus ring on click even for text inputs (which always match
    # :focus-visible in Chromium). Sets data-focus-mode="mouse" on <html> on any
    # mousedown, and "keyboard" when Tab is pressed.
    {.emit: """
      document.documentElement.addEventListener('mousedown', function() {
        document.documentElement.setAttribute('data-focus-mode', 'mouse');
      }, true);
      document.documentElement.addEventListener('keydown', function(e) {
        if (e.key === 'Tab') {
          document.documentElement.setAttribute('data-focus-mode', 'keyboard');
        }
      }, true);
    """.}

    # A scrollbar shows its hover colour while its pane is scrolled by the
    # wheel, trackpad or keyboard, not only while its thumb is dragged
    # (Nikolay, 2026-12-15).  Chromium has no state for that, so the pane that
    # scrolled gets `ct-scrolling` until HOLD_MS after its last step; the
    # stylesheets light the thumb under that class.  A scroll counts as the
    # user's when it comes within INPUT_MS of a wheel turn or a key press, or
    # continues one already lit (smooth and momentum scrolling); the app's own
    # scrolls (following the current step) leave the bar alone.  The code
    # editor draws its scrolling and fires no DOM `scroll`, so a wheel it takes
    # lights it directly.  A list pane's scrubber track is a separate element
    # (`list_scrubber_dom`): it is listed in the pane's `ctScrollMirrors` and
    # lit along with it.  One passive listener each, a class flip only when
    # the state changes, and one timer per scrolling pane.
    {.emit: """
      (function () {
        var HOLD_MS = 600, INPUT_MS = 250, lastInput = -1e9;
        function setLit(el, on) {
          el.classList.toggle('ct-scrolling', on);
          var mirrors = el.ctScrollMirrors;
          if (mirrors) for (var i = 0; i < mirrors.length; i++)
            mirrors[i].classList.toggle('ct-scrolling', on);
        }
        function mark(el) {
          el.ctScrollAt = performance.now();
          if (el.ctScrollTimer) return;
          setLit(el, true);
          var tick = function () {
            var left = HOLD_MS - (performance.now() - el.ctScrollAt);
            if (left > 0) { el.ctScrollTimer = setTimeout(tick, left); return; }
            el.ctScrollTimer = 0;
            setLit(el, false);
          };
          el.ctScrollTimer = setTimeout(tick, HOLD_MS);
        }
        document.addEventListener('wheel', function () {
          lastInput = performance.now();
        }, { capture: true, passive: true });
        // After the editor's own handler: only an editor that took the wheel
        // (and so cancelled it) lights; one that passed it on to the page
        // around it, as a section of a diff document does, does not.
        document.addEventListener('wheel', function (e) {
          if (!e.defaultPrevented) return;
          var t = e.target;
          var ed = t && t.closest ? t.closest('.ct-shared-editor') : null;
          if (ed) mark(ed);
        }, { passive: true });
        document.addEventListener('keydown', function () {
          lastInput = performance.now();
        }, { capture: true, passive: true });
        document.addEventListener('scroll', function (e) {
          var el = e.target === document ? document.scrollingElement : e.target;
          if (!el || !el.classList) return;
          if (el.ctScrollTimer || performance.now() - lastInput < INPUT_MS) mark(el);
        }, { capture: true, passive: true });
      })();
    """.}
    # Every pane's scrollbar drawn as the code editor's (D-59).
    startPanelScrollbars()

    # jqueryFind("body").toJs.on(cstring"click", onGlobalClick)

    discard windowsetInterval(proc =
      if not data.services.editor.active.isNil:
        if data.services.editor.changeLine:
          gotoLine(data.services.editor.currentLine, change=true)

        if data.lowAsm() and scrollAssembly != -1:
          let index = scrollAssembly
          scrollAssembly = -1
          jq(".low-level").toJs.scrollTop = cast[int](jqall(".assembly-offset")[index].toJs.offsetTop) - 300, 500)


proc onInit*(
    sender: js,
    response: jsobject(
      time=BiggestInt,
      config=Config,
      layout=js,
      home=cstring,
      startOptions=StartOptions,
      bypass=bool,
      helpers=Helpers)) =
  if data.backgroundPreparingSession:
    # Background same-workspace sub-tab init: build this session's components
    # with its recording's layout (`session_switch.backgroundSubTabLayout`)
    # and leave global window chrome/theme/shortcuts completely undisturbed.
    data.startOptions = response.startOptions
    data.startOptions.welcomeScreen = false
    data.startOptions.loading = false
    data.homedir = response.home
    data.config = response.config
    data.ui.editorAreaPercent =
      max(0, unclaimedTopLevelPercent(response.layout))
    data.ui.resolvedConfig = data.activeSession.backgroundSubTabLayout(
      cast[GoldenLayoutResolvedConfig](response.layout))
    data.config.flow.realFlowUI = loadFlowUI(data.config.flow.ui)
    data.services.flow.enabledFlow = response.config.flow.enabled
    renderer.helpers = response.helpers
    data.createUIComponents()
    return

  data.startOptions = response.startOptions
  data.homedir = response.home
  data.config = response.config
  bootstrapCollabJoinFromLocation()
  discard collab_bridge.ensureCollabClientInstalled()
  let preserveLiveLayout =
    response.bypass and not data.ui.layout.isNil and
    data.lastRestartKind in {RestartSubsystem, RestartRerecord}
  if response.bypass:
    # Keep the live GoldenLayout & open editors intact across subsystem
    # restarts and Ctrl+R re-recordings so the center editor never unmounts or
    # flashes missing while the new trace loads (nor drops editModeHiddenPanels
    # / layoutBeforeAuxiliaryClose or resets the status bar to blank).
    if not preserveLiveLayout:
      renderer.resetLayoutState(data)

  # THE EDITOR'S DECLARED SHARE, read before GoldenLayout renormalises the
  # layout — `onNoTrace`'s line, which this trace-launch path lacked. Without
  # it the editor the first stop opens (`utils.openNewLayoutContainer`) took
  # GoldenLayout's `addChild` third of the row, measured 17.8 / 33.3 / 48.9 at
  # 1920 px where the debug-mode default declares 20 / 25 / 55 — the shares
  # the terminal and the native window open with. A saved layout that already
  # fills its row reads 0 and is left alone.
  if not preserveLiveLayout:
    data.ui.editorAreaPercent =
      max(0, unclaimedTopLevelPercent(response.layout))
    data.ui.resolvedConfig = cast[GoldenLayoutResolvedConfig](response.layout)
  data.config.flow.realFlowUI = loadFlowUI(data.config.flow.ui)
  data.services.flow.enabledFlow = response.config.flow.enabled

  renderer.helpers = response.helpers

  # TELEMETRY_ENABLED = false

  # SILENT_LOG = not data.config.debug

  if not preserveLiveLayout:
    data.createUIComponents()

  loadTheme(data.config.theme)

  configureShortcuts()
  collab_bridge.maybeAutoJoinFromStartOptions(data)

  if not response.bypass:
    if not data.backgroundPreparingSession:
      redrawAll()
    else:
      panel_host.refreshPanelSessions()

import
  communication, middleware, dap

when defined(js):
  proc recordVmBackendRequest(command: cstring; args: JsObject) {.importjs: """
    (function(command, args) {
      window.__CODETRACER_TEST__ = window.__CODETRACER_TEST__ || {};
      const requests = window.__CODETRACER_TEST__.vmBackendRequests || [];
      requests.push({ command, args: JSON.parse(JSON.stringify(args || {})) });
      window.__CODETRACER_TEST__.vmBackendRequests = requests;
    })(#, #);
  """.}

const middlewareLoggingEnabled = true # TODO: maybe overridable dynamically

# === LocalToViewTransport

# for now sending through mediator.emit => for each subscriber, subscriber.emit directly
# as there are many subscribers
# IMPORTANT:
# internalRawReceive for it is called by the LocalViewToMiddlewareTransport when
# a local view emits

# === end of LocalToViewsTransport

# ===========================================================================
# Each tab's session, and the window's bridges to the tab on screen
# ===========================================================================
#
# A window tab is an independent session (`GUI/Multi-Window-Tab-Management.md`
# §Tab Behavior rule 1) and owns its ViewModels (`ui/session_viewmodels.nim`;
# `Refactoring-Plans/Shared-DOM-Front-Ends.md` D7: "created by
# `initializePanelViewModels`, once per session"). Three procs set that up:
#
# * `configureWindowMiddleware` — once per window: what observes every
#   tab's traffic (request tracking) and the panel host's rule for which
#   tab a pane belongs to;
# * `configureSessionMiddleware` — once per TAB, when its session first gets
#   a trace (`onTraceLoaded`), an edit session (`onNoTrace`) or a dataset
#   review (`onStartDeepReview`): its
#   middleware over its own `DapApi` and views mediator, its
#   `SessionViewModel`, and the subscriptions that keep that ViewModel set
#   current whether or not the tab is on screen;
# * `bindWindowToSession` — on every change of the tab on screen
#   (`session_switch.switchSession`, and a session configured while shown):
#   the window-level pane bridges — the toolbar, the footer panes, the
#   module-level `init*VMFromSession` slots the legacy pane code reads — now
#   name that tab's ViewModels.
#
# Until this split, `configureMiddleware` ran once per window
# (`middlewareConfigured`) and built ONE `SessionViewModel` over the DAP API
# of whichever tab was active first; every later tab's panes rendered it
# (codetracer-pm issue `2026-10-21-a-second-replay-tab-shows-the-first-tabs-data-because-the-window-builds-one-session-viewmodel.md`).

var windowMiddlewareConfigured = false
var sessionsConfigured = 0
  ## How many tabs' sessions `configureSessionMiddleware` has set up.

template initPanelVM(label: string; body: untyped) =
  try:
    cdebug "[PIPELINE] configureSessionMiddleware: calling " & label
    body
  except CatchableError as e:
    # Stays at ERROR: this is a real failure, not progress.  A panel
    # VM that threw during construction leaves its panel wired to a
    # stub (or to nothing), and every later symptom — an empty
    # calltrace, a state panel that never fills — is downstream of
    # this line.  It must stay at ERROR even though the surrounding
    # `[PIPELINE]` progress traces were demoted to DEBUG.
    cerror "[PIPELINE] configureSessionMiddleware: " & label & " failed: " & e.msg

proc originChainVMForRequest(requestId: cstring): OriginChainVM =
  ## The OriginChainVM of the tab whose `DapApi` sent `requestId`
  ## (`dap.ctRequestId` names each request by its session), or nil.
  let vm = sessionVMOf(
    data.sessionWithDapSessionId(ctRequestSessionId(requestId)))
  if vm.isNil: nil else: vm.originChainVM

proc configureWindowMiddleware() =
  ## What the window sets up once, for every tab it will hold.
  if windowMiddlewareConfigured:
    return
  windowMiddlewareConfigured = true

  # A PANE SHOWS THE SESSION OF THE TAB WHOSE CONTAINER HOLDS IT. Every
  # tab's DOM is in one document (`ui/session_switch.nim` hides and shows
  # `session-container-<n>`), so the panel host asks each host's container
  # rather than rendering every host over one window-global session. A host
  # outside every container (the auto-hide overlay) shows the tab on screen.
  initPanelVM("setPanelSessionResolver"):
    panel_host.setPanelSessionResolver(
      proc(host: isonim_dom.Element): SessionViewModel =
        data.sessionVMOfTab(tabOfPaneHost(host)))

  # EVERY `ct/originChain` IS NAMED BY THE TRANSPORT as it is sent —
  # the VM's own (`OriginChainVM.onShowOrigin`) and the legacy menus'
  # (`ui/value.nim`, `ui/key_router.nim`, `ui/flow.nim`), which emit it
  # on the mediator and never touch the VM — so only the answer to the
  # LATEST request, not cancelled since, is applied
  # (`OriginChainVM.applyChainAnswer`). The tracking is the transport's,
  # one for every tab; each request is noted on the OriginChainVM of the
  # tab that sent it. The companion `ct/updated-origin-chain` event carries
  # no identity and the same body as the response, so the chain is taken
  # from the response alone (`configureSessionMiddleware`).
  initPanelVM("trackOriginChainRequests"):
    trackCtRequests(CtOriginChain,
      onSent = proc(requestId: cstring) =
        if not headlessOriginQueryInFlight:
          let ocvm = originChainVMForRequest(requestId)
          if not ocvm.isNil:
            ocvm.noteChainRequestSent($requestId),
      onAnswered = proc(requestId: cstring) = discard)

proc findSessionIndex(data: Data; target: ReplaySession): int =
  if data.isNil or target.isNil:
    return -1
  for i, s in data.sessions:
    if s == target:
      return i
  -1

proc calmSubTabPanelsReady(session: ReplaySession): bool =
  ## True once the background-prepared trace sub-tab has its initial stop
  ## and initial debugger panel data (locals, flow, calltrace) ready to swap
  ## in cleanly without empty-panel flicker.
  let vms = viewModelsOf(session)
  if vms.isNil or vms.vm.isNil:
    return true
  if not vms.vm.calltraceVM.isNil and vms.vm.calltraceVM.isLoading.val:
    return false
  if not vms.debuggerSession.isNil and not vms.debuggerSession.stops.isNil:
    if not vms.debuggerSession.stops.paneSettled(spLocals):
      return false
    if not vms.debuggerSession.stops.paneSettled(spFlow):
      return false
  true

proc activateCalmSubTab(target: ReplaySession) =
  ## Atomically promote a finished same-workspace trace sub-tab from
  ## `loading` to `ready` and swap it in cleanly if the user is still in
  ## that workspace tab.
  if target.isNil or not target.calmSubTabLoad:
    return
  let idx = findSessionIndex(data, target)
  if idx < 0:
    target.calmSubTabLoad = false
    return
  target.subTabState = cstring"ready"
  target.subTabError = cstring""
  target.calmSubTabLoad = false
  target.calmSubTabReadyScheduled = false
  promoteBackgroundSessionContainer(idx)

  # Only auto-switch when the user is still viewing the same workspace tab
  # (either its root or another sibling sub-tab). If they navigated to a
  # completely different workspace tab, leave them undisturbed — the sub-tab
  # pill cleanly flips to `ready` so they can click it anytime.
  let cur = data.activeSession
  let curRootId =
    if cur.isNil: -1
    elif cur.parentSessionId >= 0: cur.parentSessionId
    else: int(cur.id)
  let sameWorkspace = (target.parentSessionId < 0) or (curRootId == target.parentSessionId)

  if sameWorkspace:
    switchSession(data, idx)
    if not target.trace.isNil:
      CURRENT_LANG = target.trace.lang
      dom.document.title = cstring(
        sessionDocumentTitle($baseName(target.trace.program), displayedProductName()))
      data.refreshCommandPaletteMenuIndex()
      if not data.ui.menu.isNil:
        data.ui.menu.requestMenuRender()
    if not target.pendingCalmMoveState.isNil:
      let pendingMove = target.pendingCalmMoveState
      target.pendingCalmMoveState = nil
      if not target.services.isNil and not target.services.editor.isNil and
         not target.services.editor.onCompleteMove.isNil:
        discard target.services.editor.onCompleteMove(target.services.editor, pendingMove)
    if not target.viewsApi.isNil:
      target.viewsApi.emit(InternalLastCompleteMove, EmptyArg())
  else:
    requestSessionTabsRender(data)

proc scheduleCalmSubTabActivation(target: ReplaySession) =
  ## Wait briefly after the first `CtCompleteMove` for initial debugger panel
  ## loads (Call Trace, Variables, Flow) to settle, bounded so a trace with
  ## sparse data never stalls in loading state.
  if target.isNil or not target.calmSubTabLoad or target.calmSubTabReadyScheduled:
    return
  target.calmSubTabReadyScheduled = true
  var attempts = 0
  proc checkReady() =
    if not target.calmSubTabLoad or findSessionIndex(data, target) < 0:
      return
    inc attempts
    if calmSubTabPanelsReady(target) or attempts >= 30:
      activateCalmSubTab(target)
    else:
      discard windowSetTimeout(checkReady, 40)
  discard windowSetTimeout(checkReady, 40)

proc bindWindowToSession(session: ReplaySession) =
  ## Point every window-level pane bridge at `session`'s ViewModels:
  ## `session` is the tab now on screen. Rule 2 of §Tab Behavior —
  ## "clicking a tab switches all panels to that session's data".
  ##
  ## What is bound here is what the WINDOW has one of: the toolbar, the
  ## process tree, the footer panes outside every tab (Build, Problems,
  ## Search, Requests), the panes' key handlers (`panel_host.panelSession`),
  ## and the module-level ViewModel slot each legacy pane module keeps for
  ## its component's handlers. The panes inside a tab's own container are
  ## not rebuilt by a switch: the panel host renders each over its own tab's
  ## session (`configureWindowMiddleware`), and the modules that mount their
  ## own panes compare the ViewModel recorded on the host with the one they
  ## now hold, so a tab whose panes already show its session keeps them.
  if session.isNil:
    return
  # The panes whose ViewModels each tab keeps outside its session layer —
  # Test Results and Constraints, created on first use — whether or not the
  # tab has a session yet (a "+" tab's welcome screen has none).
  initPanelVM("bindTestResultsVM"):
    test_results.bindTestResultsVM(testResultsVMOf(session))
  initPanelVM("bindConstraintsVM"):
    constraints.bindConstraintsVM(constraintsVMOf(session))
  initPanelVM("bindCiPanelVM"):
    ci_panel.bindCiPanelVM(ciPanelVMOf(session))
  let vm = sessionVMOf(session)
  if vm.isNil:
    # A tab with no session yet — a "+" tab's welcome screen. It has no
    # replay panes to bind; the bridges keep the tab they last named until
    # this tab's session exists and binds them (`configureSessionMiddleware`).
    initPanelVM("setPanelSession"):
      panel_host.setPanelSession(nil)
    return
  initPanelVM("initStateVMFromSession"):
    state.initStateVMFromSession(vm.stateVM, vm.originChainVM)
  # The stepping toolbar only for a session with a replay to step (a dataset
  # review has none until it opens a recording; `configureSessionMiddleware`).
  let vms = viewModelsOf(session)
  if not vms.isNil and vms.debuggerSurface:
    initPanelVM("bindDebugToolbar"):
      debug_toolbar.bindDebugToolbar(vm.debugControlsVM)
  initPanelVM("setPanelSession"):
    panel_host.setPanelSession(vm)
  initPanelVM("initEventLogVMFromSession"):
    event_log.initEventLogVMFromSession(vm.eventLogVM)
  initPanelVM("initEditorVMFromSession"):
    editor.initEditorVMFromSession(vm.editorVM)
    # The editor's surface reads the session's values and flow, as the
    # terminal's and GPUI's do (`editor_points.webEditorSurface`).
    editor_points.setEditorSessionVMs(vm.editorVM, vm.stateVM, vm.flowVM,
      vm.scratchpadVM)
    # Inline flow in every editor draws the session's flow window.
    editor.watchSessionFlowWindows(data)
  initPanelVM("initTimelineVMFromSession"):
    trace.initTimelineVMFromSession(vm.timelineVM)
  initPanelVM("initTerminalOutputVMFromSession"):
    terminal_output.initTerminalOutputVMFromSession(vm.terminalOutputVM)
  initPanelVM("initBuildVMFromSession"):
    build.initBuildVMFromSession(vm.buildVM)
  initPanelVM("initErrorsVMFromSession"):
    errors.initErrorsVMFromSession(vm.errorsVM)
  initPanelVM("initSearchResultsVMFromSession"):
    search_results.initSearchResultsVMFromSession(vm.searchResultsVM)
  initPanelVM("initNoSourceVMFromSession"):
    no_source.initNoSourceVMFromSession(vm.noSourceVM)
  initPanelVM("initStepListVMFromSession"):
    step_list.initStepListVMFromSession(vm.stepListVM)
  initPanelVM("initReplVMFromSession"):
    repl.initReplVMFromSession(vm.replVM)
  initPanelVM("initRequestPanelVMFromSession"):
    request_panel.initRequestPanelVMFromSession(vm.requestPanelVM)
  initPanelVM("initTraceLogVMFromSession"):
    trace_log.initTraceLogVMFromSession(vm.traceLogVM)
  initPanelVM("initScratchpadVMFromSession"):
    scratchpad.initScratchpadVMFromSession(vm.scratchpadVM)
  initPanelVM("initFilesystemVMFromSession"):
    filesystem.initFilesystemVMFromSession(vm.fileTreeVM)
  initPanelVM("initCommandPaletteVMFromSession"):
    command.initCommandPaletteVMFromSession(vm.commandPaletteVM)
  initPanelVM("initFrameViewerVMWithStore"):
    frame_viewer.initFrameViewerVMWithStore(vm.store)
  initPanelVM("initPixelHistoryVMWithStore"):
    pixel_history.initPixelHistoryVMWithStore(vm.store)
  initPanelVM("initCellHistoryVMWithStore"):
    cell_history.initCellHistoryVMWithStore(vm.store)
  initPanelVM("initShaderDebugVMWithStore"):
    shader_debug.initShaderDebugVMWithStore(vm.store)
  initPanelVM("initVideoPlayerVMWithStore"):
    video_player.initVideoPlayerVMWithStore(vm.store)
  initPanelVM("initAgentActivityVMWithStore"):
    agent_activity.initAgentActivityVMWithStore(vm.store)
  initPanelVM("initAgentWorkspaceVMWithStore"):
    agent_workspace.initAgentWorkspaceVMWithStore(vm.store)
  when not defined(ctWeb):
    initPanelVM("installAgenticWorktreeTestHooks"):
      agentic_worktree_test_hooks.installAgenticWorktreeTestHooks(vm.store)
    # After the test hooks, which install the launcher with their external
    # action when a test runs: the product path then reuses it.
    initPanelVM("installUserWorktreePath"):
      agentic_session_launcher.installUserWorktreePath(vm.store)

# Every tab switch binds the window to the tab it shows.
session_switch.setSessionBindProc(bindWindowToSession)

proc pageBackendFor(dapRef: DapApi): BackendService =
  ## The `BackendService` over a tab's own `DapApi`: what a page-owned
  ## session drives, and what a mirror's page-side panes navigate through.
  newDapBackendService(dapRef,
    onSend = proc(command: cstring; argsJs: JsObject) =
      when defined(js):
        if data.startOptions.inTest:
          recordVmBackendRequest(command, argsJs))

proc wireSessionViewModelHooks(vms: SessionViewModels; dapRef: DapApi) =
  ## Install the page's hooks on the session's current ViewModels
  ## (`vms.vm`): the process switch bridges and the build runner. Run once
  ## per ViewModel set, so again when a tab's set is replaced
  ## (`adoptServerSession`).
  let sessionVM = vms.vm
  if sessionVM.isNil:
    return
  when defined(ctWasmPanes):
    # The tab's WebAssembly panes run over this tab's own connection to the
    # engine (`web_core/renderer_transport.nim`), one core per tab.
    installWasmPaneTransport(dapRef, toJs(sessionVM))
  # The process tree's click handler rotates the ViewModel's active
  # recording; this bridge is what makes that rotation visible in
  # the backend. Requests are routed to a recording purely by the
  # composed `threadId` they carry
  # (`dap_server.rs::handle_request_via_session`), so switching
  # process means re-pointing that id and then moving the cursor
  # into the new recording so the editor and State Pane follow.
  initPanelVM("installSwitchProcessBridge"):
    sessionVM.onSwitchProcessProc = proc(recordingId: string) =
      let entryOpt = sessionVM.entryForRecording(recordingId)
      if entryOpt.isNone:
        cerror "switch process: unknown recording " & recordingId
        return
      let threadId = entryOpt.get.routingThreadId()
      if threadId == 0:
        cerror "switch process: recording " & recordingId &
          " advertises no thread id; leaving routing unchanged"
        return
      # This session's requests only: each tab routes to its own recording.
      dapRef.setRoutingThreadId(threadId)
      # Clear stale per-process locals/calltrace immediately in both the page
      # store and the WASM pane core, and reload the Event Log for the newly
      # selected recording.
      if not sessionVM.store.isNil:
        sessionVM.store.locals.locals.val = @[]
        sessionVM.store.locals.watches.val = @[]
        sessionVM.store.calltrace.lines.val = @[]
        sessionVM.store.calltrace.heldQuery = ""
        sessionVM.store.supersedeCalltraceRequests()
      if not sessionVM.eventLogVM.isNil:
        sessionVM.eventLogVM.resetLog()
      panel_host.notifyProcessSwitched(sessionVM)
      # Process-tree clicks move the newly selected recording to its entry
      # point; correlation-chip jumps immediately issue `ct/goto-ticks` so
      # they set `skipRunToEntryOnSwitch` to avoid a redundant `run-to-entry`.
      if not sessionVM.skipRunToEntryOnSwitch:
        dapRef.sendCtRequest(CtRunToEntry, JsObject{})

  # Spec §14.8 — the State Pane's "Switch process" right-click
  # entry. Offered only while a cross-process correlation is
  # active: the targets are the sibling recordings the open origin
  # chain reaches, minus the one already being viewed.
  initPanelVM("installSwitchProcessMenuBridges"):
    let svm = sessionVM.stateVM
    if not svm.isNil:
      svm.crossProcessSwitchTargets = proc(): seq[ProcessSwitchTarget] =
        result = @[]
        let activeId = sessionVM.activeProcessRecordingId.val
        var seen: seq[string] = @[]
        for span in sessionVM.crossProcessSpans.val:
          if span.recordingId.len == 0 or span.recordingId == activeId:
            continue
          if span.recordingId in seen:
            continue
          seen.add(span.recordingId)
          result.add(ProcessSwitchTarget(
            recordingId: span.recordingId, role: span.role))
      svm.onSwitchProcessProc = proc(recordingId: string) =
        sessionVM.onSwitchProcess(recordingId)

  initPanelVM("installEventLogSwitchProcessBridge"):
    # §5.3 — an Event Log boundary chip whose counterpart lives in
    # a sibling recording rotates the session, exactly as clicking
    # that recording in the process tree would.
    if not sessionVM.eventLogVM.isNil:
      sessionVM.eventLogVM.onSwitchProcessProc = proc(recordingId: string) =
        sessionVM.onSwitchProcess(recordingId, runToEntry = false)
    if not sessionVM.sequenceDiagramVM.isNil:
      sessionVM.sequenceDiagramVM.onSwitchProcessProc = proc(recordingId: string) =
        sessionVM.onSwitchProcess(recordingId, runToEntry = false)

  initPanelVM("installBuildRunner"):
    if not sessionVM.buildVM.isNil:
      when defined(ctWeb):
        sessionVM.buildVM.runBuild = proc() = data.update(build=true)
      else:
        # THE DESKTOP'S BUILD RUNNER (`index/build_runner`, Build-Output-
        # Pane.md §4.2): Run builds the SHOWN build's command again (§3.13),
        # in the project folder; ■ Stop stops what the runner runs.
        let vm = sessionVM.buildVM
        vm.runBuild = proc() =
          # Edit-Mode-Toolbar.md EMT-D34: a session with no project folder
          # (New File) has nothing to build, and says so BEFORE anything is
          # saved — saving first would put the untitled buffer's Save dialog
          # in front of a build that cannot run (#837).
          if not build.desktopBuildTaskHost().hasProjectFolder:
            build.sayDesktopBuild(NoProjectFolderBuildText,
                                  build.desktopBuildsRequested)
            return
          # Edit-Mode-Toolbar.md EMT-D30 (2026-10-29): Run build writes the
          # modified editors first, as the toolbar's Build and Run do
          # (EMT-D17) — a build compiles the files on disk.
          data.saveFiles()
          let before = build.desktopBuildsRequested
          let shown = build_vm.shownSnapshot(vm)
          let why =
            if shown.command.len == 0: build.runDesktopBuildLine(":build")
            # D-71: Rerun runs the same TASK again (its matcher and folder
            # with it), so the task picker keeps its name.
            elif shown.task.len > 0:
              build.runDesktopBuildLine(":build: " & shown.task)
            else: build.startDesktopBuild(shown.command,
                    (if data.startOptions.folder.isNil: ""
                     else: $data.startOptions.folder), "", "")
          build.sayDesktopBuild(why, before)
        vm.cancelBuildProc = proc() = discard build.stopDesktopBuild()
        # D-71: the verdict bar's task picker is the `Ctrl+Shift+B` list.
        vm.pickTask = proc() =
          let why = build.desktopBuildTaskHost().openPicker()
          if why.len > 0:
            build.sayDesktopBuild(why, build.desktopBuildsRequested)

proc buildSessionViewModels(session: ReplaySession; vms: SessionViewModels;
                            realBackend: BackendService; asMirror: bool) =
  ## Build `session`'s `SessionViewModel` into `vms.vm`: a mirror of the
  ## `ct host` server's session for this tab (`asMirror`), or a page-owned
  ## `DebuggerSession` over `realBackend`. Shared by the first wiring
  ## (`configureSessionMiddleware`) and by a tab that turns into a replay
  ## under `ct host` after it began as an edit session or a dataset review
  ## (`adoptServerSession`).
  let dapRef = session.dapApi
  # THE TOOLBAR'S ACTIONS ON THIS HOST, handed to the session before it
  # builds `DebugControlsVM` with them: steps through the DAP mediator of
  # the tab on screen (`debug_toolbar.toolbarApiFor`) with the status bar's
  # operation status, the replay server's restart, Stop, and test runs in a
  # new window. The toolbar only ever shows the tab on screen's
  # `DebugControlsVM` (`bindWindowToSession`), so that tab is this session
  # whenever these routes run. A mirror takes them too: under `ct host` the
  # page still drives the replay, and the server's session follows the
  # moves it makes.
  var sessionVM: SessionViewModel
  if asMirror:
    # SERVER-MANAGED (`ct host`): the server owns this tab's session and
    # the page mirrors it over its socket — EVERY replay tab, the first and
    # each "+" tab alike: the server holds one session per replay tab of the
    # page (Shared-DOM-Front-Ends D2), and this tab's travels on its own
    # event, named by its tab id (`sessionSyncEventFor`), pinned by the
    # server to this tab's session. The mirror's ViewModels are the ones the
    # panels read; the panes' measured viewports and the call trace's
    # actions run on the server's session, the other panels' actions on the
    # page (`createHostedPageMirror`). Its locals are the server's, so the
    # page's own decoders stand down (`claimLocalsLoading`). A tab with no
    # replay engine (a dataset review, an edit session) has no server
    # session to mirror and keeps its session in the page until it opens a
    # recording (`adoptServerSession`).
    let syncEvent = sessionSyncEventFor(dapRef.sessionId)
    let channel = newSocketSyncChannel(pageSocket, syncEvent)
    let socket = pageSocket
    vms.mirror = createHostedPageMirror(channel,
      debugCommandsFor = proc(s: SessionViewModel): DebugCommands =
        desktopDebugCommands(data, s.store))
    # Closing the tab stops listening on its event, so a message still in
    # flight for it reaches nothing (`disposeViewModels`).
    vms.releaseMirrorChannel = proc() =
      closeSocketSyncChannel(channel, socket, syncEvent)
    sessionVM = vms.mirror.session
    sessionVM.store.claimLocalsLoading()
    # The panes that run on the page jump through the page's connection,
    # as its toolbar does (`ReplayDataStore.navigationBackend`), and the
    # low-level code the page shows is loaded over it at each stop
    # (`MirrorSession.useDirectBackend`).
    vms.mirror.useDirectBackend(realBackend)
  else:
    vms.debuggerSession = newDebuggerSession(realBackend)
    sessionVM = vms.debuggerSession.session
  vms.vm = sessionVM
  let store = sessionVM.store
  # The DOM reports a pane's size on every resize and scroll event, so the
  # windowed ViewModels debounce those reports on the browser's timer
  # (Viewport-Driven-Loading V2, Pattern 6) — a mirror's as well, whose
  # viewports travel to the server's session.
  store.viewportScheduler = timeoutScheduler()
  if vms.mirror.isNil:
    # The panel ViewModels are the session's, built once by
    # `initializePanelViewModels` — in edit mode too, where no trace is
    # open and the session is not yet attached. The stop loader is the one
    # `ct/load-locals` sender, so the locals are claimed BEFORE the StateVM
    # exists (its effect would otherwise send on its first run), and the
    # request's language hook is installed before anything can ask.
    state.installSourceLanguage(store)
    store.claimLocalsLoading()
    sessionVM.debugCommands = desktopDebugCommands(data, store)
    sessionVM.initializePanelViewModels()
  # The session store holds the breakpoints (Shared-DOM-Front-Ends D7.4):
  # the debugger service plans each change over its rows and the engine's
  # answer replaces them, as on the native front-ends (PLAT-40). The
  # debugger service is the tab's own (`ReplaySession.services`).
  session.services.debugger.pointStore = cast[JsObject](store)
  # Apply any `supportsStepBack` capability that arrived before this VM
  # existed (its DAP `initialize` response can beat this assignment), so the
  # reverse-step toolbar buttons reflect the backend's real capability.
  store.setSupportsStepBack(vms.supportsStepBack)
  store.setSupportsSteppingGranularity(vms.supportsSteppingGranularity)
  vms.collabAdapter = initWebUiCollabAdapter(
    sessionVM.collabCore.localPrincipalId,
    sessionVM.collabCore.localActorId
  )
  sessionVM.collabCore.installFrontEndAdapterProjection(vms.collabAdapter)
  collab_bridge.attachCollabBridge(sessionVM, data)
  cdebug "[PIPELINE] configureSessionMiddleware: SessionVM + RealBackendService created for session " &
    $dapRef.sessionId
  clog "SessionViewModel: created with real DapApi backend for session " &
    $dapRef.sessionId

  # The session's OriginChainVM (M29 §14.8), attached so the chain panel's
  # breadcrumb chips route process switches through
  # `SessionViewModel.onSwitchProcess` (and so the derived
  # `crossProcessSpans` memo sees a live chain).
  initPanelVM("createSessionOriginChainVM"):
    if sessionVM.originChainVM.isNil and not sessionVM.stateVM.isNil:
      sessionVM.attachOriginChainVM(
        state.createSessionOriginChainVM(sessionVM.stateVM,
          sessionVM.scratchpadVM))

proc configureSessionMiddleware(session: ReplaySession; withDebugger = true;
    initializeDebugger = true) =
  ## Set up `session` — one window tab — once: its middleware, its
  ## ViewModels and the subscriptions that keep them current. Every handler
  ## installed here acts on THIS session's ViewModels, never on the tab on
  ## screen's: an event a hidden tab receives updates the hidden tab.
  ##
  ## `withDebugger` is false for a tab that opens with no replay engine to
  ## talk to and no debugging surface to show: a dataset review
  ## (`onStartDeepReview`; DeepReview-GUI.md §1.1, "not a replay session").
  ## It then skips the two steps that address the engine:
  ##
  ## - The DAP `initialize` request. With no replay selected the Backend
  ##   Manager has no peer to forward it to and never answers, so 30 s later
  ##   the request's timeout put "initialize got no answer from the debugger"
  ##   in the status bar of a review that never asked for a debugger. A
  ##   replay opened later sends its own `initialize`
  ##   (`handleDapReplaySelected`).
  ## - The debugger toolbar (`SessionViewModels.debuggerSurface`). Its
  ##   stepping buttons would step a replay that does not exist. A review
  ##   that later opens a recording gains it then (`onTraceLoaded`).
  ##
  ## Everything else — the session, its panel ViewModels and the panel
  ## host's session — is what the review's panes render, and is built either
  ## way.
  ##
  ## `initializeDebugger` is independently false for edit sessions: they
  ## have no replay engine either, but still need the toolbar bound so its
  ## edit-mode project commands render. Selecting a replay later initializes
  ## that replay through `handleDapReplaySelected`.
  if session.isNil or session.dapApi.isNil or session.viewsApi.isNil:
    return
  let vms = ensureViewModels(session)
  if vms.wired:
    return
  vms.wired = true
  vms.debuggerSurface = withDebugger
  configureWindowMiddleware()
  let firstSession = sessionsConfigured == 0
  inc sessionsConfigured
  let dapRef = session.dapApi
  let viewsApi = session.viewsApi

  setupMiddlewareApis(dapRef, viewsApi)

  dapRef.ipc = data.ipc


  dapRef.on(DapCapabilities, proc(kind: CtEventKind, body: JsObject) =
    # The replay engine is selected at launch, after initialize. Remember
    # its capability update even if the tab's ViewModels do not exist yet.
    # DAP capability events are partial updates: omitted flags stay as-is.
    if body.isNil or jsMissing(body["capabilities"]):
      return
    let capabilities = body["capabilities"]
    if capabilities.isNil:
      return
    if not jsMissing(capabilities["supportsStepBack"]):
      vms.supportsStepBack = capabilities["supportsStepBack"].to(bool)
      if not vms.vm.isNil:
        vms.vm.store.setSupportsStepBack(vms.supportsStepBack)
    if not jsMissing(capabilities["supportsSteppingGranularity"]):
      vms.supportsSteppingGranularity =
        capabilities["supportsSteppingGranularity"].to(bool)
      if not vms.vm.isNil:
        vms.vm.store.setSupportsSteppingGranularity(vms.supportsSteppingGranularity)
  )

  dapRef.on(DapInitializeResponse, proc(kind: CtEventKind, response: JsObject) =
    cdebug "[PIPELINE] DapInitializeResponse: received response"
    var supportsStepBack = false
    if not response.isNil and not jsMissing(response["supportsStepBack"]):
      supportsStepBack = response["supportsStepBack"].to(bool)
    cdebug "[PIPELINE] DapInitializeResponse: supportsStepBack=" & $supportsStepBack
    # Backend-reported `supportsStepBack` capability. The response can
    # arrive (synchronously, via the in-process DAP transport) before this
    # session's ViewModels exist, so it is remembered on the session and
    # re-applied once they are built below; applied at once when they
    # already exist (e.g. a per-trace re-initialize after load). Without
    # this, the reverse-step / reverse-continue toolbar buttons stay
    # wrongly disabled on completed DB replays even though the backend
    # supports backward stepping.
    vms.supportsStepBack = supportsStepBack
    # PLAT-60: whether a step can go by instruction, which the Low Level Code
    # listing says (`LowLevelCodeVM.steppingText`).
    var supportsSteppingGranularity = false
    if not response.isNil and
       not jsMissing(response["supportsSteppingGranularity"]):
      supportsSteppingGranularity =
        response["supportsSteppingGranularity"].to(bool)
    vms.supportsSteppingGranularity = supportsSteppingGranularity
    if not vms.vm.isNil:
      vms.vm.store.setSupportsStepBack(supportsStepBack)
      vms.vm.store.setSupportsSteppingGranularity(supportsSteppingGranularity)
  )

  # The window's first session says hello to its backend as the window
  # starts, before the host has selected a replay for it. A tab opened
  # later initializes when its replay is selected
  # (`handleDapReplaySelected`), as it did before each tab had a session of
  # its own; sending a second `initialize` here would only be answered by a
  # backend the host has not yet routed the tab to. A session with no replay
  # engine (a dataset review or an edit session) sends none: it would go
  # unanswered and time out into a status-bar error. Toolbar binding is
  # independent: edit sessions still need their project-command surface.
  if firstSession and withDebugger and initializeDebugger:
    dapRef.sendCtRequest(DapInitialize, toJs(DapInitializeRequestArgs(
      clientName: "codetracer"
    )))

  # -----------------------------------------------------------------------
  # ViewModel layer: this session's SessionViewModel, over this session's
  # DapApi. Built BEFORE the register loop below, because register()
  # lazily creates panel VMs — if the session's store is already in place
  # the panels use it instead of falling back to stub backends.
  # -----------------------------------------------------------------------
  let realBackend = pageBackendFor(dapRef)
  buildSessionViewModels(session, vms, realBackend,
    asMirror = serverOwnsSession() and withDebugger and initializeDebugger)
  # THE TAB'S PLUGINS (Extensibility-Model.md §11.2.1). On the desktop the
  # session is this page's, and the main process runs its plugins beside a
  # mirror of it (`ui/plugin_panes.hostSessionForPlugins`). Under `ct host`
  # the server runs them beside its own session of the tab.
  if withDebugger and initializeDebugger and not serverOwnsSession():
    hostSessionForPlugins(dapRef.sessionId, vms.vm)
  # Read by the locals wiring below. The move subscription reads the tab's
  # store at each move instead, because `adoptServerSession` can replace it.
  let store = vms.vm.store

  # M42 §14.8 — multi-process session surface.
  #
  # `ct/listProcesses` is the only description of a session's
  # recordings the renderer ever receives. The backend dispatches it
  # as an unsolicited DAP event exactly once per session load
  # (`dap_server.rs::dispatch_session_load_event`), so this
  # subscription is what makes `processTree` non-empty in a real
  # session — there is no polling fallback and no second source.
  initPanelVM("subscribeListProcesses"):
    dap.on[JsObject](dapRef, CtListProcesses,
      proc(kind: CtEventKind, raw: JsObject) =
        if raw.isNil:
          return
        try:
          # The tab's CURRENT ViewModels: a tab that turned into a replay
          # under `ct host` replaced them (`adoptServerSession`).
          if not vms.vm.isNil:
            vms.vm.consumeListProcessesEvent(parseJsonFromJsObject(raw))
        except CatchableError as e:
          cerror "ct/listProcesses: failed to decode payload: " & e.msg)

  # The `ct/originChain` reply had the same fate as `ct/listProcesses`
  # before M42: `OriginChainVM.onShowOrigin` fires the request and
  # discards the future (`asyncSendCtRequest` resolves immediately —
  # real replies arrive out-of-band on the DAP channel), and nothing
  # called `applyChainResponse`, so `activeChain` stayed `none` and
  # the Origin Chain side panel never had a chain to draw. The
  # backend emits `ct/updated-origin-chain` alongside every chain
  # response — including the session-composed cross-process one, whose
  # wire shape is deliberately identical — so one subscription feeds
  # the VM for both the single- and multi-recording paths. Which request
  # an answer is for is tracked window-wide (`configureWindowMiddleware`).
  #
  # The `ct/originChain` response carries the identical chain body
  # and is the request's direct correlate, so it is consumed too:
  # the companion event is emitted only on success, and a failed
  # query would otherwise leave the panel silently shut with no
  # trace of why.
  initPanelVM("subscribeUpdatedOriginChain"):
    dap.on[JsObject](dapRef, CtOriginChainResponse,
      proc(kind: CtEventKind, raw: JsObject) =
        if vms.vm.isNil:
          return
        let ocvm = vms.vm.originChainVM
        if ocvm.isNil or raw.isNil:
          return
        try:
          let body = parseJsonFromJsObject(raw)
          if body.kind == JObject and body.hasKey("hops"):
            # Spec §3.2.2 — "Show value origin" opens the dedicated side
            # panel, whichever menu asked; a chain only arrives because a
            # user asked for one. The origin badge is the one asker that
            # does not: it expands its row in place (§3.2.1), so the VM
            # never makes its request the side panel's
            # (`noteChainRequestSent`) and `applyChainAnswer` declines its
            # answer, which reaches the row through the request's own
            # future instead.
            if ocvm.applyChainAnswer(parseOriginChain(body),
                                     $ctRequestIdOf(raw)):
              ocvm.openSidePanel()
          else:
            # Only the side panel's own request ends its wait: a row's
            # failed fetch leaves a pending "Show value origin" alone.
            discard ocvm.rejectChainAnswer($ctRequestIdOf(raw))
            cerror "ct/originChain: query returned no chain: " & $body
        except CatchableError as e:
          cerror "ct/originChain: failed to decode response: " & e.msg)

  wireSessionViewModelHooks(vms, dapRef)

  # -----------------------------------------------------------------
  # Direct viewsApi subscriptions on THIS session's mediator: bypass the
  # component mediator routing so the session's store receives data even
  # when the component-level subscriptions are not yet wired up (the
  # mediator routing between early-registered components and viewsApi is
  # order-dependent and can miss events).
  # -----------------------------------------------------------------
  cdebug "[PIPELINE] configureSessionMiddleware: registering viewsApi subscriptions"

  # The locals answer's direct subscription, and the request tracking
  # that lets it tell which request each answer is for.
  state.wireLocalsAnswers(viewsApi, store)

  session.onCalmSubTabMove = proc(target: ReplaySession) =
    scheduleCalmSubTabActivation(target)

  viewsApi.subscribe(CtCompleteMove,
    proc(kind: CtEventKind, response: MoveState, sub: Subscriber) =
      cdebug ("[PIPELINE] viewsApi.CtCompleteMove: session=" &
        $dapRef.sessionId & " rrTicks=" &
        $response.location.rrTicks & " file=" & $response.location.path &
        " line=" & $response.location.line)
      # Batch the calltrace + state store writes so the parallel
      # ViewModels' autoLoad effects fire at most once per move.
      # Without batching each write schedules its own observer
      # invalidation, producing several backend round-trips that can
      # clobber the store mid-render and leave Playwright with stale
      # locators (the python/ruby sudoku navigation regression).
      let rrTicks = response.location.rrTicks
      let path = response.location.path
      let line = response.location.line
      let sourceGeneration = response.location.sourceGeneration
      let sourceDigest = response.location.sourceDigest
      let rawResponse = response.toJs
      let geidValue = rawResponse["geid"]
      let currentGeidValue = rawResponse["currentGeid"]
      let locationGeidValue = response.location.toJs["geid"]
      let geid =
        if not jsMissing(geidValue):
          some(geidValue.to(int).uint64)
        elif not jsMissing(currentGeidValue):
          some(currentGeidValue.to(int).uint64)
        elif not jsMissing(locationGeidValue):
          some(locationGeidValue.to(int).uint64)
        else:
          none(uint64)
      # This session's tab's editors hold its source lines, shown or not.
      let editors =
        if session.ui.isNil: nil else: session.ui.editors
      # The tab's CURRENT store (`adoptServerSession` may have replaced it).
      let store = if vms.vm.isNil: nil else: vms.vm.store
      if not store.isNil:
        isoBatch.batch proc() =
          state.syncStoreDebuggerPositionInto(store, editors,
            rrTicks, path, line, sourceGeneration, sourceDigest)
          if geid.isSome:
            store.updateCurrentGeid(geid)
          # The stop's whole location, which the editor places its
          # execution line from (`ReplayDataStore.stop`).
          store.applyStopLocation(parseJsonFromJsObject(rawResponse))

      if session.calmSubTabLoad:
        scheduleCalmSubTabActivation(session)

      # The status bar of THIS session's tab; it draws only while its tab
      # is shown (`ui/status.nim`).
      let status =
        if session.ui.isNil: nil else: session.ui.status
      if not status.isNil:
        cdebug "[PIPELINE] viewsApi.CtCompleteMove: refreshing status directly"
        status.stopSignal = response.stopSignal
        status.location = response.location
        status.state.stableBusy = false
        inc status.completeMoveId
        if not session.calmSubTabLoad:
          status.redraw()
      else:
        # Stays at ERROR.  The "it just arrived early"
        # reading of this branch does not survive checking: the only
        # thing that registers this subscription is
        # `configureSessionMiddleware`, and all of its call sites
        # (`onTraceLoaded`, `onNoTrace`, `onStartDeepReview`) run strictly after
        # `createUIComponents`, which constructs the tab's status
        # component unconditionally.  So a `CtCompleteMove` cannot reach
        # this handler before the status bar exists on the ordinary path,
        # and a clean trace open reaches this branch ZERO times
        # (measured off the `CODETRACER_TEST_CONSOLE_DUMP_PATH` dump).
        #
        # It therefore costs no log noise to keep, and what it would
        # report is real: the tab's `ui` was rebuilt without its status
        # component (`renderer.resetLayoutState` replaces `data.ui`
        # wholesale) or a session switch left a session's chrome
        # unbuilt.  The symptom is a status bar frozen on a stale
        # location with nothing else in the log to say why.
        cerror "[PIPELINE] viewsApi.CtCompleteMove: status component is nil")

  # The standalone isonim_app shell remains disabled here because it would
  # create a duplicate DOM tree in #isonim-app. The per-panel mounts in
  # calltrace.nim, state.nim, event_log.nim, etc. are the canonical
  # rendering path and mount directly into GoldenLayout containers.

  # THE WINDOW'S BRIDGES FOLLOW THE TAB ON SCREEN. A session configured
  # while its tab is shown — the ordinary case: a tab's trace or edit
  # session loads into the tab the user is on — takes them now. Its panes
  # that GoldenLayout built before its ViewModels existed are rendered over
  # them either way (`refreshPanelSessions`, inside `setPanelSession`).
  if session == data.activeSession and not data.backgroundPreparingSession:
    bindWindowToSession(session)
    if pendingCollabJoinBootstrapRaw.len > 0:
      discard activateCollabJoinBootstrap(pendingCollabJoinBootstrapRaw)
  else:
    panel_host.refreshPanelSessions()

  # SUBSCRIBE THE COMPONENTS THAT ARE NOT SUBSCRIBED YET, and only those —
  # this tab's components, on this tab's mediator.
  #
  # This loop used to call `register` on every component in the mapping,
  # reusing `component.api` when one was already there. `register` is purely
  # ADDITIVE — `Component.register` calls `api.subscribe` once per event
  # kind, `subscribe` appends to `m.handlers[kind]`, and because a component
  # mediator is `isRemote` it also emits `CtSubscribe`, which appends the
  # mediator to `data.viewsApi.subscribers[kind]`. So re-registering a
  # component that was already registered doubles BOTH lists, and one
  # `emit` then fans out to two subscriber entries, each of which runs two
  # handlers.
  #
  # MEASURED, in a browser, on the assembled web bundle: a single
  # `viewsApi.emit(CtNotification, ...)` reached `StatusComponent.onNotification`
  # FOUR times — `subscribers: 2`, then `handlers: 2` on each delivery. The
  # user-visible form was a report of "3 duplicate notifications" on
  # noirstudio.dev, three rather than four only because
  # `ui/status.nim`'s `NOTIFICATION_LIMIT` caps the stack at three.
  #
  # IT WAS NEVER ONLY THE NOTIFICATIONS. Counting `subscribe:` per mediator
  # across one `/noir` load, five mediators subscribe to anything and THREE
  # of them had a duplicated event kind:
  #
  #   Debug #0         CtCompleteMove x2
  #   Status #0        InternalStatusUpdate x2, CtCompleteMove x2,
  #                    CtNotification x2
  #   RequestPanel #0  CtUpdatedHttpRequests x2
  #
  # So every debugger step ran the Debug and Status move handlers twice and
  # every HTTP-request delta was folded into the Request panel twice. The
  # notification stack is simply the one subscriber that APPENDS to a list
  # on each delivery instead of assigning state, so it is where the
  # duplication became visible rather than merely wasteful. After this
  # change the same measurement reports zero duplicated kinds and the status
  # bar's coalesced render requests drop from 14 to 11 for an identical
  # load.
  #
  # This is the same defect family as #612, arriving through a different
  # door: that one was dead components left subscribed, this one is live
  # components subscribed twice.
  #
  # FIXED HERE RATHER THAN BY DE-DUPLICATING THE NOTIFICATION LIST, because
  # a filter over the toast stack would hide the duplication and leave
  # Debug and RequestPanel still running twice.
  #
  # The guard is the invariant `types.registerComponent` already enforces
  # (`component.api.isNil`) and that `Component.unregister` already states:
  # "`registerComponent` skips components that already carry an `api`". A
  # component that was torn down has had `api` set back to nil by
  # `unregister`, so it is still picked up here — which is the case this
  # loop exists for: components built before the tab's `viewsApi` existed.
  if not session.ui.isNil:
    for content, components in session.ui.componentMapping:
      if components.isNil:
        continue
      for i, component in components:
        if component.isNil or not component.api.isNil:
          continue
        component.register(setupLocalViewToMiddlewareApi(
          cstring(fmt"{content} #{component.id} api"), viewsApi))

  # Replay the last known debugger position so that newly-created
  # VMs (which start with rrTicks=0) learn the current position.
  # CtCompleteMove may have already fired before the VMs were created
  # and before register() wired up the component subscriptions.
  # InternalLastCompleteMove asks this session's middleware to re-emit
  # CtCompleteMove, which triggers onCompleteMove -> loadLines ->
  # CtLoadCalltraceSection now that all subscriptions are in place.
  #
  # Immediate replay: catches the case where CtCompleteMove already
  # fired and lastCompleteMove is set in the middleware.
  cdebug "[PIPELINE] configureSessionMiddleware: emitting InternalLastCompleteMove (immediate)"
  viewsApi.emit(InternalLastCompleteMove, EmptyArg())
  # Delayed replay: the DAP launch is asynchronous — CtCompleteMove
  # typically arrives 1-5 seconds after this.  This retry ensures VMs
  # learn the position even when the backend responds after the
  # immediate replay above found nothing.
  discard windowSetTimeout(proc() =
    cdebug "[PIPELINE] configureSessionMiddleware: emitting InternalLastCompleteMove (delayed 3s)"
    viewsApi.emit(InternalLastCompleteMove, EmptyArg())
  , 3_000)

  # discard windowSetTimeout(proc =
  #   data.dapApi.exampleDap.receiveOnMove(), 1_000)

cast[js](dom.document).onreadystatechange = onReady

proc adoptServerSession(session: ReplaySession) =
  ## Under `ct host`, turn a tab that began as an edit session or a dataset
  ## review — set up with page-owned ViewModels, because the server holds no
  ## session for a tab without a replay — into a mirror of the session the
  ## server opened for it when it opened a recording
  ## (Shared-DOM-Front-Ends D2: every replay tab of a hosted page is a server
  ## session; `session_viewmodels.needsServerSession`). Nothing for any other
  ## tab or deployment.
  ##
  ## The mirror is built into the tab's record, the window's bridges and the
  ## tab's panes are moved onto it, and only then is the page-owned session
  ## disposed, so no pane is left rendering a disposed session. The
  ## subscriptions `configureSessionMiddleware` installed read the record's
  ## CURRENT ViewModels, so they follow.
  let vms = viewModelsOf(session)
  if not needsServerSession(vms, serverOwnsSession()):
    return
  let dapRef = session.dapApi
  let pageOwned = vms.detachPageOwnedSession()
  buildSessionViewModels(session, vms, pageBackendFor(dapRef), asMirror = true)
  wireSessionViewModelHooks(vms, dapRef)
  clog "SessionViewModel: tab " & $dapRef.sessionId &
    " opened a recording under ct host; it now mirrors the server's session"
  if session == data.activeSession:
    bindWindowToSession(session)
  else:
    panel_host.refreshPanelSessions()
  if not pageOwned.isNil:
    pageOwned.dispose(disconnectBackend = false)

proc handleDapReplaySelected(response: JsObject; sendInitialize: bool) =
  let trace = response["trace"].to(Trace)
  # The replay the Backend Manager answered for this tab: its requests are
  # selected onto it from now on (`types.assignReplay`).
  data.activeSession.assignReplay(response["replayId"].to(int))
  data.activeSession.liveDebugSession = false
  # AND TELL THE VIEWMODEL, which is a separate statement from the line above
  # and was the missing half of the pair. `handleDapLiveSessionSelected` below
  # announces `liveMcr` to the store; this path announced nothing and relied on
  # `completedReplay` being the enum's zero value — true for a fresh store, and
  # false for a tab that has already held a live session. `Stop` makes reusing a
  # tab the specified flow, so this is now a routine transition rather than an
  # exotic one. `enterCompletedReplayMode` documents what breaks without it.
  if not shownSessionVM().isNil:
    shownSessionVM().store.enterCompletedReplayMode()
    # AND A BACKEND IS NOW REACHABLE, which is the fact the store's
    # request tracker has been missing. Every panel VM issued its first
    # request from `configureSessionMiddleware`, before this point, into a
    # channel with no peer; those entries are still marked pending and
    # would deduplicate the first real request away. See
    # `resetForNewSession`.
    shownSessionVM().store.resetForNewSession()
  infoPrint "ui: reinitializing dap for trace ", $trace.recordingId
  if sendInitialize:
    data.dapApi.sendCtRequest(DapInitialize, toJs(DapInitializeRequestArgs(
      clientName: "codetracer"
    )))
  data.dapApi.sendCtRequest(DapConfigurationDone, js{})
  data.dapApi.sendCtRequest(DapLaunch, js{
    traceFolder: trace.outputFolder,
    rawDiffIndex: data.startOptions.rawDiffIndex,
    ctRRWorkerExe: data.rrBackendPath,
    # A recording's sources are read from its own copies only, unless the
    # record command registered it here (`Trace.ownRecording`).
    hostSourceReads: trace.ownRecording == true,
  })

proc handleDapLiveSessionSelected(response: JsObject; sendInitialize: bool) =
  let trace = response["trace"].to(Trace)
  data.activeSession.assignReplay(response["replayId"].to(int))
  data.activeSession.liveDebugSession = true
  if not shownSessionVM().isNil:
    shownSessionVM().store.setSessionMode(liveMcr)
    # Same reason as the replay arm above: the boot-time requests were
    # issued before any backend existed and must not deduplicate the
    # first real one away.
    shownSessionVM().store.resetForNewSession()
  infoPrint "ui: initializing live dap session for trace ", $trace.recordingId
  if sendInitialize:
    data.dapApi.sendCtRequest(DapInitialize, toJs(DapInitializeRequestArgs(
      clientName: "codetracer"
    )))
  data.dapApi.sendCtRequest(DapConfigurationDone, js{})
  data.dapApi.sendCtRequest(DapLaunch, js{
    program: response["program"],
    args: response["args"],
    cwd: response["cwd"],
    liveRecording: true,
    liveRecordingDir: response["liveRecordingDir"],
    rawDiffIndex: data.startOptions.rawDiffIndex,
    ctRRWorkerExe: data.rrBackendPath,
    # The program is recorded here, live, at this user's request: its
    # sources are this machine's own files.
    hostSourceReads: true,
  })

proc shouldInitializeForDapSelection(): bool =
  data.startOptions.rawTestStrategy.len == 0

proc flushPendingDapSessionSelections() =
  if not dapSessionSelectionReady:
    return
  let sendInitialize = shouldInitializeForDapSelection()
  if not pendingDapReplaySelection.isNil:
    let payload = pendingDapReplaySelection
    pendingDapReplaySelection = nil
    handleDapReplaySelected(payload, sendInitialize)
  if not pendingDapLiveSelection.isNil:
    let payload = pendingDapLiveSelection
    pendingDapLiveSelection = nil
    handleDapLiveSessionSelected(payload, sendInitialize)

proc onDapReplaySelected(sender: js; response: JsObject) =
  data.activeSession.liveDebugSession = false
  if data.activeSession.calmSubTabLoad and viewModelsOf(data.activeSession).isNil:
    # Calm background sub-tab: record the replay id now and defer DapLaunch
    # until `onTraceLoaded` finishes building this sub-tab's layout and
    # SessionViewModels so the initial stop cannot race ahead of listeners.
    data.activeSession.assignReplay(response["replayId"].to(int))
    data.activeSession.pendingCalmReplaySelection = response
  elif dapSessionSelectionReady:
    handleDapReplaySelected(response, shouldInitializeForDapSelection())
  else:
    # The tab takes its replay NOW, though the launch waits for its first
    # trace load: the requests it sends meanwhile (its `initialize` and its
    # panes' first loads, `configureSessionMiddleware`) name the replay, and
    # the main process selects that replay for them (`types.assignReplay`).
    data.activeSession.assignReplay(response["replayId"].to(int))
    pendingDapReplaySelection = response

proc onDapLiveSessionSelected(sender: js; response: JsObject) =
  data.activeSession.liveDebugSession = true
  if dapSessionSelectionReady:
    handleDapLiveSessionSelected(response, shouldInitializeForDapSelection())
  else:
    # As in `onDapReplaySelected`: the replay is the tab's at once.
    data.activeSession.assignReplay(response["replayId"].to(int))
    pendingDapLiveSelection = response

proc attachLoadedTrace(session: ReplaySession; folder: string) =
  ## The host process opened `folder` on the replay engine for `session`'s
  ## tab; that tab's own debugger session adopts it
  ## (`DebuggerSession.attach`), which starts its stop loader. A renderer that
  ## loads another trace into the same tab re-attaches, so the session's
  ## `trace` names what is open. Another tab's debugger session is never
  ## touched: each tab's is over its own `DapApi`.
  let vms = viewModelsOf(session)
  if vms.isNil or vms.debuggerSession.isNil:
    return
  let debuggerSession = vms.debuggerSession
  if debuggerSession.phase.val == dspReady and
     debuggerSession.trace.kind == tskLocalFolder and
     debuggerSession.trace.folder == folder:
    return
  debuggerSession.attach(localFolderTrace(folder))

proc ctFlowSettled*(): bool {.exportc.} =
  ## Whether the active session's flow window is the CURRENT stop's: its load
  ## was issued for this stop and answered (`StopLoader.paneSettled`). A
  ## capture waits on it before taking a frame that draws the inline flow,
  ## which can arrive seconds after the move. A tab with no debugger session
  ## of its own (a mirror, edit mode) has nothing to wait for.
  let vms = viewModelsOf(data.activeSession)
  if vms.isNil or vms.debuggerSession.isNil or vms.debuggerSession.stops.isNil:
    return true
  vms.debuggerSession.stops.paneSettled(spFlow)

proc onTraceLoaded(
  sender: js,
  response: jsobject(
    trace=Trace,
    tags=JsAssoc[cstring, seq[Tag]],
    functions=seq[Function],
    save=Save,
    diff=Diff,
    withDiff=bool,
    rawDiffIndex=cstring,
    # traceKind=cstring,
    dontAskAgain=bool,
    sourcemapPaths=seq[cstring],
    generatedCPaths=seq[cstring],
    macroSourcemapPath=cstring,
    visualReplayAvailable=bool,
    visualReplayPlayerUrl=cstring,
    visualReplayPlayerError=cstring)) {.async.} =

  clog "trace loaded"
  # console.log response.withDiff, response.diff, response.rawDiffIndex

  let targetSession = data.activeSession
  let isBackgroundCalm = not targetSession.isNil and targetSession.calmSubTabLoad

  if isBackgroundCalm:
    # Calm same-workspace sub-tab load: prepare the session completely
    # off-stage (`.bg-preparing` container) without touching the visible
    # workspace's Welcome overlay, title, menu, toolbar, or panels. Once the
    # initial stop & debugger panels settle, `activateCalmSubTab` swaps it in.
    normalizeTraceProgramForUi(response.trace)
    targetSession.services.editor.forgetSourceRevisions(
      if targetSession.trace.isNil: cstring"" else: targetSession.trace.outputFolder,
      response.trace.outputFolder)
    targetSession.trace = response.trace
    targetSession.services.debugger.functions = response.functions
    targetSession.services.editor.tags = response.tags
    data.save = response.save
    data.save.fileMap = JsAssoc[cstring, int]{}
    for i, file in data.save.files:
      data.save.fileMap[file.path] = i
    targetSession.ui.menuNode = data.webTechMenu(baseName(response.trace.program))

    var loadedSourcemap = FrontendSourcemap(loaded: false)
    if targetSession.trace.lang == LangNim and response.sourcemapPaths.len > 0:
      loadedSourcemap = await loadFrontendSourcemap(response.sourcemapPaths, readFileUtf8)

    let targetIdx = findSessionIndex(data, targetSession)
    if targetIdx < 0 or not targetSession.calmSubTabLoad:
      return

    let prevIdx = data.activeSessionIndex
    let prevBg = data.backgroundPreparingSession
    data.activeSessionIndex = targetIdx
    data.backgroundPreparingSession = true
    try:
      targetSession.sourcemap = loadedSourcemap
      targetSession.nimcacheFiles = @[]
      if targetSession.trace.lang == LangNim:
        if not seqIsNil(response.generatedCPaths):
          for p in response.generatedCPaths: targetSession.nimcacheFiles.add p
        for p in response.sourcemapPaths: targetSession.nimcacheFiles.add p
      targetSession.hasMacroSourcemap =
        not response.macroSourcemapPath.isNil and response.macroSourcemapPath.len > 0
      targetSession.visualReplayAvailable = response.visualReplayAvailable
      targetSession.visualReplayPlayerUrl =
        if response.visualReplayPlayerUrl.isNil: cstring""
        else: response.visualReplayPlayerUrl
      targetSession.visualReplayPlayerError =
        if response.visualReplayPlayerError.isNil: cstring""
        else: response.visualReplayPlayerError

      if not targetSession.services.eventLog.isNil:
        targetSession.services.eventLog.restart()
      for id, component in targetSession.ui.componentMapping[Content.EventLog]:
        if not component.isNil:
          component.restart()
      for id, component in targetSession.ui.componentMapping[Content.TerminalOutput]:
        if not component.isNil:
          component.restart()

      targetSession.ui.mode = DebugMode
      targetSession.ui.readOnly = true
      targetSession.ui.initEventReceived = true
      discard ensureBackgroundSessionContainer(targetIdx)
      data.tryInitLayout()

      configureSessionMiddleware(targetSession)
      adoptServerSession(targetSession)
      block:
        let vms = viewModelsOf(targetSession)
        if not vms.isNil and not vms.debuggerSurface:
          vms.debuggerSurface = true
      attachLoadedTrace(targetSession, $targetSession.trace.outputFolder)

      dapSessionSelectionReady = true
      if not targetSession.pendingCalmReplaySelection.isNil:
        let payload = targetSession.pendingCalmReplaySelection
        targetSession.pendingCalmReplaySelection = nil
        handleDapReplaySelected(payload, shouldInitializeForDapSelection())

      renderer.requestInitialPanelData(data)
    finally:
      data.activeSessionIndex = prevIdx
      data.backgroundPreparingSession = prevBg
    syncLanguageServersWithWindowRecordings()
    requestSessionTabsRender(data)
    return

  hideWelcomeScreenSurface()

  normalizeTraceProgramForUi(response.trace)
  data.services.editor.forgetSourceRevisions(
    if data.trace.isNil: cstring"" else: data.trace.outputFolder,
    response.trace.outputFolder)
  data.trace = response.trace
  syncLanguageServersWithWindowRecordings()
  requestSessionTabsRender(data)
  let wasRerecord = data.lastRestartKind == RestartRerecord
  if wasRerecord:
    let session = shownSessionVM()
    if not session.isNil and not session.flowVM.isNil:
      session.flowVM.clearFlowWindow()
    for _, editor in data.ui.editors:
      if not editor.isNil:
        if not editor.flow.isNil:
          editor.flow.clear()
          editor.flow = nil
        if not editor.monacoEditor.isNil:
          editor.clearViewZones()
          {.emit: """
            (function(ed) {
              if (ed && typeof ed.clearContentWidgetsByPrefix === 'function') {
                ed.clearContentWidgetsByPrefix('ct-flow-');
                ed.clearContentWidgetsByPrefix('flow-status-widget-');
              }
            })(`editor`.monacoEditor);
          """.}
  data.setEditorsReadOnlyState(true)
  if wasRerecord:
    data.lastRestartKind = NoRestart
  data.services.debugger.functions = response.functions
  data.services.editor.tags = response.tags
  data.save = response.save
  data.save.fileMap = JsAssoc[cstring, int]{}
  data.ui.menuNode = data.webTechMenu(baseName(response.trace.program))
  data.refreshCommandPaletteMenuIndex()
  if not data.ui.menu.isNil:
    data.ui.menu.requestMenuRender()

  # THE NAME COMES FROM THE INSTANCE, not from this line. `displayedProductName`
  # is "CodeTracer" on the desktop and on the language-neutral web root, and
  # "Noir Studio" on the addresses that are Noir Studio — the same distinction
  # `languageEntry` already makes. The literal that used to be here made every
  # bookmark of a Noir Studio session say CodeTracer.
  #
  # `baseName`, matching the menu's own root label two lines up: the two name
  # the same session and disagreeing about how would be a defect nobody reads
  # as one.
  dom.document.title = cstring(
    sessionDocumentTitle($baseName(data.trace.program), displayedProductName()))

  for i, file in data.save.files:
    data.save.fileMap[file.path] = i

  duration("traceLoaded")

  # Load the Nim-to-C sourcemap for ViewTargetSource line synchronization.
  # The index sends all module paths; the renderer reads them through its platform.
  if data.trace.lang == LangNim and response.sourcemapPaths.len > 0:
    data.activeSession.sourcemap = await loadFrontendSourcemap(response.sourcemapPaths, readFileUtf8)
  else:
    data.activeSession.sourcemap = FrontendSourcemap(loaded: false)
  # The nimcache's C files and their maps, which View Generated C Source
  # reads from disk when the replay does not serve them (§13.4).
  data.activeSession.nimcacheFiles = @[]
  if data.trace.lang == LangNim:
    # (Absent from a host whose index predates the field.)
    if not seqIsNil(response.generatedCPaths):
      for p in response.generatedCPaths: data.activeSession.nimcacheFiles.add p
    for p in response.sourcemapPaths: data.activeSession.nimcacheFiles.add p

  # S6: Track whether a macro sourcemap is available for this trace.
  # The backend loads the macro_sourcemap files during trace setup and handles
  # expansion resolution via the ct/update-expansion DAP command.
  data.activeSession.hasMacroSourcemap =
    not response.macroSourcemapPath.isNil and response.macroSourcemapPath.len > 0
  if data.activeSession.hasMacroSourcemap:
    clog cstring("macro sourcemap available at: " & $response.macroSourcemapPath)

  data.activeSession.visualReplayAvailable = response.visualReplayAvailable
  data.activeSession.visualReplayPlayerUrl =
    if response.visualReplayPlayerUrl.isNil: cstring""
    else: response.visualReplayPlayerUrl
  data.activeSession.visualReplayPlayerError =
    if response.visualReplayPlayerError.isNil: cstring""
    else: response.visualReplayPlayerError
  frame_viewer.syncVisualReplaySessionIntoVM()
  video_player.syncVisualReplaySessionIntoPlayerVM()
  applyVisualReplayTabsToResolvedConfig(data)

  if data.trace.lang in {LangC, LangCpp, LangRust, LangGo}:
    data.startOptions.loading = false
  CURRENT_LANG = data.trace.lang
  # THE CHECKOUT'S PER-TYPE VISUALISERS, read now and installed on the door
  # every desktop value surface renders through (Project-Definitions §5).
  for note in installProjectVisualisers(
      if data.trace.workdir.isNil: "" else: $data.trace.workdir):
    clog cstring("project definitions: " & note)

  if not data.services.eventLog.isNil:
    data.services.eventLog.restart()
  for id, component in data.ui.componentMapping[Content.EventLog]:
    if not component.isNil:
      component.restart()
  for id, component in data.ui.componentMapping[Content.TerminalOutput]:
    if not component.isNil:
      component.restart()

  data.ui.initEventReceived = true
  data.tryInitLayout()
  if data.trace.lang == LangNim and data.trace.program.len > 0 and
      ($data.trace.program).endsWith(".nim"):
    # This path only SHOWS an already-open tab, so a layout that never
    # arrived costs a focus rather than an exception; the result is
    # deliberately discarded and the loop below is already bounded.
    discard await waitForLayoutGround(data)
    let programTab = editorTabPath(data.trace.program, ViewSource)
    if data.services.editor.open.hasKey(programTab):
      for _ in 0 ..< 100:
        if not data.services.editor.open[programTab].loading:
          data.showTab(programTab)
          break
        await sleepMs(20)
    else:
      await data.openNewEditorView(programTab, ViewSource)

  # DeepReview-GUI.md §1, launch method 2: "Open a trace that is associated
  # with a diff."  A trace recorded with `ct record --with-diff` carries its
  # structured diff in the trace folder, and every stage up to here already
  # forwarded it — `ct run` as `--diff <path>`, `index/args.nim` into
  # `StartOptions.diff`, `index/traces.nim` into this very message — but the
  # renderer used to drop it, so the launch method existed on paper only.
  # It enters the review through the same routine `ct review` and the
  # agentic handoff use.
  if response.withDiff and not response.diff.isNil and
      response.diff.files.len > 0:
    discard await waitForLayoutGround(data)
    let reviewedProgram = $baseName(data.trace.program)
    vcs.startReviewForTraceDiff(
      data, response.diff,
      title = "Review: " & reviewedProgram,
      # The open recording *is* the run under review, so it is the review's
      # one trace context.
      traceLabel = reviewedProgram,
      recordingId = $data.trace.recordingId)

  if data.startOptions.rawTestStrategy.len > 0:
    data.testRunner = cast[JsObject](runUiTest(data.startOptions.rawTestStrategy))

  # This tab's session, set up the first time it gets a trace; a trace
  # loaded into a tab that already has one re-attaches its session below.
  configureSessionMiddleware(data.activeSession)
  # A tab that began as an edit session or a dataset review has page-owned
  # ViewModels; under `ct host` the recording it opened is a server session,
  # which it now mirrors (before its toolbar is bound below).
  adoptServerSession(data.activeSession)
  # A dataset review configured its session without the debugger toolbar
  # (`configureSessionMiddleware(withDebugger = false)`); a recording opened
  # into it now has a replay to step, so the session gains its toolbar here,
  # and the window binds it while this tab is shown.
  block:
    let vms = viewModelsOf(data.activeSession)
    if not vms.isNil and not vms.debuggerSurface:
      vms.debuggerSurface = true
      if not vms.vm.isNil:
        debug_toolbar.bindDebugToolbar(vms.vm.debugControlsVM)
  attachLoadedTrace(data.activeSession, $data.trace.outputFolder)
  # A session started with a diff (`ct run --diff`): its diff flow is the
  # session's to load, once (the stop loader's `spDiffFlow`), not the
  # editor's redraw hook's.
  if not data.startOptions.diff.isNil and not shownSessionVM().isNil and
     not shownSessionVM().flowVM.isNil:
    shownSessionVM().flowVM.diffSession.val = true

  dapSessionSelectionReady = true
  flushPendingDapSessionSelections()

  data.switchToDebug()
  renderer.requestInitialPanelData(data)
  # The status bar is global chrome outside GoldenLayout. During startup the
  # debugger service can receive the first CtCompleteMove before the status
  # host has settled, so retry a few times using the debugger service's last
  # known location. This preserves the old "data.redraw after complete move"
  # startup effect without depending on the ViewModel subscription order.
  var statusRefreshAttempts = 0
  proc refreshStatusFromDebugger() =
    inc statusRefreshAttempts
    if not data.ui.status.isNil:
      data.ui.status.location = data.services.debugger.location
      data.ui.status.stopSignal = data.services.debugger.stopSignal
      data.ui.status.state.stableBusy = data.status.stableBusy
      data.ui.status.redraw()
    if statusRefreshAttempts < 10:
      discard windowSetTimeout(refreshStatusFromDebugger, 500)
  discard windowSetTimeout(refreshStatusFromDebugger, 0)

  if not data.startOptions.isInstalled and not response.dontAskAgain and not data.config.skipInstall:
    data.viewsApi.installMessage()

proc onStartShellUi*(sender: js, response: jsobject(config=Config)) =
  data.startOptions.loading = false
  data.startOptions.shellUi = true
  data.config = response.config
  data.ui.menuNode = data.webTechMenu(cstring"Shell")
  data.refreshCommandPaletteMenuIndex()
  loadTheme(data.config.theme)
  var shellComponent = data.shellComponent(0)

  if shellComponent.isNil:
    shellComponent =
      cast[ShellComponent](data.makeComponent(
        Content.Shell, data.generateId(Content.Shell)))
  discard shellComponent.createShell()

  hideWelcomeScreenSurface()

  if data.ui.menu.isNil:
    discard data.makeMenuComponent()
  if not data.ui.menu.isNil:
    data.ui.menu.requestMenuRender()

  data.ui.initEventReceived = true
  data.tryInitLayout()


proc onStartDeepReview*(sender: js, response: jsobject(config=Config, startOptions=StartOptions, layout=js)) =
  ## Handler for ``CODETRACER::start-deepreview`` IPC message.
  ##
  ## Sets up the frontend for DeepReview offline review mode on the layout the
  ## index process loaded, which is used as-is: a review adds no panel and
  ## removes none, it only retargets the stacks hosting the VCS and Agent
  ## Activity panels at them (``deepreview_layout.focusReviewPanels``).  Every
  ## panel that layout declares therefore stays where the user put it
  ## (issue #610; DeepReview-GUI.md §7).
  ##
  ## The VCS panel detects ``data.deepReviewActive`` and populates its file
  ## list from ``data.deepReviewData.files``; clicking a file opens that
  ## file's review representation as an ordinary editor document — a
  ## ``Content.UnifiedDiff`` tab or the file itself, per the panel's view
  ## mode toggle.
  ##
  ## NOTE (RV-2): the layout that arrives here for a *dataset* launch is the
  ## EDITOR layout, not the debugging one (``index/config.loadReviewLayoutConfig``).
  ## A dataset launch loads no recording at all — ``index/args.nim`` forces
  ## ``recordingID = ""`` and ``index/startup.nim`` returns before
  ## ``CODETRACER::init`` — so the replay-backed panels used to come up present
  ## but EMPTY, which reads as missing data.  They are now simply not in the
  ## layout (DeepReview-GUI.md §1.1).  The other two launch methods have a
  ## recording, do not pass through this handler, and keep the debugging
  ## layout with those panels populated.
  ##
  ## The renderer's session is created here, as for a trace or an edit launch
  ## (``configureMiddleware``), because the panes the panel host mounts — VCS,
  ## Agent Activity, Files among them — render that session's ViewModels and
  ## wait for it.  Having no recording, the review creates it without the
  ## debugger: no DAP ``initialize`` and no stepping toolbar.
  data.startOptions.loading = false
  data.startOptions.withDeepReview = true
  data.config = response.config
  # The deepReview data was already parsed in parseArgs on the index side,
  # but since the renderer runs in a separate Electron process, the
  # startOptions are forwarded via the IPC message.
  data.startOptions.deepReview = response.startOptions.deepReview
  # RV-6: and, when the dataset named an agent session, the resolution `ct`
  # performed for it.  Nil when the dataset named none — which is normal, and
  # is *not* the same as a reference that failed to resolve (that arrives with
  # an explicit non-"loaded" state; DeepReview-GUI.md §2.1).
  data.startOptions.reviewSession = response.startOptions.reviewSession

  # Store DeepReview data at the Data level so all panels can access it.
  data.deepReviewActive = true
  data.deepReviewData = response.startOptions.deepReview

  loadTheme(data.config.theme)

  hideWelcomeScreenSurface()

  # Parse the layout the index process loaded, bring the review's panels to
  # the front of the stacks that already host them, and hand it back to
  # GoldenLayout.  Nothing is inserted: DeepReview has no surface of its own
  # (DeepReview-GUI.md §7).
  var layoutNode = resolvedConfigToJsonNode(
    cast[GoldenLayoutResolvedConfig](response.layout))
  if layoutNode.isNil:
    # `index/config.loadLayoutConfig` never returns nil (it resets to the
    # bundled default, or exits), so this is an emergency path only: keep
    # DeepReview usable with the file list it depends on rather than
    # opening an empty window.
    cerror "onStartDeepReview: no usable layout in the start message; " &
      "falling back to a review-only layout"
    layoutNode = %*{
      "settings": {
        "constrainDragToContainer": true,
        "reorderEnabled": true,
        "popoutWholeStack": false,
        "blockedPopoutsThrowError": true,
        "responsiveMode": "always",
        "tabControlOffset": 0
      },
      "dimensions": {
        "borderWidth": 4,
        "borderHeight": 4,
        "headerHeight": 32,
        "dragProxyWidth": 300,
        "dragProxyHeight": 200
      },
      "root": {
        "type": "row",
        "size": "100%",
        "isClosable": false,
        "content": [
          {
            "type": "stack",
            "size": "20%",
            "content": [
              {
                "type": "component",
                "componentType": "genericUiComponent",
                "componentName": "genericUiComponent",
                "componentState": {
                  "id": 0,
                  "label": "vCSComponent-0",
                  "content": VcsContentId
                },
                "title": "genericUiComponent"
              }
            ]
          }
        ]
      },
      "openPopouts": []
    }

  let reviewConfig = jsonNodeToResolvedConfig(focusReviewPanels(layoutNode))
  if not reviewConfig.isNil:
    data.ui.resolvedConfig = reviewConfig
  else:
    cerror "onStartDeepReview: could not build the DeepReview layout"

  # Create UI components from the resolved layout config.  This walks the GL
  # config tree and instantiates each component.  The VCS panel detects
  # deepReviewActive and shows changed files; editor tabs get diff decorations.
  data.createUIComponents()

  # THE SESSION THE PANES RENDER, created here as `onNoTrace` creates it, and
  # in the same place: after `createUIComponents` (whose components the
  # routine subscribes) and before `tryInitLayout` (whose GoldenLayout factory
  # mounts the panel-host panes into the containers it makes).
  # `configureSessionMiddleware` is what calls `panel_host.setPanelSession`
  # (through `bindWindowToSession`); until it runs, `mountPanel` holds every
  # container it is given. A dataset review
  # loads no recording and so never reaches `onTraceLoaded`, and this handler
  # used to skip the routine altogether — harmless while the review's panes
  # mounted themselves, but once Agent Activity, VCS and Files moved onto the
  # panel host they waited forever behind tabs with empty containers
  # (codetracer-pm issue 2026-10-22, "enter_submits_prompt.spec.ts never finds
  # the Agent Activity tab or its prompt box").  It runs without the two steps
  # that address a replay engine, since a dataset review has none; see
  # `configureSessionMiddleware`.
  configureSessionMiddleware(data.activeSession, withDebugger = false)

  data.ui.initEventReceived = true
  data.tryInitLayout()
  # The keyboard and the window's one pointer listener (`dom_pointer`), as
  # `onNoTrace` and `onInit` install them. A dataset review reaches neither,
  # and without them every press routed through the pointer keymap did
  # nothing in a review — its call and loop step buttons among them.
  configureShortcuts()
  collab_bridge.maybeAutoJoinFromStartOptions(data)

  # The review's first modified file is opened by `tryInitLayout` itself, as
  # soon as the GoldenLayout tree exists (DeepReview-GUI.md §7 step 2).  It
  # cannot be done here: this message can arrive before the document has
  # finished loading, and `data.ui.layout` is then still nil.


proc onFilenamesLoaded(
    sender: js,
    response: jsobject(
      filenames=seq[string])) =

  data.services.debugger.paths = response.filenames

  data.refreshCommandPaletteFileIndex()
  # THE SECOND INDEX, which this handler never refreshed. `paths` has just been
  # REPLACED, so anything derived from it is stale by definition — and it is
  # `services.search.pathsPrepared`, not the command-palette one, that
  # `renderer.onCommandSearch` reads for the `open` verb. Refreshing one of the
  # two left deleted files offerable and new files invisible.
  data.refreshSearchServiceIndex()

  data.redraw()

proc onSymbolsLoaded(
    sender: js,
    response: jsobject(
      symbols=seq[Symbol])) =

  if data.ui.commandPalette.isNil:
    discard data.makeCommandPaletteComponent()
  if data.ui.commandPalette.isNil or data.ui.commandPalette.interpreter.isNil:
    return

  data.ui.commandPalette.interpreter.symbols = JsAssoc[cstring, seq[Symbol]]{}
  data.ui.commandPalette.interpreter.symbolsPrepared = @[]

  for symbol in response.symbols:
    if not data.ui.commandPalette.interpreter.symbols.hasKey(symbol.name):
      data.ui.commandPalette.interpreter.symbols[symbol.name] = @[]

      # prepare file paths for fast search widh fuzzysort
      data.ui.commandPalette.interpreter.symbolsPrepared.add(fuzzysort.prepare(cstring(symbol.name)))

    # It's possible to have the same symbol in different files
    var nameSymbols = data.ui.commandPalette.interpreter.symbols[symbol.name]
    nameSymbols.add(symbol)
    data.ui.commandPalette.interpreter.symbols[symbol.name] = nameSymbols

  data.redraw()

proc onMenuAction(sender: js, response: jsobject(action=ClientAction)) =
  let f = data.actions[response.action]
  if not f.isNil:
    f(nil)


proc filesystemLoadErrorOf(response: JsObject): cstring {.importjs:
  "(function(r){ return r != null && typeof r.error === 'string' ? r.error : ''; })(#)".}
  ## The ``error`` of a ``filesystem-loaded`` / ``filesystem-category-loaded``
  ## payload, or ``""`` when the payload carries a tree.  The index process
  ## sends one or the other (``index/traces.sendFilesystem``).

proc onFilesystemLoaded(
  sender: js,
  response: jsobject(
    folders=CodetracerFile)) =
  # The root load's answer: a tree, or why there is none.  Either one ends
  # the pane's "Loading..." (GitHub #785).
  let loadError = filesystemLoadErrorOf(response.toJs)
  if loadError.len > 0:
    data.services.editor.filesystem = nil
    data.services.editor.filesystemLoadError = loadError
  else:
    data.services.editor.filesystem = response.folders
    data.services.editor.filesystemLoadError = cstring""
  filesystem.refreshIsoNimFilesystemPanel()
  # The edit-mode topbar reads the same tree for its project listing: a
  # replay session's sources arrive here, after the session has started.
  debug_toolbar.refreshEditToolbar()
  # Keep the Ctrl+P file index in sync with the freshly-loaded tree;
  # DB-trace backends that never emit the `filenames` event rely on this
  # to populate command-palette file search.
  data.refreshCommandPaletteFileIndex()
  data.redraw()

proc onFilesystemCategoryLoaded(
  sender: js,
  response: jsobject(
    category=cstring,
    folders=CodetracerFile)) =
  # Add a new category to the filesystem tree
  let loadError = filesystemLoadErrorOf(response.toJs)
  if loadError.len > 0:
    # A category that failed to load leaves an existing tree as it is; with
    # no tree yet it is the pane's answer, as in `onFilesystemLoaded`.
    if data.services.editor.filesystem.isNil:
      data.services.editor.filesystemLoadError = loadError
  elif data.services.editor.filesystem.isNil:
    # If no filesystem exists yet, just use this as the root
    data.services.editor.filesystem = response.folders
  else:
    # Add the category as a sibling to existing filesystem
    # We need to create a new root that contains both categories
    var newRoot = CodetracerFile(
      text: cstring"Files",
      children: @[],
      state: js{opened: true},
      index: 0,
      parentIndices: @[],
      original: CodetracerFileData(
        text: cstring"Files",
        path: cstring""))

    # Add existing workspace as first child
    newRoot.children.add(data.services.editor.filesystem)
    # Add trace files category as second child
    newRoot.children.add(response.folders)

    data.services.editor.filesystem = newRoot
  filesystem.refreshIsoNimFilesystemPanel()
  data.redraw()

proc onLoadFolderEditMode(
  sender: js,
  response: jsobject(folderPath=cstring)) =
  # Load a folder in edit mode (from welcome screen)
  # This triggers a reload similar to how `ct edit <path>` works
  # For now, we send a request to the index process to load the folder
  data.ipc.send "CODETRACER::init-edit-mode", js{ folder: response.folderPath }

proc onLaunchConfigsLoaded(
  sender: js,
  response: jsobject(configs=seq[FrontendLaunchConfig])) =
  ## Store launch configs and reconstruct the menu to include them
  data.ui.launchConfigs = response.configs
  # Reconstruct menu - webTechMenu now includes launch configs automatically
  data.ui.menuNode = data.webTechMenu(cstring"CodeTracer")
  data.refreshCommandPaletteMenuIndex()
  if not data.ui.menu.isNil:
    data.ui.menu.requestMenuRender()
  data.redraw()

proc onUpdatePathContent(
  sender: js,
  response: jsobject(
    content=CodetracerFile,
    nodeId=cstring,
    nodeIndex=int,
    nodeParentIndices=seq[int])) =
  # Keep the old jstree path alive for any remaining legacy hosts, but
  # do not let its absence abort the service-cache update that feeds the
  # IsoNim filesystem renderer.
  try:
    let tree = jqFind(".filesystem").jstree(true)
    if not tree.isNil:
      let parent = tree.get_node(response.nodeId)
      var children = parent.children.to(seq[cstring])

      if children.len > 0:
        var deletedItems = 0
        for i in 0..<children.len:
          tree.delete_node(children[i - deletedItems])
          deletedItems += 1

      if response.content.children.len > 0:
        for child in response.content.children:
          tree.create_node(response.nodeId, child)
  except:
    discard

  # update component state.  `nodeForPathContent` checks the indices
  # against the answer's path before trusting them (see its doc).
  let contentPath =
    if response.content.original.path.isNil: ""
    else: $response.content.original.path
  var node = filesystem.nodeForPathContent(
    data.services.editor.filesystem,
    response.nodeParentIndices,
    response.nodeIndex,
    contentPath)
  if node.isNil:
    # The tree was replaced (a new root load) while the request was in
    # flight; the folder it answers is no longer shown.
    return
  node[] = response.content[]
  filesystem.refreshIsoNimFilesystemPanel()
  # A reload after a Files-pane Create, Rename or Delete brings the folder's
  # sub-folders back as stubs; the ones the user had expanded load again.
  filesystem.loadExpandedStubsBelow(node)


proc onUpdateTrace(sender: js, response: jsobject(trace=Trace)) =
  data.trace = response.trace
  syncLanguageServersWithWindowRecordings()
  requestSessionTabsRender(data)
  data.ui.readOnly = false
  let oldPaths = data.services.debugger.paths
  let oldTags = data.services.editor.tags
  let oldFilesystem = data.services.editor.filesystem
  let oldSave = data.save

  data.services.editor.tags = oldTags
  # TODO initDataTable = true
  data.services.debugger.paths = oldPaths
  data.services.editor.filesystem = oldFilesystem
  data.save = oldSave
  data.switchToDebug()
  redrawAll()


proc onNoTrace(
    sender: js,
    response: jsobject(
      path=cstring,
      lang=Lang,
      layout=js,
      home=cstring,
      startOptions=StartOptions,
      bypass=bool,
      helpers=Helpers,
      config=Config,
      filenames=seq[string],
      filesystem=CodetracerFile,
      functions=seq[Function],
      save=Save)) {.async.} =

  data.trace = nil
  data.ui.readOnly = false
  data.startOptions = response.startOptions
  # The welcome screen's Open Folder hands the folder over as `path`. A
  # `ct edit <file>` launch sends the FILE as `path` (and as
  # `startOptions.name`, which opens it), with its folder already in
  # `startOptions.folder` (`index/args`) — the project is that folder
  # (Edit-Mode-Toolbar.md EMT-D34), so a file never replaces it.
  if data.startOptions.edit and response.path.len > 0 and
     (data.startOptions.name.isNil or data.startOptions.name.len == 0 or
      data.startOptions.name != response.path):
    data.startOptions.folder = response.path
  data.homedir = response.home
  data.services.debugger.paths = response.filenames
  data.services.debugger.functions = response.functions
  editModeLang =
    if data.startOptions.edit:
      editProjectLang(response.lang,
                      if seqIsNil(response.filenames): @[]
                      else: response.filenames)
    else: LangUnknown
  # The menu ticks the theme in force, so it needs the configuration.
  data.config = response.config
  data.ui.menuNode = data.webTechMenu(baseName(response.path))

  # A NEW PROJECT ASKS FOR LSP AGAIN.
  #
  # `lspStarted` had exactly one writer — `editor.ensureEditorLspStarted`,
  # which sends `CODETRACER::start-lsp` and sets the flag to `true` on the very
  # next line, without waiting to learn whether anything started — and exactly
  # one reader, the guard in that same proc. Nothing anywhere set it back to
  # `false`, and `data` is one module-level global that outlives every project
  # open, so the flag meant "we asked once, ever" while being read as "LSP is
  # available".
  #
  # Two consequences, and the first is the worse one. If the first attempt
  # failed — `lsp_bridge.startLspBridge` has a `CatchableError` arm, a language
  # server can be missing, a port can be taken — no editor in any project could
  # ever retry for the lifetime of the window, and the only recovery was the
  # full `location.reload()` behind "Reconnect". Hover, go-to-definition and
  # completion simply stopped working, silently, with nothing on screen saying
  # why. Second, a project opened after that inherited the same false
  # assurance.
  #
  # Cleared HERE because `CODETRACER::no-trace` is the project-open door for
  # both first launch and opening a recent folder in a running window, so this
  # is the moment a fresh editor is about to mount and can ask again. It is not
  # a claim that the bridges were torn down: `onStartLsp` starts them through
  # `startLspBridge`, which carries its own per-kind idempotency guard, so
  # asking a second time when they are already up is a no-op rather than a
  # duplicate.
  data.lspStarted = false
  syncLanguageServersWithWindowRecordings()

  hideWelcomeScreenSurface()

  # REBUILT, NOT APPENDED TO. These four loops used to live here inline and
  # only ever added; opening a second project left the first project's files
  # and functions in the palette. See `refreshSearchServiceIndex`.
  data.refreshSearchServiceIndex()

  data.services.editor.filesystem = response.filesystem
  # READ BEFORE THE ASSIGNMENT, and that ordering is the whole of it.
  # `response.layout` still carries the layout's declared `20%` / `25%`
  # strings; the moment GoldenLayout loads it those become the renormalised
  # `44.44` / `55.56` that fill the row, and the space the layout meant to
  # leave for the editor is no longer visible anywhere. Measured, on the
  # deployed `/noir`: the file tree and the editor split the window 50/50
  # because the editor's container was created with no size at all.
  #
  # Both platforms reach this line with the same value — `index/config.
  # loadEditLayoutConfig`'s output on the desktop, `ui/web_entry_surface.
  # noirStudioEditLayout`'s in a browser — so the fix is one call site rather
  # than one per host.
  data.ui.editorAreaPercent =
    max(0, unclaimedTopLevelPercent(cast[js](response.layout)))
  data.ui.resolvedConfig = cast[GoldenLayoutResolvedConfig](response.layout)
  data.config.flow.realFlowUI = loadFlowUI(data.config.flow.ui)
  data.save = response.save
  data.save.fileMap = JsAssoc[cstring, int]{}
  for i, file in data.save.files:
    data.save.fileMap[file.path] = i
  # Use the configured theme from user settings
  loadTheme(data.config.theme)
  # data.tabManager.tabs = JsAssoc[cstring, TabInfo]{}
  # data.tabManager.tabList = @[]
  data.startOptions.screen = false
  data.startOptions.loading = false
  requestSessionTabsRender(data)

  data.ui.initEventReceived = true

  # Create UI components if not already created (needed for menu, status bar, etc.)
  # This must happen before tryInitLayout since layout initialization uses these components
  data.createUIComponents()
  # WHICH EDITOR PANES DID THE RESTORED LAYOUT JUST NAME?
  #
  # Read HERE, immediately after the walk that creates them and before anything
  # opens a tab of its own, so the list is exactly "panes that came from the
  # stored layout" and cannot pick up a tab this startup opened. Each is a
  # container with no `tabInfo` — see the long note in `utils.openNewEditorView`
  # — and the loop after `waitForLayoutGround` below is what asks for its source.
  var restoredEditorTabs: seq[cstring] = @[]
  for editorName, _ in data.ui.editors:
    restoredEditorTabs.add(editorName)
  data.refreshCommandPaletteMenuIndex()
  data.refreshCommandPaletteFileIndex()

  # This tab's session — an edit session has one too: its panes' ViewModels
  # (Files, the editor, the toolbar) are the session's.
  configureSessionMiddleware(data.activeSession, initializeDebugger = false)

  # Check if coming from welcome screen (where layout was already initialized)
  let wasFromWelcomeScreen = not data.ui.layout.isNil

  # If layout already exists (e.g., from welcome screen), reload it with the new config
  if wasFromWelcomeScreen:
    try:
      data.swapLayout(data.ui.resolvedConfig)
    except:
      cerror "onNoTrace: failed to reload layout: " & getCurrentExceptionMsg()
  else:
    data.tryInitLayout()

  # Edit-mode startup has already loaded the edit layout. Avoid the generic
  # switchToEdit path here because it clears live layout components and is
  # meant for toggling an already-running debug session into edit mode.
  data.ui.mode = EditMode
  data.setEditorsReadOnlyState(false)
  # AN EDIT SESSION HAS STARTED, so the topbar is composed for it now: the
  # mode was assigned directly above rather than through `switchToEdit`, and
  # `configureSessionMiddleware` bound the toolbar ViewModel before it, while the
  # mode still read Debug. Without this the topbar kept the stepping controls
  # on every `ct edit` launch (#812). The listing is the tree assigned above.
  debug_toolbar.syncTopbarToMode()

  # The welcome/new-tab handoff can reuse already-mounted panel instances.
  # Resync the panels against the freshly loaded edit-mode services so the
  # Files and VCS panes reflect the selected folder immediately; a mounted
  # VCS pane follows its ViewModel, which the refresh resyncs.
  filesystem.refreshIsoNimFilesystemPanel()
  for _, component in data.ui.componentMapping[Content.VCS]:
    vcs.resetAndRefreshVCS(VCSComponent(component))

  # Open the file AFTER layout is initialized. Folder edit mode has no
  # explicit path, so seed the editor from the indexed project files instead
  # of leaving the workspace looking blank.
  var filenameStrings: seq[string] = @[]
  for filename in response.filenames:
    filenameStrings.add($filename)
  let requestedEditPath =
    if data.startOptions.edit:
      $data.startOptions.name
    else:
      $response.path
  let initialEditPath =
    cstring(chooseInitialEditPath(requestedEditPath, filenameStrings,
                                  data.startOptions.edit))
  if initialEditPath.len > 0:
    if await waitForLayoutGround(data):
      data.openTab(initialEditPath, ViewSource) # , response.lang)
    else:
      # Not a silent skip. Opening a tab against a layout that never arrived
      # throws out of `openNewLayoutContainer` and leaves the editor pane
      # missing with nothing in the page to say why — which is what shipped
      # for one load. Saying so costs a line and makes the next report
      # actionable.
      cerror "edit-mode: GoldenLayout did not become ready within 5s; " &
        "the editor was not opened for " & $initialEditPath
  elif data.startOptions.edit and data.startOptions.folder.len == 0:
    # ISSUE #735 — "NEW FILE". Edit mode with no project folder and no file to
    # open is this feature and nothing else, on either platform:
    #
    #   * `index/traces.onNewFile` sends `folder: ""` deliberately; every other
    #     desktop route into edit mode sends the folder it opened.
    #   * `ui/web_entry_surface.newFileNoTracePayload` sends `folder: ""` for
    #     the same reason; `templateNoTracePayload` sends the project root.
    #
    # NO CLI LAUNCH CAN REACH IT, and the guarantee is `index/args.parseArgs`
    # SETTING `data.startOptions.folder = electronprocess.cwd()` BEFORE it
    # reads a single argument. `ct edit <path>` then overwrites that with the
    # containing directory, and `ct edit` with the argument missing errors and
    # `break`s — leaving the cwd default in place, not an empty string. Both
    # ends of that are load-bearing: delete the default and a malformed
    # `ct edit` starts landing here.
    #
    # So the branch is reached by exactly the two call sites that mean it, and
    # the alternative — a flag on the payload — would be a second statement of
    # the same fact, free to disagree with `folder`.
    #
    # WHAT IT REPLACES IS NOT NOTHING. Before this, that state mounted edit mode
    # with an empty editor area and no way to type in it: no tab, no Monaco, and
    # a Files pane over an empty tree. An untitled buffer is the least a "start
    # writing code" entry point can be.
    if await waitForLayoutGround(data):
      data.openNewTab()
    else:
      cerror "edit-mode: GoldenLayout did not become ready within 5s; " &
        "the new empty file was not opened"

  # AND FILL THE TABS THE RESTORED LAYOUT BROUGHT BACK.
  #
  # Reported as *"initially the editor has all files already opened as tab, but
  # the tabs are not populated; I need to close the tabs and re-open the files
  # to properly load their content"*. Measured on the deployed `4e9cff5ae` at
  # `/noir/demo`, on a reload with `CODETRACER_MODE_LAYOUT_EDIT` in
  # localStorage: five tabs in the strip, `hasMonaco == false` on every one of
  # them, zero source models in `monaco.editor.getModels()`, and no `.view-lines`
  # in any editor container — beside a file tree and a CONSTRAINTS pane that
  # were both correct.
  #
  # `openTab` is the same call the tree's click handler and the line above make,
  # so a restored tab is filled by exactly the path that fills a fresh one; the
  # `hasKey` check keeps it off the tab startup already opened, whose
  # `TabInfo(loading: true)` is written before `openNewEditorView`'s first await.
  # This is deliberately not a new loader: the visitor's workaround proved the
  # content was reachable and the editor could show it, so the fix is to make
  # the request, not to add a second way of answering it.
  if restoredEditorTabs.len > 0:
    if await waitForLayoutGround(data):
      for restoredName in restoredEditorTabs:
        if not data.services.editor.open.hasKey(restoredName):
          data.openTab(restoredName, ViewSource)
    else:
      cerror "edit-mode: GoldenLayout did not become ready within 5s; " &
        "the restored tabs were left unpopulated (" &
        $restoredEditorTabs.len & ")"
  let ext = toCLang(response.lang)
  # for i, file in data.save.files:
    # if i < TAB_LIMIT:
      # if ($file.path).endsWith(ext):
        # data.openTab(file.path, cstring"", 0, response.lang)
      # else:
        # data.openTab(file.path, cstring"", 0, LangUnknown)
    # else:
      # remember those and be able to load them on ctrl+page etc
      # TODO
      # discard

  # ASK FOR THE NS9 PANES' DATA once the layout exists, so the panes are
  # mounted by the time an answer arrives. Sent for an EDIT session only: a
  # replay session is looking at a recording, and "which tests does this
  # workspace have" is a question about a workspace.
  if data.startOptions.edit:
    # `tab` names the asking tab, and comes back on both answers, so they
    # reach that tab's Test Results and Constraints whichever tab is on
    # screen when they arrive (`ns9PanesTarget`).
    data.ipc.send "CODETRACER::ns9-panes",
      js{ folder: data.startOptions.folder, tab: int(data.activeSession.id) }

  configureShortcuts()
  collab_bridge.maybeAutoJoinFromStartOptions(data)
  redrawAll()
  if not data.ui.layout.isNil:
    data.ui.layout.updateSize()
  else:
    updateNativeLayoutSize()
  discard windowSetTimeout(proc =
    redrawAll()
    if not data.ui.layout.isNil:
      data.ui.layout.updateSize()
    else:
      updateNativeLayoutSize(), 1_000)
  discard windowSetTimeout(proc = redrawAll(), 5_000)
  # sometimes stuff isn't rendered and it needs redraw

proc invalidPath(data: Data, fieldName: cstring, message: cstring) =
  let formValidator = data.ui.welcomeScreen.newRecord.formValidator
  let capitalizedField = capitalize(fieldName)
  formValidator.toJs[&"valid{capitalizedField}"] = false
  formValidator.toJs[&"invalid{capitalizedField}Message"] = message

proc recordPath(data: Data, path: cstring, fieldName: cstring) =
  if not data.ui.welcomeScreen.newRecord.isNil:
    data.ui.welcomeScreen.newRecord.toJs[$(fieldName)] = path
    let formValidator = data.ui.welcomeScreen.newRecord.formValidator
    let capitalizedField = capitalize(fieldName)
    formValidator.toJs[&"valid{capitalizedField}"]= true
    formValidator.toJs[&"invalid{capitalizedField}Message"] = cstring""
    data.ui.welcomeScreen.requestWelcomeScreenRender()

proc onRecordPath(
  sender: js,
  response: jsobject(
    execPath=cstring,
    fieldName=cstring)) =

    data.recordPath(response.execPath, response.fieldName)

proc onPathValidated(
  sender: js,
  response: jsobject(
    execPath=cstring,
    isValid=bool,
    fieldName=cstring,
    message=cstring)) =
  if not response.isValid:
    data.invalidPath(response.fieldName, response.message)
    data.ui.welcomeScreen.requestWelcomeScreenRender()
  else:
    data.recordPath(response.execPath, response.fieldName)

proc onSuccessfulRecord(
  sender: js,
  response: jsobject()) =
  ## A build/record run finished.
  ##
  ## Releasing the re-record latch is the first thing done here and in
  ## `onFailedRecord`: those two messages are the only reports the index sends
  ## for a launched recording, and until one arrives the next Ctrl+R is
  ## refused so two recorders cannot run against one build directory
  ## (issue #603).
  data.noteReRecordFinished()
  if not data.ui.welcomeScreen.isNil and
      not data.ui.welcomeScreen.newRecord.isNil:
    data.ui.welcomeScreen.newRecord.status.kind = RecordSuccess
    data.ui.welcomeScreen.requestWelcomeScreenRender()
  else:
    data.viewsApi.successMessage(cstring"Recording finished. Reloading trace...")

proc onFailedRecord(
  sender: js,
  response: jsobject(errorMessage=cstring)) =
  ## A build/record run failed.
  ##
  ## The notification is unconditional.  Routing the message *only* into the
  ## new-record form's status meant that any user who had ever opened "Record
  ## new trace" got zero feedback from a failed re-record: `welcomeScreen` is
  ## created once at startup and never cleared, and `newRecord` stays non-nil
  ## once the form has been opened, so the form is usually hidden while it
  ## silently absorbs the error (issue #603).
  ##
  ## The latch has to be released on the failure path too, or one failed
  ## re-record locks the feature out for the rest of the session.
  data.noteReRecordFinished()
  data.viewsApi.errorMessage(response.errorMessage)
  if not data.ui.welcomeScreen.isNil and
      not data.ui.welcomeScreen.newRecord.isNil:
    data.ui.welcomeScreen.newRecord.status.kind = RecordError
    data.ui.welcomeScreen.newRecord.status.errorMessage = response.errorMessage
    data.ui.welcomeScreen.requestWelcomeScreenRender()

proc onLoadingTrace(
  sender: js,
  response: jsobject(trace=Trace)) =
  if data.backgroundPreparingSession or
     (not data.activeSession.isNil and data.activeSession.calmSubTabLoad):
    return
  data.ui.welcomeScreen.announceWelcomeLoad(response.trace)

proc onFailedDownload(
  sender: js,
  response: jsobject(errorMessage=cstring)
) =
  data.ui.welcomeScreen.newDownload.status.kind = RecordError
  data.ui.welcomeScreen.newDownload.status.errorMessage = response.errorMessage
  data.ui.welcomeScreen.requestWelcomeScreenRender()

proc onBugReportResult(
  sender: js,
  response: jsobject(ok = bool, reference = cstring, message = cstring)
) =
  # Help → Report a problem: the main process's answer to the send.
  if not data.ui.status.isNil:
    data.ui.status.onBugReportResult(
      response.ok, response.reference, response.message)

proc onSuccessfulDownload(
  sender: js,
  response: jsobject()
) =
  data.ui.welcomeScreen.newDownload.status.kind = RecordSuccess
  data.ui.welcomeScreen.requestWelcomeScreenRender()

proc onWelcomeScreen(
  sender: js,
  response: jsobject(
    home=cstring,
    layout=js,
    startOptions=StartOptions,
    config=Config,
    recentTraces=seq[Trace],
    recentFolders=seq[RecentFolder],
    recentTransactions=seq[StylusTransaction]
  )
) =
  clog "welcome_screen: on welcome screen"
  # TODO: remove unnecessary rows
  data.trace = nil
  data.ui.readOnly = false
  data.startOptions = response.startOptions
  data.homedir = response.home
  data.services.debugger.paths = @[]
  data.ui.resolvedConfig = cast[GoldenLayoutResolvedConfig](response.layout)
  data.config = response.config
  data.config.flow.realFlowUI = loadFlowUI(data.config.flow.ui)
  data.recentTraces = response.recentTraces
  data.recentFolders = response.recentFolders
  data.stylusTransactions = response.recentTransactions
  loadTheme(data.config.theme)
  configureShortcuts()
  collab_bridge.maybeAutoJoinFromStartOptions(data)

  if data.ui.welcomeScreen.isNil:
    discard data.makeWelcomeScreenComponent()
  data.ui.welcomeScreen.syncLegacyWelcomeScreenIntoVM()

  # THE CAPTION BAR'S MODEL, before the first layout (issue #884). `onInit`
  # and `onNoTrace` make the menu component in `createUIComponents()`, and
  # every other entry sets the navigation menu's model (`onTraceLoaded`,
  # `onNoTrace`, `onStartShellUi`); this route did neither. Without the
  # component `ensureSharedRenderers` skips the menu shell
  # (`if not data.ui.menu.isNil`), so no window buttons were drawn; without
  # `menuNode` the shell shows no navigation menu (`ui/menu.buildMenuShellModel`,
  # `showNavigation`). See `session_switch.ensureLaunchCaptionModel` and
  # `GUI/Welcome-And-Sessions/Welcome-Screen.md` § "The caption bar over a
  # welcome screen". On macOS building the program menu also hands it to the
  # OS menu bar (`webTechMenu` -> `registerMenu`).
  data.ensureLaunchCaptionModel(data.webTechMenu(cstring"CodeTracer"))
  # As every other writer of `menuNode` does; a no-op while the palette is
  # not made yet.
  data.refreshCommandPaletteMenuIndex()

  data.ui.initEventReceived = true
  data.tryInitLayout()

proc onRecentItems(
  sender: js,
  response: jsobject(
    recentTraces=seq[Trace],
    recentFolders=seq[RecentFolder],
    recentTransactions=seq[StylusTransaction]
  )
) =
  ## Fill the recent-traces / recent-folders cache on startup paths that never
  ## render the welcome screen themselves (issue #568).
  ##
  ## `onWelcomeScreen` above is the only other writer of these fields, and it
  ## only ever runs when CodeTracer was launched *into* the welcome screen.
  ## Started with `ct run <program>`, the process reached the session tab bar's
  ## "+" button with `data.recentTraces` still empty, and
  ## `ui/welcome_screen.nim:syncLegacyWelcomeScreenIntoVM` mirrored that empty
  ## list into `WelcomeScreenVM` — the Recent Traces panel of the new tab was
  ## blank while the identical click after a welcome-screen launch listed them.
  ##
  ## Only the cache is written here: rendering is not forced, so this cannot
  ## draw the welcome surface over a live debugging session.  When a welcome
  ## screen component already exists (an empty tab is open), its ViewModel is
  ## re-synced so a visible, already-mounted panel picks the lists up
  ## reactively.
  clog "welcome_screen: on recent items"
  data.recentTraces = response.recentTraces
  data.recentFolders = response.recentFolders
  data.stylusTransactions = response.recentTransactions
  if not data.ui.welcomeScreen.isNil:
    data.ui.welcomeScreen.syncLegacyWelcomeScreenIntoVM()

proc onNewNotification(sender: js, notification: Notification) =
  data.viewsApi.showNotification(notification)

proc onCtInstallStatus(sender: js, status: (cstring, cstring)) =
  if status[0] == cstring"ok":
    data.viewsApi.successMessage($(status[1]))
  else:
    data.viewsApi.errorMessage($(status[1]))

proc setMonacoModelLanguage(model: JsObject, language: cstring)
  {.importjs: "monaco.editor.setModelLanguage(#, #)".}

proc onSavedAs(sender: js, response: jsobject(name=cstring, path=cstring)) =
  ## The renderer side of `index/files.onSaveUntitled`'s success path.
  ##
  ## `response.name` is the untitled placeholder (`#untitled{N}`);
  ## `response.path` is the destination the user chose.
  ##
  ## Key design constraint: GoldenLayout captured `editorPathForTab = "#untitled{N}"`
  ## in the tab's click handler at creation time (layout.nim §"container.on tab").
  ## That closure fires `data.services.editor.active = "#untitled{N}"` on every
  ## subsequent click and cannot be patched.  We therefore keep
  ## `data.ui.editors["#untitled{N}"]` pointing to the SAME editor object so the
  ## status-bar lookup by `active` still finds it.  The save path uses
  ## `services.editor.open` (not `active`), so we move only that map to the new
  ## key to avoid a second save of the same file (issue #836).
  let untitledName = response.name
  let newPath = response.path
  if data.services.editor.open.hasKey(untitledName):
    data.services.editor.open[newPath] = data.services.editor.open[untitledName]
    data.services.editor.open[newPath].untitled = false
    data.services.editor.open[newPath].changed = false
    data.services.editor.open[newPath].name = newPath
    data.services.editor.open[newPath].path = newPath
    data.services.editor.open[newPath].lang = fromPath(newPath)
    discard jsDelete(data.services.editor.open[untitledName])
  try:
    if data.ui.editors.hasKey(untitledName):
      let editor = data.ui.editors[untitledName]
      # Register under the new path WITHOUT deleting the old key: the GoldenLayout
      # click handler still fires with the old key (see note above), so both must
      # find the same editor object.
      data.ui.editors[newPath] = editor
      let newLang = fromPath(newPath)
      editor.path = newPath
      editor.name = newPath
      editor.lang = newLang
      if not editor.tabInfo.isNil:
        editor.tabInfo.untitled = false
        editor.tabInfo.changed = false
        editor.tabInfo.name = newPath
        editor.tabInfo.path = newPath
        editor.tabInfo.lang = newLang
      # Register the new path in the Find-in-Files index.
      if not data.services.search.paths.hasKey(newPath):
        data.services.search.pathsPrepared.add(fuzzysort.prepare(newPath))
        data.services.search.paths[newPath] = true
      # Update the GoldenLayout tab label (the same steps onSavedFile takes).
      var tokens = rsplit($newPath, {'/'}, maxsplit=1)
      var label = $newPath
      if tokens.len >= 2:
        label = tokens[1]
      if not editor.contentItem.isNil:
        editor.contentItem.setTitle(cstring(label))
        editor.contentItem.config.componentState.label = newPath
        editor.contentItem.config.componentState.fullPath = newPath
      # Re-colour the Monaco model for the new file extension.
      let langId = cstring(toCLang(newLang))
      if not editor.monacoEditor.isNil:
        let model = editor.monacoEditor.toJs.getModel()
        if not model.isNil:
          setMonacoModelLanguage(model, langId)
  except:
    cerror "saved-as: could not update editor tab for " &
      $newPath & ": " & getCurrentExceptionMsg()
  checkPendingReRecord(data)
  build.checkPendingDesktopBuild()

proc onSavedFile(sender: js, response: jsobject(name=cstring)) =
  if data.services.editor.open.hasKey(response.name):
    data.services.editor.open[response.name].changed = false
    data.services.editor.open[response.name].lastSyncedSource =
      data.services.editor.open[response.name].source
  # The editor-chrome updates below touch GoldenLayout internals
  # (`contentItem.config.componentState`) that are not guaranteed to exist for
  # every tab.  They must never be able to stop `checkPendingReRecord` from
  # running: that call is the *only* thing that drains a queued re-record
  # request, and a throw here left the request armed forever (issue #603).
  try:
    if data.ui.editors.hasKey(response.name):
      let editor = data.ui.editors[response.name]
      if not editor.tabInfo.isNil:
        editor.tabInfo.changed = false
        editor.tabInfo.lastSyncedSource = editor.tabInfo.source
      editor.name = response.name
      if not data.services.search.paths.hasKey(response.name):
        data.services.search.pathsPrepared.add(fuzzysort.prepare(response.name))
        data.services.search.paths[response.name] = true
      # editor.contentItem (GoldenTab) is never assigned and is always nil;
      # the real tab is at editor.layoutItem.tab.  Its title is reset through
      # `setEditorTabTitle`, the one writer of editor tab titles, as text and in
      # the same form the layout gives it (a Windows path included).
      if not editor.layoutItem.isNil and not editor.layoutItem.tab.isNil:
        setEditorTabTitle(editor.layoutItem.tab.titleElement, response.name)
      if not editor.contentItem.isNil:
        editor.contentItem.config.componentState.label = response.name
        editor.contentItem.config.componentState.fullPath = response.name
  except:
    cerror "saved-file: could not refresh the editor tab for " &
      $response.name & ": " & getCurrentExceptionMsg()
  checkPendingReRecord(data)

  # A SAVE CAN ADD OR REMOVE A TEST, so the catalog it was derived from is now
  # stale — and everything downstream of it with it: the Test Results pane's
  # rows, and the editor gutter's run controls.
  #
  # THIS IS THE LOOP THE FEATURE EXISTS FOR. "Write a test, run it" is the
  # first thing anyone does, and without this the new `#[test]` gets no gutter
  # control and no row until the tab is reloaded — a product that visibly did
  # not notice what the user just wrote.
  #
  # Re-ASKED rather than re-derived here. `installTemplatePaneHost` parses the
  # project's own sources with the same parser the `ct test` provider uses, and
  # a second derivation in the renderer would be a second answer that can
  # disagree with the pane's. The Electron host answers the same message the
  # same way, so this works on both platforms without a branch.
  #
  # Edit sessions only, matching the send site in `onNoTrace`: "which tests does
  # this workspace have" is a question about a workspace, and a replay session
  # is looking at a recording.
  if data.startOptions.edit:
    # `tab` names the asking tab, and comes back on both answers, so they
    # reach that tab's Test Results and Constraints whichever tab is on
    # screen when they arrive (`ns9PanesTarget`).
    data.ipc.send "CODETRACER::ns9-panes",
      js{ folder: data.startOptions.folder, tab: int(data.activeSession.id) }
    # AND THE EDIT-MODE TOOLBAR, for the same reason and from the same event.
    # Its inputs are the project LISTING — a save can add the `Nargo.toml`
    # that `projectKinds` recognises — and the mode and the wasm registry.
    # `EditToolbarModel` is a value, so none of those reach a toolbar already
    # mounted; `installEditModeToolbar`'s own comment claimed it was "called on
    # every install and after every save" and it had one call site, in a
    # one-shot startup block.
    debug_toolbar.refreshEditToolbar()
  # THE RECORDINGS' TABS THAT SHOW THE PANE describe the same project, so they
  # measure again too, as a native window does on a save.
  constraints.remeasureRecordingTabs()

  data.redraw()

proc onSaveFileError(sender: js, response: jsobject(name=cstring, error=cstring)) =
  ## The main process could not write a buffer to disk.
  ##
  ## This message had no subscriber at all: the buffer stayed dirty, a queued
  ## re-record request stayed armed with nothing left to answer it, and the
  ## user was told nothing (issue #603).
  cerror "save-file-error: " & $response.name & ": " & $response.error
  data.viewsApi.errorMessage(
    cstring("Could not save " & $response.name & ": " & $response.error))
  data.noteReRecordSaveOutcome(failed = true)
  build.clearPendingDesktopBuild()
  data.redraw()

proc saveAllFiles*(data: Data): Future[void] =
  var promise = newPromise[void] do (resolve: proc: void):
    var input = ""

    var i = 0
    var changed: seq[TabInfo]
    for name, tab in data.services.editor.open:
      if tab.changed:
        input.add(&"<label for=tab-{i}>{name}</label><input type=checkbox name=tab-{i} />")
        i += 1
        changed.add(tab)

    if i > 0:
      vex.dialog.open(js{
        message: cstring"",
        input: cstring(&"close: files changed, save?\n{input}"),
        buttons: @[
          vex.dialog.buttons.YES, vex.dialog.buttons.NO
        ],
        callback: proc (checkbox: JsAssoc[cstring, cstring]) =
          if cast[bool](checkbox) == false:
            return
          for name, check in checkbox:
            let i = ($name)[4 .. ^1].parseInt
            if check == cstring"on":
              data.saveFiles(changed[i].name)
            changed[i].changed = false
          resolve()
      })
    else:
      resolve()
  return promise

proc closeAllTabsAfterSave*(data: Data) {.locks: 0.} =
  for id, editorComponent in (data.ui.componentMapping)[Content.EditorView]:
    try:
      # get editor component layout item
      let layoutItem = editorComponent.layoutItem
      let parentContentItem = layoutItem.parent

      # remove component layout item
      if parentContentItem.contentItems.len > 1:
        layoutItem.remove()
      else:
        parentContentItem.remove()

    except Exception as e:
      # maybe removed already
      data.viewsApi.warnMessage(&"warn: {e.msg}")

proc exit*(data: Data) {.async.} =
  await data.saveAllFiles()
  ipc.send "CODETRACER::close-app", js{}

proc closeAllFiles*(data: Data) {.async.} =
  await data.saveAllFiles()
  data.closeAllTabsAfterSave()

proc onClose*(data: Data) =
  discard data.exit()

proc onOpenTraceInTabReady*(sender: js, response: jsobject(traceId=cstring)) =
  ## Handler for the "tab" newTracePolicy.  When a second `ct` instance
  ## sends its trace to the existing window, this handler creates a new
  ## session tab and triggers the trace load.  M-REC-3:
  ## ``response.traceId`` carries a UUIDv7 recording-id string; the JS
  ## IPC field name ``traceId`` is preserved as wire format (M-REC-5
  ## territory).
  let recordingId = response.traceId
  clog "open-trace-in-tab-ready: creating new session and loading recording " & $recordingId
  createNewSession(data)
  # After creating the session, send the load-recent-trace IPC so the
  # main process starts the replay backend for the new trace.
  data.ipc.send cstring"CODETRACER::load-recent-trace", js{traceId: recordingId}

proc onOpenEditFolderInTabReady*(
    sender: js,
    response: jsobject(folderPath=cstring)) =
  ## Handler for the "tab" newTracePolicy.  When a second `ct edit <path>`
  ## invocation delegates to the existing window, open a new session tab and
  ## initialize it with the requested workspace folder.
  clog "open-edit-folder-in-tab-ready: creating new session and loading folder " &
    $response.folderPath
  createNewSession(data)
  data.ipc.send cstring"CODETRACER::init-edit-mode",
    js{folder: response.folderPath}

proc onTraceLoadError*(sender: js, response: jsobject(error=cstring, preserveLoading=bool)) =
  ## Handler for trace loading errors (e.g. from the Trace Macro action).
  ## Displays the error message to the user via the views API.
  let errorMsg = response.error
  if data.backgroundPreparingSession or
     (not data.activeSession.isNil and data.activeSession.calmSubTabLoad):
    # Calm same-workspace sub-tab load failed: mark the sub-tab failed without
    # disturbing the visible workspace or mounting any welcome overlay.
    let failedSession = data.activeSession
    let failedIdx = findSessionIndex(data, failedSession)
    failedSession.subTabState = cstring"failed"
    failedSession.subTabError = errorMsg
    failedSession.calmSubTabLoad = false
    failedSession.calmSubTabReadyScheduled = false
    if failedIdx >= 0:
      destroyBackgroundSessionContainer(failedIdx)
    cwarn "trace-load-error (calm sub-tab): " & errorMsg
    requestSessionTabsRender(data)
    # Surface the error toast on the parent workspace's visible viewsApi.
    var notifySession: ReplaySession = nil
    if failedSession.parentSessionId >= 0:
      for s in data.sessions:
        if not s.isNil and int(s.id) == failedSession.parentSessionId:
          notifySession = s
          break
    if not notifySession.isNil and not notifySession.viewsApi.isNil:
      notifySession.viewsApi.errorMessage(errorMsg)
    elif not data.viewsApi.isNil:
      data.viewsApi.errorMessage(errorMsg)
    return
  # Welcome actions optimistically show a loading overlay before IPC. A
  # refused request in another tab must become retryable, while a second
  # click in the active load's own tab must leave its overlay intact. The
  # welcome ViewModel decides both, and whether a hidden welcome component
  # behind a replay is concerned at all.
  if not data.ui.welcomeScreen.isNil:
    data.ui.welcomeScreen.refuseWelcomeLoad(errorMsg, response.preserveLoading)
  cwarn "trace-load-error: " & errorMsg
  # `data.viewsApi` is nil when the tab's pipeline has not yet initialised
  # (e.g. a native / C trace whose replay worker refused before the DAP
  # handshake completed).  Without the guard the call throws and the handler
  # exits silently — the user sees neither the loading overlay clear nor any
  # message (issue #689).
  if not data.viewsApi.isNil:
    data.viewsApi.errorMessage(errorMsg)

proc onReviewDatasetRead*(sender: js,
    response: jsobject(anchorId=cstring, datasetPath=cstring, kind=cstring,
                       ok=bool, message=cstring, fileCount=int,
                       commit=cstring, dataset=DeepReviewData)) =
  ## AA-3 — the main process answered a request from an evidence card
  ## (`index/review_dataset.onOpenReviewDataset`).
  ##
  ## Two shapes, one channel, because both carry the same fact — what is at
  ## that path — and the panel has to record it either way.  Even the *open*
  ## request lands its shape first: if the dataset vanished between the
  ## inspection and the click, the card must stop offering the affordance and
  ## start saying why, which is §2.1.1's "a dataset that no longer exists says
  ## so when selected, rather than entering an empty review".
  let datasetPath = $response.datasetPath
  if datasetPath.len == 0:
    return
  agent_activity.applyAgentActivityEvidenceDataset(
    datasetPath,
    if response.ok:
      EvidenceDataset(
        state: edsReady,
        fileCount: response.fileCount,
        commit: $response.commit)
    else:
      EvidenceDataset(state: edsUnavailable, message: $response.message))
  if not response.ok or response.kind != cstring"open":
    return
  if response.dataset.isNil:
    # `ok` with no payload would silently enter an empty review, which is the
    # outcome §2.1.1 names as the thing to avoid.
    cerror "review-dataset-read: open answered without a dataset for " &
      datasetPath
    return
  # The ordinary review-entry path from here on: publish the dataset where
  # every launch path publishes it, then the one host entry point.
  vcs.openReviewDataset(data, response.dataset)

# ---------------------------------------------------------------------------
# NS9's two panes, filled by whichever host this build has
#
# ONE MESSAGE, TWO HOSTS, and that is the point rather than an implementation
# detail. `CODETRACER::ns9-panes` asks "what tests does this project have, and
# what does its circuit cost". The Electron index answers it by running the
# `ct test` Noir provider in-process and `nargo info --json` as a subprocess;
# `ui/web_entry_surface.installTemplateHost` answers it for the bundled
# template out of the bundle. The renderer cannot tell which answered, which is
# what keeps the panes CodeTracer's rather than the studio's
# (`Planned-Features/Noir-Studio.md` §3).
# ---------------------------------------------------------------------------

var noirTestRunCounter = 0
  ## Which wasm test run this is, for `TestEvent.runId`.
  ##
  ## A counter and not a timestamp: `runId` is only ever compared for equality
  ## within one stream, and `test_run_summary_vm.ingestTestEvent` fills it from
  ## the first event it sees. A clock would make two runs in the same
  ## millisecond indistinguishable, which is exactly what a double-click does.

proc ns9PanesTarget(response: JsObject): ReplaySession =
  ## The tab an ns9-panes answer is for: the one its `tab` names
  ## (`ReplaySession.id`, sent with the request and echoed by
  ## `index/ns9_panes.onNs9Panes` and `ui/web_entry_surface`), while it is
  ## still open — or the tab on screen, for an answer that names none.
  if not response.isNil and not response["tab"].isUndefined and
      not response["tab"].isNull:
    let tab = response["tab"].to(int)
    for session in data.sessions:
      if not session.isNil and int(session.id) == tab:
        return session
  data.activeSession

proc onNs9PanesCatalog(
    sender: js,
    response: jsobject(catalog=cstring, absence=cstring)) =
  ## The project's test catalog, in `contracts.toJson`'s shape — into the
  ## Test Results ViewModel of the tab that asked.
  test_results.initTestResultsVM()
  let testsVM = testResultsVMOf(ns9PanesTarget(response.toJs))
  if testsVM.isNil:
    return
  let absence = $response.absence
  testsVM.setRunAbsence(absence)
  # Test-Results-Pane.md §9.3: the folder's `replay-open-in`, sent with its
  # tests (absent from an answer the web arm composes).
  let openIn = response.toJs[cstring"replayOpenIn"]
  if not openIn.isUndefined and not openIn.isNull:
    let (known, policy) = parsePolicyWord($openIn.to(cstring))
    if known:
      testsVM.setOpenSetting(policy)
  let raw = $response.catalog
  if raw.len == 0:
    return
  try:
    testsVM.setCatalog(
      testCatalogFromJson(parseJson(raw)))
    # THE EDITOR'S RUN CONTROLS COME FROM THIS CATALOG, and nothing sequences
    # its arrival against a file being opened. An editor that opened first read
    # an empty catalog, took the fallback branch, and would never have
    # re-derived — `addTestActions` is not called again for a file already
    # open. This is the moment the answer changes, so this is where the gutter
    # is re-derived.
    editor.refreshEditorTestControls(data)
  except CatchableError:
    # A catalog that will not parse is a host fault, and the pane must not
    # pretend the project has no tests because of it — that is the reading
    # `absence` exists to make impossible.
    cerror "ns9-panes: the test catalog did not parse: " &
      getCurrentExceptionMsg()
    testsVM.setRunAbsence(
      "The host sent a test catalog this build could not read.")

proc onNs9PanesConstraints(
    sender: js,
    response: jsobject(info=cstring, provenance=cstring, absence=cstring)) =
  ## `nargo info --json`, verbatim, or a stated reason there is none — into
  ## the Constraints ViewModel of the tab that asked, with the sources its
  ## rows are placed against (PLAT-62).
  constraints.initConstraintsVM()
  let constraintsVM = constraintsVMOf(ns9PanesTarget(response.toJs))
  if constraintsVM.isNil:
    return
  let absence = $response.absence
  if absence.len > 0:
    constraintsVM.setAbsence(absence)
    return
  let rawSources = response.toJs[cstring"sources"]
  if not rawSources.isUndefined and not rawSources.isNull:
    constraintsVM.setSources(
      constraints.sourcesFromJson($rawSources.to(cstring)))
  let totals = parseNargoInfoJson($response.info, $response.provenance)
  # The browser's host answers with the bundled counts alone: it has no listing
  # to say anything about, and the pane says totals are what it holds.
  let listing = response.toJs[cstring"listing"]
  if listing.isUndefined or listing.isNull:
    constraintsVM.setReport(totals)
  else:
    constraints.setMeasuredReport(constraintsVM, totals,
      $listing.to(cstring), $response.toJs[cstring"artefact"].to(cstring))

# ---------------------------------------------------------------------------
# THE DESKTOP TEST-RUNNER HOST
#
# `GUI/Core-Panes/Test-Results-Pane.md` §4. The web arm's equivalent lives
# inside `startWebRenderer` below, which the desktop never enters — which is
# why, before this, every desktop Run-test click armed a spinner nothing could
# stop and left the pane exactly as it was (issue #748).
#
# The host itself is `viewmodel/viewmodels/desktop_test_host.nim`, with its two
# effects injected, so *does a run that started reach `endRun`, and does the
# editor get told* is assertable in a headless lane. Installed at the bottom of
# this file, in the `if inElectron:` block; nil in every other build, which is
# what the guards below read.
# ---------------------------------------------------------------------------

var desktopTestRunHost: DesktopTestHost

proc saveReplayOpenIn(data: Data; policy: TraceOpenPolicy) =
  ## The palette's **Tests: Open Recordings in …** (§9.3): the edit session's
  ## folder's `replay-open-in`, written by the main process
  ## (`index/replay_open_in.onReplayOpenInSave`), answered by
  ## `CODETRACER::replay-open-in` (`onReplayOpenIn`).
  let folder = data.startOptions.folder
  let workspace = if folder.isNil or folder.toJs.isUndefined: "" else: $folder
  if workspace.len == 0:
    data.viewsApi.warnMessage(cstring(replayOpenNoWorkspaceText()))
    return
  data.ipc.send cstring"CODETRACER::replay-open-in-save",
    js{workspace: cstring(workspace), policy: cstring($policy)}

proc viewGeneratedCAtCaret(data: Data) =
  ## The View menu's **View Generated C Source**: the active editor's caret,
  ## through the Generated Code Listing operation
  ## (`generated_code.showGeneratedCode`, target `nim.c`).
  let active = data.services.editor.active
  if not data.ui.editors.hasKey(active):
    data.viewsApi.warnMessage(cstring(
      "View Generated C Source: there is no file in the editor"))
    return
  let editor = data.ui.editors[active]
  if not ($editor.path).endsWith(".nim"):
    data.viewsApi.warnMessage(cstring("View Generated C Source: " &
      ($editor.path).extractFilename & " is not a Nim source"))
    return
  generated_code.showGeneratedCode(data, editor.path, editor.caretLine(),
                                   "nim.c")

proc runNimTraceInActiveEditor(data: Data; action: NimTraceAction) =
  ## The palette's **Nim: Trace … at Cursor** entries and the
  ## `editor.trace-*` chords (`client_actions`): the active editor's caret,
  ## traced through the shared ViewModel (`editor.runNimTraceAtCaret`).
  let active = data.services.editor.active
  if not data.ui.editors.hasKey(active):
    data.viewsApi.warnMessage(cstring(nimTraceLabelOf(action) &
                                      ": there is no file in the editor"))
    return
  data.ui.editors[active].runNimTraceAtCaret(action)

proc runTestFromPalette(data: Data; policy: TraceOpenPolicy) =
  ## The palette's **Tests: Run** / **Tests: Run in Current Tab** (§9.3):
  ## the pane's selected test, recorded and opened where the command says
  ## (`TestResultsVM.runTestIn`, through this window's host).
  if desktopTestRunHost.isNil or desktopTestRunHost.vm.isNil:
    data.viewsApi.warnMessage(cstring(NoRecorderHostText))
    return
  let vm = desktopTestRunHost.vm
  let why = vm.runSelectedTestIn(policy)
  if why.len > 0:
    data.viewsApi.warnMessage(cstring(why))
  else:
    data.viewsApi.infoMessage(cstring(
      vm.runTestStartedText(vm.selectedTestId.val, policy)))

proc runProgramIn(data: Data; policy: TraceOpenPolicy) =
  ## The project's Run (Edit-Mode-Toolbar.md §9.4): the modified editors
  ## written first (EMT-D17 — the main process waits for the writes before
  ## it records), then the project's program recorded by the main process
  ## and opened by this window's host where §9.1 places it. The toolbar's
  ## Run passes the setting (inverted while Ctrl is held); the palette pair
  ## passes its own destination.
  if desktopTestRunHost.isNil or desktopTestRunHost.vm.isNil:
    data.viewsApi.warnMessage(cstring(NoProgramRouteText))
    return
  let run = debug_toolbar.lastEditToolbarRun()
  if run.enabled and not desktopTestRunHost.programRunning:
    # EMT-D17, as the toolbar's Build saves (`desktop_edit_toolbar`): every
    # modified editor written first; the main process waits for the writes.
    data.saveFiles()
  let why = desktopTestRunHost.runProgramIn(policy, run)
  if why.len > 0:
    data.viewsApi.warnMessage(cstring(why))
  else:
    data.viewsApi.infoMessage(cstring(
      desktopTestRunHost.programRunStartedText(policy)))

proc onProgramRunSettled(sender: js,
                         response: jsobject(recordingId=cstring,
                                            errorMessage=cstring)) =
  ## `index/traces.onRunProgram` answered — on EVERY one of its exits.
  if desktopTestRunHost.isNil:
    return
  desktopTestRunHost.settleDesktopProgramRun(
    recordingId = (if response.recordingId.isNil: ""
                   else: $response.recordingId),
    errorMessage = (if response.errorMessage.isNil: ""
                    else: $response.errorMessage))

# THE VERIFICATION PANE'S RUN (`ui/verification`'s host,
# `index/verification_runner`, Verification-Payload-Contract-v1.md §11): the
# main process runs the project's declared Verno action and answers with these
# four; the pane's VM is the window's, so none of them is routed to a tab.

proc onVerificationRunning(sender: js, response: js) =
  verification.noteDesktopVerificationRunning()

proc onVerificationOutput(sender: js,
                          response: jsobject(stream=cstring, data=cstring)) =
  verification.noteDesktopVerificationOutput(
    if response.stream.isNil: "stdout" else: $response.stream,
    if response.data.isNil: "" else: $response.data)

proc onVerificationExit(sender: js, response: js) =
  let code = response["code"]
  verification.settleDesktopVerification(
    if code.isNull or code.isUndefined: none(int) else: some(code.to(int)),
    cancelled = not response["cancelled"].isUndefined and
                response["cancelled"].to(bool))

proc onVerificationFailedToStart(sender: js,
                                 response: jsobject(reason=cstring)) =
  verification.failDesktopVerification(
    if response.reason.isNil: "could not start" else: $response.reason)

proc onReplayOpenIn(sender: js,
                    response: jsobject(workspace=cstring, policy=cstring,
                                       error=cstring)) =
  ## The main process wrote (or could not write) a workspace's
  ## `replay-open-in`: the pane's destination follows, and the window says so.
  let error = if response.error.isNil: "" else: $response.error
  if error.len > 0:
    data.viewsApi.warnMessage(cstring("could not remember " &
                                      ReplayOpenSettingName & ": " & error))
    return
  let (ok, policy) = parsePolicyWord($response.policy)
  if not ok:
    return
  if not desktopTestRunHost.isNil:
    desktopTestRunHost.vm.setOpenSetting(policy)
  data.viewsApi.infoMessage(cstring(replayOpenSetNote($response.workspace,
                                                      policy)))

proc sessionIndexOfId(data: Data; id: int): int =
  ## The strip position of the tab whose `ReplaySession.id` is `id`, or -1.
  for i, s in data.sessions:
    if not s.isNil and int(s.id) == id:
      return i
  -1

proc testSubTabLabelOf(vm: TestResultsVM; testId: string): tuple[kind, label: string] =
  ## Derive the sub-tab kind and descriptive label for a test or project run
  ## opened from the Tests pane or editor test action.
  if testId.startsWith(ProgramRunKeyPrefix):
    let tail = testId[ProgramRunKeyPrefix.len .. ^1]
    let base = cleanPathBaseName(tail)
    return (kind: "trace", label: if base.len > 0: base else: "Run")
  if not vm.isNil:
    for item in vm.catalog.val:
      if item.id == testId and item.name.len > 0:
        return (kind: "test", label: "Test: " & item.name)
  let sep = testId.rfind("::")
  let name = if sep >= 0 and sep + 2 < testId.len: testId[sep + 2 .. ^1] else: testId
  (kind: "test", label: if name.len > 0: "Test: " & name else: "Test")

proc desktopPlaceTestRecording(data: Data; vm: TestResultsVM;
                               testId, recordingId: string;
                               policy: TraceOpenPolicy): string =
  ## Test-Results-Pane.md §9.5 + Multi-Window-Tab-Management.md §"Same-workspace
  ## trace sub-tabs" ON THE DESKTOP: test `testId`'s recording placed by the
  ## shared rule (`placeTestRecording`).
  ##
  ##   * a new trace in the active workspace (`ttpNewTab`) — opens calmly as a
  ##     same-workspace sub-tab (`createBackgroundSubTabSession`) with an inline
  ##     loading indicator and `calmLoad: true`, keeping Files/VCS/Editor calm;
  ##   * the test's own tab/sub-tab, already showing it (`ttpShowTab`) — switched to;
  ##   * a tab/sub-tab replaced in place (`ttpReplaceTab`) — stops its previous
  ##     replay and reloads into that slot (staying calm in-place when it is a
  ##     same-workspace sub-tab).
  ##
  ## The edit session the pane lives in is never the one replaced (rule 3):
  ## the host told the pane it is not replaceable (`setCurrentTab`).
  var place = vm.placeTestRecording(testId, recordingId, policy)
  var at = if place.kind == ttpNewTab: -1
           else: data.sessionIndexOfId(place.tab)
  if place.kind != ttpNewTab and at < 0:
    vm.forgetTestTab(place.tab)
    place = TestTabPlacement(kind: ttpNewTab, tab: -1)
  var placedSessionId = -1
  let (subKind, subLabel) = testSubTabLabelOf(vm, testId)
  case place.kind
  of ttpShowTab:
    switchSession(data, at)
    placedSessionId = int(data.sessions[at].id)
  of ttpReplaceTab:
    let replaced = data.sessions[at]
    placedSessionId = int(replaced.id)
    if replaced.replayId >= 0:
      data.ipc.send cstring"CODETRACER::close-replay-session",
        js{"replayId": replaced.replayId}
    if replaced.parentSessionId >= 0:
      replaced.subTabKind = cstring(subKind)
      replaced.subTabLabel = cstring(subLabel)
      replaced.subTabState = cstring"loading"
      replaced.subTabError = cstring""
      replaced.calmSubTabLoad = true
      replaced.calmSubTabReadyScheduled = false
      requestSessionTabsRender(data)
      data.ipc.send cstring"CODETRACER::load-recent-trace",
        js{traceId: cstring(recordingId), tab: int(replaced.id), calmLoad: true}
    else:
      switchSession(data, at)
      data.openRecordingById(recordingId)
  of ttpNewTab:
    if data.sessions.len > 0 and not data.activeSession.isNil:
      let subSession = createBackgroundSubTabSession(
        data, data.activeSession, cstring(subKind), cstring(subLabel))
      placedSessionId = int(subSession.id)
      data.ipc.send cstring"CODETRACER::load-recent-trace",
        js{traceId: cstring(recordingId), tab: int(subSession.id), calmLoad: true}
    else:
      createNewSession(data)
      placedSessionId = int(data.activeSession.id)
      data.ipc.send cstring"CODETRACER::load-recent-trace",
        js{traceId: cstring(recordingId)}
  if placedSessionId >= 0:
    vm.noteTestTab(testId, placedSessionId, recordingId)
  ""

proc onTestRunSettled(
    sender: js,
    response: jsobject(recordingId=cstring, recordedAt=cstring,
                       errorMessage=cstring)) =
  ## `index/traces.onRunTest` answered — on EVERY one of its exits.
  ##
  ## This is the message the desktop never had. `CODETRACER::failed-record`
  ## carries only the error arm, is sent by every recording and build failure
  ## in `index/traces.nim`, and the Test Results pane subscribes to none of it;
  ## a settle keyed on it would fire for re-records that have nothing to do
  ## with a test.
  debug_toolbar.settleToolbarTestRun($response.errorMessage == "")
  if desktopTestRunHost.isNil:
    return
  desktopTestRunHost.settleDesktopTestRun(
    recordingId = $response.recordingId,
    recordedAtText = $response.recordedAt,
    errorMessage = $response.errorMessage)

proc onTestSuiteSettled(
    sender: js,
    response: jsobject(events=cstring, exitCode=int, stderr=cstring,
                       errorMessage=cstring)) =
  ## `index/traces.onRunTestSuite` answered — on EVERY one of its exits.
  ##
  ## The whole-suite run's settle (`GUI/Core-Panes/Test-Results-Pane.md`
  ## §4.3, §5): what `ct-test --events` wrote, the exit status, the runner's
  ## stderr, and the main process's own sentence when the run could not be
  ## started. Everything about what that MEANS is decided by the host's
  ## `settleDesktopSuiteRun`, which a headless suite asserts; this only
  ## unpacks the IPC payload, defensively, because a field the main process
  ## did not send arrives as `undefined`.
  if desktopTestRunHost.isNil:
    return
  let events = if response.events.isNil: "" else: $response.events
  let stderrText = if response.stderr.isNil: "" else: $response.stderr
  let errorMessage =
    if response.errorMessage.isNil: "" else: $response.errorMessage
  let exitCode =
    if response.toJs[cstring"exitCode"].isUndefined: -1
    else: response.exitCode
  desktopTestRunHost.settleDesktopSuiteRun(
    eventsText = events, exitCode = exitCode,
    stderrText = stderrText, errorMessage = errorMessage)

macro uiIpcHandlers*(namespace: static[string], messages: untyped): untyped =
  let ipc = ident("ipc")
  let data = ident("data")
  result = nnkStmtList.newTree()
  for message in messages:
    var fullMessage: NimNode
    var handler: NimNode
    var messageCode: NimNode
    if message.kind == nnkStrLit:
      fullMessage = (namespace & $message).newLit
      handler = (("on-" & $message).toCamelCase).ident
      # FOR THE TAB IT ANSWERS (`tab_answer_routing.deliverTabAnswer`): now, if
      # that is the tab on screen or the answer names none; when that tab is
      # next shown, if it is hidden; never, if it has closed.
      messageCode = quote:
        `ipc`["on"].call(`ipc`, `fullMessage`) do (sender: js, answer: js):
          deliverTabAnswer(`data`, cstring(`fullMessage`), answer, proc() =
            discard functionAsJS(`handler`).call(jsUndefined, sender, answer))
    else:
      # a:t => b
      # echo message.treerepr
      fullMessage = (namespace & $(message[0])).newLit
      var elements: seq[NimNode]
      if message[1][0][2].kind == nnkIdent:
        elements.add(message[1][0][2])
      else:
        for element in message[1][0][2]:
          elements.add(element)
      let response = ident("response")
      var handlers = nnkStmtList.newTree()
      let temp = message[1][0][1]
      for element in elements:
        if element.repr != "ui":
          let service = element
          let name = (("on-" & $(message[0])).toCamelCase).ident
          handler = quote:
            discard functionAsJS(`data`.services.`service`.`name`).call(jsUndefined, `data`.services.`service`, `response`)
        else:
          let name = (("on-" & $(message[0])).toCamelCase).ident
          let nameLit = newLit($name)
          handler = quote:
            # var i = 0
            # while true:
            #   # echo i
            #   if i == `data`.ui.list.len or i > 50:
            #     break
            #   var component = `data`.ui.list[i]
            # THE TAB THE MESSAGE IS FOR (`ipcUiTarget`), not
            # necessarily the one on screen.
            for content, map in ipcUiTarget(`data`, `fullMessage`).ui.componentMapping:
              for id, component in map:
                # echo "=> component for content ", content, " with id ", id
                # echo "  method  ", `nameLit`
                # EDIT: now mostly middleware/`self.api.subscribe` is needed/used!
                discard component.`name`(cast[`temp`](`response`))
        handlers.add(handler)
      messageCode = quote:
        `ipc`["on"].call(`ipc`, `fullMessage`) do (sender: js, `response`: js):
          echo "-> received: ", `fullMessage`
          # For the tab it answers, as above.
          deliverTabAnswer(`data`, cstring(`fullMessage`), `response`, proc() =
            `handlers`)
      # echo messageCode.repr
    result.add(messageCode)
  # echo result.repr

# ---------------------------------------------------------------------------
# APPLY EDIT & HOT-RELOAD (`ClientAction.aApplyEditAndReload`)
#
# The in-app half of the apply-edit -> HCR reload path. The renderer's whole job
# here is to ASK and to SURFACE: it does not compile anything, does not talk to
# the coordinator, and does not decide whether an edit is acceptable. The main
# process runs the project's apply-edit command and hands back exactly what that
# command reported, and every answer it can give — applied, refused by name,
# refused with a remedy, or "this command is not configured here" — ends up in
# front of the user.
#
# That last clause is the point of routing a refusal through the UI at all. A
# hot-reload tool that declines an edit and says so only in a log leaves whoever
# is standing at the screen with a flame that did not change and no reason why.
# ---------------------------------------------------------------------------

var hcrLiveEditOverlay: kdom.Element = nil
  ## The Scene-1 live-edit panel while it is open, or `nil`.
  ##
  ## Declared here, above `onHcrApplyEditEnded`, because that proc writes the
  ## provider's answer into it and Nim needs the declaration first. The panel's
  ## own procs are below the result handler.
var hcrLiveEditTimer: JsObject = nil
  ## The pending debounced publication, or `nil`.

proc applyEditAndReload*(actionData: JsObject) =
  ## Ask the main process to apply a source/parameter edit to the running
  ## process through the HCR path, with no restart.
  ##
  ## The edit comes from `actionData.edit` when a caller supplies one. There is
  ## deliberately no default here: resolving one belongs to the main process,
  ## which is the side that can read the environment, and an empty edit is
  ## reported back as a named refusal rather than being turned into some edit
  ## nobody asked for.
  var edit = cstring""
  if not actionData.isNil and not actionData.toJs.edit.isNil:
    edit = cast[cstring](actionData.toJs.edit)
  data.viewsApi.infoMessage(cstring"Apply Edit & Hot-Reload: asking the HCR provider…")
  data.ipc.send "CODETRACER::hcr-apply-edit", js{edit: edit}

var hcrRunningEdit: cstring = nil
  ## The edit whose command runs now, or `nil`: a file's path or a typed text.

proc onHcrApplyEditStarted(sender: js, response: js) =
  ## The apply-edit command started. `onHcrApplyEditEnded` with `ran` follows.
  hcrRunningEdit = if response.edit.isNil: cstring"" else: cast[cstring](response.edit)
  setHcrLiveEditStatus(hcrLiveEditOverlay, cstring"applying…", hcrRunningEdit)

proc onHcrApplyEditEnded(sender: js, response: js) =
  ## Show the answer in the panel, if it is open. The notifications of
  ## `onHcrApplyEditResult` go away by themselves; this stays until there is
  ## something newer. It names no tab, because the window has one panel.
  ##
  ## An edit that never ran leaves the running one alone.
  if cast[bool](response.ran):
    hcrRunningEdit = nil
  let status = if response.status.isNil: cstring"" else: cast[cstring](response.status)
  let surfaceRow = if response.surfaceRow.isNil: cstring"" else: cast[cstring](response.surfaceRow)
  let message = if response.message.isNil: cstring"" else: cast[cstring](response.message)
  let remedy = if response.remedy.isNil: cstring"" else: cast[cstring](response.remedy)
  setHcrLiveEditStatus(hcrLiveEditOverlay, status,
    cstring(
      (if surfaceRow.len > 0: "(" & $surfaceRow & ") " else: "") & $message &
      (if remedy.len > 0: "  REMEDY: " & $remedy else: "")))

proc onHcrApplyEditResult(sender: js, response: js) =
  ## Surface what the apply-edit command reported.
  ##
  ## `status` is the command's own named outcome and is shown verbatim, because
  ## the names are the vocabulary the edit-surface documentation uses and an
  ## operator who is shown "failed" has not been told which mistake they made.
  ## `surfaceRow` names the documented edit-surface row when the refusal maps
  ## onto one, and `remedy` is shown as its own notification when the provider
  ## supplied one — the Mesa quiescence refusal is the case that matters, since
  ## its remedy is a change to how the target was launched and nothing about the
  ## edit can fix it.
  let status = if response.status.isNil: cstring"" else: cast[cstring](response.status)
  let surfaceRow = if response.surfaceRow.isNil: cstring"" else: cast[cstring](response.surfaceRow)
  let message = if response.message.isNil: cstring"" else: cast[cstring](response.message)
  let remedy = if response.remedy.isNil: cstring"" else: cast[cstring](response.remedy)
  var text = cstring""
  if status == cstring"applied":
    text = cstring("Apply Edit & Hot-Reload: applied — " & $message)
    data.viewsApi.successMessage(text)
  elif status == cstring"nothing-to-reload":
    # A saved file that changes no running code is not a failure.
    text = cstring("Apply Edit & Hot-Reload: nothing to reload — " & $message)
    data.viewsApi.infoMessage(text)
  else:
    var head = "Apply Edit & Hot-Reload refused: " & $status
    if surfaceRow.len > 0:
      head.add(" (" & $surfaceRow & ")")
    text = cstring(head & " — " & $message)
    data.viewsApi.errorMessage(text)
  if remedy.len > 0:
    data.viewsApi.warnMessage(cstring("Apply Edit & Hot-Reload remedy: " & $remedy))

# ---------------------------------------------------------------------------
# THE SCENE-1 LIVE-EDIT PANEL (`ClientAction.aToggleLiveEditPanel`)
#
# The input widget H4 deliberately did not build, and the reason it is a widget
# at all rather than a better command line: Scene 1's claim is not "an edit can
# be applied", which H4 already showed, but "the flame reshapes AS I TYPE".
# That is a claim about a loop, and a loop needs somewhere to type.
#
# The renderer's job is unchanged from H4's and is deliberately small: collect
# a string, send it, render the answer. It does not know what a knob is.
# ---------------------------------------------------------------------------

proc clearTimeoutJs(handle: JsObject) {.importjs: "clearTimeout(#)".}
proc setTimeoutJs(callback: proc (), ms: int): JsObject {.importjs: "setTimeout(#, #)".}

proc showHcrLiveEditIdle() =
  ## What the panel shows with nothing typed: the edit that is running, if any.
  if hcrRunningEdit.isNil:
    setHcrLiveEditStatus(hcrLiveEditOverlay, cstring"waiting",
      cstring"type a parameter edit, for example rise_speed=5.4")
  else:
    setHcrLiveEditStatus(hcrLiveEditOverlay, cstring"applying…", hcrRunningEdit)

proc hcrLiveEditPublish() =
  ## Publish whatever is currently in the field.
  ##
  ## An EMPTY field publishes nothing and says so in the panel. It is not routed
  ## through the command, because the command would refuse it `no-edit-given` —
  ## a correct answer to a question nobody meant to ask, and one that would
  ## fill the panel with refusals every time the user cleared the box.
  let edit = hcrLiveEditValue(hcrLiveEditOverlay)
  if edit.len == 0:
    showHcrLiveEditIdle()
    return
  setHcrLiveEditStatus(hcrLiveEditOverlay, cstring"applying…", edit)
  applyEditAndReload(js{edit: edit})

proc hcrLiveEditScheduleFromTyping() =
  ## Debounce. Every keystroke cancels the pending publication and starts the
  ## clock again, so a burst of typing produces ONE edit at the end of it.
  ##
  ## Without this, `rise_speed=5.4` is fourteen edits, each a clang++ invocation
  ## and a publication into the running process, and the flame walks through
  ## every prefix that happens to parse. That is not "reshapes as you type"; it
  ## is a queue.
  if not hcrLiveEditTimer.isNil:
    clearTimeoutJs(hcrLiveEditTimer)
  hcrLiveEditTimer = setTimeoutJs(proc () =
    hcrLiveEditTimer = nil
    hcrLiveEditPublish(), HcrLiveEditDebounceMs)

proc closeHcrLiveEditPanel() =
  if hcrLiveEditOverlay.isNil:
    return
  if not hcrLiveEditTimer.isNil:
    clearTimeoutJs(hcrLiveEditTimer)
    hcrLiveEditTimer = nil
  hcrLiveEditOverlay.toJs.remove()
  hcrLiveEditOverlay = nil

proc openHcrLiveEditPanel() =
  ## Open the panel if it is not already open. IDEMPOTENT, deliberately.
  ##
  ## `aLaunchUnderHcr` opens the panel as a side effect of starting a session,
  ## and a toggle used for that would CLOSE the panel of a user who had already
  ## opened it — taking the surface the launch's own status line is about to be
  ## written into with it.
  if not hcrLiveEditOverlay.isNil:
    return
  let overlay = buildHcrLiveEditPanel()
  hcrLiveEditOverlay = overlay
  let input = overlay.toJs.querySelector(cstring"[data-hcr-live-edit-input]")
  if not input.isNil:
    input.addEventListener(cstring"input", proc (ev: JsObject) =
      hcrLiveEditScheduleFromTyping())
    # ENTER publishes immediately. Waiting out the debounce after a deliberate
    # keypress reads as the tool having missed it.
    input.addEventListener(cstring"keydown", proc (ev: JsObject) =
      if cast[cstring](ev.key) == cstring"Enter":
        if not hcrLiveEditTimer.isNil:
          clearTimeoutJs(hcrLiveEditTimer)
          hcrLiveEditTimer = nil
        hcrLiveEditPublish()
      elif cast[cstring](ev.key) == cstring"Escape":
        closeHcrLiveEditPanel())
  let applyButton = overlay.toJs.querySelector(cstring"[data-action='apply']")
  if not applyButton.isNil:
    applyButton.addEventListener(cstring"click", proc (ev: JsObject) =
      hcrLiveEditPublish())
  let closeButton = overlay.toJs.querySelector(cstring"[data-action='close']")
  if not closeButton.isNil:
    closeButton.addEventListener(cstring"click", proc (ev: JsObject) =
      closeHcrLiveEditPanel())
  kdom.document.body.appendChild(overlay)
  showHcrLiveEditIdle()
  if not input.isNil:
    input.focus()

proc toggleHcrLiveEditPanel*(actionData: JsObject) =
  ## Open the panel, or close it if it is already open.
  if not hcrLiveEditOverlay.isNil:
    closeHcrLiveEditPanel()
  else:
    openHcrLiveEditPanel()

# ---------------------------------------------------------------------------
# LAUNCH UNDER LIVE EDIT (`ClientAction.aLaunchUnderHcr`)
#
# The half of the Scene-1 loop the product did not have. The two actions above
# publish edits into a session; this one CREATES the session, by starting the
# coordinator and then starting the configured program with its HCR agent
# pointed at it. The order is the feature: the in-target agent dials out once,
# at process start, so a coordinator that arrives afterwards has nothing to
# accept for the life of that process. See `index/hcr_launch.nim` and
# `The-Flame-Demo-Spec.md` §2.5.
#
# What the program IS comes from the project's `.vscode/launch.json` — the same
# file this product already reads for "record this program" — so the demo's
# launch is checked in beside the demo rather than exported into one shell.
# ---------------------------------------------------------------------------

proc launchUnderHcr*(actionData: JsObject) =
  ## Ask the main process to launch the configured target under HCR.
  ##
  ## The panel is opened FIRST and left open: it is where every answer this can
  ## produce is going to be written, including the four named ways a launch can
  ## fail, and a failure reported into a surface that does not exist yet is a
  ## failure nobody reads.
  var name = cstring""
  if not actionData.isNil and not actionData.toJs.name.isNil:
    name = cast[cstring](actionData.toJs.name)
  openHcrLiveEditPanel()
  setHcrLiveEditStatus(hcrLiveEditOverlay, cstring"launching",
    cstring"starting the HCR coordinator and the program it patches…")
  data.viewsApi.infoMessage(cstring"Launch Under Live Edit: starting the HCR session…")
  data.ipc.send "CODETRACER::hcr-launch-target", js{name: name}

proc onHcrSessionStatus(sender: js, response: js) =
  ## Surface where the live-edit SESSION is — as distinct from where an EDIT is.
  ##
  ## Both land in the same status line, and that is on purpose: from the user's
  ## side there is one question ("can I edit this program right now, and if not
  ## why not"), and splitting its answer across two widgets would mean the
  ## interesting half is always in the other one. The names are the main
  ## process's own — `session-ready`, `hcr-agent-never-dialled`,
  ## `hcr-target-exited-early` — and are shown verbatim for the same reason the
  ## apply-edit command's are: they name which thing went wrong.
  let status = if response.status.isNil: cstring"" else: cast[cstring](response.status)
  let message = if response.message.isNil: cstring"" else: cast[cstring](response.message)
  let remedy = if response.remedy.isNil: cstring"" else: cast[cstring](response.remedy)
  let phase = if response.phase.isNil: cstring"" else: cast[cstring](response.phase)
  if phase == cstring"ready":
    data.viewsApi.successMessage(cstring("Live Edit: " & $message))
  elif phase == cstring"failed":
    data.viewsApi.errorMessage(cstring("Live Edit: " & $status & " — " & $message))
  else:
    data.viewsApi.infoMessage(cstring("Live Edit: " & $message))
  if remedy.len > 0:
    data.viewsApi.warnMessage(cstring("Live Edit remedy: " & $remedy))
  # The panel may not be open — the action opens it, but a session can also end
  # on its own, long afterwards, with the panel closed. `setHcrLiveEditStatus`
  # is a no-op on `nil`, so this is the one place the two cases need no branch.
  setHcrLiveEditStatus(hcrLiveEditOverlay, status,
    cstring($message & (if remedy.len > 0: "  REMEDY: " & $remedy else: "")))

proc wrapSendWithAskingTab(ipc: JsObject; askingTab: proc(): JsObject) {.importjs: """
(function (ipc, askingTab) {
  if (!ipc || ipc.__ctAskingTab || typeof ipc.send !== 'function') { return; }
  var send = ipc.send;
  ipc.__ctAskingTab = true;
  ipc.send = function (id, payload) {
    var rest = Array.prototype.slice.call(arguments, 2);
    // A COPY with the tab, never the caller's object: a payload a caller
    // keeps and sends again from another tab must not carry this one's.
    if (payload !== null && typeof payload === 'object' &&
        !Array.isArray(payload) && !('tab' in payload)) {
      var tab = askingTab();
      if (tab !== undefined) { payload = Object.assign({}, payload, {tab: tab}); }
    }
    return send.apply(this, [id, payload].concat(rest));
  };
})(#, #)""".}

proc stampAskingTab(data: Data) =
  ## EVERY REQUEST NAMES THE TAB THAT SENT IT. `data.ipc.send` adds a `tab`
  ## field — the shown tab's `ReplaySession.id`, which is the tab a request
  ## comes from: the user acts in the tab on screen — to each object payload
  ## that has none, and the main process hands it back on the answer
  ## (`index/tab_answers.nim`), which `deliverTabAnswer` then gives to that
  ## tab (`GUI/Multi-Window-Tab-Management.md` §Tab Behavior rules 1, 2, 6).
  ## A payload that already names its tab (`ns9-panes`) keeps it; a payload
  ## that is not an object (or none) is sent as it was.
  ##
  ## WHICH ANSWERS STAY WINDOW-SCOPED, and why — they carry no `tab`, so
  ## `deliverTabAnswer` gives them to the tab on screen:
  ##
  ## * `started`, `start-shell-ui`, `welcome-screen`: the window's handshake
  ##   and initial surface. Startup's session payloads (`init`, `no-trace`,
  ##   `start-deepreview`) name the first tab, id 0, so a switch during an
  ##   asynchronous startup cannot redirect them;
  ## * `recent-items`, `ct-install-status`, `keybindings`, `new-notification`,
  ##   `menu-action`, `close`, `reset-layout-done`: the window's own lists,
  ##   install state, key map, toasts, menu and lifecycle — one for every tab;
  ## * `change-file`, `reload-file`: the file watcher reporting a file changed
  ##   on disk, which concerns every tab that has the file open;
  ## * `hcr-session-status`: the main process runs ONE live-edit session
  ##   (`index/hcr_launch`), not one per tab;
  ## * `hcr-apply-edit-started`, `hcr-apply-edit-ended`: one command runs at a
  ##   time (`index/hcr_apply_edit`), and the window has one live-edit panel;
  ## * `replay-open-in`: a workspace's setting, written for the window's one
  ##   Test Results host (`Test-Results-Pane.md` §9.3);
  ## * `open-trace-in-tab-ready`, `open-edit-folder-in-tab-ready`: they ask
  ##   the window for a NEW tab, and the load that follows answers it as the
  ##   tab on screen;
  ## * `shell-session-message`: routed by the Shell pane's own id
  ##   (`ui/shell.onShellSessionMessage`);
  ## * `dap-receive-*`, `acp-*`: routed by their own ids — the DAP session id
  ##   (`event_helpers.deliverDapEvent`) and the ACP session id
  ##   (`agent_activity.componentBySessionId`);
  ## * the debugger's typed messages (`complete-move`, `updated-*`,
  ##   `build-*`, …): a tab's backend's events, routed by session
  ##   (`ipcUiTarget` for the build's).
  if data.isNil or data.ipc.isNil:
    return
  wrapSendWithAskingTab(data.ipc, proc(): JsObject =
    if data.sessions.len == 0 or data.activeSession.isNil: jsUndefined
    else: int(data.activeSession.id).toJs)

proc configureIPC(data: Data) =
  stampAskingTab(data)
  # The installed plugins' state and the hooks the key router, the status
  # bar and the palette read (`ui/plugin_panes`).
  installPluginUi(data.ipc.toJs,
    proc(): int =
      if data.sessions.len == 0 or data.activeSession.dapApi.isNil: -1
      else: data.activeSession.dapApi.sessionId,
    userBindsKey)
  pluginPaletteChanged = proc() = refreshCommandPaletteMenuIndex(data)
  layoutOf = proc(): JsObject =
    if data.ui.isNil or data.ui.layout.isNil: nil else: data.ui.layout.toJs
  when not defined(ctWeb):
    registerInitSessionHandler()
    registerWindowListHandler()
  uiIpcHandlers("CODETRACER::"):
    "hcr-apply-edit-started"
    "hcr-apply-edit-ended"
    "hcr-apply-edit-result"
    # H6 — where the live-edit SESSION is: launching, ready, or failed by name.
    "hcr-session-status"
    # "new-record-window"
    "record-path"
    "path-validated"
    "successful-record"
    "failed-record"
    "loading-trace"

    "trace-loaded"
    "update-trace"
    "start-shell-ui"
    "start-deepreview"

    "no-trace"
    "ns9-panes-catalog"
    "ns9-panes-constraints"
    # WHAT SETTLES A DESKTOP TEST RUN. See `onTestRunSettled` and
    # `GUI/Core-Panes/Test-Results-Pane.md` §5.
    "test-run-settled"
    # AND WHAT SETTLES A DESKTOP SUITE RUN (the pane's header ▶). See
    # `onTestSuiteSettled`.
    "test-suite-settled"
    # AND WHAT SETTLES THE PROJECT'S RUN (Edit-Mode-Toolbar.md §9.4). See
    # `onProgramRunSettled`.
    "program-run-settled"
    # Edit mode's View Generated C Source: the main process compiled the
    # edited Nim file to C (`index/nim_c_listing`). See
    # `generated_code.onNimCListingCompiled`.
    "nim-c-listing-compiled"
    # The Verification pane's run (`index/verification_runner`).
    "verification-running"
    "verification-output"
    "verification-exit"
    "verification-failed-to-start"
    # Test-Results-Pane.md §9.3: a workspace's `replay-open-in` written. See
    # `onReplayOpenIn`.
    "replay-open-in"
    # The Shell pane's session lines (CodeTracer-Shell.md §7.7), routed by
    # the pane's own id (`ui/shell.onShellSessionMessage`).
    "shell-session-message"
    "welcome-screen"
    # #568: the recent-traces / recent-folders push for startup paths whose own
    # startup message does not carry them (`index/recent_items.nim`).
    "recent-items"
    "saved-as"
    "saved-file"
    "save-file-error"
    # The answer to a Files-pane Create, Rename or Delete
    # (`ui/filesystem.onFileTreeOperationDone`).
    "file-tree-operation-done"

    # notifications
    "new-notification"
    "ct-install-status"

    "init"
    "tab-load-received"
    "asm-load-received"
    "load-locals-received"
    "expand-value-received"
    "expand-values-received"
    "search-calltrace-received"
    "updated-events": seq[EventElement] => eventLog
    "updated-events-content": cstring => eventLog
    "updated-trace": TraceUpdate => [ui]
    "updated-history": HistoryUpdate => [ui]
    # "loaded-terminal": seq[ProgramEvent] => [ui]
    # "updated-table": TableUpdate => [ui]
    # "updated-call-args": CallArgsUpdateResults => [ui]
    "updated-watches": JsAssoc[cstring, Value] => debugger
    "updated-shell": ShellUpdate => shell
    "loaded-flow-shape": FlowShape => [ui]
    "context-start-trace"
    "context-start-history"
    "complete-move": MoveState => [debugger, editor, eventLog, ui]
    "tracepoint-locals": TraceValues => [ui]
    "loaded-locals": JsAssoc[cstring, Value] => debugger
    "search-results-updated": SearchResultsBatch => search
    "load-callstack-received"
    "debug-output": DebugOutput => [debugger, ui]
    "log-output"
    # filesystem handlers
    "filesystem-loaded"
    "filesystem-category-loaded"
    "update-path-content"
    "load-folder-edit-mode"
    "launch-configs-loaded"
    # load trace resources
    "filenames-loaded"
    "symbols-loaded"
    "build-stdout": BuildOutput => [ui]
    "build-stderr": BuildOutput => [ui]
    "build-code": BuildCode => [ui]
    "build-command": BuildCommand => [ui]
    "started"
    "change-file"
    "reload-file"
    "tab-reloaded"
    "opened-tab": OpenedTab => editor
    "close"
    "open-location"
    "add-breakpoint"
    "collapse-expansion"
    "collapse-all-expansion"
    "add-break-response": BreakpointInfo => debugger
    "add-break-c-response": BreakpointInfo => debugger
    "debugger-started": int => [debugger, ui]
    "output-jump-from-shell-ui": int => ui
    "program-search-results": seq[CommandPanelResult] => ui
    "updated-load-step-lines": LoadStepLinesUpdate => ui

    "finished": JsObject => debugger
    "error": DebuggerError => [debugger, ui]
    "failed-download"
    "successful-download"
    "bug-report-result"

    "follow-history"

    "upload-trace-file-received"
    "upload-trace-progress": UploadProgress => ui
    "delete-online-trace-file-received"
    "menu-action"

    # Dap communication
    "dap-receive-response"
    "dap-receive-event"
    "dap-replay-selected"
    "dap-live-session-selected"

    # Acp communication
    # TODO: Rename to "acp-session-update"
    "acp-session-ready"
    "acp-session-load-error"
    "acp-receive-response"
    "acp-prompt-start"
    "acp-create-terminal"
    "acp-request-permission"
    "acp-render-diff"
    "acp-clear-diffs"
    "acp-tool-call"
    "acp-tool-call-update"
    "acp-files-selected"
    "ui-mcp-request"

    "reload-file"

    # Tab-vs-window policy: open a trace as a new tab in the current window
    "open-trace-in-tab-ready"
    "open-edit-folder-in-tab-ready"

    # Trace macro (M11): error loading a .ct file from the langserver
    "trace-load-error"

    # AA-3: the answer to `open-review-dataset` — a review dataset an
    # evidence tool call in the Agent Activity session feed names, either
    # summarised or handed over whole.
    "review-dataset-read"

  duration("configureIPCRun")


proc restoreLayoutState*(layout: GoldenLayout, conf: GoldenLayoutResolvedConfig) =
  # Remove all content items from the root
  let root = layout.root
  let contentItems = root.contentItems  # Assuming this is an array of items

  # Loop through contentItems and remove each one
  for item in contentItems:
    item.remove()  # Assuming remove is a method on the content items

  # Now restore content from the passed `GoldenLayoutResolvedConfig`
  for item in conf.root:
    root.addChild(item)  # Assuming addChild is a method to add items back into the layout

# Function to update the headerHeight in the layout configuration
proc updateGoldenLayoutHeaderHeight(data: Data, emValue: int) =
  let newHeaderHeight = data.ui.fontSize * emValue
  data.ui.layout.layoutConfig.dimensions.headerHeight = newHeaderHeight

proc updateEditors(data: Data) =
  ## Every open editor to the window's font size and code face: on a zoom,
  ## and on a code face picked from View > Fonts (`selectCodeFont`).
  let codeFace = codeFontFamily(data.ui)
  for path, editor in data.ui.monacoEditors:
    let options = cast[MonacoEditorOptions](editor.getOptions())
    options.fontSize = data.ui.fontSize
    options.fontFamily = codeFace
    options.lineNumbersMinChars = monacoLineNumbersMinChars(editor.getModel().getLineCount())
    options.lineDecorationsWidth = monacoLineDecorationsWidth(data.ui.fontSize)
    editor.updateOptions(options)
  for path, editor in data.ui.traceMonacoEditors:
    let options = cast[MonacoEditorOptions](editor.getOptions())
    options.fontSize = data.ui.fontSize
    options.fontFamily = codeFace
    editor.updateOptions(options)
  for path, editor in data.ui.editors:
    if not editor.flow.isNil and not editor.flow.flow.isNil:
      # Each editor's flow is redrawn on its own. A redraw that throws (a
      # Monaco query about a line its model does not have, say) is logged and
      # leaves only that editor's labels unchanged: it must not end this loop,
      # because every editor after it would then keep its labels at the old
      # size and position, over the code (#908). The rest of this iteration
      # (test and diff zones) is per editor too, so it still runs.
      try:
        editor.flow.redrawFlow()
      except:
        cerror "editor: zoom: flow redraw failed for " & $path & ": " &
          getCurrentExceptionMsg()
    for id, zone in editor.testDom:
      let textModel = editor.monacoEditor.getModel()
      let lineContent = textModel.getLineContent(id)
      let editorConfiguration = editor.monacoEditor.config
      let lineHeight = editorConfiguration.lineHeight
      zone.toJs.firstChild.style.left = fmt"calc({lineContent.len()}ch + 1ch)"
      zone.toJs.firstChild.style.lineHeight = fmt"{lineHeight}px"
    for line, zone in editor.diffViewZones:
      zone.dom.style.fontSize = cstring($(data.ui.fontSize)) & cstring"px"
      let editorContentLeft = editor.monacoEditor
        .getOption(LAYOUT_INFO).contentLeft + EDITOR_GUTTER_PADDING
      zone.dom.style.left = fmt"-{editorContentLeft}px"
    for line, diffEditor in editor.diffEditors:
      let options = cast[MonacoEditorOptions](diffEditor.getOptions())
      options.fontSize = data.ui.fontSize
      options.fontFamily = codeFace
      options.lineNumbersMinChars = monacoLineNumbersMinChars(diffEditor.getModel().getLineCount())
      options.lineDecorationsWidth = monacoLineDecorationsWidth(data.ui.fontSize)
      diffEditor.updateOptions(options)
  # Agent diff Editors
  for a in data.ui.componentMapping[Content.AgentActivity]:
    let agent = cast[AgentActivityComponent](a)
    for _, diff in agent.diffEditors:
      let orgEditor = diff.getOriginalEditor()

      let options = orgEditor.getOptions()
      options.fontSize = data.ui.fontSize
      options.fontFamily = codeFace
      diff.updateOptions(cast[MonacoEditorOptions](options))

proc updateDataTables(data: Data) =
  for _, component in data.ui.componentMapping[Content.Trace]:
    if not component.isNil:
      let trace = TraceComponent(component)
      trace.refreshTraceComponentLayout()

proc remeasureMonacoFonts() {.importjs: """
  (function() {
    try {
      if (typeof window !== 'undefined' && window.monaco && window.monaco.editor &&
          window.monaco.editor.remeasureFonts) {
        window.monaco.editor.remeasureFonts();
      }
    } catch (_) {}
  })()""".}

proc selectTheme(data: Data; index: int) =
  ## View > Theme: load theme `index` and tick it in the menu, as View >
  ## Fonts does (`ui/theme_menu`; every menu's chosen row has the check).
  loadThemeForIndex(index)
  if not data.ui.menuNode.isNil:
    markThemeChecked(data.ui.menuNode, data.config.theme)
    registerMenu(data.ui.menuNode)

proc selectCodeFont(data: Data; index: int) =
  ## View > Fonts (D-81): make choice `index` the code face. The stylesheets
  ## follow at once (`--ct-code-font`); the open editors are told once the
  ## face has loaded, so they measure its cells and not the fallback's; the
  ## menu ticks the new choice.
  setCodeFont(index)
  if not data.ui.menuNode.isNil:
    markCodeFontChecked(data.ui.menuNode, currentCodeFont())
    registerMenu(data.ui.menuNode)
  whenCodeFontLoaded(proc() =
    remeasureMonacoFonts()
    data.updateEditors()
    # The editors no pane lists (the Unified Diff's, the review and agent
    # diffs, the generated-code views): every live shared editor, at its own
    # size, in the new face.
    let face = $codeFontFamily(data.ui)
    for ed in sharedEditors:
      if not ed.disposed:
        ed.setFont(ed.fontSize, face)
    data.applyCodeFont()
    redrawAll()
    discard setTimeout(proc =
      data.updateDataTables()
    , 0))
  clog "view: code font " & CodeFontChoices[currentCodeFont()].label

proc updateLayout(data: Data) =
  ## The layout at the window's new font size (a zoom): the root font size,
  ## which every `rem` and `em` in the stylesheets follows, then the sizes
  ## GoldenLayout holds in pixels, then a re-layout at the container's size.
  dom.document.documentElement.style.fontSize = &"{data.ui.fontSize}px"

  if not data.ui.layout.isNil:
    # Both before `updateSize`, which divides each row and column by them.
    # Under the nil check: the native renderer has no GoldenLayout, and
    # reading `layoutConfig` off nil threw before its re-layout ran.
    data.updateGoldenLayoutHeaderHeight(2)
    applyGoldenLayoutSplitterSize(data.ui.layout, data.ui.fontSize)
    data.ui.layout.updateSize()
  else:
    updateNativeLayoutSize()

proc zoomInEditors*(data: Data) =
  if data.ui.fontSize < MAX_FONTSIZE:
    data.ui.fontSize += 2
    data.updateLayout()
    data.updateEditors()

    redrawAll()
    discard setTimeout(proc =
      data.updateDataTables()
    , 0)
    clog "editor: zoom in!"

proc zoomOutEditors*(data: Data) =
  if data.ui.fontSize > MIN_FONTSIZE:
    data.ui.fontSize -= 2

    data.updateLayout()
    data.updateEditors()

    redrawAll()
    discard setTimeout(proc =
      data.updateDataTables()
    , 0)
    clog "editor: zoom out!"

proc zoomFlowLoopIn*(data: Data) =
  let flow = data.ui.editors[data.services.editor.active].flow
  for loopIndex, state in flow.loopStates:
    if state.viewState == LoopShrinked:
      resetShrinkedLoopIterations(flow)
      state.defaultIterationWidth = state.minWidth
      flow.resetColumnsWidth(1, loopIndex, true)
      state.viewState = LoopValues
    else:
      state.defaultIterationWidth += 1
      flow.resetColumnsWidth(1, loopIndex, false)
  discard calculateLoopSliderWidth(flow)

proc zoomFlowLoopOut*(data: Data) =
  let flow = data.ui.editors[data.services.editor.active].flow
  for loopIndex, state in flow.loopStates:
    if state.defaultIterationWidth > state.minWidth:
      state.defaultIterationWidth -= 1
      flow.resetColumnsWidth(-1, loopIndex, false)
    else:
      if state.viewState != LoopShrinked:
        flow.shrinkLoopIterations(loopIndex)

proc setFlowTypeToMultiline*(data: Data) =
  let activeEditor = data.ui.editors[data.services.editor.active]
  let flow = activeEditor.flow
  flow.switchFlowType(FlowMultiline)

proc setFlowTypeToParallel*(data: Data) =
  let activeEditor = data.ui.editors[data.services.editor.active]
  let flow = activeEditor.flow
  flow.switchFlowType(FlowParallel)

proc setFlowTypeToInline*(data: Data) =
  let activeEditor = data.ui.editors[data.services.editor.active]
  let flow = activeEditor.flow
  flow.switchFlowType(FlowInline)

proc switchFocusedLoopLevelAtPosition*(data: Data) =
  console.time("switchFocusedLoopLevelAtPosition")
  let activeEditor = data.ui.editors[data.services.editor.active]
  let flow = activeEditor.flow

  # get active editor current position
  let monaco = activeEditor.monacoEditor
  let currentEditorPosition = monaco.getPosition().toJs.lineNumber.to(int)

  if not flow.flow.positionStepCounts.hasKey(currentEditorPosition):
      cwarn "flow: no flow at this position"
      return

  # get loops at current position
  let loopsAtCurrentPosition = flow.flowLines[currentEditorPosition].loopIds

  # get currently focused loops
  let currentFocusedLoops = flow.getFocusedLoopsIds()

  if loopsAtCurrentPosition.len > 0 and
    loopsAtCurrentPosition.all(loopIndex => not flow.loopStates[loopIndex].focused):

    # first loop at current position
    let firstLoop = flow.flow.loops[loopsAtCurrentPosition[0]]
    let firstLoopFirstLine = firstLoop.first
    # flow line width at first line of first loop at current position
    let sliderPosition = flow.flowLines[firstLoopFirstLine].sliderPosition
    let sliderPositionLoop = sliderPosition.loopIndex
    let sliderPositionIteration = sliderPosition.iteration
    let step = flow.flow.steps.filterIt(
      it.line == firstLoopFirstLine and
      it.loopIndex == sliderPositionLoop and
      it.iteration == sliderPositionIteration)[0]
    var stepNode = flow.stepNodes[step.stepCount]

    let stepNodeOffset = flow.getStepDomOffsetLeft(step)

    # remove focus on focused loops
    for loopIndex in currentFocusedLoops:
      flow.loopStates[loopIndex].focused = false

    # switch focused loops
    for loopIndex in loopsAtCurrentPosition:
      flow.loopStates[loopIndex].focused = true

    # recalculate loop iterationsWidth
    flow.calculateFlowLoopIterationsWidths()

    # recalculate flowLines width
    for line, flowLine in flow.flowLines:
      flowLine.totalLineWidth = flow.calclulateFlowLineTotalWidth(line)

    flow.redrawLinkedLoops()

    flow.move(sliderPositionLoop, sliderPositionIteration, firstLoopFirstLine, refocus = true)

    flow.updateFlowDom()
  console.timeEnd("switchFocusedLoopLevelAtPosition")

proc restartCodetracer*(data: Data) =
  data.ipc.send "CODETRACER::restart", js{}

proc switchFocusedLoopLevelUp*(data: Data) =
  let flow = data.ui.editors[data.services.editor.active].flow
  let currentFocusedLoops = flow.getFocusedLoopsIds()

  # switch focused loops
  var focusedLoops: seq[int] = @[]
  for loopIndex in currentFocusedLoops:
    let parentLoopIndex = flow.flow.loops[loopindex].base
    if parentLoopIndex != -1:
      flow.loopStates[loopIndex].focused = false
      flow.loopStates[parentLoopIndex].focused = true
      if not focusedLoops.any(index => index == parentLoopIndex):
        focusedLoops.add(parentLoopIndex)

  # recalculate loop iterationsWidth
  flow.calculateFlowLoopIterationsWidths()

  # recalculate flowLines width
  for line, flowLine in flow.flowLines:
    flowLine.totalLineWidth = flow.calclulateFlowLineTotalWidth(line)

  # redraw loops
  flow.redrawLinkedLoops()

proc switchFocusedLoopLevelDown*(data: Data) =
  discard

template pointsOperationsSetup(data: Data): untyped =
  let
    debuggerService {.inject.} = data.services.debugger
    activeEditorPath {.inject.} = data.services.editor.active
    editor {.inject.} = data.ui.editors[activeEditorPath]
    monacoEditor {.inject.} = editor.monacoEditor
    line {.inject.} = monacoEditor.getPosition().lineNumber

proc expandWholeSource*(data: Data) =
  data.pointsOperationsSetup()
  monacoEditor.trigger("unfold", "editor.unfoldAll")

proc collapseWholeSource*(data: Data) =
  data.pointsOperationsSetup()
  monacoEditor.trigger("fold", "editor.foldAll")

proc toggleMinimap*(data: Data) =
  discard

proc addBreakpointAtPosition*(data: Data) =
  data.pointsOperationsSetup()
  debuggerService.addBreakpoint(activeEditorPath, line)
  editor.refreshEditorLine(line)

proc toggleInlineBreakpointAtCaret*(data: Data) =
  ## Shift+F9 (Editor-Pane.md § Inline breakpoints).
  data.pointsOperationsSetup()
  let pos = editor.monacoEditor.getPosition()
  if not pos.isNil:
    editor.toggleInlineBreakpointAt(activeEditorPath, cast[int](pos.lineNumber),
                                    cast[int](pos.column))

proc removeBreakpointAtPosition*(data: Data) =
  data.pointsOperationsSetup()
  debuggerService.deleteBreakpoint(activeEditorPath, line)
  editor.refreshEditorLine(line)

proc removeAllBreakpoints*(data: Data) =
  data.pointsOperationsSetup()
  debuggerService.deleteAllBreakpoints(activeEditorPath)

proc enableBreakpointAtPosition*(data: Data) =
  data.pointsOperationsSetup()
  debuggerService.enable(activeEditorPath, line)
  editor.refreshEditorLine(line)

proc enableAllBreakpoints*(data: Data) =
  data.pointsOperationsSetup()
  debuggerService.setAllEnabled(activeEditorPath, true)

proc disableBreakpointAtPosition*(data: Data) =
  data.pointsOperationsSetup()
  debuggerService.disable(activeEditorPath, line)
  editor.refreshEditorLine(line)

proc disableAllBreakpoints*(data: Data) =
  data.pointsOperationsSetup()
  debuggerService.setAllEnabled(activeEditorPath, false)

proc addTracepointAtPosition*(data: Data) =
  data.pointsOperationsSetup()
  if not editor.traces.hasKey(line):
    editor.toggleTrace(editor.name, line)

proc removeTracepointAtPosition*(data: Data) =
  data.pointsOperationsSetup()
  if editor.traces.hasKey(line):
    let trace = editor.traces[line]
    trace.closeTrace()

proc enableTracepointAtPosition*(data: Data) =
  data.pointsOperationsSetup()
  if editor.traces.hasKey(line):
    let trace = editor.traces[line]
    if trace.isDisabled:
      trace.toggleTraceState()

proc enableAllTracepoints*(data: Data) =
  data.pointsOperationsSetup()
  for line, trace in editor.traces:
    if trace.isDisabled:
      trace.toggleTraceState()

proc disableTracepointAtPosition*(data: Data) =
  data.pointsOperationsSetup()
  if editor.traces.hasKey(line):
    let trace = editor.traces[line]
    if not trace.isDisabled:
      trace.toggleTraceState()

proc disableAllTracepoints*(data: Data) =
  data.pointsOperationsSetup()
  for line, trace in editor.traces:
    if not trace.isDisabled:
      trace.toggleTraceState()

# ---------------------------------------------------------------------------
# M5 — Column-Aware Replay Navigation: Nim-JS service-method exposure.
#
# The M1/M2/M3/M7 milestones introduced five procs on
# ``DebuggerService`` in
# ``src/frontend/services/debugger_service.nim``:
#
#   * ``addColumnBreakpoint``         (M1)
#   * ``stepOverStatement``           (M2)
#   * ``stepBackStatement``           (M7, reverse-direction mirror of M2)
#   * ``setActiveSourceView``         (M3)
#   * ``installSourceViewForTest``    (M3, test-only debug surface)
#
# The GUI Playwright specs call them as JS methods via
# ``window.data.services.debugger.<method>(...)``.  Two distinct
# obstacles previously made this fail:
#
# (1) Dead-code elimination.  Nim's JS backend emits a proc only when
#     some reachable Nim caller references it.  None of the four procs
#     had a Nim caller (their consumers are JS-side tests), so they
#     were stripped from the generated ``ui.js`` and the Playwright
#     specs failed with ``... is not a function``.  ``thunkM5...``
#     procs below resolve this — each one references the underlying
#     service proc, and the thunks themselves are kept reachable via
#     the call to ``installM5ColumnAwareServiceMethods()`` at module
#     init.
#
# (2) Method-style dispatch.  ``DebuggerService`` is a Nim ``ref
#     object``.  Nim's JS backend emits procs that take ``self`` as a
#     first parameter — they are NOT attached as methods on the JS
#     prototype, and ``data.services.debugger.addColumnBreakpoint`` is
#     ``undefined`` even when the proc is reachable.  We bridge this
#     with a JS thunk: ``installM5ColumnAwareServiceMethods`` attaches
#     each thunk as a property on the live ``data.services.debugger``
#     instance.  When the spec calls
#     ``svc.addColumnBreakpoint.call(svc, p, l, c)`` the thunk re-routes
#     the arguments through the Nim proc.
#
# The thunks deliberately reach for ``data.services.debugger`` at call
# time rather than capturing the instance, so multi-replay session
# switching (the ``activeSessionIndex`` forwarder in ``types.nim``
# §multi-session) keeps working — the thunk always targets the active
# session's ``DebuggerService``.
#
# Avoiding closures here is also a JS-codegen workaround: Nim's JS
# backend trips an ``env.kind == nkSym`` assertion when emitting
# ``proc()`` closures that capture module-scope globals.  Using
# top-level ``proc`` thunks with no captures sidesteps that bug.
#
# See ``codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org``
# §M5 for the contract.
proc thunkM5AddColumnBreakpoint(path: cstring, line, column: int,
                                condition: cstring = cstring"") =
  ## M1 base — register a column-aware breakpoint via
  ## ``data.services.debugger.addColumnBreakpoint(path, line, column)``.
  ##
  ## M9 — the optional fourth argument ``condition`` is forwarded to
  ## the underlying service method so the GUI Playwright spec can drive
  ## a column-aware conditional breakpoint via
  ## ``data.services.debugger.addColumnBreakpoint.call(svc, path, line,
  ## column, "i > 100")``.  Empty/missing condition preserves the M1
  ## unconditional behaviour.
  ##
  ## "Missing" has to be handled here: a JS caller that passes three
  ## arguments leaves ``condition`` ``undefined`` — Nim's default value
  ## applies only to Nim callers — and converting ``undefined`` to a Nim
  ## string throws in ``cstrToNimstr``.
  let cond =
    if cast[JsObject](condition).isUndefined or condition.isNil: cstring""
    else: condition
  data.services.debugger.addColumnBreakpoint(path, line, column, cond)

proc thunkM5AddColumnTracepoint(path: cstring, line, column: int,
                                logMessage: cstring) =
  ## M10 — register a column-aware tracepoint (DAP logpoint) via
  ## ``data.services.debugger.addColumnTracepoint(path, line, column,
  ## logMessage)``.  Same DCE / method-style-dispatch rationale as the
  ## M1 thunk above (see the M5 banner comment).  Exposed to the JS
  ## layer so the M10 GUI Playwright spec can drive a column-aware
  ## logpoint via
  ## ``data.services.debugger.addColumnTracepoint.call(svc, path, line,
  ## column, "hit b")``.
  data.services.debugger.addColumnTracepoint(path, line, column, logMessage)

proc thunkM5StepOverStatement() =
  data.services.debugger.stepOverStatement()

proc thunkM5StepBackStatement() =
  ## M7 — time-travel symmetric counterpart of
  ## [`thunkM5StepOverStatement`].  Exposes
  ## ``data.services.debugger.stepBackStatement()`` to the JS layer so
  ## the GUI Playwright spec and any external test harness can drive
  ## the column-aware backward statement step via the same
  ## ``page.evaluate`` pattern the M2 forward affordance uses.  See
  ## the comment block above the M5 thunks for the dead-code-
  ## elimination + method-style dispatch rationale.
  data.services.debugger.stepBackStatement()

proc thunkM5SetActiveSourceView(viewPath: cstring) =
  data.services.debugger.setActiveSourceView(viewPath)

proc thunkM5InstallSourceViewForTest(
    recordedPath, formattedViewPath, sourcemapV3Json: cstring) =
  data.services.debugger.installSourceViewForTest(
    recordedPath, formattedViewPath, sourcemapV3Json)

proc thunkM5DapSendCtRequest(kindName: cstring, rawValue: JsObject) =
  ## The M3 GUI spec drives a plain DAP ``next`` via
  ## ``data.dapApi.sendCtRequest("DapNext", {threadId: 1})`` — the same
  ## pipeline ``DebuggerService.step`` uses for the F10 keybind path.
  ## Without an exposed method dispatch the spec fails with
  ## "Neither dapApi.sendCtRequest nor services.debugger.stepForward
  ## is reachable".  We re-route through the underlying Nim proc.
  ##
  ## The kind is taken BY NAME. It used to be the ``CtEventKind`` ordinal,
  ## which the spec hard-coded: when a member was added before ``DapNext``
  ## the spec's 22 became ``DapNextResponse``, and the request it sent
  ## failed with nothing naming the cause. A name that is not a
  ## ``CtEventKind`` throws, naming it.
  let kind =
    try:
      parseEnum[CtEventKind]($kindName)
    except ValueError:
      raise newException(ValueError,
        "dapApi.sendCtRequest: no CtEventKind named '" & $kindName & "'")
  data.dapApi.sendCtRequest(kind, rawValue)

proc installM5ColumnAwareServiceMethods() =
  ## Attach the M1/M2/M3 service procs and the M3 DAP-pipeline
  ## entry-point as JS methods on the live ``DebuggerService`` and
  ## ``DapApi`` instances.  Idempotent.
  let svc = cast[JsObject](data.services.debugger)
  if not svc.isNil:
    svc["addColumnBreakpoint"] = cast[JsObject](thunkM5AddColumnBreakpoint)
    svc["addColumnTracepoint"] = cast[JsObject](thunkM5AddColumnTracepoint)
    svc["stepOverStatement"] = cast[JsObject](thunkM5StepOverStatement)
    svc["stepBackStatement"] = cast[JsObject](thunkM5StepBackStatement)
    svc["setActiveSourceView"] = cast[JsObject](thunkM5SetActiveSourceView)
    svc["installSourceViewForTest"] =
      cast[JsObject](thunkM5InstallSourceViewForTest)
  let dap = cast[JsObject](data.dapApi)
  if not dap.isNil:
    dap["sendCtRequest"] = cast[JsObject](thunkM5DapSendCtRequest)

installM5ColumnAwareServiceMethods()

proc applySharedDefaultLayout(data: Data; config: js) =
  ## Install `config` — the desktop's default, as the index process just
  ## re-read it — IN PLACE, the second half of View > Reset Layout.
  ##
  ## In place, and not by reloading the window: the index process sends the
  ## renderer its `CODETRACER::init` (and starts the replay) exactly once, so a
  ## reloaded window waits for an init that never comes — measured, a blank
  ## window. The swap is the mode switch's own mechanism (`swapLayout`,
  ## `constructDeclaredComponents`, the editor share recomputed from the new
  ## layout), and the editor comes back the way the first run creates it:
  ## `showTab` finds no live container for the open source tab and re-creates
  ## it at the root row's index 1 (`utils.openNewLayoutContainer`).
  ##
  ## Persistence stays off until the new arrangement is live, and is then
  ## switched back on with one save, so the desktop's own file holds the
  ## default from this moment on.
  if data.ui.isNil or data.ui.layout.isNil or config.isNil or config.isUndefined:
    if not data.ui.isNil:
      data.ui.layoutResetPending = false
    cerror "reset-layout: no layout to install; the workspace was left as it was"
    return
  # Pinned panels back into the outgoing tree first, or the default would
  # bring a second copy of each back beside its edge tab.
  data.unpinAllPanels()
  var reopen: seq[cstring] = @[]
  for name, _ in data.ui.editors:
    reopen.add(name)
  let active = data.services.editor.active
  data.ui.editorAreaPercent = max(0, unclaimedTopLevelPercent(config))
  data.constructDeclaredComponents(config)
  try:
    # The default is plain JSON — UNRESOLVED, which is what `loadLayout` takes
    # (see `restoreSavedLayout`'s header on the two shapes).
    let resolved = cast[GoldenLayoutResolvedConfig](config)
    data.swapLayout(resolved)
    data.ui.resolvedConfig = resolved
  except:
    cerror "reset-layout: GoldenLayout rejected the default layout: " &
      getCurrentExceptionMsg()
  # The auxiliary-panel records describe a tree that no longer exists (see the
  # same two lines at the foot of `applyModeLayout`).
  data.ui.editModeHiddenPanels.setLen(0)
  data.ui.layoutBeforeAuxiliaryClose = nil
  for name in reopen:
    if name != active:
      data.showTab(name)
  if not active.isNil and active.len > 0 and data.ui.editors.hasKey(active):
    data.showTab(active)
  data.ui.layoutResetPending = false
  data.saveCurrentLayoutConfig()

proc resetLayoutToSharedDefault(data: Data) =
  ## PLAT-45 deliverable 8, the desktop's `reset-layout`: return this window to
  ## the ONE shared default arrangement (the generated
  ## `config/default_layout.json`), deleting only the desktop's OWN saved
  ## layout files — the terminal's and the GPUI window's remembered layouts
  ## live under another directory and are other files.
  ##
  ## The index process deletes the files and re-reads the default through the
  ## same loader the first run uses (`index/config.loadLayoutConfig`, which
  ## copies the bundled file when the user's is absent), and hands it back on
  ## `CODETRACER::reset-layout-done`; `applySharedDefaultLayout` installs it.
  ## There is therefore ONE place the default comes from, the first run's.
  ##
  ## Persistence is switched off FIRST (`layoutResetPending`), so no
  ## `stateChanged` write-through lands the arrangement being discarded in the
  ## file the index process is about to delete; the per-mode stores and this
  ## session's per-mode registers are forgotten, so a later mode switch does
  ## not bring the old arrangement back either.
  if data.ui.isNil:
    return
  data.ui.layoutResetPending = true
  for mode in LayoutMode:
    data.ui.modeLayouts[mode] = nil
    try:
      mode_layouts.forgetStoredLayoutForMode(mode)
    except:
      cwarn "reset-layout: could not forget the stored " & $mode & " layout"
  if inElectron:
    ipc.send "CODETRACER::reset-layout", js{
      edit: mode_layouts.isEditingMode(data.ui.mode)}
  else:
    # A browser has no index process and no layout FILE: its default is the
    # mode's bundled layout, installed the same way.
    let bundled = mode_layouts.bundledLayoutForMode(data.ui.mode)
    data.applySharedDefaultLayout(bundled)

const ClientActionCount = ClientAction.high.int - ClientAction.low.int + 1

# static:
  # echo ClientActionCount

proc isEditorFocused(data: Data): bool =
  for editor in data.ui.monacoEditors:
    if editor.hasTextFocus():
      return true

  for editor in data.ui.traceMonacoEditors:
    if editor.hasTextFocus():
      return true

proc isInputElementFocused(data: Data): bool =
  var element: JsObject = cast[JsObject](dom.window.document.activeElement)
  return element.tagName.to(cstring) == cstring("INPUT")

proc toggleTracepoint*(path: cstring, line: int) {.exportc.} =
  data.ui.editors[path].toggleTrace(path, line)

proc openCollabInviteDialog(presets: seq[cstring]) {.importjs: """
(async function(presets) {
  const hostGrants = [
    "observe",
    "publishAwareness",
    "mutateSharedViewState",
    "controlDebugger",
    "manageBreakpoints",
    "manageWatches",
    "manageLayout",
    "grantCapabilities",
    "invite",
    "exportSession",
    "hostBackend"
  ];
  const createInvite = async function(normalized, tenantId, replayId) {
    const response = await fetch(
      "/api/v1/tenants/" + encodeURIComponent(tenantId) +
        "/replays/" + encodeURIComponent(replayId) + "/collab/invites",
      {
        method: "POST",
        credentials: "include",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          grantPreset: normalized,
          expiresInSeconds: 3600
        })
      });

    if (!response.ok) {
      const body = await response.text();
      throw new Error(
        "Could not create collaboration invite: " + response.status + " " + body);
    }

    const invite = await response.json();
    window.CODETRACER_LAST_COLLAB_INVITE = invite;
    const activate = typeof window.activateCollabHostInvite === "function"
      ? window.activateCollabHostInvite
      : (typeof activateCollabHostInvite === "function"
        ? activateCollabHostInvite
        : null);
    if (typeof activate === "function") {
      const activationRaw = activate(JSON.stringify({
        replayId,
        traceId: window.CODETRACER_TRACE_ID || replayId,
        traceIdentity: window.CODETRACER_TRACE_ID || replayId,
        roomId: invite.roomId,
        initialGrants: hostGrants,
        webUiUrl: invite.joinUrl,
        nativeJoinUrl: invite.joinUrl,
        rendezvousUrl: "/api/v1/collab/rooms/" +
          encodeURIComponent(invite.roomId) + "/rendezvous",
        transportHints: ["browser-channel", "viewops-not-accepted"]
      }));
      try {
        window.CODETRACER_COLLAB_HOST_SESSION = JSON.parse(activationRaw);
      } catch (_error) {
        window.CODETRACER_COLLAB_HOST_SESSION = { activated: false };
      }
    }
    return invite;
  };
  window.__ctTestCreateCollabInvite = createInvite;

  const preset = window.prompt(
    "Collaboration role preset (Viewer, Driver, Host)",
    "Viewer");
  if (preset === null) return;

  const normalized = presets.find((candidate) =>
    candidate.toLowerCase() === String(preset).trim().toLowerCase());
  if (!normalized) {
    window.alert("Unknown collaboration role preset.");
    return;
  }

  const tenantId = window.CODETRACER_TENANT_ID ||
    window.localStorage.getItem("CODETRACER_TENANT_ID") ||
    window.prompt("Tenant UUID for this replay");
  if (!tenantId) return;

  const replayId = window.CODETRACER_REPLAY_ID ||
    window.localStorage.getItem("CODETRACER_REPLAY_ID") ||
    window.prompt("Running replay UUID");
  if (!replayId) return;

  let invite = null;
  try {
    invite = await createInvite(normalized, tenantId, replayId);
  } catch (error) {
    window.alert(String(error && error.message || error));
    return;
  }
  if (navigator.clipboard && navigator.clipboard.writeText) {
    await navigator.clipboard.writeText(invite.joinUrl);
  }

  const revoke = window.confirm(
    "Join URL copied:\n" + invite.joinUrl + "\n\nRevoke this invite now?");
  if (!revoke) return;

  await fetch(
    "/api/v1/tenants/" + encodeURIComponent(tenantId) +
      "/collab/invites/" + encodeURIComponent(invite.inviteId) + "/revoke",
    {
      method: "POST",
      credentials: "include",
      headers: { "Content-Type": "application/json" },
      body: "{}"
    });
})(#)
""".}

proc installCollabInviteTestHooks() {.importjs: """
(function() {
  if (window.__ctTestCreateCollabInvite) return;
  const hostGrants = [
    "observe",
    "publishAwareness",
    "mutateSharedViewState",
    "controlDebugger",
    "manageBreakpoints",
    "manageWatches",
    "manageLayout",
    "grantCapabilities",
    "invite",
    "exportSession",
    "hostBackend"
  ];
  window.__ctTestCreateCollabInvite = async function(normalized, tenantId, replayId) {
    const response = await fetch(
      "/api/v1/tenants/" + encodeURIComponent(tenantId) +
        "/replays/" + encodeURIComponent(replayId) + "/collab/invites",
      {
        method: "POST",
        credentials: "include",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          grantPreset: normalized,
          expiresInSeconds: 3600
        })
      });
    if (!response.ok) {
      throw new Error(await response.text());
    }
    const invite = await response.json();
    window.CODETRACER_LAST_COLLAB_INVITE = invite;
    const activate = typeof window.activateCollabHostInvite === "function"
      ? window.activateCollabHostInvite
      : (typeof activateCollabHostInvite === "function"
        ? activateCollabHostInvite
        : null);
    if (typeof activate === "function") {
      const activationRaw = activate(JSON.stringify({
        replayId,
        traceId: window.CODETRACER_TRACE_ID || replayId,
        traceIdentity: window.CODETRACER_TRACE_ID || replayId,
        roomId: invite.roomId,
        initialGrants: hostGrants,
        webUiUrl: invite.joinUrl,
        nativeJoinUrl: invite.joinUrl,
        rendezvousUrl: "/api/v1/collab/rooms/" +
          encodeURIComponent(invite.roomId) + "/rendezvous",
        transportHints: ["browser-channel", "viewops-not-accepted"]
      }));
      try {
        window.CODETRACER_COLLAB_HOST_SESSION = JSON.parse(activationRaw);
      } catch (_error) {
        window.CODETRACER_COLLAB_HOST_SESSION = { activated: false };
      }
    }
    return invite;
  };
})()
""".}

installCollabInviteTestHooks()

var actions*: array[ClientAction, ClientActionHandler] = [
  forwardContinue: proc(actionData: JsObject) =
    if not invokeDebugStepAction(cstring"continue"):
      forwardContinue(fromShortcut=true),
  reverseContinue: proc(actionData: JsObject) =
    if not invokeDebugStepAction(cstring"reverse-continue"):
      reverseContinue(fromShortcut=true),
  forwardNext: proc(actionData: JsObject) =
    if not invokeDebugStepAction(cstring"next"):
      next(fromShortcut=true),
  reverseNext: proc(actionData: JsObject) =
    if not invokeDebugStepAction(cstring"reverse-next"):
      reverseNext(fromShortcut=true),
  forwardStep: proc(actionData: JsObject) =
    if not invokeDebugStepAction(cstring"step-in"):
      stepIn(fromShortcut=true),
  reverseStep: proc(actionData: JsObject) =
    if not invokeDebugStepAction(cstring"reverse-step-in"):
      reverseStepIn(fromShortcut=true),
  forwardStepOut: proc(actionData: JsObject) =
    if not invokeDebugStepAction(cstring"step-out"):
      stepOut(fromShortcut=true),
  reverseStepOut: proc(actionData: JsObject) =
    if not invokeDebugStepAction(cstring"reverse-step-out"):
      reverseStepOut(fromShortcut=true),
  stop: proc(actionData: JsObject) = stopAction(),
  build: proc(actionData: JsObject) =
    discard build.runDesktopBuildLine(":build:"),
  switchTabLeft: proc(actionData: JsObject) = switchTab(change = -1),
  switchTabRight: proc(actionData: JsObject) = switchTab(change = 1),
  switchTabHistory: proc(actionData: JsObject) = data.switchTabHistory(),
  openFile: proc(actionData: JsObject) = openFile(),
  newTab: proc(actionData: JsObject) = data.openNewTab(),
  reopenTab: proc(actionData: JsObject) = data.reopenLastTab(),
  closeTab: proc(actionData: JsObject) = data.closeActiveTab(),
  switchEdit: proc(actionData: JsObject) = data.switchToEdit(),
  switchDebug: proc(actionData: JsObject) = data.switchToDebug(),
  commandSearch: proc(actionData: JsObject) = data.commandSearch(),
  fileSearch: proc(actionData: JsObject) = data.fileSearch(),
  fixedSearch: proc(actionData: JsObject) = data.fixedSearch(),
  del: proc(actionData: JsObject) =
    if not data.ui.activeFocus.isNil:
      discard data.ui.activeFocus.delete(),
  selectFlow: proc(actionData: JsObject) = discard data.onSelectFlow(),
  selectState: proc(actionData: JsObject) = discard data.onSelectState(),
  goUp: proc(actionData: JsObject) =
    if not data.ui.activeFocus.isNil and not data.isEditorFocused() and not data.isInputElementFocused():
      discard data.ui.activeFocus.onUp(),
  goDown: proc(actionData: JsObject) =
    if not data.ui.activeFocus.isNil and not data.isEditorFocused() and not data.isInputElementFocused():
      discard data.ui.activeFocus.onDown(),
  goRight: proc(actionData: JsObject) =
    if not data.ui.activeFocus.isNil and not data.isEditorFocused() and not data.isInputElementFocused():
      discard data.ui.activeFocus.onRight(),
  goLeft: proc(actionData: JsObject) =
    if not data.ui.activeFocus.isNil and not data.isEditorFocused() and not data.isInputElementFocused():
      discard data.ui.activeFocus.onLeft(),
  pageUp: proc(actionData: JsObject) =
    if not data.ui.activeFocus.isNil and not data.isEditorFocused() and not data.isInputElementFocused():
      discard data.ui.activeFocus.onPageUp(),
  pageDown: proc(actionData: JsObject) =
    if not data.ui.activeFocus.isNil and not data.isEditorFocused() and not data.isInputElementFocused():
      discard data.ui.activeFocus.onPageDown(),
  gotoStart: proc(actionData: JsObject) =
    if not data.ui.activeFocus.isNil:
      discard data.ui.activeFocus.onGotoStart(),
  gotoEnd: proc(actionData: JsObject) =
    if not data.ui.activeFocus.isNil:
      discard data.ui.activeFocus.onGotoEnd(),
  aEnter: proc(actionData: JsObject) = # aEnter
    # echo "global array map: enter"
    # affects only renderer, map manually editor differently
    if not data.ui.activeFocus.isNil and not data.isInputElementFocused():
      # echo "  => global array map: enter: activeFocus not nil, calling its method"
      discard data.ui.activeFocus.onEnter(),
  aEscape: proc(actionData: JsObject) = # goUp
    if not data.ui.activeFocus.isNil:
      discard data.ui.activeFocus.onEscape(),
  zoomIn: proc(actionData: JsObject) = data.zoomInEditors(),
  zoomOut: proc(actionData: JsObject) = data.zoomOutEditors(),
  example: (proc(actionData: JsObject) = echo "example"),
  aExit: proc(actionData: JsObject) = discard data.exit(), newFile: # aExit
  proc(actionData: JsObject) = data.openNewTab(), preferences: # NewFile
  proc(actionData: JsObject) = data.openPreferences(), openFolder: # TODO: fix bottom panels Preferences
  nil,openRecent: # TODO proc = data.openNewTab(folder=true), # NewFold
  nil,aSave: # TODO OpenRecent
  # aSave
  proc(actionData: JsObject) = data.saveFiles(data.services.editor.active),
  saveAs: proc(actionData: JsObject) = data.saveFiles(data.services.editor.active, saveAs=true),
  saveAll: proc(actionData: JsObject) = data.saveFiles(),
  closeAllDocuments: proc(actionData: JsObject) = discard data.closeAllFiles(), aCut: # close all,
  (proc(actionData: JsObject) = clipboardCopy(data.getMonacoSelectionText())), aCopy: # aCut
  (proc(actionData: JsObject) = clipboardCopy(data.getMonacoSelectionText())), aPaste: # aCopy
  (proc(actionData: JsObject) = data.clipboardPaste()), findOrFilter: # aPaste
  proc(actionData: JsObject) =
    if not data.ui.activeFocus.isNil:
      discard data.ui.activeFocus.onFindOrFilter(),
  aReplace: nil,
  findInFiles: proc(actionData: JsObject) =
    # PLAT-70 Part D (§5.2): the pane's own field, seeded and selected —
    # it opened the palette on `:grep ` before.
    search_results.openFindInFilesField(),
  replaceInFiles: nil,
  aToggleComment: nil,
  aIncreaseIndentation: nil,
  aDecreaseIndentation: nil,
  aMakeUppercase: nil,
  aMakeLowercase: nil,
  aCollapseUnderCursor: nil,
  aExpandUnderCursor: nil,
  aExpandAll: proc(actionData: JsObject) = data.expandWholeSource(), aCollapseAll: # aExpandAll
  proc(actionData: JsObject) = data.collapseWholeSource(), aUndo: # aCollapseAll
  nil,
  aRedo: nil,
  aProgramCallTrace: nil,
  aProgramStateExplorer: nil,
  aFindResults: nil,
  aBuildLog: nil,
  aFileExplorer: nil,
  aSaveLayout: nil,
  aLoadLayout: nil,
  switchDebugWide: nil,
  switchEditNormal: nil,
  aNewHorizontalTabGroup: nil,
  aNewVerticalTabGroup: nil,
  aNotifications: nil,
  aStartWindow: nil,
  aFullScreen: nil,
  aTheme0: proc(actionData: JsObject) = data.selectTheme(0), aTheme1: # aTheme0
  proc(actionData: JsObject) = data.selectTheme(1), aTheme2: # aTheme1
  proc(actionData: JsObject) = data.selectTheme(2), aTheme3: # aTheme2
  proc(actionData: JsObject) = data.selectTheme(3), aMonacoTheme0: # aTheme3
  nil,
  aMultiline: nil,
  aSingleLine: nil,
  aNoPreview: nil,
  aLowLevel0: nil,
  aLowLevel1: proc(actionData: JsObject) = data.openLowLevelCode(), aShowMinimap: # aLowLevel1
  proc(actionData: JsObject) = data.toggleMinimap(), aGotoFile: # aShowMinimap
  nil,
  aGotoSymbol: nil,
  aGotoDefinition: nil,
  aFindReferences: nil,
  aGotoLine: nil,
  aGotoPreviousCursorLocation: nil,
  aGotoNextCursorLocation: nil,
  aGotoPrevious: nil,
  aGotoNextEditLocation: nil,
  aGotoPreviousPointInTime: nil,
  aGotoNextPointInTime: nil,
  aGotoNextError: nil,
  aGotoPreviousError: nil,
  aGotoNextSearchResult: proc(actionData: JsObject) =
    search_results.stepSearchResult(1),
  aGotoPreviousSearchResult: proc(actionData: JsObject) =
    search_results.stepSearchResult(-1),
  aBuild: nil,
  aCompile: nil,
  aRunStatic: nil,
  aTrace: nil,
  aLoadTrace: nil,
  aNewState: nil,
  aNewEventLog: nil,
  aNewFullCalltrace: nil,
  aNewTerminal: nil,
  aPointList: proc(actionData: JsObject) = data.openLayoutTab(Content.PointList),
  aLocalCalltrace: nil,
  aFullCalltrace: proc(actionData: JsObject) = data.openLayoutTab(Content.Calltrace),
  aState: proc(actionData: JsObject) = data.openLayoutTab(Content.State),
  aEventLog: proc(actionData: JsObject) = data.openLayoutTab(Content.EventLog),
  aTerminal: proc(actionData: JsObject) = data.openLayoutTab(Content.TerminalOutput),
  aStepList: proc(actionData: JsObject) = data.openLayoutTab(Content.StepList),
  aScratchpad: proc(actionData: JsObject) = data.openLayoutTab(Content.Scratchpad),
  aAgentActivity: proc(actionData: JsObject) = data.openLayoutTab(Content.AgentActivity),
  aFilesystem: proc(actionData: JsObject) = data.openLayoutTab(Content.Filesystem),
  aShell: proc(actionData: JsObject) = data.openShellTab(),
  aOptions: nil,
  aDebug: nil,
  aBreakpoint: proc(actionData: JsObject) = data.addBreakpointAtPosition(),
  aDeleteBreakpoint: proc(actionData: JsObject) = data.removeBreakpointAtPosition(),
  aDeleteAllBreakpoints: proc(actionData: JsObject) = data.removeAllBreakpoints(),
  aEnableBreakpoint: proc(actionData: JsObject) = data.enableBreakpointAtPosition(),
  aEnableAllBreakpoint: proc(actionData: JsObject) = data.enableAllBreakpoints(),
  aDisableBreakpoint: proc(actionData: JsObject) = data.disableBreakpointAtPosition(),
  aDisableAllBreakpoints: proc(actionData: JsObject) = data.disableAllBreakpoints(),
  aTracepoint: proc(actionData: JsObject) = data.addTracepointAtPosition(),
  aDeleteTracepoint: proc(actionData: JsObject) = data.removeTracepointAtPosition(),
  aEnableTracepoint: proc(actionData: JsObject) = data.enableTracepointAtPosition(),
  aEnableAllTracepoints: proc(actionData: JsObject) = data.enableAllTracepoints(),
  aDisableTracepoint: proc(actionData: JsObject) = data.disableTracepointAtPosition(),
  aDisableAllTracepoints: proc(actionData: JsObject) = data.disableAllTracepoints(),
  aCollectEnabledTracepointResults: proc(actionData: JsObject) = data.runTracepoints(),
  aUserManual: nil,
  aReportProblem: nil,
  aSuggestFeature: nil,
  aAbout: nil,
  aMenu: proc(actionData: JsObject) = data.ui.menu.toggle(),
  zoomFlowLoopIn: proc(actionData: JsObject) = data.zoomFlowLoopIn(),
  zoomFlowLoopOut: proc(actionData: JsObject) = data.zoomFlowLoopOut(),
  switchFocusedLoopLevelUp: proc(actionData: JsObject) = data.switchFocusedLoopLevelUp(),
  switchFocusedLoopLevelDown: proc(actionData: JsObject) = data.switchFocusedLoopLevelDown(),
  switchFocusedLoopLevelAtPosition: proc(actionData: JsObject) = data.switchFocusedLoopLevelAtPosition(),
  setFlowTypeToMultiline: proc(actionData: JsObject) = data.setFlowTypeToMultiline(),
  setFlowTypeToParallel: proc(actionData: JsObject) = data.setFlowTypeToParallel(),
  setFlowTypeToInline: proc(actionData: JsObject) = data.setFlowTypeToInline(),
  aRestart: proc(actionData: JsObject) = data.restartCodetracer(),
  findSymbol: proc(actionData: JsObject) = data.findSymbol(),
  aReRecord: proc(actionData: JsObject) = data.reRecordCurrent(projectOnly=false),
  aReRecordProject: proc(actionData: JsObject) = data.reRecordCurrent(projectOnly=true),
  aRestartDbBackend: proc(actionData: JsObject) = data.restartSubsystem(name="replay-server"),
  aRestartBackendManager: proc(actionData: JsObject) = data.restartSubsystem(name="session-manager"),
  aOpenTrace: proc(actionData: JsObject) = data.openTraceDialog(),
  aOpenTraceInNewTab: proc(actionData: JsObject) =
    # aOpenTraceInNewTab: create a new session then open the trace dialog
    # so the selected trace loads into the fresh session tab.
    createNewSession(data)
    data.openTraceInNewTab(),
  aRecordNewTrace: proc(actionData: JsObject) = data.showRecordNewTraceDialog(),
  aRecordFromLaunch: proc(actionData: JsObject) = data.recordFromLaunchConfig(actionData),
  aNewTraceTab: proc(actionData: JsObject) = createNewSession(data), aViewGeneratedCSource: # aNewTraceTab
  # The View menu's language-specific items (Generated-Code-Listing §13.4):
  # the Generated Code Listing operation for the active editor's caret, and
  # the Low Level Code pane — the stop's machine code, the generated C's for
  # a Nim recording. (Until 2026-11-12 both showed "not yet wired up".)
  proc(actionData: JsObject) = # aViewGeneratedCSource
    data.viewGeneratedCAtCaret(),
  aViewDisassembly: proc(actionData: JsObject) = # aViewDisassembly
    generated_code.showDisassembly(data),
  aTraceMacroAtCursor: proc(actionData: JsObject) = # aTraceMacroAtCursor
    ## Nim's compile-time tracing at the active editor's caret
    ## (`trace_macro.startNimTrace`, through the shared ViewModel).
    data.runNimTraceInActiveEditor(ntaMacro),
  aTraceStaticBlockAtCursor: proc(actionData: JsObject) = # aTraceStaticBlockAtCursor
    data.runNimTraceInActiveEditor(ntaStaticBlock),
  aCollabInvite: proc(actionData: JsObject) = # aCollabInvite
    collab_bridge.openCollabPopover(),
  aRetiredTimeline: proc(actionData: JsObject) = discard, aStartAgenticWorktreeSession: # aRetiredTimeline: the Timeline panel is removed
  proc(actionData: JsObject) = # aStartAgenticWorktreeSession
    agentic_session_launcher.startAgenticWorktreeSessionFromCommandPalette(),
  videoPlayerTogglePlay: # --- M4 Visual Replay / Video Player handlers ----------------------------
  # Each handler delegates to ``dispatchVideoPlayerAction`` on the live
  # VideoPlayerVM instance.  Focus scoping is the keymap's: the player's rows
  # (``keymap/overlay_rows``) are its pane's, and ``ui/key_router.nim`` puts
  # that pane on the scope path while ``videoPlayerHasFocus()`` — so the
  # handlers themselves do not re-check focus.  This keeps
  # the handlers usable from menus, the command palette, and the Playwright
  # test hook (``__CODETRACER_TEST__.videoPlayerAction``) without requiring a
  # focused panel.  When the VM is not constructed (no visual recording
  # loaded) the handlers are silent no-ops.
  # Spec: codetracer-specs/GUI/Debugging-Features/Visual-Replay.md §Keyboard Shortcuts.
  proc(actionData: JsObject) = # videoPlayerTogglePlay
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaTogglePlay),
  videoPlayerRewind: proc(actionData: JsObject) = # videoPlayerRewind
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaRewind),
  videoPlayerFastForward: proc(actionData: JsObject) = # videoPlayerFastForward
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaFastForward),
  videoPlayerStepFrameBack: proc(actionData: JsObject) = # videoPlayerStepFrameBack
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaStepFrameBack),
  videoPlayerStepFrameForward: proc(actionData: JsObject) = # videoPlayerStepFrameForward
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaStepFrameForward),
  videoPlayerStepDrawBack: proc(actionData: JsObject) = # videoPlayerStepDrawBack
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaStepDrawBack),
  videoPlayerStepDrawForward: proc(actionData: JsObject) = # videoPlayerStepDrawForward
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaStepDrawForward),
  videoPlayerJumpStart: proc(actionData: JsObject) = # videoPlayerJumpStart
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaJumpStart),
  videoPlayerJumpEnd: proc(actionData: JsObject) = # videoPlayerJumpEnd
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaJumpEnd),
  videoPlayerTogglePicker: proc(actionData: JsObject) = # videoPlayerTogglePicker
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaTogglePicker),
  videoPlayerCancelPicker: proc(actionData: JsObject) = # videoPlayerCancelPicker
    let vm = video_player.currentVideoPlayerVM()
    if not vm.isNil: discard dispatchVideoPlayerAction(vm, VpaCancelPicker),
  aVerification: proc(actionData: JsObject) = # aVerification
    data.openLayoutTab(Content.Verification),
  aHistoryBack: # The five debug-toolbar controls that gained chords. Each one hands the
  # toolbar's own action id to `DebugControlsVM.invokeToolbarAction` — the
  # route the button's click takes — so the chord cannot drift from the click. Appended at the end, in enum order, matching the five members
  # added at the end of `ClientAction`.
  proc(actionData: JsObject) = # aHistoryBack
    debug_toolbar.invokeDebugToolbarAction("history-back"),
  aHistoryForward: proc(actionData: JsObject) = # aHistoryForward
    debug_toolbar.invokeDebugToolbarAction("history-forward"),
  aRunToEntry: proc(actionData: JsObject) = # aRunToEntry
    debug_toolbar.invokeDebugToolbarAction("run-to-entry"),
  aResetOperation: proc(actionData: JsObject) = # aResetOperation
    debug_toolbar.invokeDebugToolbarAction("reset-operation"),
  aRunTests: proc(actionData: JsObject) = # aRunTests
    debug_toolbar.invokeDebugToolbarAction("run-tests"),
  aKeyboardShortcuts: proc(actionData: JsObject) = # aKeyboardShortcuts
    openShortcutsDialog(),
  aToggleReadOnly: proc(actionData: JsObject) = # aToggleReadOnly
    ## `Ctrl+E` (`editor.toggle-read-only`). The one action the key router
    ## runs for it with the caret anywhere — it used to be two, by focus.
    data.toggleReadOnly(),
  aApplyEditAndReload: proc(actionData: JsObject) = # aApplyEditAndReload
    ## Apply a source/parameter edit to the running process through the HCR
    ## path, with no restart.
    ##
    ## The edit itself comes from `actionData.edit` when a caller supplies one
    ## and from the `CODETRACER_HCR_EDIT` environment variable otherwise. There
    ## is deliberately NO silent default: an apply-edit command that pushed some
    ## edit nobody named would be a worse thing than one that refuses, so the
    ## no-edit case is surfaced in the UI as a refusal with a sentence saying
    ## how to supply one.
    ##
    ## An input widget for typing the edit is NOT part of this action; that is
    ## the Scene-1 live-edit UX and belongs with the milestone that owns it.
    ## What is here is the command, its place in the menu and the palette, and
    ## the surfacing of every answer the provider can give.
    applyEditAndReload(actionData),
  aToggleLiveEditPanel: proc(actionData: JsObject) = # aToggleLiveEditPanel
    ## Open (or close) the Scene-1 live-edit panel — the input widget the
    ## action above deliberately did not have.
    ##
    ## Appended at the END of this array, matching the enum member appended at
    ## the end of `ClientAction`. The keyed form this array is now written in
    ## makes a mismatch a build error rather than a silent re-pointing, but the
    ## keys must still appear in enum order for it to compile at all.
    toggleHcrLiveEditPanel(actionData),
  aLaunchUnderHcr: proc(actionData: JsObject) = # aLaunchUnderHcr
    ## Launch the project's configured target under hot code reload.
    ##
    ## Appended at the END of this array, matching the enum member appended at
    ## the end of `ClientAction`, and the keyed form makes a mismatch a build
    ## error (`invalid order in array constructor`) rather than a silent
    ## re-pointing of every handler after it.
    launchUnderHcr(actionData),
  aResetLayout: proc(actionData: JsObject) = # aResetLayout
    ## PLAT-45. View > Reset Layout — see `resetLayoutToSharedDefault`.
    resetLayoutToSharedDefault(data),
  aShowDetail: proc(actionData: JsObject) = # aShowDetail
    ## PLAT-70 Part B: the palette's **Show Detail** (`list.show-detail`).
    runPaletteOperation("list.show-detail", ""),
  aWidenColumn: proc(actionData: JsObject) = # aWidenColumn
    runPaletteOperation("table.resize-column", "+" & $ColumnStepCells),
  aNarrowColumn: proc(actionData: JsObject) = # aNarrowColumn
    runPaletteOperation("table.resize-column", "-" & $ColumnStepCells),
  aScrollViewLeft: proc(actionData: JsObject) = # aScrollViewLeft
    ## PLAT-70 Part I: the palette's **View: Scroll Left**.
    runPaletteOperation("view.scroll-left", ""),
  aScrollViewRight: proc(actionData: JsObject) = # aScrollViewRight
    runPaletteOperation("view.scroll-right", ""),
  aFindCancel: proc(actionData: JsObject) = # aFindCancel
    ## PLAT-70 Part C: **Find: Cancel and Return** (`find.cancel`).
    discard cancelEditorFind(),
  aTestsOpenInNewTab: proc(actionData: JsObject) = # aTestsOpenInNewTab
    ## Test-Results-Pane.md §9.3 — see `saveReplayOpenIn`.
    saveReplayOpenIn(data, topNewTab),
  aTestsOpenInCurrentTab: proc(actionData: JsObject) = # aTestsOpenInCurrentTab
    saveReplayOpenIn(data, topCurrentTab),
  aTestsRun: proc(actionData: JsObject) = # aTestsRun
    ## Test-Results-Pane.md §9.3 — see `runTestFromPalette`.
    runTestFromPalette(data, topNewTab),
  aTestsRunInCurrentTab: proc(actionData: JsObject) = # aTestsRunInCurrentTab
    runTestFromPalette(data, topCurrentTab),
  aRunProgram: proc(actionData: JsObject) = # aRunProgram
    ## Edit-Mode-Toolbar.md §9.4 — see `runProgramIn`.
    runProgramIn(data, topNewTab),
  aRunProgramInCurrentTab: proc(actionData: JsObject) = # aRunProgramInCurrentTab
    runProgramIn(data, topCurrentTab),
  aInlineBreakpoint: proc(actionData: JsObject) = data.toggleInlineBreakpointAtCaret(),
  aConstraints: proc(actionData: JsObject) = # aConstraints
    data.openLayoutTab(Content.Constraints),
  aTraceConstantAtCursor: proc(actionData: JsObject) = # aTraceConstantAtCursor
    data.runNimTraceInActiveEditor(ntaConstant),
  aTraceEval: proc(actionData: JsObject) = # aTraceEval
    data.runNimTraceInActiveEditor(ntaEval),
  aToggleSharedEditor: proc(actionData: JsObject) = # aToggleSharedEditor
    ## The developer setting `sharedEditor`, switched in this window: every
    ## open source editor re-mounts with the other editor.
    setSharedEditorOverride(not sharedEditorEnabled(data.config))
    remountSourceEditors(data)
    refreshCommandPaletteMenuIndex(data),
  aKeymapCua: proc(actionData: JsObject) = selectDesktopKeymap(bkCua),
  aKeymapEmacs: proc(actionData: JsObject) = selectDesktopKeymap(bkEmacs),
  aKeymapVim: proc(actionData: JsObject) = selectDesktopKeymap(bkVim),
  aKeymapKakoune: proc(actionData: JsObject) = selectDesktopKeymap(bkKakoune),
  aToggleFormattedSourceView: proc(actionData: JsObject) = # aToggleFormattedSourceView
    ## A minified source's formatted view, on or off for this session
    ## (`ui/formatted_source_view`): the replay server steps by the view's
    ## lines and the editor follows it from the next stop.
    let dbg = data.services.debugger
    let path = $dbg.location.path
    let t = toggledFormattedView(dbg.formattedSourceView, path)
    dbg.formattedSourceView = t.on
    dbg.setActiveSourceView(cstring(t.viewPath))
    data.viewsApi.infoMessage(cstring(t.notice)),
  aVcs: proc(actionData: JsObject) = data.openLayoutTab(Content.VCS),
  aToggleWordWrap: proc(actionData: JsObject) = # aToggleWordWrap
    ## View > Word Wrap: the active editor's file (`ui/word_wrap`), the
    ## operation `Alt+Z` and the palette run (`key_router`).
    if not toggleActiveWordWrap(data):
      data.viewsApi.warnMessage(cstring"Toggle Word Wrap needs an open editor"),
  # View > Fonts (D-81, `ui/code_font`): one action per code face, in the
  # menu's order.
  aCodeFont0: proc(actionData: JsObject) = data.selectCodeFont(0),
  aCodeFont1: proc(actionData: JsObject) = data.selectCodeFont(1),
  aCodeFont2: proc(actionData: JsObject) = data.selectCodeFont(2),
  aCodeFont3: proc(actionData: JsObject) = data.selectCodeFont(3),
  aCodeFont4: proc(actionData: JsObject) = data.selectCodeFont(4),
  aCodeFont5: proc(actionData: JsObject) = data.selectCodeFont(5),
  aCodeFont6: proc(actionData: JsObject) = data.selectCodeFont(6),
  aCodeFont7: proc(actionData: JsObject) = data.selectCodeFont(7),
  aExtensions: proc(actionData: JsObject) = openExtensionsVirtualTab(data),
  # The editor settings' items (`viewmodels/editor_menu`, `ui/editor_options`):
  # View › Render Whitespace, View › Line Numbers, View › Indentation and
  # File › Preferences › Editor.
  aToggleRenderWhitespace: proc(actionData: JsObject) = runEditorMenuAction(data, aToggleRenderWhitespace),
  aLineNumbersOn: proc(actionData: JsObject) = runEditorMenuAction(data, aLineNumbersOn),
  aLineNumbersRelative: proc(actionData: JsObject) = runEditorMenuAction(data, aLineNumbersRelative),
  aLineNumbersOff: proc(actionData: JsObject) = runEditorMenuAction(data, aLineNumbersOff),
  aToggleInsertSpaces: proc(actionData: JsObject) = runEditorMenuAction(data, aToggleInsertSpaces),
  aToggleDetectIndentation: proc(actionData: JsObject) = runEditorMenuAction(data, aToggleDetectIndentation),
  aTabWidth2: proc(actionData: JsObject) = runEditorMenuAction(data, aTabWidth2),
  aTabWidth4: proc(actionData: JsObject) = runEditorMenuAction(data, aTabWidth4),
  aTabWidth8: proc(actionData: JsObject) = runEditorMenuAction(data, aTabWidth8),
  aCursorSurroundingLines0: proc(actionData: JsObject) = runEditorMenuAction(data, aCursorSurroundingLines0),
  aCursorSurroundingLines3: proc(actionData: JsObject) = runEditorMenuAction(data, aCursorSurroundingLines3),
  aCursorSurroundingLines5: proc(actionData: JsObject) = runEditorMenuAction(data, aCursorSurroundingLines5),
  aCursorSurroundingLines10: proc(actionData: JsObject) = runEditorMenuAction(data, aCursorSurroundingLines10),
  aToggleMatchBrackets: proc(actionData: JsObject) = runEditorMenuAction(data, aToggleMatchBrackets),
  aToggleOccurrencesHighlight: proc(actionData: JsObject) = runEditorMenuAction(data, aToggleOccurrencesHighlight)
]

data.actions = actions

# Build-error navigation, assigned BY NAME rather than by position in the
# array literal above.
#
# `actions` is a positional `array[ClientAction, ClientActionHandler]` of 184
# entries, and `aGotoNextError` / `aGotoPreviousError` sit at ordinals 101 and
# 102 in the middle of an unbroken run of ~40 `nil`s. Editing the literal in
# place is a silent off-by-one away from binding a different action, and it
# would still compile. Naming the member is checked by the compiler and is the
# same form `data.actions[ClientAction.build] = ...` already uses below.
#
# The two members are not new: they have been in the enum since
# `frontend.nim:122-123` with their menu entries commented out at
# `ui_js.nim:849-850` and no handler anywhere — live enum members that nothing
# could ever reach. This is the wiring they were missing.
data.actions[ClientAction.aGotoNextError] = proc(actionData: JsObject) =
  errors.gotoNextBuildError()
data.actions[ClientAction.aGotoPreviousError] = proc(actionData: JsObject) =
  errors.gotoPreviousBuildError()

# The notification history and the bug report, for the same reason and in the
# same by-name form. `aNotifications` and `aReportProblem` are two more live
# enum members sitting in that unbroken run of `nil`s — `aReportProblem` in the
# four-`nil` group with `aUserManual`, `aSuggestFeature` and `aAbout` — so the
# positional literal is exactly as unsafe to edit here as it was there.
#
# Both surfaces were COMPLETE and unreachable. `showNotifications` had no
# assignment anywhere in the tree; `showBugReport`'s only one set it to
# `false`. These two lines and the menu entries above are the whole of the
# wiring they were missing.
#
# A toggle, not a one-way open: the same menu item closes what it opened. The
# bug report is a status-bar popover; the notification history is the right
# sidebar's Notifications panel (`status.toggleNotificationsPane`). `sendBugReport` still sets `showBugReport = false` on submit, so a
# sent report closes its own form.
#
# `isNil` guarded like every other `data.ui.status` reader in this file: the
# status component is constructed with the UI and a menu action can arrive
# before it on a slow start.
data.actions[ClientAction.aNotifications] = proc(actionData: JsObject) =
  # The history is a right-sidebar panel now (`Content.Notifications`), so
  # the menu item opens and closes that panel like a click on its strip tab.
  toggleNotificationsPane(data)
data.actions[ClientAction.aReportProblem] = proc(actionData: JsObject) =
  if not data.ui.status.isNil:
    data.ui.status.showBugReport = not data.ui.status.showBugReport
    data.ui.status.redraw()

# Help > About CodeTracer (the application menu's item on macOS): the dialog
# `ui/about_dialog` draws from the shared About model (About-Dialog.md). By
# name, like the two above, because `aAbout` is the last member of the same
# four-`nil` group.
data.actions[ClientAction.aAbout] = proc(actionData: JsObject) =
  openAboutDialog()

when defined(ctWeb):
  # The entry arms must be MUTUALLY EXCLUSIVE: this one and the dev server's
  # `when not defined(ctWeb)` below. The defect this arm was added to fix was
  # an entry-arm structure problem: "not Electron" was written as though it
  # meant "the browsersync dev server", the web build fell into it by default,
  # and the page could not start.
  #
  # The entry layer, imported HERE and not in the module's import list, because
  # it is web-only: `ui/web_entry_surface.nim` reads `window.location` and
  # mounts the bundled template, neither of which an Electron renderer build
  # has any use for. The desktop arm's import graph is unchanged by this file.
  import ui/web_entry_surface
  # The Build/Run call path, web-only for the same reason: it reaches
  # `ctPlatform().process` expecting the wasm host a browser tab has and an
  # Electron renderer does not.
  import ui/web_noir_build
  # `NoirTestResponse` -> `TestEvent`s, so the Test Results pane is fed by the
  # fold every other run producer is fed by. Web-only for `web_noir_build`'s
  # reason: nothing else in this file has a `NoirTestResponse` to convert.
  from viewmodel/viewmodels/noir_test_run import noirTestRunEvents
  import ui/web_replay_host
  # Where the user's edits live. `web_project_store` is the one mutable
  # project — backend-neutral, so `web_entry_surface` can keep compiling on the
  # C backend for unit tests — and `web_project_persistence` is the js-only
  # half that connects it to the OPFS store `boot()` already opened.
  import ui/web_project_store
  import ui/web_project_persistence
  from viewmodel/platform/web_entry import
    EntryResolution, EntryVerdict, evTemplate, entryPath, entryPathOnHost,
    # WD7: the one form that may carry a substrate-allocated session.
    # `/p/{locator}` is `classifyPath`'s project form, and taking the value
    # from there rather than re-reading `window.location` is the same rule
    # every other arm in this proc follows — a second `classifyPath` in this
    # file is the drift `web_entry.nim`'s header warns about.
    efProject,
    # WHICH PRODUCT THIS ADDRESS IS. Web-only, because only a served page has
    # an address to be a product of; the desktop keeps `displayed_product`'s
    # default, which is the same constant this resolves to for the neutral root.
    productNameFor
  # WD7's request path: the two HTTP calls that ask the substrate for this
  # project's session. Web-only, and deliberately in `ui/` rather than in
  # `viewmodel/platform/` — `src/frontend/ui/` is not reachable from
  # `web_main.nim`, which `ci/test/noir-studio-signed-out.sh` requires to have
  # ZERO egress sites. That unreachability is the construction half of
  # `Hosted-Session-Allocation.md` §5's `test_noir_studio_allocates_nothing`.
  import ui/session_allocation_client
  # The revision this page was served as, for the surfaces that show it.
  # Web-only alongside `web_entry_surface`, for the same reason: only a served
  # deployment has a descriptor to read.
  from viewmodel/platform/web_deployment import buildIdentityOf
  from viewmodel/platform/displayed_build_identity import
    setDisplayedBuildIdentity
  from viewmodel/platform/noir_template import
    ProjectTemplate, templateFor, hasFiles, templateFileCount

  # `web_boot` is imported at the TOP of this file, not here, and its header
  # explains why the position is load-bearing. The short version of what it
  # does: `installPlatform` writes a module-level `var` in
  # `viewmodel/platform/platform.nim`, a `nim js` program gets exactly one of
  # those, and the deployment used to run TWO programs — `web.js` booted and
  # `ui.js` rendered. Measured on the baseline pair, and it is the cleanest
  # statement of the defect available: `web.js` contained
  # `installPlatform__viewmodelZplatformZplatform_u99`, and `ui.js` contained
  # no `installPlatform` at all, the symbol having been eliminated as dead code
  # because nothing in the renderer could ever install a platform. Every
  # `ctPlatform()` here therefore returned `uninstalledProfile`: `pkHeadless`,
  # every capability absent, every operation refusing.

  # -------------------------------------------------------------------------
  # THE WEB BUILD'S ENTRY POINT — the call that was missing.
  #
  # ## The defect this replaces, measured on the deployed page
  #
  # `ide.codetracer.com` served `web.js` and `ui.js`, both correct and both
  # 200, and painted nothing: `#dom-root` was empty and the only text on the
  # page was the boot arm's diagnostic line. Every deploy check was green,
  # because each one asserted a step rather than the artefact — the shape
  # Verification-Harness-Traps.md calls trap 2.
  #
  # What a browser said, and no check did, was:
  #
  #     Uncaught ReferenceError: monaco is not defined
  #       at ui.js:65313            (ui/agent_activity.nim:46)
  #
  # `ui.js` died during module initialisation, roughly a quarter of the way in,
  # on a module-level `monaco.editor.createModel` — because the generated entry
  # document shipped none of the third-party bundle the renderer has always been
  # loaded beside. That is fixed in `platform/web_deployment.nim`, which now
  # renders the renderer's real document.
  #
  # Past that, the tail of this file was the second wall and this block is it.
  # The old code was a two-way gate — Electron, or "not Electron", where "not
  # Electron" meant the browsersync DEV SERVER:
  #
  #     if not inElectron:
  #       var io {.importc.}: ...            # socket.io, from a <script> tag
  #       var frontendSocketPort {.importc.} # injected by views/server_index.ejs
  #       startIPC()                          # opens a websocket, and ONLY the
  #                                           # socket's 'connect' handler calls
  #                                           # configure(data)
  #
  # A statically hosted tab is neither arm. It has no `io` and no injected
  # globals, so `startIPC()` throws `ReferenceError: frontendSocketParameters is
  # not defined` on its first line (confirmed by serving this exact `ui.js`
  # beside the third-party bundle); and even had it not thrown, `configure(data)`
  # sits inside a `connect` callback for a websocket server that does not exist
  # on a CDN and is not going to. The web build could not mount by construction.
  #
  # ## Why an in-page transport rather than no transport
  #
  # `configureIPC(data)` registers ~99 handlers through `data.ipc.on`, and forty
  # call sites across the renderer do `data.ipc.send`. Leaving `data.ipc` nil
  # would move the failure from module init to the first click, which is worse:
  # it is the same blank page, later, and attributable to nothing.
  #
  # So the web arm installs a real object with the same two methods. `on`
  # records; `send` has nowhere to go and SAYS SO on the console rather than
  # failing silently, which is what makes an unported feature legible when
  # someone clicks it. `deliver` is the third method and is the point: it lets
  # the page hand the renderer an event locally, on the same path a host would.
  #
  # `respond` is the fourth, and it is what makes the FIRST SCREEN possible
  # rather than merely legible. Some of those ~99 messages are not
  # notifications but QUESTIONS: `utils.asyncSend` registers a future, sends
  # `CODETRACER::<id>`, and waits for the host to answer on
  # `CODETRACER::<id>-received`. `tab-load` is one, and it is the one edit mode
  # cannot do without — `openNewEditorView` awaits it for the source of the
  # file it is about to show. Warned-about-and-dropped, that await never
  # settles, and the result is a permanently blank editor with nothing in the
  # page to say why.
  #
  # A responder is therefore a HOST CAPABILITY implemented in the page, not a
  # bypass: `ui/web_entry_surface.installTemplateHost` answers `tab-load` out
  # of the bundled template with the same `{argId, value}` message
  # `index/config.sendTabInfo` sends, so `renderer.onTabLoadReceived` resolves
  # the same future the same way. The renderer cannot tell the two apart, which
  # is the property that keeps this one door and not two.
  proc newWebIpc(): js {.importjs: """
(function () {
  var handlers = {};
  var responders = {};
  var deferHostReply = function (fn) { setTimeout(fn, 0); };
  return {
    handlers: handlers,
    responders: responders,
    on: function (id, code) {
      (handlers[id] = handlers[id] || []).push(code);
    },
    respond: function (id, code) {
      responders[id] = code;
    },
    send: function (id, payload) {
      var responder = responders[id];
      if (responder) {
        // ASYNCHRONOUSLY, and this is a correctness requirement rather than a
        // nicety. `utils.asyncSend` calls `ipc.send` from INSIDE the promise
        // executor and only registers `asyncSendCache[id][argId]` on the line
        // AFTER the promise is constructed. A responder that answers
        // synchronously therefore resolves the future before that line runs,
        // and the resolve wrapper's `jsdelete data.asyncSendCache[id][argId]`
        // dereferences an undefined map — measured, as
        // `TypeError: Cannot convert undefined or null to object` thrown out
        // of `CODETRACER::tab-load-received`, with the editor left blank.
        //
        // A real host is a process away, so its reply is always at least a
        // task later. Deferring here makes the in-page host obey the same
        // ordering the renderer was written against instead of asking every
        // responder to remember to.
        //
        // `deferHostReply` is a named helper rather than an inline
        // `setTimeout` so that `ci/test/web-renderer-mounts.sh`'s arm E can
        // substitute ONE unique line and reconstruct the synchronous state
        // exactly. An inline call would need a needle that also matches the
        // renderer's other `setTimeout`s.
        deferHostReply(function () {
          try { responder.call(responder, undefined, payload); }
          catch (e) { console.error('codetracer-web: responder for ' + id +
                                    ' threw', e); }
        });
        return;
      }
      console.warn('codetracer-web: no host for ' + id +
                   ' — this surface is not ported to the browser yet', payload);
    },
    deliver: function (id, payload) {
      var hs = handlers[id] || [];
      for (var i = 0; i < hs.length; i++) {
        try { hs[i].call(hs[i], undefined, payload); }
        catch (e) { console.error('codetracer-web: handler for ' + id +
                                  ' threw', e); }
      }
      return hs.length;
    }
  };
})()""".}

  proc reportWebRenderer(line: cstring) {.importjs: """
(function (s) {
  try { if (typeof console !== 'undefined') { console.log(s); } } catch (e) {}
  try {
    if (typeof document !== 'undefined') {
      var el = document.getElementById('codetracer-renderer');
      if (el) { el.textContent = s; }
    }
  } catch (e) {}
})(#)""".}
    ## Reported the same way `web_main.nim` reports the boot line, and for the
    ## reason its header gives: a page wants it in the DOM, a headless check
    ## wants it on the console, and both must be the same fact. The prefix is
    ## what `ci/test/web-renderer-mounts.sh` reads.
    ##
    ## Deliberately a SEPARATE element from `#codetracer-boot`: the two arms
    ## report independently, and a renderer that failed while the loop arm
    ## succeeded is exactly the state that shipped. Writing both into one
    ## element would let the later one erase the evidence of the earlier.

  proc hideWebRendererStatus() {.importjs: """
(function () {
  try {
    if (typeof document !== 'undefined') {
      var el = document.getElementById('codetracer-renderer');
      if (el) { el.hidden = true; }
      var boot = document.getElementById('codetracer-boot');
      if (boot) { boot.hidden = true; }
    }
  } catch (e) {}
})()""".}
    ## Hides BOTH arms' status lines once a surface has mounted, and the boot
    ## line is the one that was left behind.
    ##
    ## ## Why it matters more than tidiness
    ##
    ## `#codetracer-boot` was never hidden. On the deployed `/noir` it was not
    ## VISIBLE either — but only by accident: it sits at (0,0) and `#menu`,
    ## which comes later in the document, painted over it. So 379 characters of
    ## developer diagnostic were laid out in the page, counted by `innerText`,
    ## and invisible to a user. Measured, 2026-09-01:
    ##
    ##     innerText           425 characters
    ##     readable by a user   46 characters   (the six template file names)
    ##
    ## `ci/test/web-renderer-mounts.sh` asserted `visibleTextLength > 200`, so
    ## its "there is a product on this page" check was being satisfied almost
    ## entirely by a log line nobody can see — and would have passed over a
    ## page that rendered nothing else. That is the trap this campaign keeps
    ## finding, in the INSTRUMENT this time rather than in the product.
    ##
    ## Two fixes, and both were needed. The probe now measures painted text
    ## with a Range and a hit test (`paintedText`), and the diagnostic stops
    ## being in the page at all once the product is on it. A status line whose
    ## invisibility depends on another element's stacking order is not hidden,
    ## it is lucky.
    ##
    ## FAILURES STILL SAY SO. This runs only on the success path; a refusal or
    ## an exception leaves both lines visible, which is the one time a user
    ## needs to be told something.

  const webRendererLinePrefix* = "codetracer-web-renderer:"

  proc modifiedEditorNames(): seq[string] =
    ## The project-relative names of every editor with unsaved changes.
    ##
    ## Read from `data.saveTargets()` — the same list `renderer.saveFiles`
    ## walks — so the names in the pane header are the files that were actually
    ## written and not a second, drifting idea of what "modified" means. Taken
    ## BEFORE the save, because `onSavedFile` clears `changed` and the list
    ## would be empty afterwards.
    for target in data.saveTargets():
      if target.changed and target.editorReady and not target.untitled:
        let relative = web_entry_surface.projectRelative(
          web_project_store.currentProject(), target.name)
        result.add(if relative.len > 0: relative else: target.name)

  proc saveThenCompile(runAfter: bool) =
    ## EMT-D17, and the reason Ctrl+B alone is enough to compile an edit.
    ##
    ## ## Why the save is unconditional, and why Build gets it too
    ##
    ## The decision is written for Run — "Run **saves all modified editors
    ## first, unconditionally**, and the Build pane header names the files
    ## saved" — and its reasoning is that a recording replayed against source
    ## on disk must match the source on screen. Build has the same requirement
    ## for a stronger reason here: an unsaved buffer is not in
    ## `currentProject()`, so a Build that did not save would compile the last
    ## SAVED bytes and paint a result about code the user has since changed.
    ## That is the original defect with a smaller radius, and it is exactly
    ## what a visitor pressing Ctrl+B after typing would hit.
    ##
    ## This is also what the desktop already does: `update(build = true)` calls
    ## `data.saveFiles()` before restarting anything. So both platforms save on
    ## Build, through the same proc, for the same reason.
    ##
    ## ## Why a `setTimeout` and not a straight call
    ##
    ## `saveFiles` sends `CODETRACER::save-file` per modified buffer, and
    ## `newWebIpc.send` hands every responder to `deferHostReply`, which is
    ## `setTimeout(fn, 0)`. The save host is therefore not applied to
    ## `currentProject()` until a later macrotask — so compiling on this tick
    ## would compile the bytes from BEFORE the save, which is the whole bug.
    ##
    ## A zero-delay timer queued after them runs after them: the HTML standard
    ## orders timers of equal delay by insertion, and `saveFiles` has already
    ## queued all of its sends synchronously by the time this line runs. This is
    ## the same ordering guarantee `deferHostReply` itself is built on, and its
    ## comment explains why the deferral cannot simply be removed.
    ##
    ## A microtask would NOT do: `queueMicrotask` drains before the next
    ## macrotask, so it would run before the very responders it is waiting for.
    let saved = modifiedEditorNames()
    data.saveFiles()
    discard windowSetTimeout(proc() =
      if runAfter: web_noir_build.startNoirRun(saved)
      else: web_noir_build.startNoirBuild(saved), 0)

  proc startWebRenderer() =
    ## Install the transport, configure the renderer, mount the first surface.
    ##
    ## The three steps are the desktop's three steps in the desktop's order —
    ## `configureIPC`, `configure`, then a surface — and that ordering is not
    ## cosmetic: `configure` binds shortcuts and installs the panel services
    ## that a mounted surface goes on to use.
    ##
    ## EVERY STEP IS INSIDE THE REPORT. An exception here used to be an
    ## uncaught error in a tab, invisible to every check that ran against this
    ## deployment — traps doc, trap 3: "a module that fails to load leaves no
    ## in-page error". Now a failure names itself in the DOM and on the console,
    ## in the same sentence shape as a success, so the CI assertion can tell
    ## "did not mount" from "mounted" instead of finding an absence either way.
    try:
      ipc = newWebIpc()
      data.ipc = ipc
      configureIPC(data)
      configure(data)

      # WHAT THIS PAGE WAS BUILT FROM, read out of the entry document once and
      # handed to the surfaces that show it (the welcome screen's version line
      # and the status bar's right-hand group).
      #
      # HERE, before either surface mounts, and exactly once. The descriptor is
      # already in the DOM — no request — and `rendererDeploymentDescriptor`
      # is the one reader of it, so this adds a use rather than a second
      # source. A page whose document carries no `commit` sets the empty
      # identity, both surfaces render nothing, and that is a correct
      # deployment rather than a failure.
      setDisplayedBuildIdentity(
        buildIdentityOf(web_entry_surface.rendererDeploymentDescriptor()))

      # THE CALL THAT WAS MISSING, and the reason `/noir` opened the welcome
      # screen. `ui/web_entry_surface.nim`'s header has the full account; the
      # short version is that `classifyPath`, `resolveEntry` and
      # `currentEntryRequest` were all correct, all tested, and all
      # unreachable, so this arm mounted one surface at every address the
      # deployment serves.
      let entry = web_entry_surface.currentRendererEntry()
      let hostLanguage = web_entry_surface.currentRendererHostLanguage()

      # WHICH PRODUCT THIS PAGE IS, named here because this is the first line
      # that knows.
      #
      # The served document cannot know. `renderRewriteConfig` points every
      # prefix at one file and the deployment serves that one file to
      # `ide.codetracer.com/`, to `ide.codetracer.com/noir` and to
      # `noirstudio.dev` alike — so its `<title>` is a single string for three
      # addresses, and it used to be a string that named both products at once.
      # It now names the deployment's own canonical root, which is right for
      # that root and is what the language hosts correct here.
      #
      # `entry.languageEntry`, so both spellings of Noir Studio arrive as one:
      # `currentRendererEntry` already folded the host's language and the
      # path's into that field, and re-deriving either here would be the second
      # `classifyPath` `web_entry.nim`'s header forbids.
      #
      # Setting `document.title` rather than only pushing the name: a visitor
      # who never opens a recording still bookmarks the page, and until this
      # line ran that bookmark carried the generated document's string.
      let product = productNameFor(entry.languageEntry)
      setDisplayedProductName(product)
      dom.document.title = cstring(product)
      # `entry.form` and not a path test: which template an address serves is
      # `templateFor`'s decision, and re-deriving "is this the demo" here would
      # be the second `classifyPath` `web_entry.nim`'s header forbids. It must
      # be the same pair `prepareProject` was given below — see `templateFor`.
      let tmpl = templateFor(entry.languageEntry, entry.form)

      # Rule 5's third row, and it must happen BEFORE the mount rather than
      # after: the surface is what a user then interacts with, and a Back press
      # arriving between the two would find `/noir/new` still on the stack.
      if entry.replacesHistoryEntry:
        # `entryPathOnHost`, not `entryPath`: on a host whose ROOT is the
        # language entry point, `/new` must be replaced by `/` and not by
        # `/noir`. Replacing it with `/noir` would move the visitor off the
        # root of the domain they came to, which is the one outcome
        # "not a mere redirect — the user stays on this domain" rules out.
        web_entry_surface.jsReplaceHistoryEntry(
          cstring(entryPathOnHost(entry.languageEntry, hostLanguage)))

      # WD7 — ASK THE SUBSTRATE FOR THIS PROJECT'S SESSION.
      #
      # `Hosted-Session-Allocation.md` §1.1's allocation layer is *"a runtime
      # API call on a user gesture"*, and arriving at `/p/{locator}` is that
      # gesture. Everything else about a session is the substrate's:
      # `session_allocation_client` reads the project's descriptor, asks if and
      # only if the descriptor declares a session runtime, and reports the
      # substrate's own reason when it will not.
      #
      # **ASYNCHRONOUS, AND NOTHING WAITS ON IT.** §3.1a's whole argument
      # against reading the per-project record at the edge is that it would put
      # an API call on the path before first paint; putting a blocking one
      # there from inside the bundle instead would be the same cost in a
      # different file. The call is ISSUED here, before the mount below, and
      # the mount does not wait — `startSessionForProject` returns as soon as
      # the request is away and reports through its callback, so first paint is
      # unchanged whether the substrate answers in 20 ms or never. That is also
      # why a refusal arrives as a notification over a mounted page rather than
      # as an error page: there is no state in which the page is waiting to be
      # told.
      #
      # `entry.form` AND a non-empty locator, which are the two conditions
      # `classifyPath` already decided. No other form allocates — in
      # particular the bare and language roots do not, which is what keeps Noir
      # Studio on `interactive-session-substrate.md` §8's
      # "live, no substrate dependency" row.
      #
      # THE ONLY THING THIS ARM ADDS TO A REFUSAL IS A PLACE TO READ IT.
      # §3.2: *"CodeTracer surfaces the reason; it does not re-derive the
      # decision."* There is no `case` over reasons here and none below — the
      # text is the substrate's.
      if entry.form == efProject and entry.locator.len > 0:
        session_allocation_client.startSessionForProject(entry.locator,
          proc(start: session_allocation_client.SessionStart) =
            let refusal = session_allocation_client.sessionStartFailureText(start)
            if refusal.len > 0:
              console.error cstring"CODETRACER::session: ", refusal.cstring
              data.viewsApi.showNotification(newNotification(
                NotificationKind.NotificationError, refusal)))

      # §1b.3 step 6 — "Never a blank editor, never an error page". Every arm
      # below mounts something; the choice is WHICH, and it follows from the
      # verdict rather than from a path test here. A second `classifyPath` in
      # this file is exactly the drift `web_entry.nim`'s header warns about.
      let wantsTemplate = entry.verdict == evTemplate and tmpl.hasFiles

      # ISSUE #735 — THE WEB WELCOME SCREEN'S ONE LIVE START OPTION, wired here
      # for `installNoirBuildCommands`' reason one screen over: this is the only
      # place that holds `ui/welcome_screen` and `ui/web_entry_surface` at the
      # same time, and neither may import the other (the first is the shared
      # welcome surface, the second mounts panes and owns the project store).
      #
      # BEFORE the mount, unlike the build commands, because the callbacks
      # record is built once per mount and `mountWelcomeScreen` returns
      # early for an already-mounted screen — a handler installed afterwards
      # would not reach the view.
      #
      # Unconditional rather than `if not wantsTemplate`: the template arm never
      # mounts a welcome screen, so installing the handler there costs one
      # assignment and cannot fire, while a condition here would be a second
      # statement of which arm mounts what.
      welcome_screen.setWebWelcomeStartOptionHandler(proc(key: string) =
        case key
        of "new-file":
          if not web_entry_surface.enterNewFileEditMode():
            # The refusal is legible rather than a dead click: the only way
            # `enterNewFileEditMode` says no is a transport that is not there or
            # a bundled layout that did not parse, and both are build defects a
            # visitor cannot act on but a report can name.
            cerror "web: New file could not open an edit session"
        else:
          # NOT `discard`. Every other key on this arm is refused by
          # `WebHandledStartOptions`, so `triggerStartOption` returns before it
          # reaches a callback and this line is unreachable TODAY. It exists so
          # that the day someone makes another kind live without giving it an
          # arm, the click says so instead of doing nothing — which is the
          # shape of issue #734.
          cerror "web: no handler for start option '" & key & "'")

      let mounted =
        if wantsTemplate: web_entry_surface.enterTemplateEditMode(tmpl)
        else: welcome_screen.mountWebWelcomeScreen()
      # `edit-mode`, not `noir-template`, and the rename is the finding.
      #
      # The old name described a web-specific surface that drew a Filesystem
      # panel and nothing else. There is no such surface any more:
      # `enterTemplateEditMode` delivers `CODETRACER::no-trace`, which is the
      # message `ct edit <path>` and the welcome screen's "open recent folder"
      # both send, so what mounts is CodeTracer in Edit mode — its
      # GoldenLayout, its topbar, its panes — over the bundled project. A log
      # line that still said `noir-template` would be naming a thing the build
      # no longer contains.
      let surface = if wantsTemplate: "edit-mode" else: "welcome-screen"

      # THE CALL PATH THIS MILESTONE EXISTS FOR, and its position is
      # load-bearing. `enterTemplateEditMode` delivers `CODETRACER::no-trace`
      # SYNCHRONOUSLY through the in-page transport's `deliver`, and
      # `onNoTrace` calls `configureSessionMiddleware` — which is what creates
      # `build.buildVMInstance` and installs the DESKTOP `runBuild`
      # (`data.update(build=true)`, a message to a host this tab does not
      # have). So by the time control returns here the VM exists and carries
      # the wrong callback; installing before the mount would find no VM at
      # all, and installing inside `enterTemplateEditMode` would put a
      # platform reach into the surface module that mounts panes.
      #
      # Only on the template arm: the welcome screen has no open project, and
      # a Build button pointed at nothing is worse than one that is absent.
      if wantsTemplate and mounted:
        web_noir_build.installNoirBuildCommands()

        # THE TEST RESULTS PANE'S ▶, AND WHERE ITS ROWS COME FROM.
        #
        # Here for `installNoirBuildCommands`' reason, one pane over: this is
        # the only place that can see the pane's view-model, the project and
        # the toolchain driver at the same moment, and `web_noir_build` must
        # not import `ui/test_results` — it is the module that talks to the
        # wasm worker, and a Test Results pane is one of two surfaces over what
        # it produces (the BUILD pane is the other, and gets the same run
        # through `noir_build_producer`).
        #
        # `initTestResultsVM` first because the pane may not have been mounted
        # yet: `onNs9PanesCatalog` also calls it, and whichever runs first
        # creates the instance.
        test_results.initTestResultsVM()
        if not test_results.testResultsVMInstance.isNil:
          # THE INSTANCE IS READ AT FIRE TIME, NOT CAPTURED.
          #
          # A pane's instance can be REPLACED after this line — as
          # `initBuildVMFromSession` replaces `buildVMInstance` with the
          # session's — the hazard `web_noir_build.producerFor` guards
          # against with a comment that names it ("a producer captured earlier
          # would be writing into a VM no view is bound to — a build that ran,
          # succeeded, and painted nothing"). These callbacks used to hold the
          # ref from THIS moment, with no equivalent guard, so a replacement
          # after this line would have left them folding verdicts into a
          # view-model nothing renders: a run that worked and a pane that
          # never moved.
          #
          # A `ref` capture is not automatically safe. It follows MUTATION of
          # the object it points at; it does not follow REBINDING of the
          # variable that named it. The accessor does.
          #
          # THE RUNNER IS INSTALLED WITH `setRunTests` AND NOT ASSIGNED.
          # `runTests` is a `Signal[RunTestsProc]` (test_results_vm.nim:120), so
          # a plain field write would reach no observer and the pane would not
          # re-render when the runner arrives — the defect the Signal was
          # introduced to fix. Installation is against each tab's instance —
          # every one that exists and each created later
          # (`onEachTestResultsVM`); the callbacks below defer their read.
          # AND THE RUNNER ANSWERS. `RunTestsProc` returns the sentence saying
          # why a run did not start, and `startRun` files it into the pane's
          # `.test-results-failure` block. Nothing is discarded here: the three
          # states `startNoirTests` declines in — a build already running, no
          # project, no build view-model — are all states in which `canRun` is
          # TRUE, so the ▶ was live, took the click, and moved nothing.
          # ON EVERY TAB'S ViewModel: each tab has its own Test Results
          # ViewModel (`session_viewmodels.testResultsVMOf`), and the runner and
          # the row actions are the host's, the same for all of them.
          test_results.onEachTestResultsVM(proc(testsVM: TestResultsVM) =
            testsVM.setRunTests(
              proc(): string = web_noir_build.startNoirTests())

            # THE TWO PER-ROW CONTROLS, pointed at the two things they mean.
            #
            # They are installed TOGETHER and as three procs, because the pane
            # decides between them and the host must be able to honour whichever
            # it picks. Installing only the recorder would leave `⏵` disabled with
            # "No host in this build can open a recording" on every row — a
            # correct sentence about a wiring gap, which is not the same as a
            # correct product.
            #
            # `refresh` passes `openWhenDone = false`: it makes the recording and
            # leaves the reader in the pane. `recordAndOpen` passes the default,
            # which is the editor's Run-test behaviour — verdict, artefact, trace,
            # session.
            #
            # `openExisting` calls a proc that DISPATCHES NOTHING. That is the
            # affordance the user asked for by name ("this is not necessarily a
            # re-run") and the reason it is a separate host entry point rather
            # than a flag on the recorder: a flag could be got wrong and still
            # look right, whereas a proc with no `dispatch` in it cannot re-run a
            # test by accident.
            # THE TWO RECORDING ACTIONS SAY WHY THEY DID NOT RUN, exactly as
            # `openExisting` below already did. They reach
            # `startNoirTestRecording`, whose five refusals used to be console
            # lines — so `⟳` over a project with a Build in flight was a click
            # that changed nothing on screen.
            testsVM.setRowActions(
              refresh = proc(testId, selector: string) =
                let refusal = web_noir_build.startNoirTestRecording(
                  selector, newSessionTab = false, openWhenDone = false)
                if refusal.len > 0 and
                   not test_results.testResultsVMInstance.isNil:
                  test_results.testResultsVMInstance.noteRowActionRefusal(
                    refusal),
              openExisting = proc(testId, selector: string) =
                let refusal = web_noir_build.openRetainedTestRecording(selector)
                if refusal.len > 0 and
                   not test_results.testResultsVMInstance.isNil:
                  # SAID, NOT SWALLOWED. The pane offered this control believing
                  # a recording was there; if the host disagrees the user is owed
                  # the sentence rather than a click that did nothing.
                  #
                  # `noteRowActionRefusal` and NOT `setRunAbsence` — see its
                  # header. One control failing must not grey out three others,
                  # and a transient refusal must not become a standing claim
                  # about what this deployment can do.
                  test_results.testResultsVMInstance.noteRowActionRefusal(
                    refusal),
              recordAndOpen = proc(testId, selector: string) =
                let refusal = web_noir_build.startNoirTestRecording(
                  selector, newSessionTab = false, openWhenDone = true)
                if refusal.len > 0 and
                   not test_results.testResultsVMInstance.isNil:
                  test_results.testResultsVMInstance.noteRowActionRefusal(
                    refusal))
            testsVM.setSecondaryRowActions(
              runSingleTest = proc(testId, selector: string) =
                let refusal = web_noir_build.startNoirTests()
                if refusal.len > 0 and
                   not test_results.testResultsVMInstance.isNil:
                  test_results.testResultsVMInstance.noteRowActionRefusal(
                    refusal),
              goToSource = test_results.openTestSourceLocation,
              deleteRecording = proc(testId, recordingId: string): string =
                ""))

          # AND THE PANE IS TOLD WHICH RECORDING NOW EXISTS.
          #
          # Without this the two controls above would be permanently in their
          # no-recording mode: `⏵` would say "record and open" over tests that
          # had just been recorded, and the fast path — the whole point of the
          # request — would never be reachable. `recordingId` is what the pane
          # paints into `data-ct-recording-id`, so this line is also what makes
          # "did that click re-execute?" a question a check can answer.
          web_noir_build.noirTestRecordingSink =
            proc(selector, recordingId, recordedAtText: string) =
              if test_results.testResultsVMInstance.isNil:
                return
              test_results.testResultsVMInstance.rememberRecordingForSelector(
                selector, recordingId, recordedAtText)

          # The run ends in the ViewModel it began in: the tab shown when it
          # started, which may no longer be the one shown when it settles.
          var runningTestsVM: TestResultsVM = nil
          web_noir_build.noirTestRunStarted = proc() =
            runningTestsVM = test_results.testResultsVMInstance
            if not runningTestsVM.isNil:
              runningTestsVM.beginRun()
          web_noir_build.noirTestRunSettled = proc() =
            let settledVM =
              if runningTestsVM.isNil: test_results.testResultsVMInstance
              else: runningTestsVM
            runningTestsVM = nil
            if not settledVM.isNil:
              settledVM.endRun()
            # THE EDITOR'S RUN-TEST BUTTON STOPS HERE, and this line is the
            # whole of the fix for the control that used to spin forever. It is
            # on SETTLED and not on success, because a refused run and a red
            # suite are answers too — the one state the button must never be
            # left in is "running" over a run that is not.
            editor.settleEditorTestRun()

          web_noir_build.noirConstraintsSink =
            proc(listing: string; packageDir: string; provenance: string) =
              # THE PANE COUNTS WHAT IT COMPILED. `reportFromAcirListing` reads
              # the rows of the listing this very compile produced; nobody
              # tells it a number. See `Generated-Code-Listing.md` §15.4 for
              # the constant this replaces and why there was no correct value
              # to write into it.
              constraints.initConstraintsVM()
              if constraints.constraintsVMInstance.isNil:
                return
              if listing.len == 0:
                # ORDINARY, not a fault: a compiler module older than
                # `VfsResponse.acir_listing` answers without one — which is
                # every build on the current deploy pin.
                #
                # THIS NO LONGER BLANKS THE PANE. `setAbsence` replaced the
                # whole report, so a successful build turned three correct
                # named counts into the word "unavailable"; measured on the
                # live site, that is what pressing BUILD did. The counts were
                # not invalidated by a compile that declined to print its
                # opcodes, so they stay and the reason is captioned beside
                # them. See `constraints_vm.noteListingUnavailable`.
                constraints.constraintsVMInstance.noteListingUnavailable(
                  "This build's Noir compiler does not print a constraint " &
                  "listing, so the generated code cannot be shown for what " &
                  "it just compiled.")
                return
              constraints.constraintsVMInstance.setReport(
                reportFromAcirListing(listing, packageDir, provenance))

          web_noir_build.noirGeneratedCodeSink =
            proc(listing: string; artefactJson: string; projectRoot: string;
                 packageDir: string; provenance: string) =
              # THE ON-DEMAND BOUNDARY. This hands the compile's raw outputs
              # over as TEXT and stops. Nothing is parsed, no call stack is
              # resolved, no anchor is built and no surface is opened —
              # `ui/generated_code.showGeneratedCode`, reached only from a
              # user's gesture, is what does all of that.
              #
              # The distinction is §1's: the operation is "invoked, never
              # permanently displayed". A sink that built a listing on every
              # compile would have made the surface permanent in everything but
              # its visibility, beside panes that have already caused re-render
              # storms.
              generated_code.noteCompileArtefact(
                listing, artefactJson, projectRoot, packageDir, provenance)

          web_noir_build.noirTestRunSink =
            proc(response: NoirTestResponse; packageDir: string) =
              if test_results.testResultsVMInstance.isNil:
                return
              let testsVM = test_results.testResultsVMInstance
              # The catalog is read AT FOLD TIME rather than captured, because
              # it arrives on its own message and may not have when this
              # closure was made. Its only use is resolving a selector to the
              # id the pane joins on; `noirTestRunEvents` derives one when the
              # catalog has no such test, so an empty catalog degrades to rows
              # that still carry every verdict.
              inc noirTestRunCounter
              for event in noirTestRunEvents(
                  response, testsVM.catalog.val,
                  runId = "wasm-test-" & $noirTestRunCounter,
                  commandLine = "nargo test",
                  packageDir = packageDir):
                testsVM.ingestEvent(event)

        # THE EDITOR'S RUN-TEST CONTROL, pointed at the runner that exists.
        #
        # It used to send `CODETRACER::run-test`, which the Electron index
        # answers and a browser tab does not: `newWebIpc.send` found no
        # responder, logged "no host for", and dropped it — after
        # `renderer.runTests` had already called `resetBeforeRestart()` and
        # blanked the panes for a restart that would never come. The button then
        # animated forever, because nothing cleared `activeTestId`.
        #
        # All three hooks are installed together on purpose. Installing only
        # the runner would leave the button on three of the template's five
        # tests (the text scan cannot see `#[test(should_fail)]`) and would run
        # them by a bare function name rather than by the runner's own selector.
        trace.gutterTestLinesProvider = proc(path: cstring): seq[int] =
          let relative = projectRelative(currentProject(), $path)
          if relative.len == 0 or test_results.testResultsVMInstance.isNil:
            return @[]
          for item in test_results.testResultsVMInstance.catalog.val:
            if item.file == relative:
              # `startLine` is the ATTRIBUTE line — `noir_test_syntax.
              # itemFromDeclRelative` sets `startLine: decl.attrLine` and
              # `endLine: decl.line` — and the attribute line is where
              # `addTestActions` places the widget. Using `endLine` would put
              # every button one row below its test.
              result.add item.range.startLine

        editor.editorTestSelectorHook =
          proc(path: cstring; attrLine: int): cstring =
            let relative = projectRelative(currentProject(), $path)
            if relative.len == 0 or test_results.testResultsVMInstance.isNil:
              return cstring""
            for item in test_results.testResultsVMInstance.catalog.val:
              if item.file == relative and item.range.startLine == attrLine:
                return cstring(item.selector)
            cstring""

        # THE CONSTRAINTS PANE LEARNS THAT THE SOURCES MOVED.
        #
        # `constraints_vm.markStale` and the `(stale)` suffix it sets have been
        # implemented, tested and documented since the pane landed, and had
        # ZERO CALLERS — so the pane never once labelled a count, and showed
        # bundle-shipped or last-compile numbers beside sources the visitor had
        # since rewritten. That is the exact state the pane's own header argues
        # is worse than showing no number at all, because the reader cannot
        # tell. This line is the caller.
        editor.editorSourceChangedHook =
          proc(path: cstring) =
            # ONE EDIT, TWO SURFACES. Both are describing the artefact of one
            # compilation and both stop describing the source on screen at the
            # same instant, so they are told by one hook rather than by two
            # subscriptions that could drift. `ui/editor` fires this inside the
            # `reloadChange` guard, so a `setValue` during a tab reload — a
            # content change that is not an edit — reaches neither.
            constraints.noteEditorSourceChanged(path)
            # GCL-D18: marks the generated-code tab stale, suspends the
            # correspondence, and KEEPS the rows.
            generated_code.noteEditorSourceEdited(path)
            # TR-AREQ1: editing source marks cached test recordings stale so
            # the smart button immediately switches to re-record & enter.
            test_results.noteEditorSourceEdited(path)

        # THE CURSOR IS THE SUBJECT OF THE OPERATION (GCL-D10), and this is
        # where the editor's caret reaches it. Named procs on both ends rather
        # than a closure here, for the reason `ui/constraints
        # .noteEditorSourceChanged` records: an anonymous `proc` in a 400-line
        # install block is how the previous version of that wiring managed to
        # not exist for as long as it did.
        editor.editorCursorMovedHook = generated_code.noteEditorCursorMoved
        editor.editorStatusCursorHook =
          proc(path: cstring; line: int; col: int) =
            if not data.ui.status.isNil:
              data.ui.status.editorCursorLine = line
              data.ui.status.editorCursorCol = col
              data.ui.status.requestStatusRender()
        editor.editorActiveTabChangedHook =
          generated_code.noteEditorTabActivated

        editor.editorTestRunHook =
          proc(path: cstring; selector: cstring; line: int): cstring =
            # REFUSE BEFORE ANIMATING. The caller starts no spinner when this
            # returns a sentence, which is the difference between a control
            # that says why and one that pretends to work.
            let absence = web_noir_build.noirTestRunAbsence()
            if absence.len > 0:
              return cstring(absence)
            # RECORDING, not merely running. "Run test" in this product means
            # the test executes, its execution is captured, and the user lands
            # in a time-travel session on it — the verdict arrives first and
            # fills the Test Results pane, the session is what was asked for.
            #
            # AND ITS REFUSAL IS THE HOOK'S ANSWER. This used to dispatch and
            # then return `cstring""` unconditionally — "accepted" — whatever
            # the host had just decided. `runTestFromGutter` reads that as
            # consent: it keeps the spinner it armed, sets a two-minute
            # deadline and posts `"<selector>" started`. So a run declined
            # inside this call left the slot spinning for two minutes under a
            # message saying it had begun, which is the reported defect
            # verbatim. Returning the sentence takes the branch beside it,
            # which unwinds the spinner and shows the reason.
            cstring(web_noir_build.startNoirTestRecording($selector))

        # AND RE-DERIVE, because the catalog has almost certainly already
        # arrived. `enterTemplateEditMode` above installs the pane host, which
        # answers `CODETRACER::ns9-panes` synchronously, so `onNs9PanesCatalog`
        # has already run — with these three hooks still nil, which makes it
        # take the fallback branch and paint the legacy inline widget.
        #
        # BOTH ORDERS ARE NOW COVERED and neither is left to luck: the catalog
        # arriving after the hooks is handled where the catalog lands, and the
        # hooks arriving after the catalog is handled here. A single call in
        # either place alone leaves the other order with no run controls in the
        # gutter and nothing that would ever re-derive them.
        editor.refreshEditorTestControls(data)

        # THE EDIT-MODE TOPBAR, and the reason it is installed HERE.
        #
        # `viewmodels/edit_mode_toolbar.nim` has been complete and tested on
        # both backends since it landed, and was imported by nothing outside
        # its own two suites — so the top bar went on showing the debugger's
        # stepping controls while a user edited a file, which is the bug
        # report. The model is composed by `web_noir_build` (it needs the
        # profile, the wasm registry and the project listing) and the ACTION
        # each button reaches is supplied from here, because `saveThenCompile`
        # is this module's and is the same proc `data.actions[build]` and
        # Ctrl+B dispatch through. One path, three triggers.
        web_noir_build.installEditModeToolbar(proc(id: string) =
          case id
          of "build-image": saveThenCompile(runAfter = false)
          of "run-image": saveThenCompile(runAfter = true)
          # RUN TESTS AND RECORD TESTS ARE NO LONGER ON THIS BAR, so their
          # branches are gone rather than left unreachable — a `case` arm for
          # a button that cannot be pressed reads as a control the product
          # has.
          #
          # Neither gesture was lost with them, and the reasoning is recorded
          # where the buttons were dropped (`viewmodels/edit_mode_toolbar`,
          # above `result.buttons`). In short: Run Tests was
          # `web_noir_build.startNoirTests()`, which is exactly the proc the
          # TEST RESULTS pane's ▶ runs through `test_results_vm.startRun` —
          # the same gesture from a second control, and the pane's is the one
          # that survives. Record Tests was `saveThenCompile(runAfter = true)`,
          # character for character what `run-image` above still does, because
          # Noir's provider refuses test recording (EMT-F6/EMT-A21); it was a
          # duplicate of Run under a different label, so removing it removes
          # no behaviour at all.
          else: discard)
        # AND THE WAY BACK. `installEditModeToolbar` holds the `invoke` above
        # so it can recompose without it; this composer is how `onSavedFile`
        # and the mode switches — far above this block, and without
        # `web_noir_build` in scope — reach that recomposition. Set here
        # because this is the only site that has both, and set AFTER the
        # install so it can never run before there is a toolbar to refresh.
        debug_toolbar.installEditToolbarComposer(proc() =
          web_noir_build.refreshEditModeToolbar())
        # RUN IS A MODE TRANSITION — "full surface, returnable".
        #
        # Installed here, beside the Build wiring, and for the same reason its
        # comment gives: `enterTemplateEditMode` has already run, so the
        # renderer's machinery exists, and this is the one place that can see
        # all three things the transition needs at once. The replay host calls
        # it when the engine is ready over a trace the tab produced.
        #
        # THREE STEPS THAT MUST HAPPEN TOGETHER, which is why this is one proc
        # rather than a layout handed to the host:
        #
        #   1. `switchToDebug` — it already saves the edit layout into
        #      `lastUsedEditLayout`, and `switchToEdit` already restores it
        #      and saves the debug layout in turn, so the return leg is
        #      symmetric and neither half is new. Both are bound actions
        #      (`ctrl+f5`, and the `switchEdit`/`switchDebug` client actions),
        #      so nothing state-dependent joins the topbar and
        #      `menuRenderSignature` gains nothing it could silently miss.
        #   2. CONSTRUCT the components the debug layout names.
        #      `renderer.createUIComponents` walks `resolvedConfig` once at
        #      startup, so a layout loaded later names GoldenLayout containers
        #      with no component behind them. Measured: the layout visibly
        #      switched, the panes came up empty, and uncaught page errors
        #      went from 1 to 11.
        #   3. `requestInitialPanelData` — what the desktop calls right after
        #      `switchToDebug` so the Event Log and Terminal Output ask for
        #      their data instead of sitting blank.
        # The trace the replay host launched is the shown tab's: its debugger
        # session adopts it, as `onTraceLoaded` does on the desktop, so the
        # session's stop loader (the locals, the flow window) follows its
        # stops. The host launched it into the folder it names `trace`.
        web_replay_host.installTraceLaunchedEntry(proc() =
          attachLoadedTrace(data.activeSession, "trace"))
        web_replay_host.installDebugSurfaceEntry(proc() =
          let debugLayout = web_entry_surface.noirStudioDebugLayout()
          if debugLayout.isNil:
            cerror "replay: the bundled debug layout did not parse"
            return
          # THE ENGINE IS READY, and this is the first point on the web path
          # where that fact and the shown tab's session (`shownSessionVM`)
          # are in the same scope.
          #
          # `web_replay_host.openSession` calls this closure only after
          # `outcome.ready` and after the dap responder is installed — i.e.
          # after the worker exists and the channel has a peer. Everything
          # the panel ViewModels asked for BEFORE this moment was issued
          # from `configureSessionMiddleware` into a channel that dropped it, and
          # those requests are still recorded as in flight. See
          # `ReplayDataStore.resetForNewSession`.
          if not shownSessionVM().isNil:
            shownSessionVM().store.resetForNewSession()
          # A REPLAY SESSION HAS A TRACE, and until now `data.trace` was nil.
          #
          # `onNoTrace` sets it nil (there is no recording on an editing
          # surface) and the desktop's `onTraceLoaded` sets it from the
          # response. The web path reached neither, so every
          # `editor.onCompleteMove` died on `data.trace.lang` — measured as
          # seven identical uncaught `TypeError: Cannot read properties of
          # null (reading 'lang')`, one per move, with the session otherwise
          # working.
          #
          # Describing the recording the tab just made is the fix rather than
          # a guard, because the session genuinely HAS one: `LangNoir` is what
          # the tracer produced, and the workdir is the folder the engine was
          # launched against. Fields nothing on this path reads are left at
          # their defaults instead of being invented.
          if data.trace.isNil:
            data.trace = Trace(
              lang: LangNoir,
              program: cstring(tmpl.name),
              workdir: cstring"trace",
              imported: false,
              calltrace: true,
              events: true)
          # THE FILE THE USER WAS EDITING IS THE FILE THEY ARE ABOUT TO
          # REPLAY, and the layout swap below is about to take its pane away.
          # Read before the transition, re-opened after it.
          let sourceTabBeforeRun = data.services.editor.active
          data.switchToDebug()
          if not data.ui.layout.isNil:
            let resolved = cast[GoldenLayoutResolvedConfig](debugLayout)
            # `Content.Trace` is a retired id that survives only in
            # `editModeHiddenContentIds`; `makeComponent` has no arm for it and
            # raises `ValueError`. Skipping it by name keeps one dead pane from
            # aborting the construction of the seven live ones.
            for declared in web_entry_surface.layoutComponents(debugLayout):
              if declared.content == ord(Content.Trace): continue
              # ONLY THE ONES THAT DO NOT EXIST YET, which is the guard
              # `reopenAuxiliaryPanels` already uses two hundred lines up and
              # which this loop was missing.
              #
              # Constructing a component that already exists does not replace
              # it, it makes a SECOND one — and for the menu that is a second
              # gate owner. `ui/menu.nim` invalidates the render gate whenever
              # `menuShellGateOwner != self`, so two owners alternate and
              # invalidate on every redraw; the shell is then rebuilt every
              # time, `renderMenuShellInto` clears `#isonim-debug-controls` on
              # each rebuild, and the debug toolbar is torn down as fast as it
              # is mounted. Measured as issue #555's storm returning under a
              # new trigger: `mount COMPLETE` four times in twenty seconds and
              # no toolbar on screen at the end of it.
              if data.ui.componentMapping[Content(declared.content)]
                   .hasKey(declared.id):
                continue
              try:
                discard data.makeComponent(Content(declared.content), declared.id)
              except CatchableError as e:
                cerror "replay: component " & $declared.content & ": " & e.msg
              except:
                cerror "replay: component " & $declared.content & " failed"
            try:
              data.swapLayout(resolved)
              data.ui.resolvedConfig = resolved
            except:
              # NAME THE EXCEPTION. This arm fired on the third round trip of
              # `ci/test/noir-mode-roundtrip.sh` and said only that something
              # had gone wrong, so the run that reported "the debugger panes
              # are mounted (0)" carried no evidence about WHY — a swallowed
              # message is the shape this whole area kept failing in.
              cerror "replay: could not load the debugging layout: " &
                getCurrentExceptionMsg()
            # THE EDITORS THE NEW LAYOUT JUST BUILT ARE NOT READ-ONLY, and
            # `switchToDebug` cannot have made them so — it ran BEFORE this
            # `loadLayout`, and `setEditorsEditable` walks `data.ui.editors` as
            # it stands at the time. Every editor GoldenLayout constructs for
            # the debugging layout is therefore a fresh Monaco instance with
            # Monaco's own default, which is writable.
            #
            # Measured in a browser against the assembled bundle: after the
            # first Run, `data-topbar-surface` was `debugger-controls`, three
            # debugger panes were mounted, and `getRawOptions().readOnly` was
            # `false` — a replay session whose source the user could type into.
            # `Mode-Transitions.md` §7 makes the panes the primary signal of
            # which mode a window is in, and the panes said Debug.
            #
            # `setEditorsEditable` and not `setEditorsReadOnlyState`, because
            # the latter begins `if data.ui.readOnly == readOnly: return` and
            # `switchToDebug` has already set that flag to `true`. The flag is
            # right; it is the EDITORS that have to be caught up with it.
            #
            # DEFERRED BY ONE MACROTASK, because this line runs INSIDE the same
            # tick as the `loadLayout` above. GoldenLayout's component factories
            # bind their containers during that call, but the Monaco instance
            # behind an editor tab is created by a Karax redraw that nothing
            # here awaits — so a synchronous call walks `data.ui.editors` while
            # `monacoEditor` is still nil for the tab the debug layout just
            # opened, hits `setEditorsEditable`'s `continue`, and changes
            # nothing. Measured that way first: the flag said read-only and
            # `getRawOptions().readOnly` stayed `false` for the whole session.
            # `not data.ui.readOnly` rather than a literal `false`, and read
            # when the timer fires, for the reason `setEditorsReadOnlyState`'s
            # own deferral gives: a Stop pressed immediately after a Run must
            # not be undone by a timer this Run queued.
            discard windowSetTimeout(
              proc() = data.setEditorsEditable(not data.ui.readOnly), 0)

            # A REPLAY WITH NO SOURCE VIEW CANNOT SHOW YOU WHERE YOU ARE.
            #
            # The debugging layout is `config/default_layout.json`, and
            # `index/layout_config_repair.sanitizeLayoutConfig` strips
            # per-trace editor tabs out of it by design — so it declares no
            # editor pane at all, and the swap above replaces the source the
            # user was editing with nothing. Measured on the assembled bundle,
            # three round trips: through every replay leg the tab bar carried
            # `NO SOURCE`, `document.querySelectorAll('.view-line').length` was
            # 0, and `ci/test/noir-mode-roundtrip.sh`'s "stepping moved the
            # painted caret" read 0 positions on every trip. The session was
            # live — the complete-move events carried
            # `/hello_noir/src/main.nr line 11` and the call depth advanced
            # with each step — there was simply no source view for the caret to
            # be painted in.
            #
            # Through `openLayoutTab` with `isEditor = true`, which is the same
            # call `makeEditorViewDetailed` makes and which reuses the editor
            # already in `data.ui.editors` rather than building a second one.
            # Nothing is re-read from disk and nothing the user typed is
            # discarded: the tab is the one that was open, and
            # `reattachMonacoIfDetached` carries its live Monaco into the new
            # pane.
            if not sourceTabBeforeRun.isNil and
                data.ui.editors.hasKey(sourceTabBeforeRun):
              try:
                data.openLayoutTab(
                  Content.EditorView,
                  isEditor = true,
                  path = sourceTabBeforeRun,
                  editorView = EditorView.ViewSource)
                data.services.editor.active = sourceTabBeforeRun
              except CatchableError:
                cerror "replay: could not re-open the source tab " &
                  $sourceTabBeforeRun & ": " & getCurrentExceptionMsg()
          requestInitialPanelData(data)
          # The menu shell has just been rebuilt with this surface's chrome:
          # the toolbar host is filled if it is new (`ensureDebugToolbar`).
          debug_toolbar.ensureDebugToolbar()

          # AND THE BUILD OVERLAY IS DISMISSED, BECAUSE THE SESSION IT WAS
          # REPORTING ON IS NOW ON SCREEN.
          #
          # BUILD is auto-hidden on this surface, so `ensureBuildPaneVisible`
          # (`ui/web_noir_build.nim`) reveals it through the auto-hide OVERLAY
          # to show compiler output. Nothing on the web path ever dismissed it
          # again: `autoDismissBuildPanel` had one caller, `build.onBuildCode`,
          # which is the DESKTOP producer. `web_noir_build.nim`'s own header
          # says "this is one pane with two producers, so it gets one
          # behaviour" — it was given the reveal half and not the dismiss half.
          #
          # AN OPEN OVERLAY IS NOT A COSMETIC LEFTOVER. `#auto-hide-backdrop`
          # is its click-to-dismiss layer: transparent, `position: fixed`,
          # `top/left/right/bottom: 0`, z-index 98
          # (`styles/components/auto_hide.styl`), shown by the sibling rule
          # `#auto-hide-overlay.visible ~ #auto-hide-backdrop`. While it is up
          # it is THE WHOLE VIEWPORT and every pointer gesture over the
          # workspace lands on it instead of the pane underneath.
          #
          # Measured in a browser on the assembled bundle (86fbb1285, with the
          # Noir wasm and the replay engine supplied), right-clicking the
          # editor in the session this very block builds:
          #
          #   overlay 'auto-hide-overlay-bottom visible', title BUILD, 1432x280
          #   backdrop display:block, 1440x900        <- the entire viewport
          #   elementFromPoint(editor centre) = div#auto-hide-backdrop
          #   the editor underneath: 474x802, isConnected true, 22 view-lines
          #   -> `editor: onContextMenu fired` never logged, defaultPrevented
          #      false, the menu had 0 rows against Edit mode's 7
          #
          # That is the reported "in Debug mode there is no context menu at
          # all", and it is neither a menu defect nor an editor defect — the
          # same Monaco instance builds 7 rows in Edit mode. The event never
          # arrives.
          #
          # HERE, AND NOT IN `applyModeLayout`. Closing it on the mode
          # transition was measured NOT to work: the overlay is revealed by
          # the build, which is still running when `switchToDebug` is called
          # forty lines up, so a transition-time dismiss fires before the
          # thing it means to dismiss exists. The session mounting is the
          # event that means "the build's output is no longer what the user is
          # waiting for", and this is where that has just happened.
          #
          # `autoDismissBuildPanel` and not `hideOverlay`, so both producers
          # dismiss the same way: it keeps the overlay up for 2s so a success
          # is visible, and CANCELS if the user touches the overlay in that
          # window (`pointerdown`/`keydown`), which is what makes this safe for
          # someone reading compiler output. It is also a no-op unless BUILD is
          # the active overlay, so a user who has an unrelated pane open keeps
          # it.
          #
          # Reached through `ui/build`, which this module ALREADY imports.
          # Adding `ui/auto_hide` to this file's import list to call
          # `hideOverlay` directly was measured to regress Edit mode into
          # showing the DEBUG menu — the originally reported defect, 22 gate
          # failures against 6 — for the reason this file's own header gives
          # about initialisation order. No import changes here.
          build.autoDismissBuildPanel())

        # BUILD IS THE ACTION `build.run` RUNS (`Ctrl+Shift+B`, CUA-Keymap.md
        # §3.7): the router dispatches through `data.actions[action]`, read at
        # PRESS TIME, so replacing the handler here is all the web needs.
        data.actions[ClientAction.build] = proc(actionData: JsObject) =
          saveThenCompile(runAfter = false)

        # RUN AND EXPORT are the router's (PLAT-68): catalogued operations
        # whose CUA rows hold only on the web (`frontEnd == web`, CUA-Keymap.md
        # §3.7) — Run on `Ctrl+Enter` with the caret anywhere, Export on
        # `Ctrl+Shift+E`; VS Code's open-line-below and Explorer step aside
        # here. NOT `ctrl+r` and NOT `F5`: both are the browser's reload, and
        # a studio that ate either would take a key away from the user. They
        # were Mousetrap binds, which the one capture-phase key router left
        # dead (it answers both chords first).
        registerHostOperation("build.run-program", proc() =
          saveThenCompile(runAfter = true))

        # EXPORT — the gesture every durability sentence instructs the user to
        # perform, and which had no way to be performed.
        #
        # `web_platform.exportProjectArchive` walks the working tree, builds a
        # tar and hands it to the browser's download path. It has been complete
        # since the store landed and had ZERO callers, while the banner told
        # every visitor to "export to keep them". A product that instructs an
        # action it does not offer is making the same kind of false claim as
        # one that accepts keystrokes and discards them.
        #
        # `Ctrl+Shift+E` rather than `Ctrl+E` (read-only, and a browser-level
        # chord on several platforms) — the operation `project.export`.
        registerHostOperation("project.export", proc() =
          web_project_persistence.exportOpenProject())

      if mounted:
        # The line names the ENTRY as well as the surface. Two builds — one
        # that routes and one that ignores the path — produce the same DOM at
        # `/`, so the only way a log distinguishes them is if the resolution
        # says itself. `ci/test/web-renderer-mounts.sh`'s route arm reads this.
        reportWebRenderer(cstring(
          webRendererLinePrefix & " ok surface=" & surface &
          " entry=" & $entry.form & "/" & $entry.verdict &
          " language=" & (if entry.languageEntry.len > 0: entry.languageEntry
                          else: "(none)") &
          # WHICH HOST, as the product understood it. A two-domain deployment
          # answers `/` differently on each, so a log that named only the path
          # could not tell a correct `noirstudio.dev/` from a
          # `ide.codetracer.com/` that had wrongly picked up a language.
          " host=" & (if hostLanguage.len > 0: hostLanguage else: "(neutral)") &
          " files=" & $tmpl.templateFileCount &
          # THE KEYBOARD, as a number. A `Config` whose `bindings:` section did
          # not parse is non-nil and empty: it dereferences cleanly in
          # `ui/menu.nim`, `ui/shortcuts.nim` and `ui/editor.nim`, and yields a
          # product that mounts, paints, and answers no key. No DOM assertion
          # can see that, which is why the count is said out loud here rather
          # than left to be inferred from a screen.
          " shortcuts=" & $shortcutBindingCount(data.config) &
          # THE PLATFORM THE RENDERER ITSELF CAN SEE, which is the fact this
          # milestone exists to change and the one no line has ever carried.
          #
          # The boot line already said `platform=pkWeb`, and it was true of the
          # program that printed it. This says it of the program that MOUNTS
          # PANES, and until the arms were merged the honest value here was
          # `platform=pkHeadless run=false` on every load — beside a boot line
          # reporting `toolchain=nargo:compile+trace` from the other bundle.
          # Two true sentences that together were a lie about the product, and
          # nothing printed the second one.
          #
          # `ci/test/web-renderer-mounts.sh` asserts this clause agrees with
          # the boot line's, and its arm C reddens exactly this by neutering
          # `installPlatform` — which leaves the mount untouched, so the arm
          # names the mechanism rather than reporting that something broke.
          describeRunningPlatform() &
          # §1b.3 step 6: "a plain statement of what was asked for and could
          # not be found. Never a blank editor, never an error page."
          # `resolveEntry` composes that sentence for an unresolvable address
          # and for a project pointer that could not be refreshed, and it was
          # going nowhere — a computed value nothing consults, which is the
          # shape this whole change exists to stop repeating.
          #
          # HONEST RESIDUAL: the console and the boot diagnostic are not a
          # user-facing surface. The surface that should carry this sentence is
          # the project view NS9 builds; until then it is at least SAID, so a
          # support question about a mistyped link has an answer in the log
          # rather than a shrug.
          (if entry.explanation.len > 0: " note=" & entry.explanation else: "")))
        # The page belongs to the product now. The line stays on the console —
        # which is what `ci/test/web-renderer-mounts.sh` reads — and leaves the
        # document, because a diagnostic a user has to look at is a diagnostic
        # the product has not replaced. Only the FAILING states stay visible,
        # which is the one time a user needs to be told something.
        hideWebRendererStatus()
      else:
        # Not an exception, and not a success either. The panel declined to
        # mount — its container is missing from the document, which is a
        # deployment fault and not a code fault, and it must not be reported
        # with the same word as a mount.
        reportWebRenderer(cstring(
          webRendererLinePrefix &
          " refused surface=" & surface & " reason=no-container"))
    except CatchableError:
      reportWebRenderer(cstring(
        webRendererLinePrefix & " failed reason=" & getCurrentExceptionMsg()))

  proc durabilityNotificationKind(
      level: web_project_store.DurabilityNoticeLevel): NotificationKind =
    ## The one place the storage tiers meet the notification severities.
    ##
    ## `dnlUnstored` is an ERROR rather than a warning: the work in that row is
    ## not on disk anywhere and goes when the tab does, which is a failure of
    ## the product's basic promise and not a caveat about it.
    case level
    of web_project_store.dnlReassurance: NotificationKind.NotificationSuccess
    of web_project_store.dnlEvictable: NotificationKind.NotificationWarning
    of web_project_store.dnlUnstored: NotificationKind.NotificationError

  proc raiseDurabilityNotice() =
    ## Deliver §4.2's sentence through the notification system every other
    ## message in this product already uses.
    ##
    ## ## Why this is a separate call, after the mount
    ##
    ## `prepareProject` runs BEFORE `startWebRenderer` and must — it restores
    ## the user's saved bytes, and a restore that landed after the mount would
    ## paint the bundled template over their work. But `data.ui.status` does
    ## not exist until `configure(data)` has built the components, so there is
    ## no status bar to raise a notification into at the point the sentence is
    ## composed. The sentence is therefore composed there and RAISED here; the
    ## acknowledgement `readyForEditing` waits on travels with the raising, so
    ## nothing claims to have shown something it has not.
    ##
    ## `startWebRenderer` catches its own exceptions and never rethrows, so a
    ## surface that failed to mount still reaches this line — and a failure to
    ## mount is exactly when a user most needs to be told where their work is.
    let notice = web_project_persistence.takeDurabilityAnnouncement()
    if not notice.show:
      return

    # THE ACTION, not just the chord. The sentence names `Ctrl+Shift+E`
    # because a chord is what a returning user reaches for; the button is what
    # a first-time visitor can actually press, and it is the same call.
    var actions: seq[NotificationAction] = @[]
    if notice.offerExport:
      actions.add(newNotificationButtonAction(
        cstring"Export project",
        proc = web_project_persistence.exportOpenProject()))

    # DISMISSIBLE, AND NOT AUTO-DISMISSED, for the two degraded rows.
    # `status.canAutoDismiss` is false once a notification carries actions, so
    # the warning stays until the user closes it — read at their pace — while
    # `statusShellModel` renders every active notification with `dismiss =
    # true`, so closing it is one click. A notice that cannot be dismissed is a
    # banner by another name, which is the complaint this change answers.
    data.viewsApi.showNotification(
      newNotification(durabilityNotificationKind(notice.level), notice.text,
                      actions = actions))

  proc raiseSeedFailureNotice() =
    ## A template file whose seed write failed is in the editor and in an
    ## export but not in browser storage (see `prepareProject`). Raised as a
    ## warning beside the durability notice, with the same Export action,
    ## because exporting is what keeps such a file.
    let text = web_project_persistence.takeSeedFailureNotice()
    if text.len == 0:
      return
    var actions: seq[NotificationAction] = @[]
    if web_project_persistence.canExportProject():
      actions.add(newNotificationButtonAction(
        cstring"Export project",
        proc = web_project_persistence.exportOpenProject()))
    data.viewsApi.showNotification(
      newNotification(NotificationKind.NotificationWarning, text,
                      actions = actions))

  const durabilityNoticeMountAttempts = 40
    ## 40 turns of ~25ms — one second — before the sentence goes to the console
    ## instead. Generous next to a mount measured in tens of milliseconds, and
    ## bounded so a surface that never mounts cannot leave a timer running for
    ## the life of the tab.

  proc awaitStatusBarThenRaise(attemptsLeft: int) =
    ## `showNotification` EMITS; something has to be subscribed.
    ##
    ## `StatusComponent.register` is what subscribes to `CtNotification`, and
    ## it runs inside `createUIComponents`, which runs while the layout is
    ## being built. `enterTemplateEditMode` delivers `CODETRACER::no-trace`
    ## synchronously, so in the ordinary case the component exists by the time
    ## `startWebRenderer` returns — but "ordinarily synchronous" is not a
    ## guarantee, and an emit with no subscriber is silently dropped. That is
    ## the failure mode this whole change exists to stop repeating: a correct
    ## sentence, computed, and shown to nobody.
    ##
    ## `takeDurabilityAnnouncement` is NOT called until the bar is there,
    ## because it is what marks the session as told and acknowledges the store.
    if not data.ui.isNil and not data.ui.status.isNil and
       not data.viewsApi.isNil:
      raiseDurabilityNotice()
      raiseSeedFailureNotice()
      return
    if attemptsLeft <= 0:
      # The one channel left. Better than dropping it, and it is what
      # `ci/test/noir-edit-persists.sh` would report as the absence it is.
      cwarn "durability: no status bar to announce into: " &
        web_project_store.durabilityNoticeText()
      let seedNotice = web_project_persistence.takeSeedFailureNotice()
      if seedNotice.len > 0:
        cwarn "project storage: no status bar to announce into: " & seedNotice
      return
    discard windowSetTimeout(
      proc() = awaitStatusBarThenRaise(attemptsLeft - 1), 25)

  proc startWebArm() {.async.} =
    ## Boot the platform, THEN render — and in that order for one reason.
    ##
    ## `boot()` is asynchronous by necessity: §4.5 requires the project store
    ## to be OPENED before a platform exists, because a platform is a thing
    ## that can write and a refused store must not be written to. So there is
    ## no synchronous point at which `ctPlatform()` could already be the web
    ## platform, and a renderer that mounted first would run `configure(data)`
    ## and its first surface against `uninstalledProfile` — which is precisely
    ## the state that shipped, just reached from one program instead of two.
    ##
    ## THE COST IS ONE TASK, NOT A ROUND TRIP. `boot()` awaits
    ## `navigator.storage.persisted()` and the OPFS handle; both are local. The
    ## probe in `ci/test/web_renderer_probe.mjs` settles for 9s after `load`,
    ## against a boot measured in single-digit milliseconds.
    ##
    ## A REFUSED BOOT STILL RENDERS. `startWebSession` reports the refusal on
    ## the boot line and returns it; the renderer then mounts against
    ## `uninstalledProfile`, which is no worse than every load before this
    ## change and strictly better than a blank page — §4.5's refusal has a UI,
    ## and a user who cannot be given storage still needs to be told so by
    ## something other than an empty document. The renderer's own line reports
    ## `platform=pkHeadless run=false` in that case, so the two states are
    ## distinguishable in the log rather than being one shrug.
    ## THE PROJECT IS PREPARED BETWEEN THE TWO, and that position is the whole
    ## correctness argument for restoring edited files.
    ##
    ## `web_project_persistence.prepareProject` activates the project in the
    ## store, shows §4.2's durability sentence, acknowledges it, and reads back
    ## whatever a previous visit saved. All of that is asynchronous, and all of
    ## it must be finished before `startWebRenderer` runs — because that call
    ## mounts edit mode, and `onNoTrace` ends by opening the initial tab, which
    ## asks `CODETRACER::tab-load`. A restore that landed after the mount would
    ## paint the BUNDLED bytes into an editor whose file the store holds an
    ## edited copy of, and the user would watch their work vanish on reload
    ## while it was still on disk.
    ##
    ## It needs the entry resolution to know WHICH template, and `booted.entry`
    ## already carries it — `boot()` resolves the address for the boot line, so
    ## this reads the decision rather than making a second one. `ui_js`'s own
    ## `currentRendererEntry()` below re-reads the location for the mount; the
    ## two agree because both go through `platform/web_entry.resolveEntry`.
    let booted = await startWebSession()

    # THE UPGRADE PATH, installed before anything can trigger it. A save is
    # what triggers the re-request (see `recheckPersistence`), and the first
    # save cannot happen until the renderer below has mounted — but installing
    # after the mount would be a race against a fast first Ctrl+S.
    web_project_persistence.setPersistenceUpgradeHandler(proc(message: string) =
      if not data.viewsApi.isNil:
        data.viewsApi.showNotification(
          newNotification(NotificationKind.NotificationSuccess, message)))

    web_project_persistence.setExportFailureHandler(proc(message: string) =
      if not data.viewsApi.isNil:
        data.viewsApi.showNotification(
          newNotification(NotificationKind.NotificationError, message)))

    await web_project_persistence.prepareProject(
      booted, templateFor(booted.entry.languageEntry, booted.entry.form))
    startWebRenderer()
    awaitStatusBarThenRaise(durabilityNoticeMountAttempts)

  discard startWebArm()

# The DEV-SERVER arm, unchanged, and now guarded against the web build rather
# than serving as its accidental default. `not defined(ctWeb)` is the whole of
# the change here: everything below assumes a page that loaded socket.io and
# had `frontendSocketPort` / `frontendSocketParameters` injected into it by
# `views/server_index.ejs`, which is true of `just serve` and false of a CDN.
when not defined(ctWeb):
  if not inElectron:
    var io {.importc.}: proc(address: cstring, options: JsObject): js
    var frontendSocketPort {.importc.}: int
    var frontendSocketParameters {.importc.}: cstring

    # THE SESSION SECRET, from the address the page was opened at.
    #
    # `ct host` admits a socket handshake, and serves this page and its
    # descriptor, only to a client that presents the secret printed in its
    # `CODETRACER_HOST_URL` (`index/host_session_guard.nim`). The page carries
    # it as `?ct_session=` and hands it on to the two requests that need it.
    # Empty when the page was opened without one (the browsersync dev
    # server), and then nothing is added.
    proc hostSessionSecret(): cstring {.importjs: """(function () {
  try {
    return new URLSearchParams(window.location.search).get('ct_session') || '';
  } catch (e) {
    return '';
  }
})()""".}
    proc encodeQueryValue(value: cstring): cstring {.importjs: "encodeURIComponent(#)".}

    # THIS TAB'S CLIENT ID, kept for the tab's life.
    #
    # `ct host` gives every client its own replay and its own session
    # (`index/host_clients.nim`; `CLI/ct/host.md`, "Clients and Their
    # Sessions"), and knows a client by the id its page presents as
    # `?ct_client=` in the socket handshake. `sessionStorage` is per tab and
    # survives a reload, so a reload resumes this tab's session. A storage
    # that refuses (a privacy mode) gives an id for this page load only: the
    # session is then not resumed on reload, but it is still not anyone
    # else's.
    #
    # A DUPLICATED TAB IS ANOTHER CLIENT (owner decision, 2026-10-23). The
    # browser's "Duplicate" copies `sessionStorage`, so the copy finds the
    # original's id — and the server lets a second socket with a known id take
    # that client over, because a reload's new socket can reach it before the
    # old one's disconnect. The page tells the two apart before it connects:
    # a stored id is first claimed on a `BroadcastChannel`, and any live tab
    # holding it answers. After a reload the previous document of this tab is
    # gone and nothing answers, so the id is kept; a duplicate's original is
    # still open and answers, so the duplicate mints an id of its own. Every
    # tab then answers for the id it settled on. A browser without
    # `BroadcastChannel` keeps the stored id (the behaviour before this).
    var resolvedHostClientId = cstring""

    proc resolveHostClientIdThen(done: proc(id: cstring)) {.importjs: """(function (done) {
  var key = 'codetracer.hostClientId';
  var channelName = 'codetracer.hostClient';
  var claimWindowMs = 250;
  var fresh = function () {
    if (window.crypto && typeof window.crypto.randomUUID === 'function') {
      return window.crypto.randomUUID();
    }
    var bytes = new Uint8Array(16);
    window.crypto.getRandomValues(bytes);
    return Array.prototype.map.call(bytes, function (b) {
      return ('0' + b.toString(16)).slice(-2);
    }).join('');
  };
  var store = function (id) {
    try { window.sessionStorage.setItem(key, id); } catch (e) { /* refused */ }
  };
  var answerFor = function (channel, id) {
    // From now on, this tab answers for `id`.
    channel.onmessage = function (event) {
      var m = event.data;
      if (m && m.kind === 'who-has' && m.id === id) {
        channel.postMessage({kind: 'i-have', id: id, to: m.from});
      }
    };
  };
  var stored = null;
  try { stored = window.sessionStorage.getItem(key); } catch (e) { stored = null; }
  if (stored && (stored.length > 64 || stored.replace(/[A-Za-z0-9_-]/g, '') !== '')) {
    stored = null;
  }
  if (typeof BroadcastChannel !== 'function') {
    var plain = stored || fresh();
    store(plain);
    done(plain);
    return;
  }
  var channel = new BroadcastChannel(channelName);
  if (!stored) {
    var minted = fresh();
    store(minted);
    answerFor(channel, minted);
    done(minted);
    return;
  }
  var me = fresh();
  var taken = false;
  channel.onmessage = function (event) {
    var m = event.data;
    if (m && m.kind === 'i-have' && m.id === stored && m.to === me) taken = true;
  };
  channel.postMessage({kind: 'who-has', id: stored, from: me});
  setTimeout(function () {
    var id = taken ? fresh() : stored;
    if (taken) store(id);
    answerFor(channel, id);
    done(id);
  }, claimWindowMs);
})(#)""".}

    proc hostClientId(): cstring = resolvedHostClientId

    # THIS PAGE DOCUMENT'S ID, new on every page load and kept across the
    # socket's reconnects (`ct_page` in the handshake). The server keeps one
    # session per replay tab of a client, and a reloaded page rebuilds only
    # its first tab: a known client presenting another document has
    # reloaded, and the server releases its other tabs' sessions; the same
    # document is this page reconnecting after a network blip, with every
    # tab still open, and keeps them all (Shared-DOM-Front-Ends D2,
    # `index/host_clients.connect`).
    proc newPageDocumentId(): cstring {.importjs: """(function () {
  if (window.crypto && typeof window.crypto.randomUUID === 'function') {
    return window.crypto.randomUUID();
  }
  var bytes = new Uint8Array(16);
  window.crypto.getRandomValues(bytes);
  return Array.prototype.map.call(bytes, function (b) {
    return ('0' + b.toString(16)).slice(-2);
  }).join('');
})()""".}
    let pageDocumentId = newPageDocumentId()

    proc startIPC =
      let host = domwindow.location.hostname.to(cstring)
      let parameters = if frontendSocketParameters.len > 0:
          cstring"/" & frontendSocketParameters
        else:
          cstring""

      let port = if frontendSocketPort != -1:
          cstring($frontendSocketPort)
        else:
          domwindow.location.port.to(cstring)

      let protocol = domwindow.location.protocol.to(cstring)
      let wsProtocol = if protocol == cstring"https:":
          cstring"wss:"
        else: # assume http: , can it be different?
          cstring"ws:"
      let address = if port != cstring"":
          cstring(fmt"{wsProtocol}//{host}:{port}")
        else:
          cstring(fmt"{wsProtocol}//{host}")

      console.log protocol, wsProtocol, address
      let secret = hostSessionSecret()
      let sessionQuery = if secret.len > 0:
          cstring"&ct_session=" & encodeQueryValue(secret)
        else:
          cstring""
      var socket = io(
        address,
        js{withCredentials: false, query: cstring(fmt"socketParam={parameters}&pathname={domwindow.location.pathname.to(cstring)}") & sessionQuery &
          cstring"&ct_client=" & encodeQueryValue(hostClientId()) &
          cstring"&ct_page=" & encodeQueryValue(pageDocumentId)})
      socketdebug = socket
      pageSocket = socket.toJs
      socket.on(cstring"disconnect") do (reason: cstring):
        updateConnectionState(data, false, ConnectionLossUnknown, reason)
      socket.on(cstring"CODETRACER::connection-disconnected") do (payload: cstring):
        var parsedReason = ConnectionLossUnknown
        var detail = cstring""
        try:
          let parsed = JSON.parse(payload)
          if not parsed.isNil and not parsed[cstring"reason"].isUndefined:
            parsedReason = connectionReasonFromPayload(cast[cstring](parsed[cstring"reason"]))
          if not parsed.isNil and not parsed[cstring"message"].isUndefined:
            detail = cast[cstring](parsed[cstring"message"])
        except:
          discard
        updateConnectionState(data, false, parsedReason, detail)
      socket.on(cstring"connect") do ():
        updateConnectionState(data, true, ConnectionLossNone, cstring"")
        ipc = js{
          send: proc(id: cstring, response: js) =
            if not data.connection.connected:
              showDisconnectedWarning(data, data.connection.reason, data.connection.detail)
            console.log cstring"=> ", id, response
            socket.emit(id, wireSafe(response)),
          on: proc(id: cstring, code: js) = socket.on(id, proc(response: cstring) =
            console.log cstring"<= ", id, response
            code.call(code, undefined, JSON.parse(response))
            )}
        data.ipc = ipc
        configureIPC(data)
        configure(data)

        # THE CONTAINER DEPLOYMENT'S PLATFORM — WD1b, §6.3.
        #
        # This page is a browser tab with no `require`, and until now that was
        # the whole of what the front end knew about it: `ctPlatform()` fell
        # through `desktop_electron`'s `electronAvailable() == false` branch to
        # `newPlatform(webProfile)`, a profile claiming a filesystem, a process
        # runner and a VCS over facades that refuse all three.
        #
        # A tab cannot tell "served by `ct host`" from "served by the
        # browsersync dev server" by looking at itself — same bundle, same
        # origin shape, no `require` in either. §6.3's answer is to ASK: send
        # `hello` on the socket that is already open and see whether anything
        # answers `welcome`. Something does exactly when there is a container
        # endpoint on the other end, and the frame carries the profile that
        # endpoint serves, declared by the process that will answer the calls.
        #
        # Silence is the dev server and is not an error: nothing is installed
        # and the page keeps the platform it had. A version refusal (§6.5) is
        # also not silent — it is shown, because a stale cached bundle that
        # simply degraded would be indistinguishable from a deployment that
        # cannot do very much.
        discard beginContainerBoot(
          ContainerChannel(
            send: proc(frame: string) =
              socket.emit(FacadeChannel.cstring, frame.cstring),
            subscribe: proc(handler: proc(frame: string)) =
              var captured = handler
              socket.on(FacadeChannel.cstring, proc(frame: cstring) =
                captured($frame))),
          newBrowserTabBridge(),
          proc(boot: ContainerBoot) =
            case boot.outcome
            of cbInstalled:
              installFrontendPlatform(boot.platform)
              # `ui/git_cli.nim` answers a render synchronously and re-asks
              # when the instantiation cannot; this is what brings the panel
              # back once the answer has arrived. Registered HERE rather than
              # unconditionally because it is only ever needed for a remote
              # instantiation — the desktop's git settles inside the call, and
              # a redraw hook there would fire on nothing.
              setGitRefreshHook(proc() = redrawAll())
              # A page that connects to a session already open draws its
              # panes before this answer: their first read of the branches
              # found no platform that runs git.
              for tab in data.sessions:
                syncBranchesOfTab(tab)
            of cbRefused, cbMalformed:
              console.error cstring"CODETRACER::facade: ", boot.message.cstring
              data.viewsApi.showNotification(newNotification(
                NotificationKind.NotificationError, boot.message))
            of cbPending:
              discard)

    # THE COORDINATES COME FROM THE DESCRIPTOR, NOT FROM THE DOCUMENT — WD1c,
    # §7.
    #
    # `views/server_index.ejs` used to render `frontendSocketPort` and
    # `frontendSocketParameters` into the page, and that is the whole reason
    # the entry document was uncacheable: two values that change per session
    # compiled into the artefact that does not. `GET /deployment.json` is the
    # mutable pointer the immutable document is cacheable because of.
    #
    # **A failed fetch is not fatal and must not be.** The globals the
    # document declares are the fallback — port `-1` and no parameters, which
    # is already spelled "use this page's own origin" below — so a deployment
    # that does not serve the descriptor connects exactly as it did before.
    # Blocking the socket on a fetch would turn a missing endpoint into a
    # dead page.
    proc fetchDescriptorThen(done: proc()) {.importjs: """(function (done) {
  try {
    // `ct host` answers the descriptor only to a request carrying the
    // session secret (index/host_session_guard.nim), sent as a header so it
    // stays out of any request log.
    var secret = '';
    try {
      secret = new URLSearchParams(window.location.search).get('ct_session') || '';
    } catch (e) {}
    var headers = secret ? { 'X-CodeTracer-Session': secret } : {};
    fetch('/deployment.json', { credentials: 'same-origin', headers: headers })
      .then(function (r) { return r.ok ? r.json() : null; })
      .then(function (d) {
        if (d && d.session && typeof d.session.placement === 'string') {
          globalThis.CODETRACER_SESSION_PLACEMENT = d.session.placement;
        }
        if (d && d.connection) {
          if (typeof d.connection.frontendSocketPort === 'number') {
            frontendSocketPort = d.connection.frontendSocketPort;
          }
          if (typeof d.connection.frontendSocketParameters === 'string') {
            frontendSocketParameters = d.connection.frontendSocketParameters;
          }
        }
        done();
      })
      .catch(function () { done(); });
  } catch (e) { done(); }
})(#)""".}

    fetchDescriptorThen(proc() =
      resolveHostClientIdThen(proc(id: cstring) =
        resolvedHostClientId = id
        startIPC()))


# Generated C renders inside a regular `SharedEditor` (`ui/low_level_code_host`);
# supply the live editor's font, theme, and chrome settings so it matches the
# adjacent source editor pixel-for-pixel.
setLowLevelEditorStyleProvider(proc(): LowLevelEditorStyle =
  let fSize = if not data.isNil and not data.ui.isNil and data.ui.fontSize > 0:
                data.ui.fontSize
              else:
                14
  let fFam = if not data.isNil and not data.ui.isNil:
               $codeFontFamily(data.ui)
             else:
               "\"SpaceMono\", \"FiraMono\", monospace"
  let dark = if not data.isNil and not data.config.isNil:
               monacoThemeName(data.config.theme) != cstring"codetracerWhite"
             else:
               true
  let chrome = if not data.isNil and not data.config.isNil:
                 chromeSettingsOfConfig(data.config).settings
               else:
                 DefaultEditorChromeSettings
  LowLevelEditorStyle(
    fontSize: fSize,
    fontFamily: fFam,
    darkTheme: dark,
    chrome: chrome))

if inElectron:
  once:
    configureIPC(data)
    configure(data)
    cast[JsObject](dom.window)["__CODETRACER_DATA__"] = data.toJs

    # PLAT-45: the index process has deleted the desktop's saved layout files
    # and re-read the default the first run installs
    # (`index/window.onResetLayout`); put it on screen. See
    # `resetLayoutToSharedDefault`.
    ipc.on(cstring"CODETRACER::reset-layout-done",
           proc(event: JsObject, payload: JsObject) =
      data.applySharedDefaultLayout(cast[js](payload[cstring"layout"])))

    # THE DESKTOP TEST-RUNNER HOST, and this is the "elsewhere" the Electron
    # arm was told it may point at (`test_results_vm.nim`, "`runTests` is the
    # affordance the absence used to stand in for"). It had never been written,
    # so `beginRun`, `endRun` and `editor.settleEditorTestRun` had exactly one
    # caller between them and all three were inside `startWebRenderer`.
    #
    # `GUI/Core-Panes/Test-Results-Pane.md` §4 defines what goes here. §4.3
    # used to state, as a gap, why the pane's ▶ and row controls were left
    # disabled on this arm; they are installed below, now that `ct test run`
    # reaches the `ct-test` runner shipped beside `ct`.
    #
    # INSTALLED AFTER `configure`, for the reason `startWebRenderer` gives
    # about its own order: `configure` builds the panel services a mounted
    # surface goes on to use, and `initTestResultsVM` mounts into one.
    test_results.initTestResultsVM()
    if not test_results.testResultsVMInstance.isNil:
      desktopTestRunHost = newDesktopTestHost(
        test_results.testResultsVMInstance,
        dispatch = proc(selector, file: string; line: int): string =
          # `renderer.runTests` — the SAME dispatch the editor's context-menu
          # "Run test" uses, rather than a second path to `CODETRACER::
          # run-test`. Column 1 matches what `editor.makeTestAction` passed
          # before this host existed; `index/traces.onRunTest` forwards both to
          # `ct record-test` and neither is used to select the test.
          #
          # `keepWindow` (Test-Results-Pane.md §9.5): the main process loads
          # nothing into this window — the host opens the recording on the
          # settle, where §9 places it (a new tab by default), and the edit
          # session stays where it is (rule 3).
          data.runTests(RunTestOptions(
            testName: cstring(selector),
            path: cstring(file),
            line: line,
            column: 1,
            newWindow: false,
            keepWindow: true)),
        settleEditor = proc(note: string) =
          editor.settleEditorTestRun(cstring(note)))

      # AND THE EDITOR'S RUN-TEST CONTROL IS POINTED AT IT. Installing the hook
      # is what makes the click go through the host: `makeTestAction`'s handler
      # takes its hook branch, which arms the spinner only after the host has
      # accepted, and `settleDesktopTestRun` is what later unwinds it.
      #
      # `editorTestSelectorHook` stays nil on this arm, so `selector` here is
      # the name `getLineFunctionName` scanned out of the source — exactly the
      # string the desktop passed to `runTest` before, so nothing about which
      # test runs has changed.
      editor.editorTestRunHook =
        proc(path: cstring; selector: cstring; line: int): cstring =
          cstring(desktopTestRunHost.startDesktopTestRun($selector, $path, line))

      # THE PANE'S HEADER ▶ — the whole suite, through `ct test run`
      # (`Test-Results-Pane.md` §4.3). Left nil here until `ct-test` shipped
      # beside `ct`; it is installed BY THE HOST (`installDesktopSuiteRun`) so
      # the claim "the desktop host installs the ▶" is one the headless suite
      # `test_desktop_suite_run_gives_verdicts.nim` can assert.
      #
      # The project is the EDIT session's folder — the same
      # `data.startOptions.folder` that `CODETRACER::ns9-panes` asks the
      # catalog for, so the suite that runs is the catalog the pane lists. Read
      # at click time: a replay session, or an edit session with no folder,
      # answers "" and the host refuses with `DesktopNoProjectText` instead of
      # spawning anything.
      desktopTestRunHost.installDesktopSuiteRun(
        workspaceRoot = proc(): string =
          let folder = data.startOptions.folder
          if not data.startOptions.edit or folder.isNil or
             folder.toJs.isUndefined:
            ""
          else:
            $folder,
        suiteDispatch = proc(workspaceRoot: string): string =
          data.runTestSuite(workspaceRoot)
          "")

      # AND THE PER-ROW `⟳` / `⏵`, mirroring the web arm's three actions
      # (`startWebRenderer`): `⟳` records and stays — `keepWindow` tells
      # `index/traces.onRunTest` not to load the recording into this window;
      # `⏵` over an existing recording enters it by id through
      # `CODETRACER::load-recent-trace` and runs nothing; record-and-open is
      # the editor's own dispatch above (the host's `dispatch`).
      desktopTestRunHost.installDesktopRowActions(
        keepWindowDispatch = proc(selector, file: string; line: int): string =
          data.runTests(RunTestOptions(
            testName: cstring(selector),
            path: cstring(file),
            line: line,
            column: 1,
            newWindow: false,
            keepWindow: true)),
        openRecording = proc(testId, recordingId: string;
                             policy: TraceOpenPolicy): string =
          data.desktopPlaceTestRecording(desktopTestRunHost.vm, testId,
                                         recordingId, policy))
      desktopTestRunHost.installDesktopSecondaryRowActions(
        singleTestDispatch = proc(workspaceRoot, file, selector: string): string =
          data.runTestSuite(workspaceRoot)
          "",
        goToSource = test_results.openTestSourceLocation,
        deleteRecording = proc(testId, recordingId: string): string =
          "")
      block:
        let prevSourceChanged = editor.editorSourceChangedHook
        editor.editorSourceChangedHook = proc(path: cstring) =
          if not prevSourceChanged.isNil:
            prevSourceChanged(path)
          test_results.noteEditorSourceEdited(path)
      # THE PROJECT'S RUN (Edit-Mode-Toolbar.md §9.4): `ct record <folder>` by
      # the main process (`CODETRACER::run-program`), its recording opened by
      # `openRecording` above — the same placement as a test's, keyed by the
      # project — and the toolbar's Run routed to it, at the workspace's
      # `replay-open-in` inverted while Ctrl is held. Its failures are said
      # as a notification.
      desktopTestRunHost.installDesktopProgramRun(
        dispatch = proc(workspaceRoot: string): string =
          data.runProgram(workspaceRoot)
          "",
        note = proc(text: string) =
          data.viewsApi.warnMessage(cstring(text)))
      debug_toolbar.projectRunRoute = proc() =
        runProgramIn(data, desktopTestRunHost.vm.effectiveOpenPolicy())
      debug_toolbar.refreshEditToolbar()
      # §9: the pane this host drives lists a catalog in EDIT sessions only
      # (`ns9-panes`), so the tab it is in is an editing session, which a
      # replay never replaces (rule 3) — whatever `startOptions` says yet at
      # this point of the start-up; a closed tab is no test's tab any more
      # (§9.2).
      if data.sessions.len > 0:
        desktopTestRunHost.vm.setCurrentTab(int(data.activeSession.id), false)
      session_switch.sessionClosedImpl = proc(sessionId: int) =
        if not desktopTestRunHost.isNil:
          desktopTestRunHost.vm.forgetTestTab(sessionId)
