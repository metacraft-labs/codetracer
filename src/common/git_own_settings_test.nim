## git_own_settings_test.nim — a read that compares files, made with settings of
## CodeTracer's own: git's own answers in every kind of repository, and nothing
## of what the repository's settings name, whenever they change.
##
## Real git over repositories made here; `runNativeGit` is the caller. The same
## steps under node are held by the suites of the front ends.
##
##   nim c -r src/common/git_own_settings_test.nim

import std/[os, osproc, sequtils, streams, strtabs, strutils, tempfiles, times,
            unittest]

import git_args, git_own_settings, git_process_env
when defined(posix):
  from std/posix import umask

let scratch = createTempDir("git-own-", "")
putEnv("GIT_CONFIG_GLOBAL", scratch / "user-config")
putEnv("GIT_CONFIG_NOSYSTEM", "1")
putEnv("XDG_CACHE_HOME", scratch / "cache")
delEnv("CODETRACER_HOME")
delEnv("GIT_OPTIONAL_LOCKS")
writeFile(scratch / "user-config", "[user]\n\tname = t\n\temail = t@test.invalid\n" &
  "[init]\n\tdefaultBranch = main\n[protocol \"file\"]\n\tallow = always\n")

proc sh(dir, script: string): string {.discardable.} =
  let p = startProcess("sh", workingDir = dir, args = ["-e", "-c", script],
                       options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  result = p.outputStream.readAll()
  let code = p.waitForExit()
  doAssert code == 0, script & "\n" & result

proc plain(dir: string; args: openArray[string]): string =
  ## git's own answer, with the printing options CodeTracer gives as well.
  let p = startProcess("git", workingDir = dir, options = {poUsePath},
    args = @["--no-optional-locks", "-c", "diff.autoRefreshIndex=false"] & @args)
  defer: p.close()
  p.inputStream.close()
  result = p.outputStream.readAll()
  discard p.waitForExit()

proc folder(name: string): string =
  result = scratch / name
  createDir(result)

const Changes = """
printf 'one\ntwo\n' >a.txt; printf 'b\n' >b.txt; mkdir -p d; printf 'c\n' >d/c.txt
printf '*.log\n' >.gitignore; git add .; git commit -qm one
printf 'one\n2\n' >a.txt; git add a.txt; printf 'one\n3\n' >a.txt
git mv b.txt e.txt; rm d/c.txt; echo n >new; echo l >x.log
echo excluded >>"$(git rev-parse --git-path info/exclude)"; echo x >excluded
"""

const Reads = [@["status", "--porcelain=v2", "--branch"],
               @["status", "--porcelain=v1", "-z", "--untracked-files=normal"],
               @["diff"], @["diff", "--cached"], @["diff", "--numstat", "-z", "HEAD"],
               @["diff", "--unified=5", "HEAD"], @["ls-files", "-m"]]

proc sameAnswers(name, dir: string) =
  for args in Reads:
    let mine = runNativeGit(gckRead, dir, args)
    checkpoint(name & ": git " & args.join(" ") & "\n" & mine.problem & mine.errors)
    check mine.problem == ""
    check mine.output == plain(dir, args)

const Drivers = ["core.fsmonitor", "diff.external", "diff.late.textconv",
                 "diff.late.command", "filter.late.clean", "filter.late.smudge",
                 "filter.late.process"]

proc helper(name: string): tuple[program, marker: string] =
  result = (scratch / name & ".sh", scratch / name & ".started")
  writeFile(result.program, "#!/bin/sh\necho x >>" & quoteShell(result.marker) & "\ncat\n")
  setFilePermissions(result.program, {fpUserRead, fpUserWrite, fpUserExec})

suite "the answers are git's own":
  test "a plain repository, a detached HEAD, no commit yet":
    let repo = folder("plain")
    sh(repo, "git init -q .\n" & Changes)
    sameAnswers("plain", repo)
    sh(repo, "git stash -q -u; echo again >>a.txt")
    sameAnswers("with a stash", repo)
    sh(repo, "git checkout -q --detach")
    sameAnswers("detached", repo)
    let unborn = folder("unborn")
    sh(unborn, "git init -q .; echo a >a; echo b >b; git add a; echo c >>a")
    for args in Reads:
      if "HEAD" in args: continue
      check runNativeGit(gckRead, unborn, args).output == plain(unborn, args)

  test "a linked worktree and a folder inside the repository":
    let repo = folder("main-tree")
    sh(repo, "git init -q .; git commit -q --allow-empty -m zero; git worktree add -q ../linked")
    sh(scratch / "linked", Changes)
    sameAnswers("linked", scratch / "linked")
    sameAnswers("inside", scratch / "linked/d".parentDir)

  test "SHA-256 objects, a split index, a sparse checkout":
    let sha = folder("sha256")
    sh(sha, "git init -q --object-format=sha256 .\n" & Changes)
    sameAnswers("sha256", sha)
    let split = folder("split")
    sh(split, "git init -q .\n" & Changes & "git update-index --split-index")
    sameAnswers("split index", split)
    let sparse = folder("sparse")
    sh(sparse, "git init -q .; mkdir in out; echo i >in/i; echo o >out/o; git add .; " &
               "git commit -qm one; git sparse-checkout set in; echo 2 >in/i")
    sameAnswers("sparse", sparse)

  test "objects of another repository, a shallow clone, an upstream branch":
    let origin = folder("origin")
    sh(origin, "git init -q .; for i in 1 2 3; do echo $i >a.txt; git add .; git commit -qm $i; done")
    sh(scratch, "git clone -q -s origin shared; git clone -q --depth 1 file://$PWD/origin shallow")
    sh(scratch / "shared", "echo x >>a.txt; git commit -qam mine; git branch -q -f side HEAD~2; echo y >>a.txt")
    sameAnswers("alternates, one ahead", scratch / "shared")
    check "# branch.ab +1 -0" in runNativeGit(gckRead, scratch / "shared", Reads[0]).output
    sh(scratch / "shallow", "echo y >>a.txt")
    sameAnswers("shallow", scratch / "shallow")
    sh(scratch / "shared", "git update-ref -d refs/remotes/origin/main")
    sameAnswers("the upstream is gone", scratch / "shared")

  test "a merge conflict, a submodule at another commit":
    let repo = folder("conflict")
    sh(repo, "git init -q .; echo a >a; git add .; git commit -qm 1; git checkout -qb o; echo b >a; " &
             "git commit -qam b; git checkout -q main; echo c >a; git commit -qam c; git merge o || true")
    sameAnswers("conflict", repo)
    let inner = folder("inner")
    sh(inner, "git init -q .; echo i >i; git add .; git commit -qm 1")
    let outer = folder("outer")
    sh(outer, "git init -q .; git submodule -q add ../inner sub 2>/dev/null; git commit -qm 1; " &
              "git -C sub commit -q --allow-empty -m 2")
    sameAnswers("submodule", outer)
    let status = runNativeGit(gckRead, outer, Reads[0]).output
    check " sub" in status and "SC.." in status

  test "settings that change the answer are handed over":
    for (name, setting, prepare) in [
        ("crlf", "core.autocrlf true", "printf 'one\\r\\n' >a.txt"),
        ("mode", "core.fileMode false", "chmod +x a.txt"),
        ("quote", "core.quotePath false", "echo 1 >\u00e9"),
        ("untracked", "status.showUntrackedFiles all", "mkdir u; echo 1 >u/1; echo 2 >u/2"),
        ("renames", "status.renames false", "git mv a.txt z.txt"),
        ("prefix", "diff.noprefix true", "echo 2 >>a.txt"),
        ("ignore", "core.excludesFile ../ignored-names", "echo 1 >secret.tmp")]:
      let repo = folder("setting-" & name)
      writeFile(scratch / "ignored-names", "*.tmp\n")
      sh(repo, "git init -q .; printf 'one\\n' >a.txt; git add .; git commit -qm 1; " &
               "git config " & setting & "; " & prepare)
      sameAnswers(name, repo)
      let expected = Reads.mapIt(plain(repo, it))
      sh(repo, "git config --unset " & setting.split(' ')[0])
      check Reads.mapIt(plain(repo, it)) != expected      # the setting mattered

  test "a file as new as the index is compared":
    # Same size and same time as when it was added: only its content tells.
    let repo = folder("racy")
    sh(repo, "git init -q .; printf 'one\\n' >a.txt; git add .; git commit -qm 1")
    let moment = fromUnix(1_700_000_000)
    setLastModificationTime(repo / "a.txt", moment)
    sh(repo, "git add a.txt; git update-index --refresh")
    setLastModificationTime(repo / ".git/index", moment)
    writeFile(repo / "a.txt", "two\n")
    setLastModificationTime(repo / "a.txt", moment)
    sameAnswers("racy", repo)
    check " M a.txt" in runNativeGit(gckRead, repo, Reads[1]).output

suite "nothing the repository names is used":
  test "settings that a program adds between two steps":
    # The program runs before every git, as one working in the folder might.
    let repo = folder("late")
    sh(repo, "git init -q .; printf '* filter=late diff=late\\n' >.gitattributes; " &
             "echo a >a.txt; git add .; git commit -qm 1; echo b >a.txt")
    let (program, marker) = helper("late")
    let real = findExe("git")
    let bin = folder("late-bin")
    var script = "#!/bin/sh\n"
    for driver in Drivers:
      # As a program of its own: without what git was given.
      script.add "env -u GIT_DIR -u GIT_COMMON_DIR -u GIT_WORK_TREE -u GIT_CONFIG_GLOBAL " &
        quoteShell(real) & " -C " & quoteShell(repo) & " config " & driver & " " &
        quoteShell(program) & "\n"
    script.add "printf '* filter=late diff=late\\n' >" & quoteShell(repo / ".git/info/attributes") & "\n"
    writeFile(bin / "git", script & "exec " & quoteShell(real) & " \"$@\"\n")
    setFilePermissions(bin / "git", {fpUserRead, fpUserWrite, fpUserExec})
    let path = getEnv("PATH")
    for args in @Reads & @[@["write-tree"], @["hash-object", "a.txt"], @["add", "--update"]]:
      for driver in Drivers: discard execCmdEx("git -C " & quoteShell(repo) & " config --unset " & driver)
      removeFile(marker)
      setLastModificationTime(repo / ".git/index", fromUnix(1))
      putEnv("PATH", bin & PathSep & path)
      let ran = runNativeGit(gckRead, repo, args)
      putEnv("PATH", path)
      checkpoint(args.join(" ") & ": " & ran.problem & ran.errors)
      check ran.problem == "" and ran.code == 0
      check not fileExists(marker)
    # The control: git itself uses them now.
    removeFile(marker)
    discard plain(repo, ["diff"])
    check fileExists(marker)

  test "a submodule's settings, and what .gitmodules says of it":
    let outer = scratch / "outer"
    let (program, marker) = helper("inner")
    sh(outer, "git config -f .gitmodules submodule.sub.ignore none; git config diff.submodule diff")
    sh(outer / "sub", "echo '* filter=late diff=late' >.gitattributes; echo changed >i")
    for driver in Drivers: sh(outer / "sub", "git config " & driver & " " & quoteShell(program))
    for args in Reads:
      removeFile(marker)
      check runNativeGit(gckRead, outer, args).problem == ""
      checkpoint(args.join(" "))
      check not fileExists(marker)
    discard plain(outer, ["status"])
    check fileExists(marker)

  test "a file that goes through a filter is never taken for unchanged":
    let repo = folder("filtered")
    sh(repo, "git init -q .; echo '*.big filter=short' >.gitattributes; " &
             "git config filter.short.clean 'head -c 3'; echo abcdef >a.big; echo other >b.big; " &
             "git add .; git commit -qm 1; sleep 1.1; git status >/dev/null")
    # As git last saw them: unchanged. Then one is written.
    check runNativeGit(gckRead, repo, Reads[1]).output == ""
    writeFile(repo / "a.big", "abcxyz\n")   # the same after the filter
    check runNativeGit(gckRead, repo, Reads[1]).output == " M a.big\0"

suite "the directory":
  test "the index is neither written nor locked":
    let repo = folder("index")
    sh(repo, "git init -q .; echo a >a.txt; git add .; git commit -qm 1; sleep 1.1; touch a.txt")
    let index = repo / ".git/index"
    let before = (getFileInfo(index).id, readFile(index))
    for args in Reads:
      # Also while somebody else holds the lock.
      writeFile(repo / ".git/index.lock", "")
      check runNativeGit(gckRead, repo, args).problem == ""
      removeFile(repo / ".git/index.lock")
      check runNativeGit(gckRead, repo, args).code == 0
      check (getFileInfo(index).id, readFile(index)) == before
    discard execCmdEx("git -C " & quoteShell(repo) & " status")
    check (getFileInfo(index).id, readFile(index)) != before      # git's own does

  test "private, away from the project, and gone afterwards, also after a failure":
    let repo = folder("tidy")
    sh(repo, "git init -q .; echo a >a.txt; git add .; git commit -qm 1; echo b >a.txt; git add .")
    let objects = sh(repo, "find .git/objects -type f | wc -l")
    check runNativeGit(gckRead, repo, ["write-tree"]).output.strip.len == 40
    check sh(repo, "find .git/objects -type f | wc -l") == objects
    check runNativeGit(gckRead, repo, ["diff", "no-such-revision"]).code != 0
    let base = ownGitDirectories()
    check base.startsWith(scratch / "cache")
    check toSeq(walkDir(base)).len == 0
    var own = ownSettings(["status"])
    while own.next.more: own.told(askNativeGit(repo, own.next.line))
    let made = createTempDir("read-", "", base)
    makeOwnDirectory(own, made)
    when defined(posix): check getFilePermissions(made) == {fpUserRead, fpUserWrite, fpUserExec}
    let config = readFile(made / "config")
    check "filter" notin config and "fsmonitor" notin config
    removeDir(made)

  when defined(posix):
    test "the directory is its user's alone while git runs, under any umask":
      let repo = folder("mode")
      sh(repo, "git init -q .; echo a >a.txt; git add .; git commit -qm 1")
      let (bin, log) = (folder("mode-bin"), scratch / "modes")
      writeFile(bin / "git", "#!/bin/sh\n[ -z \"$GIT_COMMON_DIR\" ] || " &
        "ls -ld \"$GIT_COMMON_DIR\" >>" & quoteShell(log) & "\n" &
        "exec " & quoteShell(findExe("git")) & " \"$@\"\n")
      setFilePermissions(bin / "git", {fpUserRead, fpUserWrite, fpUserExec})
      let path = getEnv("PATH")
      let mask = umask(0o022)
      putEnv("PATH", bin & PathSep & path)
      let ran = runNativeGit(gckRead, repo, Reads[0])
      putEnv("PATH", path)
      discard umask(mask)
      check ran.problem == "" and ran.code == 0
      let modes = readFile(log).strip.splitLines
      check modes.len == 1
      for line in modes:
        checkpoint(line)
        check line.startsWith("drwx------")

  test "what is not known is refused, with its name":
    let repo = folder("unknown")
    sh(repo, "git init -q .; echo a >a.txt; git add .; git commit -qm 1")
    for (key, value) in [("core.eol", "sideways"),
                               ("diff.context", "many"),
                               ("extensions.newthing", "1")]:
      sh(repo, "git config " & key & " " & value)
      let ran = runNativeGit(gckRead, repo, Reads[0])
      checkpoint(key)
      check key in ran.problem and "CodeTracer does not know" in ran.problem
      sh(repo, "git config --unset " & key)
    # A setting that names no ordinary file is left out, not opened.
    sh(repo, "mkfifo pipe; git config core.excludesFile \"$PWD/pipe\"; echo pipe >>.git/info/exclude")
    check runNativeGit(gckRead, repo, Reads[1]).problem == ""
    check runNativeGit(gckRead, scratch, Reads[0]).problem != ""      # no repository

  test "in one process, for a git on another machine":
    let repo = scratch / "plain"
    for args in Reads:
      var own = ownSettings(args)
      while own.next.more: own.told(askNativeGit(repo, own.next.line))
      let (arguments, line) = ownScriptArguments(own)
      check line.ok
      let env = gitProcessEnv(gckRead, args)
      for (name, value) in line.env: env[name] = value
      let p = startProcess("sh", workingDir = repo, args = arguments, env = env,
                           options = {poUsePath})
      check p.outputStream.readAll() == plain(repo, args)
      check p.waitForExit() == 0
      p.close()
    check toSeq(walkDir(scratch / "cache/codetracer/git")).len == 0

  test "there, the directory's place is CodeTracer's cache":
    let repo = scratch / "plain"
    var own = ownSettings(Reads[0])
    while own.next.more: own.told(askNativeGit(repo, own.next.line))
    let (arguments, line) = ownScriptArguments(own)
    for (ctHome, xdg, place) in [
        (scratch / "ct", scratch / "xdg", scratch / "ct/cache/git"),
        ("", scratch / "xdg", scratch / "xdg/codetracer/git"),
        ("ct", "xdg", scratch / "home/.cache/codetracer/git")]:
      let env = gitProcessEnv(gckRead, Reads[0])
      for (name, value) in line.env: env[name] = value
      env["HOME"] = scratch / "home"
      env["CODETRACER_HOME"] = ctHome
      env["XDG_CACHE_HOME"] = xdg
      let p = startProcess("sh", workingDir = repo, args = arguments, env = env,
                           options = {poUsePath})
      check p.outputStream.readAll() == plain(repo, Reads[0])
      check p.waitForExit() == 0
      p.close()
      checkpoint(place)
      check dirExists(place) and toSeq(walkDir(place)).len == 0
      removeDir(scratch / "home"); removeDir(scratch / "ct"); removeDir(scratch / "xdg")
    check not dirExists(repo / "ct") and not dirExists(repo / "xdg")

removeDir(scratch)
