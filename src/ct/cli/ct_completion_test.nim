## ct_completion_test.nim
##
## Which paths Tab offers for `ct record` / `ct run` and for `ct review`.
##
## A shell's completion script asks `ct __complete` for candidates, and for a
## path parameter the answer comes from the completers in `ct_completion.nim`:
## the entries of the directory being typed, narrowed to the file types the
## command accepts (`ct_file_types.nim`, the same lists `ct --help`
## advertises), with every directory kept so the user can keep typing into it.
## A completer that dropped directories would stop Tab at the first folder; one
## that dropped the filter would offer `notes.txt` to `ct record`; one wired to
## the wrong list would offer program sources to `ct review`. The shell runs in
## `src/tests/cli/cs_m8d_ct_completion_test.nim` need a built `ct`; these tests
## call the completers in process.
##
## No mocks: each test lists a real temporary directory through the exported
## completers and clispec's own file lister.
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import
  std/[os, unittest],
  clispec,
  ./ct_completion

let scratchRoot = getTempDir() / ("ct-completion-test-" &
  $getCurrentProcessId())

proc directoryWith(name: string, files: openArray[string],
                   subdirs: openArray[string] = []): string =
  ## A fresh directory `name` under this run's scratch root, holding empty
  ## `files` and empty `subdirs`. Answers the directory.
  result = scratchRoot / name
  removeDir(result)
  createDir(result)
  for file in files:
    writeFile(result / file, "")
  for subdir in subdirs:
    createDir(result / subdir)

proc typedInto(dir: string): CliCompletionContext =
  ## What clispec hands a completer when the user has typed `<dir>/` and
  ## pressed Tab.
  CliCompletionContext(program: "ct", prefix: dir & "/")

proc offered(candidates: seq[CliCompletion]): seq[string] =
  ## The values the shell would insert, in the order they are offered.
  for candidate in candidates:
    result.add candidate.value

suite "ct completion: the paths a command is offered":
  teardown:
    removeDir(scratchRoot)

  test "ct record completion keeps directories, so Tab can descend into them":
    let dir = directoryWith("descend", ["main.py"], ["pkg"])
    check offered(ctCompleteRecordable(typedInto(dir))) ==
      @[dir & "/main.py", dir & "/pkg/"]

  test "ct record completion offers only the file types a recorder is dispatched for":
    let dir = directoryWith("recordable",
      ["app.rb", "main.py", "notes.txt", "README.md"])
    check offered(ctCompleteRecordable(typedInto(dir))) ==
      @[dir & "/app.rb", dir & "/main.py"]

  test "ct review completion offers review.json and directories, not program sources":
    let dir = directoryWith("review", ["review.json", "test_a.py"], ["run-1"])
    check offered(ctCompleteReviewDatasets(typedInto(dir))) ==
      @[dir & "/review.json", dir & "/run-1/"]
