//! `ct/load-step-lines` rows as a client decodes them, and the rule every
//! source line the engine shows for a recorded step has to satisfy.
//!
//! The Step List pane shows, beside each executed step, the text of the line
//! that step ran. The source-provenance contract the clients are built on
//! (`SourceOriginKind` in `src/dap_ext.rs`; `SourceFetchStatus` in
//! `src/frontend/viewmodel/sdk/source_provider.nim`) bounds what that text may
//! be: the recording's own copy of the version the step ran against, or the
//! replay host's working-tree file reported as unverified. A working-tree read
//! is never reported as verified, and a build that did not run is never shown
//! as the recorded one. A hot-code-reload trace is where the two differ: one
//! path string has several recorded contents, and the working tree holds at
//! most one of them (or neither, once someone edits it).
//!
//! [`check_recorded_or_unverified`] is that rule for one row;
//! [`check_reloaded_module_rows`] applies it to the rows a reloaded module's
//! steps produced on either side of the reload.

use std::path::Path;

/// `sourceOrigin` of a row whose text is the recording's own copy
/// (`SourceOriginKind::Payload`).
pub const ORIGIN_PAYLOAD: &str = "payload";
/// `sourceOrigin` of a row whose text was read off the replay host and is
/// reported as unverified (`SourceOriginKind::WorkingTree`).
pub const ORIGIN_WORKING_TREE: &str = "working-tree";

/// One row of a `ct/load-step-lines` answer (`LoadStepLinesUpdate.results`),
/// decoded from the wire the way a client reads it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StepLineRow {
    /// `LineStepKind` as it is serialised: `0` a line step, `1` a synthesised
    /// call row, `2` a synthesised return row.
    pub kind: u64,
    /// Steps from the requested location: negative before it, `0` at it.
    pub delta: i64,
    /// The row's step (`location.rrTicks`).
    pub rr_ticks: i64,
    /// `location.path`: the recorded path under the recorded working
    /// directory, as the engine spells it.
    pub path: String,
    /// `location.line`, 1-based.
    pub line: i64,
    /// The text the engine shows for the row.
    pub source_line: String,
    /// `sourceOrigin`: where `source_line` was read, when the row says.
    pub source_origin: Option<String>,
}

impl StepLineRow {
    /// `LineStepKind::Line`.
    pub const LINE: u64 = 0;

    /// The rows of a `ct/load-step-lines` response body.
    pub fn rows_of(body: &serde_json::Value) -> Result<Vec<Self>, String> {
        body.get("results")
            .and_then(serde_json::Value::as_array)
            .ok_or_else(|| format!("ct/load-step-lines: no `results` array in {body}"))?
            .iter()
            .map(Self::from_json)
            .collect()
    }

    fn from_json(row: &serde_json::Value) -> Result<Self, String> {
        let location = row
            .get("location")
            .ok_or_else(|| format!("ct/load-step-lines: a row without a location: {row}"))?;
        let int = |value: &serde_json::Value, key: &str| {
            value
                .get(key)
                .and_then(serde_json::Value::as_i64)
                .ok_or_else(|| format!("ct/load-step-lines: `{key}` missing or not an integer in {value}"))
        };
        let text = |value: &serde_json::Value, key: &str| {
            value
                .get(key)
                .and_then(serde_json::Value::as_str)
                .map(str::to_string)
                .ok_or_else(|| format!("ct/load-step-lines: `{key}` missing or not a string in {value}"))
        };
        Ok(Self {
            kind: row
                .get("kind")
                .and_then(serde_json::Value::as_u64)
                .ok_or_else(|| format!("ct/load-step-lines: `kind` missing in {row}"))?,
            delta: int(row, "delta")?,
            rr_ticks: int(location, "rrTicks")?,
            path: text(location, "path")?,
            line: int(location, "line")?,
            source_line: text(row, "sourceLine")?,
            source_origin: row
                .get("sourceOrigin")
                .and_then(serde_json::Value::as_str)
                .map(str::to_string),
        })
    }

    /// Whether this row is a line step (not a synthesised call or return).
    pub fn is_line(&self) -> bool {
        self.kind == Self::LINE
    }

    /// The file name of the row's path.
    pub fn file_name(&self) -> Option<&str> {
        Path::new(&self.path).file_name().and_then(|name| name.to_str())
    }

    /// One line describing the row, for failure messages.
    pub fn describe(&self) -> String {
        format!(
            "step {} ({}:{}, delta {}): {:?} [sourceOrigin: {}]",
            self.rr_ticks,
            self.path,
            self.line,
            self.delta,
            self.source_line,
            self.source_origin.as_deref().unwrap_or("<none>")
        )
    }
}

/// The text of `line` (1-based) in `text`, as the engine splits a file: on
/// `\n` only. `None` when `text` has no such line.
pub fn line_of(text: &str, line: i64) -> Option<&str> {
    let index = usize::try_from(line).ok()?.checked_sub(1)?;
    text.split('\n').nth(index)
}

/// Why a row breaks the provenance rule ([`check_recorded_or_unverified`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RowFailure {
    /// The row shows text its step did not run and does not say it is
    /// unverified (or says `payload` over it, or says `working-tree` over
    /// text that is not the working tree's): the defect itself.
    WrongText(String),
    /// The row shows the recorded text but does not say where it was read, so
    /// a client cannot tell it from a working-tree read that merely matches.
    Unlabelled(String),
}

impl RowFailure {
    /// The failure's message.
    pub fn message(&self) -> &str {
        match self {
            Self::WrongText(message) | Self::Unlabelled(message) => message,
        }
    }

    /// Prefixes the message with `label` (which window, which phase).
    fn labelled(self, label: &str) -> Self {
        match self {
            Self::WrongText(message) => Self::WrongText(format!("{label}: {message}")),
            Self::Unlabelled(message) => Self::Unlabelled(format!("{label}: {message}")),
        }
    }
}

/// Checks the provenance rule for one line row whose step ran the text
/// `recorded`.
///
/// * Labelled `payload`, the row must show exactly `recorded`: the label says
///   "this is the recording's own copy of the version this step ran".
/// * Labelled `working-tree`, any text may be shown, because the label tells
///   the client it is unverified. It must still be what the label names: the
///   replay host's file as it is now (`host_now`, when the caller could read
///   that file), not text from anywhere else.
/// * Anything else fails: no label (a working-tree read the client cannot
///   tell from the recording) or `unavailable` (every row these tests check
///   has a readable source).
///
/// Trailing whitespace is ignored on both sides, so a `\r` line end or a
/// trailing blank does not decide the check.
pub fn check_recorded_or_unverified(
    row: &StepLineRow,
    recorded: &str,
    host_now: Option<&str>,
) -> Result<(), RowFailure> {
    let shown = row.source_line.trim_end();
    match row.source_origin.as_deref() {
        Some(ORIGIN_PAYLOAD) if shown == recorded.trim_end() => Ok(()),
        Some(ORIGIN_PAYLOAD) => Err(RowFailure::WrongText(format!(
            "{} is labelled `payload` but is not the recorded text {:?}",
            row.describe(),
            recorded.trim_end()
        ))),
        Some(ORIGIN_WORKING_TREE) => match host_now {
            Some(host) if shown != host.trim_end() => Err(RowFailure::WrongText(format!(
                "{} is labelled `working-tree`, but the working tree holds {:?} at that line",
                row.describe(),
                host.trim_end()
            ))),
            _ => Ok(()),
        },
        _ if shown != recorded.trim_end() => Err(RowFailure::WrongText(format!(
            "{} shows text the step did not run (the recording ran {:?}) and is not labelled unverified",
            row.describe(),
            recorded.trim_end()
        ))),
        _ => Err(RowFailure::Unlabelled(format!(
            "{} shows the recorded text but does not say where it was read (expected `payload` or `working-tree`)",
            row.describe()
        ))),
    }
}

/// The replay host's current text at `row`'s line, when its path is a
/// readable file.
pub fn host_line_now(row: &StepLineRow) -> Option<String> {
    let text = std::fs::read_to_string(&row.path).ok()?;
    line_of(&text, row.line).map(str::to_string)
}

/// Applies [`check_recorded_or_unverified`] to every line row in `rows` that a
/// reloaded module produced at a line where its versions differ.
///
/// `module_file_names` names the module's files as the rows carry them (one
/// name when the recorder keeps the reloaded file's path, two when it records
/// the new version under its own file). `ran` is the full text of the version
/// that ran in this window of rows; `other` is the other version's text, and
/// only lines where the two differ are checked, because only there does the
/// version a row is rendered against show.
///
/// Returns how many rows were checked; each failure is pushed onto
/// `failures`, prefixed with `label`.
pub fn check_reloaded_module_rows(
    label: &str,
    rows: &[StepLineRow],
    module_file_names: &[&str],
    ran: &str,
    other: &str,
    failures: &mut Vec<RowFailure>,
) -> usize {
    let mut checked = 0;
    for row in rows.iter().filter(|row| row.is_line()) {
        if !row.file_name().is_some_and(|name| module_file_names.contains(&name)) {
            continue;
        }
        let Some(recorded) = line_of(ran, row.line) else {
            failures.push(RowFailure::WrongText(format!(
                "{label}: {} is past the end of the version that ran",
                row.describe()
            )));
            continue;
        };
        if line_of(other, row.line) == Some(recorded) {
            continue;
        }
        checked += 1;
        if let Err(failure) = check_recorded_or_unverified(row, recorded, host_line_now(row).as_deref()) {
            failures.push(failure.labelled(label));
        }
    }
    checked
}

/// Overwrites `path` with lines that no recorded version contains, keeping
/// its line count, as someone editing the working tree after recording would.
pub fn edit_after_recording(path: &Path) -> Result<(), String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("reading {}: {e}", path.display()))?;
    let edited: String = text
        .split('\n')
        .enumerate()
        .map(|(index, _)| format!("# edited after recording, line {}", index + 1))
        .collect::<Vec<_>>()
        .join("\n");
    std::fs::write(path, edited).map_err(|e| format!("writing {}: {e}", path.display()))
}

/// How many steps either side of a stop the HCR scenario asks for: about a
/// loop iteration and a half of the HCR programs each way, well clear of the
/// reload (iteration 7) from both stops (iterations 3 and 9).
pub const HCR_STEP_LINES_WINDOW: usize = 16;

/// Which side of the reload a window of rows lies on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReloadSide {
    Before,
    After,
}

/// What a hot-code-reload test program recorded, read from its pristine
/// fixture directory (never from the directory the recording ran in, which
/// the reload itself and the edits of [`check_hcr_step_lines`] change).
#[derive(Debug, Clone)]
pub struct ReloadFixture {
    /// File names a step of the module carries before the reload.
    pub module_files_before: Vec<&'static str>,
    /// File names a step of the module carries after it. A recorder that
    /// keeps the reloaded file's path records the same name on both sides;
    /// one that names the new version's own file records that one.
    pub module_files_after: Vec<&'static str>,
    /// The module's text before the reload.
    pub v1: String,
    /// The module's text after the reload.
    pub v2: String,
    /// The entry file's name: never reloaded, so it is the control.
    pub main_file: &'static str,
    /// The entry file's text.
    pub main_text: String,
}

impl ReloadFixture {
    /// Reads `v1_file`, `v2_file` and `main_file` from `program_dir`.
    pub fn read(
        program_dir: &Path,
        v1_file: &str,
        v2_file: &str,
        main_file: &'static str,
        module_files_before: Vec<&'static str>,
        module_files_after: Vec<&'static str>,
    ) -> Result<Self, String> {
        let read = |name: &str| {
            let path = program_dir.join(name);
            std::fs::read_to_string(&path).map_err(|e| format!("reading fixture {}: {e}", path.display()))
        };
        let fixture = Self {
            module_files_before,
            module_files_after,
            v1: read(v1_file)?,
            v2: read(v2_file)?,
            main_file,
            main_text: read(main_file)?,
        };
        if fixture.v1 == fixture.v2 {
            return Err(format!(
                "{v1_file} and {v2_file} are identical: the fixture cannot show which version a row is rendered against"
            ));
        }
        Ok(fixture)
    }

    /// The module text that ran on `side` of the reload, and the other one.
    fn versions(&self, side: ReloadSide) -> (&str, &str) {
        match side {
            ReloadSide::Before => (&self.v1, &self.v2),
            ReloadSide::After => (&self.v2, &self.v1),
        }
    }

    fn module_files(&self, side: ReloadSide) -> &[&'static str] {
        match side {
            ReloadSide::Before => &self.module_files_before,
            ReloadSide::After => &self.module_files_after,
        }
    }
}

/// What [`check_window`] found in one window of rows.
#[derive(Debug, Default)]
pub struct WindowReport {
    /// Module rows at lines where the two versions differ.
    pub module_rows_at_differing_lines: usize,
    /// Rows of the entry file.
    pub main_rows: usize,
    /// The line row at the requested stop (`delta == 0`).
    pub stop_row: Option<StepLineRow>,
}

/// Checks every line row of one window with [`check_recorded_or_unverified`]:
/// the module's rows against the version that ran on `side` of the reload,
/// the entry file's rows against its only version. Rows of any other file
/// (none in these programs) are left alone.
pub fn check_window(
    label: &str,
    rows: &[StepLineRow],
    fixture: &ReloadFixture,
    side: ReloadSide,
    failures: &mut Vec<RowFailure>,
) -> WindowReport {
    let (ran, other) = fixture.versions(side);
    let mut report = WindowReport {
        module_rows_at_differing_lines: check_reloaded_module_rows(
            label,
            rows,
            fixture.module_files(side),
            ran,
            other,
            failures,
        ),
        ..WindowReport::default()
    };
    for row in rows.iter().filter(|row| row.is_line()) {
        if row.delta == 0 {
            report.stop_row = Some(row.clone());
        }
        if row.file_name() != Some(fixture.main_file) {
            continue;
        }
        report.main_rows += 1;
        match line_of(&fixture.main_text, row.line) {
            Some(recorded) => {
                if let Err(failure) = check_recorded_or_unverified(row, recorded, host_line_now(row).as_deref()) {
                    failures.push(failure.labelled(label));
                }
            }
            None => failures.push(RowFailure::WrongText(format!(
                "{label}: {} is past the end of {}",
                row.describe(),
                fixture.main_file
            ))),
        }
    }
    report
}

/// Prints the module's rows at the lines its versions differ on, so a test log
/// shows what the Step List rendered for each version.
fn print_module_rows(label: &str, rows: &[StepLineRow], fixture: &ReloadFixture, side: ReloadSide) {
    let (ran, other) = fixture.versions(side);
    for row in rows.iter().filter(|row| row.is_line()) {
        if row
            .file_name()
            .is_some_and(|name| fixture.module_files(side).contains(&name))
            && line_of(ran, row.line) != line_of(other, row.line)
        {
            println!("  {label}: {}", row.describe());
        }
    }
}

/// The Step List half of the HCR integration tests.
///
/// 1. With the recording's working directory as the reload left it, asks for
///    the rows around the pre-reload stop and the post-reload stop. The
///    module's rows at the lines its versions differ on must each show the
///    version that ran on their side of the reload, or be labelled
///    unverified; at least one such row must exist on each side. Control: the
///    stop row, on the entry file (which never changes), shows that file's
///    line.
/// 2. Then overwrites `files_to_edit` (the program's files where the
///    recording names them) as someone editing the working tree after
///    recording would, opens the recording in a FRESH session (the engine
///    caches what it read), asks for the same rows, and applies the same rule
///    to every module and entry-file row: the recorded text, or labelled
///    unverified.
///
/// Panics with every failure of both phases.
pub fn check_hcr_step_lines(
    client: super::DapStdioTestClient,
    recording: &super::TestRecording,
    fixture: &ReloadFixture,
    pre_stop: &db_backend::task::Location,
    post_stop: &db_backend::task::Location,
    files_to_edit: &[std::path::PathBuf],
) {
    let mut client = client;
    let mut failures = Vec::new();
    let windows = [(ReloadSide::Before, pre_stop), (ReloadSide::After, post_stop)];

    for (side, stop) in windows {
        let label = format!("recorded workdir, {side:?} reload");
        let rows = client
            .request_step_lines(stop, HCR_STEP_LINES_WINDOW, HCR_STEP_LINES_WINDOW)
            .unwrap_or_else(|e| panic!("{label}: {e}"));
        print_module_rows(&label, &rows, fixture, side);
        let report = check_window(&label, &rows, fixture, side, &mut failures);
        assert!(
            report.module_rows_at_differing_lines > 0,
            "{label}: no row of the module at a line its versions differ on, in {} rows around step {}; \
             the check would be vacuous",
            rows.len(),
            stop.rr_ticks.0
        );
        // Control: the entry file never changes, so its stop row renders
        // correctly whatever the label.
        let stop_row = report
            .stop_row
            .unwrap_or_else(|| panic!("{label}: no line row at the stop (step {})", stop.rr_ticks.0));
        assert_eq!(
            stop_row.file_name(),
            Some(fixture.main_file),
            "{label}: the stop row is not on the entry file: {}",
            stop_row.describe()
        );
        assert_eq!(
            Some(stop_row.source_line.trim_end()),
            line_of(&fixture.main_text, stop_row.line).map(str::trim_end),
            "{label} (control): the stop row does not show the entry file's line: {}",
            stop_row.describe()
        );
        println!("  {label} (control): {}", stop_row.describe());
    }
    drop(client);

    for path in files_to_edit {
        edit_after_recording(path).unwrap_or_else(|e| panic!("editing the working tree: {e}"));
    }
    let mut client = super::DapStdioTestClient::start().expect("failed to start a second DAP client");
    client
        .initialize_and_launch(recording)
        .expect("failed to reopen the recording");
    for (side, stop) in windows {
        let label = format!("workdir edited after recording, {side:?} reload");
        let rows = client
            .request_step_lines(stop, HCR_STEP_LINES_WINDOW, HCR_STEP_LINES_WINDOW)
            .unwrap_or_else(|e| panic!("{label}: {e}"));
        print_module_rows(&label, &rows, fixture, side);
        let report = check_window(&label, &rows, fixture, side, &mut failures);
        assert!(
            report.module_rows_at_differing_lines > 0 && report.main_rows > 0,
            "{label}: the window holds no module row at a differing line or no entry-file row; \
             the check would be vacuous"
        );
    }

    // The defect first: rows showing text their step did not run.
    let (wrong_text, unlabelled): (Vec<_>, Vec<_>) = failures
        .iter()
        .partition(|failure| matches!(failure, RowFailure::WrongText(_)));
    const SHOWN: usize = 40;
    assert!(
        failures.is_empty(),
        "{} Step List row(s) show text their step did not run without labelling it unverified, and {} \
         more do not say where their text was read; the first {}:\n{}",
        wrong_text.len(),
        unlabelled.len(),
        failures.len().min(SHOWN),
        wrong_text
            .iter()
            .chain(unlabelled.iter())
            .take(SHOWN)
            .map(|failure| failure.message())
            .collect::<Vec<_>>()
            .join("\n")
    );
}
