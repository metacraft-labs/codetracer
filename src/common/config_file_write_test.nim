## config_file_write_test.nim — the one configuration writer
## (`common/config_file_write`) keeps every structure a user manages a file
## with, over a REAL filesystem.
##
## Cases (each one failed against the writers this module replaced, which
## renamed a staged file over the path or deleted and recreated it; build
## with `-d:ctConfigWriteLegacy` to run the same cases through a copy of the
## old `writeStaged` and watch them fail):
##
##   1. a symlink stays a symlink, and the content lands in its target;
##   2. a chain of three symlinks, each kept, the content at the end;
##   3. a RELATIVE link target, resolved against the link's own directory
##      (including a `..` that climbs out of a symlinked directory);
##   4. a hardlinked file keeps its link count and inode, and both names
##      read the new content;
##   5. a Stow layout: `<home>/.config/codetracer/.config.yaml` →
##      `../../dotfiles/stow/codetracer/.config/codetracer/.config.yaml`
##      (a relative link, as `stow` makes it), plus a stowed DIRECTORY;
##   6. the owner's mode bits are kept and group/other bits are removed
##      (0600 stays 0600; 0640 becomes 0600, through a link too — settings
##      are private, SEC-895);
##   7. a concurrent external edit is detected (`cwoConflict`), even one
##      that restores the mtime and keeps the size — and nothing is written;
##   8. a dangling link whose target directory exists is written through
##      (the target is created, the link kept); one into a missing directory
##      is refused and changes nothing;
##   9. a crash between the journal and the in-place write is completed by
##      the next read (the journal is the new content, whole);
##  10. `removeConfigFile` deletes a plain file but EMPTIES a linked one;
##  11. a read-only destination behind a link fails and leaves the link;
##  12. a symlink loop is reported, not followed forever;
##  13. the journal is load-bearing: when it cannot be written the write
##      fails and the file keeps its old content.
##
## No mocks and no clock: the module never reads the time (its conflict
## check compares content), so nothing here needs a fake one; case 7 sets
## the mtime back explicitly to show the check does not depend on it.
##
## Runs on the C backend (lane `common-units`) and, included by
## `src/frontend/tests/config_file_write_node_test.nim`, on Node (lane
## `main-process`), so both backends' primitives are pinned.

import std/strutils

when not declared(writeConfigFile):
  when defined(js):
    import ../common/config_file_write
  else:
    import ./config_file_write

when defined(js):
  import std/jsffi
  when not declared(readFileBytes):
    import ../common/node_os
  proc jsMkdtemp(): cstring {.importjs:
    "require('fs').mkdtempSync(require('path').join(require('os').tmpdir(), 'ct-cfgw-'))".}
  proc jsSymlink(target, link: cstring) {.importjs: "require('fs').symlinkSync(#, #)".}
  proc jsLink(existing, link: cstring) {.importjs: "require('fs').linkSync(#, #)".}
  proc jsNlink(p: cstring): int {.importjs: "require('fs').statSync(#).nlink".}
  proc jsIno(p: cstring): float {.importjs: "require('fs').statSync(#).ino".}
  proc jsMode(p: cstring): int {.importjs: "(require('fs').statSync(#).mode & 0o777)".}
  proc jsChmod(p: cstring; m: int) {.importjs: "require('fs').chmodSync(#, #)".}
  proc jsIsLink(p: cstring): bool {.importjs:
    "((p) => { try { return require('fs').lstatSync(p).isSymbolicLink(); } catch (e) { return false; } })(#)".}
  proc jsExists(p: cstring): bool {.importjs:
    "((p) => { try { require('fs').lstatSync(p); return true; } catch (e) { return false; } })(#)".}
  proc jsMtimeMs(p: cstring): float {.importjs: "require('fs').statSync(#).mtimeMs".}
  proc jsSetMtime(p: cstring; ms: float) {.importjs:
    "((p, ms) => require('fs').utimesSync(p, ms / 1000, ms / 1000))(#, #)".}
  proc jsRmTree(p: cstring) {.importjs:
    "require('fs').rmSync(#, {recursive: true, force: true})".}
  proc jsMkdir(p: cstring) {.importjs: "require('fs').mkdirSync(#, {recursive: true})".}
  proc jsIsRoot(): bool {.importjs: "(process.getuid && process.getuid() === 0)".}

  proc mkTemp(): string = $jsMkdtemp()
  proc mkSymlink(target, link: string) = jsSymlink(target.cstring, link.cstring)
  proc mkHardlink(existing, link: string) = jsLink(existing.cstring, link.cstring)
  proc nlinkOf(p: string): int = jsNlink(p.cstring)
  proc inodeOf(p: string): string = $jsIno(p.cstring)
  proc modeOf(p: string): int = jsMode(p.cstring)
  proc setMode(p: string; m: int) = jsChmod(p.cstring, m)
  proc isSymlink(p: string): bool = jsIsLink(p.cstring)
  proc anyExists(p: string): bool = jsExists(p.cstring)
  proc plainWrite(p, text: string) = writeFileBytes(p, text)
  proc plainRead(p: string): string = readFileBytes(p)
  proc mtimeOf(p: string): float = jsMtimeMs(p.cstring)
  proc setMtime(p: string; t: float) = jsSetMtime(p.cstring, t)
  proc rmTree(p: string) = jsRmTree(p.cstring)
  proc mkDirs(p: string) = jsMkdir(p.cstring)
  proc runningAsRoot(): bool = jsIsRoot()
else:
  import std/[os, posix]
  proc mkTemp(): string =
    var tmpl = getTempDir() / "ct-cfgw-XXXXXX"
    let r = mkdtemp(tmpl.cstring)
    doAssert not r.isNil, "mkdtemp failed"
    $cast[cstring](r)
  proc mkSymlink(target, link: string) = createSymlink(target, link)
  proc mkHardlink(existing, link: string) = createHardlink(existing, link)
  proc nlinkOf(p: string): int =
    var st: Stat
    doAssert stat(p.cstring, st) == 0
    int(st.st_nlink)
  proc inodeOf(p: string): string =
    var st: Stat
    doAssert stat(p.cstring, st) == 0
    $st.st_ino
  proc modeOf(p: string): int =
    var st: Stat
    doAssert stat(p.cstring, st) == 0
    int(st.st_mode) and 0o777
  proc setMode(p: string; m: int) = doAssert chmod(p.cstring, Mode(m)) == 0
  proc isSymlink(p: string): bool = symlinkExists(p)
  proc anyExists(p: string): bool =
    var st: Stat
    lstat(p.cstring, st) == 0
  proc plainWrite(p, text: string) = writeFile(p, text)
  proc plainRead(p: string): string = readFile(p)
  proc mtimeOf(p: string): float =
    var st: Stat
    doAssert stat(p.cstring, st) == 0
    float(st.st_mtim.tv_sec) * 1000.0 + float(st.st_mtim.tv_nsec) / 1e6
  proc setMtime(p: string; t: float) =
    let ns = int64(t * 1e6)
    let ts = Timespec(tv_sec: posix.Time(ns div 1_000_000_000),
                      tv_nsec: int(ns mod 1_000_000_000))
    var times = [ts, ts]
    proc utimensat(dirfd: cint; path: cstring; times: ptr Timespec;
                   flags: cint): cint {.importc, header: "<sys/stat.h>".}
    let atFdcwd {.importc: "AT_FDCWD", header: "<fcntl.h>".}: cint
    doAssert utimensat(atFdcwd, p.cstring, addr times[0], 0) == 0
  proc rmTree(p: string) = removeDir(p)
  proc mkDirs(p: string) = createDir(p)
  proc runningAsRoot(): bool = geteuid() == 0

proc `/+`(a, b: string): string = a & "/" & b

when defined(ctConfigWriteLegacy):
  # The writer every migrated call site used before (viewmodel/host/
  # native_state.writeStaged, and its JS twins in index/): stage, rename.
  proc legacyWrite(path, text: string): string =
    let temp = path & ".new"
    try:
      plainWrite(temp, text)
      when defined(js):
        moveFile(temp, path)
      else:
        moveFile(temp, path)
      ""
    except CatchableError as e:
      e.msg
  proc write(path, text: string; expected = NoStamp): ConfigWriteResult =
    let err = legacyWrite(path, text)
    ConfigWriteResult(outcome: (if err.len == 0: cwoWritten else: cwoFailed),
                      path: path, message: err)
else:
  proc write(path, text: string; expected = NoStamp): ConfigWriteResult =
    writeConfigFile(path, text, expected)

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond:
    echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc runConfigFileWriteCases*(): int =
  ## The number of failed checks.
  echo "[Suite] config_file_write keeps the user's file structure"
  let root = mkTemp()
  try:
    # 1. one symlink
    block:
      let real = root /+ "real-1.yaml"
      let link = root /+ "link-1.yaml"
      plainWrite(real, "old\n")
      mkSymlink(real, link)
      let w = write(link, "new\n")
      ck w.ok, "1: the write through a symlink succeeds (" & w.message & ")"
      ck isSymlink(link), "1: the link is still a symlink"
      ck plainRead(real) == "new\n", "1: the content landed in the target"
      ck plainRead(link) == "new\n", "1: the link reads the new content"

    # 2. a chain of symlinks
    block:
      let real = root /+ "chain-real"
      plainWrite(real, "a")
      mkSymlink(real, root /+ "chain-3")
      mkSymlink(root /+ "chain-3", root /+ "chain-2")
      mkSymlink("chain-2", root /+ "chain-1")
      let w = write(root /+ "chain-1", "b")
      ck w.ok, "2: the write through a chain succeeds"
      ck isSymlink(root /+ "chain-1") and isSymlink(root /+ "chain-2") and
         isSymlink(root /+ "chain-3"), "2: every link of the chain is kept"
      ck plainRead(real) == "b", "2: the content is at the end of the chain"
      when not defined(ctConfigWriteLegacy):
        ck w.destination.endsWith("/chain-real"),
           "2: the destination is the chain's end (" & w.destination & ")"

    # 3. relative link targets, including `..` out of a symlinked directory
    block:
      mkDirs(root /+ "rel/store/sub")
      mkDirs(root /+ "rel/elsewhere/deep")
      plainWrite(root /+ "rel/store/target.json", "{}")
      mkSymlink("../store/target.json", root /+ "rel/elsewhere/rel-link.json")
      let w = write(root /+ "rel/elsewhere/rel-link.json", "{\"a\":1}")
      ck w.ok and isSymlink(root /+ "rel/elsewhere/rel-link.json"),
         "3: a relative link is kept"
      ck plainRead(root /+ "rel/store/target.json") == "{\"a\":1}",
         "3: the content landed in the relative target"
      # `view` is a symlinked directory: `view/../x` is `<real dir>/../x`,
      # not `rel/x` as a lexical join would make it.
      mkSymlink(root /+ "rel/elsewhere/deep", root /+ "rel/view")
      plainWrite(root /+ "rel/elsewhere/up.txt", "kernel")
      mkSymlink("../up.txt", root /+ "rel/view/up-link")
      let w2 = write(root /+ "rel/view/up-link", "resolved")
      ck w2.ok and plainRead(root /+ "rel/elsewhere/up.txt") == "resolved",
         "3: `..` climbs the REAL directory of the link"
      ck not anyExists(root /+ "rel/up.txt"),
         "3: no file was created at the lexical spelling"

    # 4. hardlinks
    block:
      let a = root /+ "hard-a"
      let b = root /+ "hard-b"
      plainWrite(a, "one")
      mkHardlink(a, b)
      let ino = inodeOf(a)
      let w = write(a, "two")
      ck w.ok, "4: the write to a hardlinked file succeeds"
      ck nlinkOf(a) == 2 and nlinkOf(b) == 2, "4: the link count stays 2"
      ck inodeOf(a) == ino and inodeOf(b) == ino, "4: both names keep the inode"
      ck plainRead(b) == "two", "4: the other name reads the new content"

    # 5. a stow layout
    block:
      let home = root /+ "home"
      let pkg = home /+ "dotfiles/stow/codetracer/.config/codetracer"
      mkDirs(pkg)
      mkDirs(home /+ ".config/codetracer")
      plainWrite(pkg /+ ".config.yaml", "theme: dark\n")
      mkSymlink("../../dotfiles/stow/codetracer/.config/codetracer/.config.yaml",
                home /+ ".config/codetracer/.config.yaml")
      let w = write(home /+ ".config/codetracer/.config.yaml", "theme: light\n")
      ck w.ok and isSymlink(home /+ ".config/codetracer/.config.yaml"),
         "5: the stowed .config.yaml stays a link into dotfiles"
      ck plainRead(pkg /+ ".config.yaml") == "theme: light\n",
         "5: the dotfiles copy holds the new content"
      # A tree-folded stow: the whole directory is the link.
      mkDirs(home /+ "dotfiles/stow/codetracer-state/codetracer")
      mkDirs(home /+ ".local/state")
      plainWrite(home /+ "dotfiles/stow/codetracer-state/codetracer/keymap", "vim\n")
      mkSymlink("../../dotfiles/stow/codetracer-state/codetracer",
                home /+ ".local/state/codetracer")
      let w2 = write(home /+ ".local/state/codetracer/keymap", "emacs\n")
      ck w2.ok and isSymlink(home /+ ".local/state/codetracer"),
         "5: a folded (directory) stow link is kept"
      ck plainRead(home /+ "dotfiles/stow/codetracer-state/codetracer/keymap") ==
         "emacs\n", "5: the folded package holds the new content"
      when not defined(ctConfigWriteLegacy):
        ck not anyExists(pkg /+ ".config.yaml.ct-journal") and
           not anyExists(pkg /+ "..config.yaml.ct-journal") and
           not anyExists(pkg /+ ".config.yaml.ct-journal.tmp"),
           "5: no journal is left in the dotfiles package"

    # 6. mode
    block:
      let p = root /+ "secret.dat"
      plainWrite(p, "x")
      setMode(p, 0o600)
      discard write(p, "y")
      ck modeOf(p) == 0o600, "6: 0600 stays 0600 (" & toOct(modeOf(p), 3) & ")"
      let q = root /+ "group.yaml"
      plainWrite(q, "x")
      setMode(q, 0o640)
      mkSymlink(q, root /+ "group-link.yaml")
      discard write(root /+ "group-link.yaml", "y")
      ck modeOf(q) == 0o600, "6: 0640 through a link becomes 0600"

    # 7. a concurrent edit
    block:
      let p = root /+ "edited.yaml"
      plainWrite(p, "a: 1\n")
      let r = readConfigFile(p)
      ck r.ok and r.text == "a: 1\n", "7: the read sees the file"
      let before = mtimeOf(p)
      plainWrite(p, "a: 2\n")          # same size, another editor
      setMtime(p, before)              # and the mtime put back
      let w = write(p, "a: 3\n", r.stamp)
      ck w.outcome == cwoConflict, "7: the edit is detected (" & $w.outcome & ")"
      ck plainRead(p) == "a: 2\n", "7: the editor's content is left alone"
      let r2 = readConfigFile(p)
      let w2 = write(p, "a: 3\n", r2.stamp)
      ck w2.outcome == cwoWritten and plainRead(p) == "a: 3\n",
         "7: a write over a fresh read succeeds"
      let fresh = root /+ "created-meanwhile.yaml"
      let r3 = readConfigFile(fresh)
      ck r3.ok and not r3.exists, "7: a missing file reads as absent"
      plainWrite(fresh, "theirs")
      let w3 = write(fresh, "ours", r3.stamp)
      ck w3.outcome == cwoConflict and plainRead(fresh) == "theirs",
         "7: a file created since the read is not overwritten"

    # 8. dangling links
    block:
      mkDirs(root /+ "dangle/pkg")
      mkSymlink(root /+ "dangle/pkg/new.json", root /+ "dangle/link.json")
      let w = write(root /+ "dangle/link.json", "[]")
      ck w.ok and isSymlink(root /+ "dangle/link.json") and
         plainRead(root /+ "dangle/pkg/new.json") == "[]",
         "8: a dangling link into an existing directory creates its target"
      mkSymlink(root /+ "dangle/unmounted/x.json", root /+ "dangle/gone.json")
      let w2 = write(root /+ "dangle/gone.json", "[]")
      when not defined(ctConfigWriteLegacy):
        ck w2.outcome == cwoFailed, "8: a link into a missing tree is refused"
      ck isSymlink(root /+ "dangle/gone.json") and
         not anyExists(root /+ "dangle/unmounted"),
         "8: the link is kept and no directory is invented"

    when not defined(ctConfigWriteLegacy):
      # 9. crash recovery from the journal
      block:
        mkDirs(root /+ "crash")
        let p = root /+ "crash/layout.json"
        plainWrite(p, "{\"half")                       # torn by the crash
        plainWrite(journalPath(p), "{\"whole\":true}") # the complete journal
        mkSymlink(p, root /+ "crash/link.json")
        let r = readConfigFile(root /+ "crash/link.json")
        ck r.ok and r.text == "{\"whole\":true}",
           "9: the next read completes the interrupted write"
        ck not anyExists(journalPath(p)), "9: the journal is gone afterwards"
        ck isSymlink(root /+ "crash/link.json"), "9: the link is kept"

      # 10. removal
      block:
        let plain = root /+ "plain-layout.json"
        plainWrite(plain, "{}")
        ck removeConfigFile(plain).outcome == cwoRemoved and not anyExists(plain),
           "10: a plain file is removed"
        let real = root /+ "linked-layout.json"
        plainWrite(real, "{}")
        mkSymlink(real, root /+ "link-layout.json")
        let w = removeConfigFile(root /+ "link-layout.json")
        ck w.outcome == cwoEmptied and isSymlink(root /+ "link-layout.json") and
           plainRead(real) == "", "10: a linked file is emptied, its link kept"
        ck removeConfigFile(root /+ "never.json").outcome == cwoAbsent,
           "10: removing nothing is not an error"

      # 11. read-only destination
      if not runningAsRoot():
        let ro = root /+ "store-file"
        plainWrite(ro, "pinned")
        setMode(ro, 0o444)
        mkSymlink(ro, root /+ "ro-link")
        let w = write(root /+ "ro-link", "changed")
        ck w.outcome == cwoFailed and "read-only" in w.message,
           "11: a read-only target fails with a reason"
        ck isSymlink(root /+ "ro-link") and plainRead(ro) == "pinned",
           "11: the link and the content are untouched"
        setMode(ro, 0o644)

      # 12. a loop
      block:
        mkSymlink(root /+ "loop-b", root /+ "loop-a")
        mkSymlink(root /+ "loop-a", root /+ "loop-b")
        let w = write(root /+ "loop-a", "x")
        ck w.outcome == cwoFailed, "12: a symlink loop is reported"
        ck isSymlink(root /+ "loop-a") and isSymlink(root /+ "loop-b"),
           "12: the loop's links are left as they were"

      # 13. the journal is real: obstruct it and the write fails, the old
      #     content intact (a write that went in place without journaling
      #     would pass every other case here).
      block:
        mkDirs(root /+ "obstructed")
        let p = root /+ "obstructed/tui-layout.json"
        plainWrite(p, "{\"old\":1}")
        mkDirs(root /+ "obstructed/.tui-layout.json.ct-journal.tmp")
        let w = write(p, "{\"new\":2}")
        ck w.outcome == cwoFailed and ".ct-journal.tmp" in w.message,
           "13: an unjournalable write fails, naming the journal (" &
           w.message & ")"
        ck plainRead(p) == "{\"old\":1}", "13: the old content is intact"

      # Plain files and first runs still work.
      block:
        let p = root /+ "fresh/dir/keybindings.json"
        let w = write(p, "[]\n")
        ck w.ok and plainRead(p) == "[]\n", "a first run creates the directories"
        ck not anyExists(root /+ "fresh/dir/.keybindings.json.ct-journal.tmp"),
           "a first run leaves no temporary file"
  finally:
    rmTree(root)
  echo "config_file_write: ", checks, " checks, ", failedChecks, " failed"
  echo "CHECKS: ", checks
  failedChecks

when isMainModule:
  let failed = runConfigFileWriteCases()
  if failed > 0:
    quit(1)
