//! The wire contract of a flow update's step values, through the crate's
//! public API: what the replay server's encoder (`elide_flow_update`) puts on
//! the wire, node by node, and what a reader (`restore_flow_update`) makes of
//! it. The fixture tests in `src/lib.rs` hold one real update; these hold
//! what that update does not carry.
//!
//! The expected forms are written out field by field rather than built from
//! `VALUE_DEFAULTS` and `TYPE_DEFAULTS`. Those tables are a contract: the
//! front ends' Nim module (`src/common/flow_wire.nim`) holds a copy of them,
//! so a change to one of them has to show up here as a changed expectation
//! instead of passing through unseen.

use ct_flow_wire::{elide_flow_update, restore_flow_update};
use serde_json::{json, Value as Json};

// `TypeKind` ordinals (`libs/ct-dap-client/src/types/values.rs`). The encoding
// never reads a kind; these make the nodes below look like real ones.
const SEQ: u8 = 0;
const STRUCT: u8 = 6;
const INT: u8 = 7;
const REF: u8 = 14;
const VARIANT: u8 = 28;

/// `node` with the fields of `set` added or replaced.
fn with(mut node: Json, set: Json) -> Json {
    let Json::Object(set) = set else {
        panic!("the fields to set must be an object, not {set}");
    };
    for (key, value) in set {
        node[key.as_str()] = value;
    }
    node
}

/// A `Type` node as the replay server serializes it: every field of the
/// record, each at its default unless `set` gives it a value.
fn whole_type(kind: u8, set: Json) -> Json {
    let defaults = json!({
        "kind": kind, "cType": "", "elementType": null, "labels": [], "langType": "",
        "memberTypes": []
    });
    with(defaults, set)
}

/// A `Value` node as the replay server serializes it, likewise.
fn whole_value(kind: u8, typ: Json, set: Json) -> Json {
    let defaults = json!({
        "kind": kind, "typ": typ, "activeVariant": "", "activeVariantValue": null,
        "address": "", "b": false, "c": "", "cText": "", "elements": [], "elementsTotal": 0,
        "f": "", "i": "", "isMutable": false, "isWatch": false, "msg": "", "r": "",
        "refValue": null, "text": ""
    });
    with(defaults, set)
}

/// An `int` value, whole as the replay server serializes it.
fn int_value(i: &str) -> Json {
    whole_value(
        INT,
        whole_type(INT, json!({"langType": "int"})),
        json!({"i": i}),
    )
}

/// The same `int` value as it goes on the wire: its set fields alone.
fn int_on_wire(i: &str) -> Json {
    json!({"kind": INT, "typ": {"kind": INT, "langType": "int"}, "i": i})
}

/// A view whose one step has `values` both before and after it.
fn view(values: Json) -> Json {
    json!({"steps": [{"beforeValues": values.clone(), "afterValues": values}]})
}

/// An update of one such view.
fn update(values: Json) -> Json {
    json!({"viewUpdates": [view(values)]})
}

/// `body` with the marker the encoder writes.
fn marked(body: Json) -> Json {
    with(body, json!({"valueEncoding": "elided-defaults-1"}))
}

fn elided(mut body: Json) -> Json {
    elide_flow_update(&mut body);
    body
}

fn restored(mut body: Json) -> Json {
    restore_flow_update(&mut body).expect("a readable update");
    body
}

/// Every field of a `Value` and of its `Type` that is at its default stays
/// off the wire and comes back from it. `kind` and `typ` are always written,
/// a kind of 0 (a sequence) included.
#[test]
fn a_value_at_its_defaults_goes_on_the_wire_as_its_kinds_alone() {
    let whole = update(json!({"xs": whole_value(SEQ, whole_type(SEQ, json!({})), json!({}))}));
    let wire = update(json!({"xs": {"kind": SEQ, "typ": {"kind": SEQ}}}));
    assert_eq!(elided(whole.clone()), marked(wire.clone()), "on the wire");
    assert_eq!(restored(marked(wire)), whole, "read back");
}

/// The nodes inside a value (its elements, the value a reference points to,
/// a variant's active value) and the nodes inside a type (its element type
/// and every member type) are elided and restored as the outer ones are.
#[test]
fn nested_values_and_types_are_elided_and_restored_like_the_outer_ones() {
    let int = whole_type(INT, json!({"langType": "int"}));
    let int_wire = json!({"kind": INT, "langType": "int"});
    let point = whole_type(
        STRUCT,
        json!({"langType": "Point", "memberTypes": [int.clone(), int]}),
    );
    let point_wire = json!({
        "kind": STRUCT, "langType": "Point", "memberTypes": [int_wire.clone(), int_wire]
    });
    let whole = update(json!({
        "p": whole_value(
            REF,
            whole_type(REF, json!({"langType": "ref Point", "elementType": point.clone()})),
            json!({
                "address": "0x10",
                "refValue": whole_value(
                    STRUCT,
                    point,
                    json!({"elements": [int_value("1"), int_value("2")], "elementsTotal": 2}),
                ),
            }),
        ),
        "o": whole_value(
            VARIANT,
            whole_type(VARIANT, json!({"langType": "Option[int]"})),
            json!({"activeVariant": "Some", "activeVariantValue": int_value("3")}),
        ),
    }));
    let wire = update(json!({
        "p": {
            "kind": REF,
            "typ": {"kind": REF, "langType": "ref Point", "elementType": point_wire.clone()},
            "address": "0x10",
            "refValue": {
                "kind": STRUCT,
                "typ": point_wire,
                "elements": [int_on_wire("1"), int_on_wire("2")],
                "elementsTotal": 2
            }
        },
        "o": {
            "kind": VARIANT,
            "typ": {"kind": VARIANT, "langType": "Option[int]"},
            "activeVariant": "Some",
            "activeVariantValue": int_on_wire("3")
        }
    }));
    assert_eq!(elided(whole.clone()), marked(wire.clone()), "on the wire");
    assert_eq!(restored(marked(wire)), whole, "read back");
}

/// Every view of an update is walked, not only the first one.
#[test]
fn the_values_of_every_view_are_elided_and_restored() {
    let whole = json!({"viewUpdates": [
        view(json!({"x": int_value("1")})),
        view(json!({"y": int_value("2")}))
    ]});
    let wire = json!({"viewUpdates": [
        view(json!({"x": int_on_wire("1")})),
        view(json!({"y": int_on_wire("2")}))
    ]});
    assert_eq!(elided(whole.clone()), marked(wire.clone()), "on the wire");
    assert_eq!(restored(marked(wire)), whole, "read back");
}

/// A view that carries no steps is passed over, and the views after it are
/// still walked.
#[test]
fn a_view_without_steps_does_not_end_the_walk() {
    let whole = json!({"viewUpdates": [{"loops": []}, view(json!({"x": int_value("1")}))]});
    let wire = json!({"viewUpdates": [{"loops": []}, view(json!({"x": int_on_wire("1")}))]});
    assert_eq!(elided(whole.clone()), marked(wire.clone()), "on the wire");
    assert_eq!(restored(marked(wire)), whole, "read back");
}

/// An update that already names an encoding is left as it is: its values are
/// not elided again, and a marker the encoder did not write stays as it came.
#[test]
fn an_update_already_marked_is_left_as_it_is() {
    for encoding in ["elided-defaults-1", "elided-defaults-2"] {
        let body = with(
            update(json!({"x": int_value("1")})),
            json!({"valueEncoding": encoding}),
        );
        assert_eq!(elided(body.clone()), body, "{encoding}");
    }
}

/// Only an object is a flow update: the encoder leaves anything else as it
/// is, and a reader finds no marker in it to refuse.
#[test]
fn a_body_that_is_not_an_object_is_left_as_it_is() {
    for body in [json!(null), json!([]), json!("ct/updated-flow"), json!(0)] {
        assert_eq!(elided(body.clone()), body, "elided: {body}");
        assert_eq!(restored(body.clone()), body, "read: {body}");
    }
}

/// The marker, not the look of the values, says that fields were elided: an
/// update without it is read exactly as it came, whatever fields it lacks.
#[test]
fn an_unmarked_update_is_read_as_it_is_even_with_fields_missing() {
    let body = update(json!({"x": int_on_wire("1")}));
    assert_eq!(restored(body.clone()), body);
}

/// A marker that is not a name is refused rather than read as the name it
/// may have meant, and the refusal says what the marker was.
#[test]
fn a_marker_that_is_not_a_name_is_refused() {
    let markers = [
        json!(42),
        json!(null),
        json!(["elided-defaults-1"]),
        json!({"name": "elided-defaults-1"}),
    ];
    for marker in markers {
        let mut body = with(
            update(json!({"x": int_on_wire("1")})),
            json!({"valueEncoding": marker.clone()}),
        );
        let why = restore_flow_update(&mut body).expect_err("refused");
        assert!(why.contains(&marker.to_string()), "{marker}: {why}");
    }
}
