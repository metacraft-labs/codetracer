## common/git_version_queue.nim — git's version for callers that do not wait
## (`git_args.needsGitVersion`): asked once, however many calls start before the
## answer is there.

import ./git_args

var waiting: seq[proc(problem: string)]

proc afterGitVersion*(ask: proc(done: proc(answer: GitAnswer; problem: string));
                      go: proc(problem: string)) =
  ## `go` when the version is known. `problem` is why git could not be asked, or
  ## empty.
  waiting.add go
  if waiting.len > 1: return
  ask(proc(answer: GitAnswer; problem: string) =
    rememberGitVersion(answer)
    let all = waiting
    waiting = @[]
    let why = if not needsGitVersion(gckRead, []): ""
              elif problem.len > 0: problem
              else: "git did not say which version it is"
    for one in all: one(why))
