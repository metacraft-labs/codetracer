## Which incremental-testing backend `detectBackend` selects for a recorded
## trace directory.
##
## The backend decides how a recording is read and which family of shallow
## hashes its dependencies are compared by: source text for the interpreted
## backends (`tbSourceInterpreted`, `tbSourceCtfs`), compiled instruction bytes
## for the native one (`tbNativeDwarf`). A wrong answer crashes nothing; it
## compares hashes computed by the wrong rule, which can make an edited test
## look unchanged (a false skip) or an unchanged one look edited (a needless
## re-run). This suite pins the documented decision on real directories built
## on disk:
##
##   * an explicit `recorder_backend` field in `trace_metadata.json` or
##     `trace_db_metadata.json` wins over the directory's shape, and is matched
##     regardless of letter case and surrounding whitespace;
##   * a `recorder_backend` that names no known recorder, or is not a string,
##     is an error even when the shape alone would select a backend: the
##     recorder meant to be explicit, and guessing from the shape could pick the
##     wrong hash family;
##   * without that field the shape decides: a `*.ct` container, an `rr/`
##     capture or a `trace_db_metadata.json` sidecar means native, and an empty,
##     unrecognised or missing directory is an error, which the engine turns
##     into a re-run;
##   * a `trace.json` test-oracle stream is refused unless a `.ct` container
##     sits beside it.
##
## File and directory names are spelled out literally rather than taken from
## the module's constants: they are the names recorders write, so changing what
## the detector looks for must fail here.

import std/[unittest, os, strutils, json, tempfiles]
import results

import backends
import ../../ct/trace/trace_kind  # TestOracleOutputError

type
  NativeShape = enum
    ## The structural signals that, on their own, mark a trace directory as
    ## native.
    nsCtfsContainer = "a .ct container"
    nsRrCapture = "an rr/ capture"
    nsDbSidecar = "a trace_db_metadata.json sidecar"

const
  # Every `recorder_backend` spelling the detector documents, and the backend
  # it selects.
  DocumentedRecorders = [
    ("rr", tbNativeDwarf),
    ("mcr", tbNativeDwarf),
    ("ttd", tbNativeDwarf),
    ("native-instrumented", tbNativeDwarf),
    ("interpreter", tbSourceInterpreted),
    ("ctfs-interpreted", tbSourceCtfs),
    ("nim-instrumented", tbNimInstrumented)]

  # The documented spellings that select a backend other than the native one,
  # so that finding them beside a native shape shows the field outranking the
  # shape.
  NonNativeRecorders = [
    ("interpreter", tbSourceInterpreted),
    ("ctfs-interpreted", tbSourceCtfs),
    ("nim-instrumented", tbNimInstrumented)]

  # Spellings that name no known recorder: a typo, a newer recorder's name, and
  # empty or blank text.
  UnknownRecorders = ["interpretor", "rr-v2", "", "   "]

  # `recorder_backend` fields that are present but are not a string.
  NonStringFields = [
    """{"recorder_backend": 7}""",
    """{"recorder_backend": true}""",
    """{"recorder_backend": null}""",
    """{"recorder_backend": ["interpreter"]}""",
    """{"recorder_backend": {"name": "rr"}}"""]

  # Metadata with no usable `recorder_backend`: ordinary recorder metadata, and
  # a sidecar that is not JSON at all.
  FieldlessMetadata = [
    """{"program": "main.py", "args": [], "workdir": "/"}""",
    "{ this is not JSON"]

let scratchRoot = createTempDir("ct-backend-detection-", "")
var traceDirCount = 0

proc freshTraceDir(): string =
  ## A new, empty directory under this run's scratch root.
  inc traceDirCount
  result = scratchRoot / ("trace-" & $traceDirCount)
  createDir(result)

proc addNativeShape(dir: string; shape: NativeShape) =
  ## Give `dir` one structural native signal. The `.ct` file holds arbitrary
  ## bytes: the detector goes by its name alone.
  case shape
  of nsCtfsContainer:
    writeFile(dir / "recording.ct", "arbitrary bytes, not a CTFS container")
  of nsRrCapture:
    createDir(dir / "rr")
  of nsDbSidecar:
    writeFile(dir / "trace_db_metadata.json", """{"format": "ctfs"}""")

proc writeSidecar(dir, sidecar, content: string) =
  ## Write the metadata sidecar `sidecar` with exactly `content`.
  writeFile(dir / sidecar, content)

proc writeRecorderBackend(dir, sidecar, recorder: string) =
  ## Write the metadata sidecar `sidecar` with `recorder` as its string
  ## `recorder_backend` field.
  writeSidecar(dir, sidecar, $(%*{"recorder_backend": recorder}))

proc detectsAs(dir: string; expected: TraceBackend; what: string): bool =
  ## True when `detectBackend` selects `expected` for `dir`. Any other outcome
  ## is recorded as a checkpoint naming `what` was tested and what came back.
  let res = detectBackend(dir)
  result = res.isOk and res.value == expected
  if not result:
    checkpoint(what & ": expected " & $expected & ", detectBackend returned " &
      $res)

proc detectsNothing(dir: string; what: string): bool =
  ## True when `detectBackend` selects no backend for `dir`. A selected backend
  ## is recorded as a checkpoint naming `what` was tested.
  let res = detectBackend(dir)
  result = res.isErr
  if not result:
    checkpoint(what & ": expected no backend, detectBackend returned " & $res)

suite "detectBackend: an explicit recorder_backend field":

  test "each documented recorder selects its backend from either metadata sidecar":
    for sidecar in ["trace_metadata.json", "trace_db_metadata.json"]:
      for (recorder, expected) in DocumentedRecorders:
        let dir = freshTraceDir()
        writeRecorderBackend(dir, sidecar, recorder)
        check detectsAs(dir, expected, recorder & " in " & sidecar)

  test "the field outranks a native shape, as in an interpreted recorder's .ct bundle":
    for shape in NativeShape:
      for (recorder, expected) in NonNativeRecorders:
        let dir = freshTraceDir()
        addNativeShape(dir, shape)
        writeRecorderBackend(dir, "trace_metadata.json", recorder)
        check detectsAs(dir, expected, recorder & " beside " & $shape)

  test "letter case and surrounding whitespace in the field are ignored":
    for (recorder, expected) in [(" Interpreter ", tbSourceInterpreted),
                                 ("INTERPRETER", tbSourceInterpreted),
                                 ("CTFS-Interpreted", tbSourceCtfs),
                                 ("\tctfs-interpreted\n", tbSourceCtfs),
                                 (" RR", tbNativeDwarf),
                                 ("Mcr ", tbNativeDwarf),
                                 ("Native-Instrumented", tbNativeDwarf),
                                 ("NIM-INSTRUMENTED\r\n", tbNimInstrumented)]:
      let dir = freshTraceDir()
      writeRecorderBackend(dir, "trace_metadata.json", recorder)
      check detectsAs(dir, expected, "recorder_backend " & recorder.escape)

  test "trace_db_metadata.json's field counts when trace_metadata.json has none":
    let dir = freshTraceDir()
    writeSidecar(dir, "trace_metadata.json", FieldlessMetadata[0])
    writeRecorderBackend(dir, "trace_db_metadata.json", "interpreter")
    check detectsAs(dir, tbSourceInterpreted,
      "interpreter in trace_db_metadata.json, no field in trace_metadata.json")

suite "detectBackend: an unusable recorder_backend fails safe":

  test "an unknown recorder is an error even where the shape alone selects native":
    for recorder in UnknownRecorders:
      for shape in NativeShape:
        let dir = freshTraceDir()
        addNativeShape(dir, shape)
        writeRecorderBackend(dir, "trace_metadata.json", recorder)
        check detectsNothing(dir,
          "recorder_backend " & recorder.escape & " beside " & $shape)
      # trace_db_metadata.json is a native signal itself, and can carry the
      # unknown recorder.
      let dbOnly = freshTraceDir()
      writeRecorderBackend(dbOnly, "trace_db_metadata.json", recorder)
      check detectsNothing(dbOnly,
        "recorder_backend " & recorder.escape & " in trace_db_metadata.json")

  test "a non-string field is an error even where the shape alone selects native":
    for field in NonStringFields:
      for shape in NativeShape:
        let dir = freshTraceDir()
        addNativeShape(dir, shape)
        writeSidecar(dir, "trace_metadata.json", field)
        check detectsNothing(dir, field & " beside " & $shape)

suite "detectBackend: the shape decides when no recorder_backend is given":

  test "each native signal on its own selects the native backend":
    for shape in NativeShape:
      let dir = freshTraceDir()
      addNativeShape(dir, shape)
      check detectsAs(dir, tbNativeDwarf, $shape & " alone")

  test "metadata without a usable field leaves the decision to the shape":
    for content in FieldlessMetadata:
      for shape in NativeShape:
        let dir = freshTraceDir()
        addNativeShape(dir, shape)
        writeSidecar(dir, "trace_metadata.json", content)
        check detectsAs(dir, tbNativeDwarf, content & " beside " & $shape)
      let metadataOnly = freshTraceDir()
      writeSidecar(metadataOnly, "trace_metadata.json", content)
      check detectsNothing(metadataOnly, content & " alone")

  test "an empty, an unrecognised or a missing directory selects nothing":
    check detectsNothing(freshTraceDir(), "an empty directory")
    let unrelated = freshTraceDir()
    writeFile(unrelated / "main.py", "print('hello')\n")
    writeFile(unrelated / "notes.txt", "not a recording\n")
    createDir(unrelated / "src")
    check detectsNothing(unrelated, "a directory of unrelated files")
    let missing = scratchRoot / "no-such-trace"
    check not dirExists(missing)
    check detectsNothing(missing, "a missing directory")

suite "detectBackend: test-oracle output":

  test "a trace.json is refused unless a .ct container sits beside it":
    # With no container the stream is refused before the shape is looked at,
    # although the rr/ capture beside it would otherwise select native.
    let oracleOnly = freshTraceDir()
    writeFile(oracleOnly / "trace.json", "[]")
    addNativeShape(oracleOnly, nsRrCapture)
    let refused = detectBackend(oracleOnly)
    check refused.isErr
    if refused.isErr:
      check TestOracleOutputError in refused.error
    # Beside a container the directory is a recording and is read as one.
    let bundle = freshTraceDir()
    writeFile(bundle / "trace.json", "[]")
    addNativeShape(bundle, nsCtfsContainer)
    check detectsAs(bundle, tbNativeDwarf, "trace.json beside a .ct container")
    writeRecorderBackend(bundle, "trace_metadata.json", "interpreter")
    check detectsAs(bundle, tbSourceInterpreted,
      "trace.json beside a .ct container and interpreter metadata")

removeDir(scratchRoot)
