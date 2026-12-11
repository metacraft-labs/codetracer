//! Building a container's LINE-ONLY address space from the container itself.
//!
//! A line-only `.ct` addresses each step with one integer that names one source
//! line. Which `(path_id, line)` it names is the spec's prefix sum over the
//! registered files in file-id order
//! (`codetracer-trace-format-spec/trace-events.md` §"Per-File Contiguous Integer
//! Ranges"), so inverting one needs the container's file count and the size of
//! each file's slot.
//!
//! The file count is in `paths.off`, the offset index of the path interning
//! table. The slot sizes are in `paths.dat` — but only when the container says
//! so: `meta.dat` bit 14 (`FLAG_HAS_LINE_COUNT_TABLE`) makes every record carry
//! its file's `line_count`. Without that bit the container states no sizes at
//! all and the only thing a reader can do is apply the writer's convention of
//! `DEFAULT_LINES_PER_FILE` addresses per file, which is what every line-only
//! trace written before the bit existed relies on.
//!
//! Reading it here rather than taking a caller's number keeps the eager and the
//! lazy step paths, the `linehits.tc` keys and the breakpoint resolution all
//! inverting through the SAME space, built from the same bytes.

use codetracer_trace_writer::line_position::LinePositionSpace;

use super::ctfs_container::CtfsReader;
use super::meta_dat::{FLAG_HAS_LINE_COUNT_TABLE, parse_meta_dat};

/// The `paths.off` record framing: `record_count + 1` little-endian `u64`
/// end-offsets, so the file count is one less than the number of entries.
const OFFSET_ENTRY_BYTES: u64 = 8;

/// How many source paths a container's interning table registers, or `None`
/// when it carries no `paths.off` at all (a legacy container that never wrote
/// the binary interning tables).
pub fn container_path_count(ctfs: &CtfsReader) -> Option<usize> {
    let size = ctfs.file_size("paths.off")?;
    let entries = size / OFFSET_ENTRY_BYTES;
    // A table with `n` records has `n + 1` offsets; anything smaller carries no
    // record at all.
    entries.checked_sub(1).map(|n| n as usize)
}

fn decode_varint(data: &[u8], pos: &mut usize) -> Option<u64> {
    let mut result: u64 = 0;
    let mut shift: u32 = 0;
    loop {
        let byte = *data.get(*pos)?;
        *pos += 1;
        result |= u64::from(byte & 0x7f) << shift;
        if byte & 0x80 == 0 {
            return Some(result);
        }
        shift += 7;
        if shift >= 64 {
            return None;
        }
    }
}

/// The per-file line counts a container RECORDS, or `None` when it records
/// none.
///
/// `None` is not "the files have no lines" — it is "this container states no
/// sizes", which is every trace without `meta.dat` bit 14. The distinction is
/// the point: a caller that cannot tell a recorded size from an assumed one is
/// back to the guess this table exists to remove.
///
/// A record that does not decode, or that states a count of zero, yields `None`
/// for the whole container rather than a partly-real table. A file sized zero
/// would share its base with the next file and the two would be
/// indistinguishable at decode; a table with one made-up entry shifts the base
/// of every file after it. Falling back to the uniform space is the honest
/// outcome — it is what the container would have meant with the bit clear —
/// and it is bounded, whereas a half-recovered table is not.
fn container_line_counts(ctfs: &mut CtfsReader, path_count: usize) -> Option<Vec<u64>> {
    let meta = ctfs.read_file("meta.dat").ok()?;
    let parsed = parse_meta_dat(&meta).ok()?;
    if parsed.flags & FLAG_HAS_LINE_COUNT_TABLE == 0 {
        return None;
    }

    let dat = ctfs.read_file("paths.dat").ok()?;
    let off = ctfs.read_file("paths.off").ok()?;
    if off.len() % 8 != 0 || off.len() / 8 < path_count + 1 {
        return None;
    }

    let end_at = |i: usize| -> u64 {
        let b = &off[i * 8..i * 8 + 8];
        u64::from_le_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]])
    };

    let mut counts = Vec::with_capacity(path_count);
    for i in 0..path_count {
        let start = usize::try_from(end_at(i)).ok()?;
        let end = usize::try_from(end_at(i + 1)).ok()?;
        if start > end || end > dat.len() {
            return None;
        }
        let record = &dat[start..end];
        // `payload_len + payload + line_count` — the same framing as the
        // column-aware Layout A record, without its trailing per-line table.
        let mut pos = 0usize;
        let payload_len = usize::try_from(decode_varint(record, &mut pos)?).ok()?;
        pos = pos.checked_add(payload_len)?;
        if pos > record.len() {
            return None;
        }
        let count = decode_varint(record, &mut pos)?;
        if count == 0 || pos != record.len() {
            return None;
        }
        counts.push(count);
    }
    Some(counts)
}

/// The line-only address space of a container, built from its own path table.
///
/// `None` when the container registers no paths — there is then no space to
/// resolve into, and a caller must report an address as unplaceable rather than
/// invent a file for it.
pub fn container_line_space(ctfs: &mut CtfsReader) -> Option<LinePositionSpace> {
    let count = match container_path_count(ctfs) {
        Some(count) if count > 0 => count,
        _ => return None,
    };
    match container_line_counts(ctfs, count) {
        Some(counts) => Some(LinePositionSpace::from_line_counts(&counts)),
        None => Some(LinePositionSpace::uniform(count)),
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used)]
mod tests {
    use super::*;
    use crate::ctfs_trace_reader::ctfs_container::write_minimal_ctfs;
    use crate::ctfs_trace_reader::meta_dat::{META_DAT_VERSION, MetaDat, serialize_meta_dat};
    use codetracer_trace_writer::line_position::DEFAULT_LINES_PER_FILE;

    /// A `meta.dat` whose flag word is `flags` and that carries nothing else.
    fn meta_with_flags(flags: u16) -> Vec<u8> {
        serialize_meta_dat(&MetaDat {
            version: META_DAT_VERSION,
            flags,
            recording_id: "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb".to_owned(),
            program: "prog".to_owned(),
            args: vec![],
            workdir: "/work".to_owned(),
            recorder_id: "test".to_owned(),
            ext_flags: 0,
            mcr: None,
            replay_launch: None,
            layout_snapshot: None,
            filter_provenance: vec![],
            has_filter_provenance: false,
        })
    }

    fn put_varint(mut value: u64, out: &mut Vec<u8>) {
        loop {
            let byte = (value & 0x7f) as u8;
            value >>= 7;
            if value == 0 {
                out.push(byte);
                return;
            }
            out.push(byte | 0x80);
        }
    }

    /// `paths.dat` and `paths.off` registering `paths` in file-id order. Each
    /// record is `payload_len + payload`, followed by `line_count` when one is
    /// given (the framing `meta.dat` bit 14 announces).
    fn path_table(paths: &[(&str, Option<u64>)]) -> (Vec<u8>, Vec<u8>) {
        let mut dat = Vec::new();
        let mut off = 0u64.to_le_bytes().to_vec();
        for (path, line_count) in paths {
            put_varint(path.len() as u64, &mut dat);
            dat.extend_from_slice(path.as_bytes());
            if let Some(count) = line_count {
                put_varint(*count, &mut dat);
            }
            off.extend_from_slice(&(dat.len() as u64).to_le_bytes());
        }
        (dat, off)
    }

    fn open_container(members: &[(&str, &[u8])]) -> CtfsReader {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("space.ct");
        write_minimal_ctfs(&path, members).unwrap();
        CtfsReader::from_bytes(std::fs::read(&path).unwrap()).unwrap()
    }

    /// With `meta.dat` bit 14 set, every file's slot is the line count its
    /// `paths.dat` record states, so file `k` starts right after the lines of
    /// the files before it.
    #[test]
    fn recorded_line_counts_size_each_file() {
        let meta = meta_with_flags(FLAG_HAS_LINE_COUNT_TABLE);
        let (dat, off) = path_table(&[("/src/a.py", Some(3)), ("/src/b.py", Some(5))]);
        let mut ctfs = open_container(&[("meta.dat", &meta), ("paths.dat", &dat), ("paths.off", &off)]);

        assert_eq!(container_path_count(&ctfs), Some(2));
        let space = container_line_space(&mut ctfs).expect("two registered paths give a space");
        assert_eq!(space.file_count(), 2);
        assert_eq!((space.file_base(0), space.file_size(0)), (Some(0), Some(3)));
        assert_eq!((space.file_base(1), space.file_size(1)), (Some(3), Some(5)));
        assert_eq!(space.total_lines(), 8);
    }

    /// Without bit 14 the container states no sizes, and the space falls back
    /// to the writer's uniform convention of `DEFAULT_LINES_PER_FILE` per file.
    #[test]
    fn without_the_line_count_bit_every_file_gets_the_default_slot() {
        let meta = meta_with_flags(0);
        let (dat, off) = path_table(&[("/src/a.py", None), ("/src/b.py", None)]);
        let mut ctfs = open_container(&[("meta.dat", &meta), ("paths.dat", &dat), ("paths.off", &off)]);

        let space = container_line_space(&mut ctfs).expect("two registered paths give a space");
        assert_eq!(space.file_count(), 2);
        assert_eq!(space.file_base(1), Some(DEFAULT_LINES_PER_FILE));
        assert_eq!(space.total_lines(), 2 * DEFAULT_LINES_PER_FILE);
    }

    /// A recorded count of zero makes the whole table untrustworthy: the space
    /// falls back to the uniform one rather than keep a partly-real table.
    #[test]
    fn a_zero_line_count_falls_back_to_the_uniform_space() {
        let meta = meta_with_flags(FLAG_HAS_LINE_COUNT_TABLE);
        let (dat, off) = path_table(&[("/src/a.py", Some(3)), ("/src/b.py", Some(0))]);
        let mut ctfs = open_container(&[("meta.dat", &meta), ("paths.dat", &dat), ("paths.off", &off)]);

        let space = container_line_space(&mut ctfs).expect("two registered paths give a space");
        assert_eq!(space.total_lines(), 2 * DEFAULT_LINES_PER_FILE);
    }

    /// A container that registers no paths has no space to resolve into.
    #[test]
    fn a_container_without_a_path_table_has_no_space() {
        let meta = meta_with_flags(FLAG_HAS_LINE_COUNT_TABLE);
        let mut ctfs = open_container(&[("meta.dat", &meta)]);
        assert_eq!(container_path_count(&ctfs), None);
        assert!(container_line_space(&mut ctfs).is_none());
    }
}
