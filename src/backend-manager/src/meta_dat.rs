//! Pure-Rust reader for CTFS `meta.dat` payloads, vendored for the
//! backend-manager so it can extract per-trace metadata without depending
//! on the heavier `codetracer_trace_types`/`replay-server` crates.
//!
//! The wire format is the layout introduced in M-REC-1 and pinned by
//! M-REC-1.5: pre-1.0, no backcompat for superseded versions.  The canonical
//! reference parser is in
//! `codetracer/src/db-backend/src/ctfs_trace_reader/meta_dat.rs`; the two
//! implementations stay byte-compatible by construction (they both
//! follow the spec in `codetracer-trace-format-spec/internal-files.md`).
//!
//! Only a subset of the full meta.dat surface that backend-manager needs
//! is decoded:
//! - `recording_id`
//! - `program`, `args`, `workdir`
//! - `MCR.total_events` (when present)
//!
//! The CTFS container reader here is also a minimal subset: enough to
//! read an internal file (`meta.dat`, and the `paths.dat` / `paths.off`
//! interning table that is a trace's only list of source paths) out of a
//! version 5 `.ct` archive.  The full
//! CTFS reader lives in `db-backend`; we don't want to drag it in just to
//! pull one file out of one container.

use std::error::Error;
use std::fmt;
// std::path::Path is only referenced by the #[cfg(test)] helpers
// (`write_minimal_ctfs` etc. at the bottom of this file); gating the
// import the same way keeps non-test clippy clean.
#[cfg(test)]
use std::path::Path;

// ── meta.dat constants ───────────────────────────────────────────────────

/// Magic bytes identifying a `meta.dat` payload: ASCII "CTMD".
pub const META_DAT_MAGIC: [u8; 4] = [0x43, 0x54, 0x4D, 0x44];

/// Canonical meta.dat format version: v7 (no path list after
/// `recorder_id`; `flags_ext` always present; `events.dat` kinds 0-23).
///
/// Pre-1.0, CodeTracer enforces a strict no-backcompat policy on the
/// trace format: every recorder is required to track the current
/// `meta.dat` version, and old fixtures must be regenerated whenever
/// the version is bumped.  See
/// `codetracer-specs/Refactoring-Plans/Recording-Identifier-Migration.md`
/// § 3 and the M-REC-1 / M-REC-1.5 milestones for the rationale.
///
/// Concretely this means [`SUPPORTED_META_DAT_VERSIONS`] holds no version
/// before [`META_DAT_VERSION`]; any older payload encountered in the wild is a
/// stale build artefact (e.g. an out-of-date
/// `libcodetracer_trace_writer.a` static library) and must be
/// rebuilt rather than worked around at the reader.
///
/// This number must equal the db-backend's
/// `ctfs_trace_reader::meta_dat::META_DAT_VERSION` and the Nim writer's
/// `MetaDatVersion`.  The three read the same containers, so a number
/// that moves in one place and not the others turns "this recording is
/// too old" into "this tool is too old" for exactly the recordings the
/// others open — a v4 recording would open in the debugger and be
/// refused by `ct trace info` on the same file.
pub const META_DAT_VERSION: u16 = 7;

/// The set of `meta.dat` versions this parser accepts on read: version 7
/// alone.
///
/// Versions 5 and below wrote a path list after `recorder_id`, where
/// versions 6 and 7 have the flag-gated blocks, so neither can be read as the
/// other. Version 7 has version 6's layout and allocates the `events.dat`
/// kinds 14-23; its number moved so that a version 6 reader refuses it, and a
/// version 6 container is refused here in turn. Pre-1.0 there is no
/// compatibility path, and older recordings are re-recorded
/// (`codetracer-trace-format-spec/internal-files.md` §"Metadata (meta.dat)",
/// "Version History").
pub const SUPPORTED_META_DAT_VERSIONS: &[u16] = &[META_DAT_VERSION];

/// Extended flag bit 0 (global bit 16) — the execution stream may contain
/// step-event tag `0x08` (`TagSourceReload`), the source-version transition
/// marker of a GDScript hot reload.
pub const FLAG_EXT_HAS_SOURCE_RELOAD: u32 = 1 << 0;

/// Bitmask of all EXTENDED flag bits this implementation understands.  Any
/// bit outside it is rejected, exactly as `KNOWN_FLAGS_MASK` does for the
/// u16: validating one word and not the other would let a container declare
/// a stream shape this reader cannot decode.
const KNOWN_EXT_FLAGS_MASK: u32 = FLAG_EXT_HAS_SOURCE_RELOAD;

// The canonical flag list lives in
// `src/db-backend/src/ctfs_trace_reader/meta_dat.rs` (and mirrors the Nim
// writer's `meta_dat.nim`).  This module is a second, smaller reader for
// the fields backend-manager needs, and its mask MUST cover the same bits:
// a bit outside `KNOWN_FLAGS_MASK` makes `parse_meta_dat` reject the whole
// container, which takes down every backend-manager trace surface
// (`ct trace info` / `query` / `origin`, and all the MCP tools) for a
// recording the db-backend opens perfectly well.  Bits 4..13 were added to
// the canonical reader without being mirrored here, so every trace from a
// current recorder failed with "unknown flag bits set".
//
// Blocks gated by bits 4..13 live in CTFS files or in the step stream, not
// in the `meta.dat` tail this parser walks, so recognising them costs
// nothing beyond letting the container open.
const FLAG_HAS_MCR_FIELDS: u16 = 1 << 0;
const FLAG_HAS_REPLAY_LAUNCH_FIELDS: u16 = 1 << 1;
const FLAG_HAS_LAYOUT_SNAPSHOT: u16 = 1 << 2;
const FLAG_HAS_TRACE_FILTER_PROVENANCE: u16 = 1 << 3;
/// Bit 4 — column-aware step encoding (P6.3 / P6.4).
const FLAG_HAS_COLUMN_AWARE_STEPS: u16 = 1 << 4;
/// Bit 5 — alternate source views (`srcviews.dat` / `srcviews.off`).
const FLAG_HAS_ALTERNATE_SOURCE_VIEWS: u16 = 1 << 5;
/// Bit 6 — recorder advertises per-column breakpoint placement.
const FLAG_SUPPORTS_COLUMN_BREAKPOINTS: u16 = 1 << 6;
/// Bit 7 — recorder advertises per-column step motions.
const FLAG_SUPPORTS_COLUMN_MOTIONS: u16 = 1 << 7;
/// Bit 8 — dedicated `calls.dat` call stream (M17a/M17b).
const FLAG_HAS_CALL_STREAM: u16 = 1 << 8;
/// Bit 9 — dedicated `steps.dat` execution stream (M23a).
const FLAG_HAS_STEP_STREAM: u16 = 1 << 9;
/// Bit 10 — dedicated `values.dat` value stream (M23b).
const FLAG_HAS_VALUE_STREAM: u16 = 1 << 10;
/// Bit 11 — dedicated `events.dat` I/O event stream (M23c).
const FLAG_HAS_IO_EVENT_STREAM: u16 = 1 << 11;
/// Bit 12 — binary varint interning tables (M23d).
const FLAG_HAS_INTERNING_TABLES: u16 = 1 << 12;
/// Bit 13 — `spans.dat` / `spans.idx` / `spantype.ns` span stream (RS-M1).
const FLAG_HAS_SPAN_STREAM: u16 = 1 << 13;
/// Bit 14 — every `paths.dat` record carries its file's line count, and the
/// line-only global position space is laid out from those counts rather than
/// from the 100000-addresses-per-file convention.
///
/// This crate reads `meta.dat` for the metadata fields it surfaces
/// (`recording_id`, `program`, `workdir`), none of which the bit changes;
/// it selects the `paths.dat` record layout [`read_source_paths_from_ctfs`]
/// decodes. It is in the mask because the mask REJECTS what it does not know:
/// without the constant, every count-bearing container would be refused here
/// and the trace would look unopenable rather than merely unfamiliar.
const FLAG_HAS_LINE_COUNT_TABLE: u16 = 1 << 14;

/// Bit 15 — `corrmark.ns` correlation index + `markers.dat`/`.off` (WTCI).
///
/// backend-manager has no use for the index, but a bit outside
/// `KNOWN_FLAGS_MASK` makes `parse_meta_dat` reject the whole container — so
/// without this constant every recording that declares a correlation marker
/// would fail to open here, rather than opening with an index this component
/// ignores.
const FLAG_HAS_CORRELATION_INDEX: u16 = 1 << 15;
const KNOWN_FLAGS_MASK: u16 = FLAG_HAS_MCR_FIELDS
    | FLAG_HAS_REPLAY_LAUNCH_FIELDS
    | FLAG_HAS_LAYOUT_SNAPSHOT
    | FLAG_HAS_TRACE_FILTER_PROVENANCE
    | FLAG_HAS_COLUMN_AWARE_STEPS
    | FLAG_HAS_ALTERNATE_SOURCE_VIEWS
    | FLAG_SUPPORTS_COLUMN_BREAKPOINTS
    | FLAG_SUPPORTS_COLUMN_MOTIONS
    | FLAG_HAS_CALL_STREAM
    | FLAG_HAS_STEP_STREAM
    | FLAG_HAS_VALUE_STREAM
    | FLAG_HAS_IO_EVENT_STREAM
    | FLAG_HAS_INTERNING_TABLES
    | FLAG_HAS_SPAN_STREAM
    | FLAG_HAS_LINE_COUNT_TABLE
    | FLAG_HAS_CORRELATION_INDEX;

// ── Public types ─────────────────────────────────────────────────────────

/// Decoded subset of `meta.dat`.  Only the fields backend-manager
/// consumes are populated; the rest of the payload is skipped without
/// allocation (varint/string codecs still walk past the bytes so we can
/// validate trailing-bytes correctness).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MetaDat {
    pub version: u16,
    pub flags: u16,
    pub recording_id: String,
    pub program: String,
    pub args: Vec<String>,
    pub workdir: String,
    pub recorder_id: String,
    /// The extended flag word (`flags_ext`); every bit in it is one this
    /// reader knows.
    pub ext_flags: u32,
    pub mcr: Option<McrFields>,
    pub replay_launch: Option<ReplayLaunchFields>,
    pub layout_snapshot: Option<LayoutSnapshotFields>,
    pub filter_provenance: Vec<FilterProvenanceEntry>,
    pub has_filter_provenance: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McrFields {
    pub tick_source: u64,
    pub total_threads: u64,
    pub atomic_mode: u64,
    pub total_events: u64,
    pub total_checkpoints: u64,
    pub start_time_unix_us: u64,
    pub platform: String,
    pub tick_granularity: String,
    pub tick_source_str: String,
    pub atomic_mode_str: String,
    pub start_time_str: String,
    pub hook_profile: String,
    pub hook_strategies: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReplayLaunchFields {
    pub aslr_disabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LayoutSnapshotFields {
    pub layout_hash: u64,
    pub layout_fingerprint: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FilterProvenanceEntry {
    pub path: String,
    pub sha256: [u8; 32],
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MetaDatError {
    TooShort {
        got: usize,
    },
    BadMagic,
    UnsupportedVersion(u16),
    UnknownFlags {
        flags: u16,
        unknown_bits: u16,
    },
    /// GDH-M2 — one or more EXTENDED flag bits (`flags_ext`) were set that
    /// this reader does not know.  Same contract as `UnknownFlags`: the
    /// writer is newer than this reader.
    UnknownExtendedFlags {
        ext_flags: u32,
        unknown_bits: u32,
    },
    VarintEof,
    VarintTooLong,
    StringEof {
        declared_len: usize,
        remaining: usize,
    },
    InvalidUtf8 {
        offset: usize,
    },
    InvalidRecordingId {
        value: String,
    },
    TrailingBytes {
        extra: usize,
    },
    /// A count (`field`) declares more records than the bytes left could
    /// hold, at `min_record_bytes` each.  Refused before anything is
    /// allocated for it: the count is recording content, so taken on trust
    /// it sizes an allocation the reading process cannot make.
    CountExceedsInput {
        field: &'static str,
        declared: u64,
        remaining: usize,
        min_record_bytes: usize,
    },
}

impl fmt::Display for MetaDatError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            MetaDatError::TooShort { got } => {
                write!(f, "meta.dat too short: need at least 12 bytes, got {got}")
            }
            MetaDatError::BadMagic => write!(f, "meta.dat: bad magic bytes (expected 'CTMD')"),
            MetaDatError::UnsupportedVersion(v) => write!(
                f,
                "meta.dat: version {v} is not readable: this reader reads version {META_DAT_VERSION} \
                 only. Re-record the trace with a current recorder"
            ),
            MetaDatError::UnknownFlags {
                flags,
                unknown_bits,
            } => write!(
                f,
                "meta.dat: unknown flag bits set (flags=0x{flags:04x}, unknown=0x{unknown_bits:04x})",
            ),
            MetaDatError::UnknownExtendedFlags {
                ext_flags,
                unknown_bits,
            } => write!(
                f,
                "meta.dat: unknown extended flag bits set (flags_ext=0x{ext_flags:08x}, unknown=0x{unknown_bits:08x})",
            ),
            MetaDatError::VarintEof => {
                write!(f, "meta.dat: unexpected end of input while reading varint")
            }
            MetaDatError::VarintTooLong => write!(f, "meta.dat: varint exceeds 10-byte LEB128"),
            MetaDatError::StringEof {
                declared_len,
                remaining,
            } => write!(
                f,
                "meta.dat: string of declared length {declared_len} extends past end ({remaining} bytes remain)",
            ),
            MetaDatError::InvalidUtf8 { offset } => {
                write!(f, "meta.dat: invalid UTF-8 string at offset {offset}")
            }
            MetaDatError::InvalidRecordingId { value } => write!(
                f,
                "meta.dat: invalid recording_id {value:?} (expected canonical UUIDv7)",
            ),
            MetaDatError::CountExceedsInput {
                field,
                declared,
                remaining,
                min_record_bytes,
            } => write!(
                f,
                "meta.dat: {field} is {declared}, but the {remaining} byte(s) left hold at most \
                 {} record(s) of at least {min_record_bytes} byte(s)",
                remaining / min_record_bytes,
            ),
            MetaDatError::TrailingBytes { extra } => {
                write!(
                    f,
                    "meta.dat: {extra} trailing byte(s) after structured payload"
                )
            }
        }
    }
}

impl Error for MetaDatError {}

// ── Varint / string codecs ──────────────────────────────────────────────

fn decode_varint(data: &[u8], pos: &mut usize) -> Result<u64, MetaDatError> {
    let mut result: u64 = 0;
    let mut shift: u32 = 0;
    loop {
        if *pos >= data.len() {
            return Err(MetaDatError::VarintEof);
        }
        let byte = data[*pos];
        *pos += 1;
        result |= u64::from(byte & 0x7F) << shift;
        if byte & 0x80 == 0 {
            return Ok(result);
        }
        shift += 7;
        if shift >= 64 {
            return Err(MetaDatError::VarintTooLong);
        }
    }
}

fn read_string(data: &[u8], pos: &mut usize) -> Result<String, MetaDatError> {
    let len_u64 = decode_varint(data, pos)?;
    let len = usize::try_from(len_u64).map_err(|_| MetaDatError::TooShort { got: data.len() })?;
    if data.len() - *pos < len {
        return Err(MetaDatError::StringEof {
            declared_len: len,
            remaining: data.len() - *pos,
        });
    }
    let start = *pos;
    let slice = &data[start..start + len];
    let s = std::str::from_utf8(slice).map_err(|_| MetaDatError::InvalidUtf8 { offset: start })?;
    let owned = s.to_owned();
    *pos += len;
    Ok(owned)
}

/// Read a record count (`field`) and check it against the input left after
/// it: every record takes at least `min_record_bytes`, so a count larger than
/// the remaining bytes allow cannot be honest and is refused before it sizes
/// an allocation.
fn read_count(
    data: &[u8],
    pos: &mut usize,
    field: &'static str,
    min_record_bytes: usize,
) -> Result<usize, MetaDatError> {
    let declared = decode_varint(data, pos)?;
    let remaining = data.len() - *pos;
    let fits = usize::try_from(declared)
        .ok()
        .filter(|&count| count <= remaining / min_record_bytes);
    fits.ok_or(MetaDatError::CountExceedsInput {
        field,
        declared,
        remaining,
        min_record_bytes,
    })
}

// ── Recording-id validation ─────────────────────────────────────────────

/// Validate the canonical lowercase hyphenated UUIDv7 form per RFC 9562.
pub fn is_canonical_uuid_v7(s: &str) -> bool {
    if s.len() != 36 {
        return false;
    }
    let bytes = s.as_bytes();
    for &i in &[8usize, 13, 18, 23] {
        if bytes[i] != b'-' {
            return false;
        }
    }
    for (idx, &b) in bytes.iter().enumerate() {
        match idx {
            8 | 13 | 18 | 23 => continue,
            _ => match b {
                b'0'..=b'9' | b'a'..=b'f' => {}
                _ => return false,
            },
        }
    }
    if bytes[14] != b'7' {
        return false;
    }
    match bytes[19] {
        b'8' | b'9' | b'a' | b'b' => {}
        _ => return false,
    }
    true
}

// ── meta.dat parser ─────────────────────────────────────────────────────

pub fn parse_meta_dat(input: &[u8]) -> Result<MetaDat, MetaDatError> {
    if input.len() < 6 {
        return Err(MetaDatError::TooShort { got: input.len() });
    }
    if input[0..4] != META_DAT_MAGIC {
        return Err(MetaDatError::BadMagic);
    }
    // The version is checked before the header length, so a header from
    // another version is refused for its version and not for being short.
    let version = u16::from_le_bytes([input[4], input[5]]);
    if !SUPPORTED_META_DAT_VERSIONS.contains(&version) {
        return Err(MetaDatError::UnsupportedVersion(version));
    }
    if input.len() < 12 {
        return Err(MetaDatError::TooShort { got: input.len() });
    }
    let flags = u16::from_le_bytes([input[6], input[7]]);
    let unknown_bits = flags & !KNOWN_FLAGS_MASK;
    if unknown_bits != 0 {
        return Err(MetaDatError::UnknownFlags {
            flags,
            unknown_bits,
        });
    }
    let ext_flags = u32::from_le_bytes([input[8], input[9], input[10], input[11]]);
    let unknown_ext = ext_flags & !KNOWN_EXT_FLAGS_MASK;
    if unknown_ext != 0 {
        return Err(MetaDatError::UnknownExtendedFlags {
            ext_flags,
            unknown_bits: unknown_ext,
        });
    }
    let body_start = 12usize;

    let mut pos = body_start;
    // `recording_id` (M-REC-1, v3+) is a canonical UUIDv7 directly after
    // the flag words.  Every version the parser accepts carries it, so
    // this read is unconditional — there is no v2-shaped layout to
    // fall back to.
    let recording_id = read_string(input, &mut pos)?;
    if !is_canonical_uuid_v7(&recording_id) {
        return Err(MetaDatError::InvalidRecordingId {
            value: recording_id,
        });
    }

    let program = read_string(input, &mut pos)?;
    // A string is at least its one-byte length.
    let args_count = read_count(input, &mut pos, "args_count", 1)?;
    let mut args = Vec::with_capacity(args_count);
    for _ in 0..args_count {
        args.push(read_string(input, &mut pos)?);
    }
    let workdir = read_string(input, &mut pos)?;
    let recorder_id = read_string(input, &mut pos)?;

    let mcr = if flags & FLAG_HAS_MCR_FIELDS != 0 {
        let tick_source = decode_varint(input, &mut pos)?;
        let total_threads = decode_varint(input, &mut pos)?;
        let atomic_mode = decode_varint(input, &mut pos)?;
        let total_events = decode_varint(input, &mut pos)?;
        let total_checkpoints = decode_varint(input, &mut pos)?;
        let start_time_unix_us = decode_varint(input, &mut pos)?;
        let platform = read_string(input, &mut pos)?;
        let tick_granularity = read_string(input, &mut pos)?;
        let tick_source_str = read_string(input, &mut pos)?;
        let atomic_mode_str = read_string(input, &mut pos)?;
        let start_time_str = read_string(input, &mut pos)?;
        let hook_profile = read_string(input, &mut pos)?;
        let hook_strategies_count = read_count(input, &mut pos, "hook_strategies_count", 1)?;
        let mut hook_strategies = Vec::with_capacity(hook_strategies_count);
        for _ in 0..hook_strategies_count {
            hook_strategies.push(read_string(input, &mut pos)?);
        }
        Some(McrFields {
            tick_source,
            total_threads,
            atomic_mode,
            total_events,
            total_checkpoints,
            start_time_unix_us,
            platform,
            tick_granularity,
            tick_source_str,
            atomic_mode_str,
            start_time_str,
            hook_profile,
            hook_strategies,
        })
    } else {
        None
    };

    let replay_launch = if flags & FLAG_HAS_REPLAY_LAUNCH_FIELDS != 0 {
        if pos >= input.len() {
            return Err(MetaDatError::StringEof {
                declared_len: 1,
                remaining: 0,
            });
        }
        let aslr_disabled = input[pos] != 0;
        pos += 1;
        Some(ReplayLaunchFields { aslr_disabled })
    } else {
        None
    };

    let layout_snapshot = if flags & FLAG_HAS_LAYOUT_SNAPSHOT != 0 {
        if input.len() - pos < 8 {
            return Err(MetaDatError::StringEof {
                declared_len: 8,
                remaining: input.len() - pos,
            });
        }
        let layout_hash = u64::from_le_bytes([
            input[pos],
            input[pos + 1],
            input[pos + 2],
            input[pos + 3],
            input[pos + 4],
            input[pos + 5],
            input[pos + 6],
            input[pos + 7],
        ]);
        pos += 8;
        let fp_len_u64 = decode_varint(input, &mut pos)?;
        let fp_len =
            usize::try_from(fp_len_u64).map_err(|_| MetaDatError::TooShort { got: input.len() })?;
        if input.len() - pos < fp_len {
            return Err(MetaDatError::StringEof {
                declared_len: fp_len,
                remaining: input.len() - pos,
            });
        }
        let layout_fingerprint = input[pos..pos + fp_len].to_vec();
        pos += fp_len;
        Some(LayoutSnapshotFields {
            layout_hash,
            layout_fingerprint,
        })
    } else {
        None
    };

    let mut filter_provenance: Vec<FilterProvenanceEntry> = Vec::new();
    let has_filter_provenance = flags & FLAG_HAS_TRACE_FILTER_PROVENANCE != 0;
    if has_filter_provenance {
        // An entry is a path (at least its one-byte length) and a SHA-256.
        let count = read_count(input, &mut pos, "filter_provenance_count", 1 + 32)?;
        filter_provenance.reserve(count);
        for _ in 0..count {
            let path = read_string(input, &mut pos)?;
            if input.len() - pos < 32 {
                return Err(MetaDatError::StringEof {
                    declared_len: 32,
                    remaining: input.len() - pos,
                });
            }
            let mut sha = [0u8; 32];
            sha.copy_from_slice(&input[pos..pos + 32]);
            pos += 32;
            filter_provenance.push(FilterProvenanceEntry { path, sha256: sha });
        }
    }

    if pos != input.len() {
        return Err(MetaDatError::TrailingBytes {
            extra: input.len() - pos,
        });
    }

    Ok(MetaDat {
        version,
        flags,
        recording_id,
        program,
        args,
        workdir,
        recorder_id,
        ext_flags,
        mcr,
        replay_launch,
        layout_snapshot,
        filter_provenance,
        has_filter_provenance,
    })
}

// ── meta.dat serializer (test-only convenience) ────────────────────────
//
// The serializer mirrors `parse_meta_dat` byte-for-byte so test fixtures
// can synthesise a `meta.dat` payload from a `MetaDat` literal without
// shelling out to the recorder.  Production code only ever READS
// `meta.dat`; writing back is a recorder responsibility.  Gate the
// whole block behind `#[cfg(test)]` so the unused-function clippy
// lint doesn't trip in non-test builds.

#[cfg(test)]
fn encode_varint(value: u64, out: &mut Vec<u8>) {
    let mut v = value;
    loop {
        let mut byte = (v & 0x7F) as u8;
        v >>= 7;
        if v != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if v == 0 {
            break;
        }
    }
}

#[cfg(test)]
fn write_string(s: &str, out: &mut Vec<u8>) {
    encode_varint(s.len() as u64, out);
    out.extend_from_slice(s.as_bytes());
}

#[cfg(test)]
pub fn serialize_meta_dat(meta: &MetaDat) -> Vec<u8> {
    let mut out: Vec<u8> = Vec::with_capacity(64);
    out.extend_from_slice(&META_DAT_MAGIC);
    out.extend_from_slice(&META_DAT_VERSION.to_le_bytes());

    // Section bits come from the blocks present; capability and
    // stream-presence bits are written as given.
    let section_bits = FLAG_HAS_MCR_FIELDS
        | FLAG_HAS_REPLAY_LAUNCH_FIELDS
        | FLAG_HAS_LAYOUT_SNAPSHOT
        | FLAG_HAS_TRACE_FILTER_PROVENANCE;
    let mut flags: u16 = meta.flags & KNOWN_FLAGS_MASK & !section_bits;
    if meta.mcr.is_some() {
        flags |= FLAG_HAS_MCR_FIELDS;
    }
    if meta.replay_launch.is_some() {
        flags |= FLAG_HAS_REPLAY_LAUNCH_FIELDS;
    }
    if meta.layout_snapshot.is_some() {
        flags |= FLAG_HAS_LAYOUT_SNAPSHOT;
    }
    let emit_filter_provenance = meta.has_filter_provenance || !meta.filter_provenance.is_empty();
    if emit_filter_provenance {
        flags |= FLAG_HAS_TRACE_FILTER_PROVENANCE;
    }
    out.extend_from_slice(&flags.to_le_bytes());
    out.extend_from_slice(&(meta.ext_flags & KNOWN_EXT_FLAGS_MASK).to_le_bytes());

    write_string(&meta.recording_id, &mut out);
    write_string(&meta.program, &mut out);
    encode_varint(meta.args.len() as u64, &mut out);
    for arg in &meta.args {
        write_string(arg, &mut out);
    }
    write_string(&meta.workdir, &mut out);
    write_string(&meta.recorder_id, &mut out);

    if let Some(mcr) = &meta.mcr {
        encode_varint(mcr.tick_source, &mut out);
        encode_varint(mcr.total_threads, &mut out);
        encode_varint(mcr.atomic_mode, &mut out);
        encode_varint(mcr.total_events, &mut out);
        encode_varint(mcr.total_checkpoints, &mut out);
        encode_varint(mcr.start_time_unix_us, &mut out);
        write_string(&mcr.platform, &mut out);
        write_string(&mcr.tick_granularity, &mut out);
        write_string(&mcr.tick_source_str, &mut out);
        write_string(&mcr.atomic_mode_str, &mut out);
        write_string(&mcr.start_time_str, &mut out);
        write_string(&mcr.hook_profile, &mut out);
        encode_varint(mcr.hook_strategies.len() as u64, &mut out);
        for strategy in &mcr.hook_strategies {
            write_string(strategy, &mut out);
        }
    }

    if let Some(rl) = &meta.replay_launch {
        out.push(if rl.aslr_disabled { 1 } else { 0 });
    }

    if let Some(ls) = &meta.layout_snapshot {
        out.extend_from_slice(&ls.layout_hash.to_le_bytes());
        encode_varint(ls.layout_fingerprint.len() as u64, &mut out);
        out.extend_from_slice(&ls.layout_fingerprint);
    }

    if emit_filter_provenance {
        encode_varint(meta.filter_provenance.len() as u64, &mut out);
        for entry in &meta.filter_provenance {
            write_string(&entry.path, &mut out);
            out.extend_from_slice(&entry.sha256);
        }
    }

    out
}

// ── CTFS reader (minimal subset used by backend-manager) ───────────────

/// CTFS magic bytes — first 5 bytes of every CTFS container.
const CTFS_MAGIC: [u8; 5] = [0xC0, 0xDE, 0x72, 0xAC, 0xE2];

/// Base40 alphabet — used to encode short internal-file names.
const BASE40_ALPHABET: &[u8] = b"\x000123456789abcdefghijklmnopqrstuvwxyz./-";

fn base40_encode(name: &str) -> u64 {
    let mut value: u64 = 0;
    let mut mult: u64 = 1;
    for c in name.bytes() {
        let idx = BASE40_ALPHABET
            .iter()
            .position(|&b| b == c)
            .expect("character outside CTFS base40 alphabet");
        value += idx as u64 * mult;
        mult *= 40;
    }
    value
}

/// The bytes of a CTFS container, read by position.
///
/// A container is read without holding it whole: [`CtfsFile`] answers each
/// read with `pread(2)` from the file, so reading `meta.dat` and the source
/// list out of a recording of any size touches its header, its directory,
/// the block maps of the members read and their data blocks only.  A slice of
/// bytes is a source too (tests, and callers that already hold the bytes).
pub trait CtfsSource {
    /// The container's length in bytes.
    fn len(&self) -> u64;
    /// Fill `buf` from `offset`: `Ok(false)` when the container ends before
    /// `buf` is full (the read is past what the container holds).
    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<bool, String>;
}

impl CtfsSource for [u8] {
    fn len(&self) -> u64 {
        <[u8]>::len(self) as u64
    }

    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<bool, String> {
        let Some(bytes) = usize::try_from(offset)
            .ok()
            .and_then(|start| self.get(start..start.checked_add(buf.len())?))
        else {
            return Ok(false);
        };
        buf.copy_from_slice(bytes);
        Ok(true)
    }
}

impl CtfsSource for Vec<u8> {
    fn len(&self) -> u64 {
        self.as_slice().len() as u64
    }

    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<bool, String> {
        self.as_slice().read_exact_at(offset, buf)
    }
}

/// A container file read by position, never whole.  Its length is taken when
/// it is opened; a read past it is "not present", whatever the file has grown
/// to since, so one reading sees one container.
pub struct CtfsFile {
    file: std::fs::File,
    len: u64,
    path: std::path::PathBuf,
}

impl CtfsFile {
    pub fn open(path: &std::path::Path) -> std::io::Result<Self> {
        let file = std::fs::File::open(path)?;
        let len = file.metadata()?.len();
        Ok(Self {
            file,
            len,
            path: path.to_path_buf(),
        })
    }
}

impl CtfsSource for CtfsFile {
    fn len(&self) -> u64 {
        self.len
    }

    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<bool, String> {
        match offset.checked_add(buf.len() as u64) {
            Some(end) if end <= self.len => {}
            _ => return Ok(false),
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::FileExt;
            match self.file.read_exact_at(buf, offset) {
                Ok(()) => Ok(true),
                // Shorter than when it was opened: what is gone is not present.
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => Ok(false),
                Err(e) => Err(format!("{}: read failed: {e}", self.path.display())),
            }
        }
        #[cfg(windows)]
        {
            use std::os::windows::fs::FileExt;
            let mut done = 0usize;
            while done < buf.len() {
                match self.file.seek_read(&mut buf[done..], offset + done as u64) {
                    Ok(0) => return Ok(false),
                    Ok(n) => done += n,
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(e) => return Err(format!("{}: read failed: {e}", self.path.display())),
                }
            }
            Ok(true)
        }
    }
}

/// The most bytes one member is read into memory as.  The members this
/// reader takes out of a container (`meta.dat`, `paths.dat`, `paths.off`)
/// are kilobytes in a real recording; a member declared larger is refused
/// before anything is allocated for it, so a container cannot have the
/// shared session manager allocate whatever size it names.
pub const MAX_MEMBER_BYTES: u64 = 64 * 1024 * 1024;

/// How many bytes of the root directory are read at once while it is
/// searched for a member.
const DIRECTORY_CHUNK_ENTRIES: usize = 2048;

fn read_array<const N: usize, S: CtfsSource + ?Sized>(
    src: &S,
    offset: u64,
) -> Result<Option<[u8; N]>, String> {
    let mut buf = [0u8; N];
    Ok(src.read_exact_at(offset, &mut buf)?.then_some(buf))
}

fn read_u64_at<S: CtfsSource + ?Sized>(src: &S, offset: u64) -> Result<Option<u64>, String> {
    Ok(read_array::<8, S>(src, offset)?.map(u64::from_le_bytes))
}

/// The container version written here (`ctfs-container.md` §1): a
/// full-profile container with no whole-file scheme.
const CTFS_VERSION: u8 = 5;

/// Version 6: version 5's body behind a 24-byte header with `Profile` and
/// whole-file `Compression` (§1a). Read here for the full profile with no
/// whole-file scheme; every other value of those fields is refused (§1c).
const CTFS_VERSION_V6: u8 = 6;

/// Bit 63 of `FileEntry.MapBlock`: the rest of the word is the member's only
/// data block (`ctfs-container.md` §2).
const CTFS_DIRECT: u64 = 1 << 63;

/// One root directory entry.
struct CtfsEntry {
    size: u64,
    map_block: u64,
}

/// Validate a container header and return `(block_size, entry_start, root
/// entry count)`.
fn ctfs_header<S: CtfsSource + ?Sized>(src: &S) -> Result<(u64, u64, u64), String> {
    let len = src.len();
    if len < 16 {
        return Err(format!("CTFS file too short ({len} bytes)"));
    }
    let header: [u8; 16] =
        read_array(src, 0)?.ok_or_else(|| format!("CTFS file too short ({len} bytes)"))?;
    if header[0..5] != CTFS_MAGIC {
        return Err("not a valid CTFS file (bad magic)".to_string());
    }
    let version = header[5];
    if version != CTFS_VERSION && version != CTFS_VERSION_V6 {
        return Err(format!(
            "CTFS container version {version} is not readable: this reader reads versions \
             {CTFS_VERSION} and {CTFS_VERSION_V6}. Re-record the trace"
        ));
    }
    let block_size = u32::from_le_bytes([header[8], header[9], header[10], header[11]]);
    if !matches!(block_size, 1024 | 2048 | 4096) {
        return Err(format!("invalid CTFS block size {block_size}"));
    }
    let entry_start: u64 = if version == CTFS_VERSION_V6 {
        let Some(v6) = read_array::<24, S>(src, 0)? else {
            return Err(format!(
                "a version 6 CTFS header is 24 bytes, but only {len} are present"
            ));
        };
        if v6[16] != 0 {
            return Err(format!(
                "CTFS version 6 container with profile {}: this reader reads profile 0 (full) only",
                v6[16]
            ));
        }
        if v6[17] != 0 {
            return Err(format!(
                "CTFS version 6 container with whole-file compression {}: this reader reads \
                 compression 0 (none) only",
                v6[17]
            ));
        }
        if let Some(i) = (18..24).find(|&i| v6[i] != 0) {
            return Err(format!(
                "CTFS version 6 container with reserved byte {i} = {}; reserved bytes must be zero",
                v6[i]
            ));
        }
        24
    } else {
        16
    };
    let max_entries = u32::from_le_bytes([header[12], header[13], header[14], header[15]]);
    // `0` fills the rest of block 0 with entries (§1, "Auto-fill").
    let count = if max_entries == 0 {
        (u64::from(block_size) - entry_start) / 24
    } else {
        u64::from(max_entries)
    };
    Ok((u64::from(block_size), entry_start, count))
}

/// The root directory entry named `file_name`, if the container has one.
///
/// The directory is searched a chunk at a time, and only as far as the
/// container holds whole entries, however many the header declares.
fn ctfs_entry<S: CtfsSource + ?Sized>(
    src: &S,
    file_name: &str,
) -> Result<Option<CtfsEntry>, String> {
    let (_, entry_start, count) = ctfs_header(src)?;
    let encoded_name = base40_encode(file_name);
    let present = src.len().saturating_sub(entry_start) / 24;
    let count = count.min(present);
    let mut chunk = vec![0u8; DIRECTORY_CHUNK_ENTRIES * 24];
    let mut first = 0u64;
    while first < count {
        let n = (count - first).min(DIRECTORY_CHUNK_ENTRIES as u64) as usize;
        let region = &mut chunk[..n * 24];
        if !src.read_exact_at(entry_start + first * 24, region)? {
            break;
        }
        for entry in region.chunks_exact(24) {
            let word = |i: usize| {
                u64::from_le_bytes([
                    entry[i],
                    entry[i + 1],
                    entry[i + 2],
                    entry[i + 3],
                    entry[i + 4],
                    entry[i + 5],
                    entry[i + 6],
                    entry[i + 7],
                ])
            };
            if word(16) == encoded_name {
                return Ok(Some(CtfsEntry {
                    size: word(0),
                    map_block: word(8),
                }));
            }
        }
        first += n as u64;
    }
    Ok(None)
}

/// Probe the size of an internal file in a CTFS container without
/// resolving its data blocks.  Returns `Ok(Some(size))` when the
/// entry table carries a non-zero matching entry, `Ok(None)` if the
/// file is not present or empty, and `Err` when the container header is
/// malformed.
///
/// Used by `trace_metadata::read_trace_metadata` to derive a
/// `total_events` proxy from the size of the materialized `steps.dat`
/// stream when `meta.dat::mcr::total_events` is unavailable
/// (currently the case for the Nim multi-stream writer, which only
/// fills the MCR block for native MCR recordings).
pub fn ctfs_internal_file_size<S: CtfsSource + ?Sized>(
    src: &S,
    file_name: &str,
) -> Result<Option<u64>, String> {
    Ok(ctfs_entry(src, file_name)?
        .map(|e| e.size)
        .filter(|&size| size > 0))
}

/// Whether the container in `src` has a member named `file_name`, empty or not.
pub fn ctfs_has_member<S: CtfsSource + ?Sized>(src: &S, file_name: &str) -> Result<bool, String> {
    Ok(ctfs_entry(src, file_name)?.is_some())
}

/// Read the internal file `file_name` out of a CTFS container:
/// `Ok(None)` when the container has no such member.  A member declared
/// larger than [`MAX_MEMBER_BYTES`] is refused before it is read.
pub fn read_ctfs_internal_file<S: CtfsSource + ?Sized>(
    src: &S,
    file_name: &str,
) -> Result<Option<Vec<u8>>, String> {
    let (block_size, _, _) = ctfs_header(src)?;
    let Some(entry) = ctfs_entry(src, file_name)? else {
        return Ok(None);
    };
    resolve_ctfs_file(src, file_name, entry.size, entry.map_block, block_size).map(Some)
}

/// Locate the bytes of `meta.dat` inside a CTFS container.
///
/// Returns the file content on success.  Errors carry a string with
/// enough context for the caller to surface to users.
pub fn read_meta_dat_from_ctfs<S: CtfsSource + ?Sized>(src: &S) -> Result<Vec<u8>, String> {
    read_ctfs_internal_file(src, "meta.dat")?
        .ok_or_else(|| "internal file not found in CTFS container: meta.dat".to_string())
}

/// The trace's source paths: the records of `paths.dat` (offsets in
/// `paths.off`), in id order.  `paths.dat` is the only list of source paths a
/// container carries (`internal-files.md` §"`meta.dat` carries no path
/// list"); a container without it names none.
///
/// `meta_flags` selects the record layout: with bit 4 (column-aware) or
/// bit 14 (line-count table) set, a record is `path_len: varint` + path
/// bytes + a tail this reader does not need; otherwise it is the path bytes.
pub fn read_source_paths_from_ctfs<S: CtfsSource + ?Sized>(
    src: &S,
    meta_flags: u16,
) -> Result<Vec<String>, String> {
    // `paths.dat` is one of four interning tables a container carries all
    // four or none (`internal-files.md` §"Interning Tables").
    let mut present = Vec::new();
    for name in codetracer_ctfs::interning_set::INTERNING_TABLE_MEMBERS {
        if ctfs_entry(src, name)?.is_some() {
            present.push(name);
        }
    }
    if let Some(refusal) =
        codetracer_ctfs::interning_set::interning_set_refusal(|name| present.contains(&name))
    {
        return Err(refusal);
    }
    let Some(dat) = read_ctfs_internal_file(src, "paths.dat")? else {
        return Ok(Vec::new());
    };
    let off = read_ctfs_internal_file(src, "paths.off")?
        .ok_or("paths.off missing from a container that carries paths.dat")?;
    if off.is_empty() || off.len() % 8 != 0 {
        return Err(format!(
            "paths.off: length {} is not a non-zero multiple of 8",
            off.len()
        ));
    }
    let offsets: Vec<u64> = off
        .chunks_exact(8)
        .map(|c| u64::from_le_bytes([c[0], c[1], c[2], c[3], c[4], c[5], c[6], c[7]]))
        .collect();
    let framed = meta_flags & (FLAG_HAS_COLUMN_AWARE_STEPS | FLAG_HAS_LINE_COUNT_TABLE) != 0;
    let mut paths = Vec::with_capacity(offsets.len() - 1);
    for (id, w) in offsets.windows(2).enumerate() {
        let (start, end) = (w[0] as usize, w[1] as usize);
        let record = dat
            .get(start..end)
            .filter(|_| start <= end)
            .ok_or_else(|| format!("paths.dat: record {id} [{start}, {end}) is out of range"))?;
        let path = if framed {
            let mut pos = 0usize;
            let len = decode_varint(record, &mut pos)
                .map_err(|e| format!("paths.dat: record {id}: {e}"))?
                as usize;
            record
                .get(pos..pos.saturating_add(len))
                .ok_or_else(|| format!("paths.dat: record {id} path extends past the record"))?
        } else {
            record
        };
        paths.push(String::from_utf8_lossy(path).into_owned());
    }
    Ok(paths)
}

/// The byte offset of block `block`, which must be a block the container
/// holds: not the header's block 0, and starting before the container ends.
fn ctfs_block<S: CtfsSource + ?Sized>(
    src: &S,
    name: &str,
    block: u64,
    block_size: u64,
    what: &str,
) -> Result<u64, String> {
    if block == 0 {
        return Err(format!(
            "{name}: its {what} is a null block pointer (block 0 is the container header); the \
             container is damaged"
        ));
    }
    block
        .checked_mul(block_size)
        .filter(|&o| o < src.len())
        .ok_or_else(|| {
            format!("{name}: its {what} is block {block}, past the end of the container")
        })
}

fn resolve_ctfs_file<S: CtfsSource + ?Sized>(
    src: &S,
    name: &str,
    size: u64,
    map_block: u64,
    block_size: u64,
) -> Result<Vec<u8>, String> {
    if size == 0 {
        return Ok(Vec::new());
    }
    // The declared size is recording content: it is checked against what one
    // member may be, and against the container (a member cannot hold more
    // bytes than the container has), before anything is allocated for it.
    if size > MAX_MEMBER_BYTES {
        return Err(format!(
            "{name}: its declared size {size} is more than the {MAX_MEMBER_BYTES} bytes this \
             reader reads of one member"
        ));
    }
    if size > src.len() {
        return Err(format!(
            "{name}: its declared size {size} is more than the whole container ({} bytes)",
            src.len()
        ));
    }
    if map_block == 0 {
        return Err(format!(
            "{name} (size {size}): its MapBlock is a null block pointer; the container is damaged"
        ));
    }
    if map_block & CTFS_DIRECT != 0 {
        if size > block_size {
            return Err(format!(
                "{name}: MapBlock names a single direct data block, but the declared size {size} is \
                 more than one block ({block_size} bytes) can hold"
            ));
        }
        let off = ctfs_block(
            src,
            name,
            map_block & !CTFS_DIRECT,
            block_size,
            "direct data block",
        )?;
        let mut out = vec![0u8; size as usize];
        if !src.read_exact_at(off, &mut out)? {
            return Err(format!("{name}: its data block is out of bounds"));
        }
        return Ok(out);
    }

    let usable = block_size / 8 - 1;
    let mut remaining = size as usize;
    let mut out: Vec<u8> = Vec::with_capacity(remaining);
    let mut block_idx: u64 = 0;
    let read_ptr = |block: u64, slot: u64, what: &str| -> Result<u64, String> {
        let off = ctfs_block(src, name, block, block_size, what)?;
        read_u64_at(src, off + slot * 8)?.ok_or_else(|| format!("{name}: truncated {what}"))
    };
    let mut block_buf = vec![0u8; block_size as usize];

    while remaining > 0 {
        let mut idx = block_idx;
        let mut current_level_block = map_block;
        let mut level: u32 = 1;

        loop {
            let cap = usable.saturating_pow(level);
            if idx < cap {
                break;
            }
            idx -= cap;
            level += 1;
            if level > 5 {
                return Err(format!("{name}: block index exceeds mapping depth"));
            }
            current_level_block = read_ptr(current_level_block, usable, "mapping block")?;
        }

        // Walk down `level - 1` indirections to the data-block pointer.
        let mut nav_block = current_level_block;
        let mut nav_level = level;
        let mut nav_idx = idx;
        while nav_level > 1 {
            let sub_cap = usable.saturating_pow(nav_level - 1);
            nav_block = read_ptr(nav_block, nav_idx / sub_cap, "mapping block")?;
            nav_idx %= sub_cap;
            nav_level -= 1;
        }

        let data_block = read_ptr(nav_block, nav_idx, "mapping block")?;
        let block_off = ctfs_block(
            src,
            name,
            data_block,
            block_size,
            &format!("data block {block_idx}"),
        )?;
        let copy_len = remaining.min(block_size as usize);
        let slice = &mut block_buf[..copy_len];
        if !src.read_exact_at(block_off, slice)? {
            return Err(format!("{name}: data block {block_idx} is out of bounds"));
        }
        out.extend_from_slice(slice);
        remaining -= copy_len;
        block_idx += 1;
    }

    Ok(out)
}

// ── Minimal CTFS writer (test-only) ────────────────────────────────────

/// Write a minimal version 5 CTFS container containing the given internal
/// files.
///
/// This is a test helper that mirrors the db-backend
/// `ctfs_trace_reader::ctfs_container::write_minimal_ctfs` writer, with
/// 1024-byte blocks: an empty file owns no block, a file of at most one block
/// is that block with `MapBlock` tagged (`ctfs-container.md` §2), and a larger
/// one has a level-1 mapping block claimed before its data blocks.
#[cfg(test)]
pub fn write_minimal_ctfs(path: &Path, files: &[(&str, &[u8])]) -> std::io::Result<()> {
    const BLOCK_SIZE: usize = 1024;
    const MAX_ENTRIES: usize = 16;
    assert!(
        files.len() <= MAX_ENTRIES,
        "test container holds at most {MAX_ENTRIES} files"
    );

    let mut out = vec![0u8; BLOCK_SIZE];
    out[0..5].copy_from_slice(&CTFS_MAGIC);
    out[5] = CTFS_VERSION;
    out[8..12].copy_from_slice(&(BLOCK_SIZE as u32).to_le_bytes());
    out[12..16].copy_from_slice(&(MAX_ENTRIES as u32).to_le_bytes());

    let alloc = |out: &mut Vec<u8>| -> u64 {
        let block = (out.len() / BLOCK_SIZE) as u64;
        out.resize(out.len() + BLOCK_SIZE, 0);
        block
    };
    for (i, (name, bytes)) in files.iter().enumerate() {
        let map_block = if bytes.is_empty() {
            0
        } else if bytes.len() <= BLOCK_SIZE {
            let block = alloc(&mut out);
            let off = block as usize * BLOCK_SIZE;
            out[off..off + bytes.len()].copy_from_slice(bytes);
            CTFS_DIRECT | block
        } else {
            let mapping = alloc(&mut out);
            assert!(
                bytes.len() <= (BLOCK_SIZE / 8 - 1) * BLOCK_SIZE,
                "test file too large"
            );
            for (slot, chunk) in bytes.chunks(BLOCK_SIZE).enumerate() {
                let block = alloc(&mut out);
                let off = block as usize * BLOCK_SIZE;
                out[off..off + chunk.len()].copy_from_slice(chunk);
                let ptr = mapping as usize * BLOCK_SIZE + slot * 8;
                out[ptr..ptr + 8].copy_from_slice(&block.to_le_bytes());
            }
            mapping
        };
        let entry = 16 + i * 24;
        out[entry..entry + 8].copy_from_slice(&(bytes.len() as u64).to_le_bytes());
        out[entry + 8..entry + 16].copy_from_slice(&map_block.to_le_bytes());
        out[entry + 16..entry + 24].copy_from_slice(&base40_encode(name).to_le_bytes());
    }

    std::fs::write(path, out)
}

// ── Tests ──────────────────────────────────────────────────────────────

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;

    /// A REAL schema-version-5 `meta.dat`, produced by the Nim writer
    /// (`codetracer-trace-format-nim`) recording one file that is reloaded
    /// once, and copied out of the container byte for byte. Version 7 refuses
    /// it: its path list sits where version 7 puts the flag-gated blocks.
    ///
    ///   [0..4)  "CTMD"       [4..6)  version = 5
    ///   [6..8)  flags = 0x4f00    [8..12) flags_ext = 1 (source reload)
    ///   [12..]  body — paths has TWO entries for ONE string, the reload.
    const NIM_WRITTEN_V5_META_DAT: &[u8] = &[
        0x43, 0x54, 0x4D, 0x44, 0x05, 0x00, 0x00, 0x4F, 0x01, 0x00, 0x00, 0x00, 0x24, 0x30, 0x31,
        0x38, 0x39, 0x30, 0x30, 0x30, 0x30, 0x2D, 0x30, 0x30, 0x30, 0x30, 0x2D, 0x37, 0x30, 0x30,
        0x30, 0x2D, 0x38, 0x30, 0x30, 0x30, 0x2D, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30,
        0x39, 0x31, 0x64, 0x39, 0x0B, 0x72, 0x65, 0x76, 0x5F, 0x70, 0x72, 0x6F, 0x64, 0x75, 0x63,
        0x65, 0x00, 0x00, 0x00, 0x02, 0x12, 0x72, 0x65, 0x73, 0x3A, 0x2F, 0x2F, 0x72, 0x65, 0x76,
        0x2F, 0x70, 0x72, 0x6F, 0x62, 0x65, 0x2E, 0x67, 0x64, 0x12, 0x72, 0x65, 0x73, 0x3A, 0x2F,
        0x2F, 0x72, 0x65, 0x76, 0x2F, 0x70, 0x72, 0x6F, 0x62, 0x65, 0x2E, 0x67, 0x64,
    ];

    #[test]
    fn an_unknown_ext_bit_is_refused() {
        let mut buf = v7_bytes();
        buf[9] = 0x01; // ext bit 8 — no constant here claims it
        assert!(matches!(
            parse_meta_dat(&buf),
            Err(MetaDatError::UnknownExtendedFlags { .. })
        ));
    }

    #[test]
    fn a_header_shorter_than_12_bytes_is_refused() {
        let buf = v7_bytes();
        for len in 6..12 {
            assert!(
                matches!(
                    parse_meta_dat(&buf[..len]),
                    Err(MetaDatError::TooShort { .. })
                ),
                "a {len}-byte header was not refused as short"
            );
        }
    }

    const TEST_RECORDING_ID: &str = "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb";

    fn fixture_minimal() -> MetaDat {
        MetaDat {
            version: META_DAT_VERSION,
            flags: 0,
            recording_id: TEST_RECORDING_ID.to_owned(),
            program: "/bin/test".to_owned(),
            args: vec!["a".to_owned()],
            workdir: "/tmp".to_owned(),
            recorder_id: "test".to_owned(),
            ext_flags: 0,
            mcr: None,
            replay_launch: None,
            layout_snapshot: None,
            filter_provenance: vec![],
            has_filter_provenance: false,
        }
    }

    #[test]
    fn roundtrip_minimal() {
        let original = fixture_minimal();
        let bytes = serialize_meta_dat(&original);
        let parsed = parse_meta_dat(&bytes).expect("parse");
        assert_eq!(parsed, original);
    }

    /// Pre-1.0, the parser must reject every non-v3 payload — including
    /// v2, which is the most recent retired version (M-REC-1.5 took it
    /// out of circulation).  Any stale v2 payload encountered in the
    /// wild signals an out-of-date build artefact (typically a stale
    /// `libcodetracer_trace_writer.a`) and rebuilding the recorder is
    /// the only correct fix.
    #[test]
    fn rejects_v2_payload() {
        // Minimal v2 body: program, args=0, workdir, recorder_id, paths=0.
        let mut buf: Vec<u8> = Vec::new();
        buf.extend_from_slice(&META_DAT_MAGIC);
        buf.extend_from_slice(&2u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        // program
        let program = "/bin/v2";
        encode_varint(program.len() as u64, &mut buf);
        buf.extend_from_slice(program.as_bytes());
        // args count 0
        encode_varint(0, &mut buf);
        // workdir
        let workdir = "/tmp";
        encode_varint(workdir.len() as u64, &mut buf);
        buf.extend_from_slice(workdir.as_bytes());
        // recorder_id
        let recorder_id = "ct-test/v2";
        encode_varint(recorder_id.len() as u64, &mut buf);
        buf.extend_from_slice(recorder_id.as_bytes());
        // paths count 0
        encode_varint(0, &mut buf);

        assert_eq!(
            parse_meta_dat(&buf),
            Err(MetaDatError::UnsupportedVersion(2))
        );
    }

    #[test]
    fn rejects_unsupported_versions() {
        let mut buf: Vec<u8> = Vec::new();
        buf.extend_from_slice(&META_DAT_MAGIC);
        buf.extend_from_slice(&1u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        assert_eq!(
            parse_meta_dat(&buf),
            Err(MetaDatError::UnsupportedVersion(1))
        );

        let mut buf: Vec<u8> = Vec::new();
        buf.extend_from_slice(&META_DAT_MAGIC);
        buf.extend_from_slice(&99u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        assert_eq!(
            parse_meta_dat(&buf),
            Err(MetaDatError::UnsupportedVersion(99))
        );
    }

    /// The refusal names the version it saw and the one this parser reads.
    #[test]
    fn unsupported_version_message_names_the_version_read() {
        assert_eq!(SUPPORTED_META_DAT_VERSIONS, &[META_DAT_VERSION]);
        let msg = MetaDatError::UnsupportedVersion(99).to_string();
        assert!(
            msg.contains("version 99") && msg.contains(&format!("version {META_DAT_VERSION}")),
            "the refusal must name both versions; got: {msg}"
        );
    }

    #[test]
    fn rejects_invalid_recording_id() {
        let mut buf: Vec<u8> = Vec::new();
        buf.extend_from_slice(&META_DAT_MAGIC);
        // Stamped from the constant, not written out: pinned to a superseded
        // number this payload would be refused for its VERSION and the
        // recording-id rule it exists to check would go untested behind a
        // passing assertion.
        buf.extend_from_slice(&META_DAT_VERSION.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u32.to_le_bytes());
        let bad = "not-a-uuid";
        encode_varint(bad.len() as u64, &mut buf);
        buf.extend_from_slice(bad.as_bytes());
        assert!(matches!(
            parse_meta_dat(&buf),
            Err(MetaDatError::InvalidRecordingId { .. })
        ));
    }

    #[test]
    fn ctfs_read_meta_dat_roundtrip() {
        let original = fixture_minimal();
        let meta_dat_bytes = serialize_meta_dat(&original);

        let dir = std::env::temp_dir().join(format!("ct-meta-dat-mod-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let ct_path = dir.join("trace.ct");
        write_minimal_ctfs(&ct_path, &[("meta.dat", &meta_dat_bytes)]).unwrap();

        let bytes = std::fs::read(&ct_path).unwrap();
        let extracted = read_meta_dat_from_ctfs(&bytes).expect("locate meta.dat");
        // The CTFS data block is padded to BLOCK_SIZE; the file size is
        // recorded in the entry so the extracted slice is trimmed to
        // exactly meta_dat_bytes.
        assert_eq!(extracted, meta_dat_bytes);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn is_canonical_uuid_v7_validates_format() {
        assert!(is_canonical_uuid_v7(TEST_RECORDING_ID));
        assert!(!is_canonical_uuid_v7(
            "01949FCC-7D92-7E9C-AAAA-BBBBBBBBBBBB"
        ));
        assert!(!is_canonical_uuid_v7(
            "01949fcc-7d92-4e9c-aaaa-bbbbbbbbbbbb"
        )); // version 4
        assert!(!is_canonical_uuid_v7(
            "01949fcc-7d92-7e9c-caaa-bbbbbbbbbbbb"
        )); // bad variant
        assert!(!is_canonical_uuid_v7(""));
    }

    // ── meta.dat version 7, container version 5 ────────────────────────

    /// A version 7 header from the specification (internal-files.md
    /// §"Metadata (meta.dat)"): `flags_ext` always present, and nothing after
    /// `recorder_id` but the flag-gated blocks.
    fn v7_bytes() -> Vec<u8> {
        let mut buf: Vec<u8> = Vec::new();
        buf.extend_from_slice(b"CTMD");
        buf.extend_from_slice(&7u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u32.to_le_bytes());
        buf.push(TEST_RECORDING_ID.len() as u8);
        buf.extend_from_slice(TEST_RECORDING_ID.as_bytes());
        buf.extend_from_slice(&[2, b'h', b'i']);
        buf.extend_from_slice(&[0]);
        buf.extend_from_slice(&[2, b'/', b'w']);
        buf.extend_from_slice(&[1, b'r']);
        buf
    }

    #[test]
    fn a_version_7_header_parses() {
        let m = parse_meta_dat(&v7_bytes()).expect("a version 7 header must parse");
        assert_eq!(m.version, 7);
        assert_eq!(m.program, "hi");
        assert_eq!(m.workdir, "/w");
        assert_eq!(m.recorder_id, "r");
    }

    /// `v7_bytes` with its argument count (the `0` after the program)
    /// replaced by `count` and `args` appended after it.
    fn v7_with_args(count: u64, args: &[&str]) -> Vec<u8> {
        let base = v7_bytes();
        // The argument count's offset: header, recording id, program.
        let at = 12 + 1 + TEST_RECORDING_ID.len() + 3;
        assert_eq!(base[at], 0, "the fixture's argument count");
        let mut buf = base[..at].to_vec();
        encode_varint(count, &mut buf);
        for arg in args {
            write_string(arg, &mut buf);
        }
        buf.extend_from_slice(&base[at + 1..]);
        buf
    }

    /// A count larger than the bytes left could hold is refused by name
    /// before anything is allocated for it: a container declaring 2^60
    /// arguments made `Vec::with_capacity` panic ("capacity overflow") in the
    /// session manager every client shares.
    #[test]
    fn an_argument_count_past_the_input_is_refused_before_allocating() {
        let err = parse_meta_dat(&v7_with_args(1 << 60, &[])).expect_err("2^60 arguments");
        assert!(
            matches!(
                err,
                MetaDatError::CountExceedsInput {
                    field: "args_count",
                    declared,
                    min_record_bytes: 1,
                    ..
                } if declared == 1 << 60
            ),
            "{err:?}"
        );
        assert!(
            err.to_string()
                .contains("args_count is 1152921504606846976"),
            "{err}"
        );
        // One more than the bytes left (workdir and recorder id: 5 bytes).
        assert!(matches!(
            parse_meta_dat(&v7_with_args(6, &[])),
            Err(MetaDatError::CountExceedsInput { remaining: 5, .. })
        ));
        // Honest counts parse.
        let m = parse_meta_dat(&v7_with_args(2, &["-v", "x"])).expect("two arguments");
        assert_eq!(m.args, ["-v", "x"]);
    }

    /// Through the parser: a filter-provenance count is held to 33 bytes an
    /// entry.  Two entries declared with one entry's bytes present (an empty
    /// path and a SHA-256) are refused for the count, before the first entry
    /// is read; at one byte an entry the count would pass and the second
    /// entry fail later, as a short string.
    #[test]
    fn a_provenance_count_past_its_entries_is_refused_by_the_parser() {
        let mut buf = v7_bytes();
        buf[6..8].copy_from_slice(&FLAG_HAS_TRACE_FILTER_PROVENANCE.to_le_bytes());
        encode_varint(2, &mut buf);
        write_string("", &mut buf);
        buf.extend_from_slice(&[7u8; 32]);
        let err = parse_meta_dat(&buf).expect_err("two entries, one present");
        assert!(
            matches!(
                err,
                MetaDatError::CountExceedsInput {
                    field: "filter_provenance_count",
                    declared: 2,
                    remaining: 33,
                    min_record_bytes: 33,
                }
            ),
            "{err:?}"
        );
        // Control: the same bytes declaring one entry parse.
        let mut one = v7_bytes();
        one[6..8].copy_from_slice(&FLAG_HAS_TRACE_FILTER_PROVENANCE.to_le_bytes());
        encode_varint(1, &mut one);
        write_string("", &mut one);
        one.extend_from_slice(&[7u8; 32]);
        let m = parse_meta_dat(&one).expect("one entry");
        assert_eq!(m.filter_provenance.len(), 1);
    }

    /// The bound is per record size: a provenance entry is at least 33
    /// bytes (a path's length and a SHA-256).
    #[test]
    fn a_count_is_bounded_by_its_records_smallest_size() {
        let mut pos = 0;
        let mut one = Vec::new();
        encode_varint(1, &mut one);
        let mut just = one.clone();
        just.extend_from_slice(&[0u8; 33]);
        assert_eq!(
            read_count(&just, &mut pos, "filter_provenance_count", 33),
            Ok(1)
        );
        let mut short = one;
        short.extend_from_slice(&[0u8; 32]);
        pos = 0;
        assert!(matches!(
            read_count(&short, &mut pos, "filter_provenance_count", 33),
            Err(MetaDatError::CountExceedsInput { remaining: 32, .. })
        ));
    }

    /// A member's declared size is refused past the per-member cap or past
    /// the container, before the reader allocates for it.
    #[test]
    fn a_member_declared_past_the_cap_or_the_container_is_refused() {
        for (size, expected) in [
            (1u64 << 40, "more than the 67108864 bytes"),
            (MAX_MEMBER_BYTES + 1, "more than the 67108864 bytes"),
            (5000, "more than the whole container"),
        ] {
            let raw = raw_v5(3, &[(0, "meta.dat", size, 1)]);
            let err = read_meta_dat_from_ctfs(&raw).expect_err("an oversized member");
            assert!(err.contains(expected), "{size}: {err}");
        }
    }

    /// Reading by position from the file gives what reading the bytes does.
    #[test]
    fn a_container_file_is_read_by_position() {
        let dir = tempfile::tempdir().unwrap();
        let ct = dir.path().join("trace.ct");
        let big: Vec<u8> = (0..3000u32).map(|i| (i % 251) as u8).collect();
        write_minimal_ctfs(&ct, &[("meta.dat", b"abc"), ("big", &big)]).unwrap();
        let file = CtfsFile::open(&ct).unwrap();
        let raw = std::fs::read(&ct).unwrap();
        assert_eq!(file.len(), raw.len() as u64);
        for name in ["meta.dat", "big", "absent"] {
            assert_eq!(
                read_ctfs_internal_file(&file, name).unwrap(),
                read_ctfs_internal_file(&raw, name).unwrap(),
                "{name}"
            );
        }
        assert_eq!(read_ctfs_internal_file(&file, "big").unwrap(), Some(big));
    }

    #[test]
    fn a_path_list_after_recorder_id_is_not_read() {
        let mut buf = v7_bytes();
        buf.extend_from_slice(&[1, 1, b'x']);
        assert!(
            matches!(
                parse_meta_dat(&buf),
                Err(MetaDatError::TrailingBytes { extra: 3 })
            ),
            "a version 5 path list after recorder_id must not be read"
        );
    }

    #[test]
    fn every_meta_dat_version_but_7_is_refused_by_name() {
        for v in [3u16, 4, 5, 6, 8] {
            let mut buf = v7_bytes();
            buf[4..6].copy_from_slice(&v.to_le_bytes());
            let err = parse_meta_dat(&buf).expect_err("another version must be refused");
            assert_eq!(err, MetaDatError::UnsupportedVersion(v));
            let msg = err.to_string();
            assert!(
                msg.contains(&format!("version {v}")) && msg.contains("version 7"),
                "the refusal names neither version: {msg}"
            );
        }
        assert_eq!(
            parse_meta_dat(NIM_WRITTEN_V5_META_DAT),
            Err(MetaDatError::UnsupportedVersion(5))
        );
    }

    const BIT63: u64 = 1 << 63;

    /// A raw version 5 container of `blocks` 1024-byte blocks with the given
    /// `(slot, name, size, map_block)` entries.
    fn raw_v5(blocks: usize, entries: &[(usize, &str, u64, u64)]) -> Vec<u8> {
        raw_container(1024, 8, blocks, entries)
    }

    /// A raw version 5 container of `blocks` blocks of `block_size` bytes
    /// whose header declares `max_entries` root entries (`0`: auto-fill),
    /// with the given `(slot, name, size, map_block)` entries.
    fn raw_container(
        block_size: u32,
        max_entries: u32,
        blocks: usize,
        entries: &[(usize, &str, u64, u64)],
    ) -> Vec<u8> {
        let mut buf = vec![0u8; blocks * block_size as usize];
        buf[0..5].copy_from_slice(&CTFS_MAGIC);
        buf[5] = 5;
        buf[8..12].copy_from_slice(&block_size.to_le_bytes());
        buf[12..16].copy_from_slice(&max_entries.to_le_bytes());
        for &(slot, name, size, map_block) in entries {
            let off = 16 + slot * 24;
            buf[off..off + 8].copy_from_slice(&size.to_le_bytes());
            buf[off + 8..off + 16].copy_from_slice(&map_block.to_le_bytes());
            buf[off + 16..off + 24].copy_from_slice(&base40_encode(name).to_le_bytes());
        }
        buf
    }

    #[test]
    fn a_container_of_another_version_is_refused_by_name() {
        for v in [3u8, 4, 7] {
            let mut raw = raw_v5(2, &[(0, "meta.dat", 2, BIT63 | 1)]);
            raw[5] = v;
            let err = read_meta_dat_from_ctfs(&raw)
                .expect_err("another container version must be refused");
            assert!(
                err.contains(&format!("version {v}")) && err.contains('5'),
                "the refusal names neither version: {err}"
            );
        }
    }

    /// `ctfs-container.md` §2: a tagged `MapBlock` is the member's only data
    /// block; an untagged one is a mapping whatever `Size` says.
    #[test]
    fn version_5_members_are_read_in_each_form() {
        let mut raw = raw_v5(4, &[(0, "meta.dat", 3, BIT63 | 1), (1, "paths.dat", 2, 2)]);
        raw[1024..1027].copy_from_slice(b"abc");
        raw[2 * 1024..2 * 1024 + 8].copy_from_slice(&3u64.to_le_bytes());
        raw[3 * 1024..3 * 1024 + 2].copy_from_slice(b"xy");
        assert_eq!(read_meta_dat_from_ctfs(&raw).unwrap(), b"abc");
        assert_eq!(ctfs_internal_file_size(&raw, "paths.dat").unwrap(), Some(2));
    }

    /// `ctfs-container.md` §4, "Null block pointers on the read path".
    #[test]
    fn a_null_or_oversized_direct_member_is_refused() {
        for (size, map_block, what) in [
            (3u64, 0u64, "MapBlock 0 with a size"),
            (3, BIT63, "a tagged block 0"),
            (2000, BIT63 | 1, "a direct member past one block"),
        ] {
            let raw = raw_v5(3, &[(0, "meta.dat", size, map_block)]);
            let err = read_meta_dat_from_ctfs(&raw).expect_err(what);
            assert!(
                err.contains("meta.dat") && !err.contains("truncat"),
                "{what}: {err}"
            );
        }
    }

    /// `paths.dat` and `paths.off`, with the other three interning tables
    /// empty: a container carries the four tables all four or none.
    fn with_empty_tables<'a>(dat: &'a [u8], off: &'a [u8]) -> Vec<(&'a str, &'a [u8])> {
        const EMPTY_OFF: &[u8] = &[0; 8];
        vec![
            ("paths.dat", dat),
            ("paths.off", off),
            ("funcs.dat", &[]),
            ("funcs.off", EMPTY_OFF),
            ("types.dat", &[]),
            ("types.off", EMPTY_OFF),
            ("varnames.dat", &[]),
            ("varnames.off", EMPTY_OFF),
        ]
    }

    /// A container with `paths.dat` but not the other three interning tables
    /// is refused by name, as every reader of the format refuses it
    /// (`internal-files.md` §"Interning Tables": all four or none).
    #[test]
    fn paths_without_the_other_three_tables_is_refused() {
        let dir = std::env::temp_dir().join(format!("ct-meta-dat-partial-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let ct = dir.join("trace.ct");
        let off = [0u64, 5].map(u64::to_le_bytes).concat();
        write_minimal_ctfs(&ct, &[("paths.dat", b"/a.rs"), ("paths.off", &off)]).unwrap();
        let raw = std::fs::read(&ct).unwrap();
        assert_eq!(
            read_source_paths_from_ctfs(&raw, 0),
            Err("the container carries paths.dat, paths.off but not funcs.dat, funcs.off, types.dat, \
                 types.off, varnames.dat, varnames.off: the interning tables paths, funcs, types and \
                 varnames are carried all four or none (internal-files.md \"Interning Tables\")"
                .to_string())
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The source paths are `paths.dat`'s records, in either record layout.
    #[test]
    fn source_paths_are_read_from_paths_dat() {
        let dir = std::env::temp_dir().join(format!("ct-meta-dat-paths-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let ct = dir.join("trace.ct");

        let (dat, off) = (
            b"/a.rs/bb.rs".to_vec(),
            [0u64, 5, 11].map(u64::to_le_bytes).concat(),
        );
        write_minimal_ctfs(&ct, &with_empty_tables(&dat, &off)).unwrap();
        let raw = std::fs::read(&ct).unwrap();
        assert_eq!(
            read_source_paths_from_ctfs(&raw, 0).unwrap(),
            vec!["/a.rs", "/bb.rs"]
        );

        // Layout A / line-count records: `path_len` + path + a tail.
        let mut framed = vec![5u8];
        framed.extend_from_slice(b"/a.rs");
        framed.push(40);
        let off = [0u64, framed.len() as u64].map(u64::to_le_bytes).concat();
        write_minimal_ctfs(&ct, &with_empty_tables(&framed, &off)).unwrap();
        let raw = std::fs::read(&ct).unwrap();
        assert_eq!(
            read_source_paths_from_ctfs(&raw, FLAG_HAS_LINE_COUNT_TABLE).unwrap(),
            vec!["/a.rs"]
        );

        // A column-aware record stating `line_count = 0` (the conventional
        // table, with no `line_lengths` after it) sits between two records
        // with explicit tables; every path is still its own record's.
        let mut column_aware = vec![5u8];
        column_aware.extend_from_slice(b"/a.rs");
        column_aware.extend_from_slice(&[2, 24, 2]);
        let first_end = column_aware.len() as u64;
        column_aware.push(6);
        column_aware.extend_from_slice(b"/c.bin");
        column_aware.push(0);
        let second_end = column_aware.len() as u64;
        column_aware.push(6);
        column_aware.extend_from_slice(b"/bb.rs");
        column_aware.extend_from_slice(&[1, 10]);
        let off = [0u64, first_end, second_end, column_aware.len() as u64]
            .map(u64::to_le_bytes)
            .concat();
        write_minimal_ctfs(&ct, &with_empty_tables(&column_aware, &off)).unwrap();
        let raw = std::fs::read(&ct).unwrap();
        assert_eq!(
            read_source_paths_from_ctfs(&raw, FLAG_HAS_COLUMN_AWARE_STEPS).unwrap(),
            vec!["/a.rs", "/c.bin", "/bb.rs"]
        );

        write_minimal_ctfs(&ct, &[("meta.dat", b"m")]).unwrap();
        let raw = std::fs::read(&ct).unwrap();
        assert!(read_source_paths_from_ctfs(&raw, 0).unwrap().is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The test writer lays members out as version 5 requires, and a member
    /// past one block is read back through its mapping.
    #[test]
    fn the_test_writer_writes_version_5_layouts() {
        let dir = std::env::temp_dir().join(format!("ct-meta-dat-layout-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let ct = dir.join("trace.ct");
        let big: Vec<u8> = (0..3000u32).map(|i| (i % 251) as u8).collect();
        write_minimal_ctfs(&ct, &[("empty", &[]), ("small", b"abc"), ("big", &big)]).unwrap();
        let raw = std::fs::read(&ct).unwrap();
        assert_eq!(raw[5], 5);
        let entry = |slot: u64| read_u64_at(&raw, 16 + slot * 24 + 8).unwrap().unwrap();
        assert_eq!(entry(0), 0, "an empty member owns no block");
        assert_ne!(entry(1) & BIT63, 0, "a one-block member is direct");
        assert_eq!(entry(2) & BIT63, 0, "a larger member is mapped");
        assert_eq!(raw.len(), 1024 * (1 + 1 + 1 + 3));
        assert_eq!(
            read_ctfs_internal_file(&raw, "empty").unwrap(),
            Some(Vec::new())
        );
        assert_eq!(
            read_ctfs_internal_file(&raw, "small").unwrap(),
            Some(b"abc".to_vec())
        );
        assert_eq!(read_ctfs_internal_file(&raw, "big").unwrap(), Some(big));
        assert_eq!(read_ctfs_internal_file(&raw, "absent").unwrap(), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A version 6 full container with no whole-file scheme is read, its
    /// entries at 24; every v6 value this reader does not implement is
    /// refused by name (`ctfs-container.md` §1a-§1c).
    #[test]
    fn version_6_full_containers_are_read_and_other_fields_refused() {
        let v6 = |profile: u8, compression: u8, reserved: u8| {
            let mut raw = vec![0u8; 2 * 1024];
            raw[0..5].copy_from_slice(&CTFS_MAGIC);
            raw[5] = 6;
            raw[8..12].copy_from_slice(&1024u32.to_le_bytes());
            raw[12..16].copy_from_slice(&8u32.to_le_bytes());
            raw[16] = profile;
            raw[17] = compression;
            raw[23] = reserved;
            raw[24..32].copy_from_slice(&3u64.to_le_bytes());
            raw[32..40].copy_from_slice(&(BIT63 | 1).to_le_bytes());
            raw[40..48].copy_from_slice(&base40_encode("meta.dat").to_le_bytes());
            raw[1024..1027].copy_from_slice(b"abc");
            raw
        };
        assert_eq!(read_meta_dat_from_ctfs(&v6(0, 0, 0)).unwrap(), b"abc");
        for (p, c, r, what) in [
            (1, 0, 0, "profile 1"),
            (0, 1, 0, "compression 1"),
            (0, 0, 2, "reserved"),
        ] {
            let err = read_meta_dat_from_ctfs(&v6(p, c, r)).unwrap_err();
            assert!(err.contains(what), "{what}: {err}");
        }
    }

    // ── Edges of the header, the recording id and the flag-gated blocks ──

    /// An input shorter than the magic and version is refused as short,
    /// whatever its first bytes are: the parser never reads past its end.
    #[test]
    fn an_input_shorter_than_magic_and_version_is_refused_as_short() {
        let buf = v7_bytes();
        for len in 0..6 {
            assert_eq!(
                parse_meta_dat(&buf[..len]),
                Err(MetaDatError::TooShort { got: len }),
                "a {len}-byte input"
            );
        }
    }

    /// RFC 9562 §4.1 and §5.7: the variant nibble (index 19) is one of `8`,
    /// `9`, `a`, `b`, and the hyphens sit at indices 8, 13, 18 and 23 — a
    /// hex digit in a hyphen's place is not the canonical form.
    #[test]
    fn a_recording_id_needs_each_variant_and_each_hyphen_in_place() {
        for variant in ["8", "9", "a", "b"] {
            let mut id = TEST_RECORDING_ID.to_owned();
            id.replace_range(19..20, variant);
            assert!(is_canonical_uuid_v7(&id), "variant {variant}: {id}");
        }
        for at in [8usize, 13, 18, 23] {
            let mut id = TEST_RECORDING_ID.to_owned();
            id.replace_range(at..at + 1, "f");
            assert!(!is_canonical_uuid_v7(&id), "no hyphen at {at}: {id}");
        }
        assert!(!is_canonical_uuid_v7(&format!("{TEST_RECORDING_ID}0")));
        assert!(!is_canonical_uuid_v7(&TEST_RECORDING_ID[..35]));
    }

    /// Every flag-gated block reads back as written: the MCR counters in
    /// their order (`total_events` before `total_checkpoints`), the
    /// replay-launch byte either way, and the layout hash little-endian.
    #[test]
    fn the_flag_gated_blocks_read_back_as_written() {
        for aslr_disabled in [true, false] {
            let mut meta = fixture_minimal();
            meta.flags =
                FLAG_HAS_MCR_FIELDS | FLAG_HAS_REPLAY_LAUNCH_FIELDS | FLAG_HAS_LAYOUT_SNAPSHOT;
            meta.mcr = Some(McrFields {
                tick_source: 1,
                total_threads: 2,
                atomic_mode: 3,
                total_events: 40_000,
                total_checkpoints: 12,
                start_time_unix_us: 1_700_000_000_000_000,
                platform: "linux-x86_64".to_owned(),
                tick_granularity: "instruction".to_owned(),
                tick_source_str: "rdtsc".to_owned(),
                atomic_mode_str: "seq".to_owned(),
                start_time_str: "2023-11-14T22:13:20Z".to_owned(),
                hook_profile: "default".to_owned(),
                hook_strategies: vec!["plt".to_owned(), "inline".to_owned()],
            });
            meta.replay_launch = Some(ReplayLaunchFields { aslr_disabled });
            meta.layout_snapshot = Some(LayoutSnapshotFields {
                layout_hash: 0x0102_0304_0506_0708,
                layout_fingerprint: vec![9, 8, 7],
            });
            let bytes = serialize_meta_dat(&meta);
            // The hash is stored least significant byte first.
            let hash_at = bytes.len() - 1 - 3 - 8;
            assert_eq!(bytes[hash_at..hash_at + 8], [8, 7, 6, 5, 4, 3, 2, 1]);
            let parsed = parse_meta_dat(&bytes).expect("every block parses");
            assert_eq!(parsed, meta);
        }
    }

    /// A header that announces the replay-launch block but ends before its
    /// one byte is refused as short instead of being read past its end.
    #[test]
    fn a_replay_launch_block_without_its_byte_is_refused() {
        let mut buf = v7_bytes();
        buf[6..8].copy_from_slice(&FLAG_HAS_REPLAY_LAUNCH_FIELDS.to_le_bytes());
        assert_eq!(
            parse_meta_dat(&buf),
            Err(MetaDatError::StringEof {
                declared_len: 1,
                remaining: 0,
            })
        );
    }

    // ── Container layouts the tests above leave open ──────────────────────

    /// Every block size the format allows (`ctfs-container.md` §1: 1024,
    /// 2048, 4096) is read, with a direct member's data at
    /// `block * block_size`; any other size is refused by name.
    #[test]
    fn every_allowed_block_size_is_read() {
        for block_size in [1024u32, 2048, 4096] {
            let at = block_size as usize;
            let mut raw = raw_container(block_size, 8, 2, &[(0, "meta.dat", 3, BIT63 | 1)]);
            raw[at..at + 3].copy_from_slice(b"abc");
            assert_eq!(
                read_meta_dat_from_ctfs(&raw).unwrap(),
                b"abc",
                "{block_size}-byte blocks"
            );
        }
        let raw = raw_container(512, 8, 4, &[(0, "meta.dat", 3, BIT63 | 1)]);
        assert_eq!(
            read_meta_dat_from_ctfs(&raw).unwrap_err(),
            "invalid CTFS block size 512"
        );
    }

    /// `max_entries = 0` (auto-fill) gives the root directory the rest of
    /// block 0: (1024 - 16) / 24 = 42 entries, and the last of them is
    /// searched like the first.
    #[test]
    fn an_auto_filled_directory_is_searched_to_its_last_entry() {
        let last = (1024 - 16) / 24 - 1;
        let mut raw = raw_container(1024, 0, 2, &[(last, "meta.dat", 3, BIT63 | 1)]);
        raw[1024..1027].copy_from_slice(b"abc");
        assert_eq!(read_meta_dat_from_ctfs(&raw).unwrap(), b"abc");
    }

    /// A header declaring more entries than the container holds is searched
    /// as far as the container holds whole entries: a member of a short
    /// container is still found.
    #[test]
    fn a_directory_declared_past_the_container_is_searched_as_far_as_it_goes() {
        let mut raw = raw_container(1024, 100_000, 2, &[(0, "meta.dat", 3, BIT63 | 1)]);
        raw[1024..1027].copy_from_slice(b"abc");
        assert_eq!(read_meta_dat_from_ctfs(&raw).unwrap(), b"abc");
        assert!(!ctfs_has_member(&raw, "absent").unwrap());
    }

    /// A member of exactly one block is direct (`ctfs-container.md` §2) and
    /// read whole; a mapped member is read whole too, block by block.
    #[test]
    fn a_member_of_exactly_one_block_and_a_mapped_member_are_read_whole() {
        let dir = tempfile::tempdir().unwrap();
        let ct = dir.path().join("trace.ct");
        let one_block: Vec<u8> = (0..1024u32).map(|i| (i % 253) as u8).collect();
        let two_blocks: Vec<u8> = (0..2048u32).map(|i| (i % 241) as u8).collect();
        write_minimal_ctfs(&ct, &[("meta.dat", &one_block), ("steps.dat", &two_blocks)]).unwrap();
        let raw = std::fs::read(&ct).unwrap();
        assert_ne!(
            read_u64_at(&raw, 16 + 8).unwrap().unwrap() & BIT63,
            0,
            "a one-block member is direct"
        );
        assert_eq!(read_meta_dat_from_ctfs(&raw).unwrap(), one_block);
        assert_eq!(
            read_ctfs_internal_file(&raw, "steps.dat").unwrap(),
            Some(two_blocks)
        );
    }

    /// An empty member is present; it has no size to report (nothing to
    /// derive an event count from), while a non-empty member reports its own.
    #[test]
    fn an_empty_member_is_present_without_a_size() {
        let dir = tempfile::tempdir().unwrap();
        let ct = dir.path().join("trace.ct");
        write_minimal_ctfs(&ct, &[("empty", &[]), ("steps.dat", &[1u8; 1500])]).unwrap();
        let raw = std::fs::read(&ct).unwrap();
        assert!(ctfs_has_member(&raw, "empty").unwrap());
        assert!(ctfs_has_member(&raw, "steps.dat").unwrap());
        assert!(!ctfs_has_member(&raw, "absent").unwrap());
        assert_eq!(ctfs_internal_file_size(&raw, "empty").unwrap(), None);
        assert_eq!(
            ctfs_internal_file_size(&raw, "steps.dat").unwrap(),
            Some(1500)
        );
        assert_eq!(ctfs_internal_file_size(&raw, "absent").unwrap(), None);
    }

    /// `paths.off` holds one offset more than `paths.dat` has records, so an
    /// empty one is refused by name — as one whose length is not a multiple
    /// of 8 is — rather than read as "minus one records".
    #[test]
    fn an_empty_or_ragged_paths_off_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        let ct = dir.path().join("trace.ct");
        for (off, len) in [(&[][..], 0usize), (&[0u8; 12][..], 12)] {
            write_minimal_ctfs(&ct, &with_empty_tables(b"/a.rs", off)).unwrap();
            let raw = std::fs::read(&ct).unwrap();
            assert_eq!(
                read_source_paths_from_ctfs(&raw, 0),
                Err(format!(
                    "paths.off: length {len} is not a non-zero multiple of 8"
                ))
            );
        }
    }
}
