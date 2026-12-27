## IsoNim DOM-rendering view for the visual replay Frame Viewer panel.

import std/options

import isonim/core/[computation, signals]
import isonim/dsl/[ui, components]
import isonim/testing/mock_dom

when defined(js):
  import isonim/web/dom_api as isonim_dom

import ../viewmodels/frame_viewer_vm
import ../viewmodels/visual_replay_client

# The generic procs expand the DSL at their instantiation site.
export signals, computation, components

proc displayIf(cond: bool): string =
  if cond: "block" else: "none"

proc frameStatusText(vm: FrameViewerVM): string =
  if vm.currentGeid.val.isSome:
    "GEID " & $vm.currentGeid.val.get
  else:
    "Frame " & $vm.currentFrame.val

proc frameCountText(vm: FrameViewerVM): string =
  if vm.frameCount.val > 0: " / " & $(vm.frameCount.val - 1) else: ""

proc connectionStatusText(vm: FrameViewerVM): string =
  if not vm.visualReplayAvailable.val:
    "Visual replay absent"
  elif vm.playerUrl.val.len > 0:
    "Visual replay connected"
  else:
    "Visual replay not connected"

proc connectionStatusClass(vm: FrameViewerVM): string =
  if not vm.visualReplayAvailable.val:
    "frame-viewer-connection-status absent"
  elif vm.playerUrl.val.len > 0:
    "frame-viewer-connection-status connected"
  else:
    "frame-viewer-connection-status disconnected"

proc selectedPixelText(vm: FrameViewerVM): string =
  let pixel = vm.selectedPixel.val
  if pixel.isSome:
    "Pixel " & $pixel.get.x & ", " & $pixel.get.y
  else:
    "No pixel selected"

proc drawCallClass(vm: FrameViewerVM; index: int): string =
  if vm.selectedDrawCall.val.isSome and vm.selectedDrawCall.val.get == index:
    "frame-viewer-draw-call selected"
  else:
    "frame-viewer-draw-call"

proc drawCallMetaText(call: VisualReplayDrawCall): string =
  ## The call's place in the frame, beside its name: interface text, while the
  ## name is program data (the GL call), so the two take different faces.
  "#" & $call.index & " · GEID " & $call.geid

proc imageAltText(vm: FrameViewerVM): string =
  "Visual replay " & frameStatusText(vm)

proc emptyDisplay(vm: FrameViewerVM): string =
  displayIf(vm.frameImageSrc.val.len == 0 and not vm.loading.val and
    vm.error.val.len == 0)

proc imageDisplay(vm: FrameViewerVM): string =
  displayIf(vm.frameImageSrc.val.len > 0 and not vm.loading.val)

proc loadingDisplay(vm: FrameViewerVM): string =
  displayIf(vm.loading.val)

proc errorDisplay(vm: FrameViewerVM): string =
  displayIf(vm.error.val.len > 0)

proc frameInputValue(vm: FrameViewerVM): string =
  $vm.currentFrame.val

proc maxFrameValue(vm: FrameViewerVM): string =
  if vm.frameCount.val > 0: $(vm.frameCount.val - 1) else: "0"

proc frameRangeStyle(vm: FrameViewerVM): string =
  ## How far along the frames the scrubber is, for the track's filled part
  ## (frame_viewer.styl): a native range input draws no fill of its own.
  let last = vm.frameCount.val - 1
  let percent =
    if last > 0: min(100, max(0, vm.currentFrame.val * 100 div last))
    else: 0
  "--frame-viewer-fill: " & $percent & "%"

proc onDrawCallClick(vm: FrameViewerVM; index: int): proc() =
  let captured = index
  result = proc() = vm.scrubToDrawCall(captured)

proc renderDrawCall[R, N](r: R; vm: FrameViewerVM;
                          call: proc(): VisualReplayDrawCall; index: int): N =
  ui(r):
    button(class = drawCallClass(vm, index),
           onclick = onDrawCallClick(vm, index)):
      span(class = "frame-viewer-draw-call-name"):
        text call().name
      span(class = "frame-viewer-draw-call-meta"):
        text drawCallMetaText(call())
      span(class = "frame-viewer-draw-call-pipeline"):
        text call().pipeline

when defined(js):
  proc setImageClickHandler(
      panel: isonim_dom.Element;
      onImageClick: proc(renderedX, renderedY, renderedWidth, renderedHeight: float)
          {.closure.})
      {.importjs: """
        (function(panel, onImageClick) {
          panel.addEventListener("click", function(event) {
            const image = event.target && event.target.closest
              ? event.target.closest(".frame-viewer-image")
              : null;
            if (!image) return;
            const rect = image.getBoundingClientRect();
            onImageClick(
              event.clientX - rect.left,
              event.clientY - rect.top,
              rect.width,
              rect.height
            );
          });
        })(#, #);
      """.}

  proc setFrameRangeInputHandler(input: isonim_dom.Element; vm: FrameViewerVM)
      {.importjs: """
        #.addEventListener("input", function(event) {
          #.loadFrameByIndex(Number(event.target.value || 0));
        });
      """.}

  proc querySelector(node: isonim_dom.Element; selector: cstring): isonim_dom.Element
      {.importjs: "#.querySelector(#)".}

  proc isNilElement(node: isonim_dom.Element): bool {.importjs: "# == null".}

  proc observeDevicePixelSize(el: isonim_dom.Element;
                              cb: proc(width, height: int)) {.importjs: """
    (function(el, cb) {
      if (!el) return;
      const report = function() {
        const ratio = window.devicePixelRatio || 1;
        cb(Math.round(el.clientWidth * ratio), Math.round(el.clientHeight * ratio));
      };
      if (typeof ResizeObserver === 'function') new ResizeObserver(report).observe(el);
      report();
    })(#, #)""".}

  proc decorateFrameViewer(panel: isonim_dom.Element; vm: FrameViewerVM) =
    ## The browser's half: a click on the image selects its pixel, the range
    ## input scrubs, and the stage's size is the frame size asked for.
    setImageClickHandler(panel,
      proc(renderedX, renderedY, renderedWidth, renderedHeight: float) =
        vm.selectPixelFromRenderedPoint(renderedX, renderedY, renderedWidth,
          renderedHeight))
    let frameRange = querySelector(panel, cstring".frame-viewer-frame-range")
    if not isNilElement(frameRange):
      setFrameRangeInputHandler(frameRange, vm)
    # FRAMES SIZED (Viewport-Driven-Loading, Decided Q5): the player scales
    # each frame to the stage the image is shown in. A hidden stage reports
    # no size and changes nothing.
    let stage = querySelector(panel, cstring".frame-viewer-frame-stage")
    if not isNilElement(stage):
      observeDevicePixelSize(stage, proc(width, height: int) =
        if width > 0 and height > 0:
          vm.setFrameSize(width, height))

proc renderFrameViewerPanel*[R, N](r: R; vm: FrameViewerVM): N =
  ## The Frame Viewer panel, under any renderer (Shared-DOM-Front-Ends D3).
  var drawCallsEmpty, drawCalls: N
  let panel = ui(r):
    tdiv(class = "frame-viewer-component isonim-frame-viewer"):
      tdiv(class = "frame-viewer-toolbar"):
        span(class = "frame-viewer-player-url"):
          text vm.playerUrl.val
        span(class = connectionStatusClass(vm)):
          text connectionStatusText(vm)
        tdiv(class = "frame-viewer-frame-controls"):
          # Design System chevrons (D-57), drawn by the stylesheet; the
          # `title` is the tooltip and the button's name (D-31).
          button(class = "frame-viewer-prev-frame", title = "Previous frame",
                 onclick = proc() = vm.previousFrame()):
            discard
          span(class = "frame-viewer-frame-label"):
            text frameStatusText(vm)
            text frameCountText(vm)
          button(class = "frame-viewer-next-frame", title = "Next frame",
                 onclick = proc() = vm.nextFrame()):
            discard
      tdiv(class = "frame-viewer-scrubber"):
        input(class = "frame-viewer-frame-range",
              `type` = "range",
              min = "0",
              max = maxFrameValue(vm),
              value = frameInputValue(vm),
              title = "Frame",
              style = frameRangeStyle(vm))
      tdiv(class = "frame-viewer-body"):
        tdiv(class = "frame-viewer-frame-stage"):
          tdiv(class = "frame-viewer-empty", display = emptyDisplay(vm)):
            text "No frame loaded"
          tdiv(class = "frame-viewer-loading", display = loadingDisplay(vm)):
            text "Loading frame..."
          tdiv(class = "frame-viewer-error", display = errorDisplay(vm)):
            text vm.error.val
          img(class = "frame-viewer-image",
              src = vm.frameImageSrc.val,
              alt = imageAltText(vm),
              display = imageDisplay(vm))
        tdiv(class = "frame-viewer-side-panel"):
          # ONE MESSAGE IN AN EMPTY PANEL (D-78, part89): "No pixel
          # selected" is not drawn above the centred "No draw calls"; the
          # line shows once a pixel is picked ("Pixel x, y").
          tdiv(class = "frame-viewer-selected-pixel",
               display = displayIf(vm.selectedPixel.val.isSome)):
            text selectedPixelText(vm)
          tdiv(class = "frame-viewer-draw-calls"):
            tdiv(class = "frame-viewer-draw-calls-header"):
              text "Draw calls"
            tdiv(ref = drawCallsEmpty):
              discard
            tdiv(ref = drawCalls):
              discard
  show(r, drawCallsEmpty,
    proc(): bool = vm.drawCalls.val.len == 0,
    proc(): N =
      ui(r):
        tdiv(class = "frame-viewer-draw-calls-empty"):
          text "No draw calls")
  indexEach[VisualReplayDrawCall, R, N](r, drawCalls,
    proc(): seq[VisualReplayDrawCall] = vm.drawCalls.val,
    proc(call: proc(): VisualReplayDrawCall; index: int): N =
      renderDrawCall[R, N](r, vm, call, index))
  when defined(js):
    when N is isonim_dom.Element:
      decorateFrameViewer(panel, vm)
  panel
