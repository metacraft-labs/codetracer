//! `parse_call_sites` lists every call of a Python statement in the order
//! Python makes them, with the name each is made through, the object a
//! method call is made on, and its arguments. The db-backend Value-Origin
//! walk reads it to find the call that entered a function and the argument
//! that call passed for one of the function's parameters.

use origin_classifier::{parse_call_sites, CallSite, Lang};

fn sites(statement: &str) -> Vec<CallSite> {
    parse_call_sites(statement, Lang::Python)
        .unwrap_or_else(|| panic!("`{statement}` should parse as Python"))
}

fn call(
    name: &str,
    receiver: Option<&str>,
    positional: &[&str],
    keywords: &[(&str, &str)],
) -> CallSite {
    CallSite {
        callee_name: Some(name.to_string()),
        receiver: receiver.map(str::to_string),
        positional: positional.iter().map(|arg| arg.to_string()).collect(),
        keywords: keywords
            .iter()
            .map(|(name, value)| (name.to_string(), value.to_string()))
            .collect(),
        unpacks_keywords: false,
    }
}

/// The digest fixture's loop header: the call that entered `summarize` is
/// not the line's outermost call (`.items()`), which takes no argument.
#[test]
fn a_call_on_the_result_of_another_comes_after_it() {
    assert_eq!(
        sites("for k, v in summarize(groups).items():"),
        vec![
            call("summarize", None, &["groups"], &[]),
            call("items", Some("summarize(groups)"), &[], &[]),
        ]
    );
}

#[test]
fn an_argument_is_called_before_the_call_it_feeds() {
    assert_eq!(
        sites("print(total(sizes))"),
        vec![
            call("total", None, &["sizes"], &[]),
            call("print", None, &["total(sizes)"], &[]),
        ]
    );
}

#[test]
fn keyword_arguments_are_kept_by_name() {
    assert_eq!(
        sites("sizes = scale(prices, factor=rate)"),
        vec![call("scale", None, &["prices"], &[("factor", "rate")])]
    );
}

#[test]
fn a_method_call_names_the_object_it_is_made_on() {
    assert_eq!(
        sites("basket.add(unit_price)"),
        vec![call("add", Some("basket"), &["unit_price"], &[])]
    );
    assert_eq!(
        sites("super().__init__(size)"),
        vec![
            call("super", None, &[], &[]),
            call("__init__", Some("super()"), &["size"], &[]),
        ]
    );
}

#[test]
fn unpacked_arguments_are_marked() {
    let found = sites("return func(*args, **kwargs)");
    assert_eq!(found.len(), 1, "{found:?}");
    assert_eq!(found[0].positional, ["*args"]);
    assert!(found[0].keywords.is_empty());
    assert!(found[0].unpacks_keywords);
}

#[test]
fn a_call_through_an_expression_has_no_callee_name() {
    let found = sites("handlers[kind](payload)");
    assert_eq!(
        found,
        vec![CallSite {
            callee_name: None,
            receiver: None,
            positional: vec!["payload".to_string()],
            keywords: Vec::new(),
            unpacks_keywords: false,
        }]
    );
}

#[test]
fn a_bare_generator_argument_is_one_positional_argument() {
    assert_eq!(
        sites("total = sum(x * 2 for x in xs)"),
        vec![call("sum", None, &["(x * 2 for x in xs)"], &[])]
    );
}

#[test]
fn a_statement_written_over_several_lines_is_read_whole() {
    assert_eq!(
        sites("out[key] = mean(\n    values,  # the group\n)"),
        vec![call("mean", None, &["values"], &[])]
    );
}

#[test]
fn only_python_is_read() {
    assert_eq!(parse_call_sites("f(x);", Lang::JavaScript), None);
}
