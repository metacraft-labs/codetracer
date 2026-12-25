## src/tests/cli/import_archive_safety_test.nim
##
## `unzipIntoFolder` checks a whole archive before it writes anything, and
## `ct import` refuses an archive that fails the check.
##
## The rules (src/ct/utilities/zip.nim, above `ArchiveRefused`): a backslash
## in a stored name is read as a separator first, as Windows versions wrote
## them; then every entry resolves inside the target folder (no absolute
## path, no `..`, no colon or control character), no entry is a symbolic link or
## another special file, no entry is encrypted, no name occurs twice or is both
## a file and a directory, and the entry count and unpacked size stay within the
## limits. Each refusal is checked by its reason, so that a case refused by a
## different rule does not pass for the rule it is about. An
## entry that unpacks to more than its declared size stops the extraction, and
## what was written is removed again.
##
## The refused archives are planted byte by byte by `plantZip` below, since no
## ordinary ZIP tool writes them. The archive that must still import is a real
## trace: a CTFS container written by the production trace writer
## (`m1_ctfs_fixture`), zipped by `zipFolder`, imported by `importCommand` in a
## child process (this test binary, run with `--import-child`) under a scratch
## `CODETRACER_HOME`, so its "recorded with id" line and exit code are the
## real ones.

import std/[algorithm, os, osproc, strtabs, strutils, unittest]
import results

import ../../ct/utilities/zip
import ../../ct/trace/import_command
import ../../ct_test/incremental/m1_ctfs_fixture
import ../../common/[ct_home_test_guard, paths]

when isMainModule:
  if paramCount() == 3 and paramStr(1) == "--import-child":
    # Fail closed before anything is written (src/common/ct_home_test_guard).
    requireIsolatedCodetracerHome([
      ("the trace index", DB_PATHS[0]),
      ("the tmp dir", codetracerTmpPath)])
    importCommand(paramStr(2), paramStr(3))
    quit(0)

# ---------------------------------------------------------------------------
# Planting archives
# ---------------------------------------------------------------------------

type Planted = object
  name: string
  data: string
  mode: int        ## a Unix mode for the external attributes; 0 for none
  declared: int    ## the uncompressed size to record; -1 for data.len. An
                   ## entry whose declared size is not its data's length is
                   ## written deflated, so that it reaches the unpacking: for
                   ## a stored entry the two sizes are one by definition, and
                   ## libzip may refuse one where they differ.
  flags: int       ## the general purpose bit flag (bit 0: encrypted)

proc entry(name: string, data = "", mode = 0, declared = -1, flags = 0): Planted =
  Planted(name: name, data: data, mode: mode, declared: declared, flags: flags)

proc crc32(data: string): uint32 =
  var crc = 0xFFFF_FFFF'u32
  for ch in data:
    crc = crc xor uint32(ord(ch))
    for _ in 0 .. 7:
      crc = if (crc and 1) != 0: (crc shr 1) xor 0xEDB88320'u32 else: crc shr 1
  not crc

proc put(s: var string, v: uint64, n: int) =
  for i in 0 ..< n:
    s.add char((v shr (8 * i)) and 0xFF)

proc deflateStored(data: string): string =
  ## `data` as a raw deflate stream of stored blocks (RFC 1951, 3.2.4).
  var i = 0
  while true:
    let n = min(65535, data.len - i)
    let last = i + n >= data.len
    result.add char(if last: 1 else: 0)
    result.put(uint64(n), 2)
    result.put(uint64(n xor 0xFFFF), 2)
    result.add data[i ..< i + n]
    i += n
    if last:
      break

proc plantZip(path: string, entries: openArray[Planted]) =
  ## A ZIP with stored (uncompressed) entries, and deflated ones where an
  ## entry's declared size is not its data's length, laid out per PKWARE
  ## APPNOTE.TXT 4.3.7 (local header), 4.3.12 (central directory header) and
  ## 4.3.16 (end of central directory record).
  var body, central: string
  for e in entries:
    let crc = crc32(e.data)
    let usize = uint64(if e.declared >= 0: e.declared else: e.data.len)
    let deflated = e.declared >= 0 and e.declared != e.data.len
    let packed = if deflated: deflateStored(e.data) else: e.data
    let meth = if deflated: 8'u64 else: 0'u64
    let offset = uint64(body.len)
    body.put(0x04034b50, 4); body.put(20, 2); body.put(uint64(e.flags), 2); body.put(meth, 2)
    body.put(0, 2); body.put(0x21, 2); body.put(crc, 4)
    body.put(uint64(packed.len), 4); body.put(usize, 4)
    body.put(uint64(e.name.len), 2); body.put(0, 2)
    body.add e.name
    body.add packed
    let madeBy = if e.mode != 0: (3'u64 shl 8) or 20 else: 20'u64
    central.put(0x02014b50, 4); central.put(madeBy, 2); central.put(20, 2)
    central.put(uint64(e.flags), 2); central.put(meth, 2); central.put(0, 2); central.put(0x21, 2)
    central.put(crc, 4); central.put(uint64(packed.len), 4); central.put(usize, 4)
    central.put(uint64(e.name.len), 2); central.put(0, 2); central.put(0, 2)
    central.put(0, 2); central.put(0, 2)
    central.put(uint64(e.mode) shl 16, 4); central.put(offset, 4)
    central.add e.name
  var eocd: string
  eocd.put(0x06054b50, 4); eocd.put(0, 2); eocd.put(0, 2)
  eocd.put(uint64(entries.len), 2); eocd.put(uint64(entries.len), 2)
  eocd.put(uint64(central.len), 4); eocd.put(uint64(body.len), 4); eocd.put(0, 2)
  writeFile(path, body & central & eocd)

proc listTree(dir: string): seq[string] =
  if not dirExists(dir):
    return @[]
  for p in walkDirRec(dir, yieldFilter = {pcFile, pcLinkToFile, pcDir, pcLinkToDir},
                      relative = true):
    result.add(p)
  result.sort()

let root = getTempDir() / "ct_import_archive_safety_" & $getCurrentProcessId()

proc refusal(entries: openArray[Planted], limits = defaultArchiveLimits(),
             target = root / "target"): string =
  ## Plants `entries`, unpacks them into `target`, and returns the refusal's
  ## message, or "" if the archive was unpacked.
  let zipPath = root / "planted.zip"
  plantZip(zipPath, entries)
  try:
    unzipIntoFolder(zipPath, target, limits)
    ""
  except ArchiveRefused as e:
    e.msg

suite "unzipIntoFolder refuses an archive that reaches outside its folder":
  setup:
    removeDir(root)
    createDir(root)

  teardown:
    removeDir(root)

  test "a well-formed planted archive unpacks (the planting is sound)":
    check refusal([entry("a.txt", "A"), entry("dir/", mode = 0o040755),
                   entry("dir/b.txt", "BB", mode = 0o100644)]) == ""
    check readFile(root / "target" / "a.txt") == "A"
    check readFile(root / "target" / "dir" / "b.txt") == "BB"

  for (label, name) in [("a '..' path", "../escape.txt"),
                        ("a '..' inside the path", "a/../../escape.txt"),
                        ("an absolute path", "/tmp/escape.txt"),
                        ("an absolute path inside the root", root & "/escape.txt"),
                        ("a backslash '..' path", "a\\..\\..\\escape.txt"),
                        ("a mixed-separator '..' path", "a/..\\..\\escape.txt"),
                        ("a leading backslash", "\\tmp\\escape.txt"),
                        ("a drive letter with a backslash", "C:\\escape.txt"),
                        ("an overlong name with backslashes", ("d" & 'x'.repeat(250) & "\\").repeat(17) & "escape.txt"),
                        ("a drive letter", "C:/escape.txt"),
                        ("an empty segment", "a//escape.txt"),
                        ("a '.' segment", "./escape.txt"),
                        ("a control character", "escape\n.txt"),
                        ("a NUL byte", "ok.txt\0../escape.txt"),
                        ("a segment ending in a dot", "dir./escape.txt"),
                        ("a segment ending in a space", "a/.. /escape.txt"),
                        ("an overlong segment", 'x'.repeat(256) & "/escape.txt"),
                        ("an overlong name", ("d" & 'x'.repeat(250) & "/").repeat(17) & "escape.txt")]:
    test label & " is refused and nothing is written":
      let msg = refusal([entry("first.txt", "FIRST"), entry(name, "ESCAPED")])
      check msg.startsWith("Refusing to unpack")
      check not dirExists(root / "target")
      check not fileExists(root / "escape.txt")
      check listTree(root) == @["planted.zip"]

  test "a symbolic link entry is refused for being a link":
    # A single entry, so that no other rule (a name that is both a file and a
    # directory, say) can refuse it.
    check "entry \"link\" is a symbolic link or another special file" in
      refusal([entry("link", "/etc", mode = 0o120777)])
    check "entry \"link\" is a symbolic link or another special file" in
      refusal([entry("link", "/etc", mode = 0o120777), entry("link/passwd", "OVERWRITTEN")])
    check not dirExists(root / "target")
    check refusal([entry("link", "/etc", mode = 0o100644)]) == ""  # the same entry as a file

  test "a device or FIFO entry is refused for being a special file":
    check "entry \"fifo\" is a symbolic link or another special file" in
      refusal([entry("fifo", "", mode = 0o010644)])
    check "entry \"dev\" is a symbolic link or another special file" in
      refusal([entry("dev", "", mode = 0o020644)])
    check not dirExists(root / "target")

  test "an encrypted entry is refused for being encrypted":
    check "entry \"secret.bin\" is encrypted" in
      refusal([entry("ok.txt", "OK"), entry("secret.bin", "XXXX", flags = 1)])
    check not dirExists(root / "target")
    check listTree(root) == @["planted.zip"]
    check refusal([entry("ok.txt", "OK"), entry("secret.bin", "XXXX")]) == ""  # the same, not encrypted

  test "an archive with backslash separators, as Windows versions wrote, unpacks into folders":
    check refusal([entry("trace.ct", "CT"), entry("sub\\file.txt", "F"),
                   entry("sub\\deep\\x.bin", "X"), entry("empty\\", "")]) == ""
    check listTree(root / "target") == @["empty", "sub", "sub/deep", "sub/deep/x.bin",
                                         "sub/file.txt", "trace.ct"]
    check readFile(root / "target" / "sub" / "deep" / "x.bin") == "X"

  test "two entries that are one name once backslashes are read as separators are refused":
    check "entry \"sub/a.txt\" occurs twice" in
      refusal([entry("sub/a.txt", "1"), entry("sub\\a.txt", "2")])
    check "entry \"SUB/A.TXT\" occurs twice" in
      refusal([entry("sub\\a.txt", "1"), entry("SUB/A.TXT", "2")])
    check "the name \"sub\" is both a file and a directory" in
      refusal([entry("sub", "file"), entry("sub\\a.txt", "2")])
    check not dirExists(root / "target")

  test "case is compared beyond ASCII: names that differ only in a letter's case are one name":
    # (`escape` writes the names' non-ASCII bytes as \xHH in the message.)
    check "occurs twice" in refusal([entry("ärger/b.txt", "1"), entry("Ärger/b.txt", "2")])
    check "occurs twice" in refusal([entry("σοφια.txt", "1"), entry("ΣΟΦΙΑ.txt", "2")])
    check not dirExists(root / "target")
    # Two different letters stay two names.
    check refusal([entry("ärger.txt", "1"), entry("arger.txt", "2")]) == ""

  test "a name that occurs twice is refused, also when only its case differs":
    check "entry \"a.txt\" occurs twice" in refusal([entry("a.txt", "1"), entry("a.txt", "2")])
    check "entry \"trace.JSON\" occurs twice" in
      refusal([entry("Trace.json", "1"), entry("trace.JSON", "2")])
    check "entry \"d/\" occurs twice" in
      refusal([entry("d/", mode = 0o040755), entry("d/", mode = 0o040755)])
    check not dirExists(root / "target")

  test "a name used as both a file and a directory is refused":
    check "the name \"a\" is both a file and a directory" in
      refusal([entry("a", "file"), entry("a/b.txt", "inside")])
    check "the name \"a\" is both a file and a directory" in
      refusal([entry("a/b.txt", "inside"), entry("A", "file")])
    check not dirExists(root / "target")

  test "a symbolic link already in the target folder is replaced, not followed":
    let outside = root / "outside"
    createDir(outside)
    createDir(root / "target")
    createSymlink(outside, root / "target" / "sub")
    createSymlink(outside / "f.txt", root / "target" / "f.txt")
    check refusal([entry("sub/x.txt", "IN"), entry("f.txt", "IN")]) == ""
    check listTree(outside).len == 0
    check not symlinkExists(root / "target" / "sub")
    check not symlinkExists(root / "target" / "f.txt")
    check readFile(root / "target" / "sub" / "x.txt") == "IN"
    check readFile(root / "target" / "f.txt") == "IN"

suite "names Windows cannot make (checked on Windows, tested everywhere)":
  test "reserved device names, with or without an extension, are refused":
    for name in ["CON", "con", "Prn.txt", "aux", "NUL.tar.gz", "nul ", "COM0", "com9.log",
                 "COM¹", "com².txt", "LPT³", "lpt0", "LPT9", "CONIN$", "conout$", "CLOCK$"]:
      check windowsSegmentProblem(name) == "a reserved device name"
  test "characters Windows does not allow in a name are refused":
    for name in ["a<b", "a>b", "say\"hi\"", "a|b", "what?", "*.txt"]:
      check "a character Windows does not allow in a name" in windowsSegmentProblem(name)
  test "ordinary names pass":
    for name in ["console.txt", "com10", "lpt", "auxiliary", "nul-device", "COM1x", "trace.ct",
                 "ärger.txt", "data_001.bin"]:
      check windowsSegmentProblem(name) == ""

suite "libzip must name each entry as the central directory does":
  test "a name libzip reads differently, or not at all, is refused":
    let e = ArchiveEntry(name: "a.txt", rawName: "a.txt", isDir: false, uncompressedSize: 1)
    checkLibzipName("x.zip", 0, e, cstring"a.txt")   # the same name: no refusal
    for other in [cstring"b.txt", cstring"A.TXT", cstring"a.txt ", cstring""]:
      var msg = ""
      try:
        checkLibzipName("x.zip", 3, e, other)
      except ArchiveRefused as err:
        msg = err.msg
      check "libzip names entry 3 differently" in msg
    var msg = ""
    try:
      checkLibzipName("x.zip", 3, e, nil)
    except ArchiveRefused as err:
      msg = err.msg
    check "libzip names entry 3 differently" in msg

suite "unzipIntoFolder limits what an archive may unpack":
  setup:
    removeDir(root)
    createDir(root)

  teardown:
    removeDir(root)

  test "the entry count: at the limit unpacks, over it is refused":
    let limits = ArchiveLimits(maxEntries: 3, maxUnpackedBytes: 1000)
    check refusal([entry("1"), entry("2"), entry("3")], limits) == ""
    removeDir(root / "target")
    check "it has 4 entries, more than 3" in
      refusal([entry("1"), entry("2"), entry("3"), entry("4")], limits)
    check not dirExists(root / "target")
    # The count is checked before the central directory is read.
    plantZip(root / "count.zip", [entry("1"), entry("2"), entry("3"), entry("4")])
    expect ArchiveRefused:
      discard readArchiveEntries(root / "count.zip", limits)

  test "the declared unpacked size: at the limit unpacks, over it is refused":
    let limits = ArchiveLimits(maxEntries: 10, maxUnpackedBytes: 100)
    check refusal([entry("a", 'a'.repeat(60)), entry("b", 'b'.repeat(40))], limits) == ""
    removeDir(root / "target")
    check "it unpacks to more than its limit of 100 bytes ($CODETRACER_MAX_UNPACKED_BYTES" in
      refusal([entry("a", 'a'.repeat(60)), entry("b", 'b'.repeat(41))], limits)
    check not dirExists(root / "target")

  test "the default unpacked-size limit is 8 GiB; CODETRACER_MAX_UNPACKED_BYTES sets another":
    let saved = getEnv(MaxUnpackedBytesSetting)
    defer:
      if saved.len > 0: putEnv(MaxUnpackedBytesSetting, saved)
      else: delEnv(MaxUnpackedBytesSetting)
    delEnv(MaxUnpackedBytesSetting)
    check DefaultMaxUnpackedBytes == 8'i64 * 1024 * 1024 * 1024
    check defaultArchiveLimits().maxUnpackedBytes == DefaultMaxUnpackedBytes
    putEnv(MaxUnpackedBytesSetting, "100")
    check defaultArchiveLimits().maxUnpackedBytes == 100
    # unzipIntoFolder's default limits read the setting, and the refusal
    # names the limit and the setting.
    check "it unpacks to more than its limit of 100 bytes ($CODETRACER_MAX_UNPACKED_BYTES sets another limit)" in
      refusal([entry("a", 'a'.repeat(101))])
    check not dirExists(root / "target")
    check refusal([entry("a", 'a'.repeat(100))]) == ""
    putEnv(MaxUnpackedBytesSetting, " 20000000000 ")
    check defaultArchiveLimits().maxUnpackedBytes == 20_000_000_000'i64
    for bad in ["0", "-1", "8G", "1e9", "12 x", "1234567890123456789"]:
      putEnv(MaxUnpackedBytesSetting, bad)
      var msg = ""
      try:
        discard defaultArchiveLimits()
      except ArchiveRefused as e:
        msg = e.msg
      check "CODETRACER_MAX_UNPACKED_BYTES must be a whole number of bytes, at least 1" in msg

  test "an entry that unpacks to more than it declares stops and leaves nothing":
    # The directory claims 5 bytes; the deflated data unpacks to 100000.
    check "entry \"big.bin\" unpacks to more than its declared size" in
      refusal([entry("ok.txt", "OK"), entry("big.bin", 'x'.repeat(100_000), declared = 5)])
    check not dirExists(root / "target")
    check listTree(root) == @["planted.zip"]

  test "a refusal into an existing folder leaves its earlier content alone":
    createDir(root / "target")
    writeFile(root / "target" / "keep.txt", "KEEP")
    writeFile(root / "target" / "new.txt", "OLD")
    check refusal([entry("new.txt", "N"),
                   entry("big.bin", 'x'.repeat(100_000), declared = 5)]).len > 0
    check listTree(root / "target") == @["keep.txt", "new.txt"]
    check readFile(root / "target" / "new.txt") == "OLD"
    check listTree(root) == @["planted.zip", "target", "target/keep.txt", "target/new.txt"]

  test "an archive unpacked into an existing folder replaces same-named entries only":
    createDir(root / "target" / "d")
    writeFile(root / "target" / "keep.txt", "KEEP")
    writeFile(root / "target" / "new.txt", "OLD")
    writeFile(root / "target" / "d" / "stale.txt", "STALE")
    check refusal([entry("new.txt", "NEW"), entry("d/x.txt", "X")]) == ""
    check readFile(root / "target" / "keep.txt") == "KEEP"
    check readFile(root / "target" / "new.txt") == "NEW"
    check listTree(root / "target" / "d") == @["x.txt"]
    # No folder of replaced or unpacked entries is left in or beside the target.
    check listTree(root) == @["planted.zip", "target", "target/d", "target/d/x.txt",
                              "target/keep.txt", "target/new.txt"]

  test "a move into an existing folder that fails halfway leaves the folder as it was":
    let target = root / "target"
    let staging = root / "staging"
    createDir(target / "d")
    writeFile(target / "a.txt", "OLD-A")
    writeFile(target / "d" / "old.txt", "OLD-D")
    writeFile(target / "keep.txt", "KEEP")
    createDir(staging / "d")
    writeFile(staging / "a.txt", "NEW-A")
    writeFile(staging / "d" / "new.txt", "NEW-D")
    writeFile(staging / "z.txt", "NEW-Z")
    var moves: seq[string]
    let failing = proc (source, dest: string) =
      moves.add source.relativePath(root)
      if source == staging / "z.txt":
        raise newException(OSError, "the test refuses this move")
      renameEntry(source, dest)
    var failed = ""
    try:
      moveIntoPlace(staging, target, failing)
    except OSError as e:
      failed = e.msg
    check failed == "the test refuses this move"
    # The two earlier entries were moved aside and the two new ones in before
    # the third new entry failed: the failure came halfway.
    check moves.len >= 5
    check moves[0 .. 4] == @["target/a.txt", "target/d", "staging/a.txt", "staging/d",
                             "staging/z.txt"]
    check listTree(target) == @["a.txt", "d", "d/old.txt", "keep.txt"]
    check readFile(target / "a.txt") == "OLD-A"
    check readFile(target / "d" / "old.txt") == "OLD-D"
    check listTree(staging) == @["a.txt", "d", "d/new.txt", "z.txt"]
    check listTree(root) == @["staging", "staging/a.txt", "staging/d", "staging/d/new.txt",
                              "staging/z.txt", "target", "target/a.txt", "target/d",
                              "target/d/old.txt", "target/keep.txt"]
    # The same move without the failure replaces a.txt and d, adds z.txt and
    # keeps keep.txt.
    moveIntoPlace(staging, target)
    check listTree(target) == @["a.txt", "d", "d/new.txt", "keep.txt", "z.txt"]
    check readFile(target / "a.txt") == "NEW-A"
    check listTree(staging).len == 0
    check listTree(root) == @["staging", "target", "target/a.txt", "target/d", "target/d/new.txt",
                              "target/keep.txt", "target/z.txt"]

  proc plantHalfway(target, staging: string) =
    ## The layout of the test above: a.txt and d in both, keep.txt only in
    ## the target, z.txt only in staging.
    createDir(target / "d")
    writeFile(target / "a.txt", "OLD-A")
    writeFile(target / "d" / "old.txt", "OLD-D")
    writeFile(target / "keep.txt", "KEEP")
    createDir(staging / "d")
    writeFile(staging / "a.txt", "NEW-A")
    writeFile(staging / "d" / "new.txt", "NEW-D")
    writeFile(staging / "z.txt", "NEW-Z")

  test "a new folder that cannot be moved back is named, with the folder that keeps the old one":
    let target = root / "target"
    let staging = root / "staging"
    plantHalfway(target, staging)
    let failing = proc (source, dest: string) =
      if source == staging / "z.txt" or (source == target / "d" and dest == staging / "d"):
        raise newException(OSError, "the test refuses this move")
      renameEntry(source, dest)
    var failed = ""
    var incomplete = false
    try:
      moveIntoPlace(staging, target, failing)
    except UnpackIncomplete as e:
      incomplete = true
      failed = e.msg
    except CatchableError as e:
      failed = e.msg
    check incomplete
    # The folder of replaced entries is made inside the target.
    var aside = ""
    for _, path in walkDir(target):
      if extractFilename(path).startsWith(".target.unpack-"):
        aside = path
    check aside.len > 0
    check failed == "Could not finish moving the unpacked entries into " & target &
      " (the test refuses this move), nor put it back as it was: the archive's \"d\" stayed" &
      " in it; its earlier \"d\" is kept in " & aside & "."
    # a.txt was put back; the new d stayed, and the old d is in the named folder.
    let an = extractFilename(aside)
    check listTree(target) == sorted(@[an, an & "/d", an & "/d/old.txt",
                                       "a.txt", "d", "d/new.txt", "keep.txt"])
    check readFile(target / "a.txt") == "OLD-A"
    check listTree(aside) == @["d", "d/old.txt"]
    check readFile(aside / "d" / "old.txt") == "OLD-D"

  test "a new file that cannot be moved back is replaced when the old one is put back":
    let target = root / "target"
    let staging = root / "staging"
    plantHalfway(target, staging)
    let failing = proc (source, dest: string) =
      if source == staging / "z.txt" or (source == target / "a.txt" and dest == staging / "a.txt"):
        raise newException(OSError, "the test refuses this move")
      renameEntry(source, dest)
    var failed = ""
    var incomplete = false
    try:
      moveIntoPlace(staging, target, failing)
    except UnpackIncomplete as e:
      incomplete = true
      failed = e.msg
    except CatchableError as e:
      failed = e.msg
    check not incomplete
    check failed == "the test refuses this move"
    check listTree(target) == @["a.txt", "d", "d/old.txt", "keep.txt"]
    check readFile(target / "a.txt") == "OLD-A"
    check readFile(target / "d" / "old.txt") == "OLD-D"
    # No folder of replaced entries is left in or beside the target.
    check listTree(root) == @["staging", "staging/d", "staging/d/new.txt", "staging/z.txt",
                              "target", "target/a.txt", "target/d", "target/d/old.txt",
                              "target/keep.txt"]

suite "ct import":
  let home = root / "ct-home"

  proc runImport(zipPath, outFolder: string): tuple[output: string, code: int] =
    var env = newStringTable(modeCaseSensitive)
    for k, v in envPairs():
      env[k] = v
    env["CODETRACER_HOME"] = home
    let res = execCmdEx(quoteShellCommand([getAppFilename(), "--import-child",
                                           zipPath, outFolder]),
                        env = env)
    (res.output, res.exitCode)

  setup:
    removeDir(root)
    createDir(home)

  teardown:
    removeDir(root)

  test "a real trace archive still imports":
    let traceDir = root / "trace-src"
    createDir(traceDir)
    let built = buildM1Fixture(traceDir / "trace.ct")
    check built.isOk
    zipFolder(traceDir, root / "trace.zip")
    let (output, code) = runImport(root / "trace.zip", root / "imported")
    check code == 0
    check "recorded with id " in output
    check fileExists(root / "imported" / "trace.ct")

  test "a planted archive is refused: non-zero exit, a message, no folder":
    plantZip(root / "bad.zip", [entry("trace.ct", "X"), entry("../escape.txt", "E")])
    let (output, code) = runImport(root / "bad.zip", root / "imported")
    check code != 0
    check "Refusing to unpack" in output
    check "recorded with id" notin output
    check not dirExists(root / "imported")
    check not fileExists(root / "escape.txt")
