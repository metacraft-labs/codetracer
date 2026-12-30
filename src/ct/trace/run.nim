import std/[os, osproc, strformat, sequtils, options],
  ../../common/[ paths, lang, types, trace_index ],
  ../launch/electron,
  ../utilities/[ env, language_detection ],
  ../cli/[logging, build],
  ../globals,
  record, record_assessment, record_lang_forwarding, recorder_dispatch

# run a recorded trace based on args, a saving project for it in the process
# Note: This function does not return on POSIX (launchElectron uses execv)
proc runRecordedTrace*(
  trace: Trace,
  test: bool,
  # TODO: we use those if we restore multitraces
  structuredDiffPath: string = "",
  indexDiffPath: string = "",
  recordCore: bool = false,
  newTracePolicy: string = "",
  inspect: Option[string] = none(string),
  remoteDebuggingPort: Option[string] = none(string),
  remoteDebuggingPipe: bool = false,
) =
  var args = if test: @[$trace.recordingId, "--test"] else: @[$trace.recordingId]
  let traceStructuredDiffPath = trace.outputFolder / "diff.json"
  let traceIndexDiffPath = trace.outputFolder / "diff_index.json"
  if existsFile(traceStructuredDiffPath):
    args.add("--diff")
    args.add(traceStructuredDiffPath)
    if existsFile(traceIndexDiffPath):
      args.add("--diff-index")
      args.add(traceIndexDiffPath)
  launchElectron(args, trace, ElectronLaunchMode.Default, recordCore, test,
                 inspect = inspect,
                 remoteDebuggingPort = remoteDebuggingPort,
                 remoteDebuggingPipe = remoteDebuggingPipe,
                 newTracePolicy = newTracePolicy)


proc runWithRestart(
  test: bool,
  recordCore: bool = false,
  lang: Lang = LangUnknown,
  recordArgs: seq[string] = @[],
  newTracePolicy: string = "",
  uiSelection: string = ""
) =
  var afterRestart = false

  while true:
    var recordedTrace: Trace = nil

    if lang == LangUnknown:
      errorMessage fmt"error: lang unknown: probably an unsupported type of project/extension, or folder/path doesn't exist?"
      quit(1)
    else:
      # The `record` call below takes the recorder's argv spelling, not a
      # language: for a wasm target it is literally "wasm".  This used to be
      # `lang notin {LangRustWasm, LangCppWasm}` -- the ISA read off a `Lang`
      # member.  LRS-5's second deletion round deleted both members, so the
      # ISA is asked of the assessment, which is the same `assessedSelector`
      # the route decision below already uses.
      let selector = assessedSelector(recordArgs[0], lang)
      let extension = runRecordLangArg(selector.targetIsa, lang)

      var outputFolder = ""
      var nimcachePath = ""

      # For Nim, pre-create the trace folder so the generated C lands inside it
      # (`<trace>/nimcache`, RR-Trace-Folders.md "nimcache/ Directory").  A
      # `.nim` takes the dispatch route below, where `recordNim`
      # (src/ct/db_backend_record.nim) compiles into `<outputFolder>/nimcache`
      # itself; `nimcachePath` only reaches the `build` of the non-dispatch
      # route.
      # M-REC-7: folder name is the bare ``recording_id`` (UUIDv7) — see paths.recordingFolder.
      if lang == LangNim:
        let traceID = trace_index.newID(test=false)
        outputFolder = recordingFolder(codetracerShareFolder, traceID)
        createDir(outputFolder)
        nimcachePath = outputFolder / "nimcache"

      # Same route question `ct record` asks (src/ct/trace/record.nim): a
      # target the dispatch table describes is handed over as-is; the native
      # family is built first.  Asked of the ASSESSMENT rather than of
      # `usesMaterializedTraces(lang)`, which is a replay-side summary.
      let viaDispatchTable = recorderToolFor(selector).isDeclared
      let program = if viaDispatchTable:
          recordArgs[0]
        else:
          let binary = build(recordArgs[0], "", nimcachePath,
                             kindKnown = lang != LangUnknown)
          binary

      recordedTrace = record(lang=extension,
                             outputFolder=outputFolder,
                             exportFile="",
                             stylusTrace="",
                             address="",
                             socketPath="",
                             # NTR-2 / Q6: `ct run` inherits `ct record`'s
                             # refusal automatically, because it goes through
                             # the same `record()` and therefore the same
                             # `nativeRecordingBackendForHost`.  What it CANNOT
                             # do is ask for a backend: `ct run` declares no
                             # `--backend` option (codetracerconf.nim's `run`
                             # case is `restOfArgs` only), so the value here is
                             # hardcoded empty and the default applies.  That
                             # gap is real and is recorded rather than papered
                             # over — run.md's identical-semantics rule is
                             # satisfied for the REFUSAL and not yet for the
                             # SELECTION.
                             recordBackend="",
                             withDiff="",
                             storeTraceFolderForPid = -1,
                             upload=false,
                             useInterpose=false,
                             program=program,
                             args=recordArgs[1..^1])
    if not recordedTrace.isNil:
      # Always spawn a subprocess for replay so the restart loop can work.
      # (runRecordedTrace uses execv which never returns)
      var replayArgs = @["replay", fmt"--id={recordedTrace.recordingId}"]
      # PLAT-1 (`codetracer-specs/CLI/ct/ui-selection.md` §6): `ct run` accepts
      # `--ui`, and this spawn is the point at which it means something --
      # `ct run` has no session to present until the recording exists, so the
      # prologue in `codetracer.nim` resolves the value and this is where it is
      # acted on.  Restated EXPLICITLY on the child's command line rather than
      # left to the environment: the child would otherwise re-resolve through
      # `CODETRACER_UI` and the configuration, and a `run` whose front-end
      # depended on the child's re-reading of a file is one that can disagree
      # with the parent that recorded for it.
      if uiSelection.len > 0:
        replayArgs.add(fmt"--ui={uiSelection}")
      if newTracePolicy == "tab":
        replayArgs.add("--new-tab")
      elif newTracePolicy == "window":
        replayArgs.add("--new-window")
      let process = startProcess(codetracerExe, args = replayArgs, options = {poParentStreams})
      let shouldRestart = waitForExit(process) == RESTART_EXIT_CODE

      if not shouldRestart:
        break
      else:
        afterRestart = true

    else:
      break

proc run*(programArg: string, args: seq[string],
          newTracePolicy: string = "",
          uiSelection: string = "") =
  # run <program> <args>
  # optionally if env variable CODETRACER_RECORD_CORE=true
  # try to record core (dispatcher run) with codetracer

  let recordCore = envLoadRecordCore()
  var traceID = -1
  var program = programArg
  var dbBasedSupport = false

  let lang = detectLang(program, LangUnknown)
  let recordArgs = @[programArg].concat(args)

  runWithRestart(
    test=false,
    recordCore=recordCore,
    lang=lang,
    newTracePolicy=newTracePolicy,
    recordArgs=recordArgs,
    uiSelection=uiSelection
  )
