//! What counts as one plain file name beneath a root, on this host.

use std::ffi::OsStr;
use std::path::{Component, Path};

/// Whether `name` is one plain file name on this host: a path of exactly one
/// normal component, itself.
///
/// [`std::path::Path::components`] parses a prefix only at the start of a
/// path, so a name in the middle of a path is a normal component whatever it
/// holds. On Windows such a name can still be a drive (`C:`, `C:x`), which
/// is not a name within the directory, so it is checked on its own. Windows
/// also gives a name with a `:` (a drive or a stream), a name it reserves
/// for a device (`NUL`, `CON`, `COM1`, …, with any extension) and a name
/// ending in a `.` or a space (which it trims) a meaning other than that
/// file in the directory
/// (<https://learn.microsoft.com/en-us/windows/win32/fileio/naming-a-file>),
/// so none is a plain name there. On other hosts every normal component is a
/// plain name.
pub fn is_plain_name(name: &OsStr) -> bool {
    let mut components = Path::new(name).components();
    let one_normal = matches!(
        (components.next(), components.next()),
        (Some(Component::Normal(only)), None) if only == name
    );
    one_normal && !reserved_on_this_host(name)
}

/// Whether `relative` is a non-empty path of plain names only
/// ([`is_plain_name`]), so it names a place beneath any root it is joined to.
pub fn is_plain_relative(relative: &Path) -> bool {
    let mut any = false;
    for component in relative.components() {
        match component {
            Component::Normal(name) if is_plain_name(name) => any = true,
            _ => return false,
        }
    }
    any
}

#[cfg(windows)]
fn reserved_on_this_host(name: &OsStr) -> bool {
    let bytes = name.as_encoded_bytes();
    if bytes.contains(&b':') || matches!(bytes.last(), Some(b'.' | b' ')) {
        return true;
    }
    let text = name.to_string_lossy();
    let text = text.as_ref();
    // A device name is reserved with any extension, and Windows ignores
    // trailing spaces and dots before matching it.
    let stem = text.split('.').next().unwrap_or(text).trim_end_matches(' ');
    let upper = stem.to_ascii_uppercase();
    matches!(
        upper.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) || ["COM", "LPT"].iter().any(|device| {
        upper.strip_prefix(device).is_some_and(|n| {
            matches!(
                n,
                "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"
            )
        })
    })
}

#[cfg(not(windows))]
fn reserved_on_this_host(_name: &OsStr) -> bool {
    false
}

#[cfg(test)]
mod tests {
    use super::{is_plain_name, is_plain_relative};
    use std::ffi::OsStr;
    use std::path::Path;

    #[test]
    fn a_plain_relative_path_has_plain_names_only() {
        assert!(is_plain_relative(Path::new("x/a.sh")));
        assert!(!is_plain_relative(Path::new("")));
        assert!(!is_plain_relative(Path::new("/x/a.sh")));
        assert!(!is_plain_relative(Path::new("x/../a.sh")));
        assert!(!is_plain_relative(Path::new("./x")));
        assert!(is_plain_name(OsStr::new("a.sh")));
        assert!(!is_plain_name(OsStr::new("x/a.sh")));
        assert!(!is_plain_name(OsStr::new("..")));
    }

    #[cfg(windows)]
    #[test]
    fn on_windows_a_drive_a_stream_or_a_device_is_not_a_plain_name() {
        for name in [
            "C:", "C:x", "z:y", "a.sh:s", "NUL", "nul.txt", "CON", "com1", "LPT9.log", "AUX .x",
            "conin$", "a.sh.", "a.sh ", "COM¹",
        ] {
            assert!(!is_plain_name(OsStr::new(name)), "{name}");
        }
        for name in ["a.sh", "console", "com10", "nul_x", "CONFIG"] {
            assert!(is_plain_name(OsStr::new(name)), "{name}");
        }
        assert!(!is_plain_relative(Path::new(r"x\C:\a.sh")));
    }

    #[cfg(unix)]
    #[test]
    fn on_unix_every_normal_component_is_a_plain_name() {
        for name in ["C:", "C:x", "a.sh:s", "NUL", "con", r"a\b"] {
            assert!(is_plain_name(OsStr::new(name)), "{name}");
        }
    }
}
