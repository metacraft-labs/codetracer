## common/private_dir.nim — a new directory, and a new file, for this user alone.

when defined(posix):
  import std/os
  from std/posix import O_CLOEXEC, O_CREAT, O_EXCL, O_WRONLY, Mode
  import posix_mkdtemp
else:
  import std/[os, tempfiles]

proc createPrivateDir*(prefix: string; dir: string): string =
  ## A new, empty directory in `dir`, which exists. Nobody else can look into it
  ## from its first moment on: mkdtemp(3) makes it with mode 0700, while
  ## `tempfiles.createTempDir` leaves the mode to the umask. On Windows it has
  ## the access list of `dir`. The caller removes it. Raises `OSError`.
  when defined(posix):
    result = dir / prefix & "XXXXXX"
    if mkdtemp(result.cstring).isNil:
      raiseOSError(osLastError(), result)
  else:
    result = createTempDir(prefix, "", dir)

proc writeNewPrivateFile*(path, content: string) =
  ## `content` in a file made by this call, with mode 0600. Whatever already has
  ## the name, a link too, is left as it is and raises `OSError`; on Windows the
  ## file has the access list of its directory. Raises `IOError` when the content
  ## is not in the file whole.
  when defined(posix):
    # With O_CREAT and O_EXCL a link at `path` is not followed
    # (https://pubs.opengroup.org/onlinepubs/9799919799/functions/open.html).
    let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC,
                        Mode(0o600))
    if fd < 0: raiseOSError(osLastError(), path)
    var file: File
    if not file.open(FileHandle(fd), fmWrite):
      discard posix.close(fd)
      raise newException(IOError, "cannot write " & path)
    try: file.write(content)
    finally: file.close()
  else:
    writeFile(path, content)
  # Nim's `close` says nothing about what it could not write.
  if getFileSize(path) != content.len:
    raise newException(IOError, "cannot write all of " & path)
