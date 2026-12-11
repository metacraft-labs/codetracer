//! Parsing a single source line into an assignment: which shapes each
//! language accepts, which side is the target and which the value, the
//! destructuring and augmented flags, GDScript's normalisation onto the
//! Python grammar, out-parameter calls, call arguments, and the
//! `targets_variable` / `node_at` helpers.

use origin_classifier::{
    classify, parse_assignment, parse_call_arguments, AssignmentAst, Lang, NodeLocator, OriginKind,
    PatternSet,
};

fn parse(lang: Lang, line: &str) -> AssignmentAst {
    parse_assignment(line, lang)
        .unwrap_or_else(|| panic!("{lang:?}: {line:?} must parse as an assignment"))
}

/// The text of the target and of the value of `line`.
fn sides(lang: Lang, line: &str) -> (String, String) {
    let ast = parse(lang, line);
    (
        ast.text_at(ast.lhs).to_string(),
        ast.text_at(ast.rhs).to_string(),
    )
}

/// Declarations and plain reassignments in every language bind the
/// target on the left to the value on the right, and copying a variable
/// that way is a trivial copy of it.
#[test]
fn declarations_and_reassignments_bind_the_left_side_to_the_right() {
    let cases = [
        (Lang::Python, "b = a"),
        (Lang::Ruby, "b = a"),
        (Lang::JavaScript, "let b = a;"),
        (Lang::JavaScript, "b = a;"),
        (Lang::C, "int b = a;"),
        (Lang::C, "b = a;"),
        (Lang::Cpp, "int b = a;"),
        (Lang::Cpp, "b = a;"),
        (Lang::Rust, "let b = a;"),
        (Lang::Rust, "b = a;"),
        (Lang::Go, "b := a"),
        (Lang::Go, "b = a"),
        (Lang::Go, "var b = a"),
        (Lang::Go, "var b int = a"),
        (Lang::Nim, "let b = a"),
        (Lang::Nim, "var b = a"),
        (Lang::Nim, "let b: int = a"),
        (Lang::Nim, "b = a"),
        (Lang::Cairo, "let b = a;"),
        (Lang::Sway, "let b = a;"),
        (Lang::Leo, "let b: u32 = a;"),
        (Lang::Leo, "b = a;"),
        (Lang::Aiken, "let b = a"),
        (Lang::Circom, "b <== a;"),
        (Lang::Circom, "signal b <== a;"),
        (Lang::GDScript, "var b = a"),
        (Lang::GDScript, "b = a"),
    ];
    for (lang, line) in cases {
        let context = format!("{lang:?}: {line}");
        let ast = parse(lang, line);
        assert_eq!(ast.text_at(ast.lhs), "b", "{context}: target");
        assert_eq!(ast.text_at(ast.rhs), "a", "{context}: value");
        assert!(!ast.lhs_is_destructuring, "{context}");
        assert!(!ast.is_augmented, "{context}");
        assert_eq!(ast.lang, lang, "{context}");

        let c = classify(&ast, "b", lang, &PatternSet::built_in());
        assert_eq!(c.kind, OriginKind::TrivialCopy, "{context}");
        assert_eq!(c.source_variable.as_deref(), Some("a"), "{context}");
    }
    assert_eq!(
        sides(Lang::Go, "const limit = 10"),
        ("limit".to_string(), "10".to_string())
    );
}

/// Nim's `var a, b = c` gives every declared name the value `c`, so the
/// declaration assigns its first name; a name declared after it does
/// not take that name's place.
#[test]
fn a_nim_multi_name_declaration_assigns_its_first_name() {
    let ast = parse(Lang::Nim, "var a, b = c");
    assert!(ast.targets_variable("a"));
    assert_eq!(ast.text_at(ast.rhs), "c");
    let c = classify(&ast, "a", Lang::Nim, &PatternSet::built_in());
    assert_eq!(c.kind, OriginKind::TrivialCopy);
    assert_eq!(c.source_variable.as_deref(), Some("c"));
}

/// Circom's rightward constraint arrows (`==>`, `-->`) assign the value
/// on the left to the signal on the right.
#[test]
fn circom_rightward_arrows_assign_to_the_signal_on_the_right() {
    for line in ["b ==> c;", "b --> c;"] {
        assert_eq!(
            sides(Lang::Circom, line),
            ("c".to_string(), "b".to_string()),
            "Circom: {line}"
        );
    }
    assert_eq!(
        sides(Lang::Circom, "c <-- b;"),
        ("c".to_string(), "b".to_string())
    );
}

/// `op=` forms are flagged as augmented, plain assignments are not.
#[test]
fn compound_assignments_are_flagged_as_augmented() {
    let cases = [
        (Lang::Python, "a += b", "a = b"),
        (Lang::Ruby, "a += b", "a = b"),
        (Lang::JavaScript, "a += b;", "a = b;"),
        (Lang::Rust, "a += b;", "a = b;"),
    ];
    for (lang, augmented, plain) in cases {
        let ast = parse(lang, augmented);
        assert!(ast.is_augmented, "{lang:?}: {augmented}");
        assert_eq!(ast.text_at(ast.lhs), "a", "{lang:?}: {augmented}");
        assert_eq!(ast.text_at(ast.rhs), "b", "{lang:?}: {augmented}");
        assert!(!parse(lang, plain).is_augmented, "{lang:?}: {plain}");
    }
}

/// A target that is a tuple, list, array, object or struct pattern
/// destructures the value; a single name does not.
#[test]
fn pattern_targets_are_flagged_as_destructuring() {
    let destructuring = [
        (Lang::Python, "a, b = pair"),
        (Lang::Python, "(a, b) = pair"),
        (Lang::Python, "[a, b] = pair"),
        (Lang::Ruby, "a, b = pair"),
        (Lang::JavaScript, "const [a, b] = pair;"),
        (Lang::JavaScript, "const { a, b } = obj;"),
        (Lang::JavaScript, "[a, b] = pair;"),
        (Lang::Rust, "let (a, b) = pair;"),
        (Lang::Rust, "let Wrapper(a) = w;"),
        (Lang::Rust, "let [a, b] = arr;"),
        (Lang::Rust, "let Point { x, y } = p;"),
        (Lang::Go, "a, b := pair()"),
        (Lang::Go, "a, b = pair()"),
        (Lang::Aiken, "let (a, b) = pair"),
        (Lang::Aiken, "let [a, b] = xs"),
    ];
    for (lang, line) in destructuring {
        assert!(parse(lang, line).lhs_is_destructuring, "{lang:?}: {line}");
    }
    let single = [
        (Lang::Python, "a = pair"),
        (Lang::JavaScript, "const a = pair;"),
        (Lang::Rust, "let a = pair;"),
        (Lang::Go, "a = pair()"),
        (Lang::Aiken, "let a = pair"),
    ];
    for (lang, line) in single {
        assert!(!parse(lang, line).lhs_is_destructuring, "{lang:?}: {line}");
    }
}

/// A stand-alone C/C++ call such as `memcpy(dst, src, n);` writes
/// through its first argument: it is read as an assignment to that
/// argument whose value is the whole call.
#[test]
fn a_c_out_parameter_call_assigns_its_first_argument() {
    for lang in [Lang::C, Lang::Cpp] {
        let line = "memcpy(dst, src, n);";
        let ast = parse(lang, line);
        assert_eq!(ast.text_at(ast.lhs), "dst", "{lang:?}");
        assert_eq!(ast.text_at(ast.rhs), "memcpy(dst, src, n)", "{lang:?}");
        assert!(!ast.lhs_is_destructuring, "{lang:?}");
        assert!(!ast.is_augmented, "{lang:?}");
    }
}

/// Outside C and C++ a stand-alone call writes to none of its
/// arguments, so it is not an assignment at all.
#[test]
fn a_stand_alone_call_is_not_an_assignment_in_other_languages() {
    let cases = [
        (Lang::Python, "log(a, b)"),
        (Lang::JavaScript, "log(a, b);"),
        (Lang::Rust, "log(a, b);"),
        (Lang::Go, "log(a, b)"),
    ];
    for (lang, line) in cases {
        assert!(
            parse_assignment(line, lang).is_none(),
            "{lang:?}: {line} is not an assignment"
        );
    }
}

/// GDScript is parsed with the Python grammar after blanking its `var`
/// and `const` keywords (followed by a space or a tab) and rewriting
/// `:=` to `=`. The rewrite keeps every byte offset, so the locators
/// address the same text in the caller's original line.
#[test]
fn gdscript_declarations_parse_with_offsets_into_the_original_line() {
    let cases = [
        ("var x = 1", "x", "1"),
        ("var\tx = 1", "x", "1"),
        ("const K = 2", "K", "2"),
        ("\tvar i := 10", "i", "10"),
        ("var t: int = a", "t", "a"),
    ];
    for (line, target, value) in cases {
        let ast = parse(Lang::GDScript, line);
        assert_eq!(ast.lhs.slice(line), target, "GDScript: {line:?}");
        assert_eq!(ast.rhs.slice(line), value, "GDScript: {line:?}");
        assert_eq!(ast.text_at(ast.lhs), target, "GDScript: {line:?}");
        assert!(ast.targets_variable(target), "GDScript: {line:?}");
    }
}

/// Only the whole words `var` and `const` are declaration keywords:
/// names that merely start with them are ordinary targets.
#[test]
fn gdscript_names_starting_with_a_keyword_are_not_blanked() {
    for (line, target) in [("variable = 1", "variable"), ("constant = a", "constant")] {
        let ast = parse(Lang::GDScript, line);
        assert_eq!(ast.text_at(ast.lhs), target, "GDScript: {line}");
        assert!(ast.targets_variable(target), "GDScript: {line}");
    }
}

/// With `:=` rewritten, the value is classified as the whole expression.
#[test]
fn gdscript_inferred_type_assignments_classify_the_whole_value() {
    let ast = parse(Lang::GDScript, "var t := a if c else b");
    let c = classify(&ast, "t", Lang::GDScript, &PatternSet::built_in());
    assert_eq!(c.kind, OriginKind::Computational);
    let mut operands = c.operand_snapshots.clone();
    operands.sort();
    assert_eq!(operands, ["a", "b", "c"]);
}

/// GDScript's `null`, `true` and `false` are literals. Only whole words
/// are literals: names that contain them are variables, and the chain
/// continues at them under their own spelling.
#[test]
fn gdscript_literal_words_are_matched_as_whole_words_only() {
    for line in ["var y = null", "var y = true", "var y = false"] {
        let ast = parse(Lang::GDScript, line);
        let c = classify(&ast, "y", Lang::GDScript, &PatternSet::built_in());
        assert_eq!(c.kind, OriginKind::Literal, "GDScript: {line}");
    }
    for name in ["is_null", "nullable", "is_true", "falsey"] {
        let line = format!("var y = {name}");
        let ast = parse(Lang::GDScript, &line);
        let c = classify(&ast, "y", Lang::GDScript, &PatternSet::built_in());
        assert_eq!(c.kind, OriginKind::TrivialCopy, "GDScript: {line}");
        assert_eq!(c.source_variable.as_deref(), Some(name), "GDScript: {line}");
    }
}

/// `parse_call_arguments` returns the positional arguments of the first
/// call on the line, as written.
#[test]
fn call_arguments_are_the_positional_arguments_of_the_first_call() {
    let cases: [(Lang, &str, &[&str]); 10] = [
        (Lang::Python, "receive(value)", &["value"]),
        (Lang::Python, "f(a, key=b)", &["a"]),
        (Lang::Python, "outer(inner(x), y)", &["inner(x)", "y"]),
        (Lang::Python, "handle(null)", &["null"]),
        (Lang::Ruby, "foo(a, b)", &["a", "b"]),
        (Lang::JavaScript, "foo(a, b);", &["a", "b"]),
        (Lang::C, "foo(a, b);", &["a", "b"]),
        (Lang::Rust, "foo(a, b);", &["a", "b"]),
        (Lang::Go, "foo(a, b)", &["a", "b"]),
        (Lang::GDScript, "\tprocess(a, b)", &["a", "b"]),
    ];
    for (lang, line, expected) in cases {
        let expected: Vec<String> = expected.iter().map(ToString::to_string).collect();
        assert_eq!(
            parse_call_arguments(line, lang),
            Some(expected),
            "{lang:?}: {line:?}"
        );
    }
    assert_eq!(
        parse_call_arguments("f()", Lang::Python),
        Some(Vec::new()),
        "a call without arguments"
    );
    assert_eq!(
        parse_call_arguments("x = 1", Lang::Python),
        None,
        "no call on the line"
    );
}

/// `targets_variable` accepts the whole target or one of the names a
/// destructuring pattern binds, and nothing else.
#[test]
fn targets_variable_names_the_target_or_a_destructured_name() {
    let single = parse(Lang::Python, "c = 1");
    assert!(single.targets_variable("c"));
    assert!(!single.targets_variable("d"));
    assert!(!single.targets_variable(""));

    let tuple = parse(Lang::Python, "a, c = 1, 2");
    assert!(tuple.targets_variable("a"));
    assert!(tuple.targets_variable("c"));
    assert!(!tuple.targets_variable("b"));

    for line in ["const {c} = o;", "const [c] = o;"] {
        let ast = parse(Lang::JavaScript, line);
        assert!(ast.targets_variable("c"), "JavaScript: {line}");
        assert!(!ast.targets_variable("o"), "JavaScript: {line}");
    }
}

/// The empty name is never a target, even when error recovery leaves a
/// zero-width name in the target of an incomplete line.
#[test]
fn the_empty_name_is_never_a_target() {
    for (lang, line) in [(Lang::Python, "a. = 1"), (Lang::JavaScript, "a. = 1;")] {
        if let Some(ast) = parse_assignment(line, lang) {
            assert!(!ast.targets_variable(""), "{lang:?}: {line}");
        }
    }
}

/// `node_at` resolves a locator only to a node with exactly that byte
/// range.
#[test]
fn node_at_resolves_only_exact_byte_ranges() {
    let ast = parse(Lang::Python, "ab = 1");
    let lhs = ast.node_at(ast.lhs).expect("the target resolves");
    assert_eq!(lhs.byte_range(), 0..2);
    assert!(ast
        .node_at(NodeLocator {
            start_byte: 0,
            end_byte: 1,
        })
        .is_none());
}
