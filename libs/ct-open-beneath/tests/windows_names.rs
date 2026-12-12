//! On Windows every component `open_beneath` opens beneath the root must be
//! one plain file name there. These run on the Windows lane
//! (`ci/test/windows-rust-components-tests.sh`).
#![cfg(windows)]
#![allow(clippy::unwrap_used, clippy::expect_used)]

use ct_open_beneath::{open_beneath, read_to_string_beneath};
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

/// A fresh directory under the target's temporary directory, holding
/// `root\x\a.sh`, removed by the caller at the end of the test.
fn scratch(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("ct-open-beneath-win-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(dir.join("root").join("x")).unwrap();
    fs::write(dir.join("root").join("x").join("a.sh"), "copy\n").unwrap();
    dir
}

/// The drive the scratch directory is on, as `C:`.
fn drive_of(path: &Path) -> String {
    let text = path.to_string_lossy();
    let text = text.strip_prefix(r"\\?\").unwrap_or(&text);
    text[..2].to_string()
}

/// The relative paths a name in which is not one plain name here: each must
/// be refused as input, never looked up.
fn not_plain_names(drive: &str) -> Vec<String> {
    vec![
        format!(r"x\{drive}\a.sh"),
        format!(r"x\{drive}a.sh"),
        r"x\C:\a.sh".to_string(),
        r"x\z:y\a.sh".to_string(),
        r"x\a.sh:stream".to_string(),
    ]
}

#[test]
fn a_name_that_is_not_one_plain_name_here_is_refused() {
    let dir = scratch("names");
    let root = dir.join("root");
    // The rule, not a missing directory: a plain path through the same
    // directories opens.
    assert_eq!(
        read_to_string_beneath(&root, Path::new(r"x\a.sh")).unwrap(),
        "copy\n"
    );
    for relative in not_plain_names(&drive_of(&dir)) {
        let error =
            open_beneath(&root, Path::new(&relative)).expect_err(&format!("{relative} was opened"));
        assert_eq!(error.kind(), ErrorKind::InvalidInput, "{relative}: {error}");
        // Refused as a name, before anything is opened, not after.
        assert!(
            error.to_string().contains("plain names"),
            "{relative}: {error}"
        );
    }
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_name_windows_reserves_for_a_device_is_refused() {
    let dir = scratch("devices");
    let root = dir.join("root");
    for relative in [r"x\NUL", r"x\nul.txt", r"x\CON", r"x\a.sh.", r"x\a.sh "] {
        let error =
            open_beneath(&root, Path::new(relative)).expect_err(&format!("{relative} was opened"));
        assert_eq!(error.kind(), ErrorKind::InvalidInput, "{relative}: {error}");
        // Refused as a name, before anything is opened, not after.
        assert!(
            error.to_string().contains("plain names"),
            "{relative}: {error}"
        );
    }
    fs::remove_dir_all(&dir).unwrap();
}
