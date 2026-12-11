## test_plugin_host_guest_memory.nim — `ct-plugin-host`'s WASI `fd_write`
## (`src/plugin-host/guest_memory.nim`) keeps the host's work for one call
## bounded, whatever the module's arguments claim:
##
##   * more buffers than `MaxIovecs` is `EINVAL`, a count of 0xFFFFFFFF (which
##     the engine hands over sign-extended, as -1) included, and nothing is
##     copied;
##   * a buffer that runs past the instance's memory faults the call, also
##     where its address plus its length wraps round in 32 bits;
##   * the buffers' lengths are summed without wrapping: 1024 buffers of
##     4 MiB (2^32 bytes) are `EINVAL`, never reported as 0 bytes written, and
##     the largest total a wasm32 `ssize_t` holds is accepted;
##   * at most `MaxLogPerCall` bytes are copied out to be logged, across
##     buffers and in order, and the rest is counted as dropped.
##
## The memory is a real byte buffer laid out as a wasm32 module lays out its
## `ciovec`s (a little-endian u32 address, then a u32 length). No engine is
## needed: `wasiFdWrite` is the whole of what the host's import does before
## it logs. Native only (`vm-unit`, `vm-unit-wasm`): its subject is the
## plugin host, which no `nim js` bundle carries.

import std/unittest
import ../../../../common/assertion_tally

import "../../../../plugin-host/guest_memory"

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 49

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const MiB = 1024 * 1024

proc memoryOf(bytes: var seq[byte]): GuestMemory =
  ## The buffer as the engine hands an instance's memory to an import.
  cast[GuestMemory](bytes[0].addr)

proc putIovec(bytes: var seq[byte]; at: int; address, length: uint32) =
  ## The `ciovec` at byte `at`: its address, then its length.
  check putU32(memoryOf(bytes), bytes.len, at, address)
  check putU32(memoryOf(bytes), bytes.len, at + 4, length)

proc putText(bytes: var seq[byte]; at: int; text: string) =
  for i, c in text:
    bytes[at + i] = byte(c)

proc fdWrite(bytes: var seq[byte]; fd, iovs, iovsLen: int64): FdWriteOutcome =
  wasiFdWrite(memoryOf(bytes), bytes.len, fd, iovs, iovsLen)

suite "plugin host fd_write: what one call may cost the host":
  test "two buffers to standard error are copied out in order and counted":
    var mem = newSeq[byte](64 * 1024)
    mem.putText(1000, "hello ")
    mem.putText(2000, "world\n")
    mem.putIovec(0, 1000, 6)
    mem.putIovec(8, 2000, 6)
    let w = mem.fdWrite(fd = 2, iovs = 0, iovsLen = 2)
    ck w.fault == ""
    ck w.wasiErrno == 0
    ck w.written == 12
    ck w.text == "hello world\n"
    ck w.dropped == 0

  test "a descriptor other than 1 and 2 is EBADF, and its buffers are never read":
    var mem = newSeq[byte](4096)
    # The list is past the end of the memory: had it been read, the call
    # would have faulted instead.
    let w = mem.fdWrite(fd = 3, iovs = 1_000_000, iovsLen = 4)
    ck w.fault == ""
    ck w.wasiErrno == WasiEbadf
    ck w.text == ""

  test "more buffers than MaxIovecs is EINVAL and copies nothing; MaxIovecs itself is accepted":
    var mem = newSeq[byte](64 * 1024)
    mem.putText(32 * 1024, "x")
    for k in 0 ..< MaxIovecs.int + 1:
      mem.putIovec(k * 8, 32 * 1024, 1)
    let over = mem.fdWrite(fd = 1, iovs = 0, iovsLen = MaxIovecs + 1)
    ck over.fault == ""
    ck over.wasiErrno == WasiEinval
    ck over.text == ""
    ck over.written == 0
    let atBound = mem.fdWrite(fd = 1, iovs = 0, iovsLen = MaxIovecs)
    ck atBound.wasiErrno == 0
    ck atBound.written == uint32(MaxIovecs)
    ck atBound.text.len == MaxIovecs.int

  test "a count of 0xFFFFFFFF, handed over sign-extended as -1, is EINVAL, not 'no buffers'":
    var mem = newSeq[byte](4096)
    let minusOne = mem.fdWrite(fd = 1, iovs = 0, iovsLen = -1)
    ck minusOne.fault == ""
    ck minusOne.wasiErrno == WasiEinval
    let largest = mem.fdWrite(fd = 1, iovs = 0, iovsLen = int64(high(int32)))
    ck largest.fault == ""
    ck largest.wasiErrno == WasiEinval

  test "a buffer or a list that runs past the memory faults the call, also when 32-bit arithmetic would wrap":
    var mem = newSeq[byte](4096)
    # 0xFFFFFF00 + 0x200 is 0x100 in 32 bits: inside the memory, had the sum
    # been taken there.
    mem.putIovec(0, 0xFFFF_FF00'u32, 0x200)
    let wrapping = mem.fdWrite(fd = 1, iovs = 0, iovsLen = 1)
    ck wrapping.fault == "fd_write: a buffer outside the instance's memory"
    ck wrapping.text == ""
    mem.putIovec(0, 10, high(uint32))
    let huge = mem.fdWrite(fd = 1, iovs = 0, iovsLen = 1)
    ck huge.fault == "fd_write: a buffer outside the instance's memory"
    let pastList = mem.fdWrite(fd = 1, iovs = 4096 - 4, iovsLen = 1)
    ck pastList.fault == "fd_write: an iovec outside the instance's memory"

  test "the total does not wrap: 1024 buffers of 4 MiB (2^32 bytes) are EINVAL, not 0 bytes written":
    var mem = newSeq[byte](4 * MiB + 8192)
    for k in 0 ..< 1024:
      mem.putIovec(k * 8, 8192, 4 * MiB)
    let w = mem.fdWrite(fd = 1, iovs = 0, iovsLen = 1024)
    ck w.fault == ""
    ck w.wasiErrno == WasiEinval
    ck w.written == 0
    ck w.text == ""
    # 2^31 bytes: one more than a wasm32 `ssize_t` holds.
    let half = mem.fdWrite(fd = 1, iovs = 0, iovsLen = 512)
    ck half.wasiErrno == WasiEinval

  test "the largest total a wasm32 ssize_t holds is accepted, and only MaxLogPerCall bytes of it are copied":
    var mem = newSeq[byte](4 * MiB + 8192)
    for k in 0 ..< 511:
      mem.putIovec(k * 8, 8192, 4 * MiB)
    mem.putIovec(511 * 8, 8192, 4 * MiB - 1)
    let w = mem.fdWrite(fd = 1, iovs = 0, iovsLen = 512)
    ck w.fault == ""
    ck w.wasiErrno == 0
    ck w.written == uint32(MaxWriteBytes)
    ck w.text.len == MaxLogPerCall
    ck w.dropped == MaxWriteBytes - MaxLogPerCall

  test "MaxLogPerCall bytes are copied across buffers, in order, and the rest is counted as dropped":
    var mem = newSeq[byte](256 * 1024)
    for i in 0 ..< 40 * 1024:
      mem[100_000 + i] = byte('a')
      mem[150_000 + i] = byte('b')
      mem[200_000 + i] = byte('c')
    mem.putIovec(0, 100_000, 40 * 1024)
    mem.putIovec(8, 150_000, 40 * 1024)
    mem.putIovec(16, 200_000, 40 * 1024)
    let w = mem.fdWrite(fd = 1, iovs = 0, iovsLen = 3)
    ck w.wasiErrno == 0
    ck w.written == uint32(120 * 1024)
    ck w.text.len == MaxLogPerCall
    ck w.text[0] == 'a' and w.text[40 * 1024 - 1] == 'a'
    ck w.text[40 * 1024] == 'b' and w.text[^1] == 'b'
    ck w.dropped == 120 * 1024 - MaxLogPerCall

suite "plugin host guest memory: reads and writes stay inside the memory":
  test "u32At and putU32 take the last four bytes and refuse one byte further":
    var mem = newSeq[byte](64)
    let m = memoryOf(mem)
    ck putU32(m, mem.len, 60, 0xDEAD_BEEF'u32)
    var v: uint32
    ck u32At(m, mem.len, 60, v)
    ck v == 0xDEAD_BEEF'u32
    ck not putU32(m, mem.len, 61, 1)
    ck not u32At(m, mem.len, 61, v)
    ck not u32At(m, mem.len, -1, v)

  test "readGuest refuses a range that ends past the memory, with no arithmetic overflow":
    var mem = newSeq[byte](64)
    let m = memoryOf(mem)
    var s = "untouched"
    ck not readGuest(m, mem.len, 60, 5, s)
    ck not readGuest(m, mem.len, high(int64) - 2, 10, s)
    ck not readGuest(m, mem.len, 0, high(int64), s)
    ck s == "untouched"

whenEveryTestRan "every assertion ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
