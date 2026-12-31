//! The one place that finds a program by its name, for every Rust binary
//! CodeTracer ships. The Nim twin is `src/common/tool_lookup.nim`.
//!
//! The rules are codetracer-pm `spec/Architecture/Path-Handling-Strategy.md`
//! section 3.4. In short: a bare name is looked for in the absolute folders of
//! the search path and nowhere else, never in the working directory. These
//! programs run in projects somebody else prepared, and a file there must not be
//! taken for a tool because of its name. `std::process::Command` given a bare
//! name does not keep to that, so none is handed to it.
//!
//! It lives in this crate because every one of those binaries depends on it, and
//! it has no dependencies either.

use std::env;
use std::ffi::OsStr;
use std::io;
use std::path::{Path, PathBuf};

/// Whether this user may execute the file `path`. The mode bits alone do not say
/// that: they may be somebody else's.
#[cfg(unix)]
fn may_execute(path: &Path) -> bool {
    use std::ffi::{c_char, c_int, CString};
    use std::os::unix::ffi::OsStrExt;
    // `access` of POSIX, declared here so that this crate stays without
    // dependencies. `X_OK` is 1 on Linux, macOS and the BSDs.
    extern "C" {
        fn access(path: *const c_char, mode: c_int) -> c_int;
    }
    const X_OK: c_int = 1;
    let Ok(name) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: `name` is a string that ends with NUL and outlives the call,
    // which only reads it.
    unsafe { access(name.as_ptr(), X_OK) == 0 }
}

#[cfg(not(unix))]
fn may_execute(_path: &Path) -> bool {
    true
}

fn is_executable(path: &Path) -> bool {
    path.metadata().is_ok_and(|metadata| metadata.is_file()) && may_execute(path)
}

/// Whether `command` names a file in some folder, and is not looked up. On
/// Windows `C:tool` does too: it is a file of drive C's current folder.
pub fn has_folder(command: &str) -> bool {
    command.contains('/') || (cfg!(windows) && command.contains(['\\', ':']))
}

/// The absolute path of the tool `name` in the folders of `search_path`. Empty
/// and relative entries mean the working directory or depend on it: skipped.
pub fn find_tool_in(name: &str, search_path: Option<&OsStr>) -> Option<PathBuf> {
    if name.is_empty() || has_folder(name) {
        return None;
    }
    // On Windows from a fixed list, not from `PATHEXT`, which a project's
    // settings could change.
    let file = if cfg!(windows) && !name.to_ascii_lowercase().ends_with(".exe") {
        format!("{name}.exe")
    } else {
        name.to_owned()
    };
    env::split_paths(search_path?)
        .filter(|folder| folder.is_absolute())
        .map(|folder| folder.join(&file))
        .find(|candidate| is_executable(candidate))
}

/// [`find_tool_in`] this process's `PATH`.
pub fn find_tool(name: &str) -> Option<PathBuf> {
    find_tool_in(name, env::var_os("PATH").as_deref())
}

/// A tool that is part of Windows, in the system directory as the operating
/// system reports it: neither `PATH` nor a variable has a say.
#[cfg(windows)]
pub fn system_tool(file: &str) -> Option<PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    #[link(name = "kernel32")]
    extern "system" {
        fn GetSystemDirectoryW(buffer: *mut u16, size: u32) -> u32;
    }
    let mut buffer = [0u16; 260];
    // SAFETY: `buffer` is valid for the number of characters that is given.
    let length = unsafe { GetSystemDirectoryW(buffer.as_mut_ptr(), buffer.len() as u32) } as usize;
    // 0 is a failure, more than the buffer holds the size it would need.
    if length == 0 || length >= buffer.len() {
        return None;
    }
    let tool = PathBuf::from(std::ffi::OsString::from_wide(&buffer[..length])).join(file);
    tool.is_file().then_some(tool)
}

/// What to give to `Command::new` for `command`, which the user typed or this
/// program names itself. One with a folder in it stays as it is written; a bare
/// name is looked up, and one that is not there is an error that names it.
pub fn program_to_start(command: &str) -> io::Result<PathBuf> {
    if has_folder(command) {
        return Ok(PathBuf::from(command));
    }
    find_tool(command).ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::NotFound,
            format!("tool not found: {command}"),
        )
    })
}

/// The program that `setting`, a variable or a key of a configuration, names:
/// an absolute path as it is written, or a bare name looked up. A relative path
/// names another file in every folder and is refused; the message is for the
/// user, and the caller then looks nowhere else.
pub fn configured_tool(setting: &str, value: &str) -> io::Result<PathBuf> {
    if has_folder(value) && !Path::new(value).is_absolute() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "{setting} is set to '{value}', which is not an absolute path. \
                 Set it to the full path of the program."
            ),
        ));
    }
    program_to_start(value)
}
