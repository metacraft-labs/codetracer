## owned_processes.nim — find and signal only the processes this program
## started.
##
## ## The rule
##
## A test, a tool or the launcher ends a process only when it is its own: a
## child whose PID it holds because it started it, or a descendant of such a
## child, found by PARENT PID. Never a process chosen by its name or command
## line. `killall replay-server`, `pkill -f "<pattern>"` and their kind reach
## every matching process of the same user — on a shared host that is other
## CodeTracer instances, other sessions' editors and agents, and any process
## whose command line happens to quote the pattern.
##
## So this module offers parent-PID walks and a signal that re-checks, at the
## moment it is sent, that the PID still names the process that was found
## (`signalOwned`).
## It offers nothing that selects by name: `processName` exists to tell which
## of the launcher's OWN children is which, not to find processes.
##
## ## Where the answers come from
##
## * Linux: `/proc/<pid>/stat` (parent PID, start time) and
##   `/proc/<pid>/comm` (the kernel's name for the process).
## * Other POSIX systems (macOS): `pgrep -P <pid>`, which selects by parent PID
##   only, and `ps -o comm= -o lstart=`.
## * Windows: nothing — the walks return no processes and nothing is
##   signalled. No caller of this module runs there.
##
## ## PID reuse
##
## A PID is reused once its process has ended and been reaped. A walk records
## each process's start time with its PID (`OwnedProcess`), and `signalOwned`
## compares it again just before signalling, so a process that ended in
## between and whose PID went to an unrelated program is skipped rather than
## signalled. The window that remains — reuse between that comparison and the
## `kill(2)` itself — is the one every PID-based signal has.

import std/strutils

when defined(linux):
  import std/[os, posix]
elif defined(posix):
  import std/[os, osproc, posix]

type
  OwnedProcess* = object
    ## A process found by walking down from one this program started: its
    ## PID and its start time as they were when it was found.
    pid*: int
    startTime*: string
      ## Linux: field 22 of `/proc/<pid>/stat` (clock ticks after boot);
      ## elsewhere: `ps -o lstart=`. Empty when it could not be read, and then
      ## `signalOwned` cannot tell a reused PID from the original and refuses.

proc isPidName(name: string): bool =
  name.len > 0 and name.allCharsInSet(Digits)

when defined(linux):
  proc statFields(pid: int): seq[string] =
    ## The fields of `/proc/<pid>/stat` AFTER the parenthesised name: index 0
    ## is the state (field 3), 1 the parent PID (field 4), 19 the start time
    ## (field 22). The name may hold spaces and parentheses, so it is skipped
    ## by the LAST `)`. Empty when the process is gone.
    let stat = try: readFile("/proc" / $pid / "stat") except IOError, OSError: ""
    let close = stat.rfind(')')
    if close < 0:
      return @[]
    stat[close + 1 .. ^1].splitWhitespace()

elif defined(posix):
  proc psField(pid: int; field: string): string =
    ## One `ps` column for `pid`, or "" when the process is gone.
    let (output, code) = execCmdEx("ps -o " & field & "= -p " & $pid)
    if code != 0:
      return ""
    output.strip

proc processStartTime*(pid: int): string =
  ## When `pid` started, in a form only ever compared with itself; "" when
  ## there is no such process (or no way to ask). A zombie has exited and
  ## only waits to be reaped, so it has none either: there is nothing left of
  ## it to signal. Linux reads the same field 22 that
  ## `scripts/lib/owned-processes.sh` does.
  when defined(linux):
    let fields = statFields(pid)
    if fields.len > 19 and fields[0] notin ["Z", "X"]: fields[19] else: ""
  elif defined(posix):
    if psField(pid, "stat").startsWith("Z"): "" else: psField(pid, "lstart")
  else:
    ""

proc processName*(pid: int): string =
  ## The kernel's name for `pid` — the file it executes, at most 15 bytes on
  ## Linux — or "" when there is no such process. For telling apart the
  ## children of a process this program started; never for finding processes.
  when defined(linux):
    try: readFile("/proc" / $pid / "comm").strip(leading = false)
    except IOError, OSError: ""
  elif defined(posix):
    psField(pid, "comm").lastPathPart
  else:
    ""

proc childPids*(pid: int): seq[int] =
  ## The live processes whose parent is `pid`, in no particular order.
  if pid <= 0:
    return @[]
  when defined(linux):
    for kind, path in walkDir("/proc"):
      if kind != pcDir:
        continue
      let name = path.extractFilename
      if not name.isPidName:
        continue
      let fields = statFields(parseInt(name))
      # A zombie has exited; it holds a PID but runs nothing to signal.
      if fields.len > 1 and fields[1] == $pid and fields[0] != "Z":
        result.add parseInt(name)
  elif defined(posix):
    let (output, code) = execCmdEx("pgrep -P " & $pid)
    # pgrep exits 1 when nothing matched; anything else is not an answer.
    if code != 0:
      return @[]
    for line in output.splitLines:
      if line.strip.isPidName:
        result.add parseInt(line.strip)
  else:
    discard

proc ownedProcess*(pid: int): OwnedProcess =
  ## `pid` with its start time read now. For a PID this program holds
  ## because it started the process.
  OwnedProcess(pid: pid, startTime: processStartTime(pid))

proc descendants*(pid: int): seq[OwnedProcess] =
  ## Every live process below `pid` — children, their children, and so on —
  ## parents before their children. `pid` itself is not included. A process
  ## that left the tree before the walk reached it (its parent exited and it
  ## was re-parented) is not found: walk while the tree is intact.
  var frontier = @[pid]
  var seen = @[pid]
  while frontier.len > 0:
    let parent = frontier.pop()
    for child in childPids(parent):
      if child in seen:
        continue
      seen.add child
      result.add ownedProcess(child)
      frontier.add child

proc isRunning*(p: OwnedProcess): bool =
  ## Whether the process that was found is still the one running at `p.pid`.
  p.pid > 0 and p.startTime.len > 0 and processStartTime(p.pid) == p.startTime

proc signalOwned*(p: OwnedProcess; sig: cint): bool =
  ## Send `sig` to `p` if it is still the process that was found. Refuses
  ## PID 1 and this process itself. True when the signal was delivered.
  when defined(posix):
    if p.pid <= 1 or p.pid == getCurrentProcessId():
      return false
    if not p.isRunning:
      return false
    posix.kill(Pid(p.pid), sig) == 0
  else:
    false

proc signalPid*(pid: int; sig: cint): bool =
  ## Send `sig` to `pid`, a process this program started and holds the PID
  ## of. Refuses PID 1, non-positive PIDs (which `kill(2)` reads as process
  ## GROUPS, this one's included) and this process itself. True when the
  ## signal was delivered.
  when defined(posix):
    if pid <= 1 or pid == getCurrentProcessId():
      return false
    posix.kill(Pid(pid), sig) == 0
  else:
    false
