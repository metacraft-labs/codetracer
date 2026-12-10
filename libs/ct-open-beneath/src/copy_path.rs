//! Where beneath a copy root a recording keeps its copy of a source.
//!
//! A recording's copies of its sources sit beneath a copy root (a trace
//! folder's `files/`) at the recorded path with its root removed:
//! `/home/u/proj/main.c` is copied to `files/home/u/proj/main.c`. The two
//! Rust read sides, backend-manager's MCP `read_source_file` and db-backend's
//! reads of a recording's own copies, look a copy up through
//! [`copy_relative_path`], so they agree with each other and with the
//! writers on every host.

use std::path::{Component, Path, PathBuf};

/// The path, relative to a copy root, at which a recording keeps its copy of
/// the source it recorded at `recorded`, or `None` when `recorded` names no
/// place beneath the root.
///
/// The mapping reads the path's text only, so it gives the same answer on
/// every host, whichever OS recorded the path:
///
/// - a backslash separates components, like a slash;
/// - the root is removed: the leading separators of a POSIX path, and the
///   drive (a letter and a colon) with the root after it of a Windows path,
///   so `/home/u/a.sh` maps to `home/u/a.sh`, and `C:/Users/u/a.sh` and
///   `C:\Users\u\a.sh` to `Users/u/a.sh`;
/// - a UNC path keeps its server and share: `//server/share/x/a.sh` and
///   `\\server\share\x\a.sh` map to `server/share/x/a.sh`;
/// - a relative path stays relative;
/// - empty and `.` components are dropped.
///
/// That is where the shell recorders' trace writer copies a source
/// (`files_relative_path` in `ct-shell-trace-writer`), and where the
/// frontend looks for it (`stripTraceSourceRoot` in
/// `src/common/trace_source_paths.nim`). `std::path` cannot give this
/// answer, because it parses a path by the rules of the host it runs on: on
/// Linux `C:\x\a.sh` is a single file name and `C:` in `C:/x/a.sh` an
/// ordinary directory, and on Windows the prefix of a UNC path is the whole
/// `\\server\share`, so a walk that drops the prefix loses the server and
/// the share (<https://learn.microsoft.com/en-us/dotnet/standard/io/file-path-formats>).
///
/// A backslash always separates, as in the frontend: a path does not say
/// which host recorded it, and a Windows host lays a copy out by the
/// backslashes in its path. The writer keeps a backslash in a POSIX path as
/// part of a file name, so the copy of a POSIX source whose file name holds a
/// backslash is not found by this mapping.
///
/// `None`, so that no copy is looked up, for a path that:
///
/// - has a `..` component. Where its copy lies depends on resolving the `..`
///   first; a caller that accepts such a path resolves it before mapping
///   (db-backend's `resolve_dot_segments`), and this mapping never returns a
///   path that climbs out of the root;
/// - is relative to a drive's current directory (`C:x`, `C:`), which a
///   recording does not capture (the shell recorders' writer copies no such
///   path either);
/// - names nothing beneath the root (an empty path, `/`, `C:/`);
/// - has a component this host does not read as one plain file name: on
///   Windows a `C:` inside the path (`/x/C:/a.sh`) is a drive. A copy cannot
///   have such a name on that host, and elsewhere `C:` is a plain name.
///
/// So the path returned consists of [`Component::Normal`] components only,
/// and joined onto a root it names a place beneath that root.
pub fn copy_relative_path(recorded: &str) -> Option<PathBuf> {
    let normalized = recorded.replace('\\', "/");
    let rooted: &str = match normalized.as_bytes() {
        [drive, b':', rest @ ..] if drive.is_ascii_alphabetic() => {
            if rest.first() != Some(&b'/') {
                return None;
            }
            // The drive letter and colon are ASCII, so byte 2 is a char
            // boundary; the root after them goes with the leading separators.
            &normalized[2..]
        }
        _ => &normalized,
    };

    let mut relative = PathBuf::new();
    for component in rooted.split('/') {
        match component {
            "" | "." => {}
            ".." => return None,
            name if is_one_normal_component(name) => relative.push(name),
            _ => return None,
        }
    }
    (!relative.as_os_str().is_empty()).then_some(relative)
}

/// Whether this host reads `name` as exactly one normal path component, so
/// pushing it onto a path descends one directory and cannot re-root it.
fn is_one_normal_component(name: &str) -> bool {
    let mut components = Path::new(name).components();
    matches!(
        (components.next(), components.next()),
        (Some(Component::Normal(_)), None)
    )
}

/// These tests hold on every host: the mapping reads the text only.
#[cfg(test)]
mod tests {
    use super::copy_relative_path;
    use std::path::{Component, PathBuf};

    fn mapped(recorded: &str) -> Option<PathBuf> {
        copy_relative_path(recorded)
    }

    fn path(components: &[&str]) -> Option<PathBuf> {
        Some(components.iter().collect())
    }

    #[test]
    fn a_posix_path_loses_its_root() {
        assert_eq!(
            mapped("/home/u/proj/main.c"),
            path(&["home", "u", "proj", "main.c"])
        );
        assert_eq!(mapped("//a//b/./c.sh"), path(&["a", "b", "c.sh"]));
    }

    /// On a POSIX host a colon is a plain file-name character anywhere but
    /// in a leading drive.
    #[cfg(unix)]
    #[test]
    fn a_colon_inside_the_path_is_part_of_a_name_on_posix() {
        assert_eq!(mapped("/a/x:y.sh"), path(&["a", "x:y.sh"]));
        assert_eq!(mapped("/x/C:/a.sh"), path(&["x", "C:", "a.sh"]));
    }

    /// On Windows a letter and a colon inside the path is a drive, which no
    /// copy can be named.
    #[cfg(windows)]
    #[test]
    fn a_drive_inside_the_path_names_no_copy_on_windows() {
        assert_eq!(mapped("/a/x:y.sh"), None);
        assert_eq!(mapped("/x/C:/a.sh"), None);
    }

    #[test]
    fn a_drive_path_loses_its_drive_and_root() {
        assert_eq!(
            mapped("C:/Users/u/proj/main.sh"),
            path(&["Users", "u", "proj", "main.sh"])
        );
        assert_eq!(mapped(r"C:\x\a.sh"), path(&["x", "a.sh"]));
        assert_eq!(mapped("c:/x/a.sh"), path(&["x", "a.sh"]));
        assert_eq!(mapped(r"D:\a/b\c.sh"), path(&["a", "b", "c.sh"]));
        assert_eq!(mapped(r"C:\\x\a.sh"), path(&["x", "a.sh"]));
    }

    #[test]
    fn a_unc_path_keeps_its_server_and_share() {
        for unc in [
            "//server/share/x/a.sh",
            r"\\server\share\x\a.sh",
            r"\\server/share\x/a.sh",
        ] {
            assert_eq!(
                mapped(unc),
                path(&["server", "share", "x", "a.sh"]),
                "{unc:?}"
            );
        }
    }

    #[test]
    fn a_relative_path_stays_relative() {
        assert_eq!(mapped("lib/a.sh"), path(&["lib", "a.sh"]));
        assert_eq!(mapped("./a.sh"), path(&["a.sh"]));
        assert_eq!(mapped(r"lib\a.sh"), path(&["lib", "a.sh"]));
        // A colon after more than one letter is not a drive.
        assert_eq!(mapped("ab:/a.sh"), path(&["ab:", "a.sh"]));
    }

    #[test]
    fn a_backslash_always_separates() {
        // Also in a POSIX path, where the writer would keep it in the name.
        assert_eq!(mapped(r"/a/b\c.sh"), path(&["a", "b", "c.sh"]));
    }

    #[test]
    fn a_path_that_names_no_place_beneath_the_root_has_none() {
        for recorded in [
            "",
            "/",
            "//",
            r"\\",
            "C:/",
            r"C:\",
            "C:",
            "C:x",
            r"C:x\a.sh",
            "/a/../b.sh",
            "../a.sh",
            "a/..",
            r"C:\..\a.sh",
            r"\\server\share\..\x",
        ] {
            assert_eq!(mapped(recorded), None, "{recorded:?}");
        }
    }

    #[test]
    fn a_mapped_path_stays_beneath_the_root() {
        for recorded in [
            r"\\?\C:\x\a.sh",
            r"\\.\C:\x\a.sh",
            "/x/C:/a.sh",
            "/x/C:a.sh",
            "C:/x/D:/a.sh",
            "//server/share/x",
            "/a/x:y.sh",
            "res://scene.gd",
            "<unknown>",
        ] {
            let Some(relative) = mapped(recorded) else {
                continue;
            };
            assert!(
                relative
                    .components()
                    .all(|c| matches!(c, Component::Normal(_))),
                "{recorded:?} -> {relative:?}"
            );
            assert!(
                PathBuf::from("root").join(&relative).starts_with("root"),
                "{recorded:?} -> {relative:?}"
            );
        }
    }
}
