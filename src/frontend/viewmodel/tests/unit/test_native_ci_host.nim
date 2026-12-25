## tests/unit/test_native_ci_host.nim
##
## Headless tests for `native_ci_host` (CTFEAT-M4): the GPUI and TUI host of
## the CI panel, which runs `ct ci --json …` as background child processes
## and feeds `CiPanelVM` through `ci_panel_bridge`. A temporary executable
## shell script stands in for `ct`: it prints canned `ct ci --json` output by
## subcommand (the shapes `test_ci_panel_bridge` pins), answers exit 3 with
## the unauthenticated JSON when `CT_FAKE_CI_UNAUTH` is set, and logs every
## argv it was started with, so these tests exercise the real process path
## (start, poll, read the output file) without a network. It refuses every
## subcommand and flag that `ct`'s own description does not declare
## (`test_support/ct_ci_declared_flags`).
##
## Native and POSIX only: the host starts `ct` through `/bin/sh`.

when defined(posix) and not defined(js):
  import std/[os, strutils, tables, tempfiles, times, unittest]
  import std/importutils
  from std/posix import nil

  import isonim/core/[signals, computation]
  import ../../viewmodels/ci_panel_vm
  import ../../host/native_ci_host
  import ../../../test_support/ct_ci_declared_flags

  const
    RunId = "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60"
    TraceId = "0193a6f2-77aa-7bbb-8ccc-0d1e2f3a4b5c"
    RecordingId = "77"
    UnauthEnv = "CT_FAKE_CI_UNAUTH"
    LogEnv = "CT_FAKE_CI_LOG"

    WhoamiJson = """{
  "authenticated": true, "source": "mcl-env", "profile": "default",
  "baseUrl": "http://127.0.0.1:8787", "userId": "u-1",
  "email": "dev@example.test", "displayName": "Dev Example",
  "authScheme": "bearer",
  "tenants": [{"tenantId": "0193a6f2-0000-7000-8000-000000000001",
               "slug": "orbit", "displayName": "Orbit", "role": "admin"}]
}"""
    UnauthJson = """{
  "authenticated": false, "error": "unauthenticated",
  "message": "No mcl credentials found.", "profile": "default",
  "source": "none", "expired": false,
  "remedy": "Run `mcl auth login` to sign in."
}"""
    RunsJson = """{
  "tenantId": "0193a6f2-0000-7000-8000-000000000001",
  "totalCount": 1, "page": 1, "pageSize": 50,
  "items": [{
    "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
    "tenantId": "0193a6f2-0000-7000-8000-000000000001",
    "projectId": "p-1", "sequenceNumber": 142, "status": "Failed",
    "repositoryUrl": "https://git.example.test/orbit/ledger",
    "headCommitSha": "9f2c1e7a4b", "baseCommitSha": "",
    "branchName": "fix/fee-rounding", "label": "pytest",
    "processMonitoring": true, "osInfo": "", "cpuModel": "",
    "queuedAt": "2026-12-19T00:10:00Z", "startedAt": "2026-12-19T00:10:01Z",
    "finishedAt": "2026-12-19T00:10:42Z", "durationSeconds": 41,
    "exitCode": 1}]
}"""
    ProcessesJson = """{
  "totalProcesses": 1,
  "roots": [{"process": {"pid": 4242, "parentPid": 1,
             "binaryPath": "/usr/bin/python3",
             "commandLine": "python3 -m pytest tests/test_fees.py",
             "exitCode": 1,
             "traceId": "0193a6f2-77aa-7bbb-8ccc-0d1e2f3a4b5c"},
             "children": []}]
}"""
    TracesJson = """{
  "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
  "traces": [{"id": "0193a6f2-77aa-7bbb-8ccc-0d1e2f3a4b5c",
              "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
              "tenantId": "0193a6f2-0000-7000-8000-000000000001",
              "fileName": "test_fees.zip", "sizeBytes": 18432, "s3Key": "",
              "contentHash": "sha256:00", "uploadedAt": "", "pid": 4242}]
}"""
    LogsJson = """{
  "runId": "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60",
  "chunks": [{"sequence": 1, "lines": [
    {"ts": "t1", "stream": "stdout", "text": "collected 3 items", "pid": 4242},
    {"ts": "t2", "stream": "stderr", "text": "AssertionError: 100.01 != 100.00", "pid": 4242}]}],
  "nextSequence": 1, "isFinal": true
}"""
    HttpsAnswer = """{"downloadUrl": "https://ci.example.test/t.zip"}"""

  proc heredoc(json: string): string =
    "cat <<'CT_FAKE_JSON'\n" & json & "\nCT_FAKE_JSON\n"

  proc fakeCtScript(address, downloaded, whoami, store: string): string =
    ## `ct` as the host runs it: `ct ci --json [--org=…] <sub> …` and
    ## `ct import <bundle> <folder>`. `address` and `downloaded` are what the
    ## two `ct ci --json download` calls print; `whoami` and
    ## `store`, which puts the download at `$out`, are shell text.
    "#!/bin/sh\n" &
    "if [ -n \"$" & LogEnv & "\" ]; then echo \"$*\" >> \"$" & LogEnv & "\"; fi\n" &
    "if [ \"$1\" = import ]; then\n" &
    "  [ -f \"$2\" ] && mkdir \"$3\" || exit 1\n" &
    "  echo \"importing $2\"\n" &
    "  echo \"recorded with id " & RecordingId & "\"\n" &
    "  exit 0\n" &
    "fi\n" &
    shellCtCiCheck() &
    "shift\n" &
    "check_ct_ci \"$@\"\n" &
    "if [ -n \"$" & UnauthEnv & "\" ]; then\n" &
    heredoc(UnauthJson) &
    "  exit 3\n" &
    "fi\n" &
    "case \"$sub\" in\n" &
    "  whoami)\n" & whoami & "  ;;\n" &
    "  runs)\n" & heredoc(RunsJson) & "  ;;\n" &
    "  processes)\n" & heredoc(ProcessesJson) & "  ;;\n" &
    "  traces)\n" & heredoc(TracesJson) & "  ;;\n" &
    "  logs)\n" & heredoc(LogsJson) & "  ;;\n" &
    "  download)\n" &
    "    out=\"\"\n" &
    "    for a in \"$@\"; do\n" &
    "      case \"$a\" in --output=*) out=\"${a#--output=}\" ;; esac\n" &
    "    done\n" &
    "    if [ -z \"$out\" ]; then\n" & heredoc(address) & "    exit 0; fi\n" &
    "    " & store & "\n" &
    heredoc(downloaded) &
    "  ;;\n" &
    "  *) echo '{\"error\": \"unknown subcommand\"}'; exit 1 ;;\n" &
    "esac\n"

  type
    Fixture = ref object
      dir: string
      ct: string
      log: string
      opened: seq[(string, string)]
      homeBefore: string

  proc newFixture(address = HttpsAnswer; downloaded = HttpsAnswer;
                  whoami = heredoc(WhoamiJson);
                  store = "echo bundle > \"$out\""): Fixture =
    # Without links: a refusal names a folder by its real path.
    result = Fixture(dir: expandFilename(createTempDir("ct-native-ci-host-", "")),
                     homeBefore: getEnv("CODETRACER_HOME"))
    # Whatever the umask is, the folder all of this is in is this user's alone.
    doAssert posix.chmod(result.dir.cstring, posix.Mode(0o700)) == 0
    # The host's job files and traces live under `ctCacheDir()`; keep them in
    # this test's own directory.
    putEnv("CODETRACER_HOME", result.dir / "home")
    result.ct = result.dir / "fake-ct"
    writeFile(result.ct, fakeCtScript(address, downloaded, whoami, store))
    setFilePermissions(result.ct, {fpUserRead, fpUserWrite, fpUserExec})
    result.log = result.dir / "argv.log"
    putEnv(LogEnv, result.log)
    delEnv(UnauthEnv)

  proc close(f: Fixture) =
    delEnv(LogEnv)
    delEnv(UnauthEnv)
    if f.homeBefore.len > 0: putEnv("CODETRACER_HOME", f.homeBefore)
    else: delEnv("CODETRACER_HOME")
    try: removeDir(f.dir) except CatchableError: discard

  proc loggedArgv(f: Fixture): seq[string] =
    if not fileExists(f.log):
      return @[]
    for line in readFile(f.log).splitLines():
      if line.strip().len > 0:
        result.add line.strip()

  proc cache(f: Fixture; name: string): string =
    ## A folder of the host's: `ctCacheDir()` is `$CODETRACER_HOME/cache`.
    f.dir / "home" / "cache" / name

  proc makeFolder(f: Fixture; path: string; mode: int) =
    ## With exactly `mode`, whatever the umask.
    createDir(path)
    doAssert posix.chmod(path.cstring, posix.Mode(mode)) == 0

  proc entries(dir: string): seq[string] =
    for (kind, path) in walkDir(dir): result.add path

  proc newHost(f: Fixture; vm: CiPanelVM): NativeCiHost =
    let ct = f.ct
    let dir = f.dir
    newNativeCiHost(vm,
      ctBinary = proc(): string = ct,
      resolveFolder = proc(id: string): string = dir / ("resolved-" & id),
      openFolder = proc(recordingId, folder: string): string =
        f.opened.add((recordingId, folder))
        "")

  proc pumpUntil(h: NativeCiHost; done: proc(): bool;
                 timeoutMs = 15_000): bool =
    ## `poll` from a loop, as the front-ends do, until `done` or the timeout.
    let deadline = epochTime() + float(timeoutMs) / 1000.0
    while epochTime() < deadline:
      discard h.poll()
      if done():
        return true
      sleep(20)
    discard h.poll()
    done()

  suite "native_ci_host over a fake ct":
    test "refresh runs whoami then runs and fills the ViewModel":
      let f = newFixture()
      defer: f.close()
      let vm = createCiPanelVM()
      let h = f.newHost(vm)
      h.refresh()
      check h.running
      proc signedInWithRuns(): bool =
        vm.authState.val == casAuthenticated and vm.runs.val.len > 0 and
          not h.running
      check h.pumpUntil(signedInWithRuns)
      check vm.authUser.val == "Dev Example"
      check vm.runs.val.len == 1
      check vm.runs.val[0].runId == RunId
      check vm.runs.val[0].status == crsFailed
      let argv = f.loggedArgv()
      check argv.len == 2
      check argv[0] == "ci --json whoami"
      check argv[1].startsWith("ci --json ")
      check argv[1].contains(" runs --page-size=")

      # Expanding the run loads its processes, traces and log.
      vm.toggleRunExpanded(RunId)
      check h.running
      proc detailsLoaded(): bool =
        vm.runLogs.val.hasKey(RunId) and vm.runTraces.val.hasKey(RunId) and
          vm.runProcesses.val.hasKey(RunId) and not h.running
      check h.pumpUntil(detailsLoaded)
      check vm.runLogs.val[RunId].len == 2
      check vm.runTraces.val[RunId].len == 1
      # The commands' output files are readable by this user only.
      check getFilePermissions(f.cache(CiJobsDirName)) ==
        {fpUserRead, fpUserWrite, fpUserExec}
      h.stop()

    test "an unauthenticated exit 3 gives casUnauthenticated":
      let f = newFixture()
      defer: f.close()
      putEnv(UnauthEnv, "1")
      let vm = createCiPanelVM()
      let h = f.newHost(vm)
      h.refresh()
      proc signedOut(): bool =
        vm.authState.val == casUnauthenticated and not h.running
      check h.pumpUntil(signedOut)
      check vm.authRemedy.val == "Run `mcl auth login` to sign in."
      check vm.runs.val.len == 0
      # whoami answered unauthenticated: runs was never asked for.
      check f.loggedArgv() == @["ci --json whoami"]

    test "a refused argv never starts a process":
      let f = newFixture()
      defer: f.close()
      let vm = createCiPanelVM()
      let h = f.newHost(vm)
      privateAccess(CiPanelBridge)
      let run = h.bridge.runCommand
      var answers: seq[CiCommandResult] = @[]
      for argv in [@["--json", "download", RunId, TraceId],
                   @["--json", "--token=abc", "runs"],
                   @["--json", "--base-url=http://evil.test", "runs"],
                   @["--json", "cancel", "--force"],
                   @["--json", "run", "--", "rm", "-rf", "/"],
                   @["whoami"]]:
        run(argv, proc(res: CiCommandResult) = answers.add(res))
      check answers.len == 6
      for a in answers:
        check a.exitCode == 2
        check a.error.startsWith("refused: ")
      # Neither do bad ids reach the CLI through the ViewModel's hooks.
      vm.triggerCancelRun("--token=abc")
      vm.triggerRetryRun("not-a-run")
      vm.triggerOpenTrace("not-a-run", TraceId)
      h.openCiTrace(RunId, "../../etc/passwd")
      check h.takeNote() == "not a CodeTracer CI trace reference"
      check not h.running
      sleep(100)
      discard h.poll()
      check f.loggedArgv().len == 0

    test "openCiTrace downloads, imports and opens the resolved folder":
      let f = newFixture()
      defer: f.close()
      let vm = createCiPanelVM()
      let h = f.newHost(vm)
      h.openCiTrace(RunId, TraceId)
      check h.running
      check h.takeNote().startsWith("downloading CI trace " & TraceId[0 .. 7])
      proc traceOpened(): bool = f.opened.len > 0 and not h.running
      check h.pumpUntil(traceOpened)
      check f.opened == @[(RecordingId, f.dir / ("resolved-" & RecordingId))]
      check h.takeNote() == "opened the CI trace " & TraceId[0 .. 7]
      let argv = f.loggedArgv()
      check argv.len == 3
      let download = "ci --json download " & RunId & " " & TraceId
      check argv[0] == download & " --url-only"
      check argv[1].startsWith(download & " --output=")
      check argv[2].startsWith("import ")
      # Only this user can read the folder, and nothing is left in it.
      check getFilePermissions(f.cache(CiTraceCacheDirName)) ==
        {fpUserRead, fpUserWrite, fpUserExec}
      check entries(f.cache(CiTraceCacheDirName)).len == 0

      # The same trace opens a second time.
      h.openCiTrace(RunId, TraceId)
      proc openedAgain(): bool = f.opened.len > 1 and not h.running
      check h.pumpUntil(openedAgain)
      check f.opened.len == 2

    test "opening a trace that is being opened starts nothing":
      let f = newFixture()
      defer: f.close()
      let h = f.newHost(createCiPanelVM())
      h.openCiTrace(RunId, TraceId)
      discard h.takeNote()
      h.openCiTrace(RunId, TraceId.toUpperAscii())
      check "already being opened" in h.takeNote()
      proc traceOpened(): bool = f.opened.len > 0 and not h.running
      check h.pumpUntil(traceOpened)
      check f.opened.len == 1
      check f.loggedArgv().len == 3

    test "only https URLs are accepted":
      for answer in ["""{"downloadUrl": "http://ci.example.test/t.zip"}""",
                     """{"downloadUrl": "file:///t.zip"}""",
                     """{"downloadUrl": "ftp://ci.example.test/t.zip"}""",
                     """{"downloadUrl": ""}""",
                     """{"runId": "x"}"""]:
        checkpoint(answer)
        let f = newFixture(address = answer)
        defer: f.close()
        let h = f.newHost(createCiPanelVM())
        h.openCiTrace(RunId, TraceId)
        proc ended(): bool = not h.running
        check h.pumpUntil(ended)
        check h.takeNote() == CiNotHttpsText
        # The one command that ran is the lookup; no download did.
        check f.loggedArgv() ==
          @["ci --json download " & RunId & " " & TraceId & " --url-only"]
        check f.opened.len == 0

    test "only https URLs are accepted, in the second answer too":
      let f = newFixture(
        downloaded = """{"downloadUrl": "http://ci.example.test/t.zip"}""")
      defer: f.close()
      let h = f.newHost(createCiPanelVM())
      h.openCiTrace(RunId, TraceId)
      proc ended(): bool = not h.running
      check h.pumpUntil(ended)
      check h.takeNote() == CiNotHttpsText
      let argv = f.loggedArgv()
      check argv.len == 2
      check " --output=" in argv[^1]
      # Not imported, and the file that download wrote is gone.
      check not fileExists(argv[^1].split(" --output=")[^1])
      check entries(f.cache(CiTraceCacheDirName)).len == 0
      check f.opened.len == 0

    test "a downloaded file that cannot be deleted is named, and not imported":
      # A folder in the file's place: deleting a file never removes one.
      let f = newFixture(
        downloaded = """{"downloadUrl": "http://ci.example.test/t.zip"}""",
        store = "mkdir \"$out\"")
      defer: f.close()
      let h = f.newHost(createCiPanelVM())
      h.openCiTrace(RunId, TraceId)
      proc ended(): bool = not h.running
      check h.pumpUntil(ended)
      let argv = f.loggedArgv()
      check argv.len == 2
      let path = argv[^1].split(" --output=")[^1]
      check dirExists(path)
      check h.takeNote().startsWith("could not delete " & path & ": ")
      check f.opened.len == 0

    test "a folder that is a link, or that others can use, is refused":
      for name in [CiTraceCacheDirName, CiJobsDirName]:
        for asLink in [true, false]:
          checkpoint(name & (if asLink: " as a link" else: " with mode 0777"))
          let f = newFixture()
          defer: f.close()
          let elsewhere = f.dir / "elsewhere"
          createDir(elsewhere)
          setFilePermissions(elsewhere, {fpUserRead, fpUserWrite, fpUserExec})
          f.makeFolder(f.dir / "home", 0o755)
          f.makeFolder(f.cache(""), 0o755)
          if asLink:
            createSymlink(elsewhere, f.cache(name))
          else:
            createDir(f.cache(name))
            check posix.chmod(f.cache(name).cstring, posix.Mode(0o777)) == 0
          let vm = createCiPanelVM()
          let h = f.newHost(vm)
          h.openCiTrace(RunId, TraceId)
          check not h.running
          let why = h.takeNote()
          check " is not private: " in why
          let reason = if asLink: "symbolic link" else: "other users"
          check reason in why
          check f.loggedArgv().len == 0
          check entries(elsewhere).len == 0
          if name == CiJobsDirName:
            h.refresh()
            check not h.running
            check vm.authState.val == casError
            check " is not private: " in vm.authError.val

    test "every folder on the way to the cache is checked":
      type Way = enum
        home, stickyParent, openParent, openGrandparent, openCache, linkedCache,
        linkedCacheOpen, linkedCacheSticky, linkToFolder, linkThroughOpen, groupParent, groupCache
      for way in Way:
        checkpoint($way)
        let f = newFixture()
        defer: f.close()
        let place = f.dir / "place"
        let real = f.dir / "real"
        var named = ""   # the folder a refusal has to name; "" when allowed
        f.makeFolder(real, 0o755)
        if way in {linkToFolder, linkThroughOpen}:
          if way == linkThroughOpen:
            f.makeFolder(real, 0o777)
            named = real
          f.makeFolder(real / "inner", 0o755)
          createSymlink(real / "inner", place)
        else:
          f.makeFolder(place, 0o755)
        let codetracerHome = place / "home"
        let cache = codetracerHome / "cache"
        f.makeFolder(codetracerHome, 0o755)
        case way
        of home, linkToFolder, linkThroughOpen: discard
        of stickyParent: f.makeFolder(place, 0o1777)
        of openParent:
          f.makeFolder(codetracerHome, 0o777)
          named = codetracerHome
        of openGrandparent:
          f.makeFolder(place, 0o777)
          named = place
        of openCache:
          f.makeFolder(cache, 0o777)
          named = cache
        of groupParent, groupCache:
          # Whether the account that runs this has a private group decides.
          let shared = if way == groupParent: place else: cache
          f.makeFolder(shared, 0o775)
          var st: posix.Stat
          doAssert posix.stat(shared.cstring, st) == 0
          let entry = posix.getpwuid(posix.geteuid())
          let loginGid = if entry.isNil: -1 else: int(entry.pw_gid)
          if not ciGroupIsOurs(int(st.st_gid), loginGid, int(posix.geteuid())):
            named = shared
        of linkedCache:
          createSymlink(real, cache)
        of linkedCacheOpen, linkedCacheSticky:
          # Where the link ends, sticky is not enough.
          f.makeFolder(real, if way == linkedCacheOpen: 0o777 else: 0o1777)
          createSymlink(real, cache)
          named = real
        putEnv("CODETRACER_HOME", codetracerHome)
        let vm = createCiPanelVM()
        let h = f.newHost(vm)
        h.openCiTrace(RunId, TraceId)
        proc ended(): bool = not h.running
        check h.pumpUntil(ended)
        if named.len == 0:
          check f.opened.len == 1
          check getFilePermissions(cache / CiTraceCacheDirName) ==
            {fpUserRead, fpUserWrite, fpUserExec}
        else:
          check h.takeNote().startsWith("The folder " & named & " cannot be used for ")
          # Nothing was started, and nothing made in a folder that will not do.
          check f.loggedArgv().len == 0
          check not dirExists(cache / CiTraceCacheDirName)
          check not dirExists(cache / CiJobsDirName)
          if way in {openParent, openGrandparent}:
            check not dirExists(cache)
          # The commands' own folder is held to the same rule.
          h.refresh()
          check not h.running
          check ("The folder " & named & " cannot be used for ") in vm.authError.val

    test "an error on the way names the folder it is about":
      let f = newFixture()
      defer: f.close()
      # Refused by the system for every account, root included.
      var bad = @[(f.dir / 'n'.repeat(300), f.dir / 'n'.repeat(300))]
      when defined(linux):
        bad.add(("/proc/ct-none", "/proc/ct-none"))
      for (codetracerHome, named) in bad:
        checkpoint(named)
        putEnv("CODETRACER_HOME", codetracerHome)
        let h = f.newHost(createCiPanelVM())
        h.openCiTrace(RunId, TraceId)
        check not h.running
        let why = h.takeNote()
        check why.startsWith("Could not make the folder " &
          codetracerHome / "cache" / CiTraceCacheDirName & ": " & named & ": ")
        check f.loggedArgv().len == 0

    test "a command that does not end is killed and answered":
      let f = newFixture(whoami = "    exec sleep 60\n")
      defer: f.close()
      let vm = createCiPanelVM()
      let h = f.newHost(vm)
      h.commandLimitMs = 1000
      h.refresh()
      proc ended(): bool = not h.running
      check h.pumpUntil(ended)
      check vm.authState.val == casError
      check ciTooSlowText(1000) in vm.authError.val

    test "a command that writes too much is killed and answered":
      let f = newFixture(whoami = "    head -c 200000 /dev/zero; exec sleep 60\n")
      defer: f.close()
      let vm = createCiPanelVM()
      let h = f.newHost(vm)
      h.outputLimitBytes = 100_000
      h.refresh()
      proc ended(): bool = not h.running
      check h.pumpUntil(ended)
      check vm.authState.val == casError
      check "wrote more than 100000 bytes" in vm.authError.val
      check entries(f.cache(CiJobsDirName)).len == 0

    test "stop kills a command that ignores being asked to end":
      let f = newFixture()
      defer: f.close()
      let pidFile = f.dir / "pid"
      writeFile(f.ct, "#!/bin/sh\ntrap '' TERM\necho $$ > " &
                      quoteShell(pidFile) & "\nexec sleep 60\n")
      let h = f.newHost(createCiPanelVM())
      h.refresh()
      proc startedUp(): bool =
        fileExists(pidFile) and readFile(pidFile).endsWith("\n")
      check h.pumpUntil(startedUp)
      let pid = posix.Pid(parseInt(readFile(pidFile).strip()))
      check posix.kill(pid, 0) == 0
      h.stop()
      check not h.running
      check posix.kill(pid, 0) != 0

    test "a ct that cannot be found answers at once":
      let f = newFixture()
      defer: f.close()
      let vm = createCiPanelVM()
      let h = newNativeCiHost(vm,
        ctBinary = proc(): string = "",
        resolveFolder = nil, openFolder = nil)
      h.refresh()
      check not h.running
      check vm.authState.val == casError
      check NoCtForCiText in vm.authError.val
else:
  echo "test_native_ci_host: POSIX native only; skipped"
