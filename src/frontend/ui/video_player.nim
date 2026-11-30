## UI glue for the Visual Replay Video Player pane.
##
## Mirrors `ui/frame_viewer.nim` (which it eventually replaces in M3) but
## wraps the existing FrameViewerVM with a VideoPlayerVM that owns the
## playback chrome and the pixel-picker state. The two panes can coexist
## during the M1/M2 transition window.
##
## Spec: codetracer-specs/GUI/Debugging-Features/Visual-Replay.md
## Milestones: codetracer-specs/GUI/Debugging-Features/Visual-Replay.milestones.org

import
  ui_imports,
  ../communication,
  ../viewmodel/store/replay_data_store,
  ../viewmodel/viewmodels/[frame_viewer_vm, video_player_vm, visual_replay_client,
                           visual_replay_panes_vm],
  ../viewmodel/views/isonim_video_player_view,
  pixel_history,
  shader_debug,
  visual_replay_client_factory

import std/[json, options]
import ../viewmodel/page_lifetime
import isonim/core/signals
import isonim/web/dom_api as dom_api
import isonim/web/web_renderer
import ./panel_host
import ../viewmodel/input/dom_pointer
from std/jsffi import JsObject, to, `[]`
from ../viewmodel/session_vm import SessionViewModel

var visualReplayPanesInstance: VisualReplayPanesVM
  ## The three Visual Replay panes' ONE model (`visual_replay_panes_vm`): the
  ## frame, the transport, the pixel history and the shader debugger over
  ## one player — the model the terminal and the GPUI window draw too.
var videoPlayerFrameVMInstance: FrameViewerVM
var videoPlayerVMInstance: VideoPlayerVM

proc ensureVisualReplayPanes(store: ReplayDataStore = nil): VisualReplayPanesVM =
  ## The panes' model, made on first use with no player yet (`setClient`
  ## gives it the session's). The Pixel History and Shader Debug panes take
  ## their ViewModels from it, so a picked pixel's history is asked of the
  ## player the frame came from.
  if visualReplayPanesInstance.isNil:
    visualReplayPanesInstance = createPageLived(proc(): VisualReplayPanesVM =
      createVisualReplayPanesVM(createInactiveVisualReplayClient(""), store))
    videoPlayerFrameVMInstance = visualReplayPanesInstance.frame
    videoPlayerVMInstance = visualReplayPanesInstance.player
  elif not store.isNil:
    visualReplayPanesInstance.frame.bindReplayStore(store)
    visualReplayPanesInstance.history.bindReplayStore(store)
    visualReplayPanesInstance.shader.bindReplayStore(store)
  visualReplayPanesInstance

pixel_history.pixelHistoryVMProvider = proc(): PixelHistoryVM =
  ensureVisualReplayPanes().history
shader_debug.shaderDebugVMProvider = proc(): ShaderDebugVM =
  ensureVisualReplayPanes().shader

proc currentVideoPlayerVM*(): VideoPlayerVM =
  ## Accessor used by the global ClientAction dispatcher in ``ui_js.nim`` to
  ## route Visual Replay shortcuts onto the live VM.  Returns ``nil`` when the
  ## Video Player panel has not been mounted yet (no visual recording loaded,
  ## or the user closed the pane); callers must treat ``nil`` as "no-op,
  ## let the key fall through".
  videoPlayerVMInstance

## Initial draw index used when the session first connects to a player. Matches
## the value used by frame_viewer.nim so the two panes start on the same frame.
const initialVisualReplayIndexingDraw = 999

proc syncVisualReplaySessionIntoPlayerVM*() =
  if videoPlayerFrameVMInstance.isNil:
    return
  let session = data.activeSession
  let playerUrl =
    if session.visualReplayPlayerUrl.isNil: ""
    else: $session.visualReplayPlayerUrl
  let playerError =
    if session.visualReplayPlayerError.isNil: ""
    else: $session.visualReplayPlayerError
  ## Rebuild the HTTP client whenever the player URL changes so the new
  ## endpoints are picked up.
  if videoPlayerFrameVMInstance.client.isNil or
      videoPlayerFrameVMInstance.client.playerUrl != normalizedPlayerUrl(playerUrl):
    # ONE client for the four ViewModels: the history and the shader of a
    # picked pixel are asked of the player that drew the frame.
    visualReplayPanesInstance.setClient(
      if playerUrl.len > 0:
        createHttpVisualReplayClient(playerUrl)
      else:
        createInactiveVisualReplayClient(playerUrl))
  videoPlayerFrameVMInstance.setVisualReplayConnection(
    session.visualReplayAvailable,
    playerUrl,
    playerError)
  if session.visualReplayAvailable and playerUrl.len > 0 and
      videoPlayerFrameVMInstance.frameImageSrc.val.len == 0 and
      not videoPlayerFrameVMInstance.loading.val:
    videoPlayerFrameVMInstance.loadFrameForDraw(
      initialVisualReplayIndexingDraw, seekSource = false)
    videoPlayerFrameVMInstance.loadInfo()

proc initVideoPlayerVM(store: ReplayDataStore = nil) =
  # The panes' model joins a picked pixel to its history and its shader,
  # and a history row to the frame and the shader (`visual_replay_panes_vm`).
  discard ensureVisualReplayPanes(store)
  syncVisualReplaySessionIntoPlayerVM()

when defined(js):
  ## Focus / hover marker for keyboard-shortcut scoping (M4).
  ##
  ## Spec (Visual-Replay.md §Keyboard Shortcuts):
  ##   "All shortcuts are scoped to the Video Player component when it has
  ##    focus; the player must be focused (or the cursor must be over the
  ##    frame canvas) for them to fire — this prevents collisions with the
  ##    global step shortcuts (F10/F11) used by the Debugger Controls."
  ##
  ## We attach a tiny per-panel tracker that the global ClientAction handlers
  ## in ``ui_js.nim`` consult via ``videoPlayerHasFocus()`` before delegating
  ## the key to the VM.  Mouse hover is the OR side of the scope — the panel
  ## itself rarely receives the platform "focus" event because it has no
  ## tabindex, so a cursor over the frame canvas is the user's primary signal
  ## of intent.
  proc installVideoPlayerFocusTracker(panel: cstring) {.importjs: """
    (function(panelSelector) {
      window.__codetracer__ = window.__codetracer__ || {};
      var state = window.__codetracer__.videoPlayerFocusState =
        window.__codetracer__.videoPlayerFocusState ||
        { hovering: false, panels: [] };

      function findPanel() {
        return document.querySelector(panelSelector);
      }

      var panel = findPanel();
      if (!panel) return;
      if (state.panels.indexOf(panel) !== -1) return;
      state.panels.push(panel);

      function onEnter() { state.hovering = true; }
      function onLeave() { state.hovering = false; }
      panel.addEventListener("mouseenter", onEnter);
      panel.addEventListener("mouseleave", onLeave);

      // Establish the focus query.  Re-installs are idempotent — the first
      // tracker wins; later panels just add their listeners and contribute
      // their nodes to the live containment check below.
      if (typeof window.__codetracer__.videoPlayerHasFocus !== "function") {
        window.__codetracer__.videoPlayerHasFocus = function() {
          if (state.hovering) return true;
          var active = document.activeElement;
          if (!active) return false;
          for (var i = 0; i < state.panels.length; i++) {
            var p = state.panels[i];
            if (p === active) return true;
            if (typeof p.contains === "function" && p.contains(active)) {
              return true;
            }
          }
          return false;
        };
      }
    })(#);
  """.}

  proc videoPlayerHasFocus*(): bool {.importjs: """
    (function() {
      try {
        if (typeof window.__codetracer__ === "undefined") return false;
        if (typeof window.__codetracer__.videoPlayerHasFocus !== "function") {
          return false;
        }
        return !!window.__codetracer__.videoPlayerHasFocus();
      } catch (_err) {
        return false;
      }
    })()
  """.}

  ## Playwright hook — bypasses focus scoping so specs can dispatch every
  ## ClientAction without coordinating a real focused-and-hovered Video
  ## Player.  Mirrors the existing ``__CODETRACER_TEST__.fakeMcrStepGeid``
  ## pattern in ``ui/frame_viewer.nim``.  Returns ``true``/``false`` matching
  ## the dispatcher's consumption signal so tests can also exercise the
  ## fall-through contract on Escape.
  proc installVideoPlayerTestHooks(
      dispatch: proc(name: cstring): bool) {.importjs: """
    (function(dispatch) {
      window.__CODETRACER_TEST__ = window.__CODETRACER_TEST__ || {};
      window.__CODETRACER_TEST__.videoPlayerAction = function(name) {
        return !!dispatch(String(name || ""));
      };
    })(#);
  """.}

  ## M5 hook: deterministic state setter for the storybook Playwright
  ## spec.  Accepts a JSON-encoded scenario descriptor that lists which
  ## VM signals to overwrite so each story renders a known pixel-stable
  ## state without needing to drive the underlying HTTP fixture
  ## through the same exact sequence on every run.
  ##
  ## Allowed keys (all optional):
  ##   - ``playState``: "playing" | "paused"
  ##   - ``rate``: 1 | 2 | 4 | 8
  ##   - ``direction``: "forward" | "reverse"
  ##   - ``buffering``: true | false
  ##   - ``picker``: true | false
  ##   - ``currentFrame``: int
  ##   - ``frameCount``: int
  ##   - ``error``: string (sets frameVm.error)
  ##   - ``imageSrc``: data URL forced as the frame image source
  ##   - ``visualReplayAvailable``: bool
  ##   - ``playerUrl``: string
  proc installVideoPlayerStateHook(
      apply: proc(scenarioJson: cstring)) {.importjs: """
    (function(apply) {
      window.__CODETRACER_TEST__ = window.__CODETRACER_TEST__ || {};
      window.__CODETRACER_TEST__.videoPlayerSetState = function(scenario) {
        var encoded = (typeof scenario === "string")
          ? scenario
          : JSON.stringify(scenario || {});
        apply(encoded);
      };
    })(#);
  """.}

  ## M5-followup hook: light-/dark-theme toggle for the storybook
  ## Playwright spec.  Flips the ``theme-light`` / ``theme-dark``
  ## classes on ``<body>`` which the CSS-variable override block in
  ## ``styles/components/video_player.styl`` keys off.  Kept inside
  ## the ``inTest`` install path so production builds never see it —
  ## the broader app's runtime theme switch (``loadTheme`` in
  ## ``renderer.nim``) swaps the ``<link id='theme'>`` stylesheet
  ## instead and is unaffected.
  ##
  ## Accepts the names ``light`` / ``dark`` (case-insensitive).
  ## Unrecognised names clear both classes — defensive fallback that
  ## leaves the page in the un-overridden state so a typo in a spec
  ## doesn't leak into the next scenario.
  proc installVideoPlayerThemeHook() {.importjs: """
    (function() {
      window.__CODETRACER_TEST__ = window.__CODETRACER_TEST__ || {};
      window.__CODETRACER_TEST__.setTheme = function(name) {
        try {
          var body = document.body;
          if (!body) return false;
          var raw = (name == null) ? "" : String(name).toLowerCase().trim();
          body.classList.remove("theme-light");
          body.classList.remove("theme-dark");
          if (raw === "light") {
            body.classList.add("theme-light");
            return true;
          }
          if (raw === "dark") {
            body.classList.add("theme-dark");
            return true;
          }
          return false;
        } catch (_err) {
          return false;
        }
      };
    })();
  """.}

else:
  proc installVideoPlayerFocusTracker(panel: cstring) = discard
  proc videoPlayerHasFocus*(): bool = false
  proc installVideoPlayerTestHooks(
      dispatch: proc(name: cstring): bool) = discard
  proc installVideoPlayerStateHook(
      apply: proc(scenarioJson: cstring)) = discard
  proc installVideoPlayerThemeHook() = discard

proc initVideoPlayerVMWithStore*(store: ReplayDataStore) =
  initVideoPlayerVM(store)
  pixel_history.initPixelHistoryVMWithStore(store)
  shader_debug.initShaderDebugVMWithStore(store)
  when defined(js):
    if data.startOptions.inTest:
      ## Playwright hook: bypass focus scoping and route the named
      ## ClientAction straight onto the VM dispatcher.  Returns the
      ## dispatcher's consumption bool so the test can also assert the
      ## fall-through contract on Escape.  Mirrors the
      ## ``__CODETRACER_TEST__.fakeMcrStepGeid`` shape installed by
      ## ``ui/frame_viewer.nim``.
      installVideoPlayerTestHooks(proc(name: cstring): bool =
        let parsed = parseVideoPlayerActionName($name)
        if parsed.isNone:
          return false
        let vm = currentVideoPlayerVM()
        if vm.isNil:
          return false
        return dispatchVideoPlayerAction(vm, parsed.get))

      ## M5-followup: install the dark/light theme toggle hook so the
      ## storybook spec can capture light-theme snapshots without a
      ## Stylus rebuild.  See ``styles/components/video_player.styl``
      ## for the CSS variable override the toggle keys off.
      installVideoPlayerThemeHook()

      installVideoPlayerStateHook(proc(scenarioJson: cstring) =
        ## Apply a Playwright-supplied scenario JSON to the live VM
        ## signals so the storybook spec can render a deterministic
        ## state per visual diff entry.  Wrapped in a try/except so a
        ## malformed scenario never panics the panel under test.
        let vm = currentVideoPlayerVM()
        if vm.isNil: return
        try:
          let scenario = parseJson($scenarioJson)
          if scenario.kind != JObject: return
          if scenario.hasKey("playState"):
            case scenario["playState"].getStr("")
            of "playing": vm.playState.val = video_player_vm.Playing
            of "paused":  vm.playState.val = video_player_vm.Paused
            else: discard
          if scenario.hasKey("direction"):
            case scenario["direction"].getStr("")
            of "forward": vm.direction.val = video_player_vm.Forward
            of "reverse": vm.direction.val = video_player_vm.Reverse
            else: discard
          if scenario.hasKey("rate"):
            case scenario["rate"].getInt(1)
            of 1: vm.rate.val = video_player_vm.Rate1x
            of 2: vm.rate.val = video_player_vm.Rate2x
            of 4: vm.rate.val = video_player_vm.Rate4x
            of 8: vm.rate.val = video_player_vm.Rate8x
            else: discard
          if scenario.hasKey("buffering"):
            vm.bufferingDegraded.val = scenario["buffering"].getBool(false)
          if scenario.hasKey("picker"):
            vm.pickerState.val =
              if scenario["picker"].getBool(false): video_player_vm.PickerActive
              else: video_player_vm.PickerOff
          if scenario.hasKey("currentFrame"):
            vm.frameVm.currentFrame.val = scenario["currentFrame"].getInt(0)
          if scenario.hasKey("frameCount"):
            vm.frameVm.frameCount.val = scenario["frameCount"].getInt(0)
          if scenario.hasKey("error"):
            vm.frameVm.error.val = scenario["error"].getStr("")
          if scenario.hasKey("imageSrc"):
            vm.frameVm.frameImageSrc.val = scenario["imageSrc"].getStr("")
          if scenario.hasKey("visualReplayAvailable"):
            vm.frameVm.visualReplayAvailable.val =
              scenario["visualReplayAvailable"].getBool(false)
          if scenario.hasKey("playerUrl"):
            vm.frameVm.playerUrl.val = scenario["playerUrl"].getStr("")
        except CatchableError:
          discard)

# The panel host mounts the pane into the container GoldenLayout creates
# (`ui/panel_host`), after syncing the session's visual-replay player into
# the ViewModel, as the layout's dispatch arm did before mounting.
setPanelRenderer(Content.VideoPlayer,
  proc(r: WebRenderer; host: dom_api.Element;
       session: SessionViewModel): dom_api.Element =
    initVideoPlayerVM()
    syncVisualReplaySessionIntoPlayerVM()
    renderVideoPlayerPanel[WebRenderer, dom_api.Element](
      r, videoPlayerVMInstance))
# Once the panel is in the document: the focus / hover tracker the global
# ClientAction handlers (in ``ui_js.nim``) gate Video Player keys on. The
# selector matches the root class the view renders.
setPanelDecorator(Content.VideoPlayer,
  proc(host: dom_api.Element; session: SessionViewModel) =
    installVideoPlayerFocusTracker(cstring".video-player-component"))

method register*(self: VideoPlayerComponent, api: MediatorWithSubscribers) =
  self.api = api
  initVideoPlayerVM()

# A press on the frame picks the pixel under it (K72): the pointer row
# `video-player.select-pixel`, performed on the stage the key router's hit
# test found (`input/dom_pointer`), at the press's position over the frame
# image. With the picker on, the pick is made where the press is (the
# magnifier moved there first, for a press with no motion before it); with it
# off, the press still selects the pixel, for Pixel History.
proc imageRectOf(stage: JsObject): JsObject {.importjs: """
  ((s) => { const i = s && s.querySelector && s.querySelector('.video-player-image');
            return i ? i.getBoundingClientRect() : null; })(#)""".}

registerElementOperation("video-player.select-pixel", proc(p: ElementPress): bool =
  let vm = videoPlayerVMInstance
  let rect = imageRectOf(p.element)
  if vm.isNil or rect.isNil:
    return false
  let x = p.event[cstring"clientX"].to(float) - rect[cstring"left"].to(float)
  let y = p.event[cstring"clientY"].to(float) - rect[cstring"top"].to(float)
  let w = rect[cstring"width"].to(float)
  let h = rect[cstring"height"].to(float)
  if vm.pickerState.val == PickerActive:
    vm.updateMagnifier(x, y, w, h)
    vm.commitPickedPixel()
    vm.magnifier.val = none(MagnifierPosition)
    vm.magnifierCenterColor.val = none(VisualReplayPixelColor)
  else:
    vm.frameVm.selectPixelFromRenderedPoint(x, y, w, h)
  true)
