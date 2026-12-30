## src/tests/cli/ct_ci_bridge_argv_test.nim
##
## Every `ct` command line the CI panel's hosts run (CTFEAT-M4) is one that
## `ct` accepts, and means what the host intends.
##
## The panel's two hosts, the desktop's `src/frontend/index/ci_bridge.nim` and
## the native `src/frontend/viewmodel/host/native_ci_host.nim`, start `ct` as a
## child process. Their suites use a stand-in `ct`, so a flag that `ct` does
## not declare could pass them all. Here each command line is given to `ct`'s
## own parser, `CodetracerConf.load`, which is made from its command-line
## description (`src/ct/cli/ct_cli_description.nim`), and the parsed fields are
## compared with what the host asked for. Nothing is copied from the
## description into this file.
##
## Both hosts take every command line from `ci_bridge_contract`; the last case
## holds them to that, so a flag cannot be added in a host unseen.
##
## No mocks.
##
## Lane: `cli-record` (`ci/lib/test-lane-files.sh` globs `src/tests/cli`).

import std/[options, os, strutils, unittest]

import confutils/defs
import ../../ct/codetracerconf
import ../../frontend/viewmodel/viewmodels/ci_bridge_contract

const
  RepoRoot = currentSourcePath.parentDir.parentDir.parentDir.parentDir
  RunId = "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60"
  TraceId = "0193a6f2-77aa-7bbb-8ccc-0d1e2f3a4b5c"
  TenantId = "0193a6f2-0000-7000-8000-000000000001"

proc parse(argv: seq[string]): CodetracerConf =
  checkpoint("ct " & argv.join(" "))
  CodetracerConf.load(cmdLine = argv, printUsage = false, quitOnFailure = false)

template parseCi(argv: seq[string]; expected: CICommand): CodetracerConf =
  ## A template, so that a failing check fails the test that uses it.
  block:
    let conf = parse(argv)
    check conf.cmd == StartUpCommand.ci
    check conf.ciJson
    check conf.ciCommand == expected
    conf

suite "ct accepts the CI panel's command lines":
  test "an undeclared flag is refused by this parser":
    # The control: without it, a parser that took anything would pass the rest.
    expect ConfigurationError:
      discard parse(@["ci", "--json", "download", RunId, TraceId, "--no-such-flag"])
    expect ConfigurationError:
      discard parse(@["ci", "--json", "no-such-subcommand"])

  test "the panel's reads and actions":
    discard parseCi(ciArgv(ciWhoamiArgs()), CICommand.whoami)
    let runs = parseCi(ciArgv(ciRunsArgs()), CICommand.runs)
    check runs.ciOrg.isNone
    check runs.ciRunsPageSize == CiRunsPageSize
    let orgRuns = parseCi(ciArgv(ciRunsArgs(TenantId)), CICommand.runs)
    check orgRuns.ciOrg == some(TenantId)
    let processes = parseCi(ciArgv(ciProcessesArgs(RunId)), CICommand.processes)
    check processes.ciProcessesRunId == some(RunId)
    let traces = parseCi(ciArgv(ciTracesArgs(RunId)), CICommand.traces)
    check traces.ciTracesRunId == some(RunId)
    let logs = parseCi(ciArgv(ciLogsArgs(RunId)), CICommand.logs)
    check logs.ciLogsRunId == some(RunId)
    check logs.ciLogsLimit == CiLogChunkLimit
    let cancel = parseCi(ciArgv(ciCancelArgs(RunId)), CICommand.cancel)
    check cancel.ciCancelRunId == some(RunId)
    let retry = parseCi(ciArgv(ciRetryArgs(RunId)), CICommand.retry)
    check retry.ciRetryRunId == RunId

  test "asking for a trace's address":
    let c = parseCi(ciDownloadAddressArgv(RunId, TraceId), CICommand.download)
    check c.ciDownloadRunId == RunId
    check c.ciDownloadTraceId == TraceId
    check c.ciDownloadUrlOnly
    check c.ciDownloadOutput.isNone

  test "downloading a trace":
    let bundle = "/a folder/" & ciTraceScratchName(TraceId, 42, 7) & ".zip"
    let c = parseCi(ciDownloadArgv(RunId, TraceId, bundle), CICommand.download)
    check c.ciDownloadRunId == RunId
    check c.ciDownloadTraceId == TraceId
    check not c.ciDownloadUrlOnly
    check c.ciDownloadOutput == some(bundle)

  test "importing it":
    let c = parse(ciImportArgv("/a folder/t.zip", "/a folder/t"))
    check c.cmd == StartUpCommand.`import`
    check c.importTraceZipPath == "/a folder/t.zip"
    check c.importOutputPath == "/a folder/t"

  test "the hosts write no ct flag of their own":
    for host in ["src/frontend/index/ci_bridge.nim",
                 "src/frontend/viewmodel/host/native_ci_host.nim"]:
      checkpoint(host)
      let source = readFile(RepoRoot / host)
      check "ciDownloadArgv(" in source
      check "\"--" notin source
