## ci_run_state_test — `ct ci`'s run state file (`src/ct/ci/ci_state.nim`)
## stays private to its owner, holds no copy of the CI token, and is replaced
## atomically; a file an older `ct` wrote is brought up to date by the next
## command that loads it.
##
## The suite lives in `src/common`'s lane because the suites in `src/ct/ci`
## are the BPF lane's, each run by a recipe of its own. Every case points
## `CODETRACER_STATE_DIR` at a scratch directory.

import std/[json, os, sets, strutils, unittest]
when defined(posix):
  import std/posix

import ../ct/ci/ci_state

const LegacyToken = "legacy-token-value-0123456789"
  ## What an older `ct` stored under `"token"`; no case may find it on disk
  ## after the state was loaded.

proc scratchStateDir(name: string): string =
  ## A fresh, NOT yet created directory for one case.
  result = getTempDir() / ("ct-ci-run-state-test-" & $getCurrentProcessId() &
                           "-" & name)
  removeDir(result)

template withStateDir(dir: string; body: untyped) =
  let previous = getEnv("CODETRACER_STATE_DIR")
  let hadPrevious = existsEnv("CODETRACER_STATE_DIR")
  putEnv("CODETRACER_STATE_DIR", dir)
  try:
    body
  finally:
    if hadPrevious: putEnv("CODETRACER_STATE_DIR", previous)
    else: delEnv("CODETRACER_STATE_DIR")
    removeDir(dir)

proc sampleState(sequence = 3): CIRunState =
  CIRunState(runId: "run-1", tenantId: "tenant-1",
             baseUrl: "https://ci.example.test/api/v1/",
             sequenceCounter: sequence)

proc writeLegacyStateFile(dir: string; withToken: bool) =
  ## The file as an older `ct` wrote it: plain `writeFile`, default mode.
  createDir(dir)
  var node = %*{"runId": "run-legacy", "tenantId": "tenant-legacy",
                "baseUrl": "https://ci.example.test/api/v1/",
                "sequenceCounter": 7}
  if withToken:
    node["token"] = %LegacyToken
  writeFile(dir / "ci-run.json", $node)

when defined(posix):
  proc modeOf(path: string): int =
    var st: Stat
    doAssert stat(path.cstring, st) == 0, "cannot stat " & path
    int(st.st_mode) and 0o7777

  proc setMode(path: string; mode: int) =
    doAssert chmod(path.cstring, Mode(mode)) == 0, "cannot chmod " & path

  template withUmask(mask: int; body: untyped) =
    let previous = umask(Mode(mask))
    try:
      body
    finally:
      discard umask(previous)

suite "ct ci run state":

  test "a run state round-trips":
    let dir = scratchStateDir("roundtrip")
    withStateDir(dir):
      saveState(sampleState())
      check hasActiveRun()
      let loaded = loadState()
      check loaded == sampleState()
      clearState()
      check not hasActiveRun()

  test "the state file holds no copy of the token":
    let dir = scratchStateDir("no-token")
    withStateDir(dir):
      saveState(sampleState())
      let node = parseJson(readFile(dir / "ci-run.json"))
      var keys = initHashSet[string]()
      for key, _ in node.pairs:
        keys.incl key
      check keys == toHashSet(["runId", "tenantId", "baseUrl",
                               "sequenceCounter"])

  test "the state file is replaced atomically, never rewritten in place":
    ## `ct ci exec` rewrites the file on every log flush. A second name for
    ## the previous file keeps the previous content: each version went into a
    ## new file renamed over the path, so a reader never saw one truncated.
    let dir = scratchStateDir("atomic")
    withStateDir(dir):
      saveState(sampleState(1))
      let before = readFile(dir / "ci-run.json")
      when defined(posix):
        check link(cstring(dir / "ci-run.json"), cstring(dir / "witness")) == 0
      else:
        copyFile(dir / "ci-run.json", dir / "witness")
      saveState(sampleState(2))
      check loadState().sequenceCounter == 2
      check readFile(dir / "witness") == before
      var names: seq[string]
      for kind, path in walkDir(dir, relative = true):
        names.add path
      check names.toHashSet == toHashSet(["ci-run.json", "witness"])

  when defined(posix):
    test "the state file is 0600 and its new directory 0700, whatever the umask":
      for mask in [0o022, 0o000]:
        let dir = scratchStateDir("mode-" & $mask)
        withStateDir(dir):
          withUmask(mask):
            saveState(sampleState())
          checkpoint("umask " & $mask)
          check modeOf(dir / "ci-run.json") == 0o600
          check modeOf(dir) == 0o700

    test "a 0644 state file an older ct left is narrowed to 0600 when next loaded":
      let dir = scratchStateDir("narrow")
      withStateDir(dir):
        writeLegacyStateFile(dir, withToken = false)
        setMode(dir / "ci-run.json", 0o644)
        let loaded = loadState()
        check loaded.runId == "run-legacy"
        check loaded.sequenceCounter == 7
        check modeOf(dir / "ci-run.json") == 0o600

    test "a state file with a token copy loses the copy when next loaded":
      let dir = scratchStateDir("legacy-token")
      withStateDir(dir):
        writeLegacyStateFile(dir, withToken = true)
        setMode(dir / "ci-run.json", 0o644)
        let loaded = loadState()
        check loaded.runId == "run-legacy"
        check loaded.tenantId == "tenant-legacy"
        check loaded.sequenceCounter == 7
        let text = readFile(dir / "ci-run.json")
        check LegacyToken notin text
        check not parseJson(text).hasKey("token")
        check modeOf(dir / "ci-run.json") == 0o600
