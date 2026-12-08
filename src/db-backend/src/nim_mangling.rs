//! Nim & Nimony name mangling utilities
//!
//! Nim and Nimony mangle global variable, local variable, and procedure names
//! when generating C code. This module provides encoding, decoding, local-name
//! recovery, compiler-temporary filtering, and candidate iteration across all
//! three Nim compiler mangling generations:
//!
//! **Nim 1.6.x** (`V1_6_Rot13`):
//!   `intValue__avz95sybj95grfg_u1`
//!   Where `avz95sybj95grfg` is ROT13-encoded `"nim_flow_test"` (`_` → `"95"`).
//!
//! **Nim 2.x** (`V2_Direct`):
//!   `intValue__nim95flow95test_u1`
//!   Where `nim95flow95test` is the direct module name (`_` → `"95"`, no ROT13).
//!
//! **Nimony** (`V3_Nimony`, `lengc/mangler.nim`):
//!   - Escapes: `Q` ↔ `QQ`, `_` ↔ `Q_`, `.` → `_`, operator escapes
//!     (`plusQ`, `minusQ`, `starQ`, `eqQ`, `eQ`, `leQ`, `ltQ`, `geQ`, `gtQ`,
//!     `dollarQ`, `getQ`, `putQ`, `percentQ`, `ampQ`, `roofQ`, `emarkQ`,
//!     `qmarkQ`, `slashQ`, `bslashQ`, `tildeQ`, `colonQ`, `atQ`, `barQ`,
//!     `X<HH>Q`).
//!   - Locals/params: `<mangledBase>_<disambig>` (e.g. `myQ_var_0` → `my_var`,
//!     `x_0` → `x`), while LLVM `was` debug info emits clean source names directly.
//!   - Globals: `<mangledBase>_<disambig>_<modHash>` (e.g. `total_0_appaankoj`,
//!     `myQ_val_0_matxfxk8g`).
//!   - Compiler temporaries: `X60...` (mangled backtick gensyms), `LENGC_ERR_`,
//!     `LENGC_OVF_`, `returnLabelX60...`.
//!
//! The [`MangledNameDualIterator`] cycles across all three styles starting from
//! the last successful style to optimize future lookups.

use std::path::Path;
use std::sync::atomic::{AtomicU8, Ordering};

/// Nim mangling style - differs across major Nim compiler generations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(non_camel_case_types)] // Using underscores for version clarity (V1_6 vs V16)
pub enum NimManglingStyle {
    /// Nim 1.6.x style: uses ROT13 encoding for module names
    V1_6_Rot13,
    /// Nim 2.x style: no ROT13 encoding, direct module name
    V2_Direct,
    /// Nimony (`lengc/mangler.nim`) style: `Q_`/`QQ`/operator escapes + `_<disambig>[_<modHash>]`
    V3_Nimony,
}

/// Global preference for which mangling style to try first.
/// 0 = unknown (try V1_6 first), 1 = V1_6, 2 = V2, 3 = V3_Nimony
static PREFERRED_STYLE: AtomicU8 = AtomicU8::new(0);

impl NimManglingStyle {
    /// Get the currently preferred mangling style (based on past successes).
    pub fn preferred() -> Self {
        match PREFERRED_STYLE.load(Ordering::Relaxed) {
            2 => NimManglingStyle::V2_Direct,
            3 => NimManglingStyle::V3_Nimony,
            _ => NimManglingStyle::V1_6_Rot13, // Default to V1_6 when unknown
        }
    }

    /// Record that this style succeeded (for future preference).
    pub fn record_success(style: NimManglingStyle) {
        let value = match style {
            NimManglingStyle::V1_6_Rot13 => 1,
            NimManglingStyle::V2_Direct => 2,
            NimManglingStyle::V3_Nimony => 3,
        };
        PREFERRED_STYLE.store(value, Ordering::Relaxed);
    }

    /// Get the next style in the rotation cycle.
    pub fn alternate(self) -> Self {
        match self {
            NimManglingStyle::V1_6_Rot13 => NimManglingStyle::V2_Direct,
            NimManglingStyle::V2_Direct => NimManglingStyle::V3_Nimony,
            NimManglingStyle::V3_Nimony => NimManglingStyle::V1_6_Rot13,
        }
    }

    /// All three mangling styles ordered with `self` first.
    pub fn all_ordered_from(self) -> [NimManglingStyle; 3] {
        let second = self.alternate();
        let third = second.alternate();
        [self, second, third]
    }
}

/// Apply ROT13 encoding to a character.
fn rot13_char(c: char) -> char {
    match c {
        'a'..='m' | 'A'..='M' => ((c as u8) + 13) as char,
        'n'..='z' | 'N'..='Z' => ((c as u8) - 13) as char,
        _ => c,
    }
}

/// Encode a module name into a buffer using the specified Nim mangling style.
///
/// Nim mangling rules:
/// - Lowercase letters: ROT13 (V1_6) or pass through (V2)
/// - Digits 0-9: pass through unchanged
/// - Underscore: convert to `95` (ASCII ordinal)
/// - Directory separator: convert to `Z`
/// - Dot: convert to `O`
/// - Other characters: convert to ASCII ordinal
fn encode_nim_module_name_into(module_name: &str, style: NimManglingStyle, buf: &mut String) {
    if style == NimManglingStyle::V3_Nimony {
        mangle_nimony_ident_into(module_name, buf);
        return;
    }
    for c in module_name.chars() {
        match c {
            'a'..='z' => {
                if style == NimManglingStyle::V1_6_Rot13 {
                    buf.push(rot13_char(c));
                } else {
                    buf.push(c);
                }
            }
            '0'..='9' => buf.push(c),
            '/' | '\\' => buf.push('Z'),
            '.' => buf.push('O'),
            '_' => buf.push_str("95"),
            _ => {
                // Other characters get their ASCII ordinal
                write_usize_to_string(c as usize, buf);
            }
        }
    }
}

/// Mangle a classic Nim 1.x / 2.x identifier into a buffer (for special characters in names).
///
/// Based on Nim's `mangle` function:
/// - Alphanumerics pass through
/// - Special operators get word representations
/// - Other characters get hex encoded
#[allow(clippy::unwrap_used)] // char::from_digit always succeeds for 0-15
fn mangle_nim_identifier_into(name: &str, buf: &mut String) {
    let mut requires_underscore = false;
    let mut chars = name.chars().peekable();
    let mut i = 0;

    // Handle leading digit
    if let Some(&first) = chars.peek()
        && first.is_ascii_digit()
    {
        buf.push('X');
        buf.push(first);
        chars.next();
        i = 1;
    }

    while let Some(c) = chars.next() {
        match c {
            'a'..='z' | 'A'..='Z' | '0'..='9' => buf.push(c),
            '_' => {
                // Skip underscore if followed by a digit (used for scope disambiguation)
                if i > 0 && chars.peek().is_some_and(|next| next.is_ascii_digit()) {
                    // Skip this underscore
                } else {
                    buf.push(c);
                }
            }
            '$' => {
                buf.push_str("dollar");
                requires_underscore = true;
            }
            '%' => {
                buf.push_str("percent");
                requires_underscore = true;
            }
            '&' => {
                buf.push_str("amp");
                requires_underscore = true;
            }
            '^' => {
                buf.push_str("roof");
                requires_underscore = true;
            }
            '!' => {
                buf.push_str("emark");
                requires_underscore = true;
            }
            '?' => {
                buf.push_str("qmark");
                requires_underscore = true;
            }
            '*' => {
                buf.push_str("star");
                requires_underscore = true;
            }
            '+' => {
                buf.push_str("plus");
                requires_underscore = true;
            }
            '-' => {
                buf.push_str("minus");
                requires_underscore = true;
            }
            '/' => {
                buf.push_str("slash");
                requires_underscore = true;
            }
            '\\' => {
                buf.push_str("backslash");
                requires_underscore = true;
            }
            '=' => {
                buf.push_str("eq");
                requires_underscore = true;
            }
            '<' => {
                buf.push_str("lt");
                requires_underscore = true;
            }
            '>' => {
                buf.push_str("gt");
                requires_underscore = true;
            }
            '~' => {
                buf.push_str("tilde");
                requires_underscore = true;
            }
            ':' => {
                buf.push_str("colon");
                requires_underscore = true;
            }
            '.' => {
                buf.push_str("dot");
                requires_underscore = true;
            }
            '@' => {
                buf.push_str("at");
                requires_underscore = true;
            }
            '|' => {
                buf.push_str("bar");
                requires_underscore = true;
            }
            _ => {
                buf.push('X');
                // Write hex value
                let val = c as u32;
                let high = (val >> 4) & 0xF;
                let low = val & 0xF;
                buf.push(char::from_digit(high, 16).unwrap().to_ascii_uppercase());
                buf.push(char::from_digit(low, 16).unwrap().to_ascii_uppercase());
                requires_underscore = true;
            }
        }
        i += 1;
    }

    if requires_underscore {
        buf.push('_');
    }
}

/// Push a single Nimony hex escape `X<HH>Q` for byte `b`.
fn push_nimony_hex_escape(buf: &mut String, b: u8) {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    buf.push('X');
    buf.push(HEX[((b >> 4) & 0x0F) as usize] as char);
    buf.push(HEX[(b & 0x0F) as usize] as char);
    buf.push('Q');
}

/// Mangle a Nim identifier or NIF symbol into a buffer following Nimony's
/// `lengc/mangler.nim` (`mangleToC`) rules verbatim.
pub fn mangle_nimony_ident_into(s: &str, buf: &mut String) {
    let bytes = s.as_bytes();
    let len = bytes.len();
    let mut i = 0;
    while i < len {
        let b = bytes[i];
        match b {
            b'A'..=b'P' | b'R'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' => buf.push(b as char),
            b'Q' => buf.push_str("QQ"),
            b'_' => buf.push_str("Q_"),
            b'.' => buf.push('_'),
            b'[' => {
                if i + 1 < len && bytes[i + 1] == b']' {
                    if i + 2 < len && bytes[i + 2] == b'=' {
                        buf.push_str("putQ");
                        i += 2;
                    } else {
                        buf.push_str("getQ");
                        i += 1;
                    }
                } else {
                    push_nimony_hex_escape(buf, b'[');
                }
            }
            b'=' => {
                if i + 1 < len && bytes[i + 1] == b'=' {
                    buf.push_str("eqQ");
                    i += 1;
                } else {
                    buf.push_str("eQ");
                }
            }
            b'<' => {
                if i + 1 < len && bytes[i + 1] == b'=' {
                    buf.push_str("leQ");
                    i += 1;
                } else {
                    buf.push_str("ltQ");
                }
            }
            b'>' => {
                if i + 1 < len && bytes[i + 1] == b'=' {
                    buf.push_str("geQ");
                    i += 1;
                } else {
                    buf.push_str("gtQ");
                }
            }
            b'$' => buf.push_str("dollarQ"),
            b'%' => buf.push_str("percentQ"),
            b'&' => buf.push_str("ampQ"),
            b'^' => buf.push_str("roofQ"),
            b'!' => buf.push_str("emarkQ"),
            b'?' => buf.push_str("qmarkQ"),
            b'*' => buf.push_str("starQ"),
            b'+' => buf.push_str("plusQ"),
            b'-' => buf.push_str("minusQ"),
            b'/' => buf.push_str("slashQ"),
            b'\\' => buf.push_str("bslashQ"),
            b'~' => buf.push_str("tildeQ"),
            b':' => buf.push_str("colonQ"),
            b'@' => buf.push_str("atQ"),
            b'|' => buf.push_str("barQ"),
            other => push_nimony_hex_escape(buf, other),
        }
        i += 1;
    }
}

/// Mangle a Nim identifier using Nimony's `lengc/mangler.nim` rules.
pub fn mangle_nimony_ident(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    mangle_nimony_ident_into(s, &mut out);
    out
}

/// Parse two uppercase/lowercase ASCII hex digits into a byte.
fn parse_hex_byte(hi: u8, lo: u8) -> Option<u8> {
    let hex = |b: u8| -> Option<u8> {
        match b {
            b'0'..=b'9' => Some(b - b'0'),
            b'A'..=b'F' => Some(b - b'A' + 10),
            b'a'..=b'f' => Some(b - b'a' + 10),
            _ => None,
        }
    };
    Some((hex(hi)? << 4) | hex(lo)?)
}

/// Operator escape table for Nimony's `lengc/mangler.nim` (ordered longest-first
/// where prefixes overlap, e.g. `eqQ` before `eQ`).
const NIMONY_OPERATOR_ESCAPES: [(&str, &str); 23] = [
    ("percentQ", "%"),
    ("dollarQ", "$"),
    ("bslashQ", "\\"),
    ("emarkQ", "!"),
    ("qmarkQ", "?"),
    ("minusQ", "-"),
    ("slashQ", "/"),
    ("tildeQ", "~"),
    ("colonQ", ":"),
    ("plusQ", "+"),
    ("starQ", "*"),
    ("roofQ", "^"),
    ("putQ", "[]="),
    ("getQ", "[]"),
    ("ampQ", "&"),
    ("barQ", "|"),
    ("eqQ", "=="),
    ("leQ", "<="),
    ("ltQ", "<"),
    ("geQ", ">="),
    ("gtQ", ">"),
    ("atQ", "@"),
    ("eQ", "="),
];

/// Demangle a Nimony C identifier segment (reversing `lengc/mangler.nim`).
///
/// Reverses `Q_` → `_`, `QQ` → `Q`, operator escapes (`plusQ`, `eqQ`, `getQ`,
/// `putQ`, `dollarQ`, ...), and `X<HH>Q` hex escapes.
pub fn demangle_nimony_ident(mangled: &str) -> String {
    let mut out = String::with_capacity(mangled.len());
    let bytes = mangled.as_bytes();
    let mut i = 0;

    while i < bytes.len() {
        let rest = &mangled[i..];

        if rest.starts_with("QQ") {
            out.push('Q');
            i += 2;
            continue;
        }
        if rest.starts_with("Q_") {
            out.push('_');
            i += 2;
            continue;
        }
        if bytes[i] == b'X'
            && i + 3 < bytes.len()
            && bytes[i + 3] == b'Q'
            && let Some(val) = parse_hex_byte(bytes[i + 1], bytes[i + 2])
        {
            out.push(val as char);
            i += 4;
            continue;
        }

        let mut matched_op = false;
        for &(escaped, decoded) in &NIMONY_OPERATOR_ESCAPES {
            if rest.starts_with(escaped) {
                out.push_str(decoded);
                i += escaped.len();
                matched_op = true;
                break;
            }
        }
        if matched_op {
            continue;
        }

        out.push(bytes[i] as char);
        i += 1;
    }

    out
}

/// Returns true if `name` is a Nimony (`lengc`) compiler-generated temporary or
/// internal symbol that must never pollute Flow inline pills or Value Origin.
///
/// Covers:
/// - `X60...` (mangled backtick-prefixed gensyms such as `X60Qtmp_3`, `X60Qx_0`,
///   `X60Qargc_0_...`, `X60Qini_0_...`, `X60QiniGuard_0_...`)
/// - `LENGC_ERR_...`, `LENGC_OVF_...` (and other `LENGC_` error/overflow temps)
/// - `returnLabelX60...` (generated return-label symbols)
pub fn is_nimony_compiler_temp(name: &str) -> bool {
    name.starts_with("X60")
        || name.starts_with("LENGC_ERR_")
        || name.starts_with("LENGC_OVF_")
        || name.starts_with("LENGC_")
        || name.starts_with("returnLabelX60")
}

/// Returns true if `name` is a compiler temporary from either classic Nim
/// (`colontmp*`, `TM_*`, `FR_*`, `nimErr*`, `T<digits>_`, `:tmp*`) or Nimony
/// (`X60*`, `LENGC_ERR_*`, `LENGC_OVF_*`).
pub fn is_nim_compiler_temp(name: &str) -> bool {
    if name.is_empty() || is_nimony_compiler_temp(name) {
        return true;
    }
    if name.starts_with(':') {
        return true;
    }
    const TEMP_PREFIXES: [&str; 4] = ["colontmp", "TM_", "FR_", "nimErr"];
    if TEMP_PREFIXES.iter().any(|p| name.starts_with(p)) {
        return true;
    }
    // Classic Nim `T1_`, `T2_`, ... temporary variables.
    if let Some(rest) = name.strip_prefix('T')
        && let Some(digits) = rest.strip_suffix('_')
        && !digits.is_empty()
        && digits.bytes().all(|b| b.is_ascii_digit())
    {
        return true;
    }
    false
}

/// Check whether `s` contains any Nimony `lengc/mangler.nim` escape token.
fn contains_nimony_escape(s: &str) -> bool {
    if s.contains("Q_") || s.contains("QQ") {
        return true;
    }
    let bytes = s.as_bytes();
    for i in 0..bytes.len() {
        if bytes[i] == b'X'
            && i + 3 < bytes.len()
            && bytes[i + 3] == b'Q'
            && parse_hex_byte(bytes[i + 1], bytes[i + 2]).is_some()
        {
            return true;
        }
    }
    NIMONY_OPERATOR_ESCAPES.iter().any(|&(esc, _)| s.contains(esc))
}

/// Check whether `s` looks like a Nimony module hash suffix (e.g. `appaankoj`,
/// `matxfxk8g`, `sysvq0asl`, `comwsgwbr1`).
fn is_plausible_nimony_mod_hash(s: &str) -> bool {
    // Nimony module hashes are base-36 lowercase alphanumeric strings of length
    // >= 6 (3-char stem prefix + base-36 hash + optional collision digit).
    s.len() >= 6
        && s.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
        && s.bytes().any(|b| b.is_ascii_lowercase())
}

/// Extract the module name from a file path.
///
/// Given `"/path/to/my_module.nim"`, returns `"my_module"`.
pub fn extract_module_name(path: &Path) -> Option<String> {
    path.file_stem().and_then(|s| s.to_str()).map(|s| s.to_string())
}

/// Extract Nimony's 3-character lowercase module stem prefix from a file path.
///
/// Nimony names compiled module hashes `<3-char-stem><base36hash>` (for example
/// `app.nim` → `"app"`, `mathlib.nim` → `"mat"`, `system.nim` → `"sys"`).
pub fn nimony_module_prefix(module_path: &Path) -> Option<String> {
    let stem = extract_module_name(module_path)?;
    let prefix: String = stem
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_lowercase())
        .take(3)
        .collect();
    if prefix.is_empty() { None } else { Some(prefix) }
}

/// Build the exact Nimony global symbol name `<mangledBase>_<disambig>_<modHash>`.
pub fn mangle_nimony_global(var_name: &str, disambig: usize, mod_hash: &str) -> String {
    let mut out = mangle_nimony_ident(var_name);
    out.push('_');
    write_usize_to_string(disambig, &mut out);
    out.push('_');
    out.push_str(mod_hash);
    out
}

/// Build the Nimony global lookup prefix `<mangledBase>_<disambig>_` for prefix
/// matching when the module hash is not statically known.
pub fn nimony_global_prefix(var_name: &str, disambig: usize) -> String {
    let mut out = mangle_nimony_ident(var_name);
    out.push('_');
    write_usize_to_string(disambig, &mut out);
    out.push('_');
    out
}

/// Build Nimony local/parameter candidate names `<mangledBase>_0`..`<mangledBase>_<max_disambig>`.
pub fn nimony_local_candidates(var_name: &str, max_disambig: usize) -> Vec<String> {
    let base = mangle_nimony_ident(var_name);
    (0..=max_disambig)
        .map(|i| {
            let mut s = String::with_capacity(base.len() + 4);
            s.push_str(&base);
            s.push('_');
            write_usize_to_string(i, &mut s);
            s
        })
        .collect()
}

/// Match a recorded symbol against a Nimony global `<mangledBase>_<disambig>_<modHash>`
/// when `<modHash>` is not statically known.
///
/// If `module_path` is provided, also checks that `<modHash>` begins with the
/// module's 3-character Nimony stem prefix (e.g. `app.nim` → `"app"`).
pub fn matches_nimony_global(symbol: &str, var_name: &str, module_path: Option<&Path>) -> bool {
    if is_nim_compiler_temp(symbol) {
        return false;
    }
    let mangled_base = mangle_nimony_ident(var_name);
    let Some(after_base) = symbol.strip_prefix(&mangled_base) else {
        return false;
    };
    let Some(after_underscore) = after_base.strip_prefix('_') else {
        return false;
    };
    let Some((disambig, mod_hash)) = after_underscore.split_once('_') else {
        return false;
    };
    if disambig.is_empty() || !disambig.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    if mod_hash.is_empty() || mod_hash.contains('_') || !is_plausible_nimony_mod_hash(mod_hash) {
        return false;
    }
    if let Some(path) = module_path
        && let Some(mod_prefix) = nimony_module_prefix(path)
    {
        return mod_hash.starts_with(&mod_prefix);
    }
    true
}

/// Recover the Nim or Nimony *source* name of a local, parameter, or global from
/// the name emitted into generated C / DWARF debug info.
///
/// Handles:
/// - **Classic Nim parameters**: `<name>_p<index>` → `<name>` (e.g. `a_p0` → `a`)
/// - **Classic Nim locals**: `<name>_<counter>` → `<name>` (e.g. `sum_1` → `sum`)
/// - **Nimony locals/params**: `<mangledBase>_<disambig>` → demangled `<base>`
///   (e.g. `myQ_var_0` → `my_var`, `x_0` → `x`, `QQuery_0` → `Query`)
/// - **Nimony globals**: `<mangledBase>_<disambig>_<modHash>` → demangled `<base>`
///   (e.g. `total_0_appaankoj` → `total`, `myQ_val_0_matxfxk8g` → `my_val`)
///
/// Returns `None` for compiler temporaries (`colontmpD_`, `TM__*`, `FR_`,
/// `nimErr_`, `X60*`, `LENGC_ERR_*`, `LENGC_OVF_*`, …) and for already-clean
/// unsuffixed source names (such as clean LLVM `was` names), so callers that
/// fall back to the original string keep them untouched.
///
/// Use [`recover_nim_local_name`] when you also want compiler temporaries to be
/// explicitly filtered out (`None`) while clean LLVM `was` names pass through as
/// `Some(name)`.
pub fn nim_local_source_name(recorded: &str) -> Option<String> {
    if is_nim_compiler_temp(recorded) {
        return None;
    }

    // 1. Nimony global form: `<mangledBase>_<digits>_<modHash>`
    //    (e.g. `total_0_appaankoj`, `myQ_val_0_matxfxk8g`).
    if let Some((prefix_and_disambig, mod_hash)) = recorded.rsplit_once('_')
        && is_plausible_nimony_mod_hash(mod_hash)
        && let Some((base_raw, disambig)) = prefix_and_disambig.rsplit_once('_')
        && !disambig.is_empty()
        && disambig.bytes().all(|b| b.is_ascii_digit())
    {
        let demangled = demangle_nimony_ident(base_raw);
        if is_plausible_nim_source_ident(&demangled) {
            return Some(demangled);
        }
    }

    // 2. Classic Nim parameter `<name>_p<index>` and Nim / Nimony local
    //    `<name>_<counter>` (including Nimony 0-based `x_0`, `myQ_var_0`).
    if recorded.ends_with(|c: char| c.is_ascii_digit()) {
        let digits_start = recorded
            .rfind(|c: char| !c.is_ascii_digit())
            .map(|i| i + 1)
            .unwrap_or(0);
        if digits_start > 0 && digits_start < recorded.len() {
            let (head, _digits) = recorded.split_at(digits_start);
            if let Some(base_raw) = head.strip_suffix("_p").or_else(|| head.strip_suffix('_')) {
                let candidate = if contains_nimony_escape(base_raw) {
                    demangle_nimony_ident(base_raw)
                } else {
                    base_raw.to_string()
                };
                if is_plausible_nim_source_ident(&candidate) {
                    return Some(candidate);
                }
            }
        }
    }

    // 3. Unsuffixed Nimony mangled identifier carrying explicit `Q_`/`QQ` escapes
    //    (e.g. `myQ_var` → `my_var`). Plain unsuffixed identifiers return `None`.
    if contains_nimony_escape(recorded) {
        let demangled = demangle_nimony_ident(recorded);
        if demangled != recorded && is_plausible_nim_source_ident(&demangled) {
            return Some(demangled);
        }
    }

    None
}

/// Recover a clean user-facing Nim/Nimony local/param/global name for Flow and
/// Value Origin:
/// - Returns `None` for compiler temporaries (`X60*`, `LENGC_ERR_*`,
///   `LENGC_OVF_*`, `colontmp*`, `TM_*`, `FR_*`, `nimErr*`, `T<n>_`, …).
/// - Returns `Some(demangled)` for mangled/suffixed Nim & Nimony names
///   (`myQ_var_0` → `my_var`, `x_0` → `x`, `a_p0` → `a`, `total_0_appaankoj` → `total`).
/// - Passes clean LLVM `was` names straight through (`my_var` → `Some("my_var")`).
pub fn recover_nim_local_name(recorded: &str) -> Option<String> {
    if is_nim_compiler_temp(recorded) {
        return None;
    }
    Some(nim_local_source_name(recorded).unwrap_or_else(|| recorded.to_string()))
}

/// Whether `name` looks like a user-written Nim identifier (as opposed to a
/// compiler-generated temporary). Keeps the de-suffixing in
/// [`nim_local_source_name`] from rewriting internal names.
fn is_plausible_nim_source_ident(name: &str) -> bool {
    if name.is_empty() || is_nim_compiler_temp(name) {
        return false;
    }
    let Some(first) = name.chars().next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == '_') {
        return false;
    }
    // Reject bare `"_"` (e.g. from `"_1"`).
    if name == "_" {
        return false;
    }
    if name.chars().any(|c| !(c.is_ascii_alphanumeric() || c == '_')) {
        return false;
    }
    // Single uppercase letter temporaries like `T`, `T2_` collapse to `T`.
    if name.len() == 1 && first.is_ascii_uppercase() {
        return false;
    }
    true
}

/// Helper for iterating over mangled name candidates without allocations.
///
/// Generates candidates lazily by mutating an internal buffer.
/// Uses a specific mangling style (`V1_6_Rot13`, `V2_Direct`, or `V3_Nimony`).
pub struct MangledNameIterator {
    /// Buffer containing prefix + space for numeric suffix (and optional modHash suffix)
    buffer: String,
    /// Position where the numeric suffix starts
    suffix_start: usize,
    /// Optional static trailing suffix (e.g. `_<modHash>` for Nimony globals)
    trailing_suffix: Option<String>,
    current_id: usize,
    end_id: usize,
    style: NimManglingStyle,
}

impl MangledNameIterator {
    /// Create a new iterator for mangled name candidates with a specific style.
    ///
    /// - For `V1_6_Rot13` / `V2_Direct`: generates `<mangled>__<encodedModule>_u1`..`u<max_id>`.
    /// - For `V3_Nimony`: generates `<mangledBase>_0`..`_<max_id - 1>` (Nimony's
    ///   0-based disambiguated local/param naming). Use [`Self::new_nimony_global`]
    ///   when a module hash is known.
    ///
    /// Returns `None` if `module_path` is invalid (for classic styles) or `max_id == 0`.
    pub fn new(var_name: &str, module_path: &Path, max_id: usize, style: NimManglingStyle) -> Option<Self> {
        if max_id == 0 {
            return None;
        }
        if style == NimManglingStyle::V3_Nimony {
            let mut buffer = String::with_capacity(var_name.len() * 2 + 8);
            mangle_nimony_ident_into(var_name, &mut buffer);
            buffer.push('_');
            let suffix_start = buffer.len();
            return Some(MangledNameIterator {
                buffer,
                suffix_start,
                trailing_suffix: None,
                current_id: 0,
                end_id: max_id - 1,
                style,
            });
        }

        let module_name = extract_module_name(module_path)?;

        // Build the base name directly into the buffer
        // Format: "varName__encodedModule_u"
        let mut buffer = String::with_capacity(var_name.len() + module_name.len() * 2 + 10);

        // Mangle identifier directly into buffer
        mangle_nim_identifier_into(var_name, &mut buffer);
        buffer.push_str("__");
        encode_nim_module_name_into(&module_name, style, &mut buffer);
        buffer.push_str("_u");

        let suffix_start = buffer.len();

        Some(MangledNameIterator {
            buffer,
            suffix_start,
            trailing_suffix: None,
            current_id: 1,
            end_id: max_id,
            style,
        })
    }

    /// Create a Nimony global candidate iterator `<mangledBase>_0_<modHash>`..`_<max_id-1>_<modHash>`.
    pub fn new_nimony_global(var_name: &str, mod_hash: &str, max_id: usize) -> Option<Self> {
        if max_id == 0 || mod_hash.is_empty() {
            return None;
        }
        let mut buffer = String::with_capacity(var_name.len() * 2 + mod_hash.len() + 10);
        mangle_nimony_ident_into(var_name, &mut buffer);
        buffer.push('_');
        let suffix_start = buffer.len();
        Some(MangledNameIterator {
            buffer,
            suffix_start,
            trailing_suffix: Some(format!("_{mod_hash}")),
            current_id: 0,
            end_id: max_id - 1,
            style: NimManglingStyle::V3_Nimony,
        })
    }

    /// Get the next mangled name candidate, or None if we've exhausted all candidates.
    /// Returns a reference to an internal buffer - valid until next call.
    pub fn next_candidate(&mut self) -> Option<&str> {
        if self.current_id > self.end_id {
            return None;
        }

        // Truncate to base and append new suffix
        self.buffer.truncate(self.suffix_start);
        write_usize_to_string(self.current_id, &mut self.buffer);
        if let Some(ref tail) = self.trailing_suffix {
            self.buffer.push_str(tail);
        }
        self.current_id += 1;

        Some(&self.buffer)
    }

    /// Get the mangling style used by this iterator.
    pub fn style(&self) -> NimManglingStyle {
        self.style
    }
}

/// Write a usize to a String without allocating.
fn write_usize_to_string(mut n: usize, buf: &mut String) {
    if n == 0 {
        buf.push('0');
        return;
    }

    // Find the number of digits
    let mut digits = 0;
    let mut temp = n;
    while temp > 0 {
        digits += 1;
        temp /= 10;
    }

    // Write digits in reverse order
    let start = buf.len();
    for _ in 0..digits {
        buf.push('0'); // placeholder
    }

    let bytes = unsafe { buf.as_bytes_mut() };
    let mut pos = start + digits - 1;
    while n > 0 {
        bytes[pos] = b'0' + (n % 10) as u8;
        n /= 10;
        if pos > start {
            pos -= 1;
        }
    }
}

/// A multi-style iterator that tries all three Nim mangling styles
/// (`V1_6_Rot13`, `V2_Direct`, `V3_Nimony`).
///
/// Starts with the preferred style (based on past successes), then falls back
/// through the remaining styles. When a match is found, call `record_success()`
/// to remember the working style for future lookups.
pub struct MangledNameDualIterator {
    var_name: String,
    module_path: std::path::PathBuf,
    max_id: usize,
    styles: [NimManglingStyle; 3],
    style_idx: usize,
    active_iter: Option<MangledNameIterator>,
    current_style: NimManglingStyle,
}

impl MangledNameDualIterator {
    /// Create a new multi-style iterator.
    /// Returns `None` if the module path is invalid or `max_id == 0`.
    pub fn new(var_name: &str, module_path: &Path, max_id: usize) -> Option<Self> {
        let preferred = NimManglingStyle::preferred();
        let styles = preferred.all_ordered_from();
        // Validate module_path upfront (preserves None contract for empty paths).
        extract_module_name(module_path)?;
        let active_iter = MangledNameIterator::new(var_name, module_path, max_id, styles[0])?;

        Some(MangledNameDualIterator {
            var_name: var_name.to_string(),
            module_path: module_path.to_path_buf(),
            max_id,
            styles,
            style_idx: 0,
            active_iter: Some(active_iter),
            current_style: styles[0],
        })
    }

    /// Get the next mangled name candidate, or None if we've exhausted all styles.
    /// Tries the preferred style first, then falls back through the remaining styles.
    /// Returns a reference to an internal buffer - caller must copy if needed.
    pub fn next_candidate(&mut self) -> Option<&str> {
        loop {
            if let Some(ref mut iter) = self.active_iter {
                if iter.next_candidate().is_some() {
                    return self.active_iter.as_ref().map(|i| i.buffer.as_str());
                }
                self.active_iter = None;
            }

            self.style_idx += 1;
            if self.style_idx >= self.styles.len() {
                return None;
            }
            let next_style = self.styles[self.style_idx];
            self.current_style = next_style;
            self.active_iter = MangledNameIterator::new(&self.var_name, &self.module_path, self.max_id, next_style);
        }
    }

    /// Get the current mangling style being tried.
    pub fn current_style(&self) -> NimManglingStyle {
        self.current_style
    }

    /// Record that the current style succeeded (optimizes future lookups).
    pub fn record_success(&self) {
        NimManglingStyle::record_success(self.current_style);
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
#[allow(clippy::panic)]
mod tests {
    use super::*;

    #[test]
    fn test_nim_local_source_name() {
        // Parameters: `<name>_p<index>` -> `<name>`.
        assert_eq!(nim_local_source_name("a_p0").as_deref(), Some("a"));
        assert_eq!(nim_local_source_name("b_p1").as_deref(), Some("b"));
        assert_eq!(nim_local_source_name("count_p12").as_deref(), Some("count"));

        // Locals: `<name>_<counter>` -> `<name>`.
        assert_eq!(nim_local_source_name("sum_1").as_deref(), Some("sum"));
        assert_eq!(nim_local_source_name("doubled_1").as_deref(), Some("doubled"));
        assert_eq!(nim_local_source_name("final_1").as_deref(), Some("final"));
        assert_eq!(nim_local_source_name("my_var_3").as_deref(), Some("my_var"));

        // Nimony 0-based locals/params & Q_/QQ escapes.
        assert_eq!(nim_local_source_name("x_0").as_deref(), Some("x"));
        assert_eq!(nim_local_source_name("myQ_var_0").as_deref(), Some("my_var"));
        assert_eq!(nim_local_source_name("QQuery_0").as_deref(), Some("Query"));
        assert_eq!(nim_local_source_name("total_0_appaankoj").as_deref(), Some("total"));
        assert_eq!(
            nim_local_source_name("myQ_global_0_matxfxk8g").as_deref(),
            Some("my_global")
        );

        // Unsuffixed source names stay untouched.
        assert_eq!(nim_local_source_name("final"), None);
        assert_eq!(nim_local_source_name("result"), None);
        assert_eq!(nim_local_source_name("cmdCount"), None);

        // Compiler temporaries must never collapse to a fake source name.
        assert_eq!(nim_local_source_name("colontmpD_"), None);
        assert_eq!(nim_local_source_name("colontmpD__3"), None);
        assert_eq!(nim_local_source_name("TM__6kWszpSpa6Bvg0OQCatwZw_2"), None);
        assert_eq!(nim_local_source_name("nimErr_"), None);
        assert_eq!(nim_local_source_name("FR_"), None);
        assert_eq!(nim_local_source_name("T2_"), None);
        assert_eq!(nim_local_source_name("gEnv"), None);
        assert_eq!(nim_local_source_name("X60Qtmp_3"), None);
        assert_eq!(nim_local_source_name("X60Qx_0"), None);
        assert_eq!(nim_local_source_name("X60Qargc_0_appaankoj"), None);
        assert_eq!(nim_local_source_name("LENGC_ERR_0"), None);
        assert_eq!(nim_local_source_name("LENGC_OVF_1"), None);
        assert_eq!(nim_local_source_name("returnLabelX60Qh_5"), None);

        // Degenerate inputs.
        assert_eq!(nim_local_source_name(""), None);
        assert_eq!(nim_local_source_name("_1"), None);
        assert_eq!(nim_local_source_name("123"), None);
    }

    #[test]
    fn test_nimony_mangle_and_demangle_roundtrip() {
        // Direct assertions matching `lengc/mangler.nim`'s own `when isMainModule` tests.
        assert_eq!(mangle_nimony_ident("foo.3.baz"), "foo_3_baz");
        assert_eq!(mangle_nimony_ident("Query?"), "QQueryqmarkQ");
        assert_eq!(mangle_nimony_ident("abc_def_[]="), "abcQ_defQ_putQ");
        assert_eq!(mangle_nimony_ident("[]"), "getQ");

        // All operators and special escapes
        assert_eq!(mangle_nimony_ident("+"), "plusQ");
        assert_eq!(mangle_nimony_ident("-"), "minusQ");
        assert_eq!(mangle_nimony_ident("*"), "starQ");
        assert_eq!(mangle_nimony_ident("=="), "eqQ");
        assert_eq!(mangle_nimony_ident("="), "eQ");
        assert_eq!(mangle_nimony_ident("<="), "leQ");
        assert_eq!(mangle_nimony_ident("<"), "ltQ");
        assert_eq!(mangle_nimony_ident(">="), "geQ");
        assert_eq!(mangle_nimony_ident(">"), "gtQ");
        assert_eq!(mangle_nimony_ident("$"), "dollarQ");
        assert_eq!(mangle_nimony_ident("%"), "percentQ");
        assert_eq!(mangle_nimony_ident("&"), "ampQ");
        assert_eq!(mangle_nimony_ident("^"), "roofQ");
        assert_eq!(mangle_nimony_ident("!"), "emarkQ");
        assert_eq!(mangle_nimony_ident("/"), "slashQ");
        assert_eq!(mangle_nimony_ident("\\"), "bslashQ");
        assert_eq!(mangle_nimony_ident("~"), "tildeQ");
        assert_eq!(mangle_nimony_ident(":"), "colonQ");
        assert_eq!(mangle_nimony_ident("@"), "atQ");
        assert_eq!(mangle_nimony_ident("|"), "barQ");
        assert_eq!(mangle_nimony_ident("["), "X5BQ");
        assert_eq!(mangle_nimony_ident("`tmp"), "X60Qtmp");

        // Demangle round-trip for every identifier/operator (without bare '.')
        for sample in [
            "my_var",
            "Query?",
            "abc_def_[]=",
            "[]",
            "==",
            "=",
            "<=",
            "<",
            ">=",
            ">",
            "+",
            "-",
            "*",
            "$",
            "%",
            "&",
            "^",
            "!",
            "/",
            "\\",
            "~",
            ":",
            "@",
            "|",
            "nnkAccQuoted",
            "foo[bar]",
        ] {
            let mangled = mangle_nimony_ident(sample);
            assert_eq!(demangle_nimony_ident(&mangled), sample, "roundtrip for {sample}");
        }
    }

    #[test]
    fn test_recover_nim_local_name_filters_temps_and_passes_llvm_was() {
        // Nimony mangled locals/params/globals
        assert_eq!(recover_nim_local_name("myQ_var_0").as_deref(), Some("my_var"));
        assert_eq!(recover_nim_local_name("x_0").as_deref(), Some("x"));
        assert_eq!(recover_nim_local_name("total_0_appaankoj").as_deref(), Some("total"));

        // Clean LLVM `was` names pass straight through
        assert_eq!(recover_nim_local_name("my_var").as_deref(), Some("my_var"));
        assert_eq!(recover_nim_local_name("result").as_deref(), Some("result"));
        assert_eq!(recover_nim_local_name("x").as_deref(), Some("x"));

        // Classic Nim locals/params
        assert_eq!(recover_nim_local_name("a_p0").as_deref(), Some("a"));
        assert_eq!(recover_nim_local_name("sum_1").as_deref(), Some("sum"));

        // Compiler temps are dropped (None)
        for temp in [
            "X60Qtmp_0",
            "X60Qx_1",
            "X60QiniGuard_0_appaankoj",
            "LENGC_ERR_0",
            "LENGC_OVF_2",
            "returnLabelX60Qh_25",
            "colontmpD_",
            "TM__abc_1",
            "FR_",
            "nimErr_",
            "T3_",
            ":tmp",
        ] {
            assert_eq!(recover_nim_local_name(temp), None, "expected temp {temp} filtered");
        }
    }

    #[test]
    fn test_nimony_global_matching_and_prefix_lookup() {
        assert_eq!(mangle_nimony_global("my_var", 0, "appaankoj"), "myQ_var_0_appaankoj");
        assert_eq!(nimony_global_prefix("my_var", 0), "myQ_var_0_");
        assert_eq!(nimony_module_prefix(Path::new("/proj/app.nim")).as_deref(), Some("app"));
        assert_eq!(
            nimony_module_prefix(Path::new("/proj/mathlib.nim")).as_deref(),
            Some("mat")
        );

        assert!(matches_nimony_global(
            "total_0_appaankoj",
            "total",
            Some(Path::new("/proj/app.nim"))
        ));
        assert!(matches_nimony_global(
            "myQ_val_2_matxfxk8g",
            "my_val",
            Some(Path::new("/proj/mathlib.nim"))
        ));
        assert!(matches_nimony_global("myQ_val_2_matxfxk8g", "my_val", None));

        // Wrong module prefix must not match
        assert!(!matches_nimony_global(
            "total_0_appaankoj",
            "total",
            Some(Path::new("/proj/mathlib.nim"))
        ));
        // Wrong variable name must not match
        assert!(!matches_nimony_global("other_0_appaankoj", "total", None));
        // Compiler temp must never match
        assert!(!matches_nimony_global("X60QiniGuard_0_appaankoj", "`iniGuard", None));
    }

    /// Helper to encode module name and return as String (for tests only)
    fn encode_module_name_test(name: &str, style: NimManglingStyle) -> String {
        let mut buf = String::new();
        encode_nim_module_name_into(name, style, &mut buf);
        buf
    }

    /// Helper to mangle identifier and return as String (for tests only)
    fn mangle_identifier_test(name: &str) -> String {
        let mut buf = String::new();
        mangle_nim_identifier_into(name, &mut buf);
        buf
    }

    #[test]
    fn test_rot13() {
        assert_eq!(rot13_char('a'), 'n');
        assert_eq!(rot13_char('n'), 'a');
        assert_eq!(rot13_char('z'), 'm');
        assert_eq!(rot13_char('m'), 'z');
        assert_eq!(rot13_char('A'), 'N');
        assert_eq!(rot13_char('0'), '0');
    }

    #[test]
    fn test_encode_module_name_v1_6() {
        let encoded = encode_module_name_test("nim_flow_test", NimManglingStyle::V1_6_Rot13);
        assert_eq!(encoded, "avz95sybj95grfg");

        let encoded = encode_module_name_test("local_vars", NimManglingStyle::V1_6_Rot13);
        assert_eq!(encoded, "ybpny95inef");

        let encoded = encode_module_name_test("test", NimManglingStyle::V1_6_Rot13);
        assert_eq!(encoded, "grfg");
    }

    #[test]
    fn test_encode_module_name_v2() {
        let encoded = encode_module_name_test("nim_flow_test", NimManglingStyle::V2_Direct);
        assert_eq!(encoded, "nim95flow95test");

        let encoded = encode_module_name_test("local_vars", NimManglingStyle::V2_Direct);
        assert_eq!(encoded, "local95vars");

        let encoded = encode_module_name_test("test", NimManglingStyle::V2_Direct);
        assert_eq!(encoded, "test");
    }

    #[test]
    fn test_encode_with_style() {
        let encoded = encode_module_name_test("test", NimManglingStyle::V1_6_Rot13);
        assert_eq!(encoded, "grfg");

        let encoded = encode_module_name_test("test", NimManglingStyle::V2_Direct);
        assert_eq!(encoded, "test");

        let encoded = encode_module_name_test("my_mod", NimManglingStyle::V3_Nimony);
        assert_eq!(encoded, "myQ_mod");
    }

    #[test]
    fn test_mangle_identifier() {
        assert_eq!(mangle_identifier_test("intValue"), "intValue");
        assert_eq!(mangle_identifier_test("foo$bar"), "foodollarbar_");
        assert_eq!(mangle_identifier_test("1test"), "X1test");
    }

    #[test]
    fn test_iterator_candidates_v1_6() {
        let path = Path::new("/tmp/nim_flow_test.nim");
        let mut iter = MangledNameIterator::new("intValue", path, 5, NimManglingStyle::V1_6_Rot13).unwrap();

        let mut candidates = Vec::new();
        while let Some(name) = iter.next_candidate() {
            candidates.push(name.to_string());
        }

        assert_eq!(candidates.len(), 5);
        assert_eq!(candidates[0], "intValue__avz95sybj95grfg_u1");
        assert_eq!(candidates[1], "intValue__avz95sybj95grfg_u2");
    }

    #[test]
    fn test_iterator_candidates_v2() {
        let path = Path::new("/tmp/nim_flow_test.nim");
        let mut iter = MangledNameIterator::new("intValue", path, 5, NimManglingStyle::V2_Direct).unwrap();

        let mut candidates = Vec::new();
        while let Some(name) = iter.next_candidate() {
            candidates.push(name.to_string());
        }

        assert_eq!(candidates.len(), 5);
        assert_eq!(candidates[0], "intValue__nim95flow95test_u1");
        assert_eq!(candidates[1], "intValue__nim95flow95test_u2");
    }

    #[test]
    fn test_iterator_candidates_v3_nimony() {
        let path = Path::new("/tmp/nim_flow_test.nim");
        let mut iter = MangledNameIterator::new("my_var", path, 3, NimManglingStyle::V3_Nimony).unwrap();

        let mut candidates = Vec::new();
        while let Some(name) = iter.next_candidate() {
            candidates.push(name.to_string());
        }

        assert_eq!(candidates, vec!["myQ_var_0", "myQ_var_1", "myQ_var_2"]);

        let mut giter = MangledNameIterator::new_nimony_global("my_var", "appaankoj", 2).unwrap();
        let mut globals = Vec::new();
        while let Some(name) = giter.next_candidate() {
            globals.push(name.to_string());
        }
        assert_eq!(globals, vec!["myQ_var_0_appaankoj", "myQ_var_1_appaankoj"]);
    }

    #[test]
    fn test_dual_iterator() {
        let path = Path::new("/tmp/test.nim");
        let mut iter = MangledNameDualIterator::new("my_var", path, 2).unwrap();

        // 2 candidates per style across all 3 styles (V1_6, V2, V3_Nimony) = 6 total
        let mut candidates = Vec::new();
        while let Some(name) = iter.next_candidate() {
            candidates.push(name.to_string());
        }

        assert_eq!(candidates.len(), 6);
        assert!(candidates.contains(&"my_var__grfg_u1".to_string()));
        assert!(candidates.contains(&"my_var__test_u1".to_string()));
        assert!(candidates.contains(&"myQ_var_0".to_string()));
        assert!(candidates.contains(&"myQ_var_1".to_string()));
    }

    #[test]
    fn test_style_preference() {
        NimManglingStyle::record_success(NimManglingStyle::V3_Nimony);
        assert_eq!(NimManglingStyle::preferred(), NimManglingStyle::V3_Nimony);

        NimManglingStyle::record_success(NimManglingStyle::V2_Direct);
        assert_eq!(NimManglingStyle::preferred(), NimManglingStyle::V2_Direct);

        NimManglingStyle::record_success(NimManglingStyle::V1_6_Rot13);
        assert_eq!(NimManglingStyle::preferred(), NimManglingStyle::V1_6_Rot13);
    }

    #[test]
    fn test_write_usize_to_string() {
        let mut buf = String::new();
        write_usize_to_string(0, &mut buf);
        assert_eq!(buf, "0");

        buf.clear();
        write_usize_to_string(123, &mut buf);
        assert_eq!(buf, "123");

        buf.clear();
        write_usize_to_string(9999, &mut buf);
        assert_eq!(buf, "9999");
    }
}
