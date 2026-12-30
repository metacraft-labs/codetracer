## tests/unit/test_ci_panel_bridge.nim
##
## Headless tests for `ci_panel_bridge` (CTFEAT-M4, CIP-AREQ2/4): the bridge
## that feeds `CiPanelVM` from the real `ct ci --json` CLI. A scripted runner
## stands in for the host: it records every argv the bridge asks for and
## answers with output in the exact shape `ct ci --json` prints
## (`src/ct/ci/ci_commands.nim`), so these tests pin both directions of the
## contract without a network or a `ct` binary. That `ct` itself accepts the
## argvs is `src/tests/cli/ct_ci_bridge_argv_test.nim`'s to check.

import std/[json, options, sequtils, strutils, tables, unittest]

import isonim/core/[signals, computation]
import isonim/viewmodel
import ../../backend/mock_backend
import ../../store/replay_data_store
import ../../viewmodels/[editor_vm, ci_panel_vm, ci_panel_bridge, virtual_file_model]

const
  RunId = "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60"
  TraceId = "0193a6f2-77aa-7bbb-8ccc-0d1e2f3a4b5c"
  TenantId = "0193a6f2-0000-7000-8000-000000000001"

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
    {"ts": "t2", "stream": "stdout", "text": "FAILED tests/test_fees.py::test_split_total", "pid": 4242},
    {"ts": "t3", "stream": "stderr", "text": "AssertionError: 100.01 != 100.00", "pid": 4242}]}],
  "nextSequence": 1, "isFinal": true
}"""

type
  ScriptedRunner = ref object
    calls: seq[seq[string]]
    answers: Table[string, CiCommandResult]
    deferred: seq[(seq[string], CiCommandDone)]
    holdAll: bool

proc key(args: seq[string]): string = args.join(" ")

proc answer(r: ScriptedRunner; args: seq[string]; stdout: string; exitCode = 0) =
  r.answers[key(args)] = CiCommandResult(exitCode: exitCode, stdout: stdout)

proc runner(r: ScriptedRunner): CiCommandRunner =
  result = proc(args: seq[string]; onDone: CiCommandDone) =
    doAssert validateCiBridgeArgs(args).ok, "bridge built a refused argv: " & key(args)
    r.calls.add args
    if r.holdAll:
      r.deferred.add((args, onDone))
    elif r.answers.hasKey(key(args)):
      onDone(r.answers[key(args)])
    else:
      onDone(CiCommandResult(exitCode: 1, stdout: "",
                             error: "no scripted answer for " & key(args)))

proc release(r: ScriptedRunner) =
  let pending = r.deferred
  r.deferred = @[]
  r.holdAll = false
  for (args, onDone) in pending:
    onDone(r.answers.getOrDefault(key(args),
      CiCommandResult(exitCode: 1, error: "no scripted answer")))

proc newEditor(): EditorVM =
  createEditorVM(createReplayDataStore(newMockBackendService().toBackendService()))

proc scriptedHappyPath(): ScriptedRunner =
  result = ScriptedRunner()
  result.answer(ciWhoamiArgs(), WhoamiJson)
  result.answer(ciRunsArgs(TenantId), RunsJson)
  result.answer(ciProcessesArgs(RunId), ProcessesJson)
  result.answer(ciTracesArgs(RunId), TracesJson)
  result.answer(ciLogsArgs(RunId), LogsJson)

proc holdRunsAnswer(r: ScriptedRunner; b: CiPanelBridge): CiCommandDone =
  ## Starts a refresh, answers its `whoami`, and leaves its `runs` command
  ## pending: the returned callback delivers that answer whenever the test
  ## wants it. The runner answers at once again afterwards.
  r.holdAll = true
  b.refresh()
  let (whoamiArgs, whoamiDone) = r.deferred[0]
  r.deferred = @[]
  whoamiDone(r.answers[key(whoamiArgs)])
  doAssert r.deferred.len == 1
  let (runsArgs, runsDone) = r.deferred[0]
  doAssert runsArgs == ciRunsArgs(TenantId)
  r.deferred = @[]
  r.holdAll = false
  runsDone

proc lateRunsAnswers(): seq[CiCommandResult] =
  ## What an older refresh's `runs` command may still answer: runs, or a
  ## failure. Applied by mistake, each would show in a different place.
  @[CiCommandResult(exitCode: 0, stdout: RunsJson),
    CiCommandResult(exitCode: 1, stdout: "{\"message\": \"late failure\"}")]

type Disk = ref object
  ## A file system with nothing but folders and links, for the folder rule.
  at: Table[string, CiFolderFacts]
  made: seq[string]

proc folder(owner = cfoUs; mode = 0o700): CiFolderFacts =
  CiFolderFacts(found: true, isDir: true, owner: owner, mode: mode)

proc link(target: string; owner = cfoUs): CiFolderFacts =
  CiFolderFacts(found: true, isLink: true, owner: owner, mode: 0o777, target: target)

proc newDisk(system = cfoRoot): Disk =
  ## A home, and the shared folder for temporary files.
  result = Disk()
  result.at["/"] = folder(system, 0o755)
  result.at["/base"] = folder(system, 0o755)
  result.at["/base/u"] = folder(mode = 0o755)
  result.at["/tmp"] = folder(system, 0o1777)

proc problem(d: Disk; root: string): string =
  proc look(path: string): CiFolderFacts = d.at.getOrDefault(path)
  proc make(path: string) =
    d.at[path] = folder()
    d.made.add path
  ciPrivateDirProblem(root, "ci-traces", look, make)

suite "ci_panel_bridge argv contract":
  test "builders produce argv the validator accepts":
    for args in [ciWhoamiArgs(), ciRunsArgs(), ciRunsArgs(TenantId),
                 ciProcessesArgs(RunId), ciTracesArgs(RunId), ciLogsArgs(RunId),
                 ciCancelArgs(RunId), ciRetryArgs(RunId)]:
      check validateCiBridgeArgs(args).ok
    check ciRunsArgs(TenantId) == @["--json", "--org=" & TenantId, "runs", "--page-size=50"]
    check ciRunsArgs("orbit") == @["--json", "runs", "--page-size=50"]

  test "validator refuses everything the panel does not build":
    let refused = @[
      @["whoami"],                                         # no --json
      @["--json"],                                         # no subcommand
      @["--json", "download", RunId, TraceId],             # download is the opener's
      @["--json", "token", "create"],
      @["--json", "run", "--", "rm", "-rf", "/"],
      @["--json", "--token=abc", "runs"],
      @["--json", "--base-url=http://evil.test", "runs"],
      @["--json", "--org=orbit", "runs"],                  # org must be a UUID
      @["--json", "logs", "--pid=1"],                      # option as run id
      @["--json", "logs", RunId, "--limit=5000"],
      @["--json", "logs", RunId, "--follow"],
      @["--json", "processes", "../../etc/passwd"],
      @["--json", "processes", RunId, RunId],
      @["--json", "runs", "--page-size=0"],
      @["--json", "whoami", "extra"],
    ]
    for args in refused:
      check not validateCiBridgeArgs(args).ok
    check validateCiTraceRef(RunId, TraceId)
    check not validateCiTraceRef(RunId, "../x")
    check not validateCiTraceRef("", TraceId)

  test "parseCiJson tolerates narration before the JSON and rejects garbage":
    check parseCiJson("Warning: something\n{\"a\": 1}\n"){"a"}.getInt() == 1
    check parseCiJson("").isNil
    check parseCiJson("not json at all").isNil
    check parseCiJson("{broken").isNil

  test "an unchecked argv is logged escaped, on one short line":
    check ciLoggableArgv(@["--json", "a b\n\e[31m"]) ==
      "\"--json\" \"a b\\x0A\\x1B[31m\""
    let long = ciLoggableArgv(@['x'.repeat(5000), "y"])
    check long.len < 400
    check long.endsWith("...")
    check '\n' notin validateCiBridgeArgs(@["--json", "a\nb"]).reason

  test "only https URLs are accepted":
    for (address, https) in [("https://ci.example.test/t.zip", true),
                             ("HTTPS://ci.example.test/t.zip", true),
                             ("http://ci.example.test/t.zip", false),
                             ("file:///t.zip", false),
                             ("ftp://ci.example.test/t.zip", false),
                             (" https://ci.example.test/t.zip", false),
                             ("httpsx://ci.example.test/t.zip", false),
                             ("https:", false),
                             ("https://", false),
                             ("", false)]:
      checkpoint(address)
      check ciDownloadIsHttps(%*{"downloadUrl": address}) == https
    check not ciDownloadIsHttps(%*{"runId": RunId})
    check not ciDownloadIsHttps(%*{"downloadUrl": 5})
    check not ciDownloadIsHttps(%*["https://ci.example.test/t.zip"])
    check not ciDownloadIsHttps(nil)

  test "a folder is private only when it is a real one, ours, and closed":
    proc refusal(isLink = false; isDir = true; ours = true; mode = 0o700): string =
      ciPrivateDirRefusal("/c/ci-traces", isLink, isDir, ours, mode)
    check refusal() == ""
    check refusal(mode = 0o500) == ""
    check "symbolic link" in refusal(isLink = true)
    check "not a directory" in refusal(isDir = false)
    check "another user" in refusal(ours = false)
    for mode in [0o777, 0o755, 0o710, 0o701, 0o702, 0o720]:
      check "other users" in refusal(mode = mode)
    check "/c/ci-traces" in refusal(ours = false)

  test "text for a log is escaped, on one short line":
    check ciLoggableText("one\ntwo \e[31mred") == "\"one\\x0Atwo \\x1B[31mred\""
    let long = ciLoggableText("x\n".repeat(5000))
    check long.len == 303
    check long.endsWith("...")
    check '\n' notin long
    # The text is cut before it is escaped; what is logged is the same.
    for part in ["x", "\e", "\"", "\xC3\xA9"]:
      for count in [0, 1, 149, 150, 151, 297, 298, 299, 300, 301, 302]:
        checkpoint(escape(part) & " " & $count)
        let whole = escape(part.repeat(count))
        check ciLoggableText(part.repeat(count)) ==
          (if whole.len > 300: whole[0 ..< 300] & "..." else: whole)
    when defined(js):
      # Escaped whole, this is longer than an array can be there.
      check ciLoggableText("\xFF".repeat(34_000_000)).len == 303

  test "whose a folder is":
    const
      WithRoot = "         0          0 4294967295\n"
      WithoutRoot = "      1000       1000          1\n"
      OwnRoot = "         0       1000          1\n"
      Container = "         0       1000          1\n         1     100000      65536\n"
      AsNobody = "     65534       1000          1\n"
    check ciFolderOwner(1000, 1000, WithRoot) == cfoUs
    check ciFolderOwner(0, 0, WithRoot) == cfoUs
    check ciFolderOwner(0, 1000, WithRoot) == cfoRoot
    check ciFolderOwner(1001, 1000, WithRoot) == cfoOther
    check ciFolderOwner(65534, 1000, WithRoot) == cfoOther
    check ciFolderOwner(65534, 1000, "") == cfoOther
    check ciFolderOwner(65534, 1000, WithoutRoot) == cfoUnknown
    check ciFolderOwner(1001, 1000, WithoutRoot) == cfoOther
    # A namespace whose root is this user: the system's root is left out.
    for map in [OwnRoot, Container]:
      check ciFolderOwner(0, 0, map) == cfoUs
      check ciFolderOwner(65534, 0, map) == cfoUnknown
    # Running as the number that everyone left out shows as.
    check ciFolderOwner(65534, 65534, AsNobody) == cfoUnknown
    check ciFolderOwner(65534, 65534, WithRoot) == cfoUs
    check ciFolderOwner(65534, 65534, "") == cfoUs

  test "a group is ours when it is this user's private one":
    check ciGroupIsOurs(gid = 1000, loginGid = 1000, uid = 1000)
    # A group several accounts share, ours or not.
    check not ciGroupIsOurs(gid = 100, loginGid = 100, uid = 1000)
    check not ciGroupIsOurs(gid = 100, loginGid = 1000, uid = 1000)
    # Another group that happens to have our account's number.
    check not ciGroupIsOurs(gid = 1000, loginGid = 100, uid = 1000)
    # An account the password database does not have.
    check not ciGroupIsOurs(gid = 1000, loginGid = -1, uid = 1000)

  test "write access for the private group is allowed, for others it is not":
    for place in ["/srv", "/srv/cache"]:
      for (gid, mode, allowed) in [(1000, 0o775, true), (1000, 0o770, true),
                                   (100, 0o775, false), (100, 0o770, false),
                                   (1000, 0o777, false), (1000, 0o757, false)]:
        checkpoint(place & " gid " & $gid & " mode " & $mode)
        let d = newDisk()
        d.at["/srv"] = folder()
        d.at["/srv/cache"] = folder()
        var facts = folder(mode = mode)
        facts.groupIsOurs = ciGroupIsOurs(gid, loginGid = gid, uid = 1000)
        d.at[place] = facts
        let problem = d.problem("/srv/cache")
        if allowed:
          check problem == ""
        else:
          check problem.startsWith("The folder " & place & " cannot be used for ")
          check problem.endsWith("other users can write to it. " &
                                 "Its owner can change that with chmod go-w.")
    # The host's own folder is closed to every group.
    let d = newDisk()
    d.at["/srv"] = folder()
    d.at["/srv/cache"] = folder()
    var own = folder(mode = 0o770)
    own.groupIsOurs = true
    d.at["/srv/cache/ci-traces"] = own
    check "other users have access to it" in d.problem("/srv/cache")

  test "a normal home's cache folder is made private":
    let d = newDisk()
    check d.problem("/base/u/.cache/codetracer") == ""
    check d.made == @["/base/u/.cache", "/base/u/.cache/codetracer",
                      "/base/u/.cache/codetracer/ci-traces"]
    # The same folders are accepted when they are there already.
    d.made = @[]
    d.at["/base/u/.cache/codetracer"] = folder(mode = 0o755)
    check d.problem("/base/u/.cache/codetracer") == ""
    check d.made.len == 0

  test "a cache root in a sticky shared folder is allowed":
    let d = newDisk()
    check d.problem("/tmp/mine/cache") == ""
    # What another account made there is not.
    d.at["/tmp/theirs"] = folder(cfoOther)
    check d.problem("/tmp/theirs/cache").startsWith("The folder /tmp/theirs cannot be used")

  test "every folder on the way is checked, before anything is made below it":
    for (facts, why) in [(folder(mode = 0o777), "other users can write to it"),
                         (folder(mode = 0o775), "other users can write to it"),
                         (folder(cfoOther), "it belongs to another user"),
                         (CiFolderFacts(found: true, owner: cfoUs, mode: 0o600),
                          "it is not a directory")]:
      for place in ["/srv", "/srv/a", "/srv/a/b", "/srv/a/b/cache"]:
        checkpoint(place & ": " & why)
        let d = newDisk()
        for p in ["/srv", "/srv/a", "/srv/a/b"]:
          d.at[p] = folder()
        d.at[place] = facts
        let problem = d.problem("/srv/a/b/cache")
        check problem.startsWith("The folder " & place & " cannot be used for " &
                                 "/srv/a/b/cache/ci-traces: ")
        check why in problem
        # What to do about it is said only where it would help.
        check ("chmod" in problem) == ("can write" in why)
        check d.made.len == 0

  test "the cache root itself must be this user's":
    let d = newDisk()
    d.at["/srv"] = folder(cfoRoot)
    check d.problem("/srv/cache") == ""
    d.at["/srv/cache"] = folder(cfoRoot)
    check "belongs to another user" in d.problem("/srv/cache")
    # Sticky does for a folder on the way, not for this one.
    d.at["/srv/cache"] = folder(mode = 0o1777)
    check d.problem("/srv/cache").startsWith("The folder /srv/cache cannot be used")
    check d.problem("/srv/cache").endsWith("other users can write to it.")
    check d.problem("/srv/cache/below") == ""

  test "a link in the cache root's own place":
    let d = newDisk()
    d.at["/data"] = folder(cfoRoot)
    d.at["/data/u"] = folder(mode = 0o755)
    d.at["/base/u/cache"] = link("/data/u")
    check d.problem("/base/u/cache") == ""
    check d.made == @["/data/u/ci-traces"]
    # Root's link, a link to a link, and one to a folder that is not there yet.
    d.at["/data/by-root"] = link("u", cfoRoot)
    d.at["/base/u/twice"] = link("/data/by-root")
    d.at["/base/u/new"] = link("/data/u/new/")
    check d.problem("/base/u/twice") == ""
    check d.problem("/base/u/new") == ""
    check d.made == @["/data/u/ci-traces", "/data/u/new", "/data/u/new/ci-traces"]
    # Another account's link.
    d.made = @[]
    d.at["/tmp/theirs"] = link("/data/u", cfoOther)
    check d.problem("/tmp/theirs").startsWith("The folder /tmp/theirs cannot be used")
    # The folder it ends at has to do as a cache root.
    d.at["/data/open"] = folder(mode = 0o777)
    d.at["/data/open/u"] = folder()
    d.at["/data/sticky"] = folder(mode = 0o1777)
    d.at["/data/root"] = folder(cfoRoot)
    d.at["/data/file"] = CiFolderFacts(found: true, owner: cfoUs, mode: 0o600)
    for (target, named, why) in [
        ("/data/open", "/data/open", "other users can write to it"),
        ("/data/open/u", "/data/open", "other users can write to it"),
        ("/data/sticky", "/data/sticky", "other users can write to it"),
        ("/data/root", "/data/root", "it belongs to another user"),
        ("/", "/", "it belongs to another user"),
        ("/data/file", "/data/file", "it is not a directory")]:
      checkpoint(target)
      d.at["/base/u/link"] = link(target)
      let problem = d.problem("/base/u/link")
      check problem.startsWith("The folder " & named & " cannot be used for " &
                               "/base/u/link/ci-traces: ")
      check why in problem
    check d.made.len == 0
    # A link in the place of the host's own folder is refused.
    d.at["/data/u/ci-traces"] = link("/data/root")
    check "symbolic link" in d.problem("/base/u/cache")

  test "a link on the way":
    let d = newDisk()
    d.at["/data"] = folder(cfoRoot)
    d.at["/data/u"] = folder()
    d.at["/open"] = folder(mode = 0o777)
    d.at["/open/u"] = folder()
    # To a folder that would do itself, relative or absolute.
    d.at["/base/u/abs"] = link("/data/u")
    d.at["/base/u/rel"] = link("../../data/./u")
    check d.problem("/base/u/abs/cache") == ""
    check d.problem("/base/u/rel/cache") == ""
    check "/data/u/cache/ci-traces" in d.made
    # Through a folder others can write to.
    d.made = @[]
    d.at["/base/u/through"] = link("/open/u")
    check d.problem("/base/u/through/cache").startsWith("The folder /open cannot be used")
    # Another account's.
    d.at["/tmp/link"] = link("/data/u", cfoOther)
    check "belongs to another user" in d.problem("/tmp/link/cache")
    # In the place of the host's own folder.
    d.at["/base/u/root"] = folder()
    d.at["/base/u/root/ci-traces"] = link("/data/u")
    check "symbolic link" in d.problem("/base/u/root")
    # To itself.
    d.at["/base/u/loop"] = link("loop")
    check "too many links" in d.problem("/base/u/loop/cache")
    check d.made.len == 0

  test "a folder of unknown owner counts as root's until a shared one":
    let d = newDisk(system = cfoUnknown)
    check d.problem("/base/u/.cache/codetracer") == ""
    check d.problem("/tmp/mine/cache") == ""
    d.at["/tmp/unknown"] = folder(cfoUnknown)
    check "belongs to another user" in d.problem("/tmp/unknown/cache")
    # This user's link there starts a new way when it leads to a full path, and
    # that way is held to the same rule. A link of unknown owner is refused.
    d.at["/tmp/mine/real"] = folder()
    d.at["/tmp/mine/link"] = link("/tmp/mine/real")
    check d.problem("/tmp/mine/link") == ""
    check d.problem("/tmp/mine/link/cache") == ""
    d.at["/tmp/mine/link"] = link("/tmp/unknown/x")
    check d.problem("/tmp/mine/link").startsWith("The folder /tmp/unknown cannot be used")
    d.at["/tmp/link"] = link("/base/u", cfoUnknown)
    check d.problem("/tmp/link/cache").startsWith("The folder /tmp/link cannot be used")

  test "a cache root must be an absolute path that ends in a name":
    let d = newDisk()
    for root in ["", "cache", "./cache", "/", "/base/u/.."]:
      checkpoint(root)
      check d.problem(root).len > 0
    check d.made.len == 0

  test "a pending request is answered once and then forgotten":
    let p = newCiPendingRequests()
    var answers: seq[string] = @[]
    let first = p.add(proc(res: CiCommandResult) = answers.add "first " & res.stdout)
    let second = p.add(proc(res: CiCommandResult) = answers.add "second " & res.error)
    check first != second
    check p.settle(first, CiCommandResult(stdout: "a"))
    check not p.settle(first, CiCommandResult(stdout: "b"))
    check not p.settle(99, CiCommandResult())
    check p.pendingCount == 1
    check p.settle(second, CiCommandResult(exitCode: -1, error: CiNoAnswerText))
    check p.pendingCount == 0
    check answers == @["first a", "second " & CiNoAnswerText]

suite "ci_panel_bridge feeds CiPanelVM":
  test "refresh signs in, lists runs and the headline counts the failure":
    let r = scriptedHappyPath()
    let vm = createCiPanelVM(newEditor())
    let b = installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) = discard)
    check vm.authState.val == casUnknown
    vm.triggerRefresh()
    check r.calls[0] == ciWhoamiArgs()
    check r.calls[1] == ciRunsArgs(TenantId)
    check vm.authState.val == casAuthenticated
    check vm.authUser.val == "Dev Example"
    check vm.selectedTenantId.val == TenantId
    check vm.runs.val.len == 1
    check vm.runs.val[0].status == crsFailed
    check vm.runs.val[0].sequenceNumber == 142
    check vm.isLoading.val == false
    check vm.headline.val == "1 failed · 1 runs"
    check b.detailsRequested.len == 0

  test "an unauthenticated ct ci shows the mcl login remedy, not an error":
    let r = ScriptedRunner()
    r.answer(ciWhoamiArgs(), UnauthJson, exitCode = CiExitAuthRequired)
    let vm = createCiPanelVM(newEditor())
    discard installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) = discard)
    vm.triggerRefresh()
    check vm.authState.val == casUnauthenticated
    check vm.authError.val == "No mcl credentials found."
    check vm.authRemedy.val == "Run `mcl auth login` to sign in."
    check r.calls.len == 1   # no runs call without credentials

  test "a ct that cannot start is an error state with the reason":
    let r = ScriptedRunner()   # no answers: every call is a transport error
    let vm = createCiPanelVM(newEditor())
    discard installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) = discard)
    vm.triggerRefresh()
    check vm.authState.val == casError
    check "Could not run ct ci whoami" in vm.authError.val

  test "expanding a run loads processes, traces and the log":
    let r = scriptedHappyPath()
    let vm = createCiPanelVM(newEditor())
    let b = installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) = discard)
    vm.triggerRefresh()
    vm.toggleRunExpanded(RunId)
    check b.detailsRequested == @[RunId]
    check vm.runProcesses.val[RunId].len == 1
    check vm.runProcesses.val[RunId][0].traceId == some(TraceId)
    check vm.runTraces.val[RunId][0].id == TraceId
    check vm.runs.val[0].traceCount == 1
    check vm.runLogs.val[RunId].len == 3
    check vm.runLogFinal.val[RunId]
    var kinds: seq[CiSidebarRowKind] = @[]
    for row in vm.displayRows.val: kinds.add row.kind
    check kinds == @[csrkRun, csrkOpenLogAction, csrkProcess, csrkTrace]

  test "a log tab opened before the log arrives is filled and linked in place":
    let r = scriptedHappyPath()
    r.holdAll = true
    let editor = newEditor()
    let vm = createCiPanelVM(editor)
    var hostOpened: seq[string] = @[]
    vm.onOpenLog.val = proc(runId: string) = hostOpened.add runId   # Desktop's tab mount
    discard installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) = discard)
    vm.setAuthenticated("Dev", "default", @[])
    vm.setRuns(parseRunsJson(parseJson(RunsJson)))
    let tab = vm.openRunLog(RunId)
    check hostOpened == @[RunId]          # the host opener still runs first
    check tab.lines.len == 0
    check tab.traceId.isNone
    r.release()
    let uri = ciRunLogUri(RunId)
    var filled: VirtualFileTab
    for t in editor.virtualFiles.val:
      if t.uri == uri: filled = t
    check filled.lines.len == 3
    check filled.traceId == some(TraceId)
    check filled.errorLineIndices.len >= 1
    check editor.virtualFiles.val.len == 1   # no duplicate tab

  test "Open Trace from the panel and from the log tab reach the host opener":
    let r = scriptedHappyPath()
    let editor = newEditor()
    let vm = createCiPanelVM(editor)
    var opened: seq[(string, string)] = @[]
    discard installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) =
      opened.add((runId, traceId)))
    vm.triggerRefresh()
    vm.toggleRunExpanded(RunId)
    vm.triggerOpenTrace(RunId, TraceId)
    discard vm.openRunLog(RunId)
    check editor.openTraceFromVirtualFile(ciRunLogUri(RunId))
    check opened == @[(RunId, TraceId), (RunId, TraceId)]

  test "an id that is not a CI UUID never reaches the opener":
    let r = scriptedHappyPath()
    let vm = createCiPanelVM(newEditor())
    var opened = 0
    discard installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) = inc opened)
    vm.triggerOpenTrace(RunId, "--output=/etc/passwd")
    vm.triggerDownloadTrace("x", TraceId)
    check opened == 0
    check vm.errorMessage.val.len > 0

  test "a stale refresh answer is dropped":
    let r = scriptedHappyPath()
    r.holdAll = true
    let vm = createCiPanelVM(newEditor())
    let b = installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) = discard)
    b.refresh()                       # first refresh, held
    let first = r.deferred
    r.deferred = @[]
    r.holdAll = false
    b.refresh()                       # second refresh answers at once
    check vm.runs.val.len == 1
    vm.setRuns(@[])
    for (args, onDone) in first:      # the first refresh's answer arrives late
      onDone(r.answers[key(args)])
    check vm.runs.val.len == 0        # ...and is ignored

  test "an older refresh's runs answer changes nothing after a newer one ends":
    let newerRuns = RunsJson.replace(RunId, TraceId)
                            .replace("\"Failed\"", "\"Succeeded\"")
    for late in lateRunsAnswers():
      let r = scriptedHappyPath()
      let vm = createCiPanelVM(newEditor())
      let b = installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) = discard)
      let olderRunsDone = r.holdRunsAnswer(b)
      r.answer(ciRunsArgs(TenantId), newerRuns)
      b.refresh()                     # the newer refresh runs to its end
      check vm.runs.val.len == 1
      check vm.runs.val[0].runId == TraceId
      check vm.headline.val == "1 runs"
      olderRunsDone(late)
      check vm.runs.val.len == 1
      check vm.runs.val[0].runId == TraceId
      check vm.headline.val == "1 runs"
      check vm.isLoading.val == false
      check vm.errorMessage.val == ""

  test "an older refresh's runs answer does not end a newer one's loading":
    for late in lateRunsAnswers():
      let r = scriptedHappyPath()
      let vm = createCiPanelVM(newEditor())
      let b = installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) = discard)
      let olderRunsDone = r.holdRunsAnswer(b)
      r.holdAll = true
      b.refresh()                     # the newer refresh is still waiting
      olderRunsDone(late)
      check vm.isLoading.val
      check vm.runs.val.len == 0
      check vm.headline.val == "Loading CI runs…"
      check vm.errorMessage.val == ""
      r.release()                     # ...and still ends normally
      check vm.isLoading.val == false
      check vm.runs.val.len == 1

  test "cancel and retry run the action, then refresh":
    let r = scriptedHappyPath()
    r.answer(ciCancelArgs(RunId), "{\"runId\": \"" & RunId & "\", \"status\": \"Canceling\"}")
    r.answer(ciRetryArgs(RunId), "{\"runId\": \"" & RunId & "\"}")
    let vm = createCiPanelVM(newEditor())
    discard installCiPanelBridge(vm, r.runner(), proc(runId, traceId: string) = discard)
    vm.triggerCancelRun(RunId)
    vm.triggerRetryRun(RunId)
    check ciCancelArgs(RunId) in r.calls
    check ciRetryArgs(RunId) in r.calls
    check r.calls.count(ciWhoamiArgs()) == 2
