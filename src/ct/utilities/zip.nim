import streams, std/[algorithm, os, sets, strutils]
from std/unicode import nil
import zip/[zipfiles, libzip]
when defined(posix):
  import std/posix except mkdtemp
  import ../../common/posix_mkdtemp
  var O_NOFOLLOW_ZIP {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  proc c_rename(source, dest: cstring): cint {.importc: "rename", header: "<stdio.h>".}
else:
  import std/tempfiles

# ---------------------------------------------------------------------------
# Store-only (ZIP_CM_STORE) writer
# ---------------------------------------------------------------------------

const
  Zip32Max = 0xFFFF_FFFF'i64
  StoreChunk = 1 shl 20

proc makeCrcTable(): array[256, uint32] =
  for n in 0 .. 255:
    var c = uint32(n)
    for _ in 0 .. 7:
      c = if (c and 1'u32) != 0: 0xEDB88320'u32 xor (c shr 1) else: c shr 1
    result[n] = c

const CrcTable = makeCrcTable()

proc crcUpdate(crc: uint32; buf: openArray[char]; len: int): uint32 =
  result = crc
  for i in 0 ..< len:
    result = CrcTable[int((result xor uint32(ord(buf[i]))) and 0xFF'u32)] xor
             (result shr 8)

proc fileCrc32(path: string): uint32 =
  var f = open(path, fmRead)
  defer: f.close()
  var buf = newString(StoreChunk)
  var crc = 0xFFFF_FFFF'u32
  while true:
    let n = f.readBuffer(addr buf[0], StoreChunk)
    if n <= 0: break
    crc = crcUpdate(crc, buf, n)
  crc xor 0xFFFF_FFFF'u32

proc put16(s: var string; v: int) =
  s.add char(v and 0xFF)
  s.add char((v shr 8) and 0xFF)

proc put32(s: var string; v: int64) =
  for i in 0 .. 3: s.add char(int((v shr (8 * i)) and 0xFF))

proc put64(s: var string; v: int64) =
  for i in 0 .. 7: s.add char(int((v shr (8 * i)) and 0xFF))

proc writeStoredZip*(source, output: string;
                     onProgress: proc(progressPercent: int) = nil;
                     zip64At = Zip32Max) =
  ## Every regular file under `source`, stored uncompressed under its path
  ## relative to `source` (`/`-separated), in `walkDirRec` order.
  ##
  ## `zip64At` is the size/offset at which an entry, and the archive's end
  ## records, switch to their ZIP64 form. It is `Zip32Max` (the format's own
  ## limit) for every production caller; it is a parameter so `zip_test.nim`
  ## can drive the ZIP64 layout with small files instead of 4 GiB fixtures.
  ## Writing ZIP64 records below the limit is legal: a reader takes the
  ## 0xFFFFFFFF sentinels as "see the extra field".
  type Entry = object
    name: string
    size, offset: int64
    crc: uint32
  var files: seq[string] = @[]
  var totalSize: int64 = 0
  for file in walkDirRec(source):
    files.add file
    totalSize += getFileSize(file)

  var outF: File
  if not outF.open(output, fmWrite):
    raise newException(IOError, "Failed to open ZIP: " & output)
  defer: outF.close()

  var entries: seq[Entry] = @[]
  var offset: int64 = 0
  var written: int64 = 0
  var lastPercentSent = 0
  var buf = newString(StoreChunk)
  for file in files:
    let name = file.relativePath(source).replace('\\', '/')
    let size = getFileSize(file)
    let crc = fileCrc32(file)
    let big = size >= zip64At
    var h = ""
    h.put32 0x04034b50
    h.put16(if big: 45 else: 20)          # version needed
    h.put16 0x0800                        # flags: UTF-8 name
    h.put16 0                             # method: stored
    h.put16 0; h.put16 0x21               # mod time / date (1980-01-01)
    h.put32 int64(crc)
    h.put32(if big: Zip32Max else: size)  # compressed size
    h.put32(if big: Zip32Max else: size)  # uncompressed size
    h.put16 name.len
    h.put16(if big: 20 else: 0)
    h.add name
    if big:
      h.put16 0x0001; h.put16 16
      h.put64 size; h.put64 size
    outF.write h
    var inF = open(file, fmRead)
    while true:
      let n = inF.readBuffer(addr buf[0], StoreChunk)
      if n <= 0: break
      if outF.writeBuffer(addr buf[0], n) != n:
        inF.close()
        raise newException(IOError, "short write to ZIP: " & output)
    inF.close()
    entries.add Entry(name: name, size: size, offset: offset, crc: crc)
    offset += int64(h.len) + size
    written += size
    if onProgress != nil and totalSize > 0:
      let percent = int(written * 100 div totalSize)
      if percent > lastPercentSent:
        onProgress(percent)
        lastPercentSent = percent

  let cdStart = offset
  var cd = ""
  for e in entries:
    let bigSize = e.size >= zip64At
    let bigOff = e.offset >= zip64At
    var extra = ""
    if bigSize: extra.put64 e.size; extra.put64 e.size
    if bigOff: extra.put64 e.offset
    cd.put32 0x02014b50
    cd.put16 0x031E                       # made by: Unix, 3.0
    cd.put16(if extra.len > 0: 45 else: 20)
    cd.put16 0x0800
    cd.put16 0
    cd.put16 0; cd.put16 0x21
    cd.put32 int64(e.crc)
    cd.put32(if bigSize: Zip32Max else: e.size)
    cd.put32(if bigSize: Zip32Max else: e.size)
    cd.put16 e.name.len
    cd.put16(if extra.len > 0: extra.len + 4 else: 0)
    cd.put16 0                            # comment length
    cd.put16 0                            # disk number
    cd.put16 0                            # internal attributes
    cd.put32 int64(0o100644) shl 16       # external: regular file, 0644
    cd.put32(if bigOff: Zip32Max else: e.offset)
    cd.add e.name
    if extra.len > 0:
      cd.put16 0x0001; cd.put16 extra.len
      cd.add extra
  outF.write cd
  let cdSize = int64(cd.len)
  var tail = ""
  let zip64 = entries.len >= 0xFFFF or cdStart >= zip64At or cdSize >= zip64At
  if zip64:
    let eocd64At = cdStart + cdSize
    tail.put32 0x06064b50
    tail.put64 44
    tail.put16 45; tail.put16 45
    tail.put32 0; tail.put32 0
    tail.put64 entries.len; tail.put64 entries.len
    tail.put64 cdSize; tail.put64 cdStart
    tail.put32 0x07064b50
    tail.put32 0; tail.put64 eocd64At; tail.put32 1
  tail.put32 0x06054b50
  tail.put16 0; tail.put16 0
  tail.put16(if zip64: 0xFFFF else: entries.len)
  tail.put16(if zip64: 0xFFFF else: entries.len)
  tail.put32(if zip64: Zip32Max else: cdSize)
  tail.put32(if zip64: Zip32Max else: cdStart)
  tail.put16 0
  outF.write tail
  if onProgress != nil and lastPercentSent < 100:
    onProgress(100)

proc zipFolder*(source, output: string,
                onProgress: proc(progressPercent: int) = nil,
                storeOnly: bool = false) =
  ## Zip the contents of `source` into the archive at `output`.
  ##
  ## When `storeOnly` is true, files are stored without compression
  ## (ZIP_CM_STORE / ``zip -0``). This is useful for CTFS .ct files that
  ## are already internally compressed — wrapping them in a deflate zip
  ## would waste CPU on redundant compression with negligible size
  ## reduction.
  ##
  ## The store-only path is written HERE, not by libzip: the bundled
  ## `zip/zipfiles` exposes no per-file compression setting, and the
  ## alternative this used to take -- shelling out to an external ``zip -0``
  ## -- made `ct` depend on a binary that neither the dev shell nor the
  ## packaged app provides (`zip -0 failed (exit 127): zip: command not
  ## found`). A stored entry is a header, the bytes and a CRC-32, so the
  ## writer is small; it emits ZIP64 records when a size or offset needs
  ## them, as `zip` did.
  if storeOnly:
    writeStoredZip(source, output, onProgress)
    return

  var zip: ZipArchive

  var totalSize: int64 = 0
  var totalWritten: int64 = 0
  var lastPercentSent = 0
  for file in walkDirRec(source):
    totalSize += getFileSize(file)

  for file in walkDirRec(source):
    totalWritten += getFileSize(file)
    if not zip.open(output, fmReadWrite):
      raise newException(IOError, "Failed to open ZIP: " & source)

    # Entry names are always `/`-separated (APPNOTE 4.4.17.1), on every OS.
    let relPath = file.relativePath(source).replace('\\', '/')
    let fileStream = newFileStream(file, fmRead)
    zip.addFile(relPath, fileStream)
    zip.close()
    fileStream.close()

    if onProgress != nil:
      let percent = int(totalWritten * 100 div totalSize)
      if percent > lastPercentSent:
        onProgress(percent)
        lastPercentSent = percent

# ---------------------------------------------------------------------------
# Reading an archive someone else made
# ---------------------------------------------------------------------------
#
# An archive handed to `ct import` or downloaded by `ct download` is checked as
# a whole before anything is written (`readArchiveEntries`, `checkArchive`):
#
# * every entry resolves inside the target folder. A backslash in a stored
#   name is read as a separator, as archives made on Windows store them, and
#   every rule below applies to the name after that conversion: a relative
#   name, at most `MaxEntryNameBytes` long, whose segments are not empty, `.`
#   or `..`, are at most `MaxSegmentBytes` long, do not end in `.` or a space,
#   and hold no colon or control character (on Windows, no segment is a
#   reserved device name or holds a character Windows does not allow in a
#   name either: `windowsSegmentProblem`);
# * no entry is a symbolic link or any other special file (the Unix mode a
#   Unix-made entry carries), and no entry is encrypted;
# * no two entries share a name (after the conversion, and also when compared
#   case-insensitively) and no file name is also used as a directory. Case is
#   compared with the Unicode simple lower-case mapping (`std/unicode`'s
#   `toLower`), without normalisation: two names that differ only in their
#   Unicode normal form (NFC and NFD, as macOS writes names) or only under full
#   case folding (`ß` and `ss`) count as two names;
# * the number of entries, the size of the central directory and the sum of
#   the entries' declared sizes stay within `ArchiveLimits`. The unpacked size
#   is limited to `DefaultMaxUnpackedBytes` (8 GiB) unless
#   `$CODETRACER_MAX_UNPACKED_BYTES` names another number of bytes.
#
# The names, sizes and types come from the archive's central directory, read
# here (ZIP64 included) rather than from libzip, whose `zip_stat` layout the
# bundled binding does not match. Extraction then goes through libzip entry by
# entry (opened with ZIP_CHECKCONS, so local headers must agree with the
# central directory), checks that libzip names each entry exactly as the
# central directory does, and counts the bytes it writes: an entry that yields
# more than its declared size, or a total past the limit, stops the
# extraction.
#
# Everything is unpacked into a new private folder first: inside the target
# folder when it exists, beside it when it does not, so that every move after
# it is a rename on one file system. Only when every entry is complete are the
# unpacked top-level entries moved into the target folder, all or none
# (`moveIntoPlace`), replacing what is there under the same name; on any
# failure the private folder is removed and the target folder is as it was. Every failure is reported as
# `ArchiveRefused`; when even putting the target folder back as it was fails,
# as `UnpackIncomplete`, whose message names what is where.
#
# Format reference: PKWARE APPNOTE.TXT 6.3.10, sections 4.3.12 (central
# directory header), 4.3.14-4.3.16 (ZIP64 and end of central directory) and
# 4.4.2 (version made by / external attributes),
# https://pkware.cachefly.net/webdocs/casestudies/APPNOTE.TXT

type
  ArchiveRefused* = object of IOError
    ## The archive was refused, or could not be unpacked; nothing of it was
    ## kept, unless it is an `UnpackIncomplete`.

  UnpackIncomplete* = object of ArchiveRefused
    ## Moving the unpacked entries into an existing folder failed partway,
    ## and the folder could not be put back as it was either. The message
    ## names the archive's entries left in it and the folder that keeps its
    ## earlier entries.

  ArchiveLimits* = object
    maxEntries*: int
    maxUnpackedBytes*: int64

  ArchiveEntry* = object
    name*: string          ## `/`-separated: as stored, with `\` read as `/`
    rawName*: string       ## exactly as stored
    isDir*: bool
    uncompressedSize*: int64

const
  DefaultMaxArchiveEntries* = 200_000
  DefaultMaxUnpackedBytes* = 8'i64 * 1024 * 1024 * 1024
    ## 8 GiB: the most an archive may unpack to, unless
    ## `MaxUnpackedBytesSetting` names another limit.
  MaxUnpackedBytesSetting* = "CODETRACER_MAX_UNPACKED_BYTES"
    ## The environment variable that sets `defaultArchiveLimits`'s unpacked-size
    ## limit: a whole number of bytes, at least 1 (for a larger trace, a
    ## larger number).
  MaxEntryNameBytes* = 4096
  MaxSegmentBytes* = 255
  CentralHeaderBytes = 46
  EocdSig = 0x06054b50'u32
  Zip64EocdSig = 0x06064b50'u32
  Zip64LocatorSig = 0x07064b50'u32
  CentralSig = 0x02014b50'u32
  HostUnix = 3
  HostMacOsX = 19
  ModeTypeMask = 0o170000
  ModeRegular = 0o100000
  ModeDirectory = 0o040000
  ZipFlEncRaw = 64'i32    ## libzip's ZIP_FL_ENC_RAW: the name's bytes as stored
  ExtractChunk = 64 * 1024
  WindowsReservedNames = ["con", "prn", "aux", "nul", "conin$", "conout$", "clock$",
    "com0", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9",
    "com¹", "com²", "com³",
    "lpt0", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9",
    "lpt¹", "lpt²", "lpt³"]
    ## Lower case. The device names of
    ## https://learn.microsoft.com/en-us/windows/win32/fileio/naming-a-file
    ## (COM and LPT with the digits 0-9 and the superscripts 1-3), and the
    ## console's CONIN$ and CONOUT$ and the old CLOCK$.
  WindowsForbiddenChars = {'<', '>', '"', '|', '?', '*'}
    ## Not allowed in a Windows file name (the colon, the separators and the
    ## control characters are refused on every system).

proc refuseArchive(path, why: string) {.noreturn.} =
  raise newException(ArchiveRefused,
    "Refusing to unpack " & path & ": " & why & "; nothing was written.")

proc defaultArchiveLimits*(): ArchiveLimits =
  ## The limits `ct import` and `ct download` unpack with: at most
  ## `DefaultMaxArchiveEntries` entries, and at most `DefaultMaxUnpackedBytes`
  ## bytes or the number of bytes `$CODETRACER_MAX_UNPACKED_BYTES` names.
  ## Raises `ArchiveRefused` when that variable is set to anything but a whole
  ## number of bytes of at least 1.
  result = ArchiveLimits(maxEntries: DefaultMaxArchiveEntries,
                         maxUnpackedBytes: DefaultMaxUnpackedBytes)
  let setting = getEnv(MaxUnpackedBytesSetting).strip()
  if setting.len > 0:
    if setting.len > 18 or not setting.allCharsInSet(Digits) or
       parseBiggestInt(setting) < 1:
      raise newException(ArchiveRefused, "Refusing to unpack: $" &
        MaxUnpackedBytesSetting & " must be a whole number of bytes, at least 1, not " &
        setting.escape & "; nothing was written.")
    result.maxUnpackedBytes = parseBiggestInt(setting).int64

proc unpackedLimitText(limits: ArchiveLimits): string =
  ## Why an archive is refused for its unpacked size, naming the limit.
  "it unpacks to more than its limit of " & $limits.maxUnpackedBytes &
    " bytes ($" & MaxUnpackedBytesSetting & " sets another limit)"

type DirectoryDamaged = object of CatchableError

proc le(data: string, at, n: int): uint64 =
  if at < 0 or at + n > data.len:
    raise newException(DirectoryDamaged, "its central directory is truncated")
  for i in countdown(n - 1, 0):
    result = (result shl 8) or uint64(ord(data[at + i]))

proc readSpan(f: File, at: int64, n: int): string =
  result = newString(n)
  f.setFilePos(at)
  if n > 0 and f.readBuffer(addr result[0], n) != n:
    raise newException(DirectoryDamaged, "it is truncated")

proc readEntries(zipPath: string, f: File, limits: ArchiveLimits): seq[ArchiveEntry] =
  let size = f.getFileSize()
  if size < 22:
    refuseArchive(zipPath, "it is not a ZIP archive")
  let tailLen = int(min(size, 22'i64 + 0xFFFF))
  let tailAt = size - tailLen
  let tail = readSpan(f, tailAt, tailLen)
  var eocd = -1
  for i in countdown(tailLen - 22, 0):
    if le(tail, i, 4) == EocdSig and i + 22 + int(le(tail, i + 20, 2)) == tailLen:
      eocd = i
      break
  if eocd < 0:
    refuseArchive(zipPath, "it has no end of central directory record")
  var
    disk = le(tail, eocd + 4, 2)
    cdDisk = le(tail, eocd + 6, 2)
    count = le(tail, eocd + 10, 2)
    cdSize = le(tail, eocd + 12, 4)
    cdAt = le(tail, eocd + 16, 4)
  if count == 0xFFFF or cdSize == 0xFFFF_FFFF'u64 or cdAt == 0xFFFF_FFFF'u64:
    let locAt = eocd - 20
    if locAt < 0 or le(tail, locAt, 4) != Zip64LocatorSig:
      refuseArchive(zipPath, "its ZIP64 end record is missing")
    if le(tail, locAt + 16, 4) != 1:
      refuseArchive(zipPath, "it spans several disks")
    let z64At = le(tail, locAt + 8, 8)
    if size < 56 or z64At > uint64(size - 56):
      refuseArchive(zipPath, "its ZIP64 end record lies outside the file")
    let z = readSpan(f, int64(z64At), 56)
    if le(z, 0, 4) != Zip64EocdSig:
      refuseArchive(zipPath, "its ZIP64 end record is damaged")
    disk = le(z, 16, 4)
    cdDisk = le(z, 20, 4)
    count = le(z, 32, 8)
    cdSize = le(z, 40, 8)
    cdAt = le(z, 48, 8)
  if disk != 0 or cdDisk != 0:
    refuseArchive(zipPath, "it spans several disks")
  if count > uint64(limits.maxEntries):
    refuseArchive(zipPath, "it has " & $count & " entries, more than " &
      $limits.maxEntries)
  if cdAt > uint64(size) or cdSize > uint64(size) - cdAt:
    refuseArchive(zipPath, "its central directory lies outside the file")
  # Each header is 46 bytes plus a name of at most MaxEntryNameBytes, and its
  # extra field and comment of at most 64 KiB each.
  if cdSize > count * uint64(CentralHeaderBytes + MaxEntryNameBytes + 2 * 0xFFFF):
    refuseArchive(zipPath, "its central directory is larger than its entries need")
  let cd = readSpan(f, int64(cdAt), int(cdSize))
  var at = 0
  for n in 0 ..< int(count):
    if le(cd, at, 4) != CentralSig:
      refuseArchive(zipPath, "its central directory is damaged")
    let madeBy = int(le(cd, at + 4, 2))
    let flags = le(cd, at + 8, 2)
    var usize = le(cd, at + 24, 4)
    let nameLen = int(le(cd, at + 28, 2))
    let extraLen = int(le(cd, at + 30, 2))
    let commentLen = int(le(cd, at + 32, 2))
    let external = le(cd, at + 38, 4)
    let nameAt = at + CentralHeaderBytes
    if nameAt + nameLen + extraLen + commentLen > cd.len:
      refuseArchive(zipPath, "its central directory is truncated")
    let rawName = cd[nameAt ..< nameAt + nameLen]
    let name = rawName.replace('\\', '/')
    if usize == 0xFFFF_FFFF'u64:
      # The ZIP64 extended information field (header 0x0001) holds the sizes
      # that did not fit; the uncompressed size comes first (APPNOTE 4.5.3).
      var e = nameAt + nameLen
      let extraEnd = e + extraLen
      var found = false
      while e + 4 <= extraEnd:
        let id = le(cd, e, 2)
        let len = int(le(cd, e + 2, 2))
        if e + 4 + len > extraEnd: break
        if id == 1 and len >= 8:
          usize = le(cd, e + 4, 8)
          found = true
          break
        e += 4 + len
      if not found:
        refuseArchive(zipPath, "an entry's ZIP64 size is missing")
    if (flags and 1) != 0:
      refuseArchive(zipPath, "entry " & name.escape & " is encrypted")
    let host = madeBy shr 8
    var isDir = name.len > 0 and name[^1] == '/'
    if host == HostUnix or host == HostMacOsX:
      let kind = int(external shr 16) and ModeTypeMask
      if kind != 0 and kind != ModeRegular and kind != ModeDirectory:
        refuseArchive(zipPath, "entry " & name.escape &
          " is a symbolic link or another special file")
      if (kind == ModeDirectory) != isDir and kind != 0:
        refuseArchive(zipPath, "entry " & name.escape &
          " is a directory and a file at once")
    if usize > uint64(high(int64)):
      refuseArchive(zipPath, "entry " & name.escape & " declares an impossible size")
    result.add ArchiveEntry(name: name, rawName: rawName, isDir: isDir,
                            uncompressedSize: int64(usize))
    at = nameAt + nameLen + extraLen + commentLen

proc readArchiveEntries*(zipPath: string,
                         limits = defaultArchiveLimits()): seq[ArchiveEntry] =
  ## The entries of `zipPath`'s central directory, in order. Raises
  ## `ArchiveRefused` when the file cannot be read, for anything this reader
  ## does not understand (multi-disk archives, a truncated or inconsistent
  ## directory), for encrypted entries and special files, and when the entry
  ## count or the directory's size passes `limits` (checked before the
  ## directory is read).
  var f: File
  if not f.open(zipPath, fmRead):
    refuseArchive(zipPath, "it cannot be opened")
  defer: f.close()
  try:
    readEntries(zipPath, f, limits)
  except ArchiveRefused:
    raise
  except DirectoryDamaged as e:
    refuseArchive(zipPath, e.msg)
  except IOError as e:
    refuseArchive(zipPath, "it cannot be read (" & e.msg & ")")

proc windowsSegmentProblem*(seg: string): string =
  ## Empty when Windows can make a file or folder named `seg`, one path
  ## segment; otherwise why not: a reserved device name, also with an
  ## extension or spaces before it (`CON.txt`, `nul .log`, `COM¹`), or a
  ## character Windows does not allow in a name. `entryNameProblem` asks it
  ## on Windows; it is exported so that its lists are tested on every system.
  for c in seg:
    if c in WindowsForbiddenChars:
      return "a character Windows does not allow in a name (" & ($c).escape & ")"
  if seg.split('.')[0].strip(leading = false).toLowerAscii() in WindowsReservedNames:
    return "a reserved device name"
  ""

proc entryNameProblem*(name: string): string =
  ## Empty when `name`, a `/`-separated entry name as `readArchiveEntries`
  ## returns it (backslashes already read as `/`), is a safe relative path
  ## inside the target folder.
  if name.len == 0:
    return "an empty name"
  if name.len > MaxEntryNameBytes:
    return "a name longer than " & $MaxEntryNameBytes & " bytes"
  if name[0] == '/':
    return "an absolute path"
  for c in name:
    if c == ':': return "a colon (a drive letter or stream name)"
    if ord(c) < 0x20 or ord(c) == 0x7F: return "a control character"
  let body = if name[^1] == '/': name[0 ..< ^1] else: name
  if body.len == 0:
    return "an empty name"
  for seg in body.split('/'):
    if seg.len == 0: return "an empty path segment"
    if seg == ".": return "a '.' segment"
    if seg == "..": return "a '..' segment"
    if seg.len > MaxSegmentBytes:
      return "a path segment longer than " & $MaxSegmentBytes & " bytes"
    if seg[^1] in {'.', ' '}:
      return "a path segment that ends in a dot or a space"
    when defined(windows):
      let windows = windowsSegmentProblem(seg)
      if windows.len > 0:
        return windows
  ""

proc checkArchive*(zipPath: string, entries: seq[ArchiveEntry],
                   limits: ArchiveLimits) =
  ## Raises `ArchiveRefused` unless every entry may be unpacked (see the notes
  ## above `ArchiveRefused`).
  if entries.len > limits.maxEntries:
    refuseArchive(zipPath, "it has " & $entries.len & " entries, more than " &
      $limits.maxEntries)
  var total = 0'i64
  var seen = initHashSet[string]()
  var dirsNeeded = initHashSet[string]()
  var files = initHashSet[string]()
  for e in entries:
    let problem = entryNameProblem(e.name)
    if problem.len > 0:
      refuseArchive(zipPath, "entry " & e.name.escape & " has " & problem)
    # Unicode simple lower case, without normalisation (see the notes above
    # `ArchiveRefused`). A byte that is not UTF-8 is read as the code point of
    # its value, which can only make two names one, never one name two.
    let key = unicode.toLower(if e.isDir: e.name[0 ..< ^1] else: e.name)
    if key in seen:
      refuseArchive(zipPath, "entry " & e.name.escape & " occurs twice")
    seen.incl key
    if not e.isDir:
      files.incl key
    var slash = key.rfind('/')
    while slash > 0:
      dirsNeeded.incl key[0 ..< slash]
      slash = key.rfind('/', last = slash - 1)
    if e.uncompressedSize > limits.maxUnpackedBytes - total:
      refuseArchive(zipPath, unpackedLimitText(limits))
    total += e.uncompressedSize
  for d in dirsNeeded:
    if d in files:
      refuseArchive(zipPath, "the name " & d.escape & " is both a file and a directory")

proc newStagingDir(targetDir: string): string =
  ## A new folder, only the current user can enter, on the file system of
  ## `targetDir`'s entries: inside `targetDir` when it is a folder (or a link
  ## to one), else beside it, where `targetDir` will be made.
  let parent = if dirExists(targetDir): absolutePath(targetDir)
               else: parentDir(absolutePath(targetDir))
  createDir(parent)
  let prefix = "." & extractFilename(absolutePath(targetDir)) & ".unpack-"
  when defined(posix):
    var path = parent / (prefix & "XXXXXX")
    if mkdtemp(path.cstring).isNil:
      raiseOSError(osLastError(), path)
    path
  else:
    createTempDir(prefix, "", parent)

proc createEntryFile(path: string): File =
  ## A new file for an entry, created exclusively.
  when defined(posix):
    let fd = posix.open(path.cstring,
      O_WRONLY or O_CREAT or O_EXCL or O_NOFOLLOW_ZIP or O_CLOEXEC, Mode(0o644))
    if fd < 0:
      raise newException(IOError, "cannot create " & path & ": " & $strerror(errno))
    if not result.open(FileHandle(fd), fmWrite):
      discard posix.close(fd)
      raise newException(IOError, "cannot create " & path)
  else:
    if fileExists(path) or not result.open(path, fmWrite):
      raise newException(IOError, "cannot create " & path)

proc checkLibzipName*(zipPath: string, index: int, entry: ArchiveEntry,
                      libzipName: cstring) =
  ## Raises `ArchiveRefused` unless libzip names entry `index` (`libzipName`,
  ## the name as stored) exactly as this reader's central directory does
  ## (`entry.rawName`): the two must read the same archive.
  if libzipName.isNil or $libzipName != entry.rawName:
    refuseArchive(zipPath, "libzip names entry " & $index & " differently")

proc extractInto(zipPath, staging: string, entries: seq[ArchiveEntry],
                 limits: ArchiveLimits) =
  var err: int32 = 0
  let z = zip_open(zipPath.cstring, ZIP_CHECKCONS, addr err)
  if z.isNil:
    refuseArchive(zipPath, "libzip cannot open it (error " & $err & ")")
  defer: zip_close(z)
  if int(zip_get_num_files(z)) != entries.len:
    refuseArchive(zipPath, "libzip sees a different number of entries")
  var total = 0'i64
  var buf = newString(ExtractChunk)
  for i, e in entries:
    checkLibzipName(zipPath, i, e, zip_get_name(z, int32(i), ZipFlEncRaw))
    let rel = if e.isDir: e.name[0 ..< ^1] else: e.name
    let parts = rel.split('/')
    var dir = staging
    for k in 0 ..< (if e.isDir: parts.len else: parts.len - 1):
      dir = dir / parts[k]
      createDir(dir)
    if e.isDir:
      continue
    let dest = staging / rel
    let src = zip_fopen_index(z, uint(i), 0)
    if src.isNil:
      refuseArchive(zipPath, "entry " & e.name.escape & " cannot be read")
    var written = 0'i64
    var outF: File
    try:
      outF = createEntryFile(dest)
      while true:
        let n = zip_fread(src, addr buf[0], ExtractChunk)
        if n < 0:
          refuseArchive(zipPath, "entry " & e.name.escape & " is damaged")
        if n == 0:
          break
        written += int64(n)
        total += int64(n)
        if written > e.uncompressedSize:
          refuseArchive(zipPath, "entry " & e.name.escape &
            " unpacks to more than its declared size")
        if total > limits.maxUnpackedBytes:
          refuseArchive(zipPath, unpackedLimitText(limits))
        if outF.writeBuffer(addr buf[0], n) != n:
          raise newException(IOError, "short write to " & dest)
    finally:
      zip_fclose(src)
      if outF != nil: outF.close()
    if written != e.uncompressedSize:
      refuseArchive(zipPath, "entry " & e.name.escape &
        " unpacks to less than its declared size")

type EntryRename* = proc (source, dest: string) {.closure.}
  ## Moves one file, folder or symbolic link from `source` to `dest` on the
  ## same file system; raises on failure.

proc renameEntry*(source, dest: string) =
  ## Moves the entry itself (a symbolic link, not what it points to). On
  ## POSIX it is a rename: whole or not at all, nothing is copied, and between
  ## two file systems it fails (`newStagingDir` keeps the moves on one).
  ## Elsewhere it is `moveDir` or `moveFile`, which may copy between volumes
  ## instead of failing.
  when defined(posix):
    if c_rename(source.cstring, dest.cstring) != 0:
      raiseOSError(osLastError(), source & " -> " & dest)
  else:
    if dirExists(source) and not symlinkExists(source): moveDir(source, dest)
    else: moveFile(source, dest)

proc nameList(names: seq[string]): string =
  var sortedNames = names
  sortedNames.sort()
  for i, n in sortedNames:
    if i > 0: result.add ", "
    result.add n.escape

proc moveIntoPlace*(staging, targetDir: string, rename: EntryRename = renameEntry) =
  ## Moves the top-level entries of `staging` into `targetDir`, all or none.
  ##
  ## When `targetDir` does not exist, `staging` itself becomes it. Otherwise
  ## each entry of `targetDir` with the name of a new entry (a symbolic link
  ## there is moved, not followed) is first moved into a new private folder
  ## inside `targetDir`, and then the new entries are moved in, in name order.
  ## If a move fails, the new entries moved so far go back into `staging` and
  ## the earlier entries back into `targetDir`, which is then as it was, and
  ## the error is raised. If one of those moves back fails too, the folder is
  ## not as it was: `UnpackIncomplete` is raised, naming the new entries left
  ## in `targetDir` and the folder that keeps the earlier entries not put
  ## back. After success the folder with the replaced entries is removed.
  ## `rename` makes each move (a parameter so that a test can make one of
  ## them fail).
  if not dirExists(targetDir) and not symlinkExists(targetDir):
    rename(staging, targetDir)
    return
  var names: seq[string]
  for _, name in walkDir(staging, relative = true):
    names.add name
  names.sort()
  let aside = newStagingDir(targetDir)
  var replaced, placed: seq[string]
  try:
    for name in names:
      let dest = targetDir / name
      if symlinkExists(dest) or fileExists(dest) or dirExists(dest):
        rename(dest, aside / name)
        replaced.add name
    for name in names:
      rename(staging / name, targetDir / name)
      placed.add name
  except CatchableError as e:
    var stray, kept: seq[string]
    for i in countdown(placed.high, 0):
      try: rename(targetDir / placed[i], staging / placed[i])
      except CatchableError: stray.add placed[i]
    for i in countdown(replaced.high, 0):
      try:
        rename(aside / replaced[i], targetDir / replaced[i])
        # A file put back over a new one left in place replaces it.
        let at = stray.find(replaced[i])
        if at >= 0: stray.delete(at)
      except CatchableError: kept.add replaced[i]
    if kept.len == 0:
      try: removeDir(aside) except CatchableError: discard
    if stray.len == 0 and kept.len == 0:
      raise e
    var msg = "Could not finish moving the unpacked entries into " & targetDir &
      " (" & e.msg & "), nor put it back as it was:"
    if stray.len > 0:
      msg.add " the archive's " & nameList(stray) & " stayed in it"
      if kept.len > 0: msg.add ";"
    if kept.len > 0:
      msg.add " its earlier " & nameList(kept) &
        (if kept.len == 1: " is" else: " are") & " kept in " & aside
    raise newException(UnpackIncomplete, msg & ".")
  # The new content is in place; the replaced entries go. A failure to remove
  # them leaves a hidden folder in the target, not a failed unpack.
  try: removeDir(aside) except CatchableError: discard

proc unzipIntoFolder*(zipPath, targetDir: string,
                      limits = defaultArchiveLimits()) {.raises: [IOError, OSError, Exception].} =
  ## Unpacks `zipPath` into `targetDir` (created if missing), after checking
  ## the whole archive first: see the notes above `ArchiveRefused`. Any
  ## failure raises `ArchiveRefused` and leaves `targetDir` as it was, unless
  ## even putting it back failed (`UnpackIncomplete`, see `moveIntoPlace`).
  let entries = readArchiveEntries(zipPath, limits)
  checkArchive(zipPath, entries, limits)
  var staging = ""
  try:
    staging = newStagingDir(targetDir)
    extractInto(zipPath, staging, entries, limits)
    moveIntoPlace(staging, targetDir)
  except ArchiveRefused:
    raise
  except CatchableError as e:
    refuseArchive(zipPath, "it could not be unpacked (" & e.msg & ")")
  finally:
    if staging.len > 0 and dirExists(staging):
      try: removeDir(staging) except CatchableError: discard
