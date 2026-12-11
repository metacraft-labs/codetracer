## host/native_file_tree.nim — the Files pane's Create, Rename and Delete on
## the disk, for a NATIVE front-end (the terminal and the GPUI window).
##
## Governing spec: codetracer-pm `spec/GUI/Core-Panes/Filesystem-Pane.md`
## § "Context menu". The desktop carries these operations out in its index
## process (`index/file_tree_operations.nim`, node's `fs` and Electron's
## `shell.trashItem`). A native front-end has no index process: it acts on
## the disk itself, in-process, with the SAME rules, and this module is where
## they are spelled for the C backend:
##
## - **Nothing is ever overwritten.** Create opens the new file with
##   `O_CREAT | O_EXCL`, so the existence check and the creation are one
##   system call. Rename of a FILE makes a hard link at the new name
##   (`linkat` fails with `EEXIST` when the name is taken) and then removes
##   the old name; on a filesystem without hard links (`EPERM`, `ENOTSUP`,
##   `EOPNOTSUPP`, `ENOSYS`, `EXDEV`) it falls back to the folder procedure.
##   A FOLDER, and a SYMBOLIC LINK (renamed as itself), is checked with
##   `fstatat(AT_SYMLINK_NOFOLLOW)` immediately before `renameat`; POSIX
##   `rename` fails onto a non-empty folder and onto a file, so in that
##   interval only an empty folder created there can be replaced.
## - **A deletion is never permanent.** Delete moves the entry to the trash:
##   on Linux and the BSDs the freedesktop.org trash
##   (https://specifications.freedesktop.org/trash-spec/latest/) of the home
##   volume — `$XDG_DATA_HOME/Trash`, by default `~/.local/share/Trash`, an
##   `info/<name>.trashinfo` reserved exclusively first and the entry then
##   moved into `files/<name>` with `renameat`; on macOS `~/.Trash`. An entry
##   that `renameat` cannot move there (another filesystem: `EXDEV`) is
##   REFUSED, never copied and deleted. Where there is no trash (Windows, a
##   process with no home), Delete is refused with `NoTrashReason`, and
##   `nativeTrashAvailable` answers false so the menu disables it first.
## - **The opened folder is the boundary.** A path is resolved (`..`) before
##   it is checked against the folder Edit mode opened, and the folder an
##   operation writes in — Create's target, the entry's parent — is checked
##   again after symbolic links are resolved (`realpath`), so a link inside
##   the folder cannot carry an operation outside it. The opened folder
##   itself takes a new file but is not renamed or deleted.
## - **An operation acts in the folder it checked.** Once checked, that
##   folder is OPENED, and the operation acts through the descriptor, never
##   through the path again: the descriptor is reached from one for the
##   opened folder a component at a time, each component opened with
##   `O_NOFOLLOW | O_DIRECTORY`, and Create, Rename and Delete are calls
##   relative to it (`openat`, `fstatat`, `linkat`, `renameat`,
##   `unlinkat`; https://pubs.opengroup.org/onlinepubs/9799919799/functions/openat.html).
##   A symbolic link that takes the folder's place after the check is
##   therefore never followed: one in place before the descriptor is reached
##   fails the walk (the operation is refused), and one put there after it
##   is never looked at (the operation happens in the folder that was
##   checked).
## - **Every operation is answered**, with the path it changed or the reason
##   it failed (`FileTreeOperationResult`).
##
## The checks repeat the menu's (`FilesystemVM.fileTreeMenu`) because this is
## the code that touches the disk. The name rule is the shared predicate
## (`file_entry_names.fileEntryNameRefusal`), the refusals the index
## process's words.

when defined(js):
  {.error: "native_file_tree is the native front-ends' disk half; " &
           "the desktop's is index/file_tree_operations".}

import std/[os, posix, strutils, times]

import ../viewmodels/filesystem_vm
import ../../../common/[file_entry_names, trace_source_paths]

export filesystem_vm

type
  FileTreeStep* = enum
    ## The points of one operation a `FileTreeStepHook` observes.
    ftsChecked
      ## The folder the operation acts in is resolved — `..` and its symbolic
      ## links — and inside the opened folder. Nothing is open yet.
    ftsOpened
      ## A descriptor for that folder is open. Everything the operation does
      ## next — look for the entry, then change the disk — goes through it.

  FileTreeStepHook* = proc(step: FileTreeStep; folder: string) {.closure, gcsafe.}
    ## A test seam: called with the folder an operation acts in (resolved
    ## lexically, as the answer names it) at each `FileTreeStep`. `nil` in
    ## production. It lets a suite change the disk at a known point of an
    ## operation — put a symbolic link where the folder was — and show what
    ## the operation then does.

# ---------------------------------------------------------------------------
# Small POSIX helpers
# ---------------------------------------------------------------------------

# The descriptor-relative calls and their flags (POSIX.1-2008). `std/posix`
# declares none of them (checked against Nim 2.2.4 and 2.3.1), so they are
# declared here against the C headers POSIX names for them.
var
  O_DIRECTORY_FT {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
  O_NOFOLLOW_FT {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  AT_SYMLINK_NOFOLLOW_FT {.importc: "AT_SYMLINK_NOFOLLOW",
                           header: "<fcntl.h>".}: cint

proc openat(dirFd: cint; path: cstring; flags: cint): cint {.varargs,
    importc, header: "<fcntl.h>", sideEffect.}
proc fstatat(dirFd: cint; path: cstring; st: var Stat; flags: cint): cint {.
    importc, header: "<sys/stat.h>", sideEffect.}
proc linkat(fromDirFd: cint; source: cstring; toDirFd: cint; target: cstring;
            flags: cint): cint {.importc, header: "<unistd.h>", sideEffect.}
proc renameat(fromDirFd: cint; source: cstring; toDirFd: cint;
              target: cstring): cint {.importc, header: "<stdio.h>",
                                       sideEffect.}
  ## Replaces `target` when it is a file or an empty folder, which is why
  ## every caller checks first.
proc unlinkat(dirFd: cint; path: cstring; flags: cint): cint {.importc,
    header: "<unistd.h>", sideEffect.}

proc entryStatAt(dirFd: cint; name: string; st: var Stat): bool =
  ## `fstatat` of the entry `name` of the folder `dirFd` is open on, without
  ## following it when it is a symbolic link: a dangling link is an existing
  ## entry, and renaming over it would replace it.
  fstatat(dirFd, name.cstring, st, AT_SYMLINK_NOFOLLOW_FT) == 0

proc entryExistsAt(dirFd: cint; name: string): bool =
  var st: Stat
  entryStatAt(dirFd, name, st)

proc closeFd(fd: cint) =
  if fd >= 0:
    discard posix.close(fd)

proc openFolderFd(path: string; follow: bool): cint =
  ## A read-only descriptor for the folder at `path`, closed on `exec`; with
  ## `follow = false` a symbolic link at its last component is refused.
  var flags = O_RDONLY or O_DIRECTORY_FT or O_CLOEXEC
  if not follow:
    flags = flags or O_NOFOLLOW_FT
  posix.open(path.cstring, flags)

proc realPathOf(path: string): string =
  ## The path with every symbolic link resolved, or `""` when it does not
  ## exist.
  var buf = newString(4096)
  let p = realpath(path.cstring, buf.cstring)
  if p.isNil:
    return ""
  $p

proc errnoText(): string = $strerror(errno)

proc resolved(path: string): string =
  ## `..` resolved, the path made absolute (lexically: no link followed).
  absolutePath(path).normalizedPath

proc failed(op: FileTreeAction; source, reason: string): FileTreeOperationResult =
  FileTreeOperationResult(operation: op, source: source, error: reason)

proc scopeRefusal(path, workspace: string; allowWorkspaceItself: bool): string =
  ## Why `path` may not be changed from the tree of `workspace`, or `""`.
  if workspace.len == 0:
    return "No folder is open"
  if path.len == 0:
    return "No path was given"
  let p = resolved(path)
  let root = resolved(workspace)
  if isAncestorPathOf(root, p):
    return ""
  if allowWorkspaceItself and isPathWithinRoot(root, p):
    return ""
  if isPathWithinRoot(root, p):
    return "The opened folder itself cannot be renamed or deleted from the tree"
  "\"" & p & "\" is outside the opened folder"

proc namesBelow(root, path: string): seq[string] =
  ## The folder names leading from `root` down to `path` — two real paths,
  ## `path` inside `root` (`isPathWithinRoot`) — or `@[]` when they are the
  ## same folder.
  for name in path.substr(root.len).split('/'):
    if name.len > 0:
      result.add name

proc openCheckedFolder(folder, workspace: string;
                       hook: FileTreeStepHook): tuple[fd: cint; error: string] =
  ## A descriptor for `folder` — where an operation writes — once it is known
  ## to be inside `workspace` with its symbolic links resolved, or why there
  ## is none. The caller closes it.
  ##
  ## The descriptor is NOT `open(folder)`: that would follow whatever links
  ## the path holds when it is opened, which need not be the ones `realpath`
  ## saw. It is reached from a descriptor for the opened folder's real path,
  ## one real folder name at a time, each opened with `O_NOFOLLOW`, so a
  ## symbolic link that replaced a folder on the way after the check fails
  ## the walk (`ELOOP`, or `EMLINK` on FreeBSD) instead of being followed.
  let realRoot = realPathOf(workspace)
  if realRoot.len == 0:
    return (-1.cint, "The opened folder \"" & workspace & "\" no longer exists")
  let realFolder = realPathOf(folder)
  if realFolder.len == 0:
    return (-1.cint, "\"" & folder & "\" no longer exists")
  if not isPathWithinRoot(realRoot, realFolder):
    return (-1.cint, "\"" & folder &
            "\" leads outside the opened folder through a symbolic link")
  if not hook.isNil:
    hook(ftsChecked, folder)
  var fd = openFolderFd(realRoot, follow = false)
  if fd < 0:
    return (-1.cint, "The opened folder \"" & workspace &
            "\" cannot be opened: " & errnoText())
  for name in namesBelow(realRoot, realFolder):
    let next = openat(fd, name.cstring,
                      O_RDONLY or O_DIRECTORY_FT or O_NOFOLLOW_FT or O_CLOEXEC)
    if next < 0:
      let why = errnoText()
      closeFd(fd)
      return (-1.cint, "\"" & folder & "\" changed while it was being opened: " &
              why)
    closeFd(fd)
    fd = next
  if not hook.isNil:
    hook(ftsOpened, folder)
  (fd, "")

# ---------------------------------------------------------------------------
# Create
# ---------------------------------------------------------------------------

proc createFileInFolder*(folder, name, workspace: string;
                         hook: FileTreeStepHook = nil): FileTreeOperationResult =
  ## Create the empty file `name` in `folder`. Refused when the name is not a
  ## name, when `folder` is not inside `workspace`, or when the file exists.
  ## `hook` is the test seam (`FileTreeStepHook`).
  let nameRefusal = fileEntryNameRefusal(name)
  if nameRefusal.len > 0:
    return failed(ftaCreate, folder, nameRefusal)
  let scope = scopeRefusal(folder, workspace, allowWorkspaceItself = true)
  if scope.len > 0:
    return failed(ftaCreate, folder, scope)
  let dir = resolved(folder)
  let (dirFd, refusal) = openCheckedFolder(dir, workspace, hook)
  if refusal.len > 0:
    return failed(ftaCreate, folder, refusal)
  defer: closeFd(dirFd)
  let target = dir / name
  # `name` is one name (`fileEntryNameRefusal`), so this creates an entry of
  # the folder `dirFd` is open on and nowhere else. `O_EXCL` refuses any
  # existing entry, a symbolic link included.
  let fd = openat(dirFd, name.cstring,
                  O_WRONLY or O_CREAT or O_EXCL or O_NOFOLLOW_FT or O_CLOEXEC,
                  cint(0o644))
  if fd < 0:
    if errno == EEXIST:
      return failed(ftaCreate, folder, alreadyExistsRefusal(name))
    return failed(ftaCreate, folder,
                  "Could not create \"" & target & "\": " & errnoText())
  discard posix.close(fd)
  FileTreeOperationResult(operation: ftaCreate, source: folder, path: target,
                          folder: dir)

# ---------------------------------------------------------------------------
# Rename
# ---------------------------------------------------------------------------

proc moveEntryNoReplace*(dirFd: cint; name, newName: string): string =
  ## Rename the entry `name` of the folder `dirFd` is open on to `newName`,
  ## in that folder, without ever replacing an entry named `newName` (the
  ## module header says how). Both are single names, never paths: nothing
  ## is resolved again. Answers `""` when it moved, `"EEXIST"` when
  ## `newName` is taken, otherwise the system's reason.
  proc checkThenRename(): string =
    if entryExistsAt(dirFd, newName):
      return "EEXIST"
    if renameat(dirFd, name.cstring, dirFd, newName.cstring) == 0:
      return ""
    if errno in [EEXIST, ENOTEMPTY, ENOTDIR, EISDIR]:
      return "EEXIST"
    errnoText()
  var st: Stat
  if not entryStatAt(dirFd, name, st):
    return "\"" & name & "\" no longer exists"
  if S_ISDIR(st.st_mode) or S_ISLNK(st.st_mode):
    return checkThenRename()
  # Flags 0: a link to the entry itself (it is not a symbolic link here).
  if linkat(dirFd, name.cstring, dirFd, newName.cstring, 0) != 0:
    let e = errno
    if e == EEXIST:
      return "EEXIST"
    if e in [EPERM, ENOTSUP, EOPNOTSUPP, ENOSYS, EXDEV]:
      return checkThenRename()
    return errnoText()
  if unlinkat(dirFd, name.cstring, 0) != 0:
    let why = errnoText()
    # Both names now exist; take the new one back so the rename did not
    # half happen.
    discard unlinkat(dirFd, newName.cstring, 0)
    return why
  ""

proc renameFileTreeEntry*(path, newName, workspace: string;
                          hook: FileTreeStepHook = nil): FileTreeOperationResult =
  ## Rename the entry at `path` to `newName`, in the same folder. Refused
  ## when the name is not a name, when `path` is not strictly inside
  ## `workspace`, or when an entry named `newName` exists when it acts.
  ## `hook` is the test seam (`FileTreeStepHook`).
  let nameRefusal = fileEntryNameRefusal(newName)
  if nameRefusal.len > 0:
    return failed(ftaRename, path, nameRefusal)
  let scope = scopeRefusal(path, workspace, allowWorkspaceItself = false)
  if scope.len > 0:
    return failed(ftaRename, path, scope)
  let source = resolved(path)
  let folder = source.parentDir
  let entry = source.extractFilename
  let target = folder / newName
  let (dirFd, refusal) = openCheckedFolder(folder, workspace, hook)
  if refusal.len > 0:
    return failed(ftaRename, path, refusal)
  defer: closeFd(dirFd)
  if not entryExistsAt(dirFd, entry):
    return failed(ftaRename, path, "\"" & source & "\" no longer exists")
  if target == source:
    return FileTreeOperationResult(operation: ftaRename, source: path,
                                   path: target, folder: folder)
  let outcome = moveEntryNoReplace(dirFd, entry, newName)
  if outcome == "EEXIST":
    return failed(ftaRename, path, alreadyExistsRefusal(newName))
  if outcome.len > 0:
    return failed(ftaRename, path, "Could not rename \"" &
                  source.extractFilename & "\": " & outcome)
  FileTreeOperationResult(operation: ftaRename, source: path, path: target,
                          folder: folder)

# ---------------------------------------------------------------------------
# Delete: the trash
# ---------------------------------------------------------------------------

proc homeTrashDir*(): string =
  ## The trash a deleted entry is moved to, or `""` where this host has none.
  when defined(windows):
    ""
  elif defined(macosx):
    let home = getEnv("HOME")
    if home.len == 0: "" else: home / ".Trash"
  else:
    let data = getEnv("XDG_DATA_HOME")
    if data.len > 0 and data.isAbsolute:
      data / "Trash"
    else:
      let home = getEnv("HOME")
      if home.len == 0: "" else: home / ".local" / "share" / "Trash"

proc nativeTrashAvailable*(): bool =
  ## Whether Delete can move an entry to a trash here (the menu's
  ## `FileTreeHostFacts.canTrash`).
  homeTrashDir().len > 0

proc percentEncodePath(path: string): string =
  ## The trash spec's `Path=` value: the path URL-encoded, `/` kept.
  const keep = {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', '~', '/'}
  for c in path:
    if c in keep: result.add c
    else: result.add '%' & toHex(ord(c), 2)

proc trashUnusable(trash, why: string): tuple[path, error: string] =
  ("", "the trash \"" & trash & "\" cannot be used: " & why)

proc trashEntry*(dirFd: cint; name, source, trash: string):
    tuple[path, error: string] =
  ## Move the entry `name` of the folder `dirFd` is open on — `source` is
  ## the path it is known by, recorded as where it came from — into `trash`
  ## without overwriting anything there. Answers the path it now has, or why
  ## it was not moved. The trash's folders are opened once, and the name
  ## reserved there, the check that it is free and the move all go through
  ## those descriptors.
  when defined(macosx):
    if not dirExists(trash):
      return ("", NoTrashReason)
    let trashFd = openFolderFd(trash, follow = true)
    if trashFd < 0:
      return trashUnusable(trash, errnoText())
    defer: closeFd(trashFd)
    var taken = name
    var i = 1
    while entryExistsAt(trashFd, taken):
      inc i
      taken = name & " " & $i
    if renameat(dirFd, name.cstring, trashFd, taken.cstring) != 0:
      return ("", errnoText())
    (trash / taken, "")
  else:
    let files = trash / "files"
    let info = trash / "info"
    try:
      createDir(files)
      createDir(info)
    except OSError as e:
      return trashUnusable(trash, e.msg)
    let filesFd = openFolderFd(files, follow = true)
    if filesFd < 0:
      return trashUnusable(trash, errnoText())
    defer: closeFd(filesFd)
    let infoFd = openFolderFd(info, follow = true)
    if infoFd < 0:
      return trashUnusable(trash, errnoText())
    defer: closeFd(infoFd)
    var taken = name
    var i = 1
    while true:
      let infoName = taken & ".trashinfo"
      # Reserve the name: the info file is created exclusively, so two
      # processes trashing entries of one name never take the same slot.
      let fd = openat(infoFd, infoName.cstring,
                      O_WRONLY or O_CREAT or O_EXCL or O_NOFOLLOW_FT or O_CLOEXEC,
                      cint(0o600))
      if fd >= 0:
        let body = "[Trash Info]\nPath=" & percentEncodePath(source) &
          "\nDeletionDate=" & now().format("yyyy-MM-dd'T'HH:mm:ss") & "\n"
        discard posix.write(fd, body.cstring, body.len)
        discard posix.close(fd)
        if entryExistsAt(filesFd, taken):
          discard unlinkat(infoFd, infoName.cstring, 0)
        else:
          if renameat(dirFd, name.cstring, filesFd, taken.cstring) == 0:
            return (files / taken, "")
          let e = errno
          let why = errnoText()
          discard unlinkat(infoFd, infoName.cstring, 0)
          if e == EXDEV:
            return ("", "it is on another filesystem than the trash \"" &
                        trash & "\"")
          return ("", why)
      elif errno != EEXIST:
        return trashUnusable(trash, errnoText())
      inc i
      taken = name & "." & $i

proc trashFileTreeEntry*(path, workspace: string; trash = homeTrashDir();
                         hook: FileTreeStepHook = nil):
    FileTreeOperationResult =
  ## Move the entry at `path` — a folder with its contents — to the trash.
  ## Refused, deleting nothing, where this host has no trash. `hook` is the
  ## test seam (`FileTreeStepHook`).
  let scope = scopeRefusal(path, workspace, allowWorkspaceItself = false)
  if scope.len > 0:
    return failed(ftaDelete, path, scope)
  let source = resolved(path)
  let folder = source.parentDir
  let entry = source.extractFilename
  let (dirFd, refusal) = openCheckedFolder(folder, workspace, hook)
  if refusal.len > 0:
    return failed(ftaDelete, path, refusal)
  defer: closeFd(dirFd)
  if trash.len == 0:
    return failed(ftaDelete, path, NoTrashReason)
  if not entryExistsAt(dirFd, entry):
    return failed(ftaDelete, path, "\"" & source & "\" no longer exists")
  let (moved, error) = trashEntry(dirFd, entry, source, trash)
  if error.len > 0:
    return failed(ftaDelete, path, "Could not move \"" & entry &
                  "\" to the trash: " & error)
  FileTreeOperationResult(operation: ftaDelete, source: path, path: moved,
                          folder: folder)

# ---------------------------------------------------------------------------
# The Files model, carried out here
# ---------------------------------------------------------------------------

proc wireNativeFileOperations*(vm: FilesystemVM; openedFolder: proc(): string;
                               done: proc(r: FileTreeOperationResult)) =
  ## Make `vm` — the tree of the folder a native front-end's Edit mode opened
  ## (`projectTreeOf`) — an opened-folder tree whose Create, Rename and
  ## Delete act on the disk here, and hand each answer to `done`. Delete
  ## asks first (`FilesystemVM.confirmsDelete`): a native front-end shows no
  ## trash to take an entry back from.
  if vm.isNil:
    return
  vm.confirmsDelete = true
  vm.hostFacts = proc(): FileTreeHostFacts =
    FileTreeHostFacts(layout: ToolbarMode.EditMode,
                      openedFolder: openedFolder(),
                      hasIndexProcess: true,
                      canTrash: nativeTrashAvailable())
  vm.onCreateFile = proc(folder, name: string) =
    done(createFileInFolder(folder, name, openedFolder()))
  vm.onRenamePath = proc(path, newName: string) =
    done(renameFileTreeEntry(path, newName, openedFolder()))
  vm.onDeletePath = proc(path: string) =
    done(trashFileTreeEntry(path, openedFolder()))
