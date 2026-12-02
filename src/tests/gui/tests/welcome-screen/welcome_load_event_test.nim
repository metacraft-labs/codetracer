## welcome_load_event_test.nim
##
## Tests for ``WelcomeScreenVM.applyLoadEvent``: the single entry point a host
## calls when something happens to a trace or folder load started from the
## welcome screen. A load is fired over IPC and its outcome only comes back as
## pushes, so the host turns each push (or user action) into one event:
## started, refused or ended. The ViewModel owns the loading overlay
## (``loading`` / ``loadingRecordingId``) and the refused-load message, and
## decides whether a refusal concerns the welcome surface at all.
##
## The ViewModel runs on its own here, with no host.
##
## Compile and run:
##   nim c -r src/tests/gui/tests/welcome-screen/welcome_load_event_test.nim

import std/unittest
import vm_test_helpers
import isonim/core/[signals, computation, owner]
import backend/mock_backend
import store/replay_data_store
import viewmodels/welcome_screen_vm

proc makeVM(): WelcomeScreenVM =
  let mock = newMockBackendService(autoRespond = true)
  createWelcomeScreenVM(createReplayDataStore(mock.toBackendService()))

const
  RecA = "01949fcc-7d92-7e9c-aaaa-0000000000a1"
  RecB = "01949fcc-7d92-7e9c-aaaa-0000000000b2"
  Busy = "Another trace or session is loading. Wait and retry."

suite "WelcomeScreenVM applyLoadEvent: started and ended":

  test "started shows the overlay for that recording and clears feedback":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.setLoadError("an earlier refusal")
      check vm.applyLoadEvent(loadStarted(RecA))
      check vm.loading.val
      check vm.loadingRecordingId.val == RecA
      check vm.loadError.val == ""
      dispose()

  test "started without a recording (folder, shell) shows the overlay only":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      check vm.applyLoadEvent(loadStarted())
      check vm.loading.val
      check vm.loadingRecordingId.val == NO_LOADING_RECORDING
      dispose()

  test "started then ended clears the overlay and the recording":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      discard vm.applyLoadEvent(loadStarted(RecA))
      check vm.applyLoadEvent(loadEnded())
      check not vm.loading.val
      check vm.loadingRecordingId.val == NO_LOADING_RECORDING
      dispose()

  test "a second start replaces the recording being loaded":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      discard vm.applyLoadEvent(loadStarted(RecA))
      discard vm.applyLoadEvent(loadStarted(RecB))
      check vm.loading.val
      check vm.loadingRecordingId.val == RecB
      dispose()

  test "ended without a start is harmless and keeps feedback":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      vm.setLoadError(Busy)
      check vm.applyLoadEvent(loadEnded())
      check not vm.loading.val
      check vm.loadingRecordingId.val == NO_LOADING_RECORDING
      check vm.loadError.val == Busy
      dispose()

suite "WelcomeScreenVM applyLoadEvent: refused":

  test "refused with preserveLoading keeps the active load and explains":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      discard vm.applyLoadEvent(loadStarted(RecA))
      check vm.applyLoadEvent(loadRefused(Busy, preserveLoading = true,
                                          surfaceShown = true))
      check vm.loading.val
      check vm.loadingRecordingId.val == RecA
      check vm.loadError.val == Busy
      dispose()

  test "refused without preserveLoading ends the load and explains":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      discard vm.applyLoadEvent(loadStarted(RecA))
      check vm.applyLoadEvent(loadRefused("trace not found",
                                          preserveLoading = false,
                                          surfaceShown = true))
      check not vm.loading.val
      check vm.loadingRecordingId.val == NO_LOADING_RECORDING
      check vm.loadError.val == "trace not found"
      dispose()

  test "a loading overlay counts as shown even when no welcome view is":
    # A replay tab can show the overlay alone (the host pushed a load into
    # it); a refusal there must still clear it and explain.
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      discard vm.applyLoadEvent(loadStarted(RecA))
      check vm.applyLoadEvent(loadRefused("refused", preserveLoading = false,
                                          surfaceShown = false))
      check not vm.loading.val
      check vm.loadError.val == "refused"
      dispose()

  test "refused on a shown welcome view with no load sets the message":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      check vm.applyLoadEvent(loadRefused("refused", preserveLoading = false,
                                          surfaceShown = true))
      check not vm.loading.val
      check vm.loadError.val == "refused"
      dispose()

  test "refused while nothing of the welcome surface is shown is ignored":
    # A hidden welcome component behind a replay must not be redrawn over
    # it: the refusal does not apply, and the host is told so.
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      check not vm.applyLoadEvent(loadRefused("refused",
                                              preserveLoading = false,
                                              surfaceShown = false))
      check not vm.loading.val
      check vm.loadError.val == ""
      dispose()

  test "a retry after a refusal clears the message":
    createRoot proc(dispose: proc()) =
      let vm = makeVM()
      discard vm.applyLoadEvent(loadStarted(RecA))
      discard vm.applyLoadEvent(loadRefused(Busy, preserveLoading = false,
                                            surfaceShown = true))
      discard vm.applyLoadEvent(loadStarted(RecB))
      check vm.loading.val
      check vm.loadingRecordingId.val == RecB
      check vm.loadError.val == ""
      dispose()
