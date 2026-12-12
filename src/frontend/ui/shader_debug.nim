import
  ui_imports,
  ../communication,
  ../viewmodel/store/replay_data_store,
  ../viewmodel/viewmodels/[shader_debug_vm, visual_replay_client],
  ../viewmodel/views/isonim_shader_debug_view,
  visual_replay_client_factory

import std/options
import ../viewmodel/page_lifetime
import isonim/web/dom_api as dom_api
import isonim/web/web_renderer
import ./panel_host
from ../viewmodel/session_vm import SessionViewModel

var shaderDebugVMInstance: ShaderDebugVM
var shaderDebugVMProvider*: proc(): ShaderDebugVM
  ## The Visual Replay panes' model's Shader Debug (`ui/video_player`).
var shaderDebugVMForStore*: proc(store: ReplayDataStore): ShaderDebugVM
  ## Per-session provider so multi-process workspaces keep each session's
  ## Shader Debug independent.

proc bindShaderDebugVM*(vm: ShaderDebugVM) =
  if not vm.isNil:
    shaderDebugVMInstance = vm

proc initShaderDebugVM(store: ReplayDataStore = nil) =
  if not store.isNil and not shaderDebugVMForStore.isNil:
    shaderDebugVMInstance = shaderDebugVMForStore(store)
    return
  if not shaderDebugVMInstance.isNil:
    shaderDebugVMInstance.bindReplayStore(store)
    return
  if not shaderDebugVMProvider.isNil:
    shaderDebugVMInstance = createPageLived(shaderDebugVMProvider)
    shaderDebugVMInstance.bindReplayStore(store)
    return
  shaderDebugVMInstance = createPageLived(proc(): ShaderDebugVM =
    createShaderDebugVM(createInactiveVisualReplayClient(""), store))

proc initShaderDebugVMWithStore*(store: ReplayDataStore) =
  initShaderDebugVM(store)

proc setShaderDebugVisualReplayClient*(client: VisualReplayClient) =
  initShaderDebugVM()
  if not shaderDebugVMInstance.isNil:
    shaderDebugVMInstance.client = client

proc loadShaderDebugFromFrameViewer*(x, y, frame: int; geid: Option[uint64]) =
  initShaderDebugVM()
  if not shaderDebugVMInstance.isNil:
    shaderDebugVMInstance.loadFromPixel(x, y, frame, geid)

proc loadShaderDebugFromPixelHistoryEntry*(x, y, frame: int;
                                           entry: VisualReplayPixelHistoryEntry) =
  initShaderDebugVM()
  if not shaderDebugVMInstance.isNil:
    shaderDebugVMInstance.loadFromPixelHistoryEntry(x, y, frame, entry)

# The panel host mounts the pane into the container GoldenLayout creates
# (`ui/panel_host`); its view follows the ViewModel reactively, so nothing
# here re-mounts it when a trace loads or the step changes.
setPanelRenderer(Content.ShaderDebug,
  proc(r: WebRenderer; host: dom_api.Element;
       session: SessionViewModel): dom_api.Element =
    let vm =
      if not session.isNil and not session.store.isNil and not shaderDebugVMForStore.isNil:
        shaderDebugVMForStore(session.store)
      else:
        initShaderDebugVM()
        shaderDebugVMInstance
    renderShaderDebugPanel[WebRenderer, dom_api.Element](r, vm))

method register*(self: ShaderDebugComponent, api: MediatorWithSubscribers) =
  self.api = api
  initShaderDebugVM()
