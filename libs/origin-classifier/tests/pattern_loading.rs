//! Loading pattern files: layer precedence, provenance, load-time
//! diagnostics, the matcher grammar and the pattern-set fingerprint.
//!
//! `PatternSet::load_layered` stacks four layers, highest precedence
//! first: the trace-local `_overrides.toml`, the personal override
//! file, the pattern libraries embedded in the trace (one sub-directory
//! per library) and the built-in catalogue. The first rule that matches
//! wins. Every test here builds the files it needs in a temporary
//! directory, so each case shows exactly what it loads.

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};

use origin_classifier::patterns::{MatcherError, MatcherNode};
use origin_classifier::{
    classify, parse_assignment, Classification, ClassificationSource, Lang, LoadError, OriginKind,
    PatternKind, PatternProvenance, PatternSet,
};
use tempfile::TempDir;

/// Write `text` to `dir/rel`, creating any missing parent directories.
fn write(dir: &Path, rel: &str, text: &str) -> PathBuf {
    let path = dir.join(rel);
    fs::create_dir_all(path.parent().expect("pattern file has a parent directory"))
        .expect("create pattern directory");
    fs::write(&path, text).expect("write pattern file");
    path
}

/// A personal override file holding `text`. The directory lives as long
/// as the returned guard.
fn personal_file(text: &str) -> (TempDir, PathBuf) {
    let dir = TempDir::new().expect("create temporary directory");
    let path = write(dir.path(), "origin-patterns.toml", text);
    (dir, path)
}

/// Load `text` as the personal layer (on top of the built-ins).
fn load_personal(text: &str) -> PatternSet {
    let (_dir, path) = personal_file(text);
    PatternSet::load_layered(None, Some(&path), None)
        .unwrap_or_else(|err| panic!("pattern file must load: {err}\n{text}"))
}

/// Load `text` as the personal layer and return the load error.
fn load_error(text: &str) -> (TempDir, PathBuf, LoadError) {
    let (dir, path) = personal_file(text);
    let err = PatternSet::load_layered(None, Some(&path), None)
        .expect_err("pattern file must be rejected");
    (dir, path, err)
}

/// A file whose first rule is valid and whose second rule is `rule`,
/// so a diagnostic about `rule` has to point at rule #2.
fn second_rule(rule: &str) -> String {
    format!(
        "[[forwarder]]\nmatch = \"forward($v)\"\ncontinuation = \"$v\"\n\n\
         [[forwarder]]\n{rule}\n"
    )
}

/// A forwarder rule for `forward($v)` with the given description.
fn forward_rule(description: &str) -> String {
    format!(
        "[[forwarder]]\nmatch = \"forward($v)\"\ncontinuation = \"$v\"\n\
         description = \"{description}\"\n"
    )
}

fn classify_line(patterns: &PatternSet, lang: Lang, line: &str, target: &str) -> Classification {
    let ast = parse_assignment(line, lang)
        .unwrap_or_else(|| panic!("{lang:?}: {line:?} must parse as an assignment"));
    classify(&ast, target, lang, patterns)
}

/// The provenance of the rule that classified `c`.
fn rule_provenance(c: &Classification) -> &PatternProvenance {
    match &c.source {
        ClassificationSource::Rule { provenance, .. } => provenance,
        other => panic!("expected a pattern rule to classify the line, got {other:?}"),
    }
}

/// The description of the rule that classifies `r = forward(x)`.
fn winning_description(patterns: &PatternSet) -> String {
    let c = classify_line(patterns, Lang::Python, "r = forward(x)", "r");
    rule_provenance(&c)
        .description
        .clone()
        .expect("every rule in these tests has a description")
}

/// Assert that the diagnostic names the offending file and rule.
fn assert_names_file_and_rule(err: &LoadError, path: &Path, rule_index: usize) {
    let message = err.to_string();
    assert!(
        message.contains(&path.display().to_string()),
        "diagnostic must name the file {}: {message}",
        path.display()
    );
    assert!(
        message.contains(&format!("rule #{rule_index}")),
        "diagnostic must name rule #{rule_index}: {message}"
    );
}

// ---------------------------------------------------------------------------
// Layers
// ---------------------------------------------------------------------------

/// A layer argument may name a file or directory that does not exist
/// (a trace without overrides, a user without a personal file). Such a
/// layer contributes nothing and is not an error.
#[test]
fn layers_that_do_not_exist_are_skipped() {
    let dir = TempDir::new().expect("create temporary directory");
    let missing_file = dir.path().join("absent/_overrides.toml");
    let missing_root = dir.path().join("absent/origin-patterns");

    let set = PatternSet::load_layered(
        Some(&missing_file),
        Some(&missing_file),
        Some(&missing_root),
    )
    .expect("missing layers are skipped, not reported");

    let built_in = PatternSet::built_in();
    assert_eq!(set.rules().len(), built_in.rules().len());
    assert_eq!(set.fingerprint(), built_in.fingerprint());
    let no_layers = PatternSet::load_layered(None, None, None).expect("no layers");
    assert_eq!(no_layers.fingerprint(), built_in.fingerprint());
}

/// Every loaded rule records the layer it came from, its description,
/// the embedded library it belongs to and the file that declared it,
/// and renders them as `<layer>[: <library>][: <description>]`.
#[test]
fn rules_record_their_layer_library_description_and_file() {
    let dir = TempDir::new().expect("create temporary directory");
    // The trace's embedded-patterns directory also holds the trace-local
    // override file, as it does inside a recorded trace.
    let root = dir.path().join("meta_dat/origin-patterns");
    let trace = write(
        &root,
        "_overrides.toml",
        "[[forwarder]]\nmatch = \"trace_fwd($v)\"\ncontinuation = \"$v\"\n\
         description = \"pinned by this trace\"\n",
    );
    let personal = write(
        dir.path(),
        "home/origin-patterns.toml",
        "[[forwarder]]\nmatch = \"personal_fwd($v)\"\ncontinuation = \"$v\"\n",
    );
    let described = write(
        &root,
        "faux_lib/patterns.toml",
        "[[forwarder]]\nmatch = \"lib_fwd($v)\"\ncontinuation = \"$v\"\n\
         description = \"faux_lib forwards its argument\"\n",
    );
    let bare = write(
        &root,
        "bare_lib/patterns.toml",
        "[[forwarder]]\nmatch = \"bare_fwd($v)\"\ncontinuation = \"$v\"\n",
    );
    let set = PatternSet::load_layered(Some(&trace), Some(&personal), Some(&root))
        .expect("all layers load");

    struct Expected<'a> {
        line: &'a str,
        layer: &'a str,
        library: Option<&'a str>,
        description: Option<&'a str>,
        file: &'a Path,
        rendered: &'a str,
    }
    let cases = [
        Expected {
            line: "r = trace_fwd(x)",
            layer: "trace-local",
            library: None,
            description: Some("pinned by this trace"),
            file: &trace,
            rendered: "trace-local: pinned by this trace",
        },
        Expected {
            line: "r = personal_fwd(x)",
            layer: "personal",
            library: None,
            description: None,
            file: &personal,
            rendered: "personal",
        },
        Expected {
            line: "r = lib_fwd(x)",
            layer: "embedded",
            library: Some("faux_lib"),
            description: Some("faux_lib forwards its argument"),
            file: &described,
            rendered: "embedded: faux_lib: faux_lib forwards its argument",
        },
        Expected {
            line: "r = bare_fwd(x)",
            layer: "embedded",
            library: Some("bare_lib"),
            description: None,
            file: &bare,
            rendered: "embedded: bare_lib",
        },
    ];
    for expected in cases {
        let line = expected.line;
        let c = classify_line(&set, Lang::Python, line, "r");
        assert_eq!(c.kind, OriginKind::TrivialCopy, "{line}");
        assert_eq!(c.source_variable.as_deref(), Some("x"), "{line}");
        let provenance = rule_provenance(&c);
        assert_eq!(provenance.layer, expected.layer, "{line}");
        assert_eq!(provenance.library.as_deref(), expected.library, "{line}");
        assert_eq!(
            provenance.description.as_deref(),
            expected.description,
            "{line}"
        );
        assert_eq!(
            provenance.source_path.as_deref(),
            Some(expected.file),
            "{line}"
        );
        assert_eq!(provenance.render(), expected.rendered, "{line}");
        assert_eq!(c.source.render_provenance(), expected.rendered, "{line}");
    }
}

/// When several layers match the same call, the trace-local override
/// wins over the personal file, which wins over the embedded libraries,
/// which win over the built-in catalogue. `rules()` lists the layers in
/// that order.
#[test]
fn layers_take_precedence_trace_local_then_personal_then_embedded_then_built_in() {
    let dir = TempDir::new().expect("create temporary directory");
    let trace = write(
        dir.path(),
        "trace/_overrides.toml",
        &forward_rule("trace-local rule"),
    );
    let personal = write(
        dir.path(),
        "home/origin-patterns.toml",
        &forward_rule("personal rule"),
    );
    let root = dir.path().join("embedded");
    write(&root, "lib/patterns.toml", &forward_rule("library rule"));

    let all = PatternSet::load_layered(Some(&trace), Some(&personal), Some(&root))
        .expect("all layers load");
    let mut layers: Vec<&str> = all
        .rules()
        .iter()
        .map(|rule| rule.provenance.layer.as_str())
        .collect();
    layers.dedup();
    assert_eq!(layers, ["trace-local", "personal", "embedded", "built-in"]);

    assert_eq!(winning_description(&all), "trace-local rule");
    let without_trace =
        PatternSet::load_layered(None, Some(&personal), Some(&root)).expect("layers load");
    assert_eq!(winning_description(&without_trace), "personal rule");
    let library_only = PatternSet::load_layered(None, None, Some(&root)).expect("layers load");
    assert_eq!(winning_description(&library_only), "library rule");
}

/// An embedded library can override a built-in rule for the same call.
#[test]
fn embedded_libraries_outrank_the_built_in_catalogue() {
    let dir = TempDir::new().expect("create temporary directory");
    let root = dir.path().join("embedded");
    write(
        &root,
        "deep_copies/patterns.toml",
        "[[computational]]\nmatch = \"copy.deepcopy($_)\"\n\
         description = \"deepcopy builds a new value\"\n",
    );
    let set = PatternSet::load_layered(None, None, Some(&root)).expect("library loads");

    let c = classify_line(&set, Lang::Python, "r = copy.deepcopy(x)", "r");
    assert_eq!(c.kind, OriginKind::Computational);
    assert_eq!(rule_provenance(&c).layer, "embedded");
    // Without the library the built-in forwarder still applies.
    let built_in = classify_line(
        &PatternSet::built_in(),
        Lang::Python,
        "r = copy.deepcopy(x)",
        "r",
    );
    assert_eq!(built_in.kind, OriginKind::TrivialCopy);
}

/// Embedded libraries load in directory-name order and the files of one
/// library in file-name order, so which library wins does not depend on
/// the order the file system happens to list them in.
#[test]
fn embedded_libraries_and_their_files_load_in_name_order() {
    let dir = TempDir::new().expect("create temporary directory");
    let root = dir.path().join("origin-patterns");
    // Created in reverse order on purpose.
    write(&root, "zeta/patterns.toml", &forward_rule("zeta"));
    write(&root, "alpha/b.toml", &forward_rule("alpha b.toml"));
    write(&root, "alpha/a.toml", &forward_rule("alpha a.toml"));
    let set = PatternSet::load_layered(None, None, Some(&root)).expect("libraries load");

    let embedded: Vec<(Option<&str>, Option<&str>)> = set
        .rules()
        .iter()
        .filter(|rule| rule.provenance.layer == "embedded")
        .map(|rule| {
            (
                rule.provenance.library.as_deref(),
                rule.provenance.description.as_deref(),
            )
        })
        .collect();
    assert_eq!(
        embedded,
        [
            (Some("alpha"), Some("alpha a.toml")),
            (Some("alpha"), Some("alpha b.toml")),
            (Some("zeta"), Some("zeta")),
        ]
    );
    assert_eq!(winning_description(&set), "alpha a.toml");
}

/// A trace's embedded-patterns directory also holds files that are not
/// libraries (the trace-local `_overrides.toml` lives there), and a
/// library may keep notes beside its pattern files. Only `*.toml` files
/// inside library sub-directories are loaded as embedded rules.
#[test]
fn the_embedded_root_ignores_files_that_are_not_library_patterns() {
    let dir = TempDir::new().expect("create temporary directory");
    let root = dir.path().join("meta_dat/origin-patterns");
    let overrides = write(
        &root,
        "_overrides.toml",
        "[[forwarder]]\nmatch = \"trace_fwd($v)\"\ncontinuation = \"$v\"\n",
    );
    let library_file = write(
        &root,
        "faux_lib/patterns.toml",
        "[[forwarder]]\nmatch = \"lib_fwd($v)\"\ncontinuation = \"$v\"\n",
    );
    write(
        &root,
        "faux_lib/README.md",
        "# faux_lib\n\nNotes, not TOML: = [\n",
    );
    write(&root, "faux_lib/patterns.toml.orig", "an old copy = = =\n");

    let set = PatternSet::load_layered(Some(&overrides), None, Some(&root))
        .expect("files that are not library patterns are ignored");

    let loaded: Vec<(&str, &Path)> = set
        .rules()
        .iter()
        .filter_map(|rule| {
            let path = rule.provenance.source_path.as_deref()?;
            Some((rule.provenance.layer.as_str(), path))
        })
        .collect();
    assert_eq!(
        loaded,
        [
            ("trace-local", overrides.as_path()),
            ("embedded", library_file.as_path()),
        ]
    );
}

/// Rule indices are 1-based, the way diagnostics print them.
#[test]
fn rule_indices_are_one_based() {
    let built_in = PatternSet::built_in();
    let indices: Vec<usize> = built_in.rules().iter().map(|r| r.rule_index).collect();
    let expected: Vec<usize> = (1..=built_in.rules().len()).collect();
    assert_eq!(indices, expected);

    let set = load_personal(&second_rule("match = \"relay($v)\"\ncontinuation = \"$v\""));
    assert_eq!(set.rules()[0].rule_index, 1);
    assert_eq!(set.rules()[1].rule_index, 2);
}

// ---------------------------------------------------------------------------
// Rule fields
// ---------------------------------------------------------------------------

/// A rule's optional `kind` field overrides the kind its table implies.
/// Without it, forwarder and trivial-copy rules report a trivial copy
/// and computational rules a computation.
#[test]
fn the_kind_field_overrides_the_table_default() {
    let set = load_personal(
        r#"
[[forwarder]]
match = "plain_forward($v)"
continuation = "$v"

[[trivial_copy]]
match = "plain_copy($v)"
continuation = "$v"

[[computational]]
match = "plain_compute($_)"

[[trivial_copy]]
match = "$o.payload"
continuation = "$o"
kind = "field_access"

[[trivial_copy]]
match = "$o.get($_)"
continuation = "$o"
kind = "index_access"

[[computational]]
match = "build($_)"
kind = "function_call"

[[computational]]
match = "relay($v)"
continuation = "$v"
kind = "trivial_copy"

[[forwarder]]
match = "blend($a, $b)"
continuation = "$a"
kind = "computational"
"#,
    );
    let rule = |raw: &str| {
        set.rules()
            .iter()
            .find(|rule| rule.matcher.raw == raw)
            .unwrap_or_else(|| panic!("rule {raw} must be loaded"))
    };
    let expected = [
        (
            "plain_forward($v)",
            PatternKind::Forwarder,
            OriginKind::TrivialCopy,
        ),
        (
            "plain_copy($v)",
            PatternKind::TrivialCopy,
            OriginKind::TrivialCopy,
        ),
        (
            "plain_compute($_)",
            PatternKind::Computational,
            OriginKind::Computational,
        ),
        (
            "$o.payload",
            PatternKind::TrivialCopy,
            OriginKind::FieldAccess,
        ),
        (
            "$o.get($_)",
            PatternKind::TrivialCopy,
            OriginKind::IndexAccess,
        ),
        (
            "build($_)",
            PatternKind::Computational,
            OriginKind::FunctionCall,
        ),
        (
            "relay($v)",
            PatternKind::Computational,
            OriginKind::TrivialCopy,
        ),
        (
            "blend($a, $b)",
            PatternKind::Forwarder,
            OriginKind::Computational,
        ),
    ];
    for (raw, table, kind) in expected {
        assert_eq!(rule(raw).kind, table, "table of {raw}");
        assert_eq!(rule(raw).origin_kind, kind, "kind of {raw}");
    }

    // The classifier reports the overridden kind.
    let c = classify_line(&set, Lang::Python, "v = holder.payload", "v");
    assert_eq!(c.kind, OriginKind::FieldAccess);
    assert_eq!(c.source_variable.as_deref(), Some("holder"));
}

/// A rule with a `language` field applies to that language only (any
/// accepted alias names it); a rule without one applies everywhere.
#[test]
fn the_language_field_restricts_a_rule_to_one_language() {
    let set = load_personal(
        r#"
[[forwarder]]
match = "ruby_only($v)"
continuation = "$v"
language = "ruby"

[[forwarder]]
match = "script_only($v)"
continuation = "$v"
language = "ts"
"#,
    );
    assert_eq!(set.rules()[0].languages, [Lang::Ruby]);
    assert_eq!(set.rules()[1].languages, [Lang::JavaScript]);

    let ruby = classify_line(&set, Lang::Ruby, "r = ruby_only(x)", "r");
    assert_eq!(ruby.kind, OriginKind::TrivialCopy);
    assert_eq!(ruby.source_variable.as_deref(), Some("x"));

    let python = classify_line(&set, Lang::Python, "r = ruby_only(x)", "r");
    assert_eq!(python.kind, OriginKind::FunctionCall);
    assert!(
        !matches!(python.source, ClassificationSource::Rule { .. }),
        "a Ruby rule must not classify Python: {:?}",
        python.source
    );
}

/// A continuation may name a capture from any position of the matcher:
/// a method argument, the method receiver, an index, the callee or an
/// attribute's receiver.
#[test]
fn a_continuation_may_name_a_capture_anywhere_in_the_matcher() {
    let cases = [
        (
            "$recv.forward_to($dest)",
            "$dest",
            "r = box.forward_to(target)",
            "target",
        ),
        (
            "$recv.passthrough()",
            "$recv",
            "r = box.passthrough()",
            "box",
        ),
        ("$_[$key]", "$key", "r = table[key]", "key"),
        ("$callee($_)", "$callee", "r = make(x)", "make"),
        ("$recv.field", "$recv", "r = box.field", "box"),
    ];
    for (matcher, continuation, line, source) in cases {
        let set = load_personal(&format!(
            "[[trivial_copy]]\nmatch = \"{matcher}\"\ncontinuation = \"{continuation}\"\n"
        ));
        let c = classify_line(&set, Lang::Python, line, "r");
        assert_eq!(c.kind, OriginKind::TrivialCopy, "{matcher}: {line}");
        assert_eq!(
            c.source_variable.as_deref(),
            Some(source),
            "{matcher}: {line}"
        );
    }
}

// ---------------------------------------------------------------------------
// Diagnostics
// ---------------------------------------------------------------------------

/// An unknown `kind` is rejected, naming the file, the rule and the
/// offending value.
#[test]
fn an_unknown_kind_is_rejected_with_its_location() {
    let (_dir, path, err) = load_error(&second_rule(
        "match = \"relay($v)\"\ncontinuation = \"$v\"\nkind = \"teleport\"",
    ));
    assert_names_file_and_rule(&err, &path, 2);
    match err {
        LoadError::UnknownKind {
            path: reported,
            rule_index,
            kind,
        } => {
            assert_eq!(reported, path);
            assert_eq!(rule_index, 2);
            assert_eq!(kind, "teleport");
        }
        other => panic!("expected UnknownKind, got {other:?}"),
    }
}

/// An unknown `language` is rejected, naming the file, the rule and the
/// offending value.
#[test]
fn an_unknown_language_is_rejected_with_its_location() {
    let (_dir, path, err) = load_error(&second_rule(
        "match = \"relay($v)\"\ncontinuation = \"$v\"\nlanguage = \"klingon\"",
    ));
    assert_names_file_and_rule(&err, &path, 2);
    match err {
        LoadError::UnknownLanguage {
            path: reported,
            rule_index,
            language,
        } => {
            assert_eq!(reported, path);
            assert_eq!(rule_index, 2);
            assert_eq!(language, "klingon");
        }
        other => panic!("expected UnknownLanguage, got {other:?}"),
    }
}

/// A continuation that names no capture of its matcher is rejected at
/// the rule that declares it.
#[test]
fn an_undeclared_continuation_is_reported_at_its_own_rule() {
    let (_dir, path, err) = load_error(&second_rule(
        "match = \"relay($v)\"\ncontinuation = \"$other\"",
    ));
    assert_names_file_and_rule(&err, &path, 2);
    match err {
        LoadError::UndeclaredContinuation {
            rule_index,
            capture,
            ..
        } => {
            assert_eq!(rule_index, 2);
            assert_eq!(capture, "other");
        }
        other => panic!("expected UndeclaredContinuation, got {other:?}"),
    }
}

/// A matcher must be one complete expression: text left over after it,
/// or an unclosed argument list, is rejected with the file and rule.
#[test]
fn a_malformed_matcher_is_rejected_with_its_location() {
    let (_dir, path, err) = load_error(&second_rule(
        "match = \"relay($v) extra\"\ncontinuation = \"$v\"",
    ));
    assert_names_file_and_rule(&err, &path, 2);
    assert!(
        matches!(
            err,
            LoadError::Matcher {
                rule_index: 2,
                source: MatcherError::UnexpectedToken { .. },
                ..
            }
        ),
        "trailing text: {err:?}"
    );

    let (_dir, path, err) = load_error(&second_rule("match = \"relay($v\"\ncontinuation = \"$v\""));
    assert_names_file_and_rule(&err, &path, 2);
    assert!(
        matches!(
            err,
            LoadError::Matcher {
                rule_index: 2,
                source: MatcherError::UnexpectedEnd { .. },
                ..
            }
        ),
        "unclosed argument list: {err:?}"
    );
}

/// A continuation is a single capture written `$name`. Anything else is
/// a matcher error, raised before the capture is looked up.
#[test]
fn a_continuation_must_be_a_single_dollar_capture() {
    for continuation in ["v", "$", "$v.field", "$v $w"] {
        let (_dir, path, err) = load_error(&second_rule(&format!(
            "match = \"relay($v)\"\ncontinuation = \"{continuation}\""
        )));
        assert_names_file_and_rule(&err, &path, 2);
        match err {
            LoadError::Matcher {
                rule_index: 2,
                source: MatcherError::InvalidContinuation { raw },
                ..
            } => assert_eq!(raw, continuation),
            other => {
                panic!("continuation {continuation:?}: expected InvalidContinuation, got {other:?}")
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Matcher grammar
// ---------------------------------------------------------------------------

fn capture(name: &str) -> MatcherNode {
    MatcherNode::Capture(name.to_string())
}

fn call(callee: MatcherNode, args: Vec<MatcherNode>) -> MatcherNode {
    MatcherNode::Call {
        callee: Box::new(callee),
        args,
    }
}

fn path(segments: &[&str]) -> MatcherNode {
    MatcherNode::Path(segments.iter().map(|s| s.to_string()).collect())
}

/// Matchers parse into the documented tree: a bare name is an
/// `Identifier`, `A::B` a `Path`, `.name(...)` a `Method`, `.name` an
/// `Attribute`, `[...]` an `Index`, `$name` a `Capture` and `$_` the
/// `Wildcard`. Whitespace between tokens does not matter, and names may
/// contain digits and underscores.
#[test]
fn matchers_parse_into_the_documented_tree() {
    let cases = [
        (
            "forward($v)",
            call(
                MatcherNode::Identifier("forward".into()),
                vec![capture("v")],
            ),
        ),
        (
            "Box::new($x)",
            call(path(&["Box", "new"]), vec![capture("x")]),
        ),
        (
            "std::mem::take($x)",
            call(path(&["std", "mem", "take"]), vec![capture("x")]),
        ),
        (
            "$x.clone()",
            MatcherNode::Method {
                receiver: Box::new(capture("x")),
                method: "clone".into(),
                args: vec![],
            },
        ),
        (
            "$x.dup",
            MatcherNode::Attribute {
                receiver: Box::new(capture("x")),
                attr: "dup".into(),
            },
        ),
        (
            "$a[$_]",
            MatcherNode::Index {
                receiver: Box::new(capture("a")),
                index: Box::new(MatcherNode::Wildcard),
            },
        ),
        (
            "memcpy($_, $src, $_)",
            call(
                MatcherNode::Identifier("memcpy".into()),
                vec![MatcherNode::Wildcard, capture("src"), MatcherNode::Wildcard],
            ),
        ),
        (
            "  decode_v2 ( $raw_1 )  ",
            call(
                MatcherNode::Identifier("decode_v2".into()),
                vec![capture("raw_1")],
            ),
        ),
    ];
    for (raw, expected) in cases {
        let set = load_personal(&format!("[[computational]]\nmatch = \"{raw}\"\n"));
        let matcher = &set.rules()[0].matcher;
        assert_eq!(matcher.raw, raw);
        assert_eq!(matcher.root, expected, "matcher {raw:?}");
    }
}

// ---------------------------------------------------------------------------
// Fingerprint
// ---------------------------------------------------------------------------

/// Fingerprints of a dozen distinct pattern sets.
fn sample_fingerprints() -> Vec<String> {
    let mut out = vec![PatternSet::built_in().fingerprint().hex.clone()];
    for i in 0..12 {
        let set = load_personal(&format!(
            "[[forwarder]]\nmatch = \"forward_{i}($v)\"\ncontinuation = \"$v\"\n"
        ));
        out.push(set.fingerprint().hex.clone());
    }
    out
}

/// The fingerprint is a SHA-256 digest written as 64 lowercase
/// hexadecimal digits, and `Display` prints the same digits.
#[test]
fn the_fingerprint_is_a_lowercase_sha256_hex_digest() {
    for set in [
        PatternSet::built_in(),
        load_personal(&forward_rule("personal rule")),
    ] {
        let hex = &set.fingerprint().hex;
        assert_eq!(hex.len(), 64, "{hex}");
        assert!(
            hex.chars().all(|c| matches!(c, '0'..='9' | 'a'..='f')),
            "{hex}"
        );
        assert_eq!(set.fingerprint().to_string(), *hex);
    }
}

/// Each digest byte is written as two hex digits, so across a sample of
/// fingerprints both the high and the low digit of each pair take all
/// sixteen values. An encoding that lost bits of each byte would leave
/// some digits unused in one of the two positions.
#[test]
fn fingerprint_digits_use_the_whole_hex_alphabet_in_both_positions() {
    let mut high = BTreeSet::new();
    let mut low = BTreeSet::new();
    for hex in sample_fingerprints() {
        for (i, digit) in hex.chars().enumerate() {
            if i % 2 == 0 {
                high.insert(digit);
            } else {
                low.insert(digit);
            }
        }
    }
    let all: BTreeSet<char> = "0123456789abcdef".chars().collect();
    assert_eq!(high, all, "high digits");
    assert_eq!(low, all, "low digits");
}

/// The fingerprint changes whenever a rule changes in a way that can
/// change a classification: its layer, its table, its language, its
/// matcher or its continuation. Continuation tokens embed it, so a
/// token issued under different rules is detected as stale.
#[test]
fn the_fingerprint_changes_with_every_rule_attribute() {
    let base = "[[forwarder]]\nmatch = \"forward($a, $b)\"\ncontinuation = \"$a\"\n";
    let as_personal = |text: &str| load_personal(text).fingerprint().clone();
    let as_trace_local = |text: &str| {
        let (_dir, path) = personal_file(text);
        PatternSet::load_layered(Some(&path), None, None)
            .expect("pattern file must load")
            .fingerprint()
            .clone()
    };

    let reference = as_personal(base);
    assert_eq!(
        as_personal(base),
        reference,
        "the same rules give the same fingerprint"
    );
    let variants = [
        ("layer", as_trace_local(base)),
        (
            "table",
            as_personal(&base.replace("[[forwarder]]", "[[trivial_copy]]")),
        ),
        (
            "language restriction",
            as_personal(&format!("{base}language = \"python\"\n")),
        ),
        ("matcher", as_personal(&base.replace("forward(", "relay("))),
        (
            "continuation",
            as_personal(&base.replace("continuation = \"$a\"", "continuation = \"$b\"")),
        ),
    ];
    for (attribute, fingerprint) in variants {
        assert_ne!(
            fingerprint, reference,
            "changing the rule's {attribute} must change the fingerprint"
        );
    }
    // Two rules restricted to one language each, differing only in which.
    assert_ne!(
        as_personal(&format!("{base}language = \"python\"\n")),
        as_personal(&format!("{base}language = \"ruby\"\n")),
        "changing the rule's language must change the fingerprint"
    );
}

/// The fingerprint depends on the rules, not on where their files live,
/// so the same trace opened from another directory keeps it.
#[test]
fn the_fingerprint_does_not_depend_on_file_locations() {
    let text = forward_rule("personal rule");
    let first = TempDir::new().expect("create temporary directory");
    let second = TempDir::new().expect("create temporary directory");
    let a = write(first.path(), "home/origin-patterns.toml", &text);
    let b = write(second.path(), "elsewhere/renamed.toml", &text);

    let from_a = PatternSet::load_layered(None, Some(&a), None).expect("loads");
    let from_b = PatternSet::load_layered(None, Some(&b), None).expect("loads");
    assert_eq!(from_a.fingerprint(), from_b.fingerprint());
}
