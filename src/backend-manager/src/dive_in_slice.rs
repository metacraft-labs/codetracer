//! Which slice of a split recording a dive-in link opens.
//!
//! A recording made with `--split` is stored as slices, each a CTFS container
//! that replays on its own from the checkpoint it starts at, and the replay
//! opens exactly one container: the `trace.ct` of the directory it is given.
//! A dive-in fetch writes every slice into the recording's cache directory
//! ([`crate::observability_fetch`]), but the first slice alone at `trace.ct`,
//! so before this module every link to a split recording opened its first
//! slice, and a position in a later slice (the span the link names) could not
//! be reached: the replay refuses a geid past its container's last event.
//!
//! The fetch therefore opens the slice that holds the link's position, found
//! from what the link carries and never guessed:
//!
//! * an event link names its slice (`ct.mcr.slice_index`, the recording
//!   manifest's `sliceIndex`): that slice, which must be one of the
//!   manifest's;
//! * a span link names a span (`trace_id`, `span_id`): the slice whose
//!   correlation index (`corrmark.ns`) holds it. Each slice of an indexed
//!   recording carries the index entries of its own events only, and a slice
//!   holding none carries an empty index, which answers "not here"; a span
//!   whose start and end fall in different slices is held by both, and the
//!   slice holding its start is opened, as the link's position is the span's
//!   start. When no slice holds the span, or no slice carries an index, the
//!   fetch fails naming why: opening the first slice instead would put the
//!   caller somewhere the link does not point;
//! * a link that names no position (a recording link) opens the recording's
//!   start, its lowest-indexed slice.
//!
//! The chosen slice is served from a per-slice directory of the cache entry,
//! `slices/<sliceIndex>/`, holding the slice as `trace.ct` and the
//! recording's file objects at `cas/files/<2 hex>/<32 hex>` beside it, where
//! the replay looks for them. Both are hard links into the cache entry (a copy
//! where the file system refuses one), so a second slice costs no space.
//! The first slice stays at the entry's own `trace.ct`, so a link to it opens
//! the entry directory, as before.
//!
//! Positions outside the opened slice stay out of reach of that session: the
//! replay seeks within one container. A link to another slice opens that one.

use std::path::{Path, PathBuf};

use codetracer_ctfs::CtfsReader;
use codetracer_trace_writer::corrmark::{CORRMARK_FILE_NAME, CorrelationIndex, MARKER_FLAG_EXIT};
use serde::{Deserialize, Serialize};

/// The cache entry's record of which file holds which MCR slice, written by
/// the fetch. A complete entry without it predates this module and is fetched
/// again.
pub const SLICES_METADATA_FILE: &str = "slices.json";

/// The directory of an entry's per-slice views, `slices/<sliceIndex>/`.
pub const SLICE_VIEWS_DIR: &str = "slices";

/// Marks a per-slice view as complete; a view without it is rebuilt.
const VIEW_COMPLETE_MARKER: &str = ".complete";

/// One MCR slice of a fetched recording: its `sliceIndex` in the recording
/// manifest, and the name of the file holding it in the cache entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SliceFile {
    #[serde(rename = "sliceIndex")]
    pub slice_index: u32,
    pub file: String,
}

/// Where a dive-in link points inside its recording.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LinkPosition {
    /// An event link: the slice the link names.
    Slice(u32),
    /// A span link: the span the link names, as hex ids.
    Span { trace_id: String, span_id: String },
    /// A link that names no point in the recording: its start.
    Start,
}

/// Writes `slices` as the entry's [`SLICES_METADATA_FILE`].
pub fn write_slices_metadata(dir: &Path, slices: &[SliceFile]) -> Result<(), String> {
    let path = dir.join(SLICES_METADATA_FILE);
    let json = serde_json::to_vec(slices).map_err(|e| format!("serialise slice list: {e}"))?;
    std::fs::write(&path, json).map_err(|e| format!("write {}: {e}", path.display()))
}

/// Reads the entry's [`SLICES_METADATA_FILE`]; `None` when there is none
/// (an entry written before it existed).
pub fn read_slices_metadata(dir: &Path) -> Result<Option<Vec<SliceFile>>, String> {
    let path = dir.join(SLICES_METADATA_FILE);
    let bytes = match std::fs::read(&path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("read {}: {e}", path.display())),
    };
    let slices: Vec<SliceFile> =
        serde_json::from_slice(&bytes).map_err(|e| format!("parse {}: {e}", path.display()))?;
    // The names come from this process's own fetch, but the cache is a
    // directory anyone with the user's rights can write: never follow one
    // out of the entry.
    for slice in &slices {
        if !is_plain_file_name(&slice.file) {
            return Err(format!(
                "{} names a file outside its entry: {:?}",
                path.display(),
                slice.file
            ));
        }
    }
    Ok(Some(slices))
}

fn is_plain_file_name(name: &str) -> bool {
    !name.is_empty() && name != "." && name != ".." && !name.contains(['/', '\\'])
}

/// The slice of `slices` (the MCR slices of the recording cached in `dir`)
/// that holds `position`, or `None` when the recording has at most one slice
/// and there is nothing to choose. An error names why no slice can be
/// chosen.
pub fn choose_slice(
    dir: &Path,
    slices: &[SliceFile],
    position: &LinkPosition,
) -> Result<Option<SliceFile>, String> {
    if slices.len() <= 1 {
        return Ok(None);
    }
    let mut ordered: Vec<&SliceFile> = slices.iter().collect();
    ordered.sort_by_key(|slice| slice.slice_index);
    match position {
        LinkPosition::Start => Ok(Some(ordered[0].clone())),
        LinkPosition::Slice(index) => ordered
            .iter()
            .find(|slice| slice.slice_index == *index)
            .map(|slice| Some((*slice).clone()))
            .ok_or_else(|| {
                format!(
                    "the dive-in link names slice {index}, which is not one of the recording's {} slices",
                    slices.len()
                )
            }),
        LinkPosition::Span { trace_id, span_id } => {
            let trace = hex_id::<16>(trace_id).ok_or_else(|| format!("the dive-in link's trace_id is not 32 hex digits: {trace_id:?}"))?;
            let span = hex_id::<8>(span_id).ok_or_else(|| format!("the dive-in link's span_id is not 16 hex digits: {span_id:?}"))?;
            find_span_slice(dir, &ordered, &trace, &span).map(Some)
        }
    }
}

/// What one slice's correlation index says about a span.
enum SpanHolding {
    /// The slice carries no correlation index: it cannot say.
    NotIndexed,
    /// The index holds no marker of the span.
    No,
    /// The index holds a marker of the span; `true` when one is its start.
    Yes { start: bool },
}

fn find_span_slice(
    dir: &Path,
    ordered: &[&SliceFile],
    trace: &[u8; 16],
    span: &[u8; 8],
) -> Result<SliceFile, String> {
    let mut indexed = 0usize;
    let mut holding_end: Option<&SliceFile> = None;
    for slice in ordered {
        match span_holding(&dir.join(&slice.file), trace, span)
            .map_err(|e| format!("slice {} ({}): {e}", slice.slice_index, slice.file))?
        {
            SpanHolding::NotIndexed => {}
            SpanHolding::No => indexed += 1,
            // The lowest-indexed slice holding the span's start: the link's
            // position.
            SpanHolding::Yes { start: true } => return Ok((*slice).clone()),
            SpanHolding::Yes { start: false } => {
                indexed += 1;
                holding_end.get_or_insert(slice);
            }
        }
    }
    // Only the span's end is recorded (its start is before the recording):
    // the slice holding that is the only place the link can open.
    if let Some(slice) = holding_end {
        return Ok(slice.clone());
    }
    if indexed == 0 {
        Err(format!(
            "none of the recording's {} slices carries a correlation index, so the slice holding the link's span cannot be found",
            ordered.len()
        ))
    } else {
        Err(format!(
            "no slice of the recording holds the link's span (searched {} slices)",
            ordered.len()
        ))
    }
}

fn span_holding(path: &Path, trace: &[u8; 16], span: &[u8; 8]) -> Result<SpanHolding, String> {
    let mut reader =
        CtfsReader::open(path).map_err(|e| format!("not a readable CTFS container: {e:?}"))?;
    if !reader
        .list_files()
        .iter()
        .any(|name| name == CORRMARK_FILE_NAME)
    {
        return Ok(SpanHolding::NotIndexed);
    }
    let image = reader
        .read_file(CORRMARK_FILE_NAME)
        .map_err(|e| format!("{CORRMARK_FILE_NAME}: {e:?}"))?;
    let index = CorrelationIndex::open(image).map_err(|e| format!("{CORRMARK_FILE_NAME}: {e}"))?;
    let markers = index
        .lookup_span(trace, span)
        .map_err(|e| format!("{CORRMARK_FILE_NAME}: {e}"))?;
    Ok(if markers.is_empty() {
        SpanHolding::No
    } else {
        SpanHolding::Yes {
            start: markers.iter().any(|m| m.flags & MARKER_FLAG_EXIT == 0),
        }
    })
}

/// `N` bytes from exactly `2 * N` hex digits (either case), as span and
/// trace ids are written in links (W3C Trace Context §3.2.2).
fn hex_id<const N: usize>(hex: &str) -> Option<[u8; N]> {
    if hex.len() != 2 * N {
        return None;
    }
    let mut out = [0u8; N];
    for (i, pair) in hex.as_bytes().chunks(2).enumerate() {
        let digit = |c: u8| (c as char).to_digit(16).map(|d| d as u8);
        out[i] = (digit(pair[0])? << 4) | digit(pair[1])?;
    }
    Some(out)
}

/// The directory serving `slice` of the recording cached in `dir`:
/// `slices/<sliceIndex>/` with the slice as `trace.ct` and every file object
/// of the entry (`file_objects`, relative paths) beside it. Built on first use
/// in a temporary directory and renamed into place, so a reader never sees a
/// partial one.
pub fn slice_view(
    dir: &Path,
    slice: &SliceFile,
    file_objects: &[String],
) -> Result<PathBuf, String> {
    let views = dir.join(SLICE_VIEWS_DIR);
    let view = views.join(slice.slice_index.to_string());
    if view.join(VIEW_COMPLETE_MARKER).is_file() {
        return Ok(view);
    }
    std::fs::create_dir_all(&views).map_err(|e| format!("create {}: {e}", views.display()))?;
    if view.exists() {
        // Left by an interrupted build before the rename was atomic, or
        // damaged: rebuild it.
        std::fs::remove_dir_all(&view)
            .map_err(|e| format!("remove incomplete {}: {e}", view.display()))?;
    }
    let staging = views.join(format!(
        ".{}-{}-{}",
        slice.slice_index,
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    ));
    let built = build_view(dir, &staging, slice, file_objects).and_then(|()| {
        match std::fs::rename(&staging, &view) {
            Ok(()) => Ok(()),
            // Another fetch of the same link built it first: use theirs.
            Err(_) if view.join(VIEW_COMPLETE_MARKER).is_file() => Ok(()),
            Err(e) => Err(format!(
                "rename {} to {}: {e}",
                staging.display(),
                view.display()
            )),
        }
    });
    if staging.exists() {
        let _ = std::fs::remove_dir_all(&staging);
    }
    built.map(|()| view)
}

fn build_view(
    dir: &Path,
    staging: &Path,
    slice: &SliceFile,
    file_objects: &[String],
) -> Result<(), String> {
    std::fs::create_dir_all(staging).map_err(|e| format!("create {}: {e}", staging.display()))?;
    link_or_copy(&dir.join(&slice.file), &staging.join("trace.ct"))?;
    for relative in file_objects {
        let target = staging.join(relative);
        if let Some(parent) = target.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("create {}: {e}", parent.display()))?;
        }
        link_or_copy(&dir.join(relative), &target)?;
    }
    std::fs::write(staging.join(VIEW_COMPLETE_MARKER), b"ok")
        .map_err(|e| format!("write view marker: {e}"))
}

/// A hard link of `from` at `to`, or a copy where the file system has none.
fn link_or_copy(from: &Path, to: &Path) -> Result<(), String> {
    if std::fs::hard_link(from, to).is_ok() {
        return Ok(());
    }
    std::fs::copy(from, to)
        .map(|_| ())
        .map_err(|e| format!("copy {} to {}: {e}", from.display(), to.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_ids_are_exactly_their_length() {
        assert_eq!(hex_id::<2>("0aFf"), Some([0x0a, 0xff]));
        assert_eq!(hex_id::<2>("0aF"), None);
        assert_eq!(hex_id::<2>("0aFg"), None);
    }

    #[test]
    fn a_slice_list_naming_a_path_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        write_slices_metadata(
            dir.path(),
            &[SliceFile {
                slice_index: 0,
                file: "../elsewhere.ct".to_string(),
            }],
        )
        .unwrap();
        assert!(read_slices_metadata(dir.path()).is_err());
        std::fs::remove_file(dir.path().join(SLICES_METADATA_FILE)).unwrap();
        assert_eq!(read_slices_metadata(dir.path()).unwrap(), None);
    }

    #[test]
    fn an_unknown_slice_index_is_refused_and_one_slice_needs_no_choice() {
        let dir = tempfile::tempdir().unwrap();
        let slices = vec![
            SliceFile {
                slice_index: 0,
                file: "trace.ct".to_string(),
            },
            SliceFile {
                slice_index: 1,
                file: "b.bin".to_string(),
            },
        ];
        let err = choose_slice(dir.path(), &slices, &LinkPosition::Slice(7)).unwrap_err();
        assert!(err.contains("slice 7"), "{err}");
        assert_eq!(
            choose_slice(dir.path(), &slices[..1], &LinkPosition::Slice(7)).unwrap(),
            None
        );
        assert_eq!(
            choose_slice(dir.path(), &slices, &LinkPosition::Start).unwrap(),
            Some(slices[0].clone())
        );
    }
}
