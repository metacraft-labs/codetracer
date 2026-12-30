## Subprocess helper for ``cross_machine_replay_test.nim`` (M-REC-10).
##
## Each scenario runs in its own subprocess with ``XDG_DATA_HOME`` (and
## friends) pre-pointed at a tmpdir so the helper can play the role of a
## fresh host with its own ``trace_index.db`` and its own
## ``<codetracerTraceDir>/`` recording-folder tree.  The outer test
## orchestrates two such subprocesses (host A and host B) and verifies
## that a recording moved between them via the filesystem is loadable on
## host B without a DB-surgery / remap step.
##
## The contract under test is the parent spec's primary goal: recordings
## are portable across machines because the ``recording_id`` is minted
## by the recorder, embedded in ``meta.dat`` (M-REC-1), used as the
## folder name (M-REC-7), and preserved when imported on the other host
## (M-REC-10).  ``ct replay <recording_id>`` resolves the same id
## byte-for-byte on host A and host B.
##
## Scenarios:
##   record-host-a
##     Mint a recording_id, build a real meta.dat-bearing CTFS
##     ``trace.ct`` at ``<codetracerTraceDir>/<recording_id>/trace.ct``,
##     drop the matching DB row via ``trace_index.recordTrace``, and
##     print the recording_id (+ output folder, program, meta.dat id) to
##     stdout in a stable ``key=value`` shape that the parent process
##     parses.
##
##   replay-host-b <recording_id>
##     Simulate ``ct replay <recording_id>`` on a fresh host whose
##     ``trace_index.db`` was just initialised (no row for the moved
##     recording).  Performs the canonical lookup and asserts:
##       1. ``trace_index.find(recording_id)`` returns nil — proving the
##          gate (no DB row exists; this is what "no DB surgery" means).
##       2. The folder ``<codetracerTraceDir>/<recording_id>/`` exists
##          with a ``trace.ct`` inside — proving the user only copied
##          files, no extra setup.
##       3. ``importTrace(folder, NO_RECORDING_ID, ...)`` preserves the
##          recording_id from ``meta.dat``: the returned DB row has
##          ``recording_id`` equal to the host-A id.
##       4. The recording is now lookup-able by id: a second
##          ``trace_index.find`` returns a non-nil ``Trace`` with the
##          same id and ``output_folder``.
##       5. The ``recording_id`` printed to stdout is identical
##          byte-for-byte to the id host A emitted; the parent process
##          asserts this round-trip.
##
##   container-file-import
##     A container file named on its own takes only the container from a
##     folder that is not its recording's (``container_file_import``).
##
##   meta-dat-read <trace_ct_path> <expected_id>
##     Lightweight scenario: parse the ``meta.dat`` from a ``trace.ct``
##     via the production ``readCtfsMetaDat`` and assert the id matches.
##     The orchestrator uses this to verify the CTFS container survives
##     a ``tar`` + ``untar`` round-trip byte-for-byte.

import std/[os, strutils]

import paths
import recording_id
import types
import lang
import trace_index
import ct_home_test_guard

# Pull in the real production importTrace plus its meta.dat reader.
# ``storage_and_import`` lives under ``../ct/trace`` relative to this
# helper; the relative import keeps the test self-contained.
import "../ct/trace/storage_and_import"
from "../ct/trace/own_folders" import ownRecordingFolders
from "../ct/trace/trace_kind" import surveyRecordings
import "../ct/trace/ctfs_sources"
import "../ct/trace/container_file_import"

# ---------------------------------------------------------------------------
# Minimal meta.dat + CTFS writer
# ---------------------------------------------------------------------------
#
# The codetracer source tree does NOT link against
# ``codetracer-trace-format-nim``'s ``multi_stream_writer`` (the
# recorder lives in a sibling repo); the production trace-write path is
# only available via ``ct-mcr``.  To keep the test self-contained and
# fast, we serialize a meta.dat by hand following the spec at
# ``codetracer-trace-format-spec/internal-files.md`` § Metadata
# (meta.dat), and wrap it in the minimal CTFS layout already proven by
# the sibling ``ctfs_sources_test.nim`` writer.  The acceptance contract
# is on the *reader* side (``ctfs_sources.readCtfsMetaDat`` parses the
# bytes; ``ct/trace/storage_and_import.importTrace`` consumes the
# parsed value); the writer here is a test fixture, not production
# code.

const
  CtfsMagic = "\xC0\xDE\x72\xAC\xE2"
  CtfsVersion = SupportedCtfsVersion
  CtfsDirect = 1'u64 shl 63
  CtmdMagic = "CTMD"
  MetaDatVersion: uint16 = SupportedMetaDatVersion
    ## Taken from the reader rather than written as a literal: this is a
    ## fixture writer whose whole job is to produce containers the
    ## production reader accepts, so a schema bump must not be able to
    ## leave it behind stamping a version that is refused. The literal is
    ## pinned once, in ``ctfs_sources.nim``, where the reasoning for the
    ## value lives; ``ctfs_sources_test.nim`` asserts it.
  BlockSize = 1024
  MaxEntries = 8
  Base40Alphabet = "\0" & "0123456789abcdefghijklmnopqrstuvwxyz./-"

proc putU16Le(buf: var string, value: uint16) =
  buf.add char(value and 0xff)
  buf.add char((value shr 8) and 0xff)

proc putU32Le(buf: var string, value: uint32) =
  for i in 0 ..< 4:
    buf.add char((value shr (8 * i)) and 0xff)

proc putU64Le(buf: var string, value: uint64) =
  for i in 0 ..< 8:
    buf.add char((value shr (8 * i)) and 0xff)

proc putLeb128(buf: var string, value: uint64) =
  ## LEB128 unsigned varint, matching the ``readLeb128`` decoder in
  ## ``ctfs_sources.nim`` (which is the byte-for-byte parser side).
  var remaining = value
  while true:
    var b = byte(remaining and 0x7f)
    remaining = remaining shr 7
    if remaining != 0:
      b = b or 0x80
    buf.add char(b)
    if remaining == 0:
      break

proc putVarString(buf: var string, value: string) =
  buf.putLeb128(uint64(value.len))
  buf.add value

proc base40Encode(name: string): uint64 =
  ## Same encoding the CTFS reader (``ctfs_sources.base40Decode``)
  ## inverts.  Names longer than 12 characters cannot round-trip in 64
  ## bits; ``meta.dat`` and ``trace.ct`` are short enough.
  var multiplier = uint64 1
  for c in name:
    let index = Base40Alphabet.find(c)
    doAssert index >= 0, "char '" & $c & "' not in base40 alphabet"
    result += uint64(index) * multiplier
    multiplier *= 40

proc buildMetaDat(recordingId, program, workdir, recorderId: string;
                  args, srcPaths: seq[string]): string =
  ## Serialize a meta.dat at ``MetaDatVersion`` with the minimum
  ## required fields and no extended-block flags set.  Field order
  ## matches the spec at
  ## ``codetracer-trace-format-spec/internal-files.md`` § Metadata
  ## (flags, flags_ext → recording_id → program → args → workdir →
  ## recorder_id).  ``meta.dat`` carries no path list: ``srcPaths`` go into
  ## ``paths.dat`` (see ``pathsTable``).
  result.add CtmdMagic
  result.putU16Le(MetaDatVersion)
  result.putU16Le(0)  # flags=0 (no extended blocks).
  result.putU32Le(0)  # flags_ext
  result.putVarString(recordingId)
  result.putVarString(program)
  result.putLeb128(uint64(args.len))
  for a in args:
    result.putVarString(a)
  result.putVarString(workdir)
  result.putVarString(recorderId)

proc pathsTable(srcPaths: seq[string]): (string, string) =
  ## ``paths.dat`` + ``paths.off``: the records, then their u64 offsets
  ## with the trailing sentinel.
  var dat = ""
  var off = ""
  off.putU64Le(0)
  for p in srcPaths:
    dat.add p
    off.putU64Le(uint64(dat.len))
  (dat, off)

proc writeMinimalCtfsContainer(path: string; files: openArray[(string, string)]) =
  ## Minimal version 5 CTFS layout (``ctfs-container.md`` §2): each file of
  ## at most ``BlockSize`` bytes is one data block with its ``MapBlock``
  ## tagged, and an empty file owns no block.  Matches the
  ## ``write_minimal_ctfs`` writer in ``src/backend-manager/src/meta_dat.rs``
  ## and the ``writeMinimalCtfs`` helper in ``ctfs_sources_test.nim``.
  doAssert files.len <= MaxEntries
  var root = ""
  root.add CtfsMagic
  root.add char(CtfsVersion)
  root.add char(0)
  root.add char(0)
  root.putU32Le(uint32(BlockSize))
  root.putU32Le(uint32(MaxEntries))
  var blocks = ""
  var nextBlock = 1'u64
  for file in files:
    doAssert file[1].len <= BlockSize, "file " & file[0] & " too big for test fixture"
    var mapBlock = 0'u64
    if file[1].len > 0:
      mapBlock = CtfsDirect or nextBlock
      inc nextBlock
      var payload = file[1]
      payload.setLen(BlockSize)
      blocks.add payload
    root.putU64Le(uint64(file[1].len))
    root.putU64Le(mapBlock)
    root.putU64Le(base40Encode(file[0]))
  for _ in files.len ..< MaxEntries:
    root.putU64Le(0)
    root.putU64Le(0)
    root.putU64Le(0)
  root.setLen(BlockSize)
  writeFile(path, root & blocks)

# ---------------------------------------------------------------------------
# Scenarios
# ---------------------------------------------------------------------------

proc fail(msg: string) =
  echo "FAIL: ", msg
  quit(1)

proc expectCanonicalUuidV7(id: string) =
  if id.len != 36:
    fail("expected canonical 36-char UUIDv7; got len=" & $id.len &
         " value=" & id)
  if not isCanonicalUuidV7(id):
    fail("expected canonical UUIDv7; got " & id)

proc writeRecordingFolder(folder, recordingId, program: string) =
  ## Lay down ``<folder>/trace.ct`` containing a real meta.dat whose
  ## ``recording_id`` is ``recordingId``.  The orchestrator's ``tar`` of
  ## this folder is exactly what cross-machine ``scp`` would carry.
  let metaDatBytes = buildMetaDat(
    recordingId = recordingId,
    program = program,
    workdir = "/tmp",
    recorderId = "m-rec-10-test",
    args = @["--demo"],
    srcPaths = @["main.nim"])
  let (pathsDat, pathsOff) = pathsTable(@["main.nim"])
  writeMinimalCtfsContainer(folder / "trace.ct",
                            [("meta.dat", metaDatBytes),
                             ("paths.dat", pathsDat),
                             ("paths.off", pathsOff)])
  # Defensive: re-read what we just wrote and verify it parses through
  # the production CTFS reader path.  Catches encoder/decoder drift at
  # the *first* point of failure rather than letting host B blame
  # importTrace.
  let parsed = readCtfsMetaDat(folder / "trace.ct")
  if parsed.recordingId != recordingId:
    fail("self-check: meta.dat round-trip failed; wrote " & recordingId &
         " read " & parsed.recordingId)

proc scenarioRecordHostA(args: seq[string]) =
  ## Host A: mint a recording_id, lay down a real CTFS trace folder, and
  ## write the matching DB row.  Prints structured key=value output the
  ## parent process parses to drive host B.
  ##
  ## The output layout matches M-REC-7's contract:
  ##   <codetracerTraceDir>/<recording_id>/trace.ct
  ## with the DB row's ``output_folder`` pointing at the same path.
  let id = trace_index.newID(test = false)
  expectCanonicalUuidV7(id)

  let folder = paths.recordingFolder(codetracerTraceDir, id)
  createDir(folder)
  writeRecordingFolder(folder, id, "host-a-program")

  let trace = trace_index.recordTrace(
    id,
    program = "host-a-program",
    args = @["--demo"],
    compileCommand = "",
    env = "",
    workdir = "/tmp",
    lang = LangNoir,
    sourceFolders = "",
    lowLevelFolder = "",
    outputFolder = folder,
    test = false,
    imported = false,
    shellID = -1,
    rrPid = 0,
    exitCode = 0,
    calltrace = true,
    calltraceMode = CalltraceMode.FullRecord)
  if trace.isNil:
    fail("recordTrace returned nil")
  if trace.recordingId != id:
    fail("DB row id != minted id: db=" & trace.recordingId & " minted=" & id)

  # Sanity: meta.dat round-trips through the production reader (this is
  # the same call importTrace makes on the host-B side).
  let meta = readCtfsMetaDat(folder / "trace.ct")
  if meta.recordingId != id:
    fail("meta.dat recording_id mismatch: meta=" & meta.recordingId &
         " writer=" & id)

  echo "PASS"
  echo "recording_id=" & id
  echo "output_folder=" & folder
  echo "meta_program=" & meta.program
  echo "meta_recording_id=" & meta.recordingId
  echo "trace_ct=" & (folder / "trace.ct")

proc scenarioReplayHostB(args: seq[string]) =
  ## Host B: simulate ``ct replay <recording_id>`` on a host whose DB
  ## row for ``recording_id`` is absent (the parent process has not
  ## populated it; only the on-disk folder has been moved over).
  ##
  ## Asserts the M-REC-10 gate contract end-to-end (steps 1-5 in the
  ## module doc-comment).
  if args.len < 1:
    fail("usage: cross_machine_replay_test_helper replay-host-b <recording_id>")
  let recordingId = args[0]
  expectCanonicalUuidV7(recordingId)

  # M-REC-10 step 1: the gate is "no DB surgery".  Materialise the DB
  # (so ``find`` doesn't fault) and assert the row is genuinely absent.
  # ``newID`` is the cheapest way to bring up the DB without inserting
  # any rows that could mask the test.
  let dummyId = trace_index.newID(test = false)
  expectCanonicalUuidV7(dummyId)
  if dummyId == recordingId:
    fail("test environment bug: host-B newID collided with host-A id " &
         recordingId & " — should be astronomically improbable for UUIDv7")
  let pre = trace_index.find(recordingId, test = false)
  if not pre.isNil:
    fail("host B already has a DB row for " & recordingId &
         "; test environment is contaminated (output_folder=" &
         pre.outputFolder & ")")

  # M-REC-10 step 2: the folder must already be in place on disk — this
  # is the "tar + scp + place under <traces>/<recording_id>/" precondition.
  let expectedFolder = paths.recordingFolder(codetracerTraceDir, recordingId)
  if not dirExists(expectedFolder):
    fail("expected folder " & expectedFolder &
         " on host B; parent process should have placed it before " &
         "invoking the replay scenario")
  let expectedCt = expectedFolder / "trace.ct"
  if not fileExists(expectedCt):
    fail("expected trace.ct under " & expectedFolder & "; got nothing")

  # M-REC-10 step 3: the production importer
  # (``ct/trace/storage_and_import``) preserves the id from meta.dat.
  # Pre-M-REC-10 this branch minted a fresh UUIDv7, silently breaking
  # cross-machine identity.
  var imported: Trace
  try:
    imported = importTrace(
      expectedFolder,
      "",  # NO_RECORDING_ID — exercises the meta.dat-preserve branch.
      0,
      LangUnknown,
      traceKind = "db")
  except CatchableError as e:
    fail("importTrace raised: " & e.msg)
  if imported.isNil:
    fail("importTrace returned nil for " & expectedFolder)
  if imported.recordingId != recordingId:
    fail("M-REC-10 regression: importTrace minted a fresh id (" &
         imported.recordingId & ") instead of preserving the meta.dat id (" &
         recordingId & ")")
  if imported.outputFolder != expectedFolder:
    fail("importTrace output_folder mismatch: got " & imported.outputFolder &
         " expected " & expectedFolder)

  # M-REC-10 step 4: the recording is now lookup-able by id — the same
  # ``ct replay <recording_id>`` invocation would succeed on a second
  # call (the DB row is now populated, so ``resolveRecordingId``'s
  # ``trace_index.find`` returns non-nil).
  let post = trace_index.find(recordingId, test = false)
  if post.isNil:
    fail("post-import find returned nil for " & recordingId)
  if post.recordingId != recordingId:
    fail("post-import find returned wrong id: got " & post.recordingId &
         " expected " & recordingId)
  if post.outputFolder != expectedFolder:
    fail("post-import find returned wrong folder: got " & post.outputFolder &
         " expected " & expectedFolder)

  # A recording received from another machine is not own: no record command
  # registered it here (`Trace.ownRecording`).
  if post.ownRecording:
    fail("a recording received from another machine is own")
  # Control: the record command's own registration of the same folder is
  # own, and its mark names the container's id.
  discard importTrace(expectedFolder, "", 0, LangUnknown, traceKind = "db",
                      ownRecording = true)
  let marked = trace_index.find(recordingId, test = false)
  if marked.isNil or not marked.ownRecording:
    fail("the record command's registration is not own")
  if ownContainerIdAt(expectedFolder, test = false) != recordingId:
    fail("the own mark does not name the container's id")

  # M-REC-10 step 5: byte-for-byte equality.  The recording_id printed
  # to stdout here MUST match what host A emitted; the parent process
  # asserts this round-trip explicitly.
  echo "PASS"
  echo "recording_id=" & post.recordingId
  echo "output_folder=" & post.outputFolder
  echo "program=" & post.program

proc scenarioOwnImportOrder(args: seq[string]) =
  ## An own recording received back (the same container, so its own id) is
  ## imported into its own folder. Whether that import stops partway or
  ## ends, the recording is not own after it.
  let id = trace_index.newID(test = false)
  let folder = paths.recordingFolder(codetracerTraceDir, id)
  createDir(folder)
  writeRecordingFolder(folder, id, "own-program")
  proc markOwn() =
    discard importTrace(folder, "", 0, LangUnknown, traceKind = "db",
                        ownRecording = true)
    let marked = trace_index.find(id, test = false)
    if marked.isNil or not marked.ownRecording:
      fail("the record command's registration is not own")
  markOwn()
  let received = codetracerTmpPath / ("received-" & id)
  createDir(received / "rr")
  writeFile(received / "rr" / "events", "received")
  createDir(received / "files")
  writeFile(received / "files" / "foreign.py", "received")
  copyFile(folder / "trace.ct", received / "trace.ct")
  # It stops partway: a plain file named rr in the own folder makes the copy
  # of the received rr/ raise, after the container and before the
  # registration.
  writeFile(folder / "rr", "")
  var stopped = false
  try:
    discard importTrace(received, "", 0, LangUnknown, traceKind = "db")
  except CatchableError:
    stopped = true
  if not stopped:
    fail("the import did not stop at the file named rr")
  let afterStop = trace_index.find(id, test = false)
  if afterStop.isNil or afterStop.outputFolder != folder:
    fail("the stopped import changed the recording's row")
  if afterStop.ownRecording:
    fail("an import into an own folder that stopped partway left it own")
  # It ends: the control, own just before, then the same import.
  removeFile(folder / "rr")
  markOwn()
  let imported = importTrace(received, "", 0, LangUnknown, traceKind = "db")
  if imported.recordingId != id or imported.outputFolder != folder:
    fail("the received recording did not go into its own folder")
  if not fileExists(folder / "files" / "foreign.py"):
    fail("the import added nothing to the folder")
  if trace_index.find(id, test = false).ownRecording:
    fail("an import into an own folder that ended left it own")
  echo "PASS"

proc scenarioReviewOwnFolders(args: seq[string]) =
  ## `ct review collect` names, among the recordings it collects, the
  ## folders of own recordings only, links resolved: the collector reads
  ## the recorded paths on this host for those alone.
  let id = trace_index.newID(test = false)
  let own = paths.recordingFolder(codetracerTraceDir, id)
  createDir(own)
  writeRecordingFolder(own, id, "own-program")
  discard importTrace(own, "", 0, LangUnknown, traceKind = "db",
                      ownRecording = true)
  if not trace_index.find(id, test = false).ownRecording:
    fail("the record command's registration is not own")
  let receivedId = trace_index.newID(test = false)
  let sent = codetracerTmpPath / ("sent-" & receivedId)
  createDir(sent)
  writeRecordingFolder(sent, receivedId, "received-program")
  let received = importTrace(sent, "", 0, LangUnknown, traceKind = "db")
  if received.ownRecording:
    fail("a received recording is own")
  let unknown = codetracerTmpPath / ("unknown-" & id)
  createDir(unknown)
  writeRecordingFolder(unknown, trace_index.newID(test = false), "unknown")
  let id2 = trace_index.newID(test = false)
  let own2 = paths.recordingFolder(codetracerTraceDir, id2)
  createDir(own2)
  writeRecordingFolder(own2, id2, "own-program-2")
  discard importTrace(own2, "", 0, LangUnknown, traceKind = "db",
                      ownRecording = true)
  let dir = codetracerTmpPath / ("review-" & id)
  createDir(dir)
  createSymlink(own, dir / "a-own")
  createSymlink(received.outputFolder, dir / "b-received")
  createSymlink(unknown, dir / "c-unknown")
  createDir(dir / "d-plain")
  createSymlink(own2, dir / "e-own")
  let entries = surveyRecordings(dir)
  # Anti-vacuity: the survey sees all five entries.
  if entries.len != 5:
    fail("the survey saw " & $entries.len & " entries, not 5")
  let both = @[expandFilename(own), expandFilename(own2)]
  let named = ownRecordingFolders(dir, entries)
  if named != both:
    fail("named " & $named & ", not the own recordings' folders alone")
  # A link changed to the received recording's folder is not named.
  removeFile(dir / "a-own")
  createSymlink(received.outputFolder, dir / "a-own")
  if ownRecordingFolders(dir, surveyRecordings(dir)) != @[expandFilename(own2)]:
    fail("a link to a received recording was named")
  removeFile(dir / "a-own")
  createSymlink(own, dir / "a-own")
  if ownRecordingFolders(dir, surveyRecordings(dir)) != both:
    fail("the restored link was not named")
  # A changed container (a new file in its place): the folder keeps its
  # mark row, and is not named.
  # Written beside it, so the move is a rename on one filesystem.
  let changed = own / "changed"
  createDir(changed)
  writeRecordingFolder(changed, id, "own-program-changed")
  moveFile(changed / "trace.ct", own / "trace.ct")
  removeDir(changed)
  if ownRecordingFolders(dir, surveyRecordings(dir)) != @[expandFilename(own2)]:
    fail("a recording whose container changed was named")
  # Without the mark, an unchanged folder is not named.
  trace_index.forgetOwnRecording(id2, test = false)
  if ownRecordingFolders(dir, surveyRecordings(dir)).len != 0:
    fail("a recording without the mark was named")
  echo "PASS"

proc scenarioContainerFileImport(args: seq[string]) =
  ## A container file named on its own takes only the container from a folder
  ## that is not its recording's (`container_file_import`): a file beside it
  ## that its path list names, by a name in the folder or by its path, is not
  ## copied into the recording, and neither is a source file beside it. The
  ## control: from the recording's own folder, its `files/` is carried.
  const Secret = "stand-in for a file of the user's beside the container\n"
  let base = codetracerTmpPath / ("container-file-" & $getCurrentProcessId())
  let downloads = base / "downloads"
  createDir(downloads)
  writeFile(downloads / "report.pdf", Secret)
  writeFile(downloads / "notes.py", Secret)
  proc container(path, id: string; listed: seq[string]) =
    let (pathsDat, pathsOff) = pathsTable(listed)
    writeMinimalCtfsContainer(path,
      [("meta.dat", buildMetaDat(id, "received-program", "/tmp",
                                 "container-file-test", @[], listed)),
       ("paths.dat", pathsDat), ("paths.off", pathsOff)])
  proc holds(folder, text: string): bool =
    for path in walkDirRec(folder):
      if isPlainFile(path) and readFile(path) == text:
        return true
  proc holdsSecret(folder: string): bool = holds(folder, Secret)
  proc imported(ctFile, stageName: string): Trace =
    let stage = base / stageName
    createDir(stage)
    result = importContainerFile(ctFile, stage)
    if holdsSecret(stage):
      fail("the import's stage holds a file of the user's folder")
    if result.isNil:
      fail("the container " & ctFile & " was not imported")
  # A container saved on its own beside the user's files.
  let bare = downloads / "received.ct"
  container(bare, trace_index.newID(test = false),
            @["report.pdf", downloads / "report.pdf", "notes.py", "main.nim"])
  let probe = base / "probe"
  createDir(probe)
  if stageContainerFile(bare, probe) != "":
    fail("the list of a container on its own is resolved against its folder")
  let fromDownloads = imported(bare, "stage-bare")
  if holdsSecret($fromDownloads.outputFolder):
    fail("a file beside the container went into the recording")
  for name in ["report.pdf", "notes.py"]:
    if fileExists($fromDownloads.outputFolder / "files" / name):
      fail(name & " beside the container is in its files/")
  for kind, path in walkDir(downloads):
    if path.extractFilename notin ["report.pdf", "notes.py", "received.ct"]:
      fail("the import wrote into the user's folder: " & path)
  # The control: the recording's own folder carries its files/.
  let rec = base / "rec"
  createDir(rec / "files")
  writeFile(rec / "files" / "a.c", "kept source\n")
  writeFile(rec / "report.pdf", Secret)
  writeFile(rec / "paths.json", "[\"a.c\", \"report.pdf\"]")
  container(rec / "trace.ct", trace_index.newID(test = false),
            @["a.c", "report.pdf"])
  if not isRecordingFolderOf(rec, rec / "trace.ct"):
    fail("a recording's own folder is not recognised")
  let fromRecording = imported(rec / "trace.ct", "stage-rec")
  let kept = $fromRecording.outputFolder / "files" / "a.c"
  if not fileExists(kept) or readFile(kept) != "kept source\n":
    fail("the recording's own files/ was not carried")
  if holdsSecret($fromRecording.outputFolder):
    fail("a file of the recording's folder outside its layout went in")
  # A folder is a recording's only when it holds that one container, and not
  # when it names a session.
  container(rec / "other.ct", trace_index.newID(test = false), @["a.c"])
  for named in ["other.ct", "trace.ct"]:
    if isRecordingFolderOf(rec, rec / named):
      fail("a folder with two containers is taken as the recording of " & named)
  removeFile(rec / "other.ct")
  if not isRecordingFolderOf(rec, rec / "trace.ct"):
    fail("the recording's folder is not recognised once it holds one container")
  writeFile(rec / "session.toml", "[session]\n")
  if isRecordingFolderOf(rec, rec / "trace.ct"):
    fail("a folder naming a session is taken as one recording's")
  # A folder made for one download holds only what its manifest named: what
  # the list names comes in from it, and a file the list does not name does
  # not.
  let private = base / "private"
  createDir(private)
  writeFile(private / "y.c", "listed source\n")
  writeFile(private / "x.c", "unlisted source\n")
  container(private / "segment.ct", trace_index.newID(test = false), @["y.c"])
  let stage = base / "stage-private"
  createDir(stage)
  let fromPrivate = importContainerFile(private / "segment.ct", stage,
                                        folderIsRecording = true)
  if fromPrivate.isNil:
    fail("the container of a download folder was not imported")
  let listed = $fromPrivate.outputFolder / "files" / "y.c"
  if not fileExists(listed) or readFile(listed) != "listed source\n":
    fail("a file the download's list names did not come in")
  if holds($fromPrivate.outputFolder, "unlisted source\n"):
    fail("a file the download's list does not name came in")
  # A download whose list names nothing: nothing beside the container comes in
  # either, whatever its extension.
  let unlisted = base / "private-unlisted"
  createDir(unlisted)
  writeFile(unlisted / "x.c", "unlisted source\n")
  container(unlisted / "segment.ct", trace_index.newID(test = false), @[])
  let unlistedStage = base / "stage-private-unlisted"
  createDir(unlistedStage)
  let fromUnlisted = importContainerFile(unlisted / "segment.ct", unlistedStage,
                                         folderIsRecording = true)
  if fromUnlisted.isNil:
    fail("the container of a download folder with no list was not imported")
  if holds($fromUnlisted.outputFolder, "unlisted source\n"):
    fail("a file beside a container that lists nothing came in")
  echo "PASS"

proc scenarioMetaDatRead(args: seq[string]) =
  ## Standalone post-tar sanity check: parse ``meta.dat`` from a path
  ## and assert the recording_id matches the expected value.  The
  ## orchestrator uses this to verify the CTFS container survives
  ## tar+untar without corruption (a strict subset of "the folder was
  ## moved verbatim").
  if args.len < 2:
    fail("usage: cross_machine_replay_test_helper meta-dat-read " &
         "<trace_ct_path> <expected_id>")
  let traceCt = args[0]
  let expectedId = args[1]
  expectCanonicalUuidV7(expectedId)
  if not fileExists(traceCt):
    fail("trace.ct missing at " & traceCt)
  let meta = readCtfsMetaDat(traceCt)
  if meta.recordingId != expectedId:
    fail("post-transfer meta.dat id mismatch: got " & meta.recordingId &
         " expected " & expectedId)
  echo "PASS"
  echo "recording_id=" & meta.recordingId

when isMainModule:
  if paramCount() < 1:
    fail("usage: cross_machine_replay_test_helper <scenario> [args...]")
  # Fail closed BEFORE any scenario writes (src/common/ct_home_test_guard).
  requireIsolatedCodetracerHome([
    ("the trace index", DB_PATHS[0]),
    ("the recordings folder", app),
    ("the tmp dir", codetracerTmpPath)])
  let scenario = paramStr(1)
  var rest: seq[string] = @[]
  for i in 2 .. paramCount():
    rest.add(paramStr(i))
  case scenario
  of "record-host-a": scenarioRecordHostA(rest)
  of "replay-host-b": scenarioReplayHostB(rest)
  of "meta-dat-read": scenarioMetaDatRead(rest)
  of "own-import-order": scenarioOwnImportOrder(rest)
  of "review-own-folders": scenarioReviewOwnFolders(rest)
  of "container-file-import": scenarioContainerFileImport(rest)
  else:
    fail("unknown scenario: " & scenario)
