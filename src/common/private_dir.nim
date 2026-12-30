## common/private_dir.nim — a new directory for this user alone.

when defined(posix):
  import std/os
  import posix_mkdtemp
else:
  import std/tempfiles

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
