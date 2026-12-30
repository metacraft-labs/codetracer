import std / [ os, osproc, streams, strutils ]
import results
import ../../common/[git_args, git_process_env, tool_lookup]

proc getGitTopLevel*(dir: string): Result[string, string] =
  try:
    let gitExe = findTool("git")
    let line = nativeGitLine(dir, ["rev-parse", "--show-toplevel"])
    if not line.ok: return err(line.problem)
    let cmd = startProcess(
      gitExe,
      args = line.args,
      workingDir = dir,
      env = gitProcessEnv(gckRead, ["rev-parse"]),
      options = {poStdErrToStdOut}
    )
    let output = cmd.outputStream.readAll().strip()
    let exitCode = waitForExit(cmd)
    if exitCode == 0 and output.len > 0:
      return ok(output)
  except:
    return err(getCurrentExceptionMsg())
