//! The universal classification table and the rules that apply without
//! any pattern: literals, copies, member and element reads, operators,
//! calls, `await`, collection literals, augmented assignment and
//! destructuring.
//!
//! Each case states what the classifier promises to the chain walker:
//! the kind of the hop, the single variable to follow next (if any),
//! the operand set of a computation, and a confidence that a recognised
//! hop clears the 0.7 bar the origin fixtures require.

use origin_classifier::{
    classify, parse_assignment, AssignmentAst, Classification, ClassificationSource, Lang,
    OriginKind, PatternSet,
};

/// Parse `line` and classify it for `target` with the built-in patterns.
fn parse_and_classify(lang: Lang, line: &str, target: &str) -> (AssignmentAst, Classification) {
    let ast = parse_assignment(line, lang)
        .unwrap_or_else(|| panic!("{lang:?}: {line:?} must parse as an assignment"));
    let c = classify(&ast, target, lang, &PatternSet::built_in());
    (ast, c)
}

fn classify_line(lang: Lang, line: &str, target: &str) -> Classification {
    parse_and_classify(lang, line, target).1
}

/// The operand snapshot as a sorted list. The snapshot is a set, so the
/// order the classifier lists it in is not part of the contract.
fn operand_set(c: &Classification) -> Vec<&str> {
    let mut names: Vec<&str> = c.operand_snapshots.iter().map(String::as_str).collect();
    names.sort_unstable();
    names
}

fn assert_from_table(c: &Classification, context: &str) {
    assert!(
        matches!(c.source, ClassificationSource::UniversalTable { .. }),
        "{context}: expected the universal table, got {:?}",
        c.source
    );
}

/// Literals of every grammar terminate the chain: kind `Literal`, no
/// variable to follow and no operands.
#[test]
fn literals_terminate_the_chain_in_every_language() {
    let cases = [
        (Lang::Python, "a = 42"),
        (Lang::Python, "a = 1.5"),
        (Lang::Python, "a = 'text'"),
        (Lang::Python, "a = 'con' 'cat'"),
        (Lang::Python, "a = True"),
        (Lang::Python, "a = False"),
        (Lang::Python, "a = None"),
        (Lang::Ruby, "a = 42"),
        (Lang::Ruby, "a = 1.5"),
        (Lang::Ruby, "a = 'text'"),
        (Lang::Ruby, "a = true"),
        (Lang::Ruby, "a = false"),
        (Lang::Ruby, "a = nil"),
        (Lang::JavaScript, "const a = 42;"),
        (Lang::JavaScript, "const a = 'text';"),
        (Lang::JavaScript, "const a = true;"),
        (Lang::JavaScript, "const a = false;"),
        (Lang::JavaScript, "const a = null;"),
        (Lang::C, "int a = 42;"),
        (Lang::C, "char a = 'x';"),
        (Lang::C, "const char *a = \"text\";"),
        (Lang::C, "bool a = true;"),
        (Lang::Rust, "let a = 42;"),
        (Lang::Rust, "let a = 1.5;"),
        (Lang::Rust, "let a = 'x';"),
        (Lang::Rust, "let a = \"text\";"),
        (Lang::Rust, "let a = r\"text\";"),
        (Lang::Rust, "let a = true;"),
        (Lang::Go, "a := 42"),
        (Lang::Go, "a := 1.5"),
        (Lang::Go, "a := \"text\""),
        (Lang::Go, "a := `text`"),
        (Lang::Go, "a := true"),
        (Lang::Go, "a := nil"),
        (Lang::Nim, "let a = 42"),
        (Lang::Nim, "let a = 1.5"),
        (Lang::Nim, "let a = \"text\""),
        (Lang::Nim, "let a = 'x'"),
        (Lang::Nim, "let a = true"),
        (Lang::Nim, "let a = nil"),
        (Lang::Cairo, "let a = true;"),
        (Lang::Sway, "let a = true;"),
        (Lang::Leo, "let a: bool = true;"),
        (Lang::Leo, "let a: field = 1field;"),
        (Lang::GDScript, "var a = null"),
        (Lang::GDScript, "var a = true"),
        (Lang::GDScript, "var a = false"),
    ];
    for (lang, line) in cases {
        let context = format!("{lang:?}: {line}");
        let c = classify_line(lang, line, "a");
        assert_eq!(c.kind, OriginKind::Literal, "{context}");
        assert_eq!(c.source_variable, None, "{context}");
        assert!(c.operand_snapshots.is_empty(), "{context}");
        assert_from_table(&c, &context);
    }
}

/// A bare name on the right is a trivial copy of that variable.
/// Parentheses around it are not part of the name the chain follows.
#[test]
fn a_bare_name_is_a_trivial_copy_of_that_variable() {
    let cases = [
        (Lang::Python, "a = b"),
        (Lang::Python, "a = (b)"),
        (Lang::Python, "a = ((b))"),
        (Lang::Ruby, "a = b"),
        (Lang::JavaScript, "const a = b;"),
        (Lang::JavaScript, "const a = (b);"),
        (Lang::C, "int a = b;"),
        (Lang::C, "int a = (b);"),
        (Lang::Rust, "let a = b;"),
        (Lang::Rust, "let a = (b);"),
        (Lang::Go, "a := b"),
        (Lang::Go, "a := (b)"),
        (Lang::Leo, "let a: u32 = b;"),
        (Lang::GDScript, "var a = b"),
    ];
    for (lang, line) in cases {
        let context = format!("{lang:?}: {line}");
        let c = classify_line(lang, line, "a");
        assert_eq!(c.kind, OriginKind::TrivialCopy, "{context}");
        assert_eq!(c.source_variable.as_deref(), Some("b"), "{context}");
        assert_from_table(&c, &context);
    }
}

/// A member read is a field access that continues at the receiver.
#[test]
fn a_member_read_is_a_field_access_of_its_receiver() {
    let cases = [
        (Lang::Python, "a = obj.f", "obj"),
        (Lang::JavaScript, "const a = obj.f;", "obj"),
        (Lang::JavaScript, "const a = obj?.f;", "obj"),
        (Lang::C, "int a = obj.f;", "obj"),
        (Lang::C, "int a = ptr->f;", "ptr"),
        (Lang::Cpp, "int a = obj.f;", "obj"),
        (Lang::Rust, "let a = obj.f;", "obj"),
        (Lang::Go, "a := obj.F", "obj"),
        (Lang::Cairo, "let a = obj.f;", "obj"),
    ];
    for (lang, line, receiver) in cases {
        let context = format!("{lang:?}: {line}");
        let c = classify_line(lang, line, "a");
        assert_eq!(c.kind, OriginKind::FieldAccess, "{context}");
        assert_eq!(c.source_variable.as_deref(), Some(receiver), "{context}");
    }
    // A Rust path to an associated item reads a member of a type.
    let c = classify_line(Lang::Rust, "let a = Config::LIMIT;", "a");
    assert_eq!(c.kind, OriginKind::FieldAccess, "Rust Config::LIMIT");
}

/// An element read is an index access that continues at the collection;
/// a C pointer dereference continues at the pointer.
#[test]
fn an_element_read_is_an_index_access_of_its_collection() {
    let cases = [
        (Lang::Python, "a = items[0]", "items"),
        (Lang::Ruby, "a = items[0]", "items"),
        (Lang::JavaScript, "const a = items[0];", "items"),
        (Lang::C, "int a = items[0];", "items"),
        (Lang::Rust, "let a = items[0];", "items"),
        (Lang::Go, "a := items[i]", "items"),
        (Lang::C, "int a = *ptr;", "ptr"),
        (Lang::Cpp, "int a = *ptr;", "ptr"),
    ];
    for (lang, line, collection) in cases {
        let context = format!("{lang:?}: {line}");
        let c = classify_line(lang, line, "a");
        assert_eq!(c.kind, OriginKind::IndexAccess, "{context}");
        assert_eq!(c.source_variable.as_deref(), Some(collection), "{context}");
    }
}

/// Operators, conditionals, comprehensions and template strings compute
/// a new value; their operand set is the variables they read.
#[test]
fn computations_carry_the_variables_they_read() {
    let cases: [(Lang, &str, &[&str]); 18] = [
        (Lang::Python, "a = b + c", &["b", "c"]),
        (Lang::Python, "a = b and c", &["b", "c"]),
        (Lang::Python, "a = -b", &["b"]),
        (Lang::Python, "a = b < c", &["b", "c"]),
        (Lang::Python, "a = b if c else d", &["b", "c", "d"]),
        (Lang::Python, "a = [x * k for x in xs]", &["k", "x", "xs"]),
        (Lang::Python, "a = {x * k for x in xs}", &["k", "x", "xs"]),
        (Lang::Python, "a = (x * k for x in xs)", &["k", "x", "xs"]),
        (Lang::JavaScript, "const a = b * c;", &["b", "c"]),
        (Lang::JavaScript, "const a = -b;", &["b"]),
        (Lang::JavaScript, "const a = !b;", &["b"]),
        (Lang::JavaScript, "const a = c ? b : d;", &["b", "c", "d"]),
        (Lang::JavaScript, "const a = `${b}-${c}`;", &["b", "c"]),
        (Lang::C, "int a = b - c;", &["b", "c"]),
        (Lang::C, "int a = -b;", &["b"]),
        (Lang::Rust, "let a = b * c;", &["b", "c"]),
        (Lang::Rust, "let a = !b;", &["b"]),
        (Lang::Go, "a := b / c", &["b", "c"]),
    ];
    for (lang, line, operands) in cases {
        let context = format!("{lang:?}: {line}");
        let c = classify_line(lang, line, "a");
        assert_eq!(c.kind, OriginKind::Computational, "{context}");
        assert_eq!(c.source_variable, None, "{context}");
        assert_eq!(operand_set(&c), operands, "{context}");
    }
}

/// The operand snapshot is a set: each variable appears once however
/// often the expression reads it.
#[test]
fn operand_sets_list_each_variable_once() {
    let cases: [(Lang, &str, &[&str]); 4] = [
        (Lang::Python, "a = b + c + b", &["b", "c"]),
        (Lang::Python, "a = b * b", &["b"]),
        (Lang::Python, "a = [b, c, b]", &["b", "c"]),
        (Lang::JavaScript, "const a = b + c + b;", &["b", "c"]),
    ];
    for (lang, line, operands) in cases {
        let c = classify_line(lang, line, "a");
        let mut unique = c.operand_snapshots.clone();
        unique.sort();
        unique.dedup();
        assert_eq!(
            unique.len(),
            c.operand_snapshots.len(),
            "{lang:?}: {line}: duplicates in {:?}",
            c.operand_snapshots
        );
        assert_eq!(operand_set(&c), operands, "{lang:?}: {line}");
    }
}

/// When a line is incomplete, tree-sitter's error recovery may insert a
/// zero-width placeholder identifier. A placeholder is not a variable,
/// so it never shows up as an (empty) operand name.
#[test]
fn incomplete_lines_never_report_an_empty_operand_name() {
    for (lang, line) in [(Lang::Rust, "let a = b + ;"), (Lang::Ruby, "a = b.")] {
        let c = classify_line(lang, line, "a");
        assert!(
            c.operand_snapshots.iter().all(|name| !name.is_empty()),
            "{lang:?}: {line}: {:?}",
            c.operand_snapshots
        );
        assert!(
            c.operand_snapshots.iter().any(|name| name == "b"),
            "{lang:?}: {line}: {:?}",
            c.operand_snapshots
        );
    }
}

/// `await` captures a value returned from another frame.
#[test]
fn awaiting_a_call_captures_its_return_value() {
    let cases = [
        (Lang::Python, "a = await fetch(x)"),
        (Lang::JavaScript, "const a = await fetch(x);"),
        (Lang::Rust, "let a = fetch(x).await;"),
    ];
    for (lang, line) in cases {
        let c = classify_line(lang, line, "a");
        assert_eq!(c.kind, OriginKind::ReturnCapture, "{lang:?}: {line}");
        assert_eq!(c.source_variable, None, "{lang:?}: {line}");
    }
}

/// A call no pattern recognises is a function call whose operands
/// include the arguments it reads.
#[test]
fn an_unrecognised_call_is_a_function_call_over_its_arguments() {
    let cases = [
        (Lang::Python, "a = compute(x)"),
        (Lang::Ruby, "a = compute(x)"),
        (Lang::JavaScript, "const a = compute(x);"),
        (Lang::C, "int a = compute(x);"),
        (Lang::Rust, "let a = compute(x);"),
        (Lang::Go, "a := compute(x)"),
    ];
    for (lang, line) in cases {
        let context = format!("{lang:?}: {line}");
        let c = classify_line(lang, line, "a");
        assert_eq!(c.kind, OriginKind::FunctionCall, "{context}");
        assert_eq!(c.source_variable, None, "{context}");
        assert!(
            c.operand_snapshots.iter().any(|name| name == "x"),
            "{context}: {:?}",
            c.operand_snapshots
        );
    }
}

/// Tuple, list, set, dictionary, array and struct literals build a new
/// value from their elements: a computation over the variables they
/// read.
#[test]
fn collection_literals_are_computations_over_their_elements() {
    let cases = [
        (Lang::Python, "a = (b, c)"),
        (Lang::Python, "a = [b, c]"),
        (Lang::Python, "a = {b, c}"),
        (Lang::Python, "a = {b: c}"),
        (Lang::Ruby, "a = [b, c]"),
        (Lang::JavaScript, "const a = [b, c];"),
        (Lang::JavaScript, "const a = { k: b, j: c };"),
        (Lang::Rust, "let a = [b, c];"),
        (Lang::Rust, "let a = (b, c);"),
        (Lang::Go, "a := Pair{First: b, Second: c}"),
    ];
    for (lang, line) in cases {
        let context = format!("{lang:?}: {line}");
        let c = classify_line(lang, line, "a");
        assert_eq!(c.kind, OriginKind::Computational, "{context}");
        for element in ["b", "c"] {
            assert!(
                c.operand_snapshots.iter().any(|name| name == element),
                "{context}: {element} missing from {:?}",
                c.operand_snapshots
            );
        }
    }
}

/// An augmented assignment `a op= b` computes from the target's previous
/// value and the right-hand side, so the target is one of its operands.
#[test]
fn augmented_assignments_compute_from_the_target_and_the_right_side() {
    let cases: [(Lang, &str, &[&str]); 7] = [
        (Lang::Python, "a += b", &["a", "b"]),
        (Lang::Python, "a -= b * c", &["a", "b", "c"]),
        (Lang::Python, "a += a", &["a"]),
        (Lang::Ruby, "a += b", &["a", "b"]),
        (Lang::JavaScript, "a += b;", &["a", "b"]),
        (Lang::JavaScript, "a *= b;", &["a", "b"]),
        (Lang::Rust, "a += b;", &["a", "b"]),
    ];
    for (lang, line, operands) in cases {
        let context = format!("{lang:?}: {line}");
        let c = classify_line(lang, line, "a");
        assert_eq!(c.kind, OriginKind::Computational, "{context}");
        assert_eq!(c.source_variable, None, "{context}");
        assert_eq!(operand_set(&c), operands, "{context}");
    }
}

/// Assigning a list of names to a list of names binds each target to
/// the name in the same position, as a trivial copy (the classic swap).
#[test]
fn parallel_assignment_copies_each_target_from_the_same_position() {
    let cases = [
        (Lang::Python, "a, b = b, a"),
        (Lang::Python, "a, b = (b, a)"),
        (Lang::Ruby, "a, b = b, a"),
        (Lang::JavaScript, "[a, b] = [b, a];"),
        (Lang::Go, "a, b = b, a"),
    ];
    for (lang, line) in cases {
        for (target, source) in [("a", "b"), ("b", "a")] {
            let context = format!("{lang:?}: {line} (target {target})");
            let (ast, c) = parse_and_classify(lang, line, target);
            assert_eq!(c.kind, OriginKind::TrivialCopy, "{context}");
            assert_eq!(c.source_variable.as_deref(), Some(source), "{context}");
            assert_eq!(ast.text_at(c.target), target, "{context}");
        }
    }
    let (_, c) = parse_and_classify(Lang::Go, "x, y := b, a", "y");
    assert_eq!(c.kind, OriginKind::TrivialCopy);
    assert_eq!(c.source_variable.as_deref(), Some("a"));
}

/// A starred target collects several values, so it is not a copy of the
/// value in its own position: the assignment is read as destructuring.
#[test]
fn a_starred_target_is_not_a_positional_copy() {
    let c = classify_line(Lang::Python, "a, *rest = b, c, d", "rest");
    assert_eq!(c.kind, OriginKind::IndexAccess);
}

/// Destructuring one value reads one element of it per target, or one
/// field for object and struct patterns. The hop's target is the
/// destructured element itself, not the whole pattern.
#[test]
fn destructuring_reads_one_element_or_field_per_target() {
    let cases = [
        (
            Lang::Python,
            "a, b = pair",
            "b",
            OriginKind::IndexAccess,
            "pair",
        ),
        (
            Lang::Python,
            "(a, b) = pair",
            "b",
            OriginKind::IndexAccess,
            "pair",
        ),
        (
            Lang::Python,
            "[a, b] = pair",
            "b",
            OriginKind::IndexAccess,
            "pair",
        ),
        (
            Lang::Ruby,
            "a, b = pair",
            "b",
            OriginKind::IndexAccess,
            "pair",
        ),
        (
            Lang::JavaScript,
            "const [a, b] = pair;",
            "b",
            OriginKind::IndexAccess,
            "pair",
        ),
        (
            Lang::JavaScript,
            "const { a, b } = obj;",
            "b",
            OriginKind::FieldAccess,
            "obj",
        ),
        (
            Lang::Rust,
            "let (a, b) = pair;",
            "b",
            OriginKind::IndexAccess,
            "pair",
        ),
        (
            Lang::Rust,
            "let Wrapper(a) = w;",
            "a",
            OriginKind::IndexAccess,
            "w",
        ),
        (
            Lang::Rust,
            "let [a, b] = arr;",
            "b",
            OriginKind::IndexAccess,
            "arr",
        ),
        (
            Lang::Rust,
            "let Point { x, y } = p;",
            "y",
            OriginKind::FieldAccess,
            "p",
        ),
        (
            Lang::Aiken,
            "let (a, b) = pair",
            "b",
            OriginKind::IndexAccess,
            "pair",
        ),
        (
            Lang::Aiken,
            "let [a, b] = xs",
            "b",
            OriginKind::IndexAccess,
            "xs",
        ),
    ];
    for (lang, line, target, kind, source) in cases {
        let context = format!("{lang:?}: {line} (target {target})");
        let (ast, c) = parse_and_classify(lang, line, target);
        assert_eq!(c.kind, kind, "{context}");
        assert_eq!(c.source_variable.as_deref(), Some(source), "{context}");
        assert_eq!(ast.text_at(c.target), target, "{context}");
    }
}

/// Go's multi-value assignment from a call captures the call's results,
/// one hop per target; from a map read (`v, ok := m[k]`) it reads an
/// element instead.
#[test]
fn go_multi_value_assignment_from_a_call_captures_its_results() {
    for target in ["value", "err"] {
        let (ast, c) = parse_and_classify(Lang::Go, "value, err := load(path)", target);
        assert_eq!(c.kind, OriginKind::ReturnCapture, "target {target}");
        assert_eq!(ast.text_at(c.target), target);
    }
    let c = classify_line(Lang::Go, "v, ok := m[key]", "v");
    assert_eq!(c.kind, OriginKind::IndexAccess);
}

/// Nim's grammar wraps every expression in a chain of single-child
/// precedence nodes, which the classifier looks through. A node with
/// several children (a call, an operator, a member or element read) is
/// not such a wrapper, so it is never reduced to a copy of its first
/// child.
#[test]
fn nim_calls_and_operators_are_not_copies_of_their_first_child() {
    let cases = [
        ("let b = foo(x)", "foo"),
        ("b = a + c", "a"),
        ("let b = a.f", "a"),
        ("let b = items[0]", "items"),
    ];
    for (line, first_child) in cases {
        let c = classify_line(Lang::Nim, line, "b");
        assert!(
            !(c.kind == OriginKind::TrivialCopy
                && c.source_variable.as_deref() == Some(first_child)),
            "Nim {line}: classified as a copy of {first_child}: {c:?}"
        );
    }
}

/// Every hop the classifier recognises clears the 0.7 confidence bar
/// that the origin fixtures require of a chain hop; only the `Unknown`
/// terminator reports 0.
#[test]
fn recognised_hops_have_a_confidence_of_at_least_0_7() {
    let cases = [
        (Lang::Python, "a = 42"),
        (Lang::Python, "a = b"),
        (Lang::Python, "a = obj.f"),
        (Lang::Python, "a = items[0]"),
        (Lang::C, "int a = *ptr;"),
        (Lang::Python, "a = b + c"),
        (Lang::Python, "a = await fetch(x)"),
        (Lang::Python, "a = compute(x)"),
        (Lang::Python, "a = [b, c]"),
        (Lang::C, "int a = (int)b;"),
        (Lang::Python, "a += b"),
        (Lang::Go, "a, err := load(path)"),
        (Lang::Python, "a, b = pair"),
        (Lang::Python, "a, b = b, a"),
        (Lang::Rust, "let a = b.clone();"),
    ];
    for (lang, line) in cases {
        let c = classify_line(lang, line, "a");
        assert_ne!(c.kind, OriginKind::Unknown, "{lang:?}: {line}");
        assert!(
            (0.7..=1.0).contains(&c.confidence),
            "{lang:?}: {line}: confidence {}",
            c.confidence
        );
    }
}

/// A shape the table does not know terminates the chain as `Unknown`
/// with confidence 0 and the unknown-terminator provenance.
#[test]
fn an_unrecognised_shape_is_an_unknown_terminator() {
    let c = classify_line(Lang::Python, "a = lambda: b", "a");
    assert_eq!(c.kind, OriginKind::Unknown);
    assert_eq!(c.confidence, 0.0);
    assert_eq!(c.source_variable, None);
    assert!(c.operand_snapshots.is_empty());
    assert_eq!(c.source, ClassificationSource::Unknown);
    assert_eq!(c.source.render_provenance(), "built-in: unknown terminator");
}
