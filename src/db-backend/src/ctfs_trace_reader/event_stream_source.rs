//! Seekable, on-demand `events.dat` I/O-event source for the db-backend.
//!
//! M0 deliverable 4 ("a seekable path for `events()`") in the BlockTracer
//! "Browser Replay Gate": until now the only way to get a trace's I/O events
//! into `Db::events` was to materialise them all at open, through the Nim FFI's
//! `event_fields(i)` loop in `open_new_format_nim`. That is not reachable from
//! the browser (the Nim reader needs a filesystem path and is not in the wasm
//! build), and it is bounded by nothing but trace size.
//!
//! This module is the third sibling of [`super::call_stream_source`] and
//! [`super::step_value_stream_source`], for the M23c `events.dat` /
//! `events.idx` pair: reading event `i` decompresses ONLY the one Zstd chunk
//! that holds it, and a contiguous page decompresses only the chunks the page
//! spans.
//!
//! # Why the decode is borrowed from `call_stream_reader`
//!
//! `events.dat` and `calls.dat` share their container framing exactly — a
//! `[chunk_size: u32 LE][chunk_offset: u64 LE]…` index, and Zstd chunks of
//! varint-length-prefixed records — and differ only in the per-record payload.
//! The sibling `codetracer_trace_reader` crate has a reader for `events.dat`
//! ([`codetracer_trace_reader::io_event_stream_reader`]) but it is declared
//! `#[cfg(not(target_arch = "wasm32"))]` there, because its chunk decompression
//! calls `zstd::decode_all` with no pure-Rust arm. Its `calls.dat` sibling
//! *does* have that arm (`ruzstd` under `cfg(target_arch = "wasm32")`) and is
//! compiled for wasm32, so this module reuses
//! [`codetracer_trace_reader::call_stream_reader::decode_chunk_records`] for
//! the container framing and applies
//! [`codetracer_trace_writer::event_stream::IoEventRecord::decode`] to each
//! record. One decompressor, already correct on both targets — rather than a
//! second `cfg` split maintained here.
//!
//! # Concurrency
//!
//! As with the call/step/value sources, the one-chunk decompression cache means
//! reads take `&mut self`, so the reader is held behind a [`Mutex`] and the
//! source as a whole is `Send + Sync` behind an `Arc<dyn TraceReader>`.
//!
//! # Step-range scans
//!
//! [`SeekableEventStream::events_in_step_range`] answers "the events of the
//! steps `(after, through]`", which is what every forward move asks for its
//! terminal output. A writer appends each event at the step it happens on, so
//! `step_id` never decreases in record order and a range's events are one
//! contiguous run of records. The stream remembers where its last scan
//! stopped, so consecutive moves resume there instead of searching, and a jump
//! finds the run with a galloping search over the chunks.
//!
//! The writer does not enforce that order (`register_io_event_at` takes the
//! step from its caller), so the scans check it on every record they read. A
//! stream caught out of order stops answering step ranges, and its reader
//! filters the whole event list instead: slower, but it loses no event. A
//! seek cannot see disorder in the chunks it skips; that is the price of
//! not reading them.

use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

use codetracer_trace_types::{EventLogKind, StepId};

use codetracer_trace_reader::ChunkForm;
use codetracer_trace_reader::call_stream_reader::decode_chunk_records;
use codetracer_trace_writer::event_stream::IoEventRecord;

use crate::db::DbRecordEvent;

use super::ctfs_container::CtfsReader;

/// A parsed `events.idx`: the per-chunk byte offsets into `events.dat`.
#[derive(Debug)]
struct EventsIndex {
    chunk_size: usize,
    chunk_offsets: Vec<u64>,
}

impl EventsIndex {
    fn parse(idx: &[u8]) -> Result<EventsIndex, String> {
        if idx.len() < 4 {
            return Err("events.idx: too short for chunk_size header".to_string());
        }
        let chunk_size = u32::from_le_bytes([idx[0], idx[1], idx[2], idx[3]]) as usize;
        if chunk_size == 0 {
            return Err("events.idx: chunk_size is zero".to_string());
        }
        let mut chunk_offsets = Vec::new();
        let mut pos = 4usize;
        while pos + 8 <= idx.len() {
            let mut buf = [0u8; 8];
            buf.copy_from_slice(&idx[pos..pos + 8]);
            chunk_offsets.push(u64::from_le_bytes(buf));
            pos += 8;
        }
        Ok(EventsIndex {
            chunk_size,
            chunk_offsets,
        })
    }
}

/// The records of one chunk of a compact container's `events.dat`: the
/// chunk's content as it is, each record framed by its varint length.
fn stored_chunk_records(content: &[u8]) -> Result<Vec<Vec<u8>>, String> {
    let mut records = Vec::new();
    let mut pos = 0usize;
    while pos < content.len() {
        let len = codetracer_trace_writer::column_aware::decode_varint(content, &mut pos)? as usize;
        let end = pos
            .checked_add(len)
            .filter(|&end| end <= content.len())
            .ok_or_else(|| format!("record {} extends past the end of its chunk", records.len()))?;
        records.push(content[pos..end].to_vec());
        pos = end;
    }
    Ok(records)
}

/// Where the last step-range scan stopped: the position the next scan resumes
/// from.
///
/// The invariant, which every scan re-establishes: every record before `index`
/// has a `step_id` at or below `after`, and the record AT `index` — when
/// `index` is not the end of the stream — has a `step_id` above it. So `index`
/// is exactly where the events of a range `(after, …]` start, and `next_step`
/// tells, without touching a chunk, whether a range `(after, through]` holds
/// any event at all.
#[derive(Debug, Clone, Copy)]
struct StepCursor {
    after: i64,
    index: usize,
    /// The `step_id` of the record at `index`; `None` when `index` is the end
    /// of the stream.
    next_step: Option<i64>,
}

/// The step an `events.dat` record belongs to, as the db-backend numbers
/// steps: the same conversion [`io_event_record_to_db_event`] makes, so a
/// step-range scan selects exactly the events a filter over the decoded
/// events would.
fn record_step(record: &IoEventRecord) -> i64 {
    record.step_id as i64
}

/// Why a step-range scan stopped before the end of its range.
#[derive(Debug)]
enum ScanStop {
    /// A record the scan read broke step order. Where a range's events lie
    /// can then no longer be found by seeking.
    OutOfStepOrder(String),
    /// A chunk could not be read or decoded.
    Unreadable(String),
}

impl From<String> for ScanStop {
    fn from(error: String) -> Self {
        ScanStop::Unreadable(error)
    }
}

/// The bytes + index of an `events.dat` stream, plus the one-chunk cache.
struct EventsReader {
    index: EventsIndex,
    dat: Vec<u8>,
    /// Whether a chunk is a zstd frame (full container) or its content
    /// (compact container, `ctfs-container.md` §1f).
    form: ChunkForm,
    record_count: u64,
    cached_chunk: Option<(usize, Vec<IoEventRecord>)>,
    /// Where the last [`SeekableEventStream::events_in_step_range`] scan
    /// stopped; `None` before the first scan and after a failed one.
    ///
    /// It describes the stream as opened, which is all the stream ever is:
    /// a follow-mode refresh (`CTFSTraceReader::refresh`) does not reopen
    /// `events.dat`. A refresh that appends records must reset it, because a
    /// cursor at the end of the stream (`next_step: None`) answers "no events
    /// above this step" without reading anything.
    step_cursor: Option<StepCursor>,
    /// Set, for good, when a scan reads records out of step order: from then
    /// on the stream answers no step range (see the module documentation).
    out_of_step_order: bool,
}

impl EventsReader {
    /// Decompress `chunk_number` (unless it is already cached) and return
    /// whether a *new* chunk had to be inflated.
    fn ensure_chunk(&mut self, chunk_number: usize) -> Result<bool, String> {
        if matches!(&self.cached_chunk, Some((c, _)) if *c == chunk_number) {
            return Ok(false);
        }
        let Some(&start) = self.index.chunk_offsets.get(chunk_number) else {
            return Err(format!(
                "events.dat: chunk {chunk_number} does not exist (events.idx lists {})",
                self.index.chunk_offsets.len()
            ));
        };
        let start = start as usize;
        let end = if chunk_number + 1 < self.index.chunk_offsets.len() {
            self.index.chunk_offsets[chunk_number + 1] as usize
        } else {
            self.dat.len()
        };
        if start > end || end > self.dat.len() {
            return Err(format!(
                "events.dat: chunk {chunk_number} offsets [{start}, {end}) out of range (dat len {})",
                self.dat.len()
            ));
        }
        let chunk = &self.dat[start..end];
        let raw_records = match self.form {
            ChunkForm::Framed => decode_chunk_records(chunk),
            ChunkForm::Stored => stored_chunk_records(chunk),
        }
        .map_err(|e| format!("events.dat: chunk {chunk_number}: {e}"))?;
        let mut records = Vec::with_capacity(raw_records.len());
        for (within, raw) in raw_records.iter().enumerate() {
            records.push(
                IoEventRecord::decode(raw)
                    .map_err(|e| format!("events.dat: chunk {chunk_number} record {within}: {e}"))?,
            );
        }
        self.cached_chunk = Some((chunk_number, records));
        Ok(true)
    }
}

/// A seekable, on-demand view over a container's `events.dat` I/O-event stream.
pub struct SeekableEventStream {
    reader: Mutex<EventsReader>,
    record_count: AtomicU64,
    chunk_size: usize,
    /// Number of *distinct* Zstd chunks inflated since the source was opened —
    /// the observable bounded-decompression property. Reading a single event, or
    /// a page that fits in one chunk, must move this by at most one.
    chunk_decompressions: AtomicU64,
}

impl std::fmt::Debug for SeekableEventStream {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SeekableEventStream")
            .field("record_count", &self.record_count.load(Ordering::Relaxed))
            .field("chunk_size", &self.chunk_size)
            .field(
                "chunk_decompressions",
                &self.chunk_decompressions.load(Ordering::Relaxed),
            )
            .finish()
    }
}

impl SeekableEventStream {
    /// Open the seekable I/O-event stream through an already-open
    /// [`CtfsReader`], so the bytes come from the caller's current source
    /// (a file, an overlay, or the browser's in-memory VFS) rather than from a
    /// reopened filesystem path.
    ///
    /// Returns `Ok(None)` when the container carries no `events.dat` (decided by
    /// structural presence, not the `has_io_event_stream` hint bit) — the caller
    /// then keeps whatever materialised events it already has.
    pub fn open_from_ctfs(ctfs: &mut CtfsReader) -> Result<Option<SeekableEventStream>, String> {
        // Existence is answered by STRUCTURAL PRESENCE of `events.dat`, never by
        // `meta.dat`'s `has_io_event_stream` hint bit — a writer may stamp that
        // bit only at close, so gating on it would refuse an I/O-event stream that
        // structurally exists in a still-recording trace (trace-format spec:
        // "Stream-presence flags are a hint, not a gate").
        let dat = match ctfs.read_file("events.dat") {
            Ok(dat) => dat,
            Err(_) => return Ok(None),
        };
        let idx = ctfs
            .read_file("events.idx")
            .map_err(|e| format!("events.idx missing despite events.dat presence: {e}"))?;

        let index = EventsIndex::parse(&idx)?;
        let chunk_size = index.chunk_size;

        // The record count: every chunk but the last holds `chunk_size`
        // records; the last holds however many decode out of it. Establishing
        // the count therefore inflates exactly ONE chunk at open (the last),
        // never the whole stream.
        let mut reader = EventsReader {
            index,
            dat,
            form: ctfs.chunk_form(),
            record_count: 0,
            cached_chunk: None,
            step_cursor: None,
            out_of_step_order: false,
        };
        let record_count = if reader.index.chunk_offsets.is_empty() {
            0
        } else {
            let last_chunk = reader.index.chunk_offsets.len() - 1;
            reader.ensure_chunk(last_chunk)?;
            let last_records = reader.cached_chunk.as_ref().map(|(_, r)| r.len()).unwrap_or(0);
            (last_chunk * chunk_size + last_records) as u64
        };
        reader.record_count = record_count;

        Ok(Some(SeekableEventStream {
            reader: Mutex::new(reader),
            record_count: AtomicU64::new(record_count),
            chunk_size,
            chunk_decompressions: AtomicU64::new(0),
        }))
    }

    /// Total number of I/O events in the stream.
    pub fn event_count(&self) -> usize {
        self.record_count.load(Ordering::Relaxed) as usize
    }

    /// The fixed records-per-chunk seek granularity.
    pub fn chunk_size(&self) -> usize {
        self.chunk_size
    }

    /// Number of *distinct* Zstd chunks inflated so far.
    pub fn chunk_decompressions(&self) -> u64 {
        self.chunk_decompressions.load(Ordering::Relaxed)
    }

    /// The records of chunk `chunk_number`, decompressing it unless it is the
    /// cached chunk, and counting the decompression when it is not.
    fn chunk_records<'r>(
        &self,
        reader: &'r mut EventsReader,
        chunk_number: usize,
    ) -> Result<&'r [IoEventRecord], String> {
        if reader.ensure_chunk(chunk_number)? {
            self.chunk_decompressions.fetch_add(1, Ordering::Relaxed);
        }
        Ok(reader
            .cached_chunk
            .as_ref()
            .map(|(_, records)| records.as_slice())
            .unwrap_or(&[]))
    }

    /// Fetch one event by index, decompressing only its chunk. `None` for an
    /// out-of-range index.
    pub fn event(&self, index: usize) -> Option<DbRecordEvent> {
        if index as u64 >= self.record_count.load(Ordering::Relaxed) {
            return None;
        }
        let mut reader = self.reader.lock().ok()?;
        let records = match self.chunk_records(&mut reader, index / self.chunk_size) {
            Ok(records) => records,
            Err(e) => {
                log::warn!("events.dat: read of event {index} failed: {e}");
                return None;
            }
        };
        match io_event_record_to_db_event(records.get(index % self.chunk_size)?) {
            Ok(event) => Some(event),
            Err(e) => {
                log::error!("events.dat: event {index} refused: {e}");
                None
            }
        }
    }

    /// Fetch a contiguous page of events, decompressing only the chunks the
    /// page spans. `start` past the end yields an empty page; a page that runs
    /// past the end is clamped.
    pub fn page(&self, start: usize, len: usize) -> Vec<DbRecordEvent> {
        let total = self.record_count.load(Ordering::Relaxed) as usize;
        if start >= total || len == 0 {
            return Vec::new();
        }
        let end = std::cmp::min(start + len, total);
        let mut out = Vec::with_capacity(end - start);
        for index in start..end {
            match self.event(index) {
                Some(event) => out.push(event),
                None => break,
            }
        }
        out
    }

    /// Materialise every event. This is the DELIBERATELY unbounded accessor,
    /// kept for the callers that still want a whole `Db::events` vector; it is
    /// separate from [`Self::page`] so that a caller which materialises is
    /// visible at the call site rather than hidden behind an innocuous name.
    pub fn all_events(&self) -> Vec<DbRecordEvent> {
        let total = self.record_count.load(Ordering::Relaxed) as usize;
        self.page(0, total)
    }

    /// The events whose `step_id` lies in `(after, through]` — after `after`,
    /// up to and including `through` — in record order.
    ///
    /// This is the lookup a move's output events need
    /// ([`crate::trace_reader::TraceReader::events_in_step_range`]). The
    /// range's events are one contiguous run of records (see the module
    /// documentation), so the scan finds where the run starts, reads it, and
    /// stops at the first record past `through`. It inflates the chunks the run
    /// spans, plus — only when the range does not start where the previous scan
    /// stopped — the O(log d) chunks a galloping search probes to find the
    /// run's start `d` chunks away.
    ///
    /// Consecutive forward moves are the common case: each range starts where
    /// the previous one ended, the previous scan stopped exactly there, and it
    /// kept the step of the record it stopped at. An empty range, which is most
    /// single-step moves, is then answered without inflating anything, and a
    /// non-empty one inflates only the chunks its events span, usually just
    /// the one already cached.
    ///
    /// An empty or reversed range (`through <= after`) has no events. A chunk
    /// that cannot be read ends the scan: the events before it are returned
    /// and the failure is logged, as [`Self::page`] does.
    ///
    /// `None` means the stream cannot answer: a scan, this one or an earlier
    /// one, read records out of step order, so a range's events may lie
    /// anywhere and only a filter over every event finds them all. The caller
    /// filters the whole list then.
    pub fn events_in_step_range(&self, after: StepId, through: StepId) -> Option<Vec<DbRecordEvent>> {
        let mut events = Vec::new();
        if through.0 <= after.0 || self.event_count() == 0 {
            return Some(events);
        }
        let Ok(mut reader) = self.reader.lock() else {
            log::warn!(
                "events.dat: reader lock poisoned; no events read for steps ({}, {}]",
                after.0,
                through.0
            );
            return Some(events);
        };
        if reader.out_of_step_order {
            return None;
        }
        match self.scan_step_range(&mut reader, after.0, through.0, &mut events) {
            Ok(()) => Some(events),
            Err(ScanStop::OutOfStepOrder(e)) => {
                reader.out_of_step_order = true;
                reader.step_cursor = None;
                log::warn!(
                    "events.dat is not in step order ({e}); its step ranges are filtered from the whole event list \
                     from now on"
                );
                None
            }
            Err(ScanStop::Unreadable(e)) => {
                // Where a failed scan stopped says nothing reliable about the
                // stream, so the next scan searches afresh.
                reader.step_cursor = None;
                log::warn!(
                    "events.dat: scan of steps ({}, {}] stopped after {} events: {e}",
                    after.0,
                    through.0,
                    events.len()
                );
                Some(events)
            }
        }
    }

    /// [`Self::events_in_step_range`] under the reader lock: append the
    /// records with `after < step_id <= through` to `out`, and leave the
    /// cursor where the scan stopped.
    fn scan_step_range(
        &self,
        reader: &mut EventsReader,
        after: i64,
        through: i64,
        out: &mut Vec<DbRecordEvent>,
    ) -> Result<(), ScanStop> {
        let total = self.event_count();
        let start = match reader.step_cursor {
            // The cursor already stands at the first record above `after`:
            // every record before it is at or below the cursor's step, which
            // is at or below `after`, and the record at it is above `after`.
            Some(cursor) if cursor.after <= after && cursor.next_step.is_none_or(|step| step > after) => {
                if cursor.next_step.is_none_or(|step| step > through) {
                    // That record is past `through` too, or there is none:
                    // the range is empty, and no chunk had to be read to
                    // know it. The cursor stays put and now covers `through`.
                    reader.step_cursor = Some(StepCursor {
                        after: through,
                        ..cursor
                    });
                    return Ok(());
                }
                cursor.index
            }
            cursor => {
                // A range that starts elsewhere — the first scan, a jump, or a
                // move after a backward move — is searched for, starting at
                // the chunk the previous scan stopped in.
                let hint_chunk = cursor.map_or(0, |cursor| cursor.index / self.chunk_size);
                self.first_record_above(reader, after, hint_chunk)?
            }
        };

        let mut index = start;
        let mut next_step = None;
        // The lowest step the next record may have: the run's records are all
        // above `after` (`through > after`, so this cannot overflow), and none
        // is below the one before it.
        let mut floor = after + 1;
        'chunks: while index < total {
            let chunk_number = index / self.chunk_size;
            let records = self.chunk_records(reader, chunk_number)?;
            let within = index % self.chunk_size;
            if within >= records.len() {
                return Err(ScanStop::Unreadable(format!(
                    "chunk {chunk_number} holds {} records, so event {index} is not in it",
                    records.len()
                )));
            }
            for record in &records[within..] {
                let step = record_step(record);
                if step > through {
                    next_step = Some(step);
                    break 'chunks;
                }
                if step < floor {
                    return Err(ScanStop::OutOfStepOrder(format!(
                        "event {index} is at step {step}, where the scan of steps ({after}, {through}] needed \
                         step {floor} or later"
                    )));
                }
                floor = step;
                out.push(io_event_record_to_db_event(record).map_err(|e| format!("event {index}: {e}"))?);
                index += 1;
            }
        }
        reader.step_cursor = Some(StepCursor {
            after: through,
            index,
            next_step,
        });
        Ok(())
    }

    /// The index of the first record whose `step_id` is above `after`, or the
    /// event count when there is none.
    ///
    /// A chunk "ends above" `after` when its last record's step is above it.
    /// In a step-ordered stream that is false for a prefix of the chunks and
    /// true for the rest, and the record sought is in the first chunk for which
    /// it is true. The search probes outward from `hint_chunk` at distances 1,
    /// 2, 4, … until it brackets that first chunk, then bisects the bracket:
    /// it inflates one chunk when the hint is that chunk, O(log d) when it is
    /// `d` chunks away, and never more than O(log chunk count).
    ///
    /// The search ends in a chunk whose predecessor ends at or below `after`,
    /// and finds the record inside it by bisection too, which is only right
    /// for a chunk in step order; so that chunk's order is checked.
    fn first_record_above(&self, reader: &mut EventsReader, after: i64, hint_chunk: usize) -> Result<usize, ScanStop> {
        let chunk_count = reader.index.chunk_offsets.len();
        if chunk_count == 0 {
            return Ok(0);
        }
        // The bracket: `below` is a chunk known NOT to end above `after` (or -1,
        // before the first chunk), `above` one known to end above it (or
        // `chunk_count`, past the last). The chunk sought lies in
        // `below + 1 ..= above`.
        let mut below: isize = -1;
        let mut above: usize = chunk_count;
        let hint = hint_chunk.min(chunk_count - 1);
        if self.chunk_ends_above(reader, hint, after)? {
            above = hint;
            let mut distance = 1usize;
            while above > 0 {
                let probe = above.saturating_sub(distance);
                if self.chunk_ends_above(reader, probe, after)? {
                    above = probe;
                    distance = distance.saturating_mul(2);
                } else {
                    below = probe as isize;
                    break;
                }
            }
        } else {
            below = hint as isize;
            let mut distance = 1usize;
            loop {
                let probe = (below as usize).saturating_add(distance);
                if probe >= chunk_count {
                    break;
                }
                if self.chunk_ends_above(reader, probe, after)? {
                    above = probe;
                    break;
                }
                below = probe as isize;
                distance = distance.saturating_mul(2);
            }
        }
        while above as isize - below > 1 {
            // The bracket is at least two wide here, so `mid` is a chunk
            // strictly inside it.
            let mid = ((below + above as isize) / 2) as usize;
            if self.chunk_ends_above(reader, mid, after)? {
                above = mid;
            } else {
                below = mid as isize;
            }
        }
        if above == chunk_count {
            return Ok(self.event_count());
        }
        let records = self.chunk_records(reader, above)?;
        if let Some(at) = records
            .windows(2)
            .position(|pair| record_step(&pair[1]) < record_step(&pair[0]))
        {
            return Err(ScanStop::OutOfStepOrder(format!(
                "event {} is at step {}, after an event at step {}",
                above * self.chunk_size + at + 1,
                record_step(&records[at + 1]),
                record_step(&records[at])
            )));
        }
        let within = records.partition_point(|record| record_step(record) <= after);
        Ok(above * self.chunk_size + within)
    }

    /// Whether chunk `chunk_number`'s last record has a step above `after`.
    fn chunk_ends_above(&self, reader: &mut EventsReader, chunk_number: usize, after: i64) -> Result<bool, String> {
        let records = self.chunk_records(reader, chunk_number)?;
        Ok(records.last().is_some_and(|record| record_step(record) > after))
    }
}

/// The `EventLogKind` an `events.dat` kind byte stands for: the recorder's
/// exact `EventLogKind`, by ordinal (`trace-events.md` §"EventLogKind (u8
/// enum)"). Values 24-255 are unassigned and refused, naming the value: a
/// substitute kind would report an event as something it was not.
pub fn event_log_kind_from_ordinal(kind: u8) -> Result<EventLogKind, String> {
    EventLogKind::from_ordinal(kind).ok_or_else(|| {
        format!(
            "events.dat: event kind {kind} is not an assigned EventLogKind (0-{})",
            EventLogKind::ALL.len() - 1
        )
    })
}

/// Map an `events.dat` [`IoEventRecord`] onto the db-backend's
/// [`DbRecordEvent`], refusing a record whose kind is unassigned.
pub fn io_event_record_to_db_event(record: &IoEventRecord) -> Result<DbRecordEvent, String> {
    Ok(DbRecordEvent {
        kind: event_log_kind_from_ordinal(record.kind)?,
        content: String::from_utf8_lossy(&record.content).into_owned(),
        step_id: StepId(record_step(record)),
        metadata: String::from_utf8_lossy(&record.metadata).into_owned(),
    })
}

#[cfg(test)]
// Unit tests: `unwrap` is the readable spelling of "this fixture is well
// formed, and a panic here IS the failure report". The crate denies it on
// production paths (`main.rs:4`); this is the local-allow convention that
// file documents at line 53.
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    /// The `EventLogKind` table of `trace-events.md` §"EventLogKind (u8
    /// enum)", by ordinal. Spelled out rather than derived from the enum, so
    /// that a reordering of the enum fails here instead of silently
    /// relabelling every recording.
    const SPEC_KINDS: [(u8, EventLogKind); 24] = [
        (0, EventLogKind::Write),
        (1, EventLogKind::WriteFile),
        (2, EventLogKind::WriteOther),
        (3, EventLogKind::Read),
        (4, EventLogKind::ReadFile),
        (5, EventLogKind::ReadOther),
        (6, EventLogKind::ReadDir),
        (7, EventLogKind::OpenDir),
        (8, EventLogKind::CloseDir),
        (9, EventLogKind::Socket),
        (10, EventLogKind::Open),
        (11, EventLogKind::Error),
        (12, EventLogKind::TraceLogEvent),
        (13, EventLogKind::EvmEvent),
        (14, EventLogKind::WriteStderr),
        (15, EventLogKind::Exec),
        (16, EventLogKind::ReadEnv),
        (17, EventLogKind::WriteEnv),
        (18, EventLogKind::Stat),
        (19, EventLogKind::CreateDir),
        (20, EventLogKind::RemoveDir),
        (21, EventLogKind::RemoveFile),
        (22, EventLogKind::Rename),
        (23, EventLogKind::ChangeDir),
    ];

    fn record(kind: u8) -> IoEventRecord {
        IoEventRecord {
            kind,
            step_id: 4,
            metadata: b"m".to_vec(),
            content: b"c".to_vec(),
        }
    }

    /// Every on-disk kind byte is reported as exactly the `EventLogKind` with
    /// that ordinal, not mapped onto a coarser set.
    #[test]
    fn every_kind_is_read_as_its_exact_ordinal() {
        for (raw, expected) in SPEC_KINDS {
            let event = io_event_record_to_db_event(&record(raw)).unwrap();
            assert_eq!(event.kind, expected, "kind byte {raw}");
            assert_eq!(event.step_id, StepId(4));
            assert_eq!(event.content, "c");
            assert_eq!(event.metadata, "m");
        }
    }

    /// Values 24-255 are unassigned, and a record carrying one is refused,
    /// naming the value, rather than given a substitute kind.
    #[test]
    fn an_unassigned_kind_is_refused_by_value() {
        for raw in [24u8, 25, 99, 255] {
            let err = io_event_record_to_db_event(&record(raw)).unwrap_err();
            assert!(
                err.contains(&raw.to_string()) && err.contains("EventLogKind"),
                "the refusal of kind {raw} does not name it: {err}"
            );
        }
    }

    /// The metadata slot carries correlation markers; dropping it silently
    /// breaks cross-process origin chains, so it is asserted explicitly.
    #[test]
    fn metadata_is_preserved_not_dropped() {
        let record = IoEventRecord {
            kind: 0,
            step_id: 0,
            metadata: b"ct-marker:abc".to_vec(),
            content: Vec::new(),
        };
        assert_eq!(io_event_record_to_db_event(&record).unwrap().metadata, "ct-marker:abc");
    }

    /// An `events.idx` shorter than its own header is rejected by name.
    #[test]
    fn truncated_index_is_rejected() {
        let err = EventsIndex::parse(&[0u8; 3]).unwrap_err();
        assert!(err.contains("events.idx"), "{err}");
    }

    /// A zero `chunk_size` would make every seek divide by zero; it is rejected
    /// at parse rather than trapping later.
    #[test]
    fn zero_chunk_size_is_rejected() {
        let mut idx = 0u32.to_le_bytes().to_vec();
        idx.extend_from_slice(&0u64.to_le_bytes());
        let err = EventsIndex::parse(&idx).unwrap_err();
        assert!(err.contains("chunk_size is zero"), "{err}");
    }

    /// The chunk offsets are parsed in order after the 4-byte header.
    #[test]
    fn index_parses_chunk_offsets_after_the_header() {
        let mut idx = 64u32.to_le_bytes().to_vec();
        for offset in [0u64, 128, 512] {
            idx.extend_from_slice(&offset.to_le_bytes());
        }
        let parsed = EventsIndex::parse(&idx).unwrap();
        assert_eq!(parsed.chunk_size, 64);
        assert_eq!(parsed.chunk_offsets, vec![0, 128, 512]);
    }
}
