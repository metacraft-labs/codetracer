## Where source text came from decides whether a source pane may call it
## verified (`sdk/source_provider.nim`).
##
## A source pane that shows the wrong build looks right: the line numbers line
## up and the execution pointer sits on a statement. So every answer a source
## provider gives says where its bytes came from, and only the recording's own
## copy is "available" (verified). Text read off a machine's working tree, or
## from an engine that does not say where it got it, is still shown, but as
## UNVERIFIED, under the pane's "No verified source" row. And a provider told
## not to read the working tree refuses instead.
##
## Each case guards a behaviour that a mutation of the module once got past
## the suites written for it:
##
##   * an engine answer that names no origin (an engine older than the origin
##     field) is unverified, not verified;
##   * unverified text is still text: the pane adopts it, under the
##     unverified row, rather than dropping it as if nothing had arrived;
##   * a trace provider built with `allowWorkingTree = false` refuses a
##     recorded path the trace did not bundle, even when that path is readable
##     on this machine;
##   * a trace provider that may read the working tree serves that read as
##     unverified, never as the recording's copy;
##   * a stop whose location names a source digest is still served the
##     recording's own copy, which carries no digest to contradict it: the
##     digest is compared only when both sides have one.
##
## Each refusal or downgrade has a control beside it: the same provider serves
## the recording's own copy as verified.
##
## THE TWO HALVES RUN ON DIFFERENT BACKENDS. The engine-backed provider
## (`newDapSourceProvider`) runs everywhere, over `MockBackendService` standing
## in for the replay engine's `source` answers. The trace-folder provider
## (`newCtfsSourceProvider`) reads files, so it and its cases exist only off
## the JavaScript target (`when not defined(js)`, as in the module itself);
## there each case writes every file it reads under a fresh temporary
## directory.
##
## Compile and run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_source_provider_provenance.nim
##   nim js -d:nodejs -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_source_provider_provenance.nim

import std/[json, unittest]
when not defined(js):
  import std/os

import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ../../backend/[backend_service, mock_backend]
import ../../store/[replay_data_store, degraded_state]
import ../../viewmodels/[editor_vm, source_vm]
import ../../sdk/source_provider

const
  RecordedPath = "/opt/ct-provenance/recorded/total.src"
    ## Absolute, and not a path that exists on any host running this suite:
    ## the trace provider must find it in the trace's payload.
  RecordedText = "def total(values):\n    return sum(values)\n"
    ## The recording's own copy.
  RecordedLines = @["def total(values):", "    return sum(values)"]

type Panes = object
  ## A store, the editor and the source pane that renders what a provider
  ## answered.
  store: ReplayDataStore
  editor: EditorVM
  vm: SourceVM

proc newPanes(backend: BackendService; path: string): Panes =
  ## The panes, stopped at line 1 of `path`.
  let store = createReplayDataStore(backend)
  store.updateDebuggerPosition(rrTicks = 0, file = path, line = 1)
  let editor = createEditorVM(store)
  Panes(store: store, editor: editor, vm: createSourceVM(store, editor))

proc dispose(p: Panes) =
  p.vm.dispose()
  p.editor.dispose()

proc lineText(p: Panes; line: int): string =
  ## The text the pane holds for `line`; "<not held>" when it holds none.
  let read = p.vm.lineAt(line)
  if read.kind == srkHeld: read.text else: "<not held>"

proc fetchFrom(provider: SourceProvider; path: string;
               digest = ""): SourceFetch =
  ## Lines 1..10 of generation 0 of `path`, through `provider`. A sentinel
  ## stands in until the answer arrives, because the zero `SourceFetch` reads
  ## as an available empty file.
  var captured = SourceFetch(status: sfsProviderUnavailable,
                             detail: "no answer arrived")
  provider.fetch(
    SourceLineRequest(path: path, sourceDigest: digest,
                      firstLine: 1, lastLine: 10),
    proc(fetch: SourceFetch) = captured = fetch)
  drainSourceCallbacks()
  captured

proc engineSourceAnswer(origin: string): JsonNode =
  ## A whole DAP `source` response carrying `RecordedText`, naming `origin`
  ## (`sourceOrigin`) as where the engine got the bytes; "" names none, as an
  ## engine older than that field answers.
  result = %*{"success": true, "body": {"content": RecordedText}}
  if origin.len > 0:
    result["body"]["sourceOrigin"] = %origin

proc engineFetch(mock: MockBackendService; origin: string): SourceFetch =
  ## One fetch through the engine-backed provider, answered by the mock.
  mock.expect("source", engineSourceAnswer(origin))
  newDapSourceProvider(mock.toBackendService()).fetchFrom(RecordedPath)

# ---------------------------------------------------------------------------
# The engine-backed provider: every backend
# ---------------------------------------------------------------------------

suite "an engine's source answer is verified only when it names the recording":

  test "the recording's own copy, named as such, is verified":
    # The control for the two cases below.
    let mock = newMockBackendService(autoRespond = true)
    let panes = newPanes(mock.toBackendService(), RecordedPath)
    defer: panes.dispose()
    let fetch = mock.engineFetch("payload")
    check fetch.status == sfsAvailable
    check fetch.origin == soTracePayload
    check fetch.lines == RecordedLines
    check panes.store.applySourceFetch(panes.vm, fetch)
    check panes.lineText(2) == "    return sum(values)"
    check panes.store.degraded.sourceAvailability.val == savVerified
    check panes.editor.degradedState.val == pdNone

  test "an answer that names no origin is unverified text":
    # Text this client cannot tie to the recording is not text it may
    # certify, whatever the engine's age.
    let mock = newMockBackendService(autoRespond = true)
    let fetch = mock.engineFetch("")
    check fetch.status == sfsUnverified
    check fetch.origin == soBackend
    check fetch.hasText
    check fetch.lines == RecordedLines
    check sourceAvailabilityFor(fetch.status) == savUnverified

  test "the replay host's working tree is shown, under the unverified row":
    # Unverified text is still text: the pane shows it AND says it is not
    # verified, rather than dropping it as if nothing had arrived.
    let mock = newMockBackendService(autoRespond = true)
    let panes = newPanes(mock.toBackendService(), RecordedPath)
    defer: panes.dispose()
    let fetch = mock.engineFetch("working-tree")
    check fetch.status == sfsUnverified
    check fetch.origin == soWorkingTree
    check fetch.hasText
    check panes.store.applySourceFetch(panes.vm, fetch)
    check panes.vm.holdsCurrentRevision
    check panes.lineText(2) == "    return sum(values)"
    check panes.store.degraded.sourceAvailability.val == savUnverified
    check panes.editor.degradedState.val == pdNoVerifiedSource

# ---------------------------------------------------------------------------
# The trace-folder provider: off the JavaScript target only (it reads files)
# ---------------------------------------------------------------------------

when not defined(js):
  const
    WorkingTreeText = "def total(values):\n    # edited after recording\n" &
                      "    return 0\n"
      ## A different build of the same function, on this machine.

  type TraceFolder = object
    root: string
    traceDir: string
      ## Bundles `RecordedPath`, and nothing else, in its `files/` payload.
    unbundled: string
      ## A file on this machine, at a recorded path the trace bundled no
      ## payload for.

  proc newTraceFolder(): TraceFolder =
    let root = getTempDir() / "ct-source-provenance-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root)
    let traceDir = root / "trace"
    let payload = traceDir / "files" / RecordedPath[1 .. ^1]
    createDir(payload.parentDir)
    writeFile(payload, RecordedText)
    let unbundled = root / "checkout" / "unbundled.src"
    createDir(unbundled.parentDir)
    writeFile(unbundled, WorkingTreeText)
    TraceFolder(root: root, traceDir: traceDir, unbundled: unbundled)

  proc remove(t: TraceFolder) =
    removeDir(t.root)

  proc newLocalPanes(path: string): Panes =
    ## The panes over a transport nothing is sent through: the trace
    ## provider reads the folder itself.
    newPanes(newMockBackendService(autoRespond = true).toBackendService(),
             path)

  suite "a trace folder's provider reads this machine only when allowed":

    test "without the working tree, an unbundled path is refused although it is readable":
      let trace = newTraceFolder()
      defer: trace.remove()
      # The refusal is not free: the file IS readable here.
      check fileExists(trace.unbundled)
      let provider = newCtfsSourceProvider(trace.traceDir,
                                           allowWorkingTree = false)
      let fetch = provider.fetchFrom(trace.unbundled)
      check fetch.status == sfsPathUnavailable
      check fetch.origin == soNone
      check not fetch.hasText
      check fetch.lines.len == 0
      # The control: the same provider serves the recording's own copy.
      let own = provider.fetchFrom(RecordedPath)
      check own.status == sfsAvailable
      check own.origin == soTracePayload

    test "with the working tree, its read is shown under the unverified row":
      let trace = newTraceFolder()
      defer: trace.remove()
      let panes = newLocalPanes(trace.unbundled)
      defer: panes.dispose()
      let provider = newCtfsSourceProvider(trace.traceDir)  # may read it
      let fetch = provider.fetchFrom(trace.unbundled)
      check fetch.status == sfsUnverified
      check fetch.origin == soWorkingTree
      check fetch.lines == @["def total(values):", "    # edited after recording",
                             "    return 0"]
      check panes.store.applySourceFetch(panes.vm, fetch)
      check panes.lineText(3) == "    return 0"
      check panes.store.degraded.sourceAvailability.val == savUnverified
      check panes.editor.degradedState.val == pdNoVerifiedSource

    test "a stop naming a source digest is served the recording's own copy":
      # The payload carries no digest, so there is nothing for the request's
      # to contradict: no recorder emits one yet, and refusing here would
      # refuse every stop of a recording that started to.
      let trace = newTraceFolder()
      defer: trace.remove()
      let panes = newLocalPanes(RecordedPath)
      defer: panes.dispose()
      panes.store.updateDebuggerPosition(rrTicks = 1, file = RecordedPath,
                                         line = 1,
                                         sourceDigest = "sha256:recorded")
      let provider = newCtfsSourceProvider(trace.traceDir,
                                           allowWorkingTree = false)
      let fetch = provider.fetchFrom(RecordedPath, digest = "sha256:recorded")
      check fetch.status == sfsAvailable
      check fetch.origin == soTracePayload
      check fetch.lines == RecordedLines
      check fetch.revision.sourceDigest == "sha256:recorded"
      check panes.store.applySourceFetch(panes.vm, fetch)
      check panes.lineText(1) == "def total(values):"
      check panes.store.degraded.sourceAvailability.val == savVerified
