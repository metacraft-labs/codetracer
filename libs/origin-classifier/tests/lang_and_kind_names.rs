//! Names of languages and origin kinds, and the kind predicates.
//!
//! Pattern files name a rule's language in their `language` field
//! (`Lang::from_canonical_name`), and the classifier reports every
//! [`OriginKind`] by its snake_case canonical name, which is also what
//! `Display` prints and what a pattern file's `kind` field spells. The
//! chain walker decides whether to keep following a hop with
//! [`OriginKind::is_single_source`] and [`OriginKind::is_terminator`].
//! These tests pin that vocabulary so a renamed or dropped spelling is
//! caught before it silently stops pattern files from loading.

use origin_classifier::{Lang, OriginKind};

/// Every language the crate parses, with the spelling a pattern file
/// uses for it.
const CANONICAL_LANGUAGE_NAMES: [(Lang, &str); 14] = [
    (Lang::Python, "python"),
    (Lang::Ruby, "ruby"),
    (Lang::JavaScript, "javascript"),
    (Lang::C, "c"),
    (Lang::Cpp, "cpp"),
    (Lang::Rust, "rust"),
    (Lang::Nim, "nim"),
    (Lang::Go, "go"),
    (Lang::Cairo, "cairo"),
    (Lang::Sway, "sway"),
    (Lang::Aiken, "aiken"),
    (Lang::Leo, "leo"),
    (Lang::Circom, "circom"),
    (Lang::GDScript, "gdscript"),
];

/// Every origin kind with its canonical (serialised) name.
const CANONICAL_KIND_NAMES: [(OriginKind, &str); 10] = [
    (OriginKind::TrivialCopy, "trivial_copy"),
    (OriginKind::FieldAccess, "field_access"),
    (OriginKind::IndexAccess, "index_access"),
    (OriginKind::Computational, "computational"),
    (OriginKind::FunctionCall, "function_call"),
    (OriginKind::Literal, "literal"),
    (OriginKind::ReturnCapture, "return_capture"),
    (OriginKind::ParameterPass, "parameter_pass"),
    (OriginKind::CrossThread, "cross_thread"),
    (OriginKind::Unknown, "unknown"),
];

/// The canonical name is the lowercase spelling pattern files use, and
/// `Display` prints exactly that name (not the Rust variant name).
#[test]
fn every_language_has_its_documented_lowercase_name() {
    for (lang, name) in CANONICAL_LANGUAGE_NAMES {
        assert_eq!(lang.canonical_name(), name, "canonical name of {lang:?}");
        assert_eq!(lang.to_string(), name, "Display of {lang:?}");
    }
}

/// A pattern file written with a language's canonical name loads for
/// that language and no other.
#[test]
fn every_canonical_language_name_parses_back_to_its_language() {
    for (lang, name) in CANONICAL_LANGUAGE_NAMES {
        assert_eq!(
            Lang::from_canonical_name(name),
            Some(lang),
            "language field {name:?}"
        );
    }
}

/// Pattern files may also use the common short names and the names of
/// the ecosystems that share a grammar (Stylus, Solana and Noir code
/// is Rust syntax; Fuel is Sway, Cardano is Aiken, Aleo is Leo).
#[test]
fn pattern_files_may_use_the_supported_aliases() {
    let aliases = [
        ("js", Lang::JavaScript),
        ("typescript", Lang::JavaScript),
        ("ts", Lang::JavaScript),
        ("c++", Lang::Cpp),
        ("cxx", Lang::Cpp),
        ("rs", Lang::Rust),
        ("stylus", Lang::Rust),
        ("solana", Lang::Rust),
        ("noir", Lang::Rust),
        ("fuel", Lang::Sway),
        ("cardano", Lang::Aiken),
        ("aleo", Lang::Leo),
        ("gd", Lang::GDScript),
        ("godot", Lang::GDScript),
    ];
    for (alias, lang) in aliases {
        assert_eq!(
            Lang::from_canonical_name(alias),
            Some(lang),
            "alias {alias:?}"
        );
    }
}

/// An unrecognised name is reported as `None` so the pattern loader can
/// raise a diagnostic instead of guessing a language.
#[test]
fn unrecognised_language_names_are_rejected() {
    for name in ["", "java", "cobol", "pascal"] {
        assert_eq!(Lang::from_canonical_name(name), None, "{name:?}");
    }
}

/// Kind names are serialised into provenance metadata and accepted by
/// the `kind` field of pattern files, so `Display` must print the
/// canonical snake_case name.
#[test]
fn every_origin_kind_has_its_snake_case_name() {
    for (kind, name) in CANONICAL_KIND_NAMES {
        assert_eq!(kind.canonical_name(), name, "canonical name of {kind:?}");
        assert_eq!(kind.to_string(), name, "Display of {kind:?}");
    }
}

/// A single-source hop names exactly one variable to follow next
/// (a copy, a field or element read, a captured return value or a
/// parameter). Computations, including function calls, continue
/// through their operand set instead, and terminators do not continue.
#[test]
fn single_source_kinds_continue_through_one_variable() {
    for kind in [
        OriginKind::TrivialCopy,
        OriginKind::FieldAccess,
        OriginKind::IndexAccess,
        OriginKind::ReturnCapture,
        OriginKind::ParameterPass,
    ] {
        assert!(kind.is_single_source(), "{kind:?} should be single-source");
    }
    for kind in [
        OriginKind::Computational,
        OriginKind::FunctionCall,
        OriginKind::Literal,
        OriginKind::Unknown,
    ] {
        assert!(
            !kind.is_single_source(),
            "{kind:?} should not be single-source"
        );
    }
}

/// The classifier's own terminators are a literal (the value's origin)
/// and `Unknown` (nothing more can be said); every other kind lets the
/// backward search continue.
#[test]
fn only_literals_and_unknown_terminate_a_chain() {
    for (kind, _) in CANONICAL_KIND_NAMES {
        let expected = matches!(kind, OriginKind::Literal | OriginKind::Unknown);
        assert_eq!(kind.is_terminator(), expected, "is_terminator({kind:?})");
    }
}
