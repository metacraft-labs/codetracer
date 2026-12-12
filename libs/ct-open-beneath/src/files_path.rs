//! Where beneath a trace folder's `files/` directory a recording keeps its
//! copy of a source file, derived from the path it recorded the file at.

use std::path::PathBuf;

/// The path, relative to a trace folder's `files/` directory, of the
/// recording's copy of the source recorded at `recorded`, or `None` when no
/// copy can sit at a place the path names.
///
/// `files/` mirrors a recorded path with its root dropped: the layout the
/// recorders write (`codetracer-shell-recorders`' `ct-shell-trace-writer`,
/// `files_relative_path`) and the Nim reader looks up
/// (`src/common/trace_source_paths.nim`, `stripTraceSourceRoot`):
///
/// | recorded                   | beneath `files/`       |
/// | -------------------------- | ---------------------- |
/// | `/home/u/proj/main.c`      | `home/u/proj/main.c`   |
/// | `C:/Users/u/proj/main.sh`  | `Users/u/proj/main.sh` |
/// | `C:\Users\u\proj\main.sh`  | `Users/u/proj/main.sh` |
/// | `//server/share/x/a.sh`    | `server/share/x/a.sh`  |
/// | `\\server\share\x\a.sh`    | `server/share/x/a.sh`  |
/// | `src/main.nr` (relative)   | `src/main.nr`          |
///
/// A drive (`C:`) and the root are dropped. A UNC path keeps its server and
/// share, so `\\server\share\x\a.sh` and `C:\x\a.sh` have their copies in
/// different places. The DOS device spellings of a drive or UNC path (`\\?\`
/// or `\\.\` before it; `std::fs::canonicalize` returns them on Windows) map
/// like the plain path: `\\?\C:\x\a.sh` to `x/a.sh` and
/// `\\?\UNC\server\share\x\a.sh` to `server/share/x/a.sh`
/// (<https://learn.microsoft.com/en-us/dotnet/standard/io/file-path-formats>).
/// Any other prefix is kept as components, like the rest of the path.
///
/// # The same answer on every host
///
/// The mapping is string manipulation, never `std::path::Path::components`
/// of `recorded`: on Windows the prefix of a UNC path is the whole
/// `\\server\share`, so dropping the prefix drops the server and share too,
/// and on Unix a backslash is not a separator, so a path recorded on Windows
/// and replayed on Linux is a single component there. Both `/` and `\`
/// separate components here, so the answer holds plain names only and
/// names one place beneath `files/` on every host.
///
/// # When there is no place
///
/// `None` for a path with nothing below its root (`""`, `/`, `C:\`), and
/// for a path with a `..` component, so an answer can always be joined onto
/// `files/` without leaving it. A caller that accepts `..` folds it into the
/// component before it first, as the copy's writer resolves it. `.` and
/// empty components are dropped.
///
/// One case depends on the host: every name must be a plain file name there
/// ([`crate::is_plain_name`]). On Windows a drive (`/a/C:/x`), a stream or a
/// device name is not one, so such a path has no place there.
pub fn files_relative_path(recorded: &str) -> Option<PathBuf> {
    let normalized = recorded.replace('\\', "/");
    let below_root = strip_root(&normalized);
    let mut relative = PathBuf::new();
    for name in below_root.split('/') {
        match name {
            "" | "." => {}
            ".." => return None,
            _ => relative.push(name),
        }
    }
    crate::is_plain_relative(&relative).then_some(relative)
}

/// The place beneath `files/` that this host's own path rules give
/// `recorded`: its components with the root dropped, or `None` when the path
/// has a prefix (on Windows a drive or UNC prefix, whose place only
/// [`files_relative_path`] knows: a UNC prefix is the whole `\\server\share`),
/// when nothing is left, or when a name is not a plain name here
/// ([`crate::is_plain_relative`]).
///
/// A second candidate after [`files_relative_path`], for a copy written by a
/// host's path rules rather than the writers' layout: on Unix a backslash is
/// part of a name (`/a/b\c.sh` has its copy at `a/b\c.sh`), where
/// [`files_relative_path`] separates at it.
pub fn host_relative_path(recorded: &std::path::Path) -> Option<PathBuf> {
    use std::path::Component;
    let mut relative = PathBuf::new();
    for component in recorded.components() {
        match component {
            Component::RootDir | Component::CurDir => {}
            Component::Prefix(_) | Component::ParentDir => return None,
            Component::Normal(name) => relative.push(name),
        }
    }
    crate::is_plain_relative(&relative).then_some(relative)
}

/// `path`, with `/` separators only, without a leading drive, or the DOS
/// device prefix of a drive or UNC path. Leading separators are left for
/// [`files_relative_path`] to drop as empty components, so a UNC path keeps
/// its server and share.
fn strip_root(path: &str) -> &str {
    path.strip_prefix("//?/")
        .or_else(|| path.strip_prefix("//./"))
        .and_then(|rest| strip_unc_marker(rest).or_else(|| strip_drive(rest)))
        .or_else(|| strip_drive(path))
        .unwrap_or(path)
}

/// `path` without a leading drive and the root after it (`C:/`).
fn strip_drive(path: &str) -> Option<&str> {
    match path.as_bytes() {
        [letter, b':', b'/', ..] if letter.is_ascii_alphabetic() => Some(&path[3..]),
        _ => None,
    }
}

/// The `server/share/…` of a DOS device path's `UNC/server/share/…`.
fn strip_unc_marker(path: &str) -> Option<&str> {
    let marker = path.get(..4)?;
    marker
        .eq_ignore_ascii_case("UNC/")
        .then(|| &path[marker.len()..])
}

#[cfg(test)]
mod tests {
    use super::{files_relative_path, host_relative_path};
    use std::path::PathBuf;

    fn place(names: &[&str]) -> Option<PathBuf> {
        Some(names.iter().collect())
    }

    #[test]
    fn a_posix_path_drops_its_root() {
        assert_eq!(
            files_relative_path("/home/u/proj/main.c"),
            place(&["home", "u", "proj", "main.c"])
        );
        assert_eq!(
            files_relative_path("//a//b/./c.sh"),
            place(&["a", "b", "c.sh"])
        );
    }

    #[test]
    fn a_relative_path_stays_relative() {
        assert_eq!(
            files_relative_path("src/main.nr"),
            place(&["src", "main.nr"])
        );
        assert_eq!(files_relative_path("./c.sh"), place(&["c.sh"]));
        assert_eq!(
            files_relative_path(r"src\main.nr"),
            place(&["src", "main.nr"])
        );
    }

    #[test]
    fn a_drive_path_drops_the_drive_and_the_root() {
        for recorded in [r"C:\x\a.sh", "C:/x/a.sh", "c:/x/a.sh", r"D:\x/a.sh"] {
            assert_eq!(
                files_relative_path(recorded),
                place(&["x", "a.sh"]),
                "{recorded}"
            );
        }
        assert_eq!(
            files_relative_path("C:/Users/u/proj/main.sh"),
            place(&["Users", "u", "proj", "main.sh"])
        );
    }

    #[test]
    fn a_unc_path_keeps_its_server_and_share() {
        for recorded in [r"\\server\share\x\a.sh", "//server/share/x/a.sh"] {
            assert_eq!(
                files_relative_path(recorded),
                place(&["server", "share", "x", "a.sh"]),
                "{recorded}"
            );
        }
    }

    #[test]
    fn a_dos_device_path_maps_like_the_path_it_names() {
        for recorded in [r"\\?\C:\x\a.sh", r"\\.\C:\x\a.sh"] {
            assert_eq!(
                files_relative_path(recorded),
                place(&["x", "a.sh"]),
                "{recorded}"
            );
        }
        for recorded in [
            r"\\?\UNC\server\share\x\a.sh",
            r"\\?\unc\server\share\x\a.sh",
            r"\\.\UNC\server\share\x\a.sh",
        ] {
            assert_eq!(
                files_relative_path(recorded),
                place(&["server", "share", "x", "a.sh"]),
                "{recorded}"
            );
        }
    }

    #[test]
    fn a_path_naming_nothing_below_its_root_has_no_place() {
        for recorded in ["", "/", "//", "C:/", r"C:\", r"\\?\C:\", r"\\?\UNC\", "."] {
            assert_eq!(files_relative_path(recorded), None, "{recorded:?}");
        }
    }

    #[test]
    fn a_path_with_a_parent_component_has_no_place() {
        for recorded in [
            "/a/../b.sh",
            "../b.sh",
            r"C:\a\..\b.sh",
            r"\\server\..\b.sh",
        ] {
            assert_eq!(files_relative_path(recorded), None, "{recorded}");
        }
    }

    /// The answer only ever holds plain names, so joining it onto `files/`
    /// names a place within `files/`. On Windows that rules out a name that
    /// starts with a drive designator, which is not a file name there.
    #[test]
    fn a_name_that_is_a_drive_on_windows_has_no_place_there() {
        let mapped = files_relative_path("/a/C:/x.sh");
        if cfg!(windows) {
            assert_eq!(mapped, None);
        } else {
            assert_eq!(mapped, place(&["a", "C:", "x.sh"]));
        }
        assert_eq!(files_relative_path("/a/x:y.sh").is_some(), !cfg!(windows));
    }

    #[test]
    fn the_host_rules_place_drops_the_root_and_keeps_plain_names() {
        use std::path::Path;
        assert_eq!(
            host_relative_path(Path::new("/home/u/main.c")),
            place(&["home", "u", "main.c"])
        );
        assert_eq!(
            host_relative_path(Path::new("src/./a.sh")),
            place(&["src", "a.sh"])
        );
        assert_eq!(host_relative_path(Path::new("/a/../b.sh")), None);
        assert_eq!(host_relative_path(Path::new("/")), None);
        assert_eq!(host_relative_path(Path::new("")), None);
    }

    #[cfg(unix)]
    #[test]
    fn on_unix_the_host_rules_place_keeps_a_backslash_in_a_name() {
        use std::path::Path;
        assert_eq!(
            host_relative_path(Path::new(r"/proj/odd\name.sh")),
            place(&["proj", r"odd\name.sh"])
        );
        assert_eq!(
            files_relative_path(r"/proj/odd\name.sh"),
            place(&["proj", "odd", "name.sh"])
        );
    }

    #[cfg(windows)]
    #[test]
    fn on_windows_a_prefixed_path_has_no_host_rules_place() {
        use std::path::Path;
        for recorded in [r"\\server\share\x\a.sh", r"C:\x\a.sh", r"\\?\C:\x\a.sh"] {
            assert_eq!(host_relative_path(Path::new(recorded)), None, "{recorded}");
        }
    }
}
