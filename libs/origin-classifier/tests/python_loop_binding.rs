//! Python loop headers bind their targets (spec Value-Origin-Tracking §4.2,
//! §7.2 Python row `for x in xs:` → `IndexAccess`, source variable `xs`,
//! descriptor "loop iterator").
//!
//! The db-backend walks a value back through the statements that wrote it.
//! A loop variable is written by its loop header, which is not an
//! assignment, so [`parse_binding`] is what finds the header for the
//! variable it binds, and [`classify`] continues the chain to the collection
//! the loop iterates.

use origin_classifier::{
    classify, parse_assignment, parse_binding, Classification, ClassificationSource, Lang,
    OriginKind, PatternSet,
};

/// Classify `name` on `line` as the db-backend does: find the statement
/// that binds it, then classify that statement for it.
fn classify_binding(line: &str, name: &str) -> Classification {
    let ast = parse_binding(line, Lang::Python, name)
        .unwrap_or_else(|| panic!("`{line}` must bind `{name}`"));
    classify(&ast, name, Lang::Python, &PatternSet::built_in())
}

/// The text a classification's locators cover, as the db-backend renders
/// a hop's `target_expr` / `source_expr`.
fn texts(line: &str, name: &str) -> (String, String) {
    let ast = parse_binding(line, Lang::Python, name).expect("line binds the name");
    let c = classify(&ast, name, Lang::Python, &PatternSet::built_in());
    (
        c.target.slice(ast.source()).to_string(),
        c.rhs.slice(ast.source()).to_string(),
    )
}

#[test]
fn a_tuple_unpacked_target_of_a_dict_view_continues_to_the_dict() {
    // The digest fixture's loop, as the recorder's line (indented, no body).
    let line = "    for key, values in groups.items():";
    let c = classify_binding(line, "values");
    assert_eq!(c.kind, OriginKind::IndexAccess);
    assert_eq!(c.source_variable.as_deref(), Some("groups"));
    // `groups.items()` is taken for a dict view by its method's name alone,
    // so `groups` is a heuristically identified source: 0.3 (spec §6.1.5),
    // below the 0.7 of a target picked out of two.
    assert_eq!(c.confidence, 0.3);
    assert_eq!(c.source, ClassificationSource::LoopIterator);
    assert_eq!(c.source.render_provenance(), "built-in: loop iterator");
    assert!(c.operand_snapshots.is_empty());
    assert_eq!(
        texts(line, "values"),
        ("values".to_string(), "groups.items()".to_string())
    );

    // The key is drawn from the same collection.
    let c = classify_binding(line, "key");
    assert_eq!(c.kind, OriginKind::IndexAccess);
    assert_eq!(c.source_variable.as_deref(), Some("groups"));
    assert_eq!(texts(line, "key").0, "key");
}

#[test]
fn a_plain_loop_variable_is_an_element_of_the_iterated_name() {
    let c = classify_binding("    for e in events:", "e");
    assert_eq!(c.kind, OriginKind::IndexAccess);
    assert_eq!(c.source_variable.as_deref(), Some("events"));
    assert_eq!(c.confidence, 0.9);
    assert_eq!(c.source, ClassificationSource::LoopIterator);

    // Header variants that bind the same way.
    for line in [
        "for e in events:",
        "    for e in events:  # every event, in order",
        "    for e in (events):",
        "    async for e in events:",
        "    for e in events: pass",
    ] {
        let c = classify_binding(line, "e");
        assert_eq!(
            (c.kind, c.source_variable.as_deref()),
            (OriginKind::IndexAccess, Some("events")),
            "{line}"
        );
    }
    for line in [
        "    for (a, b) in pairs:",
        "    for [a, b] in pairs:",
        "    for a, *rest in pairs:",
    ] {
        let c = classify_binding(line, "a");
        assert_eq!(
            (c.kind, c.source_variable.as_deref(), c.confidence),
            (OriginKind::IndexAccess, Some("pairs"), 0.7),
            "{line}"
        );
    }
}

#[test]
fn the_collection_is_followed_as_the_universal_table_follows_the_iterable() {
    // Subscript: the receiver, as for `t = table[k]`.
    let c = classify_binding("for row in table[k]:", "row");
    assert_eq!(
        (c.kind, c.source_variable.as_deref()),
        (OriginKind::IndexAccess, Some("table"))
    );
    // Attribute: the receiver, as for `t = self.items`.
    let c = classify_binding("for item in self.items:", "item");
    assert_eq!(
        (c.kind, c.source_variable.as_deref()),
        (OriginKind::IndexAccess, Some("self"))
    );
    // A built-in forwarder (spec §7.3) yields its argument's elements.
    let c = classify_binding("for x in copy.copy(xs):", "x");
    assert_eq!(
        (c.kind, c.source_variable.as_deref()),
        (OriginKind::IndexAccess, Some("xs"))
    );
    // Every dict view, on any receiver the table can follow. A dict view is
    // recognised by its method's name alone, so the collection it names is
    // a heuristic identification: 0.3 (spec §6.1.5), one target or two.
    for line in [
        "for v in d.values():",
        "for k in d.keys():",
        "for k, v in d.items():",
    ] {
        let target = if line.contains("for k") { "k" } else { "v" };
        let c = classify_binding(line, target);
        assert_eq!(
            (c.kind, c.source_variable.as_deref(), c.confidence),
            (OriginKind::IndexAccess, Some("d"), 0.3),
            "{line}"
        );
    }
    let c = classify_binding("for k, v in self.groups.items():", "v");
    assert_eq!(
        (c.kind, c.source_variable.as_deref()),
        (OriginKind::IndexAccess, Some("self"))
    );
}

#[test]
fn an_iterable_that_computes_its_elements_is_where_the_chain_ends() {
    // `range(n)` holds no elements; it computes them, as `t = range(n)` does.
    let c = classify_binding("    for i in range(n):", "i");
    assert_eq!(c.kind, OriginKind::FunctionCall);
    assert!(c.operand_snapshots.contains(&"n".to_string()));
    assert_eq!(c.source_variable, None);
    // A call that is not a dict view (or that passes arguments) likewise.
    for line in [
        "for i, x in enumerate(xs):",
        "for x in d.items(1):",
        "for x in load():",
    ] {
        assert_eq!(
            classify_binding(line, "x").kind,
            OriginKind::FunctionCall,
            "{line}"
        );
    }
    // Comprehensions, literals and operators are Computational / Literal.
    assert_eq!(
        classify_binding("for x in [a, b]:", "x").kind,
        OriginKind::Computational
    );
    assert_eq!(
        classify_binding("for x in (y for y in ys):", "x").kind,
        OriginKind::Computational
    );
    assert_eq!(
        classify_binding("for x in a + b:", "x").kind,
        OriginKind::Computational
    );
    assert_eq!(
        classify_binding("for c in \"abc\":", "c").kind,
        OriginKind::Literal
    );
    // The element of an awaited call is not the call's return value, so
    // the chain must not cross into the callee's `return`.
    assert_eq!(
        classify_binding("    async for x in await fetch():", "x").kind,
        OriginKind::FunctionCall
    );
}

#[test]
fn a_header_binds_only_its_targets() {
    // `groups` is iterated, not bound: no statement on the line binds it.
    assert!(parse_binding(
        "    for key, values in groups.items():",
        Lang::Python,
        "groups"
    )
    .is_none());
    assert!(parse_binding(
        "    for key, values in groups.items():",
        Lang::Python,
        "out"
    )
    .is_none());
    // `parse_assignment` is unchanged: a loop header is not an assignment.
    assert!(parse_assignment("    for key, values in groups.items():", Lang::Python).is_none());
    let header = parse_binding("for e in events:", Lang::Python, "e").expect("binds e");
    assert!(header.is_loop_binding);
    assert!(header.targets_variable("e"));
    assert!(!header.targets_variable("events"));
}

#[test]
fn an_assignment_on_the_line_still_answers_for_the_names_it_binds() {
    // A one-line loop: the body's assignment binds `total`, the header `x`.
    let line = "for x in xs: total += x";
    let total = parse_binding(line, Lang::Python, "total").expect("binds total");
    assert!(!total.is_loop_binding);
    assert_eq!(
        classify_binding(line, "total").kind,
        OriginKind::Computational
    );
    let c = classify_binding(line, "x");
    assert_eq!(
        (c.kind, c.source_variable.as_deref()),
        (OriginKind::IndexAccess, Some("xs"))
    );
    // For a name neither binds, the line's assignment is what it was
    // before: the db-backend reads it as an assignment to another variable.
    let other = parse_binding(line, Lang::Python, "ys").expect("the assignment");
    assert!(!other.is_loop_binding && !other.targets_variable("ys"));

    // Plain assignments are untouched.
    let ast = parse_binding("a = b", Lang::Python, "a").expect("binds a");
    assert!(!ast.is_loop_binding);
    assert_eq!(classify_binding("a = b", "a").kind, OriginKind::TrivialCopy);
}

#[test]
fn only_python_reads_a_loop_header_as_a_binding() {
    // GDScript shares the Python grammar but iterates an integer as a
    // range (`for i in 3:`), so its headers are left alone.
    assert!(parse_binding("for i in items:", Lang::GDScript, "i").is_none());
    assert!(parse_binding("for x in xs {}", Lang::Rust, "x").is_none());
}
