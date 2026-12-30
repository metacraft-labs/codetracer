## git_args_test.nim — `common/git_args`: git, started with its arguments,
## answers by itself, without the repository's own helpers, and still does its
## work.
##
## Real git over repositories made here (`git_args_testing`). Every quiet
## command has its control: the same command without the arguments, in the same
## repository, uses its helper, so a pass cannot come from a setting git ignores. The routes through the front ends, `ct` and the certificate code are
## held by the suites of those callers; the last test here finds a caller that
## goes around the module.
##
##   nim c -r src/common/git_args_test.nim

import std/[os, osproc, sequtils, streams, strutils, tempfiles, times, unittest]

import git_args, git_args_testing, git_own_settings, git_process_env

putEnv("GIT_CONFIG_GLOBAL", "/dev/null")
putEnv("GIT_CONFIG_NOSYSTEM", "1")
putEnv("GIT_TERMINAL_PROMPT", "0")
delEnv("GIT_OPTIONAL_LOCKS")

let scratch = createTempDir("git-args-", "")
rememberGitVersion((code: 0, output: "git version 2.50.0\n"))

proc run(program: string; args: openArray[string]; dir = ""):
    tuple[output: string; code: int] =
  let p = startProcess(program, workingDir = dir, args = args,
                       options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  p.inputStream.close()
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()

proc repositoryWithSettings(name: string): string =
  result = scratch / name
  let made = run("sh", ["-c", RepositoryWithSettingsScript, "sh", result])
  doAssert made.code == 0, made.output

proc started(repo: string; args: openArray[string]):
    tuple[started: bool; output: string; code: int] =
  removeFile(repo / SettingsMarker)
  let ran = run("git", args, repo)
  (fileExists(repo / SettingsMarker), ran.output, ran.code)

proc asked(kind: GitCallKind; args: openArray[string]; repo = ""): seq[string] =
  ## The arguments of a call in `repo`; without one, in a repository that has no
  ## filters.
  if comparesFiles(kind, args): return ownDirectoryLine(args, []).args
  let line = gitCommandLineOf(kind, args, question,
    (if repo.len == 0: (code: 0, output: "")
     else: (let r = run("git", question.args, repo); (code: r.code, output: r.output))))
  checkpoint(line.problem)
  doAssert line.ok, line.problem
  line.args

proc quietArgs(args: openArray[string]; repo = ""): seq[string] =
  asked(gckRead, args, repo)

proc userArgs(args: openArray[string]; repo = ""): seq[string] =
  asked(gckUser, args, repo)

proc quietly(repo: string; args: openArray[string]; kind = gckRead):
    tuple[started: bool; output: string; code: int] =
  ## `args` as CodeTracer runs them (`runNativeGit`).
  removeFile(repo / SettingsMarker)
  let ran = runNativeGit(kind, repo, args)
  checkpoint(ran.problem & ran.errors)
  (fileExists(repo / SettingsMarker), ran.output,
   if ran.problem.len > 0: -1 else: ran.code)

proc touch(path: string; day: int) =
  ## Another time than the index has, so git reads the file again.
  setLastModificationTime(path, fromUnix(1_000_000_000 + day * 86_400))

suite "git answers by itself":
  test "reads, staging and unstaging":
    let repo = repositoryWithSettings("reads")
    for args in [@["status", "--porcelain=v2", "--branch"],
                 @["diff", "HEAD"], @["diff", "--numstat", "-z", "HEAD"],
                 @["show", "HEAD"], @["log", "--format=%s"],
                 @["show", "HEAD:lost.txt"], @["cat-file", "blob", "HEAD:lost.txt"],
                 @["ls-files", "-z"], @["add", "tracked.txt"],
                 @["restore", "--staged", "tracked.txt"]]:
      checkpoint(args.join(" "))
      let control = started(repo, args)
      check control.started
      let quiet = quietly(repo, args)
      check not quiet.started
      if "lost.txt" in args[^1]:
        # The object is not here and is not fetched: an error, as for any
        # missing object.
        check quiet.code != 0
      else:
        checkpoint(quiet.output)
        check quiet.code == 0

  test "the answers are git's own":
    let repo = repositoryWithSettings("answers")
    check quietly(repo, ["status", "--porcelain"]).output == " M tracked.txt\n"
    check quietly(repo, ["log", "--format=%s"]).output == "two\none\n"
    let patch = quietly(repo, ["diff", "HEAD"]).output
    check "-two" in patch and "+three" in patch

  test "staging and restoring use no helper either":
    let repo = repositoryWithSettings("user")
    for args in [@["add", "tracked.txt"],
                 @["restore", "--staged", "tracked.txt"]]:
      checkpoint(args.join(" "))
      check started(repo, args).started
      let quiet = started(repo, userArgs(args, repo))
      check not quiet.started
      check quiet.code == 0
    # A missing object is not fetched for a restore either.
    removeFile(repo / "lost.txt")
    check started(repo, ["restore", "lost.txt"]).started
    let restored = started(repo, userArgs(["restore", "lost.txt"], repo))
    check not restored.started
    check restored.code != 0

  test "a missing object is not fetched by any transport":
    # The environment's part, from the git that knows the variable.
    let repo = repositoryWithSettings("helper")
    let bin = scratch / "bin"
    createDir(bin)
    copyFile(repo / ".git/start.sh", bin / "git-remote-named")
    writeFile(bin / "git-remote-named",
              "#!/bin/sh\necho x >> " & quoteShell(repo / SettingsMarker) & "\n")
    setFilePermissions(bin / "git-remote-named",
                       {fpUserRead, fpUserWrite, fpUserExec})
    for setting in [["remote.origin.url", "named::x"],
                    ["protocol.named.allow", "always"]]:
      check run("git", @["config"] & @setting, repo).code == 0
    let path = getEnv("PATH")
    putEnv("PATH", bin & PathSep & path)
    defer: putEnv("PATH", path)
    let args = quietArgs(["show", "HEAD:lost.txt"])
    check started(repo, args).started   # the control: the arguments alone
    removeFile(repo / SettingsMarker)
    let p = startProcess("git", workingDir = repo, args = args,
                         env = gitProcessEnv(gckRead, ["show"]),
                         options = {poUsePath, poStdErrToStdOut})
    discard p.outputStream.readAll()
    check p.waitForExit() != 0
    p.close()
    let version = run("git", ["version"]).output.split(' ')[2].split('.')
    if parseInt(version[0]) > 2 or parseInt(version[1]) >= 50:
      check not fileExists(repo / SettingsMarker)

  test "fetch and push take no `ext::` remote":
    let repo = repositoryWithSettings("ext")
    for setting in [["remote.origin.url", "ext::" & repo & "/.git/start.sh"],
                    ["protocol.ext.allow", "always"]]:
      check run("git", @["config"] & @setting, repo).code == 0
    # The monitor and the hooks are not the question here.
    check run("git", ["config", "--unset", "core.fsmonitor"], repo).code == 0
    check run("git", ["config", "--unset", "core.hooksPath"], repo).code == 0
    for args in [@["fetch", "origin"], @["push", "origin", "HEAD:main"]]:
      checkpoint(args.join(" "))
      check started(repo, args).started
      let quiet = started(repo, userArgs(args, repo))
      check not quiet.started
      check quiet.code != 0

  test "ordinary work: stage, commit with the project's hook, branch, fetch, push":
    let repo = scratch / "ordinary"
    let remote = scratch / "remote.git"
    proc git(args: varargs[string]): string =
      let ran = run("git", userArgs(args, repo), repo)
      checkpoint(args.join(" ") & ": " & ran.output)
      check ran.code == 0
      ran.output
    check run("git", ["init", "-q", "--bare", remote]).code == 0
    createDir(repo)
    discard git("-c", "init.defaultBranch=main", "init", "-q")
    discard git("config", "user.name", "t")
    discard git("config", "user.email", "t@test.invalid")
    # A hook the user's own commit is meant to run.
    writeFile(repo / ".git/hooks/pre-commit", "#!/bin/sh\ntouch .git/hook-ran\n")
    setFilePermissions(repo / ".git/hooks/pre-commit",
                       {fpUserRead, fpUserWrite, fpUserExec})
    writeFile(repo / "a.txt", "one\n")
    discard git("add", "--", "a.txt")
    discard git("commit", "-q", "-m", "one")
    check fileExists(repo / ".git/hook-ran")
    check git("show", "HEAD:a.txt") == "one\n"
    writeFile(repo / "a.txt", "two\n")
    check git("status", "--porcelain") == " M a.txt\n"
    discard git("restore", "--", "a.txt")
    check readFile(repo / "a.txt") == "one\n"
    discard git("remote", "add", "origin", remote)
    discard git("push", "-q", "origin", "HEAD:main")
    discard git("fetch", "-q", "origin")
    discard git("checkout", "-q", "-b", "other")
    check git("branch", "--show-current") == "other\n"

  test "a hook that clones works on commit and checkout, as when typed":
    let source = scratch / "source"
    let repo = scratch / "cloning"
    for dir in [source, repo]:
      check run("git", ["-c", "init.defaultBranch=main", "init", "-q", dir]).code == 0
      for setting in [["user.name", "t"], ["user.email", "t@test.invalid"]]:
        check run("git", @["config"] & @setting, dir).code == 0
      writeFile(dir / "a.txt", "one\n")
      check run("git", ["add", "a.txt"], dir).code == 0
    check run("git", ["commit", "-q", "-m", "one"], source).code == 0
    for hook in ["pre-commit", "post-checkout"]:
      let path = repo / ".git/hooks" / hook
      createDir(path.parentDir)
      writeFile(path, "#!/bin/sh\ngit clone -q " &
        quoteShell("file://" & source) & " .git/from-" & hook & "\n")
      setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})
    for (args, hook) in [(@["commit", "-q", "-m", "x"], "pre-commit"),
                         (@["checkout", "-q", "-b", "y"], "post-checkout")]:
      let p = startProcess("git", workingDir = repo, args = userArgs(args, repo),
                           env = gitProcessEnv(gckUser, args),
                           options = {poUsePath, poStdErrToStdOut})
      checkpoint(hook & ": " & p.outputStream.readAll())
      check p.waitForExit() == 0
      p.close()
      check fileExists(repo / ".git" / ("from-" & hook) / "a.txt")

  test "in one folder: the user's commit runs a hook that clones, a refresh runs none":
    let source = scratch / "source"        # made by the test above
    let repo = repositoryWithSettings("both-kinds")
    let hooks = repo / ".git/named-hooks"
    writeFile(hooks / "pre-commit", "#!/bin/sh\ngit clone -q " &
      quoteShell("file://" & source) & " .git/from-hook\n")
    setFilePermissions(hooks / "pre-commit", {fpUserRead, fpUserWrite, fpUserExec})
    proc start(kind: GitCallKind; args: seq[string]): tuple[output: string; code: int] =
      let p = startProcess("git", workingDir = repo, args = asked(kind, args, repo),
                           env = gitProcessEnv(kind, args),
                           options = {poUsePath, poStdErrToStdOut})
      result.output = p.outputStream.readAll()
      result.code = p.waitForExit()
      p.close()
    # What the user started. The commit needs every object of its tree.
    let kept = repo / ".git/kept"
    writeFile(kept, "kept\n")
    let blob = run("git", ["hash-object", "-w", kept], repo).output.strip
    check start(gckUser, @["add", "tracked.txt"]).code == 0
    let committed = start(gckUser, @["commit", "-q", "-m", "three"])
    checkpoint(committed.output)
    check committed.code == 0
    check fileExists(repo / ".git/from-hook/a.txt")
    # What CodeTracer asks by itself. A `status` that finds the index out of date
    # writes it, which has a hook too; `add` always does.
    setLastModificationTime(repo / "tracked.txt", fromUnix(1_000_000_000))
    for args in [@["status", "--porcelain"], @["add", "tracked.txt"],
                 @["log", "--format=%s"], @["rev-parse", "HEAD"]]:
      removeFile(repo / SettingsMarker)
      checkpoint(args.join(" "))
      check start(gckRead, args).code == 0
      check not fileExists(repo / SettingsMarker)
    # And it reaches no other repository, not even one on this computer.
    removeFile(repo / ".git/objects" / blob[0 .. 1] / blob[2 .. ^1])
    check run("git", ["config", "remote.origin.url", "file://" & source], repo).code == 0
    check start(gckRead, @["show", "HEAD:lost.txt"]).code != 0
    let refused = start(gckRead, @["fetch", "origin"])
    checkpoint(refused.output)
    check refused.code != 0
    check "transport 'file' not allowed" in refused.output
    check start(gckUser, @["fetch", "-q", "origin"]).code == 0

suite "content filters":
  proc repositoryWithFilter(name: string): string =
    result = scratch / name
    let made = run("sh", ["-c", RepositoryWithSettingsScript, "sh", result, "filter"])
    doAssert made.code == 0, made.output
    # Only the filter is the question here.
    for setting in ["core.fsmonitor", "core.hooksPath", "diff.external",
                    "filter.a.b.process", "filter.a.b.required"]:
      doAssert run("git", ["config", "--unset", setting], result).code == 0
    writeFile(result / ".git/kept", "kept\n")
    doAssert run("git", ["hash-object", "-w", "--no-filters", ".git/kept"], result).code == 0

  test "reads and unstaging run none; the question itself runs none":
    check not started(repositoryWithFilter("question"),
                      gitFilterNamesLine().args).started
    var day = 0
    for (kind, args) in [(gckRead, @["status", "--porcelain"]),
                         (gckRead, @["diff", "HEAD"]),
                         (gckRead, @["hash-object", "tracked.txt"]),
                         (gckRead, @["add", "--update"]),
                         (gckUser, @["restore", "--staged", "tracked.txt"])]:
      checkpoint(args.join(" "))
      inc day
      let control = repositoryWithFilter("control-" & $day)
      touch(control / "tracked.txt", 1)
      # And every other file as new as the index, which is compared as well.
      touch(control / ".git/index", 1)
      check started(control, args).started
      let repo = repositoryWithFilter("filter-" & $day)
      touch(repo / "tracked.txt", 1)
      touch(repo / ".git/index", 1)
      let quiet = quietly(repo, args, kind)
      checkpoint(quiet.output)
      check quiet.code == 0
      check not quiet.started

  test "writing the index runs none, for files as new as the index":
    for (name, expected) in [("racy-control", true), ("racy", false)]:
      let repo = repositoryWithFilter(name)
      check run("git", ["add", "tracked.txt"], repo).code == 0
      # The files and the index of one moment: git compares their content.
      touch(repo / ".git/index", 1)
      let ran = if expected: started(repo, ["write-tree"])
                else: quietly(repo, ["write-tree"])
      check ran.started == expected and ran.code == 0

  test "what the user stages goes through the filter, as when typed":
    let repo = scratch / "real-filter"
    check run("git", ["init", "-q", repo]).code == 0
    writeFile(repo / ".gitattributes", "*.big filter=short\n")
    for setting in [["filter.short.clean", "head -c 3"],
                    ["filter.short.smudge", "cat"]]:
      check run("git", @["config"] & @setting, repo).code == 0
    writeFile(repo / "a.big", "abcdef")
    check run("git", userArgs(["add", "a.big"], repo), repo).code == 0
    check run("git", ["show", ":a.big"], repo).output == "abc"

  test "a filter of a submodule runs neither":
    let inner = scratch / "inner"
    let outer = scratch / "outer"
    for dir in [inner, outer]:
      check run("git", ["init", "-q", dir]).code == 0
      for setting in [["user.name", "t"], ["user.email", "t@test.invalid"]]:
        check run("git", @["config"] & @setting, dir).code == 0
    writeFile(inner / "f", "one\n")
    check run("git", ["add", "f"], inner).code == 0
    check run("git", ["commit", "-q", "-m", "one"], inner).code == 0
    check run("git", ["-c", "protocol.file.allow=always", "submodule", "--quiet",
                      "add", inner, "sub"], outer).code == 0
    check run("git", ["commit", "-q", "-m", "sub"], outer).code == 0
    let marker = outer / "started"
    writeFile(scratch / "mark.sh", "#!/bin/sh\necho x >> " & quoteShell(marker) &
                                   "\ncat\n")
    setFilePermissions(scratch / "mark.sh", {fpUserRead, fpUserWrite, fpUserExec})
    writeFile(outer / "sub/.gitattributes", "f filter=own\n")
    check run("git", ["config", "filter.own.clean", scratch / "mark.sh"],
              outer / "sub").code == 0
    for (day, expected) in [(1, true), (2, false)]:
      touch(outer / "sub/f", day)
      removeFile(marker)
      const args = ["status", "--porcelain"]
      check (if expected: run("git", args, outer).code
             else: runNativeGit(gckRead, outer, args).code) == 0
      check fileExists(marker) == expected

  test "a diff names a submodule's commits and runs nothing inside it":
    let inner = scratch / "inner-diff"
    let outer = scratch / "outer-diff"
    for dir in [inner, outer]:
      check run("git", ["init", "-q", dir]).code == 0
      for setting in [["user.name", "t"], ["user.email", "t@test.invalid"]]:
        check run("git", @["config"] & @setting, dir).code == 0
    writeFile(inner / "f", "one\n")
    check run("git", ["add", "f"], inner).code == 0
    check run("git", ["commit", "-q", "-m", "one"], inner).code == 0
    check run("git", ["-c", "protocol.file.allow=always", "submodule", "--quiet",
                      "add", inner, "sub"], outer).code == 0
    check run("git", ["commit", "-q", "-m", "sub"], outer).code == 0
    check run("git", ["config", "diff.submodule", "diff"], outer).code == 0
    let marker = outer / "started"
    writeFile(scratch / "sub.sh", "#!/bin/sh\necho x >> " & quoteShell(marker) & "\n")
    setFilePermissions(scratch / "sub.sh", {fpUserRead, fpUserWrite, fpUserExec})
    writeFile(outer / "sub/f", "two\n")
    for args in [@["config", "user.name", "t"], @["config", "user.email", "t@test.invalid"],
                 @["commit", "-q", "-a", "-m", "two"],
                 @["config", "diff.external", scratch / "sub.sh"]]:
      check run("git", args, outer / "sub").code == 0
    check run("git", ["diff", "--no-ext-diff"], outer).code == 0
    check fileExists(marker)
    removeFile(marker)
    let answer = runNativeGit(gckRead, outer, ["diff"])
    check answer.code == 0 and "+Subproject commit" in answer.output
    check not fileExists(marker)

  test "a filter that an included file defines is given empty too":
    for (name, setting) in [("included", "include.path"),
                            ("included-if", "includeIf.gitdir:**.path")]:
      let repo = repositoryWithFilter(name)
      for part in ["clean", "smudge"]:
        discard run("git", ["config", "--unset", "filter.a.b." & part], repo)
      writeFile(repo / ".git/more", "[filter \"a.b\"]\n\tclean = " &
                                    (repo / ".git/start.sh") & "\n")
      check run("git", ["config", setting, "more"], repo).code == 0
      touch(repo / "tracked.txt", 1)
      check not quietly(repo, ["diff", "HEAD"]).started
      check started(repo, ["diff", "HEAD"]).started

  test "settings that cannot be read are no empty list":
    for (name, breakIt) in [("broken", "printf '[broken\\n' >> .git/config"),
                            ("unreadable", "git config include.path x && mkdir .git/x")]:
      let repo = repositoryWithFilter(name)
      check run("sh", ["-c", breakIt], repo).code == 0
      let listing = started(repo, gitFilterNamesLine().args)
      checkpoint(listing.output)
      check listing.code != 0 and not listing.started
      check not gitCommandLineFor(gckRead, ["status"],
                                  (code: listing.code, output: listing.output)).ok

  test "listing changed files compares them; a read asks for no helper":
    for args in [@["ls-files", "-m"], @["ls-files", "-zm"], @["ls-files", "--modified"],
                 @["cat-file", "--filters", "HEAD:a"]]:
      check comparesFiles(gckRead, args)
      check not gitCommandLineFor(gckRead, args).ok
    check not comparesFiles(gckRead, ["ls-files", "-z", "--", "-m"])
    for (name, expected) in [("modified-control", true), ("modified", false)]:
      let repo = repositoryWithFilter(name)
      touch(repo / "tracked.txt", 1)
      let args = @["ls-files", "-m"]
      check (if expected: started(repo, args) else: quietly(repo, args)).started == expected
    for args in [@["cat-file", "--textconv", "HEAD:a"], @["blame", "a"],
                 @["log", "--format=%G?"], @["log", "--show-signature"],
                 @["diff", "--ext-diff"]]:
      check not gitCommandLineFor(gckRead, args, (code: 0, output: "")).ok
    check ownDirectoryLine(["diff", "--", "--ext-diff"], []).ok
    check not ownDirectoryLine(["diff", "--ext-diff"], []).ok

  test "a list of transports in the user's environment opens none for a read":
    let repo = repositoryWithSettings("environment")
    check run("git", ["config", "remote.origin.url", "ext::" & repo / ".git/start.sh"],
              repo).code == 0
    putEnv("GIT_ALLOW_PROTOCOL", "ext")
    let args = ["show", "HEAD:lost.txt"]
    check started(repo, quietArgs(args, repo)).started   # the arguments alone
    for (name, value) in gitCallEnv(gckRead, args):
      if name == "GIT_ALLOW_PROTOCOL": putEnv(name, value)
    check not quietly(repo, args).started
    delEnv("GIT_ALLOW_PROTOCOL")

  test "a name that cannot be given as an argument is no call at all":
    let odd: GitAnswer = (code: 0, output: "core.bare\0filter.a=b.clean\0")
    check not gitCommandLineFor(gckRead, ["status"], odd).ok
    check not gitCommandLineFor(gckRead, ["status"], (code: 1, output: "")).ok
    check not gitCommandLineFor(gckRead, ["status"]).ok      # not asked
    let names = gitFilterNames((code: 0,
      output: "filter.lfs.clean\0filter.lfs.process\0filter.x.y z.smudge\0user.name\0"))
    check names.ok and names.names == @["lfs", "x.y z"]

suite "git's version":
  test "read from what git prints; what is no version is refused as well":
    for (printed, wanted) in {
        "git version 2.36.0\n": "", "git version 2.36.0-rc1\n": "",
        "git version 2.39.5 (Apple Git-154)\n": "",
        "git version 2.45.1.windows.1\r\n": "", "git version 3.0\n": "",
        "git version 2.35.8\n": "found git 2.35",
        "git version 2.35.1.windows.2\r\n": "found git 2.35",
        "git version 1.8.3.1\n": "found git 1.8",
        "": "does not say", "hello\n": "does not say",
        "git version \n": "does not say", "git version x.y\n": "does not say",
        "git version 2\n": "does not say", "git version 2.\n": "does not say",
        "git version 99999999999.1\n": "does not say"}:
      checkpoint(printed)
      forgetGitVersion()
      check needsGitVersion(gckRead, ["status"])
      check not gitCommandLineFor(gckRead, ["rev-parse", "HEAD"]).ok   # not asked
      rememberGitVersion((code: 0, output: printed))
      check not needsGitVersion(gckRead, ["status"])
      if wanted.len == 0:
        check gitRefusal() == ""
        check gitCommandLineFor(gckRead, ["rev-parse", "HEAD"]).ok
      else:
        for part in ["needs git 2.36 or newer", wanted, "everything else works"]:
          check part in gitRefusal()
        check gitCommandLineFor(gckRead, ["rev-parse", "HEAD"]).problem == gitRefusal()
        # What the user starts is git's own business.
        check gitCommandLineFor(gckUser, ["commit"]).ok
    # A git that cannot be run is asked again.
    forgetGitVersion()
    rememberGitVersion((code: 127, output: ""))
    check needsGitVersion(gckRead, ["status"]) and gitRefusal() == ""

  test "asked once; with an old git nothing else is asked and no helper runs":
    let repo = repositoryWithSettings("old")
    let bin = scratch / "old-bin"
    createDir(bin)
    let real = findExe("git")
    let path = getEnv("PATH")
    for (version, reads) in [("2.35.3", 0), ("nonsense", 0), ("2.36.0", 3)]:
      writeFile(bin / "git", "#!/bin/sh\ncase \" $* \" in *\" --version \"*) " &
        "echo version >> " & quoteShell(scratch / "asked") & "; echo 'git version " &
        version & "' ;; *) echo read >> " & quoteShell(scratch / "asked") &
        "; exec " & quoteShell(real) & " \"$@\" ;; esac\n")
      setFilePermissions(bin / "git", {fpUserRead, fpUserWrite, fpUserExec})
      removeFile(scratch / "asked")
      removeFile(repo / SettingsMarker)
      forgetGitVersion()
      putEnv("PATH", bin & PathSep & path)
      var made = 0
      for args in [@["rev-parse", "HEAD"], @["status", "--porcelain"], @["log", "-1"]]:
        let ran = runNativeGit(gckRead, repo, args)
        if ran.problem.len == 0:
          inc made
          check ran.code == 0
        else:
          check ran.problem == gitRefusal()
      putEnv("PATH", path)
      checkpoint(version)
      check made == reads
      let log = readFile(scratch / "asked").splitLines
      check log.count("version") == 1
      check (log.count("read") == 0) == (reads == 0)
      check not fileExists(repo / SettingsMarker)
    forgetGitVersion()
    rememberGitVersion((code: 0, output: "git version 2.50.0\n"))

suite "the arguments":
  test "the caller's own come last, in order, global options before":
    let args = quietArgs(["-c", "core.quotePath=off", "diff", "--", "log"])
    let at = args.find("diff")
    check args[at - 2 .. ^1] == @["-c", "core.quotePath=off", "diff",
                                  "--no-ext-diff", "--no-textconv", "--submodule=short",
                                  "--ignore-submodules=dirty", "--", "log"]

  test "no subcommand, no additions after it":
    check quietArgs(["--version"])[^1] == "--version"
    check gitSubcommandIndex(["-C", "show", "status"]) == 2
    check gitSubcommandIndex(["--literal-pathspecs", "ls-files"]) == 1

  test "a repository is reached only by what is asked to reach one":
    check "protocol.ssh.allow=never" in quietArgs(["show", "HEAD"])
    for subcommand in ["fetch", "push"]:
      let args = userArgs([subcommand, "origin"])
      check "protocol.ssh.allow=never" notin args
      check "credential.helper=" notin args
      check "protocol.ext.allow=never" in args
      check "protocol.file.allow=user" in args
    for subcommand in ["add", "restore", "apply", "init"]:
      check "protocol.ssh.allow=never" in userArgs([subcommand])
      check "credential.helper=" in userArgs([subcommand])

  test "what a hook may need is not refused where hooks run, and only there":
    # git hands both the settings and the environment on to them.
    for subcommand in ["commit", "checkout", "push"]:
      let args = userArgs([subcommand])
      check "protocol.allow=never" notin args
      check "protocol.file.allow=never" notin args
      check "credential.helper=" notin args
      check gitCallEnv(gckUser, [subcommand]).len == 0
      # The same word in a read refuses it all.
      check "protocol.allow=never" in quietArgs([subcommand])
      check gitCallEnv(gckRead, [subcommand]).len == 2
    const noFetch = (key: "GIT_NO_LAZY_FETCH", value: "1")
    const noTransport = (key: "GIT_ALLOW_PROTOCOL", value: ":")
    check gitCallEnv(gckUser, ["fetch"]) == @[noFetch]
    for subcommand in ["add", "restore", "apply", "init"]:
      check gitCallEnv(gckUser, [subcommand]) == @[noFetch, noTransport]
    check gitCallEnv(gckRead, ["--version"]) == @[noFetch, noTransport]

  test "the project's hooks run for what the user starts, and only there":
    const off = "core.hooksPath=/dev/null"
    for subcommand in ["commit", "checkout", "push"]:
      check off notin userArgs([subcommand])
      check off in quietArgs([subcommand])
    for subcommand in ["add", "restore", "apply", "fetch", "init"]:
      check off in userArgs([subcommand])

  test "both lists: no pager, no monitor, no signature check":
    for args in [quietArgs(["log"]), userArgs(["commit"])]:
      check "--no-pager" in args
      check "core.fsmonitor=false" in args
      check "log.showSignature=false" in args

suite "the callers":
  test "what cannot use the module gives the same options and environment":
    let root = currentSourcePath().parentDir.parentDir
    for (path, args) in {
        "db-backend/src/deepreview/cli.rs": @["diff", "a"],
        "plugins/ct-lens/ct_lens_plugins.nim": @["log"]}:
      let text = readFile(root / path)
      for arg in quietArgs(args):
        if arg in ["-c", "a"]: continue
        if arg.startsWith("protocol.") and arg != "protocol.allow=never" and
           path.startsWith("plugins/"):
          checkpoint(path & ": " & arg)
          check ("\"" & arg.split('.')[1] & "\"") in text   # built in a loop there
          continue
        checkpoint(path & ": " & arg)
        check ("\"" & arg & "\"") in text
      for (name, value) in gitCallEnv(gckRead, args):
        checkpoint(path & ": " & name)
        check ("(\"" & name & "\", \"" & value & "\")") in text

  test "the review tool hands over the same settings":
    let text = readFile(currentSourcePath().parentDir.parentDir /
                        "db-backend/src/deepreview/cli.rs")
    for (key, kind) in SettingKinds:
      # No diff looks for untracked files.
      if key.startsWith("status.") or key == "core.excludesfile": continue
      let word = case kind[0]
        of skBool, skWord: "BOOL"
        of skNumber: "NUMBER"
        of skPath: "PATH"
      checkpoint(key)
      check ("(\"" & key & "\", \"" & (word & " " & kind[1]).strip & "\"),") in text

  # Every string in the sources that names git as a program, whatever starts it.
  # Each such statement is in `git_program_lines.txt`, exactly as it is written.

  type Literal = tuple[at: int; content: string]

  proc unescaped(text: string): string =
    ## `text` with its escapes for white space and quotes read.
    var i = 0
    while i < text.len:
      if text[i] == '\\' and i + 1 < text.len:
        case text[i + 1]
        of 'n', 'l', 'p': result.add '\n'
        of 't': result.add '\t'
        of 'r', 'c': result.add '\r'
        else: result.add text[i + 1]
        inc i, 2
      else:
        result.add text[i]
        inc i

  proc literals(text, extension: string): seq[Literal] =
    ## The string literals of a source, without the comments. Literals that are
    ## joined (`"a" & "b"`, `"a" + "b"`, one after the other) are one. In a shell
    ## script every line is one.
    if extension in [".sh", ".bash"]:
      var at = 0
      for line in text.splitLines:
        if not line.strip.startsWith("#"): result.add (at, line.strip)
        at += line.len + 1
      return
    let hash = extension in [".nim", ".py"]
    let script = extension notin [".nim", ".rs"]
    var i = 0
    var last = -1          # where the literal before this one ended
    proc add(found: var seq[Literal]; at, stop: int; content: string) =
      if last >= 0 and found.len > 0 and
         text[last ..< at].strip(chars = Whitespace + {'&', '+', 'r'}).len == 0:
        found[^1].content.add content
      else:
        found.add (at, content)
      last = stop
    while i < text.len:
      if extension == ".nim" and text.continuesWith("#[", i):
        let close = text.find("]#", i)
        i = if close < 0: text.len else: close + 2
      elif (hash and text[i] == '#') or (not hash and text.continuesWith("//", i)):
        while i < text.len and text[i] != '\n': inc i
      elif not hash and text.continuesWith("/*", i):
        let close = text.find("*/", i)
        i = if close < 0: text.len else: close + 2
      elif text.continuesWith("\"\"\"", i):
        let close = text.find("\"\"\"", i + 3)
        let stop = if close < 0: text.len else: close
        result.add(i, stop + 3, text[i + 3 ..< stop])
        i = stop + 3
      elif text[i] == '\'' and not script:
        # A character, or a Rust lifetime.
        if i + 2 < text.len and text[i + 1] == '\\':
          i = max(text.find('\'', i + 3), i) + 1
        elif i + 2 < text.len and text[i + 2] == '\'': inc i, 3
        else: inc i
      elif text[i] == '"' or (script and text[i] in {'\'', '`'}):
        let quote = text[i]
        let raw = extension == ".nim" and i > 0 and text[i - 1] in IdentChars
        var k = i + 1
        while k < text.len and text[k] != quote:
          if text[k] == '\\' and not raw: inc k
          inc k
        let content = text[i + 1 ..< min(k, text.len)]
        result.add(i, k + 1, if raw: content else: unescaped(content))
        i = k + 1
      else:
        inc i

  proc namesGit(content: string): bool =
    ## `git` where a program is named: alone, or first in a command, with any
    ## word after it, also by a path or after a word that starts programs.
    const starters = ["exec", "env", "xargs", "sudo", "command", "nohup", "time",
                      "then", "do", "else", "if", "while", "until", "!", "eval",
                      "builtin", "nice", "timeout"]
    var at = content.find("git")
    while at >= 0:
      var after = at + 3
      if content.continuesWith(".exe", after): inc after, 4
      let ends = after >= content.len or
                 content[after] in Whitespace + {'\'', '"', '`', ';', '&', '|', ')'}
      var start = at
      if at > 0 and content[at - 1] in {'/', '\\'}:       # a path to it
        while start > 0 and content[start - 1] notin Whitespace + {'\'', '"', '`', '=', '('}:
          dec start
        # A folder of that name is followed by more of the path, not by a word.
      if ends:
        var before = start - 1
        while before >= 0 and content[before] in {' ', '\t'}: dec before
        if before < 0 or content[before] in
            {';', '&', '|', '(', '{', '\n', '\r', '\'', '"', '`', '$', '='}:
          return true
        var word = before
        while word >= 0 and content[word] notin Whitespace + {';', '&', '|', '(', '\'', '"'}:
          dec word
        let previous = content[word + 1 .. before]
        # `NAME=value git` too, and an option of the word before (`xargs -0 git`).
        if previous in starters or ('=' in previous and previous[0] in IdentStartChars) or
           (previous[0] == '-' and starters.anyIt(it & " " in content[0 ..< at])):
          return true
      at = content.find("git", at + 3)

  proc statement(text: string; at: int): string =
    ## From the line `at` is in to the line where its brackets are closed, at most
    ## eight, with single spaces.
    var i = if at == 0: 0 else: text.rfind('\n', 0, at - 1) + 1
    var depth, lines = 0
    while i < text.len:
      let ch = text[i]
      if ch == '\n':
        inc lines
        # A chain of calls goes on with a dot.
        var next = i + 1
        while next < text.len and text[next] in {' ', '\t'}: inc next
        let chained = next < text.len and text[next] == '.'
        if (depth <= 0 and not chained) or lines == 8: break
      elif ch in {'(', '[', '{'}: inc depth
      elif ch in {')', ']', '}'}: dec depth
      result.add ch
      inc i
    result.splitWhitespace.join(" ")

  iterator gitPlaces(root: string): tuple[file, line: string; number: int] =
    for path in walkDirRec(root):
      let extension = path.splitFile.ext
      let name = path.relativePath(root).replace('\\', '/')
      if extension notin [".nim", ".rs", ".js", ".cjs", ".mjs", ".jsx", ".ts",
                          ".cts", ".mts", ".tsx", ".py", ".sh", ".bash"] or
         "/tests/" in "/" & name or "_test." in name or "/test_" in name or
         "/stories/" in name or "/fixtures/" in name or "/node_modules/" in name or
         "/target/" in name or name.startsWith("build-") or "/third_party/" in name or
         "/dist/" in "/" & name:   # webpack's output, in a tree that has been built
        continue
      let text = readFile(path)
      if "git" notin text and "\"it" notin text: continue
      for (at, content) in literals(text, extension):
        if namesGit(content):
          yield (name, statement(text, at), text[0 ..< at].count('\n') + 1)

  test "the search finds git in any spelling":
    for start in ["git", "git.exe", "git ls-files -- .", "git frobnicate", "git -C ",
                  "git ", "cd x && git status", "(git log)", "a; git {command}",
                  "/usr/bin/git status", "C:\\\\Git\\\\bin\\\\git.exe",
                  "exec git log", "env A=b git log", "A=b git log", "xargs -0 git add",
                  "if ! git diff", "x=$(git log)", "x=`git log`",
                  "require('child_process').spawnSync('git', a)", "set -e\ngit fetch",
                  "set -e\n\tgit fetch"]:
      checkpoint(start)
      check namesGit(start)
    for other in [".git", "git-lfs", "digit", "legit ", "github.com", ".git/config",
                  "not a git repository", "gitk"]:
      checkpoint(other)
      check not namesGit(other)
    proc found(source, extension: string): seq[string] =
      for (at, content) in literals(source, extension):
        if namesGit(content): result.add content
    check found("x = 1 # execCmdEx(\"git a\")\nlet c = '\"'\nrun(r\"git log\")\n", ".nim") ==
      @["git log"]
    check found("run(\"g\" & \"it status\")", ".nim") == @["git status"]
    check found("run('g' + 'it status')", ".js") == @["git status"]
    check found("run(\"cd x\\n\\tgit status\")", ".nim") == @["cd x\n\tgit status"]
    check found("a('git', b); // 'git'\n`git log`", ".tsx") == @["git", "git log"]
    check found("Command::new(\"git\"); // \"git\"", ".rs") == @["git"]
    check found("# git a\n  git log\n", ".sh") == @["git log"]

  test "the search leaves out what a build writes":
    let tree = scratch / "built"
    for name in ["ui/a.js", "public/dist/a.js", "dist/a.js", "build-debug/a.js",
                 "ui/node_modules/a.js"]:
      createDir(tree / name.parentDir)
      writeFile(tree / name, "run('git status')\n")
    check toSeq(gitPlaces(tree)).mapIt(it.file) == @["ui/a.js"]

  test "every statement that names git as a program is a known one":
    # `git_program_lines.txt` says of each what it is. A new or a changed one is
    # looked at and written there; a start of git takes its arguments from this
    # module.
    let root = currentSourcePath().parentDir.parentDir
    var known: seq[string]
    for line in lines(root / "common/git_program_lines.txt"):
      if line.len > 0 and not line.startsWith("# "): known.add line
    var seen: seq[string]
    for (file, words, number) in gitPlaces(root):
      let entry = file & ": " & words
      seen.add entry
      if entry notin known:
        checkpoint("not in git_program_lines.txt, at line " & $number & ": " & entry)
        fail()
    for entry in known:
      if entry notin seen:
        checkpoint("no longer in the sources: " & entry)
        fail()
    check seen.len >= 100

removeDir(scratch)
