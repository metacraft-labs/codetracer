//! The file a browser recording is written to while its session runs,
//! opened without following links.
//!
//! [`crate::browser_stream_host::CtfsRecordingWriter`] writes each recording
//! as `<out_dir>/.record-web-partial/<name>` and renames it to
//! `<out_dir>/<name>` when the session ends, so a reader of `<out_dir>` never
//! meets a half-written recording.  `<out_dir>` is the user's choice; the
//! names below it are not.  Whatever may write `<out_dir>` can leave a
//! symbolic link (or a FIFO, a directory, a socket) where the partial
//! directory or the partial file is expected, and opening those names the
//! ordinary way follows such a link: the recording would be created, and a
//! leftover cleared, wherever the link points.
//!
//! [`PartialOutput`] therefore opens stream outputs without following links:
//!
//! * `<out_dir>` is opened once, as a directory descriptor.  Everything below
//!   it is reached relative to a descriptor, never by joining a name onto a
//!   path and resolving it again.
//! * The partial directory is made with `mkdirat(2)`, owner-only, and opened
//!   with `O_NOFOLLOW` (<https://man7.org/linux/man-pages/man2/open.2.html>).
//!   A symbolic link there is refused, and so is a directory that belongs to
//!   another user.  One that other users may write is made owner-only, so
//!   nobody else can put anything at the partial file's name.
//! * A leftover partial file is opened with `O_NOFOLLOW` only to see what it
//!   is.  A regular file (a previous run's unfinished recording) is removed
//!   with `unlinkat(2)`, which removes the name and never what a link names.
//!   A symbolic link, or anything else that is not a regular file, refuses
//!   the stream and is left as it is.
//! * The new partial file is created with `O_CREAT | O_EXCL | O_NOFOLLOW`.
//! * When the session ends the file is moved into `<out_dir>` with
//!   `renameat(2)`, between the two directory descriptors.
//!
//! The trace writer (`codetracer_trace_writer`) and the CTFS appender open a
//! container by path only.  [`PartialOutput::writer_path`] is the path they
//! are given.  On Linux it goes through `/proc/self/fd/<partial directory>`
//! (<https://man7.org/linux/man-pages/man5/proc_pid_fd.5.html>), so no name
//! in `<out_dir>` is resolved again, and the file's own name is resolved in a
//! directory only this user can write.  Elsewhere it is the joined path,
//! checked against the descriptors before it is handed out and again before
//! the recording is finished; that leaves the time between a check and the
//! writer's open uncovered.
//!
//! Where there is no `openat(2)` (Windows), each name is checked with
//! `symlink_metadata` before it is used, refusing links and every other
//! reparse point.  That refuses what is there at the check, not what is put
//! there between the check and the use.

use std::ffi::OsStr;
use std::io;
use std::path::{Component, Path, PathBuf};

/// The partial file of one recording, created beneath `<out_dir>` and held
/// through the directories it was created in.
pub struct PartialOutput {
    /// `<out_dir>/<partial directory>/<file name>`, for messages.
    path: PathBuf,
    anchors: imp::Anchors,
}

impl PartialOutput {
    /// Make (or reuse) the directory `<out_dir>/<dir_name>`, clear a previous
    /// run's unfinished `<file_name>` in it, and create `<file_name>` afresh.
    ///
    /// Refused, with an error naming the path, when the directory or the
    /// file's name holds a symbolic link, when the directory is not one or
    /// belongs to another user, and when the file's name holds anything but
    /// a regular file.  What is found there is left as it is.  `out_dir` is
    /// created when missing and is otherwise trusted as given.
    pub fn create(out_dir: &Path, dir_name: &str, file_name: &OsStr) -> io::Result<Self> {
        let dir_name = OsStr::new(dir_name);
        check_single_name(dir_name)?;
        check_single_name(file_name)?;
        let dir_path = out_dir.join(dir_name);
        let path = dir_path.join(file_name);
        let anchors = imp::Anchors::create(out_dir, &dir_path, dir_name, file_name, &path)?;
        Ok(Self { path, anchors })
    }

    /// `<out_dir>/<partial directory>/<file name>`, for messages.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The path a writer that opens only by path is given to reach the file
    /// [`Self::create`] made (see the module documentation).
    pub fn writer_path(&self) -> &Path {
        self.anchors.writer_path()
    }

    /// Fail unless the partial file's name still holds the file
    /// [`Self::create`] made: run after a writer opened it by path, and before
    /// it is opened by path again.
    pub fn check_in_place(&self) -> io::Result<()> {
        self.anchors.check_in_place(&self.path)
    }

    /// Move the finished recording to `<out_dir>/<final_name>`, replacing
    /// whatever entry has that name (a link there is replaced, never
    /// followed).
    pub fn commit(&self, final_name: &OsStr) -> io::Result<()> {
        check_single_name(final_name)?;
        self.check_in_place()?;
        self.anchors.commit(final_name, &self.path)
    }
}

/// Refuse anything but one normal path component: the names are opened
/// relative to a directory, and a separator or `..` would leave it.
fn check_single_name(name: &OsStr) -> io::Result<()> {
    let mut components = Path::new(name).components();
    match (components.next(), components.next()) {
        (Some(Component::Normal(only)), None) if only == name => Ok(()),
        _ => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("`{}` is not a single file name", Path::new(name).display()),
        )),
    }
}

/// `err` with what was being done to `path` in front of it.
fn context(err: io::Error, doing: &str, path: &Path) -> io::Error {
    io::Error::new(err.kind(), format!("{doing} {}: {err}", path.display()))
}

/// The refusal for a symbolic link at `path`.
fn link_refusal(path: &Path) -> io::Error {
    io::Error::other(format!(
        "refusing to write the recording through {}: it is a symbolic link, \
         which is not followed (it is left as it is)",
        path.display()
    ))
}

/// The refusal for an entry of the kind `found` at `path`, where `expected`
/// belongs.
fn kind_refusal(path: &Path, found: &str, expected: &str) -> io::Error {
    io::Error::other(format!(
        "refusing to write the recording through {}: it is a {found}, not {expected} \
         (it is left as it is)",
        path.display()
    ))
}

#[cfg(unix)]
mod imp {
    use super::{context, kind_refusal, link_refusal};
    use std::ffi::{CStr, CString, OsStr};
    use std::io;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
    use std::os::unix::ffi::OsStrExt;
    use std::path::{Path, PathBuf};

    /// `st_dev` and `st_ino`: which file a name or a descriptor reaches.
    type Identity = (libc::dev_t, libc::ino_t);

    /// The descriptors the partial file is reached through.
    pub(super) struct Anchors {
        /// `<out_dir>`, opened once.
        out_dir: OwnedFd,
        /// The partial directory, opened relative to `out_dir`.
        partial_dir: OwnedFd,
        /// The partial file's name in `partial_dir`.
        name: CString,
        /// The partial file this process created, held open for as long as
        /// the recording is.  A file system may give a removed file's inode
        /// number to the next file it creates (ext4 does at once); while
        /// this descriptor is open the number stays this file's, so
        /// comparing identities tells this file from a replacement.
        _file: OwnedFd,
        /// `_file`'s identity.
        identity: Identity,
        /// What path-only writers open.
        writer_path: PathBuf,
        /// Whether `writer_path` goes through `partial_dir`'s descriptor;
        /// when it does not, it is resolved from `<out_dir>`'s path again and
        /// is checked as well as the name.
        via_descriptor: bool,
    }

    impl Anchors {
        pub(super) fn create(
            out_dir: &Path,
            dir_path: &Path,
            dir_name: &OsStr,
            file_name: &OsStr,
            path: &Path,
        ) -> io::Result<Self> {
            std::fs::create_dir_all(out_dir)
                .map_err(|e| context(e, "cannot create the output directory", out_dir))?;
            let out_c = c_string(out_dir.as_os_str())?;
            // SAFETY: a valid NUL-terminated path; `own` checks the result.
            let out_fd = own(unsafe {
                libc::open(
                    out_c.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
                )
            })
            .map_err(|e| context(e, "cannot open the output directory", out_dir))?;
            let (partial_dir, dir) = open_partial_dir(&out_fd, dir_name, dir_path)?;
            let name = c_string(file_name)?;
            clear_leftover(&partial_dir, &name, path)?;
            let (file, identity) = create_file(&partial_dir, &name, path)?;
            let (writer_path, via_descriptor) = match descriptor_path(&partial_dir, dir) {
                Some(dir) => (dir.join(file_name), true),
                None => (path.to_path_buf(), false),
            };
            let anchors = Self {
                out_dir: out_fd,
                partial_dir,
                name,
                _file: file,
                identity,
                writer_path,
                via_descriptor,
            };
            anchors.check_in_place(path)?;
            Ok(anchors)
        }

        pub(super) fn writer_path(&self) -> &Path {
            &self.writer_path
        }

        pub(super) fn check_in_place(&self, path: &Path) -> io::Result<()> {
            let moved = || {
                io::Error::other(format!(
                    "{} no longer holds the recording this stream created there",
                    path.display()
                ))
            };
            let st = lstat_at(self.partial_dir.as_raw_fd(), &self.name).map_err(|_| moved())?;
            if !is(&st, libc::S_IFREG) || identity(&st) != self.identity {
                return Err(moved());
            }
            if !self.via_descriptor {
                let st = lstat_path(&self.writer_path).map_err(|_| moved())?;
                if !is(&st, libc::S_IFREG) || identity(&st) != self.identity {
                    return Err(moved());
                }
            }
            Ok(())
        }

        pub(super) fn commit(&self, final_name: &OsStr, path: &Path) -> io::Result<()> {
            let to = c_string(final_name)?;
            // SAFETY: two open directory descriptors and NUL-terminated names.
            let renamed = unsafe {
                libc::renameat(
                    self.partial_dir.as_raw_fd(),
                    self.name.as_ptr(),
                    self.out_dir.as_raw_fd(),
                    to.as_ptr(),
                )
            };
            if renamed != 0 {
                return Err(context(
                    io::Error::last_os_error(),
                    "cannot move the finished recording out of",
                    path,
                ));
            }
            Ok(())
        }
    }

    /// Make the partial directory when missing, open it without following a
    /// link, and make sure only this user can put anything in it.  Returns
    /// the descriptor and the directory's identity.
    fn open_partial_dir(
        out_dir: &OwnedFd,
        dir_name: &OsStr,
        dir_path: &Path,
    ) -> io::Result<(OwnedFd, Identity)> {
        let name = c_string(dir_name)?;
        // `mkdirat` never follows a link: an entry already at the name, a
        // link included, fails it with EEXIST, and the open below decides
        // what that entry is.
        // SAFETY: an open directory descriptor and a NUL-terminated name.
        if unsafe { libc::mkdirat(out_dir.as_raw_fd(), name.as_ptr(), 0o700) } != 0 {
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::AlreadyExists {
                return Err(context(err, "cannot create", dir_path));
            }
        }
        // SAFETY: as above.
        let fd = unsafe {
            libc::openat(
                out_dir.as_raw_fd(),
                name.as_ptr(),
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            )
        };
        let dir = own(fd).map_err(|err| {
            refusal(
                out_dir.as_raw_fd(),
                &name,
                err,
                dir_path,
                libc::S_IFDIR,
                "a directory",
            )
        })?;
        let st = fstat(dir.as_raw_fd()).map_err(|e| context(e, "cannot inspect", dir_path))?;
        // SAFETY: geteuid has no preconditions and cannot fail.
        let euid = unsafe { libc::geteuid() };
        if st.st_uid != euid {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!(
                    "refusing to write recordings under {}: it belongs to another user \
                     (uid {}), who could replace what is written there",
                    dir_path.display(),
                    st.st_uid
                ),
            ));
        }
        if st.st_mode & 0o022 != 0 {
            // Others could put a link at the partial file's name between its
            // creation and a writer's open; make the directory owner-only.
            // SAFETY: an open descriptor of a directory this user owns.
            if unsafe { libc::fchmod(dir.as_raw_fd(), st.st_mode & 0o7755) } != 0 {
                return Err(context(
                    io::Error::last_os_error(),
                    "cannot make owner-only",
                    dir_path,
                ));
            }
            log::warn!(
                "browser-stream writer: {} could be written by other users; it is now \
                 writable by its owner only",
                dir_path.display()
            );
        }
        Ok((dir, identity(&st)))
    }

    /// Remove a previous run's unfinished recording at `name`, refusing (and
    /// leaving alone) anything that is not a regular file.
    fn clear_leftover(dir: &OwnedFd, name: &CStr, path: &Path) -> io::Result<()> {
        // Opened only to see what is there.  `O_NOFOLLOW` fails on a link
        // instead of opening what it names; `O_NONBLOCK` keeps a FIFO from
        // stalling the open; `O_NOCTTY` keeps a terminal from becoming this
        // process's controlling terminal.
        // SAFETY: an open directory descriptor and a NUL-terminated name.
        let fd = unsafe {
            libc::openat(
                dir.as_raw_fd(),
                name.as_ptr(),
                libc::O_RDONLY
                    | libc::O_NOFOLLOW
                    | libc::O_NONBLOCK
                    | libc::O_NOCTTY
                    | libc::O_CLOEXEC,
            )
        };
        let leftover = match own(fd) {
            Ok(leftover) => leftover,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(err) => {
                return Err(refusal(
                    dir.as_raw_fd(),
                    name,
                    err,
                    path,
                    libc::S_IFREG,
                    "a regular file",
                ));
            }
        };
        let st = fstat(leftover.as_raw_fd()).map_err(|e| context(e, "cannot inspect", path))?;
        drop(leftover);
        if !is(&st, libc::S_IFREG) {
            return Err(kind_refusal(path, kind(st.st_mode), "a regular file"));
        }
        // `unlinkat` removes the name, never what a link would name.
        // SAFETY: an open directory descriptor and a NUL-terminated name.
        if unsafe { libc::unlinkat(dir.as_raw_fd(), name.as_ptr(), 0) } != 0 {
            return Err(context(
                io::Error::last_os_error(),
                "cannot remove the unfinished recording",
                path,
            ));
        }
        Ok(())
    }

    /// Create the partial file at `name`, failing on any entry there.
    /// Returns the open file and its identity.
    fn create_file(dir: &OwnedFd, name: &CStr, path: &Path) -> io::Result<(OwnedFd, Identity)> {
        // The permissions a recording always had: the umask applies.
        let mode: libc::c_uint = 0o666;
        // `O_EXCL` with `O_CREAT` already fails on any entry at the name, a
        // link included, without following it; `O_NOFOLLOW` says so as well.
        // SAFETY: an open directory descriptor and a NUL-terminated name;
        // `mode` is the variadic argument `O_CREAT` reads.
        let fd = unsafe {
            libc::openat(
                dir.as_raw_fd(),
                name.as_ptr(),
                libc::O_RDWR | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                mode,
            )
        };
        let file = own(fd).map_err(|err| {
            if err.kind() == io::ErrorKind::AlreadyExists {
                io::Error::other(format!(
                    "refusing to write the recording to {}: something else was created \
                     there while the stream opened",
                    path.display()
                ))
            } else {
                context(err, "cannot create", path)
            }
        })?;
        let st = fstat(file.as_raw_fd()).map_err(|e| context(e, "cannot inspect", path))?;
        Ok((file, identity(&st)))
    }

    /// `/proc/self/fd/<dir>`, when it reaches the directory `dir` holds.
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn descriptor_path(dir: &OwnedFd, expected: Identity) -> Option<PathBuf> {
        let path = PathBuf::from(format!("/proc/self/fd/{}", dir.as_raw_fd()));
        let c_path = c_string(path.as_os_str()).ok()?;
        // SAFETY: an all-zero `stat` is a valid value to be overwritten.
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: a NUL-terminated path and a `stat` this function owns.
        if unsafe { libc::stat(c_path.as_ptr(), &mut st) } != 0 {
            return None;
        }
        (is(&st, libc::S_IFDIR) && identity(&st) == expected).then_some(path)
    }

    /// No descriptor paths here: writers get the joined path.
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    fn descriptor_path(_dir: &OwnedFd, _expected: Identity) -> Option<PathBuf> {
        None
    }

    /// The error for an `O_NOFOLLOW` open of `name` in `dir` that failed with
    /// `err`: the refusal when what is there is a link or not of the
    /// `expected` file type, else `err` itself.  It only names what was
    /// found; the decision was the open's.
    fn refusal(
        dir: RawFd,
        name: &CStr,
        err: io::Error,
        path: &Path,
        expected: libc::mode_t,
        expected_name: &str,
    ) -> io::Error {
        match lstat_at(dir, name) {
            Ok(st) if is(&st, libc::S_IFLNK) => link_refusal(path),
            Ok(st) if !is(&st, expected) => kind_refusal(path, kind(st.st_mode), expected_name),
            _ => context(err, "cannot open", path),
        }
    }

    fn c_string(name: &OsStr) -> io::Result<CString> {
        CString::new(name.as_bytes()).map_err(|_| {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("`{}` holds a NUL byte", Path::new(name).display()),
            )
        })
    }

    fn own(fd: libc::c_int) -> io::Result<OwnedFd> {
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: `fd` was just returned by the kernel and nothing else owns it.
        Ok(unsafe { OwnedFd::from_raw_fd(fd) })
    }

    fn fstat(fd: RawFd) -> io::Result<libc::stat> {
        // SAFETY: an all-zero `stat` is a valid value to be overwritten.
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: an open descriptor and a `stat` this function owns.
        if unsafe { libc::fstat(fd, &mut st) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(st)
    }

    /// `fstatat(2)` of `name` in `dir`, not following a link.
    fn lstat_at(dir: RawFd, name: &CStr) -> io::Result<libc::stat> {
        // SAFETY: an all-zero `stat` is a valid value to be overwritten.
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: an open directory descriptor, a NUL-terminated name and a
        // `stat` this function owns.
        if unsafe { libc::fstatat(dir, name.as_ptr(), &mut st, libc::AT_SYMLINK_NOFOLLOW) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(st)
    }

    /// `lstat(2)` of `path`.
    fn lstat_path(path: &Path) -> io::Result<libc::stat> {
        let c_path = c_string(path.as_os_str())?;
        // SAFETY: an all-zero `stat` is a valid value to be overwritten.
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: a NUL-terminated path and a `stat` this function owns.
        if unsafe { libc::lstat(c_path.as_ptr(), &mut st) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(st)
    }

    fn identity(st: &libc::stat) -> Identity {
        (st.st_dev, st.st_ino)
    }

    /// Whether `st` is of the file type `file_type` (an `S_IF*` constant).
    fn is(st: &libc::stat, file_type: libc::mode_t) -> bool {
        st.st_mode & libc::S_IFMT == file_type
    }

    fn kind(mode: libc::mode_t) -> &'static str {
        match mode & libc::S_IFMT {
            libc::S_IFREG => "regular file",
            libc::S_IFDIR => "directory",
            libc::S_IFLNK => "symbolic link",
            libc::S_IFIFO => "FIFO",
            libc::S_IFSOCK => "socket",
            libc::S_IFCHR => "character device",
            libc::S_IFBLK => "block device",
            _ => "special file",
        }
    }
}

#[cfg(not(unix))]
mod imp {
    use super::{context, kind_refusal, link_refusal};
    use std::ffi::OsStr;
    use std::io;
    use std::path::{Path, PathBuf};

    /// The paths the partial file is reached through: there is no
    /// `openat(2)` here, so each is checked before it is used.
    pub(super) struct Anchors {
        out_dir: PathBuf,
        path: PathBuf,
    }

    impl Anchors {
        pub(super) fn create(
            out_dir: &Path,
            dir_path: &Path,
            _dir_name: &OsStr,
            _file_name: &OsStr,
            path: &Path,
        ) -> io::Result<Self> {
            std::fs::create_dir_all(out_dir)
                .map_err(|e| context(e, "cannot create the output directory", out_dir))?;
            match std::fs::create_dir(dir_path) {
                Ok(()) => {}
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(context(e, "cannot create", dir_path)),
            }
            let dir = std::fs::symlink_metadata(dir_path)
                .map_err(|e| context(e, "cannot inspect", dir_path))?;
            if is_link(&dir) {
                return Err(link_refusal(dir_path));
            }
            if !dir.is_dir() {
                return Err(kind_refusal(dir_path, "file", "a directory"));
            }
            match std::fs::symlink_metadata(path) {
                Ok(found) if is_link(&found) => return Err(link_refusal(path)),
                Ok(found) if !found.is_file() => {
                    let kind = if found.is_dir() {
                        "directory"
                    } else {
                        "special file"
                    };
                    return Err(kind_refusal(path, kind, "a regular file"));
                }
                Ok(_) => std::fs::remove_file(path)
                    .map_err(|e| context(e, "cannot remove the unfinished recording", path))?,
                Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                Err(e) => return Err(context(e, "cannot inspect", path)),
            }
            // `create_new` fails on any entry at the name, a link included.
            std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(path)
                .map_err(|e| context(e, "cannot create", path))?;
            Ok(Self {
                out_dir: out_dir.to_path_buf(),
                path: path.to_path_buf(),
            })
        }

        pub(super) fn writer_path(&self) -> &Path {
            &self.path
        }

        pub(super) fn check_in_place(&self, path: &Path) -> io::Result<()> {
            match std::fs::symlink_metadata(&self.path) {
                Ok(found) if !is_link(&found) && found.is_file() => Ok(()),
                _ => Err(io::Error::other(format!(
                    "{} no longer holds the recording this stream created there",
                    path.display()
                ))),
            }
        }

        pub(super) fn commit(&self, final_name: &OsStr, path: &Path) -> io::Result<()> {
            std::fs::rename(&self.path, self.out_dir.join(final_name))
                .map_err(|e| context(e, "cannot move the finished recording out of", path))
        }
    }

    /// A symbolic link, a junction or any other reparse point.
    fn is_link(found: &std::fs::Metadata) -> bool {
        #[cfg(windows)]
        {
            use std::os::windows::fs::MetadataExt;
            /// `FILE_ATTRIBUTE_REPARSE_POINT`
            /// (<https://learn.microsoft.com/en-us/windows/win32/fileio/file-attribute-constants>).
            const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
            found.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
        }
        #[cfg(not(windows))]
        {
            found.file_type().is_symlink()
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
    use tempfile::TempDir;

    const DIR: &str = ".partial";

    fn name() -> &'static OsStr {
        OsStr::new("frontend.ct")
    }

    /// `<out>/.partial/`, made the way an earlier run left it.
    fn partial_dir(out: &Path) -> PathBuf {
        let dir = out.join(DIR);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// Write `bytes` to the partial file the way the trace writer does: by
    /// path, creating and truncating, following whatever it meets.
    fn write_by_path(path: &Path, bytes: &[u8]) {
        use std::io::Write;
        std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(path)
            .unwrap()
            .write_all(bytes)
            .unwrap();
    }

    #[test]
    fn a_leftover_regular_file_is_cleared_and_the_recording_lands_in_place() {
        let out = TempDir::new().unwrap();
        let leftover = partial_dir(out.path()).join(name());
        std::fs::write(&leftover, b"an unfinished recording").unwrap();
        // Held open, so the leftover's inode stays allocated and a removal
        // can be told from a truncation in place (inode numbers are reused).
        let stale = std::fs::File::open(&leftover).unwrap();

        let partial = PartialOutput::create(out.path(), DIR, name()).unwrap();
        assert_eq!(partial.path(), leftover);
        assert_eq!(
            std::fs::metadata(&leftover).unwrap().len(),
            0,
            "the leftover is cleared"
        );
        let stale = stale.metadata().unwrap();
        assert_eq!(stale.nlink(), 0, "the leftover was removed");
        assert_ne!(stale.len(), 0, "not truncated in place");

        write_by_path(partial.writer_path(), b"recording");
        partial.check_in_place().unwrap();
        partial.commit(name()).unwrap();
        assert_eq!(
            std::fs::read(out.path().join(name())).unwrap(),
            b"recording"
        );
        assert!(!leftover.exists());
    }

    #[test]
    fn a_link_at_the_partial_file_is_refused_and_left_alone() {
        let out = TempDir::new().unwrap();
        let elsewhere = TempDir::new().unwrap();
        let precious = elsewhere.path().join("precious");
        std::fs::write(&precious, b"kept").unwrap();
        let link = partial_dir(out.path()).join(name());
        symlink(&precious, &link).unwrap();

        let refusal = PartialOutput::create(out.path(), DIR, name())
            .err()
            .expect("a link at the partial file refuses the stream");
        assert!(refusal.to_string().contains("symbolic link"), "{refusal}");
        assert_eq!(std::fs::read(&precious).unwrap(), b"kept");
        assert_eq!(
            std::fs::read_link(&link).unwrap(),
            precious,
            "the link stays"
        );
    }

    #[test]
    fn a_dangling_link_at_the_partial_file_creates_nothing_where_it_points() {
        let out = TempDir::new().unwrap();
        let elsewhere = TempDir::new().unwrap();
        let target = elsewhere.path().join("would-be-created");
        symlink(&target, partial_dir(out.path()).join(name())).unwrap();

        let refusal = PartialOutput::create(out.path(), DIR, name())
            .err()
            .expect("a dangling link at the partial file refuses the stream");
        assert!(refusal.to_string().contains("symbolic link"), "{refusal}");
        assert!(!target.exists());
    }

    #[test]
    fn a_linked_partial_directory_is_refused_and_what_it_names_is_untouched() {
        let out = TempDir::new().unwrap();
        let elsewhere = TempDir::new().unwrap();
        let precious = elsewhere.path().join(name());
        std::fs::write(&precious, b"kept").unwrap();
        symlink(elsewhere.path(), out.path().join(DIR)).unwrap();

        let refusal = PartialOutput::create(out.path(), DIR, name())
            .err()
            .expect("a linked partial directory refuses the stream");
        assert!(refusal.to_string().contains("symbolic link"), "{refusal}");
        assert_eq!(std::fs::read(&precious).unwrap(), b"kept");
    }

    #[test]
    fn anything_but_a_regular_file_at_the_partial_file_is_refused() {
        let out = TempDir::new().unwrap();
        let dir = partial_dir(out.path());
        let cases: [(&str, &str); 3] = [
            ("a-directory.ct", "directory"),
            ("a-fifo.ct", "FIFO"),
            ("a-socket.ct", "socket"),
        ];
        std::fs::create_dir(dir.join(cases[0].0)).unwrap();
        let fifo = CString::new(dir.join(cases[1].0).as_os_str().as_bytes()).unwrap();
        // SAFETY: a NUL-terminated path.
        assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
        let _socket = std::os::unix::net::UnixListener::bind(dir.join(cases[2].0)).unwrap();

        for (file, kind) in cases {
            // A FIFO with no writer would stall a blocking open: the refusal
            // arriving at all is part of what is checked.
            let refusal = PartialOutput::create(out.path(), DIR, OsStr::new(file))
                .err()
                .unwrap_or_else(|| panic!("a {kind} at the partial file refuses the stream"));
            assert!(refusal.to_string().contains(kind), "{kind}: {refusal}");
            assert!(
                dir.join(file).symlink_metadata().is_ok(),
                "the {kind} stays"
            );
        }
    }

    #[test]
    fn a_partial_directory_others_may_write_is_made_owner_only() {
        let out = TempDir::new().unwrap();
        let dir = partial_dir(out.path());
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o777)).unwrap();

        PartialOutput::create(out.path(), DIR, name()).unwrap();
        let mode = std::fs::metadata(&dir).unwrap().permissions().mode();
        assert_eq!(mode & 0o022, 0, "mode {mode:o}");
    }

    #[test]
    fn a_new_partial_directory_is_owner_only() {
        let out = TempDir::new().unwrap();
        PartialOutput::create(out.path(), DIR, name()).unwrap();
        let mode = std::fs::metadata(out.path().join(DIR))
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o077, 0, "mode {mode:o}");
    }

    #[test]
    fn names_that_leave_the_directory_are_refused() {
        let out = TempDir::new().unwrap();
        for bad in ["..", ".", "a/b.ct", "/abs.ct", ""] {
            assert!(
                PartialOutput::create(out.path(), DIR, OsStr::new(bad)).is_err(),
                "`{bad}`"
            );
            assert!(
                PartialOutput::create(out.path(), bad, name()).is_err(),
                "`{bad}`"
            );
        }
    }

    #[test]
    fn a_replaced_partial_file_is_noticed_before_it_is_finished() {
        let out = TempDir::new().unwrap();
        let partial = PartialOutput::create(out.path(), DIR, name()).unwrap();
        std::fs::remove_file(partial.path()).unwrap();
        std::fs::write(partial.path(), b"another file").unwrap();

        let err = partial.check_in_place().unwrap_err();
        assert!(err.to_string().contains("no longer holds"), "{err}");
        assert!(partial.commit(name()).is_err());
        assert!(!out.path().join(name()).exists());
    }

    #[test]
    fn a_link_at_the_final_name_is_replaced_not_followed() {
        let out = TempDir::new().unwrap();
        let elsewhere = TempDir::new().unwrap();
        let precious = elsewhere.path().join("precious");
        std::fs::write(&precious, b"kept").unwrap();
        symlink(&precious, out.path().join(name())).unwrap();

        let partial = PartialOutput::create(out.path(), DIR, name()).unwrap();
        write_by_path(partial.writer_path(), b"recording");
        partial.commit(name()).unwrap();
        let landed = out.path().join(name());
        assert!(landed.symlink_metadata().unwrap().is_file());
        assert_eq!(std::fs::read(&landed).unwrap(), b"recording");
        assert_eq!(std::fs::read(&precious).unwrap(), b"kept");
    }

    /// The path writers are given reaches the file this process created even
    /// when the partial directory is replaced by a link after it was opened.
    #[cfg(any(target_os = "linux", target_os = "android"))]
    #[test]
    fn the_writer_path_does_not_resolve_the_partial_directory_again() {
        let out = TempDir::new().unwrap();
        let elsewhere = TempDir::new().unwrap();
        let partial = PartialOutput::create(out.path(), DIR, name()).unwrap();
        let moved = out.path().join("moved");
        std::fs::rename(out.path().join(DIR), &moved).unwrap();
        symlink(elsewhere.path(), out.path().join(DIR)).unwrap();

        write_by_path(partial.writer_path(), b"recording");
        partial.check_in_place().unwrap();
        partial.commit(name()).unwrap();
        assert_eq!(
            std::fs::read(out.path().join(name())).unwrap(),
            b"recording"
        );
        assert!(
            std::fs::read_dir(elsewhere.path())
                .unwrap()
                .next()
                .is_none(),
            "nothing is written where the link points"
        );
        assert!(!moved.join(name()).exists());
    }
}
