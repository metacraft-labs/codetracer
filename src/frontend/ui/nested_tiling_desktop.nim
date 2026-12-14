## ui/nested_tiling_desktop.nim — the renderer's half of the desktop as a
## nested-tiling app (Nested-Tiling-Protocol §6; PLAT-98 deliverable 3).
## The main process holds the socket (`index/nested_tiling_main`); this
## module holds the decisions, over the live GoldenLayout tree read as a core
## layout (`headless_app/desktop_structure`):
##
##   * `CODETRACER::nested-gesture` — decide (`nestedDecisionOf`), keep what
##     to do, and answer with the protocol result; act only on
##     `CODETRACER::nested-apply`, which the main process sends when its
##     answer to the host was `handled` in time;
##   * `CODETRACER::nested-enter` — focus the component on the side focus
##     came in from;
##   * `nestedPass` — the desktop's own directional chord at its edge, sent
##     out while a host is connected (`CODETRACER::nested-connected`).
##
## JS backend only.

import std/[jsffi, tables]

import ct_docking_layout/[layout_model, nested_tiling_wire]
import ../headless_app/desktop_structure
import ./layout_structure_gl
import ./layout_gestures_gl
import ./layout_preference

when not defined(js):
  {.error: "ui/nested_tiling_desktop is the desktop's (JS backend)".}

var
  nestedConnected* = false
    ## A window manager's socket is connected (the main process says so).
  nestedPending = initTable[int, DesktopNestedAction]()

proc ipcSend(ipc: JsObject; event: cstring; payload: JsObject) {.importjs:
  "(#).send(#, #)".}
proc ipcOn(ipc: JsObject; event: cstring;
           handler: proc(sender: JsObject; response: JsObject)) {.importjs:
  "(#).on(#, #)".}

proc perform(layout: JsObject; a: DesktopNestedAction) =
  case a.kind
  of dnaNone:
    discard
  of dnaFocus:
    if a.key >= 0: glFocusComponent(a.key)
  of dnaZoom:
    let op = case a.zoomMode
      of zmWindow: "layout.zoom-window"
      of zmRegion: "layout.zoom"
      of zmOff: "layout.zoom"
    discard glGesture(layout, cstring(op),
                      desktopLayoutSettings().resizeStepPercent)
  of dnaMorph:
    # Re-parented as the structural gestures are; the focus stays on the
    # component that had it.
    if ($glMorph(layout, cstring(a.target))).len == 0 and a.key >= 0:
      glFocusComponent(a.key)

proc nestedPass*(ipc: JsObject; op: NtOp; dir: NtDirection) =
  ## The desktop's own chord at its edge: the host continues it.
  if nestedConnected and not ipc.isNil:
    ipcSend(ipc, cstring"CODETRACER::nested-pass",
            js{op: ord(op), direction: ord(dir)})

proc installNestedTilingDesktop*(ipc: JsObject; layoutOf: proc(): JsObject) =
  ## Answer the main process's nested-tiling messages for this window.
  if ipc.isNil:
    return
  ipcOn(ipc, cstring"CODETRACER::nested-connected",
    proc(sender: JsObject; response: JsObject) =
      nestedConnected = response.connected.to(bool)
      if not nestedConnected: nestedPending.clear())
  ipcOn(ipc, cstring"CODETRACER::nested-gesture",
    proc(sender: JsObject; response: JsObject) =
      let id = response.id.to(int)
      let op = response.op.to(int)
      let dir = response.direction.to(int)
      var decision = DesktopNestedDecision(result: ntrRefused,
                                           detail: "an op or direction this window does not know")
      let layout = layoutOf()
      if op in 1 .. 6 and dir in 0 .. 4 and not layout.isNil:
        let g = NtMessage(kind: nmGesture, gestureId: uint64(id),
                          gestureOp: NtOp(op), gestureDirection: NtDirection(dir),
                          step: uint64(max(0, response.step.to(int))))
        decision = nestedDecisionOf($glDescribe(layout, false), g,
          float(desktopLayoutSettings().resizeStepPercent))
        if decision.result == ntrHandled:
          nestedPending[id] = decision.action
      ipcSend(ipc, cstring"CODETRACER::nested-decision",
              js{id: id, result: ord(decision.result),
                 detail: cstring(decision.detail)}))
  ipcOn(ipc, cstring"CODETRACER::nested-apply",
    proc(sender: JsObject; response: JsObject) =
      let id = response.id.to(int)
      if nestedPending.hasKey(id):
        let a = nestedPending[id]
        nestedPending.del(id)
        let layout = layoutOf()
        if not layout.isNil:
          # The action names components by the description it was decided
          # on; describe again so the keys are that description's.
          discard glDescribe(layout, true)
          perform(layout, a))
  ipcOn(ipc, cstring"CODETRACER::nested-enter",
    proc(sender: JsObject; response: JsObject) =
      let side = response.fromSide.to(int)
      let along = response.along.to(int)
      let layout = layoutOf()
      if side in 1 .. 4 and along in 0 .. 65535 and not layout.isNil:
        let key = enterKeyOf($glDescribe(layout, false),
          NtMessage(kind: nmEnter, fromSide: NtDirection(side),
                    enterAlong: uint16(along)))
        if key >= 0: glFocusComponent(key))
