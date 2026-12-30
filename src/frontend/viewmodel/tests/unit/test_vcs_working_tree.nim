## test_vcs_working_tree.nim — PLAT-47 deliverable 4. **The VCS panel's
## working tree, read once for every front-end.**
##
## The desktop's VCS panel, the terminal's VCS pane and GPUI's all draw
## `VCSVM.workingTreeFiles`, filled from `git status --porcelain=v2 --branch`
## read by ONE reader (`platform/vcs.parsePorcelainV2`): the desktop runs the
## command itself (`ui/vcs.loadWorkingTree`), the native front-ends through the
## VCS facade (`vcs_vm.refreshFromFacade`). Asserted here on a REAL git
## repository (`scripts/plat47-vcs-fixture.sh`: a modified, an added and an
## untracked file, one untouched, on branch `plat47-vcs`):
##
##   1. the native facade's status, through the shared reader, gives the
##      branch and exactly those three files with `M`, `A` and `?`;
##   2. the desktop's own view (`isonim_vcs_view`, under IsoNim's mock
##      renderer — the same view code the Electron renderer mounts) draws them
##      as the "Working Tree" section, in git's order, with their letters;
##   3. the reader on hand-written lines of every other kind git emits
##      (renamed, unmerged, detached HEAD, ahead/behind);
##   4. a re-read — what every front-end does every `VCSRefreshIntervalMs` —
##      changes the pane's value (`workingStateKey`) exactly when the
##      repository moved: not on a repeat read, and yes when another program
##      adds a file or commits;
##   5. a repository whose history is larger than a pipe holds is read
##      completely, not deadlocked on (the facade drains git's output before
##      waiting for it);
##   6. the reads a refresh makes — status, and the working tree's diff,
##      through the facade and through `native_vcs_details` — never write the
##      repository's index, so they never create `.git/index.lock`: a pane
##      killed in the middle of a refresh cannot leave the user's checkout
##      locked (VCS-Panel.md, "Reading the repository never takes the index
##      lock").
##
## No mocks of git or the filesystem. IsoNim's `MockRenderer` is the one
## stand-in, and it is not a mock: it is the renderer IsoNim ships for running
## a view without a browser, executing the desktop view's own code.

import std/[os, osproc, strutils, tables, tempfiles, times, unittest]

import isonim/core/[owner, signals]
import isonim/testing/mock_dom

import ../../viewmodels/vcs_vm
import ../../views/isonim_vcs_view
import ../../views/isonim_unified_diff_view
import ../../platform/vcs
import ../../host/desktop_native
import ../../host/native_vcs
import ../../host/native_vcs_details
import ../../../../common/[git_args, git_args_testing]
import ../../host/vcs_refresh_worker

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

proc repoRoot(): string =
  result = getEnv("CODETRACER_REPO_ROOT")
  if result.len == 0:
    result = currentSourcePath().parentDir.parentDir.parentDir.parentDir
      .parentDir.parentDir

proc textOf(n: MockNode): string =
  if n.kind == mnkText:
    return n.text
  for c in n.children:
    result.add textOf(c)

proc hasClass(n: MockNode; cls: string): bool =
  for part in n.attributes.getOrDefault("class", "").split(' '):
    if part == cls: return true
  false

proc allByClass(n: MockNode; cls: string; into: var seq[MockNode]) =
  if n.kind == mnkElement and n.hasClass(cls):
    into.add n
  for c in n.children:
    allByClass(c, cls, into)

proc fixtureRepo(): string =
  result = createTempDir("plat47-vcs-", "") / "repo"
  let script = repoRoot() / "scripts" / "plat47-vcs-fixture.sh"
  let (output, code) = execCmdEx("bash " & quoteShell(script) & " " &
                                 quoteShell(result))
  if code != 0:
    checkpoint("fixture script failed: " & output)
  doAssert code == 0

suite "PLAT-47 deliverable 4: one working tree for every VCS pane":

  test "the native facade reads the branch and the three changed files":
    let repo = fixtureRepo()
    createRoot proc(dispose: proc()) =
      let vm = createVCSVM()
      vm.refreshFromFacade(newDesktopNativePlatform().vcs, repo)
      ck vm.isGitRepo.val
      ck vm.currentBranch.val == "plat47-vcs"
      ck vm.headerTitle.val == "plat47-vcs"
      var got: seq[string] = @[]
      for f in vm.workingTreeFiles.val:
        got.add f.status & " " & f.path
      checkpoint("working tree: " & $got)
      ck got == @["A added.txt", "M notes.txt", "? scratch.txt"]
      # The commit history came through the same facade.
      ck vm.commits.val.len == 1
      ck vm.commits.val[0].message == "Initial fixture commit"
      dispose()
    removeDir(repo.parentDir)

  test "the desktop's view draws them as the Working Tree section":
    let repo = fixtureRepo()
    createRoot proc(dispose: proc()) =
      let vm = createVCSVM()
      vm.refreshFromFacade(newDesktopNativePlatform().vcs, repo)
      let root = renderVCSPanel[MockRenderer, MockNode](MockRenderer(), vm)
      var sections: seq[MockNode] = @[]
      root.allByClass("vcs-working-tree", sections)
      ck sections.len == 1
      ck textOf(sections[0]).contains(VCSWorkingTreeTitle & " (3)")
      var rows: seq[MockNode] = @[]
      root.allByClass("vcs-working-file", rows)
      var drawn: seq[string] = @[]
      for row in rows:
        var status, path: seq[MockNode]
        row.allByClass("vcs-working-status", status)
        row.allByClass("vcs-working-path", path)
        drawn.add textOf(status[0]) & " " & textOf(path[0])
      ck drawn == @["A added.txt", "M notes.txt", "? scratch.txt"]
      # The untouched file is not a change.
      ck not textOf(root).contains("unchanged.txt")
      dispose()
    removeDir(repo.parentDir)

  test "a periodic re-read moves the pane's value exactly when the repository moved":
    let repo = fixtureRepo()
    createRoot proc(dispose: proc()) =
      let vm = createVCSVM()
      let facade = newDesktopNativePlatform().vcs
      vm.refreshFromFacade(facade, repo)
      let first = vm.workingStateKey()
      ck first.len > 0
      vm.refreshFromFacade(facade, repo)
      ck vm.workingStateKey() == first          # nothing moved
      writeFile(repo / "late.txt", "written by another program\n")
      vm.refreshFromFacade(facade, repo)
      let second = vm.workingStateKey()
      ck second != first
      var got: seq[string] = @[]
      for f in vm.workingTreeFiles.val:
        got.add f.status & " " & f.path
      ck "? late.txt" in got
      # A commit elsewhere moves it too (history and working tree).
      let (_, code) = execCmdEx("git -C " & quoteShell(repo) &
        " -c user.name=x -c user.email=x@invalid -c commit.gpgsign=false" &
        " commit -q -m later")
      ck code == 0
      vm.refreshFromFacade(facade, repo)
      ck vm.workingStateKey() != second
      ck vm.commits.val.len == 2
      # One interval for every front-end's refresh: the desktop's 5 s.
      ck VCSRefreshIntervalMs == 5000
      dispose()
    removeDir(repo.parentDir)

  test "a history larger than a pipe holds is read, not deadlocked on":
    # Fifty commits with 2 KiB bodies: `git log --max-count=50` writes about
    # 100 KiB, past the 64 KiB a Linux pipe buffers. A facade that waits for
    # the child before reading hangs here forever (it hung the terminal and
    # GPUI opened in the CodeTracer repository itself).
    let repo = fixtureRepo()
    let body = "x".repeat(2048)
    for i in 0 ..< 50:
      let (output, code) = execCmdEx("git -C " & quoteShell(repo) &
        " -c user.name=x -c user.email=x@invalid -c commit.gpgsign=false" &
        " commit -q --allow-empty -m " & quoteShell("big " & $i & "\n\n" & body))
      if code != 0: checkpoint(output)
      doAssert code == 0
    createRoot proc(dispose: proc()) =
      let vm = createVCSVM()
      vm.refreshFromFacade(newDesktopNativePlatform().vcs, repo)
      ck vm.isGitRepo.val
      ck vm.commits.val.len == 50
      ck vm.commits.val[0].message == "big 49"
      dispose()
    removeDir(repo.parentDir)

  # Claim 6. A repository whose index has a STALE STAT CACHE: `tracked.txt`
  # is committed, then its mtime is moved without its content changing. That
  # is the state a checkout is in after a build tool, a checkout of the same
  # content or an editor's unchanged save touched a file, and it is the state
  # in which a plain `git status` or `git diff` refreshes the cache and
  # writes the index back — creating `.git/index.lock` and renaming it over
  # `.git/index`, so the index's inode changes. A read that leaves the inode
  # alone did not write the index, and so did not take its lock.
  #
  # Each read gets a repository of its own, so one read refreshing the cache
  # cannot hide another's write. Each repository ends with the CONTROL — a
  # plain `git status`, which must rewrite the index — proving it really was
  # stale, so a pass cannot come from a fixture in which git had nothing to
  # refresh.
  proc staleStatRepo(): string =
    result = createTempDir("vcs-index-lock-", "") / "repo"
    createDir(result)
    let (output, code) = execCmdEx("cd " & quoteShell(result) &
      " && git -c init.defaultBranch=main init -q ." &
      " && printf 'one\\n' > tracked.txt && git add tracked.txt" &
      " && git -c user.name=x -c user.email=x@invalid -c commit.gpgsign=false" &
      " commit -q -m one")
    if code != 0: checkpoint(output)
    doAssert code == 0
    # 2001-09-09: years older than the index, so the entry's recorded mtime
    # no longer matches and git must re-read the file to learn it is
    # unchanged.
    setLastModificationTime(result / "tracked.txt", fromUnix(1_000_000_000))

  proc indexInode(repo: string): int64 =
    int64(getFileInfo(repo / ".git" / "index").id.file)

  proc leavesTheIndexAlone(label: string; read: proc(repo: string)) =
    # NOT INHERITED: `GIT_OPTIONAL_LOCKS=0` in the environment
    # (https://git-scm.com/docs/git#Documentation/git.txt-codeGITOPTIONALLOCKScode)
    # turns the cache refresh off for EVERY git this process starts. Agent
    # harnesses export it, and under it the control below finds an index git
    # never rewrote, while the reads would pass whether or not they pass
    # `--no-optional-locks` themselves. So the case runs without it, and puts
    # it back for the cases after it.
    let inherited = existsEnv("GIT_OPTIONAL_LOCKS")
    let inheritedValue = getEnv("GIT_OPTIONAL_LOCKS")
    delEnv("GIT_OPTIONAL_LOCKS")
    defer:
      if inherited: putEnv("GIT_OPTIONAL_LOCKS", inheritedValue)
    let repo = staleStatRepo()
    let before = indexInode(repo)
    read(repo)
    checkpoint(label)
    ck indexInode(repo) == before
    ck not fileExists(repo / ".git" / "index.lock")
    # The control: the same repository, read by a git without the option,
    # does write its index.
    let (output, code) = execCmdEx("git -C " & quoteShell(repo) &
                                   " status --porcelain")
    ck code == 0 and output.len == 0
    ck indexInode(repo) != before
    removeDir(repo.parentDir)

  test "a refresh's reads never write the index, so they never take its lock":
    let facade = nativeVcs(NativeVcsProfile)
    leavesTheIndexAlone("the facade's status") do (repo: string):
      let status = awaitSync(facade.status(repo))
      ck status.ok and status.value.branch == "main" and
         status.value.changes.len == 0
    leavesTheIndexAlone("the facade's working-tree diff") do (repo: string):
      let diff = awaitSync(facade.diff(repo, @[], false, 3))
      ck diff.ok and diff.value.len == 0
    leavesTheIndexAlone("the facade's working-tree diff of one path") do (repo: string):
      let diff = awaitSync(facade.diff(repo, @["tracked.txt"], false, 3))
      ck diff.ok and diff.value.len == 0
    leavesTheIndexAlone("the native front-ends' file-click diff") do (repo: string):
      ck workingTreeFileDiff(repo, "tracked.txt", "M") == ""

  test "reads and staging use no helper of the repository":
    # The control is the same repository read by a plain git, which does.
    let repo = createTempDir("vcs-settings-", "") / "repo"
    let (made, code) = execCmdEx("sh -c " & quoteShell(RepositoryWithSettingsScript) &
                                 " sh " & quoteShell(repo))
    checkpoint(made)
    ck code == 0
    let marker = repo / SettingsMarker
    let facade = nativeVcs(NativeVcsProfile)
    let status = awaitSync(facade.status(repo))
    ck status.ok and status.value.changes.len == 1
    ck awaitSync(facade.log(repo, 10, "")).ok
    let diff = awaitSync(facade.diff(repo, @["tracked.txt"], false, 3))
    ck diff.ok and "+three" in diff.value
    ck "+three" in workingTreeFileDiff(repo, "tracked.txt", "M")
    ck commitChangedFiles(repo, "HEAD").len == 1
    # Not fetched from the remote the settings name: refused instead.
    ck not runGit(repo, @["show", "HEAD:lost.txt"]).ok
    ck awaitSync(facade.stage(repo, @["tracked.txt"])).ok
    ck awaitSync(facade.unstage(repo, @["tracked.txt"])).ok
    ck not fileExists(marker)
    discard execCmdEx("git -C " & quoteShell(repo) & " status --porcelain")
    ck fileExists(marker)
    removeDir(repo.parentDir)

  test "without git, every read says that there is none":
    let repo = createTempDir("vcs-no-git-", "")
    let path = getEnv("PATH")
    putEnv("PATH", repo)
    let answers = [runGit(repo, @["status"]), runGit(repo, @["rev-parse", "HEAD"])]
    putEnv("PATH", path)
    for answer in answers:
      ck not answer.ok
      ck answer.error.message == "git is not available"
    removeDir(repo)

  test "with a git that is too old the pane says which version it found":
    let bin = createTempDir("vcs-old-git-", "")
    writeFile(bin / "git", "#!/bin/sh\necho \"$*\" >> \"$(dirname \"$0\")/asked\"\n" &
                           "echo git version 2.35.1\n")
    setFilePermissions(bin / "git", {fpUserRead, fpUserWrite, fpUserExec})
    let path = getEnv("PATH")
    putEnv("PATH", bin & PathSep & path)
    forgetGitVersion()
    for read in [readRepository(nativeVcs(NativeVcsProfile), bin, 5),
                 readNative(bin, 5), readNative(bin, 5)]:
      let vm = createVCSVM()
      vm.applyRefreshRead(read)
      ck not vm.isGitRepo.val
      ck "needs git 2.36 or newer, and found git 2.35" in vm.errorMessage.val
    putEnv("PATH", path)
    forgetGitVersion()
    ck readFile(bin / "asked").count('\n') == 1
    removeDir(bin)

  test "a commit runs the project's pre-commit hook, which may clone":
    let repo = fixtureRepo()
    let (setUp, code) = execCmdEx("cd " & quoteShell(repo) &
      " && git config user.name t && git config user.email t@test.invalid" &
      " && mkdir -p .git/hooks && printf '#!/bin/sh\\ngit clone -q \"file://$PWD/.git\" .git/cloned && touch .git/hook-ran\\n'" &
      " > .git/hooks/pre-commit && chmod +x .git/hooks/pre-commit" &
      " && git config --unset core.hooksPath; true")
    checkpoint(setUp)
    ck code == 0
    let facade = nativeVcs(NativeVcsProfile)
    ck awaitSync(facade.stage(repo, @["notes.txt"])).ok
    ck not fileExists(repo / ".git/hook-ran")
    ck awaitSync(facade.commit(repo, "with the hook", "", "")).ok
    ck fileExists(repo / ".git/hook-ran")
    ck dirExists(repo / ".git/cloned/.git")
    removeDir(repo.parentDir)

  test "a directory that is not a repository says so and lists nothing":
    let dir = createTempDir("plat47-novcs-", "")
    createRoot proc(dispose: proc()) =
      let vm = createVCSVM()
      vm.refreshFromFacade(newDesktopNativePlatform().vcs, dir)
      ck not vm.isGitRepo.val
      ck vm.errorMessage.val == "Not a git repository"
      ck vm.workingTreeFiles.val.len == 0
      dispose()
    removeDir(dir)

  test "a session with no project folder runs no git and says no folder is open":
    # codetracer-pm issue 2026-10-21 "A New File session's Files pane never
    # leaves Loading…, and its VCS pane shows the launch directory's
    # repository". A New File session has no project folder, so the
    # directory the panel is handed is EMPTY. Before the fix that empty
    # directory reached git as "the platform's default" — the process's own
    # working directory — and the panel drew whatever repository the app
    # happened to be launched from. The process cwd is put inside a real
    # repository here so the unfixed code shows exactly that defect (one
    # commit, three changed files) instead of an unrelated "not a repo".
    #
    # The facade is the real desktop one, wrapped only to COUNT the git
    # queries the panel makes: the expectation is that it makes none, which
    # no reading of the panel's state alone could show.
    let repo = fixtureRepo()
    let previousDir = getCurrentDir()
    setCurrentDir(repo)
    try:
      createRoot proc(dispose: proc()) =
        let facade = newDesktopNativePlatform().vcs
        var gitQueries = 0
        let realIsRepository = facade.isRepository
        let realStatus = facade.status
        let realLog = facade.log
        facade.isRepository = proc(path: string): PlatformFuture[PlatformOutcome[bool]] =
          inc gitQueries
          realIsRepository(path)
        facade.status = proc(repository: string): PlatformFuture[PlatformOutcome[VcsStatus]] =
          inc gitQueries
          realStatus(repository)
        facade.log = proc(repository: string; maxCount: int;
                          path: string): PlatformFuture[PlatformOutcome[seq[VcsCommit]]] =
          inc gitQueries
          realLog(repository, maxCount, path)
        let vm = createVCSVM()
        vm.refreshFromFacade(facade, "")
        checkpoint("isGitRepo=" & $vm.isGitRepo.val & " error=" &
                   vm.errorMessage.val & " commits=" & $vm.commits.val.len &
                   " gitQueries=" & $gitQueries)
        ck gitQueries == 0
        ck not vm.isGitRepo.val
        ck vm.errorMessage.val == "No project folder is open."
        ck vm.commits.val.len == 0
        ck vm.workingTreeFiles.val.len == 0
        ck vm.branches.val.len == 0
        # And what the desktop's view draws from it: the absence, and not
        # one commit row of the launch directory's history.
        let root = renderVCSPanel[MockRenderer, MockNode](MockRenderer(), vm)
        var noRepo, commitRows: seq[MockNode] = @[]
        root.allByClass(VCSNoRepoClass, noRepo)
        root.allByClass("vcs-commit-entry", commitRows)
        ck noRepo.len == 1
        ck noRepo.len > 0 and
           textOf(noRepo[0]).contains("No project folder is open.")
        ck commitRows.len == 0
        ck not textOf(root).contains("Initial fixture commit")
        dispose()
    finally:
      setCurrentDir(previousDir)
      removeDir(repo.parentDir)

  test "the reader handles every kind of line git emits":
    let s = parsePorcelainV2(
      "# branch.oid 0123\n" &
      "# branch.head (detached)\n" &
      "# branch.upstream origin/main\n" &
      "# branch.ab +2 -3\n" &
      "1 .D N... 100644 100644 000000 aaaa aaaa gone.txt\n" &
      "2 R. N... 100644 100644 100644 bbbb bbbb R100 new name.txt\told.txt\n" &
      "u UU N... 100644 100644 100644 100644 c1 c2 c3 conflict.txt\n" &
      "1 AM N... 000000 100644 100644 0000 dddd staged then edited.txt\n" &
      "? dir/untracked.txt\n")
    ck s.detached
    ck s.upstream == "origin/main"
    ck s.ahead == 2 and s.behind == 3
    ck s.changes.len == 5
    var letters: seq[string] = @[]
    for c in s.changes:
      letters.add workingTreeStatusLetter(c) & " " & c.path
    # A file added to the index and then edited is still NEW to the
    # repository: the staged state wins (`AM` reads `A`).
    ck letters == @["D gone.txt", "R new name.txt", "U conflict.txt",
                    "A staged then edited.txt", "? dir/untracked.txt"]
    ck s.changes[1].previousPath == "old.txt"
    let rows = workingTreeRowsOf(s)
    ck rows[4].baseName == "untracked.txt"

  test "working-tree Discard buttons dispatch and restore tracked files in a real repo":
    let repo = fixtureRepo()
    createRoot proc(dispose: proc()) =
      let vm = createVCSVM()
      let facade = newDesktopNativePlatform().vcs
      vm.refreshFromFacade(facade, repo)
      ck vm.discardableWorkingTreePaths() == @["added.txt", "notes.txt"]
      ck not isDiscardableWorkingFile("?")
      ck not isDiscardableWorkingFile("untracked")
      ck isDiscardableWorkingFile("M")

      var discardedFiles: seq[string] = @[]
      var discardAllCount = 0
      let callbacks = VCSCallbacks(
        onDiscardFile: proc(path: string) =
          discardedFiles.add(path)
          discard awaitSync(facade.discardChanges(repo, @[path]))
          vm.refreshFromFacade(facade, repo),
        onDiscardAll: proc() =
          inc discardAllCount)
      let root = renderVCSPanel[MockRenderer, MockNode](MockRenderer(), vm, callbacks)
      var discardBtns, discardAllBtns: seq[MockNode] = @[]
      root.allByClass("vcs-working-discard-btn", discardBtns)
      root.allByClass("vcs-working-discard-all-btn", discardAllBtns)
      # Only tracked rows (`A added.txt`, `M notes.txt`) get Discard; `? scratch.txt` does not.
      ck discardBtns.len == 2
      ck discardAllBtns.len == 1
      # Both controls are compact ghost icon buttons (no visible text label,
      # no bordered text-button class, accessible VS Code-style tooltips).
      ck textOf(discardAllBtns[0]) == ""
      ck discardAllBtns[0].attributes.getOrDefault("title", "") == "Discard All Changes"
      ck discardAllBtns[0].attributes.getOrDefault("aria-label", "") == "Discard All Changes"
      ck "ct-button-text-xs-tertiary" notin discardAllBtns[0].attributes.getOrDefault("class", "")
      var btnPaths: seq[string] = @[]
      var notesBtn: MockNode = nil
      for btn in discardBtns:
        let p = btn.attributes.getOrDefault("data-ct-vcs-discard-path", "")
        btnPaths.add(p)
        ck textOf(btn) == ""
        ck btn.attributes.getOrDefault("title", "") == "Discard Changes"
        ck btn.attributes.getOrDefault("aria-label", "") == "Discard Changes"
        ck "ct-button-text-xs-tertiary" notin btn.attributes.getOrDefault("class", "")
        if p == "notes.txt":
          notesBtn = btn
      ck btnPaths == @["added.txt", "notes.txt"]
      ck notesBtn != nil

      # Trigger Discard all callback.
      discardAllBtns[0].fireEvent("click")
      ck discardAllCount == 1

      # Trigger per-file Discard on modified `notes.txt`: runs real `git restore -- notes.txt`
      # and refreshes the working tree so `M notes.txt` disappears while `added.txt` and `scratch.txt` stay.
      notesBtn.fireEvent("click")
      ck discardedFiles == @["notes.txt"]
      var remaining: seq[string] = @[]
      for f in vm.workingTreeFiles.val:
        remaining.add(f.status & " " & f.path)
      ck "M notes.txt" notin remaining
      ck "? scratch.txt" in remaining
      dispose()
    removeDir(repo.parentDir)

  test "unified diff hunk toolbar offers Discard hunks in working tree and hides it in DeepReview":
    createRoot proc(dispose: proc()) =
      let vm = createVCSVM()
      vm.setDeepReviewMode(false)
      vm.setUnifiedDiff(true, @[
        VCSDiffFileRow(
          path: "pricing.php",
          status: "M",
          fileIndex: 0,
          hunks: @[
            VCSHunkRow(
              oldStart: 70, oldCount: 3,
              newStart: 70, newCount: 4,
              lines: @[
                VCSDiffLineRow(lineType: "context", oldLine: 70, newLine: 70, content: "    }"),
                VCSDiffLineRow(lineType: "added", oldLine: 0, newLine: 71, content: "    unset($item);"),
              ],
            )
          ],
        )
      ])
      vm.selectHunk(0, 0)
      var discardHunksClicks = 0
      let callbacks = UnifiedDiffCallbacks(
        onDiscardSelectedHunks: proc() =
          inc discardHunksClicks)
      let root = renderUnifiedDiffTab[MockRenderer, MockNode](
        MockRenderer(), vm, "unifiedDiff-discard-test", callbacks)
      var discardHunkBtns: seq[MockNode] = @[]
      root.allByClass("hunk-toolbar-button", discardHunkBtns)
      var foundDiscard: MockNode = nil
      for b in discardHunkBtns:
        if b.attributes.getOrDefault("data-ct-vcs-discard-hunks", "") == "1":
          foundDiscard = b
      ck foundDiscard != nil
      ck textOf(foundDiscard) == "Discard hunks"
      foundDiscard.fireEvent("click")
      ck discardHunksClicks == 1

      # Read-only DeepReview mode must hide Discard hunks (VCS-Panel.md).
      vm.setDeepReviewMode(true)
      let reviewRoot = renderUnifiedDiffTab[MockRenderer, MockNode](
        MockRenderer(), vm, "unifiedDiff-discard-review-test", callbacks)
      var reviewBtns: seq[MockNode] = @[]
      reviewRoot.allByClass("hunk-toolbar-button", reviewBtns)
      var reviewHasDiscard = false
      for b in reviewBtns:
        if b.attributes.getOrDefault("data-ct-vcs-discard-hunks", "") == "1":
          reviewHasDiscard = true
      ck not reviewHasDiscard
      dispose()

echo "CHECKS: ", CHECKS
