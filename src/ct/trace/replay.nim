import ../utilities/ct_output
import std / [options, os, osproc, strutils, strformat ],
  ../utilities/[ env, zip ],
  ../cli/[ interactive_replay ],
  ../trace / storage_and_import,
  ../trace / session_import,
  ../trace / trace_kind,
  ../trace / index_diff_args,
  ../../common/[ types, common_trace_index, lang, paths, config,
                  recording_id ],
  ../codetracerconf,
  shell,
  run


# TODO: re-enable if restoring multitraces:
# proc replayMultitrace*(archivePath: string, indexDiff: bool = false): bool =
#   # TODO: a more unique path? or is this enough
#   let fullArchivePath = expandFilename(expandTilde(archivePath))
#   let outputFolder = getTempDir() / "codetracer" / fullArchivePath.extractFilename.changeFileExt("")
#   unzipIntoFolder(fullArchivePath, outputFolder)

#   var traceDir = ""
#   for kind, file in walkDir(outputFolder, relative=true):
#     if kind == pcDir and file.startsWith("trace-"):
#       traceDir = outputFolder / file
#       # for now we start with supporting only 1 trace
#       # TODO: pass all the traces to the client
#       break

#   if traceDir.len == 0:
#     echo "ERROR: a trace folder not found inside multitrace"
#     quit(1)

#   let trace = importTrace(traceDir, NO_RECORDING_ID, NO_PID, LangUnknown)
#   if trace.isNil:
#     echo fmt"ERROR: couldn't import the trace with name {traceDir.extractFilename} from the multitrace"
#     quit(1)

#   var structuredDiffPath = outputFolder / "diff.json"
#   var diffIndexPath = ""

#   if indexDiff:
#     let backend = if trace.lang.usesMaterializedTraces:
#         dbBackendExe
#       else:
#         let ctConfig = loadConfig(folder=getCurrentDir(), inTest=false)
#         if ctConfig.rrBackend.enabled:
#           ctConfig.rrBackend.path
#         else:
#           echo fmt"ERROR: rr backend not configured, but required for this trace lang: {trace.lang}"
#           quit(1)

#     var eventualDiffIndexPath = outputFolder / "diff_index.json"
#     if not fileExists(eventualDiffIndexPath):
#       let process = startProcess(backend, args = @["index-diff", structuredDiffPath, traceDir, outputFolder], options={poParentStreams})
#       let exitCode = waitForExit(process)

#       if exitCode == 0:
#         # replace with an archive with the indexed data
#         removeFile(archivePath)
#         zipFolder(outputFolder, archivePath)
#         diffIndexPath = eventualDiffIndexPath
#       else:
#         echo "WARN: a problem with indexing diff: no diff index"
#         diffIndexPath = "" # some kind of a problem        # indexDiffJson = ""

#     # if ok: trace patched, diff indexed: archive still accessible
#     # remove only the temp extracted folder: ok here for index-diff; not for `replay` in the next case for now
#     removeDir(outputFolder)
#     return false # this means it shouldn't restart: for now restart maybe supported in dev mode only for replays
#   else:
#     var eventualDiffIndexPath = outputFolder / "diff_index.json"
#     if fileExists(eventualDiffIndexPath):
#       diffIndexPath = eventualDiffIndexPath
#     else:
#       diffIndexPath = ""

#     # trace imported, diff and eventually index copied: archive still accessible
#     # remove only the temp extracted folder?
#     # TODO: stopped removing it (or remove after replay):
#     #   decide what to do for this folder: for now depend on it for index/run:
#     # removeDir(outputFolder)

#     let recordCore = envLoadRecordCore()

#     return runRecordedTrace(trace, test=false, structuredDiffPath=structuredDiffPath, indexDiffPath=diffIndexPath, recordCore=recordCore)

# proc indexDiff*(multitracePath: string) =
#   discard replayMultitrace(multitracePath, indexDiff=true)

proc indexDiff*(tracePath: string) =
  let trace = findTraceForArgs(none(string), none(string), some(tracePath))
  if trace.isNil:
    outputLine fmt"ERROR: can't find a trace with path {tracePath}"
    quit(1)
  var structuredDiffPath = trace.outputFolder / "diff.json"
  let backend = dbBackendExe

  var eventualDiffIndexPath = trace.outputFolder / "diff_index.json"
  if not fileExists(eventualDiffIndexPath):
    # db-backend index-diff writes in the trace the indexed flow. An own
    # recording's folder is passed with links resolved, as the index checked
    # it, so the backend reads the folder that was found own.
    let own = trace.ownRecording
    var folder = trace.outputFolder
    if own:
      try:
        folder = expandFilename(trace.outputFolder)
      except OSError:
        outputLine fmt"ERROR: the recording's folder {trace.outputFolder} is not there"
        quit(1)
    let process = startProcess(
      backend,
      args = indexDiffArgs(structuredDiffPath, folder, own),
      options={poParentStreams, poEchoCmd})
    let exitCode = waitForExit(process)

    if exitCode == 0:
      outputLine "OK"
      quit(0)
    else:
      outputLine "ERROR: backend couldn't index diff: exit code ", exitCode
      quit(exitCode)

  else:
    outputLine "WARN: trace already with indexed diff: not indexing again"
    quit(0)

  # discard runRecordedTrace(trace, test=false, recordCore=recordCore, indexDiff=true)
  # discard replayMultitrace(multitracePath, indexDiff=true)

proc replay*(
  patternArg: Option[string],
  recordingIdArg: Option[string],
  traceFolderArg: Option[string],
  interactive: bool,
  newTracePolicy: string = "",
  inspect: Option[string] = none(string),
  remoteDebuggingPort: Option[string] = none(string),
  remoteDebuggingPipe: bool = false,
) =
  ## Note: This function does not return on POSIX (launchElectron uses execv)
  let recordCore = envLoadRecordCore()
  var trace: Trace

  if interactive:
    trace = interactiveTraceSelectMenu(StartupCommand.replay);
  else:
    if traceFolderArg.isSome:
      let traceFolder = traceFolderArg.get
      let filename = traceFolder.extractFilename
      # TODO: when restoring multitraces:
      # if filename.startsWith("multitrace-") and filename.endsWith(".zip"):
        # return replayMultitrace(traceFolder)

    # not a multitrace:

    # M41 — a multi-recording `session.toml` opens as one session.
    #
    # The user may name it either way round, so both spellings are
    # accepted: `--trace-folder <dir-or-session.toml>` and the bare
    # positional argument. The positional is normally a *program-name
    # pattern*, so the path interpretation is taken only when
    # `findSessionManifest` finds a real manifest on disk — a pattern
    # that merely looks path-shaped keeps its existing meaning.
    let sessionManifest = block:
      var found = ""
      if traceFolderArg.isSome:
        found = findSessionManifest(traceFolderArg.get)
      if found.len == 0 and patternArg.isSome:
        found = findSessionManifest(patternArg.get)
      found

    if sessionManifest.len > 0:
      try:
        trace = importSessionManifest(sessionManifest)
      except CatchableError as e:
        outputLine "error: ", e.msg
        quit(1)
    else:
      trace = findTraceForArgs(patternArg, recordingIdArg, traceFolderArg)

    if trace.isNil and traceFolderArg.isSome:
      let traceFolder = traceFolderArg.get()
      # MCR + materialized CTFS share the `.ct` container; native MCR replays
      # go through the worker (ct-native-replay), materialized `.ct`
      # containers are loaded by db-backend directly, and the `mcr` marker is
      # what tells them apart.  These rules used to be written out here; they
      # now live in `trace/trace_kind.nim` because `ct review collect` has to
      # apply the same ones to decide which DeepReview collector can read a
      # recording (RV-3), and two copies of "what is this folder?" is how the
      # copies in this file and in `import_command.nim` came to disagree.
      # `traceKindString` keeps this call site's long-standing default for a
      # folder it cannot identify: "rr", whose metadata comes from meta.dat.
      let traceKind = traceKindString(detectTraceKind(traceFolder))
      trace = importTrace(
        traceFolder,
        NO_RECORDING_ID,
        NO_PID,
        LangUnknown,
        traceKind = traceKind)
    if trace.isNil and recordingIdArg.isSome:
      # M-REC-10: cross-machine portability fallback.  ``ct replay
      # <recording_id>`` is the canonical "I scp'd a folder here, now
      # open it" command shape.  If the DB row is missing (i.e. host B
      # has no row for the recording yet) but the folder exists on disk
      # at ``<codetracerTraceDir>/<recording_id>/`` with a ``.ct``
      # container, auto-import it.  The id stored in the folder's
      # ``meta.dat`` is preserved end-to-end by ``importTrace`` (see
      # storage_and_import.nim), so the post-import DB row carries the
      # same id the user typed — no remap step required.
      let arg = recordingIdArg.get().strip
      if recording_id.isCanonicalUuidV7(arg):
        let candidateFolder = recordingFolder(codetracerTraceDir, arg)
        if dirExists(candidateFolder) and
            fileExists(candidateFolder / "trace.ct"):
          try:
            trace = importTrace(
              candidateFolder,
              NO_RECORDING_ID,
              NO_PID,
              LangUnknown,
              traceKind = "db")
          except CatchableError as e:
            outputLine fmt"error: failed to auto-import recording from " &
                 candidateFolder & ": " & e.msg
            quit(1)
      if trace.isNil:
        outputLine fmt"error: no recording matches id '{arg}'"
        quit(1)
    if trace.isNil:
      outputLine "ERROR: can't find or import trace"
      quit(1)
  runRecordedTrace(trace, test=false, recordCore=recordCore,
                   newTracePolicy=newTracePolicy,
                   inspect=inspect,
                   remoteDebuggingPort=remoteDebuggingPort,
                   remoteDebuggingPipe=remoteDebuggingPipe)
