## frame_viewer_story_test.nim -- the frame viewer story loads its frame the
## way the app does: through the visual replay client.
##
## LANE: `frontend-native-units` (discovered). Compile and run:
##   nim c -r src/frontend/tests/frame_viewer_story_test.nim
##
## The story's ViewModel is given the story's own `VisualReplayClient`
## (`stories/visual_replay_story_client.nim`), the same object StoryBook and
## the IsoNim Editor mount it with. The story is right when the frame, its
## size, its event, the frame count and the draw calls it shows are the
## client's answers, asked for through the ViewModel's own loads, and when
## the panel renders that loaded frame. The cases do not drain after
## `applyFrameViewer`: the story paints as soon as it returns.
##
## No mocks beyond the story's stand-in client, which is the subject: the
## test wraps its procs only to record which questions were asked, and passes
## every answer through unchanged.

import std/[options, strutils, tables, unittest]

import isonim/core/[async_compat, owner, signals]
import isonim/testing/mock_dom
import isonim/viewmodel

import ../stories/visual_replay_story_client
import ../viewmodel/viewmodels/[frame_viewer_vm, visual_replay_client]
import ../viewmodel/views/isonim_frame_viewer_view

type
  ClientLog = ref object
    infoRequests: int
    geidRequests: seq[uint64]
    drawCallRequests: seq[int]

proc recordingStoryClient(log: ClientLog): VisualReplayClient =
  ## The story's client, with each answer it gives recorded on the way out.
  result = createStoryFrameViewerClient()
  let info = result.getInfoProc
  let byGeid = result.getFrameByGeidProc
  let drawCalls = result.getDrawCallsProc
  result.getInfoProc = proc(): VisualReplayFuture[VisualReplayInfo] =
    inc log.infoRequests
    info()
  result.getFrameByGeidProc = proc(geid: uint64): VisualReplayFuture[VisualReplayFrame] =
    log.geidRequests.add geid
    byGeid(geid)
  result.getDrawCallsProc = proc(frame: int): VisualReplayFuture[seq[VisualReplayDrawCall]] =
    log.drawCallRequests.add frame
    drawCalls(frame)

proc findAllByClass(node: MockNode; cls: string; found: var seq[MockNode]) =
  if node.isNil: return
  if cls in node.attributes.getOrDefault("class", "").split(' '):
    found.add node
  for child in node.children:
    findAllByClass(child, cls, found)

proc findAllByClass(node: MockNode; cls: string): seq[MockNode] =
  findAllByClass(node, cls, result)

proc theOne(node: MockNode; cls: string): MockNode =
  let found = node.findAllByClass(cls)
  doAssert found.len == 1, "expected one ." & cls & ", found " & $found.len
  found[0]

suite "the frame viewer story":

  test "asks the story's client for the frame, its size and its draw calls":
    createRoot proc(disposeRoot: proc()) =
      let log = ClientLog()
      let vm = createFrameViewerVM(recordingStoryClient(log))
      vm.applyFrameViewer()
      check log.infoRequests == 1
      check log.geidRequests == @[StoryFrameGeid]
      check log.drawCallRequests == @[0]
      vm.dispose()
      disposeRoot()

  test "shows the client's answers, loaded":
    # No drain here: the story mounts and paints right after
    # `applyFrameViewer` returns, so the answers must be applied by then.
    createRoot proc(disposeRoot: proc()) =
      let vm = createFrameViewerVM(createStoryFrameViewerClient())
      vm.applyFrameViewer()
      check vm.frameCount.val == 2
      check vm.frameWidth.val == 320
      check vm.frameHeight.val == 180
      check vm.currentGeid.val == some(StoryFrameGeid)
      check vm.currentFrame.val == 0
      check vm.frameImageSrc.val == storyFrameSvg(0)
      check vm.drawCalls.val == storyDrawCalls()
      check not vm.loading.val
      check vm.error.val == ""
      vm.dispose()
      disposeRoot()

  test "the panel renders the loaded frame and its three draw calls":
    createRoot proc(disposeRoot: proc()) =
      let client = createStoryFrameViewerClient()
      let vm = createFrameViewerVM(client)
      vm.setVisualReplayConnection(true, client.playerUrl)
      vm.applyFrameViewer()
      let panel = renderFrameViewerPanel[MockRenderer, MockNode](
        MockRenderer(), vm)
      let image = panel.theOne("frame-viewer-image")
      check image.attributes.getOrDefault("src", "") == storyFrameSvg(0)
      check image.styles.getOrDefault("display", "") == "block"
      check panel.theOne("frame-viewer-loading").styles.getOrDefault(
        "display", "") == "none"
      check panel.theOne("frame-viewer-empty").styles.getOrDefault(
        "display", "") == "none"
      check panel.theOne("frame-viewer-frame-label").textContent ==
        "GEID 120 / 1"
      let calls = panel.findAllByClass("frame-viewer-draw-call")
      check calls.len == 3
      if calls.len == 3:
        check calls[0].theOne("frame-viewer-draw-call-name").textContent ==
          "#0 glClear GEID 120"
        check calls[2].theOne("frame-viewer-draw-call-name").textContent ==
          "#2 glDrawArrays GEID 220"
      check panel.theOne("frame-viewer-connection-status").textContent ==
        "Visual replay connected"
      vm.dispose()
      disposeRoot()

  test "the geid fixture then opens the second frame through the same client":
    createRoot proc(disposeRoot: proc()) =
      let log = ClientLog()
      let vm = createFrameViewerVM(recordingStoryClient(log))
      vm.applyFrameViewer()
      vm.loadFrameForGeid(220'u64)
      drainPlatformCallbacks()
      check log.geidRequests == @[StoryFrameGeid, 220'u64]
      check log.drawCallRequests == @[0, 1]
      check vm.currentGeid.val == some(220'u64)
      check vm.currentFrame.val == 1
      check vm.frameImageSrc.val == storyFrameSvg(1)
      check not vm.loading.val
      vm.dispose()
      disposeRoot()
