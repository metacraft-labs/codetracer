## Every shell session has a folder of its own: made new, open to its user
## only, and removed when the session closes.
##
## No mocks: a real `sh` on a real pty.

when defined(windows):
  echo "SKIP shell_session_folder_test: the folder's mode is POSIX's"
else:
  import std/[json, os, posix, strutils, tempfiles, times, unittest]

  import nim_pty
  import shell_session

  proc readFolder(s: ShellSession): string =
    ## The report file's path as the shell itself was given it.
    let deadline = epochTime() + 20
    var ended = false
    while not ended and epochTime() < deadline:
      for message in s.poll(200):
        if message.hasKey("event"): result = message["event"].getStr
        if message.hasKey("exit"): ended = true

  template withUmask(mask: int; body: untyped) =
    let old = umask(Mode(mask))
    try: body
    finally: discard umask(old)

  template withOneFreeDescriptor(body: untyped) =
    ## `body` can open one file at a time, and no terminal, which needs two.
    var old: RLimit
    doAssert getrlimit(RLIMIT_NOFILE, old) == 0
    var low = old
    low.rlim_cur = 64
    doAssert setrlimit(RLIMIT_NOFILE, low) == 0
    var taken: seq[cint]
    while true:
      let fd = posix.open("/dev/null", O_RDONLY)
      if fd < 0: break
      taken.add fd
    discard posix.close(taken.pop)
    try: body
    finally:
      for fd in taken: discard posix.close(fd)
      doAssert setrlimit(RLIMIT_NOFILE, old) == 0

  proc foldersIn(tmp: string): seq[string] =
    for kind, path in walkDir(tmp): result.add path

  suite "a shell session's folder":
    setup:
      let oldTmp = getEnv("TMPDIR")
      let hadTmp = existsEnv("TMPDIR")
      let tmp = createTempDir("shell_session_folder_", "")
      putEnv("TMPDIR", tmp)
      let opts = ShellSessionOptions(shell: "/bin/sh", cols: 80, rows: 24, args: @["-c",
        "printf '\"%s\"\\n' \"$CODETRACER_SHELL_REPORT_FILE\" >> \"$CODETRACER_SHELL_REPORT_FILE\""])
    teardown:
      if hadTmp: putEnv("TMPDIR", oldTmp)
      else: delEnv("TMPDIR")
      removeDir(tmp)

    test "it is new, its user's alone, and gone after the session":
      # Other folders with similar names exist.
      var there: seq[string]
      for n in 1 .. 8:
        let folder = tmp / ("codetracer-shell-" & $(getCurrentProcessId() * 1000 + n))
        createDir(folder)
        writeFile(folder / "events.jsonl", "kept")
        there.add folder
      let s = startShellSession(opts)
      check s.dir notin there
      check s.dir.parentDir == tmp
      check getFilePermissions(s.dir) == {fpUserRead, fpUserWrite, fpUserExec}
      check s.readFolder == s.reportPath
      check s.reportPath.parentDir == s.dir
      let dir = s.dir
      s.close()
      check not dirExists(dir)
      for folder in there:
        check readFile(folder / "events.jsonl") == "kept"

    test "two sessions have two folders":
      let a = startShellSession(opts)
      let b = startShellSession(opts)
      check a.dir != b.dir
      a.close()
      check dirExists(b.dir)
      b.close()
      check not dirExists(b.dir)

    test "a session that cannot start leaves no folder":
      # No terminal.
      expect PtyError:
        withOneFreeDescriptor: discard startShellSession(opts)
      check foldersIn(tmp).len == 0
      # No report file: nothing can be created in the folder.
      expect IOError:
        withUmask(0o700): discard startShellSession(opts)
      check foldersIn(tmp).len == 0

    test "the first error is reported when the folder cannot be removed":
      # The folder cannot be listed, so it is not empty when it is removed.
      var heard = ""
      try:
        withUmask(0o400):
          withOneFreeDescriptor: discard startShellSession(opts)
      except CatchableError as e:
        heard = $e.name & ": " & e.msg
      check heard.startsWith("PtyError: ")
      # The removal did fail; as root it cannot.
      if geteuid() != 0: check foldersIn(tmp).len == 1
      for folder in foldersIn(tmp):
        setFilePermissions(folder, {fpUserRead, fpUserWrite, fpUserExec})
