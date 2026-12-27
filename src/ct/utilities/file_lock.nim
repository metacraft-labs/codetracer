## A lock two `ct` processes can share: one file, held by at most one process,
## released by the operating system when its holder ends, however it ends.
##
## The file is never deleted: removing it would let a third process lock a new
## file of the same name while the second still holds the old one.

import std/[monotimes, os, times]
when defined(windows):
  import std/winlean
else:
  import std/posix

type FileLock* = object
  held*: bool
    ## False when the lock was not obtained: another process kept it for the
    ## whole wait, or the file cannot be locked at all (a directory that takes
    ## no new file, a file system without locks), which is known at once.
  noLocks*: bool
    ## The file was opened, and so can be written, but its file system has no
    ## locks: a holder may choose to go on without one.
  busy: bool
    ## Another process has it.
  when defined(windows):
    handle: Handle
  else:
    fd: cint

when not defined(windows):
  proc flock(fd, operation: cint): cint {.importc, header: "<sys/file.h>".}
  var LOCK_EX {.importc, header: "<sys/file.h>".}: cint
  var LOCK_NB {.importc, header: "<sys/file.h>".}: cint

proc tryAcquire(path: string): FileLock =
  when defined(windows):
    # Opened without sharing: a second open fails while this one lasts.
    let h = createFileW(newWideCString(path), GENERIC_READ or GENERIC_WRITE, 0,
                        nil, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0)
    if h != INVALID_HANDLE_VALUE:
      result = FileLock(held: true, handle: h)
    else:
      const ErrorSharingViolation = 32
      result.busy = int(getLastError()) == ErrorSharingViolation
  else:
    let fd = posix.open(path.cstring, O_RDWR or O_CREAT or O_CLOEXEC, 0o600)
    if fd >= 0:
      if flock(fd, LOCK_EX or LOCK_NB) == 0:
        result = FileLock(held: true, fd: fd)
      else:
        result.busy = errno == EWOULDBLOCK or errno == EINTR
        result.noLocks = not result.busy
        discard posix.close(fd)

proc acquireFileLock*(path: string; waitMs: int): FileLock =
  ## Locks `path`, creating it, and waits at most `waitMs` for another holder.
  try: createDir(path.parentDir)
  except CatchableError: return
  let deadline = getMonoTime() + initDuration(milliseconds = waitMs)
  while true:
    result = tryAcquire(path)
    if result.held or not result.busy or getMonoTime() >= deadline: return
    sleep(50)

proc release*(lock: var FileLock) =
  if not lock.held: return
  when defined(windows):
    discard closeHandle(lock.handle)
  else:
    discard posix.close(lock.fd)
  lock.held = false
