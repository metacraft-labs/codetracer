## running_pids.nim — which processes run a given executable, for the suites
## that count a plugin package's processes.

import std/os

when defined(linux):
  import std/strutils
else:
  import std/[osproc, strutils]

proc pidsRunning*(executable: string): seq[int] =
  ## The live processes whose argv[0] ends in `executable`. A process that
  ## only names it in an argument is not one: `pgrep -f` counts those too, and
  ## where `sh` does not exec its last command that includes the shell that
  ## runs the `pgrep`.
  when defined(linux):
    for kind, path in walkDir("/proc"):
      let name = path.extractFilename
      if kind != pcDir or not name.allCharsInSet(Digits): continue
      try:
        if readFile(path / "cmdline").split('\0')[0].endsWith(executable):
          result.add parseInt(name)
      except IOError, OSError:
        discard # It ended between the walk and the read.
  else:
    # `args` is the command line joined with spaces, so a path is compared
    # with its beginning; none of the callers' paths has a space.
    let listing = execProcess("ps", args = ["-axo", "pid=,args="],
                              options = {poUsePath, poStdErrToStdOut})
    for line in listing.splitLines:
      let fields = line.splitWhitespace(maxsplit = 2)
      if fields.len >= 2 and fields[1].endsWith(executable):
        result.add parseInt(fields[0])
