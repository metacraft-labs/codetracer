## guest_memory.nim — an instance's linear memory as `ct-plugin-host` reads
## and writes it, and the WASI call that reads a list of buffers out of it,
## `fd_write`.
##
## Every address and length here comes from the module: a 32-bit value it
## chose. So each one is checked against the memory's length in 64-bit
## arithmetic — an address plus a length cannot wrap round to look in range —
## and nothing reads or writes a byte outside the memory.
##
## ## WHAT ONE `fd_write` MAY COST THE HOST
##
## `fd_write(fd, iovs, iovs_len, nwritten)` names a list of buffers, and the
## host only logs what it is given. What the host does for one call is
## bounded by limits of its own, never by what the module's arguments claim:
##
## - at most `MaxIovecs` buffers (`iovs_len` read as the unsigned 32-bit
##   value it is); more is refused with `EINVAL`, as `writev` refuses more
##   than `IOV_MAX`;
## - every buffer inside the instance's memory, or the instance traps, as for
##   any import that names memory the instance does not have;
## - at most `MaxWriteBytes` in all, summed in 64 bits so the total cannot
##   wrap; more is refused with `EINVAL`, as `writev` refuses a total its
##   `ssize_t` result cannot hold;
## - at most `MaxLogPerCall` bytes copied out to be logged; the rest is
##   counted as written and dropped.
##
## A refused call logs nothing: every buffer is checked before any is copied.
## WASI preview 1's `fd_write` and its errnos:
## https://github.com/WebAssembly/WASI/blob/main/legacy/preview1/docs.md#fd_write
## and `writev`'s limits:
## https://pubs.opengroup.org/onlinepubs/9799919799/functions/writev.html

const
  MaxIovecs* = 1024'i64
    ## The most buffers one `fd_write` may name: Linux's `IOV_MAX`, and the
    ## value POSIX's `_XOPEN_IOV_MAX` minimum allows. A module built against
    ## wasi-libc or Emscripten passes two at a time.
  MaxWriteBytes* = int64(high(int32))
    ## The most bytes one `fd_write` may name in all: the largest count a
    ## wasm32 module's 32-bit `ssize_t` can be told was written.
  MaxLogPerCall* = 64 * 1024
    ## The most bytes of one `fd_write` the host copies out and logs.
  WasiEbadf* = 8'i64
    ## WASI's `errno.badf`.
  WasiEinval* = 28'i64
    ## WASI's `errno.inval`.
  IovecBytes = 8'i64
    ## A wasm32 `ciovec`: a 32-bit address, then a 32-bit length.

type
  GuestMemory* = ptr UncheckedArray[byte]
    ## An instance's linear memory as the engine hands it to an import: valid
    ## for the length passed with it, during that one import call.

  FdWriteOutcome* = object
    ## What one `fd_write` comes to, decided before the host logs anything.
    wasiErrno*: int64
      ## The WASI errno the call answers: 0, `WasiEbadf` or `WasiEinval`.
    written*: uint32
      ## What the host stores at `nwritten` when `wasiErrno` is 0: every byte the
      ## buffers name, logged or not (at most `MaxWriteBytes`).
    text*: string
      ## The buffers' first `MaxLogPerCall` bytes, in order: what the host
      ## logs. Empty unless `wasiErrno` is 0.
    dropped*: int64
      ## The bytes counted in `written` but not copied into `text`.
    fault*: string
      ## Non-empty when the call names memory the instance does not have. The
      ## host traps the instance with this message instead of answering, and
      ## every other field is unset.

proc readGuest*(mem: GuestMemory; memLen: int; p, n: int64;
                dest: var string): bool =
  ## Copies the `n` bytes at `p` into `dest`; false, copying nothing, when
  ## they are not all inside the memory.
  if p < 0 or n < 0 or p > memLen or n > memLen - p: return false
  dest = newString(n.int)
  if n > 0: copyMem(dest[0].addr, mem[p.int].addr, n.int)
  true

proc u32At*(mem: GuestMemory; memLen: int; p: int64; v: var uint32): bool =
  ## The little-endian `u32` at `p` (wasm memory is little-endian, as is every
  ## host this builds for); false when it is not inside the memory.
  if p < 0 or p > memLen - 4: return false
  copyMem(v.addr, mem[p.int].addr, 4)
  true

proc putU32*(mem: GuestMemory; memLen: int; p: int64; v: uint32): bool =
  ## Stores `v` at `p`; false, storing nothing, when it does not fit there.
  if p < 0 or p > memLen - 4: return false
  var x = v
  copyMem(mem[p.int].addr, x.addr, 4)
  true

proc putU64*(mem: GuestMemory; memLen: int; p: int64; v: uint64): bool =
  ## Stores `v` at `p`; false, storing nothing, when it does not fit there.
  if p < 0 or p > memLen - 8: return false
  var x = v
  copyMem(mem[p.int].addr, x.addr, 8)
  true

proc wasm32Unsigned*(v: int64): int64 =
  ## A wasm32 `i32` argument as the unsigned 32-bit value WASI means by it.
  ## The engine hands an `i32` over sign-extended, so `iovs_len = 0xFFFFFFFF`
  ## arrives as -1; read as a count it is 4294967295, not "none".
  v and 0xFFFF_FFFF'i64

proc wasiFdWrite*(mem: GuestMemory; memLen: int;
                  fd, iovs, iovsLen: int64): FdWriteOutcome =
  ## WASI `fd_write` for a host that only logs, and only standard output and
  ## standard error (1 and 2; any other descriptor is `EBADF`). The bounds it
  ## keeps are the module header's. It reads the memory and changes nothing:
  ## the caller logs `text` and stores `written` at `nwritten`.
  if fd notin [1'i64, 2'i64]:
    return FdWriteOutcome(wasiErrno: WasiEbadf)
  let count = wasm32Unsigned(iovsLen)
  if count > MaxIovecs:
    return FdWriteOutcome(wasiErrno: WasiEinval)
  let base = wasm32Unsigned(iovs)
  if base + count * IovecBytes > memLen:
    return FdWriteOutcome(
      fault: "fd_write: an iovec outside the instance's memory")
  # Check every buffer and sum their lengths before copying any: a call that
  # is refused logs nothing. The sum is at most `MaxIovecs` × (2^32 - 1), far
  # inside an int64, and it is compared with `MaxWriteBytes` as it grows.
  # The copy below uses the (address, length) pairs checked here, never a
  # second read of the list.
  var buffers = newSeqOfCap[tuple[p, n: int64]](count.int)
  var total = 0'i64
  for k in 0'i64 ..< count:
    var p, n: uint32
    discard u32At(mem, memLen, base + k * IovecBytes, p)
    discard u32At(mem, memLen, base + k * IovecBytes + 4, n)
    if p.int64 + n.int64 > memLen:
      return FdWriteOutcome(
        fault: "fd_write: a buffer outside the instance's memory")
    total += n.int64
    if total > MaxWriteBytes:
      return FdWriteOutcome(wasiErrno: WasiEinval)
    buffers.add (p.int64, n.int64)
  result.written = uint32(total)
  var room = min(total, MaxLogPerCall.int64)
  result.text = newStringOfCap(room.int)
  for (p, n) in buffers:
    if room == 0: break
    let take = min(n, room)
    if take > 0:
      let at = result.text.len
      result.text.setLen(at + take.int)
      copyMem(result.text[at].addr, mem[p.int].addr, take.int)
      room -= take
  result.dropped = total - result.text.len
