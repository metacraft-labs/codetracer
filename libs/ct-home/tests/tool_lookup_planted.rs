//! A program that lies in the working directory is not taken for a tool, whatever
//! the search path says. One test in a process of its own: it changes the working
//! directory and `PATH`.
#![cfg(unix)]
#![allow(clippy::unwrap_used)]

use ct_home::tool_lookup::{configured_tool, find_tool, program_to_start};
use std::ffi::OsString;
use std::io::ErrorKind;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::{env, fs};

const TOOL: &str = "ct-planted-tool";

fn plant(folder: &Path, says: &str) -> PathBuf {
    fs::create_dir_all(folder).unwrap();
    let file = folder.join(TOOL);
    fs::write(&file, format!("#!/bin/sh\necho {says}\n")).unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o755)).unwrap();
    file
}

fn said(program: impl AsRef<std::ffi::OsStr>) -> String {
    match Command::new(program).output() {
        Ok(output) => String::from_utf8(output.stdout).unwrap().trim().to_owned(),
        Err(_) => String::new(),
    }
}

#[test]
fn a_tool_is_found_in_absolute_folders_only() {
    let root = env::temp_dir().join(format!("ct-tool-lookup-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let project = root.join("project");
    plant(&project, "planted");
    plant(&project.join("tools"), "planted");
    let honest = plant(&root.join("bin"), "honest");
    env::set_current_dir(&project).unwrap();
    let bin = root.join("bin").into_os_string();
    let none = root.join("none").into_os_string();
    let joined = |parts: &[&OsString]| {
        let mut path = OsString::new();
        for (i, part) in parts.iter().enumerate() {
            if i > 0 {
                path.push(":");
            }
            path.push(part);
        }
        path
    };
    let (empty, dot) = (OsString::new(), OsString::from("."));
    let (tools, dot_tools) = (OsString::from("tools"), OsString::from("./tools"));

    for lead in [&dot, &tools, &dot_tools, &empty] {
        for path in [
            joined(&[lead, &none]),
            joined(&[&none, lead, &none]),
            joined(&[&none, lead]),
        ] {
            env::set_var("PATH", &path);
            // The control: without the lookup the planted program does start.
            assert_eq!(said(TOOL), "planted", "control, {path:?}");
            assert_eq!(find_tool(TOOL), None, "{path:?}");
            let refused = program_to_start(TOOL).unwrap_err();
            assert_eq!(refused.kind(), ErrorKind::NotFound);
            assert!(refused.to_string().contains(TOOL));
            assert!(configured_tool("A_SETTING", TOOL).is_err());
        }
        env::set_var("PATH", joined(&[lead, &bin]));
        assert_eq!(said(TOOL), "planted", "control, first entry {lead:?}");
        assert_eq!(find_tool(TOOL).as_deref(), Some(honest.as_path()));
        assert_eq!(said(program_to_start(TOOL).unwrap()), "honest");
    }
    env::remove_var("PATH");
    assert_eq!(find_tool(TOOL), None);

    // What the user typed keeps its folder; what a setting names has to be absolute.
    let typed = format!("./{TOOL}");
    assert_eq!(program_to_start(&typed).unwrap(), Path::new(&typed));
    for relative in [typed.as_str(), "tools/ct-planted-tool", "../bin/x"] {
        let refused = configured_tool("A_SETTING", relative).unwrap_err();
        assert_eq!(refused.kind(), ErrorKind::InvalidInput);
        let text = refused.to_string();
        assert!(
            text.contains("A_SETTING") && text.contains(relative),
            "{text}"
        );
    }
    assert_eq!(
        configured_tool("A_SETTING", honest.to_str().unwrap()).unwrap(),
        honest
    );

    // A folder and a file that cannot be executed are passed over, a link is kept.
    fs::create_dir_all(root.join("folder").join(TOOL)).unwrap();
    let plain = plant(&root.join("plain"), "plain");
    fs::set_permissions(&plain, fs::Permissions::from_mode(0o644)).unwrap();
    fs::create_dir_all(root.join("links")).unwrap();
    symlink(&honest, root.join("links").join(TOOL)).unwrap();
    // Execute bits that are not this user's: `mode & 0o111` would take it. Root may
    // execute it, so there is nothing to see for root.
    let foreign = plant(&root.join("foreign"), "foreign");
    fs::set_permissions(&foreign, fs::Permissions::from_mode(0o611)).unwrap();
    let is_root = fs::metadata("/proc/self").is_ok_and(|me| {
        use std::os::unix::fs::MetadataExt;
        me.uid() == 0
    });
    let last = if is_root { "links" } else { "foreign" };
    let path =
        env::join_paths(["folder", "plain", last, "links"].map(|name| root.join(name))).unwrap();
    env::set_var("PATH", path);
    assert_eq!(find_tool(TOOL), Some(root.join("links").join(TOOL)));

    env::set_current_dir("/").unwrap();
    fs::remove_dir_all(&root).unwrap();
}
