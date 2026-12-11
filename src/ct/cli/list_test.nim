## list_test.nim
##
## What `ct list` shows of the review datasets on this machine, and the two
## forms it prints its listing in.
##
## `ct list` is the CLI's only listing, and it lists every kind of artifact
## CodeTracer holds, so a review dataset that `ct download` unpacked is found
## there or nowhere. Each dataset is a directory under
## `<data dir>/review-datasets/`, described by its own `review.json`, which is
## also the file `ct upload` reads a dataset's facts from. Both readers accept
## the counts as lists (`files`, `recordings`) or as numbers (`fileCount`,
## `recordingCount`), and the commits as `commitSha` / `baseCommitSha` or as
## `headCommit` / `baseCommit`. A listing that read only one spelling would
## show a dataset written with the other as an anonymous "review dataset" with
## no commit and no size, and would describe it differently from the upload.
##
## Pinned here, per row: the title (the session's name, else the commit), the
## summary (the commits and counts, from either spelling), the command that
## opens the dataset (`ct review <dir>`) and the newest-first order; and, for
## `listCommand`, the JSON form scripts parse and the empty listing's pointer
## to `ct record` / `ct download`.
##
## No mocks: the datasets are real directories holding real `review.json`
## files under the scratch `CODETRACER_HOME` every test program is given
## (`src/frontend/test_support/state_isolation.nim`), read back through the
## exported `localArtifactRows` and `listCommand`; what `listCommand` prints is
## read from file descriptor 1.
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import
  std/[json, os, sequtils, strutils, unittest],
  ../../common/paths,
  ../online_sharing/artifact_sharing,
  ./[cli_test_support, list]

const
  OlderId = "019b0000-0000-7000-8000-000000000001"
  NewerId = "019b0000-0000-7000-8000-000000000002"
    ## Dataset directory names are store-time UUIDv7 ids, so the text order
    ## of two ids is their creation order.
  HeadSha = "0123456789abcdef0123456789abcdef01234567"
  BaseSha = "fedcba9876543210fedcba9876543210fedcba98"
  SummarySeparator = " · "
    ## How `artifactSummary` joins a row's facts.

let datasetsRoot = codetracerTraceDir / "review-datasets"
  ## Where `ct download` unpacks review datasets and `ct list` looks for them.

proc inside(path, root: string): bool =
  ## Whether `path` is `root` or lies below it.
  let p = normalizedPath(absolutePath(path))
  let r = normalizedPath(absolutePath(root))
  p == r or p.startsWith(r & DirSep)

block refuseARealProfile:
  # `setup` deletes `datasetsRoot`; on a real profile that directory holds the
  # user's downloaded datasets. Run only when the data directory lies in a
  # scratch `CODETRACER_HOME` by `state_isolation.nim`'s rule: inside the temp
  # directory, or marked with its `.codetracer-test-home` file.
  let home = getEnv("CODETRACER_HOME")
  if home.len == 0 or not codetracerTraceDir.inside(home) or
      not (home.inside(getTempDir()) or
           fileExists(home / ".codetracer-test-home")):
    quit("list_test: " & codetracerTraceDir & " is not in a scratch " &
      "CODETRACER_HOME; refusing to write or delete review datasets there", 1)

proc writeDataset(name: string, review: JsonNode): string =
  ## A dataset directory `name` holding `review`, as `review.json`, the way
  ## `ct download` leaves one. Answers the directory.
  result = datasetsRoot / name
  createDir(result)
  writeFile(result / "review.json", $review)

proc datasetRows(): seq[ArtifactListingRow] =
  ## The review-dataset rows of the local listing, in listing order.
  localArtifactRows().filterIt(it.kind == akReviewDataset)

suite "ct list: the review datasets on this machine":
  setup:
    # Every test starts from an empty dataset store and leaves none behind,
    # so the empty listing below sees nothing another test wrote.
    removeDir(datasetsRoot)
    createDir(datasetsRoot)

  teardown:
    removeDir(datasetsRoot)

  test "a dataset is titled by its session's name":
    discard writeDataset(NewerId, %*{
      "session": {"title": "parser cleanup"}, "commitSha": HeadSha})
    let rows = datasetRows()
    require rows.len == 1
    check rows[0].title == "parser cleanup"
    # The session is the title, so the summary does not repeat it.
    check rows[0].summary == HeadSha

  test "a dataset that names its commits headCommit and baseCommit is titled and summarised by them":
    discard writeDataset(NewerId, %*{
      "headCommit": HeadSha, "baseCommit": BaseSha})
    let rows = datasetRows()
    require rows.len == 1
    check rows[0].title == "review " & HeadSha[0 ..< 7]
    check rows[0].summary == HeadSha & SummarySeparator & BaseSha

  test "a dataset's counts come from its lists, or from fileCount and recordingCount when it has none":
    discard writeDataset(OlderId, %*{
      "files": ["src/a.nim", "src/b.nim"], "recordings": ["r1"]})
    discard writeDataset(NewerId, %*{"fileCount": 3, "recordingCount": 2})
    let rows = datasetRows()
    require rows.len == 2
    var summaryOf: seq[(string, string)]
    for row in rows:
      summaryOf.add (row.artifactId, row.summary)
    check (OlderId, "2" & SummarySeparator & "1") in summaryOf
    check (NewerId, "3" & SummarySeparator & "2") in summaryOf

  test "datasets are listed newest first":
    # The newer id is written first: where `readdir` returns the most recently
    # created entry first (tmpfs, which often holds the temp directory), a
    # listing that kept the directory's own order would put the older id
    # first, so the order has to come from sorting the ids.
    discard writeDataset(NewerId, %*{"commitSha": HeadSha})
    discard writeDataset(OlderId, %*{"commitSha": BaseSha})
    check datasetRows().mapIt(it.artifactId) == @[NewerId, OlderId]

  test "a dataset row is opened with ct review and the dataset's directory":
    let dir = writeDataset(NewerId, %*{"commitSha": HeadSha})
    let rows = datasetRows()
    require rows.len == 1
    check rows[0].artifactId == NewerId
    check rows[0].openCommand == "ct review " & dir

  test "ct list --format json prints the rows as a JSON array":
    let dir = writeDataset(NewerId, %*{
      "session": {"title": "parser cleanup"}, "commitSha": HeadSha})
    let printed = captureStdout(proc () = listCommand("local", "json"))
    let listing = parseJson(printed)
    require listing.kind == JArray
    let datasets = listing.getElems.filterIt(
      it{"kind"}.getStr == "review-dataset")
    require datasets.len == 1
    check datasets[0]{"artifactId"}.getStr == NewerId
    check datasets[0]{"displayName"}.getStr == "parser cleanup"
    check datasets[0]{"openCommand"}.getStr == "ct review " & dir

  test "an empty ct list says how to record or download something":
    let printed = captureStdout(proc () = listCommand("local", "text"))
    let lines = printed.strip.splitLines
    require lines.len == 2
    check lines[0] == "No recordings or review datasets yet."
    check "`ct record <PROGRAM>`" in lines[1]
    check "`ct download <LINK>`" in lines[1]
