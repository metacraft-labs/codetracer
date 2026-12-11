//! Matching assignments against pattern rules: the built-in forwarder
//! catalogue, and the matcher semantics that user-written rules rely on
//! (captures, paths, attributes, methods, indexing and arity).
//!
//! A rule that matches classifies the line itself; a line no rule
//! matches falls through to the universal classification table, so the
//! "does not match" cases below check that the table, not the rule,
//! produced the result.

use std::fs;

use origin_classifier::{
    classify, parse_assignment, Classification, ClassificationSource, Lang, OriginKind,
    PatternKind, PatternSet,
};
use tempfile::TempDir;

fn classify_line(patterns: &PatternSet, lang: Lang, line: &str, target: &str) -> Classification {
    let ast = parse_assignment(line, lang)
        .unwrap_or_else(|| panic!("{lang:?}: {line:?} must parse as an assignment"));
    classify(&ast, target, lang, patterns)
}

/// The built-ins plus `toml` loaded as the personal override file.
fn with_rules(toml: &str) -> PatternSet {
    let dir = TempDir::new().expect("create temporary directory");
    let path = dir.path().join("origin-patterns.toml");
    fs::write(&path, toml).expect("write pattern file");
    PatternSet::load_layered(None, Some(&path), None)
        .unwrap_or_else(|err| panic!("pattern file must load: {err}\n{toml}"))
}

/// Assert that a pattern rule classified `c` as a copy of `source`.
fn assert_rule_copies(c: &Classification, source: &str, context: &str) {
    assert!(
        matches!(c.source, ClassificationSource::Rule { .. }),
        "{context}: expected a pattern rule to match, got {:?}",
        c.source
    );
    assert_eq!(c.kind, OriginKind::TrivialCopy, "{context}");
    assert_eq!(c.source_variable.as_deref(), Some(source), "{context}");
}

/// Assert that no rule matched, so the universal table produced `kind`.
fn assert_table_classifies(c: &Classification, kind: OriginKind, context: &str) {
    assert!(
        matches!(c.source, ClassificationSource::UniversalTable { .. }),
        "{context}: expected no rule to match, got {:?}",
        c.source
    );
    assert_eq!(c.kind, kind, "{context}");
}

// ---------------------------------------------------------------------------
// Built-in catalogue
// ---------------------------------------------------------------------------

/// Every forwarder in the built-in catalogue classifies its call as a
/// trivial copy of the forwarded value, attributed to the built-in
/// layer, with at least the 0.9 confidence expected of a forwarder.
#[test]
fn every_built_in_forwarder_forwards_its_source() {
    let patterns = PatternSet::built_in();
    let cases = [
        (Lang::Rust, "let b = a.clone();", "b", "a"),
        (Lang::Rust, "let b = a.to_owned();", "b", "a"),
        (Lang::Rust, "let b = a.into();", "b", "a"),
        (Lang::Rust, "let b = Box::new(a);", "b", "a"),
        (Lang::Rust, "let b = Rc::new(a);", "b", "a"),
        (Lang::Rust, "let b = Arc::new(a);", "b", "a"),
        (Lang::Ruby, "b = a.dup", "b", "a"),
        (Lang::Ruby, "b = a.clone", "b", "a"),
        (Lang::Python, "b = copy.deepcopy(a)", "b", "a"),
        (Lang::Python, "b = copy.copy(a)", "b", "a"),
        (Lang::Cpp, "auto b = std::move(a);", "b", "a"),
        (Lang::C, "memcpy(dst, src, n);", "dst", "src"),
        (Lang::Cpp, "memcpy(dst, src, n);", "dst", "src"),
        (Lang::C, "int b = atomic_load(&a);", "b", "a"),
        (Lang::Cpp, "int b = atomic_load(&a);", "b", "a"),
    ];
    for (lang, line, target, source) in cases {
        let context = format!("{lang:?}: {line}");
        let c = classify_line(&patterns, lang, line, target);
        assert_rule_copies(&c, source, &context);
        assert!(
            (0.9..=1.0).contains(&c.confidence),
            "{context}: confidence {}",
            c.confidence
        );
        match &c.source {
            ClassificationSource::Rule { kind, provenance } => {
                assert_eq!(*kind, PatternKind::Forwarder, "{context}");
                assert_eq!(provenance.layer, "built-in", "{context}");
                assert_eq!(provenance.library, None, "{context}");
                assert_eq!(provenance.source_path, None, "{context}");
                assert!(
                    c.source.render_provenance().starts_with("built-in: "),
                    "{context}"
                );
            }
            other => unreachable!("checked above: {other:?}"),
        }
    }
}

/// Built-in forwarders belong to their own language: Rust's `.clone()`
/// forwarder does not claim a Python call that happens to look alike.
#[test]
fn built_in_forwarders_apply_only_to_their_language() {
    let c = classify_line(&PatternSet::built_in(), Lang::Python, "b = a.clone()", "b");
    assert_table_classifies(&c, OriginKind::FunctionCall, "Python a.clone()");
}

/// For C and C++ a forwarded capture written `&name` continues at
/// `name` itself, including names with underscores and C++ qualified
/// names, so the chain follows the variable rather than its address.
#[test]
fn c_address_of_is_dropped_from_forwarded_variables() {
    let patterns = PatternSet::built_in();
    let cases = [
        (Lang::C, "int v = atomic_load(&g_shared);", "v", "g_shared"),
        (Lang::C, "int v = atomic_load(&_shared);", "v", "_shared"),
        (Lang::C, "int v = atomic_load(& spaced);", "v", "spaced"),
        (
            Lang::Cpp,
            "int v = atomic_load(&g_shared);",
            "v",
            "g_shared",
        ),
        (
            Lang::Cpp,
            "int v = atomic_load(&ns::g_shared);",
            "v",
            "ns::g_shared",
        ),
        (Lang::C, "memcpy(&dst, &src, sizeof src);", "dst", "src"),
    ];
    for (lang, line, target, source) in cases {
        let c = classify_line(&patterns, lang, line, target);
        assert_rule_copies(&c, source, &format!("{lang:?}: {line}"));
    }
}

// ---------------------------------------------------------------------------
// Matcher semantics
// ---------------------------------------------------------------------------

/// A language-independent call rule applies to calls in every grammar,
/// including Ruby (whose calls name the callee `method`) and GDScript.
#[test]
fn a_call_matcher_matches_free_calls_in_every_language() {
    let patterns = with_rules("[[forwarder]]\nmatch = \"forward($v)\"\ncontinuation = \"$v\"\n");
    let cases = [
        (Lang::Python, "r = forward(x)"),
        (Lang::Ruby, "r = forward(x)"),
        (Lang::JavaScript, "const r = forward(x);"),
        (Lang::C, "int r = forward(x);"),
        (Lang::Cpp, "int r = forward(x);"),
        (Lang::Rust, "let r = forward(x);"),
        (Lang::Go, "r := forward(x)"),
        (Lang::GDScript, "var r = forward(x)"),
    ];
    for (lang, line) in cases {
        let c = classify_line(&patterns, lang, line, "r");
        assert_rule_copies(&c, "x", &format!("{lang:?}: {line}"));
    }
}

/// A call matcher matches calls with exactly as many arguments as it
/// lists.
#[test]
fn a_call_matcher_requires_the_same_number_of_arguments() {
    let patterns = with_rules("[[forwarder]]\nmatch = \"wrap($v)\"\ncontinuation = \"$v\"\n");
    let c = classify_line(&patterns, Lang::Python, "r = wrap(a)", "r");
    assert_rule_copies(&c, "a", "wrap(a)");
    for line in ["r = wrap(a, b)", "r = wrap()"] {
        let c = classify_line(&patterns, Lang::Python, line, "r");
        assert_table_classifies(&c, OriginKind::FunctionCall, line);
    }
}

/// A capture used twice in one matcher matches only when both positions
/// hold the same expression.
#[test]
fn a_repeated_capture_requires_the_same_text() {
    let patterns = with_rules("[[forwarder]]\nmatch = \"pick($x, $x)\"\ncontinuation = \"$x\"\n");
    let same = classify_line(&patterns, Lang::Python, "r = pick(a, a)", "r");
    assert_rule_copies(&same, "a", "pick(a, a)");
    let different = classify_line(&patterns, Lang::Python, "r = pick(a, b)", "r");
    assert_table_classifies(&different, OriginKind::FunctionCall, "pick(a, b)");
}

/// A `::` path in a matcher also matches the dotted spelling of the
/// same path, so `typing::cast($_, $v)` covers Python's
/// `typing.cast(T, v)`; a different path does not match.
#[test]
fn a_path_matcher_matches_the_dotted_spelling_of_the_path() {
    let patterns =
        with_rules("[[forwarder]]\nmatch = \"typing::cast($_, $v)\"\ncontinuation = \"$v\"\n");
    let dotted = classify_line(&patterns, Lang::Python, "r = typing.cast(int, v)", "r");
    assert_rule_copies(&dotted, "v", "typing.cast(int, v)");
    let scoped = classify_line(&patterns, Lang::Rust, "let r = typing::cast(t, v);", "r");
    assert_rule_copies(&scoped, "v", "typing::cast(t, v)");
    let other = classify_line(&patterns, Lang::Python, "r = other.cast(int, v)", "r");
    assert_table_classifies(&other, OriginKind::FunctionCall, "other.cast(int, v)");
}

/// An attribute matcher `$o.value` matches reads of that attribute (in
/// Ruby, a call of that method with no arguments), and nothing else:
/// not another attribute, and not a call that passes arguments.
#[test]
fn an_attribute_matcher_matches_only_reads_of_that_attribute() {
    let patterns = with_rules("[[trivial_copy]]\nmatch = \"$o.value\"\ncontinuation = \"$o\"\n");
    let reads = [
        (Lang::Python, "v = cell.value"),
        (Lang::Ruby, "v = cell.value"),
        (Lang::JavaScript, "const v = cell.value;"),
        (Lang::Rust, "let v = cell.value;"),
        (Lang::Go, "v := cell.value"),
    ];
    for (lang, line) in reads {
        let c = classify_line(&patterns, lang, line, "v");
        assert_rule_copies(&c, "cell", &format!("{lang:?}: {line}"));
    }

    let other = classify_line(&patterns, Lang::Python, "v = cell.other", "v");
    assert_table_classifies(&other, OriginKind::FieldAccess, "cell.other");
    let with_args = classify_line(&patterns, Lang::Ruby, "v = cell.value(1)", "v");
    assert_table_classifies(&with_args, OriginKind::FunctionCall, "Ruby cell.value(1)");
}

/// Method matchers recognise a method call in each grammar's shape:
/// Python attributes, JavaScript member expressions, Go selectors, Rust
/// field expressions and Ruby calls with a receiver.
#[test]
fn a_method_matcher_matches_method_calls_in_every_language() {
    let patterns = with_rules("[[forwarder]]\nmatch = \"$x.snapshot()\"\ncontinuation = \"$x\"\n");
    let cases = [
        (Lang::Python, "b = a.snapshot()"),
        (Lang::Ruby, "b = a.snapshot()"),
        (Lang::JavaScript, "const b = a.snapshot();"),
        (Lang::Go, "b := a.snapshot()"),
        (Lang::Rust, "let b = a.snapshot();"),
    ];
    for (lang, line) in cases {
        let c = classify_line(&patterns, lang, line, "b");
        assert_rule_copies(&c, "a", &format!("{lang:?}: {line}"));
    }
}

/// A method matcher only matches calls of that method: Rust's built-in
/// `$x.clone()` forwarder does not claim `v.len()`.
#[test]
fn a_method_matcher_matches_only_that_method_name() {
    let c = classify_line(&PatternSet::built_in(), Lang::Rust, "let n = v.len();", "n");
    assert_table_classifies(&c, OriginKind::FunctionCall, "v.len()");
}

/// A method matcher without arguments also matches a plain read of the
/// member of that name (the documented call-or-field rule), so the
/// built-in `$x.clone()` covers `a.clone` written without parentheses.
#[test]
fn an_argumentless_method_matcher_also_matches_a_member_read() {
    let c = classify_line(&PatternSet::built_in(), Lang::Rust, "let b = a.clone;", "b");
    assert_rule_copies(&c, "a", "a.clone");
}

/// A Ruby method called without an argument list does not match a
/// matcher that expects arguments.
#[test]
fn a_matcher_with_arguments_does_not_match_a_call_without_them() {
    let patterns = with_rules("[[forwarder]]\nmatch = \"$o.fetch($k)\"\ncontinuation = \"$o\"\n");
    let with_key = classify_line(&patterns, Lang::Ruby, "v = cache.fetch(key)", "v");
    assert_rule_copies(&with_key, "cache", "cache.fetch(key)");
    let bare = classify_line(&patterns, Lang::Ruby, "v = cache.fetch", "v");
    assert_table_classifies(&bare, OriginKind::FunctionCall, "cache.fetch");
}

/// An index matcher matches a subscript only when both the receiver and
/// the index match: `$row[id]` matches `row[id]` but not `row[other]`.
#[test]
fn an_index_matcher_matches_receiver_and_index() {
    let patterns = with_rules("[[trivial_copy]]\nmatch = \"$row[id]\"\ncontinuation = \"$row\"\n");
    let hits = [
        (Lang::Python, "v = row[id]"),
        (Lang::JavaScript, "const v = row[id];"),
        (Lang::Ruby, "v = row[id]"),
    ];
    for (lang, line) in hits {
        let c = classify_line(&patterns, lang, line, "v");
        assert_rule_copies(&c, "row", &format!("{lang:?}: {line}"));
    }
    let other = classify_line(&patterns, Lang::Python, "v = row[other]", "v");
    assert_table_classifies(&other, OriginKind::IndexAccess, "row[other]");
}
