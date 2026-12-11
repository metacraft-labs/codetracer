## private_file.nim — keep a small file private to its owner, and replace it
## atomically.
##
## For state a command keeps between its invocations and that names a
## credential-bearing service (`ct ci`'s run state, `src/ct/ci/ci_state.nim`):
## the content must not be readable by other accounts on a shared host, and a
## reader must never see a half-written file.
##
## * `writePrivateFile` writes the new content to a fresh temporary file in the
##   destination's own directory, created with mode `0600` and then set to
##   exactly `0600` with `fchmod` (the umask can only take bits away at
##   creation, so this pins the mode whatever the umask is), flushes it to
##   disk, and renames it over the destination. POSIX `rename` replaces the
##   destination atomically
##   (https://pubs.opengroup.org/onlinepubs/9799919799/functions/rename.html),
##   so a reader sees the old file or the new one, never a truncated one, and
##   the file is private from the moment it exists — there is no window in
##   which it has the default mode.
## * `narrowToOwnerOnly` takes the group's and others' permission bits off an
##   existing file, for files an older version wrote with the default mode.
##
## Not for configuration a user manages: renaming over the destination
## replaces a symlink kept in dotfiles with a private copy. Such files go
## through `config_file_write`, which writes in place.
##
## On Windows there is no POSIX mode: the file gets the ACL it inherits from
## its directory (a profile directory is private to its user by default), and
## the content is still replaced through a temporary file.

import std/os
when defined(posix):
  import std/posix

const
  PrivateFileMode* = 0o600
    ## Owner read and write; nothing for the group or others.
  PrivateTempSuffix* = ".tmp"
    ## The suffix of the temporary file `writePrivateFile` stages the content
    ## in. Its full name is `.<file name>.<pid>.<attempt>.tmp`, beside the
    ## destination, so the rename never crosses a filesystem.

when defined(posix):
  var privateNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
    ## Not in std/posix; refuses to open a final path component that is a
    ## symlink, so neither the staging file nor a narrowed file can be
    ## redirected somewhere else.
  proc renameAtomically(oldPath, newPath: cstring): cint {.
    importc: "rename", header: "<stdio.h>".}
    ## POSIX `rename(2)`, called directly: `os.moveFile` falls back to a
    ## copy, which is not atomic, when the rename itself is refused.

proc privateTempPath*(path: string; attempt: int): string =
  ## The staging file `writePrivateFile` tries on its `attempt`-th try (from
  ## 0) for `path`. Exported so a test can put something in its way.
  let (dir, name) = splitPath(path)
  let base = "." & name & "." & $getCurrentProcessId() & "." & $attempt &
             PrivateTempSuffix
  if dir.len == 0: base else: dir / base

when defined(posix):
  proc writeAllTo(fd: cint; content: string; path: string) =
    ## Write every byte of `content` to `fd`, retrying short writes and
    ## interrupted calls.
    var offset = 0
    while offset < content.len:
      let n = posix.write(fd, unsafeAddr content[offset], content.len - offset)
      if n < 0:
        let err = osLastError()
        if err == OSErrorCode(EINTR):
          continue
        raiseOSError(err, "cannot write '" & path & "'")
      offset += n

  proc syncDirectory(dir: string) =
    ## Best effort: make the rename itself durable. A filesystem that cannot
    ## sync a directory has nothing more to offer, so a failure is ignored.
    let fd = posix.open((if dir.len == 0: "." else: dir).cstring,
                        O_RDONLY or O_CLOEXEC)
    if fd >= 0:
      discard fsync(fd)
      discard posix.close(fd)

proc writePrivateFile*(path, content: string) =
  ## Replace the file at `path` with `content`, readable and writable by its
  ## owner only (`PrivateFileMode`), atomically (see the module header). The
  ## directory must exist. Raises `OSError` when the file cannot be written;
  ## the destination is then left as it was and no staging file remains.
  when defined(posix):
    var temp = ""
    var fd = cint(-1)
    for attempt in 0 ..< 16:
      temp = privateTempPath(path, attempt)
      # O_EXCL: never reuse a file that is already there (a leftover of a
      # killed run, say); O_NOFOLLOW: never write through a symlink.
      fd = posix.open(temp.cstring,
                      O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC or
                        privateNoFollow,
                      Mode(PrivateFileMode))
      if fd >= 0 or osLastError() != OSErrorCode(EEXIST):
        break
    if fd < 0:
      raiseOSError(osLastError(), "cannot create '" & temp & "'")
    var renamed = false
    try:
      try:
        if fchmod(fd, Mode(PrivateFileMode)) != 0:
          raiseOSError(osLastError(), "cannot make '" & temp & "' owner-only")
        writeAllTo(fd, content, temp)
        if fsync(fd) != 0:
          raiseOSError(osLastError(), "cannot flush '" & temp & "'")
      finally:
        # The write and the fsync above have already reported any data loss.
        discard posix.close(fd)
      if renameAtomically(temp.cstring, path.cstring) != 0:
        raiseOSError(osLastError(), "cannot replace '" & path & "'")
      renamed = true
    finally:
      if not renamed:
        discard posix.unlink(temp.cstring)
    syncDirectory(path.parentDir)
  else:
    let temp = privateTempPath(path, 0)
    try:
      writeFile(temp, content)
      moveFile(temp, path)
    except CatchableError as e:
      if fileExists(temp):
        try: removeFile(temp) except CatchableError: discard
      raise newException(OSError, "cannot replace '" & path & "': " & e.msg)

proc narrowToOwnerOnly*(path: string): bool =
  ## Take the group's and others' permission bits off the regular file at
  ## `path`, keeping the owner's (`0644` becomes `0600`). Returns whether the
  ## mode changed. A missing file, a symlink (the file it points to is not
  ## this caller's to change) or anything else that is not a regular file is
  ## left alone and returns false. Raises `OSError` when the file exists but
  ## its mode cannot be changed (another account owns it, say). Always false
  ## where there are no POSIX modes.
  when defined(posix):
    # Open the file itself (O_NOFOLLOW) and work on the descriptor, so the
    # file checked is the file changed. O_NONBLOCK: opening a FIFO that was
    # put at this path must not wait for a writer.
    let fd = posix.open(path.cstring,
                        O_RDONLY or O_CLOEXEC or O_NONBLOCK or privateNoFollow)
    if fd < 0:
      let err = osLastError()
      if err == OSErrorCode(ENOENT) or err == OSErrorCode(ELOOP):
        return false
      raiseOSError(err, "cannot open '" & path & "'")
    try:
      var st: Stat
      if fstat(fd, st) != 0:
        raiseOSError(osLastError(), "cannot inspect '" & path & "'")
      if not S_ISREG(st.st_mode):
        return false
      let mode = int(st.st_mode) and 0o7777
      let narrowed = mode and not 0o077
      if narrowed == mode:
        return false
      if fchmod(fd, Mode(narrowed)) != 0:
        raiseOSError(osLastError(), "cannot make '" & path & "' owner-only")
      true
    finally:
      discard posix.close(fd)
  else:
    discard path
    false
