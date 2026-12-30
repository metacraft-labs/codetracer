import ../utilities/ct_output
import std/[strutils, options],
  ../../common/[trace_index],
  json_serialization,
  nim_trace_import

# `Trace.lang` crosses the `ct trace-metadata` -> Electron main process hop
# as the enum's NAME, never its ordinal (LRS-4, 2026-09-21).  The rule that
# makes `Json.encode(trace)` below spell the name is `serializesAsTextInJson(Lang)`
# in `src/common/trace_index.nim` (imported here), beside the persisted
# column's own name-only rule; see the comment there for the finding that
# put it in.

# Returns a number of types of info from trace_index in JSON format
proc traceMetadata*(
    # M-REC-2: ``idArg`` is a UUIDv7 recording-id string.  Proc/param
    # names unchanged (M-REC-3 owns the rename).
    idArg: Option[string], pathArg: Option[string],
    programArg: Option[string], recordPidArg: Option[int],
    recent: bool, recentFolders: bool, addRecentFolder: Option[string],
    recentLimit: int, importCt: Option[string], importSource: Option[string],
    test: bool) =
  if importCt.isSome:
    # The desktop's Nim trace route: register the nimsuggest `.ct` in a folder
    # of its own and print its row. A failure exits non-zero with the reason
    # on stderr, which the main process reads as "not imported".
    try:
      let trace = importNimTraceFile(importCt.get,
        importSource.get(""))
      outputLine Json.encode(trace)
    except CatchableError as e:
      stderr.writeLine "ct trace-metadata: could not import " &
        importCt.get & ": " & e.msg
      quit(1)
  elif idArg.isSome:
    let trace = trace_index.find(idArg.get, test)
    outputLine Json.encode(trace)
  elif pathArg.isSome:
    var path = pathArg.get
    if path.len > 2 and path.startsWith('"') and path.endsWith('"'):
      path = path[1..^2]
    let trace = trace_index.findByPath(path, test)
    outputLine Json.encode(trace)
  elif programArg.isSome:
    let trace = trace_index.findByProgramPattern(programArg.get, test)
    outputLine Json.encode(trace)
  elif recordPidArg.isSome:
    let trace = trace_index.findByRecordProcessId(recordPidArg.get, test)
    outputLine Json.encode(trace)
  elif recent:
    let traces = trace_index.findRecentTraces(limit=recentLimit, test)
    outputLine Json.encode(traces)
  elif recentFolders:
    let folders = trace_index.findRecentFolders(limit=recentLimit, test)
    outputLine Json.encode(folders)
  elif addRecentFolder.isSome:
    trace_index.addRecentFolder(addRecentFolder.get, test)
    outputLine "null"
  else:
    outputLine "null"
