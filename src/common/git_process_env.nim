## common/git_process_env.nim — git started with `std/osproc`: the environment of
## `git_args.gitCallEnv` in this process's own, and the questions before a call.

import std/[os, osproc, streams, strtabs, strutils]
import ./[ct_home, git_args, git_own_settings, private_dir, tool_lookup]

proc gitProcessEnv*(kind: GitCallKind; args: openArray[string]): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for name, value in envPairs():
    result[name] = value
  for (name, value) in gitCallEnv(kind, args):
    result[name] = value

template withGitReadEnvironment*(body: untyped) =
  ## `body` calls a library that starts git itself, for reads: the options of a
  ## read, as `GIT_CONFIG_COUNT` in this process's environment
  ## (https://git-scm.com/docs/git-config#Documentation/git-config.txt-GITCONFIGCOUNT),
  ## and put back afterwards. For a program with one thread at that moment.
  var variables = gitCallEnv(gckRead, [])
  block:
    let args = gitVersionLine().args
    var count = 0
    for i in 1 ..< args.len:
      if args[i - 1] != "-c": continue
      let at = args[i].find('=')
      variables.add ("GIT_CONFIG_KEY_" & $count, args[i][0 ..< at])
      variables.add ("GIT_CONFIG_VALUE_" & $count, args[i][at + 1 .. ^1])
      inc count
    variables.add ("GIT_CONFIG_COUNT", $count)
  var before: seq[tuple[name: string; there: bool; value: string]]
  for (name, value) in variables:
    before.add (name, existsEnv(name), getEnv(name))
    putEnv(name, value)
  try:
    body
  finally:
    for (name, there, value) in before:
      if there: putEnv(name, value) else: delEnv(name)

proc askNativeGit*(repository: string; question: GitCommandLine): GitAnswer =
  ## One question of `gitCommandLineOf`, asked in `repository`. A code below 0,
  ## with the reason: git could not be started.
  try:
    let child = startProcess(resolvedTool("git"), workingDir = repository,
                             args = question.args,
                             env = gitProcessEnv(gckRead, []),
                             options = {})
    result.output = child.outputStream.readAll()
    discard child.errorStream.readAll()
    result.code = child.waitForExit()
    child.close()
  except CatchableError as err:
    result = (code: -1, output: err.msg)

proc nativeGitLine*(repository: string; args: openArray[string]): GitCommandLine =
  ## The command line of a read in `repository`, its questions asked.
  gitCommandLineOf(gckRead, args, question, askNativeGit(repository, question))

proc ownGitDirectories*(): string =
  ## Where the directories of `git_own_settings` are made: with CodeTracer's
  ## data, not in the common temporary folder.
  result = ctCacheDir() / "git"
  createDir(result)

proc makeOwnDirectory*(own: var OwnSettings; directory: string) =
  ## Write `files` into `directory`, which is empty and private.
  for path in own.settingPaths:
    # Also when there is no such file, which git would pass over as well. A
    # pipe or a device is none, and git would wait on it.
    if not fileExists(expandTilde(path)): own.withoutPath(path)
  for file in own.files:
    let target = directory / file.path
    createDir(target.parentDir)
    if file.source.len == 0: writeFile(target, file.content)
    elif fileExists(file.source): copyFile(file.source, target)

type
  NativeGitRun* = object
    problem*: string
      ## Why git was not run, or could not be started (`missing`).
    missing*: bool
    code*: int
    output*, errors*: string

proc runLine(repository: string; line: GitCommandLine; kind: GitCallKind;
             args, options: openArray[string]): NativeGitRun =
  try:
    let env = gitProcessEnv(kind, args)
    for (name, value) in line.env: env[name] = value
    let child = startProcess(resolvedTool("git"), workingDir = repository,
                             args = @options & line.args, env = env, options = {})
    # READ BEFORE WAITING. A child that writes more than a pipe holds (64 KiB
    # on Linux) blocks until someone reads, so `waitForExit` first never
    # returns. stdout is drained to EOF first (git's stderr is a few lines),
    # then stderr, then the exit code.
    result.output = child.outputStream.readAll()
    result.errors = child.errorStream.readAll()
    result.code = child.waitForExit()
    child.close()
  except CatchableError as err:
    result = NativeGitRun(problem: err.msg, missing: true)

proc runNativeGit*(kind: GitCallKind; repository: string;
                   args: openArray[string];
                   options: openArray[string] = []): NativeGitRun =
  ## `args` in `repository`, to its end, with every question it needs before.
  ## `options` are global options of git to start the command with.
  var asked: GitAnswer
  let version = if needsGitVersion(kind, args): gitVersionLine() else: refusedLine("")
  if version.ok:
    asked = askNativeGit(repository, version)
    if asked.code < 0: return NativeGitRun(problem: asked.output, missing: true)
    rememberGitVersion(asked)
  if not comparesFiles(kind, args) or gitRefusal().len > 0:
    let line = gitCommandLineOf(kind, args, question,
      (asked = askNativeGit(repository, question); asked))
    if asked.code < 0: return NativeGitRun(problem: asked.output, missing: true)
    if not line.ok: return NativeGitRun(problem: line.problem)
    return runLine(repository, line, kind, args, options)
  var own = ownSettings(args)
  while own.next.more:
    asked = askNativeGit(repository, own.next.line)
    if asked.code < 0: return NativeGitRun(problem: asked.output, missing: true)
    own.told(asked)
  if own.problem.len > 0: return NativeGitRun(problem: own.problem)
  var directory = ""
  try:
    directory = createPrivateDir("read-", ownGitDirectories())
    makeOwnDirectory(own, directory)
    result = runLine(repository, ownCommandLine(own, directory), kind, args, options)
  except CatchableError as err:
    result = NativeGitRun(problem: err.msg)
  finally:
    if directory.len > 0:
      try: removeDir(directory)
      except CatchableError: discard
