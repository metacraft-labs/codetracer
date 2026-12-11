## private_file_test — `common/private_file`: a file only its owner can read,
## replaced atomically, and the narrowing of a file an older version wrote
## with the default mode.
##
## The mode and inode checks are POSIX-only; on other platforms the suite
## still checks that the content is replaced and nothing is left behind.

import std/[os, unittest]
when defined(posix):
  import std/posix

import private_file

proc scratchDir(name: string): string =
  result = getTempDir() / ("ct-private-file-test-" & $getCurrentProcessId() &
                           "-" & name)
  removeDir(result)
  createDir(result)

proc entries(dir: string): seq[string] =
  for kind, path in walkDir(dir, relative = true):
    result.add path

when defined(posix):
  proc modeOf(path: string): int =
    var st: Stat
    doAssert lstat(path.cstring, st) == 0, "cannot stat " & path
    int(st.st_mode) and 0o7777

  proc setMode(path: string; mode: int) =
    doAssert chmod(path.cstring, Mode(mode)) == 0, "cannot chmod " & path

  template withUmask(mask: int; body: untyped) =
    let previous = umask(Mode(mask))
    try:
      body
    finally:
      discard umask(previous)

suite "writePrivateFile":

  test "writes the content and leaves no staging file behind":
    let dir = scratchDir("content")
    let path = dir / "state.json"
    writePrivateFile(path, "{\"a\":1}")
    check readFile(path) == "{\"a\":1}"
    writePrivateFile(path, "second")
    check readFile(path) == "second"
    check entries(dir) == @["state.json"]
    removeDir(dir)

  when defined(posix):
    test "the file is 0600 whatever the umask":
      let dir = scratchDir("umask")
      for mask in [0o000, 0o022, 0o077, 0o277]:
        let path = dir / ("state-" & $mask)
        withUmask(mask):
          writePrivateFile(path, "x")
        checkpoint("umask " & $mask)
        check modeOf(path) == PrivateFileMode
        check readFile(path) == "x"
      removeDir(dir)

    test "an existing 0644 file is replaced by a private one, never rewritten in place":
      ## A second name for the old file keeps the old content: the new
      ## content went into a new file that was renamed over the path, so a
      ## reader of the old file never saw it truncated or half-written.
      let dir = scratchDir("replace")
      let path = dir / "state.json"
      let witness = dir / "witness"
      writeFile(path, "old content")
      setMode(path, 0o644)
      check link(path.cstring, witness.cstring) == 0
      withUmask(0o022):
        writePrivateFile(path, "new content")
      check readFile(path) == "new content"
      check modeOf(path) == PrivateFileMode
      check readFile(witness) == "old content"
      removeDir(dir)

    test "a symlink at the staging name is not written through":
      let dir = scratchDir("staging-link")
      let path = dir / "state.json"
      let victim = dir / "victim"
      writeFile(victim, "untouched")
      createSymlink(victim, privateTempPath(path, 0))
      writePrivateFile(path, "new content")
      check readFile(path) == "new content"
      check readFile(victim) == "untouched"
      removeDir(dir)

    test "a failed replacement leaves the destination as it was and no staging file":
      ## The destination is a non-empty directory, which `rename` cannot
      ## replace with a file (and which no permission bit can grant, so the
      ## case holds when the suite runs as root).
      let dir = scratchDir("failure")
      let path = dir / "state.json"
      createDir(path)
      writeFile(path / "keep", "kept")
      expect OSError:
        writePrivateFile(path, "new content")
      check dirExists(path)
      check readFile(path / "keep") == "kept"
      check entries(dir) == @["state.json"]
      removeDir(dir)

suite "narrowToOwnerOnly":

  test "a missing file is left alone":
    let dir = scratchDir("missing")
    check not narrowToOwnerOnly(dir / "absent")
    check entries(dir).len == 0
    removeDir(dir)

  when defined(posix):
    test "a 0644 file becomes 0600 and keeps its content":
      let dir = scratchDir("narrow")
      let path = dir / "ci-run.json"
      writeFile(path, "content")
      setMode(path, 0o644)
      check narrowToOwnerOnly(path)
      check modeOf(path) == 0o600
      check readFile(path) == "content"
      removeDir(dir)

    test "only the group's and others' bits are taken":
      let dir = scratchDir("owner-bits")
      let path = dir / "tool"
      writeFile(path, "x")
      setMode(path, 0o755)
      check narrowToOwnerOnly(path)
      check modeOf(path) == 0o700
      removeDir(dir)

    test "a file that is already private is not changed":
      let dir = scratchDir("private")
      let path = dir / "ci-run.json"
      writeFile(path, "x")
      setMode(path, 0o600)
      check not narrowToOwnerOnly(path)
      check modeOf(path) == 0o600
      removeDir(dir)

    test "a symlink is not followed":
      let dir = scratchDir("link")
      let target = dir / "target"
      let path = dir / "ci-run.json"
      writeFile(target, "x")
      setMode(target, 0o644)
      createSymlink(target, path)
      check not narrowToOwnerOnly(path)
      check modeOf(target) == 0o644
      removeDir(dir)
