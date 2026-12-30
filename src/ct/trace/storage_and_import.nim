import
  std/[ options, os, strutils, sets, algorithm, json ],
  ../../common/[ trace_index, lang, types, paths, recording_id ],
  ../utilities/[ git, language_detection ],
  ctfs_sources,
  recording_paths,
  source_paths,
  trace_container,
  trace_folder_meta,
  results

export trace_container, trace_folder_meta

proc isAbsolutePath(path: string): bool =
  isAbsoluteTracePath(path)

proc processSourceFoldersList*(folderSet: HashSet[string], programDir: string = ""): seq[string] =
  var folders: seq[string] = @[]
  let gitRootResult = getGitTopLevel(programDir)
  var i = 0

  for potentialChild in folderSet:
    var ok = true
    # e.g. generated_not_to_break_here/ or relative/
    if potentialChild.len == 0 or potentialChild[0] != '/':
      ok = false
    else:
      var k = 0
      for potentialParent in folderSet:
        if i != k and potentialChild.startsWith(potentialParent):
          ok = false
          break
        k += 1
    # echo "ok? ", ok, " ", potentialChild, " with? ", gitRootResult
    if ok:
      let startsWithGitRoot = if gitRootResult.isOk:
          potentialChild.startsWith(gitRootResult.value)
        else:
          false
      if not startsWithGitRoot:
        folders.add(potentialChild)
    i += 1

  # Add Git repository roots to the final result
  if gitRootResult.isOk:
    folders.add(gitRootResult.value)

  if folders.len == 0:
    folders.add(getAppFilename().parentDir)
  # based on https://stackoverflow.com/a/24867480/438099
  # credit to @DrCopyPaste https://stackoverflow.com/users/2186023/drcopypaste
  var sortedFolders = sorted(folders)
  result = sortedFolders

proc deriveWorkdir(program: string): string =
  if program.len == 0:
    return getCurrentDir()

  try:
    let programPath = expandFilename(expandTilde(program))
    let parent = programPath.parentDir
    if parent.len > 0:
      return parent
  except CatchableError:
    discard

  getCurrentDir()

proc detectTraceAxes*(program: string, paths: seq[string],
                      traceKind: string): TargetAxes =
  ## Infer a recording's [Lang] from its recorded `program` identifier
  ## and captured source `paths`.
  ##
  ## The CTFS `meta.dat` stores both the recorded `program` argument (the
  ## path the user typed to ``ct record``, e.g. ``path/to/main.nim``) and
  ## the list of source paths actually captured during the recording.
  ## The pre-M-REC-1.5 code only consulted the paths; that left rr/ttd
  ## recordings of compiled-language traces classified as `LangUnknown`
  ## whenever the captured source list happened to start with a path
  ## whose extension is unknown to `detectLangFromPath` — ``program``
  ## itself was never used.  Probe ``program`` first so the visible
  ## "what was recorded" identifier always seeds detection, then fall
  ## back to scanning the captured paths.
  ##
  ## Factored out of `importTrace` so the session importer classifies a
  ## multi-recording session exactly the way a single recording is
  ## classified, rather than growing a second, drifting heuristic.
  ##
  ## ## It answers AXES, not a `Lang` (LRS-5, precondition (d))
  ##
  ## This used to be `detectTraceLang` and it was one of the three writers of
  ## `LangRustWasm` / `LangCppWasm`: for a **db-kind** container whose sources
  ## are Rust or C/C++ it answered the wasm member, because "this is a
  ## materialized wasm recording rather than a native one" had nowhere else to
  ## go — `recordings.lang` held one `Lang` name.  Since schema version 2 the
  ## column holds all four axes, so the same two facts are stated on the axes
  ## they belong to: the LANGUAGE from the path, the ISA from the artefact
  ## (`targetIsaForArtefactPath`) or from the container's kind, and the
  ## APPROACH from the ISA.
  ##
  ## Two consequences, both deliberate and neither a widening of what is
  ## claimed:
  ##
  ## * a `.c` source in a db-kind container is now `slC` + `tiWasm`, where it
  ##   used to be `LangCppWasm` — i.e. reported as **C++**, because there was
  ##   no `LangCWasm` member to report.  The ISA is unchanged; the language is
  ##   no longer rounded to its neighbour.
  ## * an rr/MCR container is untouched: `traceKind != "db"` leaves the
  ##   per-language fallback ISA and `raMcr`, which is what `LangRust` /
  ##   `LangC` / `LangCpp` decomposed to before.
  var detectedLang = detectLangFromPath(program)
  if detectedLang == LangUnknown:
    # A recorded binary names no language, so the captured sources decide. A
    # Nim program reaches the binary through C: its capture holds C files
    # (libc headers first, usually) and the nimcache's generated C — named
    # `@m<module>.nim.c` — and, when the recorder captured them, the `.nim`
    # sources. "The first recognised path" therefore made every rr recording
    # of a Nim binary a C one, and its View menu lost the Nim views. A `.nim`
    # source or a Nim-generated `.nim.c` anywhere in the capture makes it a
    # Nim recording.
    for path in paths:
      if path.endsWith(".nim.c") or detectLangFromPath(path) == LangNim:
        detectedLang = LangNim
        break
    if detectedLang == LangUnknown:
      for path in paths:
        let p = detectLangFromPath(path)
        if p != LangUnknown:
          detectedLang = p
          break

  let artefactIsa = targetIsaForArtefactPath(program)
  if detectedLang == LangUnknown and artefactIsa == tiUnknown:
    return storageAxesOfLang(LangUnknown)

  var axes = storageAxesOfLang(detectedLang)
  if artefactIsa != tiUnknown:
    # The recorded program IS the artefact and names its own ISA (`foo.wasm`).
    axes.targetIsa = artefactIsa
    axes.approach = defaultRecordingApproach(artefactIsa)
  elif traceKind == "db" and detectedLang in {LangC, LangCpp, LangRust}:
    # For now assume a db-kind container whose sources are C/C++/Rust can only
    # have come from a wasm target: those three languages reach a MATERIALIZED
    # container by no other route today.  This is the same assumption the
    # `LangRustWasm` / `LangCppWasm` answer encoded, kept verbatim and now
    # visible as the two axes it always was.
    axes.targetIsa = tiWasm
    axes.approach = raVmEmulation
  axes

proc detectTraceLang*(program: string, paths: seq[string],
                      traceKind: string): Lang =
  ## The `Lang` SUMMARY of `detectTraceAxes` — kept for callers that need a
  ## label rather than a route.  A wasm Rust recording summarises as
  ## `LangRust`: the ISA and the approach are on `detectTraceAxes`' result and
  ## in the stored cell, not in this value.
  langForStorageAxes(detectTraceAxes(program, paths, traceKind)).lang

const RECORDING_SYMBOLS_FILE* = "symbols.json"
  ## The recording's symbol index (`db_backend_record.recordSymbols`).

proc copyMaterializedTracePayload(sourceFolder, outputFolder: string) =
  ## Copy a materialized `runtime_tracing` recording (event stream +
  ## sidecars) into the recording folder `importTrace` allocated for it.
  ## Mirrors the CTFS branch's single ``copyFile`` of the container.
  ## A file that is a link, or one the folder has already, is not copied.
  for name in MATERIALIZED_TRACE_EVENT_FILES:
    let source = sourceFolder / name
    if source != outputFolder / name:
      discard copyPlainFile(source, outputFolder / name)
  for name in [MATERIALIZED_TRACE_METADATA_FILE, MATERIALIZED_TRACE_PATHS_FILE]:
    let source = sourceFolder / name
    if source != outputFolder / name:
      discard copyPlainFile(source, outputFolder / name)

type
  RecordingTarget* = object
    ## Where `importTrace` registers a recording.
    id*: string
    folder*: string
    copyIn*: bool
      ## Whether the recording is copied into `folder`: false when `folder`
      ## is the recording's own (registered in place, or already in the
      ## store), or the store holds the same recording there already.

proc sameFileBytes(a, b: string): bool =
  ## Whether `a` and `b` are plain files with the same bytes.
  if not isPlainFile(a) or not isPlainFile(b) or getFileSize(a) != getFileSize(b):
    return false
  var fa, fb: File
  if not open(fa, a, fmRead):
    return false
  defer: fa.close()
  if not open(fb, b, fmRead):
    return false
  defer: fb.close()
  var ba = newString(1 shl 20)
  var bb = newString(1 shl 20)
  while true:
    let na = fa.readBuffer(addr ba[0], ba.len)
    let nb = fb.readBuffer(addr bb[0], bb.len)
    if na != nb or ba[0 ..< na] != bb[0 ..< nb]:
      return false
    if na == 0:
      return true

proc sameFolder(a, b: string): bool =
  try:
    expandFilename(a) == expandFilename(b)
  except OSError:
    a == b

proc chooseRecordingFolder*(store, recordingIdArg, traceFolder,
                            sourceFolder, recordedId, payload: string;
                            newId: proc(): string;
                            storedName = ""): RecordingTarget =
  ## The id and folder a recording is registered under.
  ##
  ## With `recordingIdArg` the recording is registered in place, in
  ## `traceFolder`. Otherwise its folder in the `store` is named by its own
  ## recorded id when that is a canonical UUIDv7 (`isCanonicalUuidV7`), so a
  ## recording keeps its id from machine to machine; any other id is not
  ## used as a folder name, and a new one is made. When the store has a
  ## folder by that name already and it is not the recording's own, the
  ## recording goes there only when that folder's copy of `payload` (the
  ## container, kept there as `storedName`, or the materialized event
  ## stream) has the same bytes; what it carries is then added to that
  ## folder, never over a file there, and an entry of its list that the
  ## folder shows no file for may take one (`fillRecordingPathList`).
  ## Otherwise it gets a new id, so a
  ## recording can never write into another one's folder.
  if recordingIdArg != NO_RECORDING_ID:
    return RecordingTarget(id: recordingIdArg, folder: traceFolder,
                           copyIn: false)
  var id = if isCanonicalUuidV7(recordedId): recordedId else: newId()
  var folder = recordingFolder(store, id)
  if sameFolder(folder, sourceFolder):
    return RecordingTarget(id: id, folder: folder, copyIn: false)
  if dirExists(folder) or symlinkExists(folder) or fileExists(folder):
    let stored = if storedName.len > 0: storedName
                 else: payload.extractFilename
    if not symlinkExists(folder) and sameFileBytes(payload, folder / stored):
      return RecordingTarget(id: id, folder: folder, copyIn: true)
    id = newId()
    folder = recordingFolder(store, id)
  RecordingTarget(id: id, folder: folder, copyIn: true)

type
  RecordingCopy* = object
    ## What `copyRecordingPayload` copies, and from where.
    sourceFolder*: string
      ## The folder the recording was found in.
    traceFolder*: string
      ## The folder `importTrace` was given: `sourceFolder` or its parent.
    outputFolder*: string
    ctPath*: string
      ## The container; `""` for the materialized shape.
    copyIn*: bool
      ## `RecordingTarget.copyIn`.
    paths*: seq[string]
    workdir*: string
    ownRecording*: bool
    projectFolderToo*: bool

proc copyRecordingPayload*(c: RecordingCopy) =
  ## Put a recording's payload in `c.outputFolder`: its container or event
  ## stream with their sidecars, `rr/`, `files/`, `paths.json`,
  ## `symbols.json` and the Nim macro source maps, each copied only as a
  ## plain file or folder (`recording_paths`), and never over a file that
  ## is there; then, for an own record run (`ownRecording`), the sources it
  ## read, added to `files/`; then the path list, rewritten to names below
  ## `files/` (`normalizeRecordingPathList`).
  ##
  ## Nothing else reads the disk: a recording that is not an own record
  ## run and has no `files/` gets no source copied into it.
  let output = c.outputFolder
  # A folder with a list already holds this recording from an earlier
  # import (`chooseRecordingFolder`): its names are kept.
  let hadList = c.copyIn and (isPlainFile(output / "paths.json") or
                              isPlainFile(output / "trace_paths.json"))
  if c.copyIn:
    createDir(output)
    if c.ctPath.len > 0:
      # Copy the CTFS container itself; downstream tooling treats it as
      # the source of truth.
      # The folder may hold this recording already (`chooseRecordingFolder`):
      # its container is then the same bytes.
      if not copyPlainFile(c.ctPath, output / CANONICAL_CT_FILE) and
          not (isPlainFile(output / CANONICAL_CT_FILE) and
               sameFileBytes(c.ctPath, output / CANONICAL_CT_FILE)):
        raise newException(IOError,
          "the recording's container is not a plain file: " & c.ctPath)
      # An rr recording's folder (`ct-native-replay record`) holds the rr
      # trace itself in `rr/` beside a metadata-only `trace.ct`. The replay
      # server prefers `rr/` when the folder has one
      # (`dap_server.rs::resolve_replay_trace_path`); a copy without it
      # left only the container, which the worker read as an MCR recording
      # and refused ("ct-mcr binary not found"). Carry the rr trace across.
      # Into a folder that has one already, nothing is added: the same
      # metadata container does not mean the same rr trace.
      if dirExists(c.sourceFolder / "rr") and not dirExists(output / "rr") and
          not symlinkExists(output / "rr"):
        copyRecordingTree(c.sourceFolder / "rr", output / "rr")
    else:
      # M41: the materialized shape has no single container, so carry
      # the event stream and its sidecars across instead.  The replay
      # engine autodetects ``trace.bin`` in the
      # recording folder exactly as it does in the recorder's output
      # folder (``dap_server.rs::auto_detect_materialized_trace_file``).
      copyMaterializedTracePayload(c.sourceFolder, output)
    if dirExists(c.sourceFolder / "files"):
      copyRecordingTree(c.sourceFolder / "files", output / "files")
    # The self-contained ``files/`` payload is only browsable if the
    # frontend can map trace path indices onto it, through ``paths.json``.
    # A recording an older recorder wrote may carry only the legacy name.
    if not hadList:
      if not copyPlainFile(c.sourceFolder / "paths.json",
                           output / "paths.json"):
        discard copyPlainFile(c.sourceFolder / "trace_paths.json",
                              output / "trace_paths.json")
    # The symbol index `ct record` writes beside a recording (`symbols.json`:
    # ctags over its sources, what the command palette's `:sym` searches) is
    # part of the recording.
    for folder in [c.sourceFolder, c.traceFolder]:
      if isPlainFile(folder / RECORDING_SYMBOLS_FILE):
        discard copyPlainFile(folder / RECORDING_SYMBOLS_FILE,
                              output / RECORDING_SYMBOLS_FILE)
        break
    # The Nim compiler's macro source maps (`macro_sourcemap_*.json`, which
    # `db_backend_record.copyMacroSourcemaps` puts at the recording's root)
    # are part of the recording too: the replay loads them from the trace
    # folder it is given (`macro_sourcemap.rs::load_macro_sourcemaps`).
    for folder in [c.sourceFolder, c.traceFolder]:
      var copied = false
      for kind, source in walkDir(folder):
        let name = source.extractFilename
        if kind == pcFile and name.startsWith("macro_sourcemap") and
            name.endsWith(".json"):
          discard copyPlainFile(source, output / name)
          copied = true
      if copied:
        break
  if c.ownRecording:
    # The sources this record run read are still where it read them. The
    # ACIR and wasm targets keep a project's manifest (`Nargo.toml`,
    # `Cargo.toml`, ...) above their sources, so its folder is copied too.
    # A file `files/` has already is kept.
    if c.paths.len > 0:
      storeOwnRecordingSources(c.paths, output, c.workdir,
        projectFolderToo = c.projectFolderToo)
  elif c.paths.len > 0 and not dirExists(output / RecordingFilesFolder):
    # On standard error: `ct download` prints the imported recording's id,
    # and nothing else, on standard output, and a script or the desktop app
    # takes the whole of it as that id.
    stderr.writeLine "ct: this recording carries no copy of its sources; " &
      "record the program again, or import the recording together with its " &
      "files/ folder"
  if hadList:
    fillRecordingPathList(output, c.sourceFolder,
                          recordingRoot = absolutePath(c.sourceFolder))
  normalizeRecordingPathList(output, recordingRoot =
    if c.copyIn: absolutePath(c.sourceFolder) else: output)

proc importTrace*(
  traceFolder: string,
  recordingIdArg: string,
  recordPid: int,
  langArg: Lang = LangNoir,
  selfContained: bool = true,
  downloadUrl: string = "",
  traceKind: string = "db",
  axesArg: Option[TargetAxes] = none(TargetAxes),
  ownRecording = false,
): Trace =
  ## ``ownRecording`` — the folder is what this process's own recorder has
  ## just written (``ct record``), so a recording without ``files/`` gets
  ## one here from the sources its path list names on this machine
  ## (``recording_paths.storeOwnRecordingSources``). Only those callers set
  ## it; for any other folder, local or received, nothing is read from the
  ## disk, and a recording without ``files/`` gets no source copied into it.
  ## ``axesArg`` — LRS-5, precondition (b).  The four-axis value to REGISTER
  ## the recording under, when the caller observed one.  ``ct record`` does:
  ## the dispatch selector it just recorded with carries the language, the ISA
  ## and the approach, so a wasm recording is registered as
  ## ``rs-wasm-unknown-vm`` without anything having to name a ``LangRustWasm``
  ## member.  When it is ``none`` the axes are derived here, from ``langArg``
  ## or from ``detectTraceAxes``, exactly as the ``Lang``-only callers expect.
  ## M-REC-3: ``recordingIdArg`` is a UUIDv7 recording-id.
  ##
  ## M-REC-10: when ``recordingIdArg == NO_RECORDING_ID`` (the empty
  ## string, the typical case from ``ct replay --trace-folder``), the
  ## recording-id stored in the folder's ``meta.dat`` is preserved as the
  ## DB row's primary key.  This is what makes cross-machine moves
  ## (`scp` a folder, replay on the other host) terminate with the same
  ## id on both hosts, per parent spec §8 ("Two machines holding the
  ## same recording should observe the same id.").  Pre-M-REC-10 this
  ## branch minted a fresh UUIDv7 via ``trace_index.newID`` which silently
  ## broke the migration's primary goal.
  ##
  ## Callers that explicitly want a fresh id (for example, the
  ## online-sharing download path on the receiving host when the upload
  ## was anonymised) should pass an explicit non-empty
  ## ``recordingIdArg``.

  # M-REC-1.5: for a CTFS recording, metadata is read from the
  # ``meta.dat`` inside ``trace.ct``; the retired
  # ``trace_db_metadata.json`` sidecar is not accepted.
  #
  # M41: a legacy *materialized* `runtime_tracing` directory (``trace.bin``
  # + ``trace_metadata.json`` + ``trace_paths.json``) is also accepted,
  # because the Rust replay engine replays it.  A ``trace.json`` folder is
  # test-oracle output and is refused by `describeMissingTraceContainer`.
  #
  # Sessions are deliberately *not* handled here: a ``session.toml``
  # names several recordings and belongs to `importSessionManifest`.
  let shape = detectTraceFolderShape(traceFolder, allowSession = false)
  if shape.kind == TraceShapeMissing:
    raise newException(IOError,
      "importTrace: " & describeMissingTraceContainer(traceFolder))

  # The folder the recording payload actually lives in.  This is
  # ``traceFolder`` itself in every case except the one-level descent
  # `detectTraceFolderShape` performs for the recorders that treat
  # ``--out-dir`` as the recording's PARENT (codetracer-js-recorder's
  # ``trace-<n>/``, codetracer-php-recorder's ``worker_<pid>/``).  Reading
  # the payload from ``traceFolder`` there would look for sidecars one
  # directory above the ones the detector just matched.
  let recordingSourceFolder = shape.folder

  let ctPath = if shape.kind == TraceShapeCtfs: shape.path else: ""
  let meta =
    if shape.kind == TraceShapeCtfs:
      readCtfsMetaDat(ctPath)
    else:
      readMaterializedTraceMeta(recordingSourceFolder)
  let program = meta.program
  var args = meta.args
  var workdir = meta.workdir
  if workdir.len == 0:
    workdir = deriveWorkdir(program)

  let target = chooseRecordingFolder(codetracerTraceDir, recordingIdArg,
    traceFolder, recordingSourceFolder, meta.recordingId,
    if shape.kind == TraceShapeCtfs: ctPath else: shape.path,
    proc(): string = trace_index.newID(test = false),
    storedName = if shape.kind == TraceShapeCtfs: CANONICAL_CT_FILE else: "")
  let traceID = target.id
  let outputFolder = target.folder
  # The folder can be an own recording's (the same recording received back).
  # Its mark goes before anything is written there, so an import that stops
  # anywhere below leaves no own recording; one that cannot clear the mark
  # stops here. The record command's own run marks it again at the end.
  trace_index.forgetOwnRecording(traceID, test = false)

  let paths: seq[string] = meta.paths

  let axes =
    if axesArg.isSome: axesArg.get
    elif langArg != LangUnknown: storageAxesOfLang(langArg)
    else: detectTraceAxes(program, paths, traceKind)
  # The summary is derived from the axes rather than kept beside them, so the
  # row's label and the row's cell can never disagree.
  let lang = if langArg != LangUnknown and axesArg.isNone:
      langArg
    else:
      langForStorageAxes(axes).lang

  copyRecordingPayload(RecordingCopy(
    sourceFolder: recordingSourceFolder, traceFolder: traceFolder,
    outputFolder: outputFolder, ctPath: ctPath,
    copyIn: target.copyIn, paths: paths, workdir: workdir,
    ownRecording: ownRecording,
    projectFolderToo: axes.targetIsa in {tiAcir, tiWasm}))

  var sourceFoldersInitialSet = initHashSet[string]()
  for path in paths:
    if path.len > 0 and isAbsolutePath(path):
      sourceFoldersInitialSet.incl(path.parentDir)

  let sourceFolders = processSourceFoldersList(sourceFoldersInitialSet, workdir)
  let sourceFoldersText = sourceFolders.join(" ")

  # echo "traceKind ", traceKind
  if traceKind == "db":
    result = trace_index.recordTrace(
      traceID,
      program = program,
      args = args,
      compileCommand = "",
      env = "",
      workdir = workdir,
      lang = lang,
      sourceFolders = sourceFoldersText,
      lowLevelFolder = "",
      outputFolder = outputFolder,
      test = false,
      imported = selfContained,
      shellID = -1,
      rrPid = recordPid,
      exitCode = -1,
      calltrace = true,
      # for now always use FullRecord for db-backend
      # and ignore possible env var override
      calltraceMode = CalltraceMode.FullRecord,
      fileId = downloadUrl,
      axesArg = some(axes))
  else:
    # M-REC-1.5: the old `rr`/`ttd` branch used to deserialize a full
    # `Trace` object from the legacy `trace_db_metadata.json`.  With the
    # JSON sidecar retired, we use the same `recordTrace` call shape as
    # the `db` branch — the meta.dat-derived fields are sufficient.
    result = trace_index.recordTrace(
      traceID,
      program = program,
      args = args,
      compileCommand = "",
      env = "",
      workdir = workdir,
      lang = lang,
      sourceFolders = sourceFoldersText,
      lowLevelFolder = "",
      outputFolder = outputFolder,
      test = false,
      imported = selfContained,
      shellID = -1,
      rrPid = recordPid,
      exitCode = -1,
      calltrace = true,
      calltraceMode = loadCalltraceMode("", axes),
      fileId = downloadUrl,
      axesArg = some(axes))
  # The registration above made it a recording that is not own
  # (`recordTrace`); the record command's own run marks it.
  if ownRecording:
    trace_index.markOwnRecording(traceID, outputFolder, test = false,
                                 containerId = meta.recordingId)
    result.ownRecording = true

proc getFolderSize(folderPath: string): int64 =
  var totalSize: int64 = 0
  for kind, path in walkDir(folderPath):
    if kind == pcFile:
      totalSize += getFileSize(path)
  return totalSize
