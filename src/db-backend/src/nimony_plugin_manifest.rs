//! Nimony `--pluginManifest:<path.json>` parser and macro/plugin/CTFE call-site resolver.
//!
//! Nimony executes `macro`, `{.plugin.}`, and CTFE evaluations as standalone
//! native child executables rather than inside an embedded VM. When compiled
//! with `--pluginDebug --pluginManifest:<path.json>`, Nimony records every
//! compile-time invocation as a JSON array of entries:
//!
//! ```json
//! [
//!   {
//!     "kind": "macro",
//!     "name": "hello",
//!     "exePath": "/.../macro_hello_0_thez23uu71",
//!     "inputNif": "/.../macro_hello_0_thez23uu71_<hash>.in.nif",
//!     "outputNif": "/.../macro_hello_0_thez23uu71_<hash>.out.nif",
//!     "siteFile": "/.../thello.nim",
//!     "siteLine": 9,
//!     "siteCol": 6,
//!     "defFile": "/.../thello.nim",
//!     "defLine": 6
//!   }
//! ]
//! ```
//!
//! This module resolves the exact macro/plugin/CTFE invocation matching a user
//! cursor `(file, line, col)` and produces a deterministic
//! [`NativeMacroRecordingSpec`] (`{exe_path, args: [input_nif, temp_output_nif], display_name}`)
//! so CodeTracer's "Trace Macro Execution" action can record the child binary
//! natively via `rr`/`MCR` instead of invoking `nimsuggest traceExpand`.

use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// Environment variable allowing a caller or build step to point directly at a
/// Nimony `--pluginManifest` JSON file.
pub const NIMONY_PLUGIN_MANIFEST_ENV: &str = "CT_NIMONY_PLUGIN_MANIFEST";

/// Kind of compile-time invocation recorded in a Nimony `--pluginManifest`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum NimonyInvocationKind {
    Macro,
    Plugin,
    Ctfe,
}

impl NimonyInvocationKind {
    /// Priority rank used to break exact `(line, col)` ties: a macro call at the
    /// cursor wins over a plugin, which wins over a synthetic CTFE block.
    fn priority_rank(self) -> u8 {
        match self {
            NimonyInvocationKind::Macro => 0,
            NimonyInvocationKind::Plugin => 1,
            NimonyInvocationKind::Ctfe => 2,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            NimonyInvocationKind::Macro => "macro",
            NimonyInvocationKind::Plugin => "plugin",
            NimonyInvocationKind::Ctfe => "ctfe",
        }
    }
}

impl fmt::Display for NimonyInvocationKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// One compile-time invocation emitted by Nimony's `--pluginManifest`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginManifestEntry {
    pub kind: NimonyInvocationKind,
    pub name: String,
    pub exe_path: String,
    pub input_nif: String,
    pub output_nif: String,
    pub site_file: String,
    pub site_line: u32,
    pub site_col: u32,
    #[serde(default)]
    pub def_file: String,
    #[serde(default)]
    pub def_line: u32,
}

/// Deterministic native recording specification for re-running a Nimony
/// macro/plugin/CTFE binary under `rr` or `MCR`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NativeMacroRecordingSpec {
    pub kind: NimonyInvocationKind,
    pub exe_path: PathBuf,
    /// Deterministic argument vector: `[input_nif, temp_output_nif]` (plus a
    /// sibling `.types.nif` third argument for plugins when present on disk).
    pub args: Vec<String>,
    /// Isolated temporary output NIF path so native replay never overwrites
    /// Nimony's cached `outputNif`.
    pub output_nif: PathBuf,
    pub display_name: String,
    pub site_file: PathBuf,
    pub site_line: u32,
    pub site_col: u32,
    pub def_file: PathBuf,
    pub def_line: u32,
}

/// Result of routing a "Trace Macro Execution" request at `(file, line, col)`:
/// either a native Nimony child-process recording spec, or fallback to Nim 2's
/// `nimsuggest traceExpand` / `tracestatic`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MacroTraceDispatch {
    NimonyNativeRecord(NativeMacroRecordingSpec),
    NimsuggestFallback { file: PathBuf, line: u32, col: u32 },
}

/// Parsed collection of Nimony `--pluginManifest` entries.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NimonyPluginManifest {
    pub entries: Vec<PluginManifestEntry>,
}

/// Canonicalize `p` when it exists on disk, else normalize path separators.
fn normalize_path_for_compare(p: &Path) -> PathBuf {
    fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf())
}

/// Check whether two source file paths refer to the same file (exact match,
/// canonicalized match, or relative suffix match).
fn site_paths_match(entry_site: &str, query_file: &Path) -> bool {
    if entry_site.is_empty() {
        return false;
    }
    let entry_path = Path::new(entry_site);
    if entry_path == query_file {
        return true;
    }
    let norm_entry = normalize_path_for_compare(entry_path);
    let norm_query = normalize_path_for_compare(query_file);
    if norm_entry == norm_query {
        return true;
    }
    if norm_entry.is_absolute() && !norm_query.is_absolute() && norm_entry.ends_with(&norm_query) {
        return true;
    }
    if norm_query.is_absolute() && !norm_entry.is_absolute() && norm_query.ends_with(&norm_entry) {
        return true;
    }
    false
}

/// Sanitize a macro/plugin name into a deterministic, filesystem-safe stem.
fn sanitize_stem(name: &str) -> String {
    let mut out = String::with_capacity(name.len());
    for ch in name.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' || ch == '-' {
            out.push(ch);
        } else {
            out.push('_');
        }
    }
    let trimmed = out.trim_matches('_');
    if trimmed.is_empty() {
        "nimony_invocation".to_string()
    } else {
        trimmed.to_string()
    }
}

/// Derive a sibling `.types.nif` path for a Nimony plugin whose `input_nif` ends
/// with `.in.nif`, returning `Some(path)` only if that file exists on disk.
fn sibling_types_nif(input_nif: &str) -> Option<String> {
    let stem = input_nif.strip_suffix(".in.nif")?;
    let candidate = format!("{stem}.types.nif");
    Path::new(&candidate).is_file().then_some(candidate)
}

impl PluginManifestEntry {
    /// Build a deterministic [`NativeMacroRecordingSpec`] placing the isolated
    /// output NIF inside `temp_dir`.
    pub fn to_recording_spec(&self, temp_dir: &Path) -> NativeMacroRecordingSpec {
        let safe_name = sanitize_stem(&self.name);
        let temp_output_nif = temp_dir.join(format!(
            "{}_{}_L{}_C{}.out.nif",
            self.kind.as_str(),
            safe_name,
            self.site_line,
            self.site_col
        ));

        let mut args = vec![self.input_nif.clone(), temp_output_nif.to_string_lossy().into_owned()];
        if self.kind == NimonyInvocationKind::Plugin
            && let Some(types_nif) = sibling_types_nif(&self.input_nif)
        {
            args.push(types_nif);
        }

        let site_basename = Path::new(&self.site_file)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(&self.site_file);
        let display_name = if site_basename.is_empty() {
            format!("{} {}", self.kind, self.name)
        } else {
            format!("{} {} ({}:{})", self.kind, self.name, site_basename, self.site_line)
        };

        NativeMacroRecordingSpec {
            kind: self.kind,
            exe_path: PathBuf::from(&self.exe_path),
            args,
            output_nif: temp_output_nif,
            display_name,
            site_file: PathBuf::from(&self.site_file),
            site_line: self.site_line,
            site_col: self.site_col,
            def_file: PathBuf::from(&self.def_file),
            def_line: self.def_line,
        }
    }
}

impl NimonyPluginManifest {
    /// Parse a `--pluginManifest` JSON array string.
    pub fn parse_str(json: &str) -> Result<Self, String> {
        let entries: Vec<PluginManifestEntry> =
            serde_json::from_str(json).map_err(|e| format!("nimony_plugin_manifest: JSON parse failed: {e}"))?;
        Ok(Self { entries })
    }

    /// Read and parse a `--pluginManifest` JSON file from disk.
    pub fn load_file(path: &Path) -> Result<Self, String> {
        let content = fs::read_to_string(path)
            .map_err(|e| format!("nimony_plugin_manifest: cannot read {}: {e}", path.display()))?;
        Self::parse_str(&content)
    }

    /// Merge another manifest's entries into `self`.
    pub fn extend(&mut self, other: NimonyPluginManifest) {
        self.entries.extend(other.entries);
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Discover and load Nimony plugin/macro/CTFE manifest JSON files in `dir`.
    ///
    /// Checks `plugin_manifest.json`, `macro_manifest.json`, `ctfe_manifest.json`,
    /// and any `*_plugin_manifest.json` / `nimony_manifest*.json` files in
    /// deterministic filename order. Returns `None` if no valid manifest with at
    /// least one entry is found.
    pub fn discover_in_dir(dir: &Path) -> Option<Self> {
        let entries = fs::read_dir(dir).ok()?;
        let mut paths: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.is_file()
                    && p.file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(is_plugin_manifest_filename)
            })
            .collect();
        paths.sort();

        let mut merged = NimonyPluginManifest::default();
        for path in paths {
            if let Ok(parsed) = Self::load_file(&path) {
                merged.extend(parsed);
            }
        }
        (!merged.is_empty()).then_some(merged)
    }

    /// Return all entries whose call site matches `(file, line)` in manifest order.
    pub fn resolve_all_at_line(&self, file: &Path, line: u32) -> Vec<&PluginManifestEntry> {
        self.entries
            .iter()
            .filter(|e| e.site_line == line && site_paths_match(&e.site_file, file))
            .collect()
    }

    /// Resolve the best matching macro/plugin/CTFE entry at user cursor
    /// `(file, line, col)`:
    ///
    /// 1. Matches `siteFile` to `file` and `siteLine == line`.
    /// 2. If `col` is `Some(c)`, prefers an exact `siteCol == c` match, otherwise
    ///    the entry on that line whose `siteCol` is closest to `c`.
    /// 3. Breaks ties by kind priority (`Macro` > `Plugin` > `Ctfe`) and then
    ///    earliest manifest order.
    pub fn resolve_at_cursor(&self, file: &Path, line: u32, col: Option<u32>) -> Option<&PluginManifestEntry> {
        self.resolve_at_cursor_with_kind(file, line, col, None)
    }

    /// Like [`Self::resolve_at_cursor`], optionally restricting to a specific
    /// [`NimonyInvocationKind`].
    pub fn resolve_at_cursor_with_kind(
        &self,
        file: &Path,
        line: u32,
        col: Option<u32>,
        kind_filter: Option<NimonyInvocationKind>,
    ) -> Option<&PluginManifestEntry> {
        self.entries
            .iter()
            .enumerate()
            .filter(|(_, e)| {
                e.site_line == line && kind_filter.is_none_or(|k| e.kind == k) && site_paths_match(&e.site_file, file)
            })
            .min_by_key(|(idx, e)| {
                let col_dist = col.map_or(0, |c| e.site_col.abs_diff(c));
                (col_dist, e.kind.priority_rank(), *idx)
            })
            .map(|(_, e)| e)
    }

    /// Resolve `(file, line, col)` and immediately build its deterministic
    /// [`NativeMacroRecordingSpec`].
    pub fn resolve_recording_spec(
        &self,
        file: &Path,
        line: u32,
        col: Option<u32>,
        temp_dir: &Path,
    ) -> Option<NativeMacroRecordingSpec> {
        self.resolve_at_cursor(file, line, col)
            .map(|entry| entry.to_recording_spec(temp_dir))
    }
}

fn is_plugin_manifest_filename(name: &str) -> bool {
    name == "plugin_manifest.json"
        || name == "macro_manifest.json"
        || name == "ctfe_manifest.json"
        || (name.ends_with("_manifest.json")
            && (name.contains("plugin") || name.contains("macro") || name.contains("ctfe")))
        || (name.starts_with("nimony_manifest") && name.ends_with(".json"))
}

/// Dispatch a "Trace Macro Execution" request at `(file, line, col)`:
///
/// 1. Checks `loaded_manifest` (e.g. from the active trace's
///    `MacroSourceMapCollection::nimony_plugin_manifest`).
/// 2. Checks `CT_NIMONY_PLUGIN_MANIFEST` if set.
/// 3. Checks `search_dirs` (trace dir, nimcache dir, source parent dir) for a
///    Nimony `--pluginManifest` JSON file.
/// 4. If a matching Nimony macro/plugin/CTFE entry is found, returns
///    [`MacroTraceDispatch::NimonyNativeRecord`] with a deterministic native
///    recording spec (`rr`/`MCR`).
/// 5. Otherwise falls back cleanly to [`MacroTraceDispatch::NimsuggestFallback`].
pub fn resolve_macro_trace_dispatch(
    loaded_manifest: Option<&NimonyPluginManifest>,
    search_dirs: &[&Path],
    file: &Path,
    line: u32,
    col: Option<u32>,
    temp_dir: &Path,
) -> MacroTraceDispatch {
    if let Some(manifest) = loaded_manifest
        && let Some(spec) = manifest.resolve_recording_spec(file, line, col, temp_dir)
    {
        return MacroTraceDispatch::NimonyNativeRecord(spec);
    }

    if let Ok(env_path) = std::env::var(NIMONY_PLUGIN_MANIFEST_ENV)
        && !env_path.trim().is_empty()
        && let Ok(manifest) = NimonyPluginManifest::load_file(Path::new(&env_path))
        && let Some(spec) = manifest.resolve_recording_spec(file, line, col, temp_dir)
    {
        return MacroTraceDispatch::NimonyNativeRecord(spec);
    }

    for dir in search_dirs {
        if let Some(manifest) = NimonyPluginManifest::discover_in_dir(dir)
            && let Some(spec) = manifest.resolve_recording_spec(file, line, col, temp_dir)
        {
            return MacroTraceDispatch::NimonyNativeRecord(spec);
        }
    }

    MacroTraceDispatch::NimsuggestFallback {
        file: file.to_path_buf(),
        line,
        col: col.unwrap_or(1),
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;

    const SAMPLE_MANIFEST: &str = r#"[
      {
        "kind": "macro",
        "name": "hello",
        "exePath": "/cache/macro_hello_0_thez23uu71",
        "inputNif": "/cache/macro_hello_0_thez23uu71_AAA.in.nif",
        "outputNif": "/cache/macro_hello_0_thez23uu71_AAA.out.nif",
        "siteFile": "/proj/thello.nim",
        "siteLine": 9,
        "siteCol": 6,
        "defFile": "/proj/thello.nim",
        "defLine": 6
      },
      {
        "kind": "macro",
        "name": "pair",
        "exePath": "/cache/macro_pair_0_thez23uu71",
        "inputNif": "/cache/macro_pair_0_thez23uu71_BBB.in.nif",
        "outputNif": "/cache/macro_pair_0_thez23uu71_BBB.out.nif",
        "siteFile": "/proj/thello.nim",
        "siteLine": 9,
        "siteCol": 22,
        "defFile": "/proj/thello.nim",
        "defLine": 12
      },
      {
        "kind": "plugin",
        "name": "deps/mthrice",
        "exePath": "/cache/mthnai978",
        "inputNif": "/cache/mthnai978_CCC.in.nif",
        "outputNif": "/cache/mthnai978_CCC.out.nif",
        "siteFile": "/proj/tthrice.nim",
        "siteLine": 10,
        "siteCol": 44,
        "defFile": "/proj/deps/mthrice.nim",
        "defLine": 1
      },
      {
        "kind": "ctfe",
        "name": "ctf133C09758",
        "exePath": "/cache/ctfq1evll.eval/c/ctf133C09758/ctf133C09758.p",
        "inputNif": "/cache/ctfq1evll.eval/ctf133C09758.p.nif",
        "outputNif": "/cache/ctfq1evll.eval/ctf133C09758.out.nif",
        "siteFile": "/proj/ctfe_prog.nim",
        "siteLine": 9,
        "siteCol": 23,
        "defFile": "/proj/ctfe_prog.nim",
        "defLine": 9
      }
    ]"#;

    #[test]
    fn resolves_exact_and_closest_column_on_same_line() {
        let manifest = NimonyPluginManifest::parse_str(SAMPLE_MANIFEST).unwrap();
        assert_eq!(manifest.entries.len(), 4);

        // Exact column match on line 9 -> "hello" (col 6)
        let exact = manifest
            .resolve_at_cursor(Path::new("/proj/thello.nim"), 9, Some(6))
            .unwrap();
        assert_eq!(exact.name, "hello");
        assert_eq!(exact.kind, NimonyInvocationKind::Macro);

        // Closest column on line 9 -> col 20 is closer to "pair" (22) than "hello" (6)
        let closest = manifest
            .resolve_at_cursor(Path::new("/proj/thello.nim"), 9, Some(20))
            .unwrap();
        assert_eq!(closest.name, "pair");

        // Relative suffix path match works too
        let rel = manifest.resolve_at_cursor(Path::new("thello.nim"), 9, Some(7)).unwrap();
        assert_eq!(rel.name, "hello");

        // Non-matching line returns None
        assert!(
            manifest
                .resolve_at_cursor(Path::new("/proj/thello.nim"), 99, Some(1))
                .is_none()
        );
    }

    #[test]
    fn produces_deterministic_native_recording_spec() {
        let manifest = NimonyPluginManifest::parse_str(SAMPLE_MANIFEST).unwrap();
        let temp_dir = Path::new("/tmp/ct-macro-rec");

        let spec1 = manifest
            .resolve_recording_spec(Path::new("/proj/thello.nim"), 9, Some(6), temp_dir)
            .unwrap();
        let spec2 = manifest
            .resolve_recording_spec(Path::new("/proj/thello.nim"), 9, Some(6), temp_dir)
            .unwrap();
        assert_eq!(spec1, spec2);
        assert_eq!(spec1.exe_path, PathBuf::from("/cache/macro_hello_0_thez23uu71"));
        assert_eq!(spec1.args.len(), 2);
        assert_eq!(spec1.args[0], "/cache/macro_hello_0_thez23uu71_AAA.in.nif");
        assert_eq!(spec1.args[1], "/tmp/ct-macro-rec/macro_hello_L9_C6.out.nif");
        assert_eq!(spec1.display_name, "macro hello (thello.nim:9)");

        // Plugin entry sanitizes `/` in name (`deps/mthrice` -> `deps_mthrice`)
        let plugin_spec = manifest
            .resolve_recording_spec(Path::new("/proj/tthrice.nim"), 10, Some(44), temp_dir)
            .unwrap();
        assert_eq!(plugin_spec.kind, NimonyInvocationKind::Plugin);
        assert_eq!(plugin_spec.display_name, "plugin deps/mthrice (tthrice.nim:10)");
        assert_eq!(
            plugin_spec.output_nif,
            PathBuf::from("/tmp/ct-macro-rec/plugin_deps_mthrice_L10_C44.out.nif")
        );

        // CTFE entry
        let ctfe_spec = manifest
            .resolve_recording_spec(Path::new("/proj/ctfe_prog.nim"), 9, Some(23), temp_dir)
            .unwrap();
        assert_eq!(ctfe_spec.kind, NimonyInvocationKind::Ctfe);
        assert_eq!(
            ctfe_spec.exe_path,
            PathBuf::from("/cache/ctfq1evll.eval/c/ctf133C09758/ctf133C09758.p")
        );
    }

    #[test]
    fn dispatches_nimony_manifest_before_nimsuggest_fallback() {
        let manifest = NimonyPluginManifest::parse_str(SAMPLE_MANIFEST).unwrap();
        let temp_dir = Path::new("/tmp/ct-macro-rec");

        // Hit in loaded Nimony manifest -> native recording spec
        let hit = resolve_macro_trace_dispatch(
            Some(&manifest),
            &[],
            Path::new("/proj/thello.nim"),
            9,
            Some(6),
            temp_dir,
        );
        match hit {
            MacroTraceDispatch::NimonyNativeRecord(spec) => {
                assert_eq!(spec.display_name, "macro hello (thello.nim:9)");
            }
            MacroTraceDispatch::NimsuggestFallback { .. } => {
                panic!("expected NimonyNativeRecord dispatch");
            }
        }

        // Miss -> clean nimsuggest fallback
        let miss = resolve_macro_trace_dispatch(
            Some(&manifest),
            &[],
            Path::new("/proj/plain_nim2.nim"),
            12,
            Some(4),
            temp_dir,
        );
        assert_eq!(
            miss,
            MacroTraceDispatch::NimsuggestFallback {
                file: PathBuf::from("/proj/plain_nim2.nim"),
                line: 12,
                col: 4,
            }
        );

        // Directory discovery picks up `plugin_manifest.json`
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("plugin_manifest.json"), SAMPLE_MANIFEST).unwrap();
        let discovered = resolve_macro_trace_dispatch(
            None,
            &[dir.path()],
            Path::new("/proj/tthrice.nim"),
            10,
            Some(44),
            temp_dir,
        );
        assert!(matches!(discovered, MacroTraceDispatch::NimonyNativeRecord(_)));
    }

    #[test]
    fn parses_real_nimony_test3_manifests_when_present() {
        let macro_manifest = Path::new("/tmp/nimony-test3/macro_manifest.json");
        if macro_manifest.is_file() {
            let m = NimonyPluginManifest::load_file(macro_manifest).expect("real macro_manifest.json parses");
            let hello = m
                .resolve_at_cursor(Path::new("/tmp/nimony-port/tests/nimony/macros/thello.nim"), 9, Some(6))
                .expect("resolves hello macro");
            assert_eq!(hello.kind, NimonyInvocationKind::Macro);
            assert_eq!(hello.name, "hello");
            let spec = hello.to_recording_spec(Path::new("/tmp/ct-macro-out"));
            assert_eq!(spec.args.len(), 2);
            assert!(spec.args[0].ends_with(".in.nif"));

            let pair = m
                .resolve_at_cursor(
                    Path::new("/tmp/nimony-port/tests/nimony/macros/thello.nim"),
                    15,
                    Some(5),
                )
                .expect("resolves pair macro");
            assert_eq!(pair.name, "pair");
        }

        let plugin_manifest = Path::new("/tmp/nimony-test3/plugin_manifest.json");
        if plugin_manifest.is_file() {
            let p = NimonyPluginManifest::load_file(plugin_manifest).expect("real plugin_manifest.json parses");
            let thrice = p
                .resolve_at_cursor(
                    Path::new("/tmp/nimony-port/tests/nimony/plugins/tthrice.nim"),
                    10,
                    Some(44),
                )
                .expect("resolves deps/mthrice plugin");
            assert_eq!(thrice.kind, NimonyInvocationKind::Plugin);
            assert_eq!(thrice.name, "deps/mthrice");
            let spec = thrice.to_recording_spec(Path::new("/tmp/ct-plugin-out"));
            // Real cache_plugin has sibling `.types.nif` next to `.in.nif`
            assert!(spec.args.len() >= 2);
            assert!(spec.args[0].ends_with(".in.nif"));
        }

        let ctfe_manifest = Path::new("/tmp/nimony-test3/ctfe_manifest.json");
        if ctfe_manifest.is_file() {
            let c = NimonyPluginManifest::load_file(ctfe_manifest).expect("real ctfe_manifest.json parses");
            let entry = c
                .resolve_at_cursor(Path::new("/tmp/nimony-test3/ctfe_prog.nim"), 9, Some(23))
                .expect("resolves ctfe entry");
            assert_eq!(entry.kind, NimonyInvocationKind::Ctfe);
        }
    }
}
