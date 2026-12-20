## config_file_write.nim — THE one place CodeTracer writes a file the user
## may manage: the configuration files under the config root
## (`ct_home.ctConfigDir`: `.config.yaml`, `keybindings.json`, the desktop's
## layouts, settings keys, `remote.config`, `license.dat`) and the
## preference documents under the native state root (`tui-layout.json`,
## `gpui-layout.json`, `word-wrap`, `keymap`, `icons`, the column widths, …).
##
## A user may manage any of these files however they like: a symlink into
## a dotfiles checkout made by GNU Stow, a chain of symlinks, a relative
## link, a hardlink shared with another name, a file on another filesystem.
## Every write here keeps that structure as it is and changes only the
## CONTENT of the file the path ultimately names:
##
##   * the symlink chain is followed to its end (each relative target is
##     resolved against the real directory of the link that holds it, as the
##     kernel does), and the write lands in that final file;
##   * an existing file is rewritten IN PLACE — the same inode — so a
##     symlink stays a symlink, a hardlink keeps its link count, and the
##     file keeps its owner. Nothing is ever renamed over it or deleted and
##     recreated, which is what used to turn a stowed file into a private
##     regular copy;
##   * these files are the user's private settings (they can hold API keys
##     and tokens), so a new one is created 0600, and an existing one whose
##     mode lets its group or others in is tightened to the owner's bits
##     (0600 for an ordinary file) whenever it is read or written through
##     this module (`tightenConfigFileMode`, SEC-895). A file whose mode
##     cannot be changed (one in a read-only store) is left as it is;
##   * crash safety comes from a JOURNAL beside the destination, not from a
##     rename: the new content is written to `.<name>.ct-journal.tmp`,
##     fsynced, renamed to `.<name>.ct-journal` (a rename of our own file,
##     never of the user's), and only then is the destination truncated and
##     rewritten and fsynced; the journal is removed last. A journal that
##     exists is therefore always complete, and the next read or write
##     through this module finishes the interrupted copy before anything else
##     (`recoverJournal`). If the destination's directory refuses new files
##     (a read-only dotfiles directory holding a writable file), the write
##     still happens in place, without the journal, and the result says so;
##     any OTHER failure to journal fails the write with the file unchanged;
##   * a dangling symlink is written through only when the directory that
##     would hold its target exists: the link then names a file the user
##     has not created yet (Stow and `ln -s` both allow that) and the write
##     creates it. When that directory is missing, the link points into a
##     tree that is not there (an unmounted volume, a dotfiles checkout not
##     cloned, an unset secret mount) and creating it would hide the real
##     one when it comes back, so the write is refused and nothing changes;
##   * missing parent directories of the path ITSELF are created (the first
##     run, before `~/.config/codetracer` exists);
##   * a concurrent edit is detected: a caller that read the file through
##     `readConfigFile` passes the returned stamp back to `writeConfigFile`,
##     which compares it with the file's CURRENT content and refuses with
##     `cwoConflict` when they differ. Content, not mtime: an editor that
##     saves twice within the filesystem's timestamp granularity, or a tool
##     that restores the mtime (`touch -r`, `rsync -t`, `git checkout` of
##     the same tree), leaves mtime and size unchanged while the text moved.
##
## Callers never call `writeFile`, `moveFile`, `copyFile` or `removeFile`
## (or Node's `fs` writers) on these files themselves;
## `ci/lint/config-write-boundary.sh` refuses a tree that does.
##
## Compiles for the C backend (terminal, GPUI, zgui, `ct`) and for
## JavaScript run by Node (the desktop's main process and its renderer,
## which has `require('fs')`).

when defined(js):
  import std/jsffi
  import ./node_os
else:
  import std/os
  when defined(posix):
    import std/posix

type
  ConfigStamp* = object
    ## What a reader saw. `known` false is "the caller did not read first":
    ## then no conflict check is made.
    known*: bool
    exists*: bool
    text*: string

  ConfigRead* = object
    ok*: bool
      ## False only when the file exists and could not be read.
    exists*: bool
    text*: string
    stamp*: ConfigStamp
    destination*: string
      ## The file the path ultimately names.
    message*: string

  ConfigWriteOutcome* = enum
    cwoWritten    ## the content is in place
    cwoRemoved    ## a plain file was deleted
    cwoEmptied    ## a linked file was emptied instead of being deleted
    cwoAbsent     ## a removal found nothing to remove
    cwoConflict   ## the file changed since the caller read it; unchanged
    cwoFailed     ## nothing was changed; `message` says why

  ConfigWriteResult* = object
    outcome*: ConfigWriteOutcome
    path*: string
      ## What the caller asked for.
    destination*: string
      ## The file that was (or would have been) written.
    message*: string
      ## "" on a clean success; a note (e.g. "written without a journal")
      ## on a degraded one; the reason on a failure or conflict.

  Resolved = object
    destination: string
    viaLink: bool
    problem: string

const
  NoStamp* = ConfigStamp(known: false)
  MaxLinkHops* = 40
    ## The kernel's own limit (`ELOOP` past 40 on Linux).
  JournalSuffix* = ".ct-journal"
  JournalTempSuffix* = ".ct-journal.tmp"

proc ok*(r: ConfigWriteResult): bool =
  r.outcome in {cwoWritten, cwoRemoved, cwoEmptied, cwoAbsent}

proc failureText*(r: ConfigWriteResult): string =
  ## "" when the operation succeeded, else the one-line reason — the shape
  ## the old `writeStaged` returned, for callers that report a string.
  if r.ok: "" else: r.message

# ---------------------------------------------------------------------------
# Backend primitives. Each answers "" (or a value) and never raises.
# ---------------------------------------------------------------------------

when defined(js):
  proc jsKind(p: cstring): cstring {.importjs: """
    (function (p) {
      try {
        var st = require('fs').lstatSync(p);
        if (st.isSymbolicLink()) { return 'link'; }
        if (st.isDirectory()) { return 'dir'; }
        if (st.isFile()) { return 'file'; }
        return 'other';
      } catch (e) { return ''; }
    })(#)""".}
  proc jsRealpath(p: cstring): cstring {.importjs: """
    (function (p) {
      try { return require('fs').realpathSync(p); } catch (e) { return ''; }
    })(#)""".}
  proc jsNlink(p: cstring): int {.importjs: """
    (function (p) {
      try { return require('fs').statSync(p).nlink; } catch (e) { return 0; }
    })(#)""".}
  proc jsWritable(p: cstring): bool {.importjs: """
    (function (p) {
      var fs = require('fs');
      try { fs.accessSync(p, fs.constants.W_OK); return true; }
      catch (e) { return false; }
    })(#)""".}
  proc jsWriteDurable(p: cstring; data: JsObject): cstring {.importjs: """
    (function (p, data) {
      var fs = require('fs'), fd = -1;
      try {
        fd = fs.openSync(p, 'w', 0o600);
        var off = 0;
        while (off < data.length) { off += fs.writeSync(fd, data, off); }
        fs.fsyncSync(fd);
        fs.closeSync(fd); fd = -1;
        return '';
      } catch (e) {
        if (fd >= 0) { try { fs.closeSync(fd); } catch (_) {} }
        return String(e.message || e);
      }
    })(#, #)""".}
  proc jsFsyncDir(p: cstring) {.importjs: """
    (function (p) {
      var fs = require('fs');
      try { var fd = fs.openSync(p, 'r'); try { fs.fsyncSync(fd); }
            finally { fs.closeSync(fd); } } catch (e) {}
    })(#)""".}
  proc jsRename(a, b: cstring): cstring {.importjs: """
    (function (a, b) {
      try { require('fs').renameSync(a, b); return ''; }
      catch (e) { return String(e.message || e); }
    })(#, #)""".}
  proc jsUnlink(p: cstring): cstring {.importjs: """
    (function (p) {
      try { require('fs').unlinkSync(p); return ''; }
      catch (e) { return e.code === 'ENOENT' ? '' : String(e.message || e); }
    })(#)""".}
  proc jsCwd(): cstring {.importjs: "process.cwd()".}

  proc entryKind(p: string): string = $jsKind(p.cstring)
  proc readLinkText(p: string): string =
    try: expandSymlink(p) except CatchableError: ""
  proc realDir(p: string): string = $jsRealpath(p.cstring)
  proc linkCount(p: string): int = jsNlink(p.cstring)
  proc writable(p: string): bool = jsWritable(p.cstring)
  proc writeDurable(p, text: string): string =
    $jsWriteDurable(p.cstring, bytesOf(text))
  proc fsyncDir(p: string) = jsFsyncDir(p.cstring)
  proc renameOwn(a, b: string): string = $jsRename(a.cstring, b.cstring)
  proc unlinkPath(p: string): string = $jsUnlink(p.cstring)
  proc makeDirs(p: string): string =
    try: createDir(p); "" except CatchableError as e: e.msg
  proc readAll(p: string): tuple[ok: bool, text, error: string] =
    try: (true, readFileBytes(p), "")
    except CatchableError as e: (false, "", e.msg)
  proc absolute(p: string): string =
    if p.isAbsolute: p else: $jsCwd() / p
else:
  proc entryKind(p: string): string =
    when defined(posix):
      var st: Stat
      if lstat(p.cstring, st) != 0: return ""
      if S_ISLNK(st.st_mode): "link"
      elif S_ISDIR(st.st_mode): "dir"
      elif S_ISREG(st.st_mode): "file"
      else: "other"
    else:
      if symlinkExists(p): "link"
      elif dirExists(p): "dir"
      elif fileExists(p): "file"
      else: ""
  proc readLinkText(p: string): string =
    try: expandSymlink(p) except CatchableError: ""
  proc realDir(p: string): string =
    when defined(posix):
      var buf = newString(4096)
      let r = posix.realpath(p.cstring, buf.cstring)
      if r.isNil: return ""
      $r
    else:
      if dirExists(p): expandFilename(p) else: ""
  proc linkCount(p: string): int =
    when defined(posix):
      var st: Stat
      if stat(p.cstring, st) != 0: 0 else: int(st.st_nlink)
    else:
      if fileExists(p): 1 else: 0
  proc writable(p: string): bool =
    when defined(posix):
      access(p.cstring, W_OK) == 0
    else:
      true
  proc writeDurable(p, text: string): string =
    ## Open (create or truncate — the same inode when it exists), write
    ## everything, fsync, close.
    when defined(posix):
      let fd = posix.open(p.cstring, O_WRONLY or O_CREAT or O_TRUNC or O_CLOEXEC,
                          Mode(0o600))
      if fd < 0: return $strerror(errno)
      var off = 0
      while off < text.len:
        let n = posix.write(fd, unsafeAddr text[off], text.len - off)
        if n < 0:
          if errno == EINTR: continue
          let e = $strerror(errno)
          discard posix.close(fd)
          return e
        off += n
      if fsync(fd) != 0:
        let e = $strerror(errno)
        discard posix.close(fd)
        return e
      if posix.close(fd) != 0: return $strerror(errno)
      ""
    else:
      try:
        var f: File
        if not open(f, p, fmWrite): return "cannot open for writing"
        try:
          f.write(text)
          f.flushFile()
        finally:
          f.close()
        ""
      except CatchableError as e: e.msg
  proc fsyncDir(p: string) =
    when defined(posix):
      let fd = posix.open(p.cstring, O_RDONLY or O_CLOEXEC)
      if fd >= 0:
        discard fsync(fd)
        discard posix.close(fd)
  proc renameOwn(a, b: string): string =
    try: moveFile(a, b); "" except CatchableError as e: e.msg
  proc unlinkPath(p: string): string =
    try: removeFile(p); "" except CatchableError as e: e.msg
  proc makeDirs(p: string): string =
    try: createDir(p); "" except CatchableError as e: e.msg
  proc readAll(p: string): tuple[ok: bool, text, error: string] =
    try: (true, readFile(p), "")
    except CatchableError as e: (false, "", e.msg)
  proc absolute(p: string): string = absolutePath(p)

when defined(js):
  proc jsTighten(p: cstring): bool {.importjs: """
    (function (p) {
      var fs = require('fs');
      try {
        var st = fs.statSync(p);
        if (!st.isFile() || (st.mode & 0o077) === 0) { return false; }
        fs.chmodSync(p, st.mode & 0o700);
        return true;
      } catch (e) { return false; }
    })(#)""".}

proc tightenConfigFileMode*(path: string): bool =
  ## Removes the group and other permission bits of the file `path`
  ## ultimately names (0644 becomes 0600), returning whether it changed
  ## anything. Settings files are private (SEC-895). A file that is already
  ## private, is not a regular file, or whose mode cannot be changed (a
  ## read-only store) is left as it is.
  when defined(js):
    jsTighten(path.cstring)
  elif defined(posix):
    var st: Stat
    if stat(path.cstring, st) != 0 or not S_ISREG(st.st_mode):
      return false
    let mode = int(st.st_mode) and 0o7777
    if (mode and 0o077) == 0:
      return false
    chmod(path.cstring, Mode(mode and 0o700)) == 0
  else:
    false

# ---------------------------------------------------------------------------
# Resolution
# ---------------------------------------------------------------------------

proc anchored(p: string): string =
  ## `p` with its directory replaced by that directory's real path, when the
  ## directory exists — so a later `..` in a relative link target climbs the
  ## REAL tree, as the kernel's resolution does, not the spelled one.
  let dir = p.parentDir
  let real = realDir(dir)
  if real.len > 0: real / p.extractFilename else: p

proc resolveConfigDestination*(path: string): tuple[destination: string,
                                                    viaLink: bool,
                                                    problem: string] =
  ## The file `path` ultimately names: every symlink in the chain followed,
  ## relative targets resolved against the real directory of the link that
  ## holds them. `problem` is non-empty for a loop, an unreadable link, or a
  ## destination that is not a regular file.
  var p = anchored(absolute(path))
  var viaLink = false
  for hop in 0 .. MaxLinkHops:
    let kind = entryKind(p)
    case kind
    of "link":
      if hop == MaxLinkHops:
        return (p, true, path & ": more than " & $MaxLinkHops &
                         " symlinks in the chain (a loop?)")
      let target = readLinkText(p)
      if target.len == 0:
        return (p, true, path & ": cannot read the symlink " & p)
      viaLink = true
      let next = if target.isAbsolute: target else: p.parentDir / target
      p = anchored(next)
    of "", "file":
      return (p, viaLink, "")
    of "dir":
      return (p, viaLink, path & ": " & p & " is a directory")
    else:
      return (p, viaLink, path & ": " & p & " is not a regular file")
  (p, viaLink, path & ": symlink chain too long")

proc journalPath*(destination: string): string =
  destination.parentDir / ("." & destination.extractFilename & JournalSuffix)

proc journalTempPath*(destination: string): string =
  destination.parentDir / ("." & destination.extractFilename & JournalTempSuffix)

proc recoverJournal(destination: string): string =
  ## Finish a write a crash interrupted: a journal that exists is complete
  ## (it is renamed into place only after its fsync), so its content is what
  ## the destination was being given. "" on success or nothing to do.
  let journal = journalPath(destination)
  if entryKind(journal) != "file":
    discard unlinkPath(journalTempPath(destination))  # an unfinished temp
    return ""
  let read = readAll(journal)
  if not read.ok:
    return "cannot read the interrupted write's journal " & journal & ": " &
           read.error
  let err = writeDurable(destination, read.text)
  if err.len > 0:
    return "cannot finish the interrupted write from " & journal & ": " & err
  discard unlinkPath(journal)
  fsyncDir(destination.parentDir)
  ""

# ---------------------------------------------------------------------------
# Public operations
# ---------------------------------------------------------------------------

proc readConfigFile*(path: string): ConfigRead =
  ## The file's text and the stamp a later `writeConfigFile` checks. A
  ## missing file is `ok` with `exists` false.
  let r = resolveConfigDestination(path)
  result.destination = r.destination
  if r.problem.len > 0:
    result.message = r.problem
    return
  let recovered = recoverJournal(r.destination)
  if recovered.len > 0:
    result.message = recovered
  if entryKind(r.destination) != "file":
    result.ok = true
    result.stamp = ConfigStamp(known: true, exists: false)
    return
  discard tightenConfigFileMode(r.destination)
  let read = readAll(r.destination)
  if not read.ok:
    result.message = path & ": " & read.error
    return
  result.ok = true
  result.exists = true
  result.text = read.text
  result.stamp = ConfigStamp(known: true, exists: true, text: read.text)

proc stampOf*(text: string): ConfigStamp =
  ## The stamp of a file known to hold `text` (a caller that keeps its own
  ## copy of what it last read or wrote).
  ConfigStamp(known: true, exists: true, text: text)

proc absentStamp*(): ConfigStamp =
  ## The stamp of a file known NOT to exist: a write then refuses if
  ## someone created it meanwhile.
  ConfigStamp(known: true, exists: false)

proc failed(path, destination, message: string): ConfigWriteResult =
  ConfigWriteResult(outcome: cwoFailed, path: path, destination: destination,
                    message: message)

proc writeConfigFile*(path, text: string;
                      expected = NoStamp): ConfigWriteResult =
  ## Make the file `path` ultimately names hold `text`, keeping every link,
  ## the inode, the mode and the owner. See the module header for the rules.
  result.path = path
  let r = resolveConfigDestination(path)
  result.destination = r.destination
  if r.problem.len > 0:
    return failed(path, r.destination, r.problem)
  let dest = r.destination
  let dir = dest.parentDir

  if entryKind(dir) == "":
    if r.viaLink:
      return failed(path, dest, path & " is a symlink to " & dest &
        ", whose directory does not exist; not creating it (is the " &
        "linked tree mounted or checked out?)")
    let made = makeDirs(dir)
    if made.len > 0:
      return failed(path, dest, "cannot create " & dir & ": " & made)

  let recovered = recoverJournal(dest)
  if recovered.len > 0:
    return failed(path, dest, recovered)

  let exists = entryKind(dest) == "file"
  if expected.known:
    var current = ConfigStamp(known: true, exists: exists)
    if exists:
      let read = readAll(dest)
      if not read.ok:
        return failed(path, dest, path & ": " & read.error)
      current.text = read.text
    if current.exists != expected.exists or current.text != expected.text:
      return ConfigWriteResult(outcome: cwoConflict, path: path,
        destination: dest,
        message: path & " changed on disk since it was read; not overwriting")

  if not exists:
    # A new file: nothing to preserve, so the plain staged create is the
    # crash-safe one (the destination appears whole or not at all).
    let temp = journalTempPath(dest)
    let err = writeDurable(temp, text)
    if err.len > 0:
      discard unlinkPath(temp)
      return failed(path, dest, "cannot write " & dest & ": " & err)
    let moved = renameOwn(temp, dest)
    if moved.len > 0:
      discard unlinkPath(temp)
      return failed(path, dest, "cannot create " & dest & ": " & moved)
    fsyncDir(dir)
    result.outcome = cwoWritten
    return

  discard tightenConfigFileMode(dest)
  if not writable(dest):
    return failed(path, dest, dest & " is read-only" &
      (if r.viaLink: " (" & path & " links to it)" else: "") &
      "; not replacing it")

  # 1. The journal: complete before the destination is touched. Without
  #    one only when the directory itself refuses new files (a read-only
  #    dotfiles directory holding a writable file); any other failure to
  #    journal fails the write and leaves the old content as it was.
  let temp = journalTempPath(dest)
  let journal = journalPath(dest)
  let journaled = writable(dir)
  if journaled:
    var err = writeDurable(temp, text)
    if err.len == 0:
      err = renameOwn(temp, journal)
    if err.len > 0:
      if entryKind(temp) == "file":
        discard unlinkPath(temp)
      return failed(path, dest, "cannot journal the write of " & dest &
        " at " & temp & ": " & err & "; the file is unchanged")
    fsyncDir(dir)
  # 2. The destination, in place.
  let err = writeDurable(dest, text)
  if err.len > 0:
    if journaled:
      # The old content may be gone; the journal still holds the new one
      # and the next access completes it. Report the failure regardless.
      return failed(path, dest, "cannot write " & dest & ": " & err &
        " (the new content is kept in " & journal & ")")
    return failed(path, dest, "cannot write " & dest & ": " & err)
  # 3. The journal is no longer needed.
  if journaled:
    discard unlinkPath(journal)
    fsyncDir(dir)
  result.outcome = cwoWritten
  if not journaled:
    result.message = dest & " written in place without a journal (its " &
      "directory is not writable)"

proc isLinked*(path: string): bool =
  ## Whether `path` is a symlink, or a file with more than one hardlink —
  ## a file someone else's structure points at.
  if entryKind(absolute(path)) == "link":
    return true
  let r = resolveConfigDestination(path)
  r.problem.len == 0 and linkCount(r.destination) > 1

proc removeConfigFile*(path: string): ConfigWriteResult =
  ## "Reset to nothing". A plain file is deleted. A linked one (symlink or
  ## hardlink) is EMPTIED instead: deleting it would break the user's
  ## structure — a stowed link would vanish and the next write would make a
  ## private copy — so the link stays and its content goes. Readers treat an
  ## empty configuration file exactly like a missing one.
  result.path = path
  let abs = absolute(path)
  if entryKind(abs) == "":
    return ConfigWriteResult(outcome: cwoAbsent, path: path, destination: abs)
  if isLinked(path):
    let r = resolveConfigDestination(path)
    if r.problem.len == 0 and entryKind(r.destination) == "":
      return ConfigWriteResult(outcome: cwoAbsent, path: path,
                               destination: r.destination)
    result = writeConfigFile(path, "")
    if result.outcome == cwoWritten:
      result.outcome = cwoEmptied
    return
  result.destination = abs
  discard unlinkPath(journalPath(abs))
  let err = unlinkPath(abs)
  if err.len > 0:
    return failed(path, abs, "cannot remove " & abs & ": " & err)
  result.outcome = cwoRemoved

proc copyIntoConfigFile*(source, path: string): ConfigWriteResult =
  ## Install `source`'s content (a shipped default) as `path`'s, through the
  ## same rules as `writeConfigFile`.
  let read = readAll(source)
  if not read.ok:
    return failed(path, path, "cannot read " & source & ": " & read.error)
  writeConfigFile(path, read.text)
