## File-system helpers for `ct ci` outputs that must not clobber, follow
## symlinks, or be observed half-written.
##
## - `isSafeBaseName` decides whether a name that did not come from the user
##   (for example a server-supplied trace file name) can be used as a plain
##   file name in the current directory.
## - `writeFileSafely` writes `data` to a temporary file in the destination's
##   directory (created with `O_CREAT|O_EXCL|O_NOFOLLOW`), flushes it to disk,
##   and then moves it into place. `beginSafeWrite`, `writeSafe` and
##   `commitSafeWrite` (or `abortSafeWrite`) do the same for data that arrives
##   in pieces, so a download never has to be held in memory. The move:
##     * without `replace`, via `link(2)`, which fails with `EEXIST` if
##       anything (a file, a directory, or a symlink, dangling or not) already
##       occupies the destination and never follows a symlink there;
##     * with `replace`, via `rename(2)`, which atomically replaces the
##       destination entry itself — a symlink at the destination is replaced,
##       not followed.
##   Readers therefore see either the previous file or the complete new one.

import std/[os, posix, strutils, sysrand]

var
  O_NOFOLLOW_CI {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

proc c_rename(oldpath, newpath: cstring): cint {.importc: "rename", header: "<stdio.h>".}

type
  SafeFileError* = object of CatchableError
    ## Raised when a safe write cannot be completed.
    alreadyExists*: bool
      ## The destination exists and `replace` was not requested.

const
  SafeBaseNameMaxLen* = 128
  SafeBaseNameChars = {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-'}

proc isSafeBaseName*(name: string): bool =
  ## True when `name` is 1..128 characters from `[A-Za-z0-9._-]` and does not
  ## start with a dot (which also excludes "." and ".."). Such a name has no
  ## directory component and cannot name a hidden file.
  if name.len == 0 or name.len > SafeBaseNameMaxLen:
    return false
  if name[0] == '.':
    return false
  for c in name:
    if c notin SafeBaseNameChars:
      return false
  true

proc raiseSafeFileError(msg: string, alreadyExists = false) {.noreturn.} =
  let err = newException(SafeFileError, msg)
  err.alreadyExists = alreadyExists
  raise err

proc errnoMsg(): string = $strerror(errno)

proc writeAll(fd: cint, data: string): bool =
  var off = 0
  while off < data.len:
    let n = posix.write(fd, unsafeAddr data[off], data.len - off)
    if n < 0:
      if errno == EINTR: continue
      return false
    off += n
  true

proc fsyncDir(dir: string) =
  ## Best effort: persist the directory entry created by link/rename.
  let fd = posix.open((if dir.len > 0: dir else: ".").cstring, O_RDONLY or O_CLOEXEC)
  if fd >= 0:
    discard fsync(fd)
    discard posix.close(fd)

proc randomSuffix(): string =
  var bytes: array[8, byte]
  if not urandom(bytes):
    raiseSafeFileError("cannot obtain random bytes for a temporary file name")
  for b in bytes:
    result.add(toHex(b.int, 2).toLowerAscii())

proc createExclusive(path: string, mode: int): cint =
  posix.open(path.cstring,
             O_WRONLY or O_CREAT or O_EXCL or O_NOFOLLOW_CI or O_CLOEXEC,
             Mode(mode))

type
  SafeFileWriter* = object
    ## A file being written by `beginSafeWrite`: the bytes go to a temporary
    ## file next to `path`, which `commitSafeWrite` moves into place and
    ## `abortSafeWrite` removes.
    path: string
    dir: string
    tmpPath: string
    fd: cint
    mode: int
    open: bool

proc beginSafeWrite*(path: string, mode = 0o644): SafeFileWriter =
  ## Creates the temporary file for `path` (see the module documentation).
  ## The directory of `path` must exist.
  let base = extractFilename(path)
  if base.len == 0 or base == "." or base == "..":
    raiseSafeFileError("not a file path: " & path)
  result.path = path
  result.dir = parentDir(path)
  result.mode = mode
  # Keep the temporary name well under NAME_MAX even for long destinations.
  let stem = if base.len > 64: base[0 ..< 64] else: base
  result.fd = -1
  for _ in 0 ..< 8:
    let candidate = "." & stem & ".tmp-" & randomSuffix()
    result.tmpPath = if result.dir.len > 0: result.dir / candidate else: candidate
    result.fd = createExclusive(result.tmpPath, mode)
    if result.fd >= 0 or errno != EEXIST:
      break
  if result.fd < 0:
    raiseSafeFileError("cannot create a temporary file next to " & path &
                       ": " & errnoMsg())
  result.open = true

proc abortSafeWrite*(w: var SafeFileWriter) =
  ## Removes the temporary file. Safe to call more than once, after
  ## `commitSafeWrite`, and on a writer `beginSafeWrite` never returned.
  if not w.open:
    return
  if w.fd >= 0:
    discard posix.close(w.fd)
    w.fd = -1
  discard unlink(w.tmpPath.cstring)
  w.open = false

proc writeSafe*(w: var SafeFileWriter, data: openArray[char]) =
  ## Appends `data` to the temporary file.
  if not w.open or w.fd < 0:
    raiseSafeFileError("write to a closed safe file: " & w.path)
  if data.len > 0:
    var off = 0
    while off < data.len:
      let n = posix.write(w.fd, unsafeAddr data[off], data.len - off)
      if n < 0:
        if errno == EINTR: continue
        raiseSafeFileError("cannot write " & w.tmpPath & ": " & errnoMsg())
      off += n

proc copyInto(srcPath: string, dstFd: cint): bool =
  ## Copies the file at `srcPath` to `dstFd`, in bounded chunks.
  let src = posix.open(srcPath.cstring, O_RDONLY or O_NOFOLLOW_CI or O_CLOEXEC)
  if src < 0:
    return false
  defer: discard posix.close(src)
  var buf = newString(64 * 1024)
  while true:
    let n = posix.read(src, addr buf[0], buf.len)
    if n < 0:
      if errno == EINTR: continue
      return false
    if n == 0:
      return true
    if not writeAll(dstFd, buf[0 ..< n]):
      return false

proc commitSafeWrite*(w: var SafeFileWriter, replace: bool) =
  ## Flushes the temporary file and moves it into place at the writer's path.
  ## Without `replace`, raises `SafeFileError` with `alreadyExists = true` if
  ## the path already exists in any form. On failure no temporary file is
  ## left.
  if not w.open:
    raiseSafeFileError("commit of a closed safe file: " & w.path)
  try:
    if fsync(w.fd) != 0:
      raiseSafeFileError("cannot write " & w.tmpPath & ": " & errnoMsg())
    let fd = w.fd
    w.fd = -1
    if posix.close(fd) != 0:
      raiseSafeFileError("cannot write " & w.tmpPath & ": " & errnoMsg())
    if replace:
      if c_rename(w.tmpPath.cstring, w.path.cstring) != 0:
        raiseSafeFileError("cannot move the download into place at " & w.path &
                           ": " & errnoMsg())
      w.open = false
    else:
      if link(w.tmpPath.cstring, w.path.cstring) != 0:
        let linkErr = errno
        if linkErr == EEXIST:
          raiseSafeFileError(w.path & " already exists", alreadyExists = true)
        # Some file systems do not support hard links. Fall back to creating
        # the destination directly with the same exclusive, no-follow flags.
        let outFd = createExclusive(w.path, w.mode)
        if outFd < 0:
          if errno == EEXIST or errno == ELOOP:
            raiseSafeFileError(w.path & " already exists", alreadyExists = true)
          raiseSafeFileError("cannot create " & w.path & ": " & errnoMsg())
        if not copyInto(w.tmpPath, outFd) or fsync(outFd) != 0:
          let msg = errnoMsg()
          discard posix.close(outFd)
          discard unlink(w.path.cstring)
          raiseSafeFileError("cannot write " & w.path & ": " & msg)
        discard posix.close(outFd)
    fsyncDir(w.dir)
  finally:
    abortSafeWrite(w)

proc writeFileSafely*(path, data: string, replace: bool, mode = 0o644) =
  ## Writes `data` to `path` (see the module documentation). Without
  ## `replace`, raises `SafeFileError` with `alreadyExists = true` if `path`
  ## already exists in any form. The new file is created with `mode`
  ## (further restricted by the umask). On failure no temporary file is left.
  var w = beginSafeWrite(path, mode)
  try:
    writeSafe(w, data)
    commitSafeWrite(w, replace)
  finally:
    abortSafeWrite(w)

proc ensurePrivateDir*(dir: string) =
  ## Creates `dir` with mode 0700 if it does not exist (parents are created
  ## with default permissions). An existing directory is made 0700.
  if dir.len == 0:
    return
  if not dirExists(dir):
    let parent = parentDir(dir)
    if parent.len > 0 and not dirExists(parent):
      createDir(parent)
    if posix.mkdir(dir.cstring, Mode(0o700)) != 0 and errno != EEXIST:
      raiseSafeFileError("cannot create directory " & dir & ": " & errnoMsg())
  var st: Stat
  if posix.stat(dir.cstring, st) != 0:
    raiseSafeFileError("cannot stat directory " & dir & ": " & errnoMsg())
  if (int(st.st_mode) and 0o777) != 0o700 and
     posix.chmod(dir.cstring, Mode(0o700)) != 0:
    raiseSafeFileError("cannot make directory " & dir & " private: " & errnoMsg())
