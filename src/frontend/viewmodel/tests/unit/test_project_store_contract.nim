## test_project_store_contract.nim
##
## The project store's small promises, pinned one at a time at the boundary
## where each is easiest to get wrong: the parts of `archive.nim`,
## `memory_volume.nim`, `store_volume.nim`, `store_schema.nim` and
## `project_store.nim` that `test_project_store.nim` exercises only in passing.
##
##   - An exported archive's header follows the ustar layout: every numeric
##     field sits at its own offset, and a path too long for the name field is
##     split at the LAST slash that leaves both halves in range, so the same
##     tree always exports to the same bytes.
##   - The in-memory volume (shipped code: the store of a tab that has no
##     origin-private filesystem) keeps a one-character directory it was asked
##     to create, reports size zero for anything that is not a file, and
##     accepts a write that exactly fills its quota — the write `headroomFor`
##     said would fit.
##   - `isUnder` is the relation its documentation states, including its own
##     example and the volume root, which is everything's ancestor.
##   - `decodeStoreVersion` has one answer, -1, for every text that is not a
##     store descriptor, a version that is not a number among them.
##   - `listProjects` reads a store with no projects as an empty list and a
##     listing that failed as a failure, never the other way round.
##   - `collectTree` walks into a directory whose name is one character long.
##
## Runs in `vm-unit` (C) and `vm-unit-js` (JS via node). The in-memory volume
## completes every future at once (`outcome.resolved`), so `awaitSync` settles
## each store call synchronously on both backends. A call that had not settled
## would come back as `pkTimeout`, which no assertion here accepts: every
## expected failure is checked by its kind.
##
## Compile and run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_project_store_contract.nim

import std/unittest

import ../../platform/outcome
import ../../platform/memory_volume
import ../../platform/project_store
import ../../platform/archive

proc bytesOf(text: string): seq[byte] =
  result = newSeq[byte](text.len)
  for i in 0 ..< text.len: result[i] = text[i].byte

proc textOf(bytes: seq[byte]): string =
  result = newString(bytes.len)
  for i in 0 ..< bytes.len: result[i] = bytes[i].char

const t0: int64 = 1_700_000_000_000
  ## A realistic modification time in milliseconds: 2023-11-14 22:13:20 UTC.

proc openSession(volume: StoreVolume): StoreSession =
  ## A store opened on `volume` by one tab, its durability notice acknowledged
  ## as the view that shows it would (the in-memory volume always has one), so
  ## the session is ready for editing the way a tab's is.
  let opened = awaitSync(openStore(volume, "tab-a", true, true, t0))
  doAssert opened.ok, "the store did not open: " & $opened.error
  result = opened.value
  result.acknowledgeDurability()

# ---------------------------------------------------------------------------
# Reading a ustar header field from the emitted bytes, by the layout alone
# ---------------------------------------------------------------------------
#
# Deliberately not `readArchive`: that reader joins `prefix` and `name` back
# into one path and reads no numeric field but size and mtime, so it cannot
# see where a path was split or which bytes a field occupies. These read the
# raw bytes at the offsets the format defines.

proc headerBytes(bytes: seq[byte]; offset, width: int): seq[byte] =
  bytes[offset ..< offset + width]

proc headerText(bytes: seq[byte]; offset, width: int): string =
  ## A text field: its bytes up to the first NUL, which pads it.
  for i in offset ..< offset + width:
    if bytes[i] == 0: break
    result.add bytes[i].char

proc octalField(digits: string): seq[byte] =
  ## A ustar numeric field as it must appear: zero-padded octal digits, then
  ## the NUL that terminates them.
  bytesOf(digits) & @[0'u8]

# ---------------------------------------------------------------------------
suite "an exported archive's header follows the ustar layout":
# ---------------------------------------------------------------------------
#
# The offsets are POSIX's, "ustar Interchange Format" under `pax`
# (https://pubs.opengroup.org/onlinepubs/9699919799/utilities/pax.html), as
# GNU tar's manual lists them in `struct posix_header`
# (https://www.gnu.org/software/tar/manual/html_node/Standard.html):
# name 0, mode 100, uid 108, gid 116, size 124, mtime 136, prefix 345.

  test "every numeric field sits at its own offset as NUL-terminated octal":
    let built = buildArchive(@[ArchiveEntry(
      path: "demo/src/main.nr", content: bytesOf("fn main() {}"),
      modifiedMs: t0)])
    check built.ok
    let header = built.bytes
    # mode, uid and gid are eight bytes each: seven digits and a NUL. A field
    # written one byte late keeps the header checksum (the same digits are
    # summed), so only the field's own bytes show it: a gid that starts with
    # a NUL and has no terminator before the size field is not a ustar field.
    check headerBytes(header, 100, 8) == octalField("0000644")
    check headerBytes(header, 108, 8) == octalField("0000000")
    check headerBytes(header, 116, 8) == octalField("0000000")
    # size and mtime are twelve bytes: eleven digits and a NUL. Twelve bytes
    # of content is octal 14; t0 is 1 700 000 000 seconds, octal 14524770400.
    check headerBytes(header, 124, 12) == octalField("00000000014")
    check headerBytes(header, 136, 12) == octalField("14524770400")
    check archiveChecksumHolds(header, 0)

  test "a path too long for the name field is split at the last slash that fits":
    # ustar stores a long path as `prefix` + "/" + `name`. Here four slashes
    # leave both halves in range, and the format does not say which one to
    # use, so the writer's documented choice is what keeps the bytes of an
    # export the same from one build to the next: the LAST such slash, which
    # puts the file's own name in `name` and its whole directory in `prefix`.
    var directory = "demo/src"
    for _ in 1 .. 4: directory.add "/a_rather_long_module_name"
    let path = directory & "/main.nr"
    check path.len == 120             # over the name field's 100 bytes
    let built = buildArchive(@[ArchiveEntry(
      path: path, content: bytesOf("fn main() {}"), modifiedMs: t0)])
    check built.ok
    check headerText(built.bytes, 0, 100) == "main.nr"
    check headerText(built.bytes, 345, 155) == directory
    # A reader that joins the two halves gets the whole path back.
    var readBack: seq[string] = @[]
    for entry in readArchive(built.bytes): readBack.add entry.path
    check readBack == @[path]

# ---------------------------------------------------------------------------
suite "the in-memory volume keeps the volume contract at its edges":
# ---------------------------------------------------------------------------

  test "a one-character directory exists once it has been created":
    let volume = newMemoryVolume().asVolume
    # "/a/" normalises to "a": a single character, and still a directory.
    check awaitSync(volume.createDir("/a/")).ok
    let entry = awaitSync(volume.stat("a"))
    check entry.ok
    check entry.value.kind == vekDirectory
    check entry.value.name == "a"
    # It is listed at the root, and it can be listed itself: empty, not absent.
    let root = awaitSync(volume.list(""))
    check root.ok
    check root.value.len == 1
    if root.value.len == 1:
      check root.value[0].name == "a"
      check root.value[0].kind == vekDirectory
    let inside = awaitSync(volume.list("a"))
    check inside.ok
    check inside.value.len == 0

  test "stat reports size zero for a directory, the root and a missing entry":
    let volume = newMemoryVolume().asVolume
    check awaitSync(
      volume.writeBytes("src/main.nr", bytesOf("fn main() {}"))).ok
    check awaitSync(volume.writeBytes("src/empty.nr", newSeq[byte](0))).ok
    # A file's size is its length, and zero only when the file is empty.
    let file = awaitSync(volume.stat("src/main.nr"))
    check file.value.kind == vekFile
    check file.value.size == 12
    let empty = awaitSync(volume.stat("src/empty.nr"))
    check empty.value.kind == vekFile
    check empty.value.size == 0
    # Everything that is not a file is zero: `VolumeEntry.size` is documented
    # as "Zero for directories and for missing entries", so a caller adding
    # sizes up never counts a byte for a folder or for nothing at all.
    let directory = awaitSync(volume.stat("src"))
    check directory.ok
    check directory.value.kind == vekDirectory
    check directory.value.size == 0
    let root = awaitSync(volume.stat(""))
    check root.ok
    check root.value.kind == vekDirectory
    check root.value.size == 0
    # A missing entry is an answer, not an error, and it is empty too.
    let missing = awaitSync(volume.stat("src/absent.nr"))
    check missing.ok
    check missing.value.kind == vekMissing
    check missing.value.size == 0

  test "a write that exactly fills the quota is accepted, and one byte more is refused":
    let memory = newMemoryVolume(quotaBytes = 10)
    let volume = memory.asVolume
    # Ten bytes into a ten-byte quota: the store is full, not over.
    check awaitSync(volume.writeBytes("notes.txt", bytesOf("0123456789"))).ok
    let usage = awaitSync(volume.usage())
    check usage.ok
    check usage.value.usedBytes == 10
    check usage.value.quotaBytes == 10
    # Replacing the file with as many bytes still fits: the file's old bytes
    # are given back before its new ones are counted.
    check awaitSync(volume.writeBytes("notes.txt", bytesOf("abcdefghij"))).ok
    # One byte more, anywhere, is over, and is refused the way the browser
    # refuses it.
    let over = awaitSync(volume.writeBytes("more.txt", bytesOf("x")))
    check not over.ok
    check over.error.kind == pkQuotaExceeded
    check memory.fileNames() == @["notes.txt"]
    check textOf(memory.rawRead("notes.txt")) == "abcdefghij"

# ---------------------------------------------------------------------------
suite "the store's headroom answer and the volume's quota agree":
# ---------------------------------------------------------------------------

  test "a write headroomFor said would fit is accepted, to the last byte":
    # Headroom is checked before a large write, and that check is only worth
    # making if its "yes" is honoured: a write of exactly the room that is
    # left must land, and the first byte beyond it must not.
    let memory = newMemoryVolume()
    let session = openSession(memory.asVolume)
    check awaitSync(session.createProject("p1", "demo", t0)).ok
    memory.quotaBytes = memory.usedBytes + 16
    let fits = awaitSync(session.headroomFor(16))
    check fits.ok
    check fits.value
    let tooMuch = awaitSync(session.headroomFor(17))
    check tooMuch.ok
    check not tooMuch.value

    # Sixteen bytes, staged through the store's temp file and moved into place.
    check awaitSync(
      session.writeProjectText("p1", "main.nr", "0123456789abcdef")).ok
    check awaitSync(session.readProjectText("p1", "main.nr")).value ==
      "0123456789abcdef"
    check memory.usedBytes == memory.quotaBytes

    let over = awaitSync(session.writeProjectText("p1", "more.nr", "x"))
    check not over.ok
    check over.error.kind == pkQuotaExceeded

# ---------------------------------------------------------------------------
suite "isUnder is the path relation it documents":
# ---------------------------------------------------------------------------

  test "a path is under itself and its ancestors, not under a name that only begins the same":
    # The documentation's own example: "a" is not an ancestor of "ab", though
    # a naive prefix test would say it is. A one-character ancestor is the
    # shortest there is, and the rule holds for it as for any other.
    check not isUnder("a", "ab")
    check not isUnder("a", "b/a")
    check not isUnder("src", "src2/main.nr")
    check isUnder("a", "a")
    check isUnder("a", "a/b.nr")
    # Both sides are normalised before they are compared.
    check isUnder("a/", "./a/b/../c.nr")

  test "everything is under the volume root, however the root is spelled":
    check isUnder("", "a")
    check isUnder("", "projects/p1/tree/main.nr")
    check isUnder("/", "store")
    check isUnder(".", "projects")
    check isUnder("", "")

# ---------------------------------------------------------------------------
suite "decodeStoreVersion has one answer for text that is not a descriptor":
# ---------------------------------------------------------------------------

  test "a version that is not a number reads as -1, like every other non-descriptor":
    # -1 is the documented answer for "not a store descriptor at all". The
    # frozen first line has the right magic here, but what follows it is not
    # a run of digits, so it is not a version either.
    check decodeStoreVersion(storeMagic & " one\n") == -1
    # A sign is not a digit, so a negative number is not a version either.
    check decodeStoreVersion(storeMagic & " -1\n") == -1
    check decodeStoreVersion(storeMagic & " 1.5\n") == -1
    check decodeStoreMetadata(
      storeMagic & " one\ncreated 5\nopened 6\n").version == -1
    # The other shapes of "not a descriptor" give the same single answer.
    check decodeStoreVersion("") == -1
    check decodeStoreVersion("somebody else's file\n") == -1
    check decodeStoreVersion(storeMagic & "\n") == -1
    # The counter-check: a descriptor whose version is a number reads as it.
    check decodeStoreVersion(storeMagic & " 12\n") == 12
    # And the open decision refuses such a store as unreadable.
    check decideStoreOpen(true, storeMagic & " one\n", t0).verdict ==
      sovRefuseUnreadable

# ---------------------------------------------------------------------------
suite "listProjects tells an empty store from one it could not read":
# ---------------------------------------------------------------------------

  test "a store with no projects yet lists none, rather than failing":
    # A first visit: the store descriptor exists and the projects folder does
    # not, yet. That absence is the normal empty state, not an error to show.
    let session = openSession(newMemoryVolume().asVolume)
    let listed = awaitSync(session.listProjects())
    check listed.ok
    check listed.value.len == 0

  test "a projects folder that cannot be listed is reported, not shown as empty":
    # The other half. A listing that failed for any reason but absence says
    # nothing about what the store holds, and answering "no projects" would
    # show someone with work in the store an empty one. Modelled by a volume
    # whose listing is interrupted.
    let volume = newMemoryVolume().asVolume
    volume.list = proc(path: string
                      ): PlatformFuture[PlatformOutcome[seq[VolumeEntry]]] =
      resolvedErr[seq[VolumeEntry]](pkFailed, "the listing was interrupted")
    let session = openSession(volume)
    let listed = awaitSync(session.listProjects())
    check not listed.ok
    check listed.error.kind == pkFailed
    check listed.error.message == "the listing was interrupted"

# ---------------------------------------------------------------------------
suite "collectTree walks the whole working tree":
# ---------------------------------------------------------------------------

  test "a directory whose name is one character long is walked into":
    let session = openSession(newMemoryVolume().asVolume)
    check awaitSync(session.createProject("p1", "demo", t0)).ok
    check awaitSync(session.writeProjectText("p1", "a/inner.nr", "inner")).ok
    check awaitSync(session.writeProjectText("p1", "b.nr", "top")).ok
    let tree = awaitSync(session.collectTree("p1"))
    check tree.ok
    # Depth-first in the volume's listing order (the in-memory volume sorts by
    # name), each file under its project-relative path: "a" is entered, and
    # its file is read from inside it.
    var paths: seq[string] = @[]
    var contents: seq[string] = @[]
    for file in tree.value:
      paths.add file.path
      contents.add textOf(file.content)
    check paths == @["a/inner.nr", "b.nr"]
    check contents == @["inner", "top"]
