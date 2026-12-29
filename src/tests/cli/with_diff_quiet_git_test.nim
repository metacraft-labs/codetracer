## with_diff_quiet_git_test.nim — `ct record --with-diff` reads the diff of the
## folder it is run in, and the root of that repository, by git
## alone (`common/git_args`).

import std/[os, osproc, strutils, tempfiles, unittest]

import results
import ../../common/git_args_testing
import ../../ct/trace/multitrace
import ../../ct/utilities/git

suite "ct record --with-diff":
  test "the diff is git's own":
    let base = createTempDir("with-diff-", "")
    let repo = base / "repo"
    let (made, code) = execCmdEx("sh -c " & quoteShell(RepositoryWithSettingsScript) &
                                 " sh " & quoteShell(repo))
    checkpoint(made)
    check code == 0
    let before = getCurrentDir()
    setCurrentDir(repo)
    let last = findDiff("last-commit")
    let range = findDiff("HEAD~..HEAD")
    let top = getGitTopLevel(repo)
    setCurrentDir(before)
    check "+two" in last
    check "+two" in range
    check top.isOk and top.value.extractFilename == "repo"
    check not fileExists(repo / SettingsMarker)
    # The control: a plain git in the same repository does use one.
    discard execCmdEx("git -C " & quoteShell(repo) & " diff HEAD~..HEAD")
    check fileExists(repo / SettingsMarker)
    removeDir(base)
