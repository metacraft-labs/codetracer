## common/git_process_env.nim — git started with `std/osproc`: the environment of
## `git_args.gitCallEnv` in this process's own, and the questions before a call.

import std/[os, osproc, streams, strtabs]
import ./git_args

proc gitProcessEnv*(kind: GitCallKind; args: openArray[string]): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for name, value in envPairs():
    result[name] = value
  for (name, value) in gitCallEnv(kind, args):
    result[name] = value

proc askNativeGit*(repository: string; question: GitCommandLine): GitAnswer =
  ## One question of `gitCommandLineOf`, asked in `repository`. A code below 0,
  ## with the reason: git could not be started.
  try:
    let child = startProcess("git", workingDir = repository,
                             args = question.args,
                             env = gitProcessEnv(gckRead, []),
                             options = {poUsePath})
    result.output = child.outputStream.readAll()
    discard child.errorStream.readAll()
    result.code = child.waitForExit()
    child.close()
  except CatchableError as err:
    result = (code: -1, output: err.msg)

proc nativeGitLine*(repository: string; args: openArray[string]): GitCommandLine =
  ## The command line of a read in `repository`, its questions asked.
  gitCommandLineOf(gckRead, args, question, askNativeGit(repository, question))
