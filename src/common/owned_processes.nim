## owned_processes.nim — stop only the processes this program started.
##
## A test, a tool or the launcher that has to end processes signals ONLY the
## ones it started: a PID it holds, a process group it created, or the
## descendants of a process it holds. It never picks processes by name or by
## command line (`killall <name>`, `pkill -f <pattern>`). On a shared host a
## name or a pattern also matches every other session's processes of the same
## user (another checkout's `replay-server`, an editor's `node`, an agent whose
## command line happens to quote the pattern), and `pkill -f` can match the
## shell that runs it.
##
## The two safe shapes, and the primitives for each:
##
## * **A process group the caller created.** `startProcess(…, {poDaemon})`
##   puts the child in a group of its own (`POSIX_SPAWN_SETPGROUP`; stock Nim
##   2.2.8 on Linux and macOS), and a terminal emulator does the same for the
##   shell it runs. Every descendant stays in that group unless it leaves on
##   purpose, so one signal to the group reaches them all and nothing else:
##   `signalGroup`, `stopGroup`, `stopRecordedGroup`. They refuse the two
##   groups that are never the caller's to end: `pgid <= 1` (`kill(-1, …)` is
##   EVERY process the caller may signal) and the caller's own group (the
##   caller and whatever started it).
## * **The descendants of a process the caller holds**, for a process started
##   by something the caller started: `descendantsOf`, read from the process
##   table (`/proc` on Linux, `ps` elsewhere), and `stopTree`, which ends a
##   held child and the processes below it while they stay in the caller's
##   own group (where a `timeout` or a Ctrl-C that ends the caller's group
##   still reaches them).
##
## POSIX only. On Windows the module is empty: a Job Object is the equivalent
## there, and no caller needs one yet.

when defined(posix):
  import std/[os, osproc, posix, sets, strutils, tables, times]

  type
    ProcessEntry* = object
      ## One row of the process table.
      pid*: int
      ppid*: int
      pgid*: int
        ## The process group it is in.
      zombie*: bool
        ## It has exited and its parent has not yet waited for it: it holds
        ## its PID and its place in its group, and runs nothing.
      name*: string
        ## The kernel's name for the process: `comm` on Linux (at most 15
        ## bytes), the executable's file name elsewhere. It is the name
        ## `killall` compares, and on Linux it comes from the file that was
        ## executed, not from `argv[0]`.
      started*: int64
        ## When the process started, in clock ticks after boot (Linux; 0
        ## elsewhere). A PID is given to a new process once its process is
        ## gone; with its start time, it names one process.

  const LinuxCommBytes = 15
    ## `TASK_COMM_LEN - 1`: Linux keeps the first 15 bytes of a name.

  const StartTimeField = 19
    ## `starttime`, field 22 of `/proc/<pid>/stat`, counted from `state`
    ## (field 3).

  proc parseProcStat(pid: int; stat: string): (bool, ProcessEntry) =
    ## `/proc/<pid>/stat` is `<pid> (<comm>) <state> <ppid> <pgrp> …`
    ## (proc(5)). The name may hold spaces and parentheses, so it ends at the
    ## LAST `)`.
    let open = stat.find('(')
    let close = stat.rfind(')')
    if open < 0 or close < open:
      return (false, ProcessEntry())
    let fields = stat[close + 1 .. ^1].splitWhitespace()
    if fields.len <= StartTimeField:
      return (false, ProcessEntry())
    try:
      (true, ProcessEntry(pid: pid, ppid: parseInt(fields[1]),
                          pgid: parseInt(fields[2]), zombie: fields[0] == "Z",
                          name: stat[open + 1 ..< close],
                          started: parseBiggestInt(fields[StartTimeField])))
    except ValueError:
      (false, ProcessEntry())

  proc processTable*(): seq[ProcessEntry] =
    ## Every process this user can see, at one moment. A process that ends
    ## while the table is read is simply missing from it.
    when defined(linux):
      for kind, path in walkDir("/proc"):
        if kind != pcDir:
          continue
        let pidText = path.extractFilename
        if pidText.len == 0 or not pidText.allCharsInSet(Digits):
          continue
        var stat = ""
        try:
          stat = readFile(path / "stat")
        except IOError, OSError:
          continue
        let (ok, entry) = parseProcStat(parseInt(pidText), stat)
        if ok:
          result.add entry
    else:
      # POSIX `ps` columns with empty headers. `comm` is last because it may
      # contain spaces (macOS prints the executable's path).
      let (output, code) = execCmdEx(
        "ps -A -o pid= -o ppid= -o pgid= -o stat= -o comm=")
      if code != 0:
        raise newException(OSError, "ps failed: " & output.strip)
      for line in output.splitLines:
        let parts = line.strip.splitWhitespace(maxsplit = 4)
        if parts.len < 5:
          continue
        try:
          result.add ProcessEntry(pid: parseInt(parts[0]),
                                  ppid: parseInt(parts[1]),
                                  pgid: parseInt(parts[2]),
                                  zombie: parts[3].startsWith("Z"),
                                  name: parts[4].extractFilename)
        except ValueError:
          discard

  proc nameMatches*(entryName, wanted: string): bool =
    ## Whether a process table name is `wanted`. Linux keeps only the first
    ## 15 bytes of a name, so a longer `wanted` is compared on those.
    when defined(linux):
      entryName == wanted[0 ..< min(wanted.len, LinuxCommBytes)]
    else:
      entryName == wanted

  proc descendantsOf*(root: int; table: openArray[ProcessEntry]): seq[int] =
    ## The children, grandchildren, … of `root` in `table`, parents before
    ## their children; `root` itself is not included. A process that left
    ## the tree (a daemon re-parented to init) is no longer below `root`.
    var children = initTable[int, seq[int]]()
    for entry in table:
      children.mgetOrPut(entry.ppid, @[]).add entry.pid
    var seen = initHashSet[int]()
    seen.incl root
    var frontier = @[root]
    var next = 0
    while next < frontier.len:
      let parent = frontier[next]
      inc next
      for child in children.getOrDefault(parent):
        # `seen` guards a table read while PIDs were being reused, the only
        # way a snapshot can show a cycle.
        if child notin seen:
          seen.incl child
          result.add child
          frontier.add child

  proc descendantsOf*(root: int): seq[int] =
    ## `descendantsOf` over the process table as it is now.
    descendantsOf(root, processTable())

  proc refusedGroup(pgid: int): bool =
    pgid <= 1 or Pid(pgid) == getpgrp()

  proc leadsOwnGroup*(pid: int): bool =
    ## Whether `pid` leads a process group of its own (its group ID is its
    ## PID), which is what a signal to group `pid` needs in order to reach
    ## it, its descendants, and nothing else. `startProcess(…, {poDaemon})`
    ## is meant to give the child that; asking is how a caller finds out
    ## that its compiler's `osproc` did not.
    pid > 1 and getpgid(Pid(pid)) == Pid(pid)

  proc groupExists*(pgid: int): bool =
    ## Whether a process that has not exited is still in group `pgid`.
    ##
    ## A zombie (exited, not yet waited for) still answers `kill(-pgid, 0)`,
    ## and an orphan's zombie lasts as long as whoever adopted it takes to
    ## wait: forever, in a container whose PID 1 never does. So when the
    ## kernel says the group is there, the process table is asked whether
    ## anything in it still runs. A group of another user's processes
    ## (`EPERM`) exists, and is not the caller's to end.
    if pgid <= 1:
      return false
    if posix.kill(Pid(-pgid), 0) != 0:
      return osLastError() == OSErrorCode(EPERM)
    for entry in processTable():
      if entry.pgid == pgid and not entry.zombie:
        return true
    false

  proc signalGroup*(pgid: int; signal: cint): bool =
    ## Send `signal` to every process of group `pgid`; true when the kernel
    ## took it for at least one of them. Refused, with nothing sent, for
    ## `pgid <= 1` and for the caller's own group.
    if refusedGroup(pgid):
      return false
    posix.kill(Pid(-pgid), signal) == 0

  proc waitGroupGone(pgid: int; timeoutMs: int; reap: proc ()): bool =
    let deadline = epochTime() + timeoutMs.float / 1000
    while true:
      if reap != nil:
        reap()
      if not groupExists(pgid):
        return true
      if epochTime() >= deadline:
        return false
      sleep(20)

  proc stopGroupImpl(pgid: int; graceMs: int; reap: proc ()): bool =
    if refusedGroup(pgid):
      return false
    if not groupExists(pgid):
      return true
    # SIGCONT after SIGTERM, so a stopped member can act on the SIGTERM.
    discard signalGroup(pgid, SIGTERM)
    discard signalGroup(pgid, SIGCONT)
    if waitGroupGone(pgid, graceMs, reap):
      return true
    discard signalGroup(pgid, SIGKILL)
    waitGroupGone(pgid, graceMs, reap)

  proc stopGroup*(pgid: int; graceMs = 3000): bool =
    ## End process group `pgid`: SIGTERM, up to `graceMs` for the group to
    ## empty, then SIGKILL for whatever is left. True when nothing in the
    ## group still runs. Refused (false, nothing sent) for `pgid <= 1` and
    ## the caller's own group.
    stopGroupImpl(pgid, graceMs, nil)

  proc stopGroup*(leader: Process; graceMs = 3000): bool =
    ## `stopGroup` for the group led by `leader`, a child the caller started
    ## in a group of its own (`startProcess(…, {poDaemon})`; check it with
    ## `leadsOwnGroup` when it starts). The wait also reaps `leader`, so no
    ## zombie of it is left behind. Refused (false, nothing sent) while
    ## `leader` runs outside a group of its own: that group is someone
    ## else's, the caller's when `poDaemon` did not take effect.
    let pgid = leader.processID
    if leader.running and not leadsOwnGroup(pgid):
      return false
    result = stopGroupImpl(pgid, graceMs, proc () = discard leader.running)
    if result:
      # Nothing in the group runs, so `leader` has exited: reap it, if the
      # last poll did not.
      discard leader.waitForExit()

  proc isRunning*(pid: int): bool =
    ## Whether process `pid` exists and has not exited (a zombie has).
    if pid <= 0:
      return false
    if posix.kill(Pid(pid), 0) != 0:
      return osLastError() == OSErrorCode(EPERM)
    when defined(linux):
      try:
        let (ok, entry) = parseProcStat(pid, readFile("/proc" / $pid / "stat"))
        return not (ok and entry.zombie)
      except IOError, OSError:
        return false
    else:
      true

  proc stillRunning(entry: ProcessEntry): bool =
    ## Whether the process `entry` was read from still runs. On Linux its PID
    ## must also still name that process (the same start time), not one the
    ## kernel started since.
    when defined(linux):
      try:
        let (ok, now) = parseProcStat(entry.pid,
                                      readFile("/proc" / $entry.pid / "stat"))
        ok and not now.zombie and now.started == entry.started
      except IOError, OSError:
        false
    else:
      isRunning(entry.pid)

  proc stopTree*(root: Process; graceMs = 3000): bool =
    ## End `root`, a child the caller started, and every process below it:
    ## SIGTERM (and SIGCONT) to each, up to `graceMs` for all of them to
    ## exit, then SIGKILL for whatever is left, and the same wait again. True
    ## when none of them still runs. `root` is reaped.
    ##
    ## The processes below `root` are read once, before anything is
    ## signalled and while `root` still runs, so each one was started by
    ## `root` or by a process below it; one that had left the tree by then
    ## (a daemon) is not reached. Each is signalled by its PID, and on Linux
    ## only while that PID still names the process that was read.
    ##
    ## Unlike a group of its own, the tree stays in the caller's process
    ## group, so a `timeout` or a Ctrl-C that ends the caller still ends it.
    var below: seq[ProcessEntry]
    if root.running:
      let table = processTable()
      for pid in descendantsOf(root.processID, table):
        for entry in table:
          if entry.pid == pid:
            below.add entry
            break
    proc signalAll(signal: cint) =
      for entry in below:
        if stillRunning(entry):
          discard posix.kill(Pid(entry.pid), signal)
      if root.running:
        discard posix.kill(Pid(root.processID), signal)
    proc allGone(timeoutMs: int): bool =
      let deadline = epochTime() + timeoutMs.float / 1000
      while true:
        var anyLeft = root.running
        for entry in below:
          if not anyLeft and stillRunning(entry):
            anyLeft = true
        if not anyLeft:
          return true
        if epochTime() >= deadline:
          return false
        sleep(20)
    signalAll(SIGTERM)
    signalAll(SIGCONT)
    result = allGone(graceMs)
    if not result:
      signalAll(SIGKILL)
      result = allGone(graceMs)
    if not root.running:
      discard root.waitForExit()

  proc readPidFile*(path: string): int =
    ## The PID written in `path`, or 0 when the file is missing or holds
    ## anything but one number above 1.
    try:
      result = parseInt(readFile(path).strip)
    except IOError, OSError, ValueError:
      return 0
    if result <= 1:
      result = 0

  proc stopRecordedGroup*(pidFile: string; graceMs = 3000): bool =
    ## End the process group of the process whose PID is recorded in
    ## `pidFile`: the shape for a process the caller started INDIRECTLY, such
    ## as the shell a terminal emulator runs, which writes `$$` into a file
    ## the caller named. A terminal emulator starts that shell as the leader
    ## of a new session, so its group is the shell and whatever it runs in
    ## the foreground. When the process does not lead its own group, only
    ## the process itself is ended (SIGTERM, then SIGKILL), never the group
    ## it belongs to. True when nothing recorded is left running.
    ##
    ## A PID names its process only while that process exists, so call this
    ## while the recorded process is running or has only just ended, as the
    ## caller that named the file knows.
    let pid = readPidFile(pidFile)
    if pid == 0 or not isRunning(pid):
      return true
    if leadsOwnGroup(pid):
      return stopGroup(pid, graceMs)
    discard posix.kill(Pid(pid), SIGTERM)
    discard posix.kill(Pid(pid), SIGCONT)
    let deadline = epochTime() + graceMs.float / 1000
    while isRunning(pid) and epochTime() < deadline:
      sleep(20)
    if isRunning(pid):
      discard posix.kill(Pid(pid), SIGKILL)
      let killDeadline = epochTime() + graceMs.float / 1000
      while isRunning(pid) and epochTime() < killDeadline:
        sleep(20)
    not isRunning(pid)
