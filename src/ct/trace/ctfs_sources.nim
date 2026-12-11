import std/[json, options, os, sets, strutils, sequtils]

import source_paths

const
  LastShiftedGlobalIndexVersion* = 3'u16
    ## The highest ``meta.dat`` schema version whose writer packed a
    ## line-only ``global_position_index`` as ``prefix_sums[file_id] +
    ## line``.
    ##
    ## Named rather than spelled ``3`` at the comparison site so the bound
    ## and the refusal it drives move together: a later version that
    ## changed the packing again would raise it, and a reader comparing
    ## against a stale literal would answer such a container instead of
    ## refusing it.

  FlagExtHasSourceReload* = 1'u32
    ## Extended flag bit 0 (global bit 16) — the execution stream may
    ## contain step-event tag ``0x08`` (``TagSourceReload``).

  KnownExtFlags* = FlagExtHasSourceReload
    ## Every ``flags_ext`` bit this reader understands.  A header carrying
    ## a bit outside it is refused, the same strict-rejection contract the
    ## u16's known-bits mask enforces elsewhere.

  SupportedMetaDatVersion* = 7'u16
    ## The one ``meta.dat`` schema version this reader accepts
    ## (``codetracer-trace-format-spec/internal-files.md`` §"Metadata
    ## (meta.dat)").
    ##
    ## Version 7 carries ``flags_ext`` unconditionally and no path list
    ## after ``recorder_id``: a trace's source paths are the records of
    ## ``paths.dat``.  Versions 3 to 5 wrote a path list where version 7 has
    ## the flag-gated blocks, so neither can be read as the other.  Version 6
    ## has version 7's layout but predates the ``events.dat`` kinds 14-23.
    ## Every other version is refused by name.  Versions at or below
    ## ``LastShiftedGlobalIndexVersion`` are refused with their own reason
    ## too: their step addresses use a packing the current decode reads one
    ## line high, and nothing but the version tells the two apart.
    ##
    ## Mirrors ``SUPPORTED_VERSIONS`` in
    ## ``src/db-backend/src/ctfs_trace_reader/meta_dat.rs`` and
    ## ``SUPPORTED_META_DAT_VERSIONS`` in
    ## ``src/backend-manager/src/meta_dat.rs``, both ``&[6]``.

  SupportedCtfsVersion* = 5
    ## The CTFS container version writers write (``ctfs-container.md`` §1).
    ## Version 5 stores a member of at most one block without a mapping
    ## block (its ``MapBlock`` tagged with bit 63) and an empty member as
    ## ``MapBlock = 0``; earlier versions gave every member a mapping block,
    ## and only this byte tells the layouts apart.

  CtfsVersionV6* = 6
    ## Version 5's body behind a 24-byte header that adds ``Profile`` and
    ## whole-file ``Compression`` (§1a).  Read here for the full profile with
    ## no whole-file scheme; every other value of those fields, and a
    ## non-zero reserved byte, is refused by name (§1c).

type
  TraceFormatVersionRefused* = object of ValueError
    ## A trace refused for its format VERSION alone: the CTFS container
    ## version byte (``openCtfs``) or the ``meta.dat`` schema version
    ## (``parseCtfsMetaDat``).  ``msg`` is the reader's own text, which names
    ## the version and tells the user to re-record -- the right advice for an
    ## old trace.  The fields exist for the one caller that knows better:
    ## ``ct record`` imports a container its recorder wrote seconds ago, so
    ## there the stale party is the recorder, and re-recording with it writes
    ## the same version again (GitHub #909; ``CLI/ct/record.md`` §"Corner
    ## Cases", "Recorder present but wrong version").  It is a ``ValueError``
    ## so every existing ``except ValueError`` still catches it.
    part*: string
      ## what carries the refused version: "CTFS container" or "meta.dat".
    found*: int
      ## the version the trace carries.
    readable*: seq[int]
      ## the versions this reader reads, lowest first.

  CtfsMetaDat* = object
    ## Subset of the ``meta.dat`` payload that the Nim importer
    ## consumes.  Mirrors the fields used to populate the trace index.
    ## M-REC-1.5 made this the canonical metadata source — legacy
    ## ``trace_metadata.json`` and ``trace_db_metadata.json`` sidecars
    ## are no longer accepted.
    recordingId*: string
    program*: string
    workdir*: string
    args*: seq[string]
    paths*: seq[string]
      ## The trace's source paths.  ``readCtfsMetaDat`` takes them from the
      ## container's ``paths.dat`` -- its only list of source paths;
      ## ``meta.dat`` carries none.

const
  CtfsMagic = [byte 0xC0, 0xDE, 0x72, 0xAC, 0xE2]
  CtfsDirect = 1'u64 shl 63
    ## Bit 63 of ``FileEntry.MapBlock``: the rest of the word is the
    ## member's only data block (``ctfs-container.md`` §2).
  Base40Alphabet = "\0" & "0123456789abcdefghijklmnopqrstuvwxyz./-"

type
  CtfsEntry = object
    name: string
    size: uint64
    mapBlock: uint64

  CtfsReader = object
    data: string
    blockSize: uint32
    entries: seq[CtfsEntry]

proc readU16Le(data: string, offset: int): uint16 =
  if offset + 2 > data.len:
    raise newException(ValueError, "short read")
  uint16(data[offset].ord) or (uint16(data[offset + 1].ord) shl 8)

proc readU32Le(data: string, offset: int): uint32 =
  if offset + 4 > data.len:
    raise newException(ValueError, "short read")
  uint32(data[offset].ord) or
    (uint32(data[offset + 1].ord) shl 8) or
    (uint32(data[offset + 2].ord) shl 16) or
    (uint32(data[offset + 3].ord) shl 24)

proc readU64Le(data: string, offset: int): uint64 =
  if offset + 8 > data.len:
    raise newException(ValueError, "short read")
  for i in 0 ..< 8:
    result = result or (uint64(data[offset + i].ord) shl (8 * i))

proc base40Decode(encoded: uint64): string =
  var value = encoded
  while value > 0:
    let index = int(value mod 40)
    value = value div 40
    if index == 0:
      break
    result.add(Base40Alphabet[index])

proc openCtfs(path: string): CtfsReader =
  result.data = readFile(path)
  if result.data.len < 16:
    raise newException(ValueError, "CTFS file too short")
  for i, b in CtfsMagic:
    if byte(result.data[i].ord) != b:
      raise newException(ValueError, "invalid CTFS magic")
  # The CTFS *container* version, at offset 5 of the ``.ct`` file. It is a
  # different number from the ``meta.dat`` schema version that
  # ``parseCtfsMetaDat`` gates on, and the two move independently.
  let version = result.data[5].ord
  if version != SupportedCtfsVersion and version != CtfsVersionV6:
    let refusal = newException(TraceFormatVersionRefused,
      "CTFS container version " & $version & " is not readable: this " &
      "reader reads versions " & $SupportedCtfsVersion & " and " &
      $CtfsVersionV6 & ". Re-record the trace")
    refusal.part = "CTFS container"
    refusal.found = version
    refusal.readable = @[SupportedCtfsVersion, CtfsVersionV6]
    raise refusal
  result.blockSize = readU32Le(result.data, 8)
  if result.blockSize notin [uint32 1024, 2048, 4096]:
    raise newException(ValueError, "invalid CTFS block size")
  var entryStart = 16
  if version == CtfsVersionV6:
    if result.data.len < 24:
      raise newException(ValueError,
        "a version 6 CTFS header is 24 bytes, but only " &
        $result.data.len & " are present")
    let profile = result.data[16].ord
    if profile != 0:
      raise newException(ValueError,
        "CTFS version 6 container with profile " & $profile &
        ": this reader reads profile 0 (full) only")
    let compression = result.data[17].ord
    if compression != 0:
      raise newException(ValueError,
        "CTFS version 6 container with whole-file compression " &
        $compression & ": this reader reads compression 0 (none) only")
    for i in 18 ..< 24:
      if result.data[i].ord != 0:
        raise newException(ValueError,
          "CTFS version 6 container with reserved byte " & $i & " = " &
          $result.data[i].ord & "; reserved bytes must be zero")
    entryStart = 24
  var maxEntries = int(readU32Le(result.data, 12))
  if maxEntries == 0:
    # ``0`` fills the rest of block 0 with entries (§1, "Auto-fill").
    maxEntries = (int(result.blockSize) - entryStart) div 24
  var offset = entryStart
  for _ in 0 ..< maxEntries:
    if offset + 24 > result.data.len:
      break
    let size = readU64Le(result.data, offset)
    let mapBlock = readU64Le(result.data, offset + 8)
    let encodedName = readU64Le(result.data, offset + 16)
    if size != 0 or mapBlock != 0 or encodedName != 0:
      result.entries.add CtfsEntry(
        name: base40Decode(encodedName),
        size: size,
        mapBlock: mapBlock)
    offset += 24

proc hasEntry(reader: CtfsReader, name: string): bool =
  ## Whether the container has a member called ``name``.  For a member whose
  ## absence is a normal case rather than damage, so the caller can tell
  ## "not there" from every way of failing to read it.
  reader.entries.anyIt(it.name == name)

proc findEntry(reader: CtfsReader, name: string): CtfsEntry =
  for entry in reader.entries:
    if entry.name == name:
      return entry
  raise newException(ValueError, "CTFS file not found: " & name)

proc blockOffset(reader: CtfsReader, blockNum: uint64, name, what: string): int =
  ## The byte offset of ``blockNum``, refusing a null pointer by name (block
  ## 0 is the container header, ``ctfs-container.md`` §4) and a block past
  ## the container before it is multiplied by the block size.
  if blockNum == 0:
    raise newException(ValueError,
      name & ": its " & what & " is a null block pointer (block 0 is the " &
      "container header); the container is damaged")
  let blocks = uint64(reader.data.len) div uint64(reader.blockSize)
  if blockNum >= blocks:
    raise newException(ValueError,
      name & ": its " & what & " is block " & $blockNum &
      ", outside the container's " & $blocks & " blocks")
  int(blockNum * uint64(reader.blockSize))

proc readBlockPtr(reader: CtfsReader, blockNum: uint64, index: int,
    name: string): uint64 =
  let offset = reader.blockOffset(blockNum, name, "mapping block") + index * 8
  readU64Le(reader.data, offset)

proc levelCapacity(usable: uint64, level: uint32): uint64 =
  result = 1
  for _ in 0 ..< level:
    result = result * usable

proc navigateToDataBlock(reader: CtfsReader, mappingBlock: uint64, level: uint32,
    indexWithinLevel, usable: uint64, name: string): uint64 =
  if level == 1:
    return readBlockPtr(reader, mappingBlock, int(indexWithinLevel), name)

  let subCapacity = levelCapacity(usable, level - 1)
  let entryIndex = indexWithinLevel div subCapacity
  let subIndex = indexWithinLevel mod subCapacity
  let childBlock = readBlockPtr(reader, mappingBlock, int(entryIndex), name)
  navigateToDataBlock(reader, childBlock, level - 1, subIndex, usable, name)

proc resolveBlock(reader: CtfsReader, entry: CtfsEntry, blockIndex: uint64): uint64 =
  let usable = uint64(reader.blockSize div 8) - 1
  var index = blockIndex
  var currentLevelBlock = entry.mapBlock
  var level = uint32 1

  while true:
    let capacity = levelCapacity(usable, level)
    if index < capacity:
      break
    index -= capacity
    inc level
    if level > 5:
      raise newException(ValueError, "CTFS block index exceeds mapping depth")
    currentLevelBlock = readBlockPtr(reader, currentLevelBlock, int(usable),
      entry.name)

  navigateToDataBlock(reader, currentLevelBlock, level, index, usable, entry.name)

proc readCtfsFile(reader: CtfsReader, name: string): string =
  ## A member's bytes, its layout decided by ``MapBlock`` alone
  ## (``ctfs-container.md`` §2): ``0`` is empty, a tagged word is the only
  ## data block, anything else is a level-1 mapping block.
  let entry = reader.findEntry(name)
  if entry.size == 0:
    return ""
  if entry.mapBlock == 0:
    raise newException(ValueError,
      name & " (size " & $entry.size & "): its MapBlock is a null block " &
      "pointer; the container is damaged")
  if (entry.mapBlock and CtfsDirect) != 0:
    if entry.size > uint64(reader.blockSize):
      raise newException(ValueError,
        name & ": MapBlock names a single direct data block, but the " &
        "declared size " & $entry.size & " is more than one block (" &
        $reader.blockSize & " bytes) can hold")
    let offset = reader.blockOffset(entry.mapBlock and not CtfsDirect, name,
      "direct data block")
    let n = int(entry.size)
    if offset + n > reader.data.len:
      raise newException(ValueError, name & ": data block outside file")
    return reader.data[offset ..< offset + n]

  let blockSize = int(reader.blockSize)
  let numBlocks = int((entry.size + uint64(blockSize) - 1) div uint64(blockSize))
  var remaining = int(entry.size)
  for blockIndex in 0 ..< numBlocks:
    let dataBlock = reader.resolveBlock(entry, uint64(blockIndex))
    let offset = reader.blockOffset(dataBlock, name, "data block " & $blockIndex)
    let bytesToRead = min(blockSize, remaining)
    if offset + bytesToRead > reader.data.len:
      raise newException(ValueError, "CTFS data block outside file")
    result.add reader.data[offset ..< offset + bytesToRead]
    remaining -= bytesToRead

proc readLeb128(data: string, offset: var int): uint64 =
  var shift = 0
  while offset < data.len:
    let b = data[offset].ord
    inc offset
    result = result or (uint64(b and 0x7f) shl shift)
    if (b and 0x80) == 0:
      return
    shift += 7
    if shift >= 64:
      raise newException(ValueError, "LEB128 overflow")
  raise newException(ValueError, "truncated LEB128")

proc readVarString(data: string, offset: var int): string =
  let length = int(readLeb128(data, offset))
  if offset + length > data.len:
    raise newException(ValueError, "truncated string")
  result = data[offset ..< offset + length]
  offset += length

proc safePayloadPath*(realPath: string): string =
  ## Where a recorded path's bytes live under a trace folder's ``files/``.
  ##
  ## Public because the READ side has to derive the same answer: the Embed
  ## SDK's CTFS source provider
  ## (``src/frontend/viewmodel/sdk/source_provider.nim``) resolves a recorded
  ## path to the payload this function wrote. A second, private spelling of the
  ## same rule in the reader would drift from this one silently — the reader
  ## would simply report "no source" for every path whose mapping had changed.
  ##
  ## ``..`` IS THE POINT OF THE "SAFE" IN THE NAME. ``realPath`` comes out of a
  ## container this process did not write, and ``outputFolder / "files" /
  ## <result>`` is handed straight to ``createDir`` and ``writeFile``. A
  ## recorded ``/../../.bashrc`` would put container-supplied bytes anywhere the
  ## importing user can write, so a path with a parent-directory component is
  ## collapsed to its bare filename instead.
  ##
  ## BOTH separators are checked, not just the host's ``DirSep``, because a
  ## container is written on one OS and imported on another and the guard has to
  ## hold on whichever one runs the import. Which spelling actually escaped was
  ## measured on both hosts rather than reasoned about, and it is the opposite
  ## of the obvious guess:
  ##
  ## * ON WINDOWS (``DirSep == '\'``) the old ``split(DirSep)`` saw a
  ##   FORWARD-slash path — ``../../evil.rs``, which is what every recorder that
  ##   interns POSIX-style paths produces — as ONE component that is not
  ##   ``".."``, so the guard passed it through unchanged; and Win32 honours
  ##   ``/`` as a separator, so ``outputFolder / "files" / "../../evil.rs"``
  ##   wrote OUTSIDE ``files/``. That is the escape this split closes.
  ## * ON LINUX (``DirSep == '/'``) the old guard let the mirror-image spelling
  ##   ``..\..\evil.rs`` through, but a backslash is an ordinary filename
  ##   character there, so the bytes still landed inside ``files/``. That
  ##   spelling was never an escape on Linux — and on Windows the old guard
  ##   already caught it, because there ``\`` IS ``DirSep``.
  ##
  ## So the rule is: neither host's separator set is a superset of the other's,
  ## and a guard that knows only its own is wrong on some input everywhere. The
  ## reader in ``sdk/source_provider.nim`` splits on both for the same reason,
  ## which also keeps the writer's mapping and the reader's in agreement on
  ## either host.
  let rel = stripTracePathRoot(realPath)
  if rel.len == 0 or rel.split({'/', '\\'}).anyIt(it == ".."):
    return realPath.extractFilename
  rel

proc extractFilemapSources(reader: CtfsReader, outputFolder: string): seq[string] =
  ## Unpack the portable sources an MCR ``filemap.bin`` maps.  Only MCR
  ## writes that member; every other recorder names its sources in
  ## ``paths.dat`` alone, so an absent filemap means "no filemap" and returns
  ## nothing (``codetracer-pm`` ``spec/Testing/UI-CTFS-Schema6-Source-Materialization.md``).
  ## A filemap that is present is parsed strictly, and a malformed one still
  ## raises.
  if not reader.hasEntry("filemap.bin"):
    return @[]
  let filemap = reader.readCtfsFile("filemap.bin")
  if filemap.len == 0:
    return @[]
  if filemap.len < 8 or filemap[0 ..< 4] != "FMAP":
    raise newException(ValueError, "invalid CTFS filemap")

  # Two layouts (codetracer-native-recorder `ct_recorder/filemap.nim`, the
  # writer): version 1 carries an ELF build id per entry; version 2, what
  # the recorder writes, carries the file's identity instead -- a 16-byte
  # content hash and a u64 size -- and, when flags bit 2 is set, a
  # (st_dev, st_ino, st_mtime_ns) tuple after the path. The source bytes are
  # read from the member either way; the identity fields are skipped.
  const StatTupleFlag = 0x04
  let version = readU16Le(filemap, 4)
  if version == 0 or version > 2:
    raise newException(ValueError, "unsupported CTFS filemap version " & $version)
  let entryCount = int(readU16Le(filemap, 6))
  var offset = 8

  for _ in 0 ..< entryCount:
    if offset + 10 > filemap.len:
      raise newException(ValueError, "truncated CTFS filemap entry")
    let ctfsName = base40Decode(readU64Le(filemap, offset))
    offset += 8
    let entryType = filemap[offset].ord
    offset += 1
    let flags = filemap[offset].ord
    offset += 1
    if version == 1:
      if offset + 1 > filemap.len:
        raise newException(ValueError, "truncated CTFS filemap entry")
      let buildIdLength = filemap[offset].ord
      offset += 1 + buildIdLength
      if offset > filemap.len:
        raise newException(ValueError, "truncated CTFS filemap build id")
    else:
      offset += 16 + 8 # content_hash, file_size
      if offset > filemap.len:
        raise newException(ValueError, "truncated CTFS filemap identity")
    let realPath = readVarString(filemap, offset)
    if version >= 2 and (flags and StatTupleFlag) != 0:
      offset += 3 * 8 # st_dev, st_ino, st_mtime_ns
      if offset > filemap.len:
        raise newException(ValueError, "truncated CTFS filemap stat tuple")

    if entryType == 1:
      offset += 8
      if offset > filemap.len:
        raise newException(ValueError, "truncated CTFS debug symbol entry")
    elif entryType == 2:
      discard readVarString(filemap, offset)
      let payloadPath = safePayloadPath(realPath)
      if payloadPath.len == 0:
        # An empty recorded path (or a bare root such as "/", which strips to
        # nothing) names no file, so it has no place under files/:
        # `outputFolder / "files" / ""` is `files` itself.  Writing there
        # replaced the files/ directory with this entry's bytes, no other
        # source could then be written beneath it, and the failure dropped
        # every filemap path from paths.json.  The entry is skipped whole,
        # its paths.json entry too: a filemap entry is not a path id (only
        # paths.dat assigns those), so leaving it out renumbers nothing.
        continue
      result.add realPath
      let sourceBytes = reader.readCtfsFile(ctfsName)
      let outputPath = outputFolder / "files" / payloadPath
      createDir(outputPath.parentDir)
      writeFile(outputPath, sourceBytes)

proc metaDatFlagWord(reader: CtfsReader): uint16 =
  ## The ``meta.dat`` flag word, or 0 when the container has no readable
  ## one.
  ##
  ## Reads the fixed header directly — magic, then the two flag bytes at
  ## offset 6 — rather than going through ``parseCtfsMetaDat``, because
  ## the flag word's position is fixed by the header across every schema
  ## version while that parser accepts one specific version. The caller
  ## needs one bit that selects a ``paths.dat`` record layout, and a
  ## version this parser has not been taught about must not turn into a
  ## silently mis-framed path list.
  const Magic: array[4, byte] = [byte 0x43, 0x54, 0x4D, 0x44]
  var data: string
  try:
    data = reader.readCtfsFile("meta.dat")
  except CatchableError:
    return 0
  if data.len < 8:
    return 0
  for i in 0 ..< 4:
    if byte(data[i].ord) != Magic[i]:
      return 0
  uint16(data[6].ord) or (uint16(data[7].ord) shl 8)

type
  RecordTable = object
    ## A Variable-Size Record Table -- ``<table>.dat`` and ``<table>.off``
    ## (``codetracer-trace-format-spec`` ``internal-files.md``
    ## §"Variable-Size Record Table") -- whose offsets ``readRecordTable``
    ## has checked against its data: record ``i`` is
    ## ``dat[offsets[i] ..< offsets[i + 1]]``, for ``i`` below
    ## ``offsets.len - 1``.
    dat: string
    offsets: seq[uint64]

proc checkedRecordOffsets(table, offBytes: string,
    dataLen: int): seq[uint64] =
  ## The entries of ``<table>.off``, checked against the length of
  ## ``<table>.dat`` the way the format requires a reader to check them
  ## (``internal-files.md`` §"Variable-Size Record Table"): a table of ``N``
  ## records has ``N + 1`` little-endian u64 entries, the first is ``0``,
  ## none is less than the one before it, and the last is the data file's
  ## length. An empty table is the single entry ``0`` over an empty data
  ## file.
  ##
  ## Raises ``ValueError`` naming ``<table>.off`` and the rule it breaks.
  ## Every entry is compared with the data length BEFORE anything converts
  ## it to an ``int``, so an offset past the data -- however large -- is a
  ## refusal and never a ``RangeDefect``.
  ##
  ## Equality of the last offset with the data length is the rule for a
  ## finished table. While a writer is still appending, a reader following
  ## the table can see the data run ahead of the last offset (the same
  ## section, "Appending while a reader follows"), but the importer reads a
  ## finished recording, and nothing it is given says that a table is still
  ## growing, so it does not infer that from extra bytes.
  let offName = table & ".off"
  let datName = table & ".dat"
  if offBytes.len == 0 or offBytes.len mod 8 != 0:
    raise newException(ValueError,
      offName & ": length " & $offBytes.len & " is not a non-empty " &
      "multiple of 8 bytes; an offset table holds one u64 per record plus " &
      "the data length, and an empty table is the single offset 0")
  let count = offBytes.len div 8
  result = newSeq[uint64](count)
  for i in 0 ..< count:
    let value = readU64Le(offBytes, i * 8)
    if i == 0 and value != 0:
      raise newException(ValueError,
        offName & ": the first offset is " & $value & ", not 0")
    if i > 0 and value < result[i - 1]:
      raise newException(ValueError,
        offName & ": offset " & $i & " (" & $value & ") is less than offset " &
        $(i - 1) & " (" & $result[i - 1] & "); offsets never decrease")
    if value > uint64(dataLen):
      raise newException(ValueError,
        offName & ": offset " & $i & " (" & $value & ") is past the end of " &
        datName & " (" & $dataLen & " bytes)")
    result[i] = value
  if result[^1] != uint64(dataLen):
    raise newException(ValueError,
      offName & ": the last offset is " & $result[^1] & ", but " & datName &
      " is " & $dataLen & " bytes long; a finished table's last offset is " &
      "its data length")

proc readRecordTable(reader: CtfsReader, table: string): Option[RecordTable] =
  ## ``<table>.dat`` and ``<table>.off`` read as the one table they are, or
  ## ``none`` when the container carries NEITHER member -- the one case that
  ## means "no such table".
  ##
  ## Raises ``ValueError`` for a container that carries one member without
  ## the other (naming both: the format requires a reader to refuse it
  ## rather than read the missing half as empty, ``internal-files.md``
  ## §"Interning Tables"), for a member that is present but cannot be read
  ## (``readCtfsFile`` names it), and for an offset file that breaks a rule
  ## of ``checkedRecordOffsets``.
  proc incomplete(missing, carried: string): ref ValueError =
    newException(ValueError,
      missing & " missing from a container that carries " & carried &
      ": the two are one table, carried together or not at all")

  let datName = table & ".dat"
  let offName = table & ".off"
  let hasDat = reader.hasEntry(datName)
  let hasOff = reader.hasEntry(offName)
  if not hasDat and not hasOff:
    return none(RecordTable)
  if not hasOff:
    raise incomplete(offName, datName)
  if not hasDat:
    raise incomplete(datName, offName)
  let dat = reader.readCtfsFile(datName)
  let offsets = checkedRecordOffsets(table, reader.readCtfsFile(offName),
    dat.len)
  some(RecordTable(dat: dat, offsets: offsets))

proc extractInterningTablePaths(reader: CtfsReader): seq[string] =
  ## Decode the interning-table path list (``paths.dat`` +
  ## ``paths.off``) written by the current trace writer
  ## (``codetracer-trace-format-nim``'s ``InterningTable`` /
  ## ``VariableRecordTable``).
  ##
  ## Layout:
  ##   * ``paths.off`` — a FixedRecordTable of ``N+1`` little-endian u64
  ##     cumulative byte offsets into ``paths.dat`` (offset[0] is always
  ##     0; offset[i+1] - offset[i] is the length of record ``i``).
  ##   * ``paths.dat`` — the record bytes, concatenated. Which SHAPE a
  ##     record is in is decided by ``meta.dat``, never by inspecting the
  ##     bytes (the shapes' byte spaces overlap):
  ##       * bare UTF-8 path bytes — the default;
  ##       * ``path_len + path_bytes + line_count`` when bit 14
  ##         (``FLAG_HAS_LINE_COUNT_TABLE``) is set;
  ##       * ``path_len + path_bytes + line_count + line_lengths`` when
  ##         bit 4 (``FLAG_HAS_COLUMN_AWARE_STEPS``) is set.
  ##
  ## Returns one path per record, in record order, so element ``i`` is the
  ## path whose path id is ``i``.  No record is ever skipped: an empty path is
  ## ``""`` at its own id, and a record that cannot be decoded raises.  A
  ## skipped record would move every later path to the id below its own
  ## (``codetracer-trace-format-spec`` ``internal-files.md`` §"Variable-Size
  ## Record Table": record ``i`` is the bytes from ``offset[i]`` to
  ## ``offset[i+1]``, however few), and the Rust reader of the same table,
  ## ``InterningTables::read_source_paths``, likewise answers one entry per
  ## record or refuses the table.
  ##
  ## Returns an empty seq when the container carries neither ``paths.dat``
  ## nor ``paths.off`` (it then names no source path) and for a valid empty
  ## table. Raises ``ValueError`` (``readRecordTable``) for a container that
  ## carries one of the two without the other, for a member that cannot be
  ## read, and for an offset table that is malformed or does not end at the
  ## data's length: a damaged path table is refused, never read as "no
  ## paths" or as the records it still describes.
  result = @[]
  let table = reader.readRecordTable("paths")
  if table.isNone:
    return @[]
  let datBytes = table.get.dat
  let offsets = table.get.offsets
  let offsetCount = offsets.len
  # Bits 4 and 14 each frame the record; they are mutually exclusive, and
  # a writer that sets both is rejected upstream. Both put the path bytes
  # behind a varint length, so one branch strips the framing for either.
  const FlagHasColumnAwareSteps: uint16 = 0x10
  const FlagHasLineCountTable: uint16 = 0x4000
  let flags = reader.metaDatFlagWord()
  let framed = (flags and (FlagHasColumnAwareSteps or FlagHasLineCountTable)) != 0
  for i in 0 ..< offsetCount - 1:
    let startOff = int(offsets[i])
    let endOff = int(offsets[i + 1])
    if startOff > endOff or endOff > datBytes.len:
      raise newException(ValueError, "CTFS paths.dat offset out of range")
    if endOff > startOff:
      if framed:
        # `path_len` varint, then exactly that many path bytes. The
        # trailing `line_count` (and, for bit 4, the per-line table) sizes
        # the file's slot in the position space and is not part of the
        # path; appending the whole record here is what put a length
        # prefix and a binary tail inside every path string.
        var pos = startOff
        var pathLen: uint64 = 0
        var shift: uint32 = 0
        var ok = false
        while pos < endOff:
          let b = byte(datBytes[pos].ord)
          pos += 1
          if shift >= 64:
            break
          pathLen = pathLen or (uint64(b and 0x7f) shl shift)
          if (b and 0x80) == 0:
            ok = true
            break
          shift += 7
        if not ok or pos + int(pathLen) > endOff:
          raise newException(ValueError,
            "CTFS paths.dat record " & $i & ": path_len " & $pathLen &
            " extends past the record. meta.dat flags 0x" & toHex(flags, 4) &
            " declare a framed record layout")
        result.add datBytes[pos ..< pos + int(pathLen)]
      else:
        result.add datBytes[startOff ..< endOff]
    elif framed:
      # A framed record is never empty: even an empty path is written as a
      # zero `path_len` followed by the mandatory `line_count`.  A record of
      # no bytes is therefore damage, and it is refused like any other
      # record that cannot be decoded (the Rust reader refuses it too).
      # Skipping it would renumber every later path.
      raise newException(ValueError,
        "CTFS paths.dat record " & $i & " is empty, but meta.dat flags 0x" &
        toHex(flags, 4) & " declare a framed record layout, in which every " &
        "record carries at least its path_len and line_count")
    else:
      # A bare record of no bytes is the empty path, and it keeps its path
      # id: the entry stays in the list as "" so that every later path keeps
      # its own id.  Nothing is materialized for it (it names no file).
      result.add ""

proc materializeCtfsSources*(ctFilePath, outputFolder: string): bool =
  ## Extract source metadata from a CTFS .ct file into the runtime
  ## trace-folder layout consumed by the current frontend: a sibling
  ## ``paths.json`` (M-REC-1.5: previously named ``trace_paths.json``)
  ## plus a ``files/`` subdirectory.  The CTFS container itself is the
  ## source of truth for both — this proc just unpacks it so the
  ## existing frontend wiring keeps working without a full FFI reader.
  ##
  ## Returns whether a ``paths.json`` sidecar was written.  ``false`` means
  ## only that the container OPENED and names no sources.
  ##
  ## Raises ``ValueError`` (``IOError`` / ``OSError`` for an unreadable file)
  ## when the container cannot be opened or is refused — an unreadable
  ## container version, a bad header — carrying ``openCtfs``'s message, which
  ## names the field it refuses on (``codetracer-trace-format-spec``
  ## ``ctfs-container.md``: "A reader must name the field it is refusing on").
  ## That used to be swallowed into ``false``, which no caller could tell
  ## from "no sources", so the reason never reached the user (codetracer-pm
  ## issue ``2026-10-04-ct-importer-turns-a-container-refusal-into-false.md``).
  ## Failures decoding individual members of a container that DID open are
  ## still reported as ``ct host: warning:`` lines rather than raised: the
  ## trace stays usable without them.
  let reader = openCtfs(ctFilePath)

  var paths: seq[string] = @[]
  # NOTE: two different files are called ``paths.json`` in this proc. The one
  # written to ``outputFolder`` is the SIDECAR the frontend reads to build the
  # filesystem jstree, and it stays. The container-INTERNAL ``paths.json`` that
  # used to be read here first is the retired legacy metadata sidecar, and is
  # gone — recorded paths come from ``paths.dat`` or ``meta.dat`` below.
  # A recorded container carries its source paths in the binary
  # ``paths.dat`` + ``paths.off`` interning table. Decode it so the frontend
  # gets a ``paths.json`` sidecar and the bundled ``files/`` payload is
  # materialised below.
  if not result:
    try:
      let interningPaths = extractInterningTablePaths(reader)
      if interningPaths.len > 0:
        paths = interningPaths
        writeFile(outputFolder / "paths.json", $(%paths))
        result = true
    except CatchableError as e:
      echo "ct host: warning: failed to decode CTFS paths.dat: ", e.msg

  # A ``trace_paths.json`` sidecar already in ``outputFolder`` (written by
  # the local manifest importer to surface request-details JSON files
  # alongside the recorded source) is merged in after the recorded paths;
  # without the merge ``normalizeImportedTracePaths`` would drop it, because
  # it prefers ``paths.json`` whenever that exists.  ``meta.dat`` contributes
  # nothing: it carries no path list (``internal-files.md`` §"``meta.dat``
  # carries no path list").
  block:
    let sidecarPath = outputFolder / "trace_paths.json"
    if fileExists(sidecarPath):
      try:
        var merged = paths
        var seen = toHashSet(paths)
        let sidecarJson = parseJson(readFile(sidecarPath))
        if sidecarJson.kind == JArray:
          for node in sidecarJson:
            if node.kind == JString:
              let p = node.getStr()
              if p.len > 0 and p notin seen:
                merged.add p
                seen.incl p
        if merged.len > 0:
          paths = merged
          writeFile(outputFolder / "paths.json", $(%paths))
          result = true
      except CatchableError as e:
        echo "ct host: warning: failed to merge trace_paths.json: ", e.msg

  try:
    let filemapPaths = extractFilemapSources(reader, outputFolder)
    if filemapPaths.len > 0:
      paths = concat(paths, filemapPaths)
      writeFile(outputFolder / "paths.json", $(%paths))
      result = true
  except CatchableError as e:
    echo "ct host: warning: failed to extract CTFS portable sources: ", e.msg

proc decodeVarintFromString(data: string, pos: var int): uint64 =
  ## Decode a single LEB128 unsigned varint at ``pos`` in ``data``.
  result = 0
  var shift = 0
  while pos < data.len:
    let b = data[pos].ord
    inc pos
    result = result or (uint64(b and 0x7f) shl shift)
    if (b and 0x80) == 0:
      return
    shift += 7
    if shift >= 64:
      raise newException(ValueError, "meta.dat varint overflow")
  raise newException(ValueError, "meta.dat truncated varint")

proc readVarStringFromMetaDat(data: string, pos: var int): string =
  let len = int(decodeVarintFromString(data, pos))
  if pos + len > data.len:
    raise newException(ValueError, "meta.dat truncated string")
  result = data[pos ..< pos + len]
  pos += len

proc parseCtfsMetaDat(data: string): CtfsMetaDat =
  ## Parse the ``meta.dat`` payload at ``SupportedMetaDatVersion``.  Only
  ## the fields the importer consumes are decoded; the remainder of the
  ## block is left untouched.  ``paths`` is left empty: ``meta.dat``
  ## carries no path list, and ``readCtfsMetaDat`` fills it from
  ## ``paths.dat``.
  ##
  ## Wire format reference:
  ## ``codetracer-trace-format-nim/src/codetracer_trace_writer/meta_dat.nim``
  ## (the canonical Nim writer).  This is a tightly-scoped reader
  ## sufficient for M-REC-1.5; if more fields ever need surfacing here,
  ## consider promoting the body to the shared trace-format-nim package.
  const Magic: array[4, byte] = [byte 0x43, 0x54, 0x4D, 0x44]
  const FlagHasMcrFields: uint16 = 1
  const FlagHasReplayLaunchFields: uint16 = 2
  const FlagHasLayoutSnapshot: uint16 = 4
  const FlagHasTraceFilterProvenance: uint16 = 8

  if data.len < 6:
    raise newException(ValueError, "meta.dat too short")
  for i in 0 ..< 4:
    if byte(data[i].ord) != Magic[i]:
      raise newException(ValueError, "meta.dat: bad magic")
  let version = uint16(data[4].ord) or (uint16(data[5].ord) shl 8)
  if version != SupportedMetaDatVersion:
    let detail =
      if version <= LastShiftedGlobalIndexVersion:
        " — its step addresses use the superseded global_position_index " &
        "packing (prefix_sums[file_id] + line), which the current decode " &
        "reads one line high"
      else:
        ""
    let refusal = newException(TraceFormatVersionRefused,
      "meta.dat: version " & $version & " is not readable: this reader " &
      "reads version " & $SupportedMetaDatVersion & " only" & detail &
      ". Re-record the trace")
    refusal.part = "meta.dat"
    refusal.found = int(version)
    refusal.readable = @[int(SupportedMetaDatVersion)]
    raise refusal
  if data.len < 12:
    raise newException(ValueError,
      "meta.dat: a version " & $SupportedMetaDatVersion & " header is 12 " &
      "bytes, but this one is " & $data.len)
  let flags = uint16(data[6].ord) or (uint16(data[7].ord) shl 8)
  let flagsExt = uint32(data[8].ord) or (uint32(data[9].ord) shl 8) or
    (uint32(data[10].ord) shl 16) or (uint32(data[11].ord) shl 24)
  let unknownExt = flagsExt and (not KnownExtFlags)
  if unknownExt != 0:
    raise newException(ValueError,
      "meta.dat: unknown extended flag bits set: 0x" &
      toHex(BiggestInt(unknownExt), 8))
  let bodyStart = 12

  var pos = bodyStart
  let recordingId = readVarStringFromMetaDat(data, pos)
  if recordingId.len != 36:
    raise newException(ValueError,
      "meta.dat: invalid recording_id (length " & $recordingId.len & ")")

  let program = readVarStringFromMetaDat(data, pos)
  # The count is recording content: a string is at least its one-byte
  # length, so a count past the bytes left is refused before it sizes an
  # allocation (newSeqOfCap would ask for count * sizeof(string)).
  let argsCountRaw = decodeVarintFromString(data, pos)
  if argsCountRaw > uint64(max(0, data.len - pos)):
    raise newException(ValueError,
      "meta.dat: args_count is " & $argsCountRaw & ", but only " &
      $(data.len - pos) & " byte(s) are left")
  let argsCount = int(argsCountRaw)
  var args = newSeqOfCap[string](argsCount)
  for _ in 0 ..< argsCount:
    args.add readVarStringFromMetaDat(data, pos)
  let workdir = readVarStringFromMetaDat(data, pos)
  discard readVarStringFromMetaDat(data, pos)  # recorder_id (unused here)

  # The MCR/replay-launch/layout-snapshot/trace-filter blocks are skipped:
  # callers in ct/host don't need them.  We still keep this proc resilient
  # by short-circuiting once the required fields are decoded.
  discard flags
  discard FlagHasMcrFields
  discard FlagHasReplayLaunchFields
  discard FlagHasLayoutSnapshot
  discard FlagHasTraceFilterProvenance

  CtfsMetaDat(
    recordingId: recordingId,
    program: program,
    workdir: workdir,
    args: args,
  )

proc readCtfsMetaDat*(ctFilePath: string): CtfsMetaDat =
  ## Read and parse the canonical ``meta.dat`` from a CTFS ``.ct`` file.
  ## Raises ``ValueError`` if the file cannot be opened, the internal
  ## ``meta.dat`` entry is absent, the payload fails to parse, or the path
  ## table (``paths.dat`` + ``paths.off``) is incomplete or malformed
  ## (``extractInterningTablePaths``).
  let reader = openCtfs(ctFilePath)
  let data = reader.readCtfsFile("meta.dat")
  if data.len == 0:
    raise newException(ValueError,
      "meta.dat missing or empty in " & ctFilePath)
  result = parseCtfsMetaDat(data)
  result.paths = extractInterningTablePaths(reader)
