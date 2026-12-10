//! The recorded program entry: a recording's optional `entry.dat` member,
//! read and validated when a CTFS container is opened.
//!
//! `entry.dat` names the registered call that is the program's entry: its
//! `call_key`, `function_id` and `entry_step`. A recorder writes it when the
//! `<toplevel>` root and its first child cannot say where the program starts,
//! as when the root runs code of its own (an EVM dispatcher, say) before the
//! entry call opens. The format is `codetracer-trace-format-spec`
//! `recorded-entry-identity.md`, whose section "Checked reader and replay"
//! sets the three outcomes this module serves:
//!
//! * absent member: no identity, and replay keeps its legacy entry selection
//!   exactly;
//! * present and valid: the identity, checked against the SAME immutable image
//!   that supplies the calls, functions and steps;
//! * present and malformed: a refusal naming `entry.dat`. A malformed identity
//!   "MUST NOT fall back to legacy selection", so this is an error the caller
//!   has to surface, never an absence.
//!
//! The decoding and the image checks are not reimplemented here. They are the
//! format library's own checked reader, [`RecordedEntryReader`], run over the
//! bytes of the container this crate has already opened, so the two can never
//! disagree about what a valid member is.

use std::error::Error;
use std::fmt;
use std::path::{Path, PathBuf};

use codetracer_trace_reader::recorded_entry_reader::RecordedEntryReader;
pub use codetracer_trace_writer::recorded_entry_identity::RecordedEntryIdentity;

use super::ctfs_container::CtfsReader;

/// The container member that carries the recorded entry identity.
pub const ENTRY_MEMBER: &str = "entry.dat";

/// A recording refused because its `entry.dat` member is present but does not
/// validate: it does not decode, it names a call, function or step that the
/// recording's own call tree does not bind it to, or the streams it has to be
/// checked against cannot be read.
///
/// **Why a type and not a string.** `dap_server::setup` takes a failed
/// [`CTFSTraceReader::open`](super::CTFSTraceReader::open) to mean "not a
/// materialised trace" and tries the replay-worker path next, whose failure
/// names neither the member nor the reason. This refusal must instead end the
/// launch and reach the user, so `setup` recognises it by type and returns it,
/// and `launch_failure_text` delivers its [`Display`](fmt::Display) sentence.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecordedEntryRefusal {
    /// The container refused, when it was opened from a path.
    pub container: Option<PathBuf>,
    /// Why, in the checked reader's own words. It starts with `entry.dat:`
    /// and names the fault (a nonzero reserved field, a truncated varint, an
    /// identity the call tree does not bind, ...).
    pub reader_refusal: String,
}

impl RecordedEntryRefusal {
    pub(crate) fn new(reader_refusal: impl Into<String>) -> Self {
        RecordedEntryRefusal {
            container: None,
            reader_refusal: reader_refusal.into(),
        }
    }

    /// The same refusal, naming the container it was found in.
    pub fn in_container(mut self, container: &Path) -> Self {
        self.container = Some(container.to_path_buf());
        self
    }
}

impl fmt::Display for RecordedEntryRefusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if let Some(container) = &self.container {
            write!(f, "{}: ", container.display())?;
        }
        write!(
            f,
            "the entry call this recording declares in {ENTRY_MEMBER} does not validate, so the \
             recording is refused rather than opened at another entry: {}",
            self.reader_refusal
        )
    }
}

impl Error for RecordedEntryRefusal {}

/// Read and validate the container's recorded entry identity.
///
/// Absent member: `Ok(None)`, at the cost of one directory lookup, so a
/// recording without one opens exactly as before.
///
/// Present member: the format's checked reader validates it over the bytes of
/// THIS container, as `ctfs` serves them. The image is copied out of the
/// reader's own source rather than reopened from a path, which may by now name
/// another file (`recorded-entry-identity.md`: "without reopening a path").
/// The copy lives only for the check. Every failure, including one to read the
/// image, is a [`RecordedEntryRefusal`]: a present member is never treated as
/// absent.
pub fn read_recorded_entry(ctfs: &CtfsReader) -> Result<Option<RecordedEntryIdentity>, RecordedEntryRefusal> {
    if !ctfs.has_file(ENTRY_MEMBER) {
        return Ok(None);
    }
    let image = ctfs
        .owned_image()
        .map_err(|e| RecordedEntryRefusal::new(format!("{ENTRY_MEMBER}: the container image cannot be read: {e}")))?;
    let mut checked = codetracer_ctfs::CtfsReader::from_owned_bytes(image)
        .map_err(|e| RecordedEntryRefusal::new(format!("{ENTRY_MEMBER}: the container does not open: {e}")))?;
    let identity = RecordedEntryReader::recorded_entry(&mut checked).map_err(RecordedEntryRefusal::new)?;
    if identity.is_none() {
        // This crate's directory lists the member and the checked reader's
        // does not: the two readers disagree about one image, and a present
        // member must never read as absent.
        return Err(RecordedEntryRefusal::new(format!(
            "{ENTRY_MEMBER}: the member is listed in the container directory, but the checked reader \
             does not find it"
        )));
    }
    Ok(identity)
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used)]
mod tests {
    use std::path::Path;

    use super::*;
    use crate::ctfs_trace_reader::ctfs_container::write_minimal_ctfs;

    /// A well-formed CTEI v1 record: magic, version 1, reserved 0, then call 1,
    /// function 1, entry step 3.
    const RECORD: &[u8] = b"CTEI\x01\x00\x00\x00\x01\x01\x03";

    fn container(dir: &Path, name: &str, files: &[(&str, &[u8])]) -> CtfsReader {
        let path = dir.join(name);
        write_minimal_ctfs(&path, files).unwrap();
        CtfsReader::open(&path).unwrap()
    }

    #[test]
    fn a_container_without_entry_dat_declares_no_entry() {
        let dir = tempfile::tempdir().unwrap();
        let ctfs = container(
            dir.path(),
            "plain.ct",
            &[("meta.dat", b"meta"), ("steps.dat", b"steps")],
        );
        assert_eq!(read_recorded_entry(&ctfs), Ok(None));
    }

    /// A present member is never read as absent. Empty, undecodable, or
    /// decodable but bound to no call stream, it is refused, by name and with
    /// the checked reader's reason.
    #[test]
    fn a_present_entry_dat_that_does_not_validate_is_refused_by_name() {
        let dir = tempfile::tempdir().unwrap();
        let cases: [(&str, &[u8], &str); 4] = [
            ("empty", b"", "magic"),
            ("bad-magic", b"XXXX\x01\x00\x00\x00\x01\x01\x03", "magic"),
            ("trailing", b"CTEI\x01\x00\x00\x00\x01\x01\x03\x00", "trailing"),
            // Decodes, but the container has no call stream to bind it to.
            ("unbound", RECORD, "call stream"),
        ];
        for (label, member, reason) in cases {
            let ctfs = container(
                dir.path(),
                &format!("{label}.ct"),
                &[("meta.dat", b"meta"), (ENTRY_MEMBER, member)],
            );
            let refusal = read_recorded_entry(&ctfs).expect_err(label);
            assert!(
                refusal.reader_refusal.starts_with("entry.dat: ") && refusal.reader_refusal.contains(reason),
                "{label}: the refusal must name entry.dat and why ({reason}): {refusal}"
            );
            let shown = refusal.to_string();
            assert!(
                shown.contains("declares in entry.dat does not validate") && shown.ends_with(&refusal.reader_refusal),
                "{label}: {shown}"
            );
        }
    }

    #[test]
    fn a_refusal_names_the_container_it_was_found_in() {
        let refusal = RecordedEntryRefusal::new("entry.dat: nonzero reserved field")
            .in_container(Path::new("/recordings/flow/trace.ct"));
        assert_eq!(
            refusal.to_string(),
            "/recordings/flow/trace.ct: the entry call this recording declares in entry.dat does not \
             validate, so the recording is refused rather than opened at another entry: entry.dat: nonzero \
             reserved field"
        );
    }

    /// The image the checked reader validates is the container's own bytes,
    /// whichever source the container was opened with.
    #[test]
    fn the_owned_image_is_the_bytes_of_the_container() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("image.ct");
        write_minimal_ctfs(&path, &[("meta.dat", b"meta"), (ENTRY_MEMBER, RECORD)]).unwrap();
        let bytes = std::fs::read(&path).unwrap();
        for (source, reader) in [
            ("in-memory", CtfsReader::open(&path)),
            ("local file", CtfsReader::open_local_file(&path)),
            ("follow", CtfsReader::open_follow(&path)),
        ] {
            assert_eq!(reader.unwrap().owned_image().unwrap(), bytes, "{source}");
        }
    }
}
